# Changes

This file tracks user-facing, integration-facing, and runtime-relevant changes for OXRSys.

## 1.4.0 - TBD

### Added

- Expanded `render_device` to 8 presets (`quest1`, `quest2`, `quest3`, `quest3s`, `quest_pro`,
  `pico4`, `avp`, and `custom` with `custom_render_width`/`custom_render_height`), replacing
  `quest3_native`, with matching OXRSys Home per-headset/transport streaming profiles, passive USB
  headset auto-detection, and a global vs. headset-scoped Settings split.
- Added Apple Vision Pro Developer Strap USB-Ethernet streaming support (`avp_usb` runtime
  classification and status reporting, plus OXRSys Home AVP USB host-address and link-status
  controls).
- Added opt-in Wi-Fi peer-to-peer (AWDL) direct streaming (`streaming.wifi_peer_to_peer`, Bonjour
  `_oxrsys-p2p._udp`, `PeerToPeerLink` loopback relay, and `runtime_status.json`
  `peer_to_peer_link` state) for Vision Pro, with automatic fallback to the Mac's LAN address.
- Connection reliability across the runtime, Home, and all headset clients:
  - The runtime times out a silent headset from its control thread, even while the application
    submits no frames, and a new USB client replaces a half-open ADB stream.
  - A repeated `ClientConnect` with unchanged parameters keeps the running encoder and forces one
    keyframe, so clients resend it every 500 ms until video arrives.
  - Keyframe requests are coalesced (one IDR answers every request while it is pending and for
    200 ms after it is sent), and a P-frame dropped by the send queue forces the next IDR so clients
    never decode with a broken reference chain.
  - The NACK retransmit cache holds at least the last 16 frames and skips packets resent within 3 ms.
    Quest/Pico and Apple clients reassemble up to four frames in order, request holes early with the
    existing `NackRequest`, and drop frames until the next keyframe after an unrecoverable loss
    instead of decoding incomplete or zero-filled frames.
  - Quest/Pico and visionOS clients stay connected while video packets still arrive during burst
    loss, and remember the last server, which they probe with a direct `DiscoveryRequest` while
    searching, so networks without broadcast delivery and visionOS without the multicast
    entitlement still connect.
  - The discovery beacon also goes to every interface's subnet broadcast. `runtime_status.json`
    adds `waiting_for_client`, `last_refused_client`, `last_disconnect_reason`, `last_error`,
    `local_network_error`, and `peer_to_peer_link`, and Home shows the matching next step.
  - The Mac does not idle-sleep or display-sleep while a headset is connected. Apple clients and
    the runtime send the one-byte `ServerDisconnect` when a session ends, so the other side returns
    to discovery at once.
  - Home restores Quest USB reverse mappings and USB Net setup after a replug, headset reboot, or
    ADB server restart, and lists the Mac's IPv4 addresses for manual connects.
  - Quest/Pico holds a low-latency Wi-Fi lock, probes USB ADB off the XR frame thread, and explains
    why a session ended on the shell panel.
  - visionOS keeps a stale frame world-locked with a rotation-only warp, dims it with a reconnecting
    indicator, ends the session in the background and resumes on return, and samples head tracking
    at the measured display refresh.
  - Clients that advertise `CLIENT_CAPABILITY_CONTROL_REPLIES` get a `StreamIdle` heartbeat about
    every 250 ms while the application submits no frames, so loading screens no longer end the
    session, and a `ConnectResult` for every `ClientConnect` (accepted, busy with the current
    headset's name, or encoder failed). Quest/Pico and visionOS show "Waiting for the app", "<Mac> is
    streaming to <headset>", or the encoder error, and retry a refused connect every 3 s. Older
    clients and runtimes are unaffected.
- Added the visionOS low-latency streaming entitlement (`com.apple.developer.low-latency-streaming`,
  visionOS 26+) as an opt-in signing capability, along with `scripts/check_visionos_entitlements.sh`.
  It asks the system to stop AWDL (AirDrop/AirPlay/Handoff/Bonjour) taking the Wi-Fi radio
  off-channel mid-stream, which shows up as burst packet loss rather than added latency. The
  entitlements file is committed but `CODE_SIGN_ENTITLEMENTS` is left unset, because signing with an
  entitlement the provisioning profile does not carry breaks the build; see
  `docs/platforms/visionos.md` to enable it.
- Added Vision Pro spatial controller haptics (`HapticsCommand` playback), PS VR2 Sense thumbstick
  click forwarding, system-gesture claiming, focus recovery during immersive streaming, and
  persistent visionOS menu preferences across launches.
- Added per-joint hand orientation streaming (32-bit smallest-three quaternion packing and per-joint
  validity masks in `TrackingPacket`, gated by `TRACKING_FLAG_HAND_JOINT_ORIENTATIONS_VALID`) across
  the runtime, visionOS ARKit hand tracking, and Android VR Quest/Pico hand tracking.
- Vulkan swapchains accept `XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT` and create those images with
  `VK_IMAGE_USAGE_TRANSFER_DST_BIT`, as Metal swapchains already did. OpenComposite copies each
  texture an OpenVR game submits into its swapchain image, and asks for this usage; before, its
  swapchains failed with `XR_ERROR_FEATURE_UNSUPPORTED` and the game got no frames to the headset.
- Added swapchain mipmap support, underlay compositing, bicubic downscaling, raised swapchain
  dimension limits (8192), and expanded swapchain usage flags (`TRANSFER_SRC`, `UNORDERED_ACCESS`).
- Added custom launch arguments for registered apps in OXRSys Home, release keystore signing via
  environment variables in `clients/android-vr/app/build.gradle.kts`, and the `oxrsys_encoder_bench`
  offline encoder benchmark tool.
- Added experimental wired Quest Link emulation (`streaming.protocol = "link_emulation"`), streaming
  over USB (XRSP) to the headset's built-in Quest Link client using the bundled Apache-2.0
  `QuestBridge` protocol core, with the persistent `oxrsys-link-home` waiting-room binary shipped
  beside the runtime dylib, USB-only Link Emulation in OXRSys Home with `Direct` (per-app) and
  `Home` (persistent) session modes, and `runtime_status.json` `transport = "link_usb"` /
  `link_phase` reporting (USB video verified on Quest 1 only; passthrough unavailable).
- Added `frameBytes(min/med/max)` and `small=k/n` (frames below 20% of the window median) to the
  runtime's encode-queue telemetry log line to expose encoded frame size and duplicate-frame ratios.

### Changed

- Simplified runtime and Home streaming transport modes to `wifi`, `usb_adb`, and `usb_ncm`
  (removing `transport = "auto"`): Wi-Fi remains active as a failover path in all three modes, and
  `usb_ncm` keeps USB ADB listeners enabled so USB sessions can fall back cleanly when CDC-NCM is
  unavailable.
- Updated visionOS display rendering with linear Rec.709-to-Display P3 color conversion, 10-bit and
  floating-point drawable support, 90 Hz cadence, and HEVC SPS bit-depth-aware 8-bit/10-bit decode
  surface selection.
- Improved OXRSys Home onboarding, smart transport UX, ADB status resolution, stale USB setup
  request rejection, and ABR clarity.
- Enabled passthrough and OpenXR alpha-blend advertisement by default
  (`streaming.passthrough_enabled = true`, `streaming.app_alpha_blend_passthrough = true`) in the
  runtime and OXRSys Home, unified them behind one Passthrough checkbox in Home (blend-mode
  advertisement remains restart-bound; `passthrough_enabled`, `passthrough_supported`, and
  `passthrough_ready` remain distinct), and disabled passthrough and alpha blending in Quest 1
  profiles.
- Updated the bundled host runtime OpenXR SDK and loader to `release-1.1.65` (the Android VR client
  remains on `release-1.1.57`), and offered the `XR_META_touch_controller_plus` extension profile to
  applications binding its name.

### Fixed

- Fixed streaming not starting for a session that begins after the application started a child
  process. The runtime runs inside the application, and every process the application started
  (under Wine, any child of the game, such as Steam's error reporter) inherited the runtime's
  sockets and kept the control port bound after the runtime closed it: the next session logged
  `Failed to bind control socket on port 9946` and never streamed. Subnautica through OpenComposite
  hit this when OpenComposite restarted its session to register controls. The runtime's sockets and
  the encoder helper's control socket and stderr pipe are now close-on-exec from creation.
- Fixed restarting a Blender VR session crashing Blender. Blender stops rendering as soon as it
  requests exit, so a session that had reached `FOCUSED` stayed there, and Blender's next
  `xrCreateSession` failed with `XR_ERROR_LIMIT_REACHED`. `xrRequestExitSession` now moves any
  running session to `STOPPING` immediately.
- Fixed the Quest/Pico client freezing on keyframes its decoder had no room for. VPS, SPS, PPS, SEI
  and slice each took an input buffer of their own, and the slice often found none left; the picture
  then stood still until the next keyframe. A frame's NAL units now go into one input buffer.
- Fixed Quest sessions paced at the headset's old refresh rate. A Quest 3 still reports 72 Hz right
  after 90 Hz was requested, and the client sent that value in `ClientConnect`. It now waits up to
  500 ms for the requested rate before connecting.
- Fixed `xrCreateInstance` rejecting OpenXR 1.0/1.1 applications whose patch version exceeded the
  runtime's SDK headers.
- Fixed `xrLocateHandJointsEXT` returning joints in `STAGE` instead of transforming them into the
  requested `baseSpace`, and aligned synthesized hand joint orientations with the OpenXR
  `XR_EXT_hand_tracking` coordinate convention (`+Z` proximal, `+Y` dorsal).
- Fixed `LOCAL` (and `LOCAL_FLOOR`) reference-space recentering not emitting
  `XR_TYPE_EVENT_DATA_REFERENCE_SPACE_CHANGE_PENDING` when the initial headset tracking pose arrives
  or resets on disconnect.
- Fixed 10-bit software encoder fallback handling, ABR dynamic resolution lifecycle and foveated
  encoding guards, per-frame render-pose tagging from submitted projection views, and Quest
  MediaCodec adaptive decoder maximum dimensions.
- Fixed Vision Pro keyframe delivery (delivering every NAL unit), reconnect state resets,
  automatic immersive entry after runtime restarts, video receiver binding order, controller pose
  anchoring on the head origin, and Meta Quest store manifest prevalidation.

### Removed

- Removed `streaming.transport = "auto"` and `render_device = "quest3_native"`; legacy configs
  containing them fall back safely to `"wifi"` and `"quest3"`.

## 1.3.0 - 2026-11-04

### Added

- Added `OXRSYS_CONFIG_FILE`. An application that ships its own settings with the runtime sets it to
  that TOML file, and the runtime reads it instead of the user's Application Support file.
- Added `render_device = "quest3_native"` (2064x2208 per eye), the Quest 3 panel resolution,
  also selectable in Home.
- Added the USB network transport (`transport = "usb_ncm"`, USB Net in Home). Home switches the
  Quest's USB function to CDC-NCM over ADB, which macOS binds with its built-in driver, and gives the
  link fixed addresses (Mac `192.168.42.1`, headset `192.168.42.2`) without changing either side's
  default route or needing root. The Quest client finds the runtime with a direct `DiscoveryRequest`
  over the cable, binds its sockets to the cable's Ethernet network so the headset can stay on WiFi,
  and streams the WiFi UDP path without the 100 Mbps WiFi cap. On a Quest 3 over a USB 2 cable, a
  64-byte UDP round trip next to a 150 Mbps stream measured 0.58 ms median and 1.4 ms p99, against
  1.45 ms and 17.2 ms over ADB reverse TCP. Home's Restore USB Mode returns the default USB mode.
- Added controller haptics. `xrApplyHapticFeedback` and `xrStopHapticFeedback` now send `HapticsCommand`
  over the control channel, USB or WiFi, and the Quest/Pico client plays it through its own haptic output
  action. Before, both calls succeeded without anything reaching the headset.
- Added `pacing_thread = "realtime"` (`[streaming]`, default `"default"`): the thread that waits in
  `xrWaitFrame` gets a Mach time-constraint policy, so its sleep to each frame deadline wakes on time.
  At default priority that wake lands about 2.7 ms late on average and up to 6 ms (M5, 72 Hz), which
  puts 2.2-2.7 ms of jitter on the frame interval; with the policy it wakes within 0.1 ms.
- Quad layers and `XR_KHR_composition_layer_cylinder` layers are now composited into each eye before
  encode, so application menus, HUDs and panels reach the headset; before, quads were validated and
  dropped, and cylinders failed the frame. They are drawn over the frame's first projection layer, the
  only one streamed; layers before it and later projection layers are accepted but not drawn, and a
  frame without a projection layer is accepted but not streamed.
- Added config send_pacing_ms (default 0 = burst, as before) and send_pacing_keyframe_ms (0 = twice
  send_pacing_ms): the UDP datagrams of each encoded frame (data and FEC parity) are spread evenly
  over that window instead of reaching the socket as one burst, which an access point queue under
  contention drops from the tail. Capped at 0.8 of the frame period, and the rest of a frame goes
  at once when a newer frame is waiting; waits spin below 1 ms, so the pacing adds no latency
  beyond the window. The encode-queue log line gains pacing, pacedFlush, udpSendFail (sendto
  failures, which were previously silent) and pacingLateMax. New tool oxrsys_pacing_probe measures
  a synthetic 90 fps stream on 127.0.0.1 (loopback, 50 Mbps, 4/8 ms windows: peak 1 ms rate p99
  684 -> 342 Mbps, about 27% of one core for the spin).
- Added foveated_encoding_preset = "medium_plus": centre 0.50x0.45, edges 4x5, between medium
  and light (2752x1216 encoded for 2160x2160 eyes, against 2560x1120 and 3456x1536). It is
  announced as Medium with its own centre/edge parameters, which clients already read.
- Added first-class macOS `arm64` and `x86_64` CI lanes plus universal release packaging with
  architecture validation for the runtime and OXRSys Home.
- Added a macOS/iOS simulator build lane covering the Cardboard-style stereo viewer and ARKit
  tracking integration, alongside the visionOS and Android client builds.
- Added direct IPv4/hostname discovery to the visionOS client. It sends a bounded one-byte unicast
  request on the control port and connects only after the runtime returns a complete
  `ServerAnnounce`, providing a fallback when broadcast discovery cannot use Apple's restricted
  multicast entitlement.
- Added a visionOS "Emulate controllers" toggle so controller-only PCVR games are playable without physical spatial controllers: hand-tracking gestures synthesize VR controllers (index pinch → trigger, middle/ring pinch → face buttons, three-finger curl → grip, wrist → 6DOF pose), and when an Xbox-style gamepad is connected the hand pose plus gamepad buttons/sticks/triggers emulate Meta Touch controllers (compatibility mode takes priority). Emulated controllers are corrected to the Meta/Touch orientation and flow through the existing tracking path.
- Added headset contrast-adaptive sharpening: a `client_sharpening` (0.0-1.0) server setting is carried to the client in the announce, and the visionOS client applies a near-free luma-only contrast-adaptive sharpen in source (video) space — four extra luma taps in the same pass, no second render pass and no added latency — with a matching SwiftUI Home slider.
- Added foveated-stream decode to the visionOS client: it now advertises `CLIENT_CAPABILITY_FOVEATED_ENCODING` and inverse-warps the server's AADT layout in the fragment shader using a closed-form inverse of the server warp (exact to fp32, replacing per-pixel bisection), so `foveated_encoding_preset` takes effect on Vision Pro (previously the client did not advertise support, so the server sent non-foveated video).
- Added per-device render-resolution presets: `render_device = "quest2" | "quest3" | "avp"` selects the per-eye render resolution the runtime advertises to the app (1440x1584 / 1512x1680 / 3024x3360), with matching SwiftUI Home controls. The default (`quest3`) matches the previous fixed 1512x1680; use the existing `resolution_scale` to trim how much of it is encoded and streamed.
- Added negotiated 10-bit H.265 streaming: the visionOS client advertises HEVC Main10 decode support, the runtime requests Main10 only when `streaming.encoder_10bit = true`, the selected codec is H.265, and the connected client supports it, and SwiftUI Home exposes the setting. H.264 and legacy clients remain on the 8-bit path.
- Improved the visionOS control window with explicit discovery and connection states, optional automatic immersive entry, immersive re-entry and disconnect actions, configurable window visibility while immersed, and visible-hands control.
- Added runtime video codec selection with `streaming.video_codec = "h265"`, `"h264"`, or `"auto"`, plus matching SwiftUI Home controls.
- Added conservative codec capability negotiation through `ClientConnect.supportedCodecs`, keeping legacy clients H.265-only while allowing H.264-capable clients to opt in.
- Added H.264 decode support to the Android VR client and shared Apple streaming path, with Android, Apple simulator, and visionOS clients advertising H.264/H.265 while keeping H.265 preferred.
- Added a codec-aware VideoToolbox decoder for Apple clients, including H.264 SPS/PPS and H.265 VPS/SPS/PPS parameter-set handling.
- Added protocol v1.2 stream reconfiguration (`StreamConfigUpdate/Ack`) for reliable USB TCP, dynamic encoded-resolution profiles for `abr_mode = "full"`, global passthrough config with app-driven OpenXR alpha blend/source-alpha detection, headset passthrough support/readiness status, occlusion/spatial config gates, a reserved optional spatial TCP channel on `9948`, and matching SwiftUI Home controls and status display.
- Added runtime status fields for configured bitrate versus effective client-capped bitrate, and for requested/active foveated encoding state so Home can show when a preset is inactive because of `resolution_scale` or client support.
- Added a native USB ADB backend to SwiftUI Home so it can detect an authorized Quest over USB and run the USB Net setup without Android Studio, the Android SDK, Homebrew, or an `adb` executable; USB reverse setup still needs a running ADB server or an `adb` executable.
- Added Settings-based Internal/Custom ADB selection to SwiftUI Home, including editable custom executable paths and auto-detected external `adb` prefills.
- Added bounded world-space reprojection to the visionOS viewer, applying exact rotation and
  translation from each frame's runtime render pose to the live head pose against the shared 2 m
  reprojection plane.
- Added `oxrsys-encoder-helper`, a native `arm64` VideoToolbox encoder process that gives an
  `x86_64` runtime under Rosetta (for example inside CrossOver) the hardware encoder VideoToolbox
  refuses it in-process for H.265. It encodes H.265 Main, H.265 Main10, and H.264 Main from the
  runtime's compose IOSurfaces, shared zero-copy as Mach send rights, and returns Annex-B NAL units
  over a versioned Unix-socket protocol. It is built with the runtime, is always `arm64`, and ships
  next to the runtime dylib in every package, universal and `x86_64` included.
- Added `streaming.encoder_helper = "auto" | "true" | "false"` (default `"auto"`) and
  `streaming.encoder_helper_path` (default empty, meaning the helper next to the runtime dylib).
  `auto` uses the helper only when a VideoToolbox query reports no hardware encoder for the
  negotiated codec in the runtime's own process, so native `arm64` hosts, H.264 under Rosetta, and
  AV1 stay in-process. Any helper failure, including its death mid-stream, falls back to the
  in-process encoder without ending the stream.
- Added packed passthrough alpha. When passthrough and `app_alpha_blend_passthrough` are enabled and the
  Quest/Pico client advertises `CLIENT_CAPABILITY_MIXED_REALITY_ALPHA`, the runtime appends each eye's alpha
  below the eyes at half the encoded eye's width and height, following foveated encoding, and marks the
  frames `VIDEO_FLAG_PACKED_ALPHA`; the frame grows by a quarter. The client reads that alpha instead of
  keying out near-black pixels, so black content stays opaque and semi-transparent content blends with the
  passthrough cameras. Each alpha pixel is the mean of a 2x2 block of encoded pixels, and the client rebuilds
  an edge pixel's alpha from its premultiplied colour against the block's mean colour, so coloured edges keep
  the full resolution.

### Changed

- A frame dropped before encode is now logged on the first drop and every 450th after it, with the
  count so far, instead of only once per encoder. A stream that drops every frame keeps saying so.
- The Quest/Pico client renders into a swapchain 1.3 times the recommended size per axis, capped at the
  runtime maximum, so streams up to the Quest 3 panel resolution are not downscaled into it. It also asks
  the compositor for quality supersampling and sharpening through `XR_FB_composition_layer_settings` when
  the runtime offers the extension.
- The in-process VideoToolbox session now requires the hardware encoder when VideoToolbox reports
  one for the negotiated codec, retrying without the requirement only if that create fails, and the
  runtime log states whether the session it got is hardware or software.
- Made the visionOS connection flow seamless, matching the Android client: discovery starts automatically on launch, a discovered server is connected to immediately (entering the immersive view remains a separate preference), and losing the stream returns to discovery and reconnects instead of holding a frozen frame. A user-initiated disconnect still stays disconnected.
- Fixed the visionOS first connection often needing a reconnect before tracking worked: the ARKit session now starts when the stream comes up instead of when the immersive space opens, so the renderer no longer queries a world-tracking provider that has not started yet (previously the first frames had no device anchor and were never presented).
- Focused the host runtime exclusively on macOS with Metal, Vulkan/MoltenVK, and VideoToolbox, while
  retaining Quest/Pico, visionOS, and macOS/iOS streaming clients.
- Flattened client sources into `clients/{home,simulator,visionos,android-vr,shared}` and made the
  SwiftUI Home app the single desktop frontend.
- The visionOS client now measures real decode-to-photon latency (renderer pickup wait + in-flight queue + compositor present) per displayed frame and reports it in place of the previous one-refresh compositor guess, so the runtime's pose-prediction horizon covers the actual client display path; the displayed-frame-age field is now populated too.
- The visionOS client now reports measured head linear/angular velocity (differenced from consecutive ARKit samples with light smoothing) in the tracking packet, activating the runtime's preferred client-velocity path for bounded pose prediction instead of its noisier finite differencing of received UDP poses — frames arrive rendered closer to the actual head position.
- Extended visionOS reprojection from rotation-only to a full 6-DOF planar timewarp: the echoed render-pose position (previously discarded) is now kept, and the fragment shader compensates head translation against the shared 2 m reprojection plane for the entire render-to-display latency — up/down/sway no longer lags the full round-trip. Includes the per-eye rotation-induced offset (IPD lever arm). The frame's exact render pose is used first, otherwise only a monotone fallback at most 50 ms older than the frame, and the warp, rotation included, is skipped when that pose is more than 8 cm from the live head pose, the frame is presented more than 75 ms after decode, the decoder is waiting for a keyframe, or `client_reprojection = "off"`.
- Replaced the deprecated `LayerRenderer.Drawable.View.tangents` API (visionOS 2.0) with frustum tangents derived from `computeProjection`, keeping the exact (left, right, up, down) magnitudes used by the reprojection shader and the FOV sent to the runtime.
- Marked the visionOS decode/render helper state types `nonisolated` so their off-main access (decode callback, render actor, UDP threads) compiles cleanly under the target's MainActor default isolation, silencing the Swift concurrency warnings. Behavior is unchanged — the types were already lock-guarded `@unchecked Sendable`.
- Reduced visionOS present latency by ~1 frame by lowering the immersive renderer's in-flight buffer count from 3 to 2; the CompositorServices frame clock is the pacer, so the third buffer only added latency for a video blit.
- Reduced visionOS decode latency by preferring the VideoToolbox hardware decoder and enabling real-time decode, and by splitting received NAL units in place instead of copying each whole frame into an array on the decode path.
- Corrected visionOS streamed-video color conversion by defining a BT.709 SDR encoder contract and expanding VideoToolbox limited-range YCbCr with exact 8-bit and 10-bit code ranges before RGB conversion, restoring proper black levels and color balance without changing stream bandwidth.

- Updated the Quest/PICO shell to keep passthrough active only when global passthrough is enabled and the headset reports `XR_FB_passthrough` support, while keeping app alpha-blend passthrough behind the explicit `app_alpha_blend_passthrough` opt-in instead of the normal passthrough toggle. Protocol alpha/source-alpha frames can reveal the passthrough underlay; black-key alpha is limited to an explicit compatibility fallback.
- Updated SwiftUI Home setup flows with first-launch runtime registration guidance, automatic USB reverse configuration when USB is selected, packaged-runtime manifest preference, and native ADB host-server protocol support before falling back to an external `adb` executable.
- Updated documentation for the macOS-only runtime, dual host architectures, protocol v1.2,
  passthrough/MR, native ADB setup, simulator, and visionOS reprojection.
- The Quest/Pico client keeps its decoder across stream reconfigurations that fit the size it was created
  for, using MediaCodec adaptive playback sized for the connect-time stream, and applies the new layout with
  the first frame of the new size. Before, every reconfiguration recreated the decoder and showed the shell
  until the next keyframe decoded.

### Fixed

- Fixed the current interaction profile before a client connects. With nothing tracked, the runtime reported
  `khr/simple_controller` until a client connected, and apps that bind the first profile they see at session start
  (Pistol Whip, on Unity's OpenXR plugin) kept it and ignored the later switch to Touch; Pistol Whip never drew
  its guns. It now reports no profile (`XR_NULL_PATH`) until a controller or hand is tracked, as it already
  did while a client was connected with nothing tracked.
- Fixed washed-out video on the Quest/Pico client. The decoded video is already sRGB-encoded, and the
  client wrote it into a `GL_SRGB8_ALPHA8` swapchain, where GLES encodes it again on write. The blit shader
  now decodes it to linear first.
- Fixed Home's native USB ADB backend, which never ran. Matching the vendor-specific ADB interface by
  class, subclass, and protocol needs `idVendor` in the IOKit dictionary, so the lookup found nothing
  and Home always fell back to the ADB server or an external `adb`. Home now filters interfaces itself.
  Behind that, opening the interface crashed Home (the plug-in function table was passed as `this`),
  the RSA public key was rejected for the PKCS#1 form Security exports, a `ReadPipeTO` timeout
  (`kIOUSBTransactionTimeout`) ended the wait for the headset's authorization prompt, and devices were
  named by USB location because current adbd banners omit `ro.serialno`; Home now uses the USB serial
  number like `adb`. Reverse setup no longer uses the native backend: adbd drops reverse mappings
  when their host connection closes, and Home does not hold one open to relay the headset's
  connections, so reverse stays on the ADB server or external `adb`.
- Fixed the `adb` children the runtime forks (the Quest logcat clear and capture) running the parent's signal
  handlers if a signal arrived between `fork()` and `exec()`. In a multithreaded process the child is not safe to run
  arbitrary code in that window; `ctest` left crash reports from orphaned `oxrsys_runtime_tests` children behind. The
  fork now happens with every signal blocked, and the child resets each caught signal to its default before unblocking.
- Fixed the video encoder freezing for good after 64 frames dropped before encode. The runtime is
  built without ARC and the encode thread had no autorelease pool, so each frame's autoreleased
  Metal command buffer lived until the thread exited. A frame dropped after its command buffer was
  made (an invalid foveated source size or format, a crop failure, an encoder that would not
  create) left one that was never committed, and once 64 were outstanding the next
  [queue commandBuffer] blocked the encode thread forever. Encode and EncodeStereo now drain a pool
  per frame.
- Fixed actions bound to a bare `.../input/trigger` or `.../input/squeeze` (an identifier with no
  component, which OpenXR defines as the component's default) reading 0 and never pressing: they now bind
  the analog `/value`. Apps that bind this way, such as the UEVR injector, had dead triggers and grips.
- Fixed `StreamingServer::Stop` freeing the UDP video socket's descriptor while the video send
  thread or the control thread could still be sending through it. Both copy the handle and send a
  run of datagrams (a NAL unit's data and FEC parity, or a NACK's retransmits) through the copy, so
  the rest of the run could reach a descriptor the kernel had already reused. Stop now releases the
  socket where it used to close it, which still frees a sender blocked in `sendto()`, but keeps the
  number (holding `/dev/null`) until those threads are joined, and closes it after. If `/dev/null`
  cannot be put in its place, the socket stays open until the joins instead. The video socket also
  gets a 100 ms send timeout, so no send can hold up the join indefinitely.
- Fixed foveated encoding dropping every frame when an app renders its eye textures at a size
  other than the target eye size (for example The Lab at 1600x1777 for a 1512x1680 Quest 3 eye).
  The foveation kernel samples in normalized coordinates, so a source eye is now accepted when its
  aspect ratio is within 1% of the target.
- Fixed `xrRequestExitSession` stalling when the app never ran a frame loop. Exit advanced one state
  per submitted frame, so a session still in `READY` never reached `STOPPING`; OpenComposite (for
  example Arizona Sunshine under Wine) waited out its timeout and re-initialised. Such a session now
  moves to `STOPPING` immediately. Frame-driven and exit-driven state transitions are serialized so
  an exit request racing the first `xrEndFrame` can no longer be overwritten back to `SYNCHRONIZED`.
- Fixed a headset that connects after another client, such as the desktop simulator, losing every
  tracking packet as "reordered" and being disconnected by the liveness watchdog. Clients do not
  share a clock, and the reorder guard compared the new client's timestamps against the previous
  client's last one; the tracking history is now reset on every client connect and disconnect.
- Fixed Vulkan apps that render through an sRGB view of a UNORM swapchain image, such as Godot 4,
  failing at `xrCreateSwapchain` with `XR_ERROR_FEATURE_UNSUPPORTED`. Vulkan swapchains now accept
  `XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT` and create images with `VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT`.
  Rejected swapchain requests are now logged with their format, size, and flags.
- Fixed Godot 4 with the Metal rendering driver failing at `xrCreateSwapchain` with
  `XR_ERROR_FEATURE_UNSUPPORTED` ("No swapchain could be acquired to render to!") because it
  requests `XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT`. Metal swapchains now accept the bit and create
  those textures with `MTLTextureUsagePixelFormatView`.
- Fixed a second WiFi client hijacking a live session: a `ClientConnect` from a different address
  while a client is connected is now refused instead of taking the session over and
  rebuilding the encoder for the newcomer (two interleaved tracking clocks shook the rendered
  view). The connected address can still reconnect, and UDP tracking from any other sender is
  ignored.
- Fixed a refused Quest or Pico headset ending the live session when it gave up waiting for video:
  a WiFi `ServerDisconnect` is now honoured only from the connected WiFi client, and a USB ADB
  `Disconnect` record only while the USB client owns the session.
- Fixed the desktop simulator taking over a USB ADB session over loopback: admission now compares
  the transport as well as the address, a USB `ClientConnect` is refused while a WiFi client is
  connected, and USB TCP tracking is used only while the USB client owns the session.
- Fixed H.264 streams on Quest holding about 16 frames (around 220 ms at 72 Hz) in the decoder before
  output. The Android VR client now sets the Qualcomm decode-order and low-latency MediaCodec keys,
  which brings H.264 decode on Quest 3 to about 11 ms.
- Fixed Quest stale video becoming head-locked after 120 ms by preserving the held frame's render pose until replacement or disconnect.
- Fixed Quest decoder input failures being ignored by checking queue submission errors and requesting a rate-limited recovery keyframe.
- Fixed Quest decoded-image reuse by retaining the current image until a valid replacement is acquired and prior GPU reads complete.
- Fixed an `x86_64` runtime under Rosetta silently encoding H.265 on VideoToolbox's software
  encoder (about 20-34 ms per frame, over the 11.1 ms budget at 90 Hz) with nothing in the log to
  say so. H.265 now reaches the hardware encoder through the native `arm64` helper.
- Fixed VideoToolbox's software HEVC encoder signaling full-range video, against the limited-range
  stream contract, when it encodes directly from the BGRA compose surface. Software sessions,
  which a Rosetta host falls back to when the encoder helper dies, now encode a BT.709 video-range
  4:2:0 conversion of each frame, so the stream stays limited range on every encode path.
- Fixed intermittent visionOS immersive-entry stalls and compositor terminations by waiting for a
  reusable GPU slot before acquiring a finite-pool frame, reducing the shared-event wait from 10
  seconds to 10 milliseconds, and presenting startup frames without pose adjustment when ARKit has
  not produced a device anchor yet instead of abandoning their queried drawables.
- Fixed Blender 5.1+ VR session startup on macOS by accepting Metal swapchains that declare
  `XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT` for their final view blit.
- Fixed the clipped and overlapping layout of the macOS simulator "Viewer Settings" sheet.
- Fixed a race in visionOS tracking setup where a session start superseded by a reconnect could still run its stale provider array against the new ARKit session, leaving a dead provider inside a live session — observed as hand tracking reporting "provider is not running" for an entire session while world and accessory tracking worked. Session starts now carry a generation that is re-checked after each suspension point.
- Fixed the visionOS client getting stuck immersed after a connection was lost: a single state change notified several observers at once, so two concurrent `openImmersiveSpace`/`dismissImmersiveSpace` calls could overlap and leave the space open with nothing driving it, while the render loop kept submitting drawables against stopped ARKit providers at full frame rate. Presentation transitions are now serialized, and the render loop idles while nothing is streaming.
- Fixed the Apple streaming decoder never recovering when VideoToolbox invalidates the decompression session (`kVTInvalidSessionErr`/`-12903`), which the system does when the app loses its foreground or immersive privilege. Every later frame failed with the same status indefinitely while video kept arriving, leaving the headset on a frozen frame until the stream itself stopped; the decoder now rebuilds the session from the retained parameter sets, waits for a keyframe, and rate-limits the rebuild.
- Fixed visionOS stream watchdogs only observing network delivery, so a dead decode pipeline was invisible to them and later misreported as "Server stopped streaming". Video arriving with no frames decoding for five seconds is now detected on its own and drops the connection so it can be re-established with a fresh decoder and ARKit session.
- Fixed visionOS spatial controller buttons going dead after reconnecting while tracking kept working: button state was read from the `GCController` captured when the accessory was created, which goes stale when a controller drops and reconnects. Inputs are now read from the currently connected controller for that hand.
- Fixed streamed controllers appearing frozen at the world origin when the client leaves the aim pose unset: the runtime only treated an all-zero quaternion as "no aim pose", but the Swift packet defaults aim rotation to identity, so it used a zeroed aim pose instead of falling back to the grip pose. Identity-rotation-at-origin is now also treated as unset.
- Fixed the visionOS client never sending a controller aim pose; spatial controllers that publish a distinct aim location (PSVR2 Sense) now report it, and controllers without one continue to fall back to the grip pose.
- Fixed controller interaction-profile reporting so standard OpenXR apps (e.g. Unity with the Oculus Touch controller profile) receive controller input from Meta Quest / PICO headsets. `xrGetCurrentInteractionProfile` now returns the most-specific profile from the runtime's compatibility list that the application actually suggested bindings for (per the OpenXR spec), instead of a device-specific profile the app never bound — the latter made clients treat the controllers as absent even though input was already being routed. Falls back to `XR_NULL_PATH` when the app bound none.
- Contained decode-error corruption on the Apple streaming clients: after a decode failure the decoder drops inter frames and re-requests a keyframe until an IRAP (H.265) or IDR (H.264) arrives, so packet loss shows a brief clean freeze instead of propagating green/blocky corruption.
- Fixed a potential visionOS black screen when the server streams 8-bit H.265 while the client requests a 10-bit decode surface, by falling back to an 8-bit output surface when 10-bit session creation is rejected; the renderer already selects its color conversion from the buffer's actual pixel format.
- Fixed SwiftUI Home USB ADB readiness oscillation by moving USB refresh/setup off the view update path, ignoring stale ADB results after source or device changes, preserving verified reverse ports across transient mapping-read failures, and running persisted USB startup reverse setup only once.
- Fixed Quest shader upscaling sampling so edge-aware neighbor taps stay inside the visible decoded region for each eye instead of sampling the opposite eye, decoder padding, or cropped pixels.
- Fixed Quest passthrough alpha handling so black/dark VR content is no longer treated as transparent by default; only protocol alpha frames use shader alpha unless an explicit compatibility fallback is added.
- Fixed Quest refresh-rate reporting before `ClientConnect` by reading the active display rate after the async Meta refresh request and logging requested versus negotiated rates on both client and server.
- Fixed Quest Android release sideload stability by making `assembleRelease` a debug-signed,
  debuggable stable APK with conservative native flags, and by adding `assembleOptimizedRelease` for
  diagnosing the old optimized/non-debuggable profile.
- Fixed a Unity editor crash on session shutdown by invalidating stale VideoToolbox encode callbacks before the streaming server is destroyed and by catching callback exceptions inside the encoder.
- Fixed the visionOS viewer black screen and doubled AR view by sharing one ARKit world-tracking session between the tracking manager and the immersive renderer, and clearing the drawable depth buffer so the visionOS compositor has a surface to reproject.
- Fixed visionOS eye projection by sending the device's real per-eye FOV and IPD to the runtime, so it renders a matching frustum instead of the symmetric fallback that made the projection look wrong.
- Fixed Vision Pro head-rotation jitter at the source by tagging each streamed frame with the exact head pose captured at `xrLocateViews`, and by dropping out-of-order or duplicate UDP tracking packets before finite-difference prediction.
- Foveated encoding now centres each eye's full-resolution region on that eye's forward direction for
  clients that advertise `CLIENT_CAPABILITY_FOVEATION_EYE_CENTER` (the Quest/Pico client does). Quest
  eyes see further outwards than inwards, so the fixed centre shift left the two eyes' sharp regions
  apart, sharp in one eye where the other was compressed. The runtime also averages each encoded
  pixel's whole source span (up to six taps per axis) instead of taking one bilinear sample, which
  removes the aliasing and skipped rows in the compressed bands.

### Removed

- Removed the non-macOS host runtime backends, their build options and tests, and the portable
  desktop frontend. Released history below remains unchanged.

### Known Limits

- Host runtime support is limited to macOS. Physical Intel Mac, Quest/Pico, Vision Pro, and iPhone
  qualification remains a release gate even when automated builds are green.
- Vulkan automation is limited to building the path, loader/dispatch checks, and the generic
  bounded `HostFence` wait contract. Real MoltenVK image export, fence completion, and streaming
  from a Vulkan OpenXR application remain manual release gates.

## 1.2.0 - 2026-06-19

### Added

- Added Linux-first Qt frontends under `clients/Qt/`, including Qt Home, a standalone Qt simulator, and a reusable simulator widget.
- Added Qt Home support for compatible app launching, selected-runtime registration on Linux, runtime TOML editing, runtime activity/status display, custom ADB selection, USB reverse mapping setup, and asynchronous transport readiness checks.
- Added Qt simulator video preview with FFmpeg when available, tracking-only fallback when FFmpeg is unavailable, mouse-driven synthetic head tracking, frame-loss/FEC status, and keyframe recovery requests.
- Added Linux Vulkan/FFmpeg runtime scaffolding, portable platform helpers, portable socket helpers, and platform-specific config/state directory support.
- Added first-pass Windows layout and portability scaffolding while keeping the Windows runtime backend non-gating for this release.
- Added canonical shared protocol headers under `common/protocol/include/oxrsys/protocol/`.
- Added centralized product versioning in `config/OXRSysVersion.xcconfig` for CMake, Xcode, and Android consumers.
- Added macOS package and distribution helpers: `scripts/macos_build_package.sh` and `scripts/macos_sign_notarize.sh`.
- Added the `net.demonixis.oxrsys-unity` Unity Package Manager package with editor runtime selection and a macOS Player OpenXR loader postprocessor.
- Added runtime tests for portable platform behavior, streaming frame queue replacement, Vulkan dispatch, expanded input handling, protocol layout, runtime status, and loader-backed API behavior.
- Added server-selected headset refresh controls, foveated encoding presets, headset client foveation override presets, Quest shader upscaling controls, and reserved headset-audio configuration to SwiftUI Home and Qt Home.
- Added protocol v1.1 trailing fields for server feature flags, client capability flags, foveated encoding parameters, client foveation, client upscaling, and reserved headset speaker audio.
- Added ALVR-style AADT foveated encoding math, a Metal encoder preprocessing shader, and Quest shader-side foveated-encoding decompression.
- Added a Quest edge-aware shader upscaling path without requiring the proprietary Snapdragon SDK.
- Added configurable Quest client reprojection modes (`off`, `pose`, `pose_warp`) for short decode/network gaps, with displayed-frame-age and reprojection counters in latency reports and runtime status.
- Added a local Quest/PICO shell that replaces standby/loading color clears with a 3D grid, upright status panel, reset button, optional `XR_FB_passthrough` mode, controller laser interaction, hand laser/pinch interaction, and visible hand-joint markers.
- Added a runtime ABR controller with `off`, `bitrate`, and `full` modes, sliding-window hysteresis, fast bitrate downshift, slow recovery, and profile reporting for future session-safe resolution/foveation/upscaling transitions.

### Changed

- Moved the repository toward the OXRSys cross-platform layout, including `clients/Android/android-vr/`, `clients/Apple/common/`, and `clients/Qt/`.
- Changed the runtime graphics plumbing to use typed `GraphicsContext` and `FrameSource` data across sessions, swapchains, streaming, and encoders.
- Kept Vulkan loader usage app-owned: the runtime resolves Vulkan entry points from the application-provided dispatch path or already-loaded process symbols without directly linking or loading the Vulkan loader.
- Reworked streaming frame submission around a latest-frame-only queue so replacing a pending frame releases its backend resources.
- Expanded runtime configuration reload behavior for dynamic streaming values while keeping initialization-time resources restart-bound.
- Raised the shared streaming bitrate range to `1` through `200` Mbps and allowed clients to send `ClientConnect.maxBitrateMbps = 0` to defer to the server-configured bitrate.
- Updated Apple and Qt simulator clients to avoid imposing their own bitrate cap.
- Updated Apple and Qt simulator clients to own simulator vertical FOV and send it through tracking eye-FOV metadata instead of exposing it through Home runtime config.
- Updated headset client foveation to default to `auto`, moved headset-side options into dedicated Home sections, and made Quest/PICO `XR_FB_foveation` apply only when Home sends an explicit override.
- Updated the streaming protocol to carry render-pose metadata per frame and to store the final FEC group packet payload size in the existing video header padding.
- Updated Quest/PICO controller profile handling to stay profile-aware instead of falling back globally to `KHR simple_controller`.
- Reworked Android VR client transport handling to prefer USB ADB reverse TCP when available, fall back to WiFi UDP discovery, request the build-configured display refresh rate before discovery, and advertise the headset OpenXR system name.
- Updated the Android VR client to request the server-announced refresh rate after discovery, report the active headset rate, advertise streaming capabilities, and apply server-selected client foveation/upscaling options.
- Updated runtime video dispatch so encoded frames pass through a bounded sender queue before WiFi/USB transport writes, keeping socket backpressure out of encoder callbacks.
- Updated the Quest USB ADB client to defer bitrate limits to the server/Home configuration instead of imposing an extra 100 Mbps cap.
- Updated the Quest decoder path to drain MediaCodec output on a decoder thread instead of the XR frame loop.
- Updated the Quest MediaCodec input sizing to keep bounded headroom for high-bitrate foveated-encoding IDR frames.
- Updated the Quest video shader to run foveated decompression once per pixel and linearize upscale neighbor taps instead of repeating binary-search warps for each tap.
- Updated the Quest/PICO shell to pause passthrough, stop local shell interactions, and release shell GL resources while streaming video is actively rendered.
- Updated SwiftUI Home and Qt Home with ABR and Quest client reprojection controls plus runtime status display for frame age, ABR state, and reprojection reuse.
- Updated FFmpeg encoder preset mapping so Linux scaffolding maps `speed`, `balanced`, and `quality` to low-latency FFmpeg presets instead of always using `ultrafast`.
- Updated macOS Home for direct distribution workflows, selected-runtime app launching, runtime registration, package-compatible runtime paths, runtime activity display, and shared Developer simulator integration.
- Updated visionOS streaming behavior around the minimal search window, automatic immersive entry on stream connection, head/hand tracking, and first-pass tracked accessory controller data.

### Fixed

- Fixed Metal streaming frame snapshots so the async encoder reads a release-time staging texture instead of a swapchain slot that the app may already have reused.
- Fixed side-by-side swapchain eye packing by honoring `subImage.imageRect` when compositing each eye for video encode (Unreal Engine and similar clients).
- Fixed server-side foveated encoding on Metal by running the AADT pass through a compute shader into a private GPU scratch texture before blitting into the VideoToolbox pixel buffer, avoiding render-encoder validation aborts on the first encoded frame.
- Fixed Quest connection recovery when a server is discovered but no first video frame arrives, returning the client to discovery/retry instead of leaving the standby/loading screen stuck.
- Fixed controller pose handling so streaming packets only update controller poses when the corresponding controller-active flag is present.
- Fixed float action aggregation so bidirectional axes such as thumbsticks preserve negative deflection instead of being clamped by `std::max()`.
- Fixed hand tracking and hand-interaction coexistence so hand bindings remain available while controller bindings keep priority for shared actions.
- Fixed Quest hand tracking ingestion by feeding real `XR_EXT_hand_tracking` joints from the Android client into the runtime.
- Fixed USB ADB reverse TCP reconnect behavior so closed control/video sockets or video stalls return the Android client to discovery/retry without relaunching the client.
- Hardened Quest USB TCP sends with bounded socket behavior and stale video dispatch cleanup so failed sends do not block encoder callbacks or `Session::EndFrame()`.
- Hardened Quest receive hot paths by reusing TCP/UDP reassembly buffers, avoiding per-packet receive timeout updates, and making USB tracking sends best-effort/non-blocking.
- Hardened Quest headset foveation shutdown by detaching the foveation profile from swapchains before destroying it.
- Hardened runtime-managed Quest logcat capture so it remains optional, bounded, and best-effort during startup.
- Fixed render-pose matching on headset clients so decoded frames are submitted with the pose used to render that frame.
- Fixed Quest refresh-rate reporting by trusting the successful `xrRequestDisplayRefreshRateFB` value instead of immediately querying the asynchronous runtime readback.
- Filtered known macOS `linkd.autoShortcut` App Intents diagnostics from Home captured app logs.
- Fixed and covered `xrLocateSpacesKHR` as an alias for the OpenXR 1.1 `xrLocateSpaces` entry point.

### Documentation

- Reworked platform documentation for build, install, architecture, protocol, Quest/PICO, macOS Home, Qt Home, simulator, visionOS, and testing/conformance workflows.
- Documented current Linux, Windows-scaffold, macOS package, Unity, USB ADB, protocol, and CTS expectations.

### Known Limits

- Linux video streaming still needs real Vulkan image readback before it can be treated as feature-complete.
- Windows remains layout and portability scaffolding only for this release.
- PICO and headset-specific controller/hand tracking behavior still needs regular hardware validation.
- Headset speaker audio has protocol/config scaffolding but no active runtime capture/playback pipeline yet.

## 1.1.0 - 2026-05-26

### Added

- Added first-pass Quest USB streaming through ADB reverse TCP.
- Added macOS Home workflows for compatible app discovery, app launching with `XR_RUNTIME_JSON`, runtime settings, USB readiness guidance, and active runtime/app status.
- Added Developer Mode in the macOS Home app with integrated simulator access and live streaming statistics.
- Added a shared Apple simulator package used by the standalone simulator and the integrated Home simulator.
- Added a build-configured Android display refresh-rate request path.

### Changed

- Renamed and documented the project as OXRSys.
- Clarified USB streaming setup, runtime launch workflows, and companion/Home app behavior in the README and docs.
- Updated Xcode project metadata and the release version for `1.1.0`.

## v1.0.0 - 2026-05-14

### Added

- Initial OpenXR runtime implementation for macOS with Metal swapchains, runtime manifest generation, configuration loading, streaming server plumbing, input/action handling, hand tracking scaffolding, and loader-backed runtime tests.
- Initial Android OpenXR streaming client with network receive, H.265 decode, tracking return, and Quest-oriented native activity setup.
- Initial Apple simulator, iOS stereo viewer workflow, and first-pass visionOS viewer.
- Initial streaming protocol, FEC codec, latency reporting, control channel, and project documentation.
