import Foundation
import IOKit
import IOKit.usb
import os

/// USB interfaces that mean "an Android phone is attached": MTP/PTP (still
/// image class or an interface named MTP) or the ADB interface.
public enum USBPhones {
    public struct Interface: Equatable, Sendable {
        public var interfaceClass: Int
        public var subclass: Int
        public var interfaceProtocol: Int
        public var name: String?

        public init(interfaceClass: Int, subclass: Int, interfaceProtocol: Int, name: String? = nil) {
            self.interfaceClass = interfaceClass
            self.subclass = subclass
            self.interfaceProtocol = interfaceProtocol
            self.name = name
        }
    }

    public static func isPhoneInterface(_ interface: Interface) -> Bool {
        if interface.interfaceClass == 6, interface.subclass == 1 { return true }
        if interface.name == "MTP" { return true }
        return interface.interfaceClass == 0xFF && interface.subclass == 0x42 && interface.interfaceProtocol == 1
    }

    /// Serials of attached USB devices with a phone interface. A device
    /// without a serial is reported as "".
    public static func attachedSerials() -> Set<String> {
        var serials = Set<String>()
        forEachPhoneInterface { text in
            serials.insert(text("USB Serial Number") ?? text("kUSBSerialNumberString") ?? "")
        }
        return serials
    }

    /// Apps holding an attached phone's USB device exclusively (the IOKit
    /// `UsbExclusiveOwner`, e.g. Android File Transfer): named in the
    /// "MTP is held by another app" message. Kernel drivers also set this
    /// key (`AppleUSBACMControl` on the phone's serial interface); only
    /// user processes, recorded as "pid N, name", count as another app.
    public static func exclusiveOwners() -> [String] {
        var owners = Set<String>()
        forEachPhoneInterface { text in
            if let owner = text("UsbExclusiveOwner"), let name = userProcessName(owner) { owners.insert(name) }
        }
        return owners.sorted()
    }

    static func userProcessName(_ owner: String) -> String? {
        guard owner.hasPrefix("pid "), let comma = owner.firstIndex(of: ",") else { return nil }
        let name = owner[owner.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// Calls `body` for each phone interface with a property reader that
    /// also searches the parent device.
    private static func forEachPhoneInterface(_ body: ((String) -> String?) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func number(_ key: String) -> Int {
                (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? -1
            }
            func text(_ key: String) -> String? {
                IORegistryEntrySearchCFProperty(
                    service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
                ) as? String
            }
            let interface = Interface(
                interfaceClass: number("bInterfaceClass"),
                subclass: number("bInterfaceSubClass"),
                interfaceProtocol: number("bInterfaceProtocol"),
                name: IORegistryEntryCreateCFProperty(service, "kUSBString" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            )
            guard isPhoneInterface(interface) else { continue }
            body(text)
        }
    }
}

/// Event source for reconnects: USB attach/detach (IOKit notifications) and
/// adb device list changes (`host:track-devices`). No polling: it waits on
/// both. `onChange` is called on a private queue, debounced.
public final class DeviceWatcher: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "Devices")
    /// Delays before reconnecting to an absent adb server. The tracker never
    /// starts a server; it waits for one.
    static let adbRetrySeconds: [Double] = [2, 5, 15, 30, 60]

    private let queue = DispatchQueue(label: "com.frikolivier.SisuMacDroid.devices")
    private let onChange: @Sendable () -> Void
    private let adbEndpoint: ADBServerEndpoint
    private let lock = NSLock()
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var tracker: ADBDeviceTracker?
    private var stopped = false
    private var pending: DispatchWorkItem?

    public init(adbEndpoint: ADBServerEndpoint = .default, onChange: @escaping @Sendable () -> Void) {
        self.adbEndpoint = adbEndpoint
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    public func start() {
        queue.async { [self] in startUSB() }
        let thread = Thread { [self] in trackADB() }
        thread.name = "DeviceWatcher.adb"
        thread.start()
    }

    public func stop() {
        lock.lock()
        stopped = true
        let tracker = tracker
        lock.unlock()
        tracker?.close()
        queue.sync {
            iterators.forEach { IOObjectRelease($0) }
            iterators = []
            if let port { IONotificationPortDestroy(port) }
            port = nil
            pending?.cancel()
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// Coalesces bursts (a phone exposes several interfaces; adb sends a
    /// list per state change) into one event.
    private func changed() {
        queue.async { [self] in
            pending?.cancel()
            let item = DispatchWorkItem { [self] in
                guard !isStopped else { return }
                onChange()
            }
            pending = item
            queue.asyncAfter(deadline: .now() + 0.75, execute: item)
        }
    }

    private func startUSB() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            Self.logger.error("devices: IONotificationPortCreate failed")
            return
        }
        IONotificationPortSetDispatchQueue(port, queue)
        self.port = port
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else { return }
            let watcher = Unmanaged<DeviceWatcher>.fromOpaque(context).takeUnretainedValue()
            while case let service = IOIteratorNext(iterator), service != 0 {
                IOObjectRelease(service)
            }
            watcher.changed()
        }
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            // Interfaces, not devices: a phone's MTP/ADB interfaces appear
            // after the device and change when the USB mode changes.
            let result = IOServiceAddMatchingNotification(port, type, IOServiceMatching("IOUSBHostInterface"), callback, context, &iterator)
            guard result == KERN_SUCCESS else {
                Self.logger.error("devices: IOServiceAddMatchingNotification failed: \(result)")
                continue
            }
            // Arm the notification by draining the existing devices.
            while case let service = IOIteratorNext(iterator), service != 0 {
                IOObjectRelease(service)
            }
            iterators.append(iterator)
        }
    }

    private func trackADB() {
        var failures = 0
        while !isStopped {
            do {
                let tracker = try ADBHostClient(endpoint: adbEndpoint, operationTimeout: 5).trackDevices()
                lock.lock()
                if stopped {
                    lock.unlock()
                    tracker.close()
                    return
                }
                self.tracker = tracker
                lock.unlock()
                failures = 0
                while true {
                    _ = try tracker.next()
                    changed()
                }
            } catch {
                lock.withLock { tracker = nil }
                guard !isStopped else { return }
                if failures == 0 { changed() }
                let delay = Self.adbRetrySeconds[min(failures, Self.adbRetrySeconds.count - 1)]
                failures += 1
                Thread.sleep(forTimeInterval: delay)
            }
        }
    }
}
