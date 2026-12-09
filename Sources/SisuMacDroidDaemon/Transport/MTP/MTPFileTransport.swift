import Foundation

public enum MTPTransportError: Error, Equatable, Sendable, CustomStringConvertible {
    case sidecarLaunch(String)
    case sidecarExited(status: Int32, message: String)
    case timeout
    case protocolFailure(String)
    /// ADB is online for this phone; MTP must not claim the USB device.
    case adbActive(serial: String)
    /// The ADB server answered abnormally, so "ADB is not active" is unproven.
    case adbStateUnknown(String)
    case noDevice(String)
    case multipleDevices(String)
    /// Another app (Android File Transfer, Image Capture, Photos) holds MTP.
    case exclusiveAccess(String)
    /// The phone refused, usually because it is locked.
    case accessDenied(String)
    case permissionDenied(String)
    /// The phone exposes no storage: locked, or USB mode is not File transfer.
    case storageUnavailable
    case alreadyOpen
    case notOpen
    case notFound(String)
    case notDirectory(String)
    case isDirectory(String)
    /// More than one object in the folder has this exact UTF-8 name.
    case ambiguousName(String)
    case invalidRequest(String)
    case staleHandle(String)
    case disconnected
    case deviceReset
    case shortRead(String)
    /// The destination folder already holds an object with this name.
    case exists(String)
    case storageFull
    /// The name is too long for MTP (254 UTF-16 units).
    case invalidName(String)
    case device(code: String, message: String, retryable: Bool)

    init(code: String, message: String, retryable: Bool) {
        switch code {
        case "no_device": self = .noDevice(message)
        case "multiple_devices": self = .multipleDevices(message)
        case "exclusive_access": self = .exclusiveAccess(message)
        case "access_denied": self = .accessDenied(message)
        case "permission_denied": self = .permissionDenied(message)
        case "already_open": self = .alreadyOpen
        case "not_open": self = .notOpen
        case "not_found": self = .notFound(message)
        case "not_a_directory": self = .notDirectory(message)
        case "is_a_directory": self = .isDirectory(message)
        case "ambiguous_name": self = .ambiguousName(message)
        case "invalid_request": self = .invalidRequest(message)
        case "stale_handle": self = .staleHandle(message)
        case "disconnected": self = .disconnected
        case "device_reset": self = .deviceReset
        case "short_read": self = .shortRead(message)
        case "exists": self = .exists(message)
        case "storage_full": self = .storageFull
        case "invalid_name": self = .invalidName(message)
        case "timeout": self = .timeout
        default: self = .device(code: code, message: message, retryable: retryable)
        }
    }

    public var description: String {
        switch self {
        case .sidecarLaunch(let message): return "Could not start the MTP helper: \(message)"
        case .sidecarExited(let status, let message):
            return "MTP helper exited (\(status)): \(message.isEmpty ? "no message" : message)"
        case .timeout: return "The phone stopped answering over MTP; unplug and replug it (unlocked, File transfer)"
        case .protocolFailure(let message): return "MTP helper protocol failure: \(message)"
        case .adbActive(let serial): return "ADB is active for \(serial); MTP stays off so debugging is not disturbed"
        case .adbStateUnknown(let message): return "Could not confirm ADB is idle: \(message)"
        case .noDevice(let message): return message
        case .multipleDevices(let message): return message
        case .exclusiveAccess(let message): return message
        case .accessDenied(let message): return "The phone refused access (unlock it): \(message)"
        case .permissionDenied(let message): return "macOS denied USB access: \(message)"
        case .storageUnavailable: return "The phone exposes no storage; unlock it and choose File transfer"
        case .alreadyOpen: return "An MTP session is already open"
        case .notOpen: return "No MTP session is open"
        case .notFound(let path): return "Not found: \(path)"
        case .notDirectory(let path): return "Not a folder: \(path)"
        case .isDirectory(let path): return "Is a folder: \(path)"
        case .ambiguousName(let path): return "More than one item is named \(path)"
        case .invalidRequest(let message): return "Invalid MTP request: \(message)"
        case .staleHandle(let message): return "Stale MTP handle: \(message)"
        case .disconnected: return "The phone disconnected"
        case .deviceReset: return "The phone's MTP session was reset; reopen to continue"
        case .shortRead(let message): return "Short MTP read: \(message)"
        case .exists(let message): return "Already exists: \(message)"
        case .storageFull: return "The phone's storage is full"
        case .invalidName(let message): return "Name not allowed over MTP: \(message)"
        case .device(let code, let message, _): return "MTP error \(code): \(message)"
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .timeout: return true
        case .device(_, _, let retryable): return retryable
        default: return false
        }
    }
}

