import AppKit
import Testing
@testable import AndroidMirrorerApp

@Test func anchoredFrameCentersBelowStatusItemAndStaysOnScreen() {
    let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let anchor = NSRect(x: 1390, y: 875, width: 28, height: 22)
    let frame = PanelGeometry.anchoredFrame(
        below: anchor,
        size: NSSize(width: 380, height: 620),
        within: visible
    )

    #expect(frame.maxX == visible.maxX)
    #expect(frame.maxY == anchor.minY)
    #expect(visible.contains(frame))
}

@Test func clampedFrameBringsRestoredWindowIntoVisibleArea() {
    let visible = NSRect(x: 0, y: 0, width: 1000, height: 700)
    let restored = NSRect(x: 900, y: -100, width: 500, height: 800)

    let frame = PanelGeometry.clampedFrame(restored, within: visible)

    #expect(frame == NSRect(x: 500, y: 0, width: 500, height: 700))
}
