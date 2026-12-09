import Foundation

public struct ADBDevice: Hashable, Sendable {
    public let serial: String
    public let state: String
    public let product: String?
    public let model: String?
    public let device: String?
    public let transportID: Int?

    public var isOnline: Bool { state == "device" }
    public var isUnauthorized: Bool { state == "unauthorized" }
    /// `host:port` from `adb connect`, or an mDNS `…._adb-tls-connect._tcp` name.
    public var isWireless: Bool { serial.contains(":") || serial.contains("._adb-tls-connect.") }

    public init?(
        deviceListLine line: String
    ) {
        let fields = line.split(whereSeparator: { $0.isWhitespace })
        guard fields.count >= 2 else { return nil }
        let serial = String(fields[0])
        let state = String(fields[1])
        guard !serial.isEmpty, !state.isEmpty else { return nil }

        var product: String?
        var model: String?
        var device: String?
        var transportID: Int?

        for field in fields.dropFirst(2) {
            let text = String(field)
            guard let separator = text.firstIndex(of: ":") else { continue }
            let key = text[..<separator]
            let value = String(text[text.index(after: separator)...])
            switch key {
            case "product": product = value
            case "model": model = value
            case "device": device = value
            case "transport_id": transportID = Int(value)
            default: break
            }
        }

        self.serial = serial
        self.state = state
        self.product = product
        self.model = model
        self.device = device
        self.transportID = transportID
    }

    public init(
        serial: String,
        state: String,
        product: String? = nil,
        model: String? = nil,
        device: String? = nil,
        transportID: Int? = nil
    ) {
        self.serial = serial
        self.state = state
        self.product = product
        self.model = model
        self.device = device
        self.transportID = transportID
    }
}
