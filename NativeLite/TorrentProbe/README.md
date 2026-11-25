# Device torrent prototype

`Scripts/probe-torrent-ios.sh` compiles and links the pinned upstream
libtorrent and `LocalTorrent.cpp` for iOS arm64 without signing or touching
the app. The probe is not a player and is not included in a Lite IPA.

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
3. Put the selected file behind `AVAssetResourceLoaderDelegate` (content
   length, MIME type, offset ranges and request cancellation); keep waits
   off the main actor. Test closed requests, slow peers, disk limits and
   teardown before giving this path to a user.
4. On XS prove that AVPlayer starts before the full file arrives, can seek
   to an unbuffered range, and releases connections and scratch data on stop.
   Do not advertise containers/codecs unsupported by the iOS player.
