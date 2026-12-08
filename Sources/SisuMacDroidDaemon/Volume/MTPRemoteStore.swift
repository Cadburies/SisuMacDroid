import Foundation

/// `RemoteStore` over one MTP storage. Objects are addressed by handle; the
/// storage root is handle 0. Compound operations (replace, rename-over) run
/// under one lock so no other store call observes their intermediate states.
///
/// MTP cannot overwrite in place, so replacing writes the new content under a
/// hidden temp name, moves the old object aside to a recovery name, renames the
/// new one into place, and only then deletes the old one. Every failed step is
/// rolled back so the old content stays under its name.
public final class MTPRemoteStore: RemoteStore, @unchecked Sendable {
    public let root: RemoteRef
    private let transport: MTPFileTransport
    private let storage: MTPStorage
    private let isCaseInsensitive: Bool
    private let lock = NSLock()

    public init(transport: MTPFileTransport, storage: MTPStorage, isCaseInsensitive: Bool = true) {
        self.transport = transport
        self.storage = storage
        self.isCaseInsensitive = isCaseInsensitive
        root = .object(storage: storage.id, handle: 0)
    }

    public func capabilities() throws -> RemoteStoreCapabilities {
        let current = try perform {
            try transport.refreshStorages().first { $0.id == storage.id }
        }
        guard let current else {
            throw RemoteStoreError.disconnected("storage \(storage.description) is no longer exposed")
        }
        return RemoteStoreCapabilities(
            isWritable: current.isWritable,
            isCaseInsensitive: isCaseInsensitive,
            totalBytes: current.totalBytes,
            freeBytes: current.freeBytes
        )
    }

    /// Children with names that can be path components; duplicates are kept
    /// (the volume layer disambiguates them).
    public func list(_ directory: RemoteRef) throws -> [RemoteItem] {
        let parent = try objectHandle(directory)
        return try perform {
            try children(of: parent).filter(\.isValidName).map(item)
        }
    }

    public func openReader(_ file: RemoteRef) throws -> any RemoteReader {
        let handle = try objectHandle(file)
        let entry = try perform { try transport.stat(storage: storage.id, handle: handle) }
        if handle == 0 || entry.isDirectory {
            throw RemoteStoreError.isDirectory(file.description)
        }
        return MTPRemoteReader(store: self, handle: handle)
    }

