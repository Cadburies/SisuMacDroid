import XCTest
import SisuMacDroidCore
import SisuMacDroidDaemon

final class ADBFileTransportTests: XCTestCase {
    func testListReadsLengthDelimitedNamesAndFiltersDots() throws {
        let server = try makeServer()
        defer { server.stop() }
        server.syncDirectories["/sdcard/DCIM"] = [
            FakeSyncEntry(name: ".", isDirectory: true),
            FakeSyncEntry(name: "..", isDirectory: true),
            FakeSyncEntry(name: "Camera", isDirectory: true, size: 0, mtime: 100),
            FakeSyncEntry(name: "a\nb.txt", size: 7, mtime: 200),
            FakeSyncEntry(name: "quote\"name", size: 3),
            FakeSyncEntry(name: " leading", size: 1),
        ]
        let transport = try makeTransport(server)

        let entries = try transport.list(try DevicePath(root: "/sdcard/DCIM"))
        XCTAssertEqual(
            entries.map(\.name),
            [" leading", "Camera", "a\nb.txt", "quote\"name"]
        )
        XCTAssertEqual(entries[1].size, 0)
        XCTAssertEqual(entries[1].modified, Date(timeIntervalSince1970: 100))
        XCTAssertTrue(entries[1].isDirectory)
        XCTAssertFalse(entries[2].isDirectory)
        XCTAssertEqual(server.syncRequests, ["LIST /sdcard/DCIM"])
    }

    func testListRejectsNulNameWithoutTruncating() throws {
        let server = try makeServer()
        defer { server.stop() }
        server.syncDirectories["/sdcard/DCIM"] = [
            FakeSyncEntry(name: "bad\0name"),
        ]
        let transport = try makeTransport(server)

        XCTAssertThrowsError(
            try transport.list(try DevicePath(root: "/sdcard/DCIM"))
        ) { error in
            guard let transportError = error as? ADBTransportError,
                  case .protocolFailure = transportError else {
                return XCTFail("expected protocol failure, got \(error)")
            }
        }
    }

