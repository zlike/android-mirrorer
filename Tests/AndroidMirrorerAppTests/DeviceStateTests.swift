import ADBKit
import Testing
@testable import AndroidMirrorerApp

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
