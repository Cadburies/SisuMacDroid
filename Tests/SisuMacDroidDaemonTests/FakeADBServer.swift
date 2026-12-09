import Darwin
import Foundation
@testable import SisuMacDroidDaemon

struct FakeSyncEntry {
    let name: Data
    let mode: UInt32
    let size: UInt32
    let mtime: UInt32

    init(
        name: String,
        isDirectory: Bool = false,
        size: UInt32 = 0,
        mtime: UInt32 = 0
    ) {
        self.name = Data(name.utf8)
        self.mode = isDirectory ? 0o040755 : 0o100644
        self.size = size
        self.mtime = mtime
    }
}

/// Test-only loopback ADB server. It records every host request so tests can
/// prove the client never sends `host:kill` or disconnects an unowned endpoint.
final class FakeADBServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var stopSignal: DispatchSemaphore?
    private var requestLog: [String] = []
    private var syncRequestLog: [String] = []

    private(set) var port: UInt16 = 0
    var devicesText = "List of devices attached\n"
    var shellText = "hello\n"
    var failAllHostServices = false
    var silent = false
    var silentSyncAttempts = 0
    var syncDirectories: [String: [FakeSyncEntry]] = [:]
    var syncFiles: [String: Data] = [:]
    var syncChunkSize = 4
    var syncDropAfterFirstChunk = false
    /// Opt-in coherent filesystem shared by sync LIST/RECV/STAT/SEND and the
    /// shell v2 templates. When nil, the legacy dictionaries above are used.
    var fileSystem: FakeFileSystem?
    /// When set, SEND consumes the upload and answers FAIL with this text
    /// without creating anything (adbd removes its partial file).
    var sendFailure: String?
    var shellStdoutChunkSize = 40_000
    private var shellLog: [FakeShellCall] = []
    /// The companion's abstract socket: off → adbd answers FAIL.
    var clipboardListening = true
    var clipboardReply = "OK\n"
    private var clipboardLog: [String] = []
    var clipboardTexts: [String] { lock.withLock { clipboardLog } }

    var shellCalls: [FakeShellCall] {
        lock.lock()
        defer { lock.unlock() }
        return shellLog
    }

    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return requestLog
    }

    var syncRequests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return syncRequestLog
    }

    func start() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw NSError(domain: "FakeADBServer", code: Int(errno))
        }

        var reuse: Int32 = 1
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &address.sin_addr) }

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(
                    descriptor,
                    sockaddrPointer,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw NSError(domain: "FakeADBServer", code: Int(code))
        }
        guard Darwin.listen(descriptor, 5) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw NSError(domain: "FakeADBServer", code: Int(code))
        }

        var boundAddress = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(descriptor, sockaddrPointer, &boundLength)
            }
        }
        guard nameResult == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw NSError(domain: "FakeADBServer", code: Int(code))
        }

        port = UInt16(bigEndian: boundAddress.sin_port)

        let signal = DispatchSemaphore(value: 0)
        lock.lock()
        listenFD = descriptor
        running = true
        stopSignal = signal
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.acceptLoop(descriptor: descriptor, signal: signal)
        }
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        let descriptor = listenFD
        listenFD = -1
        let signal = stopSignal
        stopSignal = nil
        lock.unlock()

        if descriptor >= 0 {
            shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
        _ = signal?.wait(timeout: .now() + 2)
    }

    private func acceptLoop(descriptor: Int32, signal: DispatchSemaphore) {
        defer { signal.signal() }

        while true {
            lock.lock()
            let isRunning = running
            lock.unlock()
            guard isRunning else { return }

            var pollDescriptor = pollfd(
                fd: descriptor,
                events: Int16(POLLIN),
                revents: 0
            )
            let ready = poll(&pollDescriptor, 1, 100)
            guard ready > 0 else { continue }

            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { continue }
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                client,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )
            Thread { [weak self] in
                self?.handle(client)
                Darwin.close(client)
            }.start()
        }
    }

    private func handle(_ descriptor: Int32) {
        setReceiveTimeout(descriptor, seconds: 2)

        while true {
            guard let frame = readFrame(descriptor) else { return }
            let request = String(decoding: frame, as: UTF8.self)

            lock.lock()
            requestLog.append(request)
            let shouldFail = failAllHostServices
            let shouldBeSilent = silent
            let devices = devicesText
            let shell = shellText
            var silentSync = false
            if request == "sync:", silentSyncAttempts > 0 {
                silentSyncAttempts -= 1
                silentSync = true
            }
            lock.unlock()

            if shouldBeSilent || silentSync {
                Thread.sleep(forTimeInterval: 1)
                return
            }
            if shouldFail, request.hasPrefix("host:") {
                writeFailure(descriptor, message: "forced failure")
                return
            }

            switch request {
            case "host:version":
                writeOkay(descriptor, payload: Data("0029".utf8))

            case "host:devices-l", "host:devices":
                writeOkay(descriptor, payload: Data(devices.utf8))

            case "host:track-devices":
                writeOkay(descriptor, payload: Data(devices.utf8))
                var sent = devices
                while true {
                    Thread.sleep(forTimeInterval: 0.02)
                    lock.lock()
                    let current = devicesText
                    let stopped = !running
                    lock.unlock()
                    if stopped { return }
                    guard current != sent else { continue }
                    sent = current
                    var frame = Data(String(format: "%04x", current.utf8.count).utf8)
                    frame.append(Data(current.utf8))
                    guard Darwin.write(descriptor, [UInt8](frame), frame.count) == frame.count else { return }
                }

            case let service where service.hasPrefix("host:transport:"):
                writeOkay(descriptor, payload: nil)

            case let service where service.hasPrefix("shell,v2,raw:"):
                writeOkay(descriptor, payload: nil)
                handleShellV2(descriptor, command: String(service.dropFirst("shell,v2,raw:".count)))
                return

            case let service where service.hasPrefix("shell:"):
                writeOkay(descriptor, payload: nil)
                writeAll(descriptor, Data(shell.utf8))
                return

            case "sync:":
                writeOkay(descriptor, payload: nil)
                handleSync(descriptor)
                return

            case "localabstract:sisumacdroid-clipboard":
                lock.lock()
                let listening = clipboardListening
                let reply = clipboardReply
                lock.unlock()
                guard listening else {
                    writeFailure(descriptor, message: "closed")
                    return
                }
                writeOkay(descriptor, payload: nil)
                guard let header = readExactly(descriptor, count: 9) else { return }
                let length = Int(header[5]) << 24 | Int(header[6]) << 16 | Int(header[7]) << 8 | Int(header[8])
                guard let body = readExactly(descriptor, count: length) else { return }
                lock.lock()
                clipboardLog.append(String(decoding: body, as: UTF8.self))
                lock.unlock()
                writeAll(descriptor, Data(reply.utf8))
                return

            case let service where service.hasPrefix("host:pair:"):
                // Real adb: OKAY for the request, then OKAY/FAIL + message.
                let fields = service.dropFirst("host:pair:".count).split(separator: ":", maxSplits: 1)
                writeOkay(descriptor, payload: nil)
                if fields.first == "123456" {
                    writeOkay(descriptor, payload: Data("Successfully paired to \(fields.last ?? "") [guid=adb-FAKE-1]".utf8))
                } else if fields.first == "999999" {
                    writeFailure(descriptor, message: "Failed: Unable to start pairing client.")
                } else {
                    writeFailure(descriptor, message: "Failed: Wrong password or connection was dropped.")
                }
                return

            case let service where service.hasPrefix("host:connect:"):
                writeOkay(descriptor, payload: Data("connected".utf8))

            case let service where service.hasPrefix("host:disconnect:"):
                writeOkay(descriptor, payload: Data("disconnected".utf8))

            default:
                writeFailure(descriptor, message: "unknown service")
                return
            }
        }
    }

    private func handleSync(_ descriptor: Int32) {
        while true {
            guard let header = readExactly(descriptor, count: 8) else { return }
            let id = String(decoding: header.prefix(4), as: UTF8.self)
            let length = uint32LE(header, at: 4)

            if id == "QUIT" { return }
            guard id == "LIST" || id == "RECV" || id == "STAT" || id == "SEND" else {
                writeSyncFailure(descriptor, message: "unknown sync command")
                return
            }
            guard length <= 1024,
                  let pathData = readExactly(descriptor, count: Int(length)) else {
                return
            }
            let path = String(decoding: pathData, as: UTF8.self)

            lock.lock()
            syncRequestLog.append("\(id) \(path)")
            let directories = syncDirectories
            let files = syncFiles
            let chunkSize = max(1, syncChunkSize)
            let dropAfterFirstChunk = syncDropAfterFirstChunk
            let fileSystem = self.fileSystem
            let sendFailure = self.sendFailure
            lock.unlock()

            if let fileSystem {
                guard handleFileSystemSync(
                    descriptor,
                    id: id,
                    pathData: pathData,
                    fileSystem: fileSystem,
                    chunkSize: chunkSize,
                    sendFailure: sendFailure
                ) else { return }
                continue
            }
            guard id != "SEND" else {
                writeSyncFailure(descriptor, message: "SEND needs a fake file system")
                return
            }

            if id == "STAT" {
                let mode: UInt32
                let size: UInt32
                let mtime: UInt32
                if directories[path] != nil {
                    mode = 0o040755
                    size = 0
                    mtime = 0
                } else if let data = files[path] {
                    mode = 0o100644
                    size = UInt32(data.count)
                    mtime = 0
                } else {
                    mode = 0
                    size = 0
                    mtime = 0
                }
                var packet = Data("STAT".utf8)
                appendUInt32LE(mode, to: &packet)
                appendUInt32LE(size, to: &packet)
                appendUInt32LE(mtime, to: &packet)
                writeAll(descriptor, packet)
                continue
            }

            if id == "LIST" {
                for entry in directories[path] ?? [] {
                    var packet = Data("DENT".utf8)
                    appendUInt32LE(entry.mode, to: &packet)
                    appendUInt32LE(entry.size, to: &packet)
                    appendUInt32LE(entry.mtime, to: &packet)
                    appendUInt32LE(UInt32(entry.name.count), to: &packet)
                    packet.append(entry.name)
                    writeAll(descriptor, packet)
                }
                // Match adbd: LIST's DONE is a full 20-byte dent record.
                var done = Data("DONE".utf8)
                done.append(Data(count: 16))
                writeAll(descriptor, done)
                continue
            }

            guard let data = files[path] else {
                writeSyncFailure(descriptor, message: "open failed: No such file or directory")
                continue
            }

            if dropAfterFirstChunk {
                if !data.isEmpty {
                    let count = min(chunkSize, data.count)
                    writeSyncData(descriptor, data.subdata(in: 0..<count))
                }
                return
            }

            var offset = 0
            while offset < data.count {
                let count = min(chunkSize, data.count - offset)
                writeSyncData(descriptor, data.subdata(in: offset..<(offset + count)))
                offset += count
            }
            writeSyncDone(descriptor)
        }
    }

    /// Serves one sync request from `fileSystem`; false ends the session.
    private func handleFileSystemSync(
        _ descriptor: Int32,
        id: String,
        pathData: Data,
        fileSystem: FakeFileSystem,
        chunkSize: Int,
        sendFailure: String?
    ) -> Bool {
        switch id {
        case "STAT":
            let record = fileSystem.stat(pathData)
            var packet = Data("STAT".utf8)
            appendUInt32LE(record?.mode ?? 0, to: &packet)
            appendUInt32LE(record?.size ?? 0, to: &packet)
            appendUInt32LE(record?.mtime ?? 0, to: &packet)
            writeAll(descriptor, packet)

        case "LIST":
            for entry in fileSystem.list(pathData) ?? [] {
                var packet = Data("DENT".utf8)
                appendUInt32LE(entry.mode, to: &packet)
                appendUInt32LE(entry.size, to: &packet)
                appendUInt32LE(entry.mtime, to: &packet)
                appendUInt32LE(UInt32(entry.name.count), to: &packet)
                packet.append(entry.name)
                writeAll(descriptor, packet)
            }
            var done = Data("DONE".utf8)
            done.append(Data(count: 16))
            writeAll(descriptor, done)

        case "RECV":
            guard let data = fileSystem.file(pathData) else {
                writeSyncFailure(descriptor, message: "open failed: No such file or directory")
                return true
            }
            var offset = 0
            while offset < data.count {
                let count = min(chunkSize, data.count - offset)
                writeSyncData(descriptor, data.subdata(in: offset..<(offset + count)))
                offset += count
            }
            writeSyncDone(descriptor)

        default: // SEND "<path>,<mode>"
            guard let comma = pathData.lastIndex(of: UInt8(ascii: ",")) else {
                writeSyncFailure(descriptor, message: "missing mode")
                return false
            }
            let path = Data(pathData[pathData.startIndex..<comma])
            var content = Data()
            var mtime: UInt32 = 0
            while true {
                guard let header = readExactly(descriptor, count: 8) else { return false }
                let packetID = String(decoding: header.prefix(4), as: UTF8.self)
                let word = uint32LE(header, at: 4)
                if packetID == "DONE" {
                    mtime = word
                    break
                }
                guard packetID == "DATA", word <= 64 * 1024,
                      let chunk = readExactly(descriptor, count: Int(word)) else {
                    writeSyncFailure(descriptor, message: "bad SEND packet")
                    return false
                }
                content.append(chunk)
            }
            if let sendFailure {
                writeSyncFailure(descriptor, message: sendFailure)
                return true
            }
            if let message = fileSystem.writeFile(path, content: content, mtime: mtime) {
                writeSyncFailure(descriptor, message: message)
                return true
            }
            var okay = Data("OKAY".utf8)
            appendUInt32LE(0, to: &okay)
            writeAll(descriptor, okay)
        }
        return true
    }

    /// Recognises exactly the transport's fixed templates. Anything else is
    /// exit 127. Every command and its stdin are recorded.
    private func handleShellV2(_ descriptor: Int32, command: String) {
        var stdin = Data()
        while true {
            guard let header = readExactly(descriptor, count: 5) else { return }
            let id = header[header.startIndex]
            let length = Int(uint32LE(header, at: 1))
            guard length <= 1024 * 1024,
                  let payload = readExactly(descriptor, count: length) else { return }
            if id == 0 { stdin.append(payload) }
            if id == 4 { break }
        }

        lock.lock()
        shellLog.append(FakeShellCall(command: command, stdin: stdin))
        let fileSystem = self.fileSystem
        let chunkSize = max(1, shellStdoutChunkSize)
        lock.unlock()

        var arguments = stdin.split(separator: 0, omittingEmptySubsequences: false).map { Data($0) }
        if arguments.last?.isEmpty == true { arguments.removeLast() }

        guard let fileSystem else {
            finishShell(descriptor, stderr: "no fake file system\n", exit: 127)
            return
        }

        let mutations: [String: (String, (Data) -> String?)] = [
            "xargs -0 mkdir --": ("mkdir", fileSystem.makeDirectory),
            "xargs -0 rm --": ("rm", fileSystem.removeFile),
            "xargs -0 rmdir --": ("rmdir", fileSystem.removeDirectory),
        ]
        if let (tool, operation) = mutations[command] {
            var stderr = ""
            for argument in arguments {
                if let message = operation(argument) {
                    stderr += "\(tool): '\(String(decoding: argument, as: UTF8.self))': \(message)\n"
                }
            }
            // xargs reports a failing command as 123.
            finishShell(descriptor, stderr: stderr, exit: stderr.isEmpty ? 0 : 123)
            return
        }

        if command == "xargs -0 mv -f -T --" {
            guard arguments.count == 2 else {
                finishShell(descriptor, stderr: "mv: needs exactly 2 arguments with -T\n", exit: 123)
                return
            }
            if let message = fileSystem.rename(arguments[0], to: arguments[1]) {
                finishShell(descriptor, stderr: "mv: rename: \(message)\n", exit: 123)
            } else {
                finishShell(descriptor, stderr: "", exit: 0)
            }
            return
        }

        let prefix = "xargs -0 sh -c 'exec dd if=\"$1\" bs=65536 skip="
        let suffix = " 2>/dev/null' sh"
        if command.hasPrefix(prefix), command.hasSuffix(suffix),
           let block = UInt64(command.dropFirst(prefix.count).dropLast(suffix.count)),
           arguments.count == 1 {
            guard let data = fileSystem.file(arguments[0]) else {
                finishShell(descriptor, stderr: "", exit: 123)
                return
            }
            var offset = Int(min(block * 65_536, UInt64(data.count)))
            while offset < data.count {
                let count = min(chunkSize, data.count - offset)
                guard writeShellPacket(descriptor, id: 1, data.subdata(in: offset..<(offset + count))) else {
                    return
                }
                offset += count
            }
            finishShell(descriptor, stderr: "", exit: 0)
            return
        }

        if command == ADBFileTransport.storageSpaceCommand, arguments.count == 1 {
            guard writeShellPacket(descriptor, id: 1, Data("4096 1000 250\n".utf8)) else { return }
            finishShell(descriptor, stderr: "", exit: 0)
            return
        }

        // Only the exact command the transport builds for some date.
        if let at = command.range(of: "-d @"), let end = command.range(of: " -- ", range: at.upperBound..<command.endIndex),
           let seconds = Double(command[at.upperBound..<end.lowerBound]),
           command == ADBFileTransport.setModifiedCommand(Date(timeIntervalSince1970: seconds)),
           arguments.count == 1 {
            if fileSystem.setModified(arguments[0], mtime: UInt32(seconds)) {
                finishShell(descriptor, stderr: "", exit: 0)
            } else {
                finishShell(descriptor, stderr: "\(String(decoding: arguments[0], as: UTF8.self)): No such file or directory\n", exit: 123)
            }
            return
        }

        finishShell(descriptor, stderr: "fake: command not allowed\n", exit: 127)
    }

    private func finishShell(_ descriptor: Int32, stderr: String, exit: UInt8) {
        if !stderr.isEmpty {
            _ = writeShellPacket(descriptor, id: 2, Data(stderr.utf8))
        }
        _ = writeShellPacket(descriptor, id: 3, Data([exit]))
    }

    private func writeShellPacket(_ descriptor: Int32, id: UInt8, _ payload: Data) -> Bool {
        var packet = Data([id])
        appendUInt32LE(UInt32(payload.count), to: &packet)
        packet.append(payload)
        return writeAll(descriptor, packet)
    }

    private func writeSyncData(_ descriptor: Int32, _ data: Data) {
        var packet = Data("DATA".utf8)
        appendUInt32LE(UInt32(data.count), to: &packet)
        packet.append(data)
        writeAll(descriptor, packet)
    }

    private func writeSyncDone(_ descriptor: Int32) {
        var packet = Data("DONE".utf8)
        appendUInt32LE(0, to: &packet)
        writeAll(descriptor, packet)
    }

    private func writeSyncFailure(_ descriptor: Int32, message: String) {
        let payload = Data(message.utf8)
        var packet = Data("FAIL".utf8)
        appendUInt32LE(UInt32(payload.count), to: &packet)
        packet.append(payload)
        writeAll(descriptor, packet)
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

    private func setReceiveTimeout(_ descriptor: Int32, seconds: Int) {
        var timeout = timeval()
        timeout.tv_sec = seconds
        timeout.tv_usec = 0
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }

    private func readFrame(_ descriptor: Int32) -> Data? {
        guard let header = readExactly(descriptor, count: 4),
              let text = String(data: header, encoding: .ascii),
              let length = Int(text, radix: 16),
              length <= 1024 * 1024 else {
            return nil
        }
        return readExactly(descriptor, count: length)
    }

    private func readExactly(_ descriptor: Int32, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            var buffer = [UInt8](repeating: 0, count: count - result.count)
            let readCount = recv(descriptor, &buffer, buffer.count, 0)
            if readCount == 0 { return nil }
            if readCount < 0 {
                if errno == EINTR { continue }
                return nil
            }
            result.append(contentsOf: buffer[0..<readCount])
        }
        return result
    }

    private func writeOkay(_ descriptor: Int32, payload: Data?) {
        writeAll(descriptor, Data("OKAY".utf8))
        guard let payload else { return }
        var frame = Data(String(format: "%04x", payload.count).utf8)
        frame.append(payload)
        writeAll(descriptor, frame)
    }

    private func writeFailure(_ descriptor: Int32, message: String) {
        let payload = Data(message.utf8)
        var frame = Data("FAIL".utf8)
        frame.append(Data(String(format: "%04x", payload.count).utf8))
        frame.append(payload)
        writeAll(descriptor, frame)
    }

    @discardableResult
    private func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let written = send(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset,
                    0
                )
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }
}

