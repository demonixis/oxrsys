# macOS Home App

## Scope

The native macOS 14+ Home app lives in `clients/home/` and provides three default tabs:

- `Apps`: scans for compatible apps, manages manually added apps, launches them with
  `XR_RUNTIME_JSON`, and captures stdout/stderr logs.
- `Settings`: registers the selected OpenXR runtime manifest for the current user and exposes
  Home preferences, including ADB setup.
- `Streaming`: autosaves edits to `~/Library/Application Support/OXRSys/oxrsys-runtime.toml`.

When `Developer Mode` is enabled from the `Settings` tab, the main window also shows a `Developer`
tab. Its first tool opens the integrated OXRSys Simulator in a single Home-owned window.

The main window also shows the current runtime activity: idle or streaming, the active transport
when streaming, the connected device family, the OpenXR application name reported by the runtime,
a Protocol selector (`OXRSys` or experimental USB-only `Link Emulation`), and a WiFi/USB/USB Net
transport readiness control (or Link Emulation status/controls). Below it in `OXRSys` mode, Home
lists this Mac's reachable IPv4 addresses labeled Wi-Fi, Ethernet, USB Net, or VPN; clicking one
copies it for a headset's manual connect field.

The Home app now targets direct notarized distribution instead of App Store/TestFlight sandboxing.
The launcher and registration workflow need access to `/Applications`, app executables, Terminal
launch scripts, `~/.config/openxr/1/active_runtime.json`, `~/Library/LaunchAgents`, and
`launchctl`.

## Build

