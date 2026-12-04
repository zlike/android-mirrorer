import Foundation
import InputMapper
import ScrcpyCore

enum ControlAdapter {
    static func encode(_ message: InputMapper.ControlMessage) throws -> Data {
        switch message {
        case let .touch(action, pointerID, position, pressure, actionButton, buttons):
            return try ControlProtocol.touch(
                action: action.rawValue, pointerID: pointerID, position: convert(position),
                pressure: pressure, actionButton: actionButton, buttons: buttons
            )
        case let .scroll(position, horizontal, vertical, buttons):
            return try ControlProtocol.scroll(
                position: convert(position), horizontal: horizontal, vertical: vertical, buttons: buttons
            )
        case let .keycode(action, keycode, repeatCount, metaState):
            return ControlProtocol.keycode(
                action: action.rawValue, keycode: keycode, repeatCount: repeatCount, metaState: metaState
            )
        case .text(let text):
            return try ControlProtocol.text(text)
        case let .uhidCreate(id, vendorID, productID, name, reportDescriptor):
            return try ControlProtocol.uhidCreate(
                id: id, vendorID: vendorID, productID: productID, name: name,
                descriptor: Data(reportDescriptor)
            )
        case let .uhidInput(id, report):
            return try ControlProtocol.uhidInput(id: id, report: Data(report))
        case .uhidDestroy(let id):
            return ControlProtocol.uhidDestroy(id: id)
        case .displayPower(let on):
            return ControlProtocol.setDisplayPower(on: on)
        }
    }

    private static func convert(_ position: VideoPosition) -> ScrcpyPosition {
        ScrcpyPosition(
            x: Int32(position.x), y: Int32(position.y),
            width: position.width, height: position.height
        )
    }
}
