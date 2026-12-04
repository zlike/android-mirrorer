# ADBKit

Independent macOS 13+ Swift package for issue #2. The app can depend on this
directory as a local Swift package and link the `ADBKit` product.

```sh
swift test --package-path Packages/ADBKit --filter ADBKitTests
```

With only Command Line Tools selected on a machine that has Xcode installed,
prefix that command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
Tests use Swift Testing (Xcode 16+/Swift 6+); the library targets macOS 13+.

## Integration

- Construct `try ADBClient(executable: customURL)` or omit the override to search
  Homebrew and `~/Library/Android/sdk/platform-tools/adb`.
- Consume `client.trackDevices()` in a task. Each value replaces the entire
  device list, including empty snapshots. Errors (including ADB server exit)
  are terminal and must be presented to the user; restarting is an explicit app
  decision, not a polling loop. Cancel the task when tracking is no longer needed.
- Consume `WirelessDiscovery().events()`. Declare `NSLocalNetworkUsageDescription`
  and `NSBonjourServices` containing `_adb-tls-connect._tcp` and
  `_adb-tls-pairing._tcp` in the app Info.plist. Display waiting/failure reasons;
  discovery requires macOS Local Network approval. For a sandboxed app, enable
  outgoing network access and provide a permitted ADB executable strategy.
- Pair by code with `client.pair(address:code:)` using the phone's **pairing**
  address, not its connection port. For QR pairing, render `QRPairing.generate().payload`
  locally, retain the credentials only for that pairing session, wait for a pairing
  service for which `qr.matches(service)` is true, then call
  `client.pair(service: service, code: qr.password)`. This performs one user-action
  `adb mdns services` query and privately matches the QR instance and pairing type.
  macOS browsing does not establish that ADB's independent cache is ready, so when
  ADB has **no** entry, the same instance is resolved once through mDNSResponder
  (`DNSServiceResolve` + IPv4 `DNSServiceGetAddrInfo`, bounded by
  `ADBClient.nativeResolutionTimeout`). Neither lookup opens a connection to the
  phone, so the one-shot pairing server receives exactly one handshake, at a unique
  validated IPv4:port. Outcomes are typed `PairingEndpointError` values: ADB entry
  unusable or ambiguous (no native fallback, since ADB holds conflicting state),
  native timeout/failure code, no IPv4, or multiple IPv4 addresses. None start a
  pairing attempt, and there are no automatic retries. Error text contains no
  names, addresses or codes; never log the raw listing or resolved endpoint.
  The optional async `onStage` callback reports cache lookup, native resolution,
  and handshake progress using `QRPairingStage` values without endpoint details.
  Sandboxed hosts need `NSBonjourServices` to include `_adb-tls-pairing._tcp`
  and Local Network access, as for NWBrowser.
  QR scanning makes
  the **phone** advertise this service; the Mac must not advertise it.
- Use `client.connect(address:)` with a **connect** service's `adbAddress` or the
  phone's explicit connection IP:port. Service-name resolution is delegated to
  ADB's mDNS backend. ADB's cache may lag NWBrowser; command failures stay visible.
  Pairing success does not imply the connection service has appeared yet.
  `pair(address:code:)` runs `adb start-server`, then sends one `host:pair` request
  directly to the local ADB server's loopback smart socket (`ANDROID_ADB_SERVER_PORT`,
  default 5037; custom/remote server sockets are rejected explicitly). The CLI's
  `adb_query` misreads the server's `OKAY`, `FAIL`+string reply as a length and
  reports every failure as `protocol fault (couldn't read status message)`. ADBKit
  reads the frame correctly and maps AOSP's fixed reasons to `ADBPairingFailure`
  (wrong code or dropped connection, which ADB itself does not distinguish;
  address rejected; pairing client create/start failure; certificate failure;
  unexpected peer response; unrecognized). Raw reasons are never surfaced, since
  some include the endpoint. The code crosses loopback only, never argv or logs.
  Pairing is bounded by `ADBClient.pairingTimeout`; there is no automatic retry.
- Feed complete discovery service snapshots to `WirelessReconnect.update`.
  Set `setApprovedServiceIDs` only for connection services the user has paired or
  explicitly approved. The caller owns persistence and mapping approved device
  identities to new advertisements; this package does not read ADB's private
  `adb_known_hosts` format or infer trust from service names. Unapproved and
  pairing services never trigger this module's reconnect attempts. Re-approve a
  currently advertised service after successful pairing to trigger connection.
  Consume `reconnect.events` to present failures and exhaustion, and call
  `stop()` when discovery is stopped.
- Resolve each online transport's `client.hardwareSerial(for:)` once when it
  becomes available, storing `IdentifiedDevice` values for the current snapshot.
  `TransportSelector.preferred(for:in:)` selects ready USB over Wi-Fi **only**
  for the same verified `ro.serialno`, falling back to Wi-Fi when USB disappears.
  Do not merge devices by model or parse identities out of Bonjour names.
  Selection never disconnects the warm Wi-Fi transport. The app owns switching
  scrcpy sessions when the selected transport changes.
