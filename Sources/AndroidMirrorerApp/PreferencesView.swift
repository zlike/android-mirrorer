import SwiftUI

struct PreferencesView: View {
    @AppStorage("defaultDisplayMode") private var displayMode = DisplayMode.virtual.rawValue
    @AppStorage("adbPathOverride") private var adbPath = ""

    var body: some View {
        Form {
            Picker("Default display", selection: $displayMode) {
                ForEach(DisplayMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode.rawValue)
                }
            }
            TextField("ADB executable path", text: $adbPath, prompt: Text("Detect automatically"))
            Text("Wireless pairing requires Android Wireless Debugging to be enabled on the device. Managed-device policies may restrict debugging or screen capture.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 420)
    }
}
