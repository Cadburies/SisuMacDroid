public enum Transport: String, CaseIterable, Codable, Hashable, Sendable {
    case usbADB = "usb-adb"
    case wifiADB = "wifi-adb"
    case usbMTP = "usb-mtp"

    /// Auto preference. Wi-Fi ADB is only reached when USB ADB is absent, so the
    /// driver never creates a second transport for a USB-attached phone.
    public static let autoPriority: [Transport] = [.usbADB, .wifiADB, .usbMTP]
}

public enum TransportPin: Codable, Equatable, Sendable {
    case automatic
    case pinned(Transport)
}

public enum TransportSelectionError: Error, Equatable, Sendable {
    case noTransportAvailable
    case pinnedTransportUnavailable(Transport)
    case wifiADBWouldDuplicateUSBDebugging
}

public enum TransportSelector {
    public static func select(
        available: Set<Transport>,
        pin: TransportPin = .automatic
    ) throws -> Transport {
        switch pin {
        case .automatic:
            for transport in Transport.autoPriority where available.contains(transport) {
                return transport
            }
            throw TransportSelectionError.noTransportAvailable

        case .pinned(let transport):
            guard available.contains(transport) else {
                throw TransportSelectionError.pinnedTransportUnavailable(transport)
            }
            if transport == .wifiADB, available.contains(.usbADB) {
                throw TransportSelectionError.wifiADBWouldDuplicateUSBDebugging
            }
            return transport
        }
    }
}
