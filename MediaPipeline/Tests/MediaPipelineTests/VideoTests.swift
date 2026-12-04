import CoreMedia
import CoreVideo
import VideoToolbox
import XCTest
@testable import MediaPipeline

final class VideoTests: XCTestCase {
    func testNativeH264DecodeAndResolutionChange() throws {
        try roundTrip(codec: .h264)
    }

    func testNativeHEVCDecodeAndResolutionChange() throws {
        try roundTrip(codec: .h265)
    }

    func testFrameBeforeConfigurationAndBadPTSFail() throws {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) else {
            throw XCTSkip("No hardware H.264 decoder on this host")
        }
        let decoder = try VideoToolboxDecoder(codec: .h264, onFrame: { _ in XCTFail("unexpected frame") },
                                              onError: { XCTFail("\($0)") })
        XCTAssertThrowsError(try decoder.decode(annexB: annexB([Data([0x65, 1])]), presentationTimeMicroseconds: 1))
        XCTAssertThrowsError(try decoder.decode(annexB: annexB([Data([0x65, 1])]), presentationTimeMicroseconds: -1))
        XCTAssertThrowsError(try decoder.configure(annexB: annexB([Data([0x67, 1]), Data([0x68, 1])])))
    }

    @MainActor
    func testRendererCompilesShaderAndDoesNotRedrawWhileIdle() async throws {
        let renderer = try MetalVideoRenderer(onError: { XCTFail("\($0)") })
        XCTAssertTrue(renderer.view.isPaused)
        XCTAssertTrue(renderer.view.enableSetNeedsDisplay)
        XCTAssertFalse(renderer.view.needsDisplay)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(renderer.submittedFrameCount, 0)
        XCTAssertEqual(renderer.renderedFrameCount, 0)
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 128, 96, kCVPixelFormatType_32BGRA,
                                           nil, &pixelBuffer), kCVReturnSuccess)
        let frame = DecodedVideoFrame(pixelBuffer: try XCTUnwrap(pixelBuffer), presentationTime: .zero)
        XCTAssertThrowsError(try renderer.submit(frame))
    }

    @MainActor
    func testRendererRequiresExplicitUntaggedColorAndRejectsHDR() throws {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 128, 96,
                                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           attributes as CFDictionary, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        let frame = DecodedVideoFrame(pixelBuffer: buffer, presentationTime: .zero)
        let renderer = try MetalVideoRenderer(onError: { XCTFail("\($0)") })
        XCTAssertThrowsError(try renderer.submit(frame))
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        XCTAssertThrowsError(try renderer.submit(frame))
    }

    @MainActor
    func testRendererBindsNV12AndKeepsSubmittedFrameIdle() async throws {
        let renderer = try MetalVideoRenderer(untaggedColorMatrix: .bt709, onError: { XCTFail("\($0)") })
        renderer.view.frame = CGRect(x: 0, y: 0, width: 128, height: 96)
        renderer.view.drawableSize = CGSize(width: 128, height: 96)
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 128, 96,
                                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           attributes as CFDictionary, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        for plane in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), 128,
                   CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        XCTAssertEqual(CVPixelBufferUnlockBaseAddress(buffer, []), kCVReturnSuccess)
        // Submits do not draw synchronously; they are coalesced into one display-cycle draw.
        try renderer.submit(DecodedVideoFrame(pixelBuffer: buffer, presentationTime: .zero))
        try renderer.submit(DecodedVideoFrame(pixelBuffer: buffer, presentationTime: CMTime(value: 1, timescale: 60)))
        XCTAssertEqual(renderer.submittedFrameCount, 2)
        XCTAssertEqual(renderer.renderedFrameCount, 0)
        renderer.view.draw()
        XCTAssertEqual(renderer.renderedFrameCount, 1)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(renderer.submittedFrameCount, 2)
        XCTAssertEqual(renderer.renderedFrameCount, 1)
        try renderer.submit(DecodedVideoFrame(pixelBuffer: buffer, presentationTime: CMTime(value: 2, timescale: 60)))
        renderer.clear()
        renderer.view.draw()
        XCTAssertEqual(renderer.submittedFrameCount, 3)
        XCTAssertEqual(renderer.renderedFrameCount, 1)
    }

    private func roundTrip(codec: VideoCodec) throws {
        let type = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        guard VTIsHardwareDecodeSupported(type) else {
            throw XCTSkip("No hardware \(codec.rawValue) decoder on this host")
        }
        let first = try encodedFrame(codec: type, width: 128, height: 96)
        let second = try encodedFrame(codec: type, width: 96, height: 128)
        let firstDecoded = expectation(description: "first native \(codec.rawValue) frame")
        let secondDecoded = expectation(description: "resolution changed native \(codec.rawValue) frame")
        let decoder = try VideoToolboxDecoder(codec: codec, onFrame: { frame in
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame.pixelBuffer), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer))
            XCTAssertEqual(CVPixelBufferGetPlaneCount(frame.pixelBuffer), 2)
            switch frame.presentationTime.value {
            case 10_000:
                XCTAssertEqual(CVPixelBufferGetWidth(frame.pixelBuffer), 128)
                XCTAssertEqual(CVPixelBufferGetHeight(frame.pixelBuffer), 96)
                firstDecoded.fulfill()
            case 20_000:
                XCTAssertEqual(CVPixelBufferGetWidth(frame.pixelBuffer), 96)
                XCTAssertEqual(CVPixelBufferGetHeight(frame.pixelBuffer), 128)
                secondDecoded.fulfill()
            default: XCTFail("Unexpected video PTS \(frame.presentationTime)")
            }
        }, onError: { XCTFail("Native decoder error: \($0)") })
        try decoder.configure(annexB: first.configuration)
        try decoder.decode(annexB: first.frame, presentationTimeMicroseconds: 10_000)
        wait(for: [firstDecoded], timeout: 5)
        // Also exercise parameter sets arriving in-band with the new-resolution keyframe.
        try decoder.decode(annexB: second.configuration + second.frame, presentationTimeMicroseconds: 20_000)
        wait(for: [secondDecoded], timeout: 5)
        decoder.reset()
        XCTAssertThrowsError(try decoder.decode(annexB: second.frame, presentationTimeMicroseconds: 30_000))
    }
}

