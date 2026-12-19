# Protocol

## Scope

This document describes the internal streaming protocol shared by the macOS runtime and headset clients. The authoritative wire layout lives in `common/Protocol.h`.

## Goals

- Keep motion-to-photon latency bounded.
- Prefer fresh state over full reliability.
- Keep the protocol simple enough to iterate on during runtime development.

## Transport Model

The WiFi transport uses UDP with dedicated ports:

- Discovery: `9943`
- Video: `9944`
- Tracking: `9945`
- Control: `9946`
- Audio: `9947` (reserved for headset speaker audio; not advertised until an audio stream is active)
- Spatial: `9948` (reserved reliable channel for anchors, scene capture, meshes, and larger async spatial results)

Discovery announces the server and its stream settings. The control port also accepts the optional
direct-discovery request described below. Video carries encoded frame fragments. Tracking carries
headset and controller state back to the runtime. Control carries latency reports, stream
reconfiguration, keyframe requests, and haptics. Spatial is a reliable side channel for future
spatial entity and scene data.

The Quest USB path uses ADB reverse TCP on localhost ports:

- Video TCP: `9944`
- Tracking TCP: `9945`
- Control TCP: `9946`
- Spatial TCP: `9948`

The runtime supports three `streaming.transport` modes (`wifi`, `usb_adb`, and `usb_ncm`; legacy `auto` values fall back to `wifi`). WiFi remains enabled in all three modes so USB sessions keep WiFi discovery and failover active. `wifi` disables the USB ADB TCP listeners; `usb_adb` enables them alongside WiFi; and `usb_ncm` runs the WiFi UDP path over the USB network (CDC-NCM) link between the Mac at `192.168.42.1` and the headset at `192.168.42.2` while keeping both USB ADB and WiFi failover active. A Vision Pro connecting over a wired USB-Ethernet subnet (such as the Developer Strap) is classified and reported as `avp_usb`.

When `streaming.wifi_peer_to_peer = true` with `streaming.transport = "wifi"`, the runtime also starts an opt-in WiFi peer-to-peer (AWDL) relay using `Network.framework` and advertises Bonjour service `_oxrsys-p2p._udp`. Each datagram on that link starts with a one-byte channel tag (`0x01` video, `0x02` tracking, `0x03` control; see `runtime/src/PeerToPeerFraming.h`) followed by the unmodified UDP payload, relayed over `127.0.0.1` so the underlying wire protocol stays unchanged. While the peer-to-peer link is advertising, the runtime briefly holds WiFi discovery replies (up to 3 s, or until the link is ready) so a peer-to-peer headset connects over AWDL before falling back to LAN WiFi.

TCP payloads are framed with `TcpRecordHeader`, which contains the record magic, protocol version, record type, and payload size. Current TCP record types are:

- `ServerAnnounce`
- `ClientConnect`
- `VideoNal`
- `RenderPose`
- `Tracking`
- `Control`
- `Disconnect`
- `Audio`
- `Spatial`

## Discovery

The runtime broadcasts `ServerAnnounce` messages on UDP `9943`. Clients answer with
`ClientConnect` on UDP `9946`; existing broadcast-only clients keep this behavior unchanged.

Clients that already know an IPv4 address or hostname can send the one-byte
`DiscoveryRequest` message (`MessageType` `0x04`) to UDP `9946` from an ephemeral source port. While
WiFi is enabled and the runtime is in its broadcasting state, the runtime replies to that source
address and port with the same complete `ServerAnnounce` used by broadcast discovery. The request
does not select a codec, mutate connection state, or replace `ClientConnect`. Clients must bound
their retry count and receive timeout; no response means that direct discovery failed.

The Quest client uses direct discovery for the USB network link, where the broadcast does not reach
the headset: while the headset reports the cable's Ethernet network and the client is discovering,
it sends one request per second to `192.168.42.1`, the same rate as the broadcast beacon, and stops
when it connects or the network goes away.

