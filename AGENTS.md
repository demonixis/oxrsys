# OXRSys Runtime

OXRSys is an open-source OpenXR runtime for macOS. The host runtime supports both Apple Silicon
(`arm64`) and Intel (`x86_64`), exposes Metal and Vulkan/MoltenVK graphics paths, and streams through
Apple VideoToolbox. Headset clients cover Quest 1/2/3/Pro, Pico, and Vision Pro. The shared
simulator runs on macOS and iOS; its iOS mode supports Cardboard-style stereo display and ARKit
tracking.

The desktop user interface is the native SwiftUI OXRSys Home app. AppKit may be used only in small,
platform-scoped adapters for capabilities SwiftUI does not expose directly, such as `NSOpenPanel`,
`NSWorkspace`, cursor/input handling, and `MTKView` integration.

As of November 3, 2026, the pinned non-interactive OpenXR-CTS baseline is green locally: 64 passed,
35 skipped, and 0 failed.

## Repository Rules

- Always build and verify before declaring success. Report source/build, package, launch, live
  streaming, visual, and physical-device results as separate gates.
- Keep this file and all project-owned source and documentation in English.
- Do not generate documentation unless explicitly requested. Keep any requested documentation
  changes focused on the affected workflow.
- Keep work within the requested scope. A bug fix must not include unrelated fixes; use separate,
  focused commits and pull requests so each change is easy to review.
- Do not implement anticipated needs unless explicitly requested.
- Keep completion reports short and simple unless a detailed explanation is requested.
- Product versions come only from `config/OXRSysVersion.xcconfig`.
- Project-owned source uses MPL-2.0. Preserve SPDX headers and upstream third-party licenses.
- Do not add dependencies without a clear need. C++ dependencies use CMake FetchContent; platform
  SDKs and Vulkan headers are toolchain dependencies.
- Keep commits focused. Commit messages must read naturally and must not mention Codex or contain
  `[codex]`.
- Claude, Codex, and all other AI agents must never commit or push under an agent, model, or
  provider identity. Commits must use the actual human contributor's name and email for both
  author and committer; preserve the original human authorship when applying others' commits.
  Do not add AI author or co-author trailers, signatures, or generated-by attribution.
- Before committing, verify that the configured Git identity belongs to the human contributor.
  Push only through that contributor's authorized account and credentials, never an AI or bot
  account. Do not invent an identity or change authentication to bypass this rule; if the human
  identity or authorized account is unavailable, leave the changes local and ask the contributor.

## Quality Bar

- Add or update tests whenever behavior changes. If a behavior cannot be automated, name the
  manual qualification gate explicitly.
- Preserve non-blocking frame submission and bounded latency-sensitive queues.
- Keep pull requests easy to rebase: separate mechanical moves from semantic edits and avoid broad
  formatting changes. Do not add unrelated whitespace or indentation changes to the diff.
- Prefer simple, clean, readable code and pragmatic solutions. Avoid over-engineering and
  unnecessary design patterns or abstractions.
- Avoid try/catch where practical. Prefer return values or explicit status enums, and avoid
  `Result` wrappers. Retain necessary error handling at throwing SDK and library boundaries.
- Do not rename variables unless explicitly requested.
- Do not leave dead code or empty implementation blocks.
- This is a shared project: preserve working behavior and compatibility for other contributors
  and users.
- Tests must exercise real behavior and expose failures. Do not weaken assertions, fabricate
  success, or hide known problems to make checks pass. Fix recurring problems when evidence shows
  they remain, and report unresolved failures honestly.
- Advertise a feature as available only when its implementation and required runtime support are
  present. Keep scaffolding and unsupported paths clearly unavailable.
- Preserve bundle identifiers, Xcode schemes, protocol layouts, runtime configuration keys, and
  user preferences unless the change explicitly migrates them.
- Keep `README.md` short. Detailed build, platform, protocol, simulator, and test guidance belongs
  in `docs/`; release notes belong in `CHANGES.md`.
- Pending release dates remain `TBD` until the release owner assigns a date. Do not rewrite released
  history when changing current support.

## Core Runtime Contracts

- The host runtime is macOS-only and must configure successfully for both `arm64` and `x86_64`.
  Release packages are universal unless explicitly requested otherwise.
- The runtime advertises only `XR_KHR_metal_enable`, `XR_KHR_vulkan_enable`, and
  `XR_KHR_vulkan_enable2` as graphics bindings. There is no host OpenGL or Direct3D path.
