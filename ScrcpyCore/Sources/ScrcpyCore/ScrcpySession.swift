import CryptoKit
import Foundation

/// Implement these operations using the ADB connection for one selected device.
public protocol ScrcpyADBTransport: Sendable {
    func push(local: URL, remote: String) async throws
    func forward(abstractSocket: String) async throws -> UInt16
    func removeForward(port: UInt16) async throws
    func launch(arguments: [String]) async throws -> any ScrcpyServerProcess
    func removeFile(remote: String) async throws
}

public protocol ScrcpyServerProcess: Sendable {
    /// Stop the owned shell/server process and wait until it has exited.
    func stopAndWait() async throws
}

public protocol ScrcpySocketFactory: Sendable {
    func connect(port: UInt16) async throws -> any ScrcpySocket
}

public enum ScrcpyDisplay: Sendable {
    case virtual(width: UInt16, height: UInt16, dpi: UInt16)
    case main
}

public struct ScrcpyProfile: Sendable {
    public let videoBitRate: UInt32
    public let maxFPS: UInt16
    public let videoCodec: ScrcpyCodec
    public let audioCodec: ScrcpyCodec
    public let videoCodecOptions: String?

    public init(videoBitRate: UInt32, maxFPS: UInt16, videoCodec: ScrcpyCodec,
                audioCodec: ScrcpyCodec, videoCodecOptions: String? = nil) throws {
        guard videoBitRate > 0, maxFPS > 0,
              [.h264, .h265, .av1].contains(videoCodec),
              [.opus, .aac, .flac, .raw].contains(audioCodec) else {
            throw ScrcpySessionError.invalidConfiguration
        }
        self.init(videoBitRate: videoBitRate, maxFPS: maxFPS, videoCodec: videoCodec,
                  audioCodec: audioCodec, videoCodecOptions: videoCodecOptions, validated: ())
    }

    private init(videoBitRate: UInt32, maxFPS: UInt16, videoCodec: ScrcpyCodec,
                 audioCodec: ScrcpyCodec, videoCodecOptions: String?, validated: Void) {
        self.videoBitRate = videoBitRate
        self.maxFPS = maxFPS
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.videoCodecOptions = videoCodecOptions
    }

    public static let wifiCrisp = ScrcpyProfile(videoBitRate: 10_000_000, maxFPS: 120, videoCodec: .h265, audioCodec: .opus, videoCodecOptions: "i-frame-interval:int=10,max-bframes:int=0", validated: ())
    public static let wifiSmooth = ScrcpyProfile(videoBitRate: 6_000_000, maxFPS: 60, videoCodec: .h265, audioCodec: .opus, videoCodecOptions: nil, validated: ())
    public static let usbHighPerformance = ScrcpyProfile(videoBitRate: 20_000_000, maxFPS: 120, videoCodec: .h265, audioCodec: .raw, videoCodecOptions: nil, validated: ())
}

public struct ScrcpyConfiguration: Sendable {
    public var display: ScrcpyDisplay = .virtual(width: 900, height: 1950, dpi: 360)
    public var profile: ScrcpyProfile = .wifiCrisp
    public var stayAwake = false
    /// Android status/navigation bars (and any multi-display launcher) on a virtual display.
    public var virtualDisplaySystemDecorations = true
    public init() {}
}

public enum ScrcpySessionError: Error {
    case invalidState
    case invalidConfiguration
    case invalidServerDigest
    case cleanupFailed([Error])
    case startupFailed(Error, cleanup: [Error])
}

public struct ScrcpyStreams: Sendable {
    public let deviceName: String
    public let video: PacketReader
    public let audio: PacketReader
    public let control: any ScrcpySocket
}

