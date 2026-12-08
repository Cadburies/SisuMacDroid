import SisuMacDroidCore

public enum ConnectionMode: Equatable, Sendable {
    case active(Transport)
    case paused
    case ejected
    case offline
    case failed(String)
}

/// The one pause/attach/eject state machine. Any caller that changes
/// connectivity goes through these methods so pause cannot be bypassed.
public struct ConnectionState: Equatable, Sendable {
    public private(set) var mode: ConnectionMode

    public init() {
        self.mode = .offline
    }

    /// A device became reachable. A paused driver stays paused; an explicit
    /// resume is required, even across a replug.
    public mutating func attach(_ transport: Transport) {
        if mode == .paused { return }
        mode = .active(transport)
    }

    /// The device disappeared. Pause survives detach; every other state drops
    /// to offline. Detach also clears an eject marker for the next attach.
    public mutating func detach() {
        switch mode {
        case .active, .ejected, .failed:
            mode = .offline
        case .paused, .offline:
            break
        }
    }

    /// The single pause path. Stop work and release owned resources in the
    /// daemon, then enter this state. It persists until resume.
    public mutating func pause() {
        mode = .paused
    }

    /// Resume only from paused. Without a device this is offline; a later
    /// attach mounts normally.
    public mutating func resume(device: Transport?) {
        guard mode == .paused else { return }
        mode = device.map(ConnectionMode.active) ?? .offline
    }

    /// Finder eject. Only meaningful for a mounted volume. It lasts for the
    /// current attach; an explicit mount or a replug clears it.
    public mutating func eject() {
        guard case .active = mode else { return }
        mode = .ejected
    }

    /// Explicit mount from the menu or CLI. It clears eject but never overrides
    /// a paused driver.
    public mutating func mount(device: Transport?) {
        guard mode != .paused else { return }
        mode = device.map(ConnectionMode.active) ?? .offline
    }

    /// A mounted transport failed. The next attach or explicit mount recovers.
    public mutating func fail(_ message: String) {
        guard case .active = mode else { return }
        mode = .failed(message)
    }
}
