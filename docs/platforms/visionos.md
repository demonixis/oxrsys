# visionOS

## Scope

This page covers the native Vision Pro viewer (`OXRSys`, Xcode scheme `OXRSys visionOS`) in `clients/visionos/`. The application requires
visionOS 26 or later because its compositor path uses visionOS 26 APIs. The reusable
`OXRSysStreaming` package retains a visionOS 1 minimum, but that lower package minimum does not apply
to the app target.

## Current Role

The visionOS target is a first-pass native viewer that fits the Apple platform model rather than reusing the Android headset client unchanged. It currently provides:

- runtime discovery on the local network
- a compact floating control window with explicit server search, connect, immersive entry, disconnect, and session toggles
- UDP stream connection through the shared `OXRSysStreaming` package, including optional direct Wi-Fi peer-to-peer (AWDL) relay (`_oxrsys-p2p._udp`) and Developer Strap USB-Ethernet (`avp_usb`)
- negotiated H.264/H.265 stream decoding through the shared VideoToolbox decoder, including 10-bit HEVC Main10 output, with H.265 kept as the preferred codec
- limited-range BT.709 YCbCr conversion with bit-depth-specific 8-bit and 10-bit normalization and Rec.709-to-Display P3 color conversion for accurate SDR black levels and color balance
- immersive stereo presentation through a native Metal compositor layer, on a single shared ARKit world-tracking session with a depth-backed drawable so the compositor can reproject
- bounded world-space reprojection of each streamed frame from the runtime's per-frame render pose
  into the live head pose, with exact rotation and translation against the shared 2 m reprojection
  plane
- optional automatic immersive VR entry once the stream is connected, with the control window kept visible (read-only) by default while immersed (`Keep window in immersive` on) so leaving immersion keeps the app foregrounded and pauses/resumes without disconnecting; turning it off hides the window while immersed and restores it on dismissal
- 6DOF head-pose return while the immersive space is open, including the device's real per-eye FOV and IPD so the runtime renders a matching frustum
- hand-joint streaming through the shared 26-joint tracking payload (including packed per-joint orientations and validity masks), plus a user toggle for visible hands in the immersive space
- accessory controller pose, input (including PS VR2 Sense thumbstick clicks), and haptics streaming when a tracked spatial controller is available

## Build

When using the Xcode UI, open `clients/OXRSys Clients.xcworkspace` rather than opening `OXRSys visionOS.xcodeproj`
while another client project is already open. `OXRSys visionOS` and `OXRSys Simulator` both depend on
the local `OXRSysStreaming` package, and Xcode can report `Missing package product 'OXRSysStreaming'`
if it has already loaded the package from another project window.

```bash
xcodebuild -project "clients/visionos/OXRSys visionOS.xcodeproj" \
  -scheme "OXRSys visionOS" \
  -configuration Debug \
  -destination 'generic/platform=visionOS Simulator' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Also compile the physical-device destination without signing:

```bash
xcodebuild -project "clients/visionos/OXRSys visionOS.xcodeproj" \
  -scheme "OXRSys visionOS" \
  -configuration Debug \
  -destination 'generic/platform=visionOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Both commands prove compilation only. A signed physical Vision Pro build remains required for
network discovery, immersive presentation, tracking, decode, and latency qualification.

## Compositor Frame Lifecycle

The immersive render loop waits no more than 10 milliseconds for a reusable GPU slot before it
asks Compositor Services for another frame. This ordering prevents a slow GPU from stranding a
frame in the compositor's finite pool. Once the renderer queries drawables, it completes their
normal submission and presentation lifecycle. If world tracking has not produced a device anchor
during startup, the frame is presented with a nil anchor and without compositor pose adjustment;
later frames resume the normal tracked path as soon as ARKit supplies an anchor.

## Low-Latency Streaming

