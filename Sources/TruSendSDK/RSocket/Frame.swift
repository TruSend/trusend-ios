import Foundation

/// RSocket 1.0 frames that the client sends and receives: native client spec, section 2.
/// One frame is one binary WebSocket message, without the three-byte length prefix.
/// The bytes are checked against `Tests/TruSendSDKTests/Vectors/frames.json`.
enum Frame: Equatable, Sendable {
    case setup(token: String)
    case requestResponse(streamID: UInt32, route: String, data: Data)
    case requestFireAndForget(streamID: UInt32, route: String, data: Data)
    case requestStream(streamID: UInt32, initialRequestN: UInt32, route: String, data: Data)
    case requestN(streamID: UInt32, n: UInt32)
    case cancel(streamID: UInt32)
    case keepalive(respond: Bool)
    case payload(streamID: UInt32, flags: PayloadFlags, data: Data)
    case error(streamID: UInt32, code: UInt32, message: String)

    struct PayloadFlags: OptionSet, Sendable {
        let rawValue: UInt16
        static let follows = PayloadFlags(rawValue: 0x80)
        static let complete = PayloadFlags(rawValue: 0x40)
        static let next = PayloadFlags(rawValue: 0x20)
    }

    static let keepaliveInterval: UInt32 = 30_000
    static let lifetime: UInt32 = 90_000

    private enum FrameType: UInt8 {
        case setup = 0x01, keepalive = 0x03, requestResponse = 0x04, requestFireAndForget = 0x05
        case requestStream = 0x06, requestN = 0x08, cancel = 0x09, payload = 0x0A, error = 0x0B
    }

    private static let metadataFlag: UInt16 = 0x100
    private static let respondFlag: UInt16 = 0x80

    // MARK: Encoding

    /// The client sends everything except `payload` and `error`: their encoding is needed by tests that play the
    /// server.
    func encoded() -> Data {
        switch self {
        case .setup(let token):
            let metadataMime = "message/x.rsocket.composite-metadata.v0", dataMime = "application/json"
            // The authorization entry uses the full type name, not the well-known type code.
            let authMime = "message/x.rsocket.authentication.bearer.v0"
            var entry = Data([UInt8(authMime.utf8.count - 1)]) + Data(authMime.utf8)
            entry += Self.u24(token.utf8.count) + Data(token.utf8)

            var frame = Self.header(0, .setup, Self.metadataFlag)
            frame += Self.u16(1) + Self.u16(0) + Self.u32(Self.keepaliveInterval) + Self.u32(Self.lifetime)
            frame += Data([UInt8(metadataMime.utf8.count)]) + Data(metadataMime.utf8)
            frame += Data([UInt8(dataMime.utf8.count)]) + Data(dataMime.utf8)
            return frame + Self.u24(entry.count) + entry
        case .requestResponse(let id, let route, let data):
            return Self.header(id, .requestResponse, Self.metadataFlag) + Self.routing(route) + data
        case .requestFireAndForget(let id, let route, let data):
            return Self.header(id, .requestFireAndForget, Self.metadataFlag) + Self.routing(route) + data
        case .requestStream(let id, let initialRequestN, let route, let data):
            return Self.header(id, .requestStream, Self.metadataFlag) + Self.u32(initialRequestN) + Self.routing(route) + data
        case .requestN(let id, let n):
            return Self.header(id, .requestN, 0) + Self.u32(n)
        case .cancel(let id):
            return Self.header(id, .cancel, 0)
        case .keepalive(let respond):
            return Self.header(0, .keepalive, respond ? Self.respondFlag : 0) + Data(count: 8)
        case .payload(let id, let flags, let data):
            return Self.header(id, .payload, flags.rawValue) + data
        case .error(let id, let code, let message):
            return Self.header(id, .error, 0) + Self.u32(code) + Data(message.utf8)
        }
    }

    // MARK: Parsing (server → client)

    /// `nil`: a frame of unknown type or a truncated one; per the contract it is skipped, the connection lives on.
    static func decode(_ raw: Data) -> Frame? {
        let bytes = [UInt8](raw)
        guard bytes.count >= 6 else { return nil }
        let streamID = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let word = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        let flags = word & 0x3FF

        switch FrameType(rawValue: UInt8(word >> 10)) {
        case .keepalive:
            return .keepalive(respond: flags & respondFlag != 0)
        case .payload:
            var offset = 6
            if flags & metadataFlag != 0 {
                guard bytes.count >= offset + 3 else { return nil }
                let length = Int(bytes[offset]) << 16 | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2])
                guard bytes.count >= offset + 3 + length else { return nil }
                offset += 3 + length
            }
            let payloadFlags = PayloadFlags(rawValue: flags).intersection([.follows, .complete, .next])
            return .payload(streamID: streamID, flags: payloadFlags, data: Data(bytes[offset...]))
        case .error:
            guard bytes.count >= 10 else { return nil }
            let code = bytes[6..<10].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return .error(streamID: streamID, code: code, message: String(decoding: bytes[10...], as: UTF8.self))
        default:
            return nil
        }
    }

    // MARK: Bytes

    private static func header(_ streamID: UInt32, _ type: FrameType, _ flags: UInt16) -> Data {
        u32(streamID) + u16(UInt16(type.rawValue) << 10 | flags)
    }

    /// Composite metadata with a single routing entry. The type is written as a well-known type code: `0x80 | 0x7E`.
    private static func routing(_ route: String) -> Data {
        let tag = Data([UInt8(route.utf8.count)]) + Data(route.utf8)
        let entry = Data([0xFE]) + u24(tag.count) + tag
        return u24(entry.count) + entry
    }

    private static func u16(_ value: UInt16) -> Data { Data([UInt8(value >> 8), UInt8(value & 0xFF)]) }

    private static func u24(_ value: Int) -> Data {
        Data([UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    private static func u32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }
}
