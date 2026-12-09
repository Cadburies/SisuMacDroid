import Foundation
import SisuMacDroidCore

public struct ADBRetryPolicy: Equatable, Sendable {
    public let maxAttempts: Int
    public let delay: TimeInterval

    public init(maxAttempts: Int = 3, delay: TimeInterval = 0.1) {
        self.maxAttempts = max(1, maxAttempts)
        self.delay = max(0, delay)
    }

    public static let `default` = ADBRetryPolicy()
    public static let none = ADBRetryPolicy(maxAttempts: 1, delay: 0)
}

public enum ADBTransportError: Error, Equatable, Sendable, CustomStringConvertible {
    case noDevice
    case multipleDevices([String])
    case deviceNotFound(String)
    case deviceUnauthorized(String)
    case deviceUnavailable(String, String)
    case serverUnavailable(String)
    case outsideRoot(String)
    case pathTooLong(Int)
    case notFound(String)
    case notDirectory(String)
    case permissionDenied(String)
    case isDirectory(String)
    case exists(String)
    case notEmpty(String)
    case noSpace(String)
    case readOnly(String)
    case localFile(String)
    case deviceFailure(String)
    case protocolFailure(String)
    case transport(ADBError)

    public var description: String {
        switch self {
        case .noDevice:
            return "no Android device is connected or authorized"
        case .multipleDevices(let serials):
            return "multiple devices are online; choose one: \(serials.joined(separator: ", "))"
        case .deviceNotFound(let serial):
            return "device \(serial) was not found"
        case .deviceUnauthorized(let serial):
            return "device \(serial) is unauthorized; accept the USB debugging prompt"
        case .deviceUnavailable(let serial, let state):
            return "device \(serial) is \(state)"
        case .serverUnavailable(let message):
            return "ADB server unavailable: \(message)"
        case .outsideRoot(let path):
            return "path is outside the mounted shared storage: \(path)"
        case .pathTooLong(let count):
            return "device path is too long: \(count) bytes"
        case .notFound(let path):
            return "not found on device: \(path)"
        case .notDirectory(let path):
            return "not a directory on device: \(path)"
        case .permissionDenied(let message):
            return "permission denied on device: \(message)"
        case .isDirectory(let path):
            return "is a directory on device: \(path)"
        case .exists(let path):
            return "already exists on device: \(path)"
        case .notEmpty(let path):
            return "directory not empty on device: \(path)"
        case .noSpace(let message):
            return "device storage is full: \(message)"
        case .readOnly(let message):
            return "device storage is read-only: \(message)"
        case .localFile(let message):
            return "cannot read the local file: \(message)"
        case .deviceFailure(let message):
            return "device reported a failure: \(message)"
        case .protocolFailure(let message):
            return "ADB sync protocol failure: \(message)"
        case .transport(let error):
            return "ADB transport failed: \(error.description)"
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .serverUnavailable:
            return true
        case .transport(.serverUnavailable),
             .transport(.connection),
             .transport(.timeout),
             .transport(.closed):
            return true
        default:
            return false
        }
    }
}

public struct ADBRemoteEntry: Equatable, Sendable {
    public let nameBytes: Data
    public let name: String
    public let mode: UInt32
    public let size: UInt32
    public let modified: Date

    public var isDirectory: Bool { (mode & 0o170000) == 0o040000 }
    public var isSymlink: Bool { (mode & 0o170000) == 0o120000 }

    public init(
        nameBytes: Data,
        name: String,
        mode: UInt32,
        size: UInt32,
        modified: Date
    ) {
        self.nameBytes = nameBytes
        self.name = name
        self.mode = mode
        self.size = size
        self.modified = modified
    }
}

/// Shared-storage access over the ADB sync protocol (list, read, stat, push)
/// and fixed shell v2 templates (mkdir, rm, rmdir, mv, ranged dd). Every
/// operation opens a fresh device transport; no whole file is buffered in
/// memory. Paths reach the device only through sync path fields or as
/// NUL-terminated stdin to `xargs -0`, never inside a shell command string.
public struct ADBFileTransport: Sendable {
    public let client: ADBHostClient
    public let device: ADBDevice
    public let transport: Transport
    public let root: DevicePath
    public let retry: ADBRetryPolicy

