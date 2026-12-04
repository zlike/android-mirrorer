import Foundation

/// Local ADB server smart-socket endpoint (loopback only).
public struct ADBServerEndpoint: Sendable, Equatable {
    public let port: UInt16

    public init(port: UInt16) { self.port = port }

    /// Mirrors the CLI's `ANDROID_ADB_SERVER_PORT` (default 5037). Remote or custom
    /// server sockets are rejected explicitly rather than silently ignored.
    public static func environment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> ADBServerEndpoint {
        if environment["ADB_SERVER_SOCKET"] != nil || environment["ANDROID_ADB_SERVER_ADDRESS"] != nil {
            throw ADBError.invalidInput("ADB_SERVER_SOCKET and ANDROID_ADB_SERVER_ADDRESS are not supported for pairing; use a local server port.")
        }
        guard let value = environment["ANDROID_ADB_SERVER_PORT"] else { return ADBServerEndpoint(port: 5037) }
        guard let port = UInt16(value), port > 0 else {
            throw ADBError.invalidInput("ANDROID_ADB_SERVER_PORT must be between 1 and 65535.")
        }
        return ADBServerEndpoint(port: port)
    }
}

/// Pairing failure reported by the ADB server. Each case corresponds to a fixed AOSP
/// `adb_wifi_pair_device` response; the raw text is never exposed because some
/// responses include the endpoint.
public enum ADBPairingFailure: Error, Equatable, LocalizedError {
    /// `Failed: Wrong password or connection was dropped.` ADB does not distinguish these.
    case wrongPasswordOrConnectionDropped
    /// `Failed to parse address…` or `Invalid port…`.
    case addressRejected
    /// `Failed: unable to create pairing client.`
    case pairingClientUnavailable
    /// `Failed: Unable to start pairing client.`
    case pairingClientStartFailed
    /// Empty reason: ADB could not create its pairing certificate.
    case certificateUnavailable
    /// `Failed: Successfully paired but server returned unknown response…`
    case unexpectedPeerResponse
    /// A reason this version of ADBKit does not recognize.
    case unrecognizedReason
    /// The server refused the `host:pair` request before starting pairing.
    case serverRejectedRequest
    /// The server reply did not follow the smart-socket protocol.
    case serverProtocolViolation
    /// Could not connect to the local ADB server.
    case serverUnreachable

    public var errorDescription: String? {
        switch self {
        case .wrongPasswordOrConnectionDropped:
            return "Pairing failed: ADB reports a wrong pairing code or a dropped connection (ADB does not distinguish these)."
        case .addressRejected: return "Pairing failed: ADB rejected the pairing address."
        case .pairingClientUnavailable: return "Pairing failed: ADB could not create its pairing client."
        case .pairingClientStartFailed: return "Pairing failed: ADB could not start its pairing client."
        case .certificateUnavailable: return "Pairing failed: ADB could not create its pairing certificate."
        case .unexpectedPeerResponse: return "Pairing failed: the phone returned an unexpected pairing response."
        case .unrecognizedReason: return "Pairing failed for a reason ADBKit does not recognize."
        case .serverRejectedRequest: return "The ADB server rejected the pairing request."
        case .serverProtocolViolation: return "The ADB server reply did not follow its protocol."
        case .serverUnreachable: return "Could not connect to the local ADB server."
        }
    }

    static func classify(_ reason: String) -> ADBPairingFailure {
        switch reason {
        case "Failed: Wrong password or connection was dropped.": return .wrongPasswordOrConnectionDropped
        case "Failed: unable to create pairing client.": return .pairingClientUnavailable
        case "Failed: Unable to start pairing client.": return .pairingClientStartFailed
        case "": return .certificateUnavailable
        default:
            if reason.hasPrefix("Failed to parse address for pairing") || reason.hasPrefix("Invalid port") {
                return .addressRejected
            }
            if reason.hasPrefix("Failed: Successfully paired but server returned unknown response") {
                return .unexpectedPeerResponse
            }
            return .unrecognizedReason
        }
    }
}

