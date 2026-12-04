import AppKit

enum PanelGeometry {
    static func anchoredFrame(
        below anchor: NSRect,
        size: NSSize,
        within visibleFrame: NSRect
    ) -> NSRect {
        let x = min(
            max(anchor.midX - size.width / 2, visibleFrame.minX),
            visibleFrame.maxX - size.width
        )
        let y = max(visibleFrame.minY, anchor.minY - size.height)
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    static func clampedFrame(_ frame: NSRect, within visibleFrame: NSRect) -> NSRect {
        let width = min(frame.width, visibleFrame.width)
        let height = min(frame.height, visibleFrame.height)
        let x = min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - width)
        let y = min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}