```bash
xcodebuild -project "clients/home/OXRSys Home.xcodeproj" \
  -scheme "OXRSys Home" \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

The Debug build disables Xcode code signing so the command works without a personal development
team. Home does not embed or install a runtime; the user selects the OpenXR runtime JSON to use.

The Home app links the shared `OXRSysSimulator` Swift package so the Developer tab can host the
simulator without launching a separate app bundle.

## Local Package Folder

Use `scripts/macos_build_package.sh` from the repository root to build the runtime and Home app,
then copy them into `build/OXRSys-macOS/`. That folder keeps `OXRSys Home.app` next to a complete
`runtime/` directory containing `liboxrsys-runtime.dylib`, `oxrsys-encoder-helper`,
`oxrsys-link-home`, `QuestBridge-LICENSE`, `QuestBridge-NOTICE`, `oxrsys-runtime.json`, and
`oxrsys-runtime.toml`.
Debug packages default to the native host architecture. Release packages default to universal
`arm64` plus `x86_64`, and the helper validates Home, runtime dylib, `oxrsys-link-home`, and
`arm64`-only `oxrsys-encoder-helper` slices before assembly.

## Direct Distribution Package

Use `scripts/macos_sign_notarize.sh` from the repository root for Developer ID signing and optional
notarization. It can build a universal runtime and Home app itself, or accept explicit paths to
existing outputs, then creates one zip containing the app and `runtime/` directory. With
`--notarize`, it submits that archive to Apple using the provided Apple Developer account email and
app-specific password, staples the Home app after acceptance, and rebuilds the zip so the app in the
archive carries the stapled ticket.

The full command examples live in [build.md](../build.md#signing-and-notarization).

## Apps Launcher

On startup and when `Rescan` is pressed, the Home app scans:

- `/Applications/*.app`
- `~/Applications/*.app`
- `/Applications/Unity/Hub/Editor/*/Unity.app`

Godot and Unity are recognized from bundle metadata, executable names, and known install paths.
Other compatible apps can be added through drag-and-drop or the `Add App` button. Manual apps and
hidden auto-detected apps are stored in:

```text
~/Library/Application Support/OXRSys/launcher_apps.json
```

The launcher resolves `Contents/MacOS/<CFBundleExecutable>` and starts it with the inherited
environment plus `XR_RUNTIME_JSON`. It always uses the runtime manifest path selected in
Settings. Development builds pre-fill that field with `build/runtime/oxrsys-runtime.json`; changing
the field changes launch behavior directly.

The logs panel is collapsed by default. Click the log button on an app card or manually expand the
panel to select an app and inspect captured stdout/stderr.

`Terminal` creates a `.command` script under
`~/Library/Application Support/OXRSys/TerminalLaunchers/` and opens it with Terminal for
debugging.

## Developer Mode

`Developer Mode` is stored in `UserDefaults` and is off by default. Enable it from OXRSys Home
`Settings` tab to reveal the `Developer` tab.

The `Open Simulator` button opens the shared simulator view in a single SwiftUI window with a
default size of `1280x720`. Repeated clicks focus or reuse that window. Closing the window disconnects
the simulator client through the same cleanup path as the standalone simulator app. Turning Developer
Mode off hides the tab but does not force-close an already-open simulator window.

The `Runtime Stats` section shows compact live streaming telemetry when the runtime is actively
streaming. It keeps the last 60 one-second samples in memory and draws lightweight SwiftUI `Canvas`
graphs for pipeline latency and encode latency. The section is read-only and uses metrics already
computed by the runtime streaming path.

## Runtime Activity Status

The runtime writes a compact status file for the Home app:

```text
~/Library/Application Support/OXRSys/runtime_status.json
```

The file is updated when an OpenXR app creates or destroys an instance, when the streaming server
starts or stops, and when a headset client connects or disconnects. The Home app polls it once per
second and shows:

- state: `Idle`, `Streaming (WiFi)`, `Streaming (WiFi · AWDL)`, `Streaming (USB)`,
  `Streaming (USB Network)`, `Streaming (AVP USB)`, `Streaming (Link USB)` (`transport = "link_usb"`),
  or the active wired Link Emulation phase from `link_phase`
- device: `Quest`, `Pico`, `Simulator`, `Vision Pro`, or `Unknown`
- profile app: the OpenXR application name from `XrInstanceCreateInfo`, with the Home-launched
  app as a fallback before the runtime has written status (or while `oxrsys-link-home` owns
  `runtime_status.json` in Link `Home` mode)

The status file includes the runtime process id. If that process is no longer alive, the Home app
treats the status as idle so stale streaming state does not survive a crashed app.

Connection diagnostics are always present: `waiting_for_client` (the streaming server is running
and waiting for a headset), `last_refused_client` (address and device name of the last headset
refused while another was connected; cleared when that session ends), `last_disconnect_reason`
(why the last session ended, for example `Headset stopped responding (3 s without tracking)`),
`last_error` (the last streaming setup failure, such as an encoder initialization failure;
cleared by the next successful connect), `local_network_error` (set while discovery broadcasts
fail in a way that indicates the app lacks macOS Local Network permission), and `peer_to_peer_link`
(the opt-in `wifi_peer_to_peer` AWDL relay state: `"off"`, `"advertising"`, or
`"connected:<interface>"`, such as `"connected:awdl0"`). While an experimental wired Quest Link
session owns the USB connection attempt, the runtime also emits an optional `link_phase` string
(`"waiting_usb"`, `"handshake"`, `"ready"`, `"disco"`, `"disco_pairing"`, `"disco_connected"`,
`"disco_launching"`, `"starting"`, `"waiting_frame"`, or `"streaming"`), and reports
`transport = "link_usb"` once the Link session is active. In Link `Home` mode, `oxrsys-link-home`
owns `runtime_status.json` so launched games (`OXRSYS_LINK_HOME_CLIENT`) do not overwrite it while
transitioning.

Home also reads the optional `waiting_for_client`, `last_refused_client`, `last_disconnect_reason`,
`last_error`, and `local_network_error` keys and shows one next step below the summary: start an
OpenXR app, open OXRSys on the headset, allow Local Network access for the app, the runtime error,
or, while streaming, that a second headset was refused. Older runtimes omit these keys.

When streaming, the runtime may also include a `streaming_stats` object. It is updated at most once
per second from the existing encode telemetry callback and is omitted when the runtime returns to
idle. The fields are:

- `sample_unix_ms`
- `refresh_rate_hz`, `current_bitrate_mbps`, `max_bitrate_mbps`, `configured_bitrate_mbps`
- `render_width`, `render_height`, `encoded_width`, `encoded_height`
- `video_codec`, `encoder_preset`, `encoder_10bit_active`, `foveated_encoding_preset`,
  `foveated_encoding_requested_preset`, `foveated_encoding_status`,
  `foveated_encoding_active`, `client_foveation_preset`, `client_upscaling`,
  `client_reprojection_mode`, `abr_mode`, `abr_state`, `abr_profile`,
  `resolution_scale`, `dynamic_resolution_min_scale`, `stream_reconfigure`,
  `stream_config_sequence`, `passthrough_enabled`,
  `passthrough_supported`, `passthrough_ready`, `occlusion_mode`, `spatial_enabled`,
  `headset_audio`
- `latency_ms.server_pipeline`, `latency_ms.client_pipeline`,
  `latency_ms.client_receive_to_submit`, `latency_ms.client_decode`,
  `latency_ms.client_compositor`, `latency_ms.prediction_horizon`,
  `latency_ms.displayed_frame_age`
- `encode_ms.queue_avg`, `encode_ms.queue_p95`, `encode_ms.gpu_avg`, `encode_ms.gpu_p95`,
  `encode_ms.submit_avg`, `encode_ms.submit_p95`, `encode_ms.callback_avg`,
  `encode_ms.callback_p95`, `encode_ms.total_avg`, `encode_ms.total_p95`
- `counters.encoded_frames_total`, `counters.encoder_dropped_frames_total`,
  `counters.replaced_frames_delta`, `counters.keyframe_requests_delta`,
  `counters.pending_depth_max`, `counters.video_send_queue_depth_max`,
  `counters.video_send_dropped_frames_delta`, `counters.video_tcp_send_failures_delta`,
  `counters.video_udp_retransmitted_packets_delta`, `counters.reprojected_frames_delta`,
  `counters.stale_frame_reuses_delta`, `counters.render_pose_fallbacks_delta`

The same header area includes a Protocol picker (`OXRSys` vs experimental USB-only `Link Emulation`,
persisted as `streaming.protocol = "oxrsys"` or `"link_emulation"`) and, in `OXRSys` mode, a
headset-aware transport selector backed by the three runtime modes
(`wifi`, `usb_adb`, `usb_ncm`; WiFi failover remains active in all three modes, and `usb_ncm` also
keeps `usb_adb` listeners active for fallback).

Selecting `Link Emulation` switches the runtime to wired Quest Link over USB (XRSP) using the
headset's built-in Quest Link client rather than the OXRSys headset app. Home hides OXRSys
Wi-Fi/USB-ADB/USB-Net transport controls, Mac IPv4 addresses, and ADB host tools while Link
Emulation is active, and keeps those OXRSys preferences intact when switching back. USB video has
been verified on Quest 1 only, and passthrough is unavailable in Link Emulation. In the `Settings`
tab under `Link Emulation`, choose between two session modes (stored in Home `UserDefaults`):

- `Direct` (default): each launched OpenXR app opens and owns its own USB Link session; closing the
  app ends the session.
- `Home`: launches the bundled `oxrsys-link-home` waiting-room binary (beside the selected runtime
  dylib) to keep one USB Link session open across apps, with `Start Link Home` / `Stop Link Home`
  controls in Home. Only one Link app can run at a time, and launching in `Terminal` uses `Direct`
  mode (stop Link Home first).

In `OXRSys` mode, selecting WiFi writes `streaming.transport = "wifi"`
and shows whether the Mac WiFi interface is powered on. For Apple Vision Pro, Home also exposes
`AVP USB` for Developer Strap USB-Ethernet links (`avp_usb` in runtime status) while keeping
`streaming.transport = "wifi"`. Selecting USB immediately persists `streaming.transport = "usb_adb"`
(applying the active headset/transport profile), then checks the selected or single authorized Quest
device and automatically configures missing reverse mappings on `9944`, `9945`, `9946`, and `9948`.
If multiple authorized devices are visible, Home asks the user to pick one before configuring reverse
mappings. If setup fails or no headset is attached, `usb_adb` stays persisted with WiFi failover
active in the runtime and USB readiness polling/retry available. On startup, Home
performs automatic reverse setup when the persisted transport is `usb_adb` (and passive USB
auto-detection can also switch and configure an attached matching headset unless manually
overridden). After a cable replug, headset reboot, or ADB server restart removes the mappings while
`usb_adb` is active, the readiness poll restores them for the selected authorized device without
alerts, retrying with a backoff from 2 to 30 seconds.

Selecting USB Net immediately persists `streaming.transport = "usb_ncm"` (applying the active
headset/transport profile), then sets up the USB network link for the selected or single authorized
device: it switches the headset to its CDC-NCM USB mode over ADB, waits up to two minutes for the
macOS accessory prompt, configures the Mac service for the headset interface as `192.168.42.1/24`
without a router, sets the headset to `192.168.42.2/24` without a gateway, and checks that the
headset can ping the Mac over `usb0` and that the Mac's primary route did not change. The ping runs
on the headset over ADB, so Home itself sends no local network traffic and needs no macOS Local
Network permission. If USB Net setup fails and a usable ADB device is present for the active headset,
Home automatically falls back to `usb_adb` (persisting `streaming.transport = "usb_adb"` and
configuring ADB reverse); otherwise `usb_ncm` stays persisted with WiFi failover active. Home repeats
USB Net setup on startup when `usb_ncm` is persisted, and while persisted the readiness poll also
repeats the setup when
the selected authorized headset comes back in its default USB mode after a replug or reboot,
retrying with a backoff from 10 to 120 seconds; `Restore USB Mode` pauses this until USB Net is
selected or configured again. Readiness is refreshed from the IORegistry and the interface address. `Restore USB Mode` in the ADB section switches the headset back to its default USB mode.
See [Quest](quest.md#usb-network-transport) for the client side.

The Settings ADB section stores an ADB mode and optional custom `adb` executable path in SwiftUI Home
`UserDefaults`. `Internal` mode first claims the headset's USB ADB interface directly and performs ADB
authentication with a Home-managed host key, so it lists devices without Android Studio, the Android
SDK, Homebrew, or an `adb` executable; the first connection asks the headset to allow the
`OXRSys@<host>` key. If the native USB path is unavailable, Home falls back to a running local ADB
server on `127.0.0.1:5037`, then to SDK, Homebrew, and `PATH` executable candidates. Reverse mappings
always use the ADB server or the external `adb`: adbd drops them when their host connection closes,
and Home does not keep a native connection open to relay the headset's connections. `Custom` mode tries only the configured executable path; `Auto Detect` pre-fills that
path from the detected external `adb` executable when one is available. If the selected custom path
is empty or invalid, Home reports that path and does not silently fall back to Internal mode.

## Runtime Registration

Runtime registration mirrors `scripts/oxrsys_runtime_default.sh`:

- On first launch, if the selected OXRSys runtime is not the active runtime, Home opens Settings and
  shows a registration prompt.
- Packaged builds prefer the sibling `runtime/oxrsys-runtime.json` next to `OXRSys Home.app`, then
  fall back to the local development `build/runtime/oxrsys-runtime.json`.
- `Enable OpenXR Registration` points `~/.config/openxr/1/active_runtime.json` to the selected JSON
- `Update OpenXR Registration` replaces an existing active runtime file or symlink
- it writes `~/Library/LaunchAgents/net.demonixis.oxrsys.runtime-env.plist`
- it refreshes `XR_RUNTIME_JSON` in the current GUI session through `launchctl`
- `Disable OpenXR Registration` removes the active runtime link and LaunchAgent

## Streaming Config

The structured editor covers the current runtime keys (with per-headset and per-transport profiles
persisted in Home for the 8 headset render-device presets — `quest1`, `quest2`, `quest3`, `quest3s`,
`quest_pro`, `pico4`, `avp`, and `custom`):

- `general.runtime_enabled`
- `streaming.protocol`
- `streaming.bitrate_mbps`
- `streaming.resolution_scale`
- `streaming.dynamic_resolution_min_scale`
- `streaming.render_device`
- `streaming.custom_render_width`, `streaming.custom_render_height`
- `streaming.refresh_rate_hz`
- `streaming.keyframe_interval_sec`
- `streaming.video_codec`
- `streaming.encoder_preset`
- `streaming.encoder_10bit`
- `streaming.pacing_thread`
- `streaming.send_pacing_ms`, `streaming.send_pacing_keyframe_ms`
- `streaming.transport`
- `streaming.foveated_encoding_preset`
- `streaming.client_foveation_preset`
- `streaming.client_upscaling`
- `streaming.client_sharpening`
- `streaming.client_reprojection`
- `streaming.abr_mode`
- `streaming.stage_height_offset_m`
- `streaming.passthrough_enabled`
- `streaming.app_alpha_blend_passthrough`
- `streaming.occlusion_mode`
- `streaming.headset_audio`
- `spatial.enabled`
- `spatial.anchors`
- `spatial.scene`
- `spatial.persistence`
- `logging.file_logging`
- `logging.quest_logcat`

`streaming.protocol` selects `"oxrsys"` (default) or experimental `"link_emulation"` (wired Quest
Link over USB). When `"link_emulation"` is selected, the Streaming tab limits controls to the
render preset; on supported Quest Link versions, wired USB streaming uses 72 Hz and 8-bit video up
to 32 Mbps with automatic encode sizing.

The bitrate control accepts the shared runtime range, `1` to `200` Mbps.
`configured_bitrate_mbps` reports the Home/server value, while `max_bitrate_mbps`
reports the effective ceiling after a headset client cap. The Apple simulator
clients do not add their own bitrate ceiling, so those values should match when
the simulators connect.

The video codec control writes `h265`, `h264`, or `auto`. H.265 remains the default and legacy
clients that do not advertise codec capabilities are treated as H.265-only. H.264 is selected only
for clients that explicitly advertise H.264 support.

The `encoder_10bit` control requests HEVC Main10 and takes effect only for an H.265 stream to a
client that advertises 10-bit decode support. H.264 remains 8-bit.

Three advanced keys are edited in `oxrsys-runtime.toml` directly (not exposed as Home UI controls;
Home preserves them when saving edits):

- `streaming.encoder_helper` (default `"auto"`) chooses where VideoToolbox encodes. `auto` uses the
  native `arm64` encoder helper only when the runtime's own process has no hardware encoder for the
  negotiated codec, which is the case for H.265 in an `x86_64` runtime under Rosetta. `"true"` and
  `"false"` force the helper on or off; any other value is treated as `auto`.
- `streaming.encoder_helper_path` (default empty) overrides where the helper binary is found. Empty
  means `oxrsys-encoder-helper` next to the runtime dylib. The `OXRSYS_ENCODER_HELPER_PATH`
  environment variable takes precedence over both.
- `streaming.wifi_peer_to_peer` (default `false`) enables the opt-in WiFi peer-to-peer (AWDL)
  Bonjour `_oxrsys-p2p._udp` relay when `streaming.transport = "wifi"`. Runtime status publishes its
  state in `peer_to_peer_link` (`"off"`, `"advertising"`, or `"connected:<interface>"`).

See [Architecture](../architecture.md#encode-path) for the encode-path decision and fallback.

The refresh control writes one of `60`, `72`, `80`, `90`, or `120` Hz. The
runtime announces that value, and Quest clients request it through
`XR_FB_display_refresh_rate` before reporting the active display rate back.

Simulator FOV is configured in the simulator window/settings sheet. Home does
not write `streaming.fov_degrees`; the runtime only keeps that key as a legacy
fallback for clients that do not send `TrackingPacket.eyeFov`.

`foveated_encoding_preset` controls the server-side ALVR-style AADT video
compression path on supported server/client combinations. Runtime status keeps
the requested preset separately from the active preset and reports
`inactive_resolution_scale` when foveated encoding was requested but cannot be
announced coherently because `resolution_scale < 1`.

The Headset Client section owns client-side headset options. `client_foveation_preset = "auto"`
does not send an `XR_FB_foveation` override to the headset client; `off`, `light`, `medium`,
and `high` explicitly override the Quest/PICO viewer swapchains. This is separate from
foveated encoding and does not change the desktop OpenXR application's rendering work.
`client_upscaling` enables the Quest shader upscaling path. `headset_audio` is reserved in
config and protocol, but the runtime does not advertise audio as active until a real
capture/playback path is attached.

`client_reprojection` controls short missing-frame smoothing on the Quest client. The default
`pose` reuses a recent decoded texture with the matched server render pose; `pose_warp` additionally
allows a small GLES image-space orientation correction when safety checks pass. `off` disables the
stale-frame reprojection path.

`abr_mode` controls server-side adaptive bitrate. `bitrate` adjusts bitrate using latency, displayed
frame age, drops, keyframe requests, and reprojection pressure. `full` can also reconfigure the
encoded stream resolution when the headset client advertises live stream reconfiguration and the
active transport is reliable USB TCP. WiFi clients remain bitrate-only for live changes in this
version (`bitrate_only`). On reliable USB TCP, `full` uses `resolution_scale`, `reduced` uses the
midpoint `0.5 * (resolution_scale + dynamic_resolution_min_scale)`, and `minimum` uses
`dynamic_resolution_min_scale`.

Home exposes a single unified **Passthrough** checkbox for supported Quest profiles (enabled by
default on Quest 2, Quest Pro, Quest 3, Quest 3S, and Custom; disabled in Quest 1 profiles and
unavailable in Link Emulation). Toggling it sets both `passthrough_enabled` and
`app_alpha_blend_passthrough` together (and Home synchronizes legacy split configs on load), so
compatible MR apps can use `XR_ENVIRONMENT_BLEND_MODE_ALPHA_BLEND` or source-alpha projection
streaming out of the box while normal VR apps still keep dark pixels opaque. Both keys default to
`true` in the runtime configuration (`app_alpha_blend_passthrough` is retained for config
compatibility). The runtime snapshots blend-mode support when an OpenXR instance is created, so
changing Passthrough requires restarting the OpenXR app to change advertised alpha-blend modes.
`passthrough_supported` remains the connected headset capability reported by the Android client
after querying its local OpenXR runtime, and `passthrough_ready` is true only when
`passthrough_enabled` and `passthrough_supported` are both true.
`occlusion_mode` selects the intended occlusion source (`off`, `scene_mesh`, or
`environment_depth`); occlusion remains disabled when there is no coherent app or headset depth
source. The `[spatial]` toggles gate reserved spatial entity, anchor, scene, and persistence paths;
these remain reserved until a real backend is attached.

Changes in the Streaming tab are saved automatically after a short debounce. `Reload From Disk`
discards unsaved UI edits and reparses the TOML. `Reset Profile` (in the Headset Profile card) resets
only the active headset and transport profile to its built-in preset and writes the file immediately.
`Reveal Config` opens the TOML location, and `Reveal Runtime Logs` opens
`~/Library/Application Support/OXRSys/`, which contains `oxrsys-runtime.log`,
`oxrsys-headset.log`, and `runtime_status.json` when those files exist.

The runtime reloads config file changes opportunistically:

- `runtime_enabled` and `streaming.protocol` are applied to subsequent `xrCreateInstance` calls
  (switching between `oxrsys` and `link_emulation` requires restarting the OpenXR app)
- `keyframe_interval_sec` is picked up by the encode loop without restarting the process
- `quest_logcat` can start or stop adb capture after the autosaved config is written; the runtime
  clears headset logcat best-effort with a timeout before capture and continues if that clear fails
- `foveated_encoding_preset` applies at the next OpenXR session, or with a live `abr_mode = "full"`
  resolution change; a client reconnect keeps the preset the stream started with
- `bitrate_mbps`, `resolution_scale`, `dynamic_resolution_min_scale`, `refresh_rate_hz`, `encoder_preset`, `transport`, `wifi_peer_to_peer`,
  `client_foveation_preset`, `client_upscaling`, `client_sharpening`,
  `client_reprojection`, `abr_mode`, `passthrough_enabled`,
  `app_alpha_blend_passthrough`, `occlusion_mode`, `[spatial]`, `headset_audio`, `encoder_helper`,
  and `encoder_helper_path` apply when streaming or the encoder/client connection is recreated
  (OpenXR alpha-blend mode advertisement for passthrough is snapshotted at `xrCreateInstance` and
  requires restarting the app)
- file logger sink setup still requires a restart

The Settings ADB section detects authorized ADB devices, applies reverse mappings for ports `9944`, `9945`, `9946`, and `9948`, then verifies them through the local ADB server protocol or `adb reverse --list` fallback. USB refresh/setup results are request-scoped so stale results after ADB mode, path, selected device, or transport changes are ignored. If a periodic refresh cannot read reverse mappings for the same still-authorized device, Home preserves previously verified reverse ports instead of flipping the main readiness pill to not ready. This prepares the USB TCP transport and the reserved reliable spatial channel; it is separate from Android `UsbManager` app permission prompts.
