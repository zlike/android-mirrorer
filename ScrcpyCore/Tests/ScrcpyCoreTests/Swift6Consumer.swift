import ScrcpyCore

@MainActor
func useStreamsFromMainActor(_ session: ScrcpySession) async throws {
    let streams = try await session.start()
    _ = try await streams.video.readVideoHeader()
    _ = try await streams.audio.readAudioCodec()
    try await streams.control.send(ControlProtocol.setDisplayPower(on: true))
    try await session.stop()
}
