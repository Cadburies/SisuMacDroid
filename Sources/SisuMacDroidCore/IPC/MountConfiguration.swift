import Foundation

/// What the app hands the FS extension through the mount resource file: how
/// to reach this mount's daemon endpoint and what to call the volume. The file
/// is private to the user (0600); the token authenticates the extension.
public struct MountConfiguration: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var port: UInt16
    public var token: String
    public var volumeName: String
    /// Stable per phone for the life of the install.
    public var volumeID: UUID

    public init(port: UInt16, token: String, volumeName: String, volumeID: UUID) {
        self.version = Self.currentVersion
        self.port = port
        self.token = token
        self.volumeName = volumeName
        self.volumeID = volumeID
    }

    public static func load(from url: URL) throws -> MountConfiguration {
        let configuration = try JSONDecoder().decode(MountConfiguration.self, from: Data(contentsOf: url))
        guard configuration.version == currentVersion else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return configuration
    }

    public func write(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
