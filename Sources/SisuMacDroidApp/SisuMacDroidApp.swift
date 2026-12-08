import AppKit
import SwiftUI

@main
struct SisuMacDroidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            ContentView(model: delegate.model)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var termination: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SIGTERM (e.g. from a test harness) unmounts like Quit does.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termination = source

        if ProcessInfo.processInfo.environment["SISUMACDROID_AUTOMOUNT"] == "1" {
            Task { await model.mountPhone() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.tearDownForExit(model.currentSession)
    }
}

@MainActor
struct ContentView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SisuMacDroid")
                .font(.title2)
            Text(model.status)
                .textSelection(.enabled)
            if let mountPath = model.mountPath {
                Text(mountPath.path)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
            HStack {
                Button("Mount phone") { Task { await model.mountPhone() } }
                    .disabled(model.isMounted || model.busy)
                Button("Unmount") { Task { await model.unmount() } }
                    .disabled(!model.isMounted || model.busy)
                Button("File System Extensions…") { model.openExtensionSettings() }
            }
        }
        .padding()
        .frame(minWidth: 520, minHeight: 180)
    }
}
