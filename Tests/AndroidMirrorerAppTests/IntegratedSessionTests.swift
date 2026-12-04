import ADBKit
import Combine
import Foundation
import InputMapper
import MediaPipeline
import Metal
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
    var stopGate: FixtureGate? = nil

    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await Task.yield()
                guard !Task.isCancelled else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                await recorder.record(command)
                if command.arguments.contains("tcp:0") {
                    continuation.yield(Data("2345\n".utf8))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func launch(_ command: ADBCommand) async throws -> any ADBRunningProcess {
        await recorder.record(command)
        return FixtureProcess(stopGate: stopGate)
    }
}

private actor FixtureGate {
    private(set) var started = false
    private(set) var count = 0
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        started = true
        count += 1
        guard !released else { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func release() {
        released = true
        for continuation in continuations { continuation.resume() }
        continuations.removeAll()
    }
}

private actor HoldingSocket: ScrcpySocket {
    private var input: Data
    private var closed = false
    private var pendingRead: CheckedContinuation<Data, Never>?
    private let firstReadGate: FixtureGate?
    private let checksCancellation: Bool
    private var firstRead = true

    init(_ input: Data = Data(), firstReadGate: FixtureGate? = nil, checksCancellation: Bool = true) {
        self.input = input
        self.firstReadGate = firstReadGate
        self.checksCancellation = checksCancellation
    }

    func receive(maximum: Int) async throws -> Data {
        if firstRead {
            firstRead = false
            await firstReadGate?.wait()
            if checksCancellation { try Task.checkCancellation() }
        }
        if !input.isEmpty {
            let chunk = Data(input.prefix(maximum))
            input.removeFirst(chunk.count)
            return chunk
        }
        if closed { return Data() }
        return await withCheckedContinuation { pendingRead = $0 }
    }

    func send(_ data: Data) async throws {}

    func close() async {
        closed = true
        pendingRead?.resume(returning: Data())
        pendingRead = nil
    }
}

private actor HoldingSocketFactory: ScrcpySocketFactory {
    private var sockets: [HoldingSocket]
    init(_ sockets: [HoldingSocket]) { self.sockets = sockets }
    func connect(port: UInt16) async throws -> any ScrcpySocket {
        guard port == 2345, !sockets.isEmpty else { throw ADBError.invalidInput("Unexpected socket") }
        return sockets.removeFirst()
    }
}

private enum FixtureTimeout: Error { case elapsed }

@MainActor private final class DeferredDisconnects {
    private var actions: [@MainActor () async -> Void] = []
    var count: Int { actions.count }
    func add(_ action: @escaping @MainActor () async -> Void) { actions.append(action) }
    func runNext() async {
        guard !actions.isEmpty else { return }
        await actions.removeFirst()()
    }
}

@MainActor private func waitForFixture(_ condition: () async -> Bool) async throws {
    for _ in 0..<1000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw FixtureTimeout.elapsed
}

@MainActor private func coordinatorFixture(
    defaults: UserDefaults, startupGate: FixtureGate? = nil, stopGate: FixtureGate,
    checksCancellation: Bool = true, disconnects: DeferredDisconnects? = nil
) throws -> (MirrorerViewModel, StreamCoordinator, CommandRecorder, [ADBDevice]) {
    let recorder = CommandRecorder()
    let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                               runner: FixtureRunner(recorder: recorder, stopGate: stopGate))
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" }, client: client)
    model.displayMode = .main
    var videoData = Data([0])
    videoData.append(Data("Fixture".utf8))
    videoData.append(Data(repeating: 0, count: 57))
    videoData.append(contentsOf: [0x68, 0x32, 0x36, 0x34, 0, 0, 0, 100, 0, 0, 0, 200])
    let videoPayload = videoData
    let coordinator = StreamCoordinator(viewModel: model, serverURL: serverURL, sessionFactory: { client, serial, server in
        let sockets = HoldingSocketFactory([
            HoldingSocket(videoPayload, firstReadGate: startupGate, checksCancellation: checksCancellation),
            HoldingSocket(Data([0, 0, 0, 0])),
            HoldingSocket()
        ])
        return ScrcpySession(adb: ScrcpyADBAdapter(client: client, serial: serial),
                             sockets: sockets, serverURL: server, scid: 42)
    }, scheduleDisconnect: { action in
        if let disconnects {
            disconnects.add(action)
        } else {
            Task { await action() }
        }
    })
    model.coordinator = coordinator
    return (model, coordinator, recorder, try DeviceTrackParser.parseSnapshot("fixture device\nother device\n"))
}

