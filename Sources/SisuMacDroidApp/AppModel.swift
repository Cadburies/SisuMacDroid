import AppKit
import Foundation
import FSKit
import Observation

/// Window state until the menu-bar item replaces it (backlog: pause/resume).
@MainActor
@Observable
final class AppModel {
    private(set) var status = "Not mounted"
    private(set) var mountPath: URL?
    private(set) var busy = false
    private var session: MountSession?

    var isMounted: Bool { session != nil }

    func openExtensionSettings() {
        _ = FSClient.shared.openFileSystemExtensionsSettings()
    }

    func mountPhone() async {
        guard session == nil, !busy else { return }
        busy = true
        defer { busy = false }
        status = "Connecting to phone…"
        let prepared: Result<(MountSession, String), Error> = await Task.detached {
            do {
                let (session, configuration) = try MountController.prepare()
                return .success((session, configuration.volumeName))
            } catch {
                return .failure(error)
            }
        }.value

        switch prepared {
        case .failure(let error):
            status = "Connect failed: \(error)"
            report("MOUNT_FAILED \(error)")
        case .success(let (newSession, name)):
            status = "Mounting \(name)…"
            do {
                let url = try await MountController.mount(newSession)
                newSession.mountURL = url
                session = newSession
                mountPath = url
                status = "Mounted \(name) over \(newSession.phone.transport.rawValue)"
                report("MOUNTED \(url.path) \(newSession.phone.transport.rawValue)")
            } catch {
                _ = await Task.detached { newSession.tearDown(force: true) }.value
                status = "Mount failed: \(error.localizedDescription)"
                report("MOUNT_FAILED \(error.localizedDescription)")
            }
        }
    }

    func unmount() async {
        guard let current = session, !busy else { return }
        busy = true
        defer { busy = false }
        status = "Unmounting…"
        let problem = await Task.detached { current.tearDown(force: false) }.value
        if let problem {
            // Still mounted and served; the user can close files and retry.
            status = "Unmount problem: \(problem)"
            report("UNMOUNT_FAILED \(problem)")
            return
        }
        session = nil
        mountPath = nil
        status = "Not mounted"
        report("UNMOUNTED")
    }

    /// Blocking teardown for app termination and SIGTERM.
    nonisolated func tearDownForExit(_ session: MountSession?) {
        guard let session else { return }
        let problem = session.tearDown(force: true)
        print(problem.map { "UNMOUNT_FAILED \($0)" } ?? "UNMOUNTED")
        fflush(stdout)
    }

    var currentSession: MountSession? { session }

    private func report(_ line: String) {
        print(line)
        fflush(stdout)
    }
}
