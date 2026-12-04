import Foundation
import Testing
import dnssd
@testable import ADBKit

@Suite struct ADBKitTests {
    private func frame(_ text: String) -> Data {
        Data((String(format: "%04x", text.utf8.count) + text).utf8)
    }

    @Test func trackingPartialAndCoalescedFramesIncludingEmptySnapshot() throws {
        let text = "PIXEL\tdevice product:husky model:Pixel_8_Pro transport_id:1\n192.168.1.3:34567\toffline transport_id:2\n"
        let bytes = frame(text) + frame("") + frame("OTHER\tunauthorized\n")
        var parser = DeviceTrackParser()
        #expect(try parser.append(Data(bytes.prefix(3))) == [])
        #expect(try parser.append(Data(bytes.dropFirst(3).prefix(9))) == [])
        let snapshots = try parser.append(Data(bytes.dropFirst(12)))
        #expect(snapshots.count == 3)
        #expect(snapshots[0].map(\.state) == ["device", "offline"])
        #expect(snapshots[0][0].properties["model"] == "Pixel_8_Pro")
        #expect(snapshots[0][0].transport == .usb)
        #expect(snapshots[0][1].transport == .wifi)
        #expect(snapshots[1].isEmpty)
        #expect(!snapshots[2][0].isReady)
        try parser.finish()
    }

    @Test func invalidAndTruncatedTrackingDataAreReported() throws {
        var invalid = DeviceTrackParser()
        #expect(throws: ADBError.self) { try invalid.append(Data("zzzz".utf8)) }
        var truncated = DeviceTrackParser()
        _ = try truncated.append(Data("0005abc".utf8))
        #expect(throws: ADBError.self) { try truncated.finish() }
        #expect(throws: ADBError.self) { try DeviceTrackParser.parseSnapshot("malformed") }
        let devices = try DeviceTrackParser.parseSnapshot("USB no permissions (user denied)\n")
        #expect(devices.first?.state == "no permissions")
    }

    @Test func qrPayloadAndMatching() throws {
        let qr = try QRPairing(serviceName: "studio-test", password: "0123456789")
        #expect(qr.payload == "WIFI:T:ADB;S:studio-test;P:0123456789;;")
        #expect(qr.matches(WirelessService(name: qr.serviceName, kind: .pairing)))
        #expect(!qr.matches(WirelessService(name: qr.serviceName, kind: .connect)))
        #expect(WirelessService(name: qr.serviceName, kind: .pairing).adbAddress == qr.serviceName)
        #expect(WirelessService(name: qr.serviceName, kind: .connect).adbAddress == "\(qr.serviceName)._adb-tls-connect._tcp")
        #expect(throws: ADBError.self) { try QRPairing(serviceName: "studio-x;P:injected", password: "0123456789") }
        #expect(throws: ADBError.self) { try QRPairing(serviceName: "studio-x", password: "short") }
        let generated = QRPairing.generate()
        _ = try QRPairing(serviceName: generated.serviceName, password: generated.password)
        #expect(generated.password != QRPairing.generate().password)
    }