- `shell(serial:arguments:)` takes literal arguments, not shell script fragments.
  It quotes for the remote shell; no host shell is used. Pairing passwords are
  sent only over the loopback ADB server socket, not argv, and redacted
  from pairing output. Never log stdin, QR payloads or pairing codes.
- For scrcpy, `forwardTCP(serial:remote:)` requests `tcp:0` and returns a validated
  `UInt16` port; `removeForward(serial:local:)` tears it down. `launchShell(serial:arguments:)`
  returns an `ADBRunningProcess` after successful local process launch without
  awaiting remote command exit. Consume its `output` stream while running and retain
  the owner. `wait()` surfaces completion/errors. `stopAndWait()` terminates and
  reaps the local ADB child (escalating to SIGKILL after two seconds if needed),
  treating requested cancellation as cleanup, but preserving pre-existing failures.
  Stopping the local ADB child is not a guarantee of remote process termination;
  session code owns any protocol-specific remote cleanup.

## Behavior and limits

Tracking is a single `adb track-devices -l` process; discovery is two NWBrowsers.
There are no repeating timers and no `adb devices`/`adb mdns services` polling.
QR pairing does a single `adb mdns services` preflight per explicit pairing action,
plus at most one bounded native DNS-SD resolution when ADB's cache lacks the service;
neither is a repeated or background discovery query.
Approved reconnects attempt immediately, then after 1, 2, 5 and 15 seconds;
exhaustion waits for that service to change/disappear and reappear or explicit
approval changes. Unrelated or identical snapshots do not restart retries.
Removing a service, revoking approval or stopping cancels its pending attempt.
Finite command timeouts are one-shot, not background polling.

ADB is an external, potentially shared server. It has its own mDNS auto-connect,
transport reconnection, keepalives and USB behavior. This package deliberately
does not kill/reconfigure that server or claim control over its retries, phone
wakeups, battery use, profile isolation, or other ADB clients. USB authorization
and Wireless Debugging must be enabled/approved on the device. Hardware pairing,
Local Network permission UX, and actual sleep/power behavior require physical
device validation; unit tests do not establish those properties.

## Authoritative references

- [AOSP ADB Wi-Fi architecture](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/docs/dev/adb_wifi.md):
  service types, separate pairing/TLS ports, QR payload and device-side instance,
  known-host authentication, built-in auto-connect.
- [AOSP CLI implementation](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/client/commandline.cpp):
  `track-devices -l` copies the host stream (including four-hex-byte length frames).
- [AOSP socket resolution](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/socket_spec.cpp)
  and [pairing client](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/client/adb_wifi.cpp):
  mDNS service-name resolution for connect and pair.
- [Bonjour pairing lookup](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/client/mdnsresponder_client.cpp)
  and [Openscreen pairing lookup](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/client/transport_mdns.cpp):
  pass the bare pairing instance, not a service-type-qualified name. Both backends
  fail to resolve the qualified pairing form even though connect accepts it.
- [ADB manual](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/docs/user/adb.1.md):
  command syntax, `ADB_MDNS_AUTO_CONNECT`, and libusb's omission of `usb:` metadata.
- [Apple NWBrowser](https://developer.apple.com/documentation/network/nwbrowser):
  event-driven Bonjour browsing.

## Pairing-failure diagnostics

`pairingClientStartFailed` means the ADB server's `network_connect` to the phone's pairing port failed
(AOSP `client/pairing/pairing_client.cpp`). The reply carries no errno, so ADBKit offers two privacy-safe probes:

- `ADBClient.startServer()` returns `.startedByThisProcess` or `.alreadyRunning` from a loopback probe before
  `adb start-server`. This is a hint only: a concurrent client can start the server between probe and start,
  and it does not establish which process is responsible for the server's Local Network privilege (TN3179).
- `ADBServerDiagnostics.lastPairingConnectFailure(logURL:)` reads the server log tail
  (`ANDROID_ADB_LOG_PATH`, else `$TMPDIR/adb.<uid>.log` in the server's environment). It returns only a
  `PairingConnectFailure` category; endpoints and raw lines are never returned. Limits: the log is shared by
  every ADB client, so the latest entry may come from another client or an earlier attempt and cannot be
  attributed to a specific pairing; reading it pulls unrelated server data into the caller; it may be unreadable
  from a sandboxed app. Treat it as a developer diagnostic, not app integration.

Interpretation: `connectionRefused` → pairing dialog closed or stale port; `noRouteToHost`/`permissionDenied`
→ possible Local Network denial of the server (unverified mapping) or a network path problem; `timedOut` needs ~10 s.
Restarting the shared server (from the app or Terminal) is an unproven remedy that disconnects every ADB
client and requires explicit user permission. ADBKit never restarts a shared ADB server on its own.