struct FakeShellCall: Equatable {
    let command: String
    let stdin: Data
}

/// In-memory POSIX-like tree keyed by absolute path BYTES (never `String`
/// equality, so NFC and NFD names are different entries). Thread-safe.
final class FakeFileSystem: @unchecked Sendable {
    enum Node: Equatable {
        case file(Data, mtime: UInt32)
        case directory(mtime: UInt32)
    }

    struct Record {
        let name: Data
        let mode: UInt32
        let size: UInt32
        let mtime: UInt32
    }

    private let lock = NSLock()
    private var nodes: [Data: Node] = [:]

    init(root: String = "/sdcard") {
        nodes[Data(root.utf8)] = .directory(mtime: 0)
    }

    // MARK: Test setup and inspection (String paths are encoded as UTF-8 bytes)

    func addDirectory(_ path: String, mtime: UInt32 = 0) {
        locked { nodes[Data(path.utf8)] = .directory(mtime: mtime) }
    }

    func addFile(_ path: String, _ content: Data, mtime: UInt32 = 0) {
        locked { nodes[Data(path.utf8)] = .file(content, mtime: mtime) }
    }

    func node(_ path: String) -> Node? {
        locked { nodes[Data(path.utf8)] }
    }

    func content(_ path: String) -> Data? {
        file(Data(path.utf8))
    }

