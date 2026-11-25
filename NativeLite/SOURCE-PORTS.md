# Expanding the Lite library without Lampa

The old [`online_mod.js`](../iLampa/Resources/plugins/online_mod.js) is a
reference for provider names and capabilities, not a single catalog or a Swift
adapter. Its provider registry (`13980` onward) distinguishes title search
from IMDb/Kinopoisk lookup. Several registered entries are disabled or gated;
registry presence doesn't establish catalog size, present availability, or
playback. The old [`OnlineModSourceProvider`](../iLampa/Sources/Services/OnlineModSourceProvider.swift)
dispatches into headless WebKit and lists only four backends.

| Candidate | What the old app shows | What Lite still needs |
| --- | --- | --- |
| HDRezka (`rezka2`) | Title search and a provider-specific login/session flow in JS | Native playback still needs a supported contract and a real title → episode → translation → playback check. No browser-only source, or sharing credentials with mirrors or proxies. |
| Filmix | Title search, separate module | Verify first-party account/API access and stream contract before porting. |
| Collaps | IMDb/Kinopoisk lookup, conditionally enabled; HLS/DASH modes | Check authorized access by ID and an iOS-compatible stream. DASH is not a direct AVPlayer option. |
| CDNVideoHub | Kinopoisk ID lookup in Online Mod | Added opt-in browse and title search from the [first-party partner API](https://public-api.cdnvideohub.com/api/v1/docs/index.html) for approved tokens. It does not document a native video URL. Do not advertise it as playable. |
| AniLibria.top | Title search with a separate, existing [native adapter](../iLampa/Sources/Services/SourceProviderEngine.swift) | Ported the API to Lite with stable release/episode IDs and HLS candidates; still check a selected episode on device. |
| Kodik | Search by title and external IDs | Lite already verifies token-based title search and shows translations. Embedded player links are not native streams. |
| Shikimori | Independent [documented GraphQL API](https://shikimori.io/api/doc/graphql), not Online Mod | Added anime browse/search metadata in Lite. It does not provide the playback episode IDs for any other provider. |
| Plex / Jellyfin / Emby | Existing separate native adapters, not Online Mod | Ported the personal-library catalog, search, exact episode lookup and direct Apple-compatible container selection to Lite. Real server and iPhone playback verification still required. They don't extend a shared public catalog. |
| Compatible Stremio add-ons | Separate data protocol, used by Compass | Already configurable in Lite. Validate catalog and exact episode stream on an authorized add-on; prefer HTTPS media supported by the phone. |

Keep one card with separate provider options when a compatible external ID and
media type match. Preserve provider-specific IDs for episodes; title search
alone shouldn't silently join two different films or seasons. Track browse,
search, auth, episode lookup and playback as separate capabilities. Ship a
provider as playable only after the selected item works, not just because the
endpoint returns data. No copied JS, background WebKit, private proxy or
shared account token.

## First acceptance case: Black Clover

A read-only Shikimori GraphQL search returned the TV anime (MAL `34572`, 170
episodes, poster and PV entries), alongside unrelated-to-playback matches for
the TV series: a special, an OVA and the separate film (MAL `48585`). None of
this establishes streaming coverage. Use the TV identity, select one episode
and map it to each source explicitly. Do not assume every provider uses the
same season or episode numbering.

For HDRezka, compare the same episode before and after sign-in on authorized
accounts. Check which translations/versions and actual video renditions are
returned; don't infer VIP quality from the account label or from Online Mod's
results. Keep the best available options from each provider instead of
discarding a distinct dub or rendition from a lower-priority source. Report
both coverage metrics separately: titles found in the catalog and titles
with at least one working stream. Keep free sources usable without requiring
a paid account.

The [provider rules](https://rezka.fi/rules) allow independent clients for
Premium users, but explicitly prohibit Lampa and its plugins and disallow
scraping and bypassing service limits. They identify `rezka.ag` as the free
consumer site. The old bridge and unofficial wrappers do not establish a
supported auth contract. Do not collect credentials until there is an
approved direct client path. Keep this gate separate from catalog search.
The rules list [HDRezka iOS](https://t.me/apphdrios) as a welcomed Premium
client. Its [release notes](https://t.me/apphdrios/40) describe a native player;
the public channel offers an IPA but no source, SDK or reusable API contract.

The old Online Mod CDN VideoHub module uses an undocumented player playlist
and video API, an embedded publisher identifier, and optional proxy/header
rewriting. None of that is included. The official catalog API and its token
are separate and do not grant native playback.
Filmix and Collaps have no verified first-party native playback contract in
this audit; third-party wrappers are not proof of supported authentication.