    public static func connect(
        server: ADBServerConnector = ADBServerConnector(),
        serial: String? = nil,
        root: String = "/sdcard",
        retry: ADBRetryPolicy = .default
    ) throws -> ADBFileTransport {
        let client: ADBHostClient
        do {
            client = try server.connect()
        } catch let error as ADBError {
            throw ADBTransportError.serverUnavailable(error.description)
        } catch let error as ADBServerStartError {
            throw ADBTransportError.serverUnavailable(error.description)
        } catch {
            throw ADBTransportError.serverUnavailable(String(describing: error))
        }

        return try open(
            client: client,
            serial: serial,
            root: root,
            retry: retry
        )
    }

    public static func open(
        client: ADBHostClient,
        serial: String? = nil,
        root: String = "/sdcard",
        retry: ADBRetryPolicy = .default
    ) throws -> ADBFileTransport {
        let pathRoot = try DevicePath(root: root)
        let devices = try Self.retrying(
            policy: retry,
            operation: { try client.devices() },
            map: { Self.map($0) }
        )

        let selected: ADBDevice
        if let serial {
            guard let match = devices.first(where: { $0.serial == serial }) else {
                throw ADBTransportError.deviceNotFound(serial)
            }
            selected = match
        } else {
            let online = devices.filter(\.isOnline)
            // One phone over USB and Wi-Fi lists twice: USB wins (auto
            // order), and a lone wireless entry is used only without USB.
            let usb = online.filter { !$0.isWireless }
            if online.count == 1 {
                selected = online[0]
            } else if usb.count == 1 {
                selected = usb[0]
            } else if online.count > 1 {
                throw ADBTransportError.multipleDevices(online.map(\.serial))
            } else if let unauthorized = devices.first(where: \.isUnauthorized) {
                throw ADBTransportError.deviceUnauthorized(unauthorized.serial)
            } else if let offline = devices.first {
                throw ADBTransportError.deviceUnavailable(offline.serial, offline.state)
            } else {
                throw ADBTransportError.noDevice
            }
        }

        if selected.isUnauthorized {
            throw ADBTransportError.deviceUnauthorized(selected.serial)
        }
        guard selected.isOnline else {
            throw ADBTransportError.deviceUnavailable(selected.serial, selected.state)
        }

        return ADBFileTransport(
            client: client,
            device: selected,
            transport: selected.isWireless ? .wifiADB : .usbADB,
            root: pathRoot,
            retry: retry
        )
    }

    public init(
        client: ADBHostClient,
        device: ADBDevice,
        transport: Transport,
        root: DevicePath,
        retry: ADBRetryPolicy = .default
    ) {
        self.client = client
        self.device = device
        self.transport = transport
        self.root = root
        self.retry = retry
    }

    public func list(_ path: DevicePath) throws -> [ADBRemoteEntry] {
        try validateRoot(path)
        return try retryingTransport(
            policy: retry,
            operation: { try listOnce(path) }
        )
    }

    /// Streams a file in bounded chunks. If the first attempt fails before any
    /// chunk is delivered, it is retried; after delivery the caller owns the
    /// partial bytes, so a retry would duplicate them.
    @discardableResult
    public func read(
        _ path: DevicePath,
        onChunk: (Data) throws -> Bool
    ) throws -> Int {
        try validateRoot(path)

        var delivered = false
        var attempt = 0
        while true {
            do {
                return try readOnce(path) { chunk in
                    delivered = true
                    return try onChunk(chunk)
                }
            } catch let error as ADBTransportError {
                guard error.isRetryable,
                      !delivered,
                      attempt + 1 < retry.maxAttempts else {
                    throw error
                }
                attempt += 1
                if retry.delay > 0 {
                    Thread.sleep(forTimeInterval: retry.delay)
                }
            }
        }
    }

