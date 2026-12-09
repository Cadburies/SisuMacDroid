import Foundation
import XCTest
import SisuMacDroidCore
@testable import SisuMacDroidDaemon

/// Scriptable backend. Every call is recorded in order.
final class FakeDriverBackend: DriverBackend, @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { var description: String }

    private let lock = NSLock()
    private var _calls: [String] = []
    var present = true
    var reachable = true
    var mountFailures = 0
    var busy: String?
    var transport = Transport.usbMTP

    var calls: [String] { lock.withLock { _calls } }

    private func record(_ call: String) { lock.withLock { _calls.append(call) } }

    func mount(pin: TransportPin) async throws -> MountedVolume {
        record("mount")
        let fail = lock.withLock { () -> Bool in
            guard mountFailures > 0 else { return false }
            mountFailures -= 1
            return true
        }
        if fail { throw Failure(description: "phone locked") }
        return MountedVolume(transport: transport, volumeName: "Pixel (1234)", path: "/Volumes/Pixel (1234)")
    }

    func unmount(force: Bool) async -> String? {
        record(force ? "unmount-force" : "unmount")
        if !force, let busy { return busy }
        return nil
    }

    func release() async { record("release") }
    func phonePresent() async -> Bool { lock.withLock { present } }
    func mountedPhoneReachable() async -> Bool { lock.withLock { reachable } }
    var stillMounted = false
    func volumeIsMounted(_ path: String) async -> Bool { lock.withLock { stillMounted } }
    var better = false
    func betterTransportAvailable(than current: Transport) async -> Bool {
        let available = lock.withLock { better }
        if available { transport = .usbADB }
        return available
    }
}

/// Records requested delays and returns at once.
final class FakeSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var _delays: [Int] = []
    var delays: [Int] { lock.withLock { _delays } }

    var sleeper: DriverController.Sleeper {
        { [self] duration in
            lock.withLock { _delays.append(Int(duration.components.seconds)) }
            await Task.yield()
        }
    }
}

final class DriverControllerTests: XCTestCase {
    private var directory: URL!
    private var settingsURL: URL { directory.appendingPathComponent("settings.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func controller(_ backend: FakeDriverBackend, sleeper: FakeSleeper = FakeSleeper()) -> DriverController {
        DriverController(backend: backend, settingsURL: settingsURL, sleep: sleeper.sleeper)
    }

    /// Lets scheduled retry tasks run to completion.
    private func settle(_ controller: DriverController) async {
        for _ in 0..<50 {
            await Task.yield()
            _ = await controller.status()
        }
    }

    func testLaunchWithPhoneMountsOnce() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        await driver.devicesChanged()
        let status = await driver.status()
        XCTAssertEqual(status.mode, .active)
        XCTAssertEqual(status.transport, .usbMTP)
        XCTAssertEqual(backend.calls, ["mount"])
    }

