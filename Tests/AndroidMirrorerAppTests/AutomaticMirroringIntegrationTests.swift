import ADBKit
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

@MainActor @Test func deviceTrackingDrivesAutomaticMirroringAfterAuthorization() throws {
    let model = MirrorerViewModel()
    var events: [String] = []
    let controller = AutomaticMirroringController(
        eligibleSerial: { model.status == .connectedIdle ? model.selectedDeviceSerial : nil },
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
    #expect(events == ["panel", "start"])
    model.updateDevices(try DeviceTrackParser.parseSnapshot("phone device model:Pixel\n"))
    #expect(events == ["panel", "start"])
}

@MainActor @Test func trackingRecoveryDoesNotTreatItsFirstSnapshotAsAConnection() throws {
    let model = MirrorerViewModel()
    var starts = 0
    let controller = AutomaticMirroringController(
        eligibleSerial: { model.status == .connectedIdle ? model.selectedDeviceSerial : nil },
        isBusy: { false }, openPanel: {}, start: { starts += 1 }
    )
    model.onDevicesChanged = { devices in
        controller.update(readySerials: Set(devices.filter(\.isReady).map(\.serial)))
    }
    model.onTrackingEnded = { controller.resetTracking() }
    let phone = try DeviceTrackParser.parseSnapshot("phone device\n")
    model.updateDevices([])
    model.updateDevices(phone)
    #expect(starts == 1)

    model.clearDevicesAfterTrackingLoss()
    model.updateDevices(phone)
    #expect(starts == 1)
}
