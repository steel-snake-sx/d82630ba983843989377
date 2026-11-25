#!/bin/bash
# Compile the device probe and optionally prepare app inputs, or run a private host fixture.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-}
case "$#:$mode" in
    0:|1:--with-app|1:--peer-fixture) ;;
    2:--prepare-app) [[ -n "$2" ]] || { echo 'Expected an output directory' >&2; exit 1; } ;;
    *) echo 'Use --with-app, --peer-fixture, --prepare-app DIR, or no arguments' >&2; exit 1 ;;
esac
test "$(uname -s)" = Darwin
source_sha=87b77c039e98200e0e7625ddc5bdc55b44c7f2c1
boost_sha=46d9d2c06637b219270877c9e16155cbd015b6dc84349af064c088e9b5b12f7b
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

git init -q "$work/libtorrent"
git -C "$work/libtorrent" remote add origin https://github.com/arvidn/libtorrent.git
git -C "$work/libtorrent" fetch --depth 1 origin "$source_sha"
git -C "$work/libtorrent" checkout --detach FETCH_HEAD
test "$(git -C "$work/libtorrent" rev-parse HEAD)" = "$source_sha"
git -C "$work/libtorrent" submodule update --init --depth 1 deps/try_signal

curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --max-time 180 https://archives.boost.io/release/1.88.0/source/boost_1_88_0.tar.bz2 -o "$work/boost.tar.bz2"
printf '%s  %s\n' "$boost_sha" "$work/boost.tar.bz2" | shasum -a 256 -c
tar -xjf "$work/boost.tar.bz2" -C "$work" boost_1_88_0/boost
test -f "$work/boost_1_88_0/boost/version.hpp"

# No host TLS libraries: TLS trackers are a separate gate.
common=(
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_DEFAULT_CMP0167=OLD
    -DLIBTORRENT_SOURCE="$work/libtorrent" -DBUILD_SHARED_LIBS=OFF
    -DBoost_NO_BOOST_CMAKE=ON -DBoost_NO_SYSTEM_PATHS=ON -DBoost_INCLUDE_DIR:PATH="$work/boost_1_88_0"
    -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON -DCMAKE_DISABLE_FIND_PACKAGE_GnuTLS=ON
    -DCMAKE_DISABLE_FIND_PACKAGE_LibGcrypt=ON -Dwebtorrent=OFF -Di2p=OFF -Dlogging=OFF
)
if [[ "$mode" == --peer-fixture ]]; then
    cmake -S TorrentProbe -B "$work/host" "${common[@]}" -DLITE_TORRENT_FIXTURE=ON
    cmake --build "$work/host" --target native-lite-torrent-fixture native-lite-torrent-range-fixture --parallel 3
    "$work/host/native-lite-torrent-fixture" "$work/fixture"
    "$work/host/native-lite-torrent-range-fixture" "$work/range-fixture"
    exit
fi

cmake -S TorrentProbe -B "$work/device" "${common[@]}" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY
cmake --build "$work/device" --target native-lite-torrent-probe --parallel 3

binary="$work/device/native-lite-torrent-probe.app/native-lite-torrent-probe"
if [[ ! -f "$binary" ]]; then binary="$work/device/native-lite-torrent-probe"; fi
test "$(lipo -archs "$binary")" = arm64
xcrun vtool -show-build "$binary" | awk '$1 == "platform" && $2 == "IOS" { found = 1 } END { exit !found }'
file "$binary"
printf 'Linked pinned libtorrent %s for iOS arm64 (compile/link only).\n' "$source_sha"

if [[ "$mode" == --with-app || "$mode" == --prepare-app ]]; then
    app_inputs="$work"
    if [[ "$mode" == --prepare-app ]]; then app_inputs="$2"; fi
    mkdir -p "$app_inputs"
    xcrun libtool -static -o "$app_inputs/libNativeLiteTorrent.a" \
        "$work/device/liblite-torrent-bridge.a" "$work/device/libtorrent/libtorrent-rasterbar.a"
fi

if [[ "$mode" == --prepare-app ]]; then
    notices="$app_inputs/ThirdPartyNotices"
    mkdir -p "$notices"
    git -C "$work/libtorrent" show HEAD:COPYING > "$notices/libtorrent-COPYING.txt"
    git -C "$work/libtorrent" show HEAD:LICENSE > "$notices/libtorrent-LICENSE.txt"
    git -C "$work/libtorrent" show HEAD:src/ed25519/LICENSE > "$notices/libtorrent-ed25519-LICENSE.txt"
    git -C "$work/libtorrent" show HEAD:include/libtorrent/aux_/puff.hpp > "$notices/libtorrent-puff.hpp"
    git -C "$work/libtorrent" show HEAD:include/libtorrent/aux_/route.h > "$notices/libtorrent-apple-route.h"
    git -C "$work/libtorrent/deps/try_signal" show HEAD:LICENSE > "$notices/try_signal-LICENSE.txt"
    tar -xOf "$work/boost.tar.bz2" boost_1_88_0/LICENSE_1_0.txt > "$notices/Boost-LICENSE_1_0.txt"
    # The iOS SDK omits net/route.h, so libtorrent uses the Apple-licensed
    # header above. Include that source verbatim and its full upstream license.
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --max-time 60 https://raw.githubusercontent.com/apple-oss-distributions/xnu/2c2f96dc2b9a4408a43d3150ae9c105355ca3daa/APPLE_LICENSE \
        -o "$notices/Apple-APSL-2.0.txt"
    printf '%s\n' "$source_sha" > "$app_inputs/libtorrent-commit"
elif [[ "$mode" == --with-app ]]; then
    xcodegen generate
    xcodebuild build -project NativeLite.xcodeproj -scheme NativeLite \
        -configuration Release -destination 'generic/platform=iOS' -derivedDataPath "$work/DerivedData" \
        ARCHS=arm64 CODE_SIGNING_ALLOWED=NO \
        "SWIFT_OBJC_BRIDGING_HEADER=$PWD/TorrentProbe/LocalTorrent.h" \
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NATIVE_TORRENT' \
        "OTHER_LDFLAGS=\$(inherited) -lc++ -framework CoreFoundation -framework SystemConfiguration \"$work/libNativeLiteTorrent.a\""
fi