private struct FixtureProcess: ADBRunningProcess {
    var stopGate: FixtureGate? = nil
    var output: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    func wait() async throws {}
    func stopAndWait() async throws { await stopGate?.wait() }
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

@MainActor @Test(
    .enabled(if: FileManager.default.fileExists(atPath: serverURL.path) && MTLCreateSystemDefaultDevice() != nil,
             "Requires the pinned scrcpy server and a Metal device"),
    arguments: [false, true]
)
func coordinatorHandlesLossOrReplacementDuringStartup(replace: Bool) async throws {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let startupGate = FixtureGate()
    let stopGate = FixtureGate()
    defer { Task { await startupGate.release(); await stopGate.release() } }
    let (model, coordinator, recorder, devices) = try coordinatorFixture(
        defaults: defaults, startupGate: startupGate, stopGate: stopGate
    )
    model.updateDevices(devices)
    model.enrollDevice("fixture")
    try await waitForFixture { model.isEligible("fixture") }
    coordinator.requestStart()
    try await waitForFixture { await startupGate.started }

    let forgetTask: Task<Void, Never>?
    if replace {
        forgetTask = Task { await model.forgetDevice() }
    } else {
        forgetTask = nil
        model.updateDevices([devices[1]])
    }
    try await waitForFixture { model.isStopping }
    await startupGate.release()
    try await waitForFixture { await stopGate.started }
    model.updateDevices(devices)
    if replace {
        #expect(model.selectedDeviceSerial == nil)
    } else {
        try await waitForFixture { model.isEligible("fixture") }
    }
    await stopGate.release()
    await forgetTask?.value
    try await waitForFixture { !coordinator.hasSession && !model.isStopping }
    #expect(await stopGate.count == 1)
    let commands = await recorder.commands
    #expect(commands.filter { $0.contains("--remove") }.count == 1)
    #expect(commands.filter { $0.contains("-s") }.allSatisfy { $0.contains("fixture") && !$0.contains("other") })
    if replace {
        #expect(!model.hasEnrollment)
        #expect(model.selectedDeviceSerial == nil)
        model.enrollDevice("other")
        try await waitForFixture { model.isEligible("other") }
    } else {
        #expect(model.status == .connectedIdle)
        #expect(model.isEligible("fixture"))
    }
}

@MainActor @Test(
    .enabled(if: FileManager.default.fileExists(atPath: serverURL.path) && MTLCreateSystemDefaultDevice() != nil,
             "Requires the pinned scrcpy server and a Metal device"),
    arguments: [false, true]
)
func coordinatorHandlesLossOrReplacementDuringStreaming(replace: Bool) async throws {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let stopGate = FixtureGate()
    defer { Task { await stopGate.release() } }
    let (model, coordinator, recorder, devices) = try coordinatorFixture(defaults: defaults, stopGate: stopGate)
    model.updateDevices(devices)
    model.enrollDevice("fixture")
    try await waitForFixture { model.isEligible("fixture") }
    coordinator.requestStart()
    try await waitForFixture { model.hasActiveStream }

    let forgetTask: Task<Void, Never>?
    if replace {
        forgetTask = Task { await model.forgetDevice() }
    } else {
        forgetTask = nil
        model.updateDevices([devices[1]])
    }
    try await waitForFixture { await stopGate.started }
    model.updateDevices(devices)
    if replace {
        #expect(model.selectedDeviceSerial == nil)
    } else {
        try await waitForFixture { model.isEligible("fixture") }
    }
    await stopGate.release()
    await forgetTask?.value
    try await waitForFixture { !coordinator.hasSession && !model.isStopping }
    #expect(await stopGate.count == 1)
    let commands = await recorder.commands
    #expect(commands.filter { $0.contains("--remove") }.count == 1)
    #expect(commands.filter { $0.contains("-s") }.allSatisfy { $0.contains("fixture") && !$0.contains("other") })
    if replace {
        #expect(!model.hasEnrollment)
        model.enrollDevice("other")
        try await waitForFixture { model.isEligible("other") }
    } else {
        #expect(model.status == .connectedIdle)
        #expect(model.isEligible("fixture"))
    }
}

@MainActor @Test(.enabled(
    if: FileManager.default.fileExists(atPath: serverURL.path) && MTLCreateSystemDefaultDevice() != nil,
    "Requires the pinned scrcpy server and a Metal device"
))
func coordinatorCleansUpAfterCancelledHandshakeCompletes() async throws {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let startupGate = FixtureGate()
    let stopGate = FixtureGate()
    defer { Task { await startupGate.release(); await stopGate.release() } }
    let (model, coordinator, recorder, devices) = try coordinatorFixture(
        defaults: defaults, startupGate: startupGate, stopGate: stopGate, checksCancellation: false
    )
    model.updateDevices(devices)
    model.enrollDevice("fixture")
    try await waitForFixture { model.isEligible("fixture") }
    coordinator.requestStart()
    try await waitForFixture { await startupGate.started }
    model.updateDevices([devices[1]])
    try await waitForFixture { model.isStopping }
    await startupGate.release()
    try await waitForFixture { await stopGate.started }
    await stopGate.release()
    try await waitForFixture { !coordinator.hasSession && !model.isStopping }
    #expect(await stopGate.count == 1)
    let commands = await recorder.commands
    #expect(commands.filter { $0.contains("--remove") }.count == 1)
    #expect(!model.isEligible("other"))
}

@MainActor @Test(.enabled(
    if: FileManager.default.fileExists(atPath: serverURL.path) && MTLCreateSystemDefaultDevice() != nil,
    "Requires the pinned scrcpy server and a Metal device"
))
func staleDisconnectCannotStopNewSession() async throws {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let stopGate = FixtureGate()
    defer { Task { await stopGate.release() } }
    let disconnects = DeferredDisconnects()
    let (model, coordinator, _, devices) = try coordinatorFixture(
        defaults: defaults, stopGate: stopGate, disconnects: disconnects
    )
    model.updateDevices(devices)
    model.enrollDevice("fixture")
    try await waitForFixture { model.isEligible("fixture") }
    coordinator.requestStart()
    model.updateDevices([devices[1]])
    #expect(disconnects.count == 1)
    try await waitForFixture { !coordinator.hasSession }
    model.updateDevices(devices)
    try await waitForFixture { model.isEligible("fixture") }
    coordinator.requestStart()
    try await waitForFixture { model.hasActiveStream }
    let stale = Task { await disconnects.runNext() }
    try await waitForFixture { disconnects.count == 0 }
    #expect(model.hasActiveStream && !model.isStopping)
    await stopGate.release()
    await stale.value
    #expect(model.hasActiveStream)
    await coordinator.stop(reason: .user)
    #expect(await stopGate.count == 1)
}

@MainActor @Test(.enabled(
    if: FileManager.default.fileExists(atPath: serverURL.path) && MTLCreateSystemDefaultDevice() != nil,
    "Requires the pinned scrcpy server and a Metal device"
), arguments: [false, true])
func automaticReconnectWaitsForCoordinatorTeardown(duringStartup: Bool) async throws {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let stopGate = FixtureGate()
    let startupGate = FixtureGate()
    defer { Task { await startupGate.release(); await stopGate.release() } }
    let (model, coordinator, _, devices) = try coordinatorFixture(
        defaults: defaults, startupGate: duringStartup ? startupGate : nil, stopGate: stopGate
    )
    var starts = 0
    let automatic = AutomaticMirroringController(
        eligibleSerial: {
            guard let serial = model.selectedDeviceSerial, model.status == .connectedIdle,
                  model.isEligible(serial) else { return nil }
            return serial
        },
        isBusy: { coordinator.hasSession || model.isStopping },
        openPanel: {}, start: { starts += 1; coordinator.requestStart() }
    )
    model.automaticMirroring = automatic
    model.onDevicesChanged = { devices in
        automatic.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }
    let subscription = model.$selectedDeviceSerial.combineLatest(model.$status)
        .receive(on: DispatchQueue.main)
        .sink { _, _ in automatic.reevaluate() }

    model.updateDevices([])
    model.updateDevices([devices[0]])
    model.enrollDevice("fixture")
    if duringStartup {
        try await waitForFixture { await startupGate.started }
    } else {
        try await waitForFixture { model.hasActiveStream }
    }
    #expect(starts == 1)
    model.updateDevices([])
    if duringStartup {
        try await waitForFixture { model.isStopping }
        await startupGate.release()
    }
    try await waitForFixture { await stopGate.started }
    model.updateDevices([devices[0]])
    try await waitForFixture { model.isEligible("fixture") }
    #expect(starts == 1)
    await stopGate.release()
    try await waitForFixture { starts == 2 && model.hasActiveStream }
    #expect(await stopGate.count == 1)
    automatic.pause()
    await coordinator.stop(reason: .user)
    withExtendedLifetime(subscription) {}
    #expect(!coordinator.hasSession)
}

@MainActor @Test func displayPreparationOnlyResolvesVirtualApps() async throws {
    let main = try await StreamCoordinator.prepareDisplay(mode: .main, systemDecorations: false) {
        Issue.record("Main must not resolve a virtual app")
        return "unexpected"
    }
    #expect(main.startApp == nil)
    let virtual = try await StreamCoordinator.prepareDisplay(mode: .virtual, systemDecorations: true) {
        "com.example.app"
    }
    #expect(virtual.startApp == "com.example.app")
    let failure = VirtualDisplayApp.ResolutionError.ambiguous("App", ["App One", "App Two"])
    await #expect(throws: failure) {
        _ = try await StreamCoordinator.prepareDisplay(mode: .virtual, systemDecorations: false) {
            throw failure
        }
    }
}

