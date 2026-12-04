import AVFoundation
import AudioToolbox

public enum AudioCodec: String {
    case raw
    case opus
}

public struct OpusHeader: Equatable {
    public let preSkip: UInt16
    public let outputGain: Int16

    public init(data: Data) throws {
        let bytes = Array(data)
        guard bytes.count == 19, Array(bytes[0..<8]) == Array("OpusHead".utf8),
              bytes[8] == 1, bytes[9] == 2, bytes[18] == 0 else {
            throw MediaPipelineError.unsupported("OpusHead must be version 1, stereo, mapping family 0")
        }
        preSkip = UInt16(bytes[10]) | UInt16(bytes[11]) << 8
        outputGain = Int16(bitPattern: UInt16(bytes[16]) | UInt16(bytes[17]) << 8)
        guard outputGain == 0 else {
            throw MediaPipelineError.unsupported("nonzero Opus output gain")
        }
    }
}

/// Converts individual scrcpy packets to planar float32 PCM without opening an audio device.
public final class AudioPacketDecoder {
    public let codec: AudioCodec
    public let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var compressedFormat: AVAudioFormat?
    private var configured = false
    private var preSkipRemaining = 0

    public init(codec: AudioCodec) throws {
        self.codec = codec
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw MediaPipelineError.unavailable("48 kHz stereo output format")
        }
        outputFormat = format
        if codec == .raw {
            configured = true
        } else {
            guard let input = AVAudioFormat(settings: [
                AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2
            ]), let converter = AVAudioConverter(from: input, to: format) else {
                throw MediaPipelineError.unsupported("native macOS Opus decoder; explicitly negotiate raw audio")
            }
            converter.primeMethod = .none
            compressedFormat = input
            self.converter = converter
        }
    }

    public func configure(_ data: Data) throws {
        guard codec == .opus else {
            throw MediaPipelineError.invalidData("raw audio has no configuration packet")
        }
        let header = try OpusHeader(data: data)
        converter?.reset()
        // The native raw-packet Opus converter does not consume an Ogg OpusHead cookie.
        // Apply pre-skip ourselves, accounting for the converter's own initial trim.
        preSkipRemaining = Int(header.preSkip)
        configured = true
    }

    public func reset() {
        converter?.reset()
        preSkipRemaining = 0
        configured = codec == .raw
    }

    public func decode(_ data: Data) throws -> AVAudioPCMBuffer {
        guard configured else { throw MediaPipelineError.invalidData("Opus packet before OpusHead") }
        guard !data.isEmpty else { throw MediaPipelineError.invalidData("empty audio packet") }
        if codec == .raw { return try decodePCM(data) }
        guard let converter, let compressedFormat else {
            throw MediaPipelineError.unavailable("Opus converter")
        }
        guard data.count <= 65_536 else { throw MediaPipelineError.invalidData("oversized Opus packet") }
        let frames = try Self.opusFrameCount(data)
        let input = AVAudioCompressedBuffer(format: compressedFormat, packetCapacity: 1, maximumPacketSize: data.count)
        data.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        input.byteLength = UInt32(data.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: UInt32(frames), mDataByteSize: UInt32(data.count))
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frames)) else {
            throw MediaPipelineError.unavailable("Opus PCM buffer")
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard status != .error else { throw MediaPipelineError.unavailable("native Opus conversion failed") }
        guard Int(output.frameLength) <= frames else {
            throw MediaPipelineError.invalidData("Opus decoder exceeded the packet sample count")
        }
        if preSkipRemaining > 0 {
            preSkipRemaining = max(0, preSkipRemaining - (frames - Int(output.frameLength)))
            let skip = min(preSkipRemaining, Int(output.frameLength))
            preSkipRemaining -= skip
            let remaining = Int(output.frameLength) - skip
            if let channels = output.floatChannelData, remaining > 0 {
                for channel in 0..<2 {
                    memmove(channels[channel], channels[channel] + skip, remaining * MemoryLayout<Float>.size)
                }
            }
            output.frameLength = AVAudioFrameCount(remaining)
        }
        return output
    }

    private func decodePCM(_ data: Data) throws -> AVAudioPCMBuffer {
        guard data.count % 4 == 0, data.count / 4 <= 48_000 else {
            throw MediaPipelineError.invalidData("raw audio must be signed 16-bit little-endian stereo, at most 1 second")
        }
        let frames = data.count / 4
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channels = output.floatChannelData else {
            throw MediaPipelineError.unavailable("raw PCM buffer")
        }
        let bytes = Array(data)
        for frame in 0..<frames {
            for channel in 0..<2 {
                let offset = frame * 4 + channel * 2
                let value = Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8)
                channels[channel][frame] = Float(value) / 32768
            }
        }
        output.frameLength = AVAudioFrameCount(frames)
        return output
    }

    static func opusFrameCount(_ data: Data) throws -> Int {
        let bytes = Array(data)
        guard !bytes.isEmpty else { throw MediaPipelineError.invalidData("empty Opus packet") }
        let toc = bytes[0]
        let config = Int(toc >> 3)
        let perFrame: Int
        if config >= 16 { perFrame = 120 << (config & 3) }
        else if config >= 12 { perFrame = 480 << (config & 1) }
        else { perFrame = [480, 960, 1920, 2880][config & 3] }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default:
            guard bytes.count >= 2 else { throw MediaPipelineError.invalidData("truncated Opus frame count") }
            count = Int(bytes[1] & 0x3f)
        }
        guard count > 0, count * perFrame <= 5760 else {
            throw MediaPipelineError.invalidData("Opus packet exceeds 120 ms or contains no frames")
        }
        return count * perFrame
    }
}
