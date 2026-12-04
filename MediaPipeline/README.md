# MediaPipeline

Native macOS 13+ Swift package for **demuxed scrcpy 3.x packets**, with no ADB,
socket, application lifecycle, or input-control dependencies. Only this directory
is owned by the media component.

## Integration

Add `.package(path: "MediaPipeline")` and depend on its `MediaPipeline` product.

`VideoToolboxDecoder(codec:onFrame:onError:)` throws on unsupported hardware.
Choose `.h265` or `.h264` from the negotiated stream codec, not the requested
profile. Feed config payloads to `configure(annexB:)`, and media payloads to
`decode(annexB:presentationTimeMicroseconds:)`. Both throw. Call these and
`reset()` on one serial executor, never from a VideoToolbox callback.
Callbacks arrive on VideoToolbox's queue: deliver errors to the app's visible
error state and hop decoded frames to the main actor. `DecodedVideoFrame`
contains a read-only `CVPixelBuffer` and `CMTime`. Never mutate its surface or
attachments after handing it to another executor.

`@MainActor MetalVideoRenderer(untaggedColorMatrix:onError:)` exposes `view:
MTKView` for the mirror window. Call `submit(_:)` for each decoded frame and
surface thrown/callback errors. Submission only marks the view as needing display;
AppKit coalesces updates and draws the latest frame on its next display pass.
Superseded frames are dropped, not queued. There is no refresh timer or display link.
Drawing can still wait for a drawable on the main actor during that display pass;
submission does not synchronously call `draw()` or wait for one.
Keep the main-actor handoff bounded (latest frame wins) rather than accumulating
one task per frame during UI stalls. Hide the view before `clear()` on disconnect.
The host owns foreground/background presentation and window restoration.

The renderer accepts 8-bit SDR NV12, limited or full range, with BT.709 or BT.601
matrix metadata. Missing matrix metadata is an error unless the integrator
**explicitly** passes `untaggedColorMatrix: .bt709` (or `.bt601`) as its stream
assumption. HDR/PQ/HLG and other matrices are rejected, not silently tone-mapped.
Negotiate SDR on the device. Aspect fit is computed from each decoded frame;
the shell/input component must use the same content rectangle for hit testing.

`@MainActor AudioPlaybackEngine(codec:onEvent:onError:)` takes `.raw` or `.opus`.
Call `configure(_:)` for Opus config, `start()` before media,
`enqueue(_:presentationTimeMicroseconds:)` for each packet, `stop()` on teardown,
and set `isMuted` for mute/unmute. Errors throw or reach `onError`; queue trimming
and underruns reach `onEvent`. `stop()` resets Opus configuration, so a restarted
stream needs its config again. `AudioPacketDecoder` is separately usable for
device-free packet decoding.

Do not pass the scrcpy socket headers, 12-byte packet header, PTS flag bits, or
codec FourCC into this package. Config packets do not have a meaningful PTS.
Pass nonnegative microsecond media PTS with config/key bits removed; audio PTS
must increase. Audio and video maintain independent low-latency playback, not a
shared presentation clock or lip-sync guarantee.

## Verified wire-format assumptions

Checked against scrcpy **v3.3.4** `app/src/demuxer.c` and
`server/src/main/java/com/genymobile/scrcpy/device/Streamer.java`:

- H.264/H.265 config and frame payloads are Annex-B. Three- and four-byte start
  codes are accepted. Config must contain SPS/PPS, plus VPS for HEVC. Complete
  configs and in-band parameter-set updates recreate the decompression session
  when the parameter sets change, including size/orientation changes. This is
  not a display-rotation transform: the decoded raster is displayed as received.
- Raw audio is **signed 16-bit little-endian, interleaved stereo, 48,000 Hz**,
  not float PCM, AAC, or a WAV file. No raw config packet is expected.
