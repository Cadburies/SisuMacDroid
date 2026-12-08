import SisuMacDroidCore
import Foundation
import FSKit
import os

/// An FSKit item: the daemon's id plus its latest metadata.
final class VolumeItem: FSItem {
    let id: UInt64
    private let lock = NSLock()
    private var current: WireItem

    init(_ item: WireItem) {
        id = item.id
        current = item
    }

    var wire: WireItem {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func update(_ item: WireItem) {
        lock.lock()
        current = item
        lock.unlock()
    }
}

/// Translates FSKit calls into daemon requests. Holds no file content and no
/// device state; the only cache is the FSItem object per id that FSKit needs.
final class SisuMacDroidVolume: FSVolume, @unchecked Sendable {
    private let client: VolumeClient
    private let info: WireVolumeInfo
    private let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "Volume")
    private let queue = DispatchQueue(label: "com.frikolivier.SisuMacDroid.volume-io", attributes: .concurrent)
    private let lock = NSLock()
    private var items: [UInt64: VolumeItem] = [:]
    private var listings: [UInt64: (verifier: UInt64, entries: [WireItem])] = [:]
    private var nextVerifier: UInt64 = 1

    init(configuration: MountConfiguration, info: WireVolumeInfo, client: VolumeClient) {
        self.client = client
        self.info = info
        super.init(
            volumeID: FSVolume.Identifier(uuid: configuration.volumeID),
            volumeName: FSFileName(string: configuration.volumeName)
        )
    }

    // MARK: Daemon calls

    /// Runs a blocking daemon call off the cooperative pool and maps a daemon
    /// failure to its POSIX error unchanged.
    private func call(_ request: VolumeRequest, payload: Data = Data()) async throws -> (VolumeResponse, Data) {
        let client = client
        let result: (VolumeResponse, Data) = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try client.call(request, payload: payload))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if case .failure(let code, let message) = result.0 {
            if code == EIO || code == ENXIO {
                logger.error("volume: daemon failure \(code): \(message, privacy: .public)")
            }
            throw fs_errorForPOSIXError(code)
        }
        return result
    }

    private func callItem(_ request: VolumeRequest) async throws -> VolumeItem {
        do {
            let (response, _) = try await call(request)
            guard case .item(let wire) = response else { throw fs_errorForPOSIXError(EIO) }
            return item(for: wire)
        } catch let error as VolumeClientError {
            throw Self.posix(error)
        }
    }

    private func callOK(_ request: VolumeRequest) async throws {
        do {
            let (response, _) = try await call(request)
            guard case .ok = response else { throw fs_errorForPOSIXError(EIO) }
        } catch let error as VolumeClientError {
            throw Self.posix(error)
        }
    }

    private static func posix(_ error: VolumeClientError) -> Error {
        switch error {
        case .timeout: return fs_errorForPOSIXError(ETIMEDOUT)
        case .rejected: return fs_errorForPOSIXError(EACCES)
        case .connection, .protocolFailure: return fs_errorForPOSIXError(ENOTCONN)
        }
    }

    private func item(for wire: WireItem) -> VolumeItem {
        lock.lock()
        defer { lock.unlock() }
        if let existing = items[wire.id] {
            existing.update(wire)
            return existing
        }
        let created = VolumeItem(wire)
        items[wire.id] = created
        return created
    }

    private func attributes(of wire: WireItem) -> FSItem.Attributes {
        let attributes = FSItem.Attributes()
        attributes.fileID = FSItem.Identifier(rawValue: wire.id) ?? .invalid
        attributes.parentID = FSItem.Identifier(rawValue: wire.parentID) ?? .invalid
        attributes.type = wire.isDirectory ? .directory : .file
        let permissions: UInt32 = wire.isDirectory
            ? (info.isWritable ? 0o755 : 0o555)
            : (info.isWritable ? 0o644 : 0o444)
        attributes.mode = UInt32(wire.isDirectory ? S_IFDIR : S_IFREG) | permissions
        attributes.uid = getuid()
        attributes.gid = getgid()
        attributes.linkCount = wire.isDirectory ? 2 : 1
        attributes.flags = 0
        attributes.size = wire.size
        attributes.allocSize = wire.size
        let time = timespec(tv_sec: Int(wire.modifiedSeconds), tv_nsec: Int(wire.modifiedNanoseconds))
        attributes.modifyTime = time
        attributes.changeTime = time
        attributes.accessTime = time
        attributes.birthTime = time
        attributes.addedTime = time
        return attributes
    }

    private func wire(_ item: FSItem) throws -> VolumeItem {
        guard let item = item as? VolumeItem else { throw fs_errorForPOSIXError(EINVAL) }
        return item
    }

    /// Current attributes of an item, from the daemon's table (no phone trip).
    /// Handler results must carry attributes that are current after the
    /// operation: FSKit caches them instead of asking again.
    private func freshAttributes(_ id: UInt64) async throws -> FSItem.Attributes {
        attributes(of: try await callItem(.attributes(id: id)).wire)
    }

    /// The last known attributes of an item that has just left the namespace.
    private func removedAttributes(_ item: VolumeItem) -> FSItem.Attributes {
        let attributes = attributes(of: item.wire)
        attributes.linkCount = 0
        return attributes
    }

    /// Result initializers return nil when FSKit rejects their contents.
    private func result<T>(_ value: T?) throws -> T {
        guard let value else { throw fs_errorForPOSIXError(EIO) }
        return value
    }
}