    /// Every path, as raw bytes.
    var allPaths: [Data] {
        locked { Array(nodes.keys) }
    }

    // MARK: Device-side operations (path bytes; non-nil return is an errno text)

    func stat(_ path: Data) -> (mode: UInt32, size: UInt32, mtime: UInt32)? {
        locked {
            switch nodes[path] {
            case .file(let data, let mtime): return (0o100644, UInt32(data.count), mtime)
            case .directory(let mtime): return (0o040755, 0, mtime)
            case nil: return nil
            }
        }
    }

    func file(_ path: Data) -> Data? {
        locked {
            if case .file(let data, _) = nodes[path] { return data }
            return nil
        }
    }

    /// `.`, `..`, then children; nil when `path` is not a directory.
    func list(_ path: Data) -> [Record]? {
        locked {
            guard case .directory = nodes[path] else { return nil }
            var records = [
                Record(name: Data(".".utf8), mode: 0o040755, size: 0, mtime: 0),
                Record(name: Data("..".utf8), mode: 0o040755, size: 0, mtime: 0),
            ]
            for (key, node) in nodes {
                guard let name = childName(key, of: path) else { continue }
                switch node {
                case .file(let data, let mtime):
                    records.append(Record(name: name, mode: 0o100644, size: UInt32(data.count), mtime: mtime))
                case .directory(let mtime):
                    records.append(Record(name: name, mode: 0o040755, size: 0, mtime: mtime))
                }
            }
            return records
        }
    }