    // Android MTP cannot set an object's date, so `modified` is ignored.
    public func upload(
        from local: URL,
        size: UInt64,
        modified: Date?,
        named name: String,
        in directory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteItem {
        try requireWritable()
        try Self.validate(name)
        let parent = try objectHandle(directory)
        let existingHandle = try existing.map(objectHandle)
        return try perform {
            let siblings = try children(of: parent)
            var old: MTPEntry?
            if let existingHandle {
                guard let target = siblings.first(where: { $0.handle == existingHandle }) else {
                    throw RemoteStoreError.notFound(existing?.description ?? name)
                }
                if target.isDirectory {
                    throw RemoteStoreError.isDirectory(target.name)
                }
                old = target
            }
            if siblings.contains(where: { $0.handle != existingHandle && sameName($0.name, name) }) {
                throw RemoteStoreError.exists(name)
            }

            let temp = try transport.upload(
                storage: storage.id,
                parent: parent,
                name: ".sisumacdroid-\(UUID().uuidString).part",
                localFile: local,
                size: size
            )
            let discardTemp = { try? self.transport.delete(storage: self.storage.id, handle: temp.handle) }

            guard let old else {
                do {
                    return item(try transport.rename(storage: storage.id, handle: temp.handle, name: name))
                } catch {
                    discardTemp()
                    throw error
                }
            }

            do {
                _ = try transport.rename(storage: storage.id, handle: old.handle, name: Self.recoveryName())
            } catch {
                discardTemp()
                throw error
            }
            let replaced: MTPEntry
            do {
                replaced = try transport.rename(storage: storage.id, handle: temp.handle, name: name)
            } catch {
                _ = try? transport.rename(storage: storage.id, handle: old.handle, name: old.name)
                discardTemp()
                throw error
            }
            try deleteReplaced(old.handle, replacedName: name)
            return item(replaced)
        }
    }

    public func makeDirectory(named name: String, in directory: RemoteRef) throws -> RemoteItem {
        try requireWritable()
        try Self.validate(name)
        let parent = try objectHandle(directory)
        return try perform {
            if try children(of: parent).contains(where: { sameName($0.name, name) }) {
                throw RemoteStoreError.exists(name)
            }
            return item(try transport.createFolder(storage: storage.id, parent: parent, name: name))
        }
    }

    /// Android's MTP responder does not let a host set dates.
    public func setModified(_ ref: RemoteRef, to date: Date) throws {
        throw RemoteStoreError.unsupported("setting modification dates over MTP")
    }

    /// Never recursive: MTP deletes a folder with its contents on Android, so
    /// a folder is listed first and refused unless empty.
    public func remove(_ ref: RemoteRef, isDirectory: Bool) throws {
        try requireWritable()
        let handle = try objectHandle(ref)
        guard handle != 0 else { throw RemoteStoreError.accessDenied("the storage root cannot be removed") }
        try perform {
            let entry = try transport.stat(storage: storage.id, handle: handle)
            try Self.requireKind(entry, isDirectory: isDirectory)
            if entry.isDirectory, try !children(of: handle).isEmpty {
                throw RemoteStoreError.notEmpty(entry.name)
            }
            try transport.delete(storage: storage.id, handle: handle)
        }
    }

    /// Server-side rename and/or move; the handle survives, so the returned
    /// ref equals `ref`.
    public func rename(
        _ ref: RemoteRef,
        isDirectory: Bool,
        to name: String,
        in destinationDirectory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteRef {
        try requireWritable()
        try Self.validate(name)
        let handle = try objectHandle(ref)
        guard handle != 0 else { throw RemoteStoreError.accessDenied("the storage root cannot be renamed") }
        let destination = try objectHandle(destinationDirectory)
        let existingHandle = try existing.map(objectHandle).flatMap { $0 == handle ? nil : $0 }
        return try perform {
            let current = try transport.stat(storage: storage.id, handle: handle)
            try Self.requireKind(current, isDirectory: isDirectory)
            let moving = current.parent != destination
            if !moving, current.nameBytes == Data(name.utf8), existingHandle == nil {
                return ref
            }
            if moving, current.isDirectory, try isSelfOrDescendant(destination, of: handle) {
                throw RemoteStoreError.invalidName("cannot move \(current.name) into itself")
            }

            let siblings = try children(of: destination)
            let others = siblings.filter { $0.handle != handle && $0.handle != existingHandle }
            if others.contains(where: { sameName($0.name, name) }) {
                throw RemoteStoreError.exists(name)
            }
            var old: MTPEntry?
            if let existingHandle {
                guard let target = siblings.first(where: { $0.handle == existingHandle }) else {
                    throw RemoteStoreError.notFound(existing?.description ?? name)
                }
                if target.isDirectory, !current.isDirectory { throw RemoteStoreError.isDirectory(target.name) }
                if !target.isDirectory, current.isDirectory { throw RemoteStoreError.notDirectory(target.name) }
                if target.isDirectory, try !children(of: existingHandle).isEmpty {
                    throw RemoteStoreError.notEmpty(target.name)
                }
                _ = try transport.rename(storage: storage.id, handle: existingHandle, name: Self.recoveryName())
                old = target
            }

            var renamedTo: String?
            var moved = false
            do {
                if moving {
                    // The object keeps its name while it moves; park it under a
                    // unique name first if that name is taken in the destination.
                    if others.contains(where: { sameName($0.name, current.name) }) {
                        let parked = Self.recoveryName()
                        _ = try transport.rename(storage: storage.id, handle: handle, name: parked)
                        renamedTo = parked
                    }
                    _ = try transport.move(storage: storage.id, handle: handle, parent: destination)
                    moved = true
                }
                let currentName = renamedTo ?? current.name
                if !currentName.utf8.elementsEqual(name.utf8) {
                    if sameName(currentName, name) {
                        // Android ignores a rename between two spellings of
                        // one name; go through a private name instead.
                        let parked = ".sisumacdroid-\(UUID().uuidString).part"
                        _ = try transport.rename(storage: storage.id, handle: handle, name: parked)
                        renamedTo = parked
                    }
                    _ = try transport.rename(storage: storage.id, handle: handle, name: name)
                    renamedTo = name
                }
                // A rename the phone acknowledged but did not apply is a failure.
                let after = try transport.stat(storage: storage.id, handle: handle)
                guard after.nameBytes == Data(name.utf8), after.parent == destination else {
                    throw RemoteStoreError.io("the phone kept \(after.name) instead of \(name)")
                }
            } catch {
                if moved {
                    _ = try? transport.move(storage: storage.id, handle: handle, parent: current.parent)
                }
                if renamedTo != nil {
                    _ = try? transport.rename(storage: storage.id, handle: handle, name: current.name)
                }
                if let old {
                    _ = try? transport.rename(storage: storage.id, handle: old.handle, name: old.name)
                }
                throw error
            }
            if let old {
                try deleteReplaced(old.handle, replacedName: name)
            }
            return ref
        }
    }

    // MARK: - Reader support

    /// One bounded page of a file, delivered under the store lock. A failing
    /// sink stops delivery but the sidecar reply is still drained, so the
    /// session stays in step; the sink's error is rethrown afterwards.
    fileprivate func readPage(handle: UInt64, offset: UInt64, length: UInt64, sink: (Data) throws -> Void) throws -> UInt64 {
        try perform {
            var sinkError: Error?
            let delivered = try transport.read(storage: storage.id, handle: handle, offset: offset, length: length) { chunk in
                guard sinkError == nil else { return }
                do { try sink(chunk) } catch { sinkError = error }
            }
            if let sinkError { throw sinkError }
            return delivered
        }
    }

    // MARK: - Helpers

    private func perform<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try body()
        } catch {
            throw map(error)
        }
    }

