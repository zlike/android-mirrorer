import AVFoundation

public enum AudioPlaybackEvent {
    case trimmed(frameCount: Int)
    case underrun
}

/// Main-actor control and scheduling; AVAudioEngine performs playback on its realtime thread.
@MainActor
public final class AudioPlaybackEngine {
    public var isMuted: Bool = false {
        didSet { player.volume = isMuted ? 0 : 1 }
    }
    public var targetBufferDuration: TimeInterval { policy.targetDuration }
    public var queuedDuration: TimeInterval { Double(queuedFrames) / 48_000 }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let decoder: AudioPacketDecoder
    private let onEvent: (AudioPlaybackEvent) -> Void
    private let onError: (Error) -> Void
    private var policy = AudioJitterPolicy()
    private var queuedFrames = 0
    private var generation: UInt64 = 0
    private var started = false
    private var lastPTS: Int64?

    public init(codec: AudioCodec, onEvent: @escaping (AudioPlaybackEvent) -> Void,
                onError: @escaping (Error) -> Void) throws {
        decoder = try AudioPacketDecoder(codec: codec)
        self.onEvent = onEvent
        self.onError = onError
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: decoder.outputFormat)
    }

    public func configure(_ data: Data) throws {
        try decoder.configure(data)
    }

    public func start() throws {
        guard !started else { return }
        try engine.start()
        started = true
    }

    public func stop() {
        flush()
        engine.stop()
        started = false
        lastPTS = nil
        policy = AudioJitterPolicy()
        decoder.reset()
    }

    public func enqueue(_ data: Data, presentationTimeMicroseconds: Int64) throws {
        guard started, engine.isRunning else {
            throw MediaPipelineError.unavailable("audio engine is not running")
        }
        guard presentationTimeMicroseconds >= 0,
              lastPTS.map({ presentationTimeMicroseconds > $0 }) ?? true else {
            throw MediaPipelineError.invalidData("audio PTS must increase monotonically")
        }
        let decoded = try decoder.decode(data)
        policy.observe(ptsMicroseconds: presentationTimeMicroseconds, arrival: ProcessInfo.processInfo.systemUptime)
        lastPTS = presentationTimeMicroseconds
        guard decoded.frameLength > 0 else { return } // Opus pre-skip can consume an initial packet.
        let buffer = decoded
        try policy.validatePacket(frameCount: Int(buffer.frameLength))
        if policy.shouldTrim(queuedFrames: queuedFrames, incomingFrames: Int(buffer.frameLength)) {
            // Preserve scheduled audio: stopping the player on a burst creates an audible gap.
            onEvent(.trimmed(frameCount: Int(buffer.frameLength)))
            return
        }
        let frames = Int(buffer.frameLength)
        let scheduledGeneration = generation
        queuedFrames += frames
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == scheduledGeneration else { return }
                self.queuedFrames -= frames
                if self.queuedFrames == 0, self.started {
                    self.player.pause()
                    self.onEvent(.underrun)
                }
            }
        }
        if !player.isPlaying, queuedFrames >= policy.targetFrames {
            player.play()
        }
        if !engine.isRunning {
            onError(MediaPipelineError.unavailable("audio output stopped while scheduling"))
        }
    }

    private func flush() {
        generation &+= 1
        player.stop()
        queuedFrames = 0
    }
}

struct AudioJitterPolicy {
    private var lastPTS: Int64?
    private var lastArrival: TimeInterval?
    private var jitter: TimeInterval = 0
    // Let the target adapt to bursty arrivals instead of repeatedly flushing scheduled audio.
    var targetDuration: TimeInterval { 0.030 + min(0.170, jitter * 4) }
    var targetFrames: Int { Int((targetDuration * 48_000).rounded(.up)) }
    var maximumQueuedFrames: Int { targetFrames + max(4800, targetFrames) }

    func validatePacket(frameCount: Int) throws {
        guard frameCount <= maximumQueuedFrames else {
            throw MediaPipelineError.invalidData("audio packet exceeds the current playback queue limit; split raw PCM into smaller packets")
        }
    }

    mutating func observe(ptsMicroseconds: Int64, arrival: TimeInterval) {
        if let lastPTS, let lastArrival {
            let packetDelta = Double(ptsMicroseconds - lastPTS) / 1_000_000
            let arrivalDelta = arrival - lastArrival
            jitter += (abs(arrivalDelta - packetDelta) - jitter) / 16
        }
        lastPTS = ptsMicroseconds
        lastArrival = arrival
    }

    /// Bounds local queue growth at the target plus at least 100 ms of headroom.
    func shouldTrim(queuedFrames: Int, incomingFrames: Int) -> Bool {
        queuedFrames + incomingFrames > maximumQueuedFrames
    }
}
