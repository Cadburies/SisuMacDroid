import XCTest
import SisuMacDroidCore

final class DevicePathTests: XCTestCase {
    func testDefaultRootIsSharedStorage() throws {
        XCTAssertEqual(try DevicePath().string, "/sdcard")
    }

    func testJoinsComponentsUnderTheRoot() throws {
        let path = try DevicePath()
            .appending("DCIM")
            .appending(["Camera", "IMG 0001.JPG"])
        XCTAssertEqual(path.string, "/sdcard/DCIM/Camera/IMG 0001.JPG")
        XCTAssertEqual(path.components, ["sdcard", "DCIM", "Camera", "IMG 0001.JPG"])
    }

    func testCustomRootIsSupported() throws {
        let path = try DevicePath(root: "/storage/emulated/0", components: ["Documents"])
        XCTAssertEqual(path.string, "/storage/emulated/0/Documents")
    }

    func testAppendingNothingIsIdentity() throws {
        let path = try DevicePath()
        XCTAssertEqual(try path.appending([]), path)
    }

    func testSpecialNamesArePreservedExactly() throws {
        let names = ["a'b\"c$()", "line\nbreak.txt", "-leading-dash", "smile 😀.jpg"]
        let path = try DevicePath().appending(names)
        XCTAssertEqual(path.string, "/sdcard/" + names.joined(separator: "/"))
        XCTAssertEqual(path.components, ["sdcard"] + names)
    }

    func testUnicodeScalarsArePreservedByteForByte() throws {
        let composed = "Caf\u{00E9}.jpg"
        let decomposed = "Cafe\u{0301}.jpg"
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))

        let composedPath = try DevicePath().appending(composed)
        let decomposedPath = try DevicePath().appending(decomposed)
        XCTAssertEqual(Array(composedPath.string.utf8), Array(("/sdcard/" + composed).utf8))
        XCTAssertEqual(Array(decomposedPath.string.utf8), Array(("/sdcard/" + decomposed).utf8))
        XCTAssertEqual(Array(composedPath.components.last!.utf8), Array(composed.utf8))
        XCTAssertEqual(Array(decomposedPath.components.last!.utf8), Array(decomposed.utf8))
        XCTAssertNotEqual(composedPath, decomposedPath)
        XCTAssertEqual(Set([composedPath, decomposedPath, try DevicePath().appending(composed)]).count, 2)
    }

    func testRejectsEmptyRoot() {
        assertThrows(.emptyRoot) { _ = try DevicePath(root: "") }
    }

    func testRejectsRelativeRoot() {
        assertThrows(.rootNotAbsolute) { _ = try DevicePath(root: "sdcard") }
    }

    func testRejectsFilesystemRoot() {
        assertThrows(.rootIsFilesystemRoot) { _ = try DevicePath(root: "/") }
    }

    func testRejectsRootWithTrailingSlash() {
        assertThrows(.invalidRoot) { _ = try DevicePath(root: "/sdcard/") }
    }

    func testRejectsRootWithEmptyComponent() {
        assertThrows(.invalidRoot) { _ = try DevicePath(root: "/sdcard//DCIM") }
    }

    func testRejectsEmptyName() {
        assertThrows(.emptyComponent) { _ = try DevicePath().appending("") }
    }

    func testRejectsDot() {
        assertThrows(.relativeComponent) { _ = try DevicePath().appending(".") }
    }

    func testRejectsDotDot() {
        assertThrows(.relativeComponent) { _ = try DevicePath().appending("..") }
    }

    func testRejectsSeparatorInsideName() {
        assertThrows(.separatorInComponent) { _ = try DevicePath().appending("a/b") }
    }

    func testRejectsAbsoluteName() {
        assertThrows(.separatorInComponent) { _ = try DevicePath().appending("/data/local") }
    }

    func testRejectsNULInsideName() {
        assertThrows(.nullByteInComponent) { _ = try DevicePath().appending("bad\0name") }
    }

    func testRejectsDotDotInRoot() {
        assertThrows(.relativeComponent) { _ = try DevicePath(root: "/sdcard/../data") }
    }

    private func assertThrows(
        _ expected: DevicePathError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? DevicePathError, expected, file: file, line: line)
        }
    }
}
