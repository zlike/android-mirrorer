import ADBKit
import Foundation
import Testing
@testable import AndroidMirrorerApp

@MainActor @Test func readySnapshotWaitsForVerifiedSelectionAndOpensPanelOnce() {
    var selected: String?
    var busy = false
    var events: [String] = []
    let controller = AutomaticMirroringController(
        eligibleSerial: { selected }, isBusy: { busy },
        openPanel: { events.append("panel") },
        start: { events.append("start"); busy = true }
    )
    controller.update(readySerials: [])
    controller.update(readySerials: ["phone"])
    #expect(events.isEmpty)
    selected = "phone"
    controller.reevaluate()
    #expect(events == ["panel", "start"])
    controller.update(readySerials: ["phone"])
    busy = false
    controller.reevaluate()
    #expect(events == ["panel", "start"])
}

@MainActor @Test func reconnectWaitsForCleanupAndPauseSurvivesTrackingRecovery() {
    var selected: String? = "phone"
    var busy = false
    var starts = 0
    let controller = AutomaticMirroringController(
        eligibleSerial: { selected }, isBusy: { busy },
        openPanel: {}, start: { starts += 1; busy = true }
    )
    controller.update(readySerials: [])
    controller.update(readySerials: ["phone"])
    #expect(starts == 1)
    selected = nil
    controller.update(readySerials: [])
    controller.update(readySerials: ["phone"])
    selected = "phone"
    controller.reevaluate()
    #expect(starts == 1)
    busy = false
    controller.reevaluate()
    #expect(starts == 2)

    controller.pause()
    controller.resetTracking()
    controller.update(readySerials: [])
    controller.update(readySerials: ["phone"])
    busy = false
    controller.reevaluate()
    #expect(starts == 2)
    controller.manualStart()
    controller.update(readySerials: [])
    controller.update(readySerials: ["phone"])
    #expect(starts == 3)
}

@MainActor @Test(arguments: [false, true])
func alreadyConnectedDeviceStartsAfterVerification(failedBeforeFirstSnapshot: Bool) async throws {
    let suite = "AutomaticMirroringTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let phone = try DeviceTrackParser.parseSnapshot("phone device\n")
    let first = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    first.updateDevices(phone)
    first.enrollDevice("phone")
    for _ in 0..<100 { await Task.yield() }
    #expect(first.isEligible("phone"))

    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    var events: [String] = []
    let controller = AutomaticMirroringController(
        eligibleSerial: {
            guard let serial = model.selectedDeviceSerial, model.status == .connectedIdle,
                  model.isEligible(serial) else { return nil }
            return serial
        },
        isBusy: { false },
        openPanel: { events.append("panel") }, start: { events.append("start") }
    )
    model.onDevicesChanged = { devices in
        controller.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }
    model.onTrackingEnded = { controller.resetTracking() }
    if failedBeforeFirstSnapshot {
        model.clearDevicesAfterTrackingLoss()
    }
    model.updateDevices(phone)
    #expect(events.isEmpty)
    for _ in 0..<100 { await Task.yield() }
    #expect(model.isEligible("phone"))
    controller.reevaluate()
    #expect(events == ["panel", "start"])
    model.updateDevices(phone)
    controller.reevaluate()
    #expect(events == ["panel", "start"])
}

@MainActor @Test func alreadyConnectedUnverifiedDeviceRequiresConfirmation() async throws {
    let suite = "AutomaticMirroringTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let phone = try DeviceTrackParser.parseSnapshot("phone device\n")
    let first = MirrorerViewModel(defaults: defaults, identity: { _ in
        throw ADBError.invalidInput("unavailable")
    })
    first.updateDevices(phone)
    first.enrollDevice("phone")
    for _ in 0..<100 { await Task.yield() }
    first.confirmUnverifiedDevice()
    #expect(first.isEligible("phone"))

    let model = MirrorerViewModel(defaults: defaults)
    var starts = 0
    let controller = AutomaticMirroringController(
        eligibleSerial: {
            guard let serial = model.selectedDeviceSerial, model.status == .connectedIdle,
                  model.isEligible(serial) else { return nil }
            return serial
        },
        isBusy: { false }, openPanel: {}, start: { starts += 1 }
    )
    model.onDevicesChanged = { devices in
        controller.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }
    model.updateDevices(phone)
    #expect(model.unverifiedCandidate == "phone")
    #expect(starts == 0)
    model.confirmUnverifiedDevice()
    controller.reevaluate()
    #expect(starts == 1)
}

