import AppKit
import Testing
@testable import AndroidMirrorerApp

@MainActor @Test func panelChildWindowsAreNotOutsideClicks() {
    let panel = NSPanel()
    let sheet = NSWindow()
    let nested = NSWindow()
    let statusWindow = NSWindow()
    let unrelated = NSWindow()
    panel.addChildWindow(sheet, ordered: .above)
    sheet.addChildWindow(nested, ordered: .above)
    defer {
        sheet.removeChildWindow(nested)
        panel.removeChildWindow(sheet)
    }

    #expect(MirrorPanelController.isPanelInteraction(panel, panel: panel, statusWindow: statusWindow))
    #expect(MirrorPanelController.isPanelInteraction(sheet, panel: panel, statusWindow: statusWindow))
    #expect(MirrorPanelController.isPanelInteraction(nested, panel: panel, statusWindow: statusWindow))
    #expect(MirrorPanelController.isPanelInteraction(statusWindow, panel: panel, statusWindow: statusWindow))
    #expect(!MirrorPanelController.isPanelInteraction(unrelated, panel: panel, statusWindow: statusWindow))
    #expect(!MirrorPanelController.isPanelInteraction(nil, panel: panel, statusWindow: statusWindow))
}
