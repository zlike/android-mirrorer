import AppKit
import XCTest
@testable import InputMapper

final class InputMapperTests: XCTestCase {
    func testPortraitAspectFitAndClamp() throws {
        let geometry = try VideoGeometry(bounds: CGRect(x: 10, y: 20, width: 400, height: 400),
                                         width: 100, height: 200, isFlipped: false)
        XCTAssertEqual(geometry.videoRect, CGRect(x: 110, y: 20, width: 200, height: 400))
        XCTAssertEqual(try geometry.position(for: CGPoint(x: 210, y: 220)),
                       VideoPosition(x: 50, y: 100, width: 100, height: 200))
        XCTAssertEqual(try geometry.position(for: CGPoint(x: -20, y: 500)),
                       VideoPosition(x: 0, y: 0, width: 100, height: 200))
        XCTAssertEqual(try geometry.position(for: CGPoint(x: 500, y: -20)),
                       VideoPosition(x: 100, y: 200, width: 100, height: 200))
    }

    func testLandscapeFlippedAndInvalidGeometry() throws {
        let geometry = try VideoGeometry(bounds: CGRect(x: 0, y: 0, width: 400, height: 400),
                                         width: 200, height: 100, isFlipped: true)
        XCTAssertEqual(geometry.videoRect, CGRect(x: 0, y: 100, width: 400, height: 200))
        XCTAssertEqual(try geometry.position(for: CGPoint(x: 100, y: 150)),
                       VideoPosition(x: 50, y: 25, width: 200, height: 100))
        XCTAssertThrowsError(try VideoGeometry(bounds: .zero, width: 200, height: 100, isFlipped: true))
        XCTAssertThrowsError(try geometry.position(for: CGPoint(x: CGFloat.infinity, y: 0)))
    }

    func testTouchAndScroll() throws {
        let geometry = try VideoGeometry(bounds: CGRect(x: 0, y: 0, width: 100, height: 200),
                                         width: 100, height: 200, isFlipped: true)
        let point = CGPoint(x: 25, y: 50)
        let position = try geometry.position(for: point)
        for action in [TouchAction.down, .move, .up] {
            XCTAssertEqual(try PointerMapper.touch(action, at: point, geometry: geometry),
                           .touch(action: action, pointerID: UInt64.max - 1, position: position,
                                  pressure: action == .up ? 0 : 1, actionButton: 0, buttons: 0))
        }
        XCTAssertEqual(try PointerMapper.scroll(at: point, horizontal: 20, vertical: -2, geometry: geometry),
                       .scroll(position: position, horizontal: 16, vertical: -2, buttons: 0))
        XCTAssertThrowsError(try PointerMapper.scroll(at: point, horizontal: .nan, vertical: 0, geometry: geometry))
    }

    func testHIDPressReleaseModifiersRepeatAndRollover() throws {
        var keyboard = HIDKeyboard()
        XCTAssertEqual(try keyboard.key(macKeyCode: 56, isDown: true),
                       .uhidInput(id: 1, report: [2, 0, 0, 0, 0, 0, 0, 0]))
        XCTAssertEqual(try keyboard.key(macKeyCode: 0, isDown: true),
                       .uhidInput(id: 1, report: [2, 0, 4, 0, 0, 0, 0, 0]))
        XCTAssertNil(try keyboard.key(macKeyCode: 0, isDown: true, isRepeat: true))
        for key: UInt16 in [1, 2, 3, 4, 5, 6] { _ = try keyboard.key(macKeyCode: key, isDown: true) }
        XCTAssertEqual(try keyboard.key(macKeyCode: 6, isDown: false),
                       .uhidInput(id: 1, report: [2, 0, 4, 7, 9, 10, 11, 22]))
        _ = try keyboard.key(macKeyCode: 6, isDown: true)
        XCTAssertEqual(try keyboard.key(macKeyCode: 56, isDown: false),
                       .uhidInput(id: 1, report: [0, 0, 1, 1, 1, 1, 1, 1]))
        XCTAssertEqual(keyboard.releaseAll(), .uhidInput(id: 1, report: Array(repeating: 0, count: 8)))
        XCTAssertThrowsError(try keyboard.key(macKeyCode: 255, isDown: true))
    }

    func testSDKFallbackAndQuickActions() throws {
        XCTAssertEqual(try SDKKeyboard.key(macKeyCode: 123, action: .down),
                       .keycode(action: .down, keycode: 21, repeatCount: 0, metaState: 0))
        XCTAssertEqual(QuickAction.recents.messages,
                       [.keycode(action: .down, keycode: 187, repeatCount: 0, metaState: 0),
                        .keycode(action: .up, keycode: 187, repeatCount: 0, metaState: 0)])
        XCTAssertThrowsError(try SDKKeyboard.key(macKeyCode: 255, action: .up))
        let text = String(repeating: "a", count: 299) + "é"
        XCTAssertEqual(try SDKKeyboard.text(text), [.text(String(repeating: "a", count: 299)), .text("é")])
        XCTAssertThrowsError(try SDKKeyboard.text("a\0b"))
    }

    func testAppKitModifierEventsAndFocusLoss() throws {
        func flags(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers,
                             timestamp: 0, windowNumber: 0, context: nil,
                             characters: "", charactersIgnoringModifiers: "",
                             isARepeat: false, keyCode: code)!
        }
        var keyboard = AppKitHIDKeyboard()
        XCTAssertEqual(try keyboard.event(flags(56, .shift)),
                       [.uhidInput(id: 1, report: [2, 0, 0, 0, 0, 0, 0, 0])])
        XCTAssertEqual(try keyboard.event(flags(60, .shift)),
                       [.uhidInput(id: 1, report: [34, 0, 0, 0, 0, 0, 0, 0])])
        XCTAssertEqual(try keyboard.event(flags(56, .shift)),
                       [.uhidInput(id: 1, report: [32, 0, 0, 0, 0, 0, 0, 0])])
        XCTAssertEqual(keyboard.releaseAll(), .uhidInput(id: 1, report: Array(repeating: 0, count: 8)))
    }
}
