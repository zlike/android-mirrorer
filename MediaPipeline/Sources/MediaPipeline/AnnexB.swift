import Foundation

public enum VideoCodec: String {
    case h264
    case h265
}

public enum AnnexB {
    /// Returns NAL units without start codes or Annex-B trailing_zero_8bits.
    public static func split(_ data: Data) throws -> [Data] {
        let bytes = Array(data)
        var units: [Data] = []
        var start: Int?
        var zeroCount = 0
        for index in bytes.indices {
            let byte = bytes[index]
            if byte == 1, zeroCount >= 2 {
                let prefixStart = index - zeroCount
                if let start {
                    guard prefixStart > start else {
                        throw MediaPipelineError.invalidData("empty Annex-B NAL unit")
                    }
                    units.append(Data(bytes[start..<prefixStart]))
                } else if bytes[..<prefixStart].contains(where: { $0 != 0 }) {
                    throw MediaPipelineError.invalidData("bytes before Annex-B start code")
                }
                start = index + 1
            }
            zeroCount = byte == 0 ? zeroCount + 1 : 0
        }
        guard let start, bytes.count - zeroCount > start else {
            throw MediaPipelineError.invalidData("missing or empty Annex-B NAL unit")
        }
        units.append(Data(bytes[start..<(bytes.count - zeroCount)]))
        return units
    }

    public static func lengthPrefixed(_ units: [Data]) throws -> Data {
        guard !units.isEmpty else { throw MediaPipelineError.invalidData("empty access unit") }
        var result = Data()
        for unit in units {
            guard !unit.isEmpty, unit.count <= Int(UInt32.max) else {
                throw MediaPipelineError.invalidData("invalid NAL unit length")
            }
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
            result.append(unit)
        }
        return result
    }

    static func type(of unit: Data, codec: VideoCodec) throws -> UInt8 {
        guard let first = unit.first, first & 0x80 == 0 else {
            throw MediaPipelineError.invalidData("invalid NAL unit header")
        }
        switch codec {
        case .h264: return first & 0x1f
        case .h265:
            guard unit.count >= 2, unit[unit.startIndex + 1] & 7 != 0 else {
                throw MediaPipelineError.invalidData("invalid HEVC NAL unit header")
            }
            return (first >> 1) & 0x3f
        }
    }
}

public struct VideoParameterSets: Equatable {
    public let codec: VideoCodec
    public let vps: [Data]
    public let sps: [Data]
    public let pps: [Data]

    public init(annexB: Data, codec: VideoCodec) throws {
        try self.init(units: AnnexB.split(annexB), codec: codec)
    }

    init(units: [Data], codec: VideoCodec) throws {
        self.codec = codec
        var vps: [Data] = []
        var sps: [Data] = []
        var pps: [Data] = []
        for unit in units {
            switch (codec, try AnnexB.type(of: unit, codec: codec)) {
            case (.h264, 7), (.h265, 33): sps.append(unit)
            case (.h264, 8), (.h265, 34): pps.append(unit)
            case (.h265, 32): vps.append(unit)
            default: break
            }
        }
        guard !sps.isEmpty, !pps.isEmpty, codec != .h265 || !vps.isEmpty else {
            throw MediaPipelineError.invalidData("missing \(codec.rawValue) parameter sets")
        }
        self.vps = vps
        self.sps = sps
        self.pps = pps
    }

    var all: [Data] { vps + sps + pps }
}
