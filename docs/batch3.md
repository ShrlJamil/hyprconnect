# Batch 3: photo, shared input, trusted networks, Bluetooth

All four features are additive on the KDE Connect protocol. A stock
KDE Connect peer simply never sends or receives these packet types,
and both sides advertise them in the identity capability lists only
as extra entries. SMS, telephony, digitizer and bigscreen stay
unimplemented on purpose.

## Photo (`kdeconnect.photo`)

Desktop to phone: the daemon (control command `photo`, the app's
Take Photo action, or `hyprconnect photo <deviceId>`) binds a payload
listener in the usual 1739-1764 range and sends

```json
{"type": "kdeconnect.photo", "body": {},
 "payloadTransferInfo": {"port": 1739}}
```

The phone opens the system camera through an `ACTION_IMAGE_CAPTURE`
intent with a FileProvider output URI, so no CAMERA permission is
needed. On capture it connects back to the payload port as TLS
client (peer certificate CN must be the desktop device id) and
streams the JPEG to EOF. The daemon verifies the phone certificate
CN, caps the payload at 64 MiB, and saves it as
`~/Pictures/hyprconnect-<unix-seconds>.jpg`, emitting a
`photo_received` control event. Cancelling the camera sends nothing
and the request times out after 300 seconds.

Phone to desktop: the Take Photo tile captures the same way and
sends the share-shaped form, a `kdeconnect.photo` packet with a
`filename` body, `payloadSize`, and `payloadTransferInfo`; the
daemon downloads it into `~/Pictures` like a shared file.

Compatibility note: current stock KDE Connect builds do not ship a
photo plugin, so this follows the historical GSConnect/KDE packet
name and the standard KDE payload conventions, but interop with a
stock peer's photo feature is not proven because there is none to
test against.

## Shared input devices (`kdeconnect.shareinputdevices`)

The desktop app's remote-input pointer lock now also sends
`kdeconnect.shareinputdevices.request` with `{"request": true}` on
engage and `false` on release. The input itself rides the existing
`kdeconnect.mousepad.request` bodies (`dx`/`dy`, `scroll`,
`singleclick`, `doubleclick`, `rightclick`, `middleclick`,
`singlehold`/`singlerelease`, `key`, `specialKey`, and the
ctrl/alt/shift/super modifiers). The phone answers with
`kdeconnect.shareinputdevices` `{"state": bool}` and
`kdeconnect.mousepad.keyboardstate` `{"state": bool}`, which the
daemon stores and re-emits as `share_input` control events.

On the phone an accessibility service (HyprConnect input receiver)
applies the input: a virtual cursor tracks `dx`/`dy`, clicks become
tap/long-press gestures, scroll becomes a swipe, and `key` text is
inserted into the focused editable field. Setup is one grant under
Android Accessibility settings, linked from the Desktop Input tile
and the per-device plugin settings.

Limits, by Android design: secure windows (lock screen, some
banking and DRM surfaces) ignore accessibility gestures; text only
lands in a focused editable field; there is no visible cursor or
true hover, the cursor is virtual; arrow keys move the text cursor
rather than focus in most apps.

## Trusted networks

Phone and daemon both have an off-by-default switch plus a list of
trusted SSIDs. While enabled and the current SSID is not listed
(including when it cannot be read), the device does not advertise,
does not auto-connect or accept manual connects, refuses incoming
connections, and the phone closes live connections when the network
turns untrusted. The gate is rechecked every 15 seconds on the
phone and on a 10 second SSID cache in the daemon.

The phone reads the SSID through WifiManager, which on modern
Android needs the location permission (asked only from the trusted
networks settings; background location is never requested, so SSID
reads while the app is fully backgrounded can come back unknown and
count as untrusted). The daemon reads it with
`nmcli -t -f ACTIVE,SSID dev wifi`, falling back to `iwgetid -r`,
and stores its config in `batch3.json` in the state directory. The
desktop app exposes both switches under Plugin settings, Networks
and Bluetooth.

## Bluetooth transport (partial)

Behind an off-by-default switch on both sides. The wire format is
the KDE Connect one: RFCOMM service UUID
`185f3df4-3268-4e3f-9fca-d4d5059915bd`, multiplex frames with a
19-byte header (1 byte message type, 2 byte big-endian payload
length, 16 byte channel UUID), message types 0 version, 1 open,
2 close, 3 read, 4 write, and the identity packet on the default
channel `a0d0aaf4-1072-4d81-aa35-902a954b1266`.

What works: the phone runs an RFCOMM server and can connect to
bonded devices; the daemon registers a BlueZ profile
(`org.bluez.Profile1`, authentication required) and answers
connections. Both sides exchange the version frame and identity
packet and log the peer.

What does not work yet: plugin traffic is not routed over
Bluetooth. Pairing and TLS over multiplex channels, including
payload channels, are not implemented, and accepting plugin packets
before that would be unauthenticated, so the identity exchange is
where it stops. Wi-Fi transport is untouched. Turning Bluetooth
off in the daemon takes effect on daemon restart. The phone's
connect-to-bonded action tries each bonded device in turn, which
can page bonded non-KDE devices, the same wart KDE Connect has.
