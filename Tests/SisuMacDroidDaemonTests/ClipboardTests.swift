import Foundation
import XCTest
@testable import SisuMacDroidDaemon

final class FakeClipboardLink: ClipboardLink, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var installed = false
    var sendFailure: ClipboardError?
    var sent: [String] = []

    var calls: [String] { lock.withLock { _calls } }
    private func record(_ call: String) { lock.withLock { _calls.append(call) } }

    func isInstalled() throws -> Bool { record("isInstalled"); return installed }
    func install(apk: URL) throws { record("install"); installed = true }
    func start() throws { record("start") }
    func stop() { record("stop") }
    func send(_ text: String) throws -> Bool {
        record("send")
        if let sendFailure { throw sendFailure }
        sent.append(text)
        return false
    }
}

final class ClipboardTests: XCTestCase {
    func testFrameLayout() {
        let (frame, truncated) = ClipboardWire.frame("hé")
        XCTAssertFalse(truncated)
        XCTAssertEqual(Array(frame), Array("SMDC".utf8) + [1, 0, 0, 0, 3, 0x68, 0xC3, 0xA9])
    }

    func testOversizeTextIsCutOnACharacterBoundary() {
        let text = String(repeating: "a", count: ClipboardWire.maxBytes - 1) + "é" + "tail"
        let (frame, truncated) = ClipboardWire.frame(text)
        XCTAssertTrue(truncated)
        let body = frame.dropFirst(9)
        XCTAssertEqual(body.count, ClipboardWire.maxBytes - 1)
        XCTAssertNotNil(String(data: Data(body), encoding: .utf8))
    }

    func testReplies() {
        XCTAssertEqual(ClipboardWire.parseReply(Data("OK\n".utf8)), .some(nil))
        XCTAssertEqual(ClipboardWire.parseReply(Data("ERR too-big\n".utf8)), .some("too-big"))
        XCTAssertTrue(ClipboardWire.parseReply(Data()) == nil)
        XCTAssertTrue(ClipboardWire.parseReply(Data("HELLO\n".utf8)) == nil)
    }

    func testBridgeDeliversOverLocalAbstractSocket() throws {
        let server = FakeADBServer()
        try server.start()
        defer { server.stop() }
        let bridge = ClipboardBridge(client: ADBHostClient(endpoint: ADBServerEndpoint(host: "127.0.0.1", port: server.port), operationTimeout: 2), serial: "R5CX0000AB12")
        XCTAssertFalse(try bridge.send("copied 'text' $(x)\nline"))
        XCTAssertEqual(server.clipboardTexts, ["copied 'text' $(x)\nline"])
        // The text never appears in a command or service string.
        XCTAssertFalse(server.requests.contains { $0.contains("copied") })
    }

    func testBridgeSurfacesCompanionRefusal() throws {
        let server = FakeADBServer()
        server.clipboardReply = "ERR clipboard-refused\n"
        try server.start()
        defer { server.stop() }
        let bridge = ClipboardBridge(client: ADBHostClient(endpoint: ADBServerEndpoint(host: "127.0.0.1", port: server.port), operationTimeout: 2), serial: "R5CX0000AB12")
        XCTAssertThrowsError(try bridge.send("x")) { error in
            XCTAssertEqual(error as? ClipboardError, .unavailable("Android refused the clipboard change"))
        }
    }

    func testOutdatedCompanionAsksForReinstall() throws {
        let server = FakeADBServer()
        server.clipboardReply = "ERR bad-version\n"
        try server.start()
        defer { server.stop() }
        let bridge = ClipboardBridge(client: ADBHostClient(endpoint: ADBServerEndpoint(host: "127.0.0.1", port: server.port), operationTimeout: 2), serial: "R5CX0000AB12")
        XCTAssertThrowsError(try bridge.send("x")) { error in
            XCTAssertEqual(error as? ClipboardError, .notInstalled)
        }
    }

    func testOffByDefaultAndNoLinkMeansNeedsADB() async {
        let relay = ClipboardRelay(enabled: false)
        var state = await relay.state
        XCTAssertEqual(state, .off)
        await relay.setEnabled(true)
        state = await relay.state
        XCTAssertEqual(state, .needsADB)
    }

    func testNotInstalledUntilInstallThenReadyAndSends() async {
        let link = FakeClipboardLink()
        let relay = ClipboardRelay(enabled: true)
        await relay.attach(link)
        var state = await relay.state
        XCTAssertEqual(state, .notInstalled)
        await relay.send("ignored")
        XCTAssertEqual(link.sent, [])

        let problem = await relay.install(apk: URL(fileURLWithPath: "/dev/null"))
        XCTAssertNil(problem)
        state = await relay.state
        XCTAssertEqual(state, .ready)
        await relay.send("hello")
        XCTAssertEqual(link.sent, ["hello"])
        XCTAssertEqual(link.calls, ["isInstalled", "install", "isInstalled", "start", "send"])
    }

    func testFailureIsShownAndNotRetried() async {
        let link = FakeClipboardLink()
        link.installed = true
        link.sendFailure = .unavailable("Android refused the clipboard change")
        let relay = ClipboardRelay(enabled: true)
        await relay.attach(link)
        await relay.send("one")
        let state = await relay.state
        XCTAssertEqual(state, .unavailable("Android refused the clipboard change"))
        XCTAssertEqual(link.calls.filter { $0 == "send" }.count, 1)
    }

    func testDetachAndDisableStopTheCompanion() async {
        let link = FakeClipboardLink()
        link.installed = true
        let relay = ClipboardRelay(enabled: true)
        await relay.attach(link)
        await relay.attach(nil)
        var state = await relay.state
        XCTAssertEqual(state, .needsADB)
        XCTAssertEqual(link.calls.last, "stop")

        await relay.attach(link)
        await relay.setEnabled(false)
        state = await relay.state
        XCTAssertEqual(state, .off)
        XCTAssertEqual(link.calls.last, "stop")
        await relay.send("not sent")
        XCTAssertEqual(link.sent, [])
    }
}
