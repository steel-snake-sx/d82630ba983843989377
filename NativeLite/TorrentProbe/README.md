# Device torrent prototype

`Scripts/probe-torrent-ios.sh` compiles and links the pinned upstream
libtorrent and `LocalTorrent.cpp` for iOS arm64. `--with-app` also tries
compiling the Lite device target with its picker and AVPlayer resource
loader enabled. A `native-lite-p2p-app-*` CI tag selects that mode
([device compile/link at `f74d578`](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45684915869)).
Neither mode packages an IPA, signs, or verifies playback on a real phone.

Run `bash Scripts/probe-torrent-ios.sh --peer-fixture` (or use the
`native-lite-p2p-peer-*` CI tag) for a private loopback peer-to-peer test of
the same byte reader. It creates and seeds its own three-file torrent and
checks magnet metadata, exact file index, bytes before completion, boundary
and end-of-file reads, cancellation and scratch removal. The payload uses
synthetic bytes rather than playable media; this does not run AVPlayer.
The [passing loopback run](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45688798539)
was on a Mac, not a phone.

The C boundary accepts magnet or `.torrent` data, waits for actual metadata,
lists candidate MP4/M4V/MOV files by their original torrent index, and accepts
one explicit file selection. An offset request raises one piece's priority
and returns bytes only after libtorrent supplies a verified piece. A caller
can cancel a pending read; it must serialize everything else, close the
session, and remove its own private scratch directory. The read API does not
hand AVPlayer a partly populated file.

## Opt-in unsigned IPA

On a Mac with Xcode, XcodeGen, CMake and Python 3.11+, run from `NativeLite`
with committed build inputs:

```sh
bash Scripts/package-ipa.sh 11 --with-torrent
```

Only the `native-lite-ipa-torrent-*` CI tag prefix selects this variant.
Other IPA tags and `package-ipa.sh` without the option still build without
torrent dependencies. The simulator checks remain non-torrent; the torrent
slice is iOS device arm64 only.

The torrent archive enables `NATIVE_TORRENT`, checks for live bridge and
libtorrent symbols in the app linker map and binds that build evidence to the
archived executable by digest. Upstream libtorrent and bundled code notices,
try_signal, Boost and the Apple APSL 2.0 license (with the routing header used
on iOS) are inside the app's `ThirdPartyNotices` directory. To recheck the
unsigned torrent variant after download:

```sh
python3 Scripts/verify-ipa.py /path/to/iLampa-Lite-11-abcdef0-torrent-unsigned.ipa \
    --commit FULL_GIT_COMMIT --build 11 --sha256 SHA256_FROM_BUILD --with-torrent
```

This checks build provenance and notices, not device runtime. The preview
does not sign, deliver or install an app. The torrent engine has no TLS
backend; HTTPS torrent trackers are not supported by this configuration.

## Device QA still needed

On XS, use an authorized MP4/M4V/MOV fixture with real peers, not a web seed.
Check the explicit file index, start playback before the full file arrives,
then seek to an unbuffered range. Test slow peers, cancellation, low disk
space, teardown and scratch cleanup. Passing the picker, seek and stop cases
on a real phone remains separate from the loopback fixture and IPA checks.
