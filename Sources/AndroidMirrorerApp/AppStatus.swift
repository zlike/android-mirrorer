import ADBKit
import AppKit
import Foundation

enum AppStatus: Equatable {
    case disconnected
    case connectedIdle
    case streaming
    case error(String)

    var symbolName: String {
        switch self {
        case .disconnected: "iphone.slash"
        case .connectedIdle: "iphone"
        case .streaming: "rectangle.on.rectangle"
        case .error: "exclamationmark.triangle"
        }
    }

    var label: String {
        switch self {
        case .disconnected: "No device connected"
        case .connectedIdle: "Connected · idle"
        case .streaming: "Mirroring"
        case .error(let message): message
        }
    }
}

enum DisplayMode: String, CaseIterable, Identifiable {
    case virtual = "Virtual"
    case main = "Main"

    var id: String { rawValue }
}

@MainActor
final class MirrorerViewModel: ObservableObject {
    @Published var status: AppStatus = .disconnected
    @Published var displayMode: DisplayMode
    @Published var isPinned = false
    @Published var isMuted = false
    @Published var isScreenOff = false
    @Published var selectedDeviceName: String?
    @Published var devices: [ADBDevice] = []
    @Published var selectedDeviceSerial: String?
    @Published var videoView: NSView?
    /// Decoded stream size in pixels; follows device rotation.
    @Published var videoPixelSize: CGSize?
    @Published var previewSize: CGSize = .zero
    @Published var isStarting = false
    @Published var isStopping = false
    @Published var audioStatus = ""
    @Published var wirelessServices: [WirelessService] = []
    @Published var wirelessStatus = ""
    @Published var diagnosticWarning = ""
    @Published private(set) var hasDeviceSnapshot = false
    @Published private(set) var pairingQR: QRPairing?
    @Published private(set) var pairingStatus = ""
    @Published private(set) var pairingBusy = false
    @Published private(set) var pairingAttemptFinished = false
    private var pairingGeneration = 0
    private var panelVisible = false
    private var pairingSheetVisible = false
    weak var coordinator: StreamCoordinator?
    private(set) var adbClient: ADBClient?
    private var trackingTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private let recoveryDelays: [Duration]
    private let serverProbe: @Sendable (UInt16) async -> Bool
    private var wirelessTask: Task<Void, Never>?
    private var reconnectEventsTask: Task<Void, Never>?
    private var reconnect: WirelessReconnect?
    private let defaults: UserDefaults
    private let diagnosticLog: DiagnosticLog
    private let discoveryEvents: @Sendable () -> AsyncThrowingStream<WirelessDiscoveryEvent, Error>
    private let pairService: @Sendable (ADBClient, WirelessService, String, @escaping @Sendable (QRPairingStage) async -> Void) async throws -> Void
    private let approvedServicesKey = "approvedWirelessServiceIDs"

    init(defaults: UserDefaults = .standard, diagnosticLog: DiagnosticLog = DiagnosticLog(),
         recoveryDelays: [Duration] = TrackingRecovery.defaultDelays,
         serverProbe: @escaping @Sendable (UInt16) async -> Bool = { await ADBServerProbe.isRunning(port: $0) },
         client: ADBClient? = nil,
         discoveryEvents: @escaping @Sendable () -> AsyncThrowingStream<WirelessDiscoveryEvent, Error> = { WirelessDiscovery().events() },
         pairService: @escaping @Sendable (ADBClient, WirelessService, String, @escaping @Sendable (QRPairingStage) async -> Void) async throws -> Void = { client, service, code, stage in
             _ = try await client.pair(service: service, code: code, onStage: stage)
         }) {
        self.defaults = defaults
        self.diagnosticLog = diagnosticLog
        self.recoveryDelays = recoveryDelays
        self.serverProbe = serverProbe
        self.adbClient = client
        self.discoveryEvents = discoveryEvents
        self.pairService = pairService
        displayMode = DisplayMode(
            rawValue: defaults.string(forKey: "defaultDisplayMode") ?? DisplayMode.virtual.rawValue
        ) ?? .virtual
    }

    func record(_ event: DiagnosticLog.Event, error: Error? = nil, elapsed: TimeInterval? = nil,
                reason: DiagnosticLog.StopReason? = nil, metrics: [DiagnosticLog.Metric: Int] = [:]) {
        do {
            try diagnosticLog.record(event, error: error, elapsed: elapsed, reason: reason, metrics: metrics)
            diagnosticWarning = ""
        } catch {
            diagnosticWarning = "Diagnostic logging is unavailable. Check access to ~/Library/Logs/Android Mirrorer."
        }
    }

    var hasActiveStream: Bool {
        status == .streaming
    }