@MainActor @Test(.enabled(if: FileManager.default.fileExists(atPath: serverURL.path),
                         "Run ScrcpyCore/fetch-server.sh to exercise the integrated session"))
func preparedDisplayReachesScrcpyServerArguments() async throws {
    for mode in [DisplayMode.main, .virtual] {
        let recorder = CommandRecorder()
        let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                   runner: FixtureRunner(recorder: recorder))
        let video = FixtureSocket(Data([0]) + Data(repeating: 0, count: 64))
        let sockets = FixtureSocketFactory([video, FixtureSocket(), FixtureSocket()])
        let session = ScrcpySession(adb: ScrcpyADBAdapter(client: client, serial: "fixture"),
                                    sockets: sockets, serverURL: serverURL, scid: 42)
        let prepared = try await StreamCoordinator.prepareDisplay(mode: mode, systemDecorations: false) {
            "com.example.app"
        }
        _ = try await session.start(configuration: prepared.configuration)
        try await session.stop()
        let commands = await recorder.commands
        let launch = try #require(commands.first { $0.last?.contains("com.genymobile.scrcpy.Server") == true }?.last)
        if mode == .main {
            #expect(!launch.contains("new_display="))
            #expect(prepared.startApp == nil)
        } else {
            #expect(launch.contains("new_display=900x1950/360"))
            #expect(launch.contains("vd_system_decorations=false"))
            #expect(prepared.startApp == "com.example.app")
        }
    }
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
