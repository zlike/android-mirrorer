import AVFoundation
import XCTest
@testable import MediaPipeline

final class AudioTests: XCTestCase {
    func testRawIsSignedLittleEndianInterleavedStereo() throws {
        let decoder = try AudioPacketDecoder(codec: .raw)
        let buffer = try decoder.decode(Data([0, 0x80, 0xff, 0x7f, 0, 0x40, 0, 0xc0]))
        XCTAssertEqual(buffer.frameLength, 2)
        XCTAssertEqual(buffer.floatChannelData![0][0], -1)
        XCTAssertEqual(buffer.floatChannelData![1][0], Float(32767) / 32768)
        XCTAssertEqual(buffer.floatChannelData![0][1], 0.5)
        XCTAssertEqual(buffer.floatChannelData![1][1], -0.5)
        XCTAssertThrowsError(try decoder.decode(Data([0, 1])))
        XCTAssertThrowsError(try decoder.decode(Data()))
        XCTAssertThrowsError(try decoder.configure(Data()))
    }

    func testOpusHeadValidation() throws {
        let header = try OpusHeader(data: opusHead(preSkip: 312))
        XCTAssertEqual(header.preSkip, 312)
        XCTAssertThrowsError(try OpusHeader(data: Data("AOPUSHDR".utf8)))
        var mono = opusHead()
        mono[9] = 1
        XCTAssertThrowsError(try OpusHeader(data: mono))
        var gain = opusHead()
        gain[16] = 1
        XCTAssertThrowsError(try OpusHeader(data: gain))
    }

    func testNativeOpusDecodesRawPacketAndAppliesPreSkip() throws {
        let decoder = try AudioPacketDecoder(codec: .opus)
        let silence = Data([0xfc, 0xff, 0xfe])
        XCTAssertThrowsError(try decoder.decode(silence))
        try decoder.configure(opusHead(preSkip: 312))
        let first = try decoder.decode(silence)
        XCTAssertEqual(first.frameLength, 960 - 312)
        let second = try decoder.decode(silence)
        XCTAssertEqual(second.frameLength, 960)
        for channel in 0..<2 {
            for index in 0..<Int(second.frameLength) {
                XCTAssertTrue(second.floatChannelData![channel][index].isFinite)
            }
        }
        decoder.reset()
        XCTAssertThrowsError(try decoder.decode(silence))
    }

    func testOpusPacketDurationsAndBounds() throws {
        XCTAssertEqual(try AudioPacketDecoder.opusFrameCount(Data([0x80])), 120)
        XCTAssertEqual(try AudioPacketDecoder.opusFrameCount(Data([0xfc])), 960)
        XCTAssertEqual(try AudioPacketDecoder.opusFrameCount(Data([0x18])), 2880)
        XCTAssertEqual(try AudioPacketDecoder.opusFrameCount(Data([0x83, 48])), 5760)
        XCTAssertThrowsError(try AudioPacketDecoder.opusFrameCount(Data([0x83, 49])))
        XCTAssertThrowsError(try AudioPacketDecoder.opusFrameCount(Data([0x83, 0])))
        XCTAssertThrowsError(try AudioPacketDecoder.opusFrameCount(Data([0x83])))
        XCTAssertThrowsError(try AudioPacketDecoder.opusFrameCount(Data()))
    }

    func testOpusPreSkipCanConsumeSeveralPackets() throws {
        let decoder = try AudioPacketDecoder(codec: .opus)
        try decoder.configure(opusHead(preSkip: 2000))
        let silence = Data([0xfc, 0xff, 0xfe])
        XCTAssertEqual(try decoder.decode(silence).frameLength, 0)
        XCTAssertEqual(try decoder.decode(silence).frameLength, 0)
        XCTAssertEqual(try decoder.decode(silence).frameLength, 880)
    }

    func testJitterTargetAdaptsAndDriftIsBounded() {
        var policy = AudioJitterPolicy()
        for index in 0..<100 {
            policy.observe(ptsMicroseconds: Int64(index * 20_000), arrival: Double(index) * 0.020)
        }
        XCTAssertEqual(policy.targetDuration, 0.030, accuracy: 0.00001)
        policy.observe(ptsMicroseconds: 2_000_000, arrival: 2.150)
        XCTAssertGreaterThan(policy.targetDuration, 0.030)
        XCTAssertLessThanOrEqual(policy.targetDuration, 0.200)
    }

    func testIdealArrivalTrimsOnlyBeyondTargetPlusHeadroom() {
        let policy = AudioJitterPolicy()
        // 30 ms target (1440 frames) + 100 ms headroom.
        XCTAssertFalse(policy.shouldTrim(queuedFrames: 5280, incomingFrames: 960))
        XCTAssertTrue(policy.shouldTrim(queuedFrames: 5281, incomingFrames: 960))
    }

    func testOversizedPlaybackPacketFailsRatherThanDroppingForeverAtStartup() {
        let policy = AudioJitterPolicy()
        XCTAssertNoThrow(try policy.validatePacket(frameCount: 5760)) // Maximum 120 ms Opus packet.
        XCTAssertThrowsError(try policy.validatePacket(frameCount: 9600)) // 200 ms raw packet.
        XCTAssertThrowsError(try policy.validatePacket(frameCount: 48_000)) // Decoder's one-second PCM bound.
    }

    func testBurstyWiFiArrivalRaisesTargetSoBurstsDoNotTrim() {
        for burstDuration in [0.100, 0.200] {
            var policy = AudioJitterPolicy()
            var queued = 0.0
            var lastArrival = 0.0
            var playing = false
            var trims = 0
            for index in 0..<500 {
                let arrival = Double((index / Int(burstDuration / 0.020)) + 1) * burstDuration
                if playing { queued = max(0, queued - (arrival - lastArrival)) }
                lastArrival = arrival
                policy.observe(ptsMicroseconds: Int64(index * 20_000), arrival: arrival)
                if policy.shouldTrim(queuedFrames: Int(queued * 48_000), incomingFrames: 960) {
                    trims += 1
                } else {
                    queued += 0.020
                }
                if !playing, queued >= policy.targetDuration { playing = true }
            }
            XCTAssertGreaterThanOrEqual(policy.targetDuration, 0.100)
            XCTAssertLessThanOrEqual(trims, 2, "burst duration \(burstDuration)")
        }
    }

    func testQueueLimitAtMaximumJitterAllows400MillisecondsNot200() {
        var policy = AudioJitterPolicy()
        policy.observe(ptsMicroseconds: 0, arrival: 0)
        policy.observe(ptsMicroseconds: 20_000, arrival: 1)
        XCTAssertEqual(policy.targetDuration, 0.200, accuracy: 0.00001)
        XCTAssertFalse(policy.shouldTrim(queuedFrames: 18_240, incomingFrames: 960))
        XCTAssertTrue(policy.shouldTrim(queuedFrames: 18_241, incomingFrames: 960))
    }
}

func opusHead(preSkip: UInt16 = 0) -> Data {
    Data(Array("OpusHead".utf8) + [1, 2, UInt8(preSkip & 0xff), UInt8(preSkip >> 8),
                                 0x80, 0xbb, 0, 0, 0, 0, 0])
}