@MainActor @Test func deviceTrackingWaitsForEnrollmentAfterAuthorization() async throws {
    let suite = "AutomaticMirroringTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    var events: [String] = []
    let controller = AutomaticMirroringController(
        eligibleSerial: {
            guard let serial = model.selectedDeviceSerial, model.status == .connectedIdle,
                  model.isEligible(serial) else { return nil }
            return serial
        },
        isBusy: { false },
        openPanel: { events.append("panel") },
        start: { events.append("start") }
    )
    model.onDevicesChanged = { devices in
        controller.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }

    model.updateDevices(try DeviceTrackParser.parseSnapshot("phone unauthorized\n"))
    #expect(events.isEmpty)
    model.updateDevices(try DeviceTrackParser.parseSnapshot("phone device model:Pixel\n"))
    #expect(events.isEmpty)
    model.enrollDevice("phone")
    for _ in 0..<100 { await Task.yield() }
    controller.reevaluate()
    #expect(events == ["panel", "start"])
    model.updateDevices(try DeviceTrackParser.parseSnapshot("phone device model:Pixel\n"))
    #expect(events == ["panel", "start"])
}

@MainActor @Test func trackingRecoveryDoesNotTreatItsFirstSnapshotAsAConnection() async throws {
    let suite = "AutomaticMirroringTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    var starts = 0
    let controller = AutomaticMirroringController(
        eligibleSerial: {
            guard let serial = model.selectedDeviceSerial, model.status == .connectedIdle,
                  model.isEligible(serial) else { return nil }
            return serial
        },
        isBusy: { false }, openPanel: {}, start: { starts += 1 }
    )
    model.onDevicesChanged = { devices in
        controller.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }
    model.onTrackingEnded = { controller.resetTracking() }
    let phone = try DeviceTrackParser.parseSnapshot("phone device\n")
    model.updateDevices([])
    model.updateDevices(phone)
    model.enrollDevice("phone")
    for _ in 0..<100 { await Task.yield() }
    controller.reevaluate()
    #expect(starts == 1)

    model.clearDevicesAfterTrackingLoss()
    model.updateDevices(phone)
    for _ in 0..<100 { await Task.yield() }
    controller.reevaluate()
    #expect(starts == 1)
}

@MainActor @Test func unverifiedReconnectRequiresConfirmationBeforeAutomaticStart() async throws {
    let suite = "AutomaticMirroringTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in
        throw ADBError.invalidInput("unavailable")
    })
    var starts = 0
    let controller = AutomaticMirroringController(
        eligibleSerial: {
            guard let serial = model.selectedDeviceSerial, model.status == .connectedIdle,
                  model.isEligible(serial) else { return nil }
            return serial
        },
        isBusy: { false }, openPanel: {}, start: { starts += 1 }
    )
    model.onDevicesChanged = { devices in
        controller.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }
    let phone = try DeviceTrackParser.parseSnapshot("phone device\n")
    model.updateDevices([])
    model.updateDevices(phone)
    model.enrollDevice("phone")
    for _ in 0..<100 { await Task.yield() }
    controller.reevaluate()
    #expect(starts == 0)
    model.confirmUnverifiedDevice()
    controller.reevaluate()
    #expect(starts == 1)
    model.updateDevices([])
    model.updateDevices(phone)
    controller.reevaluate()
    #expect(starts == 1)
    model.confirmUnverifiedDevice()
    controller.reevaluate()
    #expect(starts == 2)
}

@MainActor @Test func verifiedReconnectWaitsForPriorSessionCleanup() async throws {
    let suite = "AutomaticMirroringTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    var busy = false
    var starts = 0
    let controller = AutomaticMirroringController(
        eligibleSerial: {
            guard let serial = model.selectedDeviceSerial, model.status == .connectedIdle,
                  model.isEligible(serial) else { return nil }
            return serial
        },
        isBusy: { busy }, openPanel: {}, start: { starts += 1; busy = true }
    )
    model.onDevicesChanged = { devices in
        controller.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }
    let phone = try DeviceTrackParser.parseSnapshot("phone device\n")
    model.updateDevices([])
    model.updateDevices(phone)
    model.enrollDevice("phone")
    for _ in 0..<100 { await Task.yield() }
    controller.reevaluate()
    #expect(starts == 1)

    model.updateDevices([])
    model.updateDevices(phone)
    for _ in 0..<100 { await Task.yield() }
    #expect(model.isEligible("phone"))
    controller.reevaluate()
    #expect(starts == 1)
    busy = false
    controller.reevaluate()
    #expect(starts == 2)
    controller.reevaluate()
    #expect(starts == 2)
}
