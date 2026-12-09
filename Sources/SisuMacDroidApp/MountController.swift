import SisuMacDroidCore
import SisuMacDroidDaemon
import Foundation
import FSKit
import os

/// One mounted phone: the transport, the volume service, its loopback
/// endpoint, and the resource file FSKit mounted.
final class MountSession: @unchecked Sendable {
    let phone: ConnectedPhone
    let service: VolumeService
    let server: VolumeServer
    let configurationURL: URL
    var mountURL: URL?

    init(phone: ConnectedPhone, service: VolumeService, server: VolumeServer, configurationURL: URL) {
        self.phone = phone
        self.service = service
        self.server = server
        self.configurationURL = configurationURL
    }

    /// Commits staged writes, unmounts, then stops serving and releases the
    /// transport. If the volume is busy, `force` (app exit, where nothing can
    /// keep serving) unmounts anyway after the commit; otherwise the failure
    /// is returned and the volume keeps working.
    func tearDown(force: Bool) -> String? {
        if mountURL != nil, case .failure(_, let message) = service.handle(.synchronize, payload: Data()).0 {
            guard force else { return "pending writes could not be saved to the phone: \(message)" }
        }
        if let mountURL, let problem = Self.unmount(mountURL, force: false) {
            guard force else { return problem }
            if let forced = Self.unmount(mountURL, force: true) {
                return forced
            }
        }
        release()
        return nil
    }

    /// The volume is already gone (Finder eject, forced unmount): stop
    /// serving and release the transport. Idempotent.
    func release() {
        server.stop()
        phone.release()
        try? FileManager.default.removeItem(at: configurationURL)
    }

    static func forceUnmount(_ path: String) -> String? {
        unmount(URL(fileURLWithPath: path), force: true)
    }

    private static func unmount(_ url: URL, force: Bool) -> String? {
        if Darwin.unmount(url.path, force ? MNT_FORCE : 0) == 0 { return nil }
        let failure = errno
        if failure == EBUSY {
            return Self.inUse
        }
        guard failure == EPERM || failure == EACCES else {
            return "unmount failed: \(String(cString: strerror(failure)))"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = force ? ["unmount", "force", url.path] : ["unmount", url.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return "diskutil failed to start: \(error.localizedDescription)"
        }
        guard process.terminationStatus == 0 else {
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // diskutil reports a busy volume as a plain failure.
            return force ? text : "\(Self.inUse) (\(text))"
        }
        return nil
    }

    private static let inUse = "the volume is in use; close files, Finder windows, and Terminal sessions on it, then eject again"
}

enum MountController {
    static let extensionBundleID = "com.frikolivier.SisuMacDroid.FSKitExtension"
    private static let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "Mount")

    /// Connects the phone and starts serving its volume. Blocking; call off
    /// the main thread.
    static func prepare(pin: TransportPin = .automatic) throws -> (MountSession, MountConfiguration) {
        let phone = try PhoneConnector.connect(mtpSidecar: sidecarURL, pin: pin)
        do {
            let service = try VolumeService(
                store: phone.store,
                volumeName: phone.volumeName,
                spoolDirectory: try directory("Caches", "spool", phone.volumeID.uuidString)
            )
            let token = randomToken()
            let server = VolumeServer(token: token, handler: service)
            let port = try server.start()
            let configuration = MountConfiguration(
                port: port,
                token: token,
                volumeName: phone.volumeName,
                volumeID: phone.volumeID
            )
            let url = try mountsDirectory()
                .appendingPathComponent("\(phone.volumeID.uuidString).json")
            try configuration.write(to: url)
            logger.info("mount: serving \(phone.volumeName, privacy: .public) over \(phone.transport.rawValue, privacy: .public)")
            return (MountSession(phone: phone, service: service, server: server, configurationURL: url), configuration)
        } catch {
            phone.release()
            throw error
        }
    }

    @available(macOS 27.0, *)
    static func mount(_ session: MountSession) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let resource = FSPathURLResource(url: session.configurationURL, writable: false)
            FSClient.shared.mountSingleVolume(resource: resource, bundleID: extensionBundleID, options: []) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileWriteUnknown))
                }
            }
        }
    }

    /// The release sidecar bundled at build time (`Contents/Helpers`).
    static var sidecarURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sisumacdroid-mtp")
    }

    private static func directory(_ base: String, _ components: String...) throws -> URL {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/\(base)/SisuMacDroid", isDirectory: true)
        let url = components.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    /// The sandboxed extension can read only its own container and the app
    /// group's, so mount configurations live in the group container.
    private static func mountsDirectory() throws -> URL {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let url = group.appendingPathComponent("mounts", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    /// Our volumes mounted right now, by mount point.
    static func ourMounts() -> [String] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        return (0..<Int(count)).compactMap { index in
            var entry = buffer[index]
            let type = withUnsafeBytes(of: &entry.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard type == fileSystemType else { return nil }
            return withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    /// `FSShortName` of the extension.
    static let fileSystemType = "sisumacdroid"

    private static let appGroup = "D6WY6A2237.com.frikolivier.SisuMacDroid"

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            fatalError("SecRandomCopyBytes failed")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
