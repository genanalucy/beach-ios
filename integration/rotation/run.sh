#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

work="$(mktemp -d)"
app="$work/RotationSmoke.app"
bundle=app.beach.tests.rotation
mkdir "$app"
trap 'rm -rf "$work"' EXIT

swiftc -parse-as-library -swift-version 5 Beach/Core/FloatingLayout.swift \
    integration/rotation/FloatingLayoutSmoke.swift -o "$work/FloatingLayoutSmoke"
"$work/FloatingLayoutSmoke"

cp Info.plist "$app/Info.plist"
plutil -replace CFBundleIdentifier -string "$bundle" "$app/Info.plist"
plutil -replace CFBundleExecutable -string RotationSmoke "$app/Info.plist"
plutil -replace CFBundleName -string RotationSmoke "$app/Info.plist"
plutil -replace CFBundleDevelopmentRegion -string en "$app/Info.plist"
plutil -replace CFBundleShortVersionString -string 1.0 "$app/Info.plist"
plutil -replace CFBundleVersion -string 1 "$app/Info.plist"
plutil -insert MinimumOSVersion -string 17.0 "$app/Info.plist"
plutil -insert UIDeviceFamily -json '[1]' "$app/Info.plist"
xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 5 \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target "$(uname -m)-apple-ios17.0-simulator" \
    Beach/PlayerOrientation.swift Beach/MPVSurface.swift Beach/Core/*.swift Beach/DiscoverDock.swift \
    Beach/VideoLoopback.swift integration/rotation/LoopbackSmoke.swift \
    Beach/ScrubFrames.swift Beach/PlayerTimeline.swift integration/rotation/FrameSmoke.swift \
    integration/rotation/RotationSmoke.swift -o "$app/RotationSmoke"
cp integration/rotation/FrameFixture.mp4 "$app/"
codesign --force --sign - "$app"

device="$(xcrun simctl list devices available --json | jq -er '
    [.devices | to_entries[] | select(.key | contains(".iOS-"))
     | (.key | split(".iOS-")[1] | split("-") | map(tonumber)) as $version
     | select($version[0] >= 17)
     | .value[] | select(.name | startswith("iPhone")) | {version: $version, udid}]
    | sort_by(.version) | last | .udid')"
echo "Testing MPV surface, rotation, filter panel, video loopback and scrub frames on iPhone simulator $device"
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
report="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents/rotation.txt"
rm -f "$report"
xcrun simctl launch --terminate-running-process "$device" "$bundle"
for attempt in {1..180}; do
    if [[ -f "$report" ]] && grep -Eq '^(PASS|FAIL)' "$report"; then
        cat "$report"
        grep -qx PASS "$report"
        packages="$(dirname "$report")/Feedback"
        for kind in Basic Full; do
            archive="$packages/Beach-$kind.zip"
            unzip -tq "$archive"
            text_file="$(unzip -Z1 "$archive" | grep -E '(^|/)Feedback\.txt$')"
            [[ "$(unzip -p "$archive" "$text_file")" == "$kind feedback" ]]
            if unzip -Z1 "$archive" | grep -q 'private-name'; then exit 1; fi
        done
        unzip -Z1 "$packages/Beach-Full.zip" | grep -E '(^|/)Attachment-1\.png$'
        exit 0
    fi
    sleep 1
done
echo "Simulator smoke test timed out" >&2
if [[ -f "$report" ]]; then cat "$report"; fi
exit 1