    func testNoPhoneDoesNotMountOrRetry() async {
        let backend = FakeDriverBackend()
        backend.present = false
        let sleeper = FakeSleeper()
        let driver = controller(backend, sleeper: sleeper)
        await driver.devicesChanged()
        await settle(driver)
        XCTAssertEqual(backend.calls, [])
        XCTAssertEqual(sleeper.delays, [])
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .offline)
    }

    func testPauseUnmountsPersistsAndSurvivesRelaunch() async throws {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        let problem = await driver.pause()
        XCTAssertNil(problem)
        XCTAssertEqual(backend.calls, ["mount", "unmount-force"])
        XCTAssertTrue(try DriverSettings.load(from: settingsURL).paused)

        // Relaunch: paused, and device events do not mount.
        let relaunched = FakeDriverBackend()
        let again = controller(relaunched)
        await again.devicesChanged()
        let mode = await again.status().mode
        XCTAssertEqual(mode, .paused)
        XCTAssertEqual(relaunched.calls, [])
        let refused = await again.mount()
        XCTAssertNotNil(refused)
        XCTAssertEqual(relaunched.calls, [])
    }

    func testResumeRemountsAndClearsPersistedPause() async throws {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        _ = await driver.pause()
        let problem = await driver.resume()
        XCTAssertNil(problem)
        XCTAssertFalse(try DriverSettings.load(from: settingsURL).paused)
        XCTAssertEqual(backend.calls, ["mount"])
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .active)
    }

    func testUnreadableSettingsStartPaused() async throws {
        try Data("not json".utf8).write(to: settingsURL)
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        let status = await driver.status()
        XCTAssertEqual(status.mode, .paused)
        XCTAssertNotNil(status.message)
        XCTAssertEqual(backend.calls, [])
    }

    func testBusyEjectKeepsServingAndSaysWhy() async {
        let backend = FakeDriverBackend()
        backend.busy = "Resource busy"
        let driver = controller(backend)
        await driver.devicesChanged()
        let problem = await driver.eject()
        XCTAssertEqual(problem, "Still mounted: Resource busy")
        let status = await driver.status()
        XCTAssertEqual(status.mode, .active)
        XCTAssertNotNil(status.mountPath)
    }

    func testEjectBlocksAutoRemountUntilReplug() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        let ejected = await driver.eject()
        XCTAssertNil(ejected)
        await driver.devicesChanged()
        XCTAssertEqual(backend.calls, ["mount", "unmount"])
        var mode = await driver.status().mode
        XCTAssertEqual(mode, .ejected)

        backend.present = false
        await driver.devicesChanged()
        backend.present = true
        await driver.devicesChanged()
        mode = await driver.status().mode
        XCTAssertEqual(mode, .active)
        XCTAssertEqual(backend.calls, ["mount", "unmount", "mount"])
    }

    func testFinderEjectReleasesAndDoesNotRemount() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        await driver.volumeUnmounted(path: "/Volumes/Other")
        XCTAssertEqual(backend.calls, ["mount"])
        await driver.volumeUnmounted(path: "/Volumes/Pixel (1234)")
        await driver.devicesChanged()
        XCTAssertEqual(backend.calls, ["mount", "release"])
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .ejected)
    }

    func testLateUnmountNoticeAfterRemountIsIgnored() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        _ = await driver.pause()
        _ = await driver.resume()
        // The notice for the pause's unmount arrives after the remount at
        // the same path; the volume is mounted again, so it is not an eject.
        backend.stillMounted = true
        await driver.volumeUnmounted(path: "/Volumes/Pixel (1234)")
        XCTAssertEqual(backend.calls, ["mount", "unmount-force", "mount"])
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .active)
    }

    func testUSBDebuggingSwitchesMTPToADBAfterCleanUnmount() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        backend.better = true
        await driver.devicesChanged()
        let status = await driver.status()
        XCTAssertEqual(status.transport, .usbADB)
        XCTAssertEqual(backend.calls, ["mount", "unmount", "mount"])
    }

    func testBusyVolumeDefersTransportSwitch() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        backend.busy = "in use"
        backend.better = true
        await driver.devicesChanged()
        let status = await driver.status()
        XCTAssertEqual(status.transport, .usbMTP)
        XCTAssertEqual(status.mode, .active)
        XCTAssertNotNil(status.message)
        XCTAssertEqual(backend.calls, ["mount", "unmount"])
    }

    func testPinnedTransportIsNeverSwitched() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        _ = await driver.update { $0.pin = .pinned(.usbMTP) }
        await driver.devicesChanged()
        backend.better = true
        await driver.devicesChanged()
        XCTAssertEqual(backend.calls, ["mount"])
    }

    func testExplicitMountClearsEject() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        _ = await driver.eject()
        let mounted = await driver.mount()
        XCTAssertNil(mounted)
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .active)
    }

    func testUnplugUnmountsThenReplugMountsOnce() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        backend.reachable = false
        backend.present = false
        await driver.devicesChanged()
        var status = await driver.status()
        XCTAssertEqual(status.mode, .offline)
        XCTAssertNil(status.mountPath)
        XCTAssertEqual(backend.calls, ["mount", "unmount-force"])

        backend.reachable = true
        backend.present = true
        await driver.devicesChanged()
        await driver.devicesChanged()
        status = await driver.status()
        XCTAssertEqual(status.mode, .active)
        XCTAssertEqual(backend.calls, ["mount", "unmount-force", "mount"])
    }

    func testFailedReconnectBacksOffThenStops() async {
        let backend = FakeDriverBackend()
        backend.mountFailures = 100
        let sleeper = FakeSleeper()
        let driver = controller(backend, sleeper: sleeper)
        await driver.devicesChanged()
        await settle(driver)
        XCTAssertEqual(sleeper.delays, DriverController.backoffSeconds)
        XCTAssertEqual(backend.calls.count, DriverController.backoffSeconds.count + 1)
        let status = await driver.status()
        XCTAssertEqual(status.mode, .offline)
        XCTAssertNil(status.retryInSeconds)
        XCTAssertEqual(status.message, "phone locked")
    }

    func testReconnectSucceedsDuringBackoff() async {
        let backend = FakeDriverBackend()
        backend.mountFailures = 2
        let sleeper = FakeSleeper()
        let driver = controller(backend, sleeper: sleeper)
        await driver.devicesChanged()
        await settle(driver)
        XCTAssertEqual(sleeper.delays, [1, 2])
        XCTAssertEqual(backend.calls, ["mount", "mount", "mount"])
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .active)
    }

    func testPauseCancelsPendingRetry() async {
        let backend = FakeDriverBackend()
        backend.mountFailures = 100
        let gate = AsyncGate()
        let driver = DriverController(backend: backend, settingsURL: settingsURL) { _ in try await gate.wait() }
        await driver.devicesChanged()
        let retrying = await driver.status().retryInSeconds
        XCTAssertEqual(retrying, 1)
        _ = await driver.pause()
        await gate.open()
        await settle(driver)
        XCTAssertEqual(backend.calls, ["mount"])
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .paused)
    }

    func testSleepUnmountsAndWakeRemounts() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        await driver.willSleep()
        await driver.devicesChanged()
        XCTAssertEqual(backend.calls, ["mount", "unmount-force"])
        await driver.didWake()
        XCTAssertEqual(backend.calls, ["mount", "unmount-force", "mount"])
    }

    func testSleepWhilePausedStaysPaused() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        _ = await driver.pause()
        await driver.willSleep()
        await driver.didWake()
        XCTAssertEqual(backend.calls, [])
        let mode = await driver.status().mode
        XCTAssertEqual(mode, .paused)
    }

    func testQuitForcesUnmount() async {
        let backend = FakeDriverBackend()
        backend.busy = "busy"
        let driver = controller(backend)
        await driver.devicesChanged()
        let quit = await driver.quit()
        XCTAssertNil(quit)
        XCTAssertEqual(backend.calls, ["mount", "unmount-force"])
    }

    func testSettingsUpdateKeepsPauseFlag() async throws {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        _ = await driver.pause()
        let updated = await driver.update { $0.paused = false; $0.clipboardEnabled = true }
        XCTAssertNil(updated)
        let saved = try DriverSettings.load(from: settingsURL)
        XCTAssertTrue(saved.paused)
        XCTAssertTrue(saved.clipboardEnabled)
    }

    func testControlCommandsUseTheSamePaths() async {
        let backend = FakeDriverBackend()
        let driver = controller(backend)
        await driver.devicesChanged()
        var reply = await driver.handle(.pause)
        XCTAssertEqual(reply.status.mode, .paused)
        XCTAssertNil(reply.error)
        reply = await driver.handle(.resume)
        XCTAssertEqual(reply.status.mode, .active)
        reply = await driver.handle(.status)
        XCTAssertEqual(reply.status.volumeName, "Pixel (1234)")
        XCTAssertEqual(backend.calls, ["mount", "unmount-force", "mount"])
    }
}

/// A one-shot gate that blocks sleepers until opened.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async throws {
        if !isOpen {
            await withCheckedContinuation { waiters.append($0) }
        }
        try Task.checkCancellation()
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
