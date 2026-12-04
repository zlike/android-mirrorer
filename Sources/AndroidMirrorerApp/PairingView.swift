import ADBKit
import SwiftUI

struct PairingView: View {
    @ObservedObject var viewModel: MirrorerViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var pairingAddress = ""
    @State private var pairingCode = ""
    @State private var connectAddress = ""
    @State private var status = ""
    @State private var rememberService = false

    var body: some View {
        ScrollView {
            pairingContent
        }
        .frame(width: 390)
        .frame(maxHeight: 540)
        .onAppear { viewModel.setPairingSheetVisible(true) }
        .onDisappear { viewModel.setPairingSheetVisible(false) }
    }

    private var pairingContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Wireless Debugging")
                .font(.headline)
            Text("On your phone, open Wireless Debugging and choose Pair device with pairing code. Pairing and connection ports are different.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Pairing IP:port", text: $pairingAddress)
            SecureField("Pairing code", text: $pairingCode)
            Button("Pair") {
                Task { await pair() }
            }
            .disabled(viewModel.pairingBusy || pairingAddress.isEmpty || pairingCode.isEmpty || viewModel.adbClient == nil)
            Divider()
            if let qr = viewModel.pairingQR {
                PairingQRCodeView(qr: qr)
                Text("On the phone, choose Pair device with QR code and scan this code.")
                    .font(.caption)
            } else {
                Button("Show pairing QR code") {
                    viewModel.newPairingQR()
                }
                .disabled(viewModel.pairingBusy || viewModel.adbClient == nil)
            }
            if !viewModel.pairingStatus.isEmpty {
                Text(viewModel.pairingStatus).font(.caption)
            }
            Divider()
            TextField("Wireless Debugging connection IP:port", text: $connectAddress)
            Button("Connect") {
                Task { await connect() }
            }
            .disabled(viewModel.pairingBusy || connectAddress.isEmpty || viewModel.adbClient == nil)
            Toggle("Remember selected advertised services for reconnect", isOn: $rememberService)
                .font(.caption)
            ForEach(viewModel.wirelessServices.filter { $0.kind == .connect }, id: \.id) { service in
                Button("Connect to \(service.name)") {
                    Task { await connect(to: service.adbAddress, service: service) }
                }
                .disabled(viewModel.pairingBusy || viewModel.adbClient == nil)
            }
            Button("Forget remembered Wi-Fi services") {
                Task { await viewModel.forgetWirelessServices() }
            }
            .font(.caption)
            if !viewModel.wirelessStatus.isEmpty {
                Text(viewModel.wirelessStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !viewModel.diagnosticWarning.isEmpty {
                Text(viewModel.diagnosticWarning)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
            }
        }
        .padding(20)
    }

    private func pair() async {
        guard let client = viewModel.adbClient else { return }
        guard viewModel.beginPairingOperation() else { return }
        defer { viewModel.endPairingOperation() }
        let started = Date()
        viewModel.record(.codePairStarted)
        do {
            _ = try await client.pair(address: pairingAddress, code: pairingCode)
            viewModel.record(.codePairSucceeded, elapsed: Date().timeIntervalSince(started))
            pairingCode = ""
            status = "Paired. Connect using the Wireless Debugging connection address."
        } catch {
            viewModel.record(.codePairFailed, error: error, elapsed: Date().timeIntervalSince(started))
            status = error.localizedDescription
        }
    }

    private func connect() async {
        await connect(to: connectAddress)
    }

    private func connect(to address: String, service: WirelessService? = nil) async {
        guard let client = viewModel.adbClient else { return }
        guard viewModel.canConnect(to: address) else {
            status = "Forget the enrolled device before connecting a different transport."
            return
        }
        let generation = viewModel.enrollmentGeneration
        guard viewModel.beginPairingOperation() else { return }
        defer { viewModel.endPairingOperation() }
        let started = Date()
        viewModel.record(.connectStarted)
        do {
            _ = try await client.connect(address: address)
            guard viewModel.canCompleteConnection(to: address, generation: generation) else {
                status = "The enrolled device changed while connecting. Check the connection before retrying."
                return
            }
            viewModel.record(.connectSucceeded, elapsed: Date().timeIntervalSince(started))
            if rememberService, let service {
                await viewModel.rememberWirelessService(service)
            }
            status = "Connected. Enroll the device in the panel if needed."
        } catch {
            viewModel.record(.connectFailed, error: error, elapsed: Date().timeIntervalSince(started))
            status = error.localizedDescription
        }
    }

}
