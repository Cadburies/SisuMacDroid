import XCTest
@testable import SisuMacDroidDaemon

/// Drives the real `sisumacdroid-mtp` sidecar against its filesystem-backed
/// virtual device. `scripts/gate.sh` builds it with `--features virtual-device`
/// before `swift test`.
final class MTPFileTransportTests: XCTestCase {
    private static let virtualSerial = "sisumacdroid-virtual"
    private var backing: URL!

    override func setUpWithError() throws {
        let sidecar = Self.sidecarURL
        guard FileManager.default.isExecutableFile(atPath: sidecar.path) else {
            // A hard failure, not a skip: the gate builds this before swift test.
            throw NSError(domain: "MTPFileTransportTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Missing \(sidecar.path); run cargo build "
                    + "--manifest-path Sources/SisuMacDroidMTP/Cargo.toml --features virtual-device",
            ])
        }
        backing = FileManager.default.temporaryDirectory
            .appendingPathComponent("sisumacdroid-mtp-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: backing.appendingPathComponent("DCIM/Camera"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backing.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        try Data(Self.pattern(count: 100_000)).write(to: backing.appendingPathComponent("DCIM/Camera/a.jpg"))
        try Data("hello".utf8).write(to: backing.appendingPathComponent("note.txt"))
        // Decomposed é: identity must stay these exact bytes.
        try Data("nfd".utf8).write(to: backing.appendingPathComponent("Cafe\u{301}.txt"))
    }

    override func tearDownWithError() throws {
        if let backing {
            try? FileManager.default.removeItem(at: backing)
        }
    }

    func testListsRootWithTypesSizesAndExactNameBytes() throws {
        let transport = try open()
        defer { transport.close() }
        XCTAssertEqual(transport.device.serial, Self.virtualSerial)
        let storage = try transport.primaryStorage()
        XCTAssertTrue(storage.isWritable)

        let root = try transport.list(storage: storage.id)
        XCTAssertEqual(root.map(\.name), ["Cafe\u{301}.txt", "DCIM", "Empty", "note.txt"])
        XCTAssertEqual(root[0].nameBytes, Data("Cafe\u{301}.txt".utf8))
        XCTAssertNotEqual(root[0].nameBytes, Data("Caf\u{e9}.txt".utf8))
        XCTAssertTrue(root[1].isDirectory)
        XCTAssertEqual(root[3].size, 5)
        XCTAssertFalse(root[3].isDuplicateName)
        XCTAssertTrue(root.allSatisfy(\.isValidName))

        let empty = try transport.resolve(storage: storage.id, components: ["Empty"])
        XCTAssertEqual(try transport.list(storage: storage.id, parent: empty.handle), [])
    }

    func testModifiedDateUsesGivenZoneForWallClockTime() throws {
        let path = backing.appendingPathComponent("note.txt").path
        let instant = Date(timeIntervalSince1970: 1_790_000_000)
        try FileManager.default.setAttributes([.modificationDate: instant], ofItemAtPath: path)

        let utc = try open(timeZone: TimeZone(identifier: "UTC")!)
        let entry = try utc.resolve(storage: try utc.primaryStorage().id, components: ["note.txt"])
        utc.close()
        let tortola = try open(timeZone: TimeZone(identifier: "America/Tortola")!)
        let shifted = try tortola.resolve(storage: try tortola.primaryStorage().id, components: ["note.txt"])
        tortola.close()

        // The virtual device writes wall-clock time in the Mac's zone; whichever
        // zone that is, reading it as UTC vs UTC-4 must differ by exactly 4 h.
        let utcDate = try XCTUnwrap(entry.modified)
        let tortolaDate = try XCTUnwrap(shifted.modified)
        XCTAssertEqual(tortolaDate.timeIntervalSince(utcDate), 4 * 3600)
    }

    func testReadsExactRangesAndClampsAtEOF() throws {
        let transport = try open()
        defer { transport.close() }
        let storage = try transport.primaryStorage().id
        let photo = try transport.resolve(storage: storage, components: ["DCIM", "Camera", "a.jpg"])
        XCTAssertEqual(photo.size, 100_000)

        var whole = Data()
        XCTAssertEqual(
            try transport.read(storage: storage, handle: photo.handle, offset: 0, length: 1 << 20) { whole.append($0) },
            100_000
        )
        XCTAssertEqual(whole, Data(Self.pattern(count: 100_000)))

        var tail = Data()
        XCTAssertEqual(
            try transport.read(storage: storage, handle: photo.handle, offset: 99_990, length: 64) { tail.append($0) },
            10
        )
        XCTAssertEqual(tail, Data(Self.pattern(count: 100_000).suffix(10)))

        XCTAssertEqual(
            try transport.read(storage: storage, handle: photo.handle, offset: 100_000, length: 64) { _ in
                XCTFail("no data past EOF")
            },
            0
        )
    }

