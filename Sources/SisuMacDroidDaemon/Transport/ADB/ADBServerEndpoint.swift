import Foundation

/// The local adb server socket. The driver never owns the server lifecycle; it
/// only speaks to this endpoint and never sends `host:kill`.
public struct ADBServerEndpoint: Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: UInt16

    public init(host: String = "127.0.0.1", port: UInt16 = 5037) {
        self.host = host
        self.port = port
    }

    public static let `default` = ADBServerEndpoint()

    /// The serial form adb uses for a TCP device endpoint.
    public var serial: String { "\(host):\(port)" }

    public var description: String { serial }
}