    private func listOnce(_ path: DevicePath) throws -> [ADBRemoteEntry] {
        let socket = try openSyncSocket()
        defer { socket.close() }

        do {
            try writeSyncRequest("LIST", path: path, to: socket)
            var entries: [ADBRemoteEntry] = []
            var sawEntry = false

            while true {
                let header = try socket.readExactly(8)
                let id = String(decoding: header.prefix(4), as: UTF8.self)
                let word = uint32LE(header, at: 4)

                switch id {
                case "DONE":
                    // adbd sends LIST's DONE as a full 20-byte dent record
                    // (id + mode + size + mtime + namelen). Drain the tail or
                    // the next request on this socket reads stale zeros.
                    _ = try socket.readExactly(12)
                    // A real directory always yields `.`; only a listing with
                    // no records at all needs STAT to tell missing from file.
                    if !sawEntry {
                        let mode = try statMode(path, socket: socket)
                        switch mode & 0o170000 {
                        case 0:
                            throw ADBTransportError.notFound(path.string)
                        case 0o040000, 0o120000:
                            break
                        default:
                            throw ADBTransportError.notDirectory(path.string)
                        }
                    }
                    return entries.sorted {
                        $0.nameBytes.lexicographicallyPrecedes($1.nameBytes)
                    }

                case "DENT":
                    let rest = try socket.readExactly(12)
                    let size = uint32LE(rest, at: 0)
                    let modified = uint32LE(rest, at: 4)
                    let nameLength = uint32LE(rest, at: 8)
                    guard nameLength > 0, nameLength <= 4096 else {
                        throw ADBTransportError.protocolFailure(
                            "invalid filename length \(nameLength)"
                        )
                    }
                    let nameBytes = try socket.readExactly(Int(nameLength))
                    sawEntry = true
                    if nameBytes == Data([0x2e]) || nameBytes == Data([0x2e, 0x2e]) {
                        continue
                    }
                    guard let name = String(data: nameBytes, encoding: .utf8),
                          !name.contains("\0") else {
                        throw ADBTransportError.protocolFailure(
                            "non-UTF-8 or NUL filename in \(path.string)"
                        )
                    }
                    entries.append(
                        ADBRemoteEntry(
                            nameBytes: nameBytes,
                            name: name,
                            mode: word,
                            size: size,
                            modified: Date(timeIntervalSince1970: TimeInterval(modified))
                        )
                    )

                case "FAIL":
                    let message = try readFailureMessage(length: word, socket: socket)
                    throw syncFailure(message, path: path)

                default:
                    throw ADBTransportError.protocolFailure(
                        "unexpected LIST response \(id)"
                    )
                }
            }
        } catch let error as ADBSocketError {
            throw ADBTransportError.transport(ADBError(error))
        }
    }

    private func readOnce(
        _ path: DevicePath,
        onChunk: (Data) throws -> Bool
    ) throws -> Int {
        let socket = try openSyncSocket()
        defer { socket.close() }

        do {
            try writeSyncRequest("RECV", path: path, to: socket)
            var total = 0

            while true {
                let header = try socket.readExactly(8)
                let id = String(decoding: header.prefix(4), as: UTF8.self)
                let size = uint32LE(header, at: 4)

                switch id {
                case "DONE":
                    return total

                case "DATA":
                    guard size > 0, size <= 1024 * 1024 else {
                        throw ADBTransportError.protocolFailure(
                            "invalid data chunk size \(size)"
                        )
                    }
                    let chunk = try socket.readExactly(Int(size))
                    total += chunk.count
                    guard try onChunk(chunk) else { return total }

                case "FAIL":
                    let message = try readFailureMessage(length: size, socket: socket)
                    throw syncFailure(message, path: path)

                default:
                    throw ADBTransportError.protocolFailure(
                        "unexpected RECV response \(id)"
                    )
                }
            }
        } catch let error as ADBSocketError {
            throw ADBTransportError.transport(ADBError(error))
        }
    }

    private func openSyncSocket() throws -> ADBSocket {
        do {
            return try client.openSyncSocket(serial: device.serial)
        } catch let error as ADBError {
            throw ADBFileTransport.map(error)
        }
    }

    private func writeSyncRequest(
        _ id: String,
        path: DevicePath,
        to socket: ADBSocket
    ) throws {
        let pathBytes = Data(path.string.utf8)
        guard pathBytes.count <= 1024 else {
            throw ADBTransportError.pathTooLong(pathBytes.count)
        }
        guard id.utf8.count == 4 else {
            throw ADBTransportError.protocolFailure("invalid sync command \(id)")
        }

        var packet = Data(id.utf8)
        appendUInt32LE(UInt32(pathBytes.count), to: &packet)
        packet.append(pathBytes)
        try socket.write(packet)
    }

    /// v1 STAT carries no error: a missing path comes back as mode 0.
    private func statMode(_ path: DevicePath, socket: ADBSocket) throws -> UInt32 {
        try statRecord(path, socket: socket).mode
    }

