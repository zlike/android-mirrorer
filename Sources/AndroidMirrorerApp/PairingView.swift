import SwiftUI

struct PairingView: View {
    @ObservedObject var viewModel: MirrorerViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var pairingAddress = ""
    @State private var pairingCode = ""
    @State private var connectAddress = ""
    @State private var status = ""
    @State private var isWorking = false

    var body: some View {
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
            TextField("Wireless Debugging connection IP:port", text: $connectAddress)
            Button("Connect") {
                Task { await connect() }
            }
            .disabled(isWorking || connectAddress.isEmpty || viewModel.adbClient == nil)
            if !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 390)
    }

    private func pair() async {
        guard let client = viewModel.adbClient else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await client.pair(address: pairingAddress, code: pairingCode)
            pairingCode = ""
            status = "Paired. Connect using the Wireless Debugging connection address."
        } catch {
            status = error.localizedDescription
        }
    }

    private func connect() async {
        guard let client = viewModel.adbClient else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await client.connect(address: connectAddress)
            status = "Connected. Select the device in the panel."
        } catch {
            status = error.localizedDescription
        }
    }
}
