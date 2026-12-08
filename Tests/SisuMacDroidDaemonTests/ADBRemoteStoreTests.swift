import XCTest
import SisuMacDroidCore
@testable import SisuMacDroidDaemon

final class ADBRemoteStoreTests: XCTestCase {
    private var server: FakeADBServer!
    private var fileSystem: FakeFileSystem!
    private var store: ADBRemoteStore!
    private var scratch: URL!

    override func setUpWithError() throws {
        server = FakeADBServer()
        server.devicesText = "List of devices attached\nSERIAL1 device usb:1-1\n"
        fileSystem = FakeFileSystem()
        server.fileSystem = fileSystem
        try server.start()
        let client = ADBHostClient(
            endpoint: ADBServerEndpoint(host: "127.0.0.1", port: server.port),
            operationTimeout: 2
        )
        let transport = try ADBFileTransport.open(client: client, serial: "SERIAL1", root: "/sdcard", retry: .none)
        store = ADBRemoteStore(transport: transport)
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ADBRemoteStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: - Upload

    func testUploadNewStreamsExactContentAndAppliesMtime() throws {
        let content = pattern(count: 1_500_000, seed: 7)
        let modified = Date(timeIntervalSince1970: 1_700_000_123)

        let item = try upload(content, named: "video.mp4", modified: modified)

        XCTAssertEqual(fileSystem.content("/sdcard/video.mp4"), content)
        XCTAssertEqual(fileSystem.node("/sdcard/video.mp4"), .file(content, mtime: 1_700_000_123))
        XCTAssertEqual(item.ref, .path(try DevicePath(root: "/sdcard/video.mp4")))
        XCTAssertEqual(item.name, "video.mp4")
        XCTAssertEqual(item.size, UInt64(content.count))
        XCTAssertEqual(item.modified, modified)
        XCTAssertFalse(item.isDirectory)
        assertNoTempLeft()
        XCTAssertEqual(server.shellCalls.map(\.command), ["xargs -0 mv -f -T --"])
    }

    func testUploadReplacingSwapsAtomicallyWithoutTemp() throws {
        fileSystem.addFile("/sdcard/a.txt", Data("old content".utf8), mtime: 5)
        let target = RemoteRef.path(try DevicePath(root: "/sdcard/a.txt"))

        let item = try upload(Data("new".utf8), named: "a.txt", replacing: target)

        XCTAssertEqual(fileSystem.content("/sdcard/a.txt"), Data("new".utf8))
        XCTAssertEqual(item.ref, target)
        XCTAssertEqual(item.size, 3)
        assertNoTempLeft()
        // One rename(2) over the target; the target is never removed first.
        let calls = server.shellCalls
        XCTAssertEqual(calls.map(\.command), ["xargs -0 mv -f -T --"])
        XCTAssertTrue(calls[0].stdin.hasSuffix(Data("\0/sdcard/a.txt\0".utf8)))
    }

    func testUploadOntoExistingWithoutReplacingIsExists() throws {
        fileSystem.addFile("/sdcard/a.txt", Data("keep me".utf8))

        XCTAssertThrowsError(try upload(Data("intruder".utf8), named: "a.txt")) { error in
            XCTAssertEqual(error as? RemoteStoreError, .exists("/sdcard/a.txt"))
        }
        XCTAssertEqual(fileSystem.content("/sdcard/a.txt"), Data("keep me".utf8))
        assertNoTempLeft()
    }

    func testPushFailureLeavesNoTempAndNoTarget() throws {
        server.sendFailure = "write failed: No space left on device"

        XCTAssertThrowsError(try upload(pattern(count: 200_000, seed: 1), named: "big.bin")) { error in
            XCTAssertEqual(error as? RemoteStoreError, .noSpace)
        }
        XCTAssertEqual(fileSystem.allPaths, [Data("/sdcard".utf8)])
    }

    func testUploadIntoMissingFolderIsNotFound() throws {
        let missing = RemoteRef.path(try DevicePath(root: "/sdcard/missing"))
        XCTAssertThrowsError(try upload(Data("x".utf8), named: "a", in: missing)) { error in
            XCTAssertEqual(error as? RemoteStoreError, .notFound("/sdcard/missing"))
        }
        XCTAssertEqual(fileSystem.allPaths, [Data("/sdcard".utf8)])
    }

    func testOverlongPathIsInvalidName() throws {
        let name = String(repeating: "n", count: 1_100)
        XCTAssertThrowsError(try upload(Data("x".utf8), named: name)) { error in
            guard case .invalidName = error as? RemoteStoreError else {
                return XCTFail("expected invalidName, got \(error)")
            }
        }
    }

    // MARK: - Folders and removal

    func testMakeDirectoryThenExists() throws {
        let item = try store.makeDirectory(named: "New Folder", in: store.root)
        XCTAssertTrue(item.isDirectory)
        XCTAssertEqual(item.name, "New Folder")
        XCTAssertEqual(fileSystem.node("/sdcard/New Folder"), .directory(mtime: 0))

        XCTAssertThrowsError(try store.makeDirectory(named: "New Folder", in: store.root)) { error in
            XCTAssertEqual(error as? RemoteStoreError, .exists("/sdcard/New Folder"))
        }
    }

    func testRemoveFileAndRefuseDirectoryAsFile() throws {
        fileSystem.addFile("/sdcard/a.txt", Data("x".utf8))
        fileSystem.addDirectory("/sdcard/dir")

        try store.remove(.path(try DevicePath(root: "/sdcard/a.txt")), isDirectory: false)
        XCTAssertNil(fileSystem.node("/sdcard/a.txt"))

        XCTAssertThrowsError(
            try store.remove(.path(try DevicePath(root: "/sdcard/dir")), isDirectory: false)
        ) { error in
            XCTAssertEqual(error as? RemoteStoreError, .isDirectory("/sdcard/dir"))
        }
        XCTAssertNotNil(fileSystem.node("/sdcard/dir"))
    }

    func testRemoveDirectoryIsNeverRecursive() throws {
        fileSystem.addDirectory("/sdcard/full")
        fileSystem.addFile("/sdcard/full/keep.txt", Data("x".utf8))
        fileSystem.addDirectory("/sdcard/empty")

        XCTAssertThrowsError(
            try store.remove(.path(try DevicePath(root: "/sdcard/full")), isDirectory: true)
        ) { error in
            XCTAssertEqual(error as? RemoteStoreError, .notEmpty("/sdcard/full"))
        }
        XCTAssertEqual(fileSystem.content("/sdcard/full/keep.txt"), Data("x".utf8))

        try store.remove(.path(try DevicePath(root: "/sdcard/empty")), isDirectory: true)
        XCTAssertNil(fileSystem.node("/sdcard/empty"))
    }

    func testRemovingRootIsRefused() throws {
        XCTAssertThrowsError(try store.remove(store.root, isDirectory: true)) { error in
            guard case .accessDenied = error as? RemoteStoreError else {
                return XCTFail("expected accessDenied, got \(error)")
            }
        }
        XCTAssertTrue(server.shellCalls.isEmpty)
    }

    // MARK: - Space

    /// Finder refuses copies onto a volume reporting no space, so the
    /// phone's numbers must arrive, and be asked for at most once per TTL.
    func testCapabilitiesReportPhoneSpaceAndCacheIt() throws {
        let before = server.shellCalls.count
        let first = try store.capabilities()
        XCTAssertEqual(first.totalBytes, 4096 * 1000)
        XCTAssertEqual(first.freeBytes, 4096 * 250)
        _ = try store.capabilities()
        XCTAssertEqual(server.shellCalls.dropFirst(before).filter { $0.command == ADBFileTransport.storageSpaceCommand }.count, 1)
    }

    // MARK: - Dates

    func testSetModifiedChangesTheDateAndFailsForMissingFiles() throws {
        fileSystem.addFile("/sdcard/a.txt", Data("A".utf8), mtime: 5)
        let a = RemoteRef.path(try DevicePath(root: "/sdcard/a.txt"))
        try store.setModified(a, to: Date(timeIntervalSince1970: 1_700_000_000.5))
        XCTAssertEqual(fileSystem.stat(Data("/sdcard/a.txt".utf8))?.mtime, 1_700_000_000)

        let gone = RemoteRef.path(try DevicePath(root: "/sdcard/gone.txt"))
        XCTAssertThrowsError(try store.setModified(gone, to: Date())) { error in
            XCTAssertEqual(error as? RemoteStoreError, .notFound("/sdcard/gone.txt"))
        }
        XCTAssertNil(fileSystem.node("/sdcard/gone.txt"), "touch -c never creates")
    }

    // MARK: - Rename and move

    func testRenameMoveAndReplace() throws {
        fileSystem.addFile("/sdcard/a.txt", Data("A".utf8))
        fileSystem.addFile("/sdcard/b.txt", Data("B".utf8))
        fileSystem.addDirectory("/sdcard/sub")
        let a = RemoteRef.path(try DevicePath(root: "/sdcard/a.txt"))
        let sub = RemoteRef.path(try DevicePath(root: "/sdcard/sub"))

        let renamed = try store.rename(a, isDirectory: false, to: "c.txt", in: store.root, replacing: nil)
        XCTAssertEqual(renamed, .path(try DevicePath(root: "/sdcard/c.txt")))
        XCTAssertNil(fileSystem.node("/sdcard/a.txt"))

        let moved = try store.rename(renamed, isDirectory: false, to: "c.txt", in: sub, replacing: nil)
        XCTAssertEqual(moved, .path(try DevicePath(root: "/sdcard/sub/c.txt")))
        XCTAssertEqual(fileSystem.content("/sdcard/sub/c.txt"), Data("A".utf8))

        let b = RemoteRef.path(try DevicePath(root: "/sdcard/b.txt"))
        XCTAssertThrowsError(
            try store.rename(moved, isDirectory: false, to: "b.txt", in: store.root, replacing: nil)
        ) { error in
            XCTAssertEqual(error as? RemoteStoreError, .exists("/sdcard/b.txt"))
        }
        XCTAssertEqual(fileSystem.content("/sdcard/b.txt"), Data("B".utf8))

        let replaced = try store.rename(moved, isDirectory: false, to: "b.txt", in: store.root, replacing: b)
        XCTAssertEqual(replaced, b)
        XCTAssertEqual(fileSystem.content("/sdcard/b.txt"), Data("A".utf8))
        XCTAssertNil(fileSystem.node("/sdcard/sub/c.txt"))
    }

    /// toybox `mv a A` on casefolding storage exits 0 and changes nothing, so a
    /// case-only rename must go through a private name in two real renames.
    func testCaseOnlyRenameUsesTwoRenamesThroughPrivateName() throws {
        fileSystem.addFile("/sdcard/photo.jpg", Data("P".utf8))
        let photo = RemoteRef.path(try DevicePath(root: "/sdcard/photo.jpg"))
        let before = server.shellCalls.count

        let renamed = try store.rename(photo, isDirectory: false, to: "Photo.JPG", in: store.root, replacing: nil)

        XCTAssertEqual(renamed, .path(try DevicePath(root: "/sdcard/Photo.JPG")))
        XCTAssertEqual(fileSystem.content("/sdcard/Photo.JPG"), Data("P".utf8))
        XCTAssertNil(fileSystem.node("/sdcard/photo.jpg"))
        let moves = server.shellCalls.dropFirst(before).filter { $0.command == "xargs -0 mv -f -T --" }
        XCTAssertEqual(moves.count, 2)
        let hops = moves.map { $0.stdin.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertEqual(hops.first?.first, "/sdcard/photo.jpg")
        XCTAssertTrue(hops.first?.last?.hasPrefix("/sdcard/.sisumacdroid-") == true)
        XCTAssertEqual(hops.last?.first, hops.first?.last)
        XCTAssertEqual(hops.last?.last, "/sdcard/Photo.JPG")
    }

    func testRenameFolderReplacesOnlyEmptyFolder() throws {
        fileSystem.addDirectory("/sdcard/src")
        fileSystem.addFile("/sdcard/src/inner.txt", Data("i".utf8))
        fileSystem.addDirectory("/sdcard/emptyDst")
        fileSystem.addDirectory("/sdcard/fullDst")
        fileSystem.addFile("/sdcard/fullDst/x", Data("x".utf8))
        let src = RemoteRef.path(try DevicePath(root: "/sdcard/src"))

        XCTAssertThrowsError(
            try store.rename(
                src, isDirectory: true, to: "fullDst", in: store.root,
                replacing: .path(try DevicePath(root: "/sdcard/fullDst"))
            )
        ) { error in
            XCTAssertEqual(error as? RemoteStoreError, .notEmpty("/sdcard/fullDst"))
        }
        XCTAssertEqual(fileSystem.content("/sdcard/src/inner.txt"), Data("i".utf8))

        let result = try store.rename(
            src, isDirectory: true, to: "emptyDst", in: store.root,
            replacing: .path(try DevicePath(root: "/sdcard/emptyDst"))
        )
        XCTAssertEqual(result, .path(try DevicePath(root: "/sdcard/emptyDst")))
        // -T: replaced, never entered.
        XCTAssertEqual(fileSystem.content("/sdcard/emptyDst/inner.txt"), Data("i".utf8))
        XCTAssertNil(fileSystem.node("/sdcard/emptyDst/src"))
        XCTAssertNil(fileSystem.node("/sdcard/src"))
    }

    // MARK: - Reader

    func testReaderSequentialAcrossBlockBoundaries() throws {
        let content = pattern(count: 300_000, seed: 3)
        fileSystem.addFile("/sdcard/f.bin", content)
        let reader = try store.openReader(.path(try DevicePath(root: "/sdcard/f.bin")))
        defer { reader.close() }

        var collected = Data()
        var offset: UInt64 = 0
        while true {
            let count = try reader.read(at: offset, length: 50_000) { collected.append($0) }
            offset += UInt64(count)
            if count < 50_000 { break }
        }
        XCTAssertEqual(collected, content)
        XCTAssertEqual(readCommands(), [readCommand(0)])
        XCTAssertEqual(try reader.read(at: offset, length: 10) { _ in XCTFail("no bytes past EOF") }, 0)
    }

    func testReaderRandomOffsetsBackwardSeekAndEOF() throws {
        let content = pattern(count: 300_000, seed: 11)
        fileSystem.addFile("/sdcard/f.bin", content)
        let reader = try store.openReader(.path(try DevicePath(root: "/sdcard/f.bin")))
        defer { reader.close() }

        XCTAssertEqual(try read(reader, at: 200_000, length: 1_000), content[200_000..<201_000])
        // Small forward gap: read through on the same stream.
        XCTAssertEqual(try read(reader, at: 260_000, length: 100), content[260_000..<260_100])
        XCTAssertEqual(readCommands(), [readCommand(3)])

        // Backward seek reopens at the containing block and drops the remainder.
        XCTAssertEqual(try read(reader, at: 70_001, length: 5), content[70_001..<70_006])
        XCTAssertEqual(readCommands(), [readCommand(3), readCommand(1)])

        // EOF: short read, then nothing.
        XCTAssertEqual(try read(reader, at: 299_990, length: 100), content[299_990...])
        XCTAssertEqual(try read(reader, at: 300_000, length: 100), Data())
        XCTAssertEqual(try read(reader, at: 400_000, length: 100), Data())
    }

    func testReaderReopensOnLargeForwardGap() throws {
        let content = pattern(count: 5 * 1024 * 1024, seed: 5)
        fileSystem.addFile("/sdcard/big.bin", content)
        let reader = try store.openReader(.path(try DevicePath(root: "/sdcard/big.bin")))
        defer { reader.close() }

        XCTAssertEqual(try read(reader, at: 0, length: 10), content[0..<10])
        let far = 4 * 1024 * 1024 + 70_000
        XCTAssertEqual(try read(reader, at: UInt64(far), length: 10), content[far..<(far + 10)])
        XCTAssertEqual(readCommands(), [readCommand(0), readCommand(UInt64(far / 65_536))])
    }

    func testReaderOfVanishedFileIsNotFound() throws {
        fileSystem.addFile("/sdcard/gone.bin", Data("x".utf8))
        let reader = try store.openReader(.path(try DevicePath(root: "/sdcard/gone.bin")))
        defer { reader.close() }
        _ = fileSystem.removeFile(Data("/sdcard/gone.bin".utf8))

        XCTAssertThrowsError(try read(reader, at: 0, length: 1)) { error in
            XCTAssertEqual(error as? RemoteStoreError, .notFound("/sdcard/gone.bin"))
        }
        XCTAssertThrowsError(
            try store.openReader(.path(try DevicePath(root: "/sdcard/gone.bin")))
        ) { error in
            XCTAssertEqual(error as? RemoteStoreError, .notFound("/sdcard/gone.bin"))
        }
    }

    // MARK: - Hostile names

    func testHostileNamesNeverReachCommandStringsAndRoundTrip() throws {
        let names = [
            "it's",
            "say \"hi\"",
            "$(touch pwned)",
            "`id`; rm -rf x",
            "line\nbreak",
            "-rf",
            "--help",
            "Cafe\u{0301}",
            "Caf\u{00E9}",
        ]
        for (index, name) in names.enumerated() {
            let content = Data("content \(index)".utf8)
            let item = try upload(content, named: name)
            XCTAssertTrue(item.name.utf8.elementsEqual(name.utf8))

            let reader = try store.openReader(item.ref)
            XCTAssertEqual(try read(reader, at: 0, length: 100), content)
            reader.close()

            let folder = try store.makeDirectory(named: name + " dir", in: store.root)
            try store.remove(folder.ref, isDirectory: true)
        }

        // NFC and NFD are different objects, both listed byte-exactly.
        let listed = try store.list(store.root)
        XCTAssertEqual(
            Set(listed.map { Data($0.name.utf8) }),
            Set(names.map { Data($0.utf8) })
        )
        XCTAssertEqual(fileSystem.content("/sdcard/Cafe\u{0301}"), Data("content 7".utf8))
        XCTAssertEqual(fileSystem.content("/sdcard/Caf\u{00E9}"), Data("content 8".utf8))

        let renamed = try store.rename(
            .path(try DevicePath(root: "/sdcard/it's")),
            isDirectory: false,
            to: "-x $(y) \"z\"\n",
            in: store.root,
            replacing: nil
        )
        XCTAssertEqual(renamed, .path(try DevicePath(root: "/sdcard/-x $(y) \"z\"\n")))
        XCTAssertEqual(fileSystem.content("/sdcard/-x $(y) \"z\"\n"), Data("content 0".utf8))
        try store.remove(renamed, isDirectory: false)

        let allowed: Set<String> = [
            "xargs -0 mkdir --", "xargs -0 rm --", "xargs -0 rmdir --", "xargs -0 mv -f -T --",
        ]
        let calls = server.shellCalls
        XCTAssertFalse(calls.isEmpty)
        for call in calls {
            XCTAssertTrue(
                allowed.contains(call.command) || call.command == readCommand(0),
                "unexpected command \(call.command)"
            )
            XCTAssertFalse(call.command.contains("sdcard"))
            XCTAssertFalse(call.command.contains("\n"))
            XCTAssertTrue(call.stdin.last == 0, "stdin must be NUL-terminated paths")
        }
        assertNoTempLeft()
    }

    // MARK: - Helpers

    @discardableResult
    private func upload(
        _ content: Data,
        named name: String,
        in directory: RemoteRef? = nil,
        modified: Date? = nil,
        replacing existing: RemoteRef? = nil
    ) throws -> RemoteItem {
        let local = scratch.appendingPathComponent(UUID().uuidString)
        try content.write(to: local)
        return try store.upload(
            from: local,
            size: UInt64(content.count),
            modified: modified,
            named: name,
            in: directory ?? store.root,
            replacing: existing
        )
    }

    private func read(_ reader: any RemoteReader, at offset: UInt64, length: Int) throws -> Data {
        var data = Data()
        let count = try reader.read(at: offset, length: length) { data.append($0) }
        XCTAssertEqual(count, data.count)
        return data
    }

    private func readCommand(_ block: UInt64) -> String {
        ADBFileTransport.readCommand(skippingBlocks: block)
    }

    private func readCommands() -> [String] {
        server.shellCalls.map(\.command).filter { $0.contains(" dd ") }
    }

    private func assertNoTempLeft(file: StaticString = #filePath, line: UInt = #line) {
        let temps = fileSystem.allPaths.filter {
            String(decoding: $0, as: UTF8.self).contains(".sisumacdroid-")
        }
        XCTAssertEqual(temps, [], file: file, line: line)
    }

    /// Deterministic bytes that differ at every 64 KiB boundary.
    private func pattern(count: Int, seed: UInt32) -> Data {
        var state = seed &* 2_654_435_761 | 1
        var data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            for index in 0..<count {
                state ^= state << 13
                state ^= state >> 17
                state ^= state << 5
                buffer[index] = UInt8(truncatingIfNeeded: state)
            }
        }
        return data
    }
}

private extension Data {
    func hasSuffix(_ suffix: Data) -> Bool {
        count >= suffix.count && self.suffix(suffix.count).elementsEqual(suffix)
    }
}
