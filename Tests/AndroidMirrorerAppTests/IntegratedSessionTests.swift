import ADBKit
import Foundation
import InputMapper
import MediaPipeline
import ScrcpyCore
import Testing
@testable import AndroidMirrorerApp

private let serverURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("ScrcpyCore/Resources/scrcpy-server.jar")

private actor CommandRecorder {
    private(set) var commands: [[String]] = []
    func record(_ command: ADBCommand) { commands.append(command.arguments) }
}

private struct FixtureRunner: ADBCommandRunning {
    let recorder: CommandRecorder

    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await recorder.record(command)
                if command.arguments.contains("tcp:0") {
                    continuation.yield(Data("2345\n".utf8))
                }
                continuation.finish()
            }
        }
    }

    func launch(_ command: ADBCommand) async throws -> any ADBRunningProcess {
        await recorder.record(command)
        return FixtureProcess()
    }
}

private struct FixtureProcess: ADBRunningProcess {
    var output: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    func wait() async throws {}
    func stopAndWait() async throws {}
}

private actor FixtureSocket: ScrcpySocket {
    var input: Data
    private(set) var sent: [Data] = []
    private(set) var closed = false

    init(_ input: Data = Data()) { self.input = input }

    func receive(maximum: Int) async throws -> Data {
        let chunk = Data(input.prefix(maximum))
        input.removeFirst(chunk.count)
        return chunk
    }
    func send(_ data: Data) async throws { sent.append(data) }
    func close() async { closed = true }
}

private actor FixtureSocketFactory: ScrcpySocketFactory {
    private var sockets: [FixtureSocket]
    init(_ sockets: [FixtureSocket]) { self.sockets = sockets }
    func connect(port: UInt16) async throws -> any ScrcpySocket {
        guard port == 2345, !sockets.isEmpty else { throw ADBError.invalidInput("Unexpected socket") }
        return sockets.removeFirst()
    }
}

@MainActor @Test(.enabled(if: FileManager.default.fileExists(atPath: serverURL.path),
               "Run ScrcpyCore/fetch-server.sh to exercise the integrated session"))
func sessionBridgesADBPacketsAudioAndInputWithoutADevice() async throws {
    let recorder = CommandRecorder()
    let client = try ADBClient(
        executable: URL(fileURLWithPath: "/usr/bin/true"),
        runner: FixtureRunner(recorder: recorder)
    )
    var videoData = Data([0])
    videoData.append(Data("Fixture".utf8))
    videoData.append(Data(repeating: 0, count: 57))
    videoData.append(contentsOf: [0x68, 0x32, 0x36, 0x34, 0, 0, 0, 100, 0, 0, 0, 200])
    let audioData = Data([
        0, 0x72, 0x61, 0x77,
        0, 0, 0, 0, 0, 0, 0, 42,
        0, 0, 0, 4,
        0xff, 0x7f, 0, 0x80
    ])
    let video = FixtureSocket(videoData)
    let audio = FixtureSocket(audioData)
    let control = FixtureSocket()
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "fixture-hardware" })
    let devices = try DeviceTrackParser.parseSnapshot("fixture device\nother device\n")
    model.updateDevices(devices)
    #expect(model.selectedDeviceSerial == nil)
    model.enrollDevice("fixture")
    for _ in 0..<100 { await Task.yield() }
    let selected = try #require(model.selectedDeviceSerial)
    #expect(model.isEligible(selected))
    #expect(!model.isEligible("other"))
    let session = ScrcpySession(
        adb: ScrcpyADBAdapter(client: client, serial: selected),
        sockets: FixtureSocketFactory([video, audio, control]),
        serverURL: serverURL, scid: 42
    )
    var configuration = ScrcpyConfiguration()
    configuration.profile = try ScrcpyProfile(videoBitRate: 1_000_000, maxFPS: 60, videoCodec: .h264, audioCodec: .raw)
    let streams = try await session.start(configuration: configuration)
    #expect(streams.deviceName == "Fixture")
    let header = try await streams.video.readVideoHeader()
    #expect(header.codec == .h264)
    #expect(header.width == 100 && header.height == 200)
    #expect(try await streams.audio.readAudioCodec() == .raw)
    let packet = try await streams.audio.readPacket()
    #expect(packet.ptsMicroseconds == 42)
    let pcm = try AudioPacketDecoder(codec: .raw).decode(packet.payload)
    let samples = try #require(pcm.floatChannelData)
    #expect(pcm.frameLength == 1)
    #expect(samples[0][0] > 0.99 && samples[1][0] == -1)
    let controlMessage = try ControlAdapter.encode(QuickAction.home.messages[0])
    try await streams.control.send(controlMessage)
    #expect(await control.sent == [controlMessage])
    try await session.stop()
    let videoClosed = await video.closed
    let audioClosed = await audio.closed
    let controlClosed = await control.closed
    #expect(videoClosed && audioClosed && controlClosed)
    let commands = await recorder.commands
    #expect(commands.contains { $0.contains("tcp:0") })
    #expect(commands.contains { $0.last?.contains("'/system/bin/env' 'CLASSPATH=") == true })
    #expect(commands.contains { $0.contains("--remove") && $0.contains("tcp:2345") })
    #expect(commands.contains { $0.last?.contains("'rm' '-f' '--'") == true })
    #expect(commands.filter { $0.contains("-s") }.allSatisfy { $0.contains("fixture") && !$0.contains("other") })
    model.updateDevices([devices[1]])
    #expect(model.selectedDeviceSerial == nil)
    #expect(!model.isEligible("other"))
}

@MainActor @Test func profileFrameRateIsCappedAtDisplayRefresh() throws {
    let crisp = ScrcpyProfile.wifiCrisp
    #expect(StreamCoordinator.displayLimitedProfile(crisp, screenFPS: 60).maxFPS == 60)
    #expect(StreamCoordinator.displayLimitedProfile(crisp, screenFPS: 120).maxFPS == 120)
    #expect(StreamCoordinator.displayLimitedProfile(crisp, screenFPS: nil).maxFPS == 60)
    let limited = StreamCoordinator.displayLimitedProfile(crisp, screenFPS: 60)
    #expect(limited.videoCodecOptions == crisp.videoCodecOptions && limited.videoBitRate == crisp.videoBitRate)
}

@Test func queueDelayIsMeasuredAgainstTheFastestObservedPacket() {
    var estimator = StreamCoordinator.QueueDelayEstimator()
    #expect(estimator.excessMilliseconds(ptsMicroseconds: 0, arrivalMicroseconds: 5_050_000) == 0)
    #expect(estimator.excessMilliseconds(ptsMicroseconds: 20_000, arrivalMicroseconds: 5_250_000) == 180)
    #expect(estimator.excessMilliseconds(ptsMicroseconds: 40_000, arrivalMicroseconds: 5_060_000) == 0)
    #expect(estimator.excessMilliseconds(ptsMicroseconds: 60_000, arrivalMicroseconds: 5_120_000) == 40)
}
