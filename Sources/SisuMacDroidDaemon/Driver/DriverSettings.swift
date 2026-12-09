import Foundation
import SisuMacDroidCore

/// Small persisted daemon state: one pause flag per machine, the transport
/// pin, and the clipboard opt-in. Written atomically, 0600.
public struct DriverSettings: Codable, Equatable, Sendable {
    public var paused: Bool
    public var pin: TransportPin
    public var clipboardEnabled: Bool

    public init(paused: Bool = false, pin: TransportPin = .automatic, clipboardEnabled: Bool = false) {
        self.paused = paused
        self.pin = pin
        self.clipboardEnabled = clipboardEnabled
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SisuMacDroid/settings.json")
    }

    /// Missing file → defaults. An unreadable file is reported, and the
    /// caller decides; it is never silently replaced by "not paused".
    public static func load(from url: URL = defaultURL) throws -> DriverSettings {
        guard FileManager.default.fileExists(atPath: url.path) else { return DriverSettings() }
        return try JSONDecoder().decode(DriverSettings.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL = defaultURL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: try JSONEncoder().encode(self),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
