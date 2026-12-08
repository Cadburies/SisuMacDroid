import XCTest
import SisuMacDroidCore

final class TransportSelectionTests: XCTestCase {
    func testAutoPrefersUSBADBWhenAllTransportsAreAvailable() throws {
        let selected = try TransportSelector.select(
            available: [.usbADB, .wifiADB, .usbMTP]
        )
        XCTAssertEqual(selected, .usbADB)
    }

    func testAutoUsesWiFiWhenUSBADBIsAbsent() throws {
        let selected = try TransportSelector.select(available: [.wifiADB, .usbMTP])
        XCTAssertEqual(selected, .wifiADB)
    }

    func testAutoFallsBackToMTPWhenADBIsUnavailable() throws {
        let selected = try TransportSelector.select(available: [.usbMTP])
        XCTAssertEqual(selected, .usbMTP)
    }

    func testAutoThrowsWhenNothingIsAvailable() {
        XCTAssertThrowsError(try TransportSelector.select(available: [])) { error in
            XCTAssertEqual(error as? TransportSelectionError, .noTransportAvailable)
        }
    }

    func testPinnedTransportIsHonoredOverAutoPriority() throws {
        let selected = try TransportSelector.select(
            available: [.usbADB, .wifiADB, .usbMTP],
            pin: .pinned(.usbMTP)
        )
        XCTAssertEqual(selected, .usbMTP)
    }

    func testPinnedUnavailableTransportIsAnErrorNotAFallback() {
        XCTAssertThrowsError(
            try TransportSelector.select(available: [.usbADB], pin: .pinned(.usbMTP))
        ) { error in
            XCTAssertEqual(
                error as? TransportSelectionError,
                .pinnedTransportUnavailable(.usbMTP)
            )
        }
    }

    func testPinnedWiFiIsRejectedWhileUSBADBIsAvailable() {
        XCTAssertThrowsError(
            try TransportSelector.select(available: [.usbADB, .wifiADB], pin: .pinned(.wifiADB))
        ) { error in
            XCTAssertEqual(
                error as? TransportSelectionError,
                .wifiADBWouldDuplicateUSBDebugging
            )
        }
    }

    func testPinnedWiFiIsAllowedWithoutUSBADB() throws {
        let selected = try TransportSelector.select(
            available: [.wifiADB, .usbMTP],
            pin: .pinned(.wifiADB)
        )
        XCTAssertEqual(selected, .wifiADB)
    }
}
