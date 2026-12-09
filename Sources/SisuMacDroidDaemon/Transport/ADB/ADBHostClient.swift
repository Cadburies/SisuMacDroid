import Foundation

public enum ADBError: Error, Equatable, Sendable, CustomStringConvertible {
    case connection(String)
    case serverUnavailable
    case timeout
    case closed
    case malformed(String)
    case serverFailure(String)

    init(_ error: ADBSocketError) {
        switch error {
        case .timeout:
            self = .timeout
        case .closed:
            self = .closed
        case .malformed:
            self = .malformed("malformed ADB response")
        case .invalidHost:
            self = .connection("invalid adb server host")
        case .connect(let code):
            self = code == ECONNREFUSED
                ? .serverUnavailable
                : .connection("adb socket error \(code)")
        case .create(let code), .read(let code), .write(let code):
            self = .connection("adb socket error \(code)")
        }
    }

    public var description: String {
        switch self {
        case .connection(let message): return "ADB connection failed: \(message)"
        case .serverUnavailable: return "ADB server is not running"
        case .timeout: return "ADB operation timed out"
        case .closed: return "ADB connection closed"
        case .malformed(let message): return "Malformed ADB response: \(message)"
        case .serverFailure(let message): return "ADB server rejected the request: \(message)"
        }
    }
}

public struct ADBShellResult: Equatable, Sendable {
    public let output: String
    public let byteCount: Int
    public let timedOut: Bool

    public init(output: String, byteCount: Int, timedOut: Bool) {
        self.output = output
        self.byteCount = byteCount
        self.timedOut = timedOut
    }

    public var isSuccess: Bool { !timedOut }
}

/// A native ADB host-protocol client. It speaks to the existing server socket;
/// it never invokes the adb CLI, never sends `host:kill`, and disconnects only
/// wireless endpoints it connected and still owns.
public final class ADBHostClient: @unchecked Sendable {
    public let endpoint: ADBServerEndpoint
    private let operationTimeout: TimeInterval
    private let lock = NSLock()
    private var ownedWireless: Set<ADBServerEndpoint> = []

    public init(
        endpoint: ADBServerEndpoint = .default,
        operationTimeout: TimeInterval = 5
    ) {
        self.endpoint = endpoint
        self.operationTimeout = operationTimeout
    }

