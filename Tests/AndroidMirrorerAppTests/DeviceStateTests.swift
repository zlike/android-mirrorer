import ADBKit
import Foundation
import Testing
@testable import AndroidMirrorerApp

@MainActor @Test func displayDefaultPreservesSavedPreferences() throws {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    #expect(MirrorerViewModel(defaults: defaults).displayMode == .main)
    defaults.set("invalid", forKey: DisplayMode.defaultsKey)
    #expect(DisplayMode.resolved(defaults.string(forKey: DisplayMode.defaultsKey)) == .main)
    #expect(MirrorerViewModel(defaults: defaults).displayMode == .main)
    defaults.set(DisplayMode.virtual.rawValue, forKey: DisplayMode.defaultsKey)
    let model = MirrorerViewModel(defaults: defaults)
    #expect(model.displayMode == .virtual)
    model.displayMode = .main
    #expect(defaults.string(forKey: DisplayMode.defaultsKey) == DisplayMode.virtual.rawValue)
    #expect(MirrorerViewModel(defaults: defaults).displayMode == .virtual)
    defaults.set(DisplayMode.main.rawValue, forKey: DisplayMode.defaultsKey)
    #expect(MirrorerViewModel(defaults: defaults).displayMode == .main)
}

@MainActor private func settleDeviceTasks() async {
    for _ in 0..<100 { await Task.yield() }
}

private func isolatedDefaults() throws -> (UserDefaults, String) {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    return (try #require(UserDefaults(suiteName: suite)), suite)
}

@MainActor @Test func explicitEnrollmentNeverSwitchesToAnotherDevice() async throws {
    let (defaults, suite) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware-a" })
    let both = try DeviceTrackParser.parseSnapshot("a device model:Pixel_A\nb device model:Pixel_B\n")
    model.updateDevices(both)
    #expect(model.selectedDeviceSerial == nil)
    model.enrollDevice("a")
    await settleDeviceTasks()
    #expect(model.selectedDeviceSerial == "a")
    #expect(model.status == .connectedIdle)
    model.updateDevices([both[1]])
    #expect(model.selectedDeviceSerial == nil)
    #expect(model.status == .disconnected)
    model.updateDevices(both.reversed())
    await settleDeviceTasks()
    #expect(model.selectedDeviceSerial == "a")
    #expect(!model.isEligible("b"))
}

@MainActor @Test func savedEnrollmentRequiresMatchingIdentityAfterRestart() async throws {
    let (defaults, suite) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let device = try DeviceTrackParser.parseSnapshot("a device model:Pixel\n")
    let first = MirrorerViewModel(defaults: defaults, identity: { _ in "original" })
    first.updateDevices(device)
    first.enrollDevice("a")
    await settleDeviceTasks()
    #expect(first.selectedDeviceSerial == "a")
    let reloaded = MirrorerViewModel(defaults: defaults, identity: { _ in "different" })
    reloaded.updateDevices(device)
    await settleDeviceTasks()
    #expect(reloaded.hasEnrollment)
    #expect(reloaded.selectedDeviceSerial == nil)
    #expect(reloaded.deviceMessage.contains("does not match"))
    await reloaded.forgetDevice()
    #expect(!reloaded.hasEnrollment)
}

@MainActor @Test func unverifiedTransportRequiresReconfirmation() async throws {
    let (defaults, suite) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in
        throw ADBError.invalidInput("unavailable")
    })
    let devices = try DeviceTrackParser.parseSnapshot("a device\nb device\n")
    model.updateDevices(devices)
    model.enrollDevice("a")
    await settleDeviceTasks()
    #expect(model.selectedDeviceSerial == nil)
    #expect(model.unverifiedCandidate == "a")
    model.confirmUnverifiedDevice()
    #expect(model.selectedDeviceSerial == "a")
    model.updateDevices([devices[1]])
    model.updateDevices(devices)
    #expect(model.selectedDeviceSerial == nil)
    #expect(model.unverifiedCandidate == "a")
    model.confirmUnverifiedDevice()
    #expect(model.selectedDeviceSerial == "a")
    let reloaded = MirrorerViewModel(defaults: defaults)
    reloaded.updateDevices(devices)
    #expect(reloaded.selectedDeviceSerial == nil)
    #expect(reloaded.unverifiedCandidate == "a")
}

