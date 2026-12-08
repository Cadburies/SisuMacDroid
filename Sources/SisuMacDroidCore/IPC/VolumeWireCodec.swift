import Darwin
import Foundation

public enum VolumeWireCodecError: Error, Equatable, Sendable {
    /// The message or its payload is over `VolumeWire`'s limits.
    case oversize
    /// The frame or its JSON does not parse.
    case malformed(String)
    /// The deadline passed before the whole message moved.
    case timeout
    /// The peer closed the connection.
    case closed
    /// A socket call failed with this errno.
    case io(Int32)
}

/// One `VolumeWire` message: `u32` LE length of the rest, `u32` LE JSON length,
/// the JSON, then the raw payload.
public enum VolumeWireCodec {
    /// Bytes of the two length fields.
    public static let headerBytes = 8

    // MARK: Pure

    /// The whole frame, payload included. The fd writer below sends the
    /// payload without copying it; use this for tests and small messages.
    public static func encode<Message: Encodable>(_ message: Message, payload: Data = Data()) throws -> Data {
        var frame = try encodeHead(message, payloadCount: payload.count)
        frame.append(payload)
        return frame
    }

    /// Decodes exactly one whole frame (as produced by `encode`).
    public static func decode<Message: Decodable>(
        _ type: Message.Type,
        from frame: Data
    ) throws -> (Message, Data) {
        guard frame.count >= headerBytes else {
            throw VolumeWireCodecError.malformed("frame shorter than its header")
        }
        let start = frame.startIndex
        let lengths = try parseHeader(frame[start..<(start + headerBytes)])
        guard frame.count - 4 == lengths.total else {
            throw VolumeWireCodecError.malformed("frame length does not match its header")
        }
        let jsonStart = start + headerBytes
        let payloadStart = jsonStart + lengths.json
        let message = try decodeJSON(type, from: frame[jsonStart..<payloadStart])
        return (message, Data(frame[payloadStart..<frame.endIndex]))
    }

    // MARK: File descriptor

    /// Sends one message before `deadline`. The payload is sent from the
    /// caller's buffer, not copied into the frame.
    public static func write<Message: Encodable>(
        _ message: Message,
        payload: Data = Data(),
        to descriptor: Int32,
        deadline: DispatchTime
    ) throws {
        let head = try encodeHead(message, payloadCount: payload.count)
        try writeAll(head, to: descriptor, deadline: deadline)
        try writeAll(payload, to: descriptor, deadline: deadline)
    }

    /// Reads one message before `deadline`. Lengths are checked against the
    /// limits before any buffer for the body is allocated.
    public static func read<Message: Decodable>(
        _ type: Message.Type,
        from descriptor: Int32,
        deadline: DispatchTime
    ) throws -> (Message, Data) {
        let header = try readExactly(headerBytes, from: descriptor, deadline: deadline)
        let lengths = try parseHeader(header)
        let json = try readExactly(lengths.json, from: descriptor, deadline: deadline)
        let message = try decodeJSON(type, from: json)
        let payload = try readExactly(lengths.payload, from: descriptor, deadline: deadline)
        return (message, payload)
    }

    /// Waits until `descriptor` is readable, at end of file, or in error.
    /// `DispatchTime.distantFuture` waits without a limit.
    public static func waitReadable(_ descriptor: Int32, deadline: DispatchTime) throws {
        try wait(descriptor, events: Int16(POLLIN), deadline: deadline)
    }

    // MARK: Internals

    private static func encodeHead<Message: Encodable>(_ message: Message, payloadCount: Int) throws -> Data {
        guard payloadCount <= VolumeWire.maxPayloadBytes else {
            throw VolumeWireCodecError.oversize
        }
        let json: Data
        do {
            json = try JSONEncoder().encode(message)
        } catch {
            throw VolumeWireCodecError.malformed("cannot encode message: \(error)")
        }
        let total = 4 + json.count + payloadCount
        guard total <= VolumeWire.maxMessageBytes else {
            throw VolumeWireCodecError.oversize
        }
        var head = Data(capacity: headerBytes + json.count)
        appendUInt32(UInt32(total), to: &head)
        appendUInt32(UInt32(json.count), to: &head)
        head.append(json)
        return head
    }

    private static func parseHeader(_ header: Data) throws -> (total: Int, json: Int, payload: Int) {
        let bytes = [UInt8](header)
        let total = Int(readUInt32(bytes, at: 0))
        let json = Int(readUInt32(bytes, at: 4))
        guard total <= VolumeWire.maxMessageBytes else {
            throw VolumeWireCodecError.oversize
        }
        guard total >= 4, json <= total - 4 else {
            throw VolumeWireCodecError.malformed("JSON length exceeds the message")
        }
        guard json > 0 else {
            throw VolumeWireCodecError.malformed("empty JSON")
        }
        let payload = total - 4 - json
        guard payload <= VolumeWire.maxPayloadBytes else {
            throw VolumeWireCodecError.oversize
        }
        return (total, json, payload)
    }

    private static func decodeJSON<Message: Decodable>(_ type: Message.Type, from json: Data) throws -> Message {
        do {
            return try JSONDecoder().decode(type, from: json)
        } catch {
            throw VolumeWireCodecError.malformed("cannot decode message: \(error)")
        }
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    private static func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }

    private static func wait(_ descriptor: Int32, events: Int16, deadline: DispatchTime) throws {
        while true {
            let timeoutMilliseconds: Int32
            if deadline == .distantFuture {
                timeoutMilliseconds = -1
            } else {
                let now = DispatchTime.now().uptimeNanoseconds
                let end = deadline.uptimeNanoseconds
                guard end > now else { throw VolumeWireCodecError.timeout }
                let remaining = (end - now + 999_999) / 1_000_000
                timeoutMilliseconds = Int32(min(remaining, UInt64(Int32.max)))
            }
            var pollDescriptor = pollfd(fd: descriptor, events: events, revents: 0)
            let result = poll(&pollDescriptor, 1, timeoutMilliseconds)
            if result < 0 {
                if errno == EINTR { continue }
                throw VolumeWireCodecError.io(errno)
            }
            if result == 0 { continue }
            if pollDescriptor.revents & Int16(POLLNVAL) != 0 {
                throw VolumeWireCodecError.io(EBADF)
            }
            // Readable, writable, hang-up or error: the next call reports which.
            return
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32, deadline: DispatchTime) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let sent = send(descriptor, base.advanced(by: offset), rawBuffer.count - offset, MSG_DONTWAIT)
                if sent < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    if code == EAGAIN || code == EWOULDBLOCK {
                        try wait(descriptor, events: Int16(POLLOUT), deadline: deadline)
                        continue
                    }
                    if code == EPIPE || code == ECONNRESET { throw VolumeWireCodecError.closed }
                    throw VolumeWireCodecError.io(code)
                }
                offset += sent
            }
        }
    }

    private static func readExactly(_ count: Int, from descriptor: Int32, deadline: DispatchTime) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { rawBuffer in
            let base = rawBuffer.baseAddress!
            var offset = 0
            while offset < count {
                let received = recv(descriptor, base.advanced(by: offset), count - offset, MSG_DONTWAIT)
                if received == 0 { throw VolumeWireCodecError.closed }
                if received < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    if code == EAGAIN || code == EWOULDBLOCK {
                        try wait(descriptor, events: Int16(POLLIN), deadline: deadline)
                        continue
                    }
                    if code == ECONNRESET { throw VolumeWireCodecError.closed }
                    throw VolumeWireCodecError.io(code)
                }
                offset += received
            }
        }
        return data
    }
}
