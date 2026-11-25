# Compass iOS reference: what transfers to Lite

Static inspection of the supplied `Compass.ipa`: `org.compassstremio.ios`,
0.1.4 (5), minimum iOS 18.0. The app was not run or copied into this project.
The package contains an Expo/React Native Hermes bundle and native playback
frameworks (`MobileVLCKit`, Aether/FFmpeg). The mobile bundle contains
Stremio manifests, `infoHash`/`fileIdx`, and debrid API references (including
magnet submission). No bundled libtorrent, Transmission, or WebTorrent
engine was identified in the inspected executable/bundle; absence of string
matches is not proof that no statically linked implementation exists.
The [Compass repository](https://github.com/compassstremio/Compass) documents
a **desktop** Stremio Server sidecar. Do not assume this is how the iOS IPA
plays torrents, or that the desktop sidecar is reusable on iOS.

The useful reference is the open Stremio data protocol, not Compass's app
runtime. A single user-supplied HTTPS `manifest.json` can describe catalog,
metadata and stream endpoints without running provider code. Keep these
contracts separate:

- Catalog and metadata map into Lite's own cards; preserve provider-issued
  IDs and distinguish movies, series and episode IDs.
- A stream result may contain an HTTPS media URL, or a torrent hash/file
  index that must go to the on-device engine. Do not rewrite a magnet into a
  guessed HTTPS stream or silently send it to a cloud resolver.
- JSON feeds and first-party native adapters remain useful for sources
  outside that protocol. A Lampa `.js` URL is not a compatible manifest.

Read-only Cinemeta probe: the public manifest, movie and series search, and
one movie detail returned HTTP 200. The unfiltered popular movie/series
catalogs returned HTTP 403 from this network, including with `skip=0`.
Search results had titles/posters but may omit descriptions; detail is a
separate request. Don't make Cinemeta the only startup catalog on that evidence.

For the P2P gate, the independent candidate remains upstream
[libtorrent v2.1.3](https://github.com/arvidn/libtorrent/releases/tag/v2.1.3)
(`87b77c039e98200e0e7625ddc5bdc55b44c7f2c1`): build and link arm64 iOS first,
then prove file selection, playback before completion, byte-range seek, and
stop/cleanup against a controlled fixture. No claim of iOS P2P success yet.
