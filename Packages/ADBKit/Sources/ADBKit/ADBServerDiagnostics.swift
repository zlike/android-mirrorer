import Foundation

/// Underlying TCP connect failure behind `ADBPairingFailure.pairingClientStartFailed`.
/// Derived only from the strerror text; the endpoint in the log line is never returned.
public enum PairingConnectFailure: String, Sendable, Equatable {
    /// ECONNREFUSED: reachable host, nothing listening (pairing dialog closed or stale port).
    case connectionRefused
    /// EHOSTUNREACH. Also how a process denied macOS Local Network access commonly fails.
    case noRouteToHost
    /// ETIMEDOUT after ADB's 10 s connect timeout.
    case timedOut
    case networkUnreachable
    case hostDown
    case permissionDenied
    case other
}

public enum ADBServerStartOutcome: String, Sendable, Equatable {
    /// This call launched the server, so this process is its responsible code for macOS privacy.
    case startedByThisProcess
    /// An existing server was reused; its privacy attribution belongs to whoever started it.
    case alreadyRunning
}

public enum ADBServerDiagnostics {
    /// The server writes `ANDROID_ADB_LOG_PATH`, else `$TMPDIR/adb.<uid>.log` from the
    /// **server's** environment. This default uses the caller's environment, which matches
    /// for non-sandboxed processes of the same user. Sandboxed callers usually cannot read it.
    public static func defaultLogURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment["ANDROID_ADB_LOG_PATH"] { return URL(fileURLWithPath: path) }
        let directory = environment["TMPDIR"] ?? "/tmp"
        return URL(fileURLWithPath: directory).appendingPathComponent("adb.\(getuid()).log")
    }

    /// Reads at most the final `maxBytes` of the log and classifies the most recent pairing
    /// connect failure. Returns nil when none is present. Raw log content is never returned.
    public static func lastPairingConnectFailure(logURL: URL = defaultLogURL(), maxBytes: Int = 262_144) throws -> PairingConnectFailure? {
        let handle = try FileHandle(forReadingFrom: logURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0)
        let data = try handle.readToEnd() ?? Data()
        return classifyLastPairingConnectFailure(in: String(decoding: data, as: UTF8.self))
    }

    static func classifyLastPairingConnectFailure(in log: String) -> PairingConnectFailure? {
        let marker = "Failed to start pairing connection client ["
        guard let line = log.split(separator: "\n").last(where: { $0.contains(marker) }) else { return nil }
        // Format: ... [failed to connect to '<host:port>': <strerror>]
        guard let separator = line.range(of: "': ", options: .backwards) else { return .other }
        let reason = line[separator.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "] \r"))
        switch reason {
        case "Connection refused": return .connectionRefused
        case "No route to host": return .noRouteToHost
        case "Operation timed out": return .timedOut
        case "Network is unreachable": return .networkUnreachable
        case "Host is down": return .hostDown
        case "Permission denied", "Operation not permitted": return .permissionDenied
        default: return .other
        }
    }

    /// Connects to the loopback server port and closes immediately, without sending a request.
    static func isAcceptingConnections(_ endpoint: ADBServerEndpoint) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = endpoint.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

extension ADBClient {
    /// Runs `adb start-server`, reporting whether a server appeared to be listening beforehand.
    /// Racy hint only: it cannot establish which process started, or is responsible for, the server.
    public func startServer() async throws -> ADBServerStartOutcome {
        let endpoint = try serverEndpointOrEnvironment()
        let running = ADBServerDiagnostics.isAcceptingConnections(endpoint)
        try await runStartServer()
        return running ? .alreadyRunning : .startedByThisProcess
    }
}