public struct MTPDeviceSummary: Equatable, Sendable {
    public let serial: String?
    public let vendorID: UInt16
    public let productID: UInt16
    public let manufacturer: String?
    public let product: String?
    /// The phone's model as MTP reports it (e.g. `SM-S928U1`); set after open.
    public let model: String?
}

public struct MTPStorage: Equatable, Sendable {
    public let id: UInt64
    public let description: String
    public let totalBytes: UInt64
    public let freeBytes: UInt64
    /// False when the storage or device refuses writes: mount read-only.
    public let isWritable: Bool
}

public struct MTPEntry: Equatable, Sendable {
    public let handle: UInt64
    /// The containing folder's handle; 0 is the storage root.
    public let parent: UInt64
    public let name: String
    public let size: UInt64
    public let isDirectory: Bool
    public let modified: Date?
    /// Another entry in the same folder has identical UTF-8 bytes.
    public let isDuplicateName: Bool
    /// False when the name cannot be a path component (`/`, NUL, `.`, `..`, empty).
    public let isValidName: Bool

    public var nameBytes: Data { Data(name.utf8) }
}

/// MTP file access through the `sisumacdroid-mtp` sidecar. One sidecar
/// process owns one serialized MTP session. Opening refuses while ADB is
/// online for the same phone, so MTP never claims a device being debugged.
public final class MTPFileTransport: @unchecked Sendable {
    public static let maxReadLength: UInt64 = 16 * 1024 * 1024

    public let device: MTPDeviceSummary
    public private(set) var storages: [MTPStorage]
    private let sidecar: MTPSidecarProcess
    private let timeZone: TimeZone

    /// - Parameters:
    ///   - adb: checked before the USB device is opened. `nil` skips the check
    ///     (only for callers that already proved ADB is not in use).
    ///   - timeZone: zone for device dates written without an offset (Android
    ///     writes wall-clock time in the phone's zone).
    public static func open(
        sidecar executable: URL,
        arguments: [String] = [],
        serial: String? = nil,
        adb: ADBHostClient?,
        timeZone: TimeZone = .current,
        frameTimeout: TimeInterval = 30
    ) throws -> MTPFileTransport {
        let sidecar = try MTPSidecarProcess(
            executable: executable,
            arguments: arguments,
            frameTimeout: frameTimeout
        )
        do {
            let candidates = try sidecar.request("devices")["devices"] as? [[String: Any]] ?? []
            let chosen = try choose(serial: serial, from: candidates.map(deviceSummary))
            if let adb, let chosenSerial = chosen.serial {
                try requireADBIdle(adb, serial: chosenSerial)
            }
            var fields: [String: Any] = [:]
            if let chosenSerial = chosen.serial {
                fields["serial"] = chosenSerial
            }
            let reply = try sidecar.request("open", fields)
            let device = deviceSummary(reply["device"] as? [String: Any] ?? [:])
            let storages = (reply["storages"] as? [[String: Any]] ?? []).map(storage)
            return MTPFileTransport(
                device: device,
                storages: storages,
                sidecar: sidecar,
                timeZone: timeZone
            )
        } catch {
            sidecar.close()
            throw error
        }
    }

    private init(
        device: MTPDeviceSummary,
        storages: [MTPStorage],
        sidecar: MTPSidecarProcess,
        timeZone: TimeZone
    ) {
        self.device = device
        self.storages = storages
        self.sidecar = sidecar
        self.timeZone = timeZone
    }

    deinit {
        sidecar.close()
    }

    var sidecarProcessIdentifier: Int32 { sidecar.processIdentifier }

    /// The USB session died (unplug, reset, wedge timeout); reopen to continue.
    public var isSessionLost: Bool { sidecar.isLost }