The handshake exposes:

- protocol version
- advertised ports
- render and encoded resolution
- refresh rate
- server and device names; Android clients send the OpenXR `systemName` in
  `ClientConnect.deviceName`
- preferred codec, supported codec mask, and bitrate limits
- server feature flags for foveated encoding, client foveation override, client upscaling, stream
  reconfiguration, passthrough, occlusion, spatial/scene support, and reserved headset audio
- client capability flags for foveated encoding, client foveation, client upscaling, stream
  reconfiguration, passthrough, occlusion, spatial/scene support, and audio output
- foveated encoding preset and aligned AADT parameters
- client foveation override preset and client upscaling mode
- client reprojection mode
- headset contrast-adaptive sharpening strength (`ServerAnnounce.clientSharpeningPercent`, 0–100, `0` = off; protocol v1.2 trailing field)
- audio port and sample rate fields reserved for headset speaker audio

`ServerAnnounce` is versioned as a 92-byte v1.0 base followed by v1.1 and v1.2 trailing fields.
`ClientConnect` is versioned as an 80-byte v1.0 base followed by v1.1 trailing fields. Receivers
accept either the base size or the full struct size and zero-initialize missing trailing fields.

`ServerAnnounce.clientReprojectionMode` lets the runtime choose the Quest/PICO fallback behavior when
no newly decoded video frame is ready:

- `Off`: display only the available video path without stale-frame pose reprojection.
- `Pose`: reuse the last decoded texture for short gaps and submit the layer using the matched
  render pose when it is available.
- `PoseWarp`: allow the client to add a conservative GLES image-space orientation correction on top
  of `Pose`; clients must disable it on stale frames that are too old, missing pose data, large
  translation, recovery conditions, or repeated reuse.

`ClientConnect.maxBitrateMbps` is a client-side ceiling. A value of `0`
(`CLIENT_MAX_BITRATE_USE_SERVER_CONFIG`) means the client does not impose a
bitrate cap, so the runtime uses `streaming.bitrate_mbps` from its config. The
runtime accepts configured bitrates from `1` to `200` Mbps.

`ClientConnect.supportedCodecs` reuses the former v1.1 reserved field at byte offset 88.
A value of `0` is the legacy behavior and means H.265-only. New clients set
`CLIENT_CODEC_CAPABILITY_H265`, `CLIENT_CODEC_CAPABILITY_H264`, or future codec bits. The runtime
keeps H.265 as the default and only selects H.264 when the client explicitly advertises H.264
support. `ClientConnect.preferredCodec` is honored only when `streaming.video_codec = "auto"` and the
preferred codec is implemented by both sides. Android and shared Apple clients advertise H.264 and
H.265 support while keeping H.265 as their preferred codec. Each video packet/NAL header carries the
selected `VideoCodec`, so the wire format does not need a codec-specific stream.

`CLIENT_CAPABILITY_FOVEATION_EYE_CENTER` says the client decodes eye-centred foveation. When foveated
encoding is active the runtime announces `SERVER_FEATURE_FOVEATION_EYE_CENTER`, and with both bits each
eye's full-resolution region is centred on that eye's forward direction instead of the announced
`foveationCenterShiftX/Y`. Each side derives the shift with `EyeCenterShifts` in `common/Foveation.h`
from the eye's fov and the announced centre size: the runtime from the fov the app submits, the Quest
client from its left eye's fov, mirrored for the right eye.

`CLIENT_CAPABILITY_TEN_BIT_ENCODING` separately advertises HEVC Main10 decode support. The runtime
uses Main10 only when this capability is present, `streaming.encoder_10bit` is enabled, and H.265 is
the negotiated codec. H.264 and clients without the capability receive 8-bit video.

Apple VideoToolbox streams use BT.709 SDR primaries, transfer function, and YCbCr matrix with
limited/video-range samples. Clients that sample decoder planes directly must expand the applicable
8-bit or 10-bit limited range before converting to RGB. This color contract does not change the
codec negotiation or encoded bandwidth.