    @Test func usbPreferenceRequiresSameVerifiedIdentityAndOnlineState() throws {
        let devices = try DeviceTrackParser.parseSnapshot(
            "USB device\nOTHER device\nadb-wifi._adb-tls-connect._tcp device\n")
        let wifi = IdentifiedDevice(device: devices[2], hardwareSerial: "verified")
        let usb = IdentifiedDevice(device: devices[0], hardwareSerial: "verified")
        let other = IdentifiedDevice(device: devices[1], hardwareSerial: "other")
        #expect(TransportSelector.preferred(for: "verified", in: [wifi, other])?.serial == wifi.device.serial)
        #expect(TransportSelector.preferred(for: "verified", in: [wifi, usb, other])?.serial == "USB")
        let offline = try DeviceTrackParser.parseSnapshot("USB offline\n")[0]
        #expect(TransportSelector.preferred(for: "verified", in: [
            wifi, IdentifiedDevice(device: offline, hardwareSerial: "verified")
        ])?.serial == wifi.device.serial)
        #expect(TransportSelector.preferred(for: "", in: [wifi, usb]) == nil)
    }

    @Test func clientArgumentsShellQuotingAndZeroStatusConnectionFailure() async throws {
        let runner = RecordingRunner(response: "connected to phone\n")
        let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: runner)
        _ = try await client.connect(address: "phone")
        #expect(runner.arguments == ["connect", "phone"])
        _ = try await client.shell(serial: "USB", arguments: ["echo", "a'b;$(id)"])
        #expect(runner.arguments == ["-s", "USB", "shell", "-T", "'echo' 'a'\\''b;$(id)'"])
        let failure = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                    runner: RecordingRunner(response: "failed to connect to phone\n"))
        do {
            _ = try await failure.connect(address: "phone")
            Issue.record("Zero exit status must not hide an ADB connection failure")
        } catch { #expect(error is ADBError) }
        do {
            _ = try await client.connect(address: "-bad-option")
            Issue.record("Option injection must be rejected")
        } catch { #expect(error is ADBError) }
    }

    @Test func trackingEOFAndCommandFailureAreSurfaced() async throws {
        let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                  runner: RecordingRunner(data: frame("")))
        var snapshots = 0
        do {
            for try await devices in client.trackDevices() {
                snapshots += 1
                #expect(devices.isEmpty)
            }
            Issue.record("Tracking EOF must be visible")
        } catch { #expect(error as? ADBError == .trackingEnded) }
        #expect(snapshots == 1)

        do {
            for try await _ in ADBProcessRunner().stream(ADBCommand(
                executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: []
            )) {}
            Issue.record("Nonzero exit must throw")
        } catch {
            guard case ADBError.commandFailed(let status, _) = error else { Issue.record("\(error)"); return }
            #expect(status != 0)
        }
    }

    @Test(.timeLimit(.minutes(1))) func reconnectRetriesThenWaitsForChangedAdvertisement() async throws {
        let recorder = RetryRecorder()
        let reconnect = WirelessReconnect(connect: { address in
            await recorder.connect(address)
            throw ADBError.commandFailed(status: 1, message: "offline")
        }, sleep: { delay in await recorder.sleep(delay) })
        let service = WirelessService(name: "paired", kind: .connect)
        await reconnect.setApprovedServiceIDs([service.id])
        await reconnect.update([service])
        var iterator = reconnect.events.makeAsyncIterator()
        while let event = await iterator.next() {
            if case .exhausted = event { break }
        }
        let delays = await recorder.delays
        let count = await recorder.addresses.count
        #expect(delays == [1, 2, 5, 15])
        #expect(count == 5)
        await reconnect.update([service, WirelessService(name: "stranger", kind: .connect)])
        let unchanged = await recorder.addresses.count
        #expect(unchanged == 5)
        await reconnect.update([WirelessService(name: "paired", kind: .connect, revision: 1)])
        while let event = await iterator.next() {
            if case .exhausted = event { break }
        }
        let changed = await recorder.addresses.count
        #expect(changed == 10)
        await reconnect.stop()
    }

    @Test(.timeLimit(.minutes(1))) func reconnectSuccessStopsAndUnknownPairingServicesAreIgnored() async throws {
        let recorder = RetryRecorder()
        let reconnect = WirelessReconnect(connect: { address in await recorder.connect(address) },
                                          sleep: { delay in await recorder.sleep(delay) })
        let service = WirelessService(name: "paired", kind: .connect)
        let pairing = WirelessService(name: "qr", kind: .pairing)
        await reconnect.update([service, pairing])
        let before = await recorder.addresses.count
        #expect(before == 0)
        await reconnect.setApprovedServiceIDs([service.id, pairing.id])
        for await event in reconnect.events {
            if case .connected = event { break }
        }
        let addresses = await recorder.addresses
        let delays = await recorder.delays
        #expect(addresses == [service.adbAddress])
        #expect(delays.isEmpty)
        await reconnect.stop()
    }

    @Test func allocatedPortIsValidated() async throws {
        let runner = RecordingRunner(response: "43123\n")
        let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: runner)
        #expect(try await client.forwardTCP(serial: "USB", remote: "localabstract:scrcpy") == 43123)
        #expect(runner.arguments == ["-s", "USB", "forward", "--no-rebind", "tcp:0", "localabstract:scrcpy"])
        let invalid = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                   runner: RecordingRunner(response: "0\n"))
        await #expect(throws: ADBError.self) {
            try await invalid.forwardTCP(serial: "USB", remote: "localabstract:scrcpy")
        }
    }

    @Test(.timeLimit(.minutes(1))) func ownedProcessLaunchStopAndRepeatedWait() async throws {
        let process = try await ADBProcessRunner().launch(ADBCommand(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: nil
        ))
        try await process.stopAndWait()
        try await process.stopAndWait()
        await #expect(throws: CancellationError.self) { try await process.wait() }
    }

    @Test(.timeLimit(.minutes(1))) func processTimeoutAndLaunchFailureAreExplicit() async throws {
        let process = try await ADBProcessRunner().launch(ADBCommand(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 0.02
        ))
        do {
            try await process.wait()
            Issue.record("Timeout must throw")
        } catch { #expect(error as? ADBError == .timedOut) }
        await #expect(throws: (any Error).self) {
            try await ADBProcessRunner().launch(ADBCommand(
                executable: URL(fileURLWithPath: "/no/such/adb"), arguments: []
            ))
        }
    }

    @Test func processDrainsStdoutAndStderrAndReportsRemoteFailure() async throws {
        let process = try await ADBProcessRunner().launch(ADBCommand(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf hello; printf diagnostic >&2; exit 7"]
        ))
        var output = Data()
        do {
            for try await data in process.output { output.append(data) }
            Issue.record("Exit 7 must fail")
        } catch {
            #expect(error as? ADBError == .commandFailed(status: 7, message: "diagnostic"))
        }
        #expect(String(decoding: output, as: UTF8.self) == "hello")
        await #expect(throws: ADBError.self) { try await process.wait() }
        await #expect(throws: ADBError.self) { try await process.stopAndWait() }
    }

    @Test(.timeLimit(.minutes(1))) func stopEscalatesWhenChildIgnoresTermination() async throws {
        let start = ContinuousClock.now
        let process = try await ADBProcessRunner().launch(ADBCommand(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; printf ready; exec /bin/sleep 30"], timeout: nil
        ))
        var iterator = process.output.makeAsyncIterator()
        let ready = try await iterator.next()
        #expect(ready == Data("ready".utf8))
        #expect(start.duration(to: .now) < .seconds(5))
        let stop = ContinuousClock.now
        try await process.stopAndWait()
        #expect(stop.duration(to: .now) < .seconds(5))
        await #expect(throws: CancellationError.self) { try await process.wait() }
    }

    @Test(.timeLimit(.minutes(1))) func serviceRemovalCancelsRetrySleep() async throws {
        let recorder = RetryRecorder()
        let gate = SleepGate()
        let reconnect = WirelessReconnect(connect: { address in
            await recorder.connect(address)
            throw ADBError.commandFailed(status: 1, message: "offline")
        }, sleep: { _ in try await gate.sleep() })
        let service = WirelessService(name: "paired", kind: .connect)
        await reconnect.setApprovedServiceIDs([service.id])
        await reconnect.update([service])
        var events = gate.events.makeAsyncIterator()
        #expect(await events.next() == "sleeping")
        await reconnect.update([])
        #expect(await events.next() == "cancelled")
        #expect(await recorder.addresses.count == 1)
        await reconnect.stop()
    }

    @Test func pairDisconnectPushAndFailureResponses() async throws {
        let server = try FakeADBServer(reply: "OKAY" + smartFrame("Successfully paired to phone [guid=abc]"))
        defer { server.stop() }
        let paired = RecordingRunner(response: "")
        let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: paired,
                                   serverEndpoint: server.endpoint)
        _ = try await client.pair(address: "phone:12345", code: "123456")
        #expect(paired.arguments == ["start-server"])
        #expect(paired.standardInput == nil)
        #expect(server.requests == ["host:pair:123456:phone:12345"])
        try await client.push(serial: "USB", local: URL(fileURLWithPath: "/tmp/server file"), remote: "/data/local/tmp/server")
        #expect(paired.arguments == ["-s", "USB", "push", "/tmp/server file", "/data/local/tmp/server"])
        let disconnected = RecordingRunner(response: "disconnected phone:12345\n")
        let disconnectClient = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: disconnected)
        _ = try await disconnectClient.disconnect(address: "phone:12345")
        #expect(disconnected.arguments == ["disconnect", "phone:12345"])

        let failed = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                  runner: RecordingRunner(response: "Failed: synthetic\n"))
        await #expect(throws: ADBError.self) { try await failed.disconnect(address: "phone:12345") }
        await #expect(throws: ADBError.self) { try await failed.pair(address: "phone:12345", code: "12:34") }
    }

    @Test func invalidTimeoutDoesNotLaunch() async throws {
        await #expect(throws: ADBError.self) {
            try await ADBProcessRunner().launch(ADBCommand(
                executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: .nan
            ))
        }
    }

    @Test func pairingSuccessRedactsSecretAndEnvironmentEndpointIsExplicit() async throws {
        let server = try FakeADBServer(reply: "OKAY" + smartFrame("Successfully paired to synthetic-secret"))
        defer { server.stop() }
        let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                   runner: RecordingRunner(response: ""), serverEndpoint: server.endpoint)
        let output = try await client.pair(address: "192.0.2.3:34567", code: "synthetic-secret")
        #expect(output == "Successfully paired to [redacted]")
        #expect(try ADBServerEndpoint.environment([:]) == ADBServerEndpoint(port: 5037))
        #expect(try ADBServerEndpoint.environment(["ANDROID_ADB_SERVER_PORT": "5038"]) == ADBServerEndpoint(port: 5038))
        for environment in [["ANDROID_ADB_SERVER_PORT": "0"], ["ADB_SERVER_SOCKET": "tcp:remote:5037"],
                            ["ANDROID_ADB_SERVER_ADDRESS": "remote"]] {
            #expect(throws: ADBError.self) { try ADBServerEndpoint.environment(environment) }
        }
    }

    @Test func processInputIsAvailableAndEndsAtEOF() async throws {
        let process = try await ADBProcessRunner().launch(ADBCommand(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
            standardInput: Data("synthetic-input\n".utf8)
        ))
        var received = Data()
        for try await chunk in process.output { received.append(chunk) }
        try await process.wait()
        #expect(received == Data("synthetic-input\n".utf8))
        await #expect(throws: ADBError.self) {
            try await ADBProcessRunner().launch(ADBCommand(
                executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], standardInput: Data(count: 4097)
            ))
        }
    }

    /// The server sends OKAY then FAIL+string; the CLI misreads that as a length.
    @Test func pairingServerFailuresAreClassifiedWithoutRawReasons() async throws {
        let cases: [(String, ADBPairingFailure)] = [
            ("OKAY" + "FAIL" + smartFrame("Failed: Wrong password or connection was dropped."), .wrongPasswordOrConnectionDropped),
            ("OKAY" + "FAIL" + smartFrame("Failed to parse address for pairing: synthetic-secret 192.0.2.3"), .addressRejected),
            ("OKAY" + "FAIL" + smartFrame("Invalid port while parsing address [192.0.2.3:0]"), .addressRejected),
            ("OKAY" + "FAIL" + smartFrame("Failed: unable to create pairing client."), .pairingClientUnavailable),
            ("OKAY" + "FAIL" + smartFrame("Failed: Unable to start pairing client."), .pairingClientStartFailed),
            ("OKAY" + "FAIL" + smartFrame(""), .certificateUnavailable),
            ("OKAY" + "FAIL" + smartFrame("Failed: Successfully paired but server returned unknown response=x"), .unexpectedPeerResponse),
            ("OKAY" + "FAIL" + smartFrame("synthetic-secret at 192.0.2.3"), .unrecognizedReason),
            ("OKAY" + smartFrame("Unexpected synthetic-secret"), .unrecognizedReason),
            ("FAIL" + smartFrame("unknown host service"), .serverRejectedRequest),
            ("OKAY" + "FAIL" + "00", .serverProtocolViolation),
            ("NOPE", .serverProtocolViolation),
        ]
        for (reply, expected) in cases {
            let server = try FakeADBServer(reply: reply)
            defer { server.stop() }
            let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                       runner: RecordingRunner(response: ""), serverEndpoint: server.endpoint)
            do {
                _ = try await client.pair(address: "192.0.2.3:34567", code: "synthetic-secret")
                Issue.record("Pairing must fail")
            } catch {
                #expect(error as? ADBPairingFailure == expected)
                #expect(!error.localizedDescription.contains("synthetic-secret"))
                #expect(!error.localizedDescription.contains("192.0.2.3"))
            }
        }
        let closed = try FakeADBServer(reply: "")
        let port = closed.endpoint
        closed.stop()
        let unreachable = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                        runner: RecordingRunner(response: ""), serverEndpoint: port)
        await #expect(throws: ADBPairingFailure.serverUnreachable) {
            try await unreachable.pair(address: "192.0.2.3:34567", code: "synthetic-secret")
        }
    }

    @Test func serverLogClassifiesOnlyLatestConnectErrno() throws {
        let line = { (reason: String) in
            "12-03 21:00:00.000  1  2 E adb     : pairing_client.cpp:133 Failed to start pairing connection client [failed to connect to '192.0.2.3:34567': \(reason)]"
        }
        #expect(ADBServerDiagnostics.classifyLastPairingConnectFailure(in: "--- adb starting ---\n") == nil)
        let cases: [(String, PairingConnectFailure)] = [
            ("Connection refused", .connectionRefused), ("No route to host", .noRouteToHost),
            ("Operation timed out", .timedOut), ("Network is unreachable", .networkUnreachable),
            ("Host is down", .hostDown), ("Operation not permitted", .permissionDenied),
            ("synthetic unexpected", .other),
        ]
        for (reason, expected) in cases {
            #expect(ADBServerDiagnostics.classifyLastPairingConnectFailure(in: line("Connection refused") + "\n" + line(reason)) == expected)
        }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("adbkit-\(UUID().uuidString).log")
        try (String(repeating: "x", count: 1000) + "\n" + line("No route to host") + "\n").write(to: log, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: log) }
        #expect(try ADBServerDiagnostics.lastPairingConnectFailure(logURL: log, maxBytes: 300) == .noRouteToHost)
        #expect(ADBServerDiagnostics.defaultLogURL(environment: ["TMPDIR": "/synthetic"]).path == "/synthetic/adb.\(getuid()).log")
        #expect(ADBServerDiagnostics.defaultLogURL(environment: ["ANDROID_ADB_LOG_PATH": "/synthetic/a.log"]).path == "/synthetic/a.log")
    }

    @Test func startServerReportsWhetherServerWasAlreadyListening() async throws {
        let server = try FakeADBServer(reply: "")
        let running = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                    runner: RecordingRunner(response: ""), serverEndpoint: server.endpoint)
        #expect(try await running.startServer() == .alreadyRunning)
        let port = server.endpoint
        server.stop()
        let runner = RecordingRunner(response: "")
        let stopped = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: runner, serverEndpoint: port)
        #expect(try await stopped.startServer() == .startedByThisProcess)
        #expect(runner.arguments == ["start-server"])
    }

    @Test func pairingCacheResolutionDistinguishesAbsentUnusableAndAmbiguous() throws {
        let service = WirelessService(name: "studio-synthetic", kind: .pairing)
        let listing = """
        List of discovered mdns services
        studio-unrelated\t_adb-tls-pairing._tcp\t192.0.2.1:12345
        studio-synthetic\t_adb-tls-connect._tcp\t192.0.2.2:23456
        studio-synthetic\t_adb-tls-pairing._tcp\t192.0.2.3:34567
        """
        #expect(try ADBClient.pairingAddress(for: service, in: listing) == "192.0.2.3:34567")
        #expect(try ADBClient.pairingAddress(for: service, in: "List of discovered mdns services\n") == nil)
        for invalid in ["0.0.0.0:12345", "192.0.2.3:0", "192.0.2.999:12345", "192.0.2.3:99999"] {
            #expect(throws: PairingEndpointError.unusableADBEndpoint) {
                try ADBClient.pairingAddress(
                    for: service, in: "studio-synthetic _adb-tls-pairing._tcp \(invalid)")
            }
        }
        #expect(throws: PairingEndpointError.ambiguousADBEndpoint) {
            try ADBClient.pairingAddress(for: service, in: listing + "\nstudio-synthetic _adb-tls-pairing._tcp 192.0.2.4:45678")
        }
    }

    @Test func servicePairingPrefersADBCacheThenFallsBackToNativeResolution() async throws {
        let service = WirelessService(name: "studio-synthetic", kind: .pairing)
        let server = try FakeADBServer(reply: "OKAY" + smartFrame("Successfully paired to synthetic endpoint"))
        defer { server.stop() }
        let cached = PairingCacheRunner()
        let unusedResolver = FakeResolver(result: .failure(PairingEndpointError.nativeResolutionTimedOut))
        let client = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: cached,
                                   endpointResolver: unusedResolver, serverEndpoint: server.endpoint)
        let cachedStages = PairingStages()
        _ = try await client.pair(service: service, code: "synthetic-only") { await cachedStages.append($0) }
        #expect(await cachedStages.values == [.cacheLookupStarted, .cacheEndpointReady, .handshakeStarted, .paired])
        #expect(cached.commands == [["mdns", "services"], ["start-server"]])
        #expect(unusedResolver.calls == 0)

        let missing = PairingCacheRunner(listing: "List of discovered mdns services\n")
        let resolver = FakeResolver(result: .success("192.0.2.9:40000"))
        let fallback = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: missing,
                                     endpointResolver: resolver, serverEndpoint: server.endpoint)
        let fallbackStages = PairingStages()
        _ = try await fallback.pair(service: service, code: "synthetic-only") { await fallbackStages.append($0) }
        #expect(await fallbackStages.values == [
            .cacheLookupStarted, .cacheMiss, .nativeResolutionStarted, .nativeEndpointReady, .handshakeStarted, .paired
        ])
        #expect(missing.commands == [["mdns", "services"], ["start-server"]])
        #expect(server.requests == ["host:pair:synthetic-only:192.0.2.3:34567",
                                    "host:pair:synthetic-only:192.0.2.9:40000"])
        #expect(resolver.calls == 1)

        for failure in [PairingEndpointError.nativeResolutionTimedOut, .nativeAmbiguousAddress] {
            let runner = PairingCacheRunner(listing: "")
            let failing = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: runner,
                                        endpointResolver: FakeResolver(result: .failure(failure)))
            let stages = PairingStages()
            await #expect(throws: failure) {
                try await failing.pair(service: service, code: "synthetic-only") { await stages.append($0) }
            }
            #expect(await stages.values == [.cacheLookupStarted, .cacheMiss, .nativeResolutionStarted, .nativeResolutionFailed])
            #expect(runner.commands == [["mdns", "services"]])
        }
        let invalidNative = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                          runner: PairingCacheRunner(listing: ""),
                                          endpointResolver: FakeResolver(result: .success("invalid")))
        let invalidNativeStages = PairingStages()
        await #expect(throws: PairingEndpointError.nativeNoIPv4Address) {
            try await invalidNative.pair(service: service, code: "synthetic-only") { await invalidNativeStages.append($0) }
        }
        #expect(await invalidNativeStages.values == [.cacheLookupStarted, .cacheMiss, .nativeResolutionStarted, .nativeResolutionFailed])
        let ambiguous = PairingCacheRunner(listing: """
        studio-synthetic _adb-tls-pairing._tcp 192.0.2.3:34567
        studio-synthetic _adb-tls-pairing._tcp 192.0.2.4:34567
        """)
        let noFallback = FakeResolver(result: .success("192.0.2.9:40000"))
        let ambiguousClient = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"), runner: ambiguous,
                                            endpointResolver: noFallback)
        let ambiguousStages = PairingStages()
        await #expect(throws: PairingEndpointError.ambiguousADBEndpoint) {
            try await ambiguousClient.pair(service: service, code: "synthetic-only") { await ambiguousStages.append($0) }
        }
        #expect(await ambiguousStages.values == [.cacheLookupStarted, .cacheLookupFailed])
        #expect(ambiguous.commands == [["mdns", "services"]])
        #expect(noFallback.calls == 0)

        let lookupFailure = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                          runner: PairingCacheRunner(failLookup: true))
        let lookupStages = PairingStages()
        await #expect(throws: ADBError.self) {
            try await lookupFailure.pair(service: service, code: "synthetic-only") { await lookupStages.append($0) }
        }
        #expect(await lookupStages.values == [.cacheLookupStarted, .cacheLookupFailed])

        let failedServer = try FakeADBServer(reply: "OKAY" + "FAIL" + smartFrame("Failed: Unable to start pairing client."))
        defer { failedServer.stop() }
        let handshakeClient = try ADBClient(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                            runner: PairingCacheRunner(), serverEndpoint: failedServer.endpoint)
        let handshakeStages = PairingStages()
        await #expect(throws: ADBPairingFailure.pairingClientStartFailed) {
            try await handshakeClient.pair(service: service, code: "synthetic-only") { await handshakeStages.append($0) }
        }
        #expect(await handshakeStages.values == [.cacheLookupStarted, .cacheEndpointReady, .handshakeStarted, .handshakeFailed])
    }

    /// Registers a synthetic local-only service and A record on this Mac; nothing is multicast.
    @Test func nativeResolverResolvesLocalOnlySyntheticService() async throws {
        let suffix = UUID().uuidString.prefix(8)
        let host = "adbkit-test-\(suffix).local."
        let name = "adbkit-test-\(suffix)"
        var connection: DNSServiceRef?
        #expect(DNSServiceCreateConnection(&connection) == kDNSServiceErr_NoError)
        defer { if let connection { DNSServiceRefDeallocate(connection) } }
        var record: DNSRecordRef?
        var ipv4 = in_addr()
        inet_pton(AF_INET, "127.0.0.1", &ipv4)
        let recordStatus = withUnsafeBytes(of: &ipv4) { bytes in
            DNSServiceRegisterRecord(connection, &record, DNSServiceFlags(kDNSServiceFlagsUnique),
                                     kDNSServiceInterfaceIndexLocalOnly, host, UInt16(kDNSServiceType_A),
                                     UInt16(kDNSServiceClass_IN), UInt16(bytes.count), bytes.baseAddress, 120,
                                     { _, _, _, _, _ in }, nil)
        }
        #expect(recordStatus == kDNSServiceErr_NoError)
        var registration: DNSServiceRef?
        let port = UInt16(43210).bigEndian
        #expect(DNSServiceRegister(&registration, 0, kDNSServiceInterfaceIndexLocalOnly, name,
                                   WirelessServiceKind.pairing.rawValue, "local.", host, port, 0, nil,
                                   nil, nil) == kDNSServiceErr_NoError)
        defer { if let registration { DNSServiceRefDeallocate(registration) } }
        let queue = DispatchQueue(label: "ADBKitTests.DNSSDRegistration")
        DNSServiceSetDispatchQueue(connection, queue)
        DNSServiceSetDispatchQueue(registration, queue)

        let endpoint = try await DNSSDPairingResolver().resolveIPv4Endpoint(
            for: WirelessService(name: name, kind: .pairing), timeout: 5)
        #expect(endpoint == "127.0.0.1:43210")
        await #expect(throws: PairingEndpointError.nativeResolutionTimedOut) {
            try await DNSSDPairingResolver().resolveIPv4Endpoint(
                for: WirelessService(name: "adbkit-absent-\(suffix)", kind: .pairing), timeout: 0.5)
        }
    }
}