    func startDeviceTracking() {
        guard trackingTask == nil else { return }
        record(.trackingStarted)
        do {
            let path = defaults.string(forKey: "adbPathOverride") ?? ""
            let client = try ADBClient(executable: path.isEmpty ? nil : URL(fileURLWithPath: path))
            adbClient = client
            if !approvedWirelessIDs.isEmpty {
                startWirelessDiscovery()
            }
            trackingTask = Task { [weak self] in
                var receivedSnapshot = false
                do {
                    for try await devices in client.trackDevices() {
                        guard let self else { return }
                        receivedSnapshot = true
                        self.updateDevices(devices)
                    }
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.trackingTask = nil
                    self.hasDeviceSnapshot = false
                    self.invalidatePairing()
                    self.record(.trackingFailed, error: error)
                    // Only a previously healthy stream is recovered, so a server that
                    // keeps ending tracking immediately cannot cause a restart loop.
                    if receivedSnapshot, case ADBError.trackingEnded = error {
                        self.beginTrackingRecovery()
                    } else {
                        self.status = .error(error.localizedDescription)
                    }
                }
            }
        } catch {
            hasDeviceSnapshot = false
            invalidatePairing()
            record(.trackingFailed, error: error)
            status = .error(error.localizedDescription)
        }
    }

    func stopDeviceTracking() {
        hasDeviceSnapshot = false
        invalidatePairing()
        recoveryTask?.cancel()
        recoveryTask = nil
        trackingTask?.cancel()
        trackingTask = nil
        stopWirelessDiscovery()
    }

    /// Resumes tracking when an ADB server restarted elsewhere (for example from Terminal)
    /// is listening again. Never starts a server; Retry remains the explicit way to do so.
    private func beginTrackingRecovery() {
        updateDevices([])
        hasDeviceSnapshot = false
        invalidatePairing()
        guard let port = try? ADBServerEndpoint.environment().port else {
            status = .error(ADBError.trackingEnded.localizedDescription)
            return
        }
        record(.trackingRecoveryWaiting)
        status = .error("ADB server stopped. Waiting for it to restart; Retry starts it now.")
        let probe = serverProbe
        recoveryTask = Task { [weak self] in
            let running = await TrackingRecovery.waitForServer(delays: self?.recoveryDelays ?? []) {
                await probe(port)
            }
            guard !Task.isCancelled, let self else { return }
            self.recoveryTask = nil
            if running {
                self.record(.trackingRecoveryResumed)
                self.startDeviceTracking()
            } else {
                self.record(.trackingRecoveryExhausted)
                self.status = .error("ADB server is not running. Click Retry to start it.")
            }
        }
    }

    var approvedWirelessIDs: Set<String> {
        Set(defaults.stringArray(forKey: approvedServicesKey) ?? [])
    }

    func startWirelessDiscovery() {
        guard wirelessTask == nil, let client = adbClient else { return }
        record(.discoveryStarted)
        let reconnect = WirelessReconnect(client: client)
        self.reconnect = reconnect
        let approved = approvedWirelessIDs
        reconnectEventsTask = Task { [weak self] in
            for await event in reconnect.events {
                guard let self else { return }
                switch event {
                case .connecting(_, let attempt):
                    self.record(.reconnectStarted)
                    self.wirelessStatus = "Reconnecting over Wi-Fi (attempt \(attempt))."
                case .connected:
                    self.record(.reconnectSucceeded)
                    self.wirelessStatus = "Wi-Fi connection established."
                case .failed(_, _, let reason):
                    self.record(.reconnectFailed)
                    self.wirelessStatus = "Wi-Fi reconnect failed: \(reason)"
                case .exhausted:
                    self.record(.reconnectExhausted)
                    self.wirelessStatus = "Wi-Fi reconnect paused until the service changes."
                }
            }
        }
        let discoveryEvents = self.discoveryEvents
        wirelessTask = Task { [weak self] in
            await reconnect.setApprovedServiceIDs(approved)
            do {
                for try await event in discoveryEvents() {
                    guard let self else { return }
                    switch event {
                    case .services(let services):
                        self.wirelessServices = services
                        self.pairMatchingQR()
                        await reconnect.update(services)
                    case .waiting(let kind, let reason):
                        self.record(kind == .pairing ? .pairingDiscoveryWaiting : .connectDiscoveryWaiting)
                        self.wirelessStatus = "Wireless discovery is waiting: \(reason)"
                    case .ready(let kind):
                        self.record(kind == .pairing ? .pairingDiscoveryReady : .connectDiscoveryReady)
                        self.wirelessStatus = ""
                    }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.record(.discoveryFailed, error: error)
                self.wirelessStatus = "Wireless discovery failed: \(error.localizedDescription)"
                self.wirelessTask = nil
                self.reconnectEventsTask?.cancel()
                self.reconnectEventsTask = nil
                self.reconnect = nil
                self.wirelessServices = []
                await reconnect.stop()
            }
        }
    }

    func rememberWirelessService(_ service: WirelessService) {
        guard service.kind == .connect else { return }
        var ids = approvedWirelessIDs
        ids.insert(service.id)
        defaults.set(Array(ids).sorted(), forKey: approvedServicesKey)
        if let reconnect {
            Task { await reconnect.setApprovedServiceIDs(ids) }
        }
    }

    func forgetWirelessServices() {
        defaults.removeObject(forKey: approvedServicesKey)
        if let reconnect {
            Task { await reconnect.setApprovedServiceIDs([]) }
        }
    }

    func stopWirelessDiscoveryIfUnneeded() {
        if approvedWirelessIDs.isEmpty && !pairingSheetVisible && pairingQR == nil {
            stopWirelessDiscovery()
        }
    }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        startInlinePairingIfNeeded()
    }

