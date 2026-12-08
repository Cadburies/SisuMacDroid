import XCTest
import SisuMacDroidCore
@testable import SisuMacDroidDaemon

final class VolumeServiceTests: XCTestCase {
    private var store: FakeRemoteStore!
    private var spool: URL!

    override func setUpWithError() throws {
        store = FakeRemoteStore()
        spool = FileManager.default.temporaryDirectory.appendingPathComponent("vs-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: spool)
    }

    // MARK: Namespace

    func testLookupAndEnumerateUseDisplayNamesAndHideInternalObjects() throws {
        store.seedFile("DCIM/a.jpg", "A")
        store.seedFile(".sisumacdroid-123.part", "partial")
        let volume = try service()
        let root = try items(volume, VolumeWire.rootID)
        XCTAssertEqual(root.map(\.name), [Data("DCIM".utf8)])
        let dcim = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("DCIM".utf8)))
        XCTAssertTrue(dcim.isDirectory)
        let photo = try item(volume, .lookup(directory: dcim.id, name: Data("a.jpg".utf8)))
        XCTAssertEqual(photo.size, 1)
        XCTAssertEqual(photo.modifiedSeconds, 1_700_000_000)
        XCTAssertEqual(try readAll(volume, photo.id), "A")
    }

    func testCaseInsensitiveLookupOnlyWhenStoreSaysSo() throws {
        store.seedFile("Notes.txt", "n")
        let volume = try service()
        XCTAssertNoThrow(try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("notes.TXT".utf8))))

        store.caseInsensitive = false
        let strict = try service()
        XCTAssertEqual(failure(strict, .lookup(directory: VolumeWire.rootID, name: Data("notes.TXT".utf8))), ENOENT)
    }

    func testDuplicateDeviceNamesGetUniqueDeterministicDisplayNames() {
        let items = [
            RemoteItem(ref: .object(storage: 1, handle: 9), name: "IMG.jpg", isDirectory: false, size: 1, modified: nil),
            RemoteItem(ref: .object(storage: 1, handle: 4), name: "IMG.jpg", isDirectory: false, size: 2, modified: nil),
            RemoteItem(ref: .object(storage: 1, handle: 5), name: "IMG (2).jpg", isDirectory: false, size: 3, modified: nil),
            RemoteItem(ref: .object(storage: 1, handle: 7), name: "IMG.jpg", isDirectory: false, size: 4, modified: nil),
        ]
        let names = VolumeService.displayNames(for: items, caseInsensitive: true).map { String(decoding: $0, as: UTF8.self) }
        // Lowest handle keeps the real name; others avoid every shown name.
        XCTAssertEqual(names, ["IMG (4).jpg", "IMG.jpg", "IMG (2).jpg", "IMG (3).jpg"])
        XCTAssertEqual(Set(names).count, names.count)
    }

    func testComposedAndDecomposedNamesStayDistinct() throws {
        store.caseInsensitive = false
        store.seedFile("Caf\u{e9}.txt", "nfc")
        store.seedFile("Cafe\u{301}.txt", "nfd")
        let volume = try service()
        let nfc = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("Caf\u{e9}.txt".utf8)))
        let nfd = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("Cafe\u{301}.txt".utf8)))
        XCTAssertNotEqual(nfc.id, nfd.id)
        XCTAssertEqual(try readAll(volume, nfc.id), "nfc")
        XCTAssertEqual(try readAll(volume, nfd.id), "nfd")
    }

    // MARK: Create and write

    func testNewFileReachesPhoneOnlyWhenClosedWithContentAndDate() throws {
        let volume = try service()
        let file = try item(volume, .create(directory: VolumeWire.rootID, name: Data("new.txt".utf8), isDirectory: false))
        try ok(volume, .open(id: file.id, forWriting: true))
        try write(volume, file.id, "hello ", at: 0)
        try write(volume, file.id, "world", at: 6)
        _ = try item(volume, .setAttributes(id: file.id, size: nil, modifiedSeconds: 1_600_000_000, modifiedNanoseconds: 0))
        XCTAssertFalse(store.exists("new.txt"), "nothing reaches the phone before commit")
        XCTAssertEqual(try readAll(volume, file.id), "hello world")

        try ok(volume, .close(id: file.id, keepsWriting: false, keepsAny: false))
        XCTAssertEqual(store.content("new.txt"), "hello world")
        XCTAssertEqual(store.modified("new.txt"), Date(timeIntervalSince1970: 1_600_000_000))
        XCTAssertEqual(try readAll(volume, file.id), "hello world", "reads now come from the phone")
    }

    func testCancelledCopyLeavesNothingOnPhone() throws {
        let volume = try service()
        let file = try item(volume, .create(directory: VolumeWire.rootID, name: Data("big.mov".utf8), isDirectory: false))
        try write(volume, file.id, "partial", at: 0)
        try ok(volume, .remove(id: file.id, directory: VolumeWire.rootID, name: Data("big.mov".utf8)))
        try ok(volume, .synchronize)
        XCTAssertFalse(store.exists("big.mov"))
        XCTAssertEqual(store.mutationLog, [])
    }

    func testCreateRefusesExistingNameAndInternalPrefix() throws {
        store.seedFile("a.txt", "x")
        let volume = try service()
        XCTAssertEqual(failure(volume, .create(directory: VolumeWire.rootID, name: Data("A.TXT".utf8), isDirectory: false)), EEXIST)
        XCTAssertEqual(failure(volume, .create(directory: VolumeWire.rootID, name: Data(".sisumacdroid-x".utf8), isDirectory: false)), EINVAL)
    }

    func testMacMetadataNeverReachesThePhone() throws {
        store.seedFile("photo.jpg", "p")
        store.seedDirectory("Album")
        let volume = try service()
        for name in [".Trashes", ".fseventsd", ".Spotlight-V100", "._dir", ".DS_Store"] {
            XCTAssertEqual(failure(volume, .create(directory: VolumeWire.rootID, name: Data(name.utf8), isDirectory: true)), ENOTSUP, name)
        }

        // xattr sidecars and Finder state work for the mount, Mac-side only.
        let sidecar = try item(volume, .create(directory: VolumeWire.rootID, name: Data("._photo.jpg".utf8), isDirectory: false))
        try write(volume, sidecar.id, "xattrs", at: 0)
        try ok(volume, .close(id: sidecar.id, keepsWriting: false, keepsAny: false))
        try ok(volume, .reclaim(id: sidecar.id))
        try ok(volume, .synchronize)
        let found = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("._photo.jpg".utf8)))
        XCTAssertEqual(try readAll(volume, found.id), "xattrs")
        XCTAssertFalse(try items(volume, VolumeWire.rootID).contains { $0.name.first == UInt8(ascii: ".") }, "hidden from listings")
        let renamed = try item(volume, .rename(
            id: sidecar.id, sourceDirectory: VolumeWire.rootID, sourceName: Data("._photo.jpg".utf8),
            destinationDirectory: VolumeWire.rootID, destinationName: Data("._picture.jpg".utf8), overID: nil
        ))
        XCTAssertEqual(try readAll(volume, renamed.id), "xattrs", "follows the kernel's rename of its file")

        let photo = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("photo.jpg".utf8)))
        XCTAssertEqual(failure(volume, .rename(
            id: photo.id, sourceDirectory: VolumeWire.rootID, sourceName: Data("photo.jpg".utf8),
            destinationDirectory: VolumeWire.rootID, destinationName: Data(".DS_Store".utf8), overID: nil
        )), ENOTSUP)
        XCTAssertEqual(failure(volume, .rename(
            id: sidecar.id, sourceDirectory: VolumeWire.rootID, sourceName: Data("._picture.jpg".utf8),
            destinationDirectory: VolumeWire.rootID, destinationName: Data("picture.jpg".utf8), overID: nil
        )), ENOTSUP)

        // A folder holding only Mac state is empty as far as the phone goes.
        let album = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("Album".utf8)))
        let dsStore = try item(volume, .create(directory: album.id, name: Data(".DS_Store".utf8), isDirectory: false))
        try write(volume, dsStore.id, "view", at: 0)
        try ok(volume, .remove(id: album.id, directory: VolumeWire.rootID, name: Data("Album".utf8)))

        // Ordinary dot files are user data and stay allowed.
        let nomedia = try item(volume, .create(directory: VolumeWire.rootID, name: Data(".nomedia".utf8), isDirectory: false))
        try ok(volume, .close(id: nomedia.id, keepsWriting: false, keepsAny: false))
        XCTAssertEqual(store.mutationLog, ["remove /sdcard/Album", "upload /sdcard/.nomedia new"])
    }

    func testFailedSyncKeepsStagedBytesForRetry() throws {
        store.seedFile("doc.txt", "old")
        let volume = try service()
        let doc = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("doc.txt".utf8)))
        _ = try item(volume, .setAttributes(id: doc.id, size: 0, modifiedSeconds: nil, modifiedNanoseconds: nil))
        try write(volume, doc.id, "new content", at: 0)

        store.failUploads = .noSpace
        XCTAssertEqual(failure(volume, .synchronize), ENOSPC)
        XCTAssertEqual(store.content("doc.txt"), "old", "phone copy untouched")
        XCTAssertEqual(try readAll(volume, doc.id), "new content", "still open for writing: staged bytes kept")

        store.failUploads = nil
        try ok(volume, .close(id: doc.id, keepsWriting: false, keepsAny: false))
        XCTAssertEqual(store.content("doc.txt"), "new content")
        XCTAssertEqual(store.mutationLog, ["upload /sdcard/doc.txt replace"])
    }

    func testFailedFinalCloseReportsErrorAndShowsPhoneCopyAgain() throws {
        store.seedFile("doc.txt", "old")
        let volume = try service()
        let doc = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("doc.txt".utf8)))
        _ = try item(volume, .setAttributes(id: doc.id, size: 0, modifiedSeconds: nil, modifiedNanoseconds: nil))
        try write(volume, doc.id, "new content", at: 0)
        let fresh = try item(volume, .create(directory: VolumeWire.rootID, name: Data("new.txt".utf8), isDirectory: false))
        try write(volume, fresh.id, "never lands", at: 0)

        store.failUploads = .noSpace
        XCTAssertEqual(failure(volume, .close(id: doc.id, keepsWriting: false, keepsAny: false)), ENOSPC)
        XCTAssertEqual(failure(volume, .close(id: fresh.id, keepsWriting: false, keepsAny: false)), ENOSPC)
        store.failUploads = nil

        XCTAssertEqual(try readAll(volume, doc.id), "old")
        XCTAssertEqual(try item(volume, .attributes(id: doc.id)).size, 3)
        XCTAssertEqual(failure(volume, .lookup(directory: VolumeWire.rootID, name: Data("new.txt".utf8))), ENOENT)
        XCTAssertEqual(try items(volume, VolumeWire.rootID).map(\.name), [Data("doc.txt".utf8)])
        try ok(volume, .synchronize)
        XCTAssertEqual(store.mutationLog, [], "nothing retried behind the writer's back")
    }

    func testCaseInsensitiveLookupIgnoresNormalizationLikeThePhone() throws {
        store.seedFile("Caf\u{e9}.txt", "nfc")
        let volume = try service()
        let found = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("CAFE\u{301}.TXT".utf8)))
        XCTAssertEqual(found.name, Data("Caf\u{e9}.txt".utf8), "reported with the phone's exact bytes")
        XCTAssertEqual(failure(volume, .create(directory: VolumeWire.rootID, name: Data("cafe\u{301}.txt".utf8), isDirectory: false)), EEXIST)
    }

    func testDatesReachThePhoneNowOrWithTheCommit() throws {
        store.seedFile("done.txt", "d")
        let volume = try service()
        let done = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("done.txt".utf8)))
        _ = try item(volume, .setAttributes(id: done.id, size: nil, modifiedSeconds: 1_600_000_000, modifiedNanoseconds: 0))
        XCTAssertEqual(store.modified("done.txt"), Date(timeIntervalSince1970: 1_600_000_000))

        let fresh = try item(volume, .create(directory: VolumeWire.rootID, name: Data("new.txt".utf8), isDirectory: false))
        try write(volume, fresh.id, "n", at: 0)
        _ = try item(volume, .setAttributes(id: fresh.id, size: nil, modifiedSeconds: 1_500_000_000, modifiedNanoseconds: 0))
        try ok(volume, .close(id: fresh.id, keepsWriting: false, keepsAny: false))
        XCTAssertEqual(store.modified("new.txt"), Date(timeIntervalSince1970: 1_500_000_000))
        XCTAssertEqual(store.mutationLog, ["setModified /sdcard/done.txt", "upload /sdcard/new.txt new"])
    }

    func testPartialOverwriteKeepsTheRestOfTheFile() throws {
        store.seedFile("data.bin", "0123456789")
        let volume = try service()
        let file = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("data.bin".utf8)))
        try write(volume, file.id, "AB", at: 4)
        try ok(volume, .close(id: file.id, keepsWriting: false, keepsAny: false))
        XCTAssertEqual(store.content("data.bin"), "0123AB6789")
    }

    func testReadOnlyStoreRejectsEveryMutation() throws {
        store.seedFile("a.txt", "x")
        store.writable = false
        let volume = try service()
        let file = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("a.txt".utf8)))
        XCTAssertEqual(failure(volume, .create(directory: VolumeWire.rootID, name: Data("b".utf8), isDirectory: true)), EROFS)
        XCTAssertEqual(failure(volume, .open(id: file.id, forWriting: true)), EROFS)
        XCTAssertEqual(failure(volume, .remove(id: file.id, directory: VolumeWire.rootID, name: Data("a.txt".utf8))), EROFS)
        XCTAssertEqual(store.mutationLog, [])
    }

    // MARK: Rename, move, delete

    func testSaveViaTempFileAndRenameReplacesAtomically() throws {
        store.seedFile("report.txt", "v1")
        let volume = try service()
        let original = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("report.txt".utf8)))
        let temp = try item(volume, .create(directory: VolumeWire.rootID, name: Data("report.txt.sb-1".utf8), isDirectory: false))
        try write(volume, temp.id, "v2", at: 0)
        _ = try item(volume, .rename(
            id: temp.id, sourceDirectory: VolumeWire.rootID, sourceName: Data("report.txt.sb-1".utf8),
            destinationDirectory: VolumeWire.rootID, destinationName: Data("report.txt".utf8), overID: original.id
        ))
        XCTAssertEqual(store.content("report.txt"), "v1", "still the old file until commit")
        try ok(volume, .close(id: temp.id, keepsWriting: false, keepsAny: false))
        XCTAssertEqual(store.content("report.txt"), "v2")
        XCTAssertFalse(store.exists("report.txt.sb-1"))
        XCTAssertEqual(store.mutationLog, ["upload /sdcard/report.txt replace"])
    }

    func testFolderRenameKeepsChildrenAddressable() throws {
        store.seedFile("Trip/day1.jpg", "d1")
        let volume = try service()
        let trip = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("Trip".utf8)))
        let photo = try item(volume, .lookup(directory: trip.id, name: Data("day1.jpg".utf8)))
        _ = try item(volume, .rename(
            id: trip.id, sourceDirectory: VolumeWire.rootID, sourceName: Data("Trip".utf8),
            destinationDirectory: VolumeWire.rootID, destinationName: Data("Trip 2026".utf8), overID: nil
        ))
        XCTAssertEqual(try readAll(volume, photo.id), "d1")
        try write(volume, photo.id, "D", at: 0)
        try ok(volume, .close(id: photo.id, keepsWriting: false, keepsAny: false))
        XCTAssertEqual(store.content("Trip 2026/day1.jpg"), "D1")
        XCTAssertFalse(store.exists("Trip"))
    }

    func testMoveAcrossFoldersIsServerSide() throws {
        store.seedFile("Download/a.pdf", "pdf")
        store.seedDirectory("Documents")
        let volume = try service()
        let download = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("Download".utf8)))
        let documents = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("Documents".utf8)))
        let pdf = try item(volume, .lookup(directory: download.id, name: Data("a.pdf".utf8)))
        let moved = try item(volume, .rename(
            id: pdf.id, sourceDirectory: download.id, sourceName: Data("a.pdf".utf8),
            destinationDirectory: documents.id, destinationName: Data("a.pdf".utf8), overID: nil
        ))
        XCTAssertEqual(moved.parentID, documents.id)
        XCTAssertEqual(store.content("Documents/a.pdf"), "pdf")
        XCTAssertEqual(store.mutationLog, ["rename /sdcard/Download/a.pdf -> /sdcard/Documents/a.pdf"])
    }

    func testRenameOntoExistingNameWithoutOverIsRefused() throws {
        store.seedFile("a.txt", "a")
        store.seedFile("b.txt", "b")
        let volume = try service()
        let a = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("a.txt".utf8)))
        XCTAssertEqual(failure(volume, .rename(
            id: a.id, sourceDirectory: VolumeWire.rootID, sourceName: Data("a.txt".utf8),
            destinationDirectory: VolumeWire.rootID, destinationName: Data("B.txt".utf8), overID: nil
        )), EEXIST)
        XCTAssertEqual(store.content("b.txt"), "b")
    }

    func testDeleteIsNeverRecursive() throws {
        store.seedFile("Album/p.jpg", "p")
        let volume = try service()
        let album = try item(volume, .lookup(directory: VolumeWire.rootID, name: Data("Album".utf8)))
        XCTAssertEqual(failure(volume, .remove(id: album.id, directory: VolumeWire.rootID, name: Data("Album".utf8))), ENOTEMPTY)
        XCTAssertTrue(store.exists("Album/p.jpg"))

        let empty = try item(volume, .create(directory: VolumeWire.rootID, name: Data("Empty".utf8), isDirectory: true))
        _ = try item(volume, .create(directory: empty.id, name: Data("pending.txt".utf8), isDirectory: false))
        XCTAssertEqual(failure(volume, .remove(id: empty.id, directory: VolumeWire.rootID, name: Data("Empty".utf8))), ENOTEMPTY)
    }

    func testHostileNamesRoundTripVerbatimAndInvalidOnesAreRejected() throws {
        let volume = try service()
        for name in ["it's", "$(rm -rf x)", "`id`;x", "-rf", " lead", "日本語.txt", "Cafe\u{301}.txt"] {
            let file = try item(volume, .create(directory: VolumeWire.rootID, name: Data(name.utf8), isDirectory: false))
            try write(volume, file.id, name, at: 0)
            try ok(volume, .close(id: file.id, keepsWriting: false, keepsAny: false))
            XCTAssertEqual(store.content(name), name)
        }
        // Unrepresentable anywhere, or refused by Android shared storage.
        let refused = ["a/b", "..", "a\u{0}", "say \"hi\"", "line\nbreak", "a:b", "q?", "x|y", "<>", "back\\slash", "star*",
                       String(repeating: "é", count: 128)]
        for bad in refused.map({ Data($0.utf8) }) + [Data([0xFF, 0xFE])] {
            XCTAssertEqual(failure(volume, .create(directory: VolumeWire.rootID, name: bad, isDirectory: false)), EINVAL)
        }
        XCTAssertEqual(store.mutationLog.count, 7, "refused names never reach the phone")
    }

    // MARK: Helpers

    private func service() throws -> VolumeService {
        try VolumeService(store: store, volumeName: "Test", spoolDirectory: spool, listingTTL: 0)
    }

    private func item(_ volume: VolumeService, _ request: VolumeRequest) throws -> WireItem {
        let (response, _) = volume.handle(request, payload: Data())
        guard case .item(let item) = response else { throw Unexpected(response: response) }
        return item
    }

    private func items(_ volume: VolumeService, _ directory: UInt64) throws -> [WireItem] {
        let (response, _) = volume.handle(.enumerate(directory: directory), payload: Data())
        guard case .items(let items) = response else { throw Unexpected(response: response) }
        return items
    }

    private func ok(_ volume: VolumeService, _ request: VolumeRequest) throws {
        let (response, _) = volume.handle(request, payload: Data())
        guard case .ok = response else { throw Unexpected(response: response) }
    }

    private func write(_ volume: VolumeService, _ id: UInt64, _ text: String, at offset: UInt64) throws {
        let (response, _) = volume.handle(.write(id: id, offset: offset), payload: Data(text.utf8))
        guard case .written(let count) = response, count == text.utf8.count else { throw Unexpected(response: response) }
    }

    private func readAll(_ volume: VolumeService, _ id: UInt64) throws -> String {
        let (response, data) = volume.handle(.read(id: id, offset: 0, length: 1 << 20), payload: Data())
        guard case .read = response else { throw Unexpected(response: response) }
        return String(decoding: data, as: UTF8.self)
    }

    private func failure(_ volume: VolumeService, _ request: VolumeRequest) -> Int32? {
        let (response, _) = volume.handle(request, payload: Data())
        guard case .failure(let code, _) = response else { return nil }
        return code
    }

    private struct Unexpected: Error {
        let response: VolumeResponse
    }
}
