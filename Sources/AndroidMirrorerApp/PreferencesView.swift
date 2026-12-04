import AppKit
import SwiftUI

struct PreferencesView: View {
    @AppStorage(DisplayMode.defaultsKey) private var displayMode = DisplayMode.main.rawValue
    @AppStorage("adbPathOverride") private var adbPath = ""
    @AppStorage("compatibilityMode") private var compatibilityMode = false
    @AppStorage("physicalKeyboard") private var physicalKeyboard = false
    @AppStorage(VirtualDisplayApp.appKey) private var virtualDisplayApp = ""
    @AppStorage(VirtualDisplayApp.systemBarsKey) private var virtualDisplaySystemBars = false

    var body: some View {
        Form {
            Picker("Default display", selection: Binding(
                get: { DisplayMode.resolved(displayMode) },
                set: { displayMode = $0.rawValue }
            )) {
                ForEach(DisplayMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            Text("The default display applies the next time the app starts.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Virtual display app", text: $virtualDisplayApp, prompt: Text("App name or package"))
            Toggle("Show Android status and navigation bars on virtual display", isOn: $virtualDisplaySystemBars)
            TextField("ADB executable path", text: $adbPath, prompt: Text("Detect automatically"))
            Toggle("Compatibility mode (H.264 and raw audio)", isOn: $compatibilityMode)
            Toggle("Use physical keyboard (UHID)", isOn: $physicalKeyboard)
            Text("UHID may be unavailable or target the wrong display on some devices. The SDK fallback has limited text and IME support.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Screen-off controls the phone's physical display, including during virtual-display sessions. A disconnect may prevent restoration.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Wireless pairing requires Android Wireless Debugging to be enabled on the device. Managed-device policies may restrict debugging or screen capture.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Diagnostics: ~/Library/Logs/Android Mirrorer/diagnostics.log")
                .font(.caption)
                .textSelection(.enabled)
            Button("Show diagnostics in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([DiagnosticLog.defaultURL])
            }
        }
        .padding(20)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
