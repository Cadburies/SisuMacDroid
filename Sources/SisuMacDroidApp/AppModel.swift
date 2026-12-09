import AppKit
import Foundation
import FSKit
import Observation
import os
import ServiceManagement
import SisuMacDroidCore
import SisuMacDroidDaemon

/// Menu-bar state. Every action goes to the daemon's `DriverController`, the
/// same path the CLI uses.
@MainActor
@Observable
final class AppModel {
    private(set) var status = DriverStatus(mode: .offline)
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var notice: String?
    private(set) var clipboardState = ClipboardRelay.State.off
    /// Nil until checked; FSKit reports whether the user allowed the module.
    private(set) var extensionEnabled: Bool?
    private(set) var pairing = false
    private(set) var pairResult: String?
    /// The setup window opens by itself until the user finishes it once.
    @ObservationIgnored let setupSeen = UserDefaults.standard.bool(forKey: AppModel.setupSeenKey)
    @ObservationIgnored static let setupSeenKey = "SetupSeen"

    @ObservationIgnored let backend: AppBackend
    @ObservationIgnored let driver: DriverController
    @ObservationIgnored private var watcher: DeviceWatcher?
    @ObservationIgnored private var control: ControlServer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var reportedPath: String?
    @ObservationIgnored let clipboard: ClipboardSync
    @ObservationIgnored private let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "App")

    init() {
        // The backend reports a lost transport to the controller it serves.
        let link = DriverLink()
        backend = AppBackend { Task { await link.driver?.devicesChanged() } }
        driver = DriverController(backend: backend)
        link.driver = driver
        clipboard = ClipboardSync(enabled: (try? DriverSettings.load())?.clipboardEnabled ?? false)
    }

    /// False when another instance already runs the daemon; the caller quits.
    func start() -> Bool {
        let driver = driver
        // The control socket doubles as the single-instance lock: a second
        // daemon would mount the same phone twice and its stale-mount sweep
        // would unmount the live volume.
        let control = ControlServer { command in await driver.handle(command) }
        do {
            try control.start()
            self.control = control
        } catch ControlServerError.alreadyRunning {
            logger.info("app: another instance is running; quitting")
            return false
        } catch {
            logger.error("app: control socket: \(String(describing: error), privacy: .public)")
            notice = "The command-line control is unavailable: \(error)"
        }

        // A volume left by a killed app serves nothing: remove it first.
        for path in MountController.ourMounts() {
            if let problem = MountSession.forceUnmount(path) {
                logger.error("app: stale mount \(path, privacy: .public) not removed: \(problem, privacy: .public)")
                notice = "A stale volume at \(path) could not be removed: \(problem)"
            } else {
                logger.info("app: removed stale mount \(path, privacy: .public)")
            }
        }

        // The model lives as long as the app.
        Task {
            await driver.setObserver { status in
                Task { @MainActor in self.apply(status) }
            }
        }

        let watcher = DeviceWatcher { Task { await driver.devicesChanged() } }
        watcher.start()
        self.watcher = watcher

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            Task { await driver.volumeUnmounted(path: url.path) }
        })
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { await driver.willSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { await driver.didWake() }
        })

        let relay = clipboard.relay
        Task {
            await relay.setObserver { state in
                Task { @MainActor in
                    self.clipboardState = state
                    self.clipboard.apply(state)
                }
            }
        }

        Task { await driver.devicesChanged() }
        return true
    }

    // MARK: Actions

    func mount() { run { await $0.mount() } }
    func eject() { run { await $0.eject() } }
    func pause() { run { await $0.pause() } }
    func resume() { run { await $0.resume() } }

    private func run(_ action: @escaping @Sendable (DriverController) async -> String?) {
        let driver = driver
        Task {
            let problem = await action(driver)
            notice = problem
        }
    }

    func openVolume() {
        guard let path = status.mountPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func openExtensionSettings() {
        _ = FSClient.shared.openFileSystemExtensionsSettings()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            notice = nil
        } catch {
            notice = "Launch at login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if enabled, SMAppService.mainApp.status == .requiresApproval {
            notice = "Allow SisuMacDroid in System Settings → General → Login Items."
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    func refreshExtensionState() {
        Task {
            let modules = try? await FSClient.shared.installedExtensions
            extensionEnabled = modules?
                .first { $0.bundleIdentifier == "com.frikolivier.SisuMacDroid.FSKitExtension" }?
                .isEnabled ?? false
        }
    }

    /// Pairing goes to the adb server; the code is never logged or kept.
    func pairWireless(address: String, code: String) {
        pairing = true
        pairResult = "Pairing…"
        Task {
            let result = await Task.detached {
                do {
                    _ = try WirelessPairing.pair(address: address, code: code)
                    return "Paired. Keep Wireless debugging on; the phone appears over Wi-Fi when it is not plugged in."
                } catch {
                    return "Pairing failed: \(error)"
                }
            }.value
            pairResult = result
            pairing = false
        }
    }

    func finishSetup() {
        UserDefaults.standard.set(true, forKey: Self.setupSeenKey)
        NSApp.keyWindow?.close()
    }

    func setClipboardSync(_ enabled: Bool) {
        let driver = driver
        let relay = clipboard.relay
        Task {
            if let problem = await driver.update({ $0.clipboardEnabled = enabled }) {
                notice = problem
                return
            }
            await relay.setEnabled(enabled)
        }
    }

    /// Installing an app on the phone changes device state: the user
    /// confirms it with the package named.
    func installCompanion() {
        guard let apk = ClipboardSync.apkURL else {
            notice = "The companion APK is missing from this build"
            return
        }
        let alert = NSAlert()
        alert.messageText = "Install the clipboard companion on \(status.volumeName ?? "the phone")?"
        alert.informativeText = """
        This installs the Android app “\(ClipboardBridge.package)”. It only receives text you copy on this Mac, \
        over the USB/adb link, and sets the phone's clipboard. It has no network access. \
        You can uninstall it from the phone's app settings at any time.
        """
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let relay = clipboard.relay
        Task {
            notice = await relay.install(apk: apk)
        }
    }

    /// App exit: stop taking commands and watching devices now; returns the
    /// commit + unmount + release work, which needs no main thread. The
    /// result is the harness line (`UNMOUNTED` / `UNMOUNT_FAILED …`).
    func beginShutDown() -> @Sendable () async -> String {
        control?.stop()
        watcher?.stop()
        let driver = driver
        let relay = clipboard.relay
        return {
            let problem = await driver.quit()
            await relay.attach(nil)
            return problem.map { "UNMOUNT_FAILED \($0)" } ?? "UNMOUNTED"
        }
    }

    // MARK: Status

    private func apply(_ new: DriverStatus) {
        status = new
        clipboard.follow(new, session: backend.currentSession)
        if let path = new.mountPath, path != reportedPath, let transport = new.transport {
            report("MOUNTED \(path) \(transport.rawValue)")
        }
        reportedPath = new.mountPath
    }

    /// Lines for test harnesses reading stdout.
    private func report(_ line: String) {
        print(line)
        fflush(stdout)
    }
}

private final class DriverLink: @unchecked Sendable {
    private let lock = NSLock()
    private var _driver: DriverController?
    var driver: DriverController? {
        get { lock.withLock { _driver } }
        set { lock.withLock { _driver = newValue } }
    }
}
