import XCTest
import SisuMacDroidCore
@testable import SisuMacDroidDaemon

private final class StubHandler: VolumeRequestHandler, @unchecked Sendable {
    let info = WireVolumeInfo(name: "Stub", isWritable: true, isCaseInsensitive: false)
    /// When set, `handle` waits on it before answering.
    let gate: DispatchSemaphore?
    /// Signalled when a gated call has started.
    let entered = DispatchSemaphore(value: 0)

    init(gate: DispatchSemaphore? = nil) {
        self.gate = gate
    }

    func volumeInfo() -> WireVolumeInfo { info }

    func handle(_ request: VolumeRequest, payload: Data) -> (VolumeResponse, Data) {
        if let gate {
            entered.signal()
            gate.wait()
        }
        switch request {
        case .write:
            // Echo the bytes back so the test can check them end to end.
            return (.written(count: UInt32(payload.count)), payload)
        case .read(let id, let offset, let length):
            return (.read(count: length), Self.bytes(id: id, offset: offset, count: Int(length)))
        case .lookup(let directory, let name):
            return (.item(WireItem(
                id: directory &+ 100,
                parentID: directory,
                name: name,
                isDirectory: false,
                size: UInt64(name.count),
                modifiedSeconds: 0,
                modifiedNanoseconds: 0
            )), Data())
        default:
            return (.failure(errno: ENOTSUP, message: "stub"), Data())
        }
    }

    static func bytes(id: UInt64, offset: UInt64, count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: UInt64($0) &+ offset &* 13 &+ id) })
    }
}

final class VolumeIPCTests: XCTestCase {
    private let token = "secret-token"

    private func startServer(_ handler: StubHandler) throws -> (VolumeServer, UInt16) {
        let server = VolumeServer(token: token, handler: handler)
        let port = try server.start()
        addTeardownBlock { server.stop() }
        return (server, port)
    }

