import Darwin
import Foundation
import XCTest
import SisuMacDroidCore
import SisuMacDroidDaemon

final class ControlServerTests: XCTestCase {
    private var directory: URL!
    private var socketURL: URL { directory.appendingPathComponent("c.sock") }

    override func setUpWithError() throws {
        // sun_path holds ~104 bytes; keep the path short.
        directory = URL(fileURLWithPath: "/tmp/smd-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRoundTripAndPermissions() throws {
        let server = ControlServer(url: socketURL) { command in
            ControlReply(status: DriverStatus(mode: command == .pause ? .paused : .offline), error: command == .mount ? "no phone" : nil)
        }
        try server.start()
        defer { server.stop() }

        let paused = try ControlSocket.send(.pause, to: socketURL)
        XCTAssertEqual(paused.status.mode, .paused)
        XCTAssertNil(paused.error)
        let mounted = try ControlSocket.send(.mount, to: socketURL)
        XCTAssertEqual(mounted.error, "no phone")

        let mode = try FileManager.default.attributesOfItem(atPath: socketURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testNotRunningWhenNoServer() {
        XCTAssertThrowsError(try ControlSocket.send(.status, to: socketURL)) { error in
            XCTAssertEqual(error as? ControlSocketError, .notRunning)
        }
    }

    func testSecondServerRefusedWhileFirstAnswers() throws {
        let first = ControlServer(url: socketURL) { _ in ControlReply(status: DriverStatus(mode: .offline)) }
        try first.start()
        defer { first.stop() }
        let second = ControlServer(url: socketURL) { _ in ControlReply(status: DriverStatus(mode: .offline)) }
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual(error as? ControlServerError, .alreadyRunning)
        }
    }

    func testStaleSocketFileIsReplaced() throws {
        FileManager.default.createFile(atPath: socketURL.path, contents: Data())
        let server = ControlServer(url: socketURL) { _ in ControlReply(status: DriverStatus(mode: .ejected)) }
        try server.start()
        defer { server.stop() }
        XCTAssertEqual(try ControlSocket.send(.status, to: socketURL).status.mode, .ejected)
    }

    func testStopRemovesSocket() throws {
        let server = ControlServer(url: socketURL) { _ in ControlReply(status: DriverStatus(mode: .offline)) }
        try server.start()
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }

    func testGarbageRequestGetsNoReply() throws {
        let server = ControlServer(url: socketURL) { _ in ControlReply(status: DriverStatus(mode: .offline)) }
        try server.start()
        defer { server.stop() }
        var address = try ControlSocket.address(socketURL.path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(descriptor) }
        ControlSocket.setTimeouts(descriptor, receive: 5, send: 5)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connected, 0)
        try ControlSocket.writeAll(descriptor, Data("{\"rm\":1}\n".utf8))
        shutdown(descriptor, SHUT_WR)
        XCTAssertEqual(try ControlSocket.readAll(descriptor), Data())
    }
}
