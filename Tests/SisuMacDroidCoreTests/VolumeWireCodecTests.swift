import XCTest
import SisuMacDroidCore

final class VolumeWireCodecTests: XCTestCase {
    /// NUL, newline, and an NFD "é" (e + U+0301): identity is the raw bytes.
    private let oddName = Data([0x61, 0x00, 0x0A, 0x65, 0xCC, 0x81])

    private var item: WireItem {
        WireItem(
            id: 7,
            parentID: VolumeWire.rootID,
            name: oddName,
            isDirectory: false,
            size: UInt64.max,
            modifiedSeconds: -1,
            modifiedNanoseconds: 999_999_999
        )
    }

    func testEveryRequestRoundTrips() throws {
        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let requests: [(VolumeRequest, Data)] = [
            (.hello(version: VolumeWire.version, token: "tok\u{0}en\n"), Data()),
            (.statistics, Data()),
            (.attributes(id: 3), Data()),
            (.lookup(directory: 2, name: oddName), Data()),
            (.enumerate(directory: 2), Data()),
            (.read(id: 9, offset: UInt64.max, length: UInt32.max), Data()),
            (.write(id: 9, offset: 12), payload),
            (.create(directory: 2, name: oddName, isDirectory: true), Data()),
            (.remove(id: 9, directory: 2, name: oddName), Data()),
            (.rename(
                id: 9,
                sourceDirectory: 2,
                sourceName: oddName,
                destinationDirectory: 4,
                destinationName: Data([0xC3, 0xA9]),
                overID: 11
            ), Data()),
            (.rename(
                id: 9,
                sourceDirectory: 2,
                sourceName: oddName,
                destinationDirectory: 2,
                destinationName: Data(),
                overID: nil
            ), Data()),
            (.setAttributes(id: 9, size: 0, modifiedSeconds: -5, modifiedNanoseconds: 1), Data()),
            (.setAttributes(id: 9, size: nil, modifiedSeconds: nil, modifiedNanoseconds: nil), Data()),
            (.open(id: 9, forWriting: true), Data()),
            (.close(id: 9, keepsWriting: false, keepsAny: true), Data()),
            (.synchronize, Data()),
            (.reclaim(id: 9), Data()),
        ]
        for (request, body) in requests {
            let frame = try VolumeWireCodec.encode(request, payload: body)
            let (decoded, decodedPayload) = try VolumeWireCodec.decode(VolumeRequest.self, from: frame)
            XCTAssertEqual(decoded, request)
            XCTAssertEqual(decodedPayload, body)
        }
    }

    func testEveryResponseRoundTrips() throws {
        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let responses: [(VolumeResponse, Data)] = [
            (.hello(WireVolumeInfo(name: "Pixel\n", isWritable: true, isCaseInsensitive: false)), Data()),
            (.statistics(WireVolumeStats(totalBytes: 10, freeBytes: nil)), Data()),
            (.statistics(WireVolumeStats(totalBytes: nil, freeBytes: nil)), Data()),
            (.item(item), Data()),
            (.items([item, item]), Data()),
            (.items([]), Data()),
            (.read(count: UInt32(payload.count)), payload),
            (.written(count: 12), Data()),
            (.ok, Data()),
            (.failure(errno: ENOENT, message: "gone\u{0}"), Data()),
        ]
        for (response, body) in responses {
            let frame = try VolumeWireCodec.encode(response, payload: body)
            let (decoded, decodedPayload) = try VolumeWireCodec.decode(VolumeResponse.self, from: frame)
            XCTAssertEqual(decoded, response)
            XCTAssertEqual(decodedPayload, body)
        }
    }

    func testFrameLayout() throws {
        let payload = Data([1, 2, 3])
        let frame = try VolumeWireCodec.encode(VolumeResponse.ok, payload: payload)
        let bytes = [UInt8](frame)
        let total = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        let json = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
        XCTAssertEqual(total, frame.count - 4)
        XCTAssertEqual(total, 4 + json + payload.count)
        XCTAssertEqual(Data(bytes.suffix(3)), payload)
    }

    func testOversizePayloadRejected() {
        let payload = Data(count: VolumeWire.maxPayloadBytes + 1)
        XCTAssertThrowsError(try VolumeWireCodec.encode(VolumeRequest.write(id: 1, offset: 0), payload: payload)) {
            XCTAssertEqual($0 as? VolumeWireCodecError, .oversize)
        }
    }

    func testOversizeHeadersRejectedBeforeReadingBody() {
        // Total length over the message limit.
        var frame = Data()
        frame.append(contentsOf: le(UInt32(VolumeWire.maxMessageBytes + 1)))
        frame.append(contentsOf: le(2))
        frame.append(contentsOf: Array("{}".utf8))
        XCTAssertThrowsError(try VolumeWireCodec.decode(VolumeRequest.self, from: frame)) {
            XCTAssertEqual($0 as? VolumeWireCodecError, .oversize)
        }

        // Within the message limit, payload over the payload limit.
        let json = try! JSONEncoder().encode(VolumeRequest.write(id: 1, offset: 0))
        var big = Data()
        big.append(contentsOf: le(UInt32(4 + json.count + VolumeWire.maxPayloadBytes + 1)))
        big.append(contentsOf: le(UInt32(json.count)))
        big.append(json)
        XCTAssertThrowsError(try VolumeWireCodec.decode(VolumeRequest.self, from: big)) {
            XCTAssertEqual($0 as? VolumeWireCodecError, .oversize)
        }
    }

    func testMalformedFramesRejected() {
        var lying = Data()
        lying.append(contentsOf: le(8))
        lying.append(contentsOf: le(100))
        lying.append(contentsOf: [0, 0, 0, 0])
        XCTAssertThrowsError(try VolumeWireCodec.decode(VolumeRequest.self, from: lying))

        var garbage = Data()
        garbage.append(contentsOf: le(7))
        garbage.append(contentsOf: le(3))
        garbage.append(contentsOf: Array("{x}".utf8))
        XCTAssertThrowsError(try VolumeWireCodec.decode(VolumeRequest.self, from: garbage)) {
            guard case .malformed = $0 as? VolumeWireCodecError else {
                return XCTFail("unexpected \($0)")
            }
        }
    }

    func testDescriptorRoundTrip() throws {
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        let request = VolumeRequest.write(id: 4, offset: 99)
        let deadline = DispatchTime.now() + .seconds(10)
        let writeEnd = pair[0]
        let writer = Thread {
            try? VolumeWireCodec.write(request, payload: payload, to: writeEnd, deadline: deadline)
        }
        writer.start()
        let (decoded, decodedPayload) = try VolumeWireCodec.read(VolumeRequest.self, from: pair[1], deadline: deadline)
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decodedPayload, payload)
    }

    func testDescriptorReadTimesOut() {
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let start = Date()
        XCTAssertThrowsError(
            try VolumeWireCodec.read(VolumeRequest.self, from: pair[1], deadline: .now() + .milliseconds(200))
        ) {
            XCTAssertEqual($0 as? VolumeWireCodecError, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    private func le(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
