import XCTest
@testable import SisuMacDroidDaemon

/// `MTPRemoteStore` against the real `sisumacdroid-mtp` sidecar serving its
/// filesystem-backed virtual device (built with `--features virtual-device`).
final class MTPRemoteStoreTests: XCTestCase {
    private var backing: URL!
    private var scratch: URL!
    private var transport: MTPFileTransport!
    private var store: MTPRemoteStore!

    override func setUpWithError() throws {
        let sidecar = Self.sidecarURL
        guard FileManager.default.isExecutableFile(atPath: sidecar.path) else {
            throw NSError(domain: "MTPRemoteStoreTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Missing \(sidecar.path); run cargo build "
                    + "--manifest-path Sources/SisuMacDroidMTP/Cargo.toml --features virtual-device",
            ])
        }
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("sisumacdroid-store-\(UUID().uuidString)")
        backing = base.appendingPathComponent("device")
        scratch = base.appendingPathComponent("local")
        try fm.createDirectory(at: backing.appendingPathComponent("DCIM/Camera"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backing.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        try Data(Self.pattern(count: 100_000)).write(to: backing.appendingPathComponent("DCIM/Camera/a.jpg"))
        try Data("in dcim".utf8).write(to: backing.appendingPathComponent("DCIM/note.txt"))
        try Data("hello".utf8).write(to: backing.appendingPathComponent("note.txt"))
        try Data("bee".utf8).write(to: backing.appendingPathComponent("b.txt"))
        try open()
    }

    override func tearDownWithError() throws {
        transport?.close()
        if let backing {
            try? FileManager.default.removeItem(at: backing.deletingLastPathComponent())
        }
    }

    func testUploadsNewFileInChunks() throws {
        let content = Data(Self.pattern(count: 2_500_000))
        let dcim = try child("DCIM", in: store.root)
        let item = try store.upload(
            from: try local(content), size: UInt64(content.count), modified: nil,
            named: "big.bin", in: dcim.ref, replacing: nil
        )
        XCTAssertEqual(item.name, "big.bin")
        XCTAssertEqual(item.size, UInt64(content.count))
        XCTAssertFalse(item.isDirectory)
        XCTAssertEqual(try readAll(item.ref), content)
        XCTAssertEqual(try names(dcim.ref), ["Camera", "big.bin", "note.txt"])
        XCTAssertEqual(try Data(contentsOf: backing.appendingPathComponent("DCIM/big.bin")), content)
        try assertNoLeftovers()
    }

    func testUploadReplacingSwapsContentWithoutLeftovers() throws {
        let note = try child("note.txt", in: store.root)
        let content = Data("brand new content".utf8)
        let item = try store.upload(
            from: try local(content), size: UInt64(content.count), modified: nil,
            named: "note.txt", in: store.root, replacing: note.ref
        )
        XCTAssertEqual(item.name, "note.txt")
        XCTAssertNotEqual(item.ref, note.ref)
        XCTAssertEqual(try readAll(item.ref), content)
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "b.txt", "note.txt"])
        XCTAssertEqual(try Data(contentsOf: backing.appendingPathComponent("note.txt")), content)
        try assertNoLeftovers()
    }

    func testUploadOntoExistingNameWithoutReplacingIsExists() throws {
        let content = Data("intruder".utf8)
        for name in ["note.txt", "NOTE.TXT"] {
            XCTAssertThrowsError(try store.upload(
                from: try local(content), size: UInt64(content.count), modified: nil,
                named: name, in: store.root, replacing: nil
            )) {
                XCTAssertEqual($0 as? RemoteStoreError, .exists(name))
            }
        }
        XCTAssertEqual(try readAll(try child("note.txt", in: store.root).ref), Data("hello".utf8))
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "b.txt", "note.txt"])
        try assertNoLeftovers()
    }

    func testMakeDirectoryCreatesAndRefusesCollisions() throws {
        let made = try store.makeDirectory(named: "New", in: store.root)
        XCTAssertTrue(made.isDirectory)
        XCTAssertEqual(try store.list(made.ref), [])
        let inner = try store.makeDirectory(named: "Inner", in: made.ref)
        XCTAssertEqual(try names(made.ref), ["Inner"])
        XCTAssertTrue(isDirectory(backing.appendingPathComponent("New/Inner")))
        XCTAssertNotEqual(inner.ref, made.ref)

        for name in ["New", "new", "note.txt"] {
            XCTAssertThrowsError(try store.makeDirectory(named: name, in: store.root)) {
                XCTAssertEqual($0 as? RemoteStoreError, .exists(name))
            }
        }
        XCTAssertThrowsError(try store.makeDirectory(named: "..", in: store.root)) {
            XCTAssertEqual($0 as? RemoteStoreError, .invalidName(".."))
        }
    }

    func testRemoveFilesAndOnlyEmptyFolders() throws {
        let dcim = try child("DCIM", in: store.root)
        XCTAssertThrowsError(try store.remove(dcim.ref, isDirectory: true)) {
            XCTAssertEqual($0 as? RemoteStoreError, .notEmpty("DCIM"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: backing.appendingPathComponent("DCIM/Camera/a.jpg").path))

        try store.remove(try child("Empty", in: store.root).ref, isDirectory: true)
        try store.remove(try child("note.txt", in: store.root).ref, isDirectory: false)
        XCTAssertEqual(try names(store.root), ["DCIM", "b.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: backing.appendingPathComponent("Empty").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backing.appendingPathComponent("note.txt").path))
    }

    func testRenameInPlaceKeepsIdentity() throws {
        let note = try child("note.txt", in: store.root)
        let renamed = try store.rename(note.ref, isDirectory: false, to: "renamed.txt", in: store.root, replacing: nil)
        XCTAssertEqual(renamed, note.ref)
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "b.txt", "renamed.txt"])
        XCTAssertEqual(try readAll(renamed), Data("hello".utf8))

        XCTAssertThrowsError(
            try store.rename(renamed, isDirectory: false, to: "B.TXT", in: store.root, replacing: nil)
        ) {
            XCTAssertEqual($0 as? RemoteStoreError, .exists("B.TXT"))
        }
        // A case-only change of its own name is not a collision.
        XCTAssertEqual(
            try store.rename(renamed, isDirectory: false, to: "Renamed.txt", in: store.root, replacing: nil),
            note.ref
        )
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "Renamed.txt", "b.txt"])
    }

    func testMoveAcrossFolders() throws {
        let camera = try child("Camera", in: try child("DCIM", in: store.root).ref)
        let photo = try child("a.jpg", in: camera.ref)
        let empty = try child("Empty", in: store.root)

        let moved = try store.rename(photo.ref, isDirectory: false, to: "a.jpg", in: empty.ref, replacing: nil)
        XCTAssertEqual(moved, photo.ref)
        XCTAssertEqual(try names(camera.ref), [])
        XCTAssertEqual(try names(empty.ref), ["a.jpg"])
        XCTAssertEqual(try readAll(moved), Data(Self.pattern(count: 100_000)))

        // Moving DCIM/note.txt to the root under another name, while the root
        // already has a note.txt, must not disturb that one.
        let dcimNote = try child("note.txt", in: try child("DCIM", in: store.root).ref)
        let relocated = try store.rename(dcimNote.ref, isDirectory: false, to: "from-dcim.txt", in: store.root, replacing: nil)
        XCTAssertEqual(relocated, dcimNote.ref)
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "b.txt", "from-dcim.txt", "note.txt"])
        XCTAssertEqual(try readAll(relocated), Data("in dcim".utf8))
        XCTAssertEqual(try readAll(try child("note.txt", in: store.root).ref), Data("hello".utf8))

        // A folder moves with its contents, but never into itself.
        let dcim = try child("DCIM", in: store.root)
        XCTAssertThrowsError(try store.rename(dcim.ref, isDirectory: true, to: "DCIM", in: camera.ref, replacing: nil)) {
            guard case RemoteStoreError.invalidName = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try store.rename(dcim.ref, isDirectory: true, to: "Photos", in: empty.ref, replacing: nil), dcim.ref)
        XCTAssertEqual(try names(empty.ref), ["Photos", "a.jpg"])
        try assertNoLeftovers()
    }

    func testRenameReplacingDestination() throws {
        let b = try child("b.txt", in: store.root)
        let note = try child("note.txt", in: store.root)
        XCTAssertThrowsError(try store.rename(b.ref, isDirectory: false, to: "note.txt", in: store.root, replacing: nil)) {
            XCTAssertEqual($0 as? RemoteStoreError, .exists("note.txt"))
        }

        XCTAssertEqual(try store.rename(b.ref, isDirectory: false, to: "note.txt", in: store.root, replacing: note.ref), b.ref)
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "note.txt"])
        XCTAssertEqual(try readAll(b.ref), Data("bee".utf8))
        XCTAssertEqual(try Data(contentsOf: backing.appendingPathComponent("note.txt")), Data("bee".utf8))

        // Across folders, replacing the same-named file in the destination.
        let dcimNote = try child("note.txt", in: try child("DCIM", in: store.root).ref)
        XCTAssertEqual(
            try store.rename(dcimNote.ref, isDirectory: false, to: "note.txt", in: store.root, replacing: b.ref),
            dcimNote.ref
        )
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "note.txt"])
        XCTAssertEqual(try readAll(try child("note.txt", in: store.root).ref), Data("in dcim".utf8))
        try assertNoLeftovers()
    }

    func testReaderDeliversExactRangesAcrossPages() throws {
        let photo = try child("a.jpg", in: try child("Camera", in: try child("DCIM", in: store.root).ref).ref)
        let reader = try store.openReader(photo.ref)
        defer { reader.close() }
        var tail = Data()
        XCTAssertEqual(try reader.read(at: 99_990, length: 64) { tail.append($0) }, 10)
        XCTAssertEqual(tail, Data(Self.pattern(count: 100_000).suffix(10)))
        XCTAssertEqual(try reader.read(at: 100_000, length: 64) { _ in XCTFail("no data past EOF") }, 0)
        var middle = Data()
        XCTAssertEqual(try reader.read(at: 1_000, length: 2_000) { middle.append($0) }, 2_000)
        XCTAssertEqual(middle, Data(Self.pattern(count: 3_000).suffix(2_000)))

        // A failing sink does not desynchronize the session.
        struct Stop: Error {}
        XCTAssertThrowsError(try reader.read(at: 0, length: 100_000) { _ in throw Stop() }) {
            XCTAssertTrue($0 is Stop)
        }
        XCTAssertEqual(try names(store.root), ["DCIM", "Empty", "b.txt", "note.txt"])

        // Larger than one sidecar read: the reader pages.
        let size = Int(MTPFileTransport.maxReadLength) + 4_096
        let big = Data(Self.pattern(count: size))
        try big.write(to: backing.appendingPathComponent("Empty/big.bin"))
        try reopen()
        let bigItem = try child("big.bin", in: try child("Empty", in: store.root).ref)
        let bigReader = try store.openReader(bigItem.ref)
        var whole = Data()
        XCTAssertEqual(try bigReader.read(at: 0, length: size + 100) { whole.append($0) }, size)
        XCTAssertEqual(whole, big)

        XCTAssertThrowsError(try store.openReader(try child("Empty", in: store.root).ref)) {
            guard case RemoteStoreError.isDirectory = $0 else { return XCTFail("\($0)") }
        }
    }

    func testDecomposedNameRoundTripsExactly() throws {
        let nfd = "Cafe\u{301}.txt"
        let content = Data("nfd".utf8)
        let item = try store.upload(
            from: try local(content), size: UInt64(content.count), modified: nil,
            named: nfd, in: store.root, replacing: nil
        )
        XCTAssertEqual(Data(item.name.utf8), Data(nfd.utf8))
        let listed = try XCTUnwrap(try store.list(store.root).first { Data($0.name.utf8) == Data(nfd.utf8) })
        XCTAssertEqual(listed.ref, item.ref)
        XCTAssertFalse(try store.list(store.root).contains { Data($0.name.utf8) == Data("Caf\u{e9}.txt".utf8) })

        let folder = try store.makeDirectory(named: "Re\u{301}sume\u{301}", in: store.root)
        XCTAssertEqual(Data(folder.name.utf8), Data("Re\u{301}sume\u{301}".utf8))
        XCTAssertEqual(
            try store.rename(item.ref, isDirectory: false, to: nfd, in: folder.ref, replacing: nil),
            item.ref
        )
        XCTAssertEqual(try store.list(folder.ref).map { Data($0.name.utf8) }, [Data(nfd.utf8)])
    }

    func testReadOnlyStorageRefusesMutations() throws {
        transport.close()
        try open(extraArguments: ["--virtual-read-only"])
        XCTAssertFalse(try store.capabilities().isWritable)
        XCTAssertThrowsError(try store.makeDirectory(named: "New", in: store.root)) {
            XCTAssertEqual($0 as? RemoteStoreError, .readOnly)
        }
        XCTAssertThrowsError(try store.remove(try child("note.txt", in: store.root).ref, isDirectory: false)) {
            XCTAssertEqual($0 as? RemoteStoreError, .readOnly)
        }
    }

    func testCapabilitiesReportStorage() throws {
        let capabilities = try store.capabilities()
        XCTAssertTrue(capabilities.isWritable)
        XCTAssertTrue(capabilities.isCaseInsensitive)
        XCTAssertEqual(capabilities.totalBytes, 1024 * 1024 * 1024)
        XCTAssertNotNil(capabilities.freeBytes)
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
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 8) }
    }

    private func open(extraArguments: [String] = []) throws {
        transport = try MTPFileTransport.open(
            sidecar: Self.sidecarURL,
            arguments: ["--virtual", backing.path] + extraArguments,
            serial: "sisumacdroid-virtual",
            adb: nil,
            frameTimeout: 10
        )
        store = MTPRemoteStore(transport: transport, storage: try transport.primaryStorage())
    }

    private func reopen() throws {
        transport.close()
        try open()
    }

    private func local(_ data: Data) throws -> URL {
        let url = scratch.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url
    }

    private func names(_ directory: RemoteRef) throws -> [String] {
        try store.list(directory).map(\.name)
    }

    private func child(_ name: String, in directory: RemoteRef) throws -> RemoteItem {
        let matches = try store.list(directory).filter { Data($0.name.utf8) == Data(name.utf8) }
        XCTAssertEqual(matches.count, 1, "\(name) in \(directory)")
        return try XCTUnwrap(matches.first)
    }

    private func readAll(_ ref: RemoteRef) throws -> Data {
        let reader = try store.openReader(ref)
        defer { reader.close() }
        var data = Data()
        var offset: UInt64 = 0
        while true {
            let got = try reader.read(at: offset, length: 1 << 20) { data.append($0) }
            if got == 0 { return data }
            offset += UInt64(got)
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    /// No temp or recovery object may survive in the listing or on disk.
    private func assertNoLeftovers(file: StaticString = #filePath, line: UInt = #line) throws {
        let onDisk = try FileManager.default.subpathsOfDirectory(atPath: backing.path)
            .filter { ($0 as NSString).lastPathComponent.hasPrefix(".sisumacdroid-") }
        XCTAssertEqual(onDisk, [], file: file, line: line)
        var pending = [store.root]
        while let directory = pending.popLast() {
            for item in try store.list(directory) {
                XCTAssertFalse(item.name.hasPrefix(".sisumacdroid-"), item.name, file: file, line: line)
                if item.isDirectory { pending.append(item.ref) }
            }
        }
    }
}
