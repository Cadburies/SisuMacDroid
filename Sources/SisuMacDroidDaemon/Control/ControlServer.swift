import Darwin
import Foundation
import SisuMacDroidCore

public enum ControlServerError: Error, Equatable, Sendable {
    case socket(Int32)
    /// Another daemon already answers on this socket.
    case alreadyRunning
}

/// Serves `ControlCommand`s on the user's Unix control socket. The socket
/// sits in a 0700 directory and is itself 0600, so only this user reaches it.
public final class ControlServer: @unchecked Sendable {
    public typealias Handler = @Sendable (ControlCommand) async -> ControlReply

    private let url: URL
    private let handler: Handler
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var wakeRead: Int32 = -1
    private var wakeWrite: Int32 = -1
    private var acceptThread: Thread?

    public init(url: URL = ControlSocket.defaultURL, handler: @escaping Handler) {
        self.url = url
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard listener < 0 else { return }

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var address = try ControlSocket.address(url.path)
        if FileManager.default.fileExists(atPath: url.path) {
            // A live daemon answers; a dead one left only the file.
            if (try? ControlSocket.send(.status, to: url, timeoutSeconds: 2)) != nil {
                throw ControlServerError.alreadyRunning
            }
            try? FileManager.default.removeItem(at: url)
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlServerError.socket(errno) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        var pipeDescriptors: [Int32] = [-1, -1]
        guard bound == 0,
              chmod(url.path, 0o600) == 0,
              listen(descriptor, 8) == 0,
              pipe(&pipeDescriptors) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            try? FileManager.default.removeItem(at: url)
            throw ControlServerError.socket(code)
        }
        listener = descriptor
        wakeRead = pipeDescriptors[0]
        wakeWrite = pipeDescriptors[1]
        let thread = Thread { [self, descriptor, wake = pipeDescriptors[0], wakeWriter = pipeDescriptors[1]] in
            acceptLoop(descriptor, wake: wake, wakeWriter: wakeWriter)
        }
        thread.name = "ControlServer.accept"
        acceptThread = thread
        thread.start()
    }

    /// Stops accepting and removes the socket file. Requests already being
    /// handled finish on their own.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard listener >= 0 else { return }
        var byte: UInt8 = 0
        _ = Darwin.write(wakeWrite, &byte, 1)
        // The accept loop closes the listener and the wake pipe on exit.
        listener = -1
        wakeRead = -1
        wakeWrite = -1
        acceptThread = nil
        try? FileManager.default.removeItem(at: url)
    }

    private func acceptLoop(_ descriptor: Int32, wake: Int32, wakeWriter: Int32) {
        defer {
            Darwin.close(descriptor)
            Darwin.close(wake)
            Darwin.close(wakeWriter)
        }
        var descriptors = [
            pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let polled = poll(&descriptors, 2, -1)
            if polled < 0 {
                if errno == EINTR { continue }
                return
            }
            if descriptors[1].revents != 0 { return }
            guard descriptors[0].revents != 0 else { continue }
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { continue }
            ControlSocket.setTimeouts(client, receive: 5, send: 5)
            let handler = handler
            Task.detached {
                defer { Darwin.close(client) }
                guard let request = try? ControlSocket.readAll(client),
                      let line = request.split(separator: 0x0A).first,
                      let command = try? JSONDecoder().decode(ControlCommand.self, from: Data(line)) else {
                    return
                }
                let reply = await handler(command)
                if let data = try? JSONEncoder().encode(reply) {
                    try? ControlSocket.writeAll(client, data)
                }
            }
        }
    }
}
