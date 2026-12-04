import ADBKit
import InputMapper
import SwiftUI

struct MirroringPanel: View {
    @ObservedObject var viewModel: MirrorerViewModel
    @AppStorage(VirtualDisplayApp.appKey) private var virtualDisplayApp = ""
    let onPinChanged: (Bool) -> Void
    let onOpenSettings: () -> Void
    @State private var showPairing = false
    @State private var showAdvanced = false
    @State private var showForgetConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.55)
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
        .confirmationDialog("Forget the enrolled device?", isPresented: $showForgetConfirmation) {
            Button("Forget Device", role: .destructive) {
                Task { await viewModel.forgetDevice() }
            }
        } message: {
            Text("Mirroring will stop and this app's Wi-Fi reconnect approval will be removed. ADB pairing remains on the phone and shared server.")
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
            Button {
                showAdvanced.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .accessibilityLabel("Advanced")
            .help("Advanced display options. Current display: \(viewModel.displayMode.rawValue)")
            .popover(isPresented: $showAdvanced) {
                advancedOptions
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

    private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Advanced")
                .font(.headline)
            Text("Display: \(viewModel.displayMode.rawValue)")
                .font(.subheadline)
            Picker("Display", selection: $viewModel.displayMode) {
                ForEach(DisplayMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(displayChangesDisabled)
            Text("Main mirrors the phone screen. Virtual opens a separate display.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if displayChangesDisabled {
                Text("Display options can be changed when the stream is stopped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if viewModel.displayMode == .virtual {
                TextField("App to open (name or package)", text: $virtualDisplayApp)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .disabled(displayChangesDisabled)
                Text("Most launchers don't draw on a virtual display, so it stays empty without an app. Personal-profile apps only.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    private var displayChangesDisabled: Bool {
        viewModel.hasActiveStream || viewModel.isStarting || viewModel.isStopping
    }

    private var preview: some View {
        Group {
            if let videoView = viewModel.videoView {
                VideoSurface(view: videoView)
            } else if viewModel.showsInlinePairing {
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
                    if !viewModel.deviceMessage.isEmpty {
                        Text(viewModel.deviceMessage).font(.caption)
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
                    if !viewModel.deviceMessage.isEmpty {
                        Text(viewModel.deviceMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if !viewModel.hasEnrollment && !viewModel.devices.isEmpty &&
                        !viewModel.devices.contains(where: \.isReady) {
                        Text("Authorize USB or Wireless Debugging on the phone and wait for it to come online.")
                            .font(.caption)
                            .multilineTextAlignment(.center)
                    }
                    if viewModel.unverifiedCandidate != nil {
                        Button("Use Unverified Device") { viewModel.confirmUnverifiedDevice() }
                        Button("Cancel") { viewModel.cancelUnverifiedDevice() }
                    } else if !viewModel.hasEnrollment {
                        ForEach(viewModel.devices.filter(\.isReady), id: \.serial) { device in
                            Button("Use \(device.properties["model"] ?? "Android") (\(device.transport.rawValue), \(device.serial))") {
                                viewModel.enrollDevice(device.serial)
                            }
                            .disabled(viewModel.isIdentifyingDevice)
                        }
                    } else if viewModel.selectedDeviceSerial != nil &&
                                viewModel.devices.contains(where: { $0.serial != viewModel.selectedDeviceSerial }) {
                        Text("Other connected transports are ignored. Forget the enrolled device to use another.")
                            .font(.caption)
                            .multilineTextAlignment(.center)
                    }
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
                 : (viewModel.automaticMirroringPaused ? "Automatic mirroring paused" : "ADB connection is not a stream"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            if viewModel.hasActiveStream || viewModel.isStarting {
                Button(viewModel.isStarting ? "Cancel" : "Stop") {
                    viewModel.pauseAutomaticMirroring()
                    Task { await viewModel.coordinator?.stop(reason: .user) }
                }
                .disabled(viewModel.isStopping)
                .buttonStyle(.plain)
            } else if case .error = viewModel.status {
                Button("Retry") {
                    if viewModel.coordinator?.hasSession == true {
                        Task { await viewModel.coordinator?.stop(reason: .error) }
                    } else {
                        viewModel.retryDeviceTracking()
                    }
                }
                .disabled(viewModel.isStarting || viewModel.isStopping)
                .buttonStyle(.plain)
            } else {
                Button(viewModel.isStarting ? "Starting…" : "Mirror") {
                    viewModel.requestManualStart()
                }
                .disabled(viewModel.isStarting || viewModel.isStopping || viewModel.status != .connectedIdle)
                .buttonStyle(.plain)
            }
            Button("Pair…") {
                showPairing = true
            }
            .font(.system(size: 11))
            .buttonStyle(.plain)
            if viewModel.hasEnrollment {
                Button("Forget…") { showForgetConfirmation = true }
                    .disabled(viewModel.isStopping)
                    .font(.system(size: 11))
                    .buttonStyle(.plain)
            }
            Button("Settings…") {
                onOpenSettings()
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
