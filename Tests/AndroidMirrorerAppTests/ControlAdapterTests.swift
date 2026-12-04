import Foundation
import InputMapper
import ScrcpyCore
import Testing
@testable import AndroidMirrorerApp

@Test func translatesMappedScrollStepsToScrcpyWireFormat() throws {
    let geometry = try VideoGeometry(
        bounds: CGRect(x: 0, y: 0, width: 100, height: 200),
        width: 100, height: 200, isFlipped: true
    )
    let message = try PointerMapper.scroll(
        at: CGPoint(x: 50, y: 100), horizontal: 16, vertical: -16, geometry: geometry
    )
    let encoded = try ControlAdapter.encode(message)
    let expected = try ControlProtocol.scroll(
        position: ScrcpyPosition(x: 50, y: 100, width: 100, height: 200),
        horizontal: 16, vertical: -16, buttons: 0
    )
    #expect(encoded == expected)
    #expect(Array(encoded.suffix(8).prefix(4)) == [0x7f, 0xff, 0x80, 0x00])
}

@Test func translatesQuickActionsInOrder() throws {
    let messages = try QuickAction.home.messages.map(ControlAdapter.encode)
    #expect(messages.count == 2)
    #expect(messages[0] == ControlProtocol.keycode(action: 0, keycode: 3))
    #expect(messages[1] == ControlProtocol.keycode(action: 1, keycode: 3))
}
