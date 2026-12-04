import ADBKit
import Foundation
import Testing
@testable import AndroidMirrorerApp

private actor PairingProbe {
    private(set) var calls = 0
    private var continuation: CheckedContinuation<Void, Never>?

    func pair() async {
        calls += 1
        await withCheckedContinuation { continuation = $0 }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor private func waitFor(_ predicate: () -> Bool) async throws {
    for _ in 0..<100 {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out waiting for pairing state")
}

@MainActor @Test func inlineQRIsSharedAndPairingRunsOnce() async throws {
    let suite = "DirectPairingTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).log")
    defer { try? FileManager.default.removeItem(at: log) }
    let stream = AsyncThrowingStream<WirelessDiscoveryEvent, Error>.makeStream()
    let probe = PairingProbe()
    let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"))
    let model = MirrorerViewModel(defaults: defaults, diagnosticLog: DiagnosticLog(url: log), client: client,
                                  discoveryEvents: { stream.stream },
                                  pairService: { _, _, _, _ in await probe.pair() })
    model.setPanelVisible(true)
    #expect(model.pairingQR == nil)
    #expect(!model.showsInlinePairing)
    model.updateDevices([])
    #expect(model.showsInlinePairing)
    let qr = try #require(model.pairingQR)
    model.setPanelVisible(false)
    model.setPairingSheetVisible(true)
    model.setPairingSheetVisible(false)
    model.setPanelVisible(true)
    #expect(model.pairingQR == qr)
    stream.continuation.yield(.services([WirelessService(name: "unrelated", kind: .pairing)]))
    try await Task.sleep(for: .milliseconds(20))
    #expect(await probe.calls == 0)
    let matching = WirelessService(name: qr.serviceName, kind: .pairing)
    stream.continuation.yield(.services([matching]))
    try await waitFor { model.pairingBusy }
    for _ in 0..<100 {
        if await probe.calls > 0 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(await probe.calls == 1)
    stream.continuation.yield(.services([matching]))
    #expect(model.pairingQR == qr)
    await probe.finish()
    try await waitFor { model.pairingAttemptFinished }
    #expect(await probe.calls == 1)
    #expect(model.pairingQR == nil)
    #expect(model.pairingStatus.contains("Waiting"))
    let text = try String(contentsOf: log, encoding: .utf8)
    #expect(!text.contains(qr.password))
    #expect(!text.contains(qr.serviceName))
    model.stopDeviceTracking()
}

@MainActor @Test func trackingLossDoesNotPresentAFalseEmptySnapshot() throws {
    let suite = "DirectPairingTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let stream = AsyncThrowingStream<WirelessDiscoveryEvent, Error>.makeStream()
    let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"))
    let model = MirrorerViewModel(defaults: defaults, client: client, discoveryEvents: { stream.stream })
    model.updateDevices(try DeviceTrackParser.parseSnapshot("abc device\n"))
    model.setPanelVisible(true)
    model.clearDevicesAfterTrackingLoss()
    #expect(!model.hasDeviceSnapshot)
    #expect(model.pairingQR == nil)
    #expect(!model.showsInlinePairing)
    model.stopDeviceTracking()
}

@MainActor @Test func connectedDeviceInvalidatesQRAndLatePairingResult() async throws {
    let suite = "DirectPairingTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let stream = AsyncThrowingStream<WirelessDiscoveryEvent, Error>.makeStream()
    let probe = PairingProbe()
    let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"))
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" }, client: client,
                                  discoveryEvents: { stream.stream },
                                  pairService: { _, _, _, _ in await probe.pair() })
    model.updateDevices([])
    model.setPanelVisible(true)
    let qr = try #require(model.pairingQR)
    stream.continuation.yield(.services([WirelessService(name: qr.serviceName, kind: .pairing)]))
    try await waitFor { model.pairingBusy }
    for _ in 0..<100 {
        if await probe.calls > 0 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(await probe.calls == 1)
    model.updateDevices(try DeviceTrackParser.parseSnapshot("abc device model:Pixel\n"))
    #expect(model.pairingQR == nil)
    #expect(!model.showsInlinePairing)
    #expect(model.selectedDeviceSerial == nil)
    model.enrollDevice("abc")
    await probe.finish()
    try await waitFor { !model.pairingBusy }
    try await waitFor { model.status == .connectedIdle }
    #expect(model.status == .connectedIdle)
    #expect(model.pairingStatus.isEmpty)
    #expect(!model.pairingAttemptFinished)
    model.stopDeviceTracking()
}

@MainActor @Test func failedPairingRequiresNewQRAndDoesNotExposeError() async throws {
    let suite = "DirectPairingTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let stream = AsyncThrowingStream<WirelessDiscoveryEvent, Error>.makeStream()
    let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"))
    let model = MirrorerViewModel(defaults: defaults, client: client,
                                  discoveryEvents: { stream.stream },
                                  pairService: { _, _, code, _ in
        throw NSError(domain: code, code: 1)
    })
    model.updateDevices([])
    model.setPanelVisible(true)
    let qr = try #require(model.pairingQR)
    stream.continuation.yield(.services([WirelessService(name: qr.serviceName, kind: .pairing)]))
    try await waitFor { model.pairingAttemptFinished }
    #expect(model.pairingQR == nil)
    #expect(!model.pairingStatus.contains(qr.password))
    model.setPanelVisible(false)
    model.setPanelVisible(true)
    #expect(model.pairingQR == nil)
    model.newPairingQR()
    #expect(model.pairingQR != nil && model.pairingQR != qr)
    model.stopDeviceTracking()
}
