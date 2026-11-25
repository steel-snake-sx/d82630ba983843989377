# ILampa CI Lab

Public clean-source snapshot and GitHub Actions test lab for experimental ILampa iOS builds.

Source baseline: `steel-snake-sx/ILampa` / `integration/2.2.0` / `f597d120a5137379af79cfdb3b636e1b2a916d74`.

This public repository intentionally excludes the original private Git history, internal reports and signing credentials. Experiments live in separate `experiment/2.3.0-*` branches. Builds are unsigned arm64 IPA artifacts with iOS simulator test evidence.

The application contains upstream Lampa/ByLampa components; upstream GPL-2.0 license texts are retained under `LICENSES/`, alongside ILampa's existing `LICENSE`. No endorsement by upstream maintainers is implied. Review combined licensing requirements before distributing a public release.

## Stability candidate

Baseline: [`1db3e17`, Actions run 43005888306](https://github.com/steel-snake-sx/ILampa-CI/actions/runs/43005888306): 241 runtime and 29 UI XCTest passed on iOS 18. The compatibility playback test used a bundled fixture, not a live provider.

`integration/2.3.0-stability` adds a real WebKit → AVPlayer UI test that starts a series and advances through a direct URL to a deferred plugin episode. The bridge binds each playlist revision to the selected stream and refuses to invent unknown episode numbers. The simulator gate must pass before the workflow packages an unsigned IPA.

Before calling a build stable, verify the SHA/build installed on the device and check a live Online Mod series from a later episode (including next episode with the same voice, cancelling auto-next, and the final episode). Also check trusted plugin activation/reopen and AVKit seeking/dismissal on physical hardware. Simulator fixtures do not certify any third-party service, provider uptime, signing, or installation.

See the [plugin capability matrix](tests/compatibility/MATRIX.md) for the covered contracts and the remaining per-category gaps.

