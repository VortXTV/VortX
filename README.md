<p align="center">
  <a href="https://vortx.tv"><img src="https://raw.githubusercontent.com/VortXTV/.github/main/profile/vortx-vix.svg" width="100%" alt="VortX"></a>
</p>

<p align="center">
  <strong>One library for your TV, phone, tablet and Mac.</strong><br>
  Play from your own add-ons and media servers. Pick up on another screen or watch together.
</p>

<p align="center">
  <a href="#downloads"><img src="https://img.shields.io/badge/Download-Beta%203-d66a0b?style=for-the-badge&amp;logo=github&amp;logoColor=white&amp;labelColor=28212e" alt="Download VortX Beta 3"></a>
  <a href="https://vortx.tv/docs/"><img src="https://img.shields.io/badge/VortX-Guide-007e83?style=for-the-badge&amp;logo=readthedocs&amp;logoColor=white&amp;labelColor=182c39" alt="Search the VortX guide"></a>
  <a href="https://discord.gg/p4cyzFYfNm"><img src="https://img.shields.io/badge/Discord-Join%20VortX-5865F2?style=for-the-badge&amp;logo=discord&amp;logoColor=white&amp;labelColor=25212a" alt="Join the VortX Discord"></a>
</p>
<p align="center">
  <a href="https://github.com/VortXTV/VortX/releases"><img src="https://img.shields.io/github/downloads/VortXTV/VortX/total?label=Downloads&amp;style=flat-square&amp;labelColor=262433&amp;color=ee862c" alt="GitHub downloads"></a>
  <a href="https://github.com/VortXTV/VortX/stargazers"><img src="https://img.shields.io/github/stars/VortXTV/VortX?label=Stars&amp;style=flat-square&amp;labelColor=262433&amp;color=d6a337" alt="GitHub stars"></a>
  <a href="https://github.com/VortXTV/VortX/forks"><img src="https://img.shields.io/github/forks/VortXTV/VortX?label=Forks&amp;style=flat-square&amp;labelColor=262433&amp;color=168070" alt="GitHub forks"></a>
  <a href="https://github.com/VortXTV/VortX/graphs/contributors"><img src="https://img.shields.io/github/contributors/VortXTV/VortX?label=Contributors&amp;style=flat-square&amp;labelColor=262433&amp;color=4479c7" alt="GitHub contributors"></a>
</p>

<p align="center">
  <a href="https://discord.gg/p4cyzFYfNm"><img src="docs/vix-wave.png" width="48" align="middle" alt="Vix waving"></a>
  <strong><a href="https://discord.gg/p4cyzFYfNm">Join the VortX Discord</a></strong> for setup help, beta testing and Watch Party meetups.<br>
  <a href="docs/SUPPORT.md">Report a problem</a> · <a href="https://www.reddit.com/r/Vortx/">Reddit</a> · <a href="https://vortx.tv">Website</a> · <a href="https://github.com/VortXTV/VortX/wiki">Wiki</a>
</p>

<p align="center">
  <a href="#downloads">Downloads</a> · <a href="#whats-new-in-beta-3">What’s new</a> · <a href="#watch-party">Watch Party</a> · <a href="https://web.vortx.tv/">Web player</a> · <a href="#contributor-engine">Contributor Engine</a> · <a href="LICENSE">License</a>
</p>

## Downloads