    private func statRecord(
        _ path: DevicePath,
        socket: ADBSocket
    ) throws -> (mode: UInt32, size: UInt32, mtime: UInt32) {
        try writeSyncRequest("STAT", path: path, to: socket)
        let header = try socket.readExactly(8)
        let id = String(decoding: header.prefix(4), as: UTF8.self)
        let word = uint32LE(header, at: 4)

        if id == "FAIL" {
            let message = try readFailureMessage(length: word, socket: socket)
            throw syncFailure(message, path: path)
        }
        guard id == "STAT" else {
            throw ADBTransportError.protocolFailure("unexpected STAT response \(id)")
        }

        let tail = try socket.readExactly(8)
        return (word, uint32LE(tail, at: 0), uint32LE(tail, at: 4))
    }

    private func readFailureMessage(length: UInt32, socket: ADBSocket) throws -> String {
        guard length <= 64 * 1024 else {
            throw ADBTransportError.protocolFailure(
                "failure message is too long: \(length)"
            )
        }
        return String(
            decoding: try socket.readExactly(Int(length)),
            as: UTF8.self
        )
    }

    private func syncFailure(_ message: String, path: DevicePath) -> ADBTransportError {
        Self.classify(message, path: path.string, missingPath: path.string)
    }

    /// Maps a device error text (sync FAIL message or a toybox stderr line)
    /// to a typed error. `missingPath` names the object for "No such file";
    /// `path` names it for every other case.
    static func classify(_ message: String, path: String, missingPath: String) -> ADBTransportError {
        let lower = message.lowercased()
        if lower.contains("no such file") || lower.contains("not found") {
            return .notFound(missingPath)
        }
        if lower.contains("directory not empty") { return .notEmpty(path) }
        if lower.contains("file exists") { return .exists(path) }
        if lower.contains("not a directory") { return .notDirectory(path) }
        if lower.contains("is a directory") { return .isDirectory(path) }
        if lower.contains("read-only") { return .readOnly(message) }
        if lower.contains("no space") { return .noSpace(message) }
        if lower.contains("permission denied")
            || lower.contains("operation not permitted") {
            return .permissionDenied(message)
        }
        return .deviceFailure(message)
    }

    private func validateRoot(_ path: DevicePath) throws {
        let rootComponents = root.components
        guard path.components.count >= rootComponents.count,
              Array(path.components.prefix(rootComponents.count)) == rootComponents else {
            throw ADBTransportError.outsideRoot(path.string)
        }
    }

    private static func retrying<T>(
        policy: ADBRetryPolicy,
        operation: () throws -> T,
        map: (ADBError) -> ADBTransportError
    ) throws -> T {
        var attempt = 0
        while true {
            do {
                return try operation()
            } catch let error as ADBError {
                let mapped = map(error)
                guard mapped.isRetryable,
                      attempt + 1 < policy.maxAttempts else {
                    throw mapped
                }
                attempt += 1
                if policy.delay > 0 {
                    Thread.sleep(forTimeInterval: policy.delay)
                }
            }
        }
    }

    private func retryingTransport<T>(
        policy: ADBRetryPolicy,
        operation: () throws -> T
    ) throws -> T {
        var attempt = 0
        while true {
            do {
                return try operation()
            } catch let error as ADBTransportError {
                guard error.isRetryable,
                      attempt + 1 < policy.maxAttempts else {
                    throw error
                }
                attempt += 1
                if policy.delay > 0 {
                    Thread.sleep(forTimeInterval: policy.delay)
                }
            }
        }
    }

    static func map(_ error: ADBError) -> ADBTransportError {
        switch error {
        case .serverUnavailable:
            return .serverUnavailable(error.description)
        case .malformed:
            return .protocolFailure(error.description)
        case .serverFailure(let message):
            return .transport(.serverFailure(message))
        case .connection, .timeout, .closed:
            return .transport(error)
        }
    }
}

// MARK: - Writes, stat, and ranged reads

extension ADBFileTransport {
    static let mkdirCommand = "xargs -0 mkdir --"
    static let removeFileCommand = "xargs -0 rm --"
    static let removeDirectoryCommand = "xargs -0 rmdir --"
    static let renameCommand = "xargs -0 mv -f -T --"
    /// Block size, total blocks, blocks available to apps.
    static let storageSpaceCommand = "xargs -0 stat -f -c '%S %b %a' --"
    static let readBlockSize: UInt64 = 65_536

