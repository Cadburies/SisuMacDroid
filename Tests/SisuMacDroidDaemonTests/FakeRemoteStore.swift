import Foundation
import SisuMacDroidCore
@testable import SisuMacDroidDaemon

/// In-memory, path-addressed phone for `VolumeService` tests. Paths are keyed
/// by UTF-8 bytes (Swift `String` keys would merge NFC/NFD names). Records
/// every mutation so tests can prove what reached the "phone" and when.
final class FakeRemoteStore: RemoteStore, @unchecked Sendable {
    struct Object {
        var isDirectory: Bool
        var content: Data
        var modified: Date
    }

    private let lock = NSLock()
    private var objects: [Data: Object] = [:]
    private var log: [String] = []
    let root: RemoteRef
    private let rootPath: DevicePath
    var writable = true
    var caseInsensitive = true
    var failUploads: RemoteStoreError?

    init() {
        rootPath = try! DevicePath(root: "/sdcard")
        root = .path(rootPath)
        objects[Self.key(rootPath.string)] = Object(isDirectory: true, content: Data(), modified: Date())
    }

    // MARK: Test setup and inspection

    func seedFile(_ relative: String, _ content: String, modified: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        lock.lock(); defer { lock.unlock() }
        let path = absolute(relative)
        ensureParents(path)
        objects[Self.key(path)] = Object(isDirectory: false, content: Data(content.utf8), modified: modified)
    }

    func seedDirectory(_ relative: String) {
        lock.lock(); defer { lock.unlock() }
        let path = absolute(relative)
        ensureParents(path)
        objects[Self.key(path)] = Object(isDirectory: true, content: Data(), modified: Date())
    }

    func content(_ relative: String) -> String? {
        object(relative).map { String(decoding: $0.content, as: UTF8.self) }
    }

    func modified(_ relative: String) -> Date? {
        object(relative)?.modified
    }

    func exists(_ relative: String) -> Bool {
        object(relative) != nil
    }

    var mutationLog: [String] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    private func object(_ relative: String) -> Object? {
        lock.lock(); defer { lock.unlock() }
        return objects[Self.key(absolute(relative))]
    }

    // MARK: RemoteStore

    func capabilities() throws -> RemoteStoreCapabilities {
        RemoteStoreCapabilities(isWritable: writable, isCaseInsensitive: caseInsensitive, totalBytes: 1000, freeBytes: 500)
    }

    func list(_ directory: RemoteRef) throws -> [RemoteItem] {
        lock.lock(); defer { lock.unlock() }
        let path = try pathString(directory)
        guard let object = objects[Self.key(path)] else { throw RemoteStoreError.notFound(path) }
        guard object.isDirectory else { throw RemoteStoreError.notDirectory(path) }
        return children(of: path).map { name, child in
            RemoteItem(
                ref: .path(try! DevicePath(root: path + "/" + name)),
                name: name,
                isDirectory: child.isDirectory,
                size: UInt64(child.content.count),
                modified: child.modified
            )
        }
    }

    func openReader(_ file: RemoteRef) throws -> any RemoteReader {
        lock.lock(); defer { lock.unlock() }
        let path = try pathString(file)
        guard let object = objects[Self.key(path)] else { throw RemoteStoreError.notFound(path) }
        guard !object.isDirectory else { throw RemoteStoreError.isDirectory(path) }
        return Reader(content: object.content)
    }

