import ADBKit
import Foundation
import MediaPipeline
import ScrcpyCore

@MainActor
final class DiagnosticLog {
    enum Event: String {
        case appStarted = "app.started"
        case trackingStarted = "adb.tracking.started"
        case trackingFailed = "adb.tracking.failed"
        case trackingRecoveryWaiting = "adb.tracking.recovery.waiting"
        case trackingRecoveryResumed = "adb.tracking.recovery.resumed"
        case trackingRecoveryExhausted = "adb.tracking.recovery.exhausted"
        case discoveryStarted = "wireless.discovery.started"
        case pairingDiscoveryReady = "wireless.pairing_discovery.ready"
        case connectDiscoveryReady = "wireless.connect_discovery.ready"
        case pairingDiscoveryWaiting = "wireless.pairing_discovery.waiting"
        case connectDiscoveryWaiting = "wireless.connect_discovery.waiting"
        case discoveryFailed = "wireless.discovery.failed"
        case qrCreated = "pairing.qr.created"
        case qrServiceMatched = "pairing.qr.service_matched"
        case qrCacheLookupStarted = "pairing.qr.cache_lookup.started"
        case qrCacheLookupFailed = "pairing.qr.cache_lookup.failed"
        case qrCacheEndpointReady = "pairing.qr.cache_endpoint.ready"
        case qrCacheMiss = "pairing.qr.cache.miss"
        case qrNativeResolutionStarted = "pairing.qr.native_resolution.started"
        case qrNativeResolutionFailed = "pairing.qr.native_resolution.failed"
        case qrNativeEndpointReady = "pairing.qr.native_endpoint.ready"
        case qrHandshakeStarted = "pairing.qr.handshake.started"
        case qrHandshakeFailed = "pairing.qr.handshake.failed"
        case qrPaired = "pairing.qr.handshake.paired"
        case qrPairStarted = "pairing.qr.started"
        case qrPairSucceeded = "pairing.qr.succeeded"
        case qrPairFailed = "pairing.qr.failed"
        case codePairStarted = "pairing.code.started"
        case codePairSucceeded = "pairing.code.succeeded"
        case codePairFailed = "pairing.code.failed"
        case connectStarted = "wireless.connect.started"
        case connectSucceeded = "wireless.connect.succeeded"
        case connectFailed = "wireless.connect.failed"
        case reconnectStarted = "wireless.reconnect.started"
        case reconnectSucceeded = "wireless.reconnect.succeeded"
        case reconnectFailed = "wireless.reconnect.failed"
        case reconnectExhausted = "wireless.reconnect.exhausted"
        case sessionStartingVirtual = "session.virtual.starting"
        case sessionStartingMain = "session.main.starting"
        case sessionStarted = "session.started"
        case sessionStartFailed = "session.start.failed"
        case sessionStopping = "session.stopping"
        case sessionStats = "session.stats"
        case sessionStopped = "session.stopped"
        case sessionCleanupFailed = "session.cleanup.failed"
        case sessionDisconnected = "session.disconnected"
        case sessionFailed = "session.failed"
        case videoReady = "session.video.ready"
        case appLaunchRequested = "session.app_launch.requested"
        case appResolveStarted = "session.app_resolve.started"
        case appResolved = "session.app_resolve.succeeded"
        case appResolveFailed = "session.app_resolve.failed"
        case audioReady = "session.audio.ready"
        case audioUnavailable = "session.audio.unavailable"
        init(stage: QRPairingStage) {
            switch stage {
            case .cacheLookupStarted: self = .qrCacheLookupStarted
            case .cacheLookupFailed: self = .qrCacheLookupFailed
            case .cacheEndpointReady: self = .qrCacheEndpointReady
            case .cacheMiss: self = .qrCacheMiss
            case .nativeResolutionStarted: self = .qrNativeResolutionStarted
            case .nativeResolutionFailed: self = .qrNativeResolutionFailed
            case .nativeEndpointReady: self = .qrNativeEndpointReady
            case .handshakeStarted: self = .qrHandshakeStarted
            case .handshakeFailed: self = .qrHandshakeFailed
            case .paired: self = .qrPaired
            }
        }
    }

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Android Mirrorer/diagnostics.log")
    }

    private let url: URL
    private let maxBytes: Int

    init(url: URL = DiagnosticLog.defaultURL, maxBytes: Int = 256 * 1024) {
        self.url = url
        self.maxBytes = maxBytes
    }

    /// Allowlisted categories for why a stream stopped.
    enum StopReason: String {
        case user
        case panelHidden = "panel_hidden"
        case windowClosed = "window_closed"
        case disconnected
        case error
        case appQuit = "app_quit"
    }

    /// Allowlisted numeric stream counters; no identifiers or content.
    enum Metric: String, CaseIterable {
        case videoPackets = "video_packets"
        case videoKilobytes = "video_kb"
        case framesDecoded = "frames_decoded"
        case framesSubmitted = "frames_submitted"
        case framesRendered = "frames_rendered"
        case audioPackets = "audio_packets"
        case audioUnderruns = "audio_underruns"
        case audioTrims = "audio_trims"
        case maxVideoReadGapMs = "max_video_read_gap_ms"
        case maxMainLagMs = "max_main_lag_ms"
        case maxVideoQueueDelayMs = "max_video_queue_delay_ms"
        case maxAudioQueueDelayMs = "max_audio_queue_delay_ms"
        case maxFPS = "max_fps"
    }

    func record(_ event: Event, error: Error? = nil, elapsed: TimeInterval? = nil,
                reason: StopReason? = nil, metrics: [Metric: Int] = [:]) throws {
        var line = "\(ISO8601DateFormatter().string(from: Date())) event=\(event.rawValue)"
        if let reason { line += " reason=\(reason.rawValue)" }
        for metric in Metric.allCases {
            if let value = metrics[metric] { line += " \(metric.rawValue)=\(max(0, value))" }
        }
        if let error { line += " error=\(Self.errorCategory(error))" }
        if let elapsed, elapsed.isFinite {
            let milliseconds = Int((min(max(elapsed, 0), 86_400) * 1_000).rounded())
            line += " elapsed_ms=\(milliseconds)"
        }
        let entry = Data((line + "\n").utf8)
        guard entry.count <= maxBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: url.path) {
            guard let size = (try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue else {
                throw CocoaError(.fileReadUnknown)
            }
            if size > maxBytes - entry.count {
                try entry.write(to: url, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                return
            }
        } else if !fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            throw CocoaError(.fileWriteUnknown)
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let file = try FileHandle(forWritingTo: url)
        defer { file.closeFile() }
        try file.seekToEnd()
        try file.write(contentsOf: entry)
    }

    private static func errorCategory(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let error = error as? ADBPairingFailure {
            switch error {
            case .wrongPasswordOrConnectionDropped: return "pairing_code_or_connection"
            case .addressRejected: return "pairing_address_rejected"
            case .pairingClientUnavailable: return "pairing_client_unavailable"
            case .pairingClientStartFailed: return "pairing_client_start_failed"
            case .certificateUnavailable: return "pairing_certificate_unavailable"
            case .unexpectedPeerResponse: return "pairing_peer_response"
            case .unrecognizedReason: return "pairing_unrecognized_reason"
            case .serverRejectedRequest: return "pairing_server_rejected"
            case .serverProtocolViolation: return "pairing_server_protocol"
            case .serverUnreachable: return "pairing_server_unreachable"
            }
        }
        if let error = error as? PairingEndpointError {
            switch error {
            case .unusableADBEndpoint: return "pairing_cache_unusable"
            case .ambiguousADBEndpoint: return "pairing_cache_ambiguous"
            case .nativeResolutionTimedOut: return "pairing_dns_timeout"
            case .nativeResolutionFailed: return "pairing_dns_failed"
            case .nativeNoIPv4Address: return "pairing_no_ipv4"
            case .nativeAmbiguousAddress: return "pairing_ipv4_ambiguous"
            }
        }
        if let error = error as? VirtualDisplayApp.ResolutionError {
            switch error {
            case .notFound: return "app_not_found"
            case .ambiguous: return "app_ambiguous"
            case .listingFailed: return "app_list_failed"
            }
        }
        if let error = error as? ScrcpySessionError {
            switch error {
            case .invalidState: return "scrcpy_invalid_state"
            case .invalidConfiguration: return "scrcpy_invalid_configuration"
            case .invalidServerDigest: return "scrcpy_server_digest"
            case .cleanupFailed: return "scrcpy_cleanup_failed"
            case .startupFailed: return "scrcpy_startup_failed"
            }
        }
        if let error = error as? ScrcpyProtocolError {
            switch error {
            case .unexpectedEOF: return "scrcpy_unexpected_eof"
            case .invalidDummyByte: return "scrcpy_invalid_handshake"
            case .invalidDeviceName: return "scrcpy_invalid_device_name"
            case .invalidCodec: return "scrcpy_invalid_codec"
            case .streamDisabled: return "scrcpy_stream_disabled"
            case .streamError: return "scrcpy_stream_error"
            case .invalidPacketSize: return "scrcpy_invalid_packet_size"
            case .invalidControlValue: return "scrcpy_invalid_control_value"
            case .concurrentRead: return "scrcpy_concurrent_read"
            }
        }
        if let error = error as? MediaPipelineError {
            switch error {
            case .invalidData: return "media_invalid_data"
            case .unsupported: return "media_unsupported"
            case .operationFailed: return "media_operation_failed"
            case .unavailable: return "media_unavailable"
            }
        }
        guard let error = error as? ADBError else { return "other" }
        switch error {
        case .executableNotFound: return "adb_unavailable"
        case .invalidInput: return "adb_invalid_input"
        case .invalidTrackingData: return "adb_tracking_data"
        case .trackingEnded: return "adb_tracking_ended"
        case .timedOut: return "adb_timeout"
        case .commandFailed(_, let message):
            return message.contains("protocol fault") ? "adb_protocol_fault" : "adb_command_failed"
        }
    }
}
