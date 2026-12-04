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

    var hasActiveStream: Bool {
        status == .streaming
    }
}
