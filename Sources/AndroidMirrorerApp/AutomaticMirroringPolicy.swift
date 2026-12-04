import Foundation

struct AutomaticMirroringPolicy {
    private var hasBaseline = false
    private var isInitialSnapshot = true
    private var readySerials: Set<String> = []
    private var pendingSerials: Set<String> = []
    private(set) var isPaused = false

    mutating func update(readySerials: Set<String>) {
        defer { self.readySerials = readySerials }
        guard hasBaseline else {
            hasBaseline = true
            if isInitialSnapshot && !isPaused {
                pendingSerials.formUnion(readySerials)
            }
            isInitialSnapshot = false
            return
        }
        pendingSerials.formIntersection(readySerials)
        if !isPaused {
            pendingSerials.formUnion(readySerials.subtracting(self.readySerials))
        }
    }

    mutating func resetTracking() {
        hasBaseline = false
        readySerials.removeAll()
        pendingSerials.removeAll()
    }

    mutating func pause() {
        isPaused = true
        pendingSerials.removeAll()
    }

    mutating func manualStart() {
        isPaused = false
        pendingSerials.removeAll()
    }

    mutating func takeStart(for eligibleSerial: String?, isBusy: Bool) -> String? {
        guard !isPaused, !isBusy, let serial = eligibleSerial,
              readySerials.contains(serial), pendingSerials.remove(serial) != nil else {
            return nil
        }
        return serial
    }
}
