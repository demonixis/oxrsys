#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# Run with the Android SDK build-tools on PATH. Check the final APK, including merged features.
set -euo pipefail

if [[ $# -ne 1 || ! -f "$1" ]]; then
    echo "Expected one APK for both Quest and PICO" >&2
    exit 1
fi
apk=$1
apksigner verify "$apk"
badging=$(aapt dump badging "$apk")
files=$(unzip -Z1 "$apk")

require_entry() {
    if ! grep -Fq "$1" <<<"$2"; then
        echo "Missing APK entry: $1" >&2
        exit 1
    fi
}

require_entry "package: name='net.demonixis.oxrsys.android'" "$badging"
require_entry "launchable-activity: name='com.oculus.NativeActivity'" "$badging"
require_entry "uses-permission: name='com.oculus.permission.HAND_TRACKING'" "$badging"
require_entry "uses-feature-not-required: name='oculus.software.handtracking'" "$badging"
require_entry "uses-feature-not-required: name='com.oculus.feature.PASSTHROUGH'" "$badging"
require_entry "lib/arm64-v8a/libopenxr_loader.so" "$files"
require_entry "lib/arm64-v8a/liboxrsys_android.so" "$files"
