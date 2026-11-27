#!/bin/bash
# Run native UI scenarios and export screenshot attachments with their manifest.
set -euo pipefail
cd "$(dirname "$0")/.."

runtime=$(xcrun simctl list runtimes available -j | python3 -c '
import json,sys
runtimes = json.load(sys.stdin)["runtimes"]
versions = [r for r in runtimes if r["identifier"].split(".")[-1].startswith("iOS-18-")]
if not versions: raise SystemExit("No available iOS 18 simulator runtime")
print(max(versions, key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"])
')

device=""
if [[ "${UX_SMALL_PHONE:-0}" == 1 ]]; then
    models=(iPhone-SE-3rd-generation iPhone-SE-2nd-generation)
else
    models=(iPhone-XS-Max iPhone-11-Pro-Max iPhone-16-Plus iPhone-16-Pro-Max)
fi
for model in "${models[@]}"; do
    type="com.apple.CoreSimulator.SimDeviceType.$model"
    if device=$(xcrun simctl create "iLampa UX - $model" "$type" "$runtime" 2>/dev/null); then
        if xcrun simctl boot "$device" 2>/dev/null; then
            echo "Visual check device: $model ($runtime)"
            break
        fi
    fi
    device=""
done
[[ -n "$device" ]] || { echo "No requested iPhone simulator available for iOS 18" >&2; exit 1; }
trap 'xcrun simctl shutdown "$device" >/dev/null 2>&1 || true' EXIT
xcrun simctl bootstatus "$device" -b
xcrun simctl status_bar "$device" override --time "9:41" --dataNetwork wifi --wifiMode active \
    --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState discharging --batteryLevel 100

out="$PWD/build/ux-review"
bundle="$out/NativeLiteUX${UX_SMALL_PHONE:+-small}${UX_CONFIGURATION:+-$UX_CONFIGURATION}${UX_RUN_DIRECTORY:+-$UX_RUN_DIRECTORY}.xcresult"
screens="$out/screens/$model${UX_CONFIGURATION:+-$UX_CONFIGURATION}${UX_RUN_DIRECTORY:+-$UX_RUN_DIRECTORY}"
mkdir -p "$screens"
status=0
test_selection=()
if [[ -n "${UX_ONLY_TEST:-}" ]]; then
    test_selection+=("-only-testing:$UX_ONLY_TEST")
else
    test_selection+=("-skip-testing:NativeLiteUXTests/UXScreenTests/testNarrowNavigationWithLargeText"
        "-skip-testing:NativeLiteUXTests/UXScreenTests/testSettingsSurviveRelaunchWithSavedPreferences"
        "-skip-testing:NativeLiteUXTests/UXScreenTests/testSettingsSurviveRelaunchWithSavedAPIKey"
        "-skip-testing:NativeLiteUXTests/UXScreenTests/testScrollRealTitleWhileSourcesResolve"
        "-skip-testing:NativeLiteUXTests/UXScreenTests/testSeekToEndAdvancesRealEpisodeOnceAndPreservesSpeed")
fi
signing_args=(CODE_SIGNING_ALLOWED=NO)
if [[ "${UX_KEYCHAIN_TEST:-0}" == 1 ]]; then
    signing_args=(CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual)
fi
args=(-project NativeLite.xcodeproj -scheme NativeLiteUX -destination "platform=iOS Simulator,id=$device"
    -configuration "${UX_CONFIGURATION:-Debug}"
    -derivedDataPath "$PWD/build/ci-derived" -parallel-testing-enabled NO \
    ${test_selection[@]+"${test_selection[@]}"} "${signing_args[@]}")
if [[ -n "${UX_PROFILE:-}" ]]; then
    xcodebuild build-for-testing "${args[@]}"
    trace="$out/$UX_PROFILE.trace"
    xcrun xctrace record --template "$UX_PROFILE" --all-processes --time-limit 240s \
        --output "$trace" >"$out/$UX_PROFILE.log" 2>&1 &
    profiler=$!
    xcodebuild test-without-building "${args[@]}" -resultBundlePath "$bundle" || status=$?
    kill -INT "$profiler" 2>/dev/null || true
    wait "$profiler" || true
    if [[ -d "$trace" ]]; then
        xcrun xctrace export --input "$trace" --toc --output "$out/$UX_PROFILE.xml" || true
        schemas=$(python3 - "$out/$UX_PROFILE.xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

for schema in sorted({table.get("schema", "") for table in ET.parse(sys.argv[1]).iter("table")}):
    if schema in {"time-profile", "potential-hangs", "os-signpost"} or "swiftui" in schema.lower():
        print(schema)
PY
        )
        fetch_status=0
        while IFS= read -r schema; do
            [[ -n "$schema" ]] || continue
            xcrun xctrace export --input "$trace" --xpath "/trace-toc/run[@number='1']/data/table[@schema='$schema']" \
                | gzip >"$out/$UX_PROFILE-$schema.xml.gz" || fetch_status=$?
        done <<< "$schemas"
        if [[ "$fetch_status" != 0 ]]; then echo "Could not export one or more trace tables ($fetch_status)"; fi
        ditto -c -k --keepParent "$trace" "$out/$UX_PROFILE.zip"
        if [[ -e "$out/$UX_PROFILE-time-profile.xml.gz" ]]; then
            python3 - "$out/$UX_PROFILE-time-profile.xml.gz" <<'PY' || status=1
import gzip
import re
import sys

with gzip.open(sys.argv[1], "rb") as trace:
    if not any(re.search(rb'<process[^>]+fmt="NativeLite \(\d+\)"', row) for row in trace):
        raise SystemExit("The trace does not contain any NativeLite process samples")
PY
        fi
    else
        status=1
    fi
    cat "$out/$UX_PROFILE.log"
else
    xcodebuild test "${args[@]}" -resultBundlePath "$bundle" || status=$?
fi
if [[ -d "$bundle" ]]; then
    if ! xcrun xcresulttool export attachments --path "$bundle" --output-path "$screens"; then
        echo "Could not export screenshot attachments for $model" >&2
        exit 1
    fi
    python3 - "$screens" <<'PY'
import json, re, shutil, sys
from pathlib import Path

folder = Path(sys.argv[1])
manifest = folder / "manifest.json"
if manifest.exists():
    for test in json.loads(manifest.read_text()):
        for entry in test.get("attachments", []):
            source = folder / Path(entry.get("exportedFileName", "")).name
            name = entry.get("suggestedHumanReadableName", "")
            match = re.search(r"\b\d{2}-[a-z0-9-]+", name)
            if match and source.is_file() and source.suffix.lower() == ".png":
                target = folder / (match.group(0) + ".png")
                if target != source:
                    shutil.copyfile(source, target)
PY
fi
if [[ "$status" == 0 ]] && [[ -z "$(find "$screens" -iname '*.png' -print -quit)" ]]; then
    echo "UI tests completed without any exported screenshots for $model" >&2
    exit 1
fi
exit "$status"
