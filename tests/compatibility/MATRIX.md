# Plugin compatibility gate — iLampa 2.3.0

This is a capability matrix, not a list of approved or working third-party
plugins. A download, API mention, script evaluation and component registration
are four different observations; none proves that a real action works.

Catalog checked on 2026-11-25: `lampaplugins/store/main/extensions.json` contained
56 entries across six sections (3 popular, 11 online video, 11 @pavelpikta,
12 controls, 3 television, 16 miscellaneous). SHA-256 of the registry snapshot:
`a18f298ad7265937b3484681adeff19c63f0a2e90e5715b427c5319739afdda2`.
Reading registry metadata did not download or execute any of its scripts.
Registry sections are for browsing, not capability declarations.

| Plugin behavior and examples | What the app and tests cover | Still unverified or unsupported |
| --- | --- | --- |
| Install/update/disable/remove — all types | `PluginPersistenceTests`, `BatchPluginImporterTests`, and native WebKit lifecycle fixtures check disabled import, exact-code approval, cached bytes, update, restore and removal. A catalog row does not grant execution. | A mutable publisher URL cannot inherit a previous compatibility verdict. |
| Video sources — Online Mod, Filmix, NetFix, Amedia | `test_bridge_runtime.js`, `SomaFMAndPluginTests`, `EpisodeQueueTests`, and `LampaRuntimePresentationTests` cover exact source ownership, movie/TV identity, trusted selection, and direct/deferred episodes using fixtures. The native Online Mod route requires an exact known implementation and live registration owned by it. | Fixtures are not proof that named balancers or providers currently return usable streams. An arbitrary component is not a native source adapter. |
| Radio/audio — SomaFM, Radio Record | Node bridge checks explicit Soma station selection, playlist resolution, stale callback rejection and no hidden WebKit playback. iOS 18 sim run `45648901011` passed production PLS parsing, a controlled catalog/HTTP failure, last-tap-wins, cancellation on stop, and clock progression for two local tracks in the radio player. Native radio is reserved for known SomaFM identities. | Controlled audio is not live station playback. No dedicated Radio Record adapter; no live mirror failover, background/audio-route or physical-device verdict. |
| IPTV / Live TV — TV Skaz, Kulik | A channel-only fixture in JS preflight documents the current boundary: no native handoff without an adapter, and no silent WebKit playback. **This is not IPTV support.** | Must open the selected channel as live, switch channels without retaining stale playback, and handle an unavailable channel. No verified live-channel integration or arbitrary IPTV handoff. |
| Settings and controls — Head filter, Navigation Bar, subtitle reset | `legacy_settings_bridge.test.js`, queue race checks and `RealWebKitBootstrapTests` cover toggle/select/input, callbacks, revocation, restore, and a hash-pinned Head filter check. Detected credential inputs, ambiguous shared keys, and custom button/DOM widgets stay out of native settings. | Arbitrary `onRender` UI, account forms and DOM-only actions require the original Lampa surface; specific workflows not automatically verified. |
| Catalogs, menus and navigation — Shikimori catalog, Additional categories, `e.js` | Added an approved WKWebView fixture that opens a section, verifies exact result cards, and returns to the prior screen. The bundled `e.js` Node test checks insertion and invokes its row callback: on iOS it requests leaving the Lampa activity, not closing the app. | Fixtures do not verify named third-party catalogs or their endpoints. `e.js` callback tested with stub platform APIs, not a real tap in WebKit. |
| Metadata/card appearance — CUB rating, Cardify, Filmix comments | `metadata_bridge.test.js`, `PluginNativeCapabilityTests`, and `RealWebKitBootstrapTests` check the explicit structured interface and stale updates. | HTML injected into the Lampa page does not become structured native metadata; specific sites and card mods not certified. |
| Accounts/sync, server helpers — Shikimori auth, MyShows, Jellyfin plugins | Added a mock account UI test for local state, WebKit reload and logout. Detected credentials stay in WebKit. Native server adapters are separate from JS menu plugins. | No actual sign-in, provider session, read/write/sync, remote logout, or physical relaunch verified. No personal credentials in CI. |
| Themes, keyboard/device-specific features, games, WebSockets/news utilities | Added a WebKit fixture that applies and reverts a theme, verifying computed style rather than presence of a CSS class. Lab never auto-executes remote catalog entries. | Third-party themes, keyboard behavior, games, WebSocket lifecycle and TV-specific APIs require their own checks. |

The Actions preflight runs the shipped bridge contracts, download-only inventory
tests, catalog and probe regressions. The simulator then runs the full Runtime
and UI XCTest targets against the pinned ByLampa core. An unsigned IPA is allowed
only if both gates succeed for the same commit. The separate device handoff
must record app SHA/build and opt in to physical checks. Do not install or
enable an unreviewed corpus on the owner's phone as a compatibility shortcut.

