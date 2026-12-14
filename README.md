<p align="center">
  <strong><a href="docs/CONTRIBUTOR-ENGINE.md">Contributor engine</a></strong> · Request an invite to build and test the Apple or Android app locally.
</p>

<p align="center">
  <img src="docs/vortx-banner.svg" width="560" alt="VortX">
</p>

<p align="center">
  <strong>Everything. VortXed.</strong><br>
  Your library, your sources, your screen.
</p>

<p align="center">
  <a href="https://github.com/VortXTV/VortX/releases/latest"><img src="https://img.shields.io/github/v/release/vortxtv/VortX?label=latest&color=4c8dff" alt="Latest release"></a>
  <a href="https://github.com/VortXTV/VortX/releases"><img src="https://img.shields.io/github/downloads/vortxtv/VortX/total?color=4c8dff" alt="Downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/vortxtv/VortX?color=4c8dff" alt="License"></a>
  <img src="https://img.shields.io/badge/platforms-tvOS%20%C2%B7%20iOS%20%C2%B7%20iPadOS%20%C2%B7%20macOS%20%C2%B7%20Android%20%C2%B7%20Web-4c8dff" alt="Platforms">
</p>

# VortX

VortX is a media app for **Apple TV, iPhone, iPad, Mac, Android phones, tablets and TVs**, with a **web app** in your browser. Bring your add-ons, debrid and Usenet services and personal media servers, pick a source and keep your profiles, Library and progress together with a VortX account.

**VortX is Apple first.** Android is available as a technical preview, so expect missing features and rough edges compared with the Apple apps.

