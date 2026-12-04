import Testing
@testable import AndroidMirrorerApp

@Test func automaticMirroringRequiresVerifiedSelection() {
    var policy = AutomaticMirroringPolicy()
    policy.update(readySerials: ["already-connected"])
    #expect(policy.takeStart(for: nil, isBusy: false) == nil)
    #expect(policy.takeStart(for: "already-connected", isBusy: false) == "already-connected")
    #expect(policy.takeStart(for: "already-connected", isBusy: false) == nil)

    policy.update(readySerials: ["already-connected", "new"])
    #expect(policy.takeStart(for: nil, isBusy: false) == nil)
    #expect(policy.takeStart(for: "already-connected", isBusy: false) == nil)
    #expect(policy.takeStart(for: "new", isBusy: false) == "new")
    policy.update(readySerials: ["already-connected", "new"])
    #expect(policy.takeStart(for: "new", isBusy: false) == nil)
}

@Test func initialSnapshotStillStartsAfterTrackingFailsBeforeFirstSnapshot() {
    var policy = AutomaticMirroringPolicy()
    policy.resetTracking()
    policy.update(readySerials: ["phone"])
    #expect(policy.takeStart(for: "phone", isBusy: false) == "phone")
}

@Test func automaticMirroringWaitsForTeardownAndRebaselinesTracking() {
    var policy = AutomaticMirroringPolicy()
    policy.update(readySerials: [])
    policy.update(readySerials: ["phone"])
    #expect(policy.takeStart(for: "phone", isBusy: true) == nil)
    #expect(policy.takeStart(for: "phone", isBusy: false) == "phone")

    policy.update(readySerials: [])
    policy.update(readySerials: ["phone"])
    #expect(policy.takeStart(for: "phone", isBusy: true) == nil)
    #expect(policy.takeStart(for: "phone", isBusy: false) == "phone")
    policy.resetTracking()
    policy.update(readySerials: ["phone"])
    #expect(policy.takeStart(for: "phone", isBusy: false) == nil)
}

@Test func automaticMirroringPauseRequiresManualStart() {
    var policy = AutomaticMirroringPolicy()
    policy.update(readySerials: [])
    policy.update(readySerials: ["phone"])
    policy.pause()
    policy.update(readySerials: [])
    policy.update(readySerials: ["phone"])
    #expect(policy.takeStart(for: "phone", isBusy: false) == nil)
    policy.resetTracking()
    #expect(policy.isPaused)
    policy.update(readySerials: ["phone"])
    policy.manualStart()
    #expect(policy.takeStart(for: "phone", isBusy: false) == nil)
    policy.update(readySerials: [])
    policy.update(readySerials: ["phone"])
    #expect(policy.takeStart(for: "phone", isBusy: false) == "phone")
}

@Test func disconnectedDeviceCannotStartAfterItsPendingTransition() {
    var policy = AutomaticMirroringPolicy()
    policy.update(readySerials: [])
    policy.update(readySerials: ["phone"])
    policy.update(readySerials: [])
    #expect(policy.takeStart(for: "phone", isBusy: false) == nil)
    policy.update(readySerials: ["phone"])
    #expect(policy.takeStart(for: "phone", isBusy: false) == "phone")
}