    func testPathAndTypeErrorsAreTyped() throws {
        let transport = try open()
        defer { transport.close() }
        let storage = try transport.primaryStorage().id

        XCTAssertThrowsError(try transport.resolve(storage: storage, components: ["missing"])) {
            guard case MTPTransportError.notFound = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try transport.resolve(storage: storage, components: ["note.txt", "x"])) {
            guard case MTPTransportError.notDirectory = $0 else { return XCTFail("\($0)") }
        }
        let dcim = try transport.resolve(storage: storage, components: ["DCIM"])
        XCTAssertThrowsError(try transport.read(storage: storage, handle: dcim.handle, offset: 0, length: 1) { _ in }) {
            guard case MTPTransportError.isDirectory = $0 else { return XCTFail("\($0)") }
        }
        // The session survives device-reported errors.
        XCTAssertEqual(try transport.resolve(storage: storage, components: ["note.txt"]).size, 5)
    }

    func testReadOnlyStorageIsReported() throws {
        let transport = try open(extraArguments: ["--virtual-read-only"])
        defer { transport.close() }
        XCTAssertFalse(try transport.primaryStorage().isWritable)
    }

    func testRefusesWhileADBIsOnlineForSamePhone() throws {
        let server = try adbServer(state: "device")
        defer { server.stop() }
        XCTAssertThrowsError(try open(adb: client(server))) {
            XCTAssertEqual($0 as? MTPTransportError, .adbActive(serial: Self.virtualSerial))
        }
    }

    func testOpensWhenADBIsUnauthorizedOrAnotherPhone() throws {
        let unauthorized = try adbServer(state: "unauthorized")
        defer { unauthorized.stop() }
        try open(adb: client(unauthorized)).close()

        let other = FakeADBServer()
        other.devicesText = "List of devices attached\nR5CX0000AB12 device\n"
        try other.start()
        defer { other.stop() }
        try open(adb: client(other)).close()
    }

    func testOpensWhenNoADBServerIsRunning() throws {
        let server = FakeADBServer()
        try server.start()
        let port = server.port
        server.stop()
        let missing = ADBHostClient(endpoint: ADBServerEndpoint(host: "127.0.0.1", port: port), operationTimeout: 1)
        try open(adb: missing).close()
    }

    func testCrashedSidecarFailsFastAndStaysFailed() throws {
        let transport = try open()
        defer { transport.close() }
        let storage = try transport.primaryStorage().id
        kill(transport.sidecarProcessIdentifier, SIGKILL)

        XCTAssertThrowsError(try transport.list(storage: storage)) {
            guard case MTPTransportError.sidecarExited = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try transport.list(storage: storage)) {
            guard case MTPTransportError.sidecarExited = $0 else { return XCTFail("\($0)") }
        }
    }

    func testSilentSidecarTimesOutInsteadOfHanging() throws {
        let started = Date()
        XCTAssertThrowsError(
            try MTPFileTransport.open(
                sidecar: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "sleep 30"],
                adb: nil,
                frameTimeout: 0.3
            )
        ) {
            XCTAssertEqual($0 as? MTPTransportError, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testSidecarExitMessageIsSurfaced() throws {
        XCTAssertThrowsError(
            try MTPFileTransport.open(
                sidecar: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "echo 'no usb' >&2; exit 3"],
                adb: nil
            )
        ) {
            XCTAssertEqual($0 as? MTPTransportError, .sidecarExited(status: 3, message: "no usb"))
        }
    }

    func testMissingSidecarIsALaunchError() {
        XCTAssertThrowsError(
            try MTPFileTransport.open(sidecar: URL(fileURLWithPath: "/nonexistent/sisumacdroid-mtp"), adb: nil)
        ) {
            guard case MTPTransportError.sidecarLaunch = $0 else { return XCTFail("\($0)") }
        }
    }

    // MARK: - Helpers

    private static var sidecarURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/SisuMacDroidMTP/target/debug/sisumacdroid-mtp")
    }

    private static func pattern(count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0) }
    }

    private func open(
        extraArguments: [String] = [],
        adb: ADBHostClient? = nil,
        timeZone: TimeZone = .current
    ) throws -> MTPFileTransport {
        try MTPFileTransport.open(
            sidecar: Self.sidecarURL,
            arguments: ["--virtual", backing.path] + extraArguments,
            serial: Self.virtualSerial,
            adb: adb,
            timeZone: timeZone,
            frameTimeout: 10
        )
    }

    private func adbServer(state: String) throws -> FakeADBServer {
        let server = FakeADBServer()
        server.devicesText = "List of devices attached\n\(Self.virtualSerial) \(state)\n"
        try server.start()
        return server
    }

    private func client(_ server: FakeADBServer) -> ADBHostClient {
        ADBHostClient(endpoint: ADBServerEndpoint(host: "127.0.0.1", port: server.port), operationTimeout: 2)
    }
}
