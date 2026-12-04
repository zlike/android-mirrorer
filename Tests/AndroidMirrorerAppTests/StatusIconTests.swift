import AppKit
import Testing
@testable import AndroidMirrorerApp

@Test func statusIconsExistOnCurrentSystem() {
    for status in [AppStatus.disconnected, .connectedIdle, .streaming, .error("error")] {
        #expect(NSImage(systemSymbolName: status.symbolName, accessibilityDescription: nil) != nil)
    }
}