- Opus config is the stripped **19-byte `OpusHead`**, not Android's `AOPUSHDR`
  envelope or an Ogg page. Version 1, two channels, mapping family 0 and zero
  output gain are supported; unsupported headers fail explicitly. Audio
  packets are individual raw Opus packets. Duration is parsed from the TOC
  rather than assuming every packet is 20 ms; packets over 120 ms are rejected.
- `AVAudioConverter` availability is probed by constructing the native Opus
  converter. It does not consume an Ogg `OpusHead` cookie. Stream pre-skip is
  applied to PCM, subtracting samples already removed by the native converter's
  initial priming. There is **no** software decoder dependency or automatic
  codec switch. If native conversion is unsupported/fails, show the error and
  explicitly renegotiate raw audio (or let the user disable audio).

Upstream references:
[demuxer](https://github.com/Genymobile/scrcpy/blob/v3.3.4/app/src/demuxer.c),
[streamer](https://github.com/Genymobile/scrcpy/blob/v3.3.4/server/src/main/java/com/genymobile/scrcpy/device/Streamer.java).

## Buffering and resource behavior

VideoToolbox requires hardware acceleration, requests realtime decoding and
IOSurface-backed NV12, and fails rather than falling back to software. Compressed
packets are copied into owned CoreMedia storage; the decoded-surface-to-Metal
path binds Y/CbCr planes through `CVMetalTextureCache` without a CPU pixel copy.
Surface/texture wrappers stay alive through GPU command completion.

Audio converts to planar float32 for `AVAudioEngine`/`AVAudioPlayerNode`.
Startup/rebuffering targets 30 ms, adapting up to 200 ms from inter-arrival jitter.
If scheduled plus incoming audio would exceed the target plus the greater of
100 ms or the target, only the incoming decoded packet is dropped and a trim
event reports its sample count. Scheduled audio is not flushed and the player
is not stopped by trimming. The threshold ranges from 130 ms to **400 ms**,
not 200 ms; a lower adaptive target does not retroactively shrink queued audio.
Playback completion callbacks maintain the queue estimate.
Individual packets larger than the current queue limit throw rather than being
silently dropped forever at startup. Split raw PCM into small packets (e.g.
20 ms / 3,840 bytes); the standalone PCM decoder's one-second input bound is not
a recommended playback packet duration.
This bounds **local queued audio**, not measured Wi-Fi latency: there is no
cross-device clock synchronization or claim to detect one-way network delay.
Output-device latency is additional; mute retains scheduling and clock progress.

## Validation and limits

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --package-path MediaPipeline --filter MediaPipelineTests
```

Full Xcode is required for XCTest on hosts whose selected Command Line Tools
SDK omits it. The library itself builds with `swift build --package-path MediaPipeline`.
The shader is bundled as source and compiled by Metal at renderer initialization,
so no standalone `metal` build-tool installation is needed.

Tests cover malformed/mixed Annex-B start codes, parameter-set extraction,
native H.264/HEVC hardware encode/decode into NV12 IOSurfaces, mid-stream size
changes, shader compilation, coalesced submission, actual NV12 Metal drawing
with no subsequent idle redraw, clearing a pending frame, explicit color/HDR
errors, S16LE sample conversion, native Opus decoding/pre-skip, jitter limits,
and synthetic 100/200 ms burst-arrival behavior. The burst simulation models
queue consumption, not the actual audio device or main-actor callback scheduling.
Hardware round-trips explicitly skip when the host lacks the necessary fixture
encoder/decoder; inspect the test report for skips.

Native codec and shader tests have been exercised on an Apple Silicon Mac with
macOS 27.2.1. The declared macOS 13 deployment minimum is **not** evidence that
every older OS/profile supports native Opus or every HEVC stream; runtime
creation/decoding remains authoritative and reports failures.

No Android device, speaker/output-route playback, end-to-end A/V synchronization,
Wi-Fi impairment test, 120 fps throughput, capture latency, GPU utilization, or
power measurement is included. Paused/on-demand MTKView rendering avoids timer-driven
idle redraws; it does not establish "0% GPU" for the entire application or device.
120 Hz output depends on AppKit/display scheduling and is not promised or measured.
