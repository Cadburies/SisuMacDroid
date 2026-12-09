import XCTest
import SisuMacDroidDaemon

final class ADBHostClientTests: XCTestCase {
    func testServerVersion() throws {
        let server = try makeServer()
        defer { server.stop() }
        let client = makeClient(server)

        XCTAssertEqual(try client.serverVersion(), 0x29)
        XCTAssertEqual(server.requests, ["host:version"])
    }

    func testDevicesListParsesFields() throws {
        let server = try makeServer(
            devicesText: "List of devices attached\nR5CX0000AB12\tdevice usb:1-2 product:e3quew model:SM_S928U1 device:e3q transport_id:2\n"
        )
        defer { server.stop() }
        let client = makeClient(server)

        let devices = try client.devices()
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0].serial, "R5CX0000AB12")
        XCTAssertEqual(devices[0].state, "device")
        XCTAssertEqual(devices[0].model, "SM_S928U1")
        XCTAssertEqual(devices[0].transportID, 2)
        XCTAssertTrue(devices[0].isOnline)
    }

    func testShellReadsRealAdbFraming() throws {
        let server = try makeServer()
        server.shellText = "hello from shell\n"
        defer { server.stop() }
        let client = makeClient(server)

        let result = try client.shell(
            serial: "R5CX0000AB12",
            command: "echo hello"
        )
        XCTAssertEqual(result.output, "hello from shell\n")
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(
            server.requests,
            ["host:transport:R5CX0000AB12", "shell:echo hello"]
        )
    }

    func testClientNeverSendsKillOrUSBDisconnect() throws {
        let server = try makeServer()
        defer { server.stop() }
        let client = makeClient(server)

        _ = try client.devices()
        _ = try client.shell(serial: "R5CX0000AB12", command: "echo ok")
        client.release()

        XCTAssertFalse(server.requests.contains("host:kill"))
        XCTAssertFalse(server.requests.contains { $0.hasPrefix("host:disconnect:") })
    }

    func testServerFailureIsSurfaced() throws {
        let server = try makeServer()
        server.failAllHostServices = true
        defer { server.stop() }
        let client = makeClient(server)

        XCTAssertThrowsError(try client.serverVersion()) { error in
            XCTAssertEqual(error as? ADBError, .serverFailure("forced failure"))
        }
    }

    func testTimeoutIsSurfaced() throws {
        let server = try makeServer()
        server.silent = true
        defer { server.stop() }
        let client = makeClient(server, timeout: 0.3)

        XCTAssertThrowsError(try client.serverVersion()) { error in
            XCTAssertEqual(error as? ADBError, .timeout)
        }
    }

    func testServerRestartIsSurvivedByANewRequest() throws {
        let server = try makeServer()
        let client = makeClient(server, timeout: 1)
        XCTAssertEqual(try client.serverVersion(), 0x29)

        server.stop()
        XCTAssertThrowsError(try client.serverVersion())

        try server.start()
        XCTAssertEqual(try client.serverVersion(), 0x29)
        server.stop()
    }

    func testWirelessOwnershipDisconnectsOnlyOwnedEndpoint() throws {
        let server = try makeServer()
        defer { server.stop() }
        let client = makeClient(server)
        let endpoint = ADBServerEndpoint(host: "10.0.0.5", port: 5555)

        XCTAssertTrue(try client.connectWireless(endpoint))
        XCTAssertTrue(server.requests.contains("host:connect:10.0.0.5:5555"))

        client.release()
        XCTAssertTrue(server.requests.contains("host:disconnect:10.0.0.5:5555"))

        let count = server.requests.count
        client.release()
        XCTAssertEqual(server.requests.count, count)
    }

    func testPreexistingWirelessEndpointIsNotOwned() throws {
        let server = try makeServer(
            devicesText: "List of devices attached\n10.0.0.5:5555\tdevice\n"
        )
        defer { server.stop() }
        let client = makeClient(server)
        let endpoint = ADBServerEndpoint(host: "10.0.0.5", port: 5555)

        XCTAssertFalse(try client.connectWireless(endpoint))
        client.release()

        XCTAssertFalse(server.requests.contains("host:connect:10.0.0.5:5555"))
        XCTAssertFalse(server.requests.contains("host:disconnect:10.0.0.5:5555"))
    }

    func testStreamingShellDeliversChunks() throws {
        let server = try makeServer()
        server.shellText = "one\ntwo\n"
        defer { server.stop() }
        let client = makeClient(server)

        var chunks = 0
        let result = try client.streamShell(
            serial: "R5CX0000AB12",
            command: "stream",
            timeout: 2
        ) { _ in
            chunks += 1
            return true
        }

        XCTAssertGreaterThan(chunks, 0)
        XCTAssertEqual(result.output, "one\ntwo\n")
        XCTAssertFalse(result.timedOut)
    }

    func testDeviceTrackerReportsChangesAndCloses() throws {
        let server = try makeServer(devicesText: "")
        defer { server.stop() }
        let tracker = try makeClient(server).trackDevices()
        XCTAssertEqual(try tracker.next(), [])
        server.devicesText = "R5CX0000AB12\tdevice\n"
        XCTAssertEqual(try tracker.next().map(\.serial), ["R5CX0000AB12"])

        let ended = expectation(description: "reader unblocks on close")
        Thread {
            _ = try? tracker.next()
            ended.fulfill()
        }.start()
        Thread.sleep(forTimeInterval: 0.1)
        tracker.close()
        wait(for: [ended], timeout: 2)
        XCTAssertFalse(server.requests.contains("host:kill"))
    }

    private func makeServer(
        devicesText: String = "List of devices attached\n"
    ) throws -> FakeADBServer {
        let server = FakeADBServer()
        server.devicesText = devicesText
        try server.start()
        return server
    }

    private func makeClient(
        _ server: FakeADBServer,
        timeout: TimeInterval = 2
    ) -> ADBHostClient {
        ADBHostClient(
            endpoint: ADBServerEndpoint(host: "127.0.0.1", port: server.port),
            operationTimeout: timeout
        )
    }
}
