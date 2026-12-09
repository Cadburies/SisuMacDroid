import Foundation
import os
import SisuMacDroidCore

/// A mounted phone volume as the controller sees it.
public struct MountedVolume: Equatable, Sendable {
    public var transport: Transport
    public var volumeName: String
    public var path: String

    public init(transport: Transport, volumeName: String, path: String) {
        self.transport = transport
        self.volumeName = volumeName
        self.path = path
    }
}

/// What the controller needs from the app: connect + serve + FSKit mount,
/// and teardown. The app implements it; tests fake it.
public protocol DriverBackend: AnyObject, Sendable {
    /// Connects a phone (honouring the pin), serves its volume, and mounts it.
    func mount(pin: TransportPin) async throws -> MountedVolume
    /// Commits staged writes, unmounts, stops serving, releases the transport.
    /// Nil on success. Without `force`, a busy volume stays mounted and
    /// served and the reason is returned.
    func unmount(force: Bool) async -> String?
    /// The volume is already gone (Finder eject, system unmount): stop
    /// serving and release the transport.
    func release() async
    /// A phone is attached on some transport. A list, not a file operation.
    func phonePresent() async -> Bool
    /// The mounted phone still answers on its transport.
    func mountedPhoneReachable() async -> Bool
    /// The auto order prefers another transport that is online for the
    /// mounted phone (USB ADB over MTP).
    func betterTransportAvailable(than current: Transport) async -> Bool
    /// The volume at `path` is mounted right now (ours, any instance).
    func volumeIsMounted(_ path: String) async -> Bool
}

