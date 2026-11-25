#!/bin/bash
# Package the standalone Lite app for an external signer. No signing or delivery.
set -euo pipefail

cd "$(dirname "$0")/.."
build=${1:-1}
[[ "$build" =~ ^[1-9][0-9]{0,3}$ ]] || { echo 'Expected a build number (1–9999)' >&2; exit 1; }
commit=$(git rev-parse HEAD)
if [[ -n "$(git status --porcelain -- project.yml Sources Scripts)" ]]; then
    echo 'Commit changes to the Lite project and sources before packaging.' >&2
    exit 1
fi

out="$PWD/build/device"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$out" "$work/staging/Payload"
name="iLampa-Lite-${build}-${commit:0:7}-unsigned.ipa"

xcodegen generate
xcodebuild archive -project NativeLite.xcodeproj -scheme NativeLite \
    -configuration Release -destination 'generic/platform=iOS' \
    -archivePath "$work/Lite.xcarchive" -derivedDataPath "$work/DerivedData" \
    ARCHS=arm64 CURRENT_PROJECT_VERSION="$build" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=''

app="$work/Lite.xcarchive/Products/Applications/NativeLite.app"
test "$(lipo -archs "$app/NativeLite")" = arm64
xcrun vtool -show-build "$app/NativeLite" | awk '$1 == "platform" && $2 == "IOS" { device = 1 } END { exit !device }'
if codesign -dv "$app" 2>/dev/null; then
    echo 'Expected an unsigned device app' >&2
    exit 1
fi
/usr/libexec/PlistBuddy -c "Add :ILAMPA_LITE_GIT_COMMIT string $commit" "$app/Info.plist"

ditto "$app" "$work/staging/Payload/NativeLite.app"
(cd "$work/staging" && zip -q -r -y "$work/$name" Payload)
python3 Scripts/verify-ipa.py "$work/$name" --commit "$commit" --build "$build"
mv "$work/$name" "$out/$name"
(cd "$out" && shasum -a 256 "$name" | tee "$name.sha256")
