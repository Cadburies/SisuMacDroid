import Darwin
import Foundation

public enum VolumeClientError: Error, Equatable, Sendable {
    /// Socket failure, or the daemon closed the connection (`ECONNRESET`).
    case connection(Int32)
    /// The call's deadline passed; that connection was dropped.
    case timeout
    /// The daemon refused the hello (bad token or version).
    case rejected(String)
    /// The daemon sent something the protocol does not allow.
    case protocolFailure(String)
}

/// Loopback client of the daemon's `VolumeServer`. Thread-safe: concurrent
/// callers each use their own pooled connection. A request is never retried:
/// writes and renames are not idempotent, so a failed call is the caller's
/// error to report.
public final class VolumeClient: @unchecked Sendable {
    private let port: UInt16
    private let token: String
    private let timeout: TimeInterval
    private let maxConnections: Int

    private let condition = NSCondition()
    private var idle: [Int32] = []
    private var busy: Set<Int32> = []
    /// Connections in `idle`, `busy`, or being opened.
    private var openCount = 0
    private var isClosed = false

    public init(port: UInt16, token: String, timeout: TimeInterval = 30, maxConnections: Int = 8) {
        self.port = port
        self.token = token
        self.timeout = timeout
        self.maxConnections = max(1, maxConnections)
    }

    deinit {
        close()
    }

    /// Opens one connection, performs the hello, and keeps it pooled.
    public func connect() throws -> WireVolumeInfo {
        let deadline = makeDeadline()
        try reserveSlot(deadline: deadline)
        let opened: (descriptor: Int32, info: WireVolumeInfo)
        do {
            opened = try openConnection(deadline: deadline)
        } catch {
            releaseSlot()
            throw error
        }
        condition.lock()
        busy.insert(opened.descriptor)
        condition.unlock()
        release(opened.descriptor, reusable: true)
        return opened.info
    }

    /// Sends one request and returns the reply and its payload. On timeout or
    /// any I/O error the connection is closed, never reused mid-message.
    public func call(_ request: VolumeRequest, payload: Data = Data()) throws -> (VolumeResponse, Data) {
        if case .hello = request {
            throw VolumeClientError.protocolFailure("hello is sent by the client itself")
        }
        let deadline = makeDeadline()
        let descriptor = try acquire(deadline: deadline)
        do {
            try VolumeWireCodec.write(request, payload: payload, to: descriptor, deadline: deadline)
            let reply = try VolumeWireCodec.read(VolumeResponse.self, from: descriptor, deadline: deadline)
            release(descriptor, reusable: true)
            return reply
        } catch {
            release(descriptor, reusable: false)
            throw Self.map(error)
        }
    }

    /// Closes every connection; calls in flight fail. The client is unusable after.
    public func close() {
        condition.lock()
        isClosed = true
        let idleDescriptors = idle
        idle.removeAll()
        openCount -= idleDescriptors.count
        // Busy connections are closed by their callers on release; wake them now.
        for descriptor in busy {
            shutdown(descriptor, SHUT_RDWR)
        }
        condition.broadcast()
        condition.unlock()
        for descriptor in idleDescriptors {
            Darwin.close(descriptor)
        }
    }

    // MARK: Pool

    private func makeDeadline() -> DispatchTime {
        .now() + .nanoseconds(Int(min(timeout, 86_400) * 1_000_000_000))
    }

    /// An idle connection, or a new one when under the limit; otherwise waits.
    private func acquire(deadline: DispatchTime) throws -> Int32 {
        condition.lock()
        while true {
            guard !isClosed else {
                condition.unlock()
                throw VolumeClientError.connection(ENOTCONN)
            }
            while let descriptor = idle.popLast() {
                if Self.isStale(descriptor) {
                    openCount -= 1
                    Darwin.close(descriptor)
                    continue
                }
                busy.insert(descriptor)
                condition.unlock()
                return descriptor
            }
            if openCount < maxConnections {
                openCount += 1
                condition.unlock()
                let descriptor: Int32
                do {
                    descriptor = try openConnection(deadline: deadline).descriptor
                } catch {
                    releaseSlot()
                    throw error
                }
                condition.lock()
                busy.insert(descriptor)
                condition.unlock()
                return descriptor
            }
            try waitLocked(deadline: deadline)
        }
    }

