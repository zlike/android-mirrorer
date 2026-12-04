import Darwin
import XCTest
@testable import AndroidMirrorerApp

final class TrackingRecoveryTests: XCTestCase {
    func testResumesOnFirstSuccessfulProbe() async {
        let probes = Counter()
        let running = await TrackingRecovery.waitForServer(
            delays: Array(repeating: .zero, count: 5),
            probe: { await probes.increment() == 3 },
            sleep: { _ in }
        )
        XCTAssertTrue(running)
        let count = await probes.value
        XCTAssertEqual(count, 3)
    }

    func testGivesUpAfterAllDelays() async {
        let probes = Counter()
        let running = await TrackingRecovery.waitForServer(
            delays: Array(repeating: .zero, count: 4),
            probe: { _ = await probes.increment(); return false },
            sleep: { _ in }
        )
        XCTAssertFalse(running)
        let count = await probes.value
        XCTAssertEqual(count, 4)
    }

    func testStopsWithoutProbingWhenSleepIsCancelled() async {
        let probes = Counter()
        let running = await TrackingRecovery.waitForServer(
            delays: [.seconds(1)],
            probe: { _ = await probes.increment(); return true },
            sleep: { _ in throw CancellationError() }
        )
        XCTAssertFalse(running)
        let count = await probes.value
        XCTAssertEqual(count, 0)
    }

    func testProbeRecognizesADBServerReply() throws {
        let server = try LoopbackServer(reply: "OKAY0004002a")
        defer { server.close() }
        XCTAssertTrue(ADBServerProbe.probe(port: server.port, timeout: 2))
        XCTAssertEqual(server.receivedRequest(), "000chost:version")
    }

    func testProbeRejectsNonADBReplyAndClosedPort() throws {
        let server = try LoopbackServer(reply: "HTTP")
        let port = server.port
        XCTAssertFalse(ADBServerProbe.probe(port: port, timeout: 2))
        server.close()
        XCTAssertFalse(ADBServerProbe.probe(port: port, timeout: 1))
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() -> Int { value += 1; return value }
}

/// Single-connection loopback listener on an ephemeral port.
private final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let done = DispatchSemaphore(value: 0)
    private var request = ""

    init(reply: String) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
                bind(fd, pointer, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard bound else { Darwin.close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        let listener = fd
        DispatchQueue.global().async { [self] in
            defer { done.signal() }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            defer { Darwin.close(client) }
            var buffer = [UInt8](repeating: 0, count: 16)
            var received = 0
            while received < buffer.count {
                let count = buffer.withUnsafeMutableBytes { recv(client, $0.baseAddress! + received, 16 - received, 0) }
                guard count > 0 else { break }
                received += count
            }
            request = String(decoding: buffer[..<received], as: UTF8.self)
            let bytes = Array(reply.utf8)
            _ = send(client, bytes, bytes.count, 0)
        }
    }

    func receivedRequest() -> String {
        done.wait()
        return request
    }

    func close() {
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}
