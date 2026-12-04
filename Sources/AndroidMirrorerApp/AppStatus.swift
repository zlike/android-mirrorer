import ADBKit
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
    @Published var displayMode: DisplayMode = .virtual
    @Published var isPinned = false
    @Published var isMuted = false
    @Published var isScreenOff = false
    @Published var selectedDeviceName: String?
    @Published var devices: [ADBDevice] = []
    @Published var selectedDeviceSerial: String?
    private(set) var adbClient: ADBClient?
    private var trackingTask: Task<Void, Never>?

    var hasActiveStream: Bool {
        status == .streaming
    }

    func startDeviceTracking() {
        guard trackingTask == nil else { return }
        do {
            let path = UserDefaults.standard.string(forKey: "adbPathOverride") ?? ""
            let client = try ADBClient(executable: path.isEmpty ? nil : URL(fileURLWithPath: path))
            adbClient = client
            trackingTask = Task { [weak self] in
                do {
                    for try await devices in client.trackDevices() {
                        guard let self else { return }
                        self.updateDevices(devices)
                    }
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.trackingTask = nil
                    self.status = .error(error.localizedDescription)
                }
            }
        } catch {
            status = .error(error.localizedDescription)
        }
    }

    func stopDeviceTracking() {
        trackingTask?.cancel()
        trackingTask = nil
    }

    func selectDevice(_ serial: String) {
        selectedDeviceSerial = serial
        refreshSelectedDevice()
    }

    func updateDevices(_ devices: [ADBDevice]) {
        self.devices = devices
        if !devices.contains(where: { $0.serial == selectedDeviceSerial }) {
            selectedDeviceSerial = devices.first(where: \.isReady)?.serial ?? devices.first?.serial
        }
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
