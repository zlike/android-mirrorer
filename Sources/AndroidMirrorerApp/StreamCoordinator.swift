import ADBKit
import AppKit
import CoreVideo
import Foundation
import InputMapper
import MediaPipeline
import ScrcpyCore

@MainActor
final class StreamCoordinator {
    private weak var viewModel: MirrorerViewModel?
    private let serverURL: URL?
    private let sessionFactory: (ADBClient, String, URL) -> ScrcpySession
    private let scheduleDisconnect: (@escaping @MainActor () async -> Void) -> Void
    private var session: ScrcpySession?
    private var renderer: MetalVideoRenderer?
    private var decoder: VideoToolboxDecoder?
    private var audio: AudioPlaybackEngine?
    private var videoTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var errorTask: Task<Void, Never>?
    private var controlTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var controls: AsyncStream<Data>.Continuation?
    private var controlFailure: String?
    private var physicalKeyboard = false
    private var pendingStartApp: String?
    private var keyboard = AppKitHIDKeyboard()
    private var activeGeneration = UUID()
    private var statsTask: Task<Void, Never>?
    private var stats = StreamStats()

    /// Per-interval counters for sanitized `session.stats` diagnostics.
    private struct StreamStats {
        var videoPackets = 0
        var videoBytes = 0
        var framesDecoded = 0
        var framesSubmitted = 0
        var audioPackets = 0
        var audioUnderruns = 0
        var audioTrims = 0
        var lastVideoRead: ContinuousClock.Instant?
        var maxVideoReadGap: Duration = .zero
        var maxMainLag: Duration = .zero
        var maxVideoQueueDelay = 0
        var maxAudioQueueDelay = 0
    }

    /// Estimates queueing between device capture and Mac arrival without clock sync: the
    /// smallest observed (arrival - capture PTS) is the baseline; excess over it is delay added
    /// by the encoder, ADB transport or Wi-Fi (and grows if the bitrate is unsustainable).
    struct QueueDelayEstimator {
        private var baseline: Int64?
        mutating func excessMilliseconds(ptsMicroseconds: Int64, arrivalMicroseconds: Int64) -> Int {
            let offset = arrivalMicroseconds - ptsMicroseconds
            baseline = min(baseline ?? offset, offset)
            return Int((offset - (baseline ?? offset)) / 1000)
        }
    }
    private var videoDelay = QueueDelayEstimator()
    private var audioDelay = QueueDelayEstimator()

