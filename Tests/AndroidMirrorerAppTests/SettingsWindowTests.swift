import AppKit
import SwiftUI
import Testing
@testable import AndroidMirrorerApp

@Suite(.serialized)
struct SettingsWindowTests {
    @MainActor @Test func settingsWindowCanBeReopenedWithoutCreatingAnotherWindow() throws {
        _ = NSApplication.shared
        let controller = SettingsWindowController()
        let window = try #require(controller.window)
        defer { window.close() }

        #expect(window.contentViewController is NSHostingController<PreferencesView>)
        controller.present()
        #expect(window.isVisible)
        controller.present()
        #expect(controller.window === window)
        #expect(window.isVisible)

        window.close()
        #expect(!window.isVisible)
        controller.present()
        #expect(controller.window === window)
        #expect(window.isVisible)
    }

    @MainActor @Test func settingsMenuActionReusesTheDelegateWindow() throws {
        _ = NSApplication.shared
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let delegate = AppDelegate()
        let item = NSMenuItem(title: "Settings…", action: #selector(AppDelegate.openSettings(_:)), keyEquivalent: ",")
        item.target = delegate
        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        let window = try #require(NSApp.windows.first {
            !existing.contains(ObjectIdentifier($0)) && $0.title == "Android Mirrorer Settings"
        })
        defer { window.close() }
        #expect(window.isVisible)

        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        #expect(NSApp.windows.filter {
            !existing.contains(ObjectIdentifier($0)) && $0.title == "Android Mirrorer Settings"
        }.count == 1)
    }
}