    func writeFile(_ path: Data, content: Data, mtime: UInt32) -> String? {
        locked {
            if let error = parentError(path) { return error }
            if case .directory = nodes[path] { return "Is a directory" }
            nodes[path] = .file(content, mtime: mtime)
            return nil
        }
    }

    /// False when nothing is at `path`.
    func setModified(_ path: Data, mtime: UInt32) -> Bool {
        locked {
            switch nodes[path] {
            case .file(let data, _): nodes[path] = .file(data, mtime: mtime)
            case .directory: nodes[path] = .directory(mtime: mtime)
            case nil: return false
            }
            return true
        }
    }

    func makeDirectory(_ path: Data) -> String? {
        locked {
            if nodes[path] != nil { return "File exists" }
            if let error = parentError(path) { return error }
            nodes[path] = .directory(mtime: 0)
            return nil
        }
    }

    func removeFile(_ path: Data) -> String? {
        locked {
            switch nodes[path] {
            case nil: return "No such file or directory"
            case .directory: return "Is a directory"
            case .file:
                nodes[path] = nil
                return nil
            }
        }
    }

    func removeDirectory(_ path: Data) -> String? {
        locked {
            switch nodes[path] {
            case nil: return "No such file or directory"
            case .file: return "Not a directory"
            case .directory:
                if hasChildren(path) { return "Directory not empty" }
                nodes[path] = nil
                return nil
            }
        }
    }

