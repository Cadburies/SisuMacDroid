import Foundation

/// adb shell protocol v2 (`shell,v2,raw:`): every packet is a 1-byte id, a
/// little-endian u32 length, then the data. Unlike the legacy `shell:` service
/// it separates stdout from stderr and reports the exit code, so a failed
/// command is never mistaken for success.
enum ADBShellV2PacketID: UInt8 {
    case stdin = 0
    case stdout = 1
    case stderr = 2
    case exit = 3
    case closeStdin = 4
}

struct ADBShellV2Result: Equatable, Sendable {
    let stdout: Data
    let stderr: Data
    let exitCode: UInt8
    /// True when stdout exceeded the caller's cap and the tail was discarded.
    let stdoutTruncated: Bool

    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// Pull-style reader over one shell v2 session. It owns the socket; `close()`
/// closes it, which ends the remote command. Reads are bounded by the socket's
/// read timeout. Not thread-safe.
final class ADBShellV2Stream {
    static let stderrLimit = 64 * 1024
    /// Larger than any packet adbd sends (its shell buffer is far smaller);
    /// anything bigger is a framing error, not data.
    static let maxPacketLength = 1024 * 1024

    private let socket: ADBSocket
    private(set) var exitCode: UInt8?
    private(set) var stderr = Data()
    private(set) var stdoutByteCount: UInt64 = 0

    init(socket: ADBSocket) {
        self.socket = socket
    }

    deinit {
        socket.close()
    }

    var stderrText: String { String(decoding: stderr, as: UTF8.self) }

    /// The next non-empty stdout payload, or nil once the exit packet arrived.
    /// A socket that closes before the exit packet is `ADBError.closed`.
    func nextStdout() throws -> Data? {
        guard exitCode == nil else { return nil }
        do {
            while true {
                let header = try socket.readExactly(5)
                let id = header[header.startIndex]
                let length = Int(readUInt32LE(header, at: 1))
                guard length <= Self.maxPacketLength else {
                    throw ADBError.malformed("shell v2 packet of \(length) bytes")
                }
                let payload = try socket.readExactly(length)
                switch ADBShellV2PacketID(rawValue: id) {
                case .stdout:
                    guard !payload.isEmpty else { continue }
                    stdoutByteCount += UInt64(payload.count)
                    return payload
                case .stderr:
                    let room = Self.stderrLimit - stderr.count
                    if room > 0 {
                        stderr.append(payload.prefix(room))
                    }
                case .exit:
                    guard let code = payload.first else {
                        throw ADBError.malformed("shell v2 exit packet without a code")
                    }
                    exitCode = code
                    return nil
                default:
                    // Window-size and unknown packets carry nothing for us.
                    continue
                }
            }
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    func close() {
        socket.close()
    }

    fileprivate func sendStdinAndClose(_ data: Data) throws {
        do {
            var offset = data.startIndex
            while offset < data.endIndex {
                let end = min(offset + 65_536, data.endIndex)
                try socket.write(Self.packet(.stdin, data[offset..<end]))
                offset = end
            }
            try socket.write(Self.packet(.closeStdin, Data()))
        } catch let error as ADBSocketError {
            throw ADBError(error)
        }
    }

    private static func packet(_ id: ADBShellV2PacketID, _ payload: Data) -> Data {
        var packet = Data(capacity: 5 + payload.count)
        packet.append(id.rawValue)
        let length = UInt32(payload.count)
        packet.append(UInt8(truncatingIfNeeded: length))
        packet.append(UInt8(truncatingIfNeeded: length >> 8))
        packet.append(UInt8(truncatingIfNeeded: length >> 16))
        packet.append(UInt8(truncatingIfNeeded: length >> 24))
        packet.append(payload)
        return packet
    }
}

extension ADBHostClient {
    /// Starts `command` with shell protocol v2, writes `stdin`, then closes
    /// stdin. `command` must be one of the transport's fixed templates; file
    /// names travel only in `stdin`. The caller owns the stream.
    func openShellV2(serial: String, command: String, stdin: Data) throws -> ADBShellV2Stream {
        let socket = try openDeviceService(serial: serial, service: "shell,v2,raw:\(command)")
        let stream = ADBShellV2Stream(socket: socket)
        do {
            try stream.sendStdinAndClose(stdin)
        } catch {
            stream.close()
            throw error
        }
        return stream
    }

    /// Runs `command` to completion. stdout beyond `stdoutLimit` and stderr
    /// beyond 64 KiB are drained and discarded.
    func runShellV2(
        serial: String,
        command: String,
        stdin: Data,
        stdoutLimit: Int = 64 * 1024
    ) throws -> ADBShellV2Result {
        let stream = try openShellV2(serial: serial, command: command, stdin: stdin)
        defer { stream.close() }
        var stdout = Data()
        var truncated = false
        while let chunk = try stream.nextStdout() {
            let room = stdoutLimit - stdout.count
            if chunk.count > room { truncated = true }
            if room > 0 { stdout.append(chunk.prefix(room)) }
        }
        guard let exitCode = stream.exitCode else {
            throw ADBError.malformed("shell v2 session ended without an exit status")
        }
        return ADBShellV2Result(
            stdout: stdout,
            stderr: stream.stderr,
            exitCode: exitCode,
            stdoutTruncated: truncated
        )
    }
}

private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
    let start = data.startIndex + offset
    return UInt32(data[start])
        | (UInt32(data[start + 1]) << 8)
        | (UInt32(data[start + 2]) << 16)
        | (UInt32(data[start + 3]) << 24)
}
