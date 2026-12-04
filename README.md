# Android Mirrorer

Native macOS menu-bar app for Android device mirroring. The current shell provides
an anchored menu-bar panel, a detachable floating window, status presentation,
display-mode selection, and preferences. Device discovery and mirroring controls
remain disabled until their ADB and scrcpy adapters are integrated.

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