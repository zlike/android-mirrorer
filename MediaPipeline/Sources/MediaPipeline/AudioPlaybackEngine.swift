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
        if policy.shouldTrim(queuedFrames: queuedFrames, incomingFrames: Int(buffer.frameLength)) {
            // Drop only the incoming packet: flushing the queue and stopping the player turned
            // every Wi-Fi arrival burst into an audible gap.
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
    // Wi-Fi power saving commonly delivers packets in ~100-200 ms bursts; the target must cover
    // a burst or every burst ends in an underrun or trim.
    var targetDuration: TimeInterval { 0.030 + min(0.170, jitter * 4) }
    var targetFrames: Int { Int((targetDuration * 48_000).rounded(.up)) }

    mutating func observe(ptsMicroseconds: Int64, arrival: TimeInterval) {
        if let lastPTS, let lastArrival {
            let packetDelta = Double(ptsMicroseconds - lastPTS) / 1_000_000
            let arrivalDelta = arrival - lastArrival
            jitter += (abs(arrivalDelta - packetDelta) - jitter) / 16
        }
        lastPTS = ptsMicroseconds
        lastArrival = arrival
    }

    /// Bounds latency growth (clock drift): the local queue stays below target + max(100 ms,
    /// target), i.e. at most 400 ms at the 200 ms target cap, plus output-device latency.
    /// A packet is never dropped into an empty queue, so oversized packets cannot stall playback.
    func shouldTrim(queuedFrames: Int, incomingFrames: Int) -> Bool {
        queuedFrames > 0 && queuedFrames + incomingFrames > targetFrames + max(4800, targetFrames)
    }
}