AWDL - the peer-to-peer radio layer behind AirDrop, AirPlay, Handoff and Bonjour - periodically
takes the Wi-Fi radio off-channel, for roughly 50-100ms about once a second. On a streaming client
that arrives as burst packet loss rather than added latency: captured sessions show single frames
reassembling from 13 of 79 and 2 of 42 packets, long enough that no frame completes and the stream
appears to stall. No amount of client-side reprojection compensates for it, because the radio is
simply absent.

[`com.apple.developer.low-latency-streaming`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.low-latency-streaming)
(Boolean, visionOS 26.0+) asks the system to suppress that contention. Apple documents it as
intended for "applications consuming streamed game content on visionOS", and notes the system
activates the mode only when it has the resources to - it is best-effort, not a guarantee.

`OXRSys visionOS/OXRSys visionOS.entitlements` carries the key, but `CODE_SIGN_ENTITLEMENTS` is
deliberately **not** set in the committed project. An app signed with an entitlement its
provisioning profile does not carry fails to sign and install, which would break every build whose
signing team lacks it. To enable it locally, point the target's `CODE_SIGN_ENTITLEMENTS` at that
file, alongside the `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` values that are already kept
out of the repository.

Xcode's automatic signing has been observed issuing a development Team Provisioning Profile that
includes this entitlement without a separate approval request. Verify rather than assume, on both
sides - the signature and the profile:

```
codesign -d --entitlements - --xml "<built>.app" | plutil -convert xml1 -o - -
security cms -D -i "<built>.app/embedded.mobileprovision" | plutil -extract Entitlements xml1 -o - -
```

Xcode strips an entitlement the profile does not grant instead of failing the build, so a
successful build alone does not mean the app has it. Distribution signing may still require
Apple's approval even where development signing does not.

### Foveated Streaming entitlements

Two sibling entitlements gate Apple's own `FoveatedStreaming` framework (present in the visionOS 27
SDK), which is a session-based API for streaming spatial content from a PC, workstation or cloud
endpoint - a different stack from this project's protocol, not a quality switch for it:

- `com.apple.developer.foveated-streaming-session` (visionOS 26.4+) lets an app initiate such a
  session. Verified granted by automatic signing on this team, in both profile and signature.
- `com.apple.developer.foveated-streaming-provider` lets an app consume privacy-sensitive foveation
  (gaze) data. **Not** granted automatically; Xcode refuses the build with "requires approval from
  Apple to include in a profile".

Neither is declared by default, because neither does anything until the framework is adopted.
Declaring an unused entitlement only narrows where the app can be signed.

Apple publishes no status page for a restricted entitlement request; the outcome arrives by email
to the Apple ID that submitted it. `scripts/check_visionos_entitlements.sh` checks the grant
directly instead, with no device and no deployment - Xcode negotiates a profile with Apple at
signing time, so a signed build is the status check:

```
$ scripts/check_visionos_entitlements.sh
ENTITLEMENT                                          STATUS
com.apple.developer.low-latency-streaming            GRANTED
com.apple.developer.foveated-streaming-session       GRANTED
com.apple.developer.foveated-streaming-provider      NOT GRANTED (awaiting Apple approval)
```

It probes one key per build, because a single ungranted entitlement fails the whole build and
would otherwise mask the state of every other key in the same file.

## Local Network Discovery

`Find Server` listens for the runtime's `ServerAnnounce` over IPv4 UDP broadcast, and once a second
sends a unicast discovery request to the last server it streamed from and the saved direct host.
Apple requires the
restricted
[`com.apple.developer.networking.multicast`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.multicast)
entitlement for multicast or broadcast UDP on visionOS. Before signing the device build, the signing
team must obtain that capability from Apple, add it to the app's provisioning profile, and include
the matching entitlement in the app signature.

When that entitlement is unavailable, enter the Mac's IPv4 address or hostname and use the direct
`Connect` action. The client sends a bounded unicast discovery request to UDP `9946`; a broadcasting
runtime answers with its real, complete `ServerAnnounce`, after which the normal connection
handshake continues. This direct path does not require the multicast entitlement, but
`NSLocalNetworkUsageDescription` and user-granted Local Network access are still required on a
physical Vision Pro. The last valid direct host is retained as a convenience.