private final class FakeResolver: PairingEndpointResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls = 0
    private let result: Result<String, Error>
    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCalls
    }
    init(result: Result<String, Error>) { self.result = result }
    func resolveIPv4Endpoint(for service: WirelessService, timeout: TimeInterval) async throws -> String {
        lock.withLock { storedCalls += 1 }
        return try result.get()
    }
}

private final class RecordingRunner: ADBCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var storedArguments: [String] = []
    private var storedInput: Data?
    private let data: Data
    var arguments: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedArguments
    }
    var standardInput: Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedInput
    }
    init(response: String) { data = Data(response.utf8) }
    init(data: Data) { self.data = data }
    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        lock.lock()
        storedArguments = command.arguments
        storedInput = command.standardInput
        lock.unlock()
        return AsyncThrowingStream { continuation in
            continuation.yield(data)
            continuation.finish()
        }
    }
}

private func smartFrame(_ value: String) -> String { String(format: "%04x", value.utf8.count) + value }

/// Loopback stand-in for the ADB server smart socket; replies with scripted bytes.
private final class FakeADBServer: @unchecked Sendable {
    let endpoint: ADBServerEndpoint
    private let listener: Int32
    private let reply: Data
    private let lock = NSLock()
    private var storedRequests: [String] = []
    var requests: [String] { lock.withLock { storedRequests } }