    /// Called once when the session is lost, on the failing request's thread.
    public func onSessionLost(_ handler: @escaping @Sendable () -> Void) {
        sidecar.setOnLost(handler)
    }

    /// The first storage (Android's "Internal shared storage"), re-querying
    /// when none was visible: storages appear once the phone is unlocked.
    public func primaryStorage() throws -> MTPStorage {
        if let first = storages.first {
            return first
        }
        guard let first = try refreshStorages().first else {
            throw MTPTransportError.storageUnavailable
        }
        return first
    }

    @discardableResult
    public func refreshStorages() throws -> [MTPStorage] {
        let reply = try sidecar.request("storages")
        storages = (reply["storages"] as? [[String: Any]] ?? []).map(Self.storage)
        return storages
    }

    /// Lists a folder; `parent == nil` is the storage root. Sorted by UTF-8 bytes.
    public func list(storage: UInt64, parent: UInt64? = nil) throws -> [MTPEntry] {
        var fields: [String: Any] = ["storage": storage]
        if let parent {
            fields["parent"] = parent
        }
        let reply = try sidecar.request("list", fields)
        return (reply["entries"] as? [[String: Any]] ?? []).map(entry)
    }

    public func stat(storage: UInt64, handle: UInt64) throws -> MTPEntry {
        let reply = try sidecar.request("stat", ["storage": storage, "handle": handle])
        return entry(reply["entry"] as? [String: Any] ?? [:])
    }

    /// Resolves path components from the storage root. Duplicate names are
    /// `ambiguousName`, never silently the first match.
    public func resolve(storage: UInt64, components: [String]) throws -> MTPEntry {
        let reply = try sidecar.request("resolve", ["storage": storage, "path": components])
        return entry(reply["entry"] as? [String: Any] ?? [:])
    }

    /// Streams up to `length` bytes from `offset`, clamped to the file size.
    /// Returns the byte count delivered; 0 at or past EOF. `length` is at most
    /// `maxReadLength`; page larger reads.
    @discardableResult
    public func read(
        storage: UInt64,
        handle: UInt64,
        offset: UInt64,
        length: UInt64,
        onChunk: (Data) throws -> Void
    ) throws -> UInt64 {
        let reply = try withoutActuallyEscaping(onChunk) { onChunk in
            try sidecar.request(
                "read",
                ["storage": storage, "handle": handle, "offset": offset, "length": length],
                onData: onChunk
            )
        }
        return (reply["bytes"] as? NSNumber)?.uint64Value ?? 0
    }

    /// Uploads `localFile` (exactly `size` bytes) as a new object `name` in
    /// `parent` (0 = storage root). The sidecar streams the file in bounded
    /// chunks and deletes any partial object on failure. It does not check for
    /// an existing object of that name; callers do.
    public func upload(
        storage: UInt64,
        parent: UInt64,
        name: String,
        localFile: URL,
        size: UInt64
    ) throws -> MTPEntry {
        let reply = try sidecar.request("upload", [
            "storage": storage,
            "parent": parent,
            "name": name,
            "local_path": localFile.path,
            "size": size,
        ])
        return entry(reply["entry"] as? [String: Any] ?? [:])
    }

    /// Creates a folder `name` in `parent` (0 = storage root).
    public func createFolder(storage: UInt64, parent: UInt64, name: String) throws -> MTPEntry {
        let reply = try sidecar.request("create_folder", ["storage": storage, "parent": parent, "name": name])
        return entry(reply["entry"] as? [String: Any] ?? [:])
    }

    /// Deletes one object. On Android deleting a folder deletes its contents.
    public func delete(storage: UInt64, handle: UInt64) throws {
        _ = try sidecar.request("delete", ["storage": storage, "handle": handle])
    }

    /// Renames in place; the handle is unchanged.
    public func rename(storage: UInt64, handle: UInt64, name: String) throws -> MTPEntry {
        let reply = try sidecar.request("rename", ["storage": storage, "handle": handle, "name": name])
        return entry(reply["entry"] as? [String: Any] ?? [:])
    }

