import Foundation

/// What the menu and `sisumacdroid status` show. Owned by the daemon's
/// `DriverController`; everything else only reads it.
public struct DriverStatus: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case active, paused, ejected, offline, failed
    }

    public var mode: Mode
    /// Set while a mount, unmount, pause, or resume is running.
    public var working: Bool
    public var transport: Transport?
    public var volumeName: String?
    public var mountPath: String?
    /// The last problem or notice in plain words; nil when there is nothing to say.
    public var message: String?
    /// Seconds until the next automatic reconnect attempt, when one is scheduled.
    public var retryInSeconds: Int?

    public init(
        mode: Mode,
        working: Bool = false,
        transport: Transport? = nil,
        volumeName: String? = nil,
        mountPath: String? = nil,
        message: String? = nil,
        retryInSeconds: Int? = nil
    ) {
        self.mode = mode
        self.working = working
        self.transport = transport
        self.volumeName = volumeName
        self.mountPath = mountPath
        self.message = message
        self.retryInSeconds = retryInSeconds
    }

    /// One line for the menu header and the CLI.
    public var summary: String {
        switch mode {
        case .active:
            let name = volumeName ?? "phone"
            let over = transport.map { " over \($0.label)" } ?? ""
            return "Mounted \(name)\(over)"
        case .paused:
            return "Paused"
        case .ejected:
            return "Ejected; replug or choose Mount"
        case .offline:
            if working { return "Connecting to phone…" }
            if let retryInSeconds { return "Waiting for phone (retry in \(retryInSeconds)s)" }
            return "No phone"
        case .failed:
            return "Failed"
        }
    }
}

extension Transport {
    /// The UI label from the transport table.
    public var label: String {
        switch self {
        case .usbADB: return "USB (ADB)"
        case .wifiADB: return "Wi-Fi (ADB)"
        case .usbMTP: return "USB (MTP)"
        }
    }
}

/// CLI and app requests to the daemon. Every one goes through the same
/// `DriverController` method the menu uses.
public enum ControlCommand: String, Codable, CaseIterable, Sendable {
    case status, mount, eject, pause, resume
}

public struct ControlReply: Codable, Equatable, Sendable {
    public var status: DriverStatus
    /// Set when the command did not do what was asked.
    public var error: String?

    public init(status: DriverStatus, error: String? = nil) {
        self.status = status
        self.error = error
    }
}
