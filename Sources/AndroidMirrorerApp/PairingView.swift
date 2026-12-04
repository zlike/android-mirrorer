import ADBKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingView: View {
    @ObservedObject var viewModel: MirrorerViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var pairingAddress = ""
    @State private var pairingCode = ""
    @State private var connectAddress = ""
    @State private var status = ""
    @State private var isWorking = false
    @State private var qr: QRPairing?
    @State private var rememberService = false

    var body: some View {
        ScrollView {
            pairingContent
        }
        .frame(width: 390)
        .frame(maxHeight: 540)
        .task { viewModel.startWirelessDiscovery() }
        .onDisappear { viewModel.stopWirelessDiscoveryIfUnneeded() }
        .onChange(of: viewModel.wirelessServices) { _, snapshot in
            Task { await pairMatchingQR(in: snapshot) }
        }
        .onChange(of: isWorking) { _, working in
            if !working {
                Task { await pairMatchingQR(in: viewModel.wirelessServices) }
            }
        }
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
            .disabled(isWorking || pairingAddress.isEmpty || pairingCode.isEmpty || viewModel.adbClient == nil)
            Divider()
            if let qr, let image = qrImage(qr.payload) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 170, height: 170)
                    .accessibilityLabel("Wireless Debugging pairing QR code")
                Text("On the phone, choose Pair device with QR code and scan this code.")
                    .font(.caption)
            } else {
                Button("Show pairing QR code") {
                    viewModel.record(.qrCreated)
                    qr = QRPairing.generate()
                }
                .disabled(isWorking || viewModel.adbClient == nil)
            }
            Divider()
            TextField("Wireless Debugging connection IP:port", text: $connectAddress)
            Button("Connect") {
                Task { await connect() }
            }
            .disabled(isWorking || connectAddress.isEmpty || viewModel.adbClient == nil)
            Toggle("Remember selected advertised services for reconnect", isOn: $rememberService)
                .font(.caption)
            ForEach(viewModel.wirelessServices.filter { $0.kind == .connect }, id: \.id) { service in
                Button("Connect to \(service.name)") {
                    Task { await connect(to: service.adbAddress, service: service) }
                }
                .disabled(isWorking || viewModel.adbClient == nil)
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
        isWorking = true
        defer { isWorking = false }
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
        isWorking = true
        defer { isWorking = false }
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

    private func pairMatchingQR(in services: [WirelessService]) async {
        guard let qr, let service = services.first(where: { qr.matches($0) }),
              let client = viewModel.adbClient, !isWorking else { return }
        self.qr = nil
        isWorking = true
        defer { isWorking = false }
        let started = Date()
        viewModel.record(.qrServiceMatched)
        viewModel.record(.qrPairStarted)
        let model = viewModel
        do {
            _ = try await client.pair(service: service, code: qr.password) { stage in
                await model.record(DiagnosticLog.Event(stage: stage))
            }
            viewModel.record(.qrPairSucceeded, elapsed: Date().timeIntervalSince(started))
            status = "Paired. Choose the advertised connection or enter its address."
        } catch {
            viewModel.record(.qrPairFailed, error: error, elapsed: Date().timeIntervalSince(started))
            status = error.localizedDescription
        }
    }

    private func qrImage(_ payload: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 5, y: 5)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
