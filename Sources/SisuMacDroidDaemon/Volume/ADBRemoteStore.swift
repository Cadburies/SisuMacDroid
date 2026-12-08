import Foundation
import SisuMacDroidCore

/// `RemoteStore` over ADB shared storage. Objects are addressed by absolute
/// path under the transport root. Uploads land under a hidden temp name in
/// the target folder and are renamed into place with rename(2) (`mv -f -T`),
/// which replaces the old content atomically; a partial upload never sits
/// under a final name.
public final class ADBRemoteStore: RemoteStore, @unchecked Sendable {
    public let root: RemoteRef
    private let transport: ADBFileTransport
    private let isCaseInsensitive: Bool
    private let spaceLock = NSLock()
    private var space: (total: UInt64, available: UInt64, at: Date)?
    /// statfs arrives with nearly every write; the phone is asked at most
    /// this often.
    private let spaceTTL: TimeInterval = 5

    public init(transport: ADBFileTransport, isCaseInsensitive: Bool = true) {
        self.transport = transport
        self.isCaseInsensitive = isCaseInsensitive
        root = .path(transport.root)
    }

    public func capabilities() throws -> RemoteStoreCapabilities {
        let current = currentSpace()
        return RemoteStoreCapabilities(
            isWritable: true,
            isCaseInsensitive: isCaseInsensitive,
            totalBytes: current?.total,
            freeBytes: current?.available
        )
    }

    /// Unknown (nil) when the phone cannot say; never a guessed number.
    private func currentSpace() -> (total: UInt64, available: UInt64)? {
        spaceLock.lock()
        defer { spaceLock.unlock() }
        if let space, Date().timeIntervalSince(space.at) < spaceTTL {
            return (space.total, space.available)
        }
        guard let fresh = try? transport.storageSpace() else { return nil }
        space = (fresh.total, fresh.available, Date())
        return fresh
    }

    public func list(_ directory: RemoteRef) throws -> [RemoteItem] {
        let path = try devicePath(directory)
        return try perform {
            try transport.list(path).compactMap { entry in
                guard !entry.isSymlink, let child = try? path.appending(entry.name) else {
                    return nil
                }
                return Self.item(entry, at: child)
            }
        }
    }

    public func openReader(_ file: RemoteRef) throws -> any RemoteReader {
        let path = try devicePath(file)
        return try perform {
            guard let entry = try transport.stat(path) else {
                throw ADBTransportError.notFound(path.string)
            }
            if entry.isDirectory {
                throw ADBTransportError.isDirectory(path.string)
            }
            return ADBRemoteReader(try transport.openReader(path), store: self)
        }
    }

