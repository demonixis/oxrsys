# Scripts

## macOS Package Builder

`macos_build_package.sh` builds the macOS runtime and SwiftUI Home app, verifies their architecture
slices, and assembles a relocatable directory at `build/OXRSys-macOS/` by default:

```text
OXRSys Home.app
runtime/liboxrsys-runtime.dylib
runtime/oxrsys-encoder-helper
runtime/oxrsys-link-home
runtime/QuestBridge-LICENSE
runtime/QuestBridge-NOTICE
runtime/oxrsys-runtime.json
runtime/oxrsys-runtime.toml
```

The package manifest is rewritten to use `./liboxrsys-runtime.dylib`. `oxrsys-link-home` is the
persistent USB waiting-room executable for experimental wired Quest Link emulation, shipped next to
`liboxrsys-runtime.dylib` alongside the Apache-2.0 `QuestBridge-LICENSE` and `QuestBridge-NOTICE`
files.

`oxrsys-encoder-helper` is the native-arm64 hardware video encoder helper (see
`runtime/encoder_helper/README.md`). It is built by the `oxrsys_runtime` target and is **always
arm64**, whatever `--architectures` selects: it exists so an x86_64 runtime running under Rosetta
can still reach the hardware HEVC encoder. Both scripts refuse a helper that is not arm64-only.

```bash
./scripts/macos_build_package.sh
./scripts/macos_build_package.sh \
  --configuration Release \
  --architectures universal \
  --output-dir build/OXRSys-macOS-Release
```

`--architectures` accepts `native`, `arm64`, `x86_64`, or `universal`. Debug defaults to `native`;
Release defaults to `universal`. The same architecture selection is passed to CMake and Xcode, and
`liboxrsys-runtime.dylib`, `oxrsys-link-home`, and the Home executable are verified with `lipo`
before packaging (while `oxrsys-encoder-helper` must always be `arm64`-only).

Use `--skip-runtime-build` or `--skip-home-build` only when the reused output was built for the same
requested architectures. The verification still rejects missing or unexpected slices.

## Signing And Notarization

`macos_sign_notarize.sh` signs the runtime dylib, `oxrsys-encoder-helper`, and `oxrsys-link-home`
(each with hardened runtime), plus `OXRSys Home.app`, bundles `QuestBridge-LICENSE` and
`QuestBridge-NOTICE` under `runtime/`, creates a combined zip, optionally submits it through
`xcrun notarytool`, staples the accepted Home ticket, and rebuilds the archive.

Build and sign a universal Release:

```bash
./scripts/macos_sign_notarize.sh \
  --build-runtime \
  --build-home \
  --architectures universal \
  --identity "Developer ID Application: Example Team (ABCDE12345)"
```

Add notarization:

```bash
./scripts/macos_sign_notarize.sh \
  --build-runtime \
  --build-home \
  --architectures universal \
  --identity "Developer ID Application: Example Team (ABCDE12345)" \
  --notarize \
  --team-id ABCDE12345 \
  --apple-id developer@example.com \
  --password "xxxx-xxxx-xxxx-xxxx"
```

Never store the signing identity credentials or app-specific password in tracked files. Run either
script with `--help` for path overrides and the full option list.

## Runtime Registration

`oxrsys_runtime_default.sh` updates the current user's macOS OpenXR loader registration. OXRSys Home
is preferred for interactive selection and compatible-app launching because it can show current
runtime status and registration guidance.

## visionOS Entitlement Check

`check_visionos_entitlements.sh` checks which restricted visionOS entitlements the configured
Apple signing team has been granted by running a signed `generic/platform=visionOS` build through
`xcodebuild -allowProvisioningUpdates` for one entitlement key at a time (no physical Vision Pro
required):

```bash
./scripts/check_visionos_entitlements.sh
./scripts/check_visionos_entitlements.sh com.apple.developer.low-latency-streaming
```

With no arguments, it probes `com.apple.developer.low-latency-streaming`,
`com.apple.developer.foveated-streaming-session`, and
`com.apple.developer.foveated-streaming-provider`. Configure `DEVELOPMENT_TEAM` locally before
running it. See [`../docs/platforms/visionos.md`](../docs/platforms/visionos.md) for details.

## Unity Package

`unity/` is the `net.demonixis.oxrsys-unity` Unity Package Manager package.

- `OXRSysRuntimeAutoSelector.cs` selects the runtime for the current Unity editor process.
- `OXRSysMacOpenXRLoaderPostprocessor.cs` copies Unity's loader to the path expected by exported
  macOS Players and re-signs the modified bundle ad hoc.

Install through Unity Package Manager with:

```text
https://github.com/demonixis/OpenXR-OSX.git?path=/scripts/unity
```

For local development, choose “Add package from disk…” and select `scripts/unity/package.json`.
See [`unity/README.md`](unity/README.md) for manifest examples and release pinning.
