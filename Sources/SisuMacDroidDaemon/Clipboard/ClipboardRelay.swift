import Foundation

/// What the relay needs from the phone link; `ClipboardBridge` in the app,
/// a fake in tests.
public protocol ClipboardLink: AnyObject, Sendable {
    func isInstalled() throws -> Bool
    func install(apk: URL) throws
    func start() throws
    func stop()
    @discardableResult func send(_ text: String) throws -> Bool
}

extension ClipboardBridge: ClipboardLink {}

/// Opt-in Mac → Android clipboard. Owns the companion start/stop for the
/// mounted ADB phone. One send at a time; a failure is shown, never retried
/// in a loop. File I/O never waits for it.
public actor ClipboardRelay {
    public enum State: Equatable, Sendable {
        case off
        case needsADB
        case notInstalled
        case ready
        case unavailable(String)

        public var text: String {
            switch self {
            case .off: return "Clipboard sync is off"
            case .needsADB: return ClipboardError.needsADB.description
            case .notInstalled: return "Clipboard companion is not installed"
            case .ready: return "Clipboard sync is on"
            case .unavailable(let reason): return "Clipboard unavailable: \(reason)"
            }
        }
    }

    public private(set) var state: State
    /// Set when the last sent text was cut to `ClipboardWire.maxBytes`.
    public private(set) var lastTruncated = false
    private var enabled: Bool
    private var link: (any ClipboardLink)?
    private var observer: (@Sendable (State) -> Void)?

    public init(enabled: Bool) {
        self.enabled = enabled
        self.state = enabled ? .needsADB : .off
    }

    public func setObserver(_ observer: (@Sendable (State) -> Void)?) {
        self.observer = observer
        observer?(state)
    }

    public var isEnabled: Bool { enabled }

    public func setEnabled(_ on: Bool) async {
        enabled = on
        if on {
            await prepare()
        } else {
            link?.stop()
            update(.off)
        }
    }

    /// The mounted phone changed: an ADB link, or nil (MTP, unmounted, paused).
    /// The previous link's companion is stopped; it is driver-owned.
    public func attach(_ newLink: (any ClipboardLink)?) async {
        if let link, link !== newLink { link.stop() }
        link = newLink
        await prepare()
    }

    public func install(apk: URL) async -> String? {
        guard let link else { return ClipboardError.needsADB.description }
        do {
            try link.install(apk: apk)
        } catch {
            update(.unavailable(String(describing: error)))
            return String(describing: error)
        }
        await prepare()
        return nil
    }

    public func send(_ text: String) async {
        guard enabled, let link, state == .ready || isUnavailable else { return }
        do {
            lastTruncated = try link.send(text)
            update(.ready)
        } catch let error as ClipboardError {
            update(error == .notInstalled ? .notInstalled : .unavailable(Self.reason(error)))
        } catch {
            update(.unavailable(String(describing: error)))
        }
    }

    private var isUnavailable: Bool {
        if case .unavailable = state { return true }
        return false
    }

    private func prepare() async {
        guard enabled else { return update(.off) }
        guard let link else { return update(.needsADB) }
        do {
            guard try link.isInstalled() else { return update(.notInstalled) }
            try link.start()
            update(.ready)
        } catch {
            update(.unavailable(Self.reason(error)))
        }
    }

    private static func reason(_ error: Error) -> String {
        if case ClipboardError.unavailable(let reason) = error { return reason }
        return String(describing: error)
    }

    private func update(_ new: State) {
        state = new
        observer?(new)
    }
}
