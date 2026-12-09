import XCTest
@testable import SisuMacDroidDaemon

final class USBPhonesTests: XCTestCase {
    func testOnlyUserProcessesCountAsExclusiveOwners() {
        XCTAssertNil(USBPhones.userProcessName("AppleUSBACMControl"))
        XCTAssertEqual(USBPhones.userProcessName("pid 812, Android File Transfer Agent"), "Android File Transfer Agent")
        XCTAssertNil(USBPhones.userProcessName("pid 812,"))
    }

    func testPhoneInterfaces() {
        // Samsung MTP (seen live), generic PTP, Android MTP by name, ADB.
        XCTAssertTrue(USBPhones.isPhoneInterface(.init(interfaceClass: 6, subclass: 1, interfaceProtocol: 1, name: "MTP")))
        XCTAssertTrue(USBPhones.isPhoneInterface(.init(interfaceClass: 6, subclass: 1, interfaceProtocol: 1)))
        XCTAssertTrue(USBPhones.isPhoneInterface(.init(interfaceClass: 0xFF, subclass: 0xFF, interfaceProtocol: 0, name: "MTP")))
        XCTAssertTrue(USBPhones.isPhoneInterface(.init(interfaceClass: 0xFF, subclass: 0x42, interfaceProtocol: 1)))
    }

    func testOtherInterfacesAreNotPhones() {
        // CDC ACM (same phone, other function), mass storage, HID, fastboot.
        XCTAssertFalse(USBPhones.isPhoneInterface(.init(interfaceClass: 2, subclass: 2, interfaceProtocol: 1)))
        XCTAssertFalse(USBPhones.isPhoneInterface(.init(interfaceClass: 8, subclass: 6, interfaceProtocol: 0x50)))
        XCTAssertFalse(USBPhones.isPhoneInterface(.init(interfaceClass: 3, subclass: 1, interfaceProtocol: 2)))
        XCTAssertFalse(USBPhones.isPhoneInterface(.init(interfaceClass: 0xFF, subclass: 0x42, interfaceProtocol: 3)))
    }
}