    public func upload(
        from local: URL,
        size: UInt64,
        modified: Date?,
        named name: String,
        in directory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteItem {
        let folder = try devicePath(directory)
        let target = try child(name, of: folder)
        let existingPath = try existing.map(devicePath)
        return try perform {
            // adbd's SEND creates missing parents; refuse instead.
            try requireDirectory(folder)
            if existingPath == nil, try transport.stat(target) != nil {
                throw ADBTransportError.exists(target.string)
            }

            let temp = try folder.appending(".sisumacdroid-\(UUID().uuidString).part")
            let discardTemp = { _ = try? self.transport.removeFile(temp) }
            let final: DevicePath
            do {
                let sent = try transport.push(local: local, to: temp, modified: modified)
                guard sent == size else {
                    throw ADBTransportError.localFile(
                        "expected \(size) bytes, read \(sent) from \(local.path)"
                    )
                }
                if let existingPath {
                    final = try replace(existingPath, with: temp, renamingTo: target)
                } else {
                    // Re-check: another writer may have created the name meanwhile.
                    if try transport.stat(target) != nil {
                        throw ADBTransportError.exists(target.string)
                    }
                    try transport.rename(from: temp, to: target, replacing: true)
                    final = target
                }
            } catch {
                discardTemp()
                throw error
            }
            guard let entry = try transport.stat(final) else {
                throw ADBTransportError.deviceFailure("uploaded \(final.string) is missing afterwards")
            }
            return Self.item(entry, at: final)
        }
    }

    public func makeDirectory(named name: String, in directory: RemoteRef) throws -> RemoteItem {
        let folder = try devicePath(directory)
        let target = try child(name, of: folder)
        return try perform {
            if try transport.stat(target) != nil {
                throw ADBTransportError.exists(target.string)
            }
            try transport.makeDirectory(target)
            guard let entry = try transport.stat(target) else {
                throw ADBTransportError.deviceFailure("created \(target.string) is missing afterwards")
            }
            return Self.item(entry, at: target)
        }
    }

    public func setModified(_ ref: RemoteRef, to date: Date) throws {
        let path = try devicePath(ref)
        try perform { try transport.setModified(path, to: date) }
    }

    public func remove(_ ref: RemoteRef, isDirectory: Bool) throws {
        let path = try devicePath(ref)
        guard path != transport.root else {
            throw RemoteStoreError.accessDenied("the storage root cannot be removed")
        }
        try perform {
            if isDirectory {
                try transport.removeEmptyDirectory(path)
            } else {
                try transport.removeFile(path)
            }
        }
    }

    public func rename(
        _ ref: RemoteRef,
        isDirectory: Bool,
        to name: String,
        in destinationDirectory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteRef {
        let source = try devicePath(ref)
        guard source != transport.root else {
            throw RemoteStoreError.accessDenied("the storage root cannot be renamed")
        }
        let folder = try devicePath(destinationDirectory)
        let target = try child(name, of: folder)
        let existingPath = try existing.map(devicePath).flatMap { $0 == source ? nil : $0 }
        if source == target {
            return .path(target)
        }
        if isDirectory, folder.components.starts(with: source.components, by: { $0.utf8.elementsEqual($1.utf8) }) {
            throw RemoteStoreError.invalidName("cannot move \(source.string) into itself")
        }
        return try perform {
            if let existingPath {
                return .path(try replace(existingPath, with: source, renamingTo: target))
            }
            if isCaseVariant(source, target) {
                // toybox mv sees one file and silently does nothing; two real
                // renames through a private name change the spelling.
                let temporary = try child(".sisumacdroid-\(UUID().uuidString).part", of: folder)
                try transport.rename(from: source, to: temporary, replacing: false)
                do {
                    try transport.rename(from: temporary, to: target, replacing: false)
                } catch {
                    try? transport.rename(from: temporary, to: source, replacing: false)
                    throw error
                }
                return .path(target)
            }
            if try transport.stat(target) != nil {
                throw ADBTransportError.exists(target.string)
            }
            try transport.rename(from: source, to: target, replacing: true)
            return .path(target)
        }
    }

    // MARK: - Helpers

    /// Moves `source` over `existing` with one rename(2), so `existing`'s
    /// name never stops resolving. When the requested `target` spelling
    /// differs (case or normalization), the result is then renamed to it
    /// unless `target` already resolves (a case-folding filesystem, where it
    /// is the same object). Returns the path that now names the object.
    private func replace(
        _ existing: DevicePath,
        with source: DevicePath,
        renamingTo target: DevicePath
    ) throws -> DevicePath {
        try transport.rename(from: source, to: existing, replacing: true)
        guard existing != target, try transport.stat(target) == nil else {
            return existing
        }
        try transport.rename(from: existing, to: target, replacing: false)
        return target
    }

    /// A case-only rename in one folder on a case-insensitive storage: the
    /// target "exists" only because it is the source itself.
    private func isCaseVariant(_ a: DevicePath, _ b: DevicePath) -> Bool {
        guard isCaseInsensitive,
              a.components.count == b.components.count,
              let lastA = a.components.last, let lastB = b.components.last,
              a.components.dropLast().elementsEqual(b.components.dropLast(), by: { $0.utf8.elementsEqual($1.utf8) }) else {
            return false
        }
        // Android's casefolding storage also ignores normalization.
        return lastA.decomposedStringWithCanonicalMapping.lowercased().utf8
            .elementsEqual(lastB.decomposedStringWithCanonicalMapping.lowercased().utf8)
    }

    private func requireDirectory(_ path: DevicePath) throws {
        guard let entry = try transport.stat(path) else {
            throw ADBTransportError.notFound(path.string)
        }
        guard entry.isDirectory else {
            throw ADBTransportError.notDirectory(path.string)
        }
    }

    private func devicePath(_ ref: RemoteRef) throws -> DevicePath {
        guard case .path(let path) = ref else {
            throw RemoteStoreError.notFound(ref.description)
        }
        return path
    }

    private func child(_ name: String, of folder: DevicePath) throws -> DevicePath {
        do {
            return try folder.appending(name)
        } catch {
            throw RemoteStoreError.invalidName(name)
        }
    }

    private static func item(_ entry: ADBRemoteEntry, at path: DevicePath) -> RemoteItem {
        RemoteItem(
            ref: .path(path),
            name: path.components.last ?? entry.name,
            isDirectory: entry.isDirectory,
            size: UInt64(entry.size),
            modified: entry.modified
        )
    }

    fileprivate func perform<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as ADBTransportError {
            throw Self.map(error)
        }
    }

    static func map(_ error: ADBTransportError) -> RemoteStoreError {
        switch error {
        case .notFound(let what): return .notFound(what)
        case .exists(let what): return .exists(what)
        case .notEmpty(let what): return .notEmpty(what)
        case .notDirectory(let what): return .notDirectory(what)
        case .isDirectory(let what): return .isDirectory(what)
        case .readOnly: return .readOnly
        case .permissionDenied(let what), .outsideRoot(let what): return .accessDenied(what)
        case .noSpace: return .noSpace
        case .pathTooLong: return .invalidName(error.description)
        case .transport(.timeout): return .timeout
        case .noDevice, .deviceNotFound, .deviceUnauthorized, .deviceUnavailable,
             .serverUnavailable, .transport(.serverUnavailable), .transport(.connection),
             .transport(.closed):
            return .disconnected(error.description)
        case .multipleDevices, .localFile, .deviceFailure, .protocolFailure, .transport:
            return .io(error.description)
        }
    }
}

/// `RemoteReader` over one `ADBFileReader` stream, mapping transport errors.
final class ADBRemoteReader: RemoteReader {
    private let reader: ADBFileReader
    private let store: ADBRemoteStore

    fileprivate init(_ reader: ADBFileReader, store: ADBRemoteStore) {
        self.reader = reader
        self.store = store
    }

    func read(at offset: UInt64, length: Int, into sink: (Data) throws -> Void) throws -> Int {
        try store.perform { try reader.read(at: offset, length: length, into: sink) }
    }

    func close() {
        reader.close()
    }
}
