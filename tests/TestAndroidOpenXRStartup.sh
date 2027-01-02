#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# Run once per awake headset with the same sideloaded APK. No streaming host is required.
set -euo pipefail

serial=${1:?Usage: TestAndroidOpenXRStartup.sh <adb-serial> <apk>}
apk=${2:?Missing APK path}
package=net.demonixis.oxrsys.android
device=(adb -s "$serial")
installed=$("${device[@]}" shell pm path "$package" | tr -d '\r')
expected=$(shasum -a 256 "$apk" | awk '{print $1}')
actual=$("${device[@]}" shell sha256sum "${installed#package:}" | awk '{print $1}')
if [[ "$actual" != "$expected" ]]; then
    echo "The installed APK differs from $apk" >&2
    exit 1
fi

# A missed APP_CMD_RESUME can stall startup until the Android watchdog fires.
start=$SECONDS
"${device[@]}" shell am start -S -W -n "$package/com.oculus.NativeActivity"
pid=$("${device[@]}" shell pidof -s "$package" | tr -d '\r')
log=
while (( SECONDS - start < 8 )); do
    log=$("${device[@]}" logcat -d --pid="$pid" -s 'OXRSys-Android:*')
    if grep -q 'Failed to initialize OpenXR' <<<"$log"; then
        break
    fi
    if grep -q 'OpenXR instance created' <<<"$log" &&
       grep -q 'APP_CMD_RESUME' <<<"$log" &&
       grep -q 'Session READY -> started' <<<"$log" &&
       grep -q 'Eye 0 swapchain:' <<<"$log" &&
       grep -q 'Eye 1 swapchain:' <<<"$log"; then
        grep -E 'OpenXR system:|Session READY|Eye [01] swapchain:' <<<"$log"
        exit 0
    fi
    sleep 0.2
done

echo "OpenXR startup did not complete promptly on $serial" >&2
echo "$log" >&2
exit 1
