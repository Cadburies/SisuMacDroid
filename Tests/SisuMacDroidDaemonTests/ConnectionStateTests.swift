import XCTest
import SisuMacDroidCore
import SisuMacDroidDaemon

final class ConnectionStateTests: XCTestCase {
    func testStartsOffline() {
        XCTAssertEqual(ConnectionState().mode, .offline)
    }

    func testAttachBecomesActive() {
        var state = ConnectionState()
        state.attach(.usbADB)
        XCTAssertEqual(state.mode, .active(.usbADB))
    }

    func testDetachReturnsToOffline() {
        var state = ConnectionState()
        state.attach(.wifiADB)
        state.detach()
        XCTAssertEqual(state.mode, .offline)
    }

    func testPauseBlocksAttachAndSurvivesDetach() {
        var state = ConnectionState()
        state.attach(.usbADB)
        state.pause()
        XCTAssertEqual(state.mode, .paused)

        state.attach(.usbADB)
        XCTAssertEqual(state.mode, .paused)

        state.detach()
        XCTAssertEqual(state.mode, .paused)
    }

    func testResumeWithoutDeviceIsOffline() {
        var state = ConnectionState()
        state.pause()
        state.resume(device: nil)
        XCTAssertEqual(state.mode, .offline)
    }

    func testResumeWithDeviceIsActive() {
        var state = ConnectionState()
        state.pause()
        state.resume(device: .wifiADB)
        XCTAssertEqual(state.mode, .active(.wifiADB))
    }

    func testExplicitMountClearsEject() {
        var state = ConnectionState()
        state.attach(.usbADB)
        state.eject()
        XCTAssertEqual(state.mode, .ejected)

        state.mount(device: .usbADB)
        XCTAssertEqual(state.mode, .active(.usbADB))
    }

    func testEjectOnlyAppliesToAnActiveMount() {
        var state = ConnectionState()
        state.eject()
        XCTAssertEqual(state.mode, .offline)

        state.pause()
        state.eject()
        XCTAssertEqual(state.mode, .paused)
    }

    func testDetachClearsEjectForTheNextAttach() {
        var state = ConnectionState()
        state.attach(.usbMTP)
        state.eject()
        state.detach()
        XCTAssertEqual(state.mode, .offline)

        state.attach(.usbMTP)
        XCTAssertEqual(state.mode, .active(.usbMTP))
    }

    func testExplicitMountNeverOverridesPause() {
        var state = ConnectionState()
        state.pause()
        state.mount(device: .usbADB)
        XCTAssertEqual(state.mode, .paused)

        state.resume(device: .usbADB)
        XCTAssertEqual(state.mode, .active(.usbADB))
    }

    func testMountWithoutDeviceIsOffline() {
        var state = ConnectionState()
        state.mount(device: nil)
        XCTAssertEqual(state.mode, .offline)
    }

    func testResumeDoesNothingWhenNotPaused() {
        var state = ConnectionState()
        state.attach(.usbADB)
        state.resume(device: nil)
        XCTAssertEqual(state.mode, .active(.usbADB))
    }

    func testFailureRecoversOnAttach() {
        var state = ConnectionState()
        state.attach(.usbMTP)
        state.fail("usb reset")
        XCTAssertEqual(state.mode, .failed("usb reset"))

        state.attach(.usbMTP)
        XCTAssertEqual(state.mode, .active(.usbMTP))
    }

    func testFailureDropsToOfflineOnDetach() {
        var state = ConnectionState()
        state.attach(.usbADB)
        state.fail("shell closed")
        state.detach()
        XCTAssertEqual(state.mode, .offline)
    }
}