public actor ScrcpySession {
    public static let serverVersion = "3.3.4"
    public static let serverSHA256 = "8588238c9a5a00aa542906b6ec7e6d5541d9ffb9b5d0f6e1bc0e365e2303079e"
    private let adb: any ScrcpyADBTransport
    private let sockets: any ScrcpySocketFactory
    private let serverURL: URL
    private let expectedDigest: String
    private let scid: UInt32
    private let remotePath: String
    private var state: State = .idle
    private var forwardPort: UInt16?
    private var process: (any ScrcpyServerProcess)?
    private var opened: [any ScrcpySocket] = []
    private var pushed = false
    private enum State { case idle, starting, running, stopping }

    public init(adb: any ScrcpyADBTransport, sockets: any ScrcpySocketFactory = NetworkSocketFactory(),
                serverURL: URL, scid: UInt32 = UInt32.random(in: 0...0x7fff_ffff)) {
        self.adb = adb; self.sockets = sockets; self.serverURL = serverURL; self.scid = scid
        self.expectedDigest = Self.serverSHA256
        self.remotePath = String(format: "/data/local/tmp/scrcpy-server-%08x.jar", scid)
    }

    init(adb: any ScrcpyADBTransport, sockets: any ScrcpySocketFactory, serverURL: URL, scid: UInt32, expectedDigest: String) {
        self.adb = adb; self.sockets = sockets; self.serverURL = serverURL; self.scid = scid
        self.expectedDigest = expectedDigest
        self.remotePath = String(format: "/data/local/tmp/scrcpy-server-%08x.jar", scid)
    }

    public func start(configuration: ScrcpyConfiguration = ScrcpyConfiguration()) async throws -> ScrcpyStreams {
        guard state == .idle, process == nil, forwardPort == nil, !pushed else { throw ScrcpySessionError.invalidState }
        guard scid <= 0x7fff_ffff else { throw ScrcpySessionError.invalidConfiguration }
        let arguments = try launchArguments(configuration)
        let bytes = try Data(contentsOf: serverURL)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedDigest else { throw ScrcpySessionError.invalidServerDigest }
        state = .starting
        do {
            pushed = true
            try await adb.push(local: serverURL, remote: remotePath)
            let port = try await adb.forward(abstractSocket: String(format: "scrcpy_%08x", scid))
            forwardPort = port
            process = try await adb.launch(arguments: arguments)
            let videoSocket = try await connectVideoWithRetry(port: port)
            opened.append(videoSocket)
            let video = PacketReader(socket: videoSocket)
            let audioSocket = try await sockets.connect(port: port)
            opened.append(audioSocket)
            let control = try await sockets.connect(port: port)
            opened.append(control)
            let name = try await video.readDeviceName()
            state = .running
            return ScrcpyStreams(deviceName: name, video: video, audio: PacketReader(socket: audioSocket), control: control)
        } catch {
            // Cleanup must outlive cancellation of the startup task.
            let errors = await Task { await self.cleanup() }.value
            state = .idle
            if errors.isEmpty { throw error }
            throw ScrcpySessionError.startupFailed(error, cleanup: errors)
        }
    }

    public func stop() async throws {
        guard state == .running || state == .idle else { throw ScrcpySessionError.invalidState }
        state = .stopping
        let errors = await cleanup()
        state = .idle
        if !errors.isEmpty { throw ScrcpySessionError.cleanupFailed(errors) }
    }

    private func cleanup() async -> [Error] {
        for socket in opened { await socket.close() }
        opened.removeAll()
        var errors: [Error] = []
        if let process {
            do { try await process.stopAndWait(); self.process = nil } catch { errors.append(error) }
        }
        if let port = forwardPort {
            do { try await adb.removeForward(port: port); forwardPort = nil } catch { errors.append(error) }
        }
        // A running cleanup process may still need the jar; do not remove it until stop succeeds.
        if pushed, process == nil {
            do { try await adb.removeFile(remote: remotePath); pushed = false } catch { errors.append(error) }
        }
        return errors
    }

    private func connectVideoWithRetry(port: UInt16) async throws -> any ScrcpySocket {
        for attempt in 0..<50 {
            var socket: (any ScrcpySocket)?
            do {
                try Task.checkCancellation()
                let connected = try await sockets.connect(port: port)
                socket = connected
                try await PacketReader(socket: connected).readDummyByte()
                return connected
            }
            catch {
                await socket?.close()
                if error is CancellationError { throw error }
                if let protocolError = error as? ScrcpyProtocolError, protocolError == .invalidDummyByte { throw error }
                if attempt == 49 { throw error }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        throw ScrcpySessionError.invalidState
    }

    private func launchArguments(_ config: ScrcpyConfiguration) throws -> [String] {
        let profile = config.profile
        guard [.h264, .h265, .av1].contains(profile.videoCodec),
              [.opus, .aac, .flac, .raw].contains(profile.audioCodec) else {
            throw ScrcpySessionError.invalidConfiguration
        }
        func codecName(_ codec: ScrcpyCodec) -> String {
            String(describing: codec)
        }
        var args = ["CLASSPATH=\(remotePath)", "app_process", "/", "com.genymobile.scrcpy.Server",
                    Self.serverVersion, String(format: "scid=%08x", scid), "tunnel_forward=true",
                    "cleanup=true", "stay_awake=\(config.stayAwake)",
                    "video_codec=\(codecName(profile.videoCodec))", "audio_codec=\(codecName(profile.audioCodec))",
                    "video_bit_rate=\(profile.videoBitRate)", "audio_bit_rate=128000", "max_fps=\(profile.maxFPS)"]
        if let options = profile.videoCodecOptions { args.append("video_codec_options=\(options)") }
        if case let .virtual(width, height, dpi) = config.display {
            guard width > 0, height > 0, dpi > 0 else { throw ScrcpySessionError.invalidConfiguration }
            args += ["new_display=\(width)x\(height)/\(dpi)", "vd_destroy_content=false",
                     "vd_system_decorations=\(config.virtualDisplaySystemDecorations)"]
        }
        return args
    }
}
