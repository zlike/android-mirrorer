import Foundation

@MainActor
final class AutomaticMirroringController {
    private var policy = AutomaticMirroringPolicy()
    private let eligibleSerial: () -> String?
    private let isBusy: () -> Bool
    private let openPanel: () -> Void
    private let start: () -> Void

    init(eligibleSerial: @escaping () -> String?, isBusy: @escaping () -> Bool,
         openPanel: @escaping () -> Void, start: @escaping () -> Void) {
        self.eligibleSerial = eligibleSerial
        self.isBusy = isBusy
        self.openPanel = openPanel
        self.start = start
    }

    var isPaused: Bool { policy.isPaused }

    func update(readySerials: Set<String>) {
        policy.update(readySerials: readySerials)
        reevaluate()
    }

    func resetTracking() {
        policy.resetTracking()
    }

    func pause() {
        policy.pause()
    }

    func manualStart() {
        policy.manualStart()
    }

    func reevaluate() {
        guard policy.takeStart(for: eligibleSerial(), isBusy: isBusy()) != nil else { return }
        openPanel()
        start()
    }
}