    /// The ranged-read command. `block` is the only non-constant part and is
    /// an integer we format; the path arrives as `$1` from stdin.
    static func readCommand(skippingBlocks block: UInt64) -> String {
        "xargs -0 sh -c 'exec dd if=\"$1\" bs=65536 skip=\(block) 2>/dev/null' sh"
    }

    /// Sets a file's modification time. The time is the only non-constant
    /// part and is a number we format; `touch -c` alone would succeed on a
    /// missing path, so the existence check makes that a failure.
    static func setModifiedCommand(_ date: Date) -> String {
        let time = date.timeIntervalSince1970
        let seconds = Int64(time.rounded(.down))
        let nanoseconds = min(999_999_999, max(0, Int64(((time - Double(seconds)) * 1e9).rounded(.down))))
        let stamp = "\(seconds).\(String(format: "%09lld", nanoseconds))"
        return "xargs -0 sh -c '[ -e \"$1\" ] || { echo \"$1: No such file or directory\" >&2; exit 1; }; "
            + "exec touch -c -m -d @\(stamp) -- \"$1\"' sh"
    }

    /// sync STAT (v1, `lstat` on the device). Nil when nothing is there.
    public func stat(_ path: DevicePath) throws -> ADBRemoteEntry? {
        try validateRoot(path)
        return try retryingTransport(policy: retry) {
            let socket = try openSyncSocket()
            defer { socket.close() }
            let record: (mode: UInt32, size: UInt32, mtime: UInt32)
            do {
                record = try statRecord(path, socket: socket)
            } catch let error as ADBSocketError {
                throw ADBTransportError.transport(ADBError(error))
            }
            guard record.mode != 0 else { return nil }
            let name = path.components.last ?? ""
            return ADBRemoteEntry(
                nameBytes: Data(name.utf8),
                name: name,
                mode: record.mode,
                size: record.size,
                modified: Date(timeIntervalSince1970: TimeInterval(record.mtime))
            )
        }
    }