@MainActor @Test func migrationAndReconnectApprovalAreBoundToEnrollment() async throws {
    let (defaults, suite) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["old-service"], forKey: "approvedWirelessServiceIDs")
    let service = WirelessService(name: "phone", kind: .connect)
    let other = WirelessService(name: "other", kind: .connect)
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    #expect(model.approvedWirelessIDs.isEmpty)
    await model.rememberWirelessService(service)
    #expect(model.approvedWirelessIDs.isEmpty)
    let devices = try DeviceTrackParser.parseSnapshot("\(service.adbAddress) device\nusb device\n")
    model.updateDevices(devices)
    model.enrollDevice(service.adbAddress)
    await settleDeviceTasks()
    await model.rememberWirelessService(other)
    #expect(model.approvedWirelessIDs.isEmpty)
    await model.rememberWirelessService(service)
    #expect(model.approvedWirelessIDs == [service.id])
    #expect(!model.canConnect(to: other.adbAddress))
    let reloaded = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    #expect(reloaded.approvedWirelessIDs == [service.id])
    await reloaded.forgetDevice()
    #expect(reloaded.approvedWirelessIDs.isEmpty)
}

private actor IdentityGate {
    private var continuation: CheckedContinuation<String, Never>?
    var started: Bool { continuation != nil }
    func identify() async -> String {
        await withCheckedContinuation { continuation = $0 }
    }
    func finish() {
        continuation?.resume(returning: "hardware")
        continuation = nil
    }
}

@MainActor @Test func removedCandidateCannotCommitLateIdentity() async throws {
    let (defaults, suite) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let gate = IdentityGate()
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in await gate.identify() })
    let devices = try DeviceTrackParser.parseSnapshot("a device\nb device\n")
    model.updateDevices(devices)
    model.enrollDevice("a")
    for _ in 0..<100 where !(await gate.started) { await Task.yield() }
    #expect(await gate.started)
    model.updateDevices([devices[1]])
    await gate.finish()
    await settleDeviceTasks()
    #expect(!model.hasEnrollment)
    #expect(model.selectedDeviceSerial == nil)
}

@MainActor @Test func simultaneousTransportsAndDuplicateSelectorsNeverSwitch() async throws {
    let (defaults, suite) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "same-phone" })
    let devices = try DeviceTrackParser.parseSnapshot("usb device\n192.0.2.1:5555 device\n")
    model.updateDevices(devices)
    model.enrollDevice("usb")
    await settleDeviceTasks()
    #expect(model.isEligible("usb"))
    #expect(!model.isEligible("192.0.2.1:5555"))
    model.updateDevices([devices[1]])
    #expect(model.selectedDeviceSerial == nil)
    #expect(!model.isEligible("192.0.2.1:5555"))
    model.updateDevices([devices[0], devices[0], devices[1]])
    await settleDeviceTasks()
    #expect(model.selectedDeviceSerial == nil)
    #expect(model.deviceMessage.contains("ambiguous"))
    model.updateDevices(devices)
    await settleDeviceTasks()
    #expect(model.isEligible("usb"))
}

@MainActor @Test func oldConnectionResultCannotApproveReplacement() async throws {
    let (defaults, suite) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults, identity: { _ in "hardware" })
    let devices = try DeviceTrackParser.parseSnapshot("a device\n")
    let oldGeneration = model.enrollmentGeneration
    model.updateDevices(devices)
    model.enrollDevice("a")
    await settleDeviceTasks()
    #expect(!model.canCompleteConnection(to: "a", generation: oldGeneration))
    let generation = model.enrollmentGeneration
    #expect(model.canCompleteConnection(to: "a", generation: generation))
    await model.forgetDevice()
    #expect(!model.canCompleteConnection(to: "a", generation: generation))
}