/// Sends `host:pair:<code>:<host>` over loopback and reads the reply correctly.
/// The CLI's `adb_query` misreads the server's post-OKAY `FAIL` frame as a length,
/// masking every pairing failure as "couldn't read status message".
enum ADBServerPairing {
    static func pair(endpoint: ADBServerEndpoint, host: String, code: String, timeout: TimeInterval) async throws -> String {
        let request = Data(("host:pair:" + code + ":" + host).utf8)
        guard request.count <= 0xFFFF else { throw ADBError.invalidInput("Pairing request is too long.") }
        var framed = Data(String(format: "%04x", request.count).utf8)
        framed.append(request)
        let exchange = SocketExchange(port: endpoint.port, deadline: Date().addingTimeInterval(timeout))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try exchange.run(framed) })
                }
            }
        } onCancel: {
            exchange.cancel()
        }
    }
}

private final class SocketExchange: @unchecked Sendable {
    private let port: UInt16
    private let deadline: Date
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false

    init(port: UInt16, deadline: Date) {
        self.port = port
        self.deadline = deadline
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        }
    }

    func run(_ request: Data) throws -> String {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw ADBPairingFailure.serverUnreachable }
        var nosigpipe: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        let alreadyCancelled = lock.withLock { () -> Bool in
            fd = socketFD
            return cancelled
        }
        defer {
            lock.withLock { fd = -1 }
            close(socketFD)
        }
        if alreadyCancelled { throw CancellationError() }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw ADBPairingFailure.serverUnreachable }
        try write(socketFD, request)

        let status = try read(socketFD, count: 4)
        if status == "FAIL" {
            _ = try readProtocolString(socketFD)
            throw ADBPairingFailure.serverRejectedRequest
        }
        guard status == "OKAY" else { throw ADBPairingFailure.serverProtocolViolation }
        // pair_service replies with either a protocol string (success) or FAIL + protocol string.
        let next = try read(socketFD, count: 4)
        if next == "FAIL" {
            throw ADBPairingFailure.classify(try readProtocolString(socketFD))
        }
        return try readString(socketFD, length: next)
    }

    private func readProtocolString(_ fd: Int32) throws -> String {
        try readString(fd, length: try read(fd, count: 4))
    }

    private func readString(_ fd: Int32, length hex: String) throws -> String {
        guard hex.utf8.count == 4, hex.allSatisfy(\.isHexDigit), let length = Int(hex, radix: 16) else {
            throw ADBPairingFailure.serverProtocolViolation
        }
        return length == 0 ? "" : try read(fd, count: length)
    }

    private func read(_ fd: Int32, count: Int) throws -> String {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            try waitUntilReady(fd, events: Int16(POLLIN))
            let received = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, count - offset) }
            if received > 0 {
                offset += received
            } else if received == 0 || errno != EINTR {
                if lock.withLock({ cancelled }) { throw CancellationError() }
                throw ADBPairingFailure.serverProtocolViolation
            }
        }
        return String(decoding: buffer, as: UTF8.self)
    }

    private func write(_ fd: Int32, _ data: Data) throws {
        var offset = 0
        while offset < data.count {
            try waitUntilReady(fd, events: Int16(POLLOUT))
            let sent = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, data.count - offset) }
            if sent > 0 {
                offset += sent
            } else if sent < 0, errno != EINTR {
                if lock.withLock({ cancelled }) { throw CancellationError() }
                throw ADBPairingFailure.serverUnreachable
            }
        }
    }

    private func waitUntilReady(_ fd: Int32, events: Int16) throws {
        while true {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw ADBError.timedOut }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32(min(remaining, 1) * 1000))
            if result > 0 { return }
            if result < 0, errno != EINTR { throw ADBPairingFailure.serverProtocolViolation }
        }
    }
}