    /// Streams `local` to `path` with sync SEND in DATA chunks of at most
    /// 64 KiB, then DONE with `modified` (now when nil) as the mtime. Returns
    /// the bytes sent. Never retried: the caller owns cleanup of `path`.
    @discardableResult
    public func push(local: URL, to path: DevicePath, modified: Date?) throws -> UInt64 {
        try validateMutable(path)
        let spec = Data((path.string + ",33188").utf8)
        guard spec.count <= 1024 else {
            throw ADBTransportError.pathTooLong(path.string.utf8.count)
        }

        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: local)
        } catch {
            throw ADBTransportError.localFile(error.localizedDescription)
        }
        defer { try? file.close() }

        let socket = try openSyncSocket()
        defer { socket.close() }

        var sent: UInt64 = 0
        do {
            do {
                var request = Data("SEND".utf8)
                appendUInt32LE(UInt32(spec.count), to: &request)
                request.append(spec)
                try socket.write(request)

                while true {
                    let chunk: Data
                    do {
                        chunk = try file.read(upToCount: Int(Self.readBlockSize)) ?? Data()
                    } catch {
                        throw ADBTransportError.localFile(error.localizedDescription)
                    }
                    if chunk.isEmpty { break }
                    var packet = Data(capacity: 8 + chunk.count)
                    packet.append(contentsOf: "DATA".utf8)
                    appendUInt32LE(UInt32(chunk.count), to: &packet)
                    packet.append(chunk)
                    try socket.write(packet)
                    sent += UInt64(chunk.count)
                }

                var done = Data("DONE".utf8)
                appendUInt32LE(Self.syncTime(modified ?? Date()), to: &done)
                try socket.write(done)
            } catch let error as ADBSocketError {
                // adbd answers a failed SEND (no space, permission) with FAIL
                // and stops reading; that message explains the write error.
                if case .write = error {
                    try readSendResult(socket: socket, path: path)
                }
                throw error
            }
            try readSendResult(socket: socket, path: path)
            return sent
        } catch let error as ADBSocketError {
            throw ADBTransportError.transport(ADBError(error))
        }
    }

    public func makeDirectory(_ path: DevicePath) throws {
        try runPathCommand(Self.mkdirCommand, paths: [path])
    }

    /// Removes a file or symlink; a directory fails with `.isDirectory`.
    public func removeFile(_ path: DevicePath) throws {
        try runPathCommand(Self.removeFileCommand, paths: [path])
    }

    /// Removes an empty directory; otherwise `.notEmpty`.
    public func removeEmptyDirectory(_ path: DevicePath) throws {
        try runPathCommand(Self.removeDirectoryCommand, paths: [path])
    }

    /// rename(2) semantics via `mv -f -T`: an existing file or empty directory
    /// at `destination` is replaced, never entered. Without `replacing`, an
    /// existing destination is `.exists`.
    public func rename(from source: DevicePath, to destination: DevicePath, replacing: Bool) throws {
        try validateMutable(source)
        try validateMutable(destination)
        if !replacing, try stat(destination) != nil {
            throw ADBTransportError.exists(destination.string)
        }
        try runPathCommand(Self.renameCommand, paths: [source, destination])
    }

    public func setModified(_ path: DevicePath, to date: Date) throws {
        try runPathCommand(Self.setModifiedCommand(date), paths: [path])
    }

    /// Total and available bytes of the filesystem holding the root.
    public func storageSpace() throws -> (total: UInt64, available: UInt64) {
        let result = try runPathCommand(Self.storageSpaceCommand, paths: [root], mutating: false)
        let fields = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).compactMap { UInt64($0) }
        guard fields.count == 3, fields[0] > 0 else {
            throw ADBTransportError.protocolFailure("unexpected stat -f output")
        }
        let (total, totalOverflow) = fields[1].multipliedReportingOverflow(by: fields[0])
        let (available, availableOverflow) = fields[2].multipliedReportingOverflow(by: fields[0])
        guard !totalOverflow, !availableOverflow else { throw ADBTransportError.protocolFailure("stat -f overflow") }
        return (total, available)
    }

    /// A reader that streams `path` with `dd` and serves ranged reads.
    public func openReader(_ path: DevicePath) throws -> ADBFileReader {
        try validateRoot(path)
        return ADBFileReader(transport: self, path: path)
    }

    fileprivate func openReadStream(_ path: DevicePath, block: UInt64) throws -> ADBShellV2Stream {
        do {
            return try client.openShellV2(
                serial: device.serial,
                command: Self.readCommand(skippingBlocks: block),
                stdin: Self.nulTerminated([path])
            )
        } catch let error as ADBError {
            throw Self.map(error)
        }
    }

    /// A read that ended with a non-zero exit before any byte: name the cause.
    fileprivate func readFailure(_ path: DevicePath, exitCode: UInt8) -> ADBTransportError {
        switch Result(catching: { try stat(path) }) {
        case .success(nil):
            return .notFound(path.string)
        case .success(let entry?) where entry.isDirectory:
            return .isDirectory(path.string)
        case .failure(let error as ADBTransportError):
            return error
        default:
            return .deviceFailure("read of \(path.string) exited with status \(exitCode)")
        }
    }

    private func readSendResult(socket: ADBSocket, path: DevicePath) throws {
        let header = try socket.readExactly(8)
        let id = String(decoding: header.prefix(4), as: UTF8.self)
        let word = uint32LE(header, at: 4)
        switch id {
        case "OKAY":
            return
        case "FAIL":
            let message = try readFailureMessage(length: word, socket: socket)
            throw syncFailure(message, path: path)
        default:
            throw ADBTransportError.protocolFailure("unexpected SEND response \(id)")
        }
    }

    /// Runs a fixed template with `paths` as NUL-terminated stdin. Never
    /// retried: a repeated mutation could misreport its outcome.
    @discardableResult
    private func runPathCommand(_ command: String, paths: [DevicePath], mutating: Bool = true) throws -> ADBShellV2Result {
        for path in paths {
            if mutating {
                try validateMutable(path)
            } else {
                try validateRoot(path)
            }
        }
        let result: ADBShellV2Result
        do {
            result = try client.runShellV2(
                serial: device.serial,
                command: command,
                stdin: Self.nulTerminated(paths)
            )
        } catch let error as ADBError {
            throw Self.map(error)
        }
        guard result.exitCode == 0 else {
            let message = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else {
                throw ADBTransportError.deviceFailure("exit status \(result.exitCode)")
            }
            throw Self.classify(
                message,
                path: paths.last?.string ?? "",
                missingPath: paths.first?.string ?? ""
            )
        }
        return result
    }

    /// Mutations never touch the root itself or anything outside it.
    private func validateMutable(_ path: DevicePath) throws {
        try validateRoot(path)
        guard path.components.count > root.components.count else {
            throw ADBTransportError.outsideRoot(path.string)
        }
    }

    private static func nulTerminated(_ paths: [DevicePath]) -> Data {
        var data = Data()
        for path in paths {
            data.append(contentsOf: path.string.utf8)
            data.append(0)
        }
        return data
    }

    private static func syncTime(_ date: Date) -> UInt32 {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return seconds >= Double(UInt32.max) ? UInt32.max : UInt32(seconds)
    }
}

