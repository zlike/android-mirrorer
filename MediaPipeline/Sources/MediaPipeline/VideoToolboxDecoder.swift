import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Read-only after decoding; consumers must not mutate the pixel buffer or its attachments.
public struct DecodedVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let presentationTime: CMTime

    public init(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        self.pixelBuffer = pixelBuffer
        self.presentationTime = presentationTime
    }
}

/// Call configure/decode/reset on one serial executor. Callbacks run on VideoToolbox's queue.
public final class VideoToolboxDecoder {
    public let codec: VideoCodec
    private let onFrame: (DecodedVideoFrame) -> Void
    private let onError: (Error) -> Void
    private var parameterSets: VideoParameterSets?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    public init(codec: VideoCodec, onFrame: @escaping (DecodedVideoFrame) -> Void,
                onError: @escaping (Error) -> Void) throws {
        self.codec = codec
        self.onFrame = onFrame
        self.onError = onError
        guard VTIsHardwareDecodeSupported(codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC) else {
            throw MediaPipelineError.unsupported("hardware \(codec.rawValue) decoding")
        }
    }

    deinit { invalidateSession() }

    public func reset() {
        invalidateSession()
        parameterSets = nil
        format = nil
    }

    public func configure(annexB: Data) throws {
        try configure(sets: VideoParameterSets(annexB: annexB, codec: codec))
    }

    public func decode(annexB: Data, presentationTimeMicroseconds: Int64) throws {
        guard presentationTimeMicroseconds >= 0 else {
            throw MediaPipelineError.invalidData("negative video PTS")
        }
        let units = try AnnexB.split(annexB)
        let configTypes: Set<UInt8> = codec == .h264 ? [7, 8] : [32, 33, 34]
        var changedTypes: Set<UInt8> = []
        var media: [Data] = []
        var newConfig: [Data] = []
        for unit in units {
            let type = try AnnexB.type(of: unit, codec: codec)
            if configTypes.contains(type) {
                changedTypes.insert(type)
                newConfig.append(unit)
            } else {
                media.append(unit)
            }
        }
        if !newConfig.isEmpty {
            for old in parameterSets?.all ?? [] {
                if !changedTypes.contains(try AnnexB.type(of: old, codec: codec)) {
                    newConfig.append(old)
                }
            }
            try configure(sets: VideoParameterSets(units: newConfig, codec: codec))
        }
        guard !media.isEmpty else { return }
        guard let format, let session else {
            throw MediaPipelineError.invalidData("video frame received before configuration")
        }
        let data = try AnnexB.lengthPrefixed(media)
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: data.count, flags: 0, blockBufferOut: &block), "create video block")
        guard let block else { throw MediaPipelineError.unavailable("video block") }
        try data.withUnsafeBytes { bytes in
            try check(CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block,
                                                   offsetIntoDestination: 0, dataLength: data.count), "copy video packet")
        }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: presentationTimeMicroseconds, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                            formatDescription: format, sampleCount: 1,
                                            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                            sampleBufferOut: &sample), "create video sample")
        guard let sample else { throw MediaPipelineError.unavailable("video sample") }
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                                                    flags: [._EnableAsynchronousDecompression],
                                                    frameRefcon: nil, infoFlagsOut: nil), "decode video")
    }

    private func configure(sets: VideoParameterSets) throws {
        if sets == parameterSets { return }
        var newFormat: CMFormatDescription?
        // NSData owns stable pointers throughout the CoreMedia call.
        let storage = sets.all.map { $0 as NSData }
        let pointers = storage.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = storage.map(\.length)
        let status = pointers.withUnsafeBufferPointer { pointers in
            sizes.withUnsafeBufferPointer { sizes in
                if codec == .h264 {
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: storage.count,
                        parameterSetPointers: pointers.baseAddress!, parameterSetSizes: sizes.baseAddress!,
                        nalUnitHeaderLength: 4, formatDescriptionOut: &newFormat)
                }
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: storage.count,
                    parameterSetPointers: pointers.baseAddress!, parameterSetSizes: sizes.baseAddress!,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &newFormat)
            }
        }
        try check(status, "parse video parameter sets")
        guard let newFormat else { throw MediaPipelineError.unavailable("video format") }
        invalidateSession()
        parameterSets = nil
        format = nil
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { context, _, status, _, image, pts, _ in
                guard let context else { return }
                let decoder = Unmanaged<VideoToolboxDecoder>.fromOpaque(context).takeUnretainedValue()
                guard status == noErr else {
                    decoder.onError(MediaPipelineError.operationFailed("video callback", status))
                    return
                }
                guard let image else {
                    decoder.onError(MediaPipelineError.unavailable("decoded pixel buffer"))
                    return
                }
                decoder.onFrame(DecodedVideoFrame(pixelBuffer: image, presentationTime: pts))
            }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true
        ]
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        var created: VTDecompressionSession?
        try check(VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: newFormat,
                                               decoderSpecification: specification as CFDictionary,
                                               imageBufferAttributes: attributes as CFDictionary,
                                               outputCallback: &callback, decompressionSessionOut: &created), "create hardware decoder")
        guard let created else { throw MediaPipelineError.unavailable("hardware decoder") }
        do {
            try check(VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime,
                                           value: kCFBooleanTrue), "enable realtime decoding")
        } catch {
            VTDecompressionSessionInvalidate(created)
            throw error
        }
        session = created
        parameterSets = sets
        format = newFormat
    }

    private func invalidateSession() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw MediaPipelineError.operationFailed(operation, status) }
    }
}
