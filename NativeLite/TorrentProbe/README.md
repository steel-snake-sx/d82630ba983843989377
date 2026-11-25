# Device torrent prototype

`Scripts/probe-torrent-ios.sh` compiles and links the pinned upstream
libtorrent and `LocalTorrent.cpp` for iOS arm64. `--with-app` also tries
compiling the Lite device target with its picker and AVPlayer resource
loader enabled. A `native-lite-p2p-app-*` CI tag selects that mode. Neither
mode publishes an IPA, signs, or verifies playback on a real phone.

The C boundary accepts magnet or `.torrent` data, waits for actual metadata,
lists candidate MP4/M4V/MOV files by their original torrent index, and accepts
one explicit file selection. An offset request raises one piece's priority
and returns bytes only after libtorrent supplies a verified piece. A caller
can cancel a pending read; it must serialize everything else, close the
session, and remove its own private scratch directory. The read API does not
hand AVPlayer a partly populated file.

Before integration:

1. Link device and simulator slices and include the upstream notices.
   The device probe disables TLS dependencies to isolate compiler/linker
   problems; this is not a release configuration for HTTPS trackers.
2. Exercise file selection and EOF/seek against a controlled multi-file
   torrent, including wrong file indices and offsets on piece boundaries.
   Use a legal test video with two real peers, not a web seed.
3. Verify the `AVAssetResourceLoaderDelegate` with a selected file and real
   data requests (content length, type, offset ranges and cancellation).
   Test closed requests, slow peers, disk limits and teardown before giving
   this path to a user.
4. On XS prove that AVPlayer starts before the full file arrives, can seek
   to an unbuffered range, and releases connections and scratch data on stop.
   Do not advertise containers/codecs unsupported by the iOS player.