/// Serves ranged reads of one file from a `dd` stream. Sequential reads reuse
/// the open stream; a backward seek or a forward gap over 4 MiB reopens at the
/// new offset (rounded down to a 64 KiB block, the remainder discarded);
/// smaller gaps are read through. Not thread-safe.
public final class ADBFileReader {
    public static let reopenGap: UInt64 = 4 * 1024 * 1024

    public let path: DevicePath
    private let transport: ADBFileTransport
    private var stream: ADBShellV2Stream?
    /// File offset of the next byte the stream (or `pending`) yields.
    private var position: UInt64 = 0
    private var pending = Data()
    /// The stream ended cleanly at `position` (end of file).
    private var atEnd = false

    fileprivate init(transport: ADBFileTransport, path: DevicePath) {
        self.transport = transport
        self.path = path
    }

    deinit {
        stream?.close()
    }

    /// Delivers up to `length` bytes from `offset`; fewer only at end of file.
    public func read(at offset: UInt64, length: Int, into sink: (Data) throws -> Void) throws -> Int {
        guard length > 0 else { return 0 }
        if stream != nil || atEnd {
            if offset < position || offset - position > Self.reopenGap {
                close()
            }
        }
        if stream == nil, !atEnd {
            let block = offset / ADBFileTransport.readBlockSize
            stream = try transport.openReadStream(path, block: block)
            position = block * ADBFileTransport.readBlockSize
        }

        do {
            while position < offset {
                guard let chunk = try nextChunk() else { return 0 }
                let skip = Int(min(UInt64(chunk.count), offset - position))
                if skip < chunk.count {
                    pending = Data(chunk.dropFirst(skip))
                }
                position += UInt64(skip)
            }

            var delivered = 0
            while delivered < length {
                guard let chunk = try nextChunk() else { break }
                let take = min(chunk.count, length - delivered)
                if take < chunk.count {
                    pending = Data(chunk.dropFirst(take))
                }
                position += UInt64(take)
                delivered += take
                try sink(take == chunk.count ? chunk : Data(chunk.prefix(take)))
            }
            return delivered
        } catch {
            close()
            throw error
        }
    }

    /// Closes the stream; the next read reopens it. Idempotent.
    public func close() {
        stream?.close()
        stream = nil
        pending = Data()
        atEnd = false
    }

    private func nextChunk() throws -> Data? {
        if !pending.isEmpty {
            let chunk = pending
            pending = Data()
            return chunk
        }
        guard !atEnd, let stream else { return nil }
        let chunk: Data?
        do {
            chunk = try stream.nextStdout()
        } catch let error as ADBError {
            throw ADBFileTransport.map(error)
        }
        if let chunk { return chunk }

        stream.close()
        self.stream = nil
        guard let exitCode = stream.exitCode else {
            throw ADBTransportError.protocolFailure("read stream ended without an exit status")
        }
        if exitCode == 0 {
            atEnd = true
            return nil
        }
        if stream.stdoutByteCount == 0 {
            throw transport.readFailure(path, exitCode: exitCode)
        }
        throw ADBTransportError.deviceFailure(
            "read of \(path.string) stopped with status \(exitCode)"
        )
    }
}

private func uint32LE(_ data: Data, at offset: Int) -> UInt32 {
    let start = data.startIndex + offset
    return UInt32(data[start])
        | (UInt32(data[start + 1]) << 8)
        | (UInt32(data[start + 2]) << 16)
        | (UInt32(data[start + 3]) << 24)
}

private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(truncatingIfNeeded: value))
    data.append(UInt8(truncatingIfNeeded: value >> 8))
    data.append(UInt8(truncatingIfNeeded: value >> 16))
    data.append(UInt8(truncatingIfNeeded: value >> 24))
}
