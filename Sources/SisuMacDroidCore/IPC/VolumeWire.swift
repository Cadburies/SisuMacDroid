import Foundation

/// The FS extension ↔ daemon protocol. The extension is the client; the daemon
/// listens on loopback only. Every connection starts with `hello` carrying the
/// per-mount token; anything else first closes the connection.
///
/// Message framing (both directions): `u32` LE total length of what follows,
/// `u32` LE JSON length, the JSON (`VolumeRequest`/`VolumeResponse`), then raw
/// payload bytes (write data in, read data out). One response per request, in
/// order, per connection.
public enum VolumeWire {
    public static let version: UInt32 = 1
    /// Largest message accepted in either direction.
    public static let maxMessageBytes = 32 * 1024 * 1024
    /// Largest read or write payload per request.
    public static let maxPayloadBytes = 16 * 1024 * 1024
    /// FSKit's fixed identifiers.
    public static let rootID: UInt64 = 2
    public static let parentOfRootID: UInt64 = 1
}

/// Item metadata as the extension needs it to build `FSItem.Attributes`.
/// `name` is the display name's exact UTF-8 bytes.
public struct WireItem: Codable, Equatable, Sendable {
    public var id: UInt64
    public var parentID: UInt64
    public var name: Data
    public var isDirectory: Bool
    public var size: UInt64
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: Int32

    public init(
        id: UInt64,
        parentID: UInt64,
        name: Data,
        isDirectory: Bool,
        size: UInt64,
        modifiedSeconds: Int64,
        modifiedNanoseconds: Int32
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
    }
}

public struct WireVolumeInfo: Codable, Equatable, Sendable {
    public var name: String
    public var isWritable: Bool
    public var isCaseInsensitive: Bool

    public init(name: String, isWritable: Bool, isCaseInsensitive: Bool) {
        self.name = name
        self.isWritable = isWritable
        self.isCaseInsensitive = isCaseInsensitive
    }
}

public struct WireVolumeStats: Codable, Equatable, Sendable {
    /// `nil` when the transport cannot tell; unknown is not zero.
    public var totalBytes: UInt64?
    public var freeBytes: UInt64?

    public init(totalBytes: UInt64?, freeBytes: UInt64?) {
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
    }
}

public enum VolumeRequest: Codable, Equatable, Sendable {
    case hello(version: UInt32, token: String)
    case statistics
    case attributes(id: UInt64)
    /// Finds `name` (exact bytes first, then the volume's case rule) in a folder.
    case lookup(directory: UInt64, name: Data)
    /// All children of a folder, from one listing.
    case enumerate(directory: UInt64)
    /// Reply payload holds the bytes; fewer than `length` only at end of file.
    case read(id: UInt64, offset: UInt64, length: UInt32)
    /// Request payload holds the bytes.
    case write(id: UInt64, offset: UInt64)
    case create(directory: UInt64, name: Data, isDirectory: Bool)
    case remove(id: UInt64, directory: UInt64, name: Data)
    case rename(
        id: UInt64,
        sourceDirectory: UInt64,
        sourceName: Data,
        destinationDirectory: UInt64,
        destinationName: Data,
        overID: UInt64?
    )
    /// Size change (truncate/extend) and/or modification time. Unset fields
    /// are unchanged; the reply is the item afterwards.
    case setAttributes(id: UInt64, size: UInt64?, modifiedSeconds: Int64?, modifiedNanoseconds: Int32?)
    case open(id: UInt64, forWriting: Bool)
    /// `keepsWriting == false` ends write access: dirty content is uploaded
    /// before the reply, and an upload failure is this call's error.
    case close(id: UInt64, keepsWriting: Bool, keepsAny: Bool)
    /// Uploads every dirty file before replying.
    case synchronize
    /// FSKit released the item; the daemon may forget it.
    case reclaim(id: UInt64)
}

public enum VolumeResponse: Codable, Equatable, Sendable {
    case hello(WireVolumeInfo)
    case statistics(WireVolumeStats)
    case item(WireItem)
    case items([WireItem])
    /// Reply payload holds the bytes.
    case read(count: UInt32)
    case written(count: UInt32)
    case ok
    /// `errno` is a POSIX code the extension passes to FSKit unchanged.
    case failure(errno: Int32, message: String)
}