- The runtime must not link or load a Vulkan loader. Resolve Vulkan functions through the
  application-provided dispatch path. Vulkan v1 may fall back only to an already-loaded process
  `vkGetInstanceProcAddr` through `dlsym(RTLD_DEFAULT, ...)`.
- `Session::EndFrame()` must remain non-blocking.
- Session-state transitions driven by frame submission and by `xrRequestExitSession` share one
  short-held mutex. An exit request moves a running session straight to `STOPPING`, whether or not
  it ran a frame loop.
- Encoded-frame dispatch is bounded and latest-frame-oriented. Replacing a pending frame must
  release its `FrameSource` resources; backpressure must never run in VideoToolbox callbacks or
  `Session::EndFrame()`.
- Metal streaming snapshots dynamic swapchain images on the application-provided command queue,
  uses GPU-side shared-event synchronization, and drops a streaming frame when no staging slot can
  be reused safely.
- Metal swapchains accept `XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT`; applications such as Blender blit
  their rendered view into the runtime-owned texture before releasing it.
- Vulkan swapchains accept `XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT` and create those images with
  `VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT`; Godot renders through an sRGB view of UNORM images.
- Vulkan swapchains accept `XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT` and create those images with
  `VK_IMAGE_USAGE_TRANSFER_DST_BIT`; OpenComposite copies each texture an OpenVR game submits into them.
- Metal swapchains accept `XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT` and create those textures with
  `MTLTextureUsagePixelFormatView`; Godot's Metal driver renders through an sRGB/UNORM view of
  the swapchain texture.
- The WiFi control thread admits one client at a time: a `ClientConnect` from a second address
  while a client is connected is refused (logged at most every 5 s per address); the connected
  address may always reconnect. `ClientAdmission.h` holds the pure decision and its tests.
- Vulkan streaming snapshots released color images with application-dispatched Vulkan functions
  into bounded exportable images. Queue submission is non-blocking; fence waits belong to the
  encoder worker. Missing export support, exhausted slots, or wait failures drop the streaming frame
  instead of falling back to a live image or CPU readback.
- VideoToolbox is the only host encoder. Its stream is BT.709 SDR limited-range YCbCr; encoder
  metadata and client conversion must use the exact matching 8-bit and 10-bit code ranges.
- Every VideoToolbox session, in-process or in the helper, applies
  `runtime/encoder_helper/EncoderSessionColor.h`. VideoToolbox has no range property and its
  software HEVC encoder signals full range for BGRA, so a software in-process session encodes a
  BT.709 video-range 4:2:0 conversion of the compose surface, never BGRA.
- VideoToolbox runs either in-process or in the native `arm64` `oxrsys-encoder-helper`.
  `encoder_helper = "auto"` uses the helper only when a VideoToolbox query in the runtime's own
  process finds no hardware encoder for the negotiated codec; never infer it from the process
  architecture. Native `arm64`, H.264 under Rosetta, and AV1 stay in-process; `"true"` and
  `"false"` force a path for debugging.
- The helper encodes exactly the negotiated codec and profile from the runtime's compose
  IOSurfaces, shared once as Mach send rights; pixels never cross the process boundary. Control,
  frame, and result messages use one inherited Unix stream socket with the versioned framing in
  `runtime/encoder_helper/EncoderHelperIpc.h`; both peers reject a foreign protocol version. Do not
  set the child's bootstrap port through `posix_spawnattr_setspecialport_np`.
- Helper submission runs on the Metal completion path, never in `Session::EndFrame()`, and helper
  frames in flight are bounded by the encoder slots. Any helper failure, including death
  mid-stream, falls back to the in-process session and reclaims every in-flight frame's slot and
  drain lease. Helper sockets use `SO_NOSIGPIPE` and `MSG_NOSIGNAL`; the runtime must not install a
  process-wide `SIGPIPE` handler in the host application.
- The runtime's sockets and both ends of the encoder helper's control socket and stderr pipe are
  close-on-exec from creation: the runtime runs inside the host application, and a process the host
  starts must not inherit them. The helper receives its ends only through its spawn file actions.
- The helper is always `arm64`. Every package, universal and `x86_64` included, ships it at
  `runtime/oxrsys-encoder-helper` beside the runtime dylib, and packaging rejects any other slice
  set.
- The VideoToolbox decoder path is latency-first: enable but do not require hardware decode, set
  real-time decode, never combine it with maximize-power-efficiency, and scan NAL units in place.
