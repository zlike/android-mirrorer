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

    static let defaultsKey = "defaultDisplayMode"
    static func resolved(_ value: String?) -> DisplayMode {
        value.flatMap(DisplayMode.init(rawValue:)) ?? .main
    }

    var id: String { rawValue }
}

private struct DeviceEnrollment: Codable, Equatable {
    let selector: String
    let hardwareSerial: String?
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
    @Published private(set) var hasEnrollment = false
    @Published private(set) var isIdentifyingDevice = false
    @Published private(set) var isForgettingDevice = false
    @Published private(set) var unverifiedCandidate: String?
    @Published private(set) var deviceMessage = ""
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
    @Published private(set) var automaticMirroringPaused = false
    weak var coordinator: StreamCoordinator?
    var automaticMirroring: AutomaticMirroringController?
    var onDevicesChanged: (([ADBDevice]) -> Void)?
    var onTrackingEnded: (() -> Void)?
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
    private let enrollmentKey = "singleDeviceEnrollmentV1"
    private let migrationKey = "singleDeviceMigrationV1"
    private var enrollment: DeviceEnrollment?
    private var identityTask: Task<Void, Never>?
    private var identityGeneration = UUID()
    private(set) var enrollmentGeneration = UUID()
    private var identifyingDevice: ADBDevice?
    private var unverifiedCandidateDevice: ADBDevice?
    private let identityOverride: (@Sendable (ADBDevice) async throws -> String)?

