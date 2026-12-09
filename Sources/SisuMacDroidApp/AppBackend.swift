import Foundation
import SisuMacDroidCore
import SisuMacDroidDaemon

/// `DriverBackend` over FSKit and `MountController`. The controller calls
/// it one operation at a time; the lock guards the session pointer for
/// readers on other threads.
final class AppBackend: DriverBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var session: MountSession?
    /// Fired when the mounted transport's session dies (MTP unplug, reset,
    /// wedge timeout), so the controller unmounts and reconnects.
    private let onTransportLost: @Sendable () -> Void

    init(onTransportLost: @escaping @Sendable () -> Void) {
        self.onTransportLost = onTransportLost
    }

    var currentSession: MountSession? { lock.withLock { session } }

    func mount(pin: TransportPin) async throws -> MountedVolume {
        let newSession = try await Task.detached { try MountController.prepare(pin: pin).0 }.value
        do {
            let url = try await MountController.mount(newSession)
            newSession.mountURL = url
            lock.withLock { session = newSession }
            newSession.phone.onLost(onTransportLost)
            return MountedVolume(transport: newSession.phone.transport, volumeName: newSession.phone.volumeName, path: url.path)
        } catch {
            _ = await Task.detached { newSession.tearDown(force: true) }.value
            throw error
        }
    }

    func unmount(force: Bool) async -> String? {
        guard let current = currentSession else { return nil }
        let problem = await Task.detached { current.tearDown(force: force) }.value
        if problem == nil || force {
            lock.withLock { session = nil }
        }
        return problem
    }

    func release() async {
        guard let current = currentSession else { return }
        await Task.detached { current.release() }.value
        lock.withLock { session = nil }
    }

    func phonePresent() async -> Bool {
        await Task.detached {
            if !USBPhones.attachedSerials().isEmpty { return true }
            let devices = (try? ADBHostClient().devices()) ?? []
            return devices.contains { $0.isOnline }
        }.value
    }

    func mountedPhoneReachable() async -> Bool {
        guard let current = currentSession else { return false }
        guard current.phone.isHealthy() else { return false }
        let serial = current.phone.serial
        let transport = current.phone.transport
        return await Task.detached {
            switch transport {
            case .usbMTP, .usbADB:
                let serials = USBPhones.attachedSerials()
                // A phone that reports no serial over MTP: any attached phone.
                return serials.contains(serial) || (serial == "unknown" && !serials.isEmpty)
            case .wifiADB:
                let devices = (try? ADBHostClient().devices()) ?? []
                return devices.contains { $0.serial == serial && $0.isOnline }
            }
        }.value
    }

    func betterTransportAvailable(than current: Transport) async -> Bool {
        guard current == .usbMTP, let serial = currentSession?.phone.serial else { return false }
        return await Task.detached {
            let devices = (try? ADBHostClient().devices()) ?? []
            return devices.contains { $0.isOnline && ($0.serial == serial || serial == "unknown") }
        }.value
    }

    func volumeIsMounted(_ path: String) async -> Bool {
        MountController.ourMounts().contains(path)
    }
}