- Codec negotiation is conservative. `supportedCodecs = 0` means a legacy H.265-only client. H.265
  remains preferred; H.264 is selected only for clients that advertise it; encoder initialization
  retries the next compatible codec.
- Ten-bit streaming is HEVC Main10 only and requires both server configuration and
  `CLIENT_CAPABILITY_TEN_BIT_ENCODING`. H.264 and legacy clients remain 8-bit.
- `ServerAnnounce.clientSharpeningPercent` remains a 0-100 field in the existing reserved protocol
  slot. Keep its C++ and Swift layouts synchronized.
- The visionOS foveated-stream inverse warp must remain the exact inverse of the encoder
  `compress_axis` transform. Numerically revalidate fp32 round trips whenever either side changes.
- The visionOS compositor loop must wait for a reusable GPU slot before acquiring a frame, use
  bounded millisecond-scale waits, and complete every queried drawable's submission lifecycle even
  when ARKit has not produced a device anchor yet.

## Streaming And Headset Contracts

- `DiscoveryRequest` remains the append-only one-byte message type `0x04`. A runtime in the
  broadcasting state may answer it on UDP `9946` with a real `ServerAnnounce` sent to the request
  source; the request must not fabricate announce fields, select a codec, or change connection
  state. Broadcast discovery and older clients remain unchanged.
- `streaming.transport` supports `wifi`, `usb_adb`, and `usb_ncm` (no `auto`; unknown values fall
  back to `wifi`). Wi-Fi stays enabled in all three modes for failover, `usb_adb` and `usb_ncm`
  enable USB ADB TCP listeners, and a Vision Pro on a wired USB-Ethernet subnet reports as
  `avp_usb`.
- Opt-in Wi-Fi peer-to-peer (AWDL) streaming (`streaming.wifi_peer_to_peer` with
  `transport = "wifi"`) advertises Bonjour `_oxrsys-p2p._udp`, relays 1-byte channel-tagged
  datagrams (`PeerToPeerFraming.h`) over `127.0.0.1` using close-on-exec sockets, reports state in
  `runtime_status.json` `peer_to_peer_link` (`"off"`, `"advertising"`, or
  `"connected:<interface>"`), and falls back cleanly to LAN when unavailable.
- Quest USB uses reconnecting ADB reverse TCP on ports `9944`, `9945`, `9946`, and reserved reliable
  spatial port `9948`. ADB reverse does not require an Android `UsbManager` permission dialog.
- The Quest USB network transport (`usb_ncm`) is the WiFi UDP path over a CDC-NCM link with fixed
  addresses: Mac `192.168.42.1/24` without a router, headset `192.168.42.2/24` without a gateway.
  Neither side's default route may change, so the client binds every socket of that session to the
  cable's Ethernet network.
- Home first tries its native USB ADB backend, then the ADB host protocol on `127.0.0.1:5037`, then
  the configured external `adb` fallback. Reverse setup skips the native backend, because adbd drops
  reverse mappings when their host connection closes. USB readiness and reverse setup stay
  asynchronous, request-scoped, bounded, and reject stale results after the mode, path, device serial, or transport changes.
- Quest TCP sends are bounded. Failed video sends clear stale dispatch state without blocking the
  encoder, callback, or OpenXR frame path.
- The render-device preset fixes the OpenXR application swapchain size before a client connects.
  `resolution_scale` and ABR dynamic resolution change encode size only, never application
  swapchain dimensions.
- ABR lowers bitrate quickly under latency, loss, old-frame, drop, or reprojection pressure and
  recovers slowly with hysteresis. Live resolution changes remain limited to reliable USB control.
- Headset clients match `VIDEO_FLAG_RENDER_POSE` metadata to decoded frames before projection.
  Reprojection uses exact matches first, permits only recent monotone fallbacks, and disables image
  warp for strong translation, missing poses, or recovery. A stale visionOS frame keeps only a
  rotation-only warp against its own exact render pose and is dimmed, never shown head-locked.
- Server foveated encoding is an asynchronous Metal compute transform into a private scratch
  texture. It fails closed if geometry is incoherent and is sent only to clients advertising
  `CLIENT_CAPABILITY_FOVEATED_ENCODING`.
- UDP FEC uses the existing 24-byte video-header padding to carry the final packet size; clients use
  it only when recovering the final data packet in a group.
- Streaming controller poses are valid only with the matching left/right controller-active flag.
  Missing flags must not overwrite the last valid runtime pose.
- The action system remains profile-aware and must not globally force `KHR simple_controller`.
- Quest hand tracking retains the Android permission and optional hand-tracking feature. Quest
  passthrough retains the optional passthrough feature and advertises capability only after runtime
  support and object creation are confirmed.