    init(defaults: UserDefaults = .standard, diagnosticLog: DiagnosticLog = DiagnosticLog(),
         recoveryDelays: [Duration] = TrackingRecovery.defaultDelays,
         serverProbe: @escaping @Sendable (UInt16) async -> Bool = { await ADBServerProbe.isRunning(port: $0) },
         identity: (@Sendable (ADBDevice) async throws -> String)? = nil,
         client: ADBClient? = nil,
         discoveryEvents: @escaping @Sendable () -> AsyncThrowingStream<WirelessDiscoveryEvent, Error> = { WirelessDiscovery().events() },
         pairService: @escaping @Sendable (ADBClient, WirelessService, String, @escaping @Sendable (QRPairingStage) async -> Void) async throws -> Void = { client, service, code, stage in
             _ = try await client.pair(service: service, code: code, onStage: stage)
         }) {
        self.defaults = defaults
        self.diagnosticLog = diagnosticLog
        self.recoveryDelays = recoveryDelays
        self.serverProbe = serverProbe
        self.identityOverride = identity
        self.adbClient = client
        self.discoveryEvents = discoveryEvents
        self.pairService = pairService
        displayMode = DisplayMode.resolved(defaults.string(forKey: DisplayMode.defaultsKey))
        if !defaults.bool(forKey: migrationKey) {
            defaults.removeObject(forKey: approvedServicesKey)
            defaults.set(true, forKey: migrationKey)
        }
        if let data = defaults.data(forKey: enrollmentKey) {
            do {
                enrollment = try JSONDecoder().decode(DeviceEnrollment.self, from: data)
                hasEnrollment = true
            } catch {
                deviceMessage = "The saved device could not be read. Forget it before enrolling again."
                hasEnrollment = true
            }
        }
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

    var showsInlinePairing: Bool {
        status == .disconnected && hasDeviceSnapshot && devices.isEmpty && !isStarting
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
                        guard !Task.isCancelled, let self else { return }
                        receivedSnapshot = true
                        self.updateDevices(devices)
                    }
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.trackingTask = nil
                    self.hasDeviceSnapshot = false
                    self.invalidatePairing()
                    self.onTrackingEnded?()
                    self.record(.trackingFailed, error: error)
                    // Only a previously healthy stream is recovered, so a server that
                    // keeps ending tracking immediately cannot cause a restart loop.
                    if receivedSnapshot, case ADBError.trackingEnded = error {
                        self.beginTrackingRecovery()
                    } else {
                        self.clearDevicesAfterTrackingLoss()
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
        onTrackingEnded?()
        invalidateIdentity()
        recoveryTask?.cancel()
        recoveryTask = nil
        trackingTask?.cancel()
        trackingTask = nil
        stopWirelessDiscovery()
    }

    /// Resumes tracking when an ADB server restarted elsewhere (for example from Terminal)
    /// is listening again. Never starts a server; Retry remains the explicit way to do so.
    private func beginTrackingRecovery() {
        clearDevicesAfterTrackingLoss()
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

    func clearDevicesAfterTrackingLoss() {
        updateDevices([], isSnapshot: false)
        invalidatePairing()
        onTrackingEnded?()
    }

    var approvedWirelessIDs: Set<String> {
        guard enrollment?.hardwareSerial != nil else { return [] }
        return Set(defaults.stringArray(forKey: approvedServicesKey) ?? [])
    }

    func startWirelessDiscovery() {
        guard wirelessTask == nil, let client = adbClient else { return }
        record(.discoveryStarted)
        let reconnect = WirelessReconnect(client: client)
        self.reconnect = reconnect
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
            guard let self, !Task.isCancelled else { return }
            await reconnect.setApprovedServiceIDs(self.approvedWirelessIDs)
            do {
                for try await event in discoveryEvents() {
                    guard !Task.isCancelled else { return }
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
                guard !Task.isCancelled else { return }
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

    func rememberWirelessService(_ service: WirelessService) async {
        guard service.kind == .connect, let enrollment, enrollment.hardwareSerial != nil,
              selectedDeviceSerial == enrollment.selector, service.adbAddress == enrollment.selector else {
            wirelessStatus = "Enroll and verify this Wi-Fi transport before allowing reconnect."
            return
        }
        let ids: Set<String> = [service.id]
        defaults.set(Array(ids).sorted(), forKey: approvedServicesKey)
        await reconnect?.setApprovedServiceIDs(ids)
    }

    func forgetWirelessServices() async {
        defaults.removeObject(forKey: approvedServicesKey)
        await reconnect?.setApprovedServiceIDs([])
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
            updateDevices(devices)
        }
    }

    func canConnect(to address: String) -> Bool {
        !isForgettingDevice && (!hasEnrollment || enrollment?.selector == address)
    }

    func canCompleteConnection(to address: String, generation: UUID) -> Bool {
        enrollmentGeneration == generation && canConnect(to: address)
    }

    func enrollDevice(_ serial: String) {
        guard !hasEnrollment, !isIdentifyingDevice, !isForgettingDevice,
              let device = uniqueReadyDevice(serial) else { return }
        identify(device, enrolling: true)
    }

    func confirmUnverifiedDevice() {
        guard let candidate = unverifiedCandidateDevice,
              uniqueReadyDevice(candidate.serial) == candidate else {
            unverifiedCandidate = nil
            unverifiedCandidateDevice = nil
            deviceMessage = "The device changed. Select it again."
            return
        }
        if hasEnrollment, enrollment?.selector != candidate.serial { return }
        if !hasEnrollment {
            guard saveEnrollment(DeviceEnrollment(selector: candidate.serial, hardwareSerial: nil)) else { return }
        }
        unverifiedCandidate = nil
        unverifiedCandidateDevice = nil
        selectedDeviceSerial = candidate.serial
        deviceMessage = "Device identity is unverified. Confirm again after disconnecting or restarting."
        refreshSelectedDevice()
    }

    func cancelUnverifiedDevice() {
        unverifiedCandidate = nil
        unverifiedCandidateDevice = nil
    }

    func forgetDevice() async {
        guard !isForgettingDevice else { return }
        isForgettingDevice = true
        defer { isForgettingDevice = false }
        enrollmentGeneration = UUID()
        invalidateIdentity()
        selectedDeviceSerial = nil
        await reconnect?.setApprovedServiceIDs([])
        if let coordinator, coordinator.hasSession {
            pauseAutomaticMirroring()
            await coordinator.stop(reason: .user)
            guard !coordinator.hasSession else {
                deviceMessage = "Could not stop the current session. The enrolled device was not forgotten."
                await reconnect?.setApprovedServiceIDs(approvedWirelessIDs)
                return
            }
        }
        await forgetWirelessServices()
        defaults.removeObject(forKey: enrollmentKey)
        enrollment = nil
        hasEnrollment = false
        selectedDeviceSerial = nil
        deviceMessage = "Device forgotten in this app. ADB pairing remains on the phone and shared server."
        refreshSelectedDevice()
    }

    func pauseAutomaticMirroring() {
        automaticMirroring?.pause()
        automaticMirroringPaused = true
    }

    func requestManualStart() {
        guard let coordinator, !coordinator.hasSession, !isStarting, !isStopping,
              adbClient != nil, let serial = selectedDeviceSerial, isEligible(serial) else { return }
        automaticMirroring?.manualStart()
        automaticMirroringPaused = false
        coordinator.requestStart()
    }

    func updateDevices(_ devices: [ADBDevice], isSnapshot: Bool = true) {
        let previouslySelected = selectedDeviceSerial
        self.devices = devices
        if let identifyingDevice, uniqueReadyDevice(identifyingDevice.serial) != identifyingDevice {
            invalidateIdentity()
            deviceMessage = "The device changed. Select it again."
        }
        if let serial = previouslySelected, uniqueReadyDevice(serial) == nil {
            invalidateIdentity()
            selectedDeviceSerial = nil
            coordinator?.deviceDisconnected()
        }
        hasDeviceSnapshot = isSnapshot
        if !devices.isEmpty { invalidatePairing() }
        if let candidate = unverifiedCandidateDevice, uniqueReadyDevice(candidate.serial) != candidate {
            cancelUnverifiedDevice()
        }
        if let enrollment, selectedDeviceSerial == nil, !isIdentifyingDevice, !isForgettingDevice,
           unverifiedCandidate == nil, let device = uniqueReadyDevice(enrollment.selector) {
            if enrollment.hardwareSerial == nil {
                unverifiedCandidateDevice = device
                unverifiedCandidate = device.serial
                deviceMessage = "Confirm this unverified transport before using it again."
            } else {
                identify(device, enrolling: false)
            }
        }
        if let enrollment, devices.filter({ $0.serial == enrollment.selector }).count > 1 {
            deviceMessage = "The enrolled transport is ambiguous. Disconnect the duplicate and retry."
        } else if hasEnrollment, !devices.isEmpty,
                  !devices.contains(where: { $0.serial == enrollment?.selector }) {
            deviceMessage = "Another transport is connected. Forget the enrolled device to use it."
        }
        refreshSelectedDevice()
        if isSnapshot {
            onDevicesChanged?(devices)
        }
        startInlinePairingIfNeeded()
    }

    private func uniqueReadyDevice(_ serial: String) -> ADBDevice? {
        let matches = devices.filter { $0.serial == serial }
        guard matches.count == 1, let device = matches.first, device.isReady else { return nil }
        return device
    }

    private func invalidateIdentity() {
        identityGeneration = UUID()
        identityTask?.cancel()
        identityTask = nil
        identifyingDevice = nil
        isIdentifyingDevice = false
        cancelUnverifiedDevice()
    }

    private func identify(_ device: ADBDevice, enrolling: Bool) {
        invalidateIdentity()
        let generation = identityGeneration
        identifyingDevice = device
        isIdentifyingDevice = true
        deviceMessage = "Checking device identity…"
        let override = identityOverride
        let client = adbClient
        identityTask = Task { [weak self] in
            do {
                let serial: String
                if let override {
                    serial = try await override(device)
                } else if let client {
                    serial = try await client.hardwareSerial(for: device)
                } else {
                    throw ADBError.executableNotFound
                }
                guard let self, self.identityGeneration == generation, !Task.isCancelled,
                      self.uniqueReadyDevice(device.serial) == device else { return }
                self.isIdentifyingDevice = false
                self.identityTask = nil
                self.identifyingDevice = nil
                let normalized = serial.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalized.isEmpty, normalized != "unknown" else {
                    self.offerUnverified(device, enrolling: enrolling)
                    return
                }
                if enrolling {
                    guard !self.hasEnrollment,
                          self.saveEnrollment(DeviceEnrollment(selector: device.serial, hardwareSerial: normalized)) else { return }
                } else if self.enrollment?.hardwareSerial != normalized {
                    await self.forgetWirelessServices()
                    guard self.identityGeneration == generation else { return }
                    self.deviceMessage = "The device identity does not match the saved device. Forget it to enroll another."
                    self.status = .error(self.deviceMessage)
                    return
                }
                self.selectedDeviceSerial = device.serial
                self.deviceMessage = ""
                self.refreshSelectedDevice()
            } catch {
                guard let self, self.identityGeneration == generation, !Task.isCancelled else { return }
                self.isIdentifyingDevice = false
                self.identityTask = nil
                self.identifyingDevice = nil
                guard self.uniqueReadyDevice(device.serial) == device else {
                    self.deviceMessage = "The device changed. Select it again."
                    return
                }
                self.offerUnverified(device, enrolling: enrolling)
            }
        }
    }

    private func offerUnverified(_ device: ADBDevice, enrolling: Bool) {
        guard enrolling || enrollment?.hardwareSerial == nil else {
            deviceMessage = "Could not verify the saved device. Retry or forget it to enroll another."
            status = .error(deviceMessage)
            return
        }
        unverifiedCandidateDevice = device
        unverifiedCandidate = device.serial
        deviceMessage = "Device identity is unavailable. Confirm this transport to use it without verification."
    }

    private func saveEnrollment(_ value: DeviceEnrollment) -> Bool {
        do {
            defaults.set(try JSONEncoder().encode(value), forKey: enrollmentKey)
            enrollmentGeneration = UUID()
            enrollment = value
            hasEnrollment = true
            return true
        } catch {
            deviceMessage = "Could not save the selected device."
            return false
        }
    }

    func refreshDeviceStatus() {
        status = .disconnected
        refreshSelectedDevice()
    }

    func isEligible(_ serial: String) -> Bool {
        !isForgettingDevice && selectedDeviceSerial == serial && uniqueReadyDevice(serial) != nil
    }

    private func refreshSelectedDevice() {
        guard !hasActiveStream else { return }
        guard let device = devices.first(where: { $0.serial == selectedDeviceSerial }) else {
            selectedDeviceName = nil
            if let enrollment,
               let saved = devices.first(where: { $0.serial == enrollment.selector }),
               !saved.isReady {
                status = saved.state == "unauthorized"
                    ? .error("Authorize USB or Wireless Debugging on your phone.")
                    : .error("The enrolled transport is \(saved.state).")
            } else {
                status = .disconnected
            }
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