    /// rename(2): replaces a file, or an empty directory with a directory.
    func rename(_ source: Data, to destination: Data) -> String? {
        locked {
            guard let moving = nodes[source] else { return "No such file or directory" }
            if let error = parentError(destination) { return error }
            if source == destination { return nil }
            if case .directory = moving, isDescendant(destination, of: source) {
                return "Invalid argument"
            }
            switch (moving, nodes[destination]) {
            case (_, nil):
                break
            case (.file, .directory?):
                return "Is a directory"
            case (.directory, .file?):
                return "Not a directory"
            case (.directory, .directory?):
                if hasChildren(destination) { return "Directory not empty" }
            case (.file, .file?):
                break
            }
            var moved: [Data: Node] = [destination: moving]
            nodes[source] = nil
            for (key, node) in nodes where isDescendant(key, of: source) {
                moved[destination + key.dropFirst(source.count)] = node
                nodes[key] = nil
            }
            nodes.merge(moved) { _, new in new }
            return nil
        }
    }

    // MARK: Helpers (call with the lock held)

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func parentError(_ path: Data) -> String? {
        guard let slash = path.lastIndex(of: UInt8(ascii: "/")) else { return "Invalid argument" }
        let parent = Data(path[path.startIndex..<slash])
        switch nodes[parent] {
        case .directory: return nil
        case .file: return "Not a directory"
        case nil: return "No such file or directory"
        }
    }

    private func childName(_ key: Data, of directory: Data) -> Data? {
        let prefix = directory + Data("/".utf8)
        guard key.count > prefix.count, key.starts(with: prefix) else { return nil }
        let rest = key.dropFirst(prefix.count)
        return rest.contains(UInt8(ascii: "/")) ? nil : Data(rest)
    }

    private func isDescendant(_ key: Data, of directory: Data) -> Bool {
        let prefix = directory + Data("/".utf8)
        return key.count > prefix.count && key.starts(with: prefix)
    }

    private func hasChildren(_ directory: Data) -> Bool {
        nodes.keys.contains { isDescendant($0, of: directory) }
    }
}
