# iLampa Lite

Separate iOS 18 app (`com.steelsnake.ilampa.lite`). No dependency on the old
Lampa WebKit runtime, plugin managers, bundled JavaScript or the 2.3.0 app
container. The old target remains unchanged.

Lite has a native poster grid, category filters, search and a **Моё** tab
with bookmarks, history and continue watching. Resume uses the exact selected
episode ID when reopening the card and choosing a source, not a saved CDN
ticket. Sources do not execute downloaded code.

- Add a compatible HTTPS Stremio `manifest.json` (or `stremio://` form) for
  catalog, metadata, and direct HTTPS streams. Only declared resources are
  queried. A series uses the exact selected video ID. Provider-configured
  manifest URLs are stored in Keychain, not printed in errors. Streams that
  require custom request headers are not supported in this slice.
- Add your API token under **Kodik** and search by title. Lite uses the fixed
  HTTPS API host `kodik-api.com` without redirects or token rotation. Kodik's translation
  and declared quality are visible. Its links open the provider's player
  externally; the search API does not establish native playability.
- TMDB is metadata only; the read token lives in memory for the session. JSON
  feeds can attach sources and an optional HTTPS `trailer`. Direct trailer
  video opens in the player; supported webpage links open externally.
- Shikimori adds anime metadata and available promo videos. AniLibria adds
  releases, episodes and HTTPS HLS variants when the API provides them; a
  match joins Shikimori and AniLibria only by the same declared MAL ID.
  Cinemeta can search films and series without a TMDB token; it's a metadata
  fallback, not a stream provider or the default home feed. These connectors
  can all be disabled in **Источники**.
- Source titles and catalog quality labels are **declared**. The explicit
  HLS check shows the maximum resolution listed by the master playlist;
  AVPlayer uses the master unchanged (preserving adaptation and its rendition
  groups), and displays its active presentation height when known. A media
  playlist, an unknown variant and provider quality guesses are not proof.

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
  `bash Scripts/probe-torrent-ios.sh` (macOS with Xcode and CMake) builds
  only a device link probe; the `native-lite-p2p-*` tag opts into
  the same probe in CI. It excludes TLS trackers, does not generate an
  IPA and does not establish that a torrent can play on a phone.
  Bound storage, peer/network use and foreground lifetime; verify licensing and
  distribution constraints before bundling.
- **Sources:** provide a native boundary for catalog/search and playback
  separately. HTTPS manifests can be added without rebuilding. Sites
  with custom APIs/HTML require explicit adapters and functional evidence; an
  HTML page is not a stream. HDRezka and specific Compass/Lampa providers are
  not included. Next candidates for a native port are the existing AniLibria
  and personal-library (Jellyfin/Plex/Emby) adapters. Check actual endpoints
  and terms for each integration rather than copy a plugin catalog. Use
  external feeds and streams you are allowed to access. See
  [the source migration inventory](SOURCE-PORTS.md).
- **Playback:** validate codecs, errors, resume, audio/subtitles and series on
  device before release. External subtitle URLs are not implemented yet;
  built-in system player tracks are separate. HLS/MP4 support depends on the
  OS player and content.

## XS preview builds

The unsigned preview is for a real arm64 device with iOS 18 or later. Sign it
with RyukSign before installing. It installs separately from the old iLampa;
the preview does not implement on-device torrent playback or HDRezka login.

Regular branch pushes do not start macOS CI for Lite. To request a preview,
tag a commit on `integration/native-lite` with a fresh name, then push just
that tag:

```sh
git tag native-lite-ipa-xs-01
git push origin refs/tags/native-lite-ipa-xs-01
```

The run checks a small set of simulator tests before packaging and verifying
the same commit. Download only the `native-lite-ipa-*` artifact (IPA + SHA-256)
for signing. For the full simulator suite without an IPA, push a fresh
`native-lite-tests-*` tag instead. Neither run signs, delivers or installs
anything.

On a Mac with Xcode, XcodeGen and Python 3.11+, there is no need for CI to
package locally: from `NativeLite`, run `bash Scripts/package-ipa.sh 1` on
committed sources (choose a new build number for each package). The files
land in `build/device/`. For local simulator work, run `xcodegen generate`
in the same directory and use the `NativeLite` scheme.

After installation, open **Источники → Прямое воспроизведение** and paste
[Apple's BipBop HLS example](https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8).
Confirm the video starts, the current video height appears, and seeking works.
Then try a compatible Stremio add-on you can access; test the selected episode
and source separately. Passing ZIP and simulator checks does not establish
playback on the phone.