    /// Moves into `parent` (0 = storage root) on the same storage, keeping the
    /// name and handle.
    public func move(storage: UInt64, handle: UInt64, parent: UInt64) throws -> MTPEntry {
        let reply = try sidecar.request("move", ["storage": storage, "handle": handle, "parent": parent])
        return entry(reply["entry"] as? [String: Any] ?? [:])
    }

    /// Releases the USB session and stops the sidecar.
    public func close() {
        sidecar.close()
    }

    private static func choose(serial: String?, from candidates: [MTPDeviceSummary]) throws -> MTPDeviceSummary {
        if let serial {
            guard let match = candidates.first(where: { $0.serial == serial }) else {
                throw MTPTransportError.noDevice("no MTP device with serial \(serial)")
            }
            return match
        }
        switch candidates.count {
        case 0: throw MTPTransportError.noDevice("no MTP device is connected")
        case 1: return candidates[0]
        default:
            let serials = candidates.map { $0.serial ?? "unknown" }.joined(separator: ", ")
            throw MTPTransportError.multipleDevices("multiple MTP devices; choose one: \(serials)")
        }
    }

    /// The USB serial an Android phone reports to MTP is its ADB serial. An
    /// online ADB device with that serial blocks MTP; unauthorized or offline
    /// ADB does not. A missing ADB server means ADB is not in use.
    private static func requireADBIdle(_ adb: ADBHostClient, serial: String) throws {
        let devices: [ADBDevice]
        do {
            devices = try adb.devices()
        } catch ADBError.serverUnavailable {
            return
        } catch {
            throw MTPTransportError.adbStateUnknown(String(describing: error))
        }
        if devices.contains(where: { $0.serial == serial && $0.isOnline }) {
            throw MTPTransportError.adbActive(serial: serial)
        }
    }

    private static func deviceSummary(_ object: [String: Any]) -> MTPDeviceSummary {
        MTPDeviceSummary(
            serial: object["serial"] as? String,
            vendorID: (object["vendor_id"] as? NSNumber)?.uint16Value ?? 0,
            productID: (object["product_id"] as? NSNumber)?.uint16Value ?? 0,
            manufacturer: object["manufacturer"] as? String,
            product: object["product"] as? String,
            model: object["model"] as? String
        )
    }

    private static func storage(_ object: [String: Any]) -> MTPStorage {
        MTPStorage(
            id: (object["id"] as? NSNumber)?.uint64Value ?? 0,
            description: object["description"] as? String ?? "",
            totalBytes: (object["total_bytes"] as? NSNumber)?.uint64Value ?? 0,
            freeBytes: (object["free_bytes"] as? NSNumber)?.uint64Value ?? 0,
            isWritable: object["writable"] as? Bool ?? false
        )
    }

    private func entry(_ object: [String: Any]) -> MTPEntry {
        MTPEntry(
            handle: (object["handle"] as? NSNumber)?.uint64Value ?? 0,
            parent: (object["parent"] as? NSNumber)?.uint64Value ?? 0,
            name: object["name"] as? String ?? "",
            size: (object["size"] as? NSNumber)?.uint64Value ?? 0,
            isDirectory: object["folder"] as? Bool ?? false,
            modified: (object["modified"] as? [String: Any]).flatMap(date),
            isDuplicateName: object["duplicate"] as? Bool ?? false,
            isValidName: object["valid_name"] as? Bool ?? false
        )
    }

    /// Converts `wall` ("YYYY-MM-DDTHH:MM:SS") with the written offset, or with
    /// `timeZone` for that specific date so DST is honored.
    private func date(_ timestamp: [String: Any]) -> Date? {
        guard let wall = timestamp["wall"] as? String else { return nil }
        let parts = wall.split(whereSeparator: { $0 == "-" || $0 == "T" || $0 == ":" }).compactMap { Int($0) }
        guard parts.count == 6 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        if let minutes = (timestamp["offset_minutes"] as? NSNumber)?.intValue {
            guard let zone = TimeZone(secondsFromGMT: minutes * 60) else { return nil }
            calendar.timeZone = zone
        } else {
            calendar.timeZone = timeZone
        }
        let components = DateComponents(
            year: parts[0], month: parts[1], day: parts[2],
            hour: parts[3], minute: parts[4], second: parts[5]
        )
        guard components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }
}
