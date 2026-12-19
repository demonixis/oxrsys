#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# Run on macOS after building the Android client. Only Khronos headers are needed.
set -eu
cd "$(dirname "$0")/.."
ndk=${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to the installed Android NDK}
cpp=clients/android-vr/app/src/main/cpp
xr=${OPENXR_SOURCE_DIR:-}
if [[ -z "$xr" ]]; then
    linear=$(find clients/android-vr/app/.cxx -path '*/openxr-src/src/common/xr_linear.h' -print -quit)
    xr=${linear%/src/common/xr_linear.h}
fi
if [[ ! -f "$xr/src/common/xr_linear.h" ]]; then
    echo 'Build the Android app first or set OPENXR_SOURCE_DIR to the OpenXR SDK source.' >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Keep the NDK's libc headers off the macOS search path.
for dir in EGL GLES3 KHR; do
    ln -s "$ndk"/toolchains/llvm/prebuilt/darwin-*/sysroot/usr/include/"$dir" "$work/$dir"
done
clang++ -std=c++20 -DXR_USE_GRAPHICS_API_OPENGL_ES \
    -I"$work" -I"$xr/include" -I"$xr/src/common" -I"$cpp" \
    tests/TestQuestHud.cpp "$cpp/QuestHudLayer.cpp" "$cpp/QuestHudStream.cpp" \
    -lz -o "$work/TestQuestHud"
"$work/TestQuestHud"
