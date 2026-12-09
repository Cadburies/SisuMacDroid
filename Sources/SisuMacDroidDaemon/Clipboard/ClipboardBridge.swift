import Foundation
import os

public enum ClipboardError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The phone is not reachable over ADB (MTP only, or no phone).
    case needsADB
    case notInstalled
    /// The companion answered with an error code, or did not answer.
    case unavailable(String)

    public var description: String {
        switch self {
        case .needsADB: return "Clipboard needs USB debugging or Wi-Fi debugging"
        case .notInstalled: return "The clipboard companion is not installed on the phone"
        case .unavailable(let reason): return "Clipboard unavailable: \(reason)"
        }
    }
}

/// Wire format shared with `companion/src/.../ClipFrame.java`.
public enum ClipboardWire {
    public static let magic = Data("SMDC".utf8)
    public static let version: UInt8 = 1
    /// Larger text is cut at a character boundary and reported as truncated.
    public static let maxBytes = 1 << 20

    /// The frame plus whether the text was cut to fit.
    public static func frame(_ text: String) -> (Data, truncated: Bool) {
        var body = Data(text.utf8)
        var truncated = false
        if body.count > maxBytes {
            truncated = true
            var cut = maxBytes
            // Back up to the start of a UTF-8 sequence.
            while cut > 0, body[cut] & 0xC0 == 0x80 { cut -= 1 }
            body = body.prefix(cut)
        }
        var frame = magic
        frame.append(version)
        let length = UInt32(body.count).bigEndian
        withUnsafeBytes(of: length) { frame.append(contentsOf: $0) }
        frame.append(body)
        return (frame, truncated)
    }

    /// Nil for "OK", the error code for "ERR <code>".
    public static func parseReply(_ data: Data) -> String?? {
        guard let line = String(data: data, encoding: .ascii)?
            .split(separator: "\n", omittingEmptySubsequences: false).first else { return .none }
        if line == "OK" { return .some(nil) }
        if line.hasPrefix("ERR ") { return .some(String(line.dropFirst(4))) }
        return .none
    }
}

/// Mac → Android text through the companion. Every device step is a fixed
/// command or the `localabstract:` service; clipboard text travels only in
/// the frame and is never logged.
public final class ClipboardBridge: @unchecked Sendable {
    public static let package = "com.frikolivier.sisumacdroid.companion"
    static let component = "\(package)/.ClipboardService"
    static let socketService = "localabstract:sisumacdroid-clipboard"

    private static let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "Clipboard")
    private let client: ADBHostClient
    private let serial: String
    private let lock = NSLock()
    private var started = false

    public init(client: ADBHostClient, serial: String) {
        self.client = client
        self.serial = serial
    }

    public func isInstalled() throws -> Bool {
        let result = try client.runShellV2(serial: serial, command: "pm path \(Self.package)", stdin: Data())
        return result.exitCode == 0 && String(decoding: result.stdout, as: UTF8.self).hasPrefix("package:")
    }

    /// Streams the APK to `cmd package install` on stdin; nothing is written
    /// to the phone's file system outside the package manager. Call only
    /// after the user confirmed installing `package`.
    public func install(apk: URL) throws {
        let bytes = try Data(contentsOf: apk)
        let installer = ADBHostClient(endpoint: client.endpoint, operationTimeout: 120)
        let result = try installer.runShellV2(
            serial: serial,
            command: "cmd package install -r -S \(bytes.count)",
            stdin: bytes
        )
        let output = String(decoding: result.stdout, as: UTF8.self) + result.stderrText
        guard result.exitCode == 0, output.contains("Success") else {
            throw ClipboardError.unavailable("install failed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// Starts the companion's foreground service (idempotent on the phone).
    public func start() throws {
        let result = try client.runShellV2(serial: serial, command: "am start-foreground-service -n \(Self.component)", stdin: Data())
        guard result.exitCode == 0 else {
            throw ClipboardError.unavailable("companion did not start: \(result.stderrText)")
        }
        lock.withLock { started = true }
    }

    /// Stops the service this bridge started (the package stays installed).
    public func stop() {
        guard lock.withLock({ started }) else { return }
        _ = try? client.runShellV2(serial: serial, command: "am stop-service -n \(Self.component)", stdin: Data())
        lock.withLock { started = false }
    }

    /// Sends `text`; true when it had to be truncated. Starts the companion
    /// once if its socket is not up yet; no retry loop beyond that.
    @discardableResult
    public func send(_ text: String) throws -> Bool {
        let (frame, truncated) = ClipboardWire.frame(text)
        do {
            try deliver(frame)
        } catch ClipboardError.unavailable(let reason) where reason == Self.notListening {
            // Start once, then give the service up to ~3 s to bind its socket.
            try start()
            var attempts = 0
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                attempts += 1
                do {
                    try deliver(frame)
                    break
                } catch ClipboardError.unavailable(let reason) where reason == Self.notListening && attempts < 6 {
                    continue
                }
            }
        }
        return truncated
    }

    static let notListening = "companion not listening"

    private func deliver(_ frame: Data) throws {
        let socket: ADBSocket
        do {
            socket = try client.openDeviceService(serial: serial, service: Self.socketService)
        } catch ADBError.serverFailure {
            // adbd refuses `localabstract:` when nothing listens on the name.
            throw ClipboardError.unavailable(Self.notListening)
        }
        defer { socket.close() }
        do {
            try socket.write(frame)
            var reply = Data()
            while reply.count < 64, !reply.contains(0x0A), let chunk = try socket.readSome(max: 64) {
                reply.append(chunk)
            }
            switch ClipboardWire.parseReply(reply) {
            case .some(nil):
                return
            case .some(let code?):
                // An older companion: offer the bundled one (install -r).
                if code == "bad-version" { throw ClipboardError.notInstalled }
                Self.logger.warning("clipboard: companion refused: \(code, privacy: .public)")
                throw ClipboardError.unavailable(code == "clipboard-refused" ? "Android refused the clipboard change" : code)
            case .none:
                throw ClipboardError.unavailable(reply.isEmpty ? Self.notListening : "unreadable reply")
            }
        } catch let error as ADBSocketError {
            throw ClipboardError.unavailable("link failed: \(ADBError(error))")
        }
    }
}
