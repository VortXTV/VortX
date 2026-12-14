# VortX roadmap

The [changelog](CHANGELOG.md) lists public releases. The beta section below describes what is ready for testing in the 0.5.8 code. The dates for the remaining work are estimates.

## Done

Available now in [VortX 0.5.7](https://github.com/VortXTV/VortX/releases/tag/v0.5.7):

- Apps for Apple TV (VortX and VortX Lite), iPhone, iPad, Apple-silicon Mac and Android phones, tablets and TVs, plus the [web app](https://web.vortx.tv).
- VortX accounts with end-to-end encrypted sync, profiles with optional PINs, and **Tools** in the profile picker to back up, repair, restore and verify an account or export diagnostics.
- Cinematic Home, Discover, Library and Search, Continue Watching, For You rows, smart and nested Collections, saved playlists and **Surprise me** picks.
- Add-ons (including self-hosted ones), debrid services, torrents in builds with the streaming server, Usenet, Plex, Jellyfin, Emby, network shares and your own live channels.
- Ranked sources with quality details and filters, and player controls on Android TV that hide three seconds after your last press.
- AetherEngine as a player choice on Apple devices, add-on subtitles with automatic timing on the mpv player, audio presets and keyboard shortcuts.
- Playback queues, offline playback of downloads, Google Cast, Trakt and SIMKL, and optional Stremio import.

## In the 0.5.8 beta code

The checked items have app controls or visible results on the devices listed. Availability depends on the installed build. The web app rolls out separately.

- [x] **Remember Usenet results.** On Apple devices and Android, eligible sources show **Played fine** or **Unavailable** when VortX has evidence. An untested release keeps its normal label.
- [x] **Search inside Sources.** Find a result by typing in the source list on Apple devices, Android and the web. Choose Classic, Plain or Tinted badges without changing the order.
- [x] **Choose what the player clock shows.** Choose total length, time left or finish time in the player. You can also show the current time on Apple devices, Android and the web.
- [x] **Speed up temporarily.** Hold the picture on iPhone, iPad, Mac, Android touch screens and the web, or hold **H** on Mac and the web. Release to return to your original speed.
- [x] **Swipe or scroll in the player.** On iPhone and iPad, turn on swipes to adjust brightness on the left and player volume on the right. The web player has an optional volume swipe on the right where the browser allows it. Scroll to seek on iPad with a pointer, Mac and the web.
- [x] **Test one Usenet indexer.** On Apple devices and Android, check the connection and choose how that indexer searches. The check can use up to two requests, including one search.
- [x] **Use a game controller.** Control playback on Apple devices, Android and the web. On iPhone, iPad and Mac, open the navigation menu to switch tabs. Web players also support browsing and Back.
- [x] **Choose an idle screen.** On Apple TV and Android TV, turn on Ambient screen and press Select on a Continue Watching slide to resume an eligible title. On iPad and Mac, choose **Ambient clock on Home** to show the time without watch history.
- [x] **Find a live channel again.** Save favourites, revisit recent channels and get in-app reminders while Live TV is open. Preview current and next programmes when the guide has listings.
- [x] **Move between live channels.** On Apple devices, Android and the web, use Previous or Next while watching an eligible channel opened from Live TV. Choose the source for the next station before it starts.
- [x] **Save a sound preset.** On Apple devices and Android Full with the mpv player, save one supported preset for your profile on this device. Recall it when you want it. Saving a preset does not turn on automatic recall.

## In progress now (December 2026)

- **Playback and sync reliability.** Check playback, subtitles, Usenet, account sync and Top Shelf on each device. Player controls should hide after three seconds during playback and stay visible while you use a menu.
- **Subtitle timing.** Bring the line picker, two-tap timing, file import and saved corrections to more players. The tools available today depend on the player and the device.

## Early 2027

**Home**
- One home layout everywhere: arrange your home rows once and see them the same way on every device. Hide, move and rename any catalog per profile, with a separate order for search results.

**Player**
- Add more sound and picture controls, including separate centre and bass levels, volume boost on more players, audio delay for each output, receiver format controls and automatic anime upscaling when it helps.

**Usenet**
- Usenet playback checks a release before it starts, plays through tiny gaps, uses backup providers only when needed, and moves on to the next working release at the same spot if one fails.
- Test providers and indexers together, tune the number of connections, show how many searches are left and compare performance.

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
- Sync saved quick filters across devices, add more row layouts and extend custom badge rules beyond the current style and colour controls.

## Later in 2027 and beyond

**Faster starts and Usenet**
- Try the fastest working copy first and prefer another copy of the same release if it stalls. Expand early preparation beyond the eligible next episodes VortX can prepare today.
- Damaged Usenet releases are repaired while you watch, using the recovery data that comes with them.
- Dead releases reported by other viewers disappear from your list before you try them, without sharing anything about you.

**Subtitles**
- Subtitles get timed by listening to the dialogue, even when the video has no subtitle track to compare against.
- Subtitles that fit your exact video are marked, a better fitting one can be chosen for you, and timing fixes are shared so the next viewer gets them right away.
- Word-accurate subtitle timing from speech recognised on your device, including translated subtitles.

**Devices together**
- Use any of your devices as a remote for another: start a title on the TV from your phone, change tracks, and move playback between devices.
- Expand episode links and external-player handoff to include subtitles and skip markers on more devices. Apple users can already choose to share a public WebVTT subtitle with Infuse.
- Watch Party is in beta testing on Apple and Android. You can pair a phone for chat, and hosts can also use it as a remote. Reactions, a ready check and switching titles together are still planned.
- Extend controller navigation to more screens and add an opt-in way to show what you are watching in a chat app.

**Tracking, home and look**
- Track what you watch with tracking add-ons and list services: your lists appear in your library and your progress syncs, with a clear consent screen for each.
- A simple mode with fewer settings for anyone who wants it.
- Custom themes: change colours, shapes and depth across every app, share them by file, link or code, and add your own styles on the web.
- Optional content warnings at the start of a title, tied to profile age limits.

**Live TV and streams**
- Add a preview above the guide, restart live programmes and support catch-up with more providers. The Android trial for completed Jellyfin recordings covers only eligible originals.
- Play protected streams whose keys come from your add-ons.

## What some devices cannot do

The features below depend on how each device connects to services and lets you control playback.

- **Usenet in a browser.** The web app can remember whether a web link played. Direct Usenet connections require a native app. Some Usenet features also need the built-in streaming server, which VortX Lite on Apple TV leaves out.
- **Other browser limits.** The VortX web player does not pass Dolby or DTS sound through to a receiver, change screen brightness with a swipe or offer offline downloads.
- **Apple TV.** The Apple TV player has no local subtitle file picker. Sending your own subtitle files from a phone is planned. Programme reminders appear inside Live TV.
- **Chat app status.** We plan to let you share what you are watching on Apple TV or the web through a companion app on another signed-in device.

## Suggest or report

Use [Discussions](https://github.com/VortXTV/VortX/discussions) for ideas and [Issues](https://github.com/VortXTV/VortX/issues) for bugs. For a problem, include the installed version and build, your device, the steps that cause it and a diagnostic export, checked first for anything private. See [Help and diagnostics](docs/SUPPORT.md).
