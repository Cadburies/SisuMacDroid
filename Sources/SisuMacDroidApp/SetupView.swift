import AppKit
import SisuMacDroidCore
import SwiftUI

/// First-run guide and later reference: every step shows its live state, so
/// the user never needs the source to know what is missing.
@MainActor
struct SetupView: View {
    static let windowID = "setup"
    let model: AppModel
    @State private var pairAddress = ""
    @State private var pairCode = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Set up SisuMacDroid")
                    .font(.title)
                Text("Your phone's shared storage appears in Finder as a normal disk. Work through these steps once; each shows whether it is done.")
                    .foregroundStyle(.secondary)

                step(1, "Allow the file system extension", done: model.extensionEnabled) {
                    Text("macOS asks you to allow the extension that shows the phone in Finder. Open System Settings → General → Login Items & Extensions → File System Extensions and turn on SisuMacDroid.")
                    HStack {
                        Button("Open System Settings") { model.openExtensionSettings() }
                        Button("Check Again") { model.refreshExtensionState() }
                    }
                }

                step(2, "Connect the phone over USB", done: model.status.mode == .active ? true : nil) {
                    Text("Best: USB debugging. On the phone, open Settings → About phone → Software information and tap Build number seven times. Then open Settings → Developer options and turn on USB debugging. Plug the phone in, unlock it, and tap Allow on “Allow USB debugging?”. Tick “Always allow from this computer” so it does not ask again.")
                    Text("Without USB debugging: plug in, unlock, and choose File transfer in the USB notification. This is slower, and some apps (see below) can block it.")
                    statusLine
                }

                step(3, "Optional: pair over Wi-Fi", done: model.status.transport == .wifiADB ? true : nil) {
                    Text("Needs Android 11 or later, with the Mac and phone on the same network. On the phone, open Developer options → Wireless debugging, turn it on, and tap “Pair device with pairing code”. Keep that dialog open and type its six-digit code here. SisuMacDroid finds the phone by itself; type the IP address & port only if it cannot.")
                    HStack {
                        TextField("IP address & port (optional)", text: $pairAddress)
                            .frame(width: 200)
                        TextField("Code", text: $pairCode)
                            .frame(width: 90)
                        Button("Pair") { model.pairWireless(address: pairAddress, code: pairCode) }
                            .disabled(model.pairing || pairCode.count != 6)
                    }
                    if let result = model.pairResult {
                        Text(result).foregroundStyle(.secondary)
                    }
                    Text("Once paired, adb reconnects to the phone whenever Wireless debugging is on. SisuMacDroid uses Wi-Fi only when the phone is not plugged in with USB debugging.")
                        .foregroundStyle(.secondary)
                }

                step(4, "Optional: send your Mac clipboard to the phone", done: model.clipboardState == .ready ? true : nil) {
                    Text("Text you copy on the Mac can go to the phone's clipboard. This needs USB debugging or Wi-Fi debugging and a small companion app on the phone. Nothing goes over the internet, and nothing is sent back from the phone.")
                    Toggle("Send Mac clipboard to phone", isOn: Binding(
                        get: { model.clipboardState != .off },
                        set: { model.setClipboardSync($0) }
                    ))
                    if model.clipboardState != .off {
                        Text(model.clipboardState.text).foregroundStyle(.secondary)
                    }
                    if model.clipboardState == .notInstalled {
                        Button("Install Clipboard Companion…") { model.installCompanion() }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Good to know").font(.headline)
                    note("Deleting is permanent.", "Android has no Trash. When you delete a file on the phone, Finder removes it right away, and you cannot undo it.")
                    note("Pause", "Pause stops all phone work and ejects the disk. It stays paused, even after a restart, until you choose Resume. It never stops adb or Android Studio.")
                    note("Read-only disk", "If the phone refuses changes (some storage cards, or File transfer mode on some phones), the disk mounts read-only. You can copy files off it, but not onto it.")
                    note("Locked phone", "In File transfer mode, the phone hides its storage while it is locked. Unlock it and the disk appears.")
                    note("Another app has the phone", "Android File Transfer, Image Capture, Photos, and similar apps can take the phone's File transfer connection. Quit that app; the menu names it when it can.")
                }

                HStack {
                    Spacer()
                    Button("Done") { model.finishSetup() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
        }
        .frame(minWidth: 560, idealWidth: 600, minHeight: 520, idealHeight: 720)
        .onAppear { model.refreshExtensionState() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshExtensionState()
        }
    }

    private var statusLine: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Now: \(model.status.summary)").bold()
            if let message = model.status.message {
                Text(message).foregroundStyle(.secondary)
            }
        }
    }

    private func step(_ number: Int, _ title: String, done: Bool?, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: done == true ? "checkmark.circle.fill" : (done == false ? "exclamationmark.circle.fill" : "\(number).circle"))
                    .foregroundStyle(done == true ? .green : (done == false ? .orange : .secondary))
                Text(title).font(.headline)
            }
            content()
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ title: String, _ text: String) -> some View {
        Text("\(Text(title).bold()) \(text)")
            .fixedSize(horizontal: false, vertical: true)
    }
}
