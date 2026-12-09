import AppKit
import SisuMacDroidCore
import SwiftUI

@main
struct SisuMacDroidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model)
        } label: {
            Image(systemName: delegate.model.status.symbolName)
        }
        Window("SisuMacDroid Setup", id: SetupView.windowID) {
            SetupView(model: delegate.model)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(delegate.model.setupSeen ? .suppressed : .presented)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var termination: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SIGTERM (a harness, logout) quits like the menu does.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termination = source
        if !model.start() {
            exit(0)
        }
    }

    /// Commit and unmount before exit; a mounted volume backed by nothing is
    /// a bug. The main thread must keep running meanwhile: Disk Arbitration
    /// asks this process to approve the unmount on it (blocking it cost
    /// ~10 s per unmount). AppKit's terminate-later loop runs the run loop in
    /// modal-panel mode, where main-actor tasks do not run, so the reply is
    /// scheduled on the run loop directly.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = model
        let shutdown = model.beginShutDown()
        Task.detached {
            let line = await shutdown()
            RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                print(line)
                fflush(stdout)
                MainActor.assumeIsolated { sender.reply(toApplicationShouldTerminate: true) }
            }
        }
        return .terminateLater
    }
}

@MainActor
struct MenuContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let status = model.status
        Text(status.summary)
        if let path = status.mountPath {
            Text(path)
        }
        if let message = status.message {
            Text(message)
        }
        if let notice = model.notice, notice != status.message {
            Text(notice)
        }
        if status.working {
            Text("Working…")
        }
        Divider()
        if status.mode == .active {
            Button("Open in Finder") { model.openVolume() }
            Button("Eject") { model.eject() }
                .disabled(status.working)
        } else if status.mode != .paused {
            Button("Mount") { model.mount() }
                .disabled(status.working)
        }
        if status.mode == .paused {
            Button("Resume") { model.resume() }
        } else {
            Button("Pause") { model.pause() }
        }
        Divider()
        Toggle("Send Mac Clipboard to Phone", isOn: Binding(
            get: { model.clipboardState != .off },
            set: { model.setClipboardSync($0) }
        ))
        if model.clipboardState != .off {
            Text(model.clipboardState.text)
        }
        if model.clipboardState == .notInstalled {
            Button("Install Clipboard Companion…") { model.installCompanion() }
        }
        Divider()
        Toggle("Launch at Login", isOn: Binding(
            get: { model.launchAtLogin },
            set: { model.setLaunchAtLogin($0) }
        ))
        Button("Setup Guide…") {
            openWindow(id: SetupView.windowID)
            NSApp.activate()
        }
        Button("File System Extensions…") { model.openExtensionSettings() }
        Divider()
        Button("Quit SisuMacDroid") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

extension DriverStatus {
    var symbolName: String {
        switch mode {
        case .active: return "externaldrive.fill.badge.checkmark"
        case .paused: return "pause.circle"
        case .ejected, .offline: return "externaldrive"
        case .failed: return "exclamationmark.triangle"
        }
    }
}