    public func serverVersion() throws -> Int {
        do {
            let payload = try hostRequest("host:version")
            let text = String(decoding: payload, as: UTF8.self)
            guard let version = Int(text, radix: 16) else {
                throw ADBError.malformed("host:version returned \(text)")
            }
            return version
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    public func devices() throws -> [ADBDevice] {
        let payload: Data
        do {
            payload = try hostRequest("host:devices-l")
        } catch ADBError.serverFailure {
            payload = try hostRequest("host:devices")
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }

        return Self.parseDevices(payload)
    }

    @discardableResult
    public func shell(
        serial: String,
        command: String,
        timeout: TimeInterval = 10
    ) throws -> ADBShellResult {
        try streamShell(
            serial: serial,
            command: command,
            timeout: timeout,
            onChunk: { _ in true }
        )
    }

    /// Runs a shell command and returns all output. For a long-running command,
    /// the timeout closes the socket and marks the result timed out.
    @discardableResult
    public func streamShell(
        serial: String,
        command: String,
        timeout: TimeInterval,
        onChunk: (Data) -> Bool
    ) throws -> ADBShellResult {
        do {
            let socket = try openSocket()
            defer { socket.close() }

            try writeRequest("host:transport:\(serial)", to: socket)
            try expectOkay(from: socket)

            try writeRequest("shell:\(command)", to: socket)
            try expectOkay(from: socket)

            try socket.setReadTimeout(0.2)
            let deadline = Date().addingTimeInterval(timeout)
            var output = Data()
            var timedOut = false

            while true {
                if Date() >= deadline {
                    timedOut = true
                    break
                }

                let chunk: Data?
                do {
                    chunk = try socket.readSome(max: 65_536)
                } catch ADBSocketError.timeout {
                    continue
                }

                guard let chunk else { break }
                guard onChunk(chunk) else { break }
                output.append(chunk)
                if output.count > 8 * 1024 * 1024 {
                    break
                }
            }

            return ADBShellResult(
                output: String(decoding: output, as: UTF8.self),
                byteCount: output.count,
                timedOut: timedOut
            )
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    /// Opens a device transport and enters the sync service. The caller owns the
    /// socket and must close it. Internal: sync framing is not a public API.
    func openSyncSocket(serial: String) throws -> ADBSocket {
        try openDeviceService(serial: serial, service: "sync:")
    }

    /// Opens `host:transport:<serial>` and then `service` on the same socket.
    /// `service` must come from a fixed template, never from a file name. The
    /// caller owns the returned socket and must close it.
    func openDeviceService(serial: String, service: String) throws -> ADBSocket {
        let socket = try openSocket()
        do {
            try writeRequest("host:transport:\(serial)", to: socket)
            try expectOkay(from: socket)
            try writeRequest(service, to: socket)
            try expectOkay(from: socket)
            return socket
        } catch {
            socket.close()
            if let socketError = error as? ADBSocketError {
                throw ADBError(socketError)
            }
            throw error
        }
    }

    /// Opens `host:track-devices`: the server sends the full device list now
    /// and again on every change. The tracker blocks in `next()`; close it
    /// from another thread to stop.
    public func trackDevices() throws -> ADBDeviceTracker {
        let socket = try openSocket()
        do {
            try writeRequest("host:track-devices", to: socket)
            try expectOkay(from: socket)
            try socket.setReadTimeout(0)
        } catch {
            socket.close()
            if let socketError = error as? ADBSocketError { throw ADBError(socketError) }
            throw error
        }
        return ADBDeviceTracker(socket: socket, readLength: { try self.readPayload(from: $0) })
    }

    static func parseDevices(_ payload: Data) -> [ADBDevice] {
        String(decoding: payload, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      !trimmed.hasPrefix("List of devices"),
                      !trimmed.hasPrefix("*") else {
                    return nil
                }
                return ADBDevice(deviceListLine: trimmed)
            }
    }

    /// Connects a wireless endpoint only when it is not already visible. Returns
    /// true when the driver now owns the transport and must disconnect it on
    /// pause.
    public func connectWireless(_ endpoint: ADBServerEndpoint) throws -> Bool {
        do {
            if try devices().contains(where: { $0.serial == endpoint.serial }) {
                return false
            }

            let response = try hostRequest("host:connect:\(endpoint.serial)")
            let text = String(decoding: response, as: UTF8.self)
            if text.hasPrefix("already connected") {
                return false
            }

            lock.lock()
            ownedWireless.insert(endpoint)
            lock.unlock()
            return true
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    /// Pairs the adb server with a phone's "Pair device with pairing code"
    /// endpoint. The adb server stores the trust; the driver keeps nothing.
    /// `code` is the six digits on the phone and is never logged.
    public func pair(code: String, host: String, port: UInt16) throws -> String {
        guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw ADBError.serverFailure("the pairing code is the 6 digits shown on the phone")
        }
        guard !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-:[]%".contains($0)) }) else {
            throw ADBError.serverFailure("enter the phone's IP address as shown on the phone")
        }
        // The server answers OKAY for the request, then OKAY or FAIL with a
        // length-prefixed message for the pairing itself.
        let text: String
        do {
            let socket = try openSocket()
            defer { socket.close() }
            try writeRequest("host:pair:\(code):\(host):\(port)", to: socket)
            if case .failure(let message) = try readStatus(from: socket) {
                throw ADBError.serverFailure(message)
            }
            switch try readStatus(from: socket) {
            case .okay:
                text = String(decoding: try readPayload(from: socket), as: UTF8.self)
            case .failure(let message):
                throw ADBError.serverFailure(message)
            }
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
        guard text.hasPrefix("Successfully paired") else {
            throw ADBError.serverFailure(text.isEmpty ? "pairing failed" : text)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Releases only transports this client created. USB entries and wireless
    /// endpoints another tool owns are never disconnected. Idempotent.
    public func release() {
        lock.lock()
        let endpoints = ownedWireless
        ownedWireless.removeAll()
        lock.unlock()

        for endpoint in endpoints {
            _ = try? hostRequest("host:disconnect:\(endpoint.serial)")
        }
    }

    private func openSocket() throws -> ADBSocket {
        do {
            return try ADBSocket(
                connecting: endpoint,
                timeout: operationTimeout
            )
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    private enum ResponseStatus {
        case okay
        case failure(String)
    }

    private func hostRequest(_ service: String) throws -> Data {
        do {
            let socket = try openSocket()
            defer { socket.close() }
            try writeRequest(service, to: socket)
            switch try readStatus(from: socket) {
            case .okay:
                return try readPayload(from: socket)
            case .failure(let message):
                throw ADBError.serverFailure(message)
            }
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    private func writeRequest(_ service: String, to socket: ADBSocket) throws {
        let payload = Data(service.utf8)
        guard payload.count <= 0xFFFF else {
            throw ADBError.malformed("request is too long")
        }
        var frame = Data(String(format: "%04x", payload.count).utf8)
        frame.append(payload)
        try socket.write(frame)
    }

    private func expectOkay(from socket: ADBSocket) throws {
        switch try readStatus(from: socket) {
        case .okay:
            return
        case .failure(let message):
            throw ADBError.serverFailure(message)
        }
    }

    private func readStatus(from socket: ADBSocket) throws -> ResponseStatus {
        let status = try socket.readExactly(4)
        switch String(decoding: status, as: UTF8.self) {
        case "OKAY":
            return .okay
        case "FAIL":
            let length = try readPayloadLength(from: socket)
            let message: String
            if length == 0 {
                message = ""
            } else {
                message = String(
                    decoding: try socket.readExactly(length),
                    as: UTF8.self
                )
            }
            return .failure(message)
        default:
            throw ADBError.malformed(
                "unexpected status \(String(decoding: status, as: UTF8.self))"
            )
        }
    }

    private func readPayload(from socket: ADBSocket) throws -> Data {
        let length = try readPayloadLength(from: socket)
        return length == 0 ? Data() : try socket.readExactly(length)
    }

    private func readPayloadLength(from socket: ADBSocket) throws -> Int {
        let header = try socket.readExactly(4)
        guard let text = String(data: header, encoding: .ascii),
              let length = Int(text, radix: 16),
              length >= 0,
              length <= 4 * 1024 * 1024 else {
            throw ADBError.malformed("bad payload length")
        }
        return length
    }
}

/// A `host:track-devices` stream. One reader thread calls `next()`; any
/// thread may `close()`.
public final class ADBDeviceTracker: @unchecked Sendable {
    private let socket: ADBSocket
    private let readLength: (ADBSocket) throws -> Data
    private let lock = NSLock()
    private var closed = false

    init(socket: ADBSocket, readLength: @escaping (ADBSocket) throws -> Data) {
        self.socket = socket
        self.readLength = readLength
    }

    /// Blocks until the next device list. Throws when the server goes away
    /// or the tracker is closed.
    public func next() throws -> [ADBDevice] {
        do {
            return ADBHostClient.parseDevices(try readLength(socket))
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        socket.shutdown()
    }
}