The runtime announces the configured preferred headset refresh rate. Current Home-supported values
are `60`, `72`, `80`, `90`, and `120` Hz. Quest clients request the announced value through
`XR_FB_display_refresh_rate` when available, read the active headset rate again immediately before
`ClientConnect`, and report that value in `ClientConnect.refreshRateHz`; the runtime uses the
reported value for encode cadence and pose prediction.

Foveated encoding uses an ALVR-style axis-aligned distortion transform before video encode on
supported server paths. The announced presets currently map to:

- `Light`: center `0.60 x 0.55`, edge ratio `2 x 3`
- `Medium`: center `0.45 x 0.40`, edge ratio `4 x 5`
- `Medium` from the `medium_plus` configuration preset: center `0.50 x 0.45`, edge ratio `4 x 5`
- `High`: center `0.35 x 0.32`, edge ratio `6 x 7`

The server aligns the active foveated area to encoder-friendly dimensions and announces the encoded
resolution. A client must advertise `CLIENT_CAPABILITY_FOVEATED_ENCODING` before the server applies
the AADT compression shader. Clients that do not advertise the capability can still receive the
reduced encoded resolution as a normal downscaled stream. Until the protocol carries a separate
foveated target size, the server enables AADT only when the shader target can match the announced
source dimensions coherently; otherwise it announces a normal stream.

## Video Stream

UDP video packets use `VideoPacketHeader` followed by up to `1400` bytes of payload. The header includes:

- frame index
- packet index and total packet count
- payload size
- flags
- codec
- FEC group final-packet payload size, only meaningful on `VIDEO_FLAG_FEC` packets
- presentation timestamp

Current codec identifiers:

- `H265`
- `H264`
- `AV1`

`AV1` is reserved in the enum and packet headers but is not selected by the runtime until an encoder
and client decoder path are implemented and verified.

USB TCP video sends complete encoded NAL units as `VideoNal` records. It does not use UDP fragmentation, FEC, or NACK recovery.

The runtime currently targets low-latency headset streaming. Frame submission and encoded-video
dispatch are bounded and latest-frame-oriented rather than fully reliable; if the transport cannot
keep up, stale encoded frames may be dropped so socket backpressure does not block the encoder
callback or `Session::EndFrame()`.

The current stream also includes two recovery and timing helpers:

- `VIDEO_FLAG_FEC` marks XOR parity packets. One parity packet is sent per `FEC_GROUP_SIZE` data packets and can recover one lost data packet in that group. FEC packets also carry the payload size of that group's last data packet in the existing 24-byte header padding. Receivers use that size only when the recovered packet is the last packet of the group; other recovered packets remain `MAX_PACKET_PAYLOAD`.
- `VIDEO_FLAG_RENDER_POSE` marks metadata packets that carry the server render pose for a frame. These packets are not video data. Headset clients must match them to the decoded frame by presentation timestamp before submitting projection layers so compositor reprojection uses the pose that rendered that exact frame.
- `VIDEO_FLAG_ALPHA_BLEND` marks frames submitted by an explicit alpha-enabled app with `XR_ENVIRONMENT_BLEND_MODE_ALPHA_BLEND` or a projection layer using `XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT`. Quest clients use this with server-enabled passthrough to reveal the passthrough underlay; the alpha comes from `VIDEO_FLAG_PACKED_ALPHA` rows when the frame has them. Quest clients do not enable black-key alpha by default because normal VR content often contains dark reflective pixels. Any transparent-clear black-key compatibility path must be explicitly enabled outside the default stream.
- `VIDEO_FLAG_PACKED_ALPHA` marks frames whose encoded picture is the eyes followed by `PackedAlphaRows(eyeHeight)` rows that hold each eye's alpha as grey at half the encoded eye's width and height, so each alpha pixel is the mean of a 2x2 block of encoded eye pixels and follows foveated encoding when it is active. Each eye's alpha is split into its top and bottom halves, placed side by side in that eye's columns. The runtime packs alpha only when passthrough and `streaming.app_alpha_blend_passthrough` are enabled and the client advertises `CLIENT_CAPABILITY_MIXED_REALITY_ALPHA`; the client recovers the eye height with `PackedAlphaEyeHeight(encodedHeight)`.

