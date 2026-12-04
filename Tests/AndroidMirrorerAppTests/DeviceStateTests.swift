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

@MainActor @Test func deviceTrackingDistinguishesConnectedFromStreaming() throws {
    let model = MirrorerViewModel()
    let devices = try DeviceTrackParser.parseSnapshot("abc device model:Pixel_9\n")
    model.updateDevices(devices)
    #expect(model.status == .connectedIdle)
    #expect(!model.hasActiveStream)
    #expect(model.selectedDeviceName == "Pixel 9")

    model.updateDevices([])
    #expect(model.status == .disconnected)
    #expect(model.selectedDeviceSerial == nil)
}

@MainActor @Test func unauthorizedDeviceGivesActionableStatus() throws {
    let model = MirrorerViewModel()
    model.updateDevices(try DeviceTrackParser.parseSnapshot("abc unauthorized\n"))
    #expect(model.status == .error("Authorize USB or Wireless Debugging on your phone."))
    #expect(!model.hasActiveStream)
}

@MainActor @Test func onlyApprovedConnectionServicesAreRememberedAndRevocable() throws {
    let suite = "AndroidMirrorerTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MirrorerViewModel(defaults: defaults)
    let pairing = WirelessService(name: "pairing", kind: .pairing)
    let connection = WirelessService(name: "connection", kind: .connect)
    model.rememberWirelessService(pairing)
    #expect(model.approvedWirelessIDs.isEmpty)
    model.rememberWirelessService(connection)
    #expect(model.approvedWirelessIDs == [connection.id])
    let reloaded = MirrorerViewModel(defaults: defaults)
    #expect(reloaded.approvedWirelessIDs == [connection.id])
    reloaded.forgetWirelessServices()
    #expect(reloaded.approvedWirelessIDs.isEmpty)
}