    func testHelloAndMegabytePayloadsBothWays() throws {
        let handler = StubHandler()
        let (_, port) = try startServer(handler)
        let client = VolumeClient(port: port, token: token, timeout: 10)
        defer { client.close() }

        XCTAssertEqual(try client.connect(), handler.info)

        let megabyte = 1 << 20
        let outgoing = Data((0..<megabyte).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) })
        let (written, echoed) = try client.call(.write(id: 5, offset: 0), payload: outgoing)
        XCTAssertEqual(written, .written(count: UInt32(megabyte)))
        XCTAssertEqual(echoed, outgoing)

        let (read, incoming) = try client.call(.read(id: 5, offset: 3, length: UInt32(megabyte)))
        XCTAssertEqual(read, .read(count: UInt32(megabyte)))
        XCTAssertEqual(incoming, StubHandler.bytes(id: 5, offset: 3, count: megabyte))
    }

    func testWrongTokenIsRejected() throws {
        let (_, port) = try startServer(StubHandler())
        let client = VolumeClient(port: port, token: "wrong", timeout: 5)
        defer { client.close() }
        XCTAssertThrowsError(try client.connect()) {
            guard case .rejected = $0 as? VolumeClientError else {
                return XCTFail("unexpected \($0)")
            }
        }
        XCTAssertThrowsError(try client.call(.statistics)) {
            guard case .rejected = $0 as? VolumeClientError else {
                return XCTFail("unexpected \($0)")
            }
        }
    }

    func testNonHelloFirstMessageIsRejected() throws {
        let (_, port) = try startServer(StubHandler())
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connected, 0)
        let deadline = DispatchTime.now() + .seconds(5)
        try VolumeWireCodec.write(VolumeRequest.statistics, to: descriptor, deadline: deadline)
        let (reply, _) = try VolumeWireCodec.read(VolumeResponse.self, from: descriptor, deadline: deadline)
        guard case .failure(let code, _) = reply else {
            return XCTFail("unexpected \(reply)")
        }
        XCTAssertEqual(code, EACCES)
        XCTAssertThrowsError(try VolumeWireCodec.read(VolumeResponse.self, from: descriptor, deadline: deadline)) {
            XCTAssertEqual($0 as? VolumeWireCodecError, .closed)
        }
    }

    func testConcurrentCallsAllCorrect() throws {
        let (_, port) = try startServer(StubHandler())
        let client = VolumeClient(port: port, token: token, timeout: 10, maxConnections: 4)
        defer { client.close() }
        let failures = Failures()

        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for call in 0..<50 {
                let name = Data([UInt8(thread), 0x00, 0x0A, UInt8(call), 0xCC, 0x81])
                let directory = UInt64(thread * 1000 + call)
                do {
                    let (reply, _) = try client.call(.lookup(directory: directory, name: name))
                    guard case .item(let item) = reply,
                          item.parentID == directory,
                          item.id == directory + 100,
                          item.name == name else {
                        failures.add("thread \(thread) call \(call): \(reply)")
                        continue
                    }
                    let length = UInt32(call * 97 + thread)
                    let (read, bytes) = try client.call(.read(id: directory, offset: 1, length: length))
                    if read != .read(count: length) || bytes != StubHandler.bytes(id: directory, offset: 1, count: Int(length)) {
                        failures.add("thread \(thread) call \(call): bad read")
                    }
                } catch {
                    failures.add("thread \(thread) call \(call): \(error)")
                }
            }
        }
        XCTAssertEqual(failures.all, [])
    }

    func testStopWhileHandlerBlockedFailsTheCall() throws {
        let gate = DispatchSemaphore(value: 0)
        let handler = StubHandler(gate: gate)
        let (server, port) = try startServer(handler)
        let client = VolumeClient(port: port, token: token, timeout: 10)
        defer { client.close() }
        _ = try client.connect()

        let result = ResultBox()
        let callDone = DispatchSemaphore(value: 0)
        Thread {
            let start = Date()
            do {
                _ = try client.call(.statistics)
                result.set(nil, elapsed: Date().timeIntervalSince(start))
            } catch {
                result.set(error, elapsed: Date().timeIntervalSince(start))
            }
            callDone.signal()
        }.start()

        XCTAssertEqual(handler.entered.wait(timeout: .now() + 5), .success)
        let stopDone = DispatchSemaphore(value: 0)
        Thread {
            server.stop()
            stopDone.signal()
        }.start()

        XCTAssertEqual(callDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(result.error as? VolumeClientError, .connection(ECONNRESET))
        XCTAssertLessThan(result.elapsed, 5)

        gate.signal()
        XCTAssertEqual(stopDone.wait(timeout: .now() + 5), .success)
        XCTAssertThrowsError(try client.call(.statistics))
    }

    func testClientTimeoutHonored() throws {
        let gate = DispatchSemaphore(value: 0)
        let handler = StubHandler(gate: gate)
        let (_, port) = try startServer(handler)
        defer { gate.signal() }
        let client = VolumeClient(port: port, token: token, timeout: 0.5)
        defer { client.close() }
        _ = try client.connect()

        let start = Date()
        XCTAssertThrowsError(try client.call(.statistics)) {
            XCTAssertEqual($0 as? VolumeClientError, .timeout)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 0.45)
        XCTAssertLessThan(elapsed, 2)
    }

    func testServerStopIsIdempotent() throws {
        let server = VolumeServer(token: token, handler: StubHandler())
        server.stop()
        _ = try? server.start()
        server.stop()
        server.stop()
    }

    func testConstantTimeEqual() {
        XCTAssertTrue(VolumeServer.constantTimeEqual("abc", "abc"))
        XCTAssertFalse(VolumeServer.constantTimeEqual("abc", "abd"))
        XCTAssertFalse(VolumeServer.constantTimeEqual("abc", "abc\u{0}"))
        XCTAssertFalse(VolumeServer.constantTimeEqual("", "a"))
    }
}

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    func add(_ message: String) { lock.withLock { messages.append(message) } }
    var all: [String] { lock.withLock { messages } }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?
    private var storedElapsed: TimeInterval = .infinity
    func set(_ error: Error?, elapsed: TimeInterval) {
        lock.withLock { storedError = error; storedElapsed = elapsed }
    }
    var error: Error? { lock.withLock { storedError } }
    var elapsed: TimeInterval { lock.withLock { storedElapsed } }
}
