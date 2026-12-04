import AppKit

public struct HIDKeyboard {
    public static let id: UInt16 = 1
    public static let reportDescriptor: [UInt8] = [
        0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7,
        0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02, 0x75, 0x08,
        0x95, 0x01, 0x81, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x75, 0x01,
        0x95, 0x05, 0x91, 0x02, 0x75, 0x03, 0x95, 0x01, 0x91, 0x01, 0x05, 0x07,
        0x19, 0x00, 0x29, 0x65, 0x15, 0x00, 0x25, 0x65, 0x75, 0x08, 0x95, 0x06,
        0x81, 0x00, 0xc0
    ]

    private var keys: Set<UInt8> = []
    private var modifiers: UInt8 = 0

    public init() {}

    public static var create: ControlMessage {
        .uhidCreate(id: id, vendorID: 0, productID: 0, name: "", reportDescriptor: reportDescriptor)
    }

    public static var destroy: ControlMessage { .uhidDestroy(id: id) }

    public mutating func key(macKeyCode: UInt16, isDown: Bool, isRepeat: Bool = false) throws -> ControlMessage? {
        guard let usage = Self.usages[macKeyCode] else { throw InputMappingError.unsupportedKey(macKeyCode) }
        if isRepeat { return nil }
        if usage >= 0xe0 && usage <= 0xe7 {
            let mask = UInt8(1) << (usage - 0xe0)
            if isDown { modifiers |= mask } else { modifiers &= ~mask }
        } else if isDown {
            keys.insert(usage)
        } else {
            keys.remove(usage)
        }
        return report()
    }

    public mutating func releaseAll() -> ControlMessage {
        keys.removeAll()
        modifiers = 0
        return report()
    }

    private func report() -> ControlMessage {
        let slots = keys.count > 6 ? Array(repeating: UInt8(1), count: 6) : Array(keys.sorted())
        return .uhidInput(id: Self.id, report: [modifiers, 0] + slots + Array(repeating: 0, count: 6 - slots.count))
    }

    // macOS virtual key codes identify physical keys, independent of the active layout.
    private static let usages: [UInt16: UInt8] = [
        0: 0x04, 1: 0x16, 2: 0x07, 3: 0x09, 4: 0x0b, 5: 0x0a, 6: 0x1d, 7: 0x1b,
        8: 0x06, 9: 0x19, 10: 0x64, 11: 0x05, 12: 0x14, 13: 0x1a, 14: 0x08, 15: 0x15,
        16: 0x1c, 17: 0x17, 18: 0x1e, 19: 0x1f, 20: 0x20, 21: 0x21, 22: 0x23,
        23: 0x22, 24: 0x2e, 25: 0x26, 26: 0x24, 27: 0x2d, 28: 0x25, 29: 0x27,
        30: 0x30, 31: 0x12, 32: 0x18, 33: 0x2f, 34: 0x0c, 35: 0x13, 36: 0x28,
        37: 0x0f, 38: 0x0d, 39: 0x34, 40: 0x0e, 41: 0x33, 42: 0x31, 43: 0x36,
        44: 0x38, 45: 0x11, 46: 0x10, 47: 0x37, 48: 0x2b, 49: 0x2c, 50: 0x35,
        51: 0x2a, 53: 0x29, 54: 0xe7, 55: 0xe3, 56: 0xe1, 57: 0x39, 58: 0xe2,
        59: 0xe0, 60: 0xe5, 61: 0xe6, 62: 0xe4, 65: 0x63, 67: 0x55, 69: 0x57,
        71: 0x53, 75: 0x54, 76: 0x58, 78: 0x56, 82: 0x62, 83: 0x59,
        84: 0x5a, 85: 0x5b, 86: 0x5c, 87: 0x5d, 88: 0x5e, 89: 0x5f, 91: 0x60,
        92: 0x61, 96: 0x3e, 97: 0x3f, 98: 0x40, 99: 0x3c, 100: 0x41, 101: 0x42,
        103: 0x44, 109: 0x43, 111: 0x45, 114: 0x49, 115: 0x4a,
        116: 0x4b, 117: 0x4c, 118: 0x3d, 119: 0x4d, 120: 0x3b, 121: 0x4e,
        122: 0x3a, 123: 0x50, 124: 0x4f, 125: 0x51, 126: 0x52
    ]
}

public struct AppKitHIDKeyboard {
    private var keyboard = HIDKeyboard()
    private var pressedModifiers: Set<UInt16> = []

    public init() {}

    public mutating func event(_ event: NSEvent) throws -> [ControlMessage] {
        switch event.type {
        case .keyDown, .keyUp:
            return try keyboard.key(macKeyCode: event.keyCode, isDown: event.type == .keyDown,
                                    isRepeat: event.isARepeat).map { [$0] } ?? []
        case .flagsChanged:
            if event.keyCode == 57 {
                let down = try keyboard.key(macKeyCode: 57, isDown: true)!
                let up = try keyboard.key(macKeyCode: 57, isDown: false)!
                return [down, up]
            }
            let flag: NSEvent.ModifierFlags
            switch event.keyCode {
            case 54, 55: flag = .command
            case 56, 60: flag = .shift
            case 58, 61: flag = .option
            case 59, 62: flag = .control
            default: throw InputMappingError.unsupportedKey(event.keyCode)
            }
            let isDown = event.modifierFlags.contains(flag) && !pressedModifiers.contains(event.keyCode)
            if isDown { pressedModifiers.insert(event.keyCode) } else { pressedModifiers.remove(event.keyCode) }
            return try keyboard.key(macKeyCode: event.keyCode, isDown: isDown).map { [$0] } ?? []
        default:
            throw InputMappingError.unsupportedKey(event.keyCode)
        }
    }

    public mutating func releaseAll() -> ControlMessage {
        pressedModifiers.removeAll()
        return keyboard.releaseAll()
    }
}

public enum SDKKeyboard {
    private static let keys: [UInt16: UInt32] = [
        36: 66, 48: 61, 49: 62, 51: 67, 53: 111, 76: 160,
        115: 122, 116: 92, 117: 112, 119: 123, 121: 93,
        123: 21, 124: 22, 125: 20, 126: 19
    ]

    public static func key(macKeyCode: UInt16, action: KeyAction, repeatCount: UInt32 = 0,
                           metaState: UInt32 = 0) throws -> ControlMessage {
        guard let code = keys[macKeyCode] else { throw InputMappingError.unsupportedKey(macKeyCode) }
        return .keycode(action: action, keycode: code, repeatCount: repeatCount, metaState: metaState)
    }

    public static func text(_ text: String) throws -> [ControlMessage] {
        guard !text.unicodeScalars.contains(where: { $0.value == 0 }) else { throw InputMappingError.invalidText }
        var result: [ControlMessage] = []
        var chunk = ""
        var size = 0
        for scalar in text.unicodeScalars {
            let next = String(scalar)
            let bytes = next.utf8.count
            if size + bytes > 300 {
                result.append(.text(chunk))
                chunk = ""
                size = 0
            }
            chunk.append(next)
            size += bytes
        }
        if !chunk.isEmpty { result.append(.text(chunk)) }
        return result
    }
}