**[0.5.8 Beta 3 · Build 307](https://github.com/VortXTV/VortX/releases/tag/v0.5.8-beta.3)** · [Full release notes](docs/releases/0.5.8-beta.3.md) · [Checksums](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/SHA256SUMS.txt) · [Apple CI](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-apple-CI.json) · [Android CI](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-android-CI.json) · [Known issues on Discord](https://discord.com/channels/1349583288917950494/1582443026368827573)

| Device | Build 307 | Setup |
| --- | --- | --- |
| Apple TV · tvOS 18+ | [Full IPA](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-tvOS-v0.5.8-beta.3-ci.ipa) · [Lite IPA](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-tvOS-lite-v0.5.8-beta.3-ci.ipa) | [Which edition?](https://vortx.tv/docs/apple-tv) |
| iPhone & iPad · iOS or iPadOS 16+ | [IPA](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-iOS-v0.5.8-beta.3-ci.ipa) · [AltStore source](https://vortx.tv/altstore.json) | [Install or refresh](https://vortx.tv/docs/iphone-ipad) |
| Apple silicon Mac · macOS 14+ | [DMG](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-macOS-v0.5.8-beta.3-ci.dmg) | [Install on Mac](https://vortx.tv/docs/mac) |
| Android phones, tablets & TV · Android 8+ · Preview | [Full APK with mpv](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-0.5.8-full-mpv-universal.apk) · [Play APK with Media3](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.3/VortX-0.5.8-play-media3-universal.apk) | [Choose a player](https://vortx.tv/docs/android) |
| Browser | [Open the web player](https://web.vortx.tv/) | [Direct streams](https://vortx.tv/docs/web) |

On Android TV, enter **[dl.vortx.tv](https://dl.vortx.tv)** for the Build 307 Full APK. For AltStore or SideStore, add `https://vortx.tv/altstore.json` under **Browse → Sources → +**. The [installation guide](docs/INSTALLING.md) covers signing and updates.

## What’s new in Beta 3

- **Next episode** can start loading the video with six minutes left. Press **Play Next** or let the countdown finish to use the same prepared episode.
- **Watch Party** lets an approved phone switch TV audio and subtitle tracks. On a private phone, opt in when pairing to recover chat once within an hour while the room and your approval remain active.
- **Skip Intro** responds across the whole button. Player controls have more space and stronger contrast.
- **Android** can resume a peer download from a saved checkpoint. Choose the same episode and source, then select **Check and resume**.

[Full changes and installation instructions](docs/releases/0.5.8-beta.3.md) · [Mac and Apple TV workarounds](https://discord.com/channels/1349583288917950494/1582443026368827573)

### Contributor Engine

Building the Apple or Android app? [Request a development kit](https://github.com/orgs/VortXTV/discussions/335) with your platform and the change you want to test. Approved contributors receive compiled libraries and checks for the matching app revision. The [kit guide](docs/CONTRIBUTOR-ENGINE.md) explains how to verify the download and run a local build.

## Watch Party

Sign in with an adult profile and open **Watch Party** to start a room or join with a private invitation. On TV, look beside **Surprise me** on Home or after **Settings** in the menu. On a phone, tap the two-person icon in the top bar. You can also open Watch Party in the player.

1. **Invite friends.** Share the link privately. It contains the room key and lasts up to 30 minutes. On TV, **Pair by phone** lets you enter a friend’s invitation on your phone.
2. **Pick a title.** Guests see the host’s choice and use their own sources. Choose the same cut at 1× speed. The host controls playback.
3. Choose **Turn on chat** on Apple or **Turn on party chat** on Android. Use the player’s chat button to show or hide the panel without leaving the room. On TV, use a paired phone to send messages or change your nickname.
4. **Use your phone.** Choose **Chat on phone**, scan the code and compare the six digits before approving. Hosts can choose **Chat & controls**. Guests can chat. After locking the phone, return to the same tab to reconnect.

To leave and hide the controls on this device, turn off **Watch Party** in Appearance settings (**Show Watch Party** on Android). See the [room and pairing guide](https://vortx.tv/docs/watch-party/) for expiry, privacy and how to resume a party.

## Which edition should I install?

### Apple TV

| | VortX | VortX Lite |
| --- | --- | --- |
| Direct links and sources resolved by a debrid service | Yes | Yes |
| Built-in streaming server for torrents and magnets | Yes | No, Direct Links Only is always on |
| Top Shelf on the Apple TV Home Screen | Yes | No |
| Best for | Playing every kind of source | Sources that already arrive as direct links |

The Full app also offers **Direct Links Only** in Settings. Full and Lite install separately and keep their own settings. Both IPAs need signing. For dynamic Top Shelf, the signer must keep the extension and shared storage. [Check your Apple TV setup](docs/INSTALLING.md#top-shelf-on-apple-tv).

### Android

Both Android packages run on phones, tablets and Android TV. The mpv package uses the mpv player and can also use Media3. The Media3 package uses only Android's Media3 player. Keep the same package and signer when you update. Install an APK on your device. The AAB is for store distribution.

### The web app

The [web app](https://web.vortx.tv) runs in your browser with no install. It plays direct links, debrid links and HLS streams, and signs in to the same VortX account. A browser cannot run a streaming server, so torrent sources show in the list but play only in the apps.

Exact filenames, checksums and signing details are in [Release artifacts](docs/RELEASE-ARTIFACTS.md).

## Made for watching

### A library that feels like yours

- A cinematic Home with Continue Watching, add-on catalogs, featured artwork and trailers, plus **Surprise me** for an unwatched pick.
- Movie and series pages with cast, ratings, trailers, seasons, episode progress and watched controls.
- Discover, Library and Search, with catalog, type, genre and sorting controls where supported.
- Per-profile interests and **For You** rows, smart collections by genre, cast, year and rating, and nested Collections with their own artwork and order.
- Saved playlists that sync with the profile, and lists imported from Letterboxd, MDBList and Trakt.
- Home rows and catalogs you can hide and reorder, so your favourite rows stay close.
- Profiles with their own name, avatar, appearance, viewing history and optional PIN.
- [Move viewing history between devices using CSV or JSON](docs/WATCH-HISTORY.md) in the Beta 4 preview. No tracking service is required.

### Your sources, in one place

- Install compatible add-ons by manifest URL, including self-hosted ones on your own network, and manage their visibility and order.
- Ranked **Watch Now**, quality choices and **All sources**, with resolution, format, size and cache details when a provider supplies them, and filters to narrow the list.
- Debrid services, torrent streaming in builds with the streaming server, and Usenet through the services you configure.
- Plex, Jellyfin and Emby, plus network shares such as SMB and WebDAV.
- Your own live channels, playlists and guide data. What works depends on the provider and platform.
- Optional Stremio import and Trakt and SIMKL connections, separate from your VortX account.

VortX does not include a movie or television subscription. Add-ons and services can fail, return incomplete details or restrict content on their own. Use sources you are allowed to access.

### A player with room to adjust

- On Apple devices, the VortX Player with libmpv and AVPlayer, plus **AetherEngine** on Apple TV, on iPhone and iPad with iOS or iPadOS 18, and on Mac with macOS 15. Choose it in **Settings > Playback > Player engine**, for one source, or from the player's own settings. **Auto** is the default, and if AetherEngine cannot play a source, the VortX Player continues from the same position.
- On Android, the mpv or Media3 player, depending on the package.
- Audio and subtitle choices, language preferences, subtitle styling and timing, add-on subtitles, playback speed and aspect controls, and **Normal**, **Dialogue** and **Night** audio presets where the player supports them.
- Intro, recap and credit skipping when timings are available, episode navigation, Up Next and playback queues.
- Resume, source switching, playback details, seek previews and handing off to supported external players.
- **Keyboard shortcuts** in the player, such as **Space** or **K** to play and pause, **J** and **L** to seek, **C** for subtitles and **S** to skip.
- Downloads you can play offline from the title page, and a downloads folder of your choice on Mac.
- **Google Cast** from iPhone and iPad, and for compatible sources on Android.

HDR, Dolby Vision, surround sound, passthrough, AirPlay and Picture in Picture depend on the device, system, player, source and what your TV or speakers support. A format label is not a promise of the same output on every device.

## Accounts, sync and recovery

**A VortX account keeps your devices together.** It syncs profiles, settings, add-ons, Library and viewing progress through an end-to-end encrypted account copy. Some device settings and the sign-ins for local resources stay on each device.

- **Check sync:** on Apple, open **Settings > VortX account & sync** to see the last sync or choose **Sync now**. On Android, open **Settings > VortX Account**.
- **Back up:** on iPhone, iPad and Mac, **Settings > Backup & Restore** saves and restores backups and exports or imports your Library. On Apple TV, **Settings > Backup & Restore** uses a QR code and a phone or browser signed in to VortX.
- **Stremio:** connect under **Integrations > Stremio** or choose **Import from Stremio**. This is optional and separate from signing in to VortX.

### If your profiles do not open

Open **Tools** on the profile picker. It works without opening a profile, on Apple and Android.

1. **Export diagnostics first**, so the problem can be looked at before anything changes.
2. **Download an encrypted backup** of your account as it is now.
3. If the app offers it, **prepare a repaired copy**, review what would be replaced, then restore it.
4. **Verify** an uncertain restore, and check that your profiles, Library and add-ons load.

On Apple TV, scan the Tools QR code with a phone on the same home network to move backup files, then confirm the restore on the TV. Android uses the system file picker.

Please do not delete the app, your account data or saved passwords to make an error go away. A backup file, a local save and a finished cloud sync are different things, and exported backups are private. See [Help and diagnostics](docs/SUPPORT.md) for what to send when you report a problem.

## A look at VortX on Apple TV

These screenshots are from an earlier version of the Apple TV app. Controls and layouts in Beta 3 and on other devices look different in places.

### Home and details

![Apple TV Home with featured artwork and catalog rows, from an earlier version](docs/screenshots/home.png)

![Series detail page with resume and episode choices, from an earlier version](docs/screenshots/detail.png)

### Sources and playback

![Ranked source list with quality information, from an earlier version](docs/screenshots/streams.png)

![Apple TV player and playback controls, from an earlier version](docs/screenshots/player.png)

### Discover, Library and profiles

![Discover filters and catalog browsing, from an earlier version](docs/screenshots/discover.png)

![Library browsing, from an earlier version](docs/screenshots/library.png)

![Profile picker with separate viewer profiles, from an earlier version](docs/screenshots/profiles.png)

### Settings and add-ons

![Apple TV settings, from an earlier version](docs/screenshots/settings.png)

![Installed add-on management, from an earlier version](docs/screenshots/addons.png)

## Install and update

Start with the [installation guide](docs/INSTALLING.md). Download from the **official GitHub release**, check its version, and use the same app and signing setup when you update. You do not need to uninstall first.

Sign the iOS and tvOS IPAs with a compatible tool. On an Apple silicon Mac, drag VortX from the DMG into Applications. The app uses an ad hoc signature and macOS may warn you on first launch. [Check the package and follow the Mac steps](docs/INSTALLING.md#mac).

For the latest builds, use the [Android direct download](https://dl.vortx.tv/apk), [AltStore and SideStore source](altstore/README.md) or [GitHub releases](https://github.com/VortXTV/VortX/releases).

## Security and privacy

- The apps contact VortX account and catalog services, the add-ons and providers you set up, and any integrations you turn on. Playback contacts the media host you chose, or other peers when you play a torrent.
- Never post passwords, tokens, private source addresses, backup files or encryption keys in an issue.
- Checksums confirm that a download matches what was published, and the provenance file links each package to its source and build. Neither replaces trusting where you got the app.
- The VortX engine is not part of this public repository, so a complete shipping build cannot be made from this repository alone.

Report security problems through [private vulnerability reporting](https://github.com/VortXTV/VortX/security/advisories/new), not a public issue. See [SECURITY.md](SECURITY.md).

## Development and documentation

The Apple apps use Swift and SwiftUI, the VortX engine, libmpv through MPVKit, AVPlayer and AetherEngine. The Android app uses Kotlin and Jetpack Compose with the same engine. The [web app](webapp/README.md) plays in the browser and cannot do everything the apps can.

- [Searchable user guide](https://vortx.tv/docs/) · [Wiki](https://github.com/VortXTV/VortX/wiki) · [Documentation index](docs/README.md)
- [Installation](docs/INSTALLING.md) and [help and diagnostics](docs/SUPPORT.md)
- [Release artifacts](docs/RELEASE-ARTIFACTS.md) and [native packaging](docs/native-release-packaging.md)
- [Contributor engine and access](docs/CONTRIBUTOR-ENGINE.md) · [Building and source boundaries](docs/BUILDING.md)
- [Changelog](CHANGELOG.md), [roadmap](ROADMAP.md) and [contributing](CONTRIBUTING.md)

## Credits

- [Stremio](https://www.stremio.com/) and its contributors, for the add-on ecosystem and foundational work used by earlier versions.
- [mpv](https://mpv.io/) and [MPVKit](https://github.com/mpvkit/MPVKit), for the player.
- [nodejs-mobile](https://github.com/nodejs-mobile/nodejs-mobile), for the embedded runtime used by earlier releases. It is no longer included.
- [OrigamiSpace](https://github.com/OrigamiSpace), for QR sign-in, live playback, search, resume/watched controls, TV focus, release verification, Direct Links Only, Lite and continued community contributions.
- [jbecker-it](https://github.com/jbecker-it), for the player reliability work around pause handling, progress, seeking, audio and Continue Watching.
- [SkipDB](https://skipdb.tv) and TheIntroDB community, including [OrigamiSpace](https://github.com/OrigamiSpace)'s SkipDB work, for community skip data.
- Everyone who reports bugs, shares carefully redacted diagnostics, translates or contributes fixes.

See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for third-party notices. Credits for historical components do not imply those components remain in current packages.

## License and independence

The public application code is covered by the [license in LICENSE](LICENSE). The [contributor engine licence](ENGINE-BINARY-LICENSE.md) covers the compiled engine supplied separately to contributors. Third-party components retain their own licences. The VortX name and logo are covered separately by [TRADEMARK.md](TRADEMARK.md). Read [CONTRIBUTING.md](CONTRIBUTING.md) for the [CLA](CLA.md) requirement.

VortX is independent and is not affiliated with or endorsed by Stremio, Apple or any content provider. It is a client for sources you supply, not a content host. See the [legal and third-party add-on policy](docs/LEGAL.md).

[View Star History](https://www.star-history.com/#VortXTV/VortX&Date)
