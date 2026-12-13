#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Report which restricted visionOS entitlements this signing team has been granted.
#
# Needs no device and no deployment. Xcode negotiates a provisioning profile with Apple at
# signing time, so a signed build is itself the status check: it fails naming the capability
# when the entitlement is not granted, and the key appears in the issued profile when it is.
# That is ground truth from Apple's provisioning service rather than an approval email that
# can be delayed or land in spam.
#
# Usage:  scripts/check_visionos_entitlements.sh [entitlement-key ...]
# With no arguments, checks the entitlements this project cares about.

set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
XCODEPROJ="${PROJECT_DIR}/clients/visionos/OXRSys visionOS.xcodeproj"
SCHEME="OXRSys visionOS"

DEFAULT_KEYS=(
    com.apple.developer.low-latency-streaming
    com.apple.developer.foveated-streaming-session
    com.apple.developer.foveated-streaming-provider
)
KEYS=("$@")
[ ${#KEYS[@]} -eq 0 ] && KEYS=("${DEFAULT_KEYS[@]}")

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

printf '%-52s %s\n' "ENTITLEMENT" "STATUS"
printf '%-52s %s\n' "----------------------------------------------------" "------"

status=0
for key in "${KEYS[@]}"; do
    # One key per build: a single ungranted entitlement fails the whole build, which would
    # otherwise mask the state of every other key in the same file.
    ent="${WORK}/${key}.entitlements"
    cat > "$ent" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>${key}</key>
	<true/>
</dict>
</plist>
PLIST

    log="${WORK}/${key}.log"
    if xcodebuild -project "$XCODEPROJ" -scheme "$SCHEME" \
        -destination 'generic/platform=visionOS' \
        -derivedDataPath "${WORK}/dd" \
        CODE_SIGN_ENTITLEMENTS="$ent" \
        -allowProvisioningUpdates build >"$log" 2>&1
    then
        printf '%-52s %s\n' "$key" "GRANTED"
    elif grep -q "requires approval from Apple" "$log"; then
        printf '%-52s %s\n' "$key" "NOT GRANTED (awaiting Apple approval)"
        status=1
    else
        printf '%-52s %s\n' "$key" "BUILD FAILED (unrelated; see below)"
        grep -m3 "error:" "$log" | sed 's/^/    /'
        status=2
    fi
done

exit $status