    func upload(
        from local: URL,
        size: UInt64,
        modified: Date?,
        named name: String,
        in directory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteItem {
        lock.lock(); defer { lock.unlock() }
        if let failUploads { throw failUploads }
        let parent = try pathString(directory)
        let target = parent + "/" + name
        if existing == nil, findChild(named: name, in: parent) != nil {
            throw RemoteStoreError.exists(name)
        }
        if let existing {
            objects[Self.key(try pathString(existing))] = nil
        }
        let data = try Data(contentsOf: local)
        guard UInt64(data.count) == size else { throw RemoteStoreError.io("size mismatch") }
        let stamp = modified ?? Date()
        objects[Self.key(target)] = Object(isDirectory: false, content: data, modified: stamp)
        log.append("upload \(target) \(existing == nil ? "new" : "replace")")
        return RemoteItem(ref: .path(try DevicePath(root: target)), name: name, isDirectory: false, size: size, modified: stamp)
    }

    func makeDirectory(named name: String, in directory: RemoteRef) throws -> RemoteItem {
        lock.lock(); defer { lock.unlock() }
        let parent = try pathString(directory)
        if findChild(named: name, in: parent) != nil { throw RemoteStoreError.exists(name) }
        let target = parent + "/" + name
        objects[Self.key(target)] = Object(isDirectory: true, content: Data(), modified: Date())
        log.append("mkdir \(target)")
        return RemoteItem(ref: .path(try DevicePath(root: target)), name: name, isDirectory: true, size: 0, modified: Date())
    }

    func setModified(_ ref: RemoteRef, to date: Date) throws {
        lock.lock(); defer { lock.unlock() }
        let path = try pathString(ref)
        guard objects[Self.key(path)] != nil else { throw RemoteStoreError.notFound(path) }
        objects[Self.key(path)]?.modified = date
        log.append("setModified \(path)")
    }

    func remove(_ ref: RemoteRef, isDirectory: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        let path = try pathString(ref)
        guard objects[Self.key(path)] != nil else { throw RemoteStoreError.notFound(path) }
        if isDirectory, !children(of: path).isEmpty { throw RemoteStoreError.notEmpty(path) }
        objects[Self.key(path)] = nil
        log.append("remove \(path)")
    }

    func rename(
        _ ref: RemoteRef,
        isDirectory: Bool,
        to name: String,
        in destinationDirectory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteRef {
        lock.lock(); defer { lock.unlock() }
        let source = Self.key(try pathString(ref))
        let destination = try pathString(destinationDirectory)
        let target = Self.key(destination + "/" + name)
        if existing == nil, findChild(named: name, in: destination) != nil {
            throw RemoteStoreError.exists(name)
        }
        let slash = Data("/".utf8)
        for (path, object) in objects where path == source || path.starts(with: source + slash) {
            objects[path] = nil
            objects[target + path.dropFirst(source.count)] = object
        }
        log.append("rename \(String(decoding: source, as: UTF8.self)) -> \(String(decoding: target, as: UTF8.self))")
        return .path(try DevicePath(root: String(decoding: target, as: UTF8.self)))
    }

    // MARK: Helpers

    private static func key(_ path: String) -> Data { Data(path.utf8) }

    private func absolute(_ relative: String) -> String { rootPath.string + "/" + relative }

    private func pathString(_ ref: RemoteRef) throws -> String {
        guard case .path(let path) = ref else { throw RemoteStoreError.unsupported("object refs") }
        return path.string
    }

    private func children(of path: String) -> [(String, Object)] {
        let prefix = Self.key(path + "/")
        return objects.compactMap { key, value -> (Data, Object)? in
            guard key.starts(with: prefix) else { return nil }
            let rest = key.dropFirst(prefix.count)
            return rest.contains(UInt8(ascii: "/")) ? nil : (Data(rest), value)
        }
        .sorted { $0.0.lexicographicallyPrecedes($1.0) }
        .map { (String(decoding: $0.0, as: UTF8.self), $0.1) }
    }

    private func findChild(named name: String, in parent: String) -> String? {
        children(of: parent).first {
            caseInsensitive ? $0.0.lowercased().utf8.elementsEqual(name.lowercased().utf8) : $0.0.utf8.elementsEqual(name.utf8)
        }?.0
    }

    private func ensureParents(_ path: String) {
        var current = rootPath.string
        for part in path.dropFirst(rootPath.string.count + 1).split(separator: "/").dropLast() {
            current += "/" + part
            if objects[Self.key(current)] == nil {
                objects[Self.key(current)] = Object(isDirectory: true, content: Data(), modified: Date())
            }
        }
    }

    private final class Reader: RemoteReader {
        let content: Data
        init(content: Data) { self.content = content }
        func read(at offset: UInt64, length: Int, into sink: (Data) throws -> Void) throws -> Int {
            guard offset < UInt64(content.count) else { return 0 }
            let end = min(content.count, Int(offset) + length)
            let slice = content.subdata(in: Int(offset)..<end)
            try sink(slice)
            return slice.count
        }
        func close() {}
    }
}
