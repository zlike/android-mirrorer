import AppKit

public struct VideoPosition: Equatable {
    public let x: UInt32
    public let y: UInt32
    public let width: UInt16
    public let height: UInt16
}

public enum InputMappingError: Error, Equatable {
    case invalidGeometry
    case invalidScroll
    case unsupportedKey(UInt16)
    case invalidText
}

public struct VideoGeometry {
    public let bounds: CGRect
    public let width: UInt16
    public let height: UInt16
    public let isFlipped: Bool

    public init(bounds: CGRect, width: UInt16, height: UInt16, isFlipped: Bool) throws {
        guard bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0, width > 0, height > 0 else {
            throw InputMappingError.invalidGeometry
        }
        self.bounds = bounds
        self.width = width
        self.height = height
        self.isFlipped = isFlipped
    }

    public var videoRect: CGRect {
        let scale = min(bounds.width / CGFloat(width), bounds.height / CGFloat(height))
        let size = CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    public func position(for point: CGPoint) throws -> VideoPosition {
        guard point.x.isFinite, point.y.isFinite else { throw InputMappingError.invalidGeometry }
        let rect = videoRect
        let x = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let rawY = (point.y - rect.minY) / rect.height
        let y = min(max(isFlipped ? rawY : 1 - rawY, 0), 1)
        return VideoPosition(x: UInt32(x * CGFloat(width)), y: UInt32(y * CGFloat(height)),
                             width: width, height: height)
    }
}

public enum TouchAction: UInt8 {
    case down = 0, up = 1, move = 2
}

public enum KeyAction: UInt8 {
    case down = 0, up = 1
}

public enum ControlMessage: Equatable {
    case touch(action: TouchAction, pointerID: UInt64, position: VideoPosition, pressure: Float,
               actionButton: UInt32, buttons: UInt32)
    case scroll(position: VideoPosition, horizontal: Float, vertical: Float, buttons: UInt32)
    case keycode(action: KeyAction, keycode: UInt32, repeatCount: UInt32, metaState: UInt32)
    case text(String)
    case uhidCreate(id: UInt16, vendorID: UInt16, productID: UInt16, name: String, reportDescriptor: [UInt8])
    case uhidInput(id: UInt16, report: [UInt8])
    case uhidDestroy(id: UInt16)
    case displayPower(on: Bool)
}

public enum QuickAction {
    case back, home, recents, volumeUp, volumeDown, power

    public var messages: [ControlMessage] {
        let code: UInt32
        switch self {
        case .back: code = 4
        case .home: code = 3
        case .recents: code = 187
        case .volumeUp: code = 24
        case .volumeDown: code = 25
        case .power: code = 26
        }
        return [.keycode(action: .down, keycode: code, repeatCount: 0, metaState: 0),
                .keycode(action: .up, keycode: code, repeatCount: 0, metaState: 0)]
    }
}

public enum PointerMapper {
    public static let fingerID = UInt64.max - 1

    public static func touch(_ action: TouchAction, at point: CGPoint,
                             geometry: VideoGeometry) throws -> ControlMessage {
        .touch(action: action, pointerID: fingerID, position: try geometry.position(for: point),
               pressure: action == .up ? 0 : 1, actionButton: 0, buttons: 0)
    }

    // Deltas are expressed in scroll steps, not wire-format fixed point.
    public static func scroll(at point: CGPoint, horizontal: CGFloat, vertical: CGFloat,
                              geometry: VideoGeometry, buttons: UInt32 = 0) throws -> ControlMessage {
        guard horizontal.isFinite, vertical.isFinite else { throw InputMappingError.invalidScroll }
        return .scroll(position: try geometry.position(for: point),
                       horizontal: Float(min(max(horizontal, -16), 16)),
                       vertical: Float(min(max(vertical, -16), 16)), buttons: buttons)
    }
}

public enum AppKitPointerMapper {
    public static func touch(_ action: TouchAction, event: NSEvent, view: NSView,
                             width: UInt16, height: UInt16) throws -> ControlMessage {
        let geometry = try VideoGeometry(bounds: view.bounds, width: width, height: height, isFlipped: view.isFlipped)
        return try PointerMapper.touch(action, at: view.convert(event.locationInWindow, from: nil), geometry: geometry)
    }

    public static func scroll(event: NSEvent, view: NSView, width: UInt16, height: UInt16) throws -> ControlMessage {
        let geometry = try VideoGeometry(bounds: view.bounds, width: width, height: height, isFlipped: view.isFlipped)
        // Precise trackpad deltas are in points; one typical line is 10 points.
        let divisor: CGFloat = event.hasPreciseScrollingDeltas ? 10 : 1
        return try PointerMapper.scroll(at: view.convert(event.locationInWindow, from: nil),
                                        horizontal: event.scrollingDeltaX / divisor,
                                        vertical: event.scrollingDeltaY / divisor, geometry: geometry)
    }
}
