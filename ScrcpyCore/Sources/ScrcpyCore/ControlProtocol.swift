import Foundation

public struct ScrcpyPosition: Sendable {
    public let x: Int32, y: Int32
    public let width: UInt16, height: UInt16
    public init(x: Int32, y: Int32, width: UInt16, height: UInt16) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

public enum ControlProtocol {
    public static func keycode(action: UInt8, keycode: UInt32, repeatCount: UInt32 = 0, metaState: UInt32 = 0) -> Data {
        var d = Data([0, action]); d.put(keycode); d.put(repeatCount); d.put(metaState); return d
    }

    public static func text(_ text: String) throws -> Data {
        let bytes = Data(text.utf8)
        guard bytes.count <= 300 else { throw ScrcpyProtocolError.invalidControlValue }
        var d = Data([1]); d.put(UInt32(bytes.count)); d.append(bytes); return d
    }

    public static func touch(action: UInt8, pointerID: UInt64, position: ScrcpyPosition,
                             pressure: Float, actionButton: UInt32, buttons: UInt32) throws -> Data {
        guard pressure.isFinite, (0...1).contains(pressure) else { throw ScrcpyProtocolError.invalidControlValue }
        var d = Data([2, action]); d.put(pointerID); d.put(position)
        d.put(pressure == 1 ? UInt16.max : UInt16(pressure * 65536))
        d.put(actionButton); d.put(buttons); return d
    }

    public static func scroll(position: ScrcpyPosition, horizontal: Float, vertical: Float, buttons: UInt32) throws -> Data {
        guard horizontal.isFinite, vertical.isFinite else { throw ScrcpyProtocolError.invalidControlValue }
        func fixed(_ value: Float) -> UInt16 {
            let normalized = max(-1, min(1, value / 16))
            let encoded = normalized == 1 ? Int16.max : Int16(normalized * 32768)
            return UInt16(bitPattern: encoded)
        }
        var d = Data([3]); d.put(position); d.put(fixed(horizontal)); d.put(fixed(vertical)); d.put(buttons); return d
    }

    public static func backOrScreenOn(action: UInt8) -> Data { Data([4, action]) }
    public static func setDisplayPower(on: Bool) -> Data { Data([10, on ? 1 : 0]) }

    /// `START_APP` (scrcpy 3.3.4 type 16): a package name, `?label` search or `+` force-stop
    /// prefix, as a one-byte-length string. The server launches it on the mirrored display.
    public static func startApp(_ name: String) throws -> Data {
        let bytes = Data(name.utf8)
        guard !bytes.isEmpty, bytes.count <= 255 else { throw ScrcpyProtocolError.invalidControlValue }
        var d = Data([16, UInt8(bytes.count)]); d.append(bytes); return d
    }

    public static func uhidCreate(id: UInt16, vendorID: UInt16, productID: UInt16, name: String, descriptor: Data) throws -> Data {
        let bytes = Data(name.utf8)
        guard bytes.count <= 127, descriptor.count <= Int(UInt16.max) else { throw ScrcpyProtocolError.invalidControlValue }
        var d = Data([12]); d.put(id); d.put(vendorID); d.put(productID)
        d.append(UInt8(bytes.count)); d.append(bytes); d.put(UInt16(descriptor.count)); d.append(descriptor); return d
    }

    public static func uhidInput(id: UInt16, report: Data) throws -> Data {
        guard report.count <= Int(UInt16.max) else { throw ScrcpyProtocolError.invalidControlValue }
        var d = Data([13]); d.put(id); d.put(UInt16(report.count)); d.append(report); return d
    }

    public static func uhidDestroy(id: UInt16) -> Data {
        var d = Data([14]); d.put(id); return d
    }
}

extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        var value = value.bigEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
    mutating func put(_ position: ScrcpyPosition) {
        put(position.x); put(position.y); put(position.width); put(position.height)
    }
}