extension SisuMacDroidVolume: FSVolume.PathConfOperations {
    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
    var maximumXattrSize: Int { 0 }
    var maximumFileSize: UInt64 { UInt64(Int64.max) }
}

extension SisuMacDroidVolume: FSVolume.Handler {
    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let capabilities = FSVolume.SupportedCapabilities()
        // Item ids last for one mount only, and FSKit cannot resolve an id
        // back to an item, so `/.file/id=` references must not be offered.
        capabilities.supportsPersistentObjectIDs = false
        capabilities.supportsHardLinks = false
        capabilities.supportsSymbolicLinks = false
        capabilities.supports64BitObjectIDs = true
        capabilities.caseFormat = info.isCaseInsensitive ? .insensitiveCasePreserving : .sensitive
        return capabilities
    }

    var volumeStatistics: FSStatFSResult {
        let result = FSStatFSResult(fileSystemTypeName: "sisumacdroid")
        result.blockSize = 4096
        result.ioSize = 1 << 20
        if case .statistics(let stats)? = try? client.call(.statistics).0,
           let total = stats.totalBytes, let free = stats.freeBytes {
            result.totalBytes = total
            result.availableBytes = free
            result.freeBytes = free
            result.usedBytes = total - min(total, free)
            result.totalBlocks = total / 4096
            result.availableBlocks = free / 4096
            result.freeBlocks = free / 4096
        }
        return result
    }

    var requestedMountOptions: FSVolume.MountOptions { info.isWritable ? [] : .readOnly }

    func activateVolume(options: FSTaskOptions) async throws -> FSActivateResult {
        try result(FSActivateResult(rootItem: try await callItem(.attributes(id: VolumeWire.rootID))))
    }

    func deactivateVolume(options: FSDeactivateOptions = []) async throws {
        do {
            let (response, _) = try await call(.synchronize)
            guard case .ok = response else { throw fs_errorForPOSIXError(EIO) }
        } catch VolumeClientError.connection, VolumeClientError.protocolFailure {
            // Staged writes live in the daemon; once it is gone nothing is
            // left to commit, and refusing would leave an unremovable mount.
            logger.error("volume: daemon gone at deactivate; nothing left to commit")
        } catch let error as VolumeClientError {
            throw Self.posix(error)
        }
    }

    func mount(options: FSTaskOptions) async throws {}

    func unmount() async {
        do {
            try await callOK(.synchronize)
        } catch {
            logger.error("volume: final synchronize failed: \(String(describing: error), privacy: .public)")
        }
        client.close()
    }

    func synchronize(flags: FSSyncFlags) async throws {
        try await callOK(.synchronize)
    }

    func attributes(
        _ desiredAttributes: FSItem.GetAttributesRequest,
        of item: FSItem,
        context: FSContext
    ) async throws -> FSGetAttributesResult {
        try result(FSGetAttributesResult(attributes: try await freshAttributes(try wire(item).id)))
    }

    func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest,
        on item: FSItem,
        context: FSContext
    ) async throws -> FSSetAttributesResult {
        let target = try wire(item)
        let size = newAttributes.isValid(.size) ? newAttributes.size : nil
        let modified = newAttributes.isValid(.modifyTime) ? newAttributes.modifyTime : nil
        let updated = try await callItem(.setAttributes(
            id: target.id,
            size: size,
            modifiedSeconds: modified.map { Int64($0.tv_sec) },
            modifiedNanoseconds: modified.map { Int32($0.tv_nsec) }
        ))
        var consumed: FSItem.Attribute = []
        if size != nil { consumed.insert(.size) }
        if modified != nil { consumed.insert(.modifyTime) }
        // Android storage keeps only a modification time, and every date this
        // volume reports is that one. Copy engines (Finder sets the creation
        // date and aborts the copy on failure) get these accepted; the
        // reported dates keep following the modification time.
        for date: FSItem.Attribute in [.birthTime, .accessTime, .addedTime, .backupTime] where newAttributes.isValid(date) {
            consumed.insert(date)
        }
        newAttributes.consumedAttributes = consumed
        // A size change is staged on the Mac; the phone's space moves at commit.
        return try result(FSSetAttributesResult(attributes: attributes(of: updated.wire), freeSpace: .noUpdate))
    }

    func lookupItem(
        named name: FSFileName,
        in directory: FSItem,
        context: FSContext
    ) async throws -> FSLookupItemResult {
        let found = try await callItem(.lookup(directory: try wire(directory).id, name: name.data))
        return try result(FSLookupItemResult(
            foundItem: found,
            itemName: FSFileName(data: found.wire.name),
            itemAttributes: attributes(of: found.wire)
        ))
    }

    func reclaimItem(_ item: FSItem) async throws {
        let target = try wire(item)
        lock.withLock {
            items[target.id] = nil
            listings[target.id] = nil
        }
        try await callOK(.reclaim(id: target.id))
    }

    func readSymbolicLink(_ item: FSItem, context: FSContext) async throws -> FSReadSymlinkResult {
        throw fs_errorForPOSIXError(EINVAL)
    }

    func createItem(
        named name: FSFileName,
        type: FSItem.ItemType,
        in directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        context: FSContext
    ) async throws -> FSCreateItemResult {
        guard type == .file || type == .directory else { throw fs_errorForPOSIXError(ENOTSUP) }
        let folder = try wire(directory)
        let created = try await callItem(.create(directory: folder.id, name: name.data, isDirectory: type == .directory))
        // An empty file or folder takes no measurable space on the phone.
        return try result(FSCreateItemResult(
            newItem: created,
            newItemName: FSFileName(data: created.wire.name),
            newItemAttributes: attributes(of: created.wire),
            directoryAttributes: try await freshAttributes(folder.id),
            freeSpace: .noUpdate
        ))
    }

    func createSymbolicLink(
        named name: FSFileName,
        in directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        linkContents contents: FSFileName,
        context: FSContext
    ) async throws -> FSCreateSymlinkResult {
        throw fs_errorForPOSIXError(ENOTSUP)
    }

    func createLink(
        to item: FSItem,
        named name: FSFileName,
        in directory: FSItem,
        context: FSContext
    ) async throws -> FSCreateLinkResult {
        throw fs_errorForPOSIXError(ENOTSUP)
    }

    func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        from directory: FSItem,
        context: FSContext
    ) async throws -> FSRemoveItemResult {
        let target = try wire(item)
        let folder = try wire(directory)
        try await callOK(.remove(id: target.id, directory: folder.id, name: name.data))
        // The phone freed space: nil lets FSKit re-read the volume statistics.
        return try result(FSRemoveItemResult(
            itemAttributes: removedAttributes(target),
            directoryAttributes: try await freshAttributes(folder.id),
            freeSpace: nil
        ))
    }

    func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        to destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?,
        context: FSContext
    ) async throws -> FSRenameItemResult {
        let source = try wire(sourceDirectory)
        let destination = try wire(destinationDirectory)
        let over = try overItem.map(wire)
        let renamed = try await callItem(.rename(
            id: try wire(item).id,
            sourceDirectory: source.id,
            sourceName: sourceName.data,
            destinationDirectory: destination.id,
            destinationName: destinationName.data,
            overID: over?.id
        ))
        let sourceAttributes = try await freshAttributes(source.id)
        let destinationAttributes = destination.id == source.id ? sourceAttributes : try await freshAttributes(destination.id)
        // Replacing an item frees its space on the phone; a plain rename does not.
        return try result(FSRenameItemResult(
            newName: FSFileName(data: renamed.wire.name),
            renamedItemAttributes: attributes(of: renamed.wire),
            sourceDirectoryAttributes: sourceAttributes,
            destinationDirectoryAttributes: destinationAttributes,
            overItemAttributes: over.map(removedAttributes),
            freeSpace: over == nil ? .noUpdate : nil
        ))
    }

    func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        context: FSContext
    ) async throws -> FSEnumerateDirectoryResult {
        let folder = try wire(directory)
        var snapshot: (verifier: UInt64, entries: [WireItem])?
        if cookie != .initial {
            snapshot = lock.withLock {
                listings[folder.id].flatMap { $0.verifier == verifier.rawValue ? $0 : nil }
            }
        }
        if snapshot == nil {
            let (response, _): (VolumeResponse, Data)
            do {
                (response, _) = try await call(.enumerate(directory: folder.id))
            } catch let error as VolumeClientError {
                throw Self.posix(error)
            }
            guard case .items(let entries) = response else { throw fs_errorForPOSIXError(EIO) }
            let fresh = lock.withLock {
                let fresh = (verifier: nextVerifier, entries: entries)
                nextVerifier += 1
                listings[folder.id] = fresh
                return fresh
            }
            snapshot = fresh
        }
        guard let snapshot else { throw fs_errorForPOSIXError(EIO) }

        // Without attributes this is readdir: "." and ".." come first.
        let dots = attributes == nil ? 2 : 0
        var index = Int(cookie.rawValue)
        let total = dots + snapshot.entries.count
        guard index <= total else { throw fs_errorForPOSIXError(Int32(FSError.Code.invalidDirectoryCookie.rawValue)) }
        while index < total {
            let next = FSDirectoryCookie(UInt64(index + 1))
            let packed: Bool
            if index < dots {
                let current = folder.wire
                packed = packer.packEntry(
                    name: FSFileName(string: index == 0 ? "." : ".."),
                    itemType: .directory,
                    itemID: FSItem.Identifier(rawValue: index == 0 ? current.id : current.parentID) ?? .invalid,
                    nextCookie: next,
                    attributes: nil
                )
            } else {
                let entry = snapshot.entries[index - dots]
                packed = packer.packEntry(
                    name: FSFileName(data: entry.name),
                    itemType: entry.isDirectory ? .directory : .file,
                    itemID: FSItem.Identifier(rawValue: entry.id) ?? .invalid,
                    nextCookie: next,
                    attributes: attributes == nil ? nil : self.attributes(of: entry)
                )
            }
            guard packed else { break }
            index += 1
        }
        return try result(FSEnumerateDirectoryResult(verifier: snapshot.verifier))
    }
}