    func testReadStreamsBoundedChunks() throws {
        let server = try makeServer()
        defer { server.stop() }
        let payload = Data((0..<10).map(UInt8.init))
        server.syncFiles["/sdcard/DCIM/a.bin"] = payload
        server.syncChunkSize = 3
        let transport = try makeTransport(server)

        var chunks: [Data] = []
        let count = try transport.read(
            try DevicePath(root: "/sdcard/DCIM/a.bin")
        ) { chunk in
            chunks.append(chunk)
            return true
        }

        XCTAssertEqual(count, payload.count)
        XCTAssertEqual(chunks.reduce(into: Data()) { $0.append($1) }, payload)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 3 })
        XCTAssertEqual(server.syncRequests, ["RECV /sdcard/DCIM/a.bin"])
    }

    func testListMissingPathMapsNotFound() throws {
        let server = try makeServer()
        defer { server.stop() }
        let transport = try makeTransport(server)

        XCTAssertThrowsError(
            try transport.list(try DevicePath(root: "/sdcard/missing"))
        ) { error in
            XCTAssertEqual(
                error as? ADBTransportError,
                .notFound("/sdcard/missing")
            )
        }
    }

    func testListFileMapsNotDirectory() throws {
        let server = try makeServer()
        defer { server.stop() }
        server.syncFiles["/sdcard/file.txt"] = Data("x".utf8)
        let transport = try makeTransport(server)

        XCTAssertThrowsError(
            try transport.list(try DevicePath(root: "/sdcard/file.txt"))
        ) { error in
            XCTAssertEqual(
                error as? ADBTransportError,
                .notDirectory("/sdcard/file.txt")
            )
        }
    }

    func testListEmptyDirectoryReturnsEmpty() throws {
        let server = try makeServer()
        defer { server.stop() }
        server.syncDirectories["/sdcard/empty"] = []
        let transport = try makeTransport(server)

        XCTAssertEqual(
            try transport.list(try DevicePath(root: "/sdcard/empty")),
            []
        )
        XCTAssertEqual(
            server.syncRequests,
            ["LIST /sdcard/empty", "STAT /sdcard/empty"]
        )
    }

    func testDotOnlyDirectoryIsEmptyWithoutStat() throws {
        let server = try makeServer()
        defer { server.stop() }
        server.syncDirectories["/sdcard/Podcasts"] = [
            FakeSyncEntry(name: ".", isDirectory: true),
            FakeSyncEntry(name: "..", isDirectory: true),
        ]
        let transport = try makeTransport(server)

        XCTAssertEqual(try transport.list(try DevicePath(root: "/sdcard/Podcasts")), [])
        XCTAssertEqual(server.syncRequests, ["LIST /sdcard/Podcasts"])
    }

    func testReadFailureMapsNotFound() throws {
        let server = try makeServer()
        defer { server.stop() }
        let transport = try makeTransport(server)

        XCTAssertThrowsError(
            try transport.read(try DevicePath(root: "/sdcard/missing.txt")) { _ in true }
        ) { error in
            XCTAssertEqual(
                error as? ADBTransportError,
                .notFound("/sdcard/missing.txt")
            )
        }
    }

    func testReadDoesNotRetryAfterDeliveringAChunk() throws {
        let server = try makeServer()
        defer { server.stop() }
        server.syncFiles["/sdcard/drop.bin"] = Data("abcdef".utf8)
        server.syncChunkSize = 4
        server.syncDropAfterFirstChunk = true
        let transport = try makeTransport(
            server,
            retry: ADBRetryPolicy(maxAttempts: 3, delay: 0)
        )

        var chunks: [Data] = []
        XCTAssertThrowsError(
            try transport.read(try DevicePath(root: "/sdcard/drop.bin")) { chunk in
                chunks.append(chunk)
                return true
            }
        ) { error in
            guard let transportError = error as? ADBTransportError,
                  case .transport(.closed) = transportError else {
                return XCTFail("expected a closed transport, got \(error)")
            }
        }

        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(server.syncRequests.filter { $0.hasPrefix("RECV ") }.count, 1)
    }

    func testRejectsPathsOutsideRoot() throws {
        let server = try makeServer()
        defer { server.stop() }
        let transport = try makeTransport(server)

        XCTAssertThrowsError(
            try transport.list(try DevicePath(root: "/data"))
        ) { error in
            XCTAssertEqual(error as? ADBTransportError, .outsideRoot("/data"))
        }
    }

    func testRejectsOverlongSyncPath() throws {
        let server = try makeServer()
        defer { server.stop() }
        let transport = try makeTransport(server)
        let path = try DevicePath(
            root: "/sdcard",
            components: [String(repeating: "a", count: 1025)]
        )

        XCTAssertThrowsError(try transport.list(path)) { error in
            XCTAssertEqual(
                error as? ADBTransportError,
                .pathTooLong(path.string.utf8.count)
            )
        }
    }

    func testOpenRejectsMultipleOnlineDevices() throws {
        let server = try makeServer(
            devices: """
            List of devices attached
            A device usb:1-1
            B device usb:1-2
            """
        )
        defer { server.stop() }

        XCTAssertThrowsError(try makeTransport(server, serial: nil)) { error in
            XCTAssertEqual(
                error as? ADBTransportError,
                .multipleDevices(["A", "B"])
            )
        }
    }

    func testOpenPrefersUSBWhenThePhoneIsAlsoOnWiFi() throws {
        let server = try makeServer(
            devices: """
            List of devices attached
            adb-R5CX2036L1F-7KN6GO._adb-tls-connect._tcp device
            R5CX2036L1F device usb:1-1
            """
        )
        defer { server.stop() }
        let transport = try makeTransport(server, serial: nil)
        XCTAssertEqual(transport.device.serial, "R5CX2036L1F")
        XCTAssertEqual(transport.transport, .usbADB)
    }

    func testOpenClassifiesMDNSAndConnectSerialsAsWiFi() throws {
        for serial in ["adb-R5CX2036L1F-7KN6GO._adb-tls-connect._tcp", "192.168.1.20:41235"] {
            let server = try makeServer(devices: "List of devices attached\n\(serial) device\n")
            defer { server.stop() }
            XCTAssertEqual(try makeTransport(server, serial: nil).transport, .wifiADB)
        }
    }

    func testPairingSendsCodeToAdbServerAndReportsFailure() throws {
        let server = try makeServer()
        defer { server.stop() }
        let endpoint = ADBServerEndpoint(host: "127.0.0.1", port: server.port)
        let reply = try WirelessPairing.pair(address: "192.168.1.20:37099", code: "123456", server: endpoint)
        XCTAssertTrue(reply.hasPrefix("Successfully paired"))
        XCTAssertTrue(server.requests.contains("host:pair:123456:192.168.1.20:37099"))
        XCTAssertThrowsError(try WirelessPairing.pair(address: "192.168.1.20:37099", code: "000000", server: endpoint))
        XCTAssertThrowsError(try WirelessPairing.pair(address: "192.168.1.20", code: "123456", server: endpoint))
        XCTAssertThrowsError(try WirelessPairing.pair(address: "192.168.1.20:37099", code: "12345;", server: endpoint))
        XCTAssertEqual(WirelessPairing.parse("[fe80::1%en0]:5555")?.host, "fe80::1%en0")

        let found = PairingDiscovery.Service(name: "adb-R5CX-1", host: "192.168.1.21", port: 40001)
        _ = try WirelessPairing.pair(address: "", code: "123456", server: endpoint, discover: { [found] })
        XCTAssertTrue(server.requests.contains("host:pair:123456:192.168.1.21:40001"))
        XCTAssertThrowsError(try WirelessPairing.pair(address: " ", code: "123456", server: endpoint, discover: { [] }))
        XCTAssertThrowsError(try WirelessPairing.pair(address: "", code: "123456", server: endpoint, discover: { [found, found] }))
        XCTAssertThrowsError(try WirelessPairing.pair(address: "192.168.0.116:38287", code: "999999", server: endpoint)) { error in
            XCTAssertTrue(String(describing: error).contains("cannot reach the phone at 192.168.0.116:38287"))
        }
    }

    func testOpenReportsUnauthorizedDevice() throws {
        let server = try makeServer(
            devices: "List of devices attached\nA unauthorized usb:1-1\n"
        )
        defer { server.stop() }

        XCTAssertThrowsError(try makeTransport(server, serial: nil)) { error in
            XCTAssertEqual(
                error as? ADBTransportError,
                .deviceUnauthorized("A")
            )
        }
    }

    func testOpenSelectsExplicitSerialAmongMultiple() throws {
        let server = try makeServer(
            devices: """
            List of devices attached
            A device usb:1-1
            B device usb:1-2
            """
        )
        defer { server.stop() }
        server.syncDirectories["/sdcard"] = [FakeSyncEntry(name: "DCIM", isDirectory: true)]
        let client = makeClient(server)
        let transport = try ADBFileTransport.open(
            client: client,
            serial: "B",
            root: "/sdcard",
            retry: .none
        )

        XCTAssertEqual(transport.device.serial, "B")
        XCTAssertEqual(transport.transport, .usbADB)
        XCTAssertEqual(try transport.list(try DevicePath(root: "/sdcard")).count, 1)
    }

    func testListRetriesTransientTimeout() throws {
        let server = try makeServer()
        defer { server.stop() }
        server.silentSyncAttempts = 1
        server.syncDirectories["/sdcard/DCIM"] = [
            FakeSyncEntry(name: "Camera", isDirectory: true),
        ]
        let transport = try makeTransport(
            server,
            timeout: 0.2,
            retry: ADBRetryPolicy(maxAttempts: 2, delay: 1.2)
        )

        let entries = try transport.list(try DevicePath(root: "/sdcard/DCIM"))
        XCTAssertEqual(entries.map(\.name), ["Camera"])
        XCTAssertGreaterThanOrEqual(server.syncRequests.count, 1)
    }

    func testServerConnectorStartsMissingServerOnce() throws {
        let server = try makeServer()
        let port = server.port
        server.stop()

        let starts = LockedCounter()
        let connector = ADBServerConnector(
            endpoint: ADBServerEndpoint(host: "127.0.0.1", port: port),
            operationTimeout: 0.3,
            retry: ADBRetryPolicy(maxAttempts: 3, delay: 0),
            startServer: { _ in
                starts.increment()
                try server.start()
            }
        )

        let client = try connector.connect()
        XCTAssertEqual(starts.value, 1)
        XCTAssertEqual(try client.serverVersion(), 0x29)
        XCTAssertFalse(server.requests.contains("host:kill"))
        server.stop()
    }

    func testServerConnectorDoesNotStartRunningServer() throws {
        let server = try makeServer()
        defer { server.stop() }
        let connector = ADBServerConnector(
            endpoint: ADBServerEndpoint(host: "127.0.0.1", port: server.port),
            operationTimeout: 0.3,
            startServer: { _ in
                throw ADBServerStartError.startFailed("must not start")
            }
        )

        let client = try connector.connect()
        XCTAssertEqual(try client.serverVersion(), 0x29)
    }

    private func makeServer(
        devices: String = "List of devices attached\nR5CX0000AB12 device usb:1-2 product:e3qu model:SM_S928U1 device:e3q transport_id:2\n"
    ) throws -> FakeADBServer {
        let server = FakeADBServer()
        server.devicesText = devices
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

    private func makeTransport(
        _ server: FakeADBServer,
        timeout: TimeInterval = 2,
        retry: ADBRetryPolicy = .none,
        serial: String? = "R5CX0000AB12"
    ) throws -> ADBFileTransport {
        try ADBFileTransport.open(
            client: makeClient(server, timeout: timeout),
            serial: serial,
            root: "/sdcard",
            retry: retry
        )
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
