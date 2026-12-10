# VortX roadmap

Where VortX is today, what is being built now, and roughly when the rest should arrive. The time windows are estimates, not promises, and they assume the fixes now being finished on top of 0.5.7 are released first. Each item ships when it works on the devices it is planned for, and the [changelog](CHANGELOG.md) lists what has actually been released.

## Done

Available now in [VortX 0.5.7](https://github.com/VortXTV/VortX/releases/tag/v0.5.7):

- Apps for Apple TV (VortX and VortX Lite), iPhone, iPad, Apple-silicon Mac and Android phones, tablets and TVs, plus the [web app](https://web.vortx.tv).
- VortX accounts with end-to-end encrypted sync, profiles with optional PINs, and **Tools** in the profile picker to back up, repair, restore and verify an account or export diagnostics.
- Cinematic Home, Discover, Library and Search, Continue Watching, For You rows, smart and nested Collections, saved playlists and **Surprise me** picks.
- Add-ons (including self-hosted ones), debrid services, torrents in builds with the streaming server, Usenet, Plex, Jellyfin, Emby, network shares and your own live channels.
- Ranked sources with quality details and filters, and player controls on Android TV that hide three seconds after your last press.
- AetherEngine as a player choice on Apple devices, add-on subtitles with automatic timing on the mpv player, audio presets and keyboard shortcuts.
- Playback queues, offline playback of downloads, Google Cast, Trakt and SIMKL, and optional Stremio import.

## In progress now (December 2026)

- **Fixes on top of 0.5.7.** Playback, subtitle, Usenet, sync and Top Shelf fixes, including player controls that hide three seconds after your last press on every device.
- **Subtitle timing you can see and fix.** Fix subtitle timing in seconds on every device: pick the line you just heard or tap twice, add your own subtitle file, see when VortX corrected the timing by itself, and get your timing back next time.
- **Usenet that remembers.** Usenet releases that turned out to be dead are remembered and marked, and ones that played fine are marked too, so you stop retrying broken releases.

## Early 2027

**Home**
- One home layout everywhere: arrange your home rows once and see them the same way on every device. Hide, move and rename any catalog per profile, with a separate order for search results.

**Player**
- Player upgrades on every device: switch between total time, time remaining and when a title ends (Apple devices already show the end time), an optional clock, press and hold to speed up, brightness and volume swipes on iPhone and iPad (Android phones already have them), and scroll to seek with a mouse or trackpad.
- Better sound and picture: dialogue boost and night mode saved per profile, centre and bass controls, volume boost, audio delay remembered for each headphone or speaker, sound format controls for receivers, and automatic anime upscaling when it helps.

**Usenet**
- Usenet playback checks a release before it starts, plays through tiny gaps, uses backup providers only when needed, and moves on to the next working release at the same spot if one fails.
- Set up Usenet with confidence: one button tests your providers and indexers, finds the best number of connections, shows how many searches you have left, and shows how well each provider and indexer performs.

**Sources**
- Cleaner source lists that match on every device: duplicate copies merge into one row, and detailed rules for movies, series and anime work the same everywhere, with a preview of what each rule hides.

**Profiles and devices**
- The account holder can set app settings for any profile or for everyone at once, lock the ones that matter, and choose which profiles may add or remove add-ons.
- Set up your TV from your phone: scan a code on the TV to send Usenet details, add-on links, keys and subtitle files, even when the phone is not on the same Wi-Fi.

## Spring 2027

**Subtitles**
- Subtitles your way: choose which subtitle types come first, set position, boldness, outline and opacity, import your own fonts, keep your choice per series on every device, and keep subtitles with your downloads.
- Automatic subtitle timing on every player and in the browser, checked against the whole film, including picture-based subtitles.

**Usenet**
- Usenet releases are checked in the background while you watch, and small damaged spots play through smoothly instead of stopping playback.
- Play Usenet releases packed in more archive formats, including encrypted, nested and oddly named ones, and play archive links offered by add-ons.
- More ways to play Usenet: built-in search for supported Usenet services, cloud downloads that start playing as soon as they are ready, and sending to your own download server.

**Sources**
- Source rows can show the real audio and subtitle tracks found in that exact file, marked as verified.
- Make source lists your own: custom badges and rules, a choice of row layouts, search inside the source list, and saved quick filters that follow you to every device.

## Later in 2027 and beyond

**Faster starts and Usenet**
- Faster, steadier starts: the quickest working copy wins, other copies of the same release are tried first if one stalls, and the next episode can be ready before you get there.
- Damaged Usenet releases are repaired while you watch, using the recovery data that comes with them.
- Dead releases reported by other viewers disappear from your list before you try them, without sharing anything about you.

**Subtitles**
- Subtitles get timed by listening to the dialogue, even when the video has no subtitle track to compare against.
- Subtitles that fit your exact video are marked, a better fitting one can be chosen for you, and timing fixes are shared so the next viewer gets them right away.
- Word-accurate subtitle timing from speech recognised on your device, including translated subtitles.

**Devices together**
- Use any of your devices as a remote for another: start a title on the TV from your phone, change tracks, and move playback between devices.
- Share links that open VortX straight to a title or episode, and external players get your subtitles and skip markers.
- Watch together with chat, reactions and who is ready, switch titles together, and chat from your phone while watching on the TV.
- Use a game controller across the app, and show what you are watching as your status in your chat app.

**Tracking, home and look**
- Track what you watch with tracking add-ons and list services: your lists appear in your library and your progress syncs, with a clear consent screen for each.
- A simple mode with fewer settings for anyone who wants it, and an idle screen on TVs that shows your shows and resumes with one press.
- Custom themes: change colours, shapes and depth across every app, share them by file, link or code, and add your own styles on the web.
- Optional content warnings at the start of a title, tied to profile age limits.

**Live TV and streams**
- Live TV upgrades: favourites, recent channels, channel numbers, previous channel, a preview above the guide, start over, catch-up and reminders.
- Play protected streams whose keys come from your add-ons.

## What some devices cannot do

A few of these features cannot work everywhere, and we would rather say so now:

- **Usenet in a web browser.** A web page cannot open the connections Usenet needs, so the Usenet items above come to the VortX apps, not to [web.vortx.tv](https://web.vortx.tv). Some of them also need the built-in streaming server, which VortX Lite on Apple TV does not include.
- **Other browser limits.** A browser cannot send Dolby or DTS sound to a receiver unchanged, cannot change screen brightness with a swipe, and has no offline downloads.
- **Apple TV limits.** Apple TV has no file picker, so you send your own subtitle files from a phone instead. Live TV reminders on Apple TV appear inside the app rather than as system notifications.
- **Chat app status.** Apple TV and web browsers cannot show your status in a chat app directly; another of your signed-in devices shows it for them.

## Suggest or report

Use [Discussions](https://github.com/VortXTV/VortX/discussions) for ideas and [Issues](https://github.com/VortXTV/VortX/issues) for bugs. For a problem, include the installed version and build, your device, the steps that cause it and a diagnostic export, checked first for anything private. See [Help and diagnostics](docs/SUPPORT.md).
