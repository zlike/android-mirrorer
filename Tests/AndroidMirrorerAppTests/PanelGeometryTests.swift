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

@Test func fittedSizeMatchesPortraitPhoneAspectInsteadOfFixedPanel() throws {
    let chrome = CGSize(width: 24, height: 230)
    let size = try #require(PanelGeometry.fittedContentSize(
        video: CGSize(width: 1080, height: 2400), chrome: chrome,
        previewLongSide: 640, minWidth: 340, maxSize: CGSize(width: 1440, height: 1200)
    ))
    let preview = CGSize(width: size.width - chrome.width, height: size.height - chrome.height)
    #expect(abs(preview.width / preview.height - 1080.0 / 2400.0) < 0.01)
    #expect(size.width >= 340)
}

@Test func fittedSizeFollowsRotationAndStaysOnScreen() throws {
    let chrome = CGSize(width: 24, height: 230)
    let maxSize = CGSize(width: 800, height: 700)
    let landscape = try #require(PanelGeometry.fittedContentSize(
        video: CGSize(width: 2400, height: 1080), chrome: chrome,
        previewLongSide: 900, minWidth: 340, maxSize: maxSize
    ))
    #expect(landscape.width > landscape.height)
    #expect(landscape.width <= maxSize.width && landscape.height <= maxSize.height)
    let preview = CGSize(width: landscape.width - chrome.width, height: landscape.height - chrome.height)
    #expect(abs(preview.width / preview.height - 2400.0 / 1080.0) < 0.01)
}

@Test func resizeHeightKeepsPreviewAspect() throws {
    let height = try #require(PanelGeometry.contentHeight(
        forWidth: 424, video: CGSize(width: 900, height: 1950), chrome: CGSize(width: 24, height: 230)
    ))
    #expect(height == 1097)
    #expect(PanelGeometry.contentHeight(forWidth: 424, video: .zero, chrome: .zero) == nil)
}
