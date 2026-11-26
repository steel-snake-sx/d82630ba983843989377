# iLampa UX 1.3

Native SwiftUI integration. The approved HTML and its sample data are not part of the app.

- Build 61 (`5e3d5a4`) is the download/source baseline. The UX branch also includes Gemini’s Xray and source-aware DoH changes, through `c21050a`.
- The bundle identifier, watch records, bookmark store, Keychain accounts for configured providers, and download index remain compatible with the existing app. New selections and orientation settings use separate persisted preferences. Downloads made from known episodes retain the selected card's original episode ID for watch progress.
- The simulator review workflow is triggered by `native-lite-tests-ux-v1.3-review-*`; it uses an available iOS 18 large iPhone and exports the UI test screenshots. The native review uses the real Blender public catalog and Sintel stream rather than embedding any data from the prototype.
- `native-lite-ipa-torrent-candidate-ux-v1.3-*` builds the unsigned **iLampa UX 1.3** IPA with the existing bundle identifier and native torrent support. The package script verifies the archive independently of device signing.

Device-only acceptance: both physical landscape directions (with and without iOS rotation lock), actual PiP support, authorized provider accounts, network handoffs/background downloads, and offline playback in airplane mode. Simulator screenshots are not evidence for these device-only checks.