    func setPairingSheetVisible(_ visible: Bool) {
        pairingSheetVisible = visible
        if visible {
            startWirelessDiscovery()
        } else {
            stopWirelessDiscoveryIfUnneeded()
        }
    }

    func startInlinePairingIfNeeded() {
        guard panelVisible, hasDeviceSnapshot, devices.isEmpty, status == .disconnected,
              adbClient != nil, pairingQR == nil, !pairingBusy, !pairingAttemptFinished else { return }
        newPairingQR()
    }

    func newPairingQR() {
        guard adbClient != nil, !pairingBusy else { return }
        pairingGeneration += 1
        pairingAttemptFinished = false
        pairingStatus = ""
        pairingQR = QRPairing.generate()
        record(.qrCreated)
        startWirelessDiscovery()
        pairMatchingQR()
    }

    func beginPairingOperation() -> Bool {
        guard !pairingBusy else { return false }
        pairingBusy = true
        return true
    }

    func endPairingOperation() {
        pairingBusy = false
        pairMatchingQR()
    }

    private func invalidatePairing() {
        pairingGeneration += 1
        pairingQR = nil
        pairingAttemptFinished = false
        pairingStatus = ""
        stopWirelessDiscoveryIfUnneeded()
    }

    private func pairMatchingQR() {
        guard let qr = pairingQR, let client = adbClient, !pairingBusy,
              let service = wirelessServices.first(where: { qr.matches($0) }) else { return }
        pairingBusy = true
        let generation = pairingGeneration
        pairingStatus = "Pairing…"
        record(.qrServiceMatched)
        record(.qrPairStarted)
        let started = Date()
        let pairService = self.pairService
        Task { [weak self] in
            guard let self else { return }
            do {
                try await pairService(client, service, qr.password) { [weak self] stage in
                    await self?.record(DiagnosticLog.Event(stage: stage))
                }
                self.record(.qrPairSucceeded, elapsed: Date().timeIntervalSince(started))
                if self.pairingGeneration == generation {
                    self.pairingStatus = "Paired. Waiting for the phone to connect. If it does not, choose a connection in Pair…."
                }
            } catch {
                self.record(.qrPairFailed, error: error, elapsed: Date().timeIntervalSince(started))
                if self.pairingGeneration == generation {
                    self.pairingStatus = "Pairing failed. Try a new QR code or use Pair…."
                }
            }
            if self.pairingGeneration == generation {
                self.pairingQR = nil
                self.pairingAttemptFinished = true
            }
            self.pairingBusy = false
            self.stopWirelessDiscoveryIfUnneeded()
            self.startInlinePairingIfNeeded()
        }
    }

    private func stopWirelessDiscovery() {
        wirelessTask?.cancel()
        wirelessTask = nil
        reconnectEventsTask?.cancel()
        reconnectEventsTask = nil
        if let reconnect {
            Task { await reconnect.stop() }
        }
        reconnect = nil
        wirelessServices = []
    }

    func retryDeviceTracking() {
        recoveryTask?.cancel()
        recoveryTask = nil
        if trackingTask == nil {
            startDeviceTracking()
        } else {
            refreshDeviceStatus()
        }
    }

    func selectDevice(_ serial: String) {
        selectedDeviceSerial = serial
        refreshSelectedDevice()
    }

    func updateDevices(_ devices: [ADBDevice]) {
        if hasActiveStream, !devices.contains(where: { $0.serial == selectedDeviceSerial && $0.isReady }) {
            coordinator?.deviceDisconnected()
        }
        self.devices = devices
        hasDeviceSnapshot = true
        if !devices.isEmpty { invalidatePairing() }
        if !devices.contains(where: { $0.serial == selectedDeviceSerial }) {
            selectedDeviceSerial = devices.first(where: \.isReady)?.serial ?? devices.first?.serial
        }
        refreshSelectedDevice()
        startInlinePairingIfNeeded()
    }

    func refreshDeviceStatus() {
        status = .disconnected
        refreshSelectedDevice()
    }

    private func refreshSelectedDevice() {
        guard !hasActiveStream else { return }
        guard let device = devices.first(where: { $0.serial == selectedDeviceSerial }) else {
            selectedDeviceName = nil
            status = .disconnected
            return
        }
        selectedDeviceName = device.properties["model"]?.replacingOccurrences(of: "_", with: " ") ?? device.serial
        switch device.state {
        case "device": status = .connectedIdle
        case "unauthorized": status = .error("Authorize USB or Wireless Debugging on your phone.")
        default: status = .error("Device \(device.serial) is \(device.state).")
        }
    }
}
