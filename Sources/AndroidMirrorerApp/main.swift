import AppKit
import SwiftUI

@main
struct AndroidMirrorerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // AppDelegate owns the status item; this keeps SwiftUI from creating a second window.
        MenuBarExtra("Android Mirrorer", systemImage: "iphone", isInserted: .constant(false)) {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.openSettings(nil)
                }
                .keyboardShortcut(",")
            }
        }
    }
}