    private static func uptimeMicroseconds() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
    }

    init(viewModel: MirrorerViewModel, serverURL: URL? = nil,
         sessionFactory: @escaping (ADBClient, String, URL) -> ScrcpySession = {
             ScrcpySession(adb: ScrcpyADBAdapter(client: $0, serial: $1), serverURL: $2)
         }, scheduleDisconnect: @escaping (@escaping @MainActor () async -> Void) -> Void = { action in
             Task { await action() }
         }) {
        self.viewModel = viewModel
        self.serverURL = serverURL
        self.sessionFactory = sessionFactory
        self.scheduleDisconnect = scheduleDisconnect
    }

    var hasSession: Bool { session != nil || startupTask != nil }

    func requestStart() {
        guard startupTask == nil, session == nil, let model = viewModel,
              !model.isStarting, !model.isStopping, let serial = model.selectedDeviceSerial,
              model.isEligible(serial) else { return }
        let generation = UUID()
        activeGeneration = generation
        startupTask = Task { [weak self] in
            guard let self else { return }
            await self.start(generation: generation)
            self.startupTask = nil
        }
    }

    private func start(generation: UUID) async {
        guard activeGeneration == generation, let model = viewModel,
              !model.isStarting, !model.isStopping, session == nil,
              let client = model.adbClient,
              let serial = model.selectedDeviceSerial,
              model.isEligible(serial) else { return }
        model.isStarting = true
        defer { model.isStarting = false }
        let started = Date()
        model.record(model.displayMode == .virtual ? .sessionStartingVirtual : .sessionStartingMain)
        do {
            guard let server = serverURL ?? Bundle.main.url(forResource: "scrcpy-server", withExtension: "jar") else {
                throw StreamError.missingServer
            }
            let renderer = try MetalVideoRenderer(untaggedColorMatrix: .bt709) { [weak self] error in
                Task { @MainActor in self?.report(error, generation: generation) }
            }
            let prepared = try await Self.prepareDisplay(
                mode: model.displayMode,
                systemDecorations: UserDefaults.standard.bool(forKey: VirtualDisplayApp.systemBarsKey)
            ) {
                try await self.resolveStartApp(client: client, serial: serial, server: server)
            }
            var configuration = prepared.configuration
            configuration.profile = Self.displayLimitedProfile(configuration.profile)
            pendingStartApp = prepared.startApp
            try Task.checkCancellation()
            guard model.isEligible(serial) else {
                throw CancellationError()
            }
            if UserDefaults.standard.bool(forKey: "compatibilityMode") {
                configuration.profile = try ScrcpyProfile(
                    videoBitRate: 6_000_000, maxFPS: 60, videoCodec: .h264, audioCodec: .raw
                )
            }
            let session = sessionFactory(client, serial, server)
            controlFailure = nil
            self.session = session
            let streams = try await session.start(configuration: configuration)
            try Task.checkCancellation()
            guard activeGeneration == generation, model.isEligible(serial) else {
                throw CancellationError()
            }
            self.renderer = renderer
            model.videoView = InputCaptureView(renderer: renderer.view, coordinator: self)
            model.selectedDeviceName = streams.deviceName
            model.status = .streaming
            model.record(.sessionStarted, elapsed: Date().timeIntervalSince(started),
                         metrics: [.maxFPS: Int(configuration.profile.maxFPS)])
            physicalKeyboard = UserDefaults.standard.bool(forKey: "physicalKeyboard")
            beginControl(streams.control, generation: generation)
            if physicalKeyboard { send([HIDKeyboard.create]) }
            startVideo(streams.video, generation: generation)
            startAudio(streams.audio, generation: generation)
            startStats(generation: generation)
        } catch {
            model.record(.sessionCleanupFailed, error: error)
            if let session = self.session {
                do {
                    // A canceled startup must not cancel the ADB cleanup commands.
                    try await Task { try await session.stop() }.value
                    self.session = nil
                } catch {
                    model.status = .error("Cleanup failed: \(error.localizedDescription)")
                    return
                }
            }
            if error is CancellationError {
                model.refreshDeviceStatus()
            } else {
                model.record(.sessionStartFailed, error: error, elapsed: Date().timeIntervalSince(started))
                model.status = .error(error.localizedDescription)
            }
        }
    }

    static func prepareDisplay(
        mode: DisplayMode,
        systemDecorations: Bool,
        resolveVirtualApp: () async throws -> String?
    ) async throws -> (configuration: ScrcpyConfiguration, startApp: String?) {
        var configuration = ScrcpyConfiguration()
        configuration.virtualDisplaySystemDecorations = systemDecorations
        switch mode {
        case .main:
            configuration.display = .main
            return (configuration, nil)
        case .virtual:
            configuration.display = .virtual(width: 900, height: 1950, dpi: 360)
            return (configuration, try await resolveVirtualApp())
        }
    }

    func stop(reason: DiagnosticLog.StopReason) async {
        guard let model = viewModel, !model.isStopping else { return }
        model.isStopping = true
        defer { model.isStopping = false }
        let started = Date()
        model.record(.sessionStopping, reason: reason)
        idleTask?.cancel()
        idleTask = nil
        statsTask?.cancel()
        statsTask = nil
        if let startupTask {
            startupTask.cancel()
            await startupTask.value
            self.startupTask = nil
        }
        pendingStartApp = nil
        if model.isScreenOff { send([.displayPower(on: true)]) }
        if physicalKeyboard {
            send([keyboard.releaseAll(), HIDKeyboard.destroy])
            physicalKeyboard = false
        }
        controls?.finish()
        controls = nil
        await controlTask?.value
        controlTask = nil
        activeGeneration = UUID()
        videoTask?.cancel()
        audioTask?.cancel()
        frameTask?.cancel()
        errorTask?.cancel()
        videoTask = nil
        audioTask = nil
        frameTask = nil
        errorTask = nil
        model.videoView = nil
        model.videoPixelSize = nil
        renderer?.clear()
        renderer = nil
        audio?.stop()
        audio = nil
        decoder?.reset()
        decoder = nil
        let screenWasOff = model.isScreenOff
        model.isScreenOff = false
        model.audioStatus = ""
        if let session {
            do {
                try await session.stop()
                self.session = nil
            } catch {
                model.record(.sessionCleanupFailed, error: error, elapsed: Date().timeIntervalSince(started))
                model.status = .error("Cleanup failed: \(error.localizedDescription)")
                return
            }
        }
        if let controlFailure {
            let warning = screenWasOff ? " The physical screen may need to be turned on manually." : ""
            model.status = .error("Control channel failed: \(controlFailure).\(warning)")
            return
        }
        model.refreshDeviceStatus()
        model.record(.sessionStopped, elapsed: Date().timeIntervalSince(started))
    }

    func panelVisibilityChanged(isVisible: Bool, isPinned: Bool) {
        idleTask?.cancel()
        idleTask = nil
        guard !isVisible, hasSession else { return }
        idleTask = Task { [weak self] in
            if !isPinned {
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.stop(reason: isPinned ? .windowClosed : .panelHidden)
        }
    }

    func deviceDisconnected() {
        guard hasSession else { return }
        viewModel?.record(.sessionDisconnected)
        let generation = activeGeneration
        scheduleDisconnect { [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            await self.stop(reason: .disconnected)
        }
    }

    func send(_ messages: [InputMapper.ControlMessage]) {
        guard let controls else { return }
        do {
            for message in messages {
                let result = controls.yield(try ControlAdapter.encode(message))
                if case .dropped = result {
                    throw StreamError.controlQueueFull
                }
                if case .terminated = result {
                    throw StreamError.controlChannelClosed
                }
            }
        } catch {
            report(error, generation: activeGeneration)
        }
    }

    private func resolveStartApp(client: ADBClient, serial: String, server: URL) async throws -> String? {
        switch VirtualDisplayApp.request(UserDefaults.standard.string(forKey: VirtualDisplayApp.appKey)) {
        case nil: return nil
        case .direct(let name): return name
        case .label(let name, let forceStop):
            viewModel?.record(.appResolveStarted)
            do {
                let apps: [VirtualDisplayApp.App]
                do {
                    apps = try await VirtualDisplayApp.listApps(client: client, serial: serial, serverURL: server)
                } catch let error as VirtualDisplayApp.ResolutionError {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    viewModel?.record(.appResolveFailed, error: error)
                    throw VirtualDisplayApp.ResolutionError.listingFailed
                }
                let package = try VirtualDisplayApp.resolve(name, in: apps)
                viewModel?.record(.appResolved)
                return (forceStop ? "+" : "") + package
            } catch let error as VirtualDisplayApp.ResolutionError {
                viewModel?.record(.appResolveFailed, error: error)
                throw error
            }
        }
    }

    private func requestPendingStartApp() {
        guard let name = pendingStartApp, let controls else { return }
        pendingStartApp = nil
        do {
            switch controls.yield(try ControlProtocol.startApp(name)) {
            case .dropped: throw StreamError.controlQueueFull
            case .terminated: throw StreamError.controlChannelClosed
            default: viewModel?.record(.appLaunchRequested)
            }
        } catch {
            report(error, generation: activeGeneration)
        }
    }

    func handleKey(_ event: NSEvent) {
        do {
            if physicalKeyboard {
                send(try keyboard.event(event))
            } else if event.type == .keyDown || event.type == .keyUp {
                let action: KeyAction = event.type == .keyDown ? .down : .up
                if let special = try? SDKKeyboard.key(macKeyCode: event.keyCode, action: action) {
                    send([special])
                } else if event.type == .keyDown, let text = event.characters, !text.isEmpty,
                          !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control) {
                    send(try SDKKeyboard.text(text))
                }
            }
        } catch {
            report(error, generation: activeGeneration)
        }
    }

    func releaseKeys() {
        if physicalKeyboard { send([keyboard.releaseAll()]) }
    }

    func inputError(_ error: Error) {
        report(error, generation: activeGeneration)
    }

    func setMuted(_ muted: Bool) {
        audio?.isMuted = muted
        viewModel?.isMuted = muted
    }

    func setScreenOff(_ off: Bool) {
        send([.displayPower(on: !off)])
        viewModel?.isScreenOff = off
    }

    private func beginControl(_ socket: any ScrcpySocket, generation: UUID) {
        let channel = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(512))
        controls = channel.continuation
        controlTask = Task { [weak self] in
            do {
                for await data in channel.stream {
                    try await socket.send(data)
                }
            } catch {
                guard let self else { return }
                self.controlFailure = error.localizedDescription
                if self.viewModel?.isStopping != true {
                    self.report(error, generation: generation)
                }
            }
        }
    }

    private func startVideo(_ reader: PacketReader, generation: UUID) {
        let frames = AsyncStream<DecodedVideoFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let errors = AsyncStream<Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frameTask = Task { [weak self] in
            for await frame in frames.stream {
                guard let self, self.activeGeneration == generation else { return }
                do {
                    try self.renderer?.submit(frame)
                    self.stats.framesSubmitted += 1
                    let width = CVPixelBufferGetWidth(frame.pixelBuffer)
                    let height = CVPixelBufferGetHeight(frame.pixelBuffer)
                    if let view = self.viewModel?.videoView as? InputCaptureView {
                        view.videoSize = (UInt16(clamping: width), UInt16(clamping: height))
                    }
                    let pixels = CGSize(width: width, height: height)
                    if self.viewModel?.videoPixelSize != pixels { self.viewModel?.videoPixelSize = pixels }
                } catch {
                    self.report(error, generation: generation)
                    return
                }
            }
        }
        errorTask = Task { [weak self] in
            for await error in errors.stream {
                self?.report(error, generation: generation)
                return
            }
        }
        videoTask = Task { [weak self] in
            do {
                let header = try await reader.readVideoHeader()
                let codec: VideoCodec
                switch header.codec {
                case .h264: codec = .h264
                case .h265: codec = .h265
                default: throw StreamError.unsupportedVideo
                }
                guard let self, self.activeGeneration == generation else { return }
                let decoder = try VideoToolboxDecoder(
                    codec: codec,
                    onFrame: { @Sendable frame in
                        frames.continuation.yield(frame)
                        Task { @MainActor [weak self] in self?.stats.framesDecoded += 1 }
                    },
                    onError: { @Sendable error in errors.continuation.yield(error) }
                )
                self.decoder = decoder
                self.viewModel?.record(.videoReady)
                // The server only knows the virtual display id once capture runs.
                self.requestPendingStartApp()
                while !Task.isCancelled {
                    let packet = try await reader.readPacket()
                    guard self.activeGeneration == generation else { return }
                    self.noteVideoPacket(bytes: packet.payload.count)
                    if !packet.isConfiguration, let pts = packet.ptsMicroseconds, let value = Int64(exactly: pts) {
                        let excess = self.videoDelay.excessMilliseconds(ptsMicroseconds: value, arrivalMicroseconds: Self.uptimeMicroseconds())
                        self.stats.maxVideoQueueDelay = max(self.stats.maxVideoQueueDelay, excess)
                    }
                    if packet.isConfiguration {
                        try decoder.configure(annexB: packet.payload)
                    } else if let pts = packet.ptsMicroseconds, let timestamp = Int64(exactly: pts) {
                        try decoder.decode(annexB: packet.payload, presentationTimeMicroseconds: timestamp)
                    } else {
                        throw StreamError.invalidTimestamp
                    }
                }
            } catch {
                if !Task.isCancelled { self?.report(error, generation: generation) }
            }
            frames.continuation.finish()
            errors.continuation.finish()
        }
    }

    private func startAudio(_ reader: PacketReader, generation: UUID) {
        audioTask = Task { [weak self] in
            do {
                let codec = try await reader.readAudioCodec()
                let audioCodec: AudioCodec
                switch codec {
                case .raw: audioCodec = .raw
                case .opus: audioCodec = .opus
                default: throw StreamError.unsupportedAudio
                }
                guard let self, self.activeGeneration == generation else { return }
                let audio = try AudioPlaybackEngine(codec: audioCodec, onEvent: { [weak self] event in
                    switch event {
                    case .trimmed:
                        self?.stats.audioTrims += 1
                        self?.viewModel?.audioStatus = "Audio buffer adjusted"
                    case .underrun:
                        self?.stats.audioUnderruns += 1
                        self?.viewModel?.audioStatus = "Audio buffering"
                    }
                }) { [weak self] error in
                    Task { @MainActor in self?.report(error, generation: generation) }
                }
                self.audio = audio
                audio.isMuted = self.viewModel?.isMuted ?? false
                try audio.start()
                self.viewModel?.record(.audioReady)
                while !Task.isCancelled {
                    let packet = try await reader.readPacket()
                    guard self.activeGeneration == generation else { return }
                    self.stats.audioPackets += 1
                    if !packet.isConfiguration, let pts = packet.ptsMicroseconds, let value = Int64(exactly: pts) {
                        let excess = self.audioDelay.excessMilliseconds(ptsMicroseconds: value, arrivalMicroseconds: Self.uptimeMicroseconds())
                        self.stats.maxAudioQueueDelay = max(self.stats.maxAudioQueueDelay, excess)
                    }
                    if packet.isConfiguration {
                        try audio.configure(packet.payload)
                    } else if let pts = packet.ptsMicroseconds, let timestamp = Int64(exactly: pts) {
                        try audio.enqueue(packet.payload, presentationTimeMicroseconds: timestamp)
                    } else {
                        throw StreamError.invalidTimestamp
                    }
                }
            } catch ScrcpyProtocolError.streamDisabled {
                self?.viewModel?.record(.audioUnavailable)
                self?.viewModel?.audioStatus = "Audio unavailable on this device"
            } catch {
                if !Task.isCancelled { self?.report(error, generation: generation) }
            }
        }
    }

    /// Caps the frame rate at the Mac display's refresh: the renderer draws at most once per
    /// display cycle, so faster capture only adds encoder, network and decode load.
    static func displayLimitedProfile(_ profile: ScrcpyProfile, screenFPS: Int? = NSScreen.main?.maximumFramesPerSecond) -> ScrcpyProfile {
        let limit = UInt16(clamping: min(max(screenFPS ?? 60, 30), 120))
        guard profile.maxFPS > limit,
              let limited = try? ScrcpyProfile(videoBitRate: profile.videoBitRate, maxFPS: limit,
                                               videoCodec: profile.videoCodec, audioCodec: profile.audioCodec,
                                               videoCodecOptions: profile.videoCodecOptions) else { return profile }
        return limited
    }

    private func noteVideoPacket(bytes: Int) {
        let now = ContinuousClock.now
        if let last = stats.lastVideoRead { stats.maxVideoReadGap = max(stats.maxVideoReadGap, now - last) }
        stats.lastVideoRead = now
        stats.videoPackets += 1
        stats.videoBytes += bytes
    }

    private func startStats(generation: UUID) {
        stats = StreamStats()
        videoDelay = QueueDelayEstimator()
        audioDelay = QueueDelayEstimator()
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            let interval = Duration.seconds(10)
            let tick = Duration.milliseconds(100)
            var elapsed = Duration.zero
            var lastRendered = self?.renderer?.renderedFrameCount ?? 0
            while !Task.isCancelled {
                let before = ContinuousClock.now
                do { try await Task.sleep(for: tick) } catch { return }
                guard let self, self.activeGeneration == generation else { return }
                // Main-actor scheduling delay beyond the requested sleep.
                let actual = ContinuousClock.now - before
                self.stats.maxMainLag = max(self.stats.maxMainLag, actual - tick)
                elapsed += actual
                guard elapsed >= interval else { continue }
                let rendered = self.renderer?.renderedFrameCount ?? lastRendered
                let s = self.stats
                self.viewModel?.record(.sessionStats, elapsed: Double(elapsed.components.seconds), metrics: [
                    .videoPackets: s.videoPackets, .videoKilobytes: s.videoBytes / 1024,
                    .framesDecoded: s.framesDecoded, .framesSubmitted: s.framesSubmitted,
                    .framesRendered: Int(clamping: rendered &- lastRendered),
                    .audioPackets: s.audioPackets, .audioUnderruns: s.audioUnderruns, .audioTrims: s.audioTrims,
                    .maxVideoReadGapMs: Self.milliseconds(s.maxVideoReadGap),
                    .maxMainLagMs: Self.milliseconds(s.maxMainLag),
                    .maxVideoQueueDelayMs: s.maxVideoQueueDelay, .maxAudioQueueDelayMs: s.maxAudioQueueDelay
                ])
                lastRendered = rendered
                self.stats = StreamStats(lastVideoRead: s.lastVideoRead)
                elapsed = .zero
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    private func report(_ error: Error, generation: UUID) {
        guard activeGeneration == generation else { return }
        viewModel?.record(.sessionFailed, error: error)
        activeGeneration = UUID()
        Task { [weak self] in
            guard let self else { return }
            await self.stop(reason: .error)
            if self.controlFailure == nil {
                self.viewModel?.status = .error(error.localizedDescription)
            }
        }
    }
}

private enum StreamError: LocalizedError {
    case missingServer, unsupportedVideo, unsupportedAudio, invalidTimestamp, controlQueueFull, controlChannelClosed

    var errorDescription: String? {
        switch self {
        case .missingServer: "The bundled scrcpy server is missing. Build the app bundle first."
        case .unsupportedVideo: "The device selected an unsupported video codec."
        case .unsupportedAudio: "The device selected an unsupported audio codec."
        case .invalidTimestamp: "The device sent an invalid media timestamp."
        case .controlQueueFull: "The input queue is full; the mirroring session was stopped."
        case .controlChannelClosed: "The input channel has closed."
        }
    }
}