extension SisuMacDroidVolume: FSVolume.OpenCloseHandler {
    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, context: FSContext) async throws {
        try await callOK(.open(id: try wire(item).id, forWriting: modes.contains(.write)))
    }

    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes, context: FSContext) async throws {
        try await callOK(.close(id: try wire(item).id, keepsWriting: modes.contains(.write), keepsAny: !modes.isEmpty))
    }
}

extension SisuMacDroidVolume: FSVolume.ReadWriteHandler {
    func read(
        from item: FSItem,
        at offset: off_t,
        length: Int,
        into buffer: FSMutableFileDataBuffer
    ) async throws -> FSReadFileResult {
        guard offset >= 0 else { throw fs_errorForPOSIXError(EINVAL) }
        let file = try wire(item)
        var delivered = 0
        while delivered < length {
            let chunk = min(length - delivered, VolumeWire.maxPayloadBytes)
            let (response, data): (VolumeResponse, Data)
            do {
                (response, data) = try await call(.read(id: file.id, offset: UInt64(offset) + UInt64(delivered), length: UInt32(chunk)))
            } catch let error as VolumeClientError {
                throw Self.posix(error)
            }
            guard case .read = response else { throw fs_errorForPOSIXError(EIO) }
            if data.isEmpty { break }
            let copied = data.withUnsafeBytes { source in
                buffer.withUnsafeMutableBytes { destination in
                    let count = min(source.count, destination.count - delivered)
                    memcpy(destination.baseAddress! + delivered, source.baseAddress!, count)
                    return count
                }
            }
            delivered += copied
            if data.count < chunk { break }
        }
        // Reading changes no attributes; the item holds the latest the
        // daemon reported for it.
        return try result(FSReadFileResult(bytesRead: delivered, itemAttributes: attributes(of: file.wire)))
    }

