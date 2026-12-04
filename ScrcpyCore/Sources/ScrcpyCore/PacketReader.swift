import Foundation

public enum ScrcpyProtocolError: Error, Equatable {
    case unexpectedEOF
    case invalidDummyByte
    case invalidDeviceName
    case invalidCodec(UInt32)
    case streamDisabled
    case streamError
    case invalidPacketSize(UInt32)
    case invalidControlValue
    case concurrentRead
}

public enum ScrcpyCodec: UInt32, Sendable {
    case h264 = 0x68323634, h265 = 0x68323635, av1 = 0x00617631
    case opus = 0x6f707573, aac = 0x00616163, flac = 0x666c6163, raw = 0x00726177
}

public struct VideoHeader: Equatable, Sendable {
    public let codec: ScrcpyCodec
    public let width: UInt32
    public let height: UInt32
}

public struct ScrcpyPacket: Equatable, Sendable {
    public let payload: Data
    public let ptsMicroseconds: UInt64?
    public let isKeyFrame: Bool
    public var isConfiguration: Bool { ptsMicroseconds == nil }
}

/// Implementations must be safe to share across tasks. Do not attach more than
/// one PacketReader to a socket or read it outside that reader.
public protocol ScrcpySocket: AnyObject, Sendable {
    /// Return up to `maximum` bytes; empty data indicates EOF.
    func receive(maximum: Int) async throws -> Data
    func send(_ data: Data) async throws
    func close() async
}

public actor PacketReader {
    private let socket: any ScrcpySocket
    private let maximumPacketSize: UInt32
    private var reading = false

    public init(socket: any ScrcpySocket, maximumPacketSize: UInt32 = 16 * 1024 * 1024) {
        self.socket = socket
        self.maximumPacketSize = maximumPacketSize
    }

    public func readExactly(_ count: Int) async throws -> Data {
        try beginRead()
        defer { reading = false }
        return try await readBytes(count)
    }

    private func beginRead() throws {
        guard !reading else { throw ScrcpyProtocolError.concurrentRead }
        reading = true
    }

    private func readBytes(_ count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            let chunk = try await socket.receive(maximum: count - result.count)
            guard !chunk.isEmpty, chunk.count <= count - result.count else {
                throw ScrcpyProtocolError.unexpectedEOF
            }
            result.append(chunk)
        }
        return result
    }

    public func readDummyByte() async throws {
        try beginRead()
        defer { reading = false }
        guard try await readBytes(1) == Data([0]) else { throw ScrcpyProtocolError.invalidDummyByte }
    }

    public func readDeviceName() async throws -> String {
        try beginRead()
        defer { reading = false }
        let bytes = try await readBytes(64)
        guard let name = String(data: Data(bytes.prefix { $0 != 0 }), encoding: .utf8) else {
            throw ScrcpyProtocolError.invalidDeviceName
        }
        return name
    }

    private func readCodec() async throws -> ScrcpyCodec {
        let raw = (try await readBytes(4)).integer()
        if raw == 0 { throw ScrcpyProtocolError.streamDisabled }
        if raw == 1 { throw ScrcpyProtocolError.streamError }
        guard let codec = ScrcpyCodec(rawValue: UInt32(raw)) else {
            throw ScrcpyProtocolError.invalidCodec(UInt32(raw))
        }
        return codec
    }

    public func readVideoHeader() async throws -> VideoHeader {
        try beginRead()
        defer { reading = false }
        let codec = try await readCodec()
        guard [.h264, .h265, .av1].contains(codec) else {
            throw ScrcpyProtocolError.invalidCodec(codec.rawValue)
        }
        let size = try await readBytes(8)
        return VideoHeader(codec: codec, width: UInt32(size.prefix(4).integer()), height: UInt32(size.suffix(4).integer()))
    }

    public func readAudioCodec() async throws -> ScrcpyCodec {
        try beginRead()
        defer { reading = false }
        let codec = try await readCodec()
        guard [.opus, .aac, .flac, .raw].contains(codec) else {
            throw ScrcpyProtocolError.invalidCodec(codec.rawValue)
        }
        return codec
    }

    public func readPacket() async throws -> ScrcpyPacket {
        try beginRead()
        defer { reading = false }
        let header = try await readBytes(12)
        let flags = header.prefix(8).integer()
        let size = UInt32(header.suffix(4).integer())
        guard size > 0, size <= maximumPacketSize else { throw ScrcpyProtocolError.invalidPacketSize(size) }
        let payload = try await readBytes(Int(size))
        return ScrcpyPacket(payload: payload,
                            ptsMicroseconds: flags & (1 << 63) != 0 ? nil : flags & ((1 << 62) - 1),
                            isKeyFrame: flags & (1 << 62) != 0)
    }
}

extension DataProtocol {
    func integer() -> UInt64 { reduce(0) { ($0 << 8) | UInt64($1) } }
}
