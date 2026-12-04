import XCTest
@testable import ScrcpyCore

final class ProtocolTests: XCTestCase {
    func testConcurrentReaderIsRejectedUntilFirstReadFinishes() async throws {
        let socket = SuspendedSocket()
        let reader = PacketReader(socket: socket)
        let first = Task { try await reader.readExactly(1) }
        await socket.waitUntilReceiving()
        do {
            _ = try await reader.readExactly(1)
            XCTFail("Expected overlapping read to fail")
        } catch {
            XCTAssertEqual(error as? ScrcpyProtocolError, .concurrentRead)
        }
        await socket.completeReceive()
        let data = try await first.value
        XCTAssertEqual(data, Data([42]))
    }

    func testFragmentedHeadersAndPackets() async throws {
        var wire = Data([0])
        wire.append(Data("Pixel".utf8)); wire.append(Data(repeating: 0, count: 59))
        wire.put(ScrcpyCodec.h265.rawValue); wire.put(UInt32(900)); wire.put(UInt32(1950))
        wire.put(UInt64(1) << 63); wire.put(UInt32(2)); wire.append(contentsOf: [1, 2])
        wire.put((UInt64(1) << 62) | 12345); wire.put(UInt32(3)); wire.append(contentsOf: [3, 4, 5])
        let reader = PacketReader(socket: TestSocket(wire, chunk: 3))
        try await reader.readDummyByte()
        let name = try await reader.readDeviceName()
        XCTAssertEqual(name, "Pixel")
        let video = try await reader.readVideoHeader()
        XCTAssertEqual(video, VideoHeader(codec: .h265, width: 900, height: 1950))
        let config = try await reader.readPacket()
        XCTAssertEqual(config.payload, Data([1, 2])); XCTAssertTrue(config.isConfiguration)
        let frame = try await reader.readPacket()
        XCTAssertEqual(frame.payload, Data([3, 4, 5])); XCTAssertEqual(frame.ptsMicroseconds, 12345)
        XCTAssertTrue(frame.isKeyFrame)
    }

    func testAudioDisabledAndMalformedPackets() async throws {
        let audio = PacketReader(socket: TestSocket(Data([0x6f, 0x70, 0x75, 0x73]), chunk: 1))
        let codec = try await audio.readAudioCodec()
        XCTAssertEqual(codec, .opus)
        let disabled = PacketReader(socket: TestSocket(Data([0, 0, 0, 0])))
        do { _ = try await disabled.readAudioCodec(); XCTFail() }
        catch { XCTAssertEqual(error as? ScrcpyProtocolError, .streamDisabled) }
        let failed = PacketReader(socket: TestSocket(Data([0, 0, 0, 1])))
        do { _ = try await failed.readAudioCodec(); XCTFail() }
        catch { XCTAssertEqual(error as? ScrcpyProtocolError, .streamError) }
        let tooLarge = PacketReader(socket: TestSocket(Data([0,0,0,0,0,0,0,0,0,0,0,2])), maximumPacketSize: 1)
        do { _ = try await tooLarge.readPacket(); XCTFail() }
        catch { XCTAssertEqual(error as? ScrcpyProtocolError, .invalidPacketSize(2)) }
        let truncated = PacketReader(socket: TestSocket(Data([0,0,0,0,0,0,0,0,0,0,0,1])))
        do { _ = try await truncated.readPacket(); XCTFail() }
        catch { XCTAssertEqual(error as? ScrcpyProtocolError, .unexpectedEOF) }
    }

    func testControlWireFormat() throws {
        XCTAssertEqual(ControlProtocol.keycode(action: 1, keycode: 4, repeatCount: 2, metaState: 3),
                       Data([0,1, 0,0,0,4, 0,0,0,2, 0,0,0,3]))
        XCTAssertEqual(try ControlProtocol.text("é"), Data([1,0,0,0,2,0xc3,0xa9]))
        let p = ScrcpyPosition(x: -1, y: 2, width: 900, height: 1950)
        XCTAssertEqual(try ControlProtocol.touch(action: 0, pointerID: 1, position: p, pressure: 1, actionButton: 1, buttons: 2),
                       Data([2,0, 0,0,0,0,0,0,0,1, 255,255,255,255, 0,0,0,2, 3,132,7,158, 255,255, 0,0,0,1, 0,0,0,2]))
        XCTAssertEqual(try ControlProtocol.scroll(position: p, horizontal: -16, vertical: 16, buttons: 0),
                       Data([3, 255,255,255,255, 0,0,0,2, 3,132,7,158, 128,0,127,255, 0,0,0,0]))
        XCTAssertEqual(ControlProtocol.backOrScreenOn(action: 1), Data([4,1]))
        XCTAssertEqual(ControlProtocol.setDisplayPower(on: false), Data([10,0]))
        XCTAssertEqual(try ControlProtocol.startApp("?Maps"), Data([16, 5]) + Data("?Maps".utf8))
        XCTAssertThrowsError(try ControlProtocol.startApp(""))
        XCTAssertThrowsError(try ControlProtocol.startApp(String(repeating: "a", count: 256)))
        XCTAssertEqual(try ControlProtocol.uhidCreate(id: 1, vendorID: 2, productID: 3, name: "K", descriptor: Data([9,8])),
                       Data([12,0,1,0,2,0,3,1,75,0,2,9,8]))
        XCTAssertEqual(try ControlProtocol.uhidInput(id: 1, report: Data([42])), Data([13,0,1,0,1,42]))
        XCTAssertEqual(ControlProtocol.uhidDestroy(id: 1), Data([14,0,1]))
        XCTAssertThrowsError(try ControlProtocol.text(String(repeating: "x", count: 301)))
        XCTAssertThrowsError(try ControlProtocol.touch(action: 0, pointerID: 0, position: p, pressure: .nan, actionButton: 0, buttons: 0))
    }
}

actor TestSocket: ScrcpySocket {
    var data: Data
    let chunk: Int
    var closed = false
    init(_ data: Data = Data(), chunk: Int = .max) { self.data = data; self.chunk = chunk }
    func receive(maximum: Int) async throws -> Data {
        let count = min(maximum, chunk, data.count)
        let part = Data(data.prefix(count)); data.removeFirst(count); return part
    }
    func send(_ data: Data) async throws {}
    func close() async { closed = true }
}

private actor SuspendedSocket: ScrcpySocket {
    private var started = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var receiver: CheckedContinuation<Data, Error>?

    func waitUntilReceiving() async {
        if started { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }
    func receive(maximum: Int) async throws -> Data {
        started = true
        startedWaiter?.resume()
        startedWaiter = nil
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func completeReceive() {
        receiver?.resume(returning: Data([42]))
        receiver = nil
    }
    func send(_ data: Data) async throws {}
    func close() async {
        receiver?.resume(throwing: ScrcpyProtocolError.unexpectedEOF)
        receiver = nil
    }
}