    private func objectHandle(_ ref: RemoteRef) throws -> UInt64 {
        guard case .object(let storageID, let handle) = ref, storageID == storage.id else {
            throw RemoteStoreError.notFound(ref.description)
        }
        return handle
    }

    private func children(of parent: UInt64) throws -> [MTPEntry] {
        try transport.list(storage: storage.id, parent: parent == 0 ? nil : parent)
    }

    private func item(_ entry: MTPEntry) -> RemoteItem {
        RemoteItem(
            ref: .object(storage: storage.id, handle: entry.handle),
            name: entry.name,
            isDirectory: entry.isDirectory,
            size: entry.size,
            modified: entry.modified
        )
    }

    /// Byte-identical names collide; on a case-insensitive storage so do names
    /// equal after case folding and canonical normalization, as on the phone.
    private func sameName(_ a: String, _ b: String) -> Bool {
        if a.utf8.elementsEqual(b.utf8) { return true }
        return isCaseInsensitive && a.decomposedStringWithCanonicalMapping.lowercased().utf8
            .elementsEqual(b.decomposedStringWithCanonicalMapping.lowercased().utf8)
    }

    private func requireWritable() throws {
        guard storage.isWritable else { throw RemoteStoreError.readOnly }
    }

    /// Walks up from `folder` to the root; true when `ancestor` is on the way.
    private func isSelfOrDescendant(_ folder: UInt64, of ancestor: UInt64) throws -> Bool {
        var current = folder
        while current != 0 {
            if current == ancestor { return true }
            current = try transport.stat(storage: storage.id, handle: current).parent
        }
        return false
    }

    /// The replacement is in place; the old object under its recovery name is
    /// all that is left. Failing to delete it is reported, not hidden.
    private func deleteReplaced(_ handle: UInt64, replacedName: String) throws {
        do {
            try transport.delete(storage: storage.id, handle: handle)
        } catch {
            throw RemoteStoreError.io(
                "replaced \(replacedName) but could not delete the previous version (\(map(error)))"
            )
        }
    }

    private static func recoveryName() -> String {
        ".sisumacdroid-old-\(UUID().uuidString)"
    }

    private static func validate(_ name: String) throws {
        let bytes = Array(name.utf8)
        if bytes.isEmpty || bytes == [0x2E] || bytes == [0x2E, 0x2E] || bytes.contains(0x2F) || bytes.contains(0) {
            throw RemoteStoreError.invalidName(name)
        }
    }

    private static func requireKind(_ entry: MTPEntry, isDirectory: Bool) throws {
        if isDirectory, !entry.isDirectory { throw RemoteStoreError.notDirectory(entry.name) }
        if !isDirectory, entry.isDirectory { throw RemoteStoreError.isDirectory(entry.name) }
    }

    private func map(_ error: Error) -> Error {
        guard let error = error as? MTPTransportError else { return error }
        switch error {
        case .notFound(let what), .staleHandle(let what): return RemoteStoreError.notFound(what)
        case .exists(let what): return RemoteStoreError.exists(what)
        case .notDirectory(let what): return RemoteStoreError.notDirectory(what)
        case .isDirectory(let what): return RemoteStoreError.isDirectory(what)
        case .storageFull: return RemoteStoreError.noSpace
        case .invalidName(let what): return RemoteStoreError.invalidName(what)
        case .accessDenied(let what), .permissionDenied(let what):
            return storage.isWritable ? RemoteStoreError.accessDenied(what) : RemoteStoreError.readOnly
        case .disconnected, .deviceReset, .sidecarExited, .notOpen, .storageUnavailable:
            return RemoteStoreError.disconnected(error.description)
        case .timeout: return RemoteStoreError.timeout
        case .device(let code, _, _) where code == "unsupported":
            return RemoteStoreError.unsupported(error.description)
        default: return RemoteStoreError.io(error.description)
        }
    }
}

/// Pages `MTPFileTransport.read` so one call can serve any length while each
/// sidecar request stays bounded.
final class MTPRemoteReader: RemoteReader {
    private let store: MTPRemoteStore
    private let handle: UInt64

    fileprivate init(store: MTPRemoteStore, handle: UInt64) {
        self.store = store
        self.handle = handle
    }

    func read(at offset: UInt64, length: Int, into sink: (Data) throws -> Void) throws -> Int {
        var delivered: UInt64 = 0
        let wanted = UInt64(max(length, 0))
        while delivered < wanted {
            let page = min(wanted - delivered, MTPFileTransport.maxReadLength)
            let got = try store.readPage(handle: handle, offset: offset + delivered, length: page, sink: sink)
            delivered += got
            if got < page { break }
        }
        return Int(delivered)
    }

    func close() {}
}
