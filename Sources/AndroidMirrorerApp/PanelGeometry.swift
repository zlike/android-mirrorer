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

extension PanelGeometry {
    /// Content size whose preview area matches the video aspect. `chrome` is the space the
    /// header, picker, controls and padding take; `previewLongSide` sets the scale. Narrow
    /// videos grow to `minWidth` rather than letterbox, then everything shrinks to `maxSize`.
    static func fittedContentSize(
        video: CGSize,
        chrome: CGSize,
        previewLongSide: CGFloat,
        minWidth: CGFloat,
        maxSize: CGSize
    ) -> CGSize? {
        guard video.width > 0, video.height > 0, previewLongSide > 0 else { return nil }
        let aspect = video.width / video.height
        var preview = aspect < 1
            ? CGSize(width: previewLongSide * aspect, height: previewLongSide)
            : CGSize(width: previewLongSide, height: previewLongSide / aspect)
        if preview.width + chrome.width < minWidth {
            let width = minWidth - chrome.width
            preview = CGSize(width: width, height: width / aspect)
        }
        let limit = min(
            1,
            max(maxSize.width - chrome.width, 1) / preview.width,
            max(maxSize.height - chrome.height, 1) / preview.height
        )
        return CGSize(
            width: (preview.width * limit + chrome.width).rounded(),
            height: (preview.height * limit + chrome.height).rounded()
        )
    }

    /// Height that keeps the preview at the video aspect for a user-chosen width.
    static func contentHeight(forWidth width: CGFloat, video: CGSize, chrome: CGSize) -> CGFloat? {
        guard video.width > 0, video.height > 0 else { return nil }
        return (max(width - chrome.width, 1) * video.height / video.width + chrome.height).rounded()
    }
}
