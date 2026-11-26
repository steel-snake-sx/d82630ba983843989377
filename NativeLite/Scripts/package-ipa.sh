#!/bin/bash
# Package the standalone Lite app for an external signer. No signing or delivery.
set -euo pipefail

cd "$(dirname "$0")/.."
build=1
if [[ $# -gt 0 && "$1" != --with-torrent ]]; then
    build=${1:-1}
    shift
fi
with_torrent=0
case "$#:${1:-}" in
    0:) ;;
    1:--with-torrent) with_torrent=1 ;;
    *) echo 'Usage: package-ipa.sh [build number] [--with-torrent]' >&2; exit 1 ;;
esac
[[ "$build" =~ ^[1-9][0-9]{0,3}$ ]] || { echo 'Expected a build number (1–9999)' >&2; exit 1; }
commit=$(git rev-parse HEAD)
inputs=(project.yml Sources Resources Scripts)
if (( with_torrent )); then inputs+=(TorrentProbe); fi
if [[ -n "$(git status --porcelain -- "${inputs[@]}")" ]]; then
    echo 'Commit changes to the Lite build inputs before packaging.' >&2
    exit 1
fi

out="$PWD/build/device"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$out" "$work/staging/Payload"

archive=(
    archive -project NativeLite.xcodeproj -scheme NativeLite
    -configuration Release -destination 'generic/platform=iOS'
    -archivePath "$work/Lite.xcarchive" -derivedDataPath "$work/DerivedData"
    ARCHS=arm64 CURRENT_PROJECT_VERSION="$build"
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=''
)
verify=(--commit "$commit" --build "$build")
app_name="iLampa-Lite"
if [[ "${ILAMPA_UX_PREVIEW:-0}" == 1 ]]; then
    app_name="iLampa-UX-v1.3"
    archive+=("INFOPLIST_KEY_CFBundleDisplayName=iLampa UX 1.3")
    verify+=(--display-name "iLampa UX 1.3")
elif [[ "${ILAMPA_SOURCE_FIXES_PREVIEW:-0}" == 1 ]]; then
    app_name="iLampa-Source-Fixes"
    archive+=("INFOPLIST_KEY_CFBundleDisplayName=iLampa Source Fixes")
    verify+=(--display-name "iLampa Source Fixes")
fi
variant=
if (( with_torrent )); then
    variant=-torrent
    bash Scripts/probe-torrent-ios.sh --prepare-app "$work/torrent"
    archive+=(
        "SWIFT_OBJC_BRIDGING_HEADER=$PWD/TorrentProbe/LocalTorrent.h"
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NATIVE_TORRENT'
        "OTHER_LDFLAGS=\$(inherited) -lc++ -framework CoreFoundation -framework SystemConfiguration \"$work/torrent/libNativeLiteTorrent.a\""
        LD_GENERATE_MAP_FILE=YES "LD_MAP_FILE_PATH=$work/\$(TARGET_NAME)-LinkMap.txt"
    )
    verify+=(--with-torrent)
fi
name="${app_name}-${build}-${commit:0:7}${variant}-unsigned.ipa"
xcodegen generate
xcodebuild "${archive[@]}"

app="$work/Lite.xcarchive/Products/Applications/NativeLite.app"
test "$(lipo -archs "$app/NativeLite")" = arm64
xcrun vtool -show-build "$app/NativeLite" | awk '$1 == "platform" && $2 == "IOS" { device = 1 } END { exit !device }'
if codesign -dv "$app" 2>/dev/null; then
    echo 'Expected an unsigned device app' >&2
    exit 1
fi
/usr/libexec/PlistBuddy -c "Add :ILAMPA_LITE_GIT_COMMIT string $commit" "$app/Info.plist"

if (( with_torrent )); then
    # The executable can be stripped. Check the live symbols in its linker
    # map, not just the presence of a flag, library file or dead-stripped code.
    # Linker symbol/debug names can contain non-UTF-8 bytes. Our checks are
    # ASCII-only, so do not let the runner locale abort the scan.
    if ! LC_ALL=C awk '
        /^# Symbols:/ { live = 1; next }
        /^# Dead Stripped Symbols:/ { live = 0 }
        live && $NF == "_lite_torrent_magnet" { magnet = 1 }
        live && $NF == "_lite_torrent_select" { select_file = 1 }
        live && $NF == "_lite_torrent_read" { read_piece = 1 }
        live && $NF ~ /^__ZN10libtorrent/ { engine = 1 }
        END {
            printf "Live torrent symbols: magnet=%d select=%d read=%d engine=%d\n", magnet, select_file, read_piece, engine
            exit !(magnet && select_file && read_piece && engine)
        }
    ' "$work/NativeLite-LinkMap.txt"; then
        echo 'Expected live torrent bridge and libtorrent symbols in the app link map' >&2
        exit 1
    fi
    ditto "$work/torrent/ThirdPartyNotices" "$app/ThirdPartyNotices"
    executable_sha=$(shasum -a 256 "$app/NativeLite" | awk '{ print $1 }')
    /usr/libexec/PlistBuddy \
        -c 'Add :ILAMPA_LITE_NATIVE_TORRENT bool true' \
        -c "Add :ILAMPA_LITE_LIBTORRENT_COMMIT string $(cat "$work/torrent/libtorrent-commit")" \
        -c "Add :ILAMPA_LITE_TORRENT_LINK_SHA256 string $executable_sha" "$app/Info.plist"
fi

ditto "$app" "$work/staging/Payload/NativeLite.app"
(cd "$work/staging" && zip -q -r -y "$work/$name" Payload)
python3 Scripts/verify-ipa.py "$work/$name" "${verify[@]}"
mv "$work/$name" "$out/$name"
(cd "$out" && shasum -a 256 "$name" | tee "$name.sha256")