For passthrough, `SERVER_FEATURE_MIXED_REALITY_PASSTHROUGH` means the desktop runtime is configured
to keep a headset passthrough underlay available while streaming. Separately,
`streaming.app_alpha_blend_passthrough` controls whether the runtime advertises OpenXR alpha-blend
environment modes and marks source-alpha frames for explicit MR apps. The headset still has to advertise
`CLIENT_CAPABILITY_MIXED_REALITY_PASSTHROUGH`, which the Android client sets only after its local
OpenXR runtime exposes `XR_FB_passthrough`, reports `supportsPassthrough`, and successfully creates
the passthrough objects. Runtime status reports `passthrough_ready` only when both sides are true.

### Experimental USB dual HEVC

The local fork uses a private capability bit `CLIENT_CAPABILITY_DUAL_EYE` (0x40000000). Recheck the allocation before rebasing. Only an opted-in host and a client with two available decoders can select it. Fixed-rate 8-bit HEVC on USB ADB uses the speed preset and excludes packed alpha. The existing announcement still describes the packed dimensions. Each eye stream is half the width, with the same height, pose, frame index and presentation time. A TCP video record carries an Annex B access unit including any required parameter sets. Its existing eye flags select left or right. Both flags together still describe one packed frame.

After an interruption longer than 100 ms, the dual encoder advances its internal rate-control clock by one nominal refresh interval. This prevents a long map load from accumulating a bitrate allowance that overloads the decoders on resume. The USB records keep the original pose timestamps.

Each dual decoder can hold one unconsumed output image before Android replaces it. Fresh images are read in order. Once the first eye has spent at least 28 ms in the receiver, about two refreshes at 72 Hz, the client tries to catch up to the later eye. Packed playback retains the original acquisition behavior.

The client stages both outputs and replaces the displayed textures only as a matched pair. It drops stale or older images, retains the previous complete pair, and uses ordered reads to find the partner of a waiting image. Only sustained video input without matched output counts as a decoder stall. A stall reconnects in packed mode. A single retry after sustained healthy packed playback prevents a loop of reconnects.

## Tracking Stream

`TrackingPacket` carries the same payload over UDP tracking packets or TCP `Tracking` records:

- headset pose
- headset linear and angular velocity when the client can provide it
- left and right controller grip and aim poses (aim falls back to grip when it is unset)
- controller grip and aim linear and angular velocities when the client can provide them
- buttons, triggers, grips, and thumbsticks
- IPD and eye FOV overrides
- optional 26-joint hand tracking payloads for each hand
- optional packed per-joint hand orientations (`leftHandJointOrientations`, `rightHandJointOrientations`, 32-bit smallest-three unit quaternions per `common/HandOrientationPacking.h`) and 26-bit per-joint validity masks (`leftHandJointValidMask`, `rightHandJointValidMask`), gated by `TRACKING_FLAG_HAND_JOINT_ORIENTATIONS_VALID` (`0x8000`)
- STAGE bounds when the client can provide them
- the controller profile the client's own runtime reports, and capacitive touch state

The aim poses and every later field are appended after `TRACKING_PACKET_BASE_SIZE`. The runtime
accepts any packet of at least that size and zero-fills the fields it does not carry. It clears a
velocity, STAGE-bounds, or hand-orientation valid flag when the packet ends before that field, and
it keeps `controllerProfile` and `touchState` only from a packet that reaches the end of
`touchState`.