- Keep `passthrough_enabled`, `passthrough_supported`, and `passthrough_ready` distinct. Passthrough
  and OpenXR alpha-blend advertisement (`passthrough_enabled` and `app_alpha_blend_passthrough`)
  default to enabled and are controlled by one unified Passthrough checkbox in Home (disabled in
  Quest 1 profiles; blend-mode advertisement remains restart-bound). Ordinary dark pixels are never
  transparent by default.
- Headset audio remains protocol/config scaffolding. Do not advertise the server audio feature
  until capture and playback are implemented.
- `xrLocateSpacesKHR` remains accepted as the alias of OpenXR 1.1 `xrLocateSpaces`.
- Reference spaces currently enumerate `VIEW`, `LOCAL`, `LOCAL_FLOOR`, and `STAGE`.

## Runtime Files And Registration

- Configuration: `~/Library/Application Support/OXRSys/oxrsys-runtime.toml`
- Runtime status: `~/Library/Application Support/OXRSys/runtime_status.json`
- Generated manifest: `build/runtime/oxrsys-runtime.json`
- User loader registration: `~/.config/openxr/1/active_runtime.json`

The loader registration location is the convention used by the macOS OpenXR loader. It is not a
second supported host-platform configuration path.

## Project Layout

```text
oxrsys_runtime/
├── CMakeLists.txt
├── CMakePresets.json
├── CHANGES.md
├── config/OXRSysVersion.xcconfig
├── runtime/
├── clients/
│   ├── OXRSys Clients.xcworkspace/
│   ├── home/
│   ├── simulator/
│   ├── visionos/
│   ├── android-vr/
│   └── shared/
│       ├── OXRSysStreaming/
│       └── OXRSysSimulator/
├── common/
├── scripts/
├── tests/
└── docs/
```

Keep all user-facing screens in SwiftUI. Place direct AppKit/UIKit imports only in clearly named
platform adapters or rendering bridges.

## Verification Commands

Runtime, native architecture:

```bash
cmake --preset default
cmake --build build
ctest --test-dir build --output-on-failure
```

Explicit host architectures:

```bash
cmake --preset macos-arm64
cmake --build build/macos-arm64
ctest --test-dir build/macos-arm64 --output-on-failure

cmake --preset macos-x64
cmake --build build/macos-x64
ctest --test-dir build/macos-x64 --output-on-failure
```

Swift packages and Home tests:

```bash
swift test --package-path clients/shared/OXRSysStreaming
swift build --package-path clients/shared/OXRSysSimulator
xcodebuild -project "clients/home/OXRSys Home.xcodeproj" \
  -scheme "OXRSys Home" -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
```

Apple apps:

```bash
xcodebuild -project "clients/home/OXRSys Home.xcodeproj" \
  -scheme "OXRSys Home" -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build

xcodebuild -project "clients/simulator/OXRSys Simulator.xcodeproj" \
  -scheme "OXRSys Simulator" -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build

xcodebuild -project "clients/simulator/OXRSys Simulator.xcodeproj" \
  -scheme "OXRSys Simulator" -configuration Debug \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build

xcodebuild -project "clients/visionos/OXRSys visionOS.xcodeproj" \
  -scheme "OXRSys visionOS" -configuration Debug \
  -destination 'generic/platform=visionOS Simulator' CODE_SIGNING_ALLOWED=NO build

xcodebuild -project "clients/visionos/OXRSys visionOS.xcodeproj" \
  -scheme "OXRSys visionOS" -configuration Debug \
  -destination 'generic/platform=visionOS' CODE_SIGNING_ALLOWED=NO build
```

Android client and universal package:

```bash
(cd clients/android-vr && ./gradlew assembleDebug assembleRelease)
./scripts/macos_build_package.sh --configuration Release --architectures universal
```

The Android CI baseline uses Java 17, SDK platform 35, CMake 3.22.1, and NDK 28.2.13676358.

Optional CTS lane:

```bash
xcodebuild -downloadComponent MetalToolchain
cmake -B build_cts -G Ninja -DCMAKE_BUILD_TYPE=Debug -DOXRSYS_ENABLE_CTS=ON
cmake --build build_cts --target openxr_cts_run
```

For release qualification, replay Metal and MoltenVK streaming on both a real Apple Silicon Mac and
a real Intel Mac, then validate the affected Quest/Pico, Vision Pro, and iPhone hardware paths.
