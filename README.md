# Android Mirrorer

Native macOS menu-bar app for Android device mirroring. This integration build
contains the menu-bar shell, ADB device tracking and pairing, scrcpy 3.3.4
session, video/audio pipeline and input mapping. It has not yet been verified
against a physical Android device.

## Build and test

```sh
sh ScrcpyCore/fetch-server.sh
swift build
swift test
sh scripts/build-app.sh
```

The script creates an ad-hoc-signed local `.app` under `.build/`; it is not
notarized for distribution. The fetch script downloads the pinned scrcpy
v3.3.4 server and verifies its SHA-256; it must be run before building the app
bundle or generating the Xcode project. The bundle script verifies it again.
`project.yml` also defines an XcodeGen project;
with XcodeGen and Xcode installed, run `xcodegen generate` and build the
`AndroidMirrorerApp` scheme in Xcode.

Wireless discovery uses Bonjour service declarations for Android Wireless
Debugging. Pairing still requires the user to enable Wireless Debugging on the
device. Organization-managed devices may prohibit debugging or screen capture;
the app does not bypass those policies.

The app uses one explicitly enrolled ADB transport. USB and Wi-Fi transports,
even for the same phone, are not switched automatically.

## Device test

Only enable Developer options and Wireless Debugging on a device you are
authorized to debug and where organizational policy permits it. Alternatively,
enable USB debugging and accept the device's authorization prompt. Open the
menu-bar panel to see a pairing QR when no device is connected. Scan it using
the phone's Wireless Debugging QR pairing screen. The QR stays in memory across
panel hides until the pairing attempt finishes; do not share pairing codes or
QR images. If the phone does not connect automatically after pairing, choose
**Pair…** and select its advertised connection or enter the separate connection
IP:port. **Pair…** also supports pairing by code. Explicitly enroll one connected
transport in the panel and choose
**Mirror**. When the enrolled phone becomes ready after the app starts and its
identity has been verified or confirmed, the mirror panel opens and mirroring
starts automatically. Phones already connected when tracking starts do not start
automatically; choose **Mirror**. After a tracking interruption, the first
recovered device snapshot is also treated as a baseline.

To use a different phone or transport, choose **Forget…**, confirm,
then enroll the replacement. Forgetting stops the stream and removes app-owned
reconnect approval, but does not revoke Android's debugging authorization or
shared ADB credentials. Revoke authorization in Wireless Debugging on the phone
when appropriate.

The app checks the selected transport's hardware serial when available, but this
is not cryptographic proof of identity or uniqueness. If the serial is unavailable,
the app asks for explicit confirmation and asks again after disconnect or restart.
Existing remembered Wi-Fi service approvals are cleared on migration. After
enrolling a verified Wi-Fi transport, explicitly connect to the matching advertised
service with the reconnect checkbox enabled to approve reconnect. Use **Forget
remembered Wi-Fi services** to revoke app reconnect approval. Changed Wi-Fi
selectors require explicit re-enrollment. ADB's shared server and other clients
may retain pairings or connections independently.

If the shared ADB server stops (for example `adb kill-server`), the panel shows an
error and the app waits about two minutes for a server to answer on loopback,
then resumes device tracking. It never starts a server automatically. **Retry**
starts one from the app if needed. macOS attributes the server's Local Network
access to whichever process launched it. If pairing fails with "ADB could not
start its pairing client", restarting the server from Terminal
(`adb kill-server; adb start-server`) may help. This disconnects all existing
ADB sessions, and it is not guaranteed to work.

The app writes bounded diagnostic events to
`~/Library/Logs/Android Mirrorer/diagnostics.log` (up to 256 KiB; the log
starts over when full). Settings can reveal the file in Finder. Events contain
timestamps, fixed event/error categories and operation durations, never raw ADB
output, QR contents, pairing codes, service names, addresses, identifiers or
screen content. Stream stops record a fixed reason (`user`, `panel_hidden`,
`window_closed`, `disconnected`, `error`, `app_quit`). While streaming, a
`session.stats` line every ~10 s records only counters: packets, kilobytes,
decoded/submitted/rendered frames, audio underruns/trims, the largest gap between
video packets, the largest main-thread scheduling delay, and the largest
audio/video queueing delay (packet arrival minus capture timestamp, relative to
the session's fastest packet; no clock sync, so it excludes the baseline latency).
The audio queue adapts to arrival jitter (target 30–200 ms) and drops incoming
packets only when it exceeds the target plus max(100 ms, target), so local audio
latency can reach about 400 ms under heavy jitter. If logging fails, the
panel and pairing sheet display a warning.

Video is drawn at most once per Mac display refresh; newer frames replace
undrawn ones. The requested capture rate (`max_fps`) is capped at the main
display's maximum refresh rate (30–120, 60 if unknown).

The default is Main, which mirrors the phone screen, with `stay_awake=false`.
Open **Advanced** in the panel header to select Virtual for the current app
session. The default display in Settings applies the next time the app starts;
existing saved defaults are preserved. Most phone launchers
do not draw on secondary displays, so a virtual display stays empty unless an
app is opened there. Enter an app name or package under **App to open** in the
Advanced popover or Settings. scrcpy's own name search is a case-insensitive prefix match
that launches nothing when several apps match (for example "YouTube" also
matches "YouTube Music"). So before starting, the app runs the bundled server
once in `list_apps` mode, keeps the list in memory only, and picks an exact
case-insensitive name match, else a unique prefix match. If neither exists, the
stream does not start and the panel lists up to four candidates; the diagnostics
log records only a category. Note that the server also writes this app list to
the device's logcat. Package names, `?name` (scrcpy's raw search) and `+`
(force-stop first) are passed through. After the first video frame the app sends
scrcpy's `start_app` request; launch failures after that, such as personal-profile
limits, are reported only in the device-side server log. Android status/navigation bars on the virtual
display are off by default and can be enabled in Settings. The panel resizes to the
stream's aspect ratio (and again on rotation); a pinned window keeps that aspect
while you resize it. The display mode
cannot change while starting, streaming or stopping; stop the stream before
changing it in Advanced. The server may wake the physical display on startup;
the screen-off control also affects the physical display, even in virtual mode.
Try compatibility mode (H.264/raw audio) in Settings if the device or Mac
cannot support the default codecs. SDK keyboard input has limited IME support;
UHID availability and virtual-display routing vary by Android version.

Closing an unpinned panel stops a stream after ten seconds. Closing a pinned
window stops it immediately. Stop or closing the panel pauses automatic
mirroring for the rest of the app run until you explicitly choose **Mirror**;
reconnecting alone does not resume it. A new app run clears the pause but does
not automatically mirror phones already connected at launch. Automatic
mirroring can show screen content, notifications and audio from personal or
work contexts on the Mac; the panel and status icon indicate capture but do not
isolate work profiles. Capture, networking and screen wake can increase phone
and Mac battery use. Teardown attempts to restore the physical screen,
remove its ADB forward, stop the owned ADB child, and delete the per-session
server JAR. Network/device loss or a crash can prevent cleanup; a temporary
server JAR or a remote process may remain. ADB uses a separate shared server
that may continue running and maintaining connections after the stream stops.
The app does not guarantee work-profile isolation, no residual settings, or
access to protected content. Explicitly disconnect or disable debugging on the
phone when finished if appropriate for your environment.