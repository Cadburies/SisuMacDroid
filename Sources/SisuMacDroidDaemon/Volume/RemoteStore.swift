import Foundation
import SisuMacDroidCore

/// Identity of an object on the phone. ADB addresses by absolute path under
/// the mounted root; MTP by object handle (`handle == 0` is the storage root).
public enum RemoteRef: Hashable, Sendable, CustomStringConvertible {
    case path(DevicePath)
    case object(storage: UInt64, handle: UInt64)

    public var description: String {
        switch self {
        case .path(let path): return path.string
        case .object(let storage, let handle): return "mtp:\(storage)/\(handle)"
        }
    }
}

/// One child from a directory listing. `name` is the exact device name; its
/// identity is its UTF-8 bytes, never Swift `String` equality.
public struct RemoteItem: Equatable, Sendable {
    public let ref: RemoteRef
    public let name: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modified: Date?

    public init(ref: RemoteRef, name: String, isDirectory: Bool, size: UInt64, modified: Date?) {
        self.ref = ref
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }
}

public struct RemoteStoreCapabilities: Equatable, Sendable {
    /// False mounts the volume read-only; mutations must not be attempted.
    public let isWritable: Bool
    /// Android shared storage matches names without regard to case.
    public let isCaseInsensitive: Bool
    /// `nil` when unknown; unknown is not zero.
    public let totalBytes: UInt64?
    public let freeBytes: UInt64?

    public init(isWritable: Bool, isCaseInsensitive: Bool, totalBytes: UInt64?, freeBytes: UInt64?) {
        self.isWritable = isWritable
        self.isCaseInsensitive = isCaseInsensitive
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
    }
}

/// Transport-neutral failure. Each case has one POSIX meaning for Finder.
public enum RemoteStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case notFound(String)
    case exists(String)
    case notEmpty(String)
    case notDirectory(String)
    case isDirectory(String)
    case readOnly
    case accessDenied(String)
    case noSpace
    case invalidName(String)
    case unsupported(String)
    case disconnected(String)
    case timeout
    case io(String)

    public var errno: Int32 {
        switch self {
        case .notFound: return ENOENT
        case .exists: return EEXIST
        case .notEmpty: return ENOTEMPTY
        case .notDirectory: return ENOTDIR
        case .isDirectory: return EISDIR
        case .readOnly: return EROFS
        case .accessDenied: return EACCES
        case .noSpace: return ENOSPC
        case .invalidName: return EINVAL
        case .unsupported: return ENOTSUP
        case .disconnected: return ENXIO
        case .timeout: return ETIMEDOUT
        case .io: return EIO
        }
    }

    public var description: String {
        switch self {
        case .notFound(let what): return "not found: \(what)"
        case .exists(let what): return "already exists: \(what)"
        case .notEmpty(let what): return "folder not empty: \(what)"
        case .notDirectory(let what): return "not a folder: \(what)"
        case .isDirectory(let what): return "is a folder: \(what)"
        case .readOnly: return "the phone storage is read-only"
        case .accessDenied(let what): return "access denied: \(what)"
        case .noSpace: return "the phone is out of space"
        case .invalidName(let name): return "invalid name: \(name)"
        case .unsupported(let what): return "unsupported: \(what)"
        case .disconnected(let what): return "phone disconnected: \(what)"
        case .timeout: return "phone timed out"
        case .io(let what): return "I/O error: \(what)"
        }
    }
}

/// Reads one file. Sequential reads should be cheap; a reader may keep a
/// stream open between calls. Not thread-safe: the volume serializes calls
/// per reader.
public protocol RemoteReader: AnyObject {
    /// Delivers up to `length` bytes starting at `offset` to `sink`, in order.
    /// Returns the total delivered; fewer than `length` only at end of file.
    func read(at offset: UInt64, length: Int, into sink: (Data) throws -> Void) throws -> Int
    /// Releases any open stream. Idempotent.
    func close()
}

/// The file operations the volume needs from a transport. Implementations
/// never touch anything outside their root, never follow symlinks for a
/// mutation, and never leave a partial object under a final name.
public protocol RemoteStore: AnyObject, Sendable {
    /// The mounted root folder.
    var root: RemoteRef { get }

    func capabilities() throws -> RemoteStoreCapabilities

    /// Children of a folder, excluding `.`, `..`, and symlinks.
    func list(_ directory: RemoteRef) throws -> [RemoteItem]

    func openReader(_ file: RemoteRef) throws -> any RemoteReader

    /// Uploads `local` (exactly `size` bytes) as `name` in `directory`.
    /// With `existing` (the current object of that name in that folder), the
    /// old content stays readable under its name or a recovery name until the
    /// new content is complete; it is then replaced. Without `existing`, an
    /// object already named `name` is `.exists`, never overwritten.
    /// `modified` is applied where the transport can set it (ADB can; Android
    /// MTP cannot and stamps the upload time).
    func upload(
        from local: URL,
        size: UInt64,
        modified: Date?,
        named name: String,
        in directory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteItem

    func makeDirectory(named name: String, in directory: RemoteRef) throws -> RemoteItem

    /// Removes a file, or an empty folder (`.notEmpty` otherwise). Never recursive.
    func remove(_ ref: RemoteRef, isDirectory: Bool) throws

    /// Renames and/or moves within the phone (server-side). With `existing`,
    /// that destination object is replaced; without it, a destination that
    /// exists is `.exists`. Returns the object's identity afterwards.
    func rename(
        _ ref: RemoteRef,
        isDirectory: Bool,
        to name: String,
        in destinationDirectory: RemoteRef,
        replacing existing: RemoteRef?
    ) throws -> RemoteRef

    /// Sets a committed file's modification time. `.unsupported` where the
    /// transport cannot (Android MTP), like `upload`'s `modified`.
    func setModified(_ ref: RemoteRef, to date: Date) throws
}
