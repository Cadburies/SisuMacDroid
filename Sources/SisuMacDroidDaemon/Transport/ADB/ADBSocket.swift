import Darwin
import Foundation

enum ADBSocketError: Error {
    case invalidHost
    case create(Int32)
    case connect(Int32)
    case timeout
    case read(Int32)
    case write(Int32)
    case closed
    case malformed
}

/// Blocking loopback socket with a configurable read timeout. One instance per
/// ADB connection; closing it cancels a shell stream.
final class ADBSocket {
    private var descriptor: Int32?

    init(connecting endpoint: ADBServerEndpoint, timeout: TimeInterval) throws {
        var address = in_addr()
        let host = endpoint.host == "localhost" ? "127.0.0.1" : endpoint.host
        guard host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
            throw ADBSocketError.invalidHost
        }

        var socketAddress = sockaddr_in()
        socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socketAddress.sin_family = sa_family_t(AF_INET)
        socketAddress.sin_port = endpoint.port.bigEndian
        socketAddress.sin_addr = address

        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw ADBSocketError.create(errno)
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        let originalFlags = fcntl(descriptor, F_GETFL, 0)
        guard originalFlags >= 0,
              fcntl(descriptor, F_SETFL, originalFlags | O_NONBLOCK) >= 0 else {
            Darwin.close(descriptor)
            throw ADBSocketError.create(errno)
        }

        let connectResult = withUnsafePointer(to: &socketAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(
                    descriptor,
                    sockaddrPointer,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }

        if connectResult != 0 {
            guard errno == EINPROGRESS else {
                let code = errno
                Darwin.close(descriptor)
                throw ADBSocketError.connect(code)
            }

            var pollDescriptor = pollfd(
                fd: descriptor,
                events: Int16(POLLOUT),
                revents: 0
            )
            let pollResult = poll(
                &pollDescriptor,
                1,
                Int32(max(1, timeout * 1000))
            )
            guard pollResult > 0 else {
                Darwin.close(descriptor)
                throw ADBSocketError.timeout
            }

            var socketError: Int32 = 0
            var errorLength = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(
                descriptor,
                SOL_SOCKET,
                SO_ERROR,
                &socketError,
                &errorLength
            ) == 0 else {
                let code = errno
                Darwin.close(descriptor)
                throw ADBSocketError.connect(code)
            }
            guard socketError == 0 else {
                Darwin.close(descriptor)
                throw ADBSocketError.connect(socketError)
            }
        }

        guard fcntl(descriptor, F_SETFL, originalFlags) >= 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw ADBSocketError.create(code)
        }

        self.descriptor = descriptor
        try setReadTimeout(timeout)
        try setWriteTimeout(timeout)
    }

    deinit {
        close()
    }

    func close() {
        guard let descriptor else { return }
        self.descriptor = nil
        Darwin.close(descriptor)
    }

    /// Wakes a reader blocked on this socket from another thread; the
    /// descriptor stays valid until `close()` or deinit.
    func shutdown() {
        guard let descriptor else { return }
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
    }

    func setReadTimeout(_ seconds: TimeInterval) throws {
        guard let descriptor else { throw ADBSocketError.closed }
        var timeout = timeval()
        timeout.tv_sec = Int(seconds)
        timeout.tv_usec = Int32((seconds - Double(Int(seconds))) * 1_000_000)
        guard setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        ) == 0 else {
            throw ADBSocketError.read(errno)
        }
    }

    private func setWriteTimeout(_ seconds: TimeInterval) throws {
        guard let descriptor else { throw ADBSocketError.closed }
        var timeout = timeval()
        timeout.tv_sec = Int(seconds)
        timeout.tv_usec = Int32((seconds - Double(Int(seconds))) * 1_000_000)
        guard setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        ) == 0 else {
            throw ADBSocketError.write(errno)
        }
    }

    func write(_ data: Data) throws {
        guard let descriptor else { throw ADBSocketError.closed }
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.send(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset,
                    0
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ADBSocketError.write(errno)
                }
                guard written > 0 else { throw ADBSocketError.closed }
                offset += written
            }
        }
    }

    /// Returns nil on EOF; throws `.timeout` when the read timeout expires.
    func readSome(max bytes: Int) throws -> Data? {
        guard let descriptor else { throw ADBSocketError.closed }
        var buffer = [UInt8](repeating: 0, count: bytes)
        while true {
            let count = recv(descriptor, &buffer, bytes, 0)
            if count == 0 { return nil }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw ADBSocketError.timeout
                }
                throw ADBSocketError.read(errno)
            }
            return Data(buffer[0..<count])
        }
    }

    func readExactly(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try readSome(max: count - result.count) else {
                throw ADBSocketError.closed
            }
            result.append(chunk)
        }
        return result
    }
}
