# VortX documentation

[Search the VortX guide](https://vortx.tv/docs/) · [Browse the wiki](https://github.com/VortXTV/VortX/wiki) · [Watch Party setup](https://vortx.tv/docs/watch-party/)

## Using VortX

- [Move watch history between devices](WATCH-HISTORY.md) covers CSV and JSON transfers in the Beta 4 preview.
- [Download Build 307](https://github.com/VortXTV/VortX/releases/tag/v0.5.8-beta.3) · [Full Beta 3 notes](releases/0.5.8-beta.3.md) · [Known issues on Discord](https://discord.com/channels/1349583288917950494/1582443026368827573) · [Join VortX on Discord](https://discord.gg/p4cyzFYfNm)
- [Install and update](INSTALLING.md): device requirements, VortX and VortX Lite, signing and Mac setup.
- [Help and diagnostics](SUPPORT.md): profiles that do not open, sync and playback problems, and sharing logs safely.
- [Release artifacts](RELEASE-ARTIFACTS.md): package names, the two Android packages, checksums and provenance.
- [AltStore and SideStore source](../altstore/README.md): one-tap updates for sideloaded Apple apps.
- [Changelog](../CHANGELOG.md): every released change. The apps show this file in What's New.
- [Roadmap](../ROADMAP.md): what is done, what is in progress and roughly when the rest arrives.
- [Older release notes](releases/): longer notes for some 0.4.0 betas.

## Developing and contributing

- [Contributor Engine](CONTRIBUTOR-ENGINE.md) covers access, compatibility and local builds.
- [Contributing](../CONTRIBUTING.md): focused changes, testing, generated projects and licensing.
- [Building and source boundaries](BUILDING.md): what a public clone can build and what needs the VortX engine.
- [Native release packaging](native-release-packaging.md): pinned inputs and the checks every release package passes.
- [Design system](DESIGN-SYSTEM.md): the shared visual direction across TV, touch and pointer devices.
- [Web app](../webapp/README.md) and [LG and Samsung TV projects](../platforms/README.md).

### Component notes

- [Android engine library](../android/app/src/main/jniLibs/README.md): how the Android build finds and packages the engine.
- [Android mpv bridge](../android/mpv-seam/README.md): the source-built native bridge for the Android mpv player.
- [Custom mpv backports](native-media-upstream-backports.md): upstream fixes carried in the player builds.
- [Native Watchlist format](native-watchlist.md): the Watchlist storage format the Apple and Android apps share.
- [Native read admission](native-fifo-admission.md): how provider reads and saves are kept in order.
- [Release feed worker](../workers/vortx-appcast/README.md): the Worker that serves the update feeds.
- [Player conformance harness](../test/player-conformance/README.md): checks for the local HLS server that plays remuxed video on Apple devices.

## Policies

- [Security reporting](../SECURITY.md), [code of conduct](../CODE_OF_CONDUCT.md) and [contributor licence agreement](../CLA.md).
- [Legal and third-party add-on policy](LEGAL.md), [third-party notices](../THIRD-PARTY-NOTICES.md), [trademark policy](../TRADEMARK.md) and the [GPL-3.0 licence](../LICENSE).

Brand images are in [brand](brand/) and the screenshots used on the front page are in [screenshots](screenshots/). See the [trademark policy](../TRADEMARK.md) before using them.
