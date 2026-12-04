import Foundation

public enum QRPairingStage: Equatable, Sendable {
    case cacheLookupStarted, cacheLookupFailed, cacheEndpointReady
    case handshakeStarted, handshakeFailed, paired
}

public struct ADBClient: Sendable {
    public let executable: URL
    private let runner: any ADBCommandRunning

    public init(executable: URL? = nil, runner: any ADBCommandRunning = ADBProcessRunner()) throws {
        if let executable {
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw ADBError.executableNotFound
            }
            self.executable = executable
        } else {
            let candidates = [
                "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Android/sdk/platform-tools/adb").path
            ]
            guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw ADBError.executableNotFound
            }
            self.executable = URL(fileURLWithPath: path)
        }
        self.runner = runner
    }

    @discardableResult
    public func pair(
        service: WirelessService, code: String,
        onStage: @Sendable (QRPairingStage) async -> Void = { _ in }
    ) async throws -> String {
        guard service.kind == .pairing else {
            throw ADBError.invalidInput("Select a pairing service, not a connection service.")
        }
        // NWBrowser and ADB do not share discovery caches. Resolve in ADB's cache
        // once before pairing instead of treating a browser event as ADB readiness.
        await onStage(.cacheLookupStarted)
        let address: String
        do {
            let services = try await execute(["mdns", "services"])
            address = try Self.pairingAddress(for: service, in: services)
        } catch {
            await onStage(.cacheLookupFailed)
            throw error
        }
        await onStage(.cacheEndpointReady)
        await onStage(.handshakeStarted)
        do {
            let result = try await pair(address: address, code: code)
            await onStage(.paired)
            return result
        } catch {
            await onStage(.handshakeFailed)
            throw error
        }
    }

    static func pairingAddress(for service: WirelessService, in output: String) throws -> String {
        var addresses = Set<String>()
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count == 3, fields[0] == service.name,
                  fields[1] == WirelessServiceKind.pairing.rawValue else { continue }
            let parts = fields[2].split(separator: ":", omittingEmptySubsequences: false)
            let octets = parts.first?.split(separator: ".", omittingEmptySubsequences: false) ?? []
            guard parts.count == 2, octets.count == 4,
                  octets.allSatisfy({ UInt8($0) != nil }),
                  octets.contains(where: { UInt8($0) != 0 }),
                  let port = UInt16(parts[1]), port > 0 else {
                throw ADBError.invalidInput("ADB has no usable IPv4 pairing endpoint for this service.")
            }
            addresses.insert(fields[2])
        }
        guard !addresses.isEmpty else {
            throw ADBError.invalidInput("The pairing service is visible to macOS but is not resolved in ADB's mDNS cache. Keep the phone's pairing dialog open and retry explicitly after discovery is ready.")
        }
        guard addresses.count == 1, let address = addresses.first else {
            throw ADBError.invalidInput("ADB resolved more than one endpoint for this pairing service. Restart the pairing dialog before retrying.")
        }
        return address
    }

    @discardableResult
    public func pair(address: String, code: String) async throws -> String {
        try Self.validate(address, label: "pairing address")
        try Self.validate(code, label: "pairing code")
        guard code.utf8.count <= 256 else { throw ADBError.invalidInput("Pairing code is too long.") }
        let response: String
        do {
            response = try await execute(["pair", address], standardInput: Data((code + "\n").utf8))
        } catch ADBError.commandFailed(let status, let message) {
            var diagnostic = message.replacingOccurrences(of: code, with: "[redacted]")
            if diagnostic.contains("couldn't read status message") {
                diagnostic += "\nADB did not expose the underlying pairing failure. Verify that Wireless Debugging's pairing dialog is still open and that this is a pairing instance or pairing IP:port, not a connection endpoint."
            }
            throw ADBError.commandFailed(status: status, message: diagnostic)
        }
        var output = response.replacingOccurrences(of: code, with: "[redacted]")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = "Enter pairing code:"
        if output.hasPrefix(prompt) {
            output = String(output.dropFirst(prompt.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard output.hasPrefix("Successfully paired") else {
            throw ADBError.commandFailed(status: 0, message: output)
        }
        return output
    }

    @discardableResult
    public func connect(address: String) async throws -> String {
        try Self.validate(address, label: "connection address")
        let output = try await execute(["connect", address])
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // ADB can return exit status zero with a failed connection response.
        guard text.hasPrefix("connected to ") || text.hasPrefix("already connected to ") else {
            throw ADBError.commandFailed(status: 0, message: output)
        }
        return output
    }

    @discardableResult
    public func disconnect(address: String) async throws -> String {
        try Self.validate(address, label: "connection address")
        let output = try await execute(["disconnect", address])
        guard output.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("disconnected ") else {
            throw ADBError.commandFailed(status: 0, message: output)
        }
        return output
    }

    public func push(serial: String, local: URL, remote: String) async throws {
        try Self.validate(serial, label: "device selector")
        try Self.validate(remote, label: "remote path")
        _ = try await execute(["-s", serial, "push", local.path, remote], timeout: 300)
    }

    /// Returns ADB output, including the allocated port when local is `tcp:0`.
    @discardableResult
    public func forward(serial: String, local: String, remote: String) async throws -> String {
        try Self.validate(serial, label: "device selector")
        try Self.validate(local, label: "local socket")
        try Self.validate(remote, label: "remote socket")
        return try await execute(["-s", serial, "forward", "--no-rebind", local, remote])
    }

    public func removeForward(serial: String, local: String) async throws {
        try Self.validate(serial, label: "device selector")
        try Self.validate(local, label: "local socket")
        _ = try await execute(["-s", serial, "forward", "--remove", local])
    }

    public func forwardTCP(serial: String, remote: String) async throws -> UInt16 {
        let output = try await forward(serial: serial, local: "tcp:0", remote: remote)
        guard let port = UInt16(output.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            throw ADBError.commandFailed(status: 0, message: "ADB returned an invalid allocated TCP port: \(output)")
        }
        return port
    }

    /// Consume output while running; retain the owner and call stopAndWait during teardown.
    public func launchShell(serial: String, arguments: [String]) async throws -> any ADBRunningProcess {
        let args = try Self.shellArguments(serial: serial, arguments: arguments)
        return try await runner.launch(ADBCommand(executable: executable, arguments: args, timeout: nil))
    }

    /// Arguments are individually quoted for the *remote* Android shell.
    public func shell(serial: String, arguments: [String], timeout: TimeInterval = 30) async throws -> String {
        try await execute(Self.shellArguments(serial: serial, arguments: arguments), timeout: timeout)
    }

    private static func shellArguments(serial: String, arguments: [String]) throws -> [String] {
        try Self.validate(serial, label: "device selector")
        guard !arguments.isEmpty, arguments.allSatisfy({ !$0.contains("\0") }) else {
            throw ADBError.invalidInput("A shell command without NUL bytes is required.")
        }
        let command = arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        return ["-s", serial, "shell", "-T", command]
    }

    public func hardwareSerial(for device: ADBDevice) async throws -> String {
        guard device.isReady else { throw ADBError.invalidInput("Device is not authorized and online.") }
        let serial = try await shell(serial: device.serial, arguments: ["getprop", "ro.serialno"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serial.isEmpty, serial != "unknown" else {
            throw ADBError.invalidInput("Device did not provide a hardware serial.")
        }
        return serial
    }

    public func trackDevices() -> AsyncThrowingStream<[ADBDevice], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var parser = DeviceTrackParser()
                    for try await data in runner.stream(ADBCommand(
                        executable: executable, arguments: ["track-devices", "-l"], timeout: nil
                    )) {
                        for snapshot in try parser.append(data) { continuation.yield(snapshot) }
                    }
                    try parser.finish()
                    throw ADBError.trackingEnded
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func execute(_ arguments: [String], timeout: TimeInterval = 30, standardInput: Data? = nil) async throws -> String {
        var data = Data()
        for try await chunk in runner.stream(ADBCommand(
            executable: executable, arguments: arguments, timeout: timeout, standardInput: standardInput
        )) {
            data.append(chunk)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func validate(_ value: String, label: String) throws {
        guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("\0"),
              !value.contains("\n"), !value.contains("\r") else {
            throw ADBError.invalidInput("Invalid \(label).")
        }
    }
}