### Direct Wi-Fi Peer-to-Peer (AWDL)

When `streaming.wifi_peer_to_peer = true` is set in `oxrsys-runtime.toml` with
`streaming.transport = "wifi"`, the runtime advertises the Bonjour service `_oxrsys-p2p._udp`
through `Network.framework` (`NSBonjourServices` in `OXRSys visionOS/Info.plist` already declares
this service). The visionOS client browses for `_oxrsys-p2p._udp` and relays the existing UDP video,
tracking, and control datagrams over a direct peer-to-peer link (`PeerToPeerLink`) via loopback
without changing the wire protocol. Runtime status reports the link state in `peer_to_peer_link`
(`"off"`, `"advertising"`, or `"connected:<interface>"`, e.g. `"connected:awdl0"`). If the
peer-to-peer link cannot be established or drops, the client falls back to the Mac's LAN address.

Do not infer physical discovery support from the Simulator or unsigned generic-device build. Replay
both automatic broadcast discovery on an entitled/provisioned Vision Pro and direct unicast
discovery with Local Network access as part of release qualification.

For TestFlight upload, create a device archive:

```bash
xcodebuild -project "clients/visionos/OXRSys visionOS.xcodeproj" \
  -scheme "OXRSys visionOS" \
  -configuration Release \
  -destination 'generic/platform=visionOS' \
  -archivePath /tmp/OXRSys-visionOS.xcarchive \
  archive
```

The target is visionOS-only, so macOS `LSApplicationCategoryType` and App Sandbox entitlements do not
apply.

## Workflow

1. Launch the runtime on macOS.
2. Build and run `OXRSys` (scheme `OXRSys visionOS`) on visionOS Simulator or device.
3. In the floating app window, press `Find Server`, or enter the Mac's IPv4 address/hostname and
   press `Connect` for direct unicast discovery.
4. If `Auto-enter immersive` is enabled, the viewer connects to the first discovered runtime and opens its immersive space once the stream is active; otherwise, press `Connect` after discovery.
5. If the stream is active and the immersive space is not open, press `Enter Immersive`.
6. By default, `Keep window in immersive` is enabled so the control window stays open (read-only) while immersed and exiting immersion returns to the menu without disconnecting. Turn off `Keep window in immersive` before connecting to hide the control window during immersion and restore it when the immersive space is dismissed.
7. If the immersive space is dismissed, the control window presents `Enter Immersive` and `Disconnect` actions while the server connection remains active.
8. Choose `Mixed` (default) or `Full` under `Immersion`. On supported hardware, hand joints and tracked accessory controllers are folded into the same outbound tracking stream; `Show hands` controls visionOS upper-limb visibility while immersed, and the `Advanced` disclosure section exposes `Emulate controllers (hands + gamepad)` and wired / USB-Ethernet IPv4 address diagnostics.

The current path is intentionally minimal: a floating launch window before connection, then a compact return menu around the immersive stream.

## Why It Is Separate

visionOS has different rendering, compositor, networking, and input constraints than Quest or the macOS/iOS simulator viewer. Keeping it separate avoids forcing the Apple headset path into assumptions from the Android client.

The current direction is to keep rendering and future passthrough work on the native Metal path. The viewer does not depend on Reality Composer content for its runtime video path.

## Current Limits

- The app is still an early viewer and not yet feature-complete.
- Hand tracking depends on ARKit authorization and on data actually exposed by the current simulator or device session.
- Accessory controller tracking is first-pass and only becomes active when visionOS exposes a tracked spatial accessory through Game Controller plus ARKit accessory tracking.
- The current control surface is intentionally minimal. It exposes disconnect and immersive
  re-entry controls, but detailed network and decoder diagnostics remain log-only.