    /// Room for one new connection, evicting an idle one if the pool is full.
    private func reserveSlot(deadline: DispatchTime) throws {
        condition.lock()
        defer { condition.unlock() }
        while true {
            guard !isClosed else { throw VolumeClientError.connection(ENOTCONN) }
            if openCount < maxConnections {
                openCount += 1
                return
            }
            if let descriptor = idle.popLast() {
                Darwin.close(descriptor)
                return
            }
            try waitLockedKeepingLock(deadline: deadline)
        }
    }

    private func waitLocked(deadline: DispatchTime) throws {
        do {
            try waitLockedKeepingLock(deadline: deadline)
        } catch {
            condition.unlock()
            throw error
        }
    }

    private func waitLockedKeepingLock(deadline: DispatchTime) throws {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline.uptimeNanoseconds > now else { throw VolumeClientError.timeout }
        let remaining = Double(deadline.uptimeNanoseconds - now) / 1_000_000_000
        _ = condition.wait(until: Date(timeIntervalSinceNow: remaining))
    }

    private func releaseSlot() {
        condition.lock()
        openCount -= 1
        condition.signal()
        condition.unlock()
    }

    private func release(_ descriptor: Int32, reusable: Bool) {
        condition.lock()
        busy.remove(descriptor)
        let keep = reusable && !isClosed
        if keep {
            idle.append(descriptor)
        } else {
            openCount -= 1
        }
        condition.signal()
        condition.unlock()
        if !keep {
            Darwin.close(descriptor)
        }
    }

    /// An idle connection that is readable has been closed by the daemon (or
    /// carries bytes nobody asked for); either way it cannot be used.
    private static func isStale(_ descriptor: Int32) -> Bool {
        var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&pollDescriptor, 1, 0) != 0
    }

    // MARK: Connection

    private func openConnection(deadline: DispatchTime) throws -> (descriptor: Int32, info: WireVolumeInfo) {
        let descriptor: Int32
        do {
            descriptor = try Self.connectSocket(port: port, deadline: deadline)
        } catch VolumeClientError.connection {
            // Connecting is safe to repeat once; the request has not been sent.
            descriptor = try Self.connectSocket(port: port, deadline: deadline)
        }
        do {
            try VolumeWireCodec.write(
                VolumeRequest.hello(version: VolumeWire.version, token: token),
                to: descriptor,
                deadline: deadline
            )
            let (reply, _) = try VolumeWireCodec.read(VolumeResponse.self, from: descriptor, deadline: deadline)
            switch reply {
            case .hello(let info):
                return (descriptor, info)
            case .failure(_, let message):
                throw VolumeClientError.rejected(message)
            default:
                throw VolumeClientError.protocolFailure("hello answered with \(reply)")
            }
        } catch {
            Darwin.close(descriptor)
            throw Self.map(error)
        }
    }

    private static func connectSocket(port: UInt16, deadline: DispatchTime) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw VolumeClientError.connection(errno) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var noDelay: Int32 = 1
        _ = setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw VolumeClientError.connection(code)
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let code = errno
            guard code == EINPROGRESS || code == EINTR else {
                Darwin.close(descriptor)
                throw VolumeClientError.connection(code)
            }
            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard deadline.uptimeNanoseconds > now else {
                    Darwin.close(descriptor)
                    throw VolumeClientError.timeout
                }
                let milliseconds = Int32(min((deadline.uptimeNanoseconds - now + 999_999) / 1_000_000, UInt64(Int32.max)))
                let polled = poll(&pollDescriptor, 1, milliseconds)
                if polled > 0 { break }
                if polled < 0 && errno != EINTR {
                    let code = errno
                    Darwin.close(descriptor)
                    throw VolumeClientError.connection(code)
                }
            }
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
                let code = errno
                Darwin.close(descriptor)
                throw VolumeClientError.connection(code)
            }
            guard socketError == 0 else {
                Darwin.close(descriptor)
                throw VolumeClientError.connection(socketError)
            }
        }
        return descriptor
    }

    private static func map(_ error: Error) -> Error {
        switch error {
        case let error as VolumeClientError:
            return error
        case let error as VolumeWireCodecError:
            switch error {
            case .timeout: return VolumeClientError.timeout
            case .closed: return VolumeClientError.connection(ECONNRESET)
            case .io(let code): return VolumeClientError.connection(code)
            case .oversize: return VolumeClientError.protocolFailure("message over the size limit")
            case .malformed(let reason): return VolumeClientError.protocolFailure(reason)
            }
        default:
            return VolumeClientError.protocolFailure("\(error)")
        }
    }
}
