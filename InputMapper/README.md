# InputMapper

A standalone macOS Swift package emitting typed scrcpy 3.3.4 control messages;
it does not own the connection or serialize messages. Add this package as a
local dependency, translate `ControlMessage` to the protocol layer, and send
messages in order. The protocol layer must encode scroll values as scrcpy scroll
steps (range -16...16), not as already-normalized fixed point.

Use the current decoded video size and view bounds for each pointer event;
`AppKitPointerMapper` converts window coordinates to view points. Points and
bounds are in the same AppKit coordinate space, so no Retina backing-scale
conversion is necessary. A drag remains clamped to the displayed image. Do not
send positional events before video geometry is available; scrcpy rejects
events with stale video dimensions after a resize or rotation.

Send `HIDKeyboard.create` before any UHID input and `HIDKeyboard.destroy` on
shutdown. Feed key down/up and flags-changed events to `AppKitHIDKeyboard`;
send `releaseAll()` on focus loss before discarding state. UHID is a physical
keyboard: the Android keyboard layout must match the host. Android handles
key repeat; host repeat events are ignored. UHID LED/caps-lock state is not
synchronized with the host. Unknown physical keys produce an error.

The host must choose SDK fallback if UHID is unavailable. Send special key
events with `SDKKeyboard.key` and committed text from an `NSTextInputClient`
with `SDKKeyboard.text`; do not also send text in UHID mode. SDK text is split
at the scrcpy 300-byte UTF-8 limit, but Android's virtual keyboard character
map cannot inject every Unicode character or IME composition. Surface errors
instead of assuming text was accepted. `ControlMessage.displayPower(on:)`
provides explicit screen on/off rather than a state-blind toggle.

For `--new-display`, scrcpy routes injected position and keyboard events to the
virtual display server-side. On Android 15+ scrcpy can associate UHID with the
new virtual display; older versions may not target it correctly. UHID also
depends on device kernel permissions. Verify on the actual Android device and
select SDK fallback when needed. Screen power is a device/display operation,
not a per-virtual-display visibility toggle: scrcpy 3.3.4 targets the physical
main display for a new virtual-display session.