Predecessor evidence: [run 45624056626](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45624056626)
at `0f0b9e0` passed 244 runtime tests but failed the new episode UI test at the
first Next button hit test, before dispatch. The fixture reached the initial
episode in the native player. No IPA job ran; the direct/deferred transition is
not yet a simulator pass. The follow-up keeps the production auto-hide behavior
and gives only that UI fixture a persistent toolbar to exercise the real buttons.

[Run 45627971354](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45627971354)
at `95dced9` passed the direct/deferred episode UI test and the new plugin lab,
adapter identity and invalid-install response tests. The full gate failed
because an older collision test used a synthetic URL whose filename previously
implied adapter identity, then crashed on an empty array. The replacement
fixture uses a known implementation identity without doing any network I/O;
its negative counterpart still requires that a lookalike URL not collide.

[Run 45633501729, attempt 1](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45633501729/attempts/1)
at `7c99a89` passed preflight and 248 runtime + 30 UI tests, including the
collision lifecycle and direct/deferred episode tests. The packaging job did
not acquire a hosted macOS runner and was canceled before its first step.
This is test evidence for `7c99a89`, not an IPA or a live provider verdict.

[Attempt 2](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45633501729/attempts/2)
reused the successful checks for the exact same commit and completed packaging.
Downloaded [artifact 15037209140](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45633501729/artifacts/15037209140)
verified locally: `ILampa-2.3.0-A-ByLampa-3038.ipa`, version `2.3.0`, build
`3038`, device `arm64`, embedded commit `7c99a898952badb3ec5f3ac5a1587be021652365`,
IPA SHA-256 `4059292cf20c694b3b89a9c3d59d26e54d390083e9727ed5aea8d249b6ee4876`.
This artifact precedes the radio fixes. It was not signed or installed.

External service check on 2026-11-25 (Windows host, not the app): the primary
and fallback SomaFM channel endpoints both returned 51 stations. The public PLS
playlists for Groove Salad and Drone Zone each contained four HTTP(S) stream
URLs; the first endpoint for each returned HTTP 200, `audio/mpeg`, and a bounded
4 KiB read. This checks availability from that network, not native playback,
station switching, failover, or playback on a physical iPhone.

[Run 45648901011](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45648901011)
passed preflight, 252 runtime tests and 30 UI tests at
`33238e78c517cf4a1faaff401b23717a6cf0cbbd`. In addition to the episode and
collision tests, the simulator proved both selected local radio tracks
advanced, switching removed the old AVPlayer item, stopping removed the
replacement, and late stream resolutions could not undo a selection or stop.
Downloaded [artifact 15040741400](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45648901011/artifacts/15040741400)
verified locally: `ILampa-2.3.0-A-ByLampa-3039.ipa`, version `2.3.0`, build
`3039`, device `arm64`, same embedded commit, IPA SHA-256
`df0f13a6674afd279e1e712f075fd31c1d99d9994e5536f1e020688b870931cc`.
No signature or device installation was performed.

## Download-only spot check

Public HTTPS responses checked from the Windows host on 2026-11-25:
Jellyfin, Navigation Bar, Cardify, Shikimori by WaterFAQ, Radio Record,
LG webOS, Additional categories, CUB rating, WebSocket Off, plus HTTPS variants
of the main TV Skaz and Kulik registry links all returned HTTP 200 with
JavaScript media types. The HTTPS variant of the TV Skaz regional mirror timed
out during TLS from this network. The three registry IPTV URLs use HTTP;
probing an HTTPS variant does not change what the registry or app installs.
This check fetched bounded public bytes only; none of these scripts or their
dependencies was executed for this spot check. The older Shikimori pilot entry
at `lampame.github.io/main/shikimori.js` and current WaterFAQ entry are separate.

## Simulator-to-PC feedback loop

The same release-gated iOS 18 job prefers an available 6.1-inch iPhone
simulator and records the actual model/OS. It does not emulate iPhone XS
hardware. New catalog, mock-account and theme assertions get their verdict from
the new run's report, not from `3039`. The detailed report includes durations,
failures, controlled fixture step markers and the original XCTest attachments.

Once a run is queued, start the receiver on Windows (GitHub CLI already
authenticated; no LAN listener, port forwarding, or iPhone Wi-Fi pairing):

```powershell
powershell -NoProfile -File scripts/receive-simulator-report.ps1 -RunId <run-id> -Commit <full-commit>
```

It automatically downloads the matching run/attempt even when XCTest fails.
Open `REPORT.md` under `%LOCALAPPDATA%\iLampa\SimulatorReports`. If the simulator
never starts, the receiver saves the run status and available failure log.
The public CI uses test fixtures only, never the owner's phone, credentials,
logs, or accounts. Do not add a personal-device dump to this workflow.

[Run 45653148055](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/45653148055)
at `6141081` delivered the report to Windows from iPhone 16e / iOS 18.6.
255 runtime tests and 29 of 30 UI tests passed; the new catalog, mock account
and theme fixtures passed. The episode queue passed. The movie test sent a tap
but the failure recording and hierarchy still showed the source screen, not
AVPlayer. The follow-up targets a semantic source button (not nested text) and
reports the last bridge stage on failure. Neither run constitutes IPTV support.