/// The one owner of pause, mount, eject, and reconnect. Menu, CLI, and
/// device events all call these methods; operations run one at a time.
public actor DriverController {
    public typealias Sleeper = @Sendable (Duration) async throws -> Void
    public typealias Observer = @Sendable (DriverStatus) -> Void

    /// Reconnect delays after a failed automatic mount; then wait for the
    /// next device event. No idle polling.
    public static let backoffSeconds = [1, 2, 5, 15, 30]

    private static let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "Driver")

    private let backend: any DriverBackend
    private let settingsURL: URL
    private let sleep: Sleeper
    private var observer: Observer?

    private var settings: DriverSettings
    private var state = ConnectionState()
    private var mounted: MountedVolume?
    private var message: String?
    private var working = false
    private var asleep = false
    private var retryTask: Task<Void, Never>?
    private var retryIn: Int?
    private var tail: Task<Void, Never>?

    /// Loads the persisted pause flag. An unreadable settings file starts
    /// paused: never reconnect mid-debug session because of a bad file.
    public init(
        backend: any DriverBackend,
        settingsURL: URL = DriverSettings.defaultURL,
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }
    ) {
        self.backend = backend
        self.settingsURL = settingsURL
        self.sleep = sleep
        do {
            settings = try DriverSettings.load(from: settingsURL)
        } catch {
            Self.logger.warning("driver: load settings: \(String(describing: error), privacy: .public); starting paused")
            settings = DriverSettings(paused: true)
            message = "Settings could not be read; paused until you resume"
        }
        if settings.paused { state.pause() }
    }

    public func setObserver(_ observer: Observer?) {
        self.observer = observer
        observer?(status())
    }

    public var currentSettings: DriverSettings { settings }

    public func status() -> DriverStatus {
        let mode: DriverStatus.Mode
        switch state.mode {
        case .active: mode = .active
        case .paused: mode = .paused
        case .ejected: mode = .ejected
        case .offline: mode = .offline
        case .failed: mode = .failed
        }
        return DriverStatus(
            mode: mode,
            working: working,
            transport: mounted?.transport,
            volumeName: mounted?.volumeName,
            mountPath: mounted?.path,
            message: message,
            retryInSeconds: retryIn
        )
    }

    public func handle(_ command: ControlCommand) async -> ControlReply {
        let error: String?
        switch command {
        case .status: error = nil
        case .mount: error = await mount()
        case .eject: error = await eject()
        case .pause: error = await pause()
        case .resume: error = await resume()
        }
        return ControlReply(status: status(), error: error)
    }

    // MARK: Commands

    /// Explicit Mount: clears an eject, never overrides pause.
    public func mount() async -> String? {
        await serialized { await $0.doMount(explicit: true) }
    }

    /// Menu/CLI Eject. A busy volume keeps serving and says why.
    public func eject() async -> String? {
        await serialized { await $0.doEject() }
    }

    /// The single pause path: persist first, stop retries, commit and
    /// unmount, release the transport.
    public func pause() async -> String? {
        await serialized { await $0.doPause() }
    }

    public func resume() async -> String? {
        await serialized { await $0.doResume() }
    }

    /// USB attach/detach, ADB device list change, launch, wake: look again.
    public func devicesChanged() async {
        await serialized { await $0.reconcile(attempt: 0) }
    }

    /// The system reports a volume unmounted. If it is ours and really gone
    /// (checked when this runs, after any queued pause/resume), Finder
    /// ejected it.
    public func volumeUnmounted(path: String) async {
        await serialized { await $0.doExternalUnmount(path: path) }
    }

    public func willSleep() async {
        await serialized { await $0.doSleep() }
    }

    public func didWake() async {
        await serialized { await $0.doWake() }
    }

    /// App exit: commit and unmount regardless of busy files.
    public func quit() async -> String? {
        await serialized { await $0.doQuit() }
    }

    // MARK: Serial execution

    @discardableResult
    private func serialized<T: Sendable>(_ body: @escaping @Sendable (isolated DriverController) async -> T) async -> T {
        let previous = tail
        let task = Task<T, Never> {
            await previous?.value
            return await self.run(body)
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private func run<T: Sendable>(_ body: @Sendable (isolated DriverController) async -> T) async -> T {
        working = true
        publish()
        let result = await body(self)
        working = false
        publish()
        return result
    }

    private func publish() {
        observer?(status())
    }

    // MARK: Operations (run serialized)

    private func doMount(explicit: Bool) async -> String? {
        if case .paused = state.mode {
            return "Paused. Resume first."
        }
        if mounted != nil { return nil }
        cancelRetry()
        if explicit {
            state.mount(device: nil)
        }
        return await attemptMount()
    }

    /// One mount attempt from offline/failed. A previous problem stays
    /// visible until this attempt succeeds or replaces it.
    private func attemptMount() async -> String? {
        do {
            let volume = try await backend.mount(pin: settings.pin)
            mounted = volume
            state.attach(volume.transport)
            message = nil
            Self.logger.info("driver: mounted \(volume.volumeName, privacy: .public) over \(volume.transport.rawValue, privacy: .public)")
            return nil
        } catch {
            let text = String(describing: error)
            message = text
            return text
        }
    }

    private func doEject() async -> String? {
        cancelRetry()
        guard mounted != nil else { return nil }
        if let problem = await backend.unmount(force: false) {
            message = "Still mounted: \(problem)"
            return message
        }
        mounted = nil
        state.eject()
        message = nil
        return nil
    }

    private func doPause() async -> String? {
        cancelRetry()
        if case .paused = state.mode, mounted == nil { return nil }
        settings.paused = true
        let saveProblem = persist()
        state.pause()
        var problem: String?
        if mounted != nil {
            problem = await backend.unmount(force: true)
            mounted = nil
        }
        message = problem.map { "Paused; unmount reported: \($0)" } ?? saveProblem
        return problem ?? saveProblem
    }

    private func doResume() async -> String? {
        guard case .paused = state.mode else { return nil }
        settings.paused = false
        if let problem = persist() {
            settings.paused = true
            message = problem
            return problem
        }
        state.resume(device: nil)
        message = nil
        return await reconcile(attempt: 0)
    }

    private func doExternalUnmount(path: String) async {
        guard let volume = mounted, volume.path == path, !(await backend.volumeIsMounted(path)) else { return }
        cancelRetry()
        await backend.release()
        mounted = nil
        state.eject()
        message = nil
        Self.logger.info("driver: volume unmounted outside the app; not remounting until replug or Mount")
    }

    private func doSleep() async {
        asleep = true
        cancelRetry()
        guard mounted != nil else { return }
        if let problem = await backend.unmount(force: true) {
            Self.logger.warning("driver: unmount before sleep: \(problem, privacy: .public)")
        }
        mounted = nil
        state.detach()
    }

    private func doWake() async {
        asleep = false
        _ = await reconcile(attempt: 0)
    }

    private func doQuit() async -> String? {
        cancelRetry()
        guard mounted != nil else { return nil }
        let problem = await backend.unmount(force: true)
        mounted = nil
        state.detach()
        return problem
    }

    /// Brings the mount in line with the phone and the pause/eject state.
    @discardableResult
    private func reconcile(attempt: Int) async -> String? {
        if attempt == 0 { cancelRetry() }
        retryIn = nil
        guard !asleep else { return nil }
        switch state.mode {
        case .paused:
            return nil
        case .active:
            guard mounted != nil else {
                state.detach()
                return await reconcile(attempt: attempt)
            }
            if await backend.mountedPhoneReachable() {
                return await switchToBetterTransport(attempt: attempt)
            }
            // Device gone: no zombie mount. Staged writes cannot reach it.
            if let problem = await backend.unmount(force: true) {
                Self.logger.warning("driver: unmount after disconnect: \(problem, privacy: .public)")
            }
            mounted = nil
            state.detach()
            message = "Phone disconnected"
            return await reconcile(attempt: attempt)
        case .ejected:
            if !(await backend.phonePresent()) { state.detach() }
            return nil
        case .offline, .failed:
            guard await backend.phonePresent() else { return nil }
            let problem = await attemptMount()
            if problem != nil { scheduleRetry(after: attempt) }
            return problem
        }
    }

    /// USB debugging came on while the phone is mounted over MTP: an open
    /// MTP session can disturb debugging, and the auto order prefers ADB.
    /// Switch only after a clean unmount; a busy volume keeps serving.
    private func switchToBetterTransport(attempt: Int) async -> String? {
        guard settings.pin == .automatic,
              let current = mounted?.transport,
              await backend.betterTransportAvailable(than: current) else {
            return nil
        }
        if let problem = await backend.unmount(force: false) {
            message = "USB debugging is on; switching to ADB once the volume is not in use (\(problem))"
            return nil
        }
        Self.logger.info("driver: switching from \(current.rawValue, privacy: .public) to a preferred transport")
        mounted = nil
        state.detach()
        return await reconcile(attempt: attempt)
    }

    private func scheduleRetry(after attempt: Int) {
        guard attempt < Self.backoffSeconds.count else {
            retryIn = nil
            return
        }
        let delay = Self.backoffSeconds[attempt]
        retryIn = delay
        let sleep = sleep
        retryTask = Task { [weak self] in
            do {
                try await sleep(.seconds(delay))
            } catch {
                return
            }
            guard let self else { return }
            await self.retry(attempt: attempt + 1)
        }
    }

    private func retry(attempt: Int) async {
        guard !Task.isCancelled else { return }
        await serialized { await $0.reconcile(attempt: attempt) }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
        retryIn = nil
    }

    private func persist() -> String? {
        do {
            try settings.save(to: settingsURL)
            return nil
        } catch {
            Self.logger.error("driver: save settings: \(String(describing: error), privacy: .public)")
            return "Could not save settings: \(error.localizedDescription)"
        }
    }

    /// Clipboard opt-in and transport pin share the settings file.
    public func update(_ change: @Sendable (inout DriverSettings) -> Void) -> String? {
        var next = settings
        change(&next)
        next.paused = settings.paused
        let previous = settings
        settings = next
        if let problem = persist() {
            settings = previous
            return problem
        }
        publish()
        return nil
    }
}
