import Foundation
import os
import SisuMacDroidCore

/// The daemon side of one mounted volume. Maps FSKit item ids to phone
/// objects, gives every listed object a unique display name, stages writes in
/// an on-disk spool, and commits them with temp-and-replace uploads.
///
/// Locks, always taken in this order: `mutation` (structural changes and
/// uploads, one at a time), a node's `io` (its spool and reader), `table`
/// (the id/ref maps and node metadata). No transport call runs under `table`.
public final class VolumeService: @unchecked Sendable {
    /// Our own in-flight objects; never shown in Finder.
    static let internalNamePrefix = ".sisumacdroid-"

    public let volumeName: String
    private let store: any RemoteStore
    private let spoolDirectory: URL
    private let listingTTL: TimeInterval
    private let capabilities: RemoteStoreCapabilities
    private let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "Volume")

    private let mutation = NSLock()
    private let table = NSLock()
    private var nodes: [UInt64: Node] = [:]
    private var idsByRef: [RemoteRef: UInt64] = [:]
    private var nextID: UInt64 = 16

    public init(
        store: any RemoteStore,
        volumeName: String,
        spoolDirectory: URL,
        listingTTL: TimeInterval = 2
    ) throws {
        self.store = store
        self.volumeName = volumeName
        self.spoolDirectory = spoolDirectory
        self.listingTTL = listingTTL
        capabilities = try store.capabilities()
        try FileManager.default.createDirectory(at: spoolDirectory, withIntermediateDirectories: true)

        let root = Node(id: VolumeWire.rootID, parentID: VolumeWire.parentOfRootID, name: "", isDirectory: true)
        root.ref = store.root
        nodes[root.id] = root
        idsByRef[store.root] = root.id
    }

    public func volumeInfo() -> WireVolumeInfo {
        WireVolumeInfo(
            name: volumeName,
            isWritable: capabilities.isWritable,
            isCaseInsensitive: capabilities.isCaseInsensitive
        )
    }

    public func handle(_ request: VolumeRequest, payload: Data) -> (VolumeResponse, Data) {
        let response = dispatch(request, payload: payload)
        if case .failure(let code, _) = response.0 {
            logger.debug("volume: \(Self.trace(request), privacy: .public) -> errno \(code)")
        } else {
            logger.debug("volume: \(Self.trace(request), privacy: .public)")
        }
        return response
    }

    /// Requests with names spelled out; logged at debug level only.
    private static func trace(_ request: VolumeRequest) -> String {
        func text(_ bytes: Data) -> String { String(reflecting: String(decoding: bytes, as: UTF8.self)) }
        switch request {
        case .lookup(let directory, let name): return "lookup \(directory)/\(text(name))"
        case .create(let directory, let name, let isDirectory): return "create \(directory)/\(text(name)) dir=\(isDirectory)"
        case .remove(let id, let directory, let name): return "remove \(id) from \(directory)/\(text(name))"
        case .rename(let id, _, let sourceName, let destination, let destinationName, let overID):
            return "rename \(id) \(text(sourceName)) -> \(destination)/\(text(destinationName)) over=\(String(describing: overID))"
        default: return String(describing: request)
        }
    }

    private func dispatch(_ request: VolumeRequest, payload: Data) -> (VolumeResponse, Data) {
        do {
            switch request {
            case .hello:
                return (.hello(volumeInfo()), Data())
            case .statistics:
                let current = try store.capabilities()
                return (.statistics(WireVolumeStats(totalBytes: current.totalBytes, freeBytes: current.freeBytes)), Data())
            case .attributes(let id):
                return (.item(try wireItem(node(id))), Data())
            case .lookup(let directory, let name):
                return (.item(try lookup(name, in: directory)), Data())
            case .enumerate(let directory):
                return (.items(try enumerate(directory)), Data())
            case .read(let id, let offset, let length):
                let data = try read(id, offset: offset, length: Int(length))
                return (.read(count: UInt32(data.count)), data)
            case .write(let id, let offset):
                try write(payload, to: id, at: offset)
                return (.written(count: UInt32(payload.count)), Data())
            case .create(let directory, let name, let isDirectory):
                return (.item(try create(name, in: directory, isDirectory: isDirectory)), Data())
            case .remove(let id, let directory, _):
                try remove(id, from: directory)
                return (.ok, Data())
            case .rename(let id, _, _, let destinationDirectory, let destinationName, let overID):
                return (.item(try rename(id, to: destinationName, in: destinationDirectory, over: overID)), Data())
            case .setAttributes(let id, let size, let seconds, let nanoseconds):
                let modified = seconds.map { Date(timeIntervalSince1970: TimeInterval($0) + TimeInterval(nanoseconds ?? 0) / 1e9) }
                return (.item(try setAttributes(id, size: size, modified: modified)), Data())
            case .open(let id, let forWriting):
                if forWriting {
                    try requireWritable()
                }
                _ = try node(id)
                return (.ok, Data())
            case .close(let id, let keepsWriting, let keepsAny):
                try close(id, keepsWriting: keepsWriting, keepsAny: keepsAny)
                return (.ok, Data())
            case .synchronize:
                try synchronize()
                return (.ok, Data())
            case .reclaim(let id):
                reclaim(id)
                return (.ok, Data())
            }
        } catch let error as RemoteStoreError {
            return (.failure(errno: error.errno, message: error.description), Data())
        } catch {
            logger.error("volume: \(String(describing: request), privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return (.failure(errno: EIO, message: String(describing: error)), Data())
        }
    }

    // MARK: - Namespace

    private func lookup(_ nameBytes: Data, in directoryID: UInt64) throws -> WireItem {
        let directory = try node(directoryID)
        guard directory.isDirectory else { throw RemoteStoreError.notDirectory(directory.name) }
        try refreshIfStale(directory)
        guard let found = child(named: nameBytes, in: directory) else {
            throw RemoteStoreError.notFound(String(decoding: nameBytes, as: UTF8.self))
        }
        return try wireItem(found)
    }

    private func enumerate(_ directoryID: UInt64) throws -> [WireItem] {
        let directory = try node(directoryID)
        guard directory.isDirectory else { throw RemoteStoreError.notDirectory(directory.name) }
        try refresh(directory)
        table.lock()
        defer { table.unlock() }
        // Mac-local sidecars answer lookups only; listings show the phone.
        return (directory.children ?? []).compactMap { nodes[$0] }.filter { !$0.isMacLocal }.map(wireItemLocked)
    }

    private func create(_ nameBytes: Data, in directoryID: UInt64, isDirectory: Bool) throws -> WireItem {
        try requireWritable()
        let name = try validName(nameBytes, allowingSidecar: !isDirectory)
        let directory = try node(directoryID)
        guard directory.isDirectory else { throw RemoteStoreError.notDirectory(directory.name) }
        try refreshIfStale(directory)
        if child(named: nameBytes, in: directory) != nil {
            throw RemoteStoreError.exists(name)
        }

        if isDirectory {
            mutation.lock()
            defer { mutation.unlock() }
            let item = try store.makeDirectory(named: name, in: try ref(of: directory))
            table.lock()
            defer { table.unlock() }
            let created = registerLocked(item, displayName: Data(name.utf8), parent: directory)
            directory.children = (directory.children ?? []) + [created.id]
            return wireItemLocked(created)
        }

        // A new file exists only in the spool until its first commit, so a
        // cancelled copy never leaves a partial object on the phone. Mac
        // sidecars stay there for the whole mount.
        let spool = try WriteSpool(directory: spoolDirectory)
        table.lock()
        defer { table.unlock() }
        let created = Node(id: allocateIDLocked(), parentID: directory.id, name: name, isDirectory: false)
        created.isMacLocal = Self.isMacSidecarName(name)
        created.displayName = Data(name.utf8)
        created.modified = Date()
        created.spool = spool
        created.dirty = !created.isMacLocal
        nodes[created.id] = created
        directory.children = (directory.children ?? []) + [created.id]
        return wireItemLocked(created)
    }

    private func remove(_ id: UInt64, from directoryID: UInt64) throws {
        try requireWritable()
        let target = try node(id)
        guard target.id != VolumeWire.rootID else { throw RemoteStoreError.accessDenied("volume root") }

        mutation.lock()
        defer { mutation.unlock() }
        if target.isDirectory {
            table.lock()
            let holdsUncommitted = (target.children ?? []).contains {
                nodes[$0].map { $0.ref == nil && !$0.isGone && !$0.isMacLocal } ?? false
            }
            table.unlock()
            if holdsUncommitted {
                throw RemoteStoreError.notEmpty(target.name)
            }
        }
        if let ref = target.ref {
            try store.remove(ref, isDirectory: target.isDirectory)
        }
        target.io.lock()
        target.spool = nil
        target.dirty = false
        target.reader?.close()
        target.reader = nil
        target.io.unlock()

        table.lock()
        defer { table.unlock() }
        detachLocked(target)
        if let parent = nodes[directoryID] {
            parent.children?.removeAll { $0 == target.id }
        }
    }

    private func rename(_ id: UInt64, to nameBytes: Data, in destinationID: UInt64, over overID: UInt64?) throws -> WireItem {
        try requireWritable()
        let moving = try node(id)
        let name = try validName(nameBytes, allowingSidecar: moving.isMacLocal)
        guard moving.isMacLocal == Self.isMacSidecarName(name) else {
            throw RemoteStoreError.unsupported("macOS metadata stays on the Mac: \(name)")
        }
        let destination = try node(destinationID)
        guard destination.isDirectory else { throw RemoteStoreError.notDirectory(destination.name) }
        guard moving.id != VolumeWire.rootID else { throw RemoteStoreError.accessDenied("volume root") }
        let over = try overID.map { try node($0) }
        if let over, over.isMacLocal != moving.isMacLocal {
            throw RemoteStoreError.unsupported("macOS metadata stays on the Mac: \(name)")
        }
        if let over {
            if over.isDirectory, !moving.isDirectory { throw RemoteStoreError.isDirectory(over.name) }
            if !over.isDirectory, moving.isDirectory { throw RemoteStoreError.notDirectory(over.name) }
        } else {
            try refreshIfStale(destination)
            if let clash = child(named: nameBytes, in: destination), clash.id != moving.id {
                throw RemoteStoreError.exists(name)
            }
        }

        // Content being written is committed under its current name first, so
        // the server-side rename moves complete data.
        if moving.ref != nil, moving.dirty {
            try flush(moving)
        }

        mutation.lock()
        defer { mutation.unlock() }

        if moving.ref == nil {
            // Never uploaded: renaming is local. Replacing a phone object is
            // deferred to the first commit, which replaces it atomically.
            if let over, over.id != moving.id, over.ref == nil {
                over.io.lock()
                over.spool = nil
                over.dirty = false
                over.io.unlock()
            }
            table.lock()
            defer { table.unlock() }
            if let over, over.id != moving.id {
                if let replaced = over.ref {
                    moving.replaces = replaced
                }
                detachLocked(over)
            }
            relocateLocked(moving, name: name, displayName: nameBytes, to: destination)
            return wireItemLocked(moving)
        }

        let oldRef = try ref(of: moving)
        let newRef = try store.rename(
            oldRef,
            isDirectory: moving.isDirectory,
            to: name,
            in: try ref(of: destination),
            replacing: over?.ref
        )

        table.lock()
        defer { table.unlock() }
        if let over, over.id != moving.id {
            detachLocked(over)
        }
        relocateLocked(moving, name: name, displayName: nameBytes, to: destination)
        rekeyLocked(moving, from: oldRef, to: newRef)
        return wireItemLocked(moving)
    }

    // MARK: - Content

    private func read(_ id: UInt64, offset: UInt64, length: Int) throws -> Data {
        let file = try node(id)
        guard !file.isDirectory else { throw RemoteStoreError.isDirectory(file.name) }
        let length = min(length, VolumeWire.maxPayloadBytes)
        file.io.lock()
        defer { file.io.unlock() }
        if let spool = file.spool {
            return try spool.read(at: offset, length: length)
        }
        let reader = try openReaderLocked(file)
        var data = Data()
        data.reserveCapacity(length)
        _ = try reader.read(at: offset, length: length) { data.append($0) }
        return data
    }

    private func write(_ data: Data, to id: UInt64, at offset: UInt64) throws {
        try requireWritable()
        let file = try node(id)
        guard !file.isDirectory else { throw RemoteStoreError.isDirectory(file.name) }
        file.io.lock()
        defer { file.io.unlock() }
        let spool = try spoolLocked(file, keepingContent: true)
        try spool.write(data, at: offset)
        table.lock()
        file.dirty = !file.isMacLocal
        file.size = max(file.size, offset + UInt64(data.count))
        file.modified = Date()
        table.unlock()
    }

    private func setAttributes(_ id: UInt64, size: UInt64?, modified: Date?) throws -> WireItem {
        let target = try node(id)
        if let size {
            try requireWritable()
            guard !target.isDirectory else { throw RemoteStoreError.isDirectory(target.name) }
            target.io.lock()
            defer { target.io.unlock() }
            if size != target.size || target.spool != nil {
                let spool = try spoolLocked(target, keepingContent: size > 0)
                try spool.truncate(to: size)
                table.lock()
                target.size = size
                target.dirty = !target.isMacLocal
                target.modified = Date()
                table.unlock()
            }
        }
        if let modified {
            try setModified(target, to: modified)
        }
        return try wireItem(target)
    }

    /// Staged content takes the date at its commit; committed items get it
    /// on the phone now. Where the transport cannot set dates (MTP) the date
    /// is shown for this mount only, as with an upload's date there.
    private func setModified(_ target: Node, to modified: Date) throws {
        mutation.lock()
        defer { mutation.unlock() }
        target.io.lock()
        defer { target.io.unlock() }
        table.lock()
        let committedRef = target.dirty || target.isMacLocal ? nil : target.ref
        table.unlock()
        if let committedRef {
            try requireWritable()
            do {
                try store.setModified(committedRef, to: modified)
            } catch RemoteStoreError.unsupported {
                logger.debug("volume: transport keeps its own dates")
            }
        }
        table.lock()
        target.requestedModified = committedRef == nil ? modified : nil
        target.modified = modified
        table.unlock()
    }

    private func close(_ id: UInt64, keepsWriting: Bool, keepsAny: Bool) throws {
        let file = try node(id)
        guard !file.isDirectory else { return }
        if !keepsWriting, file.dirty {
            do {
                try flush(file)
            } catch {
                // Write access ended and the error reaches the writer now, so
                // the volume goes back to showing what the phone holds.
                discardStaged(file)
                throw error
            }
        }
        if !keepsAny {
            file.io.lock()
            file.reader?.close()
            file.reader = nil
            if !file.dirty, !file.isMacLocal {
                file.spool = nil
            }
            file.io.unlock()
        }
    }

    /// Drops staged content after a failed final commit: a never-uploaded
    /// file disappears, an existing one shows the phone's copy again.
    private func discardStaged(_ file: Node) {
        file.io.lock()
        file.spool = nil
        file.reader?.close()
        file.reader = nil
        file.io.unlock()
        table.lock()
        defer { table.unlock() }
        file.dirty = false
        file.replaces = nil
        file.requestedModified = nil
        if let committed = file.committed {
            file.size = committed.size
            file.modified = committed.modified
        }
        file.committed = nil
        if file.ref == nil {
            detachLocked(file)
        }
        nodes[file.parentID]?.listedAt = nil
    }

    private func synchronize() throws {
        table.lock()
        let dirty = nodes.values.filter { $0.dirty && !$0.isGone }
        table.unlock()
        var firstError: Error?
        for file in dirty {
            do {
                try flush(file)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    private func reclaim(_ id: UInt64) {
        guard let file = try? node(id), !file.isDirectory, !file.isMacLocal else { return }
        if file.dirty {
            do {
                try flush(file)
            } catch {
                // FSKit cannot receive this error; close/fsync callers did.
                logger.error("volume: reclaim commit failed: \(String(describing: error), privacy: .public)")
                discardStaged(file)
                return
            }
        }
        file.io.lock()
        file.reader?.close()
        file.reader = nil
        file.spool = nil
        file.io.unlock()
    }

    /// Uploads a dirty file with temp-and-replace. On failure the phone's
    /// previous content is kept, and so is the spool until write access ends.
    private func flush(_ file: Node) throws {
        mutation.lock()
        defer { mutation.unlock() }
        file.io.lock()
        defer { file.io.unlock() }
        guard file.dirty, !file.isGone, let spool = file.spool else { return }

        table.lock()
        let parent = nodes[file.parentID]
        let name = file.name
        let existing = file.ref ?? file.replaces
        let modified = file.requestedModified
        table.unlock()
        guard let parent, let parentRef = parent.ref else {
            throw RemoteStoreError.notFound("parent of \(name)")
        }

        file.reader?.close()
        file.reader = nil
        let item = try store.upload(
            from: spool.url,
            size: spool.size,
            modified: modified,
            named: name,
            in: parentRef,
            replacing: existing
        )

        table.lock()
        if let old = file.ref {
            idsByRef[old] = nil
        }
        if let replaced = file.replaces {
            idsByRef[replaced] = nil
        }
        file.ref = item.ref
        file.replaces = nil
        idsByRef[item.ref] = file.id
        file.size = item.size
        file.modified = modified ?? item.modified ?? file.modified
        file.dirty = false
        file.committed = nil
        table.unlock()
    }

    // MARK: - Listing

    private func refreshIfStale(_ directory: Node) throws {
        table.lock()
        let fresh = directory.listedAt.map { Date().timeIntervalSince($0) < listingTTL } ?? false
        table.unlock()
        if !fresh {
            try refresh(directory)
        }
    }

    private func refresh(_ directory: Node) throws {
        let items = try store.list(try ref(of: directory))
            .filter { Self.isValidComponent($0.name) && !$0.name.hasPrefix(Self.internalNamePrefix) }
        let displayNames = Self.displayNames(for: items, caseInsensitive: capabilities.isCaseInsensitive)

        table.lock()
        defer { table.unlock() }
        var children: [UInt64] = []
        children.reserveCapacity(items.count)
        var seen = Set<UInt64>()
        for (item, display) in zip(items, displayNames) {
            let child: Node
            if let id = idsByRef[item.ref], let existing = nodes[id] {
                child = existing
                child.parentID = directory.id
                child.name = item.name
                child.displayName = display
                child.isGone = false
                if !child.dirty {
                    child.size = item.size
                    child.modified = item.modified
                }
            } else {
                child = registerLocked(item, displayName: display, parent: directory)
            }
            children.append(child.id)
            seen.insert(child.id)
        }
        // Files that exist only in the spool belong to this folder too.
        for id in directory.children ?? [] where !seen.contains(id) {
            guard let child = nodes[id] else { continue }
            if child.ref == nil, !child.isGone {
                children.append(id)
            } else if let ref = child.ref, child.parentID == directory.id {
                // Gone from the phone.
                idsByRef[ref] = nil
                child.isGone = true
            }
        }
        directory.children = children
        directory.listedAt = Date()
    }

    /// Display names are the device names, except that byte-identical
    /// duplicates (MTP allows them) after the first get ` (n)` before the
    /// extension, choosing n so no shown name collides.
    static func displayNames(for items: [RemoteItem], caseInsensitive: Bool) -> [Data] {
        func key(_ bytes: Data) -> Data {
            caseInsensitive ? foldedKey(bytes) : bytes
        }
        var taken = Set<Data>()
        var counts: [Data: Int] = [:]
        for item in items {
            let bytes = Data(item.name.utf8)
            taken.insert(key(bytes))
            counts[bytes, default: 0] += 1
        }

        let order = items.indices.sorted { orderKey(items[$0].ref) < orderKey(items[$1].ref) }
        var result = [Data](repeating: Data(), count: items.count)
        var claimed = Set<Data>()
        for index in order {
            let name = items[index].name
            let bytes = Data(name.utf8)
            if counts[bytes] == 1 || !claimed.contains(bytes) {
                claimed.insert(bytes)
                result[index] = bytes
                continue
            }
            let (stem, ext) = splitExtension(name)
            var n = 2
            var candidate = Data("\(stem) (\(n))\(ext)".utf8)
            while taken.contains(key(candidate)) {
                n += 1
                candidate = Data("\(stem) (\(n))\(ext)".utf8)
            }
            taken.insert(key(candidate))
            result[index] = candidate
        }
        return result
    }

    private static func orderKey(_ ref: RemoteRef) -> (UInt64, UInt64, String) {
        switch ref {
        case .object(let storage, let handle): return (storage, handle, "")
        case .path(let path): return (0, 0, path.string)
        }
    }

    private static func splitExtension(_ name: String) -> (String, String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }

    static func isValidComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    // MARK: - Table helpers

    private func child(named nameBytes: Data, in directory: Node) -> Node? {
        table.lock()
        defer { table.unlock() }
        let candidates = (directory.children ?? []).compactMap { nodes[$0] }.filter { !$0.isGone }
        if let exact = candidates.first(where: { $0.displayName == nameBytes }) {
            return exact
        }
        guard capabilities.isCaseInsensitive else { return nil }
        let folded = Self.foldedKey(nameBytes)
        let matches = candidates.filter { Self.foldedKey($0.displayName) == folded }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Android's casefolding storage treats names equal after case folding
    /// and canonical normalization as the same file. Used only to answer
    /// lookups the way the phone would; identity stays the exact bytes.
    static func foldedKey(_ bytes: Data) -> Data {
        Data(String(decoding: bytes, as: UTF8.self).decomposedStringWithCanonicalMapping.lowercased().utf8)
    }

    private func node(_ id: UInt64) throws -> Node {
        table.lock()
        defer { table.unlock() }
        guard let found = nodes[id], !found.isGone else {
            throw RemoteStoreError.notFound("item \(id)")
        }
        return found
    }

    private func ref(of node: Node) throws -> RemoteRef {
        table.lock()
        defer { table.unlock() }
        guard let ref = node.ref else { throw RemoteStoreError.notFound(node.name) }
        return ref
    }

    private func registerLocked(_ item: RemoteItem, displayName: Data, parent: Node) -> Node {
        let created = Node(id: allocateIDLocked(), parentID: parent.id, name: item.name, isDirectory: item.isDirectory)
        created.ref = item.ref
        created.displayName = displayName
        created.size = item.size
        created.modified = item.modified
        nodes[created.id] = created
        idsByRef[item.ref] = created.id
        return created
    }

    private func allocateIDLocked() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    private func detachLocked(_ target: Node) {
        target.isGone = true
        if let ref = target.ref, idsByRef[ref] == target.id {
            idsByRef[ref] = nil
        }
        nodes[target.parentID]?.children?.removeAll { $0 == target.id }
    }

    private func relocateLocked(_ moving: Node, name: String, displayName: Data, to destination: Node) {
        nodes[moving.parentID]?.children?.removeAll { $0 == moving.id }
        moving.parentID = destination.id
        moving.name = name
        moving.displayName = displayName
        if !(destination.children ?? []).contains(moving.id) {
            destination.children = (destination.children ?? []) + [moving.id]
        }
    }

    /// Path-addressed folders carry their descendants' identities: rewrite
    /// every ref under the old path.
    private func rekeyLocked(_ moved: Node, from oldRef: RemoteRef, to newRef: RemoteRef) {
        idsByRef[oldRef] = nil
        moved.ref = newRef
        idsByRef[newRef] = moved.id
        guard moved.isDirectory,
              case .path(let oldPath) = oldRef,
              case .path(let newPath) = newRef else { return }
        let prefix = oldPath.components
        for other in nodes.values where other.id != moved.id {
            guard case .path(let path)? = other.ref,
                  path.components.count > prefix.count,
                  Array(path.components.prefix(prefix.count)) == prefix,
                  let rebased = try? DevicePath(root: newPath.string, components: Array(path.components.dropFirst(prefix.count)))
            else { continue }
            if idsByRef[.path(path)] == other.id {
                idsByRef[.path(path)] = nil
            }
            other.ref = .path(rebased)
            idsByRef[.path(rebased)] = other.id
        }
    }

    private func spoolLocked(_ file: Node, keepingContent: Bool) throws -> WriteSpool {
        if let spool = file.spool { return spool }
        let spool = try WriteSpool(directory: spoolDirectory)
        if keepingContent, file.ref != nil, file.size > 0 {
            // Partial overwrite of an existing file: stage its current bytes.
            let reader = try openReaderLocked(file)
            let chunk = 1 << 20
            var offset: UInt64 = 0
            while true {
                var got = 0
                _ = try reader.read(at: offset, length: chunk) { data in
                    try spool.write(data, at: offset + UInt64(got))
                    got += data.count
                }
                offset += UInt64(got)
                if got < chunk { break }
            }
        }
        file.reader?.close()
        file.reader = nil
        table.lock()
        file.committed = file.committed ?? (file.size, file.modified)
        table.unlock()
        file.spool = spool
        return spool
    }

    private func openReaderLocked(_ file: Node) throws -> any RemoteReader {
        if let reader = file.reader { return reader }
        let reader = try store.openReader(try ref(of: file))
        file.reader = reader
        return reader
    }

    private func wireItem(_ node: Node) throws -> WireItem {
        table.lock()
        defer { table.unlock() }
        return wireItemLocked(node)
    }

    private func wireItemLocked(_ node: Node) -> WireItem {
        let time = node.modified?.timeIntervalSince1970 ?? 0
        let seconds = time.rounded(.down)
        return WireItem(
            id: node.id,
            parentID: node.parentID,
            name: node.displayName,
            isDirectory: node.isDirectory,
            size: node.isDirectory ? 0 : node.size,
            modifiedSeconds: Int64(seconds),
            modifiedNanoseconds: Int32(((time - seconds) * 1e9).rounded(.down))
        )
    }

    private func requireWritable() throws {
        guard capabilities.isWritable else { throw RemoteStoreError.readOnly }
    }

    private func validName(_ bytes: Data, allowingSidecar: Bool = false) throws -> String {
        guard let name = String(data: bytes, encoding: .utf8),
              Data(name.utf8) == bytes,
              Self.isValidComponent(name) else {
            throw RemoteStoreError.invalidName(String(decoding: bytes, as: UTF8.self))
        }
        guard !name.hasPrefix(Self.internalNamePrefix), Self.isStorableOnAndroid(name) else {
            throw RemoteStoreError.invalidName(name)
        }
        let sidecar = Self.isMacSidecarName(name)
        guard !(sidecar && !allowingSidecar), !Self.isMacVolumeMetadataName(name) else {
            throw RemoteStoreError.unsupported("macOS metadata is not written to the phone: \(name)")
        }
        return name
    }

    /// Per-file Mac metadata: AppleDouble xattr files (`._name`, written by
    /// the kernel because the phone has no xattrs) and Finder's `.DS_Store`.
    /// They live Mac-side for the mount, so copies of files with xattrs work
    /// and the phone never sees them.
    static func isMacSidecarName(_ name: String) -> Bool {
        name.hasPrefix("._") || name.utf8.elementsEqual(".DS_Store".utf8)
    }

    /// Volume-level folders and files macOS creates on every writable volume.
    /// Refused with ENOTSUP; without `.Trashes`, Finder deletes immediately
    /// after a warning.
    static func isMacVolumeMetadataName(_ name: String) -> Bool {
        [
            ".Trashes", ".fseventsd", ".Spotlight-V100", ".TemporaryItems",
            ".VolumeIcon.icns", ".DocumentRevisions-V100", ".apdisk",
        ].contains { $0.utf8.elementsEqual(name.utf8) }
    }

    /// Android shared storage (MediaProvider) refuses FAT-reserved characters,
    /// control characters, and names over 255 bytes. Checking first gives
    /// Finder EINVAL instead of a failed upload.
    static func isStorableOnAndroid(_ name: String) -> Bool {
        name.utf8.count <= 255 && !name.unicodeScalars.contains {
            $0.value < 0x20 || $0.value == 0x7F || "\"*:<>?\\|".unicodeScalars.contains($0)
        }
    }
}

/// One item the volume has seen. Metadata is guarded by the service's
/// `table` lock; `spool`, `reader`, and content changes by `io`.
private final class Node {
    let id: UInt64
    var parentID: UInt64
    var ref: RemoteRef?
    var name: String
    var displayName = Data()
    let isDirectory: Bool
    var size: UInt64 = 0
    var modified: Date?
    var isGone = false
    /// A Mac sidecar that is never uploaded; see `isMacSidecarName`.
    var isMacLocal = false

    var children: [UInt64]?
    var listedAt: Date?

    let io = NSLock()
    var spool: WriteSpool?
    var dirty = false
    var replaces: RemoteRef?
    var requestedModified: Date?
    /// The phone's size and date while staged content differs from them.
    var committed: (size: UInt64, modified: Date?)?
    var reader: (any RemoteReader)?

    init(id: UInt64, parentID: UInt64, name: String, isDirectory: Bool) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.isDirectory = isDirectory
    }
}