Hand presence is indicated by `TRACKING_FLAG_LEFT_HAND_ACTIVE` and `TRACKING_FLAG_RIGHT_HAND_ACTIVE`.
Controller pose presence is indicated independently by `TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE` and
`TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE`. If a controller flag is absent, the runtime treats that
controller as inactive and preserves the last valid pose instead of applying zeroed packet fields.

Velocity values are optional, and applications see one only when its `TRACKING_FLAG_*_VELOCITY_VALID`
flag is set; STAGE bounds likewise need `TRACKING_FLAG_STAGE_BOUNDS_VALID`. A flagged zero vector is
a measured stationary value. Without its flag, a non-zero head velocity is still used for head pose
prediction, and a zero one falls back to the runtime's bounded finite-difference prediction path.

## Control Channel

The control channel currently defines the following payloads over UDP or TCP `Control` records:

- `LatencyReport`
- `RequestKeyframe`
- `HapticsCommand`
- `NackRequest`
- `StreamConfigUpdate`
- `StreamConfigAck`

`HapticsCommand` carries one hand's vibration from `xrApplyHapticFeedback`: amplitude 0-1, duration in
milliseconds (0 = the headset's minimum) and frequency in Hz (0 = unspecified). A call sends one command per
hand whose `/output/haptic` the action is bound to in that hand's active interaction profiles; a subaction
path narrows it to that hand, and without one an action that declares subaction paths reaches only those
hands. Amplitude 0 stops that hand, which is how `xrStopHapticFeedback` is forwarded.

Latency reports allow the runtime to keep prediction bounded. The first 20 bytes are the historical
base report: receive-to-submit, decode, compositor, and total client latency. Newer clients append
displayed frame age, reprojected-frame count, stale-frame reuse count, render-pose fallback count,
and the active client reprojection mode. The runtime accepts the base report size for older clients
and treats missing trailing metrics as zero.

The runtime ABR controller consumes the latency report, displayed frame age, keyframe request
deltas, video-send drops, encoder drops, and reprojection pressure. `streaming.abr_mode = "bitrate"`
adjusts encoder bitrate only. `full` selects encoded-resolution targets when the client advertises
`CLIENT_CAPABILITY_STREAM_RECONFIGURE` and the active control path is reliable USB TCP: `full` uses
`resolution_scale`, `reduced` uses the midpoint
`0.5 * (resolution_scale + dynamic_resolution_min_scale)`, and `minimum` uses
`dynamic_resolution_min_scale`. When `abr_mode` is not `full`, or live reconfiguration is
unavailable (including WiFi, where control remains best-effort in this version), the ABR profile is
`bitrate_only` and keeps `resolution_scale` unchanged. For USB TCP, the runtime sends `StreamConfigUpdate` outside `Session::EndFrame()`,
the client keeps its decoder when the new encoded size fits the size it was created for and
otherwise recreates it on a client worker thread, replies with `StreamConfigAck` only after
the decoder is ready, and the runtime swaps encoders, clears queued video, and forces an IDR only
after the ack. Pending updates have bounded retry/timeout behavior; timeout disconnects the client
so encoder and decoder state recover through the normal reconnect path.

Protocol v1.2 extends `ServerAnnounce` with `spatialPort` and `clientSharpeningPercent` (`0`–`100`
headset contrast-adaptive sharpening strength; `0` = off) and adds feature/capability flags for
stream reconfiguration, passthrough, depth occlusion, spatial entities, and scene capture. Spatial
OpenXR extensions are still advertised only when there is a coherent runtime
implementation or fallback for the selected mode.

Keyframe requests let the client recover after packet loss or decode stalls. `HapticsCommand` is
played by the Quest/Pico client and by the visionOS client for paired spatial controllers; the
simulator clients do not play it.

`NackRequest` lets a UDP client ask the runtime to retransmit specific recently sent video packets. It is a short-window recovery mechanism, not a guarantee of full stream reliability. USB TCP clients do not send NACKs.

## Control Replies

Clients that advertise `CLIENT_CAPABILITY_CONTROL_REPLIES` (`0x00001000`) receive two server
messages on the control channel: a UDP datagram to the `ClientConnect` source address, or a
`Control` record over USB ADB. Other clients never receive them.

- `ConnectResult` (`MessageType` `0x06`, 68 bytes) answers every `ClientConnect`: `Accepted` (`0`),
  `Busy` (`1`, another client owns the session and `ownerName` names it), or `EncoderFailed` (`2`,
  the runtime is broadcasting again). Clients retry a refused or failed connect about every 3 s.
- `StreamIdle` (`MessageType` `0x05`, 2 bytes, reason `0` = no frames submitted) is sent about every
  250 ms while the client is connected and no video frame has been sent for 250 ms, such as while the
  application loads. Clients count it as a live link and show that they are waiting for the
  application; with neither video nor `StreamIdle` they keep their existing timeouts.

## Audio Stream

The protocol reserves stereo 48 kHz float PCM speaker audio over UDP `AUDIO_PORT` or TCP `Audio`
records. The wire structs are present so clients and frontends can parse the protocol safely, but the
runtime does not advertise `SERVER_FEATURE_HEADSET_AUDIO` until a real capture/playback path is
attached. Microphone input is out of scope for this speaker-only path.

### Optional external game audio

The experimental Android app accepts an independent loopback TCP forward to port 9947 while its activity is resumed. This is a game-side PCM bridge outside the runtime audio protocol. It never sets the server audio feature flag. The sender writes ASCII `QPCM`, three little-endian unsigned 32-bit values (sample rate, bytes per stereo frame, frame count), then interleaved left and right IEEE floating point samples. Eight bytes per frame means two floats. Sixteen means two doubles. The receiver validates lengths, converts to float, discards stale whole blocks and writes on a separate AudioTrack thread. A partial write resumes at the first unwritten sample. After 250 ms with no progress the receiver releases the track and accepts another stream. No speaker setting or microphone permission changes.

### Optional right-eye overlay

The Dual client accepts an independent TCP connection on loopback port 9952. A game can forward this port over ADB to supply a transparent sight. The headset submits a right-eye quad in VIEW space above the projection layer. The cockpit keeps its normal reprojection. This experiment uses a fixed quad size and placement and needs a separate game-side sender.

1. Wait for the client to send `QHR1`. Use little-endian unsigned 32-bit integers below.
2. Send `QHG1`, a sequence number starting at 1 and increasing, and the compressed byte count. Zero bytes clears the overlay. Otherwise send one gzip member of at most 1 MiB containing exactly 1920 × 1080 premultiplied RGBA8 pixels in top-to-bottom row order.
3. The client adds a dark outline and keeps the latest image. It sends `QHA1` and the submitted sequence after a successful `xrEndFrame`. This confirms submission only. Older queued updates can be superseded.
4. An image expires 600 ms after receipt. Clear on exit. On disconnect, reconnect and restart the sequence at 1.

## Session Lifecycle

The expected lifecycle is:

1. The runtime announces itself over UDP, responds to an optional unicast `DiscoveryRequest`, or a
   USB TCP client connects to control port `9946` and receives `ServerAnnounce`.
2. A client connects and advertises capabilities.
3. The runtime starts video, tracking, and optional spatial-channel exchange.
4. The client sends latency feedback, stream config acknowledgements, and keyframe requests while streaming is active.
5. Either side can disconnect and return to idle. USB TCP shutdown uses a best-effort `Disconnect` record on the control channel before sockets are closed; clients also treat closed video/control sockets as a connection loss and resume discovery/retry.

## Compatibility

The protocol is still internal and may evolve with the runtime and client implementations. When updating the wire format, keep `common/Protocol.h`, the runtime, the Android client, and this document aligned in the same change.