private final class EncodedSample {
    private let lock = NSLock()
    private var value: CMSampleBuffer?
    private var error: OSStatus = noErr

    func store(_ sample: CMSampleBuffer?, status: OSStatus) {
        lock.lock()
        defer { lock.unlock() }
        value = sample
        error = status
    }

    func result() throws -> CMSampleBuffer {
        lock.lock()
        defer { lock.unlock() }
        guard error == noErr else { throw MediaPipelineError.operationFailed("test encoder callback", error) }
        return try XCTUnwrap(value)
    }
}

private func encodedFrame(codec: CMVideoCodecType, width: Int32, height: Int32) throws -> (configuration: Data, frame: Data) {
    let output = EncodedSample()
    var session: VTCompressionSession?
    let specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
    let status = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault, width: width, height: height, codecType: codec,
        encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
        outputCallback: { context, _, status, _, sample in
            guard let context else { return }
            Unmanaged<EncodedSample>.fromOpaque(context).takeUnretainedValue().store(sample, status: status)
        }, refcon: Unmanaged.passUnretained(output).toOpaque(), compressionSessionOut: &session)
    guard status == noErr, let session else {
        throw XCTSkip("Hardware fixture encoder unavailable: \(status)")
    }
    defer { VTCompressionSessionInvalidate(session) }
    XCTAssertEqual(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue), noErr)
    XCTAssertEqual(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse), noErr)
    var pixelBuffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
    XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height), kCVPixelFormatType_32BGRA,
                                      attributes, &pixelBuffer), kCVReturnSuccess)
    let buffer = try XCTUnwrap(pixelBuffer)
    XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
    memset(CVPixelBufferGetBaseAddress(buffer), 128, CVPixelBufferGetDataSize(buffer))
    XCTAssertEqual(CVPixelBufferUnlockBaseAddress(buffer, []), kCVReturnSuccess)
    XCTAssertEqual(VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: .zero,
                                                  duration: CMTime(value: 1, timescale: 60), frameProperties: nil,
                                                  sourceFrameRefcon: nil, infoFlagsOut: nil), noErr)
    XCTAssertEqual(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), noErr)
    let sample = try output.result()
    let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
    var units: [Data] = []
    var count = 0
    var pointer: UnsafePointer<UInt8>?
    var size = 0
    var headerLength: Int32 = 0
    func parameter(_ index: Int) -> OSStatus {
        if codec == kCMVideoCodecType_H264 {
            return CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
        }
        return CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
    }
    XCTAssertEqual(parameter(0), noErr)
    for index in 0..<count {
        XCTAssertEqual(parameter(index), noErr)
        units.append(Data(bytes: try XCTUnwrap(pointer), count: size))
    }
    XCTAssertEqual(headerLength, 4)
    let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
    var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
    XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes), noErr)
    var offset = 0
    var media: [Data] = []
    while offset < bytes.count {
        guard bytes.count - offset >= 4 else { throw MediaPipelineError.invalidData("test encoder truncated length") }
        let length = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        guard length > 0, length <= bytes.count - offset else { throw MediaPipelineError.invalidData("test encoder truncated NAL") }
        media.append(Data(bytes[offset..<(offset + length)]))
        offset += length
    }
    return (annexB(units), annexB(media))
}
