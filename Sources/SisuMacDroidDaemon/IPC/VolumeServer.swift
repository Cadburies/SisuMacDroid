import SisuMacDroidCore
import Darwin
import Foundation

/// Serves volume requests for one mount. Called on connection threads,
/// concurrently; it must bound its own transport waits.
public protocol VolumeRequestHandler: AnyObject, Sendable {
    func volumeInfo() -> WireVolumeInfo
    func handle(_ request: VolumeRequest, payload: Data) -> (VolumeResponse, Data)
}

public enum VolumeServerError: Error, Equatable, Sendable {
    case socket(Int32)
    case alreadyStarted
}

/// Loopback listener for the FS extension. One thread per connection; the
/// first message must be a `hello` with this mount's version and token.
public final class VolumeServer: @unchecked Sendable {
    /// Limit on receiving one whole message once its first byte arrived, and
    /// on sending one reply.
    static let messageTimeout: TimeInterval = 60

    private let token: String
    private let handler: any VolumeRequestHandler
    private let maxConnections: Int

    private enum State { case idle, running, stopped }

    private let condition = NSCondition()
    private var state = State.idle
    private var listener: Int32 = -1
    private var wakeRead: Int32 = -1
    private var wakeWrite: Int32 = -1
    /// Open connection sockets. A thread removes its own socket under the lock
    /// before closing it, so `stop` never touches a reused descriptor.
    private var connections: Set<Int32> = []
    /// Accept thread plus connection threads still running.
    private var threads = 0

    public init(token: String, handler: any VolumeRequestHandler, maxConnections: Int = 32) {
        self.token = token
        self.handler = handler
        self.maxConnections = max(1, maxConnections)
    }

    deinit {
        stop()
    }

    /// Binds 127.0.0.1 on a free port and starts accepting. Returns the port.
    public func start() throws -> UInt16 {
        condition.lock()
        defer { condition.unlock() }
        guard state == .idle else { throw VolumeServerError.alreadyStarted }

        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw VolumeServerError.socket(errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        let flags = fcntl(descriptor, F_GETFL, 0)
        var pipeDescriptors: [Int32] = [-1, -1]
        guard bound == 0,
              named == 0,
              listen(descriptor, SOMAXCONN) == 0,
              flags >= 0,
              fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              pipe(&pipeDescriptors) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw VolumeServerError.socket(code)
        }

        listener = descriptor
        wakeRead = pipeDescriptors[0]
        wakeWrite = pipeDescriptors[1]
        state = .running
        threads += 1
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "VolumeServer.accept"
        thread.start()
        return UInt16(bigEndian: address.sin_port)
    }

    /// Closes the listener and every connection, then waits for all connection
    /// threads to exit (a handler call in progress finishes first; its reply
    /// is discarded). Idempotent. Never call from a handler.
    public func stop() {
        condition.lock()
        guard state == .running else {
            state = .stopped
            condition.unlock()
            return
        }
        state = .stopped
        var byte: UInt8 = 0
        _ = Darwin.write(wakeWrite, &byte, 1)
        for descriptor in connections {
            shutdown(descriptor, SHUT_RDWR)
        }
        while threads > 0 {
            condition.wait()
        }
        Darwin.close(listener)
        Darwin.close(wakeRead)
        Darwin.close(wakeWrite)
        listener = -1
        wakeRead = -1
        wakeWrite = -1
        condition.unlock()
    }

    // MARK: Threads

    private func acceptLoop() {
        defer { threadExited() }
        var descriptors = [
            pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let polled = poll(&descriptors, 2, -1)
            if polled < 0 {
                if errno == EINTR { continue }
                return
            }
            if descriptors[1].revents != 0 { return }
            guard descriptors[0].revents != 0 else { continue }

            let client = accept(descriptors[0].fd, nil, nil)
            guard client >= 0 else { continue }
            var noSigPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var noDelay: Int32 = 1
            _ = setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

            condition.lock()
            guard state == .running, connections.count < maxConnections else {
                condition.unlock()
                Darwin.close(client)
                continue
            }
            connections.insert(client)
            threads += 1
            condition.unlock()

            let thread = Thread { [self] in serve(client) }
            thread.name = "VolumeServer.connection"
            thread.start()
        }
    }

    private func serve(_ descriptor: Int32) {
        defer {
            condition.lock()
            connections.remove(descriptor)
            condition.unlock()
            Darwin.close(descriptor)
            threadExited()
        }
        guard greet(descriptor) else { return }
        while true {
            do {
                try VolumeWireCodec.waitReadable(descriptor, deadline: .distantFuture)
                let (request, payload) = try VolumeWireCodec.read(
                    VolumeRequest.self,
                    from: descriptor,
                    deadline: Self.deadline()
                )
                let reply: (VolumeResponse, Data)
                if case .hello = request {
                    reply = (.failure(errno: EINVAL, message: "repeated hello"), Data())
                } else {
                    reply = handler.handle(request, payload: payload)
                }
                try send(reply, to: descriptor)
            } catch {
                return
            }
        }
    }

    /// Reads the hello and answers it. False closes the connection.
    private func greet(_ descriptor: Int32) -> Bool {
        let deadline = Self.deadline()
        guard let (request, _) = try? VolumeWireCodec.read(VolumeRequest.self, from: descriptor, deadline: deadline) else {
            return false
        }
        guard case .hello(let version, let offered) = request else {
            reject(descriptor, "expected hello", deadline: deadline)
            return false
        }
        guard version == VolumeWire.version else {
            reject(descriptor, "unsupported protocol version \(version)", deadline: deadline)
            return false
        }
        guard Self.constantTimeEqual(offered, token) else {
            reject(descriptor, "bad token", deadline: deadline)
            return false
        }
        do {
            try VolumeWireCodec.write(VolumeResponse.hello(handler.volumeInfo()), to: descriptor, deadline: deadline)
            return true
        } catch {
            return false
        }
    }

    private func reject(_ descriptor: Int32, _ message: String, deadline: DispatchTime) {
        try? VolumeWireCodec.write(
            VolumeResponse.failure(errno: EACCES, message: message),
            to: descriptor,
            deadline: deadline
        )
    }

    private func send(_ reply: (VolumeResponse, Data), to descriptor: Int32) throws {
        let deadline = Self.deadline()
        do {
            try VolumeWireCodec.write(reply.0, payload: reply.1, to: descriptor, deadline: deadline)
        } catch VolumeWireCodecError.oversize {
            // Nothing was sent yet; the request still gets exactly one reply.
            try VolumeWireCodec.write(
                VolumeResponse.failure(errno: EIO, message: "reply over the size limit"),
                to: descriptor,
                deadline: deadline
            )
        }
    }

    private func threadExited() {
        condition.lock()
        threads -= 1
        condition.broadcast()
        condition.unlock()
    }

    private static func deadline() -> DispatchTime {
        .now() + .nanoseconds(Int(messageTimeout * 1_000_000_000))
    }

    /// Compares the UTF-8 bytes without an early exit on the first difference.
    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference: UInt8 = left.count == right.count ? 0 : 1
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= a ^ b
        }
        return difference == 0
    }
}
