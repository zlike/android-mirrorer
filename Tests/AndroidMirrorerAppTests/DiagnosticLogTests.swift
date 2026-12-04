import ADBKit
import Foundation
import Testing
@testable import AndroidMirrorerApp

private struct FailedPairRunner: ADBCommandRunning {
    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: ADBError.commandFailed(
                status: 1,
                message: "protocol fault (couldn't read status message): 192.0.2.1 secret-code private-device"
            ))
        }
    }
}

@MainActor @Test func pairingDiagnosticsContainOnlyAllowlistedValues() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("diagnostics.log")
    let logger = DiagnosticLog(url: url)
    let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: FailedPairRunner())
    do {
        try await client.pair(address: "192.0.2.1:1234", code: "secret-code")
        Issue.record("Expected synthetic pairing failure")
    } catch {
        try logger.record(.qrPairFailed, error: error, elapsed: 0.125)
    }
    let text = try String(contentsOf: url, encoding: .utf8)
    #expect(text.contains("event=pairing.qr.failed error=adb_protocol_fault elapsed_ms=125"))
    #expect(!text.contains("secret-code"))
    #expect(!text.contains("192.0.2.1"))
    #expect(!text.contains("private-device"))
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
