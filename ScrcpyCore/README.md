# ScrcpyCore

This standalone Swift package targets macOS 13+ and the upstream
[scrcpy v3.3.4](https://github.com/Genymobile/scrcpy/tree/v3.3.4) server.
Run `sh ScrcpyCore/fetch-server.sh` from the repository root to download the
release into `ScrcpyCore/Resources/scrcpy-server.jar` and check its pinned SHA-256.
The host app must bundle that file and pass its URL to `ScrcpySession`; the
session verifies the same digest before pushing it.

The host implements `ScrcpyADBTransport` for a selected device. Its `launch`
receives separate ADB shell arguments, including the `CLASSPATH` assignment;
it must return an owned process whose `stopAndWait()` ends the server and waits
for it. `removeFile` must succeed if the file is already absent (upstream
cleanup may already have unlinked it). The session uses a unique per-session
remote jar to avoid collisions. A failure during cleanup is reported and
`stop()` can be called again to retry. Do not start overlapping sessions with
the same SCID.

Call `start()`, then read the video header and audio codec from their respective
readers. `readPacket()` preserves configuration payloads and exposes frame
timestamps in microseconds and keyframe flags. Audio may report disabled or
failed instead of a codec. Serialize control messages with `ControlProtocol`
and send them through the returned control socket. Readers and transport
interfaces are safe to cross actor boundaries. Each `PacketReader` rejects
overlapping read operations, including across header and payload; attach only
one reader per socket and do not read that socket directly. Custom transports
must satisfy their `Sendable` contracts, and socket `close()` is asynchronous.
Call `stop()` on disconnect or shutdown; retain the
session until teardown completes. The host owns decode, input mapping, app
lifecycle, device-message reads and recovery after disconnection.

The default requests a 900x1950/360 virtual display, `stay_awake=false` and
`cleanup=true`; main display and the provided transport profiles are optional.
To request another combination, construct `ScrcpyProfile(videoBitRate:maxFPS:
videoCodec:audioCodec:videoCodecOptions:)` and assign it to the configuration.
It rejects zero bit rate or frame rate and codecs from the wrong stream type.
Changing codecs requires stopping the old session and starting a new one.
The USB profile does not select display size automatically: set `.virtual(width:
1080, height: 2340, dpi: 420)` explicitly. Codec and frame-rate settings are
requests, not device capability guarantees. Android version, codec, virtual
display, UHID and display-power behavior depend on device support and policy.
The server's cleanup is best effort; it does not promise zero persistent changes
or work-profile isolation, and protected content remains subject to Android
policy. ADB or network loss can prevent remote cleanup.

Run `swift test --package-path ScrcpyCore`. No physical-device behavior is
asserted by the unit tests.
