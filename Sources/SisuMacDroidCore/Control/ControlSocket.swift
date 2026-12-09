import Darwin
import Foundation

public enum ControlSocketError: Error, Equatable, Sendable, CustomStringConvertible {
    case pathTooLong
    case socket(Int32)
    /// Nothing is listening: the app is not running.
    case notRunning
    case badReply

    public var description: String {
        switch self {
        case .pathTooLong: return "control socket path is too long"
        case .socket(let code): return "control socket: \(String(cString: strerror(code)))"
        case .notRunning: return "SisuMacDroid is not running"
        case .badReply: return "SisuMacDroid sent an unreadable reply"
        }
    }
}

/// The local control channel: a Unix socket in the user's Application
/// Support directory (0700), so only this user can reach it. One request per
/// connection: the client writes one JSON line; the daemon writes one JSON
/// reply and closes.
public enum ControlSocket {
    public static let maxMessage = 64 * 1024

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SisuMacDroid/control.sock")
    }

    /// Fills a `sockaddr_un` for `path`.
    public static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw ControlSocketError.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    /// Reads until EOF or `maxMessage` bytes. The descriptor's receive timeout bounds each read.
    public static func readAll(_ descriptor: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maxMessage {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR { continue }
                throw ControlSocketError.socket(errno)
            }
            data.append(contentsOf: buffer[0..<count])
        }
        throw ControlSocketError.badReply
    }

    public static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ControlSocketError.socket(errno)
                }
                offset += written
            }
        }
    }

    public static func setTimeouts(_ descriptor: Int32, receive: Int, send: Int) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var receiveTimeout = timeval(tv_sec: receive, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
        var sendTimeout = timeval(tv_sec: send, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Sends one command and waits for the reply. Pause and mount can take
    /// a while (commit, unmount, open the transport), so the wait is long.
    public static func send(
        _ command: ControlCommand,
        to url: URL = defaultURL,
        timeoutSeconds: Int = 180
    ) throws -> ControlReply {
        var address = try address(url.path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlSocketError.socket(errno) }
        defer { Darwin.close(descriptor) }
        setTimeouts(descriptor, receive: timeoutSeconds, send: 5)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED { throw ControlSocketError.notRunning }
            throw ControlSocketError.socket(code)
        }
        var request = try JSONEncoder().encode(command)
        request.append(0x0A)
        try writeAll(descriptor, request)
        _ = shutdown(descriptor, SHUT_WR)
        let reply = try readAll(descriptor)
        guard let decoded = try? JSONDecoder().decode(ControlReply.self, from: reply) else {
            throw ControlSocketError.badReply
        }
        return decoded
    }
}
