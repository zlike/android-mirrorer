import ADBKit
import InputMapper
import SwiftUI

struct MirroringPanel: View {
    @ObservedObject var viewModel: MirrorerViewModel
    @AppStorage(VirtualDisplayApp.appKey) private var virtualDisplayApp = ""
    let onPinChanged: (Bool) -> Void
    @State private var showPairing = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.55)
            displayPicker
            preview
            navigationControls
            footer
        }
        .frame(minWidth: 340, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .sheet(isPresented: $showPairing) {
            PairingView(viewModel: viewModel)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "iphone")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.selectedDeviceName ?? "Android Mirrorer")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(viewModel.status.label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if !viewModel.diagnosticWarning.isEmpty {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help(viewModel.diagnosticWarning)
                    .accessibilityLabel(viewModel.diagnosticWarning)
            }
            if !viewModel.devices.isEmpty {
                Menu {
                    ForEach(viewModel.devices, id: \.serial) { device in
                        Button {
                            viewModel.selectDevice(device.serial)
                        } label: {
                            Text("\(device.properties["model"] ?? device.serial) (\(device.transport.rawValue), \(device.state))")
                        }
                    }
                } label: {
                    Image(systemName: "iphone.and.arrow.forward")
                }
                .disabled(viewModel.hasActiveStream)
                .help("Select an ADB transport")
            }
            Button {
                viewModel.coordinator?.setMuted(!viewModel.isMuted)
            } label: {
                Image(systemName: viewModel.isMuted ? "speaker.slash" : "speaker.wave.2")
            }
            .help(viewModel.isMuted ? "Unmute" : "Mute")
            .disabled(!viewModel.hasActiveStream)
            Button {
                viewModel.coordinator?.setScreenOff(!viewModel.isScreenOff)
            } label: {
                Image(systemName: viewModel.isScreenOff ? "sun.max" : "moon.zzz")
            }
            .help(viewModel.isScreenOff ? "Request physical screen on" : "Request physical screen off")
            .disabled(!viewModel.hasActiveStream)
            Button {
                onPinChanged(!viewModel.isPinned)
            } label: {
                Image(systemName: viewModel.isPinned ? "pin.fill" : "pin")
            }
            .help(viewModel.isPinned ? "Return to menu bar panel" : "Detach as a floating window")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private var displayPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(viewModel.hasActiveStream ? "Stop the stream to switch" : "Display",
                      systemImage: "rectangle.on.rectangle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Display", selection: $viewModel.displayMode) {
                    ForEach(DisplayMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 144)
                .disabled(viewModel.hasActiveStream || viewModel.isStarting)
                .help(viewModel.hasActiveStream ? "Stop the stream to switch displays." : "Virtual opens a separate display; Main mirrors the phone screen.")
            }
            if !viewModel.hasActiveStream && viewModel.displayMode == .virtual {
                TextField("App to open (name or package)", text: $virtualDisplayApp)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .disabled(viewModel.isStarting)
                Text("Most launchers don't draw on a virtual display, so it stays empty without an app. Personal-profile apps only.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var preview: some View {
        Group {
            if let videoView = viewModel.videoView {
                VideoSurface(view: videoView)
            } else if viewModel.status == .disconnected && viewModel.hasDeviceSnapshot && !viewModel.isStarting {
                VStack(spacing: 8) {
                    if let qr = viewModel.pairingQR {
                        PairingQRCodeView(qr: qr)
                        Text(viewModel.pairingBusy
                             ? "Pairing…"
                             : "On your phone, open Wireless Debugging and choose Pair device with QR code.")
                            .font(.system(size: 12))
                            .multilineTextAlignment(.center)
                    } else if !viewModel.pairingStatus.isEmpty {
                        Text(viewModel.pairingStatus).font(.system(size: 12))
                        if viewModel.pairingAttemptFinished {
                            Button("New QR code") { viewModel.newPairingQR() }
                        }
                    }
                    if !viewModel.wirelessStatus.isEmpty {
                        Text(viewModel.wirelessStatus).font(.caption)
                        Button("Retry wireless discovery") { viewModel.startWirelessDiscovery() }
                            .font(.caption)
                    }
                }
                .padding(8)
            } else if viewModel.status == .disconnected && !viewModel.hasDeviceSnapshot {
                Text("Looking for Android devices…")
            } else {
                VStack(spacing: 12) {
                    Image(systemName: viewModel.status.symbolName)
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(emptyTitle)
                        .font(.system(size: 14, weight: .semibold))
                    Text(emptyDescription)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 270)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.primary.opacity(0.025))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewModel.previewSize = $0 }
        .padding(.horizontal, 12)
    }

    private var navigationControls: some View {
        HStack(spacing: 26) {
            navButton("chevron.left", title: "Back", action: .back)
            navButton("circle", title: "Home", action: .home)
            navButton("square.on.square", title: "Recents", action: .recents)
            Divider().frame(height: 24)
            navButton("speaker.minus", title: "Volume down", action: .volumeDown)
            navButton("speaker.plus", title: "Volume up", action: .volumeUp)
            navButton("power", title: "Power", action: .power)
        }
        .padding(.vertical, 15)
        .disabled(!viewModel.hasActiveStream)
        .opacity(viewModel.hasActiveStream ? 1 : 0.4)
    }

    private var footer: some View {
        HStack {
            Image(systemName: "wifi")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(viewModel.hasActiveStream
                 ? (viewModel.audioStatus.isEmpty ? "Stream active" : viewModel.audioStatus)
                 : "ADB connection is not a stream")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            if viewModel.hasActiveStream {
                Button("Stop") {
                    Task { await viewModel.coordinator?.stop(reason: .user) }
                }
                .disabled(viewModel.isStopping)
                .buttonStyle(.plain)
            } else if case .error = viewModel.status {
                Button("Retry") {
                    viewModel.retryDeviceTracking()
                }
                .disabled(viewModel.isStarting || viewModel.isStopping)
                .buttonStyle(.plain)
            } else {
                Button(viewModel.isStarting ? "Starting…" : "Mirror") {
                    viewModel.coordinator?.requestStart()
                }
                .disabled(viewModel.isStarting || viewModel.isStopping || viewModel.status != .connectedIdle)
                .buttonStyle(.plain)
            }
            Button("Pair…") {
                showPairing = true
            }
            .font(.system(size: 11))
            .buttonStyle(.plain)
            Button("Settings…") {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
            .font(.system(size: 11))
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private var emptyTitle: String {
        switch viewModel.status {
        case .disconnected: "No Android device connected"
        case .connectedIdle: "Ready to mirror"
        case .streaming: "Waiting for video"
        case .error: "Unable to connect"
        }
    }

    private var emptyDescription: String {
        switch viewModel.status {
        case .disconnected:
            "Pair a device with Wireless Debugging or connect it over USB."
        case .connectedIdle:
            "ADB is connected. Mirroring is not active."
        case .streaming:
            "The stream is active, but no video frame has arrived yet."
        case .error(let message):
            message
        }
    }

    private func navButton(_ symbol: String, title: String, action: QuickAction) -> some View {
        Button {
            viewModel.coordinator?.send(action.messages)
        } label: {
            Image(systemName: symbol)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .help(title)
    }
}
