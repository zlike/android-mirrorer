import Darwin
import Foundation

/// Waits for an already-running local ADB server after device tracking ends.
///
/// Recovery never launches a server: `adb track-devices` would start one from this app,
/// which changes which process macOS treats as responsible for the server's Local
/// Network access. Starting the server stays an explicit user action (Retry).
enum TrackingRecovery {
    static let defaultDelays: [Duration] = [
        .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(30), .seconds(30)
    ]

    /// Returns true once `probe` reports a server, false after all delays or on cancellation.
    static func waitForServer(
        delays: [Duration] = defaultDelays,
        probe: @Sendable () async -> Bool,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Bool {
        for delay in delays {
            do { try await sleep(delay) } catch { return false }
            if Task.isCancelled { return false }
            if await probe() { return true }
        }
        return false
    }
}

/// Checks whether an ADB server answers `host:version` on loopback. Connects to
/// 127.0.0.1 only; never contacts devices and never starts a server.
enum ADBServerProbe {
    static func isRunning(port: UInt16, timeout: TimeInterval = 1) async -> Bool {
        await Task.detached { probe(port: port, timeout: timeout) }.value
    }

    static func probe(port: UInt16, timeout: TimeInterval) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        let tvSize = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, tvSize)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, tvSize)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return false }

        let request = Array("000chost:version".utf8)
        guard send(fd, request, request.count, 0) == request.count else { return false }
        var status = [UInt8](repeating: 0, count: 4)
        let total = status.count
        var received = 0
        while received < total {
            let count = status.withUnsafeMutableBytes {
                recv(fd, $0.baseAddress! + received, total - received, 0)
            }
            guard count > 0 else { return false }
            received += count
        }
        return status == Array("OKAY".utf8)
    }
}
