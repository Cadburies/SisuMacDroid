import Foundation

/// Wi-Fi debugging pairing for the setup window. Pairing only teaches the
/// adb server to trust the phone; the driver connects nothing and owns
/// nothing here. The adb server (or Android Studio) brings the phone online
/// over Wi-Fi, and the driver mounts it like any listed device.
public enum WirelessPairing {
    /// Splits the "IP address & Port" text the phone shows.
    public static func parse(_ address: String) -> (host: String, port: UInt16)? {
        let text = address.trimmingCharacters(in: .whitespaces)
        guard let colon = text.lastIndex(of: ":"),
              let port = UInt16(text[text.index(after: colon)...]), port > 0 else { return nil }
        var host = String(text[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host.isEmpty ? nil : (host, port)
    }

    /// Returns adb's confirmation, or throws a message for the user. An
    /// empty `address` finds the phone's pairing dialog over Bonjour.
    public static func pair(
        address: String,
        code: String,
        server: ADBServerEndpoint = .default,
        discover: () -> [PairingDiscovery.Service] = { PairingDiscovery.find() }
    ) throws -> String {
        var address = address.trimmingCharacters(in: .whitespaces)
        if address.isEmpty {
            let found = discover()
            guard found.count == 1 else {
                throw ADBError.serverFailure(found.isEmpty
                    ? "no phone is showing “Pair device with pairing code” on this network; type its IP address & port"
                    : "several phones are pairing; type the IP address & port of yours")
            }
            address = found[0].address
        }
        guard let (host, port) = parse(address) else {
            throw ADBError.serverFailure("enter the IP address and port shown under “Pair device with pairing code”")
        }
        let connector = ADBServerConnector(endpoint: server, operationTimeout: 30)
        do {
            return try connector.connect().pair(code: code, host: host.contains(":") ? "[\(host)]" : host, port: port)
        } catch ADBError.serverFailure(let message) where message.contains("Unable to start pairing client") {
            // adb could not open a TCP connection to the pairing port.
            throw ADBError.serverFailure(
                "this Mac cannot reach the phone at \(host):\(port). Check that both are on the same Wi-Fi network, "
                    + "and that the network does not isolate devices from each other (guest networks often do)"
            )
        }
    }
}