    init(reply: String) throws {
        self.reply = Data(reply.utf8)
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 4) == 0
                    && getsockname(listener, $0, &length) == 0
            }
        }
        guard bound else { throw ADBError.invalidInput("Fake server failed to bind.") }
        endpoint = ADBServerEndpoint(port: UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in serve() }
    }

    private var stopped = false
    private let closed = DispatchSemaphore(value: 0)

    /// The serving thread owns closing the listener, so its fd number cannot be reused under it.
    func stop() {
        let first = lock.withLock { () -> Bool in
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        _ = ADBServerDiagnostics.isAcceptingConnections(endpoint)
        closed.wait()
    }

    private func serve() {
        defer {
            close(listener)
            closed.signal()
        }
        while true {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            if lock.withLock({ stopped }) {
                close(connection)
                return
            }
            if let header = readExactly(connection, 4), let length = Int(header, radix: 16),
               let request = readExactly(connection, length) {
                lock.withLock { storedRequests.append(request) }
                _ = reply.withUnsafeBytes { write(connection, $0.baseAddress, reply.count) }
            }
            close(connection)
        }
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> String? {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let received = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count - offset) }
            guard received > 0 else { return nil }
            offset += received
        }
        return String(decoding: buffer, as: UTF8.self)
    }
}

private final class PairingCacheRunner: ADBCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var storedCommands: [[String]] = []
    private let listing: String
    private let failLookup: Bool
    init(listing: String = "List of discovered mdns services\nstudio-synthetic _adb-tls-pairing._tcp 192.0.2.3:34567\n",
         failLookup: Bool = false) {
        self.listing = listing
        self.failLookup = failLookup
    }
    var commands: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return storedCommands
    }

    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        lock.lock()
        storedCommands.append(command.arguments)
        lock.unlock()
        let response = command.arguments == ["mdns", "services"]
            ? listing
            : "Enter pairing code: Successfully paired to synthetic endpoint\n"
        return AsyncThrowingStream { continuation in
            if failLookup && command.arguments == ["mdns", "services"] {
                continuation.finish(throwing: ADBError.commandFailed(status: 1, message: "synthetic failure"))
                return
            }
            continuation.yield(Data(response.utf8))
            continuation.finish()
        }
    }
}

private actor PairingStages {
    private(set) var values: [QRPairingStage] = []
    func append(_ stage: QRPairingStage) { values.append(stage) }
}

private actor RetryRecorder {
    var delays: [UInt64] = []
    var addresses: [String] = []
    func connect(_ address: String) { addresses.append(address) }
    func sleep(_ delay: UInt64) { delays.append(delay) }
}

private final class SleepGate: Sendable {
    let events: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation

    init() {
        let stream = AsyncStream<String>.makeStream()
        events = stream.stream
        continuation = stream.continuation
    }

    func sleep() async throws {
        continuation.yield("sleeping")
        do { try await Task.sleep(nanoseconds: 60_000_000_000) }
        catch {
            continuation.yield("cancelled")
            throw error
        }
    }
}
