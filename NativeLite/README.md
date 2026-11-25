# iLampa Lite

Separate iOS 18 app (`com.steelsnake.ilampa.lite`). No dependency on the old
Lampa WebKit runtime, plugin managers, bundled JavaScript or the 2.3.0 app
container. The old target remains unchanged.

The first slice is a native catalog/search, locally saved cards and a player
for user-supplied HTTPS media (or links attached to a catalog item). TMDB is an
optional metadata-only source; its read token lives in memory for the session.
It does not supply playable video. Feed `items` can include their own streams.
The simple feed is intentional: it contains data, never code.

```json
{"version":1,"items":[{"id":"open-film","title":"Open film",
  "overview":"Description","poster":"https://example.org/poster.jpg",
  "sources":[{"title":"Original","url":"https://example.org/film.m3u8"}]
}]}
```

## Release gates

- **On-device BitTorrent is required, not implemented yet.** Magnet and
  `.torrent` input is recognized but is not fed to AVPlayer. Investigate
  [upstream libtorrent](https://github.com/arvidn/libtorrent) source with a
  pinned dependency/version and a small native adapter. Do not use the
  [stale libtorrent-ios binary wrapper](https://github.com/chublix/libtorrent-ios)
  as release evidence. First prove arm64 iOS builds, file selection, sequential
  read/seek and cancellation on an authorized fixture on XS, no TorrServer.
  Bound storage, peer/network use and foreground lifetime; verify licensing and
  distribution constraints before bundling.
- **Sources:** provide a native boundary for catalog/search and playback
  separately. HTTPS manifests can already be added without rebuilding. Sites
  with custom APIs/HTML require explicit adapters and functional evidence; an
  HTML page is not a stream. HDRezka and specific Compass/Lampa providers are
  not included. Check actual endpoints and terms for each integration rather
  than copy a plugin catalog. Use external feeds and streams you are allowed
  to access.
- **Playback:** validate codecs, errors, resume, audio/subtitles and series on
  device before release. HLS/MP4 support depends on the OS player and content.

Generate with `xcodegen generate` from this directory; test the `NativeLite`
scheme on an iOS 18 simulator. This is an isolated development target, not a
signed IPA or an update to the installed iLampa.