**[Download VortX](https://github.com/VortXTV/VortX/releases/latest)** · **[Installation guide](docs/INSTALLING.md)** · **[Web app](https://web.vortx.tv)** · **[Website](https://vortx.tv)** · **[Report a problem](docs/SUPPORT.md)** · **[Community](https://www.reddit.com/r/Vortx)**

## VortX 0.5.8 Beta 2

**[Download Build 306](https://github.com/VortXTV/VortX/releases/tag/v0.5.8-beta.2)** for Apple TV, iPhone, iPad, Mac and Android. See the [full Beta 2 notes](docs/releases/0.5.8-beta.2.md) for device support, fixes and performance measurements. The previous stable release is [0.5.7, Build 302](https://github.com/VortXTV/VortX/releases/tag/v0.5.7).

- **Watch Party** lets you browse together, chat and follow the host’s playback. Each viewer chooses their own stream.
- **Next** looks for the add-on, release, quality and audio you last chose, including changes you made during an episode.
- **Sources** lets you search release names, customise badges and expand results from one add-on.
- **Playback controls** fit smaller screens. Apple devices process large account updates in the background, and Android reuses sorted results when the list stays the same.

Building the app? [Request a contributor engine kit](docs/CONTRIBUTOR-ENGINE.md) for Apple or Android. An invitation includes the compiled libraries, compatibility details and verification steps.

## Watch Party

Sign in with an adult profile and open **Watch Party** to start a room or join with a private invitation. On TV, look beside **Surprise me** on Home or after **Settings** in the menu. On a phone, tap the two-person icon in the top bar. You can also open Watch Party in the player.

1. **Invite friends.** Share the link privately. It contains the room key and lasts up to 30 minutes. On TV, **Pair by phone** lets you enter a friend’s invitation on your phone.
2. **Pick a title.** Guests see the host’s choice and use their own sources. Choose the same cut at 1× speed. The host controls playback.
3. **Turn on chat** to show or hide the chat panel during playback. Choose a nickname and change it whenever you like. Closing the panel keeps you in the room.
4. **Use your phone.** Choose **Chat on phone**, scan the code and compare the six digits before approving. Hosts can choose **Chat & controls**. Guests can chat. After locking the phone, return to the same tab to reconnect.

To leave and hide the controls on this device, turn off **Watch Party** in Appearance settings (**Show Watch Party** on Android). See the [room and pairing guide](docs/releases/0.5.8-beta.2.md#watch-party) for expiry, privacy and how to resume a party.

## Choose your download

| Device | Package | Minimum system |
| --- | --- | --- |
| iPhone and iPad | `VortX-iOS-<tag>-ci.ipa` | iOS or iPadOS 16 |
| Apple TV | `VortX-tvOS-<tag>-ci.ipa` (VortX) or `VortX-tvOS-lite-<tag>-ci.ipa` (VortX Lite) | tvOS 18 |
| Mac with Apple silicon | `VortX-macOS-<tag>-ci.dmg` | macOS 14 |
| Android phone, tablet and TV | `...-mpv-universal.apk` (mpv player) or `...-play-media3-universal.apk` (Media3 player) | Android 8.0 (API 26) |
| Any modern browser | [web.vortx.tv](https://web.vortx.tv), nothing to install | |

The Apple IPAs need a sideloading tool that can sign them. Apple has not checked the Mac app, so macOS warns you the first time you open it; the [Mac guide](https://github.com/VortXTV/VortX/wiki/Install-on-Mac) shows how to get past that. Each Android APK contains both the phone and the TV interface, so there is no separate phone or TV download. The `.aab` file is for store distribution and cannot be installed directly.

### Apple TV: VortX or VortX Lite?

| | VortX | VortX Lite |
| --- | --- | --- |
| Direct links and sources resolved by a debrid service | Yes | Yes |
| Built-in streaming server for torrents and magnets | Yes | No, Direct Links Only is always on |
| Top Shelf on the Apple TV Home Screen | Yes | No |
| Best for | Playing every kind of source | Sources that already arrive as direct links |

VortX also offers **Direct Links Only** in Settings. A direct link does not guarantee privacy, availability or permission to view the content. VortX and VortX Lite are separate apps: installing one does not replace the other or move its device settings.

### Android editions

Download [Beta 2 Full with mpv](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.2/VortX-0.5.8-full-mpv-universal.apk) or [Beta 2 Play with Media3](https://github.com/VortXTV/VortX/releases/download/v0.5.8-beta.2/VortX-0.5.8-play-media3-universal.apk).

Both Android packages run on phones, tablets and Android TV. The mpv package uses the mpv player and can also use Media3. The Media3 package uses only Android's Media3 player. Keep the same package and signer when you update.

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

These screenshots are from an earlier version of the Apple TV app. Controls and layouts in Beta 2 and on other devices look different in places.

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

On Mac, drag VortX from the DMG into Applications. If macOS blocks the official download, use **System Settings > Privacy & Security > Open Anyway**, or clear the download flag with:

```sh
xattr -dr com.apple.quarantine /Applications/VortX.app
```

This only removes the download flag. It does not notarize the app or prove that it is safe.

For the current version, use the [Android direct download](https://dl.vortx.tv/apk) or add the [VortX source](https://vortx.tv/altstore.json) to AltStore. To get a specific version or keep your existing Android edition, use the links on its [GitHub release page](https://github.com/VortXTV/VortX/releases).

## Security and privacy

- The apps contact VortX account and catalog services, the add-ons and providers you set up, and any integrations you turn on. Playback contacts the media host you chose, or other peers when you play a torrent.
- Never post passwords, tokens, private source addresses, backup files or encryption keys in an issue.
- Checksums confirm that a download matches what was published, and the provenance file links each package to its source and build. Neither replaces trusting where you got the app.
- The VortX engine is not part of this public repository, so a complete shipping build cannot be made from this repository alone.

Report security problems through [private vulnerability reporting](https://github.com/VortXTV/VortX/security/advisories/new), not a public issue. See [SECURITY.md](SECURITY.md).

## Development and documentation

The Apple apps use Swift and SwiftUI, the VortX engine, libmpv through MPVKit, AVPlayer and AetherEngine. The Android app uses Kotlin and Jetpack Compose with the same engine. The [web app](webapp/README.md) plays in the browser and cannot do everything the apps can.

- [Documentation index](docs/README.md)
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

The public application code is covered by the [license in LICENSE](LICENSE). The [contributor engine licence](ENGINE-BINARY-LICENSE.md) covers the compiled engine supplied separately to contributors. Third-party components retain their own licences. The VortX name and logo are covered separately by [TRADEMARK.md](TRADEMARK.md). Contributions require the [CLA](CLA.md); see [CONTRIBUTING.md](CONTRIBUTING.md).

VortX is independent and is not affiliated with or endorsed by Stremio, Apple or any content provider. It is a client for sources you supply, not a content host. See the [legal and third-party add-on policy](docs/LEGAL.md).

[View Star History](https://www.star-history.com/#VortXTV/VortX&Date)
