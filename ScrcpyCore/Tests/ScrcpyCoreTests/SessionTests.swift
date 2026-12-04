import XCTest
@testable import ScrcpyCore

final class SessionTests: XCTestCase {
    func testRetriesForwardBeforeServerIsListening() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let adb = FakeADB()
        let first = TestSocket()
        let video = TestSocket(Data([0]) + Data(repeating: 0, count: 64))
        let factory = FakeFactory([first, video, TestSocket(), TestSocket()])
        let session = ScrcpySession(adb: adb, sockets: factory, serverURL: url, scid: 42,
                                    expectedDigest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        _ = try await session.start()
        XCTAssertTrue(first.closed)
        XCTAssertEqual(factory.ports.count, 4)
        try await session.stop()
    }

    func testStartAndStopOwnResourcesInOrder() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let adb = FakeADB()
        var metadata = Data([0]); metadata.append(Data("Pixel".utf8)); metadata.append(Data(repeating: 0, count: 59))
        let video = TestSocket(metadata), audio = TestSocket(), control = TestSocket()
        let factory = FakeFactory([video, audio, control])
        let session = ScrcpySession(adb: adb, sockets: factory, serverURL: url, scid: 42,
                                    expectedDigest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let streams = try await session.start()
        XCTAssertEqual(streams.deviceName, "Pixel")
        XCTAssertEqual(factory.ports, [2345, 2345, 2345])
        XCTAssertEqual(adb.socketName, "scrcpy_0000002a")
        XCTAssertTrue(adb.arguments.contains("new_display=900x1950/360"))
        XCTAssertTrue(adb.arguments.contains("stay_awake=false"))
        XCTAssertTrue(adb.arguments.contains("cleanup=true"))
        try await session.stop()
        XCTAssertTrue(video.closed && audio.closed && control.closed)
        XCTAssertEqual(adb.events, ["push", "forward", "launch", "stop", "removeForward", "removeFile"])
    }

    func testStartupFailureRollsBackAndCleanupCanRetry() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let adb = FakeADB()
        adb.failRemoveForwardOnce = true
        let factory = FakeFactory([TestSocket(Data([1]))])
        let session = ScrcpySession(adb: adb, sockets: factory, serverURL: url, scid: 1,
                                    expectedDigest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        do {
            _ = try await session.start()
            XCTFail("Expected failure")
        } catch ScrcpySessionError.startupFailed(let cause, let cleanup) {
            XCTAssertEqual(cause as? ScrcpyProtocolError, .invalidDummyByte)
            XCTAssertEqual(cleanup.count, 1)
        }
        try await session.stop()
        XCTAssertEqual(adb.events, ["push", "forward", "launch", "stop", "removeForward", "removeFile", "removeForward"])
    }
}

private final class FakeFactory: ScrcpySocketFactory {
    var sockets: [TestSocket]
    var ports: [UInt16] = []
    init(_ sockets: [TestSocket]) { self.sockets = sockets }
    func connect(port: UInt16) async throws -> any ScrcpySocket {
        ports.append(port)
        return sockets.removeFirst()
    }
}

private final class FakeADB: ScrcpyADBTransport, ScrcpyServerProcess {
    enum Failure: Error { case expected }
    var events: [String] = []
    var socketName = ""
    var arguments: [String] = []
    var failRemoveForwardOnce = false
    func push(local: URL, remote: String) async throws { events.append("push") }
    func forward(abstractSocket: String) async throws -> UInt16 {
        events.append("forward"); socketName = abstractSocket; return 2345
    }
    func removeForward(port: UInt16) async throws {
        events.append("removeForward")
        if failRemoveForwardOnce { failRemoveForwardOnce = false; throw Failure.expected }
    }
    func launch(arguments: [String]) async throws -> any ScrcpyServerProcess {
        events.append("launch"); self.arguments = arguments; return self
    }
    func stopAndWait() async throws { events.append("stop") }
    func removeFile(remote: String) async throws { events.append("removeFile") }
}