    func write(contents: Data, to item: FSItem, at offset: off_t) async throws -> FSWriteFileResult {
        guard offset >= 0 else { throw fs_errorForPOSIXError(EINVAL) }
        let file = try wire(item)
        var written = 0
        while written < contents.count {
            let end = min(contents.count, written + VolumeWire.maxPayloadBytes)
            let slice = contents.subdata(in: written..<end)
            let response: VolumeResponse
            do {
                (response, _) = try await call(.write(id: file.id, offset: UInt64(offset) + UInt64(written)), payload: slice)
            } catch let error as VolumeClientError {
                throw Self.posix(error)
            }
            guard case .written(let count) = response, Int(count) == slice.count else { throw fs_errorForPOSIXError(EIO) }
            written = end
        }
        // Writes are staged on the Mac; the phone's space moves at commit.
        return try result(FSWriteFileResult(
            bytesWritten: written,
            itemAttributes: try await freshAttributes(file.id),
            freeSpace: .noUpdate
        ))
    }
}

/// Copy engines (Finder's included) preallocate the destination and abort
/// when that fails. Writes are staged on the Mac and uploaded at commit, so
/// there is nothing to reserve here: this admits the request when the phone
/// has the room now, and refuses with ENOSPC when it does not.
extension SisuMacDroidVolume: FSVolume.PreallocateHandler {
    func preallocateSpace(
        for item: FSItem,
        at offset: off_t,
        length: Int,
        flags: FSVolume.PreallocateFlags,
        context: FSContext
    ) async throws -> FSPreallocateResult {
        let file = try wire(item)
        let response: VolumeResponse
        do {
            (response, _) = try await call(.statistics)
        } catch let error as VolumeClientError {
            throw Self.posix(error)
        }
        guard case .statistics(let stats) = response else { throw fs_errorForPOSIXError(EIO) }
        if let free = stats.freeBytes, UInt64(length) > free {
            throw fs_errorForPOSIXError(ENOSPC)
        }
        return try result(FSPreallocateResult(
            bytesAllocated: length,
            itemAttributes: attributes(of: file.wire),
            freeSpace: .noUpdate
        ))
    }
}
