import ADBKit
import Foundation
import Testing
@testable import AndroidMirrorerApp

private struct FailedPairRunner: ADBCommandRunning {
    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            if command.arguments == ["mdns", "services"] {
                continuation.yield(Data("studio-test _adb-tls-pairing._tcp 192.0.2.1:1234\n".utf8))
                continuation.finish()
            } else {
                continuation.finish(throwing: ADBError.commandFailed(
                    status: 1,
                    message: "protocol fault (couldn't read status message): 192.0.2.1 secret-code private-device"
                ))
            }
        }
    }
}

@MainActor @Test func pairingDiagnosticsContainOnlyAllowlistedValues() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("diagnostics.log")
    let logger = DiagnosticLog(url: url)
    let model = MirrorerViewModel(diagnosticLog: logger)
    let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: FailedPairRunner())
    do {
        try await client.pair(service: WirelessService(name: "studio-test", kind: .pairing),
                              code: "secret-code") { stage in
            await model.record(DiagnosticLog.Event(stage: stage))
        }
        Issue.record("Expected synthetic pairing failure")
    } catch {
        try logger.record(.qrPairFailed, error: error, elapsed: 0.125)
    }
    try logger.record(.qrPairFailed, error: PairingEndpointError.nativeResolutionFailed(code: -65537))
    let pairingFailures: [(ADBPairingFailure, String)] = [
        (.wrongPasswordOrConnectionDropped, "pairing_code_or_connection"),
        (.addressRejected, "pairing_address_rejected"),
        (.pairingClientUnavailable, "pairing_client_unavailable"),
        (.pairingClientStartFailed, "pairing_client_start_failed"),
        (.certificateUnavailable, "pairing_certificate_unavailable"),
        (.unexpectedPeerResponse, "pairing_peer_response"),
        (.unrecognizedReason, "pairing_unrecognized_reason"),
        (.serverRejectedRequest, "pairing_server_rejected"),
        (.serverProtocolViolation, "pairing_server_protocol"),
        (.serverUnreachable, "pairing_server_unreachable")
    ]
    for (failure, _) in pairingFailures { try logger.record(.qrPairFailed, error: failure) }
    let text = try String(contentsOf: url, encoding: .utf8)
    #expect(text.contains("event=pairing.qr.cache_lookup.started"))
    #expect(text.contains("event=pairing.qr.cache_endpoint.ready"))
    #expect(text.contains("event=pairing.qr.handshake.failed"))
    #expect(text.contains("event=pairing.qr.failed error=adb_protocol_fault elapsed_ms=125"))
    #expect(text.contains("event=pairing.qr.failed error=pairing_dns_failed"))
    for (_, category) in pairingFailures {
        #expect(text.contains("event=pairing.qr.failed error=\(category)"))
    }
    #expect(!text.contains("secret-code"))
    #expect(!text.contains("192.0.2.1"))
    #expect(!text.contains("private-device"))
    #expect(!text.contains("studio-test"))
}

@MainActor @Test func diagnosticsStayBoundedAndReportWriteFailure() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("diagnostics.log")
    let logger = DiagnosticLog(url: url, maxBytes: 240)
    for _ in 0..<20 { try logger.record(.sessionStartingVirtual) }
    let data = try Data(contentsOf: url)
    #expect(data.count <= 240)
    #expect(data.last == 10)
    let model = MirrorerViewModel(diagnosticLog: DiagnosticLog(url: url.appendingPathComponent("invalid")))
    model.record(.appStarted)
    #expect(!model.diagnosticWarning.isEmpty)
}

@MainActor @Test func streamDiagnosticsRecordOnlyReasonAndAllowlistedCounters() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("diagnostics.log")
    let logger = DiagnosticLog(url: url)
    try logger.record(.sessionStopping, reason: .panelHidden)
    try logger.record(.sessionStats, metrics: [.maxMainLagMs: 12, .videoPackets: 600, .audioTrims: -1])
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
    #expect(lines[0].hasSuffix(" event=session.stopping reason=panel_hidden"))
    #expect(lines[1].hasSuffix(" event=session.stats video_packets=600 audio_trims=0 max_main_lag_ms=12"))
}
