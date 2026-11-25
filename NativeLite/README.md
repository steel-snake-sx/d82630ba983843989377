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
  Cinemeta fills the default home with film and series cards and supports
  searches without a TMDB token. Its home shelves use genres declared by its
  manifest. It's a metadata source, not a stream provider. These connectors
  can all be disabled in **Источники**.
- Prelinger Archives adds public-domain archival films. Lite requires explicit
  rights metadata and checks the selected H.264 MP4 before offering playback.
- CDN VideoHub is optional metadata-only browsing and search for approved
  partners. Its bearer stays in memory; no VideoHub stream is offered.
- Add a personal Jellyfin, Plex or Emby HTTPS server under
  **Источники → Личные медиатеки**, using the final server address and a
  dedicated user-scoped token where supported. Supply a user ID if the
  server requires it. Search and browse films and series, open the server's
  exact episode, and try direct MP4/M4V/MOV; no transcoding or server
  discovery. Use a trusted certificate and do not use a playback redirector.
  API credentials live in Keychain. Metadata requests don't follow redirects;
  AVPlayer uses the provider's tokenized direct URL without persisting it.
  Direct playback still depends on the audio and video codecs and needs
  verification against a real configured server.
- A series uses the provider's own season/episode identifiers. The player
  offers navigation to adjacent episodes and only keeps a source automatically
  if one matching variant can be identified. Audio and embedded subtitles
  are shown when AVFoundation reports them. HLS quality limits are adaptive
  preferences, not fixed resolutions; the current presentation size is
  shown separately.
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

- **On-device BitTorrent still needs phone verification.** The opt-in build
  uses pinned [libtorrent](https://github.com/arvidn/libtorrent), exact-file
  selection and an AVPlayer resource loader. Device linking and isolated peer
  transfer (including reads before completion) passed on separate runs.
  Neither proves playback on iPhone. On XS, check video startup, seeking,
  cancellation and cleanup with an authorized torrent and ordinary peers, no
  TorrServer. The current probe/build lacks TLS trackers. See
  [the device probe notes](TorrentProbe/README.md).
- **Sources:** provide a native boundary for catalog/search and playback
  separately. HTTPS manifests can be added without rebuilding. Sites
  with custom APIs/HTML require explicit adapters and functional evidence; an
  HTML page is not a stream. Native HDRezka, Filmix and Collaps are not included.
  Check actual endpoints
  and terms for each integration rather than copy a plugin catalog. Use
  external feeds and streams you are allowed to access. See
  [the source migration inventory](SOURCE-PORTS.md).
- **Playback:** validate codecs, errors, resume, audio/subtitles and series on
  device before release. External subtitle URLs are not implemented yet;
  built-in system player tracks are separate. HLS/MP4 support depends on the
  OS player and content.

## XS preview builds

The unsigned preview is for a real arm64 device with iOS 18 or later. Sign it
with RyukSign before installing. It installs separately from the old iLampa.
Standard previews leave BitTorrent disabled; HDRezka login is not included.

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

To build with the torrent engine, use a fresh `native-lite-ipa-torrent-*` tag
instead, or run `bash Scripts/package-ipa.sh <build> --with-torrent` on a Mac
with CMake and the same Xcode tooling. Packaging verifies the native symbols and
license notices, not playback. Do not ship this path as stable before phone QA.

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
