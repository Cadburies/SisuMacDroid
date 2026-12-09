import Darwin
import Foundation

/// The sidecar child process and its framed stdio protocol. One request is in
/// flight at a time; each response is zero or more data frames followed by one
/// JSON frame. Every frame must arrive within `frameTimeout`, or the child is
/// terminated so a wedged phone cannot hang the daemon.
final class MTPSidecarProcess: @unchecked Sendable {
    private static let frameJSON: UInt8 = 0
    private static let frameData: UInt8 = 1
    private static let frameProgress: UInt8 = 2
    private static let maxFrame = 32 * 1024 * 1024

    private let process = Process()
    private let input: Int32
    private let output: Int32
    private let errorPipe = Pipe()
    private let frameTimeout: TimeInterval
    private let lock = NSLock()
    private var nextID: UInt64 = 1
    private var dead: MTPTransportError?
    /// The USB session is gone (unplug, reset, wedge): not a deliberate close.
    private var lost = false
    private var onLost: (@Sendable () -> Void)?

    var processIdentifier: Int32 { process.processIdentifier }

    /// True once the session died for any reason other than `close()`.
    var isLost: Bool { lock.withLock { lost } }

    /// Called once, from the failing request's thread, when the session is lost.
    func setOnLost(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onLost = handler }
    }

    init(executable: URL, arguments: [String], frameTimeout: TimeInterval) throws {
        self.frameTimeout = frameTimeout
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = executable
        process.arguments = arguments + ["serve"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = errorPipe
        do {
            try process.run()
        } catch {
            throw MTPTransportError.sidecarLaunch("\(executable.path): \(error.localizedDescription)")
        }
        input = stdin.fileHandleForWriting.fileDescriptor
        output = stdout.fileHandleForReading.fileDescriptor
        // A dead child must surface as an error, not a SIGPIPE that kills the daemon.
        _ = fcntl(input, F_SETNOSIGPIPE, 1)
    }

    deinit {
        terminate()
    }

    /// Sends one request and returns its final JSON frame. Data frames go to
    /// `onData` in order. A device-reported error is thrown as a typed error.
    func request(
        _ op: String,
        _ fields: [String: Any] = [:],
        onData: ((Data) throws -> Void)? = nil
    ) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        if let dead { throw dead }
        do {
            return try exchange(op, fields, onData: onData)
        } catch let error as MTPTransportError {
            switch error {
            case .disconnected, .deviceReset, .noDevice: markLost()
            default: if dead != nil { markLost() }
            }
            throw error
        }
    }

    /// Lock held.
    private func markLost() {
        guard !lost else { return }
        lost = true
        onLost?()
    }

    /// Lock held.
    private func exchange(
        _ op: String,
        _ fields: [String: Any],
        onData: ((Data) throws -> Void)?
    ) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        var message = fields
        message["id"] = id
        message["op"] = op
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(0x0A)
        try write(line)

        while true {
            let (kind, payload) = try readFrame()
            if kind == Self.frameData {
                guard let onData else {
                    throw kill(.protocolFailure("unexpected data frame for \(op)"))
                }
                try onData(payload)
                continue
            }
            if kind == Self.frameProgress {
                // Upload progress: proof the transfer is alive, which resets the frame timeout.
                continue
            }
            guard kind == Self.frameJSON,
                  let reply = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                throw kill(.protocolFailure("malformed reply frame for \(op)"))
            }
            guard (reply["id"] as? NSNumber)?.uint64Value == id else {
                throw kill(.protocolFailure("reply id mismatch for \(op)"))
            }
            if reply["ok"] as? Bool == true {
                return reply
            }
            let error = reply["error"] as? [String: Any] ?? [:]
            throw MTPTransportError(
                code: error["code"] as? String ?? "device_error",
                message: error["message"] as? String ?? "",
                retryable: error["retryable"] as? Bool ?? false
            )
        }
    }

    /// Asks the sidecar to release the USB session and exit; terminates it if
    /// it does not. Idempotent.
    func close() {
        lock.lock()
        let alive = dead == nil
        lock.unlock()
        if alive {
            _ = try? request("close")
        }
        lock.lock()
        dead = dead ?? .notOpen
        lock.unlock()
        terminate()
    }

    private func terminate() {
        if process.isRunning {
            let deadline = Date().addingTimeInterval(1)
            while process.isRunning, Date() < deadline {
                usleep(10_000)
            }
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(input, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw exited()
                }
                offset += written
            }
        }
    }

    private func readFrame() throws -> (UInt8, Data) {
        let header = try readExactly(5)
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16 | Int(header[3]) << 24
        guard length <= Self.maxFrame else {
            throw kill(.protocolFailure("frame of \(length) bytes exceeds limit"))
        }
        return (header[4], try readExactly(length))
    }

    private func readExactly(_ count: Int) throws -> Data {
        var result = Data(count: count)
        var filled = 0
        while filled < count {
            var descriptor = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(frameTimeout * 1000))
            if ready == 0 {
                throw kill(.timeout)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                throw kill(.protocolFailure("poll failed: \(errno)"))
            }
            let got = result.withUnsafeMutableBytes { raw in
                Darwin.read(output, raw.baseAddress! + filled, count - filled)
            }
            if got < 0 {
                if errno == EINTR { continue }
                throw exited()
            }
            if got == 0 {
                throw exited()
            }
            filled += got
        }
        return result
    }

    /// Marks the session dead, stops the child, and returns `error` to throw.
    private func kill(_ error: MTPTransportError) -> MTPTransportError {
        dead = error
        if process.isRunning {
            process.terminate()
        }
        return error
    }

    private func exited() -> MTPTransportError {
        process.waitUntilExit()
        let stderr = String(
            decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let error = MTPTransportError.sidecarExited(
            status: process.terminationStatus,
            message: stderr
        )
        dead = error
        return error
    }
}
