# Changelog

Notable VortX changes, newest first, for Apple TV, iPhone, iPad, Mac and Android. Dated entries show when a release was published.

What is planned next is in [ROADMAP.md](ROADMAP.md). To request a feature or report a bug, start a [GitHub Discussion](https://github.com/VortXTV/VortX/discussions) or [open an issue](https://github.com/VortXTV/VortX/issues).

## 0.5.8 Beta 5 (Build 314)

[Download the Apple and Android packages](https://github.com/VortXTV/VortX/releases/tag/v0.5.8-beta.5) · [Full release notes](docs/releases/0.5.8-beta.5.md) · [Known issues on Discord](https://discord.com/channels/1349583288917950494/1582443026368827573)

Beta 4 was never released. Everything planned for it is in this beta. Android remains a technical preview.

### New

- **Save an audio delay for your speakers.** Set it once for a Bluetooth speaker or soundbar, for this profile or for all profiles. Apple and Android.
- **Browse while watching.** Look through episodes, change seasons or find the next film in a collection without leaving the video.
- **Pick a source from Continue Watching.** If no release fits any more, Apple devices offer you the source list.
- **Let Home move on by itself on Apple TV.** Trending titles, new releases and what you’re watching take turns every 20 seconds.
- **Arrange Home.** Move, hide or pin rows and group catalogues into folders.
- **Take your history with you.** Export it as CSV or JSON, or preview an import before anything changes.
- **Save data.** Pause automatic trailers always or only on metered connections. Seek previews and the next episode carry on.

### Changed

- **Next starts at the beginning. Picking an episode resumes it.**
- **Title pages stay readable during a trailer.** Only Home and Discover fade.
- **AetherEngine plays Dolby Vision first** on Apple devices if the player is on Auto and your screen supports it. A player you chose yourself stays.
- **Trailer sound, matching the frame rate, the player clock, captions after a rewind and suggestions at the end** start switched on where supported. A setting you changed yourself stays as it is.
- **Time it by ear** is now called **Sync a spoken line**.

### Fixed

- **Next keeps your release**, also when its language label is missing or its link has changed.
- **Next understands other ways of counting**, such as episode 144 for Season 7, Episode 2.
- **The end of an episode leads to the next one**, also after Skip Credits or a jump of your own.
- **Search can put a series before the films made from it.**
- **Dolby Vision in AVPlayer** stays on while seek previews are made.
- **Account sync leaves playback alone.** It could stop an episode or lose the prepared next one.
- **A link that dies in the middle** is replaced and playback goes on where it stopped.
- **Continue Watching opens the episode you left**, at the place where you stopped.
- **Trailers** could stop after about a minute, freeze or lose their sound.

## 0.5.8 Beta 3 (Build 307)

[Download the Apple and Android packages](https://github.com/VortXTV/VortX/releases/tag/v0.5.8-beta.3) · [Full release notes](docs/releases/0.5.8-beta.3.md) · [Known issues on Discord](https://discord.com/channels/1349583288917950494/1582443026368827573)

- **New** — Eligible episodes can preload with six minutes left. Watch Party adds phone chat recovery and TV track selection from an approved phone.
- **Changed** — Play Next and the countdown share a prepared video. Player controls have more room and stronger contrast.
- **Fixed** — A visible Skip Intro button could miss a press. Choosing Play Next as the countdown ended could discard the prepared video.

## 0.5.8 Beta 2 (Build 306)

[Read the full release notes](docs/releases/0.5.8-beta.2.md) for pairing instructions, platform differences, performance measurements and [contributor engine access](docs/CONTRIBUTOR-ENGINE.md).

### Watch Party

- Start a party on Home or in the player. Choose a film or episode together and change titles without leaving the room. Everyone plays their own stream at 1×.
- Share an invite privately. It carries the room key and lasts up to 30 minutes. Hosts can resume the room on the same device and profile for up to 24 hours from creation.
- Show or hide chat during playback. Set a nickname for this profile or change it on a paired phone. Return to the same tab after a screen lock to reconnect.
- Scan **Chat on phone** and compare all six digits. Hosts can approve **Chat & controls** to play, pause or jump ten seconds. Guests can pair for chat.
- Turn off Watch Party in Appearance settings to leave the room and hide the controls on this device.

### Player and navigation

- Open Watch Party directly from the bottom row on Apple TV. Time labels no longer cover the picture with a solid box in normal contrast mode.
- On iPhone and iPad, the player uses icons and moves extra controls into a menu. The chat panel adapts to the available space.
- Use Tools before picking a profile on iPhone. We fixed crashes in Settings and playback, prevented broken episode button labels and made room to scroll All sources above the menu.
- Apple TV and Mac menus use clear glass with a light shadow. Large account updates run off the Apple UI thread. Android avoids sorting the same sources repeatedly.

### More changes

- **Find a source faster.** Search by release name, change the colours and details shown on source badges and compare audio languages, quality and file size.
- **Check the time.** Choose Total, Time left or Ends at. The finish estimate on Apple devices now accounts for playback speed.
- **Share a title.** Scan a QR code on Apple TV to open the public title page on your phone. On iPhone, iPad or Mac you can also choose an alternate trailer when one is available.
- **Change live channels** from the player. Open the programme guide to check what’s on and set a reminder.

### Fixed

- **Stremio import on Apple devices.** VortX now waits for your add-ons to finish syncing before importing your library and watch history. If the backup is still pending, let it finish and choose Refresh Stremio import. Your connection stays saved. [#302](https://github.com/VortXTV/VortX/issues/302)
- **Next episode stays with your source.** Autoplay and Next look first for the add-on and release you were watching. If that release has no next episode or its add-on does not answer, VortX takes the best other source of the same kind at your resolution or higher. After a cached, usenet or direct stream, autoplay won’t start a peer-to-peer torrent. The source list opens only when no source qualifies. The add-on you were watching gets extra time to answer: up to 40 seconds while the next episode is prepared in the background, or 25 seconds when it was not prepared ahead. Other add-ons keep their usual time. VortX now remembers the source that is actually playing, so an earlier pick of another release no longer steers the next episode. You can still pick any source yourself.
- **The player checks picture quality.** When the player moves on to the next episode, at the end of an episode or when you press Next, it checks the picture size against the resolution you were watching. If a file labelled 1080p actually plays at 480p, the player tries one other qualifying source. If none is left, it says why and you can choose another source. Episodes you start with Watch Now, Up Next on Home or Random Episode are not checked, and a 2560x1080 widescreen episode counts as 1080p.
- **Sync Now handles uploads already in progress.** If an upload is still running when you tap Sync Now, Settings says your changes are still waiting to sync, and the running upload sends them when it finishes.
- **Pressing Next early on Apple TV keeps a torrent going.** If the next episode's torrent was still getting ready, it keeps the peers it had already found instead of starting again from nothing.
- **Android sign-in, fixed in beta 1.** Signing in on Android phones and TVs finishes again for accounts whose backup was made on vortx.tv, such as a new account that created or joined a family group there.

## 0.5.8 beta 1 - Subtitle timing, usenet memory and a Top Shelf spotlight - 2026-12-11

Build 303 for Apple TV, iPhone, iPad, Mac and Android phones, tablets and TVs. This beta shows and fixes subtitle timing, remembers which usenet releases work, brings a spotlight to the Apple TV Top Shelf and gives source rows clearer quality, range and audio details. The web app gets the matching changes with its next update.

### New

- **Automatic subtitle timing you can see.** With VortX Player, add-on, community and your own subtitles are checked against the video's own subtitle track and lined up by themselves, and a short notice says what changed, such as "Subtitle timing corrected: +1.5 s". The **Sync** section of the subtitle menu is now **Timing**, with a status line such as "Corrected automatically: +1.5 s", "Checked: already in time" or "Original timing: cannot check this video". Turn it off with the new **Automatic subtitle timing** switch in Settings. Timing you set yourself is always kept. Automatic timing runs on Apple TV, iPhone, iPad, Mac and the Android mpv build; the Timing section and the switch are in every Apple and Android app, and other players show "Original timing: this player can't check".
- **Subtitle timing tools.** Next to the Earlier and Later steps, **Match a line I heard** lets you pause as a line starts and pick it, **Time it by ear** lets you mark the sound and the subtitle, and **Frame rate fix** retimes subtitles that drift, for example from 25 to 23.976 fps. A timing you set is saved for that one subtitle, per profile, on this device. Earlier and Later now also work on the Android Media3 player. Apple TV, iPhone, iPad, Mac, Android and the web app; on Apple devices Frame rate fix needs VortX Player.
- **Add your own subtitle file.** **Add subtitle file** at the end of the subtitle list opens the file picker for SRT, VTT and ASS files up to 8 MB. On Mac and the web you can also drop a file on the player. The file stays on your device. iPhone, iPad, Mac, Android phones and tablets, Android TV with a file picker, and the web app.
- **Subtitles follow you through a series.** Turning subtitles on or off, or picking a track, carries over to the next episode of the same show for that profile. If the next file lacks your language, VortX looks for it in add-on and community subtitles. Movies keep your global subtitle settings. Apple TV, iPhone, iPad, Mac and Android.
- **Subtitle timing in the web player.** The Subtitles menu gains a Timing group with the steps, the timing tools and **Add subtitle file**. It keeps up to 3 add-on subtitles per language and shows each one as soon as it is ready.
- **Usenet releases remembered.** A usenet release missing on all your providers is marked **Unavailable** and listed last for 30 days, never hidden, and one that played is marked **Played fine** for 14 days. The Watch button and automatic picks skip unavailable releases while another source is left, adding or changing a usenet server clears the Unavailable marks, and **Forget remembered releases** in Usenet settings clears everything. A release missing on your providers can still play through TorBox if you use it. Apple TV, iPhone, iPad, Mac and Android; VortX Lite shows Played fine only. The web app marks add-on usenet links that failed to load twice as Unavailable and links that played as Played fine, with **Forget remembered releases** in Settings > Usenet.
- **Top Shelf spotlight on Apple TV.** The Top Shelf can show one large title at a time with wide artwork: what you are watching first, then recommendations from your For You interests or the catalog, each with a label such as **Up Next** or **Continue Watching · 12 min left**. On a recommended title, the first button opens its page and plays its trailer when it has one. **Settings > Appearance** adds **TV Home screen style** (Spotlight or Rows) and **Recommended on the TV Home screen**. VortX on Apple TV.
- **Clearer source rows.** Rows show an edged quality pill, up to two range pills (DV, HDR10+, HDR10, HDR) and an audio pill such as ATMOS 7.1 or DTS-HD MA. Apple TV, Mac, Android and the web app add a quiet line with codec, size, seeders and audio languages, yours first. Screen readers hear the formats spelled out, and a source with no known resolution no longer shows a made-up quality pill.
- **The Mac pointer hides with the player controls** and comes back when you move the mouse. Thanks to Untimed4598.

### Changed

- **Player controls hide after 3 seconds** on every device ([#297](https://github.com/VortXTV/VortX/issues/297)). On Apple TV, Back (Menu on older remotes) first hides the controls and a second press leaves the player. On Android TV, Escape hides the controls. Thanks to Untimed4598 for the first-press hide on Apple TV and Android TV.
- **Watch progress syncs when you pause, close or leave the player** instead of every few minutes during playback, which removes picture hitches. A pause of 30 seconds or more, closing the player or sending the app to the background uploads your position, and so does quitting the Mac app mid-play. Apple TV, iPhone, iPad and Mac.
- **Sources arrive sooner.** Title and episode pages ask eight add-ons at once instead of four, and on Apple devices an add-on that just failed waits behind the healthy ones. Apple and Android.
- **The next episode is ready sooner** on iPhone, iPad and Mac, Up Next on Home can start it directly, and a resumed video opens straight at your position.
- **Subtitle delays stay on the device where you set them** instead of syncing between Apple devices. Delays saved by earlier versions are still read.
- **TorBox Search is off for now** on Apple devices, because it slowed title pages.
- **Glass on Apple devices.** On iOS 26, macOS 26 and tvOS 26, Liquid Glass stays on Play buttons and floating controls, and player overlays, panels, cards and rows return to the VortX frosted look. Apple TV 4K (1st generation) and Intel Macs use the frosted look everywhere, and Increase Contrast or Glass and blur set to Off give solid surfaces with no glows.
- **iPhone and iPad follow Keep playing in background with AetherEngine too.** With it off, AetherEngine no longer keeps the sound going after you leave the app. iPhone and iPad with AetherEngine.
- **Several Settings notes say VortX Player** instead of naming the components behind it, and VortX Lite explains that it plays usenet through TorBox only.

### Fixed

- **Subtitles turn on and off without a stall.** With VortX Player on Apple devices and the Android mpv build, switching an embedded subtitle on or off no longer rebuffers for a few seconds. On Apple devices, hidden subtitles also stay hidden after the player recovers.
- **Subtitles with lines that start together** keep every line when VortX lines them up.
- **Clear reasons when a usenet release will not play.** You now see the cause, such as the indexer's download limit, an API key problem, a removed release, an incomplete NZB or a provider timeout. On iPhone, iPad, Mac and VortX on Apple TV, NZB rows that TorBox has cached play from TorBox and fall back to your own providers once, and an indexer that refused a download sorts lower for that title for the rest of the day.
- **More usenet releases play.** The updated engine plays NZBs whose part numbers have gaps or repeats, up to the first missing part, ignores a broken extra file such as a sample, connects faster to providers whose first address does not answer and keeps its connection after a missing article.
- **Episode sources no longer come up empty** after a background sync or a profile switch on Apple TV, iPhone, iPad and Mac.
- **Stremio import works with an ordinary Stremio account** on Apple TV, iPhone, iPad and Mac ([#304](https://github.com/VortXTV/VortX/issues/304)). Add-ons without a public https address, such as Local Files, are skipped, and a device that is not signed in to VortX asks you to sign in first.
- **Far seeks in Dolby Vision MKVs are faster** when AVPlayer plays them on Apple devices, and a slow server no longer drops the picture to HDR10 after a seek.
- **Smoother Mac playback.** The player redraws less, Home stays still behind the player, and the High Quality preset uses lighter scaling on 4K.
- **Top Shelf rows are back on more Apple TVs.** If your re-signed copy has shown only the static Top Shelf banner since 0.5.6 beta 14, your rows show again. The app icon on iPhone, iPad, Mac and Apple TV and the Top Shelf art show the whole X ([#303](https://github.com/VortXTV/VortX/issues/303)).
- **Signing in on Android phones and TVs finishes again** for accounts whose backup was made on vortx.tv, such as a new account that created or joined a family group there. Before, every merge choice failed and Android kept asking you to try again. The failed-sync notice now appears only for real problems.
- **The web app ranks sources by your saved source-type order** (Debrid, Usenet, Torrent and Direct), and Compact source rows now works on Android TV.
- **Source details read more accurately.** Your own media server rows read Direct, never Cached, release names read HDR10+, DTS-HD MA, H.264 and channel counts correctly, and audio languages ignore title words and subtitle tags.
- **Web player update.** In HLS streams, subtitles no longer stop loading for the rest of a session after one subtitle segment fails, some live-stream and seeking stalls are fixed, and Escape closes one open menu at a time before closing the player.

### Privacy and security

- **Signing out forgets this device's playback memory** on Apple devices: the source each title last played, prepared next-episode picks, your subtitle timings and per-series subtitle choices, and remembered usenet releases, which the VortX engine forgets too. On Android, signing out forgets your subtitle timings, and the last played source, per-series subtitle choices and remembered usenet releases belong to the account that saved them.
- **Downloads belong to the account that started them** on Apple devices. Signing out pauses that account's unfinished downloads until it signs in again, and if a different account signs in they are cancelled. Finished downloads stay playable.
- **Top Shelf and protected profiles.** A profile with a PIN stays off the TV Home screen unless you choose Show, Kids profiles get no recommendations, and signing out clears the shelf.
- **Your own subtitle files never leave the device**, and Apple devices share a subtitle timing with the community only when it is a plain delay you set yourself.
- **Exported diagnostics hide email addresses** on Apple TV, iPhone, iPad and Mac.
- **Safer connections and replies.** Android refuses a set of compromised certificates, and the VortX engine rejects malformed add-on replies instead of crashing.

## 0.5.7 - Account Recovery, Offline Playback and Better Browsing - 2026-11-17

Build 302 for Apple TV, iPhone, iPad, Mac and Android phones, tablets and TVs. This release brings together the changes since 0.5.5, including profile recovery tools, AetherEngine on more Apple devices, saved playlists, better add-on and subtitle handling, and playback straight from your downloads.

### Fixed

- **Older profiles that stalled at sign-in ([#262](https://github.com/VortXTV/VortX/issues/262), [#263](https://github.com/VortXTV/VortX/issues/263), [#265](https://github.com/VortXTV/VortX/issues/265)).** Recovery reads tagged names and titles such as `[RD] [4K]` and keeps valid older values. An unreadable saved preference is set aside in the repaired copy, and a name that cannot be read shows as "Untitled". Your original encrypted backup is kept, and recovery tells missing data apart from an unreadable copy.
- **Accounts that stopped partway through setup or restore ([#263](https://github.com/VortXTV/VortX/issues/263)).** Apple and Android can reopen a matching local account from the signed-in backup. Android brings back the choice to merge, use account data or keep device data. A queued upload stays queued, and local edits survive a request to sign in again.
- **First sign-in for accounts made on the website.** The apps look for an existing backup and its profiles before creating a first one. If another device writes during setup, the app checks the newer copy and carries on with the matching account.
- **Staying signed in.** Apple and Android renew a VortX session while you use it and keep the new one. Android keeps a saved session through a realtime connection failure. When a fresh sign-in is needed, profiles and Library show how to continue.
- **Android account setup and Add-ons ([#270](https://github.com/VortXTV/VortX/issues/270), [#277](https://github.com/VortXTV/VortX/issues/277)).** Sign-in, profile setup and sync do more of their work away from the screen. If setup needs attention, Add-ons opens VortX Account and keeps the manifest URL you entered.
- **Mac password and QR sign-in ([#296](https://github.com/VortXTV/VortX/issues/296)).** The app can save your sign-in when the streaming server has already created the app's support folder.
- **QR approval and retry.** On Android, a temporary lookup failure after approval can be retried, and you can keep using the same code.
- **Settings and Watchlist dates from other devices.** On Apple, settings saved in a browser sync correctly, including For You and collection rules. Watchlist times saved by another device are read correctly.
- **Encrypted backups.** Cloud reads accept larger backups and keep your account's encryption format. Incomplete repairs and reads keep the last complete copy, newer edits, pending history and unknown saved fields.
- **Switching accounts and profiles.** A late catalog, episode, source, settings, Continue Watching or Watch Stats response stays with the account and profile that asked for it. Live updates and progress sync keep working for the profile you select.
- **Stremio library and history ([#267](https://github.com/VortXTV/VortX/issues/267)).** Connected Stremio accounts bring saved titles and eligible watched history into the Library, and Library, Continue Watching, filters, search and title pages all use the same result. Removed titles stay removed, movies and series that share an ID keep separate resume points, **Refresh Stremio import** works after reopening the app, and an interrupted import can retry.
- **Trakt connection and renewal ([#187](https://github.com/VortXTV/VortX/issues/187), [#271](https://github.com/VortXTV/VortX/issues/271)).** Compressed connection replies are accepted. When another device has just renewed a shared Trakt session, the app waits for it before asking you to sign in again. Watched history reads every page before replacing the saved list.
- **SIMKL and provider updates.** A cancelled refresh keeps the last complete history. On Android, pending Watchlist changes retry under the account that made them, and debrid and Usenet credential edits stay with the account whose settings you opened.
- **Recovery Tools on Apple.** Mac opens the panel at a usable size. On Apple TV, **Back**, backup actions and **Diagnostics** are within reach of the remote. Cancelling a file choice returns control, messages explain the next step, and a sole profile can open Tools, including a PIN-protected profile after unlocking it.
- **Recovery Tools on Android.** Tools and the account controls stay reachable while profiles load or are unavailable. Status, file choices and errors are easier to read, Android TV focus reaches the next file action, and an interrupted recovery can show its last restore status after reopening.
- **Safer diagnostic exports.** Limited diagnostics are available from the profile picker when profiles fail to open. Add-on addresses in exports hide the parts that can contain configuration secrets, and ordinary Mac quits are recorded as normal.
- **Home and Continue Watching artwork.** A real wide backdrop comes first, with the original poster or catalog artwork as a fallback. Apple wide cards fit portrait posters without cropping the title or hiding the rating badge.
- **Mac and iOS catalog grids.** Wide cards and their columns use the same width, so labels and artwork no longer overlap, including in filmographies.
- **Discover with your own TMDB key.** If a request with your key fails or times out, Trending, Popular, Genres, Streaming Services, For You and backdrops can use the VortX catalog service instead. Your key stays on the direct TMDB request.
- **Retrying catalog pages.** On Mac, iPhone, iPad and Apple TV, leaving a catalog or switching its category retires the old request. A temporary failure offers **Try Again** for that page and keeps titles that already loaded.
- **Library refresh.** Results stay visible while refreshing, filters no longer change whether a title shows as saved, and downloaded episodes stay visible when season details are incomplete.
- **For You and Collections.** The interests editor stays with the profile you opened it from. Unreadable local Collections stay on disk, an older import cannot overwrite recent changes, and one broken add-on catalog leaves the other collections available.
- **Opening a title on iPhone ([#279](https://github.com/VortXTV/VortX/issues/279)).** Large title pages no longer build all their information at once, which fixes a crash when tapping some movies.
- **Apple TV search from your iPhone ([#274](https://github.com/VortXTV/VortX/pull/274)).** Remote keyboard input keeps the text you typed while results update.
- **Add-ons configured more than once.** Each configured copy of the same add-on keeps its own source section and filters, even when they share a name, and an opened stream stays tied to the copy that returned it.
- **Add-ons that need more time.** Stream requests on Apple and Android can take up to 40 seconds. Fast results still appear as they arrive, and details keep their own shorter limit.
- **Updating and managing add-ons.** **Refresh manifest** fetches the current configuration and **Update URL** changes the address, with the active add-on kept until the update is confirmed. Turning an add-on off keeps it in the list, and reinstalled add-ons are no longer hidden by old removal records.
- **Self-hosted add-ons.** Add-ons on your home network, on localhost or on Tailscale can be installed, loaded and restored on Apple and Android. Certificate and response checks still apply.
- **Community sources on Apple.** Eligible torrent rows can resolve through your connected debrid account before they have a stream link, episode picks keep the right season and episode, and the source list can page past the first 100 results.
- **Retrying subtitle add-ons.** Reopening the subtitle menu retries a provider that failed, and tracks that already loaded stay available.
- **Subtitle switching and timing.** Your own choice wins over late automatic results, subtitle preparation follows the current playback and track after an engine switch, and timing changes keep overlapping lines. Android keeps embedded and external tracks when adding a subtitle file or playing a download.
- **Saved seek previews.** A blank capture no longer replaces a good saved preview. Android ties preview work to the right stream and limits download and image sizes.
- **Pause, resume and seek recovery.** Mac playback resumes in place after replacing a stream. Apple seek and mid-play recovery share a retry limit, so one failing point cannot reopen forever, and an unfinished episode keeps its place.
- **Short add-on error clips.** A short clip sent in place of the real movie or episode no longer marks it watched, clears its resume point or moves to the next episode.
- **Trailers during playback.** On Apple, Home and title pages stop trailer work while a video plays, late results are dropped when you leave a title, and a trailer that keeps stalling stops sooner and leaves the artwork visible.
- **Skip Intro, recap and credits ([#266](https://github.com/VortXTV/VortX/issues/266)).** Apple and Android use IntroDB v4 and apply it to the right episode. On Mac, **Skip** stays above the player controls when the pointer moves.
- **Player controls.** Apple controls follow what you are doing. On Apple TV, Up shows the controls promptly and Up Next is prepared when the prompt can appear. Track badges wait for the current track list.
- **Android TV Back and controls ([#297](https://github.com/VortXTV/VortX/issues/297)).** Back hides visible controls before leaving the player. During playback, controls hide after three seconds and stay while a control sheet is open, with both the mpv and Media3 players.
- **Apple TV Top Shelf after re-signing ([#229](https://github.com/VortXTV/VortX/issues/229)).** Top Shelf now updates after you re-sign VortX with most signing tools, so progress, queue and artwork changes reach the shelf. With some signing setups it shows your local rows without Trakt and SIMKL.
- **Mac startup and quitting.** A crash before the profile picker is fixed, quitting waits for the streaming server to stop, and a background notification crash on Apple is fixed.
- **Android TV Play Next and episode alerts.** Play Next and scheduled episode alerts follow the profile that started them and keep movies and episodes apart.
- **Finding app updates.** Apple reads build numbers in GitHub release notes when an update feed is behind. The Mac update button no longer crashes, Apple TV opens the page for the selected release, and Android keeps the mpv and Media3 update choices apart.

### New

- **AetherEngine on more Apple devices.** The player choice from Apple TV, in both VortX and VortX Lite, now comes to iPhone and iPad with iOS or iPadOS 18 or later and to Mac with macOS 15 or later. Choose it in **Settings > Playback > Player engine**, for one source, or in the player's settings. It keeps your resume point and subtitle choice, and if it cannot play a source, VortX Player continues on the same source and position. **Auto** is the default. Picture-based PGS subtitles play with VortX Player.
- **Add-on subtitles in the built-in players.** Installed subtitle add-ons supply tracks to Apple and Android playback, with automatic alignment against what is actually playing when timing is available. Android also offers community subtitles with consent controls.
- **Keyboard shortcuts.** With focus in the player, **Space** or **K** plays or pauses, **J** and **L** seek, **M** mutes, **C** toggles a preferred subtitle track, **S** skips an available intro, recap or credits, **A** opens audio and **T** subtitle controls, **P** and **N** pick the previous or next episode, **I** shows playback details, **V** cycles the aspect ratio, and **[** or **]** changes speed where supported. Apple also uses **F** to fill the screen where available. Android jumps to a percentage with **0** to **9**, uses **O** for picture in picture where supported, and keeps the arrow keys for TV navigation.
- **Session audio presets.** **Normal**, **Dialogue** and **Night** in the mpv audio controls adjust the current playback where the output supports it. Dialogue brings speech forward and Night softens loud peaks.
- **Google Cast.** On iPhone and iPad, send playback to a Cast device and take it back. Android supports compatible self-hosted Cast sources and can cast eligible torrents through a chosen streaming server. Progress follows the active video when you come back from Cast.
- **Play downloaded.** Open a downloaded movie or episode and choose **Play downloaded** on Apple or Android. Continue Watching resumes the local file offline, and autoplay can move through downloaded episodes, across a season when the next file is there.
- **Choose a Mac downloads folder.** Save new downloads to a folder on your Mac or a connected drive, including supported exFAT drives. If the drive is missing, the app asks you to reconnect it before trying again.
- **Playback queues.** Choose **Play next** or add a title to the end of the queue, then manage what is coming up in the player. Queues are saved on the device for each account and profile.
- **Saved playlists.** Create named playlists, arrange titles and sync them with the profile on Apple and Android.
- **Surprise me and random picks.** Home can pick an unwatched title from your recommendations and visible catalogs. Apple and Android can also pick a title from Library or an episode from a show, then open it or play it.
- **A richer Quick View.** Mac, iPhone and iPad show bigger artwork, a title logo when there is one, short facts and genres, a cast row and **View streams**, in a wider panel on Mac and iPad. Android keeps artwork clearer in its preview.
- **Artwork while a video opens.** The title's artwork or logo shows until playback starts, with controls, errors and Back still reachable.
- **Playback badges.** Icons, playback details and the audio language describe what is actually playing, then reset for the next item.
- **Library genres and source filters ([#172](https://github.com/VortXTV/VortX/issues/172)).** Filter saved titles by genre, filter sources by title match on release names, and narrow the source list without changing the stream you already picked.
- **Richer Collections ([#269](https://github.com/VortXTV/VortX/issues/269)).** Create and browse nested groups with their own order, artwork and look. Compatible collection files can be imported or refreshed in the editor on Apple and Android, and the VortX catalog service supplies a set of default Collections.
- **Tools in the profile picker.** Download an encrypted backup, prepare and save a separate repaired copy, restore after reviewing what it replaces, verify an uncertain restore or export diagnostics. **Sign in** and **Sign out** are separate controls. On Apple TV, scan the Tools QR code with a phone on the same home network to move backup files, then confirm the restore on the TV. Android uses the system file picker and offers backup-recovery sign-in on eligible devices with Android 14 or later.
- **Searchable Apple TV Settings ([#268](https://github.com/VortXTV/VortX/issues/268)).** Settings is organized into focused sections and keeps search.

### Changed

- **Faster startup and less background work.** Accounts with a readable local copy open from it and catch up with the cloud afterwards. Apple leaves work that can wait until after the splash animation, Home, Discover, sorting, previews and episode checks repeat less work, and Android profile refresh moves off the interface thread.
- **Fewer uploads while watching.** Progress still saves locally during playback. Cloud updates are batched in the background, and pausing or stopping sends the next update sooner so your other devices pick up your place.
- **Lighter player glass.** On Mac, iPhone and iPad, the player controls are more see-through with clearer time labels. Disabled buttons stay readable, and Reduce Transparency and Effects Off are respected.
- **Updated playback components.** The mpv player on Apple and Android uses the updated mpv and libplacebo with FFmpeg 9.0.2, and the Android Media3 player uses Media3 1.11.1. Subtitle, font and codec components were updated, with tighter certificate checks.
- **The VortX engine everywhere.** Apple and Android now run entirely on the VortX engine; Stremio-compatible add-ons, Cinemeta and optional Stremio import keep working.
- **Website add-on changes.** The add-ons dashboard keeps the latest pending change for each add-on and the order you set, and shows the real backup revision. Your devices pick up saved changes on their next sync.

### Please test

- If your account stalled at the profile picker, sign in and open **Tools** on your usual device. Try the backup or verify actions and check that your profiles, Library and add-ons load. If it fails again, share a diagnostic export before changing the account.
- On Apple TV, check Continue Watching in Top Shelf after re-signing VortX with your usual tool. If the shelf does not change, tell us which signing tool you use. On Android TV, press Back with the playback controls open and move around Tools with the remote.
- On Mac, check a wide catalog and Continue Watching with your usual TMDB settings. Play a downloaded movie or episode from its title page, resume it offline, and try autoplay with the next episode already downloaded.
- While playing, press **C** for a preferred subtitle, try an add-on subtitle track, and switch between the Apple players while keeping your place.
- On the website, add or reorder add-ons, then check that your app picks up the change on its next sync.

### Install

**Mac (.dmg).** Download `VortX-macOS-v0.5.7-ci.dmg` and drag VortX into Applications. The Apple-silicon app needs macOS 14 or later and is ad hoc signed without notarization. If macOS blocks the official download, use **System Settings > Privacy & Security > Open Anyway**.

**iPhone, iPad and Apple TV (.ipa).** Use `VortX-iOS-v0.5.7-ci.ipa` on iPhone and iPad with iOS or iPadOS 16 or later. On Apple TV with tvOS 18 or later, use `VortX-tvOS-v0.5.7-ci.ipa` for VortX with Top Shelf or `VortX-tvOS-lite-v0.5.7-ci.ipa` for VortX Lite with direct links. The IPAs need compatible sideload signing. Update with the same app.

**Android phone, tablet and TV (.apk).** Use the APK ending in `-mpv-universal.apk` for the mpv player or the one ending in `-play-media3-universal.apk` for the Media3 player. Each includes the phone, tablet and TV interfaces and needs Android 8.0 or later. Keep the same package and signer to update in place. The `.aab` file is for store distribution.

`SHA256SUMS.txt` lists the checksum of every package, and `VortX-CI-Provenance.json` records the source and build behind each one. [VortX 0.5.7 release](https://github.com/VortXTV/VortX/releases/tag/v0.5.7)

## 0.5.6 beta 15 - Account recovery and playback fixes - 2026-11-16

Build 301 for Apple TV, iPhone, iPad, Mac and Android. This beta helps devices finish an account setup that stopped partway and keeps trailers quiet while you watch.

- **Account setup on Android and Apple.** If an earlier restore left this device's account incomplete, a matching signed-in backup can repair it and keep the original. A queued upload is no longer mistaken for a failed restore, and local edits stay when you need to sign in again.
- **Settings and Watchlist dates from other devices.** Settings saved in a browser keep syncing, including For You interests and collection rules, and Watchlist dates written another way are read correctly.
- **Android add-on setup and QR sign-in.** Repairing account setup brings back add-on installation, and a QR sign-in whose follow-up lookup fails can be retried without approving the code again.
- **Profile recovery Tools** show progress, file choices and errors more clearly, and the Android TV remote can reach the next file action.
- **App updates.** Clicking **Get the update** on Mac no longer crashes, and on Apple TV the prompt opens the page for the selected version.
- **Trailers stay quiet during playback.** Home and title pages stop loading background trailers while a video plays full screen.
- **Short clips from add-ons.** A short error video returned as a source no longer marks a title watched, clears its resume point or moves on to the next episode.

## 0.5.6 beta 14 - Android account recovery, artwork and offline playback - 2026-11-15

Build 293 for Apple TV, iPhone, iPad, Mac and Android. This beta helps Android accounts get through setup and makes downloaded episodes easier to play and resume.

### Fixed

- **Android account setup and add-ons.** Existing account backups bring back the choice to merge, use account data or keep device data. If setup needs attention, Add-ons opens VortX Account and keeps the manifest URL you entered.
- **Accounts made on the website** can finish setup in the app.
- **Missing Home artwork.** Continue Watching and Home cards use the poster when wide artwork fails to load.
- **Android add-on subtitles.** Open the subtitle menu to retry a provider that failed for a moment. Tracks already found stay available.
- **Android Trakt sessions** wait for a sign-in renewed by another device before asking you to sign in again.
- **Apple TV Top Shelf** can refresh Continue Watching from its saved snapshot when your signing tool keeps its shared storage.

### New

- **Play downloaded.** Open a movie or episode and choose **Play downloaded** when the file is on your device. Continue Watching can resume it, and autoplay can move on to the next downloaded episode.
- **More player shortcuts.** `Space` or `K` plays or pauses, `J` and `L` seek, `M` mutes, `C` picks your preferred subtitles and `S` skips an intro, recap or credits when available.
- **Choose where Mac downloads are saved**, including a connected drive.

## 0.5.6 beta 13 - Profile Recovery, Mac Sign-In and Subtitle Shortcuts - 2026-11-11

Build 285 for Apple TV, iPhone, iPad, Mac and Android. This beta makes it easier to recover an account from the profile picker, fixes a Mac sign-in failure and keeps the Library visible during refresh.

### Fixed

- **Apple TV backup tools and remote navigation ([#263](https://github.com/VortXTV/VortX/issues/263)).** Open **Tools** on the profile picker to download, repair or restore an account backup, or export diagnostics. Backup actions become available once the signed-in Tools screen finishes opening. **Back** and **Diagnostics** are aligned with the backup controls so you can reach them with the Siri Remote.
- **Older profiles that failed to open ([#263](https://github.com/VortXTV/VortX/issues/263)).** If an older backup contains an unreadable preference, recovery sets it aside and opens the account from the inspected copy. Your original encrypted backup is kept.
- **Mac password and QR sign-in ([#296](https://github.com/VortXTV/VortX/issues/296)).** VortX can save your sign-in when the streaming server has already created the app’s support folder.
- **Library and cloud backups.** The Library keeps the first result visible while refreshing. Cloud sync accepts larger encrypted backups and keeps your account’s existing encryption format.

### New

- **Preferred subtitles with `C`.** With keyboard focus in the Apple player, press `C` to select an available track in your preferred language. Press it again to turn that primary track off. On iPhone and iPad, this requires iOS or iPadOS 17 or later.

### Please test

- On Apple TV, open **Tools** from the profile picker and check that you can reach **Back**, **Diagnostics** and the available backup actions with the remote.
- On Mac, try signing in with your password or QR code. In the Library, check that titles stay visible during refresh.
- In the Apple player, press `C` twice on a title that has subtitles in your preferred language.

### Install

**Mac (.dmg).** Download `VortX-macOS-v0.5.6-beta.13-ci.dmg` and drag VortX into Applications. This is an Apple-silicon build for macOS 14 or later with an ad hoc signature. It is unnotarized. [Install on Mac](https://github.com/VortXTV/VortX/wiki/Install-on-Mac)

**iPhone, iPad and Apple TV.** The IPAs require compatible sideload signing. Use `VortX-iOS-v0.5.6-beta.13-ci.ipa` on iPhone or iPad. On Apple TV, use `VortX-tvOS-v0.5.6-beta.13-ci.ipa` for VortX with Top Shelf, or `VortX-tvOS-lite-v0.5.6-beta.13-ci.ipa` for VortX Lite. [Installing on iPhone, iPad and Apple TV](https://github.com/VortXTV/VortX/wiki/Installing)

**Android phone, tablet and TV.** Choose the APK ending in `-mpv-universal.apk` for the mpv player or the one ending in `-play-media3-universal.apk` for the Media3 player. The Media3 AAB is included for store distribution. Update using the same app variant.

`SHA256SUMS.txt` lists package checksums. `VortX-Hosted-Direct-Beta-Provenance.json` records the original GitHub Actions builds.

## 0.5.6 beta 12 - Profile recovery tools and AetherEngine fixes - 2026-11-04

Build 283 for Apple TV, iPhone, iPad, Mac and Android. This beta puts recovery tools on the profile picker and improves how AetherEngine resumes and handles subtitles.

- **Tools on the profile picker** bring backup download, repair, restore and diagnostic export together. Repair saves a separate encrypted copy and keeps your original, and restore asks before replacing your cloud backup. On Apple TV, scan a QR code with a phone on the same network to move a backup file.
- **AetherEngine on Apple** keeps your place when you open it or switch players, and its subtitles follow the current playback.
- **Subtitle add-ons on Apple** can be retried when a request fails, and results from the others stay visible.
- **Optional title matching** on Apple and Android can filter sources by how closely a release name matches the title ([#172](https://github.com/VortXTV/VortX/issues/172)).

## 0.5.6 beta 11 - AetherEngine on every Apple device and Trakt that stays signed in - 2026-11-01

Build **282** for Apple TV, iPhone, iPad and Mac. The AetherEngine player to try now comes to iPhone, iPad and Mac, Trakt stays signed in on every device you use, and Trakt Continue Watching reaches the Apple TV Top Shelf after re-signing. Android stays on its 0.5.6 beta 7 packages for now: its release build stopped at an account-sync check, and it ships once that passes.

- **Trakt stays signed in on all your devices ([#187](https://github.com/VortXTV/VortX/issues/187)).** Devices sharing one Trakt sign-in renew it at about the same time. One device could miss the renewed sign-in for a few seconds and sign itself out, so only one device kept syncing. It now waits briefly for the renewed sign-in from your other device and keeps going.
- **Trakt Continue Watching on the Top Shelf ([#229](https://github.com/VortXTV/VortX/issues/229)).** After AltStore or SideStore re-signs VortX, the Apple TV Top Shelf shows your Trakt and SIMKL Continue Watching like it shows local rows. Under a signing service whose shared space other apps can read, it still shows only local rows.
- **AetherEngine player on iPhone, iPad and Mac, to try.** The second player from Apple TV now comes to iPhone and iPad on iOS 18 or later and to Mac on macOS 15 or later. Choose it under **Settings > Playback > Player engine**, or for one title from the player menu on its sources. Auto stays the default, and older systems keep the same app without the choice. If AetherEngine cannot play a source, VortX Player takes over on the same source from the same moment. The in-player engine menu shows when AetherEngine is playing and switches to VortX Player or AVPlayer. Picture-based (PGS) subtitles are not drawn with it yet.
- **Imported Stremio titles in Library ([#267](https://github.com/VortXTV/VortX/issues/267)).** Apple apps now display the native engine’s combined Library view, including imported saved titles and eligible watched history. Continue Watching, detail membership, filters and search use the same accepted snapshot. Removed titles stay removed, and movies and series with the same ID keep their own resume state. A connected account also has an explicit **Refresh Stremio import** action, including after relaunch.

## 0.5.6 beta 10 - Accounts that always open, Cast, saved playlists and AetherEngine - 2026-11-01

Build **281** for Apple TV, iPhone, iPad and Mac. Android stays on the 0.5.6 beta 7 packages while its account-sync changes finish testing. This beta brings the Apple apps everything since beta 7 (the beta 8 and beta 9 numbers were not published): accounts that keep opening when one saved value is unreadable, sign-ins that refresh themselves, Google Cast on iPhone and iPad, add-on subtitles in the built-in players, saved playlists and Library genre filters, a new AetherEngine player to try on Apple TV, plus the fixes below.

### Fixed

- **Accounts open even when one saved value is unreadable ([#262](https://github.com/VortXTV/VortX/issues/262), [#263](https://github.com/VortXTV/VortX/issues/263), [#265](https://github.com/VortXTV/VortX/issues/265)).** One saved setting or name the app could not read stopped the whole account from loading, so profiles never appeared. Titles and add-on names that start with tags such as `[RD] [4K]` or `[TB⚡]` are now read as text. If a single device setting still cannot be read, the account opens without it, and a name that cannot be read shows as "Untitled". The original stays in your account's cloud copy, and the diagnostic log notes what was set aside.
- **Sign-ins no longer run out.** VortX accounts now refresh their sign-in while you use them, and the apps keep the refreshed one. If the account service does turn a session away, Library and profiles show a way to sign in again instead of loading forever.
- **Your Stremio library in the Library tab ([#267](https://github.com/VortXTV/VortX/issues/267)).** Titles imported from Stremio show in the account holder's Library instead of only the titles played in VortX.
- **Connecting Trakt ([#271](https://github.com/VortXTV/VortX/issues/271)).** Connecting could fail with "Could not reach the VortX Trakt service" when the service sent a compressed reply. The app now accepts it.
- **Tapping a movie on iPhone ([#279](https://github.com/VortXTV/VortX/issues/279)).** Some titles closed the app before their page appeared. The detail page now builds its information without running out of room.
- **Installed add-ons stay visible.** An add-on you had removed and installed again could stay hidden by its old removal record.
- **Imported collections.** One add-on with a broken catalog no longer hides the valid collections imported from the others.
- **Saved seek previews** show again instead of being replaced by a blank preview from memory.
- **A crash while handling a background notification** is fixed.
- **Diagnostic logs leave out add-on settings.** Add-on addresses in exported logs no longer include the part of the address where add-ons keep debrid keys and sign-in tokens.

### New

- **Google Cast on iPhone and iPad.** Send what you are watching to a Cast device and take it back.
- **Add-on subtitles in the built-in players.** Subtitles from your installed subtitle add-ons load in the built-in players, with automatic timing alignment where the video allows it.
- **Saved playlists.** Create named playlists in your profile, saved with your account, and play them later. Each profile's playback queue is also kept between launches.
- **Library genre filters.**
- **AetherEngine player on Apple TV, to try.** A second player for VortX and VortX Lite that uses Apple TV's own video decoding and display. Choose it under **Settings > Playback > Player engine**, or for a single source from its player menu. Auto stays the default. If AetherEngine cannot play a source, VortX Player takes over on the same source from the same moment. Picture-based (PGS) subtitles are not drawn with it yet.

Watch Party is built into this beta but stays switched off until its account service is ready.

## 0.5.6 - Not published

Build 280 was prepared as the 0.5.6 release but was not published. Everything in it reached you in the 0.5.6 betas, starting with beta 5, and is part of 0.5.7: catalogs, episodes and sources that show again after you choose a profile, older accounts that open again, Mac playback that resumes after a pause, add-ons on your home network, richer Collections, playback badges, lighter player glass and less uploading while you watch.

## 0.5.6 beta 7 - More add-on results, playback queues and a better Quick View - 2026-10-26

Build 280 for Apple TV, iPhone, iPad, Mac and Android.

### Fixed

- **Several configurations of the same add-on** keep their own sections, filters and selections in the source list.
- **Slower add-ons** now have 40 seconds to return sources on Apple and Android. Faster ones still show results as they arrive.
- **Community torrent results** can be selected on Apple when a compatible debrid account is connected, and community results now go past the first 100.
- **Updating an add-on at the same address.** **Refresh manifest** fetches the latest configuration at the current URL, and **Update URL** changes the address.
- **Turning an add-on off** keeps it in the list so you can turn it back on.
- **A Mac crash as the profile screen opened** is fixed.

### New

- **A playback queue.** Choose **Play next** or add a title to the end, then manage the order from the player.
- **Surprise me on Home** picks an unwatched movie or show from your recommendations and catalogs and opens its title page.
- **A more cinematic Quick View** on Mac, iPhone and iPad, with larger artwork, the title logo, genres and a cast row.
- **Title artwork while playback opens**, on Apple and Android.
- **Audio presets in the mpv player:** Normal, Dialogue and Night.

## 0.5.6 beta 6 - Catalogs, episodes and sources after choosing a profile - 2026-10-22

Build 279 for Apple TV, iPhone, iPad, Mac and Android. After you chose a profile, beta 5 could keep loading catalogs, episodes and sources without showing them. Beta 6 fixes that and keeps sync working after your edits and playback. Your saved profiles, add-ons, library and watch history are not reset. Everything in beta 5 is included.

## 0.5.6 beta 5 - Mac playback fixes, self-hosted add-ons and lighter syncing - 2026-10-21

Build **278** across Apple and Android. Beta 5 builds on beta 4 with Mac playback and player fixes, self-hosted add-ons and less background work while you watch. After you chose a profile, this beta could stop showing add-on catalogs, episodes and sources; beta 6 fixes it, so use beta 6 or later.

### Fixed and improved

- **Mac playback that would not resume after a pause.** A recovery after pausing could leave Play waiting indefinitely and show the replacement player's temporary position. Recovery now completes, keeps your original position, and Play is no longer held behind it.
- **Skip Intro and Skip Credits hidden by the controls.** Moving the mouse brought up the controls and removed the Skip button. It now stays visible and sits above the controls as they appear.
- **Mac player controls** use a lighter translucent glass instead of an opaque grey panel; the solid fallback for Reduce Transparency is kept.
- **Self-hosted add-ons.** Add-ons on your home network, localhost or Tailscale install normally instead of being refused as private addresses, on Apple and Android, and they are no longer marked unreachable or dropped when restored from sync. Certificate checks and size limits stay in place.
- **Apple TV keyboard from iPhone.** Typing into Apple TV search from an iPhone keyboard no longer erases what you typed (thanks to the contributor of PR #274).
- **Subtitles from some public sites** whose names begin with "fc" or "fd" were wrongly refused as private addresses. They download now.
- **Playback badges** no longer publish a track list before the audio and subtitle choices have loaded.
- **Much less uploading while you watch.** Your place was saved every 20 seconds, and each save uploaded your whole account, about every 25 seconds of playback. Saves now batch: while you keep watching the account uploads once every five minutes, and a pause or stop uploads it within a minute so your other devices pick up where you left off.
- **Mac quits reported as crashes.** Every Mac launch recorded the previous session as ending unexpectedly after 0 seconds. Normal quits are now recorded as normal, and the session length is tracked, so diagnostics only flag real problems.

## 0.5.6 beta 4 (not published) - Faster start, working Top Shelf, safer Stremio sync and richer Collections

Build **277** was prepared for Apple and Android but not published, and neither was beta 3. Its changes first reached you in beta 5. It opens your account from this device straight away instead of waiting for a complete download first, brings in your Stremio library and watch history, adds richer Collections with optional collection import, and shows what you are actually playing.

### Fixed and improved

- **A faster start.** VortX waited to download, decrypt and merge your whole account before opening it, and at launch it did that twice. It now opens from this device's saved copy and catches up with the cloud right after. A first sign-in, or a device without a saved copy, still downloads first.
- **Stremio library and watch history ([#267](https://github.com/VortXTV/VortX/issues/267)).** Connecting Stremio brings in the account holder's library and watched history, not just add-ons. Import, reconnect and sync keep the account and profile that started them; a late result cannot replace a different account, and a failed save never acknowledges changes it did not keep.
- **Older accounts carried over without losing saved data ([#262](https://github.com/VortXTV/VortX/issues/262)).** Valid older library titles are no longer mistaken for unsafe data. Unknown fields, pending changes and the original account copy are kept, and unreadable data is never treated as an empty account.
- **Interests saved to the right profile.** Changing profile while the For You interests picker was open could save one profile's choices into another. The picker now saves only for the profile it opened for, and closes when the profile changes.
- **Saved Collections kept when storage cannot be read.** Signed-out edits no longer replace unreadable saved Collections with an empty copy.
- **Top Shelf stayed static after re-signing.** A signing service re-signs VortX under its own team and gives the app and its Top Shelf a shared group of its own, but VortX only looked for the group it ships with, so the two never found each other and the shelf showed the static image under every signing service. VortX now uses the group your signed copy was actually given. Movies and series that share an ID no longer collide, a long queue is trimmed to fit instead of being rejected, and progress, artwork and queue changes trigger an update. VortX includes Top Shelf in the normal app; there is no separate extension to install.
- **Apple TV player controls.** Up reveals the controls before checking Up Next and skip prompts, so less work runs first in the credits window.
- **TV previews and playback audio.** Silent previews cannot reopen an audio output, and their wake-ups and recovery are bounded.
- **History updates.** Trakt history reads follow every page before replacing the saved result, cancelled SIMKL reads keep the last complete snapshot, and account changes keep newer local edits.
- **Android login and sync ([#270](https://github.com/VortXTV/VortX/issues/270)).** A realtime connection that fails to start no longer discards the saved session, and malformed Stremio rows are held without losing their valid neighbours.
- **Clearer Trakt connection failures ([#271](https://github.com/VortXTV/VortX/issues/271)).** Authentication failures are classified without exposing credentials.

### New

- **Richer Collections ([#269](https://github.com/VortXTV/VortX/issues/269)).** Collections can carry nested groups, ordering, artwork and richer presentation inside the existing Collections editor.
- **Optional collection import and refresh.** Bring in a compatible collection export and refresh it when you choose; your own edits are protected from an older refresh.
- **Playback badges** with icons and the selected audio language, from the video and audio actually playing. They clear when a new item starts.
- **Apple TV Settings categories ([#268](https://github.com/VortXTV/VortX/issues/268)).** Settings is split into focused categories, with search kept.

### Changed

- **Updated player components.** Apple uses the updated custom mpv with FFmpeg 9.0.2. Android's native player includes mpv 0.41 and FFmpeg 8.1.3 with maintenance updates to its subtitle, font and codec libraries, and Media3 1.11.1.
- **Tighter certificate checks** in the native player and engine.

### What is still being worked on

The main apps are not yet fully migrated to Swift 6, some component upgrades remain, and smoothness, Top Shelf and the open customer reports still need checking on real devices.

## 0.5.6 beta 2 - Recovery, safer profile changes and less repeated work

Build **276** across Apple and Android. Published as [v0.5.6-beta.2](https://github.com/VortXTV/VortX/releases/tag/v0.5.6-beta.2),
with four Apple packages, three Android packages, checksums and hosted provenance. It is an
incremental repair release; the Apple Swift 6 migration is not finished.
The earlier beta 1 build was not published.

### Fixed and improved

- **Profile import and recovery ([#262](https://github.com/VortXTV/VortX/issues/262), [#265](https://github.com/VortXTV/VortX/issues/265)).** Older profile display values are validated without rewriting their original saved bytes. Recovery markers distinguish confirmed missing data from unreadable or unavailable storage, so a failed read does not authorize an empty replacement. These changes do not recover an already-lost encryption key.
- **Repeated recovery after skipping credits.** Inner seek recovery and outer playback recovery share a retry allowance instead of repeatedly reopening the same failing region. An unfinished episode keeps its resume position; it is not marked watched or automatically advanced to hide the failure. The underlying premature end of a remote media stream remains a separate diagnosis.
- **Player controls and Mac lifecycle.** Control auto-hide follows the current interaction lifecycle, preparation work is moved off the UI actor where covered, and server restarts are bounded. Mac quit waits for the server it owns to finish shutting down and reports a retained-child failure instead of silently starting more copies.
- **Intro and credit lookup ([#266](https://github.com/VortXTV/VortX/issues/266)).** Apple and Android use IntroDB v4 with checked request identity and response handling. Apple TV span updates and Android cache validation follow the same requested episode rather than accepting a stale response.
- **Profile ownership.** Continue Watching migration attempts and Watch Stats retain their original profile ownership. An old completion cannot clear a newer attempt's busy state or publish another profile's statistics.
- **Less repeated work.** Catalog sorting reads the saved order once per operation and Home reads the hidden-row set once per build. Apple TV rejects hidden or not-yet-due Up Next checks before constructing episode inventories. Watched-history migration avoids redundant retry preflight and pools repeated evidence while preserving pending history. Discover observation and decorative TV seek motion are narrowed to their relevant state.
- **Shared presentation and safety.** Glass eligibility and Effects Off are applied through shared control policy, disabled chip styles and desktop semantic text colours are more consistent, and browser account/view ownership and diagnostic log bounds are tightened.

### What is still being worked on

The main iPhone, iPad, Mac and Apple TV apps (VortX and VortX Lite) are **not yet fully on Swift 6**.
This beta keeps the Swift 6 Top Shelf and Watch Stats work, and broader cleanup continues after it.
Automated tests are not the same as checking sync, playback and smoothness on real devices.

This beta does not deploy backend/database changes or automatically promote stable
update feeds. Apple IPAs require sideload signing. The Mac app is ad-hoc signed, not
notarized; installation instructions remain in [Release artifacts](docs/RELEASE-ARTIFACTS.md).

## 0.5.5 - Smooth for real, hero trailers and your next episode

Build **274** across Apple and Android. 0.5.4 still converted your 0.4 data again on every sync, every
ten seconds or so, on every Apple device. This release stops that for good, starts hero trailers again
and opens a series on your episode on Mac and iPad.

### Fixed

- **Lag, stutter and slow taps on every Apple device.** The check that decides whether your 0.4 data has changed gave a different answer each time it ran, even when nothing had changed. So 0.5.4 converted everything again on every sync, about every 11 seconds, and uploaded the whole account each time: 895 times in three hours on one Mac. The check now gives the same answer for the same data, so the conversion runs once after updating and then stays skipped. The splash screen is shorter too, since the same conversion was competing with opening your account.
- **Hero trailers never started** on Home and title pages on iPhone, iPad and Mac, or on title pages on Apple TV. The clip waited for a step that never ran. It runs now.
- **Mac and iPad open a series on your episode.** A long season opened on episode 1. The episode grid now scrolls to the episode in progress, or the next one after the episode you last played.
- **Watched episode cards** are dimmer and clean: the whole card darkens and loses its colour evenly instead of fading into a smeared double image.

### Changed

- **Less background syncing.** Changes from your other devices still arrive the moment they happen over the live sync connection. While that connection is up, the backup check runs every five minutes instead of every 3 seconds; if it drops, the check runs every few seconds again.
- **A bigger Home billboard on Mac**, running down to just above Customize.

### Android

Android checks for missed changes every five minutes while its live sync connection is up, instead of every 3 seconds. The Android APK is still an early technical preview, so expect missing features and rough edges.

## 0.5.4 - A smoother app, a faster start and better episode lists

Build **273** across Apple and Android. This release fixes accounts that still would not open
after updating from 0.4, removes the background work that made 0.5.3 freeze every minute or
so, most of all on Apple TV, opens your account faster, and
brings back dimmed watched episodes, with a series opening on its next episode on iPhone, iPad and Mac.

### Fixed

- **Accounts that still would not open after updating from 0.4 ([#262](https://github.com/VortXTV/VortX/issues/262)).** Before it converts your account, VortX checks the saved copy for anything that looks like hidden data, so a password can never slip through. On accounts where a profile is connected to a Stremio account, it could mistake the normal fingerprints of that profile's Stremio data for hidden data and stop the whole account, so profiles, add-ons and the Stremio connection all failed together. Those fingerprints are recognised now, and every other field is still checked. If an account still fails, the diagnostics log now names the part of the account that was refused, without its contents.
- **Freezing and lag across the app, most of all on Apple TV.** VortX checks whether the data carried over from 0.4 has changed before converting it again, but that check also counted the 0.5 data every sync rewrites, so it always looked changed. Every sync converted everything again, which took up to half a minute on Apple TV and froze menus, Settings and the remote every minute or so. The check now looks only at the 0.4 data, so the conversion runs once and then stays skipped.
- **A slow start.** An account this device already holds now opens straight from what is saved on the device, and any conversion still due runs in the background and is applied when it finishes. A first sign-in still converts before it opens.
- **Every screen redrawing on each sync.** Each sync re-applied the same profiles, rewrote every profile setting and redrew every screen, even under the player. Nothing is re-applied when nothing changed. On Apple TV, Settings also stopped slowing the app down while it sits open in the background.
- **Continue Watching blanking out** for a moment while the app synced.
- **Artwork on phones** on title and episode pages showed only the left side of the picture. It is centred now.
- **Usenet:** gzipped NZBs and NZBs saved in older text encodings play, indexers that link to their NZBs over http work, results without a download link fall back to the item's link, and when an indexer refuses an NZB the error says so instead of reporting a damaged file. Anime episodes that indexers number by absolute episode are found.
- **Settings > Engine** on iPhone, iPad and Mac names the VortX core build instead of an outdated schema number.

### New

- **Dimmed watched episodes** are back on every Apple platform, and on iPhone, iPad and Mac opening a series scrolls to its next episode.
- **Pinned season posters on Mac and iPad.** The season posters stay at the top while the episodes scroll beneath them.

### Android

Android gets the usenet fixes that live in the shared engine: gzipped and older-encoding NZBs play, and indexer refusals are named. The Android APK is still an early technical preview, so expect missing features and rough edges.

## 0.5.3 - Every rating, new episode cards and a quicker player

Build **272** across Apple and Android. Ratings now come from every major service and show as
each service's logo on cards, title pages, episodes and posters. Series pages get new episode
cards and a Trailers & Extras row, and the player answers the remote much faster.

### Fixed

- **A slow, glitchy player, most of all on Apple TV.** The player rebuilt its whole screen on every background update, including the progress it saves when you pause and every 20 seconds while you watch. That made the controls slow to appear when you paused and could make playback stutter. The player now redraws only for what it shows, on Apple TV, iPhone, iPad and Mac.
- **Much less work while you watch, most of all on Mac.** Saving your place used to check and rewrite your whole account as often as every 5 seconds, twice per save, and upload all of it once a minute. VortX now saves your place every 20 seconds and writes it to disk at most every 30 seconds, and straight away when you pause, seek, close the player, switch away from the app or quit. While you keep watching, it uploads your place at most every 5 minutes, and within seconds once you pause or stop. Titles with thousands of sources no longer slow the player controls down, the title page behind the player stops redrawing while you watch, and data carried over from 0.4 is converted once instead of on every sync.
- **All sources shows every add-on again.** On a title with hundreds of sources, choosing All showed the first add-on's rows and left every other add-on as an empty heading. Each add-on now shows its top sources, and Show more adds more. iPhone, iPad and Mac.
- **Built-in add-ons you switched off can be switched back on.** A built-in add-on switched off on another device, on the web or in an older version had no way back on. The eye button now shows for any add-on that is off, on every platform.
- **Mac:** the window buttons show and hide together with the player controls.

### New

- **Every rating, everywhere.** IMDb, Rotten Tomatoes, the Popcornmeter, Metacritic, TMDB, Letterboxd, Trakt, SIMKL, MyAnimeList and Kitsu, on Home, Library, Discover, title pages and posters. Each score shows the service's own mark: the IMDb tag, a tomato that turns into a green splat below 60%, Metacritic's coloured score square and so on. Cards show as many scores as they fit, and the title page shows all of them. Some titles gain more scores over the next days as they are collected.
- **Episode ratings.** Each episode shows its IMDb, TMDB and Trakt scores, and a season's best episode is marked Top rated.
- **New episode cards on iPhone, iPad, Mac and Apple TV.** The full episode still with a frosted panel below for the number, title, synopsis, runtime and air date, plus Up next, Watched and progress. Season posters now show on iPhone too.
- **Trailers & Extras on Apple.** Title pages list trailers, teasers, clips and featurettes from TMDB, ready to play.
- **Frosted glass player controls** tinted with your accent colour on iOS 26 and macOS 26.

### Android

Android gets every rating with the services' marks on cards, title pages and episodes, ratings on landscape cards and Android TV backdrop cards (which showed none before), the fix for switched-off built-in add-ons, and lighter saving while you watch: your place is written every 20 seconds instead of every 5. The Android APK is still an early technical preview, so expect missing features and rough edges.

## 0.5.2 - Up next, a new series page, For You, network shares and a TV guide

Build **271** across Apple and Android. This release fixes accounts that would not load after
updating from 0.4, keeps a series in Continue Watching after you finish an episode, and keeps
everything you watch in your Library. It adds a redesigned series page, actor pages, For You
rows built from what you like, network shares from your own NAS, and a TV guide for live
channels. Android catches up with the Apple apps on design and features.

### Fixed

- **Accounts that would not load after updating from 0.4 (#262).** One unusual item saved by an older VortX version stopped the whole account, so profiles, add-ons and Stremio sign-in all failed. That item is now set aside and everything else loads. Converting older account data when the app opens or syncs is also about twice as fast. Thanks to BattleCrusader and atanukn for the reports and logs.
- **A series leaving Continue Watching after an episode.** Finishing an episode used to remove the whole series. It now stays as Up next, and choosing it opens the next unwatched episode. A series leaves only when you remove it, mark the whole show watched, or mark it unwatched.
- **Watched titles stay in your Library.** Everything you watch or start stays in the Library until you remove it, and watching it again brings it back. Removing a title from Continue Watching no longer removes it from the Library.
- **Missing source details.** Debridio and similar add-ons showed only a label like "Debridio 1080p". The file name and size show again.
- **Next episodes keep your quality.** A binge no longer steps down from 1080p to 720p to 480p.
- **Usenet with your own provider** plays through your own servers, trusts the file an add-on picks, and accepts indexer addresses typed without /api.
- **Saving to the Library from a catalog menu** reaches your Trakt and SIMKL watchlists too, like the button on a title's page.
- **Stremio QR sign-in** now finishes or shows an error instead of waiting forever.
- **Apple TV remote feels quicker.** Screens no longer redo their work on every press or redraw for changes they cannot show.
- **Mac:** every settings page has Back and Esc, the top bar floats over scrolling content (also on wide iPad), and the NZB indexer editor opens.
- **Choosing a season** starts its episodes at episode 1.
- **Your accent colour reaches everything**, including the player, the Mac volume slider, segmented choices and loading spinners.

### New

- **A new series page on Mac, iPad and Apple TV.** Seasons appear as their posters and each season's episodes as a grid. Trailer sits beside Play. iPhone keeps the swipeable episode row.
- **Actor pages.** Select a cast member, or search for a name: photo, age, biography and links, then their films and shows, newest first, filtered by All, Movies or Shows.
- **Swipe the Home hero** on touch screens, with a two-finger swipe or the arrows on Mac, or tap its dots.
- **One add-on row under your sources**, in your accent colour, with arrows for a mouse.
- **For You.** The first time you open Home, each profile can pick what it likes. Home then adds rows built from those interests, plus smart collections by genre, cast, year or rating. The question waits until a profile is chosen.
- **Network shares.** Library > Network shares browses folders on a NAS or computer and plays videos straight from them, with no media server needed. SMB, WebDAV (Synology, QNAP, TrueNAS, Nextcloud) and web-server folders work. Shares and their passwords stay on the device.
- **TV guide.** Live > TV guide shows your live channels with what is on now and later, for channels whose add-on publishes a schedule.
- **Your place comes back from an external player.** When you stop in a supported external player, VortX saves where you stopped, on Apple and Android.
- **Effects and performance controls on Apple TV and Android TV:** focus backdrop, glass and blur, animations, and artwork quality. Auto follows your Performance setting.
- **Usenet downloads ahead to storage.** The Streaming cache setting now sets how much of a release is saved ahead of playback, up to the whole file, and connections are sized for your device.
- **Export the diagnostic log before signing in**, from the sign-in and profile screens, so a failed start can still be reported. Logs for PIN-protected profiles stay behind their PIN.

### Android

Android now matches the Apple apps: the new series page on tablets and Android TV, actor pages, people in search, the swipeable hero, the add-on row, the accent-coloured player, For You, network shares, the TV guide, the Effects controls, and diagnostic log export. Playback progress no longer uploads your whole account every few seconds, and add-ons are asked in your order. VortX is Apple first, and the Android APK is still an early technical preview, so expect missing features and rough edges.

## 0.5.1 - Apple TV profiles, history import and smoother sync - 2026-10-11

Build 268 for Apple TV, iPhone, iPad and Mac. Everything in 0.5.0 beta 6 is included.

- **Apple TV profiles that never loaded.** On a real Apple TV, VortX tried to keep profiles in a place tvOS does not allow, so they never finished loading. They load now.
- **History saved by older VortX versions** is merged where it can be placed safely, and newer progress from your current devices is kept.
- **Trakt and SIMKL on Apple TV** save their data correctly.
- **Clearer diagnostics** when profiles cannot load.

## 0.5.0 beta 6 - Sync fix and smoother playback - 2026-10-11

Build 267 for Apple TV, iPhone, iPad and Mac.

- **Profiles that would not finish loading and Sync Now failing** are fixed. Older account data that cannot be merged yet is set aside safely and retried on every sync.
- **Playback no longer uploads your whole account every few seconds.** Progress syncs shortly after you pause or stop, or at most once a minute while you watch.
- **Resuming after a long pause** restarts the stream straight away and keeps your place.
- **Player controls** respond to a single tap on iPhone and iPad and follow your profile colour.
- **Apple TV catalogs, details and trailers** keep loading when one add-on returns a broken response ([#261](https://github.com/VortXTV/VortX/issues/261)).
- **Mac** no longer keeps asking for Keychain access.

## 0.5.0 beta 5 - Sync and Apple TV fixes - 2026-10-11

Build 266 for Apple TV, iPhone, iPad and Mac.

- Larger account backups are accepted, and an outdated app or delayed upload can no longer replace a newer backup.
- VortX Lite on Apple TV keeps saved fields it does not use when it updates your backup.
- Background sync no longer reloads the same account when nothing has changed.
- A profile mix-up between devices that could hide saved settings or Watchlist entries is fixed.

## 0.5.0 beta 4 - Cinema polish and smoother detail screens - 2026-10-10

Build 265 for iPhone, iPad and Mac.

- Search shows results as you type, in separate Movies, Series and Collections rows.
- A title popup you can close, with a Watchlist action, better episode sizing and watched actions.
- Home has no black gap under the menu, Add-ons uses the whole window, and Mac settings text is larger.
- The Mac player uses your seek-bar style again, with larger controls.
- Switching profiles keeps saved profile settings, and detail screens stutter less.

## 0.5.0-beta.3 (not published) - Account loading, watch state, and Cinema polish

Build **263** was prepared for Apple and Android but not published. Its changes reached you in later releases, starting with 0.5.0 beta 4. This build repairs account add-on and episode
loading, including sources embedded in episode metadata, and keeps an old or cancelled
next-episode request from clearing its replacement. Continue Watching and watched updates keep
the exact episode identity. Sync retains newer edits through uploads, shows success only after
the complete update is saved, and uses foreground update notifications with a three-second
fallback.

Search restores incremental Movies, Series, and Collections rails. Quick View gains a visible
close button, outside-tap dismissal, a three-line synopsis, and item-owned Watchlist actions.
Episode rails use the available width with smaller cards, navigation arrows, and watched menus.
Phone Home has a rounded hero and a soft OLED colour wash; Settings and Library use spaced,
profile-tinted glass, while player controls keep neutral surfaces. Artwork decoding and Library
hero work are bounded to reduce rendering stalls.

Usenet streaming keeps a partially-read chunk in the foreground cache instead of repeatedly
evicting and fetching it. Existing cloud jobs retain their file and episode selection during
recovery. These are scoped source and regression repairs, not a claim that every provider,
playback stall, or physical two-device sync case has been verified.

Mac builds may ask for the Mac password when accessing previously saved Keychain credentials.
The ad-hoc signed Mac app is not notarized. If macOS blocks an official release download:

```sh
xattr -dr com.apple.quarantine /Applications/VortX.app
```

## 0.5.0-beta.1 - Native core, Cinema, and durable watch state - 2026-10-09

Apple build **260**, Android version code **241**. VortX moves to its own native account, catalog and streaming core, and the legacy core and embedded Node runtime leave the Apple packages. Account changes are saved before the app reports success, devices that edit at the same time merge before uploading, and each profile can keep its own streaming accounts.

- **Watchlist** is now separate from your saved Library and viewing history.
- **Older watched history** is migrated from the original records, and anything that cannot be matched yet stays pending with **Retry** instead of disappearing.
- **Cinema navigation** is more consistent on iPhone, iPad, Mac, Android phones and Android TV.
- **Continue Watching** can come from Local, Trakt or SIMKL, chosen per profile.
- **Each profile** controls which add-ons it sees and how sources are ranked, and add-on changes made on the website sync to the apps.
- **Fixes** for next-episode preparation, regular episodes coming first, keeping your audio language, and pause and seek during recovery.

Requires iOS or iPadOS 16, tvOS 18, macOS 14 or Android 8.0. See [the 0.5.0 Beta 1 release notes](https://github.com/VortXTV/VortX/releases/tag/v0.5.0-beta.1) for everything in this release.

## 0.4.0-beta.21 - Profile sync, chosen-source binge playback, and recovery fixes

Apple build **259**, Android version code **240**. Carries the changes since Beta 20:
cross-client profile creation/edit propagation; sparse website profile updates; per-account
add-on removal/reorder records; chosen add-on/release continuity for episode advance, preload
and batch downloads; bounded source resolution; terminal playback errors with the correct failed
episode Retry target; manual-seek retirement of stale resume work; owned preview exit; Mac native
window controls, a single detail Back and a visible Mac Search field; owned downloaded resume;
preview original-position/pause carry into accepted replacements; Android TV halfway prewarm,
automatic advance and Back-safe asynchronous auto-pick; source-owned mpv restart/non-EOF
settlement accounting instead of optimistic seek-target success; and accepted-seek diagnostics.

The website profile fixes are deployed separately and require updated native clients for the
complete path. Active profile selection remains device-local. This beta includes Apple and Android,
retains the Beta 20 touch-player/crash repairs and the earlier Android Beta 18 feature set, and
does not claim universal Dolby Vision/NNTP stability or complete Apple/Android visual parity.

See [the full Beta 21 notes](docs/releases/0.4.0-beta.21.md) for behavior, checks, remaining limits
and installation.

## 0.4.0-beta.20 - Working iPhone/iPad playback and cleaner touch controls

Apple build **258**. Publishes the iPhone/iPad crash repair, cleaner touch player,
all fourteen real seek-bar styles, pinch Fit/Fill, TV-inspired Mac/iPad navigation, unobscured phone
detail controls and Search, and explicit selected add-on highlighting described below.
Beta 19 did not publish: its Mac image ran out of space inside the automatically sized destination
filesystem even though the build runner had free space. Beta 20 uses fresh packages from a new
immutable tag. The Mac packager now uses the apparent source size with explicit filesystem headroom,
checks host free space separately, and mounts the completed image read-only to verify app metadata,
the matching signature, safe framework links and the Applications install link before release.
The player and playback-engine code is unchanged by this packaging correction.

See [the full Beta 20 notes](docs/releases/0.4.0-beta.20.md) for all changes, testing and installation.

## 0.4.0-beta.18 - Playback settlement, Mac redesign, Android Usenet, and account sync

Published **1 October 2026** as [Latest beta](https://github.com/VortXTV/VortX/releases/tag/v0.4.0-beta.18),
Apple build **254**, Android version code **239**. Includes the work since
Beta 17: owned AVPlayer recovery and subtitle settlement, the native Mac sidebar and in-window
Settings, the iPhone hero-seam Watch action, Android Newznab indexers and prioritized NNTP servers,
Trakt Continue Watching and manual check-in, phone Library segments, remote add-on ordering,
cross-client Home rail backup/sync, and verified native owner-library history.
Also repairs the observed cache-trim/false-EOF/restart sequence, paused slow-reopen target loss,
Android filmography selection races, deferred remove/re-add ownership and separate viewing versus
membership clocks without fabricated progress.

See [the full Beta 18 notes](docs/releases/0.4.0-beta.18.md) for the complete behavior and verification
boundaries. Tagged packages, signing, checksums, Latest and the Apple and Android update feeds passed
their release checks. This is not a claim that every playback problem is solved or that Android looks
identical to the Apple apps.

## 0.4.0-beta.17 - Resume recovery, binge playback, skip controls, and Android fixes

Apple build **253**, Android version code **238**. Includes the completed changes since Beta 16:
failed-resume retirement across replacement chains, real first-frame admission at zero, configurable
5/10/15/30-second automatic skipping with Off and Cancel, Android player/source/prewarm ownership,
episode targeting and track-inventory fixes, recoverable opt-in watched-download cleanup, account-owned
watch suggestions, Trakt/Top Shelf artwork, file-matched subtitles, bounded batch metadata recovery,
web source paging and live skip parsing, and artifact-bound Android update metadata.

See [the full Beta 17 notes](docs/releases/0.4.0-beta.17.md) for behavior, installation, tests and limits.
Fresh device/provider testing, the Mac/iPhone redesign and full Android visual/feature parity remain
open; this entry does not claim blanket playback closure.

## 0.4.0-beta.12 - Apple playback recovery, add-on sync, and Usenet

**Install this over any earlier build.** Beta 12 brings together the Apple fixes and features landed since Beta 10: playback-state recovery, more reliable add-on ordering and watch-state sync, artwork repairs, multiple Usenet servers, direct NZB indexers, and related titles. Apple build **245**.

Beta 11 did not publish: its packaging run ran out of disk space. This release uses a fresh tag and fresh packages from current source, including the later fixes. It is promoted as **Latest** while retaining its beta name. Apple TV, iPhone, iPad, and Mac are included; Android is not attached.

### What's new

**Keep more than one Usenet server.** Save, edit, disable, remove, and prioritize multiple NNTP servers. Existing single-server settings migrate. The resolver preserves the servers supplied by your add-on, then tries your ordered saved servers, then the existing TorBox cloud fallback when configured. Credentials stay in account-scoped secure storage. TorBox cloud fallback requires its API key and may need to prepare an uncached job; it is not a promise of instant playback from every provider.

**Search NZBGeek and other Newznab indexers directly.** Indexer settings now feed the normal Apple source lists. A series search uses the episode you selected, not a stale watched episode, and completed empty searches do not keep restarting. Requests and results are scoped to the active account, profile, and configuration. HTTPS credentials and NZB links are excluded from diagnostics and settings backups.

**Open prequels, sequels, and collection neighbors.** Apple detail pages now expose explicit related-title links supplied by add-ons. Known TMDB movie collections also show adjacent releases by date. This is not a complete anime relationship database or an inferred story chronology.

### What's fixed

**An interrupted AVPlayer seek can recover instead of silently hanging.** A current seek could return “not completed” after its recovery deadline had already been cancelled, leaving neither a successful landing nor a recovery owner. The completion now checks the exact request, item, and load first. An interrupted current seek uses the existing target-owned remux recovery; a direct asset reports a retryable seek error. Old callbacks cannot cancel a newer seek, restore an obsolete position, or manufacture an episode ending. Committed pause state and track choices are retained.

**Paused seeks show the position and subtitle cue where the player actually landed.** AVPlayer can land slightly away from the requested time. The producer's buffer accounting already used that actual landing, but the paused controls and cue could keep showing the requested position until another clock tick. They now use the same accepted landing.

**A rejected retry no longer leaves the old video under a new spinner.** Apple TV used to clear the live surface and start a fresh load timeout even if the engine refused the replacement. State resets, selection restoration, and the new timeout now belong only to an accepted load. A refused load also retains the current resume-seek watchdog instead of cancelling the last recovery owner.

**Pause, Play, and old end-of-episode work stay with their own playback session.** Play during a paused remux recovery publishes the resumed intent before waiting for restoration. Rewinding cancels the previous paused EOF and its tail recovery; an old same-item callback cannot restart from the wrong point or jump to the next episode. Blocked seek admission has a request-owned deadline, and successful seeks immediately reconcile the producer's retained buffer even while paused. These are targeted state and liveness fixes, not a longer generic stall timer.

**Changing players uses the current source.** AVPlayer and VortX Player handoffs retain the selected URL, request headers, episode, position, and transport intent. A late frame from the old mount cannot cancel a fresh-link recovery. Selecting an already-mounted engine with a newly resolved URL issues that load instead of silently ignoring it. This includes the provider-reconnect path used by TorBox.

**Startup keeps a valid video surface intact.** The drawable is sized before mpv initialization. The first layout no longer tears down an already-valid decoder with a video-track reset; a genuinely unsized surface still has its one-shot recovery. Mac backing-scale changes use the native resize/wake path. This removes a concrete source of avoidable startup work without pretending every reported ten-second start has the same cause.

**Hardware decoding has a second hardware route before software.** Apple devices try direct VideoToolbox, then VideoToolbox copy-back when direct surface import is unavailable. Explicit decoder overrides remain respected. Simulators retain their separate direct-only policy because their upload limitation is different. Diagnostics refresh codec and pixel-format evidence after reconfiguration so later fallback reports describe the active state.

**Native subtitle backgrounds respect the selected style more closely.** Both text-background attributes are now set explicitly: the enclosing subtitle window is transparent, while the selected outline, shaded, or box style controls the character background. This preserves the earlier single-renderer fix. Authored or bitmap subtitles and system accessibility overrides can still affect the result.

**NNTP reads are allowed to keep making progress.** A continuously downloading article could be cancelled by an absolute 20-second timer. Nonempty incoming data now renews the inactivity timer, with a separate overall safety bound and article-size ceiling still enforced. Completion, cancellation, and failure retire both timers. Healthy foreground pauses retain useful NNTP data. Existing archive, byte-range, seek, reopen, and provider-failover protections remain in place; live throughput and article availability still matter.

**Continue Watching can repair its episode list without losing the selected episode.** Refresh accepts a valid initially unloaded model and binds returned metadata to the exact series and episode request. Stale refresh callbacks cannot overwrite a newer request. Temporarily missing metadata no longer discards a matching watched-completion intent; a later explicit unwatch cancels that intent rather than having it replay unexpectedly.

**Your add-on order is an explicit choice, not response timing.** A routine sync cannot replace a newer peer order with this device's stale applied order, and a partial engine snapshot cannot shrink the saved roster. Failed uploads retain pending reorder intent; delayed acknowledgements cannot erase a newer edit. Source groups follow the app's add-on order, and reordering invalidates the live source cache so slow responses do not determine placement.

**Removed add-ons stay removed, and missing owned add-ons can recover.** Snapshot decoding retains the last valid roster on failure. Account restoration respects removal/reinstall records and can repopulate a partially hydrated engine from the already-fetched current document without requiring a restart. Older documents and stale account credentials are rejected. All devices should be updated: an older client still contains its old sync behavior.

**Turning off Stremio mirroring actually keeps VortX-owned changes local.** Installing, restoring, removing, and replacing app-owned add-ons use local collection actions when mirroring is disabled. Routine refresh respects the setting, while deliberate Stremio import remains available. Changing an add-on URL validates the replacement before removing the working descriptor and preserves its slot.

**QR add-on pairing keeps the authority issued by the relay.** Claim and acknowledgement use the correct paired-session authority instead of losing it between steps.

**Library progress and watched actions merge as complete observations.** Episode, position, duration, and timestamp travel together. Newer peer progress can update Continue Watching cards and resume selection without overriding active playback or explicit local rewinds. Account and profile watched/unwatched actions keep a record of their order, badges read the merged state, and whole-season marking writes the history carrier once. Durable watched history is kept separately from the short Continue Watching rail.

**Late artwork reaches the screen, including episode images and heroes.** Same-title updates now publish changed posters, backgrounds, logos, episode inventories, thumbnails, and trailers after the original model has appeared. Large-image decode permits remain held for the full load. This fixes publication and resource-accounting defects, not absent upstream images.

**Trakt Continue Watching can resolve its supplied artwork.** Scheme-less image URLs are accepted, local library art is available as a fallback, and cached aliases join only the exact title instead of unrelated same-name entries.

**Apple TV contribution records stop growing an oversized preferences value.** Successful source records move into an atomic file, with verified migration and a small recovery marker, instead of accumulating tens of thousands of entries in UserDefaults.

**Seek-preview failures no longer trigger a retry storm.** Generation-aware cancellation and bounded backoff preserve later recovery without repeatedly hammering an unavailable preview source. A missing community preview is still reported honestly rather than invented.

### Website and account

The separately deployed vortx.tv dashboard update is retained: one-time Stremio import uses the official API directly, preserves the entered password exactly without storing it, and distinguishes credentials, network, and malformed-response failures. Cancellation or account changes invalidate older attempts. Dashboard add-on edits are serialized, preserve ownership and order, and refresh from the encrypted account document.

An account save is not proof that every device installed a manifest. The separately hosted manifest proxy and any remaining cross-device conflict still need their own evidence; this release does not claim to have repaired an unidentified proxy deployment.

### Verification and limits

Focused production-policy and source-contract tests cover the repaired ownership, pause/seek, source ordering, watch-state, artwork, QR, indexer, and NNTP paths. Real loopback fixtures cover streaming articles, raw/archive byte ranges, cancellation/reopen, and two-provider fallback. Apple engine and platform builds are checked separately from those protocol tests.

Public packaging is bound to the immutable tag, build number, package metadata, checksums, and signed feed record. The workflow verifies the install-feed routes before publishing and checks the public assets afterward. It reclaims finished build inputs before creating the Mac disk image and verifies the Mac ad-hoc signature.

Physical Apple TV testing remains essential for sustained Dolby Vision playback, real-provider NNTP throughput, frame pacing, pause/seek/source switching, and the exact ten-second-start report. The separate iOS pre-player crash report has no captured stack establishing its cause and is not labelled fixed by this beta. Passing synthetic fixtures is not a guarantee that every field playback failure is resolved.

### Android

No Android package is attached to this Apple-priority beta. The source retains the bounded split-audio trailer-loading correction, but broader Android MPV/audio stability, remote focus, Back handling, Shield testing, and Apple-style detail/hero and feature parity remain follow-up work. No unverified percentage-complete claim is made.

### Please test

- Resume a series from Continue Watching, seek backward while paused, press Play, then use Next and Previous. Confirm the right episode, position, and watched mark.
- Pause a compatible Dolby Vision title, resume it, and switch players or sources. Export this build's diagnostic if it freezes, reconnects, or falls back.
- Test fresh starts and high-bitrate playback, including a source that uses VideoToolbox copy-back.
- Reorder, remove, reinstall, and replace add-ons on two updated devices, including offline changes and relaunch. Check source-group order as well as the add-on list.
- Test watched/unwatched changes and library/CW progress across TV, phone, and Mac.
- Try your prioritized NNTP servers and NZBGeek/Newznab searches, including an episode advance, pause, and backward seek.
- Check the previously missing anime artwork, Trakt thumbnails, related-title links, QR pairing, and native subtitle background style.

### Install

**Mac (.dmg, easiest, never expires).** Download `VortX-macOS-v0.4.0-beta.12-ci.dmg`, drag VortX into Applications, then clear Apple's one-time quarantine: open it once, click Done, then **System Settings > Privacy & Security > Open Anyway**. Full guide: **[Install on Mac](https://github.com/VortXTV/VortX/wiki/Install-on-Mac)**.

**iPhone, iPad, Apple TV (sideload the IPA).** The IPAs are unsigned distribution packages; re-sign them with Sideloadly, AltStore / SideStore, Signulous, or your sideloading service. No jailbreak is required. For updates, add the [VortX install source](https://raw.githubusercontent.com/VortXTV/VortX/main/altstore/source.json). Full guide: **[Installing on iPhone, iPad, and Apple TV](https://github.com/VortXTV/VortX/wiki/Installing)**.

Each Apple asset has an entry in `SHA256SUMS-ci.txt` so you can verify the download against the [public release workflow](https://github.com/VortXTV/VortX/actions/workflows/release-tvos.yml).

<!-- vortx-build: 245 -->
<!-- vortx-platforms: apple -->
<!-- vortx-channel: latest-beta -->

## 0.4.0 Beta 10 - Playback recovery, NNTP streaming, and Continue Watching

**Install this over any earlier build.** Beta 10 brings the Apple playback repairs made since Beta 8 into one update: Continue Watching episode recovery, pause and seek ownership, on-device Usenet streaming, and stricter Dolby Vision output checks. Apple build **243**.

Beta 9 did not publish: release validation caught an iOS 16 compatibility error. Beta 10 includes that correction and is built under a new protected tag; no package from the failed build is reused.

### What's fixed

**Continue Watching keeps its episode navigation.** Opening a series from Continue Watching can recover its episode inventory without waiting for every source search to finish. The player validates the returned series and episode before using that inventory. If episode metadata is missing at the end of playback, it opens the episode picker with a refresh path instead of assuming this is the finale and returning Home. Manual Next and Previous can use the recovered inventory.

**The episode you selected remains the episode you return to.** A failed playback attempt no longer restores a different, previously watched episode on the detail page. Source changes also restart any episode-metadata request owned by the current playback session instead of leaving an older request in charge.

**Pausing does not spend the recovery clock.** Startup, resume, and AVPlayer progress recovery measure active playback time, excluding explicit viewer pauses. Play, seek, and source-retry actions update the current transport intent. An older pending operation cannot later reinstate the pause state or position that you have already changed.

**Seeking backward can release a throttled Dolby Vision producer.** Producer buffer accounting is rebuilt from the media that is actually retained after the seek. Position callbacks queued before the seek are rejected, and newly produced segments are counted once. This repairs a path where the producer could remain throttled while the player waited for data.

**AVPlayer restores playback and track choices as separate operations.** Position and pause state are restored when the replacement item is ready; late audio/subtitle group loading cannot seek back to an old position. Audio changes retain their recovery and rollback behavior. A failed external-subtitle download no longer discards the working native selection, and an older download cannot override a newer subtitle choice.

**Changing players uses the current source.** Switching between AVPlayer and VortX Player keeps the selected source URL, required request headers, and current playback context instead of reopening the original launch source. Resume-origin reuse is restricted to the same logical source request. VortX Player also fences EOF recovery to the seek that created it and releases completed cache-refill holds.

**NNTP streaming has a repaired byte pipeline.** Multipart RAR volumes are parsed individually, split archive and HTTP byte ranges are handled consistently, yEnc decoding avoids the previous expensive per-byte path, and normal range-request teardown no longer cancels healthy streaming. NNTP framing, bounded read-ahead, and reusable stream lifecycle receive further fixes. Backup-server responses cannot revive a cancelled reader or inherit a stale primary-server error.

**Paused NNTP playback keeps useful buffered data.** A healthy foreground pause no longer sheds the open Usenet buffer. Local NNTP playback in VortX Player uses an automatic startup cushion rather than relying on the viewer to pause immediately after opening the video. Resume and subsequent manual seeks retain separate ownership. Provider throughput and article availability still determine whether a particular release can sustain playback.

**On-device NNTP is eligible for Dolby Vision when the source qualifies.** The player's own validated loopback NNTP URL is no longer rejected solely for being local. Remux must be enabled and the source must meet the DV path's requirements; non-DV sources and an explicit VortX Player preference remain supported. A local Apple TV URL is not sent to a separate Mac remux server that cannot read it.

**Dolby Vision output must match its declaration.** A failed Profile 7 metadata conversion now stops before the original, incompatible metadata can be muxed under a Profile 8.1 declaration. Missing required DV configuration and an invalid initialization brand also fail explicitly. An already correctly branded init remains valid. These are output-integrity repairs, not a claim that every reported DV stall had this cause.

**Remote streaming-server Test and Save agree.** Both actions use the same normalized endpoint and validation policy. A response to an older address cannot validate a newer edit, addressing the case where Test reported reachable but Save and Use immediately rejected the server. The shared settings view retains iOS 16 compatibility, with a deployment-target type-check covering its lifecycle handlers.

**Release information is current again.** The in-app What's New version and bundled changelog now identify Beta 10 instead of retaining Beta 2's metadata. The release pipeline verifies the new packages and publishes matching update-feed and AltStore metadata.

### Subtitles and verification

WebVTT timestamp headers now use the canonical LOCAL-then-MPEGTS form. Full cue intervals and stable identities remain intact across segment boundaries.

The production AVPlayer/remux harness covers audio-selection recovery, pause, backward seek, playback progress, and failed-selection rollback. Production libmpv checks cover paused/playing cache recovery and fresh-start seek behavior. Focused tests cover Continue Watching inventory and EOF handling, pause clocks, resume ownership, producer re-anchoring, NNTP routing, and DV initialization integrity.

**Built-in subtitle duplication is not declared completely resolved.** The native-renderer repro did not produce usable subtitle-output evidence. A separate risk involving cues extended after subtitle segments have been published remains under investigation; Beta 10 does not introduce an unverified timing rewrite or claim physical Apple TV long-run DV/subtitle validation.

### Android

This beta contains **Apple packages only**: iPhone/iPad, VortX and VortX Lite for Apple TV, and Mac. Android playback, interface parity, and redesign work remain a separate follow-up; no Android package is attached to this beta.

### Please test

- Open a series from Continue Watching, check the episode list, and use Next/Previous before and after one episode ends.
- Pause for several minutes, resume, then seek backward and forward in both players. Confirm playback resumes at the requested position.
- Try an NNTP episode without the manual pause-to-buffer workaround, then test pause/resume and source changes.
- With remux enabled, test a known compatible DV source and check whether the TV remains in Dolby Vision.
- Change built-in/external subtitles and audio tracks. If doubled subtitles or a stall remains, export the new diagnostic from this build.

### Install

**Mac:** download the DMG, open it, and copy VortX to Applications.

**iPhone, iPad, and Apple TV:** download the appropriate IPA and sign/install it using your sideloading method. VortX and VortX Lite for Apple TV are separate packages; choose the one you normally use. See the [installation guide](https://github.com/VortXTV/VortX/wiki/Installing).

For feed-based updates, use the [VortX AltStore source](https://raw.githubusercontent.com/VortXTV/VortX/main/altstore/source.json). The release includes `SHA256SUMS-ci.txt`; the public [Apple release workflow](https://github.com/VortXTV/VortX/blob/main/.github/workflows/release-tvos.yml) checks the source tag, package metadata, artifact digests, and deployed feeds.

<!-- vortx-build: 243 -->
<!-- vortx-platforms: apple -->

## 0.4.0-beta.2 (build 236)

This Apple-only beta carries the playback, subtitle, navigation, library, and Mac fixes collected since Beta 1. Android is not attached to this build. Please test this beta on your own Apple devices, especially the Dolby Vision and subtitle cases below.

### What's fixed

**Playback recovery is less likely to mistake waiting for failure.** AVPlayer and the remux path now keep recovery tied to the current item, producer, and playback generation. Recovery work from an older item cannot take over a newer one, and bounded reconnect handling avoids turning cleanup into a false successful end. Apple TV, iPhone, iPad, and Mac.

**A recovery item cannot forget that Dolby Vision already worked.** Once the current stream has produced a Dolby Vision picture, replacing its AVPlayer item no longer resets that evidence and reopens the HDR10 fallback path. Unsupported Dolby Vision can still use the guarded initial fallback before any DV picture has appeared. Apple TV, iPhone, iPad, and Mac.

**Built-in subtitles keep one consistent interval across segment boundaries.** A cue spanning two HLS segments now carries its complete original start and end in both segments, with the same timeline mapping and identity. Previously the second copy could be clipped to a different start, giving AVPlayer overlapping but different cues. Proven duplicate ASS render records are also removed without deleting distinct dialogue that shares a timestamp. Apple platforms.

**A subtitle failure no longer turns healthy video into a failed stream.** If an already-advertised subtitle track becomes unavailable, its last valid playlist remains fetchable and only that subtitle route ends. Temporarily delayed subtitle preparation retains the prior valid subtitle window while video continues advancing, instead of starving the video playlist and triggering a restart or fallback. Apple platforms.

**External and built-in subtitles do not compete during selection.** The external subtitle overlay waits for native subtitle deselection to settle, including when the native track list arrives late. Selection retries and refreshes belong to the current item, so an old selection cannot activate a second renderer on its replacement. Apple platforms.

**Pausing no longer invites an unwanted recovery or episode change.** A paused item stays paused while delayed playback and end notifications settle, and the selected playback intent remains attached to the current session. Apple TV, iPhone, iPad, and Mac.

**VortX Player can resume after its long-pause cache cleanup.** The old cleanup could empty a fully downloaded buffer, then let Play turn that empty buffer into a real end-of-file. The app hid that event, leaving a frozen picture and a player that could no longer seek. Cache clearing and the position-preserving recovery seek now run as one player command, retaining the user's pause state without leaving a gap for that false ending. The same correction covers memory-pressure cleanup during playback. Apple TV, iPhone, and iPad.

**Your seek takes precedence over an old resume request.** Seeking backward, forward, or to a chosen position cancels the superseded Continue Watching resume work, including its delayed watchdog and system media-control paths. A prior refill watchdog cannot keep seeking to an old target or issue recovery seeks while manually paused. Apple platforms, with the refill watchdog correction on Apple TV.

**Continue Watching resumes the title you selected.** Episode handoff and library state stay tied to the loaded title and account, including after a profile transition or a delayed refresh. Apple platforms.

**A failed resume seek does not leave a false playback position behind.** Resume state is reconciled with the active player, a successful seek cancels its old watchdog, and a failed seek retains the guard against overwriting saved progress with an unintended start position. Continue Watching also hands the selected episode and current saved progress to the player instead of reusing an older cached position. Apple platforms.

**Manual Next works when playback starts from Continue Watching.** A next-episode request waits for the episode metadata it needs and completes for the current series, rather than becoming a dead button until the first automatic transition. Next-episode preparation and cancellation remain tied to the active playback session. Apple TV, iPhone, iPad, and Mac.

**Episode navigation keeps its focus.** Up from an episode remains in the episode list until the defined boundary, and the next-episode handoff retains the expected focus instead of jumping to an unrelated action. Apple TV.

**Library and watched changes stay current.** Recent watched and library actions update the visible title promptly, and Continue Watching avoids duplicate entries for the same episode or movie. Apple platforms.

**Source and audio choices survive supported recovery.** A source refresh or player replacement retains the selected identity and audio intent while stale callbacks are fenced out. Apple platforms.

**TorBox sources get a fair retry.** A temporary provider response can recover without discarding the selected title or making you start over. Apple platforms.

**More title details respect your preferences.** Movie source lists can be filtered by audio language. Tab visibility and discovery preferences stay with their profile through profile changes, backup, import, and sync. Apple platforms.

**Plex linking displays the right kind of code.** The app requests the short code accepted by plex.tv/link instead of a long authorization PIN that the link page cannot accept. Apple platforms.

**Mac settings return to the in-window floating design.** The floating Settings shell is back. Hero artwork sizing also falls back safely when a Mac window has not yet acquired a display. Mac.

**Apple artwork scales up only where it helps.** 4K-capable Apple TV and high-resolution Mac can use adaptive 4K hero artwork while mobile and lower-resolution surfaces keep conservative image sizes and bounded decoded memory. Apple TV and Mac.

### Still needs device testing

Physical Apple TV long-run testing remains useful for Dolby Vision continuity, HDR fallback, subtitle timing, and recovery after extended pauses or network reconnects. A passing build is not proof that every television, source, or provider behaves identically.

### Android

Android is not attached to this Apple-only beta. Android playback parity and the broader sync and provider work continue separately and will return in a later integrated release.

### Install

**Mac (.dmg, easiest, never expires).** Download `VortX-macOS-v0.4.0-beta.2-ci.dmg`, drag VortX into Applications, then clear Apple's one-time quarantine: open it once, click Done, then **System Settings > Privacy & Security > Open Anyway** (or run `xattr -dr com.apple.quarantine /Applications/VortX.app`). Full guide: **[Install on Mac](https://github.com/VortXTV/VortX/wiki/Install-on-Mac)**.

**iPhone, iPad, Apple TV (sideload the IPA).** Download the matching `VortX-iOS-v0.4.0-beta.2-ci.ipa`, `VortX-tvOS-v0.4.0-beta.2-ci.ipa`, or `VortX-tvOS-lite-v0.4.0-beta.2-ci.ipa`. The IPAs are unsigned, because VortX is distributed outside the App Store with no Apple Developer ID yet, so you re-sign them yourself with Sideloadly, AltStore / SideStore, or Signulous. No jailbreak. For one-tap updates, add the VortX source to AltStore / SideStore or your sideloading service so new builds appear automatically: **`https://raw.githubusercontent.com/VortXTV/VortX/main/altstore/source.json`**. Full guide: **[Installing on iPhone, iPad, and Apple TV](https://github.com/VortXTV/VortX/wiki/Installing)**.

The release also includes `SHA256SUMS-ci.txt` so you can confirm each download matches what the public [GitHub Actions workflow](https://github.com/VortXTV/VortX/tree/main/.github/workflows) built from this code. Android packages are intentionally not attached to this beta.

<!-- vortx-build: 236 -->
<!-- vortx-platforms: apple -->

## 0.4 Beta 1 (build 235)

### Playback and Dolby Vision

**AVPlayer recovery now distinguishes an advancing remux from a failed playback surface.** Recovery considers producer progress, the playable buffer, and the current player-item generation. Ordinary waiting is not by itself permission to restart the stream. A genuinely frozen playback surface has a bounded recovery path, and the hard-stall clock resets when playback actually advances. Apple TV, iPhone, iPad, and Mac.

**Replacement items cannot leave the player waiting indefinitely for their first frame.** A replacement has its own startup deadline and recovery budget. The deadline respects manual pause, resumes with the remaining active time, and does not let an old item's callbacks control the replacement. Selected playback intent, including the owned audio/subtitle choices, is retained through supported recovery. Apple TV, iPhone, iPad, and Mac.

**The remux buffer and AVPlayer now agree using elapsed playback time.** Bitrate evidence is sampled over time rather than treating frequent watchdog calls as elapsed seconds. Missing evidence applies a conservative forward-buffer fallback, while later valid evidence can establish the byte-backed limit. The fallback is applied before coupling is marked complete, so a misleading completed state cannot leave the previous buffer request active. Apple TV, iPhone, iPad, and Mac.

**Remux cancellation and progress cross threads safely.** The input producer, FFmpeg interrupt callback, and playback watchdog previously shared unsynchronized scalar fields. An opaque C11 atomic bridge now carries cancellation, startup records, and the input-byte high-water mark; the FFmpeg context remains on its producer thread. The callback still interrupts only for cancellation. The concurrency regression passes with ThreadSanitizer. This repairs a confirmed data race, not a claim that every reported Dolby Vision stall had the same cause. Apple TV, iPhone, iPad, and Mac.

**Native subtitle cues no longer share an identity merely because their timestamps match.** Cue identity accounts for distinct content, preventing different built-in cues at the same time from colliding in the native subtitle path. Apple platforms.

### Debrid sources and switching players

**A stale native debrid link can be refreshed without asking you to select another source first.** Recovery retains the selected source's identity and can obtain a fresh native link. An engine switch joins an in-flight refresh instead of mounting the stale URL again. Explicit picks retain explicit failure behavior; automatic choices retain their separate failover policy. Apple TV, iPhone, iPad, and Mac.

**Cancelled refreshes retire their ownership.** Leaving a source, changing playback intent, or cancelling a refresh cannot leave an in-flight marker blocking the next attempt. Recovery is rearmed for the current item and source rather than inheriting a spent or cancelled transaction. Apple TV, iPhone, iPad, and Mac.

**Native debrid media uses the vetted request gateway.** URL validation, redirect handling, public-address checks, and DNS-pinned transport are applied to native playback while preserving the selected source's required request headers. This is client-side hardening, not a promise that a provider outage or expired entitlement can be repaired by the app. Apple platforms.

### Apple TV navigation and binge watching

**Up from an episode stays in the episode list.** The detail page no longer handles every episode's Up press as an instruction to jump to Add to Library. Only the first episode owns the upward exit, and Down from that first row explicitly targets the second episode. The regression tests cover both boundaries. Apple TV.

**The next episode's transport can warm at the safe preparation boundary.** The preparation policy permits useful advance warming while retaining its cancellation, generation, and bounded-work guards. This improves readiness at the handoff without promising instantaneous starts for an unavailable or slow source. Apple TV.

**Player source navigation retains stable accessibility identities.** Source rows and navigation targets remain attached to the same source across refreshes, helping preserve remote and accessibility focus instead of sending it to a newly rebuilt row. Apple TV.

**Changing source audio preference invalidates the right ranking cache.** Cached source-language scores are isolated by their language preference so a newly selected preference does not reuse the previous selection's scores. Apple platforms.

### Updates, previews, and integrations

**There is now a visible Check for Updates action.** Apple Settings shows progress and a useful result instead of requiring the automatic prompt to appear. Discovery checks the appcast and supported GitHub fallback, binds downloads to the advertised release tag, preserves retry state across lifecycle changes, and retains presentation ownership so a valid update is not silently consumed behind another screen. Apple TV, iPhone, iPad, and Mac.

**The update feed has additional publication safeguards.** Published feed recovery and the release coordinator's Latest-mode request were corrected. The combined beta gate now checks Android filenames against the numeric package version while retaining the complete beta tag for release identity. Beta releases retain their prerelease identity; stable and beta artifacts are verified against the exact release tag. A previously installed build still runs its own updater until it is upgraded, so this release cannot retroactively add the manual button to an older installation.

**Seek-preview capture and community upload eligibility were corrected.** Preview work and upload admission respect their actual capture capability and the master community-consent switch. Upload admission reports its decision to the caller instead of allowing a rejected contribution to look accepted. Preview availability still depends on a usable local capture or community result. Apple platforms.

**Catalog and collection choices stay with their profile.** Profile discovery preferences are isolated through profile changes, backup/import, and sync, including the refresh of the active collection model. One profile's browsing choices should not leak into another. Addresses [#215](https://github.com/VortXTV/VortX/issues/215). Apple platforms.

**External player handoff includes the title's media identity.** Supported external-player links carry the available identity metadata as well as the stream, so the other player can identify the item more reliably. Addresses [#217](https://github.com/VortXTV/VortX/issues/217). Apple platforms.

**The seeding reminder follows native playback eligibility.** The reminder is gated on the playback path that actually supports the native seeding action. iPhone and iPad.

### Android and the next parity pass

**Apple and Android use the same Beta 1 release identity.** Android is rebuilt from the same tagged source with versionCode 235 and the existing production signing identity. Both Android packages contain phone/tablet and TV interfaces: the mpv package is the sideload package; the Media3 package is the Google Play-oriented engine variant. These names do not mean phone-only or TV-only packages.

**The broader Android TV redesign is planned, not claimed complete in this beta.** Apple TV is the reference for the Home hero, Detail layout, action and source placement, episode navigation, settings, and focus restoration. The new Android parity prototype is excluded while its audio-selection race findings are corrected. The follow-up is tracked in [#219](https://github.com/VortXTV/VortX/issues/219).

### Validation and installation

This beta contains the post-0.3.16 changes described above, not a rollback to an older beta. Protected CI builds fresh Apple and Android packages from `v0.4.0-beta.1`, verifies source identity, Android signing and ABIs, checksums, and the combined draft before publication. Physical Apple TV Dolby Vision/HDR soak tests and Android TV remote/playback checks remain separate from compile and policy-test results.

The historical trailer short-read and transient-window retry fixes remain present and were already included in 0.3.16. This beta does not claim a newly proven fix for every report of a trailer ending early.

For Apple, choose the matching iOS IPA, Apple TV VortX or VortX Lite IPA, or Mac DMG. For Android, choose the APK ending in `-mpv-universal.apk`; the one ending in `-play-media3-universal.apk` uses Media3. Both universal APKs support `arm64-v8a`, `armeabi-v7a`, and `x86_64`. Keep the existing package/signing lineage when upgrading, and verify the release's checksum and signing-provenance files.

## 0.3.16 (build 234)

### Cross-platform reliability release

**The action you chose stays attached to the right title, player, profile, and account.** This release closes a broad class of timing failures across Apple and Android. Starting a different title, switching profiles, signing out, removing an add-on, marking something watched, dismissing player controls, or recovering from interrupted playback can no longer let delayed work from an earlier screen or session overwrite what you are doing now.

### Playback

**A pause stays paused.** On Apple, an internal cache flush or delayed end notification can no longer impersonate episode completion while AVPlayer is manually paused. A paused movie cannot restart by itself, and a paused series episode cannot advance to the next episode without the viewer choosing Play.

**Apple recovery keeps the selected player while it remains healthy.** Stall recovery preserves AVPlayer intent, avoids discarding a healthy remux producer, keeps the track-reset behavior required by libmpv, and prevents competing recovery owners from selecting the wrong fallback. A genuine terminal failure remains a failure instead of being translated into a successful end during cleanup.

**Android mpv is safer under buffering and teardown pressure.** Cache-starvation recovery is bounded, unsupported disk-cache behavior is no longer advertised as a fix, native handle destruction is serialized, and reentrant startup, teardown, terminal-event, audio-fallback, and engine-handoff paths are fenced so an old player instance cannot take control of a new session.

**Audio and subtitle selections survive the recovery that owns them.** The selected audio route is retained through supported player handoffs. Android Media3 and mpv subtitle sidecars isolate request headers, validate DNS and destinations, close cancelled responses, retain the correct request owner, bound copied content, and allow workers to exit cleanly.

**Player controls remain usable on a remote.** Android TV compacts overflowing controls, restores focus to the control that opened a sheet, and returns from the player without leaving the app trapped in the wrong orientation. Apple TV source-column navigation now has a defined upward boundary.

### Continue Watching, Library, and watched state

**The same title has one cross-platform identity.** Apple, Android, and web now share the same Continue Watching identity and deduplication rules. The same series is less likely to appear twice after sync, provider-scoped episode identifiers no longer collide, and movie identifiers retain the suffixes required to distinguish the actual item.

**Removing a Continue Watching item sticks.** Removal tombstones persist and merge deterministically across devices, so an older copy cannot resurrect a row that was deliberately removed.

**Library and watched actions apply to the resident title and settled account.** Add or remove Library, watched or unwatched, per-episode, per-season, whole-series, playback-driven, and automatic Library effects are routed through explicit ownership policy. Recovered Android detail pages mutate the canonical loaded title instead of an obsolete route ID, and stale mutation completions cannot repaint a newer title or profile.

**Account transitions fail closed.** On Apple, late work from a prior profile or account cannot publish after account switching, logout, rejected authentication, or imported-away state. Long-running playback mutations retain the profile that started the session instead of redirecting to whichever profile happens to be active when a timer or end callback fires.

### Sources, add-ons, and loading

**Source results settle on the title you opened.** Android source fan-out paints usable partial results while serializing Re-find, cache decoration, and final settlement. An older request cannot overwrite a newer title, a slow cache lookup cannot replace a fuller source list, and automatic next-episode selection can still wait briefly for the remembered provider without blocking manual choice.

**Community JavaScript providers use a bounded media path.** Android validates public HTTP destinations, limits Binder payloads and settings by both character and UTF-8 byte size, controls runtime callbacks, and prevents stale or oversized request state from entering Media3.

**Add-on removals stay with the account that made them.** Android removal tombstones are account-scoped, survive a session retry, keep anonymous removals local, fold compatible legacy state safely, and clear deliberately on reinstall. Old account work cannot remove an add-on from the newly selected account.

**Apple stream proxying is strict without breaking legitimate IPv6.** Embedded requests pin vetted destinations, bound hostname resolution, reject active private and NAT64 targets, handle PREF64 and public IPv6 fallback correctly, and preserve valid playlist redirects and approved headers without widening the trust boundary.

### Apple updates and diagnostics

**Update notices are dependable again.** Apple TV, iPhone, iPad, and Mac schedule and present update checks from the active app lifecycle. A valid newer-version response is not lost during a transient lifecycle change, and presentation remains tied to the response that produced it.

**Diagnostics remain exportable and more truthful.** The always-on diagnostic channel is available when a log can be safely exported. Listener failures, playback recovery, HDR and trickplay capture, and update behavior retain their actual state instead of reporting a misleading completed action. Apple TV listener recovery also rebinds after a fresh failure without starting duplicate recovery attempts.

### Stability and security

**Stale asynchronous work can no longer take over the current action.** Profile changes, logout, player transitions, detail actions, watched updates, add-on effects, source refreshes, and listener recovery now use generation, target, and ownership fences at the point where results are published.

**Network work is destination-aware and bounded.** Community media, embedded proxying, Android subtitle sidecars, and Apple stream requests enforce tighter redirect, header, DNS, cancellation, size, and destination-lifetime rules.

### Release delivery

**Apple and Android are published together.** The Android packages (the mpv APK, the Media3 APK and the Media3 AAB) are built, signed and checked first but cannot be published on their own. The release goes out only once the Apple TV, iPhone, iPad and Mac packages are built and every package is checked against the same source.

**Built fresh for this release.** Build 234 is built from the `v0.3.16` tag, and every package, checksum, AltStore entry and update notice points at that same source.

### Known limits

- Builds, packages, signing, checksums and the update feed are checked automatically.
- Long Dolby Vision and HDR playback is not guaranteed on every Apple TV, display, cable and source.
- Android phones, Android TV, Shield and Fire TV still need more testing on real devices, including installs, updates, remote focus, audio, HDR, Dolby Vision, torrents, subtitles, picture in picture, Cast and long playback.
- TorBox availability is external. VortX avoids an invalid fallback route and preserves usable results from healthy search legs, but it cannot restore a TorBox hostname that is offline.

### Install

**Mac.** Download `VortX-macOS-v0.3.16-ci.dmg`, move VortX to Applications, then follow the [Install on Mac](https://github.com/VortXTV/VortX/wiki/Install-on-Mac) guide if macOS shows its one-time security prompt.

**iPhone, iPad, and Apple TV.** Sideload the matching IPA with Sideloadly, AltStore, SideStore, or your signing service. For automatic feed updates, add `https://raw.githubusercontent.com/VortXTV/VortX/main/altstore/source.json`. Full instructions are in [Installing on iPhone, iPad, and Apple TV](https://github.com/VortXTV/VortX/wiki/Installing).

**Android phone, tablet, Android TV, Shield, and Fire TV.** The usual build is the APK ending in `-mpv-universal.apk`, with the mpv player. It contains both phone and TV interfaces plus `arm64-v8a`, `armeabi-v7a`, and `x86_64`. The APK ending in `-play-media3-universal.apk` and the `.aab` file use the Media3 player and also contain both phone and Android TV interfaces.

**Verify every download.** The release includes Apple `SHA256SUMS-ci.txt`, Android `SHA256SUMS-android.txt`, and Android `SIGNING_PROVENANCE.txt`. The Android signing file records the signing check, the release tag and the source it was built from. Stable Android packages are production-signed.

## 0.3.15 (build 233)

### Stable release from the complete 0.3.14 beta line

**This is the cumulative stable release after 0.3.13.** It contains the complete work described in Beta 1 through Beta 31 below across Apple TV, iPhone, iPad, Mac, Android phone, Android TV, and supported Fire TV devices. That includes the VortX account and encrypted profile sync, Trakt and SIMKL, Plex, Jellyfin and Emby, add-on link import, Top Shelf and Match Frame Rate, rebuilt Apple and Android players, source ranking and filtering, subtitles and trickplay, downloads, IPTV, torrents and on-device usenet, the native Mac layout, update feeds, production Android signing, and three Android ABIs.

**Subtitles no longer drop Dolby Vision to HDR10.** A brief slowdown while preparing an optional subtitle track no longer stops an otherwise healthy stream and drops true Dolby Vision to HDR10. A buffer check that reported a false failure every quarter second is quiet now.

**The player tells you when hardware decoding is not in use.** When hardware decoding was requested but the video is being decoded in software, the player now says so, and the diagnostic log records the requested and active decoder for each file.

**Player and source controls are consistent across platforms.** Apple and Android detail pages offer truthful per-launch player choices, player source panels begin with Quality and Audio before the matching sources, and the Apple source menu preserves protected headers, torrent and usenet handling, debrid provenance, resume position, and external-player eligibility. Long Apple episode lists also gain an accessible Scroll to Top action.

**Search and diagnostics expose the useful path.** Debrid Cloud moves from a buried Settings navigation row to Search beside Play a Link on Apple platforms. Community trickplay failures retain a bounded reason category without logging URLs or secrets, and French Discover copy is complete for the new catalog rows.

**Community traffic is bounded and consent-aware.** Android community trickplay capture, fetch, upload, and TMDB-to-IMDb resolution stop when consent is withdrawn, including requests already blocked in transport. Community source contributions retry only temporary failures, with growing pauses between attempts, and stop when sign-in or the connection fails.

**Apple and Android are published together.** The Android packages cannot be published on their own; the release goes out only once every Apple and Android package and the update feed are checked. Checksum files now list the same file names you download.

### Android signing migration

Users of the public Android packages from Beta 1, Beta 6, Beta 10, or Beta 12 must uninstall that older package before installing 0.3.15 because those builds used a debug or preview certificate. Uninstalling removes that installation's local data, so sync or back up anything important first. The production certificate established by Beta 31 is retained for 0.3.15 and future in-place updates.

### Known limits

- The release process checks the source and tag, package checksums, the Android signing key, the three Android processor types, and that the Media3 build contains no GPL player libraries.
- Fresh installs, updates, remote focus, HDR and Dolby Vision, torrent resume and long playback on Android and Fire TV still need checking on real devices.
- The Dolby Vision fixes cover specific problems. Some sources, displays and cables may still stall.
- Auto-delete of watched downloads on Android keeps its existing opt-in behaviour. A safer version is still being worked on.

## 0.3.14 Beta 31 (Android versionCode 189)

### Android: signed mpv and Media3 beta

**Android releases are now properly signed.** Beta 31 produces a sideloadable APK with the mpv engine, an APK with the Media3 engine, and a Media3 AAB. Every artifact is bound to the release tag and source commit, checked against the pinned production certificate, and published with checksums and signing provenance. The Play artifacts continue to exclude GPL player libraries.

**The universal APK now includes 32-bit Fire TV support.** All required native layers are built and verified for `arm64-v8a`, `armeabi-v7a`, and `x86_64`, including both Rust engines, libmpv, the mpv seam, and the community-provider JNI library. The `armeabi-v7a` slice targets 32-bit Fire TV devices that meet the Android 8 / API 26 minimum.

**Preview-install migration:** the Android APKs attached to Beta 10 and Beta 12 used an earlier preview certificate. Android will not install Beta 31 over those previews. Uninstall the preview build before installing Beta 31. Beta 31 establishes the production certificate used by future VortX Android updates.

### Testing

Both Android builds are built and checked automatically, including their signing and that the Media3 build contains no GPL player libraries. Installs, updates, remote focus, HDR and Dolby Vision, torrent resume and long playback still need checking on real Android, Android TV and Fire TV devices.

Apple TV, iPhone, iPad, and Mac remain on Beta 30 build 232; Beta 31 adds Android artifacts and does not replace the Apple packages.

## 0.3.14 Beta 30 (build 232)

### Apple: playback reliability and player controls

**Dolby Vision no longer falls back to HDR10 after a quiet remux read.** A quiet read can no longer set a sticky soft interrupt that poisons later reads and forces the HDR10/libmpv fallback. Apple TV, iPhone, iPad, and Mac. On Apple TV, a completed resume seek also cancels its watchdog as soon as playback proves it reached the target, so a later manual seek cannot be mistaken for a failed resume and reapply stale recovery state. Apple TV's Dolby Vision diagnostics also report dependent-layer evidence honestly instead of claiming that an ordinary multi-video-track file discarded an enhancement layer.

**Pause, episode, and source controls behave like the action you chose.** Manual pause no longer lets an internal cache-flush EOF masquerade as episode completion and trigger auto-advance. Series playback keeps the selected episode when you return to the detail page, and the in-player Previous Episode and Next Episode actions now resolve and play their intended neighbours. The source selector again starts with Quality and Audio-language filters, with matching sources beneath them, rather than leading with audio. A title detail page also lets you choose the player before playback starts. Apple TV.

**Watching state is more reliable.** Episode watched marks no longer depend on a transient in-memory route, and Continue Watching deduplicates the same series rather than rendering it twice. Apple TV, iPhone, iPad, and Mac.

**Subtitles and seek previews recover their real data paths.** Subtitle fetches now accept repeated harmless non-framing response headers while still rejecting ambiguous duplicate `Content-Length` or `Transfer-Encoding` headers. Seek previews use the repaired capture path and stop repeatedly requesting unsupported HDR pixel formats after a failure. Apple TV, iPhone, iPad, and Mac.

### Diagnostics and source resolution

- Internal cache-flush EOFs are now suppressed instead of being mistaken for media completion; long flush durations seen in this diagnostic were background-suspended wall time, not foreground hangs.
- Crash reporting now distinguishes a prior unclean exit from a crash with captured signal or stack evidence.
- Frame telemetry showed rendering and capture pressure, not decoder drops, so this build fixes unsupported HDR capture handling and adds a repeated-capture circuit breaker. Physical Apple TV pacing verification remains part of the release follow-up.
- TorBox now removes the invalid account-host search fallback while preserving partial results from healthy search legs when the primary service is unavailable.

### Availability

**Apple-only beta.** Beta 30 is available for Apple TV, iPhone, iPad, and Mac. Android is nearly ready and is planned for Beta 31; only these release gates remain: production signing, signed install and upgrade verification, the 32-bit Fire TV `armeabi-v7a` support decision, and the physical phone and TV playback matrix. This beta does not include Android artifacts.

## 0.3.14 Beta 29 (build 231)

### Apple: the Mac app, rebuilt for the desktop

**The Mac app finally looks and feels like a Mac app.** The floating phone tab bar is gone: navigation now lives in a proper macOS sidebar (Home, Discover, Search, Library) with the same screens you know in the content pane. Settings moved into a real Mac Settings window with General, Playback, Subtitles, and Sources categories, reachable from the sidebar or the app menu, and every tab has a Command-key shortcut (Cmd 1 through 5). The window opens at a sensible size and resizes like any other Mac window. All of this is gated to macOS; iPhone, iPad, and Apple TV are unchanged.

**The Mac app got dramatically faster.** The player no longer rebuilds the whole screen several times a second while you watch; only the clock and scrubber tick. Tabs you are not looking at stop running entirely instead of hiding behind an invisible layer. Poster rails load lazily as you scroll, the detail page decodes its artwork once instead of twice with a full-window blur on top, download progress redraws twice a second instead of dozens of times, and the watch-history cache saves on a cadence instead of rewriting itself constantly during playback.

### Android: at full parity with Apple

**Everything Apple does, Android now does too.** This release completes the Android catch-up program across playback, sync, library, subtitles, and settings:

- Playback keeps your intent: a manual pause survives backgrounding when background play is off, your manual audio-track pick becomes your preferred language, skip buttons count down ("Skip Intro - 87s"), and late-night loudness normalization evens out volume (off by default, in Playback settings).
- Deleting a title from Your Library on one device now stays deleted everywhere, with the same removal-sync the Apple apps use.
- Your tab and the title you had open survive the app being killed; Continue Watching's first card offers one-tap direct resume that re-resolves fresh links at your saved position.
- Subtitles from add-ons and the community pool are downloaded with sane size and time limits so big-file subs stop failing, community releases appear automatically when a title has few or no embedded tracks, and listings from broken add-ons fail soft.
- Trailers show "Also available in" chips for other languages and tap to play that dub immediately, matching iOS.
- The Library gains Unwatched / In Progress / Watched / Short smart filters that combine freely, TalkBack users get a fully described scrubber and transport controls, and app language selection works below Android 13.

### Add-ons that stopped working are back

**Comet and StreamFusion (and any add-on on plain http) work again.** A security hardening introduced after build 215 accidentally required every add-on manifest to be HTTPS-only, which locked out community add-ons whose manifests live on plain http addresses or redirect through one, while well-hosted add-ons kept working. Manifests over public http addresses are accepted again. Every private-address protection still applies to both schemes: loopback, LAN, and other private addresses stay refused on the entry URL and on every redirect hop, redirects are still re-validated hop by hop, and the manifest size cap remains.

### The app now tells you when an update is out

**Update notices on Apple TV, iPhone, iPad, and Mac.** Sideloaded installs had no way to learn a new build existed unless you happened to check. The app now compares versions numerically (so 0.3.10 never sorts below 0.3.9), reads only published releases, checks at most once a day automatically (plus the manual Check for Updates menu action on Mac), and shows a dismissible notice when a newer build is available. Failing network probes stay silent.

## 0.3.14 Beta 27 (build 229)

### Apple: subtitles rebuilt, the source-list focus fix, and resume-seek recovery

**Subtitles are organized by language.** The subtitles panel now opens with Subtitle Settings, then Off, then one row per language. Each language row lists every subtitle in that language across the file's embedded tracks, your add-ons, and the community pool, so titles with dozens of subs no longer force one long scroll and no longer cut the list off. Apple TV, iPhone, iPad, and Mac.

**Subtitle reliability and limits fixed.** Size presets now actually scale built-in bitmap (PGS) subtitles, not just text, so changing size stops doing nothing on embedded subs. Built-in subs work far more often on the Dolby Vision player: the OCR track cap doubled and switched to fast recognition, so subtitle-heavy remuxes stop disabling most of their tracks with the OCR limit message. Add-on and community subtitle downloads allow files up to 8 MiB (long films) and wait up to 20 seconds, so big-file subtitle loads stop failing. Subtitle settings respond faster: repeated size presses no longer re-save the whole profile on every tap. Apple TV, iPhone, iPad, and Mac.

**No more duplicate subtitle flash on the Dolby Vision player.** Subtitle cues now carry a stable identity, so AVFoundation recognizes the same cue across HLS segment boundaries and renders it once instead of stacking 3-4 copies for a second. Apple TV, iPhone, iPad, and Mac.

**Resume no longer loops.** When a resume point cannot be reached on a slow source, the player abandons the offset after 12 seconds and continues playback from the earliest available position instead of reloading the same source at the same offset over and over (the stall loop that also flipped the display between DV and HDR each time). The saved Continue Watching position is never regressed. Apple TV, iPhone, iPad, and Mac.

**All sources list moves one row at a time.** Pressing Up in the expanded source list on Apple TV now moves one row up instead of jumping all the way to the top action row. Apple TV.

**In-player parity fixes.** The tvOS player gains the in-player audio-language source filter and the Output mode picker, and the aspect-ratio choice now persists across loads, matching iPhone, iPad, and Mac. The iPhone, iPad, and Mac player gains the in-player subtitle Font row. Apple TV, iPhone, iPad, and Mac.

### Under the hood

- Nine half-finished Apple app details were closed: stale media-server docs, a silent community-subtitle failure on tvOS, a defensive-guard drift, a dead SDR-tonemap setting, and cross-platform subtitle panel drift.


## 0.3.14 Beta 26 (build 228)

### Apple: the memory-pressure stutter fix and steadier playback

**The memory-pressure stutter is fixed.** On Apple TV the device often parks its available memory headroom at roughly 400-420 MiB, inside the band the app treats as "pressured but recoverable," and tvOS posts an advisory memory warning every minute or two. The destructive cache-shed (drop buffers plus re-anchor seek) was fire-and-forget, so each warning ran it again, producing a stutter on a metronome all episode long. That shed is now edge-triggered: it fires once when the app first enters the advisory band, then holds until headroom genuinely recovers above the restore bar (or you change title). Genuine low headroom never waits, and the ample-headroom regime behaves exactly as before. Apple TV, iPhone, iPad, and Mac.

**Fewer playback stalls.** The Beta 25 remux work ships: the AVPlayer steady-state buffer is coupled to the remux producer's byte budget; the producer-lead park gate gets byte-level hysteresis; local-remux startup buffer rises to 8 s with a 12 s readiness floor; a seek-nudge tier and buffered-retirement gate run before any engine demote; a single same-engine playlist reload answers an otherwise-fatal mid-play CoreMedia -1008; and a proactive read-liveness soft-interrupt drives the remux input. Apple TV, iPhone, iPad, and Mac.

**Keep the prepared next episode across an engine demote.** Switching from AVPlayer to the mpv fallback no longer drops the prepared next-episode source, so auto-advance does not re-search cold. Apple TV, iPhone, iPad, and Mac.

**Debrid cached sources rank and resolve faster.** A cached-source race is rank-sorted with an instant-URL short circuit and the debrid-cache snapshot is threaded into the player's cached re-rank; non-wanted add-on request budget is raised to avoid a false stall. Apple TV, iPhone, iPad, and Mac.

**Last-stream memory is device-local on sync.** A watched position held in memory no longer climbs into the account sync, so one device's in-progress title cannot overwrite another's. Apple TV, iPhone, iPad, and Mac.

**TorBox circuits stop hammering a read-only cooldown.** A TorBox source that hits its quota enters a cooldown fast-path and logs one suppression line per episode. Apple TV, iPhone, iPad, and Mac.

**Feed and update behavior.** Update eligibility is build-number-only (strict ordering, no legacy prerelease override); the release feed answers HEAD and honors If-None-Match with 304; and a record of how the app last exited is captured with MetricKit. All devices.

### Under the hood

- Community JavaScript providers run again through a new QuickJS runtime and provider stack, and a usenet provider stack is wired into the debrid coordinator (Android line, not in the Apple sideload build).


## 0.3.14 (released in 0.3.15)

### Apple: source picker, localization, and subtitle hardening

**Pick an audio language from the source picker.** A new Audio control next to Quality filters and re-ranks the source list by audio language, so a release that carries your chosen language floats up without changing your saved preference; Auto keeps your profile's preferred audio languages. The choice is for this session only and is never saved. Apple TV, iPhone, iPad, and Mac.

**Home and Discover catalog titles translate as whole phrases.** Titles like Popular Shows were translated word by word in English order, which reads wrong in French; Popular Shows now becomes Séries populaires, Featured Movies becomes Films à la une, and the new and trending rows follow the same correct order. Languages without a phrase translation keep their previous wording. French.

**External subtitles use the hardened transport everywhere.** The built-in player's subtitle download re-resolved a subtitle hostname at connection time, which a hostile host could redirect; it now resolves once and connects only to the exact vetted address, with size limits and no redirects, the same way the other player already did. Apple TV, iPhone, iPad, and Mac.

### Usenet

**Play usenet sources with your own provider, no debrid needed.** A new Settings screen, Usenet provider, lets you enter your own usenet account (host, port, username, password, connection count, and SSL). Once it is set, a bare-NZB source plays on the device straight from your provider, streamed through the NNTP engine already built into the app's streaming server, with no debrid account required. Your login is held only in this device's keychain, is never written to a preference, a backup, or the encrypted account sync, and the only place it is ever sent is the app's own on-device server at 127.0.0.1. Debrid usenet through TorBox is unchanged and takes over automatically for anyone without a provider set, so nothing changes if you do not use this; you can also configure both, in which case a source your provider is missing still falls back to TorBox. A source your provider cannot fully retrieve, for example one with missing segments, is skipped with a clear message instead of spinning. Apple TV, iPhone, iPad, and Mac. The Lite Apple TV build stays debrid-only.

### Android notifications and updates

**New episode alerts.** A series you keep in your Library now pings you when its next episode drops. A background sweep checks each followed show's upcoming air dates and schedules a local notification for the soonest one, with no server push. It is on by default and can be turned off under Settings, on both the phone and Android TV, on the same setting as every other platform. Turning it on asks for notification permission the first time. Alerts respect the active profile, so a show followed under one profile never pings while another profile is watching. Android phone, tablet, and TV.

**Tells you when a new version is out.** Because the Android app is sideloaded, it now checks for a newer build on launch and offers it: an update banner in Settings and a one-time popup at launch, both linking to the download. It never downloads or installs anything on its own, and a build you dismiss stays quiet until a newer one ships. Android phone, tablet, and TV. The launch popup now shows on Android TV too.

### Android TV

**Asks who's watching when the TV starts.** When your device has more than one profile, the TV now opens on a 10-foot "Who's watching?" picker, so the right profile, theme, and watch history are in place before anything loads. A profile with a PIN prompts for it on a D-pad keypad before switching. A single profile, or a pick already made this session, goes straight to Home. Android TV.

**Manage your downloads from the couch.** The offline downloads you already have on a device now have a Downloads spot in the TV navigation: each series is a folder of episodes, each movie a row, with the same play, pause, resume, and delete actions as the phone, and the total storage used. It plays a finished download straight from the device with no network. There is also a Play a link action to play a direct or debrid stream URL pasted from your phone. Downloads are per device, never synced, and never touch your library. Android TV.

**Add-ons get their own tab.** The TV navigation now has a top-level Add-ons entry alongside Home and Settings, with the same installed list, health status, add-on store, and install-by-QR flow that lives under Settings, so managing sources no longer means digging through Settings on the remote. Re-selecting the tab returns to the installed list. Android TV.

**Pick audio and subtitle languages, and share a stream, from the TV player.** The player's audio and subtitle panels now let you set your preferred audio and subtitle language and choose whether subtitles show off, forced only, or always, on the same settings every other platform uses, applied to what is playing right away. A Stream link entry shows a QR you can scan with your phone to open the same stream there, sending a magnet for a torrent or the direct link otherwise. And when the controls are hidden, the Skip Intro pill is reachable with the D-pad: press Select to skip, Back to dismiss it. Android TV.

### Android add-ons

**Installed add-ons show whether each one is reachable.** The Add-ons list now checks every add-on's manifest when it opens and marks each row Online, Slow, or Unreachable, so a source that has gone dark is visible at a glance instead of only failing when you try to play. The checks are bounded and run in the background, and a Re-check status action forces a fresh pass. The same status rows and action are on Android TV. Android phone, tablet, and TV.

**Re-adding an add-on you already have offers to update it.** Pasting the manifest URL of an add-on that is already installed used to silently reinstall it. It now asks first, and updating it to its latest manifest is a deliberate choice that reports Updated rather than Installed. Android phone, tablet, and TV.

**An add-on you remove stays removed.** Removing an add-on is now remembered, so one that the engine re-seeds on its own, the way it restores its default optional add-ons after a reset, does not quietly come back. Installing the same add-on again clears that memory, and the essential built-in add-ons are never affected. Android phone, tablet, and TV.

### Android watch stats

**Your year in review.** A new Watch Stats screen in Settings turns your existing watch history into a personal recap: total hours watched, how many movies, series, and episodes you got through, your longest binge, your top genres by time spent, and your most-watched titles. A scope picker switches between all-time and any year you have history for. It is read-only, computed entirely on the device from history that is already there, and never changes a watched mark or resume point. It reads the right history for whoever is watching, the account library for the main profile and a shared profile's own private history for everyone else, so one profile never sees another's numbers. Android phone and tablet.
### Android imports

**Import a public list as a Home row.** Under Settings, Integrations, Import a list, paste a public Letterboxd, MDBList, or Trakt list link and it becomes a Home row you can browse. VortX reads the list, matches each title to a poster you can open and play, and shows a preview of what it found. It caps at 150 titles, only reads public lists, and never touches your account or library; the row lives on this device. Android phone, tablet, and TV.

**Bring your add-ons over.** New screens under Integrations let you paste add-on manifest URLs, one per line, and install them all in one step, with a clear summary of what was added and why anything was skipped. Import from Stremio also points you to sign in with your Stremio account, which brings your add-ons, library, and Continue Watching across on the shared engine. Android phone, tablet, and TV.

**Stremio mirror controls.** Integrations now has the three Stremio mirror toggles: add-ons, library, and Continue Watching. Off (recommended) is one-way, so VortX pulls those in but never lets Stremio remove them; turning one on makes VortX track Stremio for that category. Your add-ons, library, and Continue Watching always stay even when you sign out of Stremio. Android phone, tablet, and TV.

### Android player controls

**Switch episodes without leaving the player.** A series now shows an episode picker in the player controls: the current season's episodes, the one you are watching highlighted, and tapping another switches to it in place and starts it from the beginning, without dropping back to the detail page. Android.

**The next episode starts faster.** While an episode plays, the player now prepares the next one's best source ahead of time, so an auto-advance into the next episode no longer waits on a cold source search. If the preload does not land in time it falls back to the normal search, so nothing is ever stuck. Android.

**A second subtitle at the same time.** For language study you can now show a second subtitle track alongside the first (top and bottom of the frame). It appears in the Subtitles panel when the file has more than one subtitle track, on the VortX player. Android.

**Sleep timer.** Set playback to pause after 15, 30, 45, 60, or 90 minutes, or to stop at the end of the current episode instead of auto-advancing. Under Player settings. Android.

**Switch the video player mid-title.** You can now switch between the VortX player and the Dolby Vision player from Player settings without leaving the film; it rebuilds at your current position. Hidden for torrents, where it does not apply. Android.

**A playback info panel.** Player settings now includes a Playback Info panel showing what is playing, the source, and live details like resolution, codecs, and frame rate. Android.

**Hardware or software decode.** When a device's hardware decoder produces green or garbled frames, you can now switch that title to software decoding from Player settings, and back. Hardware stays the default. Android, VortX player.

**Stretch video size mode.** The aspect control is now a Fit / Fill / Stretch picker: Fit keeps the whole frame, Fill crops to the screen, and Stretch fills the screen by distorting the picture. Android.

**Cast to a TV or speaker.** Send what you are watching to a Google Cast device straight from the player. A Cast button appears in the controls for direct, HLS, and debrid streams, hands the stream, its subtitles, and your position to the receiver, and gives you play, pause, seek, and stop from the app. When you disconnect, playback picks up locally where the cast left off, and your progress keeps saving to the right profile the whole time. Torrents stay on the device, since a Cast receiver cannot reach the built-in streaming server. Android phone and tablet.

### Android player performance

**Match Frame Rate.** On Android TV, the player can now switch the display to the source's own frame rate, so a 24p film runs at a 24Hz-family mode instead of being pulled to the panel's default and juddering in pans. It reverts to the panel's normal mode when you leave the player, and does nothing on a screen that has no matching mode. It uses the same setting as the Apple app. Android TV.

**Buffering that fits the device and the network.** The player now sizes its buffer to the device's memory and, when you opt in on an unmetered connection, to a quick measurement of your real link speed, so a fast, stable link keeps a lean buffer and a weaker one gets more runway to ride out dips. A Fast start, Balanced, or Fewer stalls intent lets you choose where inside that budget to sit. Balanced with no measurement matches the previous behavior exactly. Android.

**The pick is warmed before you press play.** Opening a title, or settling focus on a Continue Watching card on Android TV, now warms the connection to the source that would play, fetching its header and index ahead of the tap so playback starts faster. Only direct links are warmed; a debrid source is never touched until you actually play it. Android.

### Android settings

**Match audio to your subtitle language, and hide tracks by name.** Playback settings on Android add a Match audio to subtitle languages switch, so picking a subtitle language also picks audio in that language, and a reject-terms field that keeps any track whose name contains a word you list (commentary, sdh) from being auto-selected. Android.

**Autoplay trailers and a trailer language.** Playback settings add an Autoplay trailers switch and a Trailer language picker that chooses which language the trailer picker prefers. Android.

**Pin the app to a language.** Appearance settings add an App language picker: choose a language instead of following the device, applied on Android 13 and later and saved to sync across your devices. Android.

**Per-provider sync options for Trakt and SIMKL.** The Integrations screen shows the individual sync options for each connected service (import history, ratings, watchlist, and more), saved and synced across your devices. Android.

**Metadata keys.** A new Metadata keys screen stores your own TMDB, MDBList, and fanart.tv keys securely and syncs them to your other devices. Android.

**Home and Discover content settings.** A new Home & Discover settings screen collects the content toggles: editorial rows, Collections on Home and Discover, the collections refresh rate, Combine Discover and Search, budget and box office, spoiler-safe mode, and hide poster labels. Android.

**Compact source rows.** Sources settings add a Compact source rows switch that drops the raw release name from each source, leaving the quality, add-on, and size badges. Android.

**Auto-delete watched downloads.** Downloads settings add an Auto-delete watched downloads switch, saved and synced across your devices. Android.

**Manage the download queue.** The Downloads screen now opens a queue manager: pending downloads are grouped Downloading, Up next, Paused, and Failed, you can move a waiting item earlier or later, pause or resume or retry one, and set how many downloads run at once (raising the cap starts more right away, lowering it never interrupts one already in progress). It also shows where downloads are kept on the device and how much space they use. Android phone, tablet, and TV.

### Android TV

**Sign in from the couch.** Android TV now has its own sign-in screen. Scan the code with a phone or browser already signed in to VortX and the TV joins your account without typing anything on the remote, so your add-ons, library, and cross-device sync are there straight away. You can still connect a Stremio account to bring in its library, either by scanning its code or with a password. Reachable from Settings. Android TV.

**Browse seasons and episodes on the detail page.** A series detail page on Android TV now has a focusable season picker and an episode list beneath the hero. Pick a season, choose an episode to load its sources and target Watch at it, and mark any episode, or a whole season, watched or unwatched from the remote. Watched state is kept per profile, exactly as on the phone. Android TV.

**Cast and crew, with tappable people.** The detail page now shows a Cast & Crew rail. Select a cast member to open their page with a biography and filmography, and open any of their titles from there. Android TV.

**A richer detail page.** The Android TV detail page now carries the same extras the phone does: a cross-provider ratings strip (Rotten Tomatoes, Metacritic, TMDB), a Where to Watch rail of the services that legally carry the title in your region, and a More Like This rail of related titles you can open straight from the remote. Android TV.

**A source list that groups, sorts, and filters.** The detail page's source list on Android TV is now grouped by add-on, each group foldable, with Best, Size, and Seeders sort, a per-add-on filter, and a two-level Quality picker to jump straight to a resolution and its flavor. The best source is pinned to the top as a Watch Now row, cached sources are marked Instant, and long-pressing any source pins it to the top for this title or everywhere, or saves it for offline. It uses the same sort and pin choices as the phone. Android TV.

**Deeper TV settings.** Android TV Settings now includes the account and integrations block (sign-in, Import from Stremio, Trakt and SIMKL, and Metadata keys), the full subtitle style controls (font, size, color, brightness, and background), a skip-provider picker, and show/hide switches for the Discover, Live TV, Library, and Search tabs. Every control writes the same setting the phone does. Android TV.

### Player (Beta 17)

**Jumping to the next episode is closer to instant.** The next-episode source is already picked ahead of time, but at the boundary the player still opened it cold, so a binge advance had a visible gap while the new stream connected and probed. Now the handoff pre-opens the pipeline during the episode you are watching. On the Dolby Vision and debrid path (the Apple player and its remux path) the next episode's transport is fully pre-started before the cut and adopted at the switch, so its first segments are already flowing when it mounts. On the built-in player, whose demuxer cannot be pre-opened without a second decode pipeline a jetsam-bound Apple TV cannot afford, the source is now warmed across a wider prefix (32 MiB, up from 16) that covers what the player actually reads at a cold open including its stream-inspection probe, so the source edge is hot at the cut. Apple TV.

**Scrubbing far across a title never gets stuck.** A jump that lands outside the buffered window empties the forward cache and refills from a cold mid-file range read, and on some sources that read resyncs slowly or wedges outright, leaving the player stuck in buffering with nothing arriving and the picture frozen, until you backed out and started over. Only the roughly thirty-second mid-play stall reload used to recover it. A bounded, progress-aware refill watchdog now runs alongside the post-scrub cache hold: if the refill shows no buffered-ahead growth across a few-second window while still buffering, it re-issues the same jump to drop the stuck read and reopen it, up to twice, so a wedged refill recovers in a few seconds; the mid-play stall reload stays as the backstop, and a healthy but slowly-filling refill is never interrupted. Apple TV.

**Very large 4K files drop even fewer frames while buffering ahead.** The disk-backed read-ahead ramp already stepped its forward depth up only while the picture kept up, but a real burst of dropped frames merely held the current rung. It now backs off a rung on a genuine drop burst to relieve the fill pressure on the frame-presentation thread and climbs again once the picture is clean, and it caps the ramp's ceiling by the live stream bitrate so an extreme-bitrate remux tops out below the full fifteen minutes rather than over-filling the forward cache. Ordinary 4K stays well under that cap and keeps the full depth, and the deep read-ahead target itself is unchanged. Apple TV, iPhone, iPad, and Mac.

**Seeking on a very high-bitrate 4K HDR title no longer leaves playback stuttering.** The read-ahead ramp above eases its forward depth back when a real burst of dropped frames looks like the fill is straining the frame-presentation thread. A jump with the remote, or a scrub, re-decodes from a keyframe and drops a short burst of frames of its own while the picture rebuilds from the new point, and the ramp read that seek burst as fill strain and shrank the forward buffer exactly when the seek most needed it refilled, so the picture hitched until enough clean windows had passed to climb back (which is why skipping ahead again appeared to clear it). The ramp now tells a user seek's own re-decode burst apart from genuine fill strain and holds its depth across a seek window rather than backing off, while a real starvation burst with no user seek still backs off exactly as before. Apple TV, iPhone, iPad, and Mac.

### Add-ons

**A configuration-page link no longer installs a dead add-on.** Some add-ons, Lumio among them, hand you a personalized link only after you open their configuration page, sign in, and enter your debrid key, and the link they mint ends in /manifest.json. Pasting the bare /configure page link instead used to install an add-on that looked fine but returned no sources on every title: VortX appended /manifest.json to the page link, and the add-on framework answered that with a valid-shaped but empty default manifest, so the install reported success while every stream query came back with nothing. VortX now recognises a /configure page link the moment you add it and tells you to finish setting the add-on up and paste the personalized link it gives you, rather than installing a dead copy. A link that redirects to a configuration page, or returns a web page instead of a manifest, is caught the same way. Apple TV, iPhone, iPad, and Mac.

### Resume and buffering (build 218)

**Resuming a show no longer leaves a blank screen.** Continue Watching, jumping to a previous episode, or switching source mid-title resumes at your saved position, and on some streams that jump used to leave a black screen with a frozen timer and only sound, if anything, until you backed out and started over. A mid-file resume was applied as a jump issued before the picture had begun, which on a cold pipeline emptied the just-filled buffer and stalled on a re-read that never resynced, and nothing recovered it. The player now reaches its first frame before making that jump, the way an ordinary scrub already does, so a resume plays and lands at your spot; if a stream still cannot start there within a few seconds it falls back to playing from the beginning with your progress kept, rather than stranding you. Apple TV, iPhone, iPad, and Mac.

**The Still watching prompt pauses the video, and you choose when it asks.** When the app checks whether you are still watching it now pauses playback while it waits, instead of letting the episode keep playing behind the question. You can turn the prompt off entirely in Settings, and choose how many back-to-back auto-played episodes go by before it asks. Apple TV, iPhone, iPad, and Mac.

**Big files stay smooth while they buffer ahead.** On a fast source the player used to pull its whole fifteen-minute forward read-ahead in one max-rate burst the instant playback started, and that heavy read (network, demux, disk writes) contended with the frame-presentation thread on the Apple TV, dropping a frame or two a second while the cache filled (the drops tracked the cache climb and stopped once it was steady). The read-ahead now ramps: it starts small and steps up a minute at a time, and only while the picture is keeping up (it holds a rung whenever the device is behind), so you keep the full fifteen minutes of dip protection without the frames the burst used to cost. Apple TV, iPhone, iPad, and Mac.

**The next episode is readier when you get there.** The next-episode prepare and warm now begin earlier in the current episode (preload from 40% or 90s in, warm across the last three minutes rather than the last 100s), so a binge that skips the outro and advances early no longer starts the next source cold. Apple TV, iPhone, iPad, and Mac.

**Scrubbing previews show up far more often.** The scrub thumbnail used to report Previews unavailable whenever the position fell in a gap between captured tiles or past what had been captured, because the only nearest-tile fallback covered a downloaded community sheet and the local capture lookup searched at-or-before within a fixed window. The lookup now also serves the nearest captured frame in either direction from this session's own captures (resident first, then an off-thread disk scan), not just from a community sheet, so a preview shows across the whole timeline including a forward drag into not-yet-watched territory, and it holds a loading state while that read runs rather than flashing unavailable. Apple TV, iPhone, iPad, and Mac.

**Scrubbing back and forth no longer stalls.** An absolute seek unconditionally emptied the forward cache and held playback while it refilled, so even a short scrub inside the already-buffered window stalled a couple of seconds (worst on remote sources). The hold is now armed only when the target lands outside the buffered window; an in-window scrub is an instant in-cache seek, and a genuine out-of-window jump resumes sooner. Apple TV.

**Source picking prefers the better source again.** After a hand-picked source, the remembered pick could outrank a materially better cached debrid or usenet source on later episodes, because the shared launch and advance resolvers applied the sticky bonus at full strength, sized above the within-tier quality spread. A fresh play, a Continue-Watching launch, and binge auto-advance (with its preload) now all use a soft sticky that yields to any better resolution, cache hit, or source tier and only breaks ties among near-identical releases, so a binge stays on your chosen provider while nothing materially better exists and never hops for a marginal gain. The strong sticky is reserved for the same-episode failover, where a source hand-picked for that episode still holds. Apple TV, iPhone, iPad, and Mac.

### Dolby Vision

**The Dolby Vision for MKV setting now tells the truth, and says what it costs.** On a device where you had never touched it, the row read Off while Dolby Vision was in fact playing. The setting defaults to on wherever your display can actually present Dolby Vision, but the row was written against the opposite default and reported a stored Off that was never there. So turning on a setting that was already on wrote a real Off, and Dolby Vision stopped for every MKV, fleet-silently, with nothing on screen explaining it. The row now renders the same answer playback uses, and it carries a plain line saying that Off forces HDR10 tone-mapping for every Dolby Vision MKV. Apple TV, iPhone, iPad, and Mac.

**A Dolby Vision title playing as HDR10 because of that setting now says so.** Until now this was invisible: the decision was written only to an internal log, so an off setting looked exactly like a title that never had Dolby Vision. The player shows a one-off note naming the setting, on a display that can genuinely show Dolby Vision, so it never blames hardware for something a setting decided. The engine's routing log now also records the value and where it came from, so this can never again be worked out by elimination. Apple TV.

**Choosing the Apple player by hand attempts true Dolby Vision.** Picking Prefer AVPlayer with the Dolby Vision for MKV setting off used to play a Dolby Vision MKV through the plain container path with no Dolby Vision at all. An explicit choice of that player is now taken as an explicit request for what that player is for, so it attempts true Dolby Vision on a display that can show it, and falls back exactly as before if the source cannot carry it. The setting still governs automatic routing. Apple TV, iPhone, iPad, and Mac.

**A Dolby Vision title that takes a moment to open no longer drops to HDR10.** Rebuilding a Dolby Vision MKV to play it opens the source first, and that open can legitimately take several seconds, a ten second network read timeout plus stream inspection, before a single frame has been produced. The player's startup check counted only finished output, muxed bytes and published segments, all of which sit at zero during that open, so it saw nothing move and demoted the whole Dolby Vision attempt to the tone-mapped HDR10 player at fifteen seconds even while the source was still opening. The check now also counts the source being read, and it holds off on a stall demote while an open is genuinely in flight, so a slow-but-alive open keeps its patience and plays as true Dolby Vision, while a genuinely dead source still fails soft to HDR10 within a bounded overall limit. Apple TV, iPhone, iPad, and Mac.

### Playback reliability

**Playback no longer spins forever and never recovers.** A mid-play freeze that still read as buffering could leave the picture on a spinner indefinitely, because the tvOS recovery watchdog exempted the buffering state and never intervened. The watchdog now observes through a buffering freeze (via the shared mid-play stall policy the iPhone/Mac players already use): a genuine wait keeps its full patience, but a stuck stream is recovered on its own instead of stranding you on a spinner. Apple TV.

**Marking something watched shows up right away.** Marking a movie or episode watched from its detail page could leave the checkmark on its old value even though the mark was recorded, because the page only republished when a small set of fields changed and the watched flag was not among them. It now republishes on the watched change itself. Apple TV, iPhone, iPad, and Mac.

**A dead source is dropped in seconds, not half a minute.** A source that opens but delivers no first video packet (empty, truncated, or expired) was handed to the backup player, which also got nothing, wasting about thirty seconds. Such a source is now recognised as terminal from its first-packet failure and the app hops straight to your next source. Apple TV, iPhone, iPad, and Mac.

**Rewinding keeps working on long streams.** The stream can build minutes ahead of the playhead; that lead used to eat the window kept behind you, so a rewind could be refused as out of range. The producer now paces itself (pausing when it runs far ahead) so it never collapses your rewind history. Apple TV, iPhone, iPad, and Mac.

**Dolby Vision fallback no longer risks the wrong colours.** The DV-to-plain-player fallback forced a Dolby Vision colour space purely because the title was labelled Dolby Vision, unsafe for every DV variant. It now applies that only when the format's own signalling proves HDR10 compatibility (Profile 8.1), protects Profile 5, and otherwise waits for real decoded colour parameters. Apple TV, iPhone, iPad, and Mac.

**A wrong or placeholder stream is caught, and resume never jumps past the end.** Switching sources mid-play carried your exact position into the new stream. If that stream was a different, much shorter file, an eight-second clip standing in for a two-hour film, the player seeked to a point past its end and landed on the tail of the wrong thing. Two guards now cover this: a resume position is clamped inside the file that is actually playing, and a stream whose length is a small fraction of what the title should run, whether it is a movie or an episode and at any frame rate, is recognised as the wrong asset so the app moves to a working source instead of playing it. Apple TV, iPhone, iPad, and Mac.

**Watch progress keeps tracking after the app sleeps.** For a movie you were playing from a torrent-based debrid source, leaving the app and coming back could quietly stop recording your progress. The engine's playback record could not be rebound for that movie, because the fallback that binds it skipped torrent-origin sources to avoid picking the wrong episode from a season pack, a risk that exists only for an episodic title. The skip is now limited to episodes, so a movie always keeps its library entry rebuilt and its Continue Watching and resume position track through a suspend and re-resolve exactly like everything else. Apple TV, iPhone, iPad, and Mac.

**A finished season no longer drops the series from Continue Watching.** Watching the last episode of a season used to make the app treat the whole series as done and remove it from your Continue Watching row, so a show with a new season waiting could quietly vanish. Removal is now fail-closed: the app keeps the series in Continue Watching on anything short of proven finality, brings it back when the next season becomes available, and never issues a title-wide rewind off an inferred-complete list. Genuine final removal stays owned by the engine, which already drops a series once there is truly nothing left to watch. Apple TV, iPhone, iPad, and Mac.

**Audio now matches what your speakers actually render.** The app read the audio route's top theoretical capability and mixed for that, so a route that reports more channels than it truly presents, some soundbars over HDMI, could come through thin or too quiet. It now uses the channel count the route realises after the audio session is live: Auto derives its policy from the realized layout, Stereo configures a genuine stereo session, a live route change refreshes it, and any stale forced sample-rate is cleared. No blanket gain or normalization was added. Apple TV, iPhone, iPad, and Mac.

### Apple TV playback

**Seeking far ahead shows you it is working, and gets there sooner.** Jumping past what the player had already prepared rebuilds the stream from the new point, and for the whole rebuild the player published nothing at all: the picture held the old frame while the controls still read as playing, so an ordinary wait looked like a hang. That wait now shows the buffering indicator, and play and pause respond the instant you press them rather than after the rebuild lands. The rebuild is quicker too. The first piece of the new stream was being published with about ten milliseconds of margin over what the Apple player needs before it will start, so it was refused, and the next attempt then sat through a fixed retry delay of more than six seconds out of a thirteen second rebuild. It is now published with real margin, which removes that delay outright.

**The player controls and Settings are lighter.** Deciding whether to show the Sources, Quality, and Chapters buttons walked every loaded source, thousands of them on a busy title, twice per redraw and up to a dozen times a second while the controls were up, and asked the player for its chapter list just as often. Those answers are now recomputed only when they can actually change, including the moment new sources arrive. Settings performed six system lookups for installed external players on every redraw and now performs them once when the screen opens. The engine bridge also stops waking every screen when it reports a change that turned out to contain nothing new.

**The dropped frames line in Playback info is honest.** It showed a running total with no sense of time, so 57 dropped frames across a 51 minute film read as a burst happening right then. It now shows the total alongside the current rate, for example 57 total, 0 per minute, using the measurement the player already takes.

**Apple TV playback is smoother and stops the constant buffering.** After Beta 8 the player rebuffered on everything, even where Beta 8 and other apps played fine. The player was shrinking its own forward streaming buffer on every routine tvOS memory warning, treating that system wide advisory as if this app were out of memory. Twelve device logs settled it: across 743 memory readings during playback the least free memory was 712 MiB and none ever came near the pressure line, yet the buffer was cut toward its minimum more than sixty times per film until it held only a few seconds of 4K and had to pause to refill again and again. The player now reads how much memory this process actually has before it touches the buffer, so a harmless warning is ignored and the buffer is trimmed only when the app is genuinely low, and even then it steps down gently and keeps a healthy cushion rather than collapsing to a sliver. It also starts with a larger read ahead buffer and grows it back promptly once memory frees up. The 2 GB Apple TV HD keeps its tighter, crash safe buffers, and torrent and trailer buffers are unchanged. All of the sizes are backend adjustable without an app update. Apple TV.

**A paused Dolby Vision or HLS title stays paused.** On the built-in Apple player these streams are delivered as a live feed with no fixed end, and that player does not honor an indefinite pause on a live feed, so about a minute after you paused it would quietly resume on its own. The player now catches the moment it drifts off a pause you asked for and re-asserts the pause immediately, so a paused title stays paused until you press play, while an ordinary buffering wait during intended playback is left untouched. Apple TV, iPhone, iPad, and Mac.

**The streaming cache now genuinely buffers far ahead on disk for very large 4K files, with bounded memory.** Turned on in Settings, the streaming cache is meant to let the player read minutes ahead of a big 4K stream and hold that read-ahead on storage instead of memory, so you can seek forward without waiting and a network dip never stalls the picture. It never actually did that: it pointed the player at an option name that no longer exists, so the buffer stayed in memory, and it was sized as if that memory buffer were the disk budget, which is what crashed Apple TVs about twenty seconds into a 4K remux back in 0.2.11 and is why the setting has shipped off ever since. Both are fixed. The player now offloads the forward buffer's data to disk and keeps only a tiny index of it in memory, the read-ahead is bounded to a fixed span of viewing time so it can never run multiple hours ahead, and local torrents keep their small in-memory buffer because the built-in server already buffers those to disk. The setting stays off by default, pending on-device soak testing, and turning it on is now safe. Apple TV, iPhone, iPad, and Mac.

### Trailers and sources

**Re-find sources when a title's links have gone stale.** A source list is cached per title, so an add-on that was offline when you opened a title, or whose configuration has since expired, kept showing nothing (or stale links) until you navigated away and back. A new Re-find sources control on the details page, next to the Sources header and in the no-sources state, re-queries every stream add-on from scratch instead of re-serving the cached list, so expired sources are replaced with fresh ones. It also appears in the player when a source fails to load and every known source has already been tried: it re-queries the add-ons and, once fresh sources arrive, retries playback on the best one. It only ever runs on the details page or after playback has stopped, never mid-play, so a binge and its warmed next-episode source are never disturbed, and your remembered source pick still only breaks ties between near-identical releases. The whole control can be switched off from the backend with no app update. Apple TV, iPhone, iPad, and Mac.

**Home-screen preview trailers play again after the app has been in the background.** The trailer that previews under the featured title on the Home screen plays through a small local helper on the device, and that helper claimed a network port once and never released it. After the app slept and woke, the system had reclaimed that port while the helper still believed it held it, so every preview trailer failed silently until the app was fully closed and reopened. The helper now releases its port whenever the app goes to the background and takes a fresh one on the next preview, and it also heals itself if the port is lost for any other reason without waiting for a background and foreground cycle. Apple TV, iPhone, iPad, and Mac.

**TorBox sources degrade gracefully when their search service is unavailable.** For TorBox users VortX pulls extra usenet and torrent sources from TorBox's public search service, and that service went offline at its end. The app kept asking it on every title, got nothing back, and never eased off, so each title open fired repeated failing lookups at a service that could not answer. Now, when that service cannot be reached, VortX falls back to TorBox's own healthy account search so torrent sources still appear, stops retrying a persistently dead service after a few failed tries, and picks the feature back up on its own the moment the service returns. The whole feature can also be switched off from the backend with no app update if the service stays down. Apple TV, iPhone, iPad, and Mac.

**Preview trailers stay inside VortX.** A trailer could be handed off to an external player instead of playing in the app's own built-in player (GitHub #192); trailers now always play in VortX. Apple TV.

### Android detail page

**The sources list groups by add-on and stays manageable on big titles.** A popular title's sources now fold into a collapsible section per add-on with its own count, a row of per-add-on filter chips (plus an "All" chip) to narrow to one provider, and a two-level Quality menu that steps from a resolution tier (4K, 1080p, 720p, Others) to the flavour variants inside it (Dolby Vision, Remux, HDR, Atmos) and plays the one you pick. Long lists load in a bounded window with a "Show more" control so a title returning thousands of sources never rebuilds them all at once, and a "Copy all links" action puts every playable link on the clipboard. Android phone.

**Source rows show why the top pick was chosen and whether it is instant.** The recommended source now carries a one line reason (instant from cache, your preferred source type, or a preferred keyword), each cached source wears a prominent Cached badge, and a torrent row lists its seeder count alongside its size. Android phone.

**More Like This and Where to Watch on the detail page.** A title's detail page now carries a More Like This rail of related titles that open straight into their own detail, and a Where to Watch rail of the legal streaming providers in your region. Both fill in quietly and hide themselves when there is nothing to show. Android phone.

**Play from start, Share, and a foldable Cast and Crew.** A resumed title gains a Play from start action beside Resume that plays from the beginning without losing your saved spot, a Share action puts the title's IMDb link (or its name) into the system share sheet, and the Cast and Crew section folds away behind a chevron. Android phone and TV.

**Re-find sources.** A Re-find control beside the Sources header re-queries every add-on fresh, so a source that has since expired or gone dead is replaced instead of being served from a stale list. It also appears as the escape hatch when a title's automatic source retries are exhausted during playback, so you can pull a fresh set without leaving and reopening the title. Android phone and TV.

### Android search and discover

**Search fills in as each add-on answers.** Search used to fire one request and show whatever had arrived by the time it gave up, so a slow add-on's matches never appeared. It is now reactive: results stream in as each add-on responds, the loading state reflects whether any add-on is still working, and clearing the box unloads the search cleanly. Android phone and TV.

**Search waits for a real query before saying there are no matches.** A single character no longer runs a search or shows a false "No matches"; below two characters the screen is a calm prompt to keep typing, and "No matches" appears only after a real query has fully settled with nothing found. Android phone and TV.

**Search results are grouped.** Matches are split into Movies, Series, and Other, and an empty group is dropped, so a mixed result is easy to scan. Android phone and TV.

**Search suggests as you type.** Titles from Continue Watching, the results so far, and your Home board surface as tap-to-fill suggestions under the field, matched without regard to accents and capped to a short list. Android phone and TV.

**Discover keeps loading where there is more, and stops where there is not.** A catalog with no page cursor now loads a second page once and then stops instead of trying forever, while a catalog that reports more pages keeps paging, so infinite scroll behaves for both kinds. Android phone and TV.

**Discover has an advanced filter panel.** Filter the current catalog by genre (tap to include, tap again to exclude), release decade, upcoming only, age rating, runtime, and season count. The active count shows on the Filters button, filters only narrow titles that actually carry the field, a strict filter pulls more pages to fill the grid, and your choices persist. Android phone and TV.

**Search and Discover ask you to sign in when you are signed out.** With no VortX or Stremio sign-in, both tabs now show a clear sign-in prompt instead of an empty grid. Android phone and TV.

**Play a link or magnet.** A new Play a link entry at the top of Search opens a sheet that accepts a direct link, a debrid or usenet link your service already resolved to http(s), or a magnet, and hands it straight to the player. A magnet resolves through the same torrent and debrid path the app already uses, so a debrid key unlocks a cached copy and otherwise it streams through the built-in server. You can save links and magnets for later in a per-profile list with play and remove on each row, and a saved magnet remembers the exact file you played so a season pack reopens the same episode. Android phone and TV.

**Recent searches are per profile.** Your recent searches are now kept separately for each profile and shown under a Recent Searches heading, so switching profiles shows that profile's own history and one profile's searches never appear on another. Android phone and TV.

**Suggestions from the first character, and from the engine's own index.** As-you-type suggestions now appear from a single character using titles you already have on the device, and from two characters the engine's own local search index feeds in alongside them. Android phone and TV.

**Mark and manage titles straight from a result card.** Long-pressing a Search or Discover result opens a quick menu to add it to your library or mark it watched or unwatched, and a card for something you have already watched now carries a watched badge. Both respect the active profile. Android phone.

**A tidier search field.** The field now has a clear button, the keyboard Search key runs the query at once without waiting for the pause, and re-tapping the Search or Discover tab you are already on scrolls back to the top and closes an open title. Android phone.

**Combine Discover and Search into one surface.** A new Home and Discover setting folds Search into Discover, with a search field above the browse and the Search tab dropped from the bar; typing two or more characters shows grouped results in place, and turning it off brings the Search tab back. When Live TV is hidden, the Discover type filter drops live types too. Android phone.
### Android

**Pick who is watching at launch.** On an account with more than one profile, the Android app now opens on a "Who's watching?" picker so you land in the right profile, with its own Continue Watching, library, and source ranking, from the first screen. A profile with a PIN is gated the same way it is in Settings, and the picker only appears when there is a real choice to make. Android.

**Create, edit, and delete profiles.** Settings > Profiles now manages the whole roster: add a profile, rename it, delete it, and set its avatar from the emoji grid or by typing your own emoji or a letter. Each profile also picks its own accent color and a Warm or OLED Black background, applied straight away when it is the one you are using, and a profile can carry a 4-digit PIN and a Kids flag that hides adult and fake sources. A profile keeps its own Continue Watching and library, so managing one never touches another's history, and every choice syncs with the profile across your devices. Android.

**One place to sign in.** Sign-in now lives on a single surface with your VortX account first, as the primary login that syncs your profiles and progress end to end encrypted, and the optional Stremio import below it. Both read exactly the same as before; they are just gathered into one screen with the right order. Android.

**Continue Watching on the Android TV home screen.** Your Continue Watching titles now appear on the Android TV "Play Next" row on the home screen, so you can resume straight from there without opening the app first. Selecting one opens the title in VortX at your spot. It follows the active profile, updates as you watch, and can be turned off in Settings. Android TV.

**A cinematic home hero on Android TV.** The Android TV home now leads with a full screen backdrop of the title you have focused, carrying its logo, year, rating, and a short synopsis, and it cross fades smoothly as you move between titles. When you rest on a title for a moment the backdrop comes alive, a slow drifting Ken Burns motion, or a muted trailer when one is readily available, and it settles back the instant you move on or start watching. It follows the Autoplay trailers setting and respects reduced motion. Android TV.

**Back up your settings to a file.** A new Backup screen in Settings saves your syncable settings, profiles included, to a file, with no account needed, and imports one back. Device only settings such as the streaming cache size are left out, and importing merges a backup in without removing settings that are not in the file. Android.

**Fixes and safety switches can reach the app without an update.** The Android app now reads the same signed fleet configuration the Apple app does, so a feature that misbehaves can be turned off, an endpoint corrected, or a limit tuned across every installed build with no store update or sideload. It is fail safe by design: the app ships with every value baked in, so if the configuration is unreachable or a value is missing nothing changes, and a bad configuration can never push a value past the limits the app relies on to stay safe. The fetch is signed and cached, so an unchanged configuration costs no work. Android phone, tablet, and TV.

## 0.3.14 Beta 11 - 2026-07-31

A hotfix that replaces Beta 10. Beta 10 could freeze on the splash screen and never open on a signed-in install, worst on Apple TV, where it could hang the device until it was unplugged. It was a real bug in Beta 10, not a bad download, which is why a fresh signed-out install could look fine while a signed-in one would not.

### The launch freeze, fixed

**Signed-in installs open again.** Beta 10 changed how VortX stores its secure credentials and, in doing so, wrapped every keychain read and write in a single lock that it held while also touching the system preferences store. A signed-in Home screen reads the keychain from many places at once, resolving the artwork for the Continue Watching and Discover rows and reading the Trakt and SIMKL tokens, and those reads collided on that one lock while the main thread was waiting on it too. The result was a deadlock: the splash, painted first, froze half-drawn and nothing after it could run. Beta 9 and earlier had no such lock, which is why they opened normally. The lock now guards only the small in-memory state it needs and never the storage itself, so the reads no longer serialize the main thread. Root-caused directly on an affected Apple TV with a live debugger trace of the frozen process, and confirmed against a second report of the same freeze on the same hardware (issue #180). Apple TV, iPhone, iPad, and Mac.

Everything Beta 10 shipped is carried forward unchanged; Beta 11 is Beta 10 plus this fix.

### Carried forward from Beta 10

**Fresh starts begin at 0:00.** A container whose first frame carried a small positive timestamp was played from that timestamp, so some series began a few seconds in every time. Fresh remux timelines are rebased to zero, while an explicit resume still lands where you left off.

**Playback and seeking hold together better.** Remux playback and seeking were tightened against a set of edge cases, and a memory-spool lease a rejected stream used to leak, which could stall the next play, is released the moment the stream is refused.

**Apple corrections.** Diagnostic-log sharing builds and opens again and is prepared only on request; deleting the owner profile is refused at the store boundary and its control hidden; aggregate watch counts are bounded and malformed counts rejected; pooled subtitle offsets decode, debrid form fields encode, and search section titles are localized.

**Web (web.vortx.tv).** Settings stop fighting across devices: overlay-profile settings are isolated from the owner's sync, shared settings are preserved across profiles, changes merge onto the latest account state instead of a stale snapshot, and a pending change survives a token refresh. The build toolchain is pinned for reproducible deploys.

**Under the hood.** Trusted media transport is enforced at the app layer, several credential and entropy paths were made fail-closed, and release packaging validates the IPA before it replaces anything.

The Android technical preview is unchanged from Beta 10: roughly a third of the way to the Apple apps, browses well, plays unevenly, full parity is the August target.

## 0.3.14 Beta 9 - 2026-07-27

The biggest release since 0.3.14 opened. A Mac can now do the heavy work for an Apple TV, the built-in player finally reads the second picture layer of a 4K Blu-ray rip, Dolby Vision plays through to the end instead of falling to HDR10, Atmos reaches your receiver, and Blu-ray subtitles work for the first time.

### Let a Mac be the engine

**Turn on the engine on a Mac, pair an Apple TV to it with a six digit code, and the Mac does the container and file work while the Apple TV spends its whole chip decoding and showing the picture.** Video is copied across untouched, never re-encoded, so Dolby Vision stays true Dolby Vision and the picture is identical. Because the Mac has room to hold the whole film instead of a small moving window, you can seek anywhere, backwards as well as forwards, which the Apple TV cannot do alone. VortX finds the Mac on your network by itself, or you can type its address for setups like Tailscale, and nothing is shared until you pair. If the Mac sleeps, quits, or leaves the network mid-film, playback carries on where it was. The Mac can run the engine with no window open. Off by default, and nothing changes for anyone without a Mac.

The protocol underneath is plain HTTP and JSON with a bearer token and no Apple-specific types in it, so the Android and desktop clients can implement the same thing later.

### Dolby Vision

**Dolby Vision plays, and keeps playing.** Alongside the Dolby Vision picture the app publishes a plain HDR one as a safety net. That safety net had its Dolby Vision configuration stripped out but kept the Dolby Vision brand in its header, so it announced a format it was not carrying, and the player threw it out within milliseconds every time it loaded it. It was also advertised as the cheaper of the two, so the player actively preferred the broken one over the working one. Nine times out of nine that safety net was loaded, playback died before a single frame was requested. The header is corrected, the two are no longer offered side by side inside one stream, and once a real Dolby Vision picture is on screen the player is held to it.

**Profile 7 files keep their second picture layer on the built-in player.** Most 4K Blu-ray Dolby Vision rips carry the picture as a base track plus an enhancement layer holding the detail in the brightest highlights and deepest shadows. On the built-in player that second track was thrown away unread and the picture was flattened to ordinary HDR with no Dolby Vision information at all. We now build our own player engine from pinned upstream sources, and it pairs the two tracks and combines them the way the format intends.

**A title that needs a moment is no longer killed at ten seconds.** The startup check asked whether the file was ready once, before it could have been, then fell into a blind ten second countdown with no further checking. Two of every eight titles were ended that way, one a tenth of a second after its first piece of video was already prepared and waiting.

**Dolby Vision no longer flickers before it settles, and starts at the beginning.** Repeated identical display-mode requests are ignored, so the HDMI link renegotiates once instead of several times. Titles also start where you asked instead of about fourteen seconds in.

### Audio

**Dolby Atmos reaches your receiver.** On a file whose audio is Dolby Digital Plus with Atmos, the Atmos data is carried through untouched. On a file whose only audio is TrueHD, Apple TV cannot pass that through at any quality, so it is converted and the badge honestly says surround rather than Atmos.

**Dolby Digital Plus is actually produced now.** A Dolby Vision file with TrueHD or DTS-HD MA audio has to be converted before Dolby Vision playback can use it. The converter always asked for Dolby Digital Plus and settled for AAC when it could not have it, and that encoder had never been built into the app, so it settled every single time. It is in the build now.

**Every audio track in the file is offered.** The rule for alternate audio demanded a different language from the main track, so a file with seven English tracks qualified none of them and the audio menu had nothing to pick.

### Subtitles

**Blu-ray subtitles work for the first time.** Blu-ray discs store subtitles as pictures rather than text, and nothing in the subtitle path could read a picture, so a Blu-ray remux offered no subtitles of its own at all. Those pictures are now read on the device and turned into ordinary subtitles, appearing in the normal list with the normal styling. This is a first pass and it shows: recognition is bounded so it can never slow playback, which brings real limits worth reading in Known issues below. It is not flawless on stylised or non-Latin type, and a file carrying its own text subtitles still uses those first.

**Every subtitle track in the file is offered.** A file carrying thirty-nine subtitle languages used to show one.

### We build our own player engine now

This is the piece of the release we are proudest of, and it is what made everything above possible.

VortX used to take the player engine as a prebuilt package, which meant taking whatever version that package happened to ship and waiting for someone else when it lagged. It no longer does. We build the whole stack ourselves from pinned upstream sources: mpv, libplacebo and FFmpeg, nine slices across Apple TV, iPhone, iPad and Mac, with two patches of our own on top.

**Our mpv is 895 commits ahead of the last upstream release.** Not a fork that drifted, a deliberate pin to master because the Dolby Vision enhancement-layer work we needed lives there and has not been released yet. Waiting for it would have meant waiting months.

**libplacebo is built from source at API 371 rather than the 360 the prebuilt package carried.** That one matters more than it looks: mpv's enhancement-layer support is compiled out entirely below API 367, silently, with a perfectly green build. Bumping mpv alone would have produced a build that looked correct and did nothing. Both had to move together, and finding that out cost real time.

**FFmpeg stays where it was, deliberately.** We audited every one of the 67 FFmpeg functions VortX calls against the newer line and found none of them removed or changed, so the move is safe on our side. What we have not done yet is rebase the player package's own FFmpeg patches onto it, and until that is measured we are not moving. The bounded cost of standing still is one file type: a Profile 7 Dolby Vision file that packs both picture layers into a single interleaved track needs a splitter the current version does not carry, so those files play from the base layer alone. Files that carry the two layers as separate tracks, which is most of them, work.

**Two patches are ours.** One carries the Dolby Vision enhancement-layer work through the packaging our Apple builds need. The other makes the render surface notice when it has been resized, which is why rotating a phone no longer tears down and rebuilds the entire video pipeline.

We also turned on the Dolby Digital Plus encoder, which had never been compiled in, so the converter that always asked for it stopped silently settling for AAC.

The cost of owning this is real and worth being honest about: nine slices to rebuild, upstream to track, and the two patches to carry forward every time either moves.

### Moving the app into the backend

A sideloaded app is a pain to update. Unsigned IPAs expire, re-signing is a chore, and every fix we make is worthless until you go through that again. So we are steadily moving VortX's behaviour out of the app and onto our own servers.

The goal is blunt: **as close to 99 percent of what VortX does should be changeable without you installing anything.** When something breaks, we fix it once on our side and every device picks it up, usually within a few minutes of opening the app.

A lot of it already works this way. Ratings, posters and artwork, the skip-intro database, source pooling, the add-on and catalog behaviour, and a growing set of feature switches all come from our own services rather than being baked into the build. This release wired up several more of those switches and made the app pick up changes when you bring it back to the front rather than only after a full quit. It also made a bad setting unable to keep the app shut: after three failed launches it discards what we sent and starts on the settings built into the app.

What cannot move is the part that has to run on your device: the player, the decoder, Dolby Vision, and the engine. Those still need a build. Everything else is heading server-side, and each release moves more of it.

### Everywhere else

**Apple TV tells the system what you are watching, and the same card is fixed on iPhone, iPad and Mac.** Playback registered nothing with tvOS, so the Now Playing card sat empty and no system transport reached VortX. The card now carries the title, show and episode, poster and position, and play, pause, skip and scrubbing all work. On iPhone, iPad and Mac the card gains the poster, the series details and a working position bar, and an explicit Play sent from Control Center no longer pauses a playing title, which it used to because play, pause and toggle all ran the same toggle. The position it reports at the first frame is the real one rather than zero.

**Turning subtitles off no longer loses your subtitle for the rest of the session.** Switching an add-on or external subtitle off used to discard it outright, so turning subtitles back on left you with nothing to turn back on. It is kept now, and external subtitles sit in the list as proper rows alongside the file's own.

**The Mirror Continue Watching from Stremio setting does what it says.** The toggle existed but was not wired to anything, so turning it on changed nothing. It now genuinely mirrors, and the settings text on every platform was rewritten to describe what actually happens rather than what was intended.

**Rewinding goes back.** The player was only offered a few seconds of film behind wherever it had downloaded to, and it downloads a long way ahead of what you are watching, so the earliest point it would return to was often already ahead of you. It now holds two and a half minutes of playing time behind you.

**Coming back from an episode returns you to that episode.** The page trusted whatever Continue Watching had got round to saving rather than what actually played.

**Signing in with the QR code works.** The code pointed at a link that opens the home page, so scanning appeared to do nothing. It now opens the approve page, and that page no longer loses your request when you sign in.

**Settings we send reach you, and a bad one cannot keep the app shut.** Several of the switches we use to turn a feature off without shipping a build were never read by the app. They are read now, they refresh when you bring the app back to the front, and a setting that stops the app opening is discarded after three attempts.

**Ratings sit on the artwork like they belong there.** On landscape cards the badge is one piece of the app's own frosted glass, with the score leading and the other services following a hairline rule.

**Rotating your phone no longer restarts the picture.** Our own build of the player engine notices the new shape and redraws instead of tearing the whole pipeline down. Resizing the Mac player window gets the same fix.

In-place update over Beta 8, nothing resets.

### Known issues

- **Play from start, from inside the player, does not work.** The button on the detail page is fine; the one in the player controls is not.
- **Recognised Blu-ray subtitles render larger than they should.** They read correctly; a sizing pass is next.
- **Recognised Blu-ray subtitles stop partway through a film.** Reading the pictures costs real time, so it is given a fixed budget to guarantee it can never stall playback. A feature-length disc carries well over a thousand lines per language and exhausts that budget long before the credits, and once it is spent no further lines are produced for the rest of the session. Lines already recognised keep showing; new ones stop appearing. This is the limitation we most want to remove.
- **In Dolby Vision playback, only the first four Blu-ray subtitle languages actually produce text, but every language is still listed.** Picking any of the others gives you an entry that stays permanently blank rather than an honest "not available". The cap exists so recognition can never slow playback; listing the ones it will never fill is our bug, not a design decision, and the menu should show only what it can deliver. The built-in player reads the disc's pictures directly and is not affected.
- **Recognised Blu-ray subtitles cannot be time-shifted.** The subtitle delay control does not apply to them, because they travel a different path from the subtitles it was built for. A file's own text subtitles and add-on subtitles still adjust normally.

### Android

**A fully functional Android app matching the Apple app feature for feature is landing this August.**

Android is a separate, from-scratch app on the same Rust engine, not a port. Today it is roughly a third of the way there: about 42,000 lines against the Apple app's 153,000, with 5 of 15 build sessions finished.

**Done:** the foundation, and it is real. The engine runs natively with the same catalogs, library, search, discover and account sync the Apple app uses. Add-ons install and manage. Titles, series, seasons, episodes, watched state and Continue Watching all work. The design system is in place across phones, tablets and foldables, and appearance, tab-bar, debrid-key and remote-config layers landed this cycle.

**Next, and it is the one that matters:** the player. Source ranking, then ExoPlayer, then mpv as the primary engine, then torrents. Until that lands Android browses everything and plays very little, which is why it is not promoted alongside the Apple builds yet.

**Then:** settings and profiles, Live TV, backup and import, and Android TV shipping as the same APK rather than a separate one.

The published Android build remains Beta 6 and is unchanged by this release. The August target is the whole thing at parity, not a staged trickle.

## 0.3.14 Beta 8 - 2026-07-23

The same-day hotfix for Beta 7's field reports, every one reproduced before it was fixed. Dolby Vision plays again: the player rework shipped a thirty-six second startup requirement against a ten second watchdog, rejected the timestamps a resume produces, and killed its own stream when the memory spool filled a few seconds into 4K, so titles hung, failed instantly, or died mid-play and fell to HDR10; all of it is fixed and proven against a real pipeline harness, with fresh starts answering in about four seconds. The Dolby Vision player's audio and subtitle menus name their tracks instead of showing one Unknown entry. Community sources show their real resolution, size, and seeders, and merge with what your add-ons already found instead of stacking a wall of identical rows. Ratings show all four scores on cards, the detail page, and freshly baked posters, add-on posters that arrive pre-baked with their own scores pass through untouched, and turning on ERDB artwork can no longer blank your art. The diagnostic-log export shows its QR on the first open. In-place update, nothing resets.

### Fixed

- **Dolby Vision plays again, starts fast, resumes, and survives long plays.** Seven distinct causes, each matched to a field diagnostic and reproduced red-then-green against the real remux pipeline: a thirty-six second startup floor versus the ten second watchdog, segment cuts that rejected open-GOP HEVC and every resume landing on one, resume timestamps the muxer refused as non-monotonic, a memory spool that killed the stream when it filled, an advertised alternate track failure that took the whole session down, an audio playlist that advertised nothing for mixed-codec files, and silent failure paths that logged no reason. Every failure now logs its cause. Apple TV.
- **The Dolby Vision audio menu names its tracks.** The muxed main track is properly named with honest channel and Atmos labeling, alternates appear, and built-in text subtitles keep their names. Apple TV.
- **Community rows carry their real metadata and merge with add-on sources.** Resolution, size, seeders, a provider mark only when your own configured service was seen to have it cached, duplicates merged away, unlabeled legacy rows bounded. Apple TV, iPhone, iPad, and Mac.
- **All four ratings everywhere, and add-on poster art is respected.** Cards, the detail page's primary rating line, and newly baked portrait posters carry IMDb, Rotten Tomatoes, Metacritic, and TMDB together; posters an add-on supplies pre-baked pass through untouched. Apple TV, iPhone, iPad, and Mac.
- **ERDB artwork fails soft.** A miss now falls back to the art the app already had instead of blanking the slot. Apple TV, iPhone, iPad, and Mac.
- **The diagnostic-log export shows its QR on first open.** A brief spinner covers the cold start of the one-time local link. Apple TV.

## 0.3.14 Beta 7 - 2026-07-23

The big one. Signing in by QR works for the first time, the community source pool is collecting and serving again for every kind of source, Dolby Vision playlists stay inside their resident video and preserve the classified frame rate, hi-res TrueHD titles keep true Dolby Vision, watched history flows in from Trakt and SIMKL the moment you switch them on, JioHotstar and ZEE5 catalogs fill, Picture-in-Picture works on ordinary files on iPhone and iPad, and a setting you change now stays changed. The diagnostic log you send us carries far less about you, and only you can fetch it.

This release also reworks Dolby Vision playback on Apple TV: a title's alternate audio tracks and its own built-in text subtitles are now selectable in true Dolby Vision, and titles start more cleanly. Home customization on Apple TV is reachable again, from a proper Settings row the remote can focus; on iPhone, the Add-on Discover and Catalog customize screens fit portrait instead of clipping; and the Apple release workflow now rejects unsafe app-bundle symlinks before packaging.

### Added

- **Dolby Vision: choose a title's audio track.** A Dolby Vision title that carries more than one audio track, a surround or Atmos bed alongside a stereo downmix, a commentary, or another language, now offers all of them in the player's audio menu in true Dolby Vision playback, instead of being fixed to whichever track happened to come first. The picture stays real Dolby Vision throughout. Apple TV.
- **Dolby Vision: a title's built-in subtitles appear in the menu.** Text subtitles carried inside the file (SubRip, ASS, and the like) are now served alongside the Dolby Vision stream and can be turned on from the subtitle menu, the same as any other subtitle. Image-based subtitles, which are pictures rather than text, are not among them, exactly as before. Apple TV.

- **Add an add-on by QR, and it installs itself.** Scan the code on the TV with your phone, paste the add-on's link on the page that opens, and the add-on installs on the TV with no further taps; the Install button remains only as a retry if an install fails, and sending the same link twice can never install it twice. Apple TV.
- **Reorder your add-ons on Apple TV.** Move add-ons up and down with the remote, exactly as on iPhone and Mac; the order belongs to your account, syncs to your other devices, and decides which add-on answers first for a title's details. Apple TV.
- **Titles watched on Trakt or SIMKL show as watched here.** Turn on the import for either service and its watched history appears on your covers within seconds, including titles that are not in your library; turning the import off, or disconnecting, removes only that service's marks. SIMKL import is new; the Trakt import used to wait several minutes before its first pull and now runs the moment you ask. Apple TV, iPhone, iPad, and Mac.
- **Rate titles on SIMKL, and see your plan-to-watch in Upcoming.** The detail page gains a SIMKL rating control beside the Trakt one, your scores sync both ways, and shows on your SIMKL plan-to-watch surface their next air dates on the Upcoming screen. Apple TV, iPhone, iPad, and Mac.
- **A grey subtitle colour and a subtitle brightness control.** For OLED screens where bright white subtitles glare on dark scenes: pick the new Grey, or dim any colour to 80, 60, or 40 percent. Applies on both player engines, syncs with your profile, and changes nothing unless you touch it. Apple TV, iPhone, iPad, and Mac.

### Fixed

- **Add-on catalog ratings show again.** A catalog add-on that sends its own rating alongside its own links row used to lose the rating on the way into the app: the engine kept the add-on's links and dropped the separate rating, which only ever reaches the app as one of those links. The engine now folds the rating into the links it keeps, so titles from community catalogs show their scores. Apple TV, iPhone, iPad, and Mac.
- **Dolby Vision playlists stay inside the video the player can still serve.** The local player advertises only complete segments whose bytes are still resident, uses their real sequence numbers, and keeps the initial bytes until AVPlayer is ready, so it never points at video already discarded. A failed Dolby Vision attempt falls back immediately when it reports an error, after about fifteen seconds without remux progress, or at a two-minute hard limit if it keeps trickling without a frame. Apple TV.
- **Dolby Vision keeps the frame rate found during stream classification.** If AVPlayer cannot report a rate for the local stream, it no longer substitutes 60 and asks the TV to switch away from a known 23.976 rate. Display requests are remembered per display manager and only after the manager accepts them. Apple TV.
- **Community sources are collecting and appearing again.** Nothing was being contributed to the shared pool at all, for four separate reasons: episode sources were filed under a malformed identifier the pool rejected, debrid results carrying no direct hash were skipped even though their hash could be recovered, results the pool had deliberately sent were then discarded again by the app before you saw them, and the two platforms disagreed about a title's identity so the same show could be filed twice. Identity now resolves through one shared helper on every platform. Contribution happens whether or not you are signed in, exactly as before; results are shown when you are signed in. Apple TV, iPhone, iPad, and Mac.
- **The diagnostic log you send us carries far less about you, and only you can fetch it.** Every line is now cleaned as it is written and cleaned again when you export it, so what leaves your device no longer carries the titles you watched, the identifiers behind them, torrent hashes, or any key or token that appeared in a link. That second cleaning also covers logs that older builds already wrote and left on your device, and the streaming server's own log, which we do not write ourselves. The Apple TV export used to hand the log to anything on your Wi-Fi that connected to it, as many times as it liked: it now serves your one scanned link once, and turns away everything else. Apple TV, iPhone, iPad, and Mac.
- **Dolby Vision titles resume where you left off.** True Dolby Vision playback now rebuilds from your resume point rather than only from the start, so a partly-watched title continues in real Dolby Vision with its Atmos or surround intact. A failed Dolby Vision attempt falls back immediately when it reports an error, after about fifteen seconds without remux progress, or at a two-minute hard limit if it keeps trickling without a frame; the reason is logged and your resume point is always kept safe. Apple TV.
- **Dolby Vision titles start more cleanly.** Dolby Vision playback republishes the video as it rebuilds it, and it now sizes each piece to the title's own keyframes and proves each cut lands on one before serving it, so the stream opens and settles with less fuss at the start. Apple TV.
- **Home customization is reachable again on Apple TV.** The control that opened Home customization sat in a corner overlay the tvOS focus engine could never land on, so the remote could not reach it. Home customization now lives as a proper row in Settings, under Appearance, reachable with the remote and by search. Apple TV.
- **The Add-on Discover and Catalog customize screens fit portrait on iPhone.** Both screens could run off the side of the screen in portrait and clip their content, because a row of type chips and a fixed action sat together on one inflexible line wider than a narrow phone. The chips now wrap and the action is set apart, so both screens fit. iPhone.
- **Release packaging now rejects unsafe app-bundle links.** An absolute build-machine symlink had been copied into release bundles and blocked simulator installation. The Apple release workflow now audits the tvOS, iOS, and macOS app bundles before packaging and stops if a symlink is absolute, dangling, or escapes its bundle.

- **Landscape cards show every rating, not just the star.** The cinematic 16:9 cards carried a single IMDb star even though the ratings service returns IMDb, Rotten Tomatoes, Metacritic, and TMDB; the card badge only read the IMDb field and drew one number. It now renders the full set as one clean badge from the same keyless service, sized to the card (two scores on a small tile, all four on a larger one), never doubled on art that is already baked, and a title with only one score shows only that one. Apple TV, iPhone, iPad, and Mac.
- **A title's page leads with all of its scores.** The prominent rating on the details screen showed only the engine's single IMDb number while the full cross-provider set sat below it as a faint secondary line that read as invisible. Since the ratings backend is ours, the primary spot now upgrades to IMDb, Rotten Tomatoes, Metacritic, and TMDB together the moment they load, with the engine IMDb shown instantly and the rest fading in beside the same star so nothing blanks or jumps; each score appears only when it exists. Apple TV, iPhone, iPad, and Mac.
- **Posters that already show ratings keep them.** A catalog whose artwork arrived with its own scores baked in was routed through our poster service, which re-rendered our own art with a single rating and discarded theirs. Artwork that is not one of the raw, id-derivable forms we source ourselves is now passed through untouched, so those posters keep every score they came with, while art we do source still gets the rating added. Apple TV, iPhone, iPad, and Mac.
- **Turning on the richer poster renderer never blanks a poster.** When the optional poster/logo renderer could not map an id or had no art for a type, it returned a tiny error the app then tried to decode, leaving that slot empty; the app now hands it the original artwork so it falls back to that instead of nothing. Apple TV, iPhone, iPad, and Mac.
- **Ratings show on the cinematic landscape cards too.** Show ratings on posters used to bake the star only onto portrait posters, and the default landscape look quietly skipped it, which read as ratings that had stopped working. Landscape cards now carry the rating as a clean badge from the same keyless service, only when the toggle is on, never doubled on art that is already baked, and a title with no rating shows none. Apple TV, iPhone, iPad, and Mac.
- **Signing in with the QR code works, and the correction Beta 7 shipped for it did not.** Beta 7 and Beta 8 said this was fixed. It was not, and we are sorry: those builds pointed the code at a link that opens the VortX home page with the sign-in request stranded in the address, so scanning appeared to do nothing at all. The code now opens the approve page itself. The fault behind the original report was a different one and is fixed as well: the approve page asked you to sign in and then dropped the request on the way, so you arrived signed in on your dashboard while the device carried on waiting. Signing in now returns you to the approval with the device still waiting, and the site also recognises the codes Beta 7 and Beta 8 produced, so a code from any build resolves. The TV still says when it is having trouble reaching us instead of waiting silently, and a stale code still refreshes itself. Fixes #153. Apple TV, iPhone, iPad, and Mac.
- **A setting you change stays changed.** Flipping a setting and then relaunching could silently revert it: the relaunch pulled your account's older value over the change before the change had synced up. A local change now survives every pull until it has been pushed, then your account and your other devices follow it. The poster-ratings switch that would not stay on was this. Apple TV, iPhone, iPad, and Mac.
- **JioHotstar, ZEE5, and other regional services fill their catalogs.** A service you select now also looks in the regions that service actually operates in, not only your own, so an India-only service shows its real catalog wherever you are; nothing is hardcoded to any country, and an empty page now says why it is empty instead of always blaming your region. Apple TV, iPhone, iPad, and Mac.
- **Hi-res TrueHD titles keep true Dolby Vision.** A Dolby Vision file with 192 or 176.4 kHz TrueHD or DTS-HD audio failed a conversion step and silently fell back to HDR10; the conversion now handles hi-res rates, proven end to end against real files, so those titles play true Dolby Vision with their full surround sound. Apple TV.
- **Caching no longer dies about forty seconds in.** On memory pressure the player used to clamp its cache to a sliver for the rest of the title, which read as caching that just stopped; it now halves the cache first and only clamps fully if pressure continues, so long titles keep buffering ahead. Apple TV especially.
- **Downloads cannot loop forever on a save failure.** A download whose save kept failing for a reason other than a locked device used to re-download from scratch on every app open, silently burning data; it now retries a bounded number of times and then fails honestly, with the exact cause named in the diagnostic log. A download that completes while the device is locked still saves itself the moment you unlock. iPhone and iPad.
- **Contribute skip times from the Dolby Vision player.** The skip editor could not submit during Dolby Vision playback because that player does not report a conventional duration; the editor now reads the title's own runtime, so a fresh episode's intro can be contributed from any player. Apple TV, iPhone, iPad, and Mac.
- **Picture-in-Picture works on ordinary files.** Plain MKV and MP4 sources on iPhone and iPad now play through the player that supports Picture-in-Picture and AirPlay by default, with an automatic fallback that keeps anything unusual playing exactly as before; your own engine choice always wins. iPhone and iPad.
- **Community sources for every kind of source, resolved as your own.** The pool now carries torrents, direct links, and usenet alongside the provider that was seen to have each one cached; you are shown only what your own services can play, and everything resolves through your own account and keys, never anyone else's link. Apple TV, iPhone, iPad, and Mac.
- **Watch Stats fills in from your real history.** The Watch Stats screen (Settings, Watch Stats) could sit empty even with a full watch history behind it, because it drew its numbers from a single persisted library file and dropped that file whenever its stored account id did not match the one signed in right now, which happens when you are signed out, have just switched accounts, or are on a device that has not written it yet. It now reads from your account's own live watch history as well, the same history that already powers Continue Watching and the watched checks on your covers, so your hours, titles, movies, series, episodes, top genres, and longest binge appear whenever that history is present. Time for a title only the live history knows about is estimated from its length and play count; the exact per-title time still comes from the engine's own record when it is available. iPhone, iPad, and Mac.

## 0.3.14 Beta 6 - 2026-07-20

A hotfix over Beta 5. Beta 5 could not launch on Apple TV: the Settings screen had accumulated enough sections that its compiled view type grew too large for the tvOS runtime to construct at launch, and the release build (produced with a faulty build toolchain) emitted it in a form the device runtime rejected, so the app crashed within a fraction of a second of starting and returned to the Home screen. Two-layer fix: the Settings screen is restructured so its type stays small regardless of how many sections it holds, and the release pipeline is pinned to the verified known-good toolchain with fail-closed minimum-OS assertions and an automatic launch-smoke check, so a build that does not open can no longer ship. Everything in Beta 5 is carried forward unchanged; iPhone, iPad, Mac, and Android were never affected.

### Fixed

- **Apple TV launches again.** The Beta 5 Apple TV launch crash is fixed at its root (the Settings screen is restructured so its compiled type cannot overflow the runtime), and the release pipeline now verifies the toolchain, the minimum OS, and an actual launch before it can publish. Apple TV.

## 0.3.14 Beta 5 - 2026-07-20

The correctness beta. (Beta 4 exists as a tag and release page but never carried a download: its tag predated the final build-tooling commit, and the pipeline refuses artifacts whose tag does not name the built commit, so Beta 5 completes the same feature work at build 185 with the tag on the exact built commit.) The headline is the end of wrong-episode playback: episode identity is now proven end to end, from the file a season pack or debrid source selects to the progress that gets saved. Around it, fixes from the Beta 3 field reports (thank you ozdek and konrepo for the detailed logs), the remaining Apple surfaces join the glass design, and Android ships in the same beta with Picture-in-Picture, gestures, system media controls, IPTV Live, and real downloads.

### Added

- **Android: VortX account sign-in with realtime profile sync.** Sign in on your Android phone and your profiles, other members' watch overlays, and profile deletions sync live with your other devices, on the same account and encryption as everywhere else; library, settings, and API-key sync are still being ported. Android phone. TV sign-in and TV account binding are not wired yet; they arrive in a later update.
- **Android: raw torrents play.** An in-process streaming server now runs inside the app, so torrent sources play directly, on the same engine the Apple apps use. Android phone and TV.
- **Android TV: a real 10-foot experience.** Home, Detail, and playback plus Discover, Library, Search, and Settings on a proper TV navigation shell. Android TV.
- **Android: profiles with per-profile watch isolation.** The profile picker arrives on phone and TV; one household member's progress never bleeds into another's. Android phone and TV.
- **Android: preference-driven source ranking.** Sources rank by your quality and provider preferences on phone and TV; Smart Source auto-pick and source pins are managed on the phone. Android.
- **Android: offline downloads.** The downloads path is reachable, with a real queue, storage policy, and pause and resume semantics. Android phone and tablet.
- **Android: IPTV playlists.** Add M3U and Xtream playlists with XMLTV guide data in Settings and play your live channels. Android phone. IPTV on Android TV arrives in a later update.
- **Android: Picture-in-Picture, gesture controls, and system media integration.** PiP, swipe gestures for brightness, volume, and seeking, lock-screen and notification-shade media controls, and audio-focus, headset, and assistant handling. Android phone.
- **Android: 1080p trailers, subtitle fetching, and add-on management.** Full-HD client-side YouTube trailers and automatic subtitle add-on fetching on phone and TV; add-on reorder and toggle and mark-watched from a card on phone and tablet; plus a player lock. Android.
- **Apple: a touch lock for the player.** Lock the on-screen controls so a stray touch cannot pause, seek, or exit. iPhone and iPad.
- **Apple: Clear Continue Watching, and account-move groundwork.** A confirmed Continue Watching clear, and a dismissible reminder ahead of the planned move to the VortX app identity asking you to sync or export a backup first; preparation, not a carryover guarantee. Apple TV, iPhone, iPad, and Mac.
- **Glass everywhere on Apple.** Add-on pairing, catalog preferences, integrations, import, the update prompt, sign-in, the debrid library, the download quality picker, and watch stats move onto the same glass system as the rest of the app. Apple TV, iPhone, iPad, and Mac.
- **Web: a TV surface for LG and Samsung, in preview.** A first webOS and Tizen surface lands in source, pending packaging and device validation before it reaches web.vortx.tv. Web.

### Fixed

- **The episode you pick is the episode you get.** A series episode could play the wrong video, show a different episode's details, and save progress to a third, most often with season packs, cached debrid sources, or fast episode switching. Episode identity is now proven end to end: a season pack is matched by its exact torrent file identity, a debrid source is bound to the exact resolved file for the exact episode you chose, and when the right file cannot be proven the app refuses and reranks instead of guessing. Fast episode switching can no longer mix the outgoing episode's finish with the incoming episode's start, all the way down to the video engine's own accounting, and finishing an episode while the next one loads marks the finished one watched without hijacking your selection. Apple TV, iPhone, iPad, and Mac.
- **Binge labels can no longer drift.** Switching episodes used to update the title, the episode selector, and the watched marker the moment you picked, while the previous episode was still rendering; everything now publishes atomically at the incoming episode's first frame, so what you see is always what is playing. Apple TV, iPhone, iPad, and Mac.
- **Progress saves to the episode that is actually playing.** Account progress used to key on the episode the player was launched with, so a binge session could write a later episode's position onto the first one; it now keys on the current episode, always. iPhone, iPad, and Mac.
- **A season finale no longer ends the whole show.** Resuming a title directly from Continue Watching used to see only that season, so finishing a season finale could clear the show's Continue Watching entry even with later seasons ahead; resume now sees the full series. iPhone and iPad.
- **Decade shelves have names and curated rows feel fresh.** Decade catalog tiles show their decade instead of a blank, and curated catalogs rotate instead of pinning the same titles. Apple TV, iPhone, iPad, and Mac.
- **Android player, a long list.** Correct end-of-file versus error handling with a stall watchdog and a real loading spinner; landscape lock, correct mpv aspect ratio, and 10-second seeks; the Home hero binds real backdrop artwork; back handling, controls auto-hide, and next-episode; and a bad source never marks an episode watched, auto-retries, then offers a manual fallback. Android phone and TV.
- **Continue Watching is back on every device (#149, and the slowness in #147).** After VortX moved to keeping your library and resume points in your own account, the Home Continue Watching rail read only from the local playback engine, which starts empty on a freshly migrated or reinstalled device, so the rail could be blank. It now assembles directly from your synced resume data, so it fills in right away, and paints from local data instead of waiting on network calls, which also removes the slowness. Apple TV, iPhone, iPad, and Mac.
- **Add-on subtitles come back, with an optional my-languages filter (#148).** The subtitle panel was still looking for add-on subtitles (OpenSubtitles and the rest) in the old sign-in list, which is empty now that VortX signs in with your VortX account first, so only the community pool showed. It now reads your actually installed add-ons, so OpenSubtitles returns. A new opt-in setting, Only show subtitles in my languages, hides other-language results from the in-player list. Apple TV, iPhone, iPad, and Mac.
- **A picked subtitle can no longer sit on Loading forever.** Choosing an add-on or community subtitle could leave its row saying Loading with nothing applied, and after that every other subtitle choice was silently ignored for the rest of the session. Two causes, both fixed: if the player engine was being swapped at that exact moment (for example the brief Dolby Vision fallback), the download's finish signal was lost and the in-flight marker never cleared, blocking all later picks until you closed the player; and on Apple TV the subtitle panel never refreshed when a download finished, so the row said Loading forever even when the subtitle was already on screen, and a failed download showed nothing at all. The marker now clears itself on any engine change, source switch, or episode change, a subtitle that finishes loading updates the panel immediately, a failure now says so on Apple TV the way it already did on iPhone, and a subtitle that loaded into a torn-down engine is offered again instead of vanishing from the list. Apple TV, iPhone, iPad, and Mac.
- **Dolby Vision holds instead of dropping to HDR10 (#148).** On most Dolby Vision titles the player briefly switched the TV into Dolby Vision and then fell back to HDR10 at the very start of play. It was a timing race: we released playback the instant the TV reported its display switch finished, a hair before the video pipeline was provably in HDR, which let the wrong stream variant get picked and rejected. A short settle delay now lets the correct Dolby Vision variant play. Apple TV especially, plus iPhone, iPad, and Mac.
- **No more washed-out colour flash when a title falls back (#148).** On the rare title that does fall back to the built-in engine, the first frames were briefly tagged standard range before the stream was read as HDR, which showed as a flash of wrong colour. HDR is now seeded up front on that path. Apple TV, iPhone, iPad, and Mac.
- **Picture-in-Picture: a non-Dolby-Vision file no longer takes a failing detour (#147).** With Player Engine set to Prefer AVPlayer, a plain MKV that carries no Dolby Vision was still being sent down the Dolby Vision path, which failed and fell back to the built-in engine, losing Picture-in-Picture. It now checks the real Dolby Vision signal first, so a non-Dolby-Vision file plays straight through with Picture-in-Picture intact. Apple TV, iPhone, iPad, and Mac.
- **Faster recovery when a Dolby Vision title's packaging stalls (#148).** On a few Atmos titles the Dolby Vision packaging could stall waiting on a piece of the file, which showed as a cache-then-rebuffer, and the wait to fall back was around fifteen seconds. That wait is now a few seconds. Apple TV especially, plus iPhone, iPad, and Mac.

## 0.3.14 Beta 3 - 2026-07-18

The largest beta of the 0.3.14 line. It adds deep Trakt integration (check-in, ratings, a resume suggestion, and your lists), your SIMKL plan-to-watch on Home, an Apple TV Top Shelf, Match Frame Rate for smoother films, and a sync fix that stops one device from overwriting another. Android gains trickplay scrub-preview capture, a real settings surface, and library transfer.

### Added

- **Apple TV Top Shelf.** With VortX selected on the Home screen, the top shelf shows your Continue Watching, and picking one opens straight into that title. Apple TV.
- **Trakt check-in.** Post to Trakt that you are watching a title right now, for the times you are watching where VortX cannot see (a cinema, a broadcast, someone else's screen). It never touches your VortX resume point. Apple TV, iPhone, iPad, and Mac.
- **Trakt ratings.** Rate any movie or show from one to ten and it goes to your Trakt account. Apple TV, iPhone, iPad, and Mac.
- **Trakt resume suggestion.** If Trakt has a resume point for a title you have not started in VortX, the title page offers it as a suggestion, without ever overwriting your own position. Apple TV, iPhone, iPad, and Mac.
- **Trakt lists and SIMKL plan-to-watch on Home.** Your Trakt personal lists and your SIMKL plan-to-watch appear as their own rows, resolved to full posters. Apple TV, iPhone, iPad, and Mac.
- **Match Frame Rate.** An opt-in Settings switch so a 24p film asks the Apple TV for a 24Hz-family display mode instead of being pulled to 60Hz, removing the judder in slow pans. Off by default, and it only ever asks for a rate the file actually carries. Apple TV.
- **Auto-delete watched downloads.** A Settings switch that removes a downloaded title once you have finished watching it, so the device reclaims the space on its own. Apple TV, iPhone, iPad, and Mac.
- **Android: trickplay scrub-preview capture, a real Playback and Sources settings surface, and library transfer.** Trickplay capture runs on the mpv engine only and fails closed when it cannot read a frame. Android.

### Fixed

- **Your account data no longer gets lost between devices (#145).** A sync bug could let one device overwrite settings, profiles, or library entries another device had just changed; syncing now merges each device's latest instead of replacing wholesale, so nothing you change on one device is quietly undone by another. Apple TV, iPhone, iPad, and Mac.
- **A setting changed on the web dashboard now lands correctly on your devices.** Some appearance and safety settings used different wording on the website than in the app, so a web change could arrive as a value the app could not display and blank the row; the app now understands both spellings and keeps your setting intact. Apple TV, iPhone, iPad, and Mac.
- **Apple TV focus looks right everywhere.** The stray white system highlight behind some buttons and cards is gone, replaced end to end by VortX's own focus treatment, and glass surfaces sit above the background instead of blending into it. Apple TV.

## 0.3.14 Beta 2 - 2026-07-15

A fix beta on top of 0.3.14 Beta 1, with the same feature set. It sharpens the Dolby Vision and Atmos handoff on Apple TV, corrects the Mac layout and the liquid-glass player chrome, restores Apple TV focus smoothness, and closes a set of smaller playback and download fixes.

### Fixed (pending next build)

- **A finished TV show now shows as watched, even with specials or an unaired episode (#143).** The show-level watched badge on a series poster used to require every single video to be watched, including Season 0 specials and episodes that have not aired yet, so a show you had actually finished never turned watched, even though each episode's own tick was correct. A series now reads as watched once all of its aired, regular-season episodes are watched: specials are never required, and an episode that has not aired yet does not count against you. This also covers a series whose episodes were marked watched rather than played, which previously left the poster unmarked. Apple TV, iPhone, iPad, and Mac.
- **Dolby Vision and Atmos on Apple TV, the rest of the fix (#143 logs).** Beyond the packaging stall fixed in Beta 2, the remaining Dolby Vision titles were refused by the player at the very first segment because the stream's internal labels did not match what its playlist promised: the Dolby compatibility brand was declared but not carried inside the stream, and the fallback variant advertised plain HDR while pointing at a Dolby Vision stream. The stream now declares itself consistently end to end, and if any title still fails the player records the exact reason for the next report. Needs an Apple TV to confirm. Apple TV especially, plus iPhone, iPad, and Mac.
- **Your title synopsis follows your add-on language (#144).** With a localized catalog add-on, for example French Cinemeta, at the top of your order, the title page description now matches it instead of falling back to English, the same order your catalog rows already use. Apple TV, iPhone, iPad, and Mac.
- **A removed add-on stays removed (#137).** Deleting a built-in add-on such as YouTube, WatchHub, or Public Domain and reopening the app no longer brings it back; only the protected essentials, Cinemeta and Local Files, are always kept. Apple TV, iPhone, iPad, and Mac.
- **Batch download saves every selected episode (#142).** Picking two or more episodes to download together could skip the first with a false "no sources" while only the later ones saved. Every episode shares one engine stream slot, and the first episode's lookup could be raced by the detail page still settling, so it read empty for the whole window. The coordinator now re-asserts and re-reads each episode's load until the engine actually registers its sources, instead of trusting one up-front request, so every selected episode that has sources is saved. iPhone, iPad, and Mac.
- **Keep-only-my-audio-languages no longer over-hides (#136).** For viewers whose audio language is one the ranker cannot yet detect from release names (Turkish, Dutch, Polish, Swedish, and other codes outside the built-in token set), the filter could hide releases that actually carried their language, judging them on an English tag alone. It now keeps any source that advertises an allowed language or states none, and still drops only releases that positively advertise a different one. Viewers on a supported language, English included, are unaffected. Apple TV, iPhone, iPad, and Mac.
- **Shows watched on Trakt now show as watched (#143).** Titles you finished on Trakt but never added to your library now carry the watched check on their covers, matched by both of a title's ids so a Trakt-only watch is not missed. Apple TV, iPhone, iPad, and Mac.

### Fixed (build 182)

- **Dolby Vision and Atmos hold on Apple TV.** On about half of Dolby Vision titles the picture waited fifteen to twenty seconds and then dropped to HDR10, losing Atmos with it; a packaging step in Dolby Vision playback was stalling before the first frame and is fixed, so those titles keep true Dolby Vision and their Atmos audio. Apple TV especially, plus iPhone, iPad, and Mac.
- **Dolby Vision plays as Dolby Vision on Mac and iPhone, not tone-mapped HDR10.** A Dolby Vision title that the engine picker showed as the direct player was quietly rendering through the other engine; it now routes correctly, and the engine label matches what is actually playing. iPhone, iPad, and Mac.
- **Mac fullscreen no longer washes out HDR and Dolby Vision color.** Entering fullscreen used to desaturate the picture and leave it flat; it now keeps HDR and Dolby Vision color vivid in fullscreen and after you exit. Mac.
- **A corrected Mac layout.** The Home hero is about two-thirds of the window with Continue Watching below it and the artwork running to the very top, search and navigation now sit together at the top instead of the nav floating halfway down the hero, the player lost the grey bar and the dead back control at the top along with the soft halos behind its round buttons, the top buttons read crisply, the volume slider is colored again, the who's-watching selected profile is no longer clipped, episode and season pages have proper full heroes, and cast members are tappable. Mac.
- **Apple TV is smooth again and its colors are full strength.** Focusable rows were re-compositing a live blur on every focus move, dragging the frame rate down and dulling the color; that is gone. Play from start works, and the source you picked is remembered and marked Played when you return. Apple TV.
- **iPhone downloads and player labels.** A download that reached 100 percent but could not save because the device was locked now finishes saving the moment you unlock instead of failing, and the player's bottom control labels no longer wrap mid-word. iPhone, iPad.
- **Decade catalog shelves load their cover art.** Apple TV, iPhone, iPad, and Mac.
- **Trakt sign-in troubleshooting.** Clearer diagnostics so a failed connect records exactly where it failed. Apple TV, iPhone, iPad, and Mac.

## 0.3.14 builds 175 to 178 - 2026-07-14

The test builds between 0.3.13 and the first 0.3.14 beta, recorded here in their own section; an earlier edit had filed them under 0.3.13.

### Added (builds 177 and 178)

- **VortX becomes the front door.** Sign-in now leads with the VortX account on every platform (Apple TV already did; iPhone, iPad, and Mac now match), and every tab treats a VortX sign-in as signed in, so a VortX-only user no longer hits "Sign in" on Home, Discover, Library, Live, Search, or Add-ons. In Settings the VortX account sits at the top and a new Integrations screen holds Stremio, Trakt, SIMKL, and add-on link import as optional imports; VortX keeps its own account, add-ons, and library. Apple TV, iPhone, iPad, and Mac.
- **Trakt and SIMKL are live.** Device-code sign-in (no password entered in the app), scrobble on play, pause, and stop, watchlist and history sync, and your Trakt and SIMKL lists as catalogs. Token handling is hardened against Trakt's shortened token lifetime (a real early refresh, single-flight, no self-signout) and SIMKL's required params, User-Agent, and one-write-per-second rate. Apple TV, iPhone, iPad, and Mac.
- **Add-on link import.** A paste-your-add-on flow in Integrations brings Stremio-compatible add-ons into VortX through the same safety checks as every other add-on, with no curated third-party list and no account needed. Apple TV, iPhone, iPad, and Mac.
- **Cast and crew pages.** Cast members on a title page are tappable and open a person page with bio details and a filmography grid of their other movies and shows, tapping through to each, powered by TMDB person data over the existing signed edge. Apple TV, iPhone, iPad, and Mac.
- **QR backup on Apple TV.** Back up and Restore in Settings carry your account and data to a fresh install via the same short-lived pairing used for add-ons; the code carries only the pairing handle, never your data. Apple TV.
- **Sync restores on one sign-in.** A fresh install now hydrates your add-ons and owner library the moment you sign into your VortX account, from every sign-in path, instead of only after a background cycle, with the never-zero and tri-state-fetch guards intact so a network blip can never wipe a populated library. Apple TV, iPhone, iPad, and Mac.
- **The liquid-glass redesign.** A shared VortX glass material (warm translucent fill, lit top edge, soft shadow, ember active state) now floats the navigation bar, the title hero action buttons, and the in-player controls, on every OS, upgrading to Apple's real Liquid Glass on the newest systems and standing down to an opaque legible surface under Reduce Transparency. Appearance only: every control, its wiring, and the tvOS focus engine are unchanged. Apple TV, iPhone, iPad, and Mac.
- **A corrective visual pass on iPhone and Mac.** A scaling quirk had been shrinking the iOS and Mac type ramp uniformly, to the point where card titles rendered smaller than body text and the whole hierarchy flattened into one size; the ramp is rebuilt so headings, titles, captions, and labels have real contrast again. Browse posters gained the resting shadow and the hover, focus, and press treatment they were meant to have (the code existed but was never applied), so grids and rails have depth instead of reading flat, and spacing rhythm, section headers, the accent color, and the profile picker centering are made consistent across Home, Discover, title pages, and Settings. This is a correction and consistency pass; larger visual direction changes are proposed separately. iPhone, iPad, and Mac.
- **Dolby Vision player parity, plus a mid-play engine switch.** Titles that route to the dedicated Dolby Vision player (the AVPlayer path) now reach feature parity with the built-in player: real scrubbing, periodic progress saves, resume from your last position, watched-at-the-end marking, skip intro or outro, and audio and subtitle track selection. The root cause of the missing behaviors was that a Dolby Vision remux serves an open-ended stream whose length the player could not read, so it treated the whole session as live and disabled everything length-dependent; the player now synthesizes the real duration from the remuxer. A new Player engine control in the in-player settings switches between the built-in player and the Dolby Vision player mid-title, carrying over position, track choices, and speed. Reviewed across six rounds. Apple TV, iPhone, iPad, and Mac.
- **Media servers: Plex, Jellyfin, and Emby.** Connect your servers (Plex PIN link, Jellyfin Quick Connect or password, Emby password) and their movie and show libraries join Home and Discover as catalog rows, while matched titles list your server's own copies as direct-play sources, ranked alongside everything else and badged per server. App-native by design: playback streams directly from your server, credentials stay in the Keychain and the encrypted sync channel, and with no server connected the feature is invisible and makes zero network calls. Matching is deliberately conservative (id-based with a guarded title-and-year fallback) so a wrong file can never impersonate a match. Direct play only for now; transcode negotiation is a later phase. Apple TV, iPhone, iPad, and Mac.
- **A real macOS surface pass.** The profile picker fits and centers all profiles, the Home hero scales to the window and the title-page hero reads near-fullscreen with the artwork pinned while episodes and sources scroll independently, the hero trailer autoplays again, and the player gained an in-app fullscreen toggle (Ctrl-Cmd-F) with a truly edge-to-edge picture. Mac.
- **Play from start on Apple TV.** Replays the exact same source from 0:00, never re-running source selection. Apple TV.
- **Watched badges on iPhone, iPad, and Mac.** The per-profile check badge and dimmed cover from Apple TV now appear on every Home rail and browse grid. iPhone, iPad, and Mac.
- **Batch downloads retry themselves.** A failed episode swaps in the next-best source automatically, once per episode, with honest status. iPhone, iPad, and Mac.
- **Decade catalog cover art**, picked daily from inside each list, served by the catalogs service. Apple TV, iPhone, iPad, and Mac.
- **Android: Phase A foundation, contributed by jbecker-it (#128), his fourth contribution.** The Android app went from a branded skeleton to a real engine-driven client: account sign-in, real catalogs and Continue Watching, add-on management, Discover, Library, Search, and full movie and series detail pages, all over the shared engine bridged through JNI, with a two-flavor build that keeps the Play-Store flavor GPL-clean (verified by APK inspection). It was adapted to the VortX Android app with extra fixes for responsiveness and safer logging. Android.
- **Smart Source Selection.** One panel in Settings > Streams gathers source filtering as chips: Prefer words (float matches up), Only words (keep nothing else), and Avoid words with a per-user choice of hiding matches or ranking them down, plus an opt-in auto-pick that starts the best match and a live preview that reorders a real source list as you type. Filters are per-profile and sync with the roster; Kids profiles always hard-hide avoided words regardless of the avoid behavior; the previously scattered filter rows folded into the panel. Apple TV, iPhone, iPad, and Mac.
- **Live TV playlists: M3U and Xtream.** Add an M3U playlist URL or an Xtream portal login and its channels appear in the Live tab with their XMLTV program guide, served through a hosted converter so the app treats them like any other live source. Registration validates the playlist up front, and removing a playlist revokes it everywhere. Apple TV, iPhone, iPad, and Mac.
- **External watch-state sync groundwork (dormant).** The plumbing for syncing watched history and progress with external tracking services ships in this build but stays entirely invisible and makes zero network calls until service credentials are configured in a later build.

### Fixed (pending next build)

- **The Apple TV build installs again.** A missing tvOS deployment target let the build float up to the newest tvOS SDK, so an Apple TV on any older tvOS refused it (a white placeholder icon, then "unable to install"); the tvOS target is now pinned low, so the build installs on any current Apple TV. Apple TV.
- **Your main profile comes back in seconds after a reinstall, not minutes.** A device that silently restored your sign-in from the keychain was not starting its sync pull until it was next brought to the foreground (on Apple TV that is the screensaver dismissal, up to several minutes), so you sat on a default Main profile until it caught up. The pull now starts at launch and at session restore, and a guard stops a not-yet-hydrated device from pushing its placeholder Main over your real profile in the cloud, so your other devices are never overwritten by one that has not synced yet. Apple TV, iPhone, iPad, and Mac.
- **Series episodes find their sources again.** An identifier-matching bug returned no streams at all for some series episodes; episode ids now normalize to the show id plus season and episode, so a well-sourced episode shows its full source list. Movies are unchanged. Apple TV, iPhone, iPad, and Mac.
- **A round of Mac refinements.** Colored action buttons now take the warm glass treatment while their labels stay readable, the round player buttons lost a soft dark halo and the top-row controls read crisply over bright video, a Settings description that was cut off now wraps in full, decade shelves load their cover art, the profile picker fills the window with nothing clipped off the edge, the Home and title heroes reach nearly the whole window, and the leftover grey bar with its dead back control at the top of fullscreen playback is gone. Mac.
- **More Dolby Vision titles keep true Dolby Vision and their Atmos (two more failure modes closed).** A Dolby Vision title whose file name carried release-group text (an unrecognized pseudo file extension) was ruled out for Dolby Vision playback before it was ever tried; the gate now probes the real bytes instead. And the fixed twenty-second no-first-frame timeout that demoted a heavy, still-downloading 4K Dolby Vision source to the tone-mapped built-in player, losing both Dolby Vision and its Atmos in one step, is now progress-aware: it holds while the remux is genuinely producing frames, up to a generous ceiling, and only gives up on a true stall, so a slow 4K title keeps its Dolby Vision and Atmos. Titles that already worked are byte-for-byte unchanged, verified by adversarial review. Root-caused from a viewer's exported diagnostic log. Apple TV, iPhone, iPad, and Mac.
- **The Dolby Vision player now matches the built-in player everywhere but Dolby Vision itself.** A thorough check closed the remaining gaps, so the AVPlayer path matches the built-in player on playback, seeking, every audio and subtitle control, skip segments, trickplay, scrobbling, binge auto-advance, chapters, and speed; the differences that remain (manual Atmos or passthrough, audio delay, and a hardware-decode toggle) are engine concepts AVFoundation negotiates on its own, so their controls are correctly hidden rather than broken. Apple TV, iPhone, iPad, and Mac.
- **Trailers play in the right language and to the end.** A trailer carrying multiple audio languages now selects your preferred language instead of whichever track was listed first, and the local trailer proxy now advances by the bytes actually delivered (a bounded range from googlevideo can return fewer bytes than asked), so a trailer no longer stops partway through. Apple TV, iPhone, iPad, and Mac.
- **Apple TV binge tracking stays on the right episode.** After auto-playing through several episodes, backing out to the title page could leave it stuck on the episode you started from, and pressing Watch Now on that stale page could play the binge-advanced episode's video paired with the earlier episode's subtitle, while some finished episodes were not marked watched. Root cause: three separate places tracked the current episode (the player, the engine, and the detail page) and never reconciled after a binge or on returning to the page. The title page now refreshes to the episode you actually reached when the player closes, the tvOS source list is scoped to its own episode so it can only ever resolve that episode's stream, the engine player is re-pointed to each new episode as the binge advances (with a guard that a missed re-point records nothing rather than attributing progress to the wrong episode), and Watch Now and subtitles key off the same episode. Apple TV.
- **The streaming server survives a background suspension (#130).** Consistently reported on Apple TV: leaving the app in the background (Home screen, app switch, screensaver) eventually left the embedded server offline with no automatic reconnect, requiring a restart in Settings. Root cause: the system tears down the server's bound local socket during suspension while the node process keeps running, so it returned alive-by-heartbeat but deaf to connections, and a June watchdog that used to re-establish it had been removed for force-closing the port mid-torrent. The re-listen is restored, but now triggered only by a real suspension and gated so it fires only when the port is genuinely refused, never while a stream is being served, and the server status stops falsely reading "running" while it is deaf. A background-task assertion during active loopback playback also reduces how aggressively the app is suspended mid-stream. Apple TV, iPhone, and iPad. Thanks to konrepo for the diagnostic log.
- **A malformed source can no longer crash the app during ranking.** An add-on stream whose name advertised an absurd size or seeder count (far beyond any real release) could overflow an internal calculation and take the app down while a source list was being sorted, which happens on every source screen. Those figures are now clamped at the point they are read, so a single garbage or hostile entry ranks harmlessly instead of crashing. Scoring is unchanged for every realistic value. Apple TV, iPhone, iPad, and Mac.
- **Huge source lists stopped nudging the interface.** The debrid cache-check merge (which grows with services times sources) ran on the interface thread; it now runs in the background with the same ordering, so titles with thousands of sources scroll smoothly while their cached badges resolve. Artwork requests to VortX services also carry signatures now, groundwork for tightening the edge without breaking a single image. Apple TV, iPhone, iPad, and Mac.
- **The embedded streaming server survives Dolby Vision sessions.** Dolby Vision playback stacks a second full media pipeline into the same memory budget the in-app streaming server lives in, and 0.3.13's DV reliability work made that stack real for the first time: a demoted DV attempt could keep holding up to 128MB for another ten to twenty seconds while the built-in player re-opened the same 4K stream on top of it, and the process footprint ratcheted upward after every DV era, so the system could quietly kill the server (or the whole app) on a later torrent play. Cancelling a DV attempt now aborts its network reads within milliseconds and frees its buffer immediately, an attempt still being judged holds far less memory up front, the server re-trims its caches after every DV session, and a server death is now recorded into the exportable diagnostics log (URLs scrubbed) so a field report can finally show one. From a fleet report against 0.3.13. Apple TV, iPhone, iPad, and Mac.
- **The percent-sign crash class is closed everywhere, not just the Home hero.** The launch crash from a title containing a percent sign (fixed for the Home hero in #127) came from add-on and network text being logged unsafely; a full sweep found and hardened every remaining place in the app that did the same, so no title, source name, filename, or error message can crash a log call regardless of what characters it carries. Apple TV, iPhone, iPad, and Mac.
- **The app no longer force-closes at launch when a catalog title contains a percent sign.** The Home hero's diagnostic logging passed addon-supplied titles straight into the log's format position, so a title carrying a % was read as format specifiers and crashed the app before anything drew (EXC_BAD_ACCESS in the hero's enrichment, the exact stack a community crash report captured). All three hero log sites now pass content as values, never as format, and a sweep of the same pattern across the whole app is underway. Fixes #127; thanks to konrepo for converting and attaching the crash log that pinned it. iPhone, iPad, and Mac.

### Fixed (build 176)

- **Scrub-preview uploads stop spamming doomed attempts.** A field log showed 15+ upload failures in one session; the server was healthy and the real watches stored fine, but the client fired an upload every minute from the second frame onward, each predictably declined below the sharing threshold and logged as a failure. The client now predicts the threshold with the server's exact formula and skips only what would certainly be declined, failing open whenever the duration is unknown; the log distinguishes a skip from a real failure. From the same field log as the Dolby Vision series. Apple TV, iPhone, iPad, and Mac.

- **Live channels and sport events can always navigate back on iPhone, iPad, and Mac.** Live-type detail pages had no back affordance (the hero chrome was only overlaid on movie and series pages), edge swipe-back was dead on every hidden-bar detail page, and the Live tab ignored the re-tap that pops other tabs to their root; the only escape was force-quitting. Live pages now wear the standard back chrome, a guarded swipe-back gate restores the edge gesture on all detail pages (refusing during running transitions so it can never corrupt the stack), and the Live tab pops to root on re-tap. Fixes #125. iPhone, iPad, and Mac.
- **The Dolby Vision reliability series from a field diagnostic log (#76).** Five fixes, each pinned by a viewer's exported log: a stalled packaging step (an audio track the muxer cannot parse starving the stream header, previously a silently discarded error) now fails over in about a second instead of twenty; a failed source no longer locks the remaining sources of the title out of Dolby Vision when the viewer picks another (automatic hops stay conservative); an instantly rejected healthy stream gets one automatic retry, with the startup playlists now answered atomically and every serve logged; MP4 files with hev1 or dvhe sample entries are repaired through the remux path (rewritten to the form Apple's player renders) instead of playing audio over a black screen; and the TV display-mode switch fires only after a stream is confirmed Dolby Vision, with a teardown guard so an abandoned load can never switch the panel after exit. Apple TV, iPhone, and iPad.
- **Raw subtitle metadata no longer appears at the start of subtitle lines.** Builds 0.3.9 and 0.3.10 uploaded community-pool subtitles where comma-less cues fell back to the raw event row (the "0,0,Default" prefixes a viewer reported), and nonstandard subtitle formats could leak fresh; the extractor now splits by each file's own declared format, the display pass strips all seven known leak shapes behind a conservative per-file vote (verified with zero residual against the actual affected pool files), and the verification harness ships in the repo. A server-side cleanup of the old pool entries is prepared separately. Part of #76. Apple TV, iPhone, iPad, and Mac.
- **The Apple TV Home screen loads the whole catalog board.** Home never requested more of the engine's board beyond the first window, capping users with many add-on catalogs at about thirty rows; scrolling near the last section now pages the rest in, in both rails and the poster wall. Apple TV.
- **Source filters follow their profile faithfully.** Filter edits are captured to the active profile as they happen (previously only order changes were), live settings are captured before any profile switch can touch them, and switching to a profile that never recorded a filter applies the documented default instead of silently inheriting the previous profile's values. Apple TV, iPhone, iPad, and Mac.
- **The Android debug build compiles and ships artifacts again.** A dependency's newer Kotlin metadata crashed the compiler, which had masked a real error in the ExoPlayer fallback engine, and the CI artifact glob silently matched nothing after the flavor split; all three fixed. Contributed by jbecker-it in #124, his third contribution. Android.

### Added (build 175)

- **Watched badges on Home and catalog covers (build 175).** The Library's check badge and dimmed cover now appear on every Home rail and browse grid on Apple TV, per profile: the owner reads the engine's own watched bookkeeping (including titles marked watched straight from a catalog), overlay profiles read only their private history, and the lookup is a read-only index that never writes anywhere. Requested in #111's follow-up. Apple TV.
- **Batch season and episode-range downloads (build 175).** Download Season, multi-select, and per-episode badges on the episode list; a sequential resolver picks each episode's best source with the exact ranking a manual download uses, including the debrid search and community pool through their existing rate-limit-safe paths, one resolution in flight at a time; skips are honest and listed, an interrupted batch reports what was left, and Stop works mid-resolve. Fixes #119. iPhone, iPad, and Mac.
- **Offline mode (build 175).** A shared connectivity monitor drives a quiet offline banner on every platform, and an offline launch lands on Downloads (iPhone, iPad, Mac, with Settings as the no-downloads fallback) or the Library (Apple TV). The launch verdict is confirmed before it can route (a Wi-Fi still reassociating at cold launch can never misroute a healthy session), the routing never fires once you have navigated, and mid-session changes only show the banner. Fixes #120. Apple TV, iPhone, iPad, and Mac.
- **Source filters: minimum quality floor, hide unknown quality, preferred audio languages only (build 175).** The floor drops only sources whose parsed quality is known and below it; unknown-quality sources are kept unless the new hide-unknown toggle is on; the audio filter drops only releases that positively advertise a different audio language (subtitle-only labels like korsub or vostfr never trigger it), and the footnote says exactly that. All three sync per profile and to the dashboard like the existing filters. Part of #117. Apple TV, iPhone, iPad, and Mac.
- **Compact source rows (build 175).** A display toggle shows the parsed quality line instead of raw release names, on both the phone and TV source lists. Part of #117. Apple TV, iPhone, iPad, and Mac.
- **Tab bar customization (build 175).** Live, Discover, Library, and Search can each be hidden; Home, Add-ons, and Settings are always present. Hidden tabs unmount (their background work stops), selection heals to Home if the active tab is hidden, the Mac search shortcuts and the offline landing never route to a hidden tab, and the old Show Live TV toggle migrates in. Part of #117. Apple TV, iPhone, iPad, and Mac.
- **A poster-wall layout option for Home on Apple TV (build 175).** Each catalog renders as a vertical poster grid with its header kept, paging in more titles as focus nears the end; Continue Watching stays a rail in both layouts, and each wall is its own focus section so the remote steps predictably between sections. The rails stay the default. Fixes #105. Apple TV.
- **A trailer that cannot play in-app offers the YouTube app on Apple TV (build 175).** The failure path hands the same trailer id to the YouTube app (long-press the trailer button to go straight there), the language-preferred id carries over, and the unavailable note only shows when both paths fail. Part of #95. Apple TV.

### Fixed (build 175)

- **Streaming services no longer vanish when a region lists them under an ad-supported or free tier (build 175).** The catalog queries now cover subscription, ads, and free monetization together (rent and buy stay excluded), verified live against the catalog source: the query can only ever add titles, and free services like Tubi and Pluto TV stop showing near-empty catalogs. Hardens the #114 case beyond the 0.3.13 id-family fix. Apple TV, iPhone, iPad, and Mac.
- **The Home section headers are localized in every app language (build 175).** Sixteen header strings (Continue Watching, Top Picks for you, Upcoming Episodes, Streaming, Genres, Top New, and the rest) were defined as raw English and rendered verbatim; they are now defined through the localization catalog with translations in all 106 app languages, reconciled against the terms the app already uses (the Continue Watching shelf keeps its established name in every language), and the Discover hub headers took the same fix. Part of #95. Apple TV, iPhone, iPad, and Mac.
- **A native Dolby Vision title that plays audio over a black screen now falls back to the built-in player (build 175).** A watchdog in Dolby Vision playback falls back after 8 seconds of advancing audio with zero video frames, corroborated by the player layer's own displayed-frame signal so a slow first frame can never false-trigger, once per title, and the next episode always gets a fresh shot at true Dolby Vision. The demote records its evidence in the exportable diagnostics log. Part of #76. Apple TV, iPhone, and iPad.
- **Audio no longer defaults to a random dub when your language is missing (build 175).** A title with no audio track in your chosen languages now falls back to English before giving up to the container's first-listed track, on both player engines; commentary tracks are excluded from the fallback, and subtitles still auto-enable in your language over the fallback audio. From an Apple TV field report. Apple TV, iPhone, iPad, and Mac.

## 0.3.13 - 2026-07-11

The community release, and the roll-up of the whole 0.3.12 test line (builds 167 to 174). Its headline is a player reliability series contributed by jbecker-it, his second contribution to VortX and his biggest yet, field-tested on real hardware: the pause-shortly-after-start crash is gone, watch progress saves on streams that never report a length, heavy scrubbing can no longer lose your place or falsely mark an episode watched, audio no longer distorts after big seeks or track changes, and Continue Watching updates the moment you stop watching. Alongside it, the Dolby Vision recovery line from builds 167 to 173, the launch profile picker and Liquid Glass from build 173, and a set of community-reported fixes: add-on HTTP and HLS streams now appear (#122), removed add-ons no longer ghost the Home customize list (#121), the diagnostic log saves without a QR code (#113), stream rows fit narrow iPhones (#118), and where-to-watch logos are legible everywhere (#95). In-place update, nothing resets.

### Fixed (build 174)

- **Pausing a video shortly after starting it no longer crashes the app.** mpv keeps filling its forward cache while paused, so a pause right after start parked the app at peak memory exactly when the tvOS screensaver started its own 4K pipeline, and the system reaped it. After 60 seconds of continuous pause the player trims its read-ahead and frees the buffered data (restored the moment you resume), and it now answers the system memory warning in both players, with every step in the exportable diagnostics log. The freed cache is re-anchored with an exact seek so the paused picture never moves. Contributed by jbecker-it in #123. Apple TV, iPhone, and iPad.
- **Watch progress now saves on streams that never report a duration.** Many debrid direct-HTTP MKVs never deliver the duration event, and resume, the periodic saves, watched-at-the-end, and Up Next all gate on it, so exactly those titles always restarted from 0:00. The duration is now polled from the engine once playback ticks and routed through the same handling. Contributed by jbecker-it in #123. Apple TV, iPhone, iPad, and Mac.
- **Heavy scrubbing can no longer save a stale position, wipe an episode's progress, or falsely mark it watched.** Committed scrubs hold their target until the player lands there (stale position ticks from before the seek are ignored), the scrub clamp lands a few seconds before the end so only natural playback reaches the finished-episode path, and the watched mark needs a few settled seconds near the end instead of a fly-by. Contributed by jbecker-it in #123. Apple TV.
- **Audio no longer distorts, with playback lagging, after a big seek or an audio or subtitle track change.** Resuming instantly on an emptied forward cache made the audio output underrun repeatedly; the player now takes one short honest buffering pause scoped to exactly those seeks (ordinary playback starts are untouched and stay fast), plus a little extra audio buffer slack. Contributed by jbecker-it in #123, scoped to seeks and track changes on our side. Apple TV.
- **A watched toggle or background sync no longer resurrects an ancient playback position.** The engine's own progress copy is now kept in step at pause and at scrub commits, so an engine-side push can never carry a stale position over newer saves. Contributed by jbecker-it in #123. Apple TV, iPhone, iPad, and Mac.
- **Continue Watching updates right after you exit playback, and an immediate reopen resumes at the right place.** The exit flush now completes the final save and then refreshes the engine's library in order, and a resume where the engine has no usable answer consults the account record, which matches the exact episode. Contributed by jbecker-it in #123. Apple TV, iPhone, iPad, and Mac.
- **Add-on HTTP and HLS streams now appear in the source list.** The engine exposes two stream surfaces, and streams embedded in the catalog entry itself (the shape live-TV style add-ons use) were never read, so those add-ons listed zero sources. Both surfaces are now decoded and merged, with exact duplicates dropped and everything else preserved. Fixes #122. Apple TV, iPhone, iPad, and Mac.
- **A removed add-on no longer ghosts in the Home customize list.** Removing an add-on records a durable tombstone but deliberately leaves the account collection intact, and the customize list enumerated the raw engine profile, so the removed add-on's catalogs persisted forever with no way to clear them. The list and the Home rows now honor the tombstones, hidden and order preferences are preserved so a reinstall restores your arrangement, and the catalog loading window now also covers rows sitting behind a profile-disabled add-on. Fixes #121. Apple TV, iPhone, iPad, and Mac.
- **Stream-row badges no longer overflow the screen on narrow iPhones**; the quality and add-on badges scroll instead, with wide layouts unchanged. Fixes #118. iPhone.
- **Where-to-watch service logos now sit on a light plate on every platform**, so dark marks no longer vanish into the dark background; both platforms share the same inset token. Part of #95. Apple TV, iPhone, iPad, and Mac.

### Added and Changed (build 174)

- **Save or share the diagnostic log directly, no QR code or second device.** Settings on iPhone, iPad, and Mac gained a Save or share log control next to the existing QR export: straight to Files, AirDrop, or Mail, and it works whenever the log has content, even after Diagnostic logging is switched back off. Apple TV keeps the QR flow. Fixes #113.
- **Signed-out sessions skip the exit library sync**, so a device without an account no longer issues a dead sync request after every playback.

### Added (build 173)

- **Who's watching, the profile picker, now appears on iPhone, iPad, and Mac (build 173).** Apple TV already asked which profile to use at cold launch when you keep more than one; iPhone, iPad, and Mac had the profiles and the switcher but never presented that launch picker, so a shared device opened straight into whoever was last active. The same shared picker now presents at launch on iPhone and iPad as a full-screen cover and on Mac as a centered sheet, gated on having more than one profile and nothing playing, and the rest of the app is held hidden behind the brand canvas until a profile settles, so no one's Continue Watching or library flashes before the choice is made. Selecting a profile routes through the same path Apple TV uses, so the owner profile keeps reading and writing its history through the engine and account while each overlay profile keeps its own private local history and never touches the account library. Switch Profile in Settings re-presents the picker, unchanged. iPhone, iPad, and Mac.
- **Liquid Glass on the floating controls, on the systems that support it (build 173).** On the latest Apple systems the floating chrome that sits over content, the player transport buttons, the back and options discs on a title's hero, and the in-player pills, now uses Apple's Liquid Glass material instead of a frosted panel. Every use is gated to the newest systems and falls back to the current frosted material and tint on earlier ones, and it falls back the same way whenever Reduce Transparency is turned on, so the controls stay readable for everyone. Glass is applied only to chrome that floats over content, never to posters, cards, lists, or a page background, and layout and behavior are unchanged. Apple TV, iPhone, iPad, and Mac.

### Fixed (build 172)

- **Streaming brands now show their full catalog, and you can choose which services appear (build 172).** A brand can be listed under several ids at once (regional variants and paid tiers, for example Paramount+ plus its Premium and Essential tiers, or a service listed under a different id in one country than another), and only a single id was being queried, so a brand like Paramount+ returned a handful of stragglers or dropped out of the region list entirely. Each brand now derives its whole family of ids automatically by inverting the id-alias table, and asks for the family together, so the full catalog fills in, in every region, and a brand that a country lists under a non-default id (Prime Video in the Netherlands and India, Discovery+ in Great Britain) is no longer empty. The same family is used on the Home streaming rails, so the Home row for a brand matches its hub. A new list in the streaming section lets you pick exactly which services appear and reorder them; leaving it untouched keeps the automatic region list byte-for-byte as before. Closes the reported missing-Paramount+ case. Apple TV, iPhone, iPad, and Mac.
- **Continue Watching now advances the right title after you play a download or a pasted link (build 172).** Those plays never load the engine's playback model, and it was not being torn down between titles, so their progress ticks landed on the previous title you still had open and moved its position. Closing one of those players now tells the engine to unload the playback model, so each title keeps its own place. Apple TV, iPhone, iPad, and Mac.
- **A removed title or add-on is even less likely to come back after an update or on a device that was offline for a while (build 172).** The list that keeps a removal now carries a timestamp per item, so when two devices disagree the most recent action wins by the clock instead of one blindly overriding the other, and a device returning after a long gap can no longer resurrect something a newer removal already took out. Installed add-ons are stamped as present before any stale web-side removal is folded in, so upgrading a device that still has an add-on the account removed elsewhere no longer reinstalls it, and a fresh install of an add-on is no longer undone by an old web removal. Adding something again clears its removal, unchanged. Your other titles and cross-device Continue Watching are untouched. Apple TV, iPhone, iPad, and Mac.
- **Sources are ordered more accurately (build 172).** A release that advertises only foreign subtitles (labels like korsub, vostfr, legendado) was being read as foreign audio and demoted, even though it is usually the original audio with those subtitles; it now keeps its place while those labels still drive subtitle selection. A torrent whose title contains a word like Instant (as in the film Instant Family) no longer shows a false Cached badge, and a trailer no longer leaks into the quality picker. The ranking weights that decide source order are otherwise unchanged. Apple TV, iPhone, iPad, and Mac.
- **The in-player fixes on Apple TV: switching source now plays the source you switched to, and a few edge cases are tightened (build 172).** When a Dolby Vision source mounted but could not show its first frame and the player stepped down to the built-in engine, it was reloading the title you originally opened rather than the source you had switched to in the meantime, so it could play the wrong stream; it now reloads the source that is actually selected, at your position. Exiting a Dolby Vision title whose resume was intentionally started from the beginning no longer moves your saved resume point backward. The automatic source-recovery time limit is no longer reset by the app's own automatic source hops (only by a source you pick yourself), pressing Next twice quickly can no longer start two episode loads at once, and a runtime value from a misbehaving add-on can no longer overflow. Apple TV.
- **Dolby Vision holds its stream better on long plays (build 172).** Dolby Vision playback keeps a small window of already-delivered video in memory so the player can re-read the current position; that window is now held to at least two full segments and captured once when playback starts, so a long title can no longer evict a segment the player is still reading (which would drop the picture to HDR10 partway through), and the window setting is no longer re-read on the hot path. The Dolby Vision display-mode step also settles immediately when the TV is already in the right mode, instead of waiting out a timeout on every start. Apple TV.
- **Smaller fixes (build 172).** iPhone Home now refreshes on real Continue Watching and library changes instead of on background-sync churn; browse posters load through the shared image pipeline; the tvOS browse category spinner no longer strands after a switch; an iPhone hero image no longer holds on after leaving a category; and on Mac you can now remove a service from your chosen list. Apple TV, iPhone, iPad, and Mac.

### Fixed (build 171)

- **Opening a title with several thousand sources no longer freezes or closes the app (build 171).** The most popular titles can return a few thousand sources across add-ons, debrid, and the community pool. The ranked source list itself is built off the main thread, but the text cache underneath the ranking (the one that holds each source's normalised name for scoring, quality, size, and language) was capped at 4096 entries while the score cache above it had already been raised to 32768. Past about 4096 unique sources that cache cleared and refilled on every pass, turning every per-source text read into a full rebuild and saturating the main thread until the system's watchdog closed the app: the difference between a two-thousand-source title that only lagged and a four-thousand-source title that crashed. The text cache now matches the score cache at 32768, and a related score-cache path that skipped memoisation for debrid-cached sources now caches both variants under distinct keys instead of re-scoring every cached source on each pass. Deeper structural work to keep very large lists smooth (moving language detection off the main thread, coalescing per-add-on refreshes, and windowing the rendered rows) follows in the next build. Apple TV, iPhone, iPad, and Mac.
- **More Dolby Vision MKVs now play as true Dolby Vision instead of falling back to HDR10: large hybrid Atmos remuxes, and sources whose debrid link errors on the very first open (build 171).** Build 170 fixed the player's variant filter, but two narrower paths still dropped a Dolby Vision MKV to HDR10. First, on some 4K hybrid TrueHD/Atmos Dolby Vision remuxes the rebuilt stream's header (its `moov` box, which carries the video and audio setup) grew past the in-memory buffer the muxer holds it in, and because that buffer could not be rewritten in place once the header had spilled out of it, the header shipped with an unwritten length field: the local Dolby Vision stream never finished starting, so the player waited out the timeout and demoted. The remux now gives the muxer a real seek-and-patch path over the produced bytes (a write-seekable custom stream), so the header's length fields are always corrected no matter how large the header grows, and the setup segment is now read back from the produced bytes rather than a fixed-size scratch copy, so header size is no longer a ceiling at all. Second, a debrid link that answered the very first open with a transient HTTP 400 (a CDN still pulling the file into cache) was given up on at once, even though the same link opens on an immediate retry; the single warm-up retry that already covered a first-open timeout now covers that transient HTTP error too. Both stay fully fail-soft: a source that genuinely cannot play as Dolby Vision still steps aside to the built-in player, and the exportable diagnostics log now records the actual header size on the rare occasion the setup segment still cannot be indexed. Apple TV.
- **Crashes now write a report into the exportable diagnostic log, so they can be diagnosed without a Mac (build 171).** A sideloaded Apple TV has no reachable way to hand its `.ips` crash reports to anyone, so until now a crash just made the app vanish with nothing in the log to explain it. The app now installs its own handlers for uncaught exceptions and the fatal signals (SIGABRT, SIGSEGV, SIGILL, SIGBUS, SIGFPE, SIGTRAP; SIGPIPE is ignored). When one fires, a tiny marker with the signal name, the time, and a stack backtrace is written into the app container using only crash-safe operations (a pre-opened file, raw writes, and the system's signal-safe symbolizer, with no memory allocation on the dying process), and then the crash is re-raised so the operating system still records its own report. The next launch folds that marker into the same rolling diagnostic log you already export over Wi-Fi and QR on Apple TV and iPhone, or into Downloads on Mac, tagged as a crash with its backtrace, and clears it so it reports once. The capture itself always runs; folding it into the exportable log follows your Diagnostic logging setting, exactly like the rest of that log, and a crash captured while logging was off is kept for a later run with it on. Apple TV, iPhone, iPad, and Mac.
- **Community sources now reliably appear in the source list (build 171).** The community pool answered in about half a second, but the screen component that requested it was often replaced before the answer landed (a title's details still settling, the player opening over the page, or a navigation away and back), and the fetched sources were discarded along with it, so the community group never showed even when the pool had corroborated sources for the title. Fetched community sources are now kept for the whole app session, keyed to the exact title they belong to: the list that is actually on screen receives them, and reopening a title paints its community sources instantly while a fresh fetch still refreshes them in the background. A source for one title can never appear on another, the sign-in and community sources settings gate everything exactly as before, and each source still resolves through your own debrid or TorBox account. Apple TV, iPhone, iPad, and Mac.
- **On Apple TV, the Watch button now holds one position on every movie, and focus can always move back up to the top bar from it (build 171).** The movie detail page sizes its first screen to one TV viewport and pins the Watch and sources band to the bottom of it, so the button is fully visible on open. That pin only held while the content above it fit one screen: a long synopsis grew the title block past a full viewport, which pushed the Watch button further down than on a short-synopsis title, and once the page had grown that tall the band scrolled into a region the tvOS focus engine could not project back up from, so pressing Up from Watch no longer reached the navigation bar (the same upward focus-trap class an earlier build had already closed, reopened here by the overflow). The synopsis is now held to a fixed three-line height whatever its real length, so the block above the band no longer changes size with the title and the first screen can no longer overflow into that scrolled state. The Watch button lands in the same spot on every title, it keeps initial focus as before, and the upward path from Watch to the tabs is preserved. The clamp is line-limited and non-focusable, so nothing about focus or playback changes. Apple TV.
- **Ratings now show on the details page on Apple TV, with Metacritic added on every surface (build 171).** Apple TV had its ratings row wired to the optional MDBList key only, so unless you had set your own key it showed nothing, while iPhone, iPad, and Mac already read VortX's own keyless ratings service. Apple TV now uses that same keyless service first (IMDb, Rotten Tomatoes, Metacritic, and TMDB, with no setup) and only reaches for your MDBList key to fill anything it did not return, so an IMDb, Rotten Tomatoes, and Metacritic line appears under the title for everyone. Metacritic is new on every surface: the shared ratings model and both the VortX and MDBList clients had been passing the Metacritic score through unread, so it is now decoded and shown on iPhone, iPad, and Mac too. The row is display-only and sits in the meta area, so it never disturbs the Watch button or its focus. Apple TV, iPhone, iPad, and Mac.
- **A title you remove from Continue Watching stays gone after an update, instead of coming back (build 171).** When you dismissed a title from Continue Watching (or removed it from your Library), the removal synced to your account, but a later sideloaded update could bring it back. On an update the local engine can come up empty for a moment, and the account then re-adds every title it remembers, with no record that some of them had been removed, so a dismissed title reappeared with its old progress. Removals are now recorded in a durable list that syncs with your account (the same mechanism that already keeps a removed add-on from coming back), so a removed title is subtracted from what the account re-adds and is skipped when a fresh device rebuilds your library, on every device. Removing a title on one device now also pushes that removal right away, and finishing or rewinding a title does too, so the change is saved before an update can interrupt it, and it is given a short grace window to finish when the app moves to the background. Adding the same title again later clears its removal, so nothing is stuck out of your library. Your other titles and cross-device Continue Watching are untouched. Apple TV, iPhone, iPad, and Mac.

### Fixed (build 170)

- **True Dolby Vision now plays on Apple TV instead of always falling back to HDR10, because the local stream is no longer rejected by the player's variant filter (build 170).** The app streams Dolby Vision to Apple's player as local HLS, and that stream listed a single video option tagged with an explicit Dolby Vision (HDR) range. Apple's player filters out any explicitly-HDR option when it cannot yet prove the output is in an HDR mode at the instant it reads the list, and with only one option that left zero it could play, so it failed the whole stream with an unsupported-URL error and dropped to HDR10 on the built-in player. This was the real cause behind the "loads then just plays HDR" reports, and it was pinned down with a byte-exact off-device reproduction: the range tag alone triggered the failure, while an untagged copy of the very same stream was accepted, and neither the bitrate nor the codec tier mattered. The stream now offers a second, plain (untagged) option pointing at the identical video and segments, so a playable option always survives the filter, while the Dolby Vision picture, its in-frame dynamic metadata, and VortX's own request to switch the TV into Dolby Vision still drive what you see. Because an accepted stream now has to finish opening before its first frame, the player also waits a little longer, about twenty seconds, for a Dolby Vision remux specifically, before falling back. It stays fully fail-soft: a source that genuinely cannot play as Dolby Vision still steps aside to the built-in player quickly, with the reason recorded in the exportable diagnostics log, and every Dolby Vision HLS request is now written to that log too. Match Dynamic Range must be on in tvOS Settings, Video and Audio, Match Content. Apple TV.

### Fixed (build 169)

- **The next episode auto-plays again after you resume a show from Continue Watching on Apple TV (build 169).** An episode would play to the end and then exit to Home instead of rolling into the next one. On the Continue Watching direct-resume path the player was launched without its episode list and had to backfill it in the background; on this build the heavier Dolby Vision startup work could win that race, leaving the list empty at the end of the episode, so a mid-season episode looked like a series finale and the player exited. The list is now fetched before the player starts (the same way iPhone, iPad, and Mac already did it), so auto-advance always knows the next episode. A last-chance re-check at the end of an episode covers a genuinely slow list, and a second match on season and episode covers a resume whose saved id no longer matches the freshly loaded list. The last episode still ends the title, movies still stop when they finish, Watch Credits still plays out then stops, and a live stream still reconnects. Apple TV.
- **Add-on and community subtitles now auto-select in your language, including on titles opened from the VortX catalogs (build 169).** When a video carried no built-in track in your first or fallback subtitle language, an installed subtitle add-on (or a matching community subtitle) that did have it was fetched but never turned on, so subtitles stayed off. Three things were at fault: titles opened from our own catalogs are keyed by a `tmdb:` id that OpenSubtitles-class add-ons cannot answer, so the add-on query came back empty; they are now resolved to their `tt` identity (using the same cached resolver the trickplay feature uses) before subtitles are fetched. Community-pooled subtitles were also running under a wrong identity for those titles and never re-checked your language when they arrived; they now resolve to the right identity and take the language chain too. And a subtitle you pick yourself, or Off, is now always kept: a list that lands a moment later can no longer override your manual choice. Fully fail-soft: an unresolvable title behaves exactly as before. Apple TV, iPhone, iPad, and Mac.

### Fixed (build 168)

- **Back on the Siri Remote steps back one screen at a time on Apple TV, instead of jumping to Home from any depth (build 168).** The shell installed a single Back handler on the tab container that fired at every push depth on a non-Home tab and ran "go to Home", which discarded the whole navigation stack (an earlier fix had assumed a pushed page kept a deeper responder to pop one level first; none existed). Back is now depth-aware: when the active tab has a page pushed it pops exactly one level, the same step the system already performs on the Home tab, and it returns to Home only from a tab's first screen. Back at the Home root still leaves the app, and re-selecting a tab still scrolls to top. Fixes #112. Apple TV.
- **Watched titles now show it on their poster in your Library (build 168).** A watched title gets a check badge and a dimmed cover, matching the episode list, so Mark as Watched from a long-press (or finishing a title) now has visible feedback and Mark as Unwatched clears it. It reads the engine's own watched bookkeeping for the owner profile and each overlay profile's private history for its own, so every profile sees only its own marks and an overlay profile never touches the account library. Other rails and the catalog grids are unchanged. Fixes #111. Apple TV.
- **Back now dismisses the Skip Intro pill instead of exiting the player (build 168).** With the Skip Intro, Skip Recap, or Skip Credits pill showing, pressing Back exited the whole player to stream selection, because the Back handler never checked whether a pill was up (only Select did). Back now dismisses a visible pill and keeps playing, the same dismiss-not-exit precedent as the Up Next band; a second Back with no pill up exits exactly as before, and seeking back into the intro brings the pill back. Apple TV.

### Fixed (build 167)

- **Dolby Vision from an MKV now actually reaches the screen as true Dolby Vision (build 167).** Build 166's local-HLS delivery was correct in shape but stumbled at the last step on real files: it advertised the video at a codec tier Apple's player rejects for Dolby Vision, so the player refused the stream and dropped to HDR10 on most 4K Dolby Vision files; and on some files the rebuilt header outgrew an internal buffer and shipped invalid. Both are fixed (the codec signaling now uses the tier Apple accepts, and the buffer is large enough that the header is always written correctly), so a Dolby Vision MKV now plays as true Dolby Vision instead of tone-mapping to HDR10. Fully fail-soft as before. Apple TV.
- **The streaming server no longer strands your session Offline after a fast relaunch (build 167).** When the previous instance was still shutting down, the embedded server could quietly move to a nearby port, but the app only ever looked at the original one, so Settings showed Offline and torrents were refused even though the server was healthy. The app now discovers and follows the server's real port and heals a stuck session on its own, and it raises its own open-file limit so a heavy torrent session no longer causes instant "load failed" errors. Apple TV.
- **Lower memory use during playback (build 167).** Apple's player was keeping an unbounded read-ahead buffer of the Dolby Vision stream, a large hidden contributor to the memory pressure that could get the app killed on Apple TV mid-session. It is now capped.

## 0.3.12 - 2026-07-08

The Dolby Vision and reliability release. It rolls up the whole 0.3.11 test line (builds 155 to 166). Headline: Dolby Vision from an MKV now plays as true Dolby Vision through Apple's player, delivered as local HLS, the only delivery Apple TV accepts for Dolby Vision, after the root cause turned out to be the delivery format rather than any header repair. Alongside it: the Apple TV playback stutter is gone, a slow Dolby Vision source now falls back fast instead of making you wait, audio and subtitle languages gained a fallback chain, and the reliability, security, and add-on work from the 0.3.11 betas. In-place update, nothing resets.
### Added

- **Dolby Vision from an MKV now plays as true Dolby Vision through Apple's player, delivered as local HLS (build 166).** Dolby Vision on the Apple TV had been failing for a structural reason no header fix could solve: tvOS and AVFoundation only decode Dolby Vision through HLS, never through a progressive file, and the app was handing Apple's player a progressive fragmented MP4. On real devices that meant the player either refused the stream ("Cannot Open") or accepted it and never produced a picture, then dropped to HDR10 after a wait, which is exactly what testers saw. The app now serves the same rebuilt video to the player as a local Dolby Vision HLS presentation from 127.0.0.1 (the init segment, one-second segments, and a playlist carrying the Dolby Vision codec, supplemental-codec, and PQ range that the file classifies to), which is the only delivery Apple TV accepts for Dolby Vision. It is fully fail-soft: if the local server cannot start, the remux fails, or the player never produces a frame within about ten seconds, it falls back to the built-in player (HDR10) exactly as before, and it can be switched off remotely at once. Dolby Vision still requires Match Dynamic Range ON in tvOS Settings, Video and Audio, Match Content. Apple TV.
- **A slow Dolby Vision source now falls back fast instead of making you wait (build 166).** An earlier build tried to give a still-loading Dolby Vision stream up to a minute before giving up, which just made you wait a full minute for the same HDR10 fallback. The player now steps aside to the built-in player in about ten seconds when Dolby Vision playback is not producing a picture, so opening a stream feels fast again. Apple TV.
- **Audio and subtitle default languages gained a fallback chain, and add-on subtitles are auto-picked by language (build 166).** Each of the Audio language and Subtitle language settings now takes a first choice and a fallback, in any language, so when a title has no track in your first language the player uses your second choice instead of loading nothing. The subtitle fallback applies to both embedded tracks and add-on subtitles, and add-on subtitles are now auto-selected by your language chain (they were not before). A "Match audio to subtitle languages" option drives both from one list. Turkish, Dutch, Polish, and Swedish were also added to the language lists. iPhone, iPad, Mac, and Apple TV.
- **Playback on Apple TV no longer stutters or slows the whole app down over a long session (build 165).** The tvOS player re-decided which engine to mount (libmpv vs Apple's player) inside the SwiftUI view body, which re-evaluates several times a second during playback, and it wrote a diagnostic route line on every pass. On a long 4K session that piled up into hundreds of identical log lines plus real main-thread cost under memory pressure, felt as stutter and general sluggishness (reported on #76 for builds 163 and 164). The engine is now latched once when a stream starts, exactly the fix iPhone, iPad, and Mac already shipped, so the route is computed and logged one time per stream instead of once per render. Apple TV only; the routing decision itself is unchanged.
- **A Dolby Vision MKV that mounted and then failed with "Cannot Open" now plays as true Dolby Vision, or steps aside instantly with the reason recorded.** Apple's player requires an HEVC video's setup data (its parameter sets) to ride in the stream's header, but some rips, typically web-sourced single-layer Dolby Vision files, carry that data only inside the video frames themselves, and the on-device remux silently produced a header with an empty setup record: the movie mounted, Apple's player refused it with "Cannot Open", and only after that failed mount did playback drop to HDR10. The remux now validates the header up front; when the setup data lives in-band it rebuilds the header from the first video frame, so those files play true Dolby Vision now, and when no usable setup data exists at all it fails over to the built-in player immediately (the same fast, clean fallback a wrong-profile file already gets) instead of after the failed mount. The Dolby Vision configuration box on stream-copied Profile 5 and 8 files also has its structural markers normalized to the shape Apple's player validates (repairing the malformed enhancement-layer and level markers a hybrid rip can carry), while the copied video's own Dolby Vision metadata is left exactly as the source wrote it, so the box never disagrees with the untouched bitstream. The exportable diagnostics log now records the produced video header's exact shape on every Dolby Vision play, so one export pins any remaining refusal. Files that play today pass through byte-for-byte untouched. Apple TV, iPhone, iPad, and Mac.
- **The Dolby Vision display-mode request now asks the Apple TV for real Dolby Vision, not HDR10.** Two long-hidden causes are fixed. First, the request itself was wrong: it was built with a mode number from years-old tvOS data, and on current tvOS that number means HDR10 (and the number used for HDR10 means HLG), so even a healthy true-Dolby-Vision session was literally asking the TV for HDR10. The request is now built through Apple's public display-criteria API with a genuine Dolby Vision video descriptor (readback-verified: Dolby Vision reads back as its own mode), with the old integer path kept only as a corrected fallback. Second, the request now fires BEFORE the video is attached, the order Apple's player guidance requires, and it now covers every true-Dolby-Vision route: a native Dolby Vision MP4, MOV, or HLS stream, which previously never asked the TV to switch at all, now switches too. Match Dynamic Range must be on in tvOS Settings, Video and Audio, Match Content. Plain HDR10 and SDR content is unchanged. Apple TV only.
- **Resuming a Dolby Vision title no longer silently downgrades it to HDR10 with plain surround.** True Dolby Vision playback rebuilds the movie on the fly and can only produce it from the beginning for now, but a Continue-Watching resume immediately jumped the player into a position that had not been produced yet: no picture could ever arrive, and after twenty seconds the player silently fell back to the built-in player, HDR10 video and plain multichannel audio instead of Dolby Vision and Atmos, on every second and later watch of the same title. A resumed Dolby Vision title now starts from the beginning with a short on-screen note, your saved resume point is kept safe (progress saves cannot regress it until playback passes it again), and the exportable log records the exact reason any time it still falls back. Resuming inside Dolby Vision playback is planned.
- **The built-in player is honest about Dolby Vision now.** An earlier cut on this line made the built-in (libmpv) player flip the TV into Dolby Vision mode for Dolby Vision files it plays. That badge was not real Dolby Vision: this player decodes and tone-maps the picture, so lighting the panel's Dolby Vision mode over it mislabels the output. The built-in player now requests HDR10 for those files and the player shows a short "Dolby Vision title, HDR10 output" note, so what the TV badges is what you are actually getting. True Dolby Vision plays through Apple's player, which now asks for the right mode (above).
- **The real Dolby Atmos track wins in true Dolby Vision playback.** Within your language, it now prefers the E-AC3 track that actually carries Dolby Atmos (detected from the bitstream itself) ahead of raw channel count, so an eight-channel non-Atmos track can never shadow the six-channel Atmos bed, which is the only shape the Apple TV lights Atmos from. The picked track's Atmos signaling in the produced stream is also verified and logged once per play, so a single diagnostics export can prove the audio side end to end.
- **The silent ways Dolby Vision gets defeated now say so.** If Match Dynamic Range is off on the Apple TV (it is off by default on every Apple TV), the player now shows the exact setting to turn on instead of failing silently. If the Player engine override is set to Always libmpv, a Dolby Vision play now says the override is turning off true Dolby Vision playback. And the engine route, remux mount, and any fallback reason are now always recorded in the exportable diagnostics log, not only in internal builds, so one export pins the cause.
- **A Dolby Vision MKV no longer errors out with "can't play this file."** A debrid link whose web address happened to contain an ".mp4" fragment (a CDN id, a query token) could be misread as an MP4 and sent to AVPlayer, which cannot demux Matroska, so the Dolby Vision MKV failed with "AVPlayer can't play this file (likely Dolby Vision in MKV) ... pick an MP4 source" and dropped to HDR10. The container check now reads only the real file name and query, and a Matroska hint always wins, so those Dolby Vision MKVs use true Dolby Vision playback, where the picture is real Dolby Vision and a Dolby Digital Plus / Atmos track passes straight through to your receiver. An honest note: a Dolby Vision file that must stay on the built-in player (mainly torrents) still shows multichannel surround rather than the Atmos badge; lighting the Atmos badge there needs a player-engine rebuild landing in a later build.
- **Dolby Atmos and surround are no longer dropped when a Dolby Vision file lists a stereo or commentary track first.** A 4K Dolby Vision rip often carries several audio tracks: the real multichannel bed (frequently Dolby Digital Plus with Atmos) alongside a stereo downmix or a director's-commentary track, and some rips order a stereo or commentary track first. The player that carries true Dolby Vision used to map whichever audio track appeared first, so on those files it silently played the stereo or commentary track and you lost Atmos and surround. It now scans every audio track and maps the real one: staying inside the source's original language (so it never swaps in a foreign dub), it prefers the track with the most channels (a commentary or stereo track is one or two channels, the main bed is six or eight), and when two tie it prefers the E-AC3 track, because Dolby Atmos rides inside E-AC3 (Dolby Digital Plus). The same order now also picks the track fed to the on-fly converter for a lossless-only file. So the movie's main surround or Atmos bed plays, in the right language, not a stereo dub. Files that already mapped the right track are unchanged, and a probe log records the exact track and channel count chosen. This is the likeliest reason a Dolby Vision file with a Dolby Digital Plus / Atmos bed was still playing in stereo. Builds on all schemes; needs a real Apple TV plus a receiver to verify end to end.
- **Dolby Vision with lossless audio now plays as true Dolby Vision.** A 4K Dolby Vision file whose only audio is TrueHD or DTS (including DTS-HD MA, the shape of most premium 4K files) used to fall back to HDR10, because the player that carries true Dolby Vision cannot decode those audio formats. It now converts the one audio track on the fly, while the video is stream-copied untouched, into a multichannel format it plays natively, so you get true Dolby Vision video plus full surround sound instead of an HDR10 tone-map. Sources that already carry a compatible track (AC3, E-AC3, AAC, FLAC, ALAC, MP3) still pass through byte-for-byte, and any file the converter cannot handle falls back exactly as before, so nothing that plays today can regress. The converter is built codec-forward: a later cut upgrades its output to Dolby Digital Plus so a receiver lights its Dolby badge. Alongside it, the built-in player now asks the system to open the sound route at your receiver's real channel count (up to 7.1) and logs the negotiated layout, so 5.1 content is far less likely to be quietly downmixed to stereo. Builds on all schemes; needs a real Apple TV plus a receiver to verify end to end.
- **Apple TV can sign in to your VortX account by QR, not only Stremio.** The Apple TV sign-in screen now leads with VortX: it shows a QR code and a short code, you scan it with your phone (or open vortx.tv/approve in a browser) on a device already signed in to VortX, approve, and the TV signs into your VortX account, the one that owns your add-ons, library, and sync. Your account's data key is wrapped to that specific TV with an end-to-end key exchange (X25519 + ECDH), so the relay that carries it never sees your key, and the session the TV receives is useless without it. Connecting a Stremio account (its own QR link, or email and password) is still there, now as a secondary "bring your Stremio library" step. A phone or the web can act as the approving device. Builds on all schemes; the two-device handoff needs a real Apple TV plus a phone or browser to exercise end to end, and the vortx.tv/approve page must be deployed.
- **Cached sources on your own AllDebrid or Premiumize account now resolve natively, the same way TorBox already did.** The app can already ask your TorBox account whether a torrent is instantly cached and, if so, play it as a direct link straight through your account. It now does the same for AllDebrid (its `magnet/instant` check) and Premiumize (its `cache/check`): a torrent your AllDebrid or Premiumize account has cached gets the instant badge, ranks alongside the other cached sources, and plays through your own account without waiting on an add-on to resolve it. Real-Debrid permanently removed its cache-check endpoint upstream in late 2024, so Real-Debrid sources keep resolving through your add-ons as before. No change unless you have an AllDebrid or Premiumize key, and any hiccup in the check falls back to exactly today's behavior (it can only help, never regress). This is also the groundwork the community source pool needs to resolve per-user.
- **Apple TV: Back after continuous play returns to the episode you are now on.** When auto-play carried you from one episode into the next (or into the next season) and you pressed Back/Menu, the Details page still showed the season and episode you originally launched, not where you ended up. It now reads the engine's current resume episode when the player closes, switches to that season if it moved, and focuses that episode row (tvOS auto-scrolls it into view). Built and run-verified on the tvOS 26.5 simulator; the exact play-through-and-back flow needs a signed-in Apple TV to exercise end to end.
- **Reorder your add-ons right in the app.** Add-ons now has a Reorder add-ons screen: drag any add-on up or down to set the order. That order is the priority spine, which add-on's catalogs and sources come first, and it is pushed to your account the instant you finish, so it converges with your other devices and the web dashboard, the same `doc.addonOrder` a dashboard drag writes. The Add-ons list re-sorts live the moment you return (the applied order also seeds the engine's add-on order at the next hydrate, so source priority follows too). iPhone, iPad, and Mac (tvOS ordering stays on the dashboard, since the drag needs the touch/pointer gesture tvOS lacks). Device-verified on macOS: drag, immediate sync push (ok), and live re-sort without relaunch. Also on this screen: a configurable add-on's action chips (Configure, link, hide, Remove) now wrap instead of clipping Remove off the right edge on iPhone.
- **A back-to-top button on Home and Discover.** Once you scroll past the hero, a small circular button appears in the bottom-trailing corner (clear of the tab bar); tapping it scrolls smoothly back to the top and the button fades away. It reuses the same scroll-to-top path as re-tapping the active tab, so both do exactly the same thing. Reduced-motion is respected. Device-verified on macOS. iPhone, iPad, and Mac (tvOS uses focus/Menu to return to the top, so it is not needed there).

### Security

- **Sign-in and recovery now reject a downgraded password-hardening work factor.** The number of hashing rounds used to turn your password into your encryption key was taken verbatim from the (pre-authentication) server response with no floor, so a spoofed or man-in-the-middle server could have returned a tiny value and weakened the protection on your stored key. The app now refuses any value below a safe minimum before deriving the key. No effect on normal sign-in.
- **Add-on status checks no longer probe private or local-network addresses.** The "Online / Slow / Unreachable" reachability ping followed an add-on's URL with no safety check, so a malicious add-on synced from another surface could have used it to poke at devices on your home network. It now runs the same private-address guard as installing an add-on (your own on-device local add-on at 127.0.0.1 is exempt and still shows its real status). Device-verified on macOS.
- **Hardening.** A synced add-on order is now length-capped before it is stored, and the metadata API-key request sites are annotated so a key is never written into an exportable diagnostic log.
- **Groundwork to stop a tampered server from rolling your account back in time.** Your encrypted account backup is now readable in a new version-bound format that ties each saved copy to its version number, so a malicious backup server can't quietly serve an old copy (resurrecting add-ons or profiles you removed) by relabelling it as newer. This ships as read-only for now across the apps and the website so nothing breaks while every device updates; the protection is switched on in a later step. Also fixes a latent bug where the website, if it ever failed to decrypt your backup, could overwrite it with an empty one.

## 0.3.11 - build 155 (pre-release)

A stability and playback pre-release over build 153 that ends the Mac source-list freeze that could force you to quit the app, stops a related Mac crash when opening a title while its sources load, makes Continue Watching and Play from start start on the exact source you expect, lights true Dolby Vision on Apple TV, and fixes iPhone/iPad downloads that failed with a storage or file-creation error. In testing; becomes the 0.3.12 release once verified. In-place update, nothing resets.

### Fixed

- **On Mac, opening a title while its sources are still loading no longer crashes the app.** Once the source list was assembled off the main thread (the freeze fix below), macOS 26 could turn a routine SwiftUI window-toolbar rebuild, which fires when a movie detail refreshes as its sources stream in, into an unhandled system exception that force-quit the whole app. Every app-authored toolbar item on Mac was already suppressed, so this is purely the system's own navigation chrome; the app now installs a guard around the exact system insert calls, so the throw is absorbed instead of crashing. The window toolbar is hidden and unused on Mac, so the guard has no visible effect. Tested on macOS 26.5 with titles that have thousands of sources, including re-ranking, quickly opening and closing titles, and playback. Mac only.
- **The Mac app no longer freezes or force-quits while a title's source list loads.** On a popular title with a thousand-plus sources, the app rebuilt and re-ranked the entire source list on the main thread several times a second as sources streamed in, which could lock the window hard enough that you had to force-quit it from the system. The whole list is now assembled and ranked off the main thread and published once per real change, so the window stays responsive and keyboard navigation keeps working while sources load. This also fixes a rare crash risk where changing a source filter in Settings during that rebuild could race the ranking. iPhone, iPad, Mac, and Apple TV.
- **Play from start replays the source you were watching, never a different one.** Starting a movie over from the beginning used to re-run source selection across every add-on and could jump to a different source; it now restarts the exact same source from 0:00. Watch Now and picking a source yourself are unchanged. iPhone, iPad, and Mac.
- **Continue Watching resumes instantly when you come back soon.** A resume re-minted a fresh debrid link on every play, a short wait before the player appeared. If you resume within about twenty minutes of last playing, the still-valid stored link is used immediately so playback begins at once; older resumes re-mint as before, and a dead link still falls back to a fresh source. iPhone, iPad, Mac, and Apple TV.
- **Downloads on iPhone and iPad no longer fail with a false "not enough storage" or a cannot-create-file error.** A nearly finished download that resumed was checked against its full size instead of the little that still had to be written, so it failed for storage with plenty of space free; and a download that completed while the device was locked could not create its file (a -3000 error). The space check now counts only the remaining bytes and uses the capacity the system actually frees for a user write, and the download folder is prepared to allow a locked-device write before the transfer starts. Large downloads now finish even overnight with the screen locked. iPhone and iPad.
- **Dolby Vision now switches your Apple TV into its Dolby Vision mode, not just HDR10.** Even when a true Dolby Vision stream was playing, the player that carries real Dolby Vision never asked the TV to light its Dolby Vision mode, so the TV stayed in HDR10. It now requests Dolby Vision for those streams and returns to your default mode afterward. Match Dynamic Range must be on in tvOS Settings, Video and Audio, Match Content. On Mac, Dolby Vision plays as system HDR, which is the ceiling there (macOS has no Dolby Vision display switch). Apple TV.
- **Removing an add-on now also removes its sources right away.** A deleted add-on disappeared from your add-ons list, but the sources it had already loaded kept showing in open source lists until the next stream load. Deleting an add-on now clears its sources from every source list immediately too, on top of hiding it from the list. iPhone, iPad, Mac, and Apple TV.
- **Community sources render inline only, sortable with your other sources.** The duplicate pinned block above the source list was removed on every platform; the community group now flows through the ranked list like any add-on and sorts with your chosen order. iPhone, iPad, Mac, and Apple TV.

## 0.3.11 - build 153

A follow-up to 0.3.10 that ends the Apple TV playback lag and audio crackle that built up minutes into a stream, fixes a Dolby Vision crash a few minutes into a movie, stops trailers from cutting out partway through, moves the community sources back inside the source list on Apple TV where they belong, and makes the Apple TV login field work with the Continuity keyboard. In-place update, nothing resets.

### Fixed

- **The Add-ons screen no longer bogs the app down, especially on Mac.** Opening Add-ons with a full account's worth of add-ons could balloon memory toward a gigabyte and make the whole app crawl, especially on Mac, because every add-on logo was decoded at its full source resolution before being shrunk to the small icon shown. Each logo is now decoded at the size it is actually displayed at, so the screen stays light and responsive no matter how many add-ons you have. iPhone, iPad, Mac, and Apple TV.
- **On Apple TV you can scroll down through your whole installed add-ons list.** Focus used to stop at the "Re-check status" button and never reach the add-ons beneath it, because that button sat pinned to the far right, off the downward path of the left-aligned rows. It is repositioned on Apple TV so pressing Down steps into the list and continues through every add-on. Apple TV.
- **Removing an add-on always takes effect now.** An add-on that was visible in your list but had arrived from a sync (without the underlying engine record) made the Remove button do nothing at all. Remove now records the removal first and hides the add-on immediately in that case too, still without touching your Stremio account. iPhone, iPad, Mac, and Apple TV.
- **Dolby Vision engages on Apple TV instead of always falling back to HDR10.** A Dolby Vision file from debrid needs several seconds to open and start its on-device remux, but Apple TV gave up after only five seconds and dropped to HDR10 before the Dolby Vision conversion had even begun; the longer wait that iPhone, iPad, and Mac already used was never carried over to Apple TV. Apple TV now waits long enough, so Dolby Vision titles, including the dual-layer Profile 7 files most 4K Blu-ray rips use, actually get to play as Dolby Vision. A genuinely dead source still falls back cleanly. Apple TV.
- **Foreign-dialogue (forced) subtitles turn on by themselves again.** When a film is in your audio language but has a few lines in another language, the small track that translates only those lines now appears automatically. It had only ever been matched by the literal word "forced" in the track's name, which real forced tracks almost never carry; the app now reads the track's actual forced flag, so it works on debrid and streamed sources too. iPhone, iPad, Mac, and Apple TV.
- **Exporting the diagnostic log now clears it afterward, so your next export is fresh.** On Mac the log is copied to Downloads and the live log is reset; on Apple TV and iPhone it resets once the download completes. iPhone, iPad, Mac, and Apple TV.
- **A torrent and a debrid file downloading at the same time no longer cross wires.** The two use separate download engines that both number their tasks starting from 1, and the app tracked all of them in one table keyed by that number, so two simultaneous downloads that happened to share a number could mis-report each other's progress and move a finished file to the wrong download's destination. Each engine's tasks are now tracked in their own namespace, so concurrent downloads stay correctly separated. iPhone, iPad, Mac, and Apple TV.
- **A broad reliability and security hardening pass.** Dozens of smaller fixes from a full check of the code: the source list can no longer hang if the engine renames an internal status; a Dolby Vision file that cannot be remuxed now falls back to the built-in player immediately instead of waiting for Apple's player to time out; the poster image cache no longer captures unrelated requests like sync and ratings; a deleted add-on or profile can no longer be resurrected by an out-of-date sync from another device, and a device whose clock has drifted backward can still save its changes; a rapid double-tap of Next no longer starts two overlapping episode loads; several player, trailer, and server resources are released more reliably; and API keys and tokens are kept out of request URLs. Under the hood, across all four apps.
- **Continue Watching resume no longer gets stuck loading when its saved source has expired.** Resuming a title, especially the next episode, plays the exact source you last used, but a debrid link expires after a while. When that stale link failed to open, the player treated it like a source you had hand-picked and stopped instead of moving on, so it could sit loading for a minute or two until you backed out. A resume now still tries your exact source first, and if that stored link has expired it reloads and re-selects the SAME source with a fresh link, so you stay on the source you chose; only if that source is genuinely gone does it move to another. Playback starts instead of hanging. iPhone, iPad, Mac, and Apple TV.
- **The next episode prewarms again on titles that don't report a length.** While you watch an episode, the app quietly prefetches and pre-heats the next one so pressing Next starts it almost instantly. That only kicked in once you passed the halfway point, which is measured from the title's length, but many 4K remuxes from debrid never report a length, so the prewarm never started for them and the next episode cold-started. It now also begins prewarming after a couple of minutes of playback when no length is known, so the next episode is ready to go. iPhone, iPad, Mac, and Apple TV.
- **Dolby Vision plays from MKVs that carry the Dolby Vision signal inside the video stream.** Some Dolby Vision .mkv files describe their DV in the video bitstream itself rather than in a separate container tag, so the app read the container tag, saw "no Dolby Vision here", and fell back to HDR10 even though other players show these as Dolby Vision. It now also reads the DV signal from the video stream (with no rewind, so it still works over a debrid link), so these files play as true Dolby Vision; files that genuinely are not DV still fall back to HDR10 cleanly. Turn on "Dolby Vision for MKV (Beta)" in Settings. iPhone, iPad, Mac, and Apple TV.
- **Community scrub-preview thumbnails stop failing to upload on every watch.** A preview sheet needs at least two frames to build, but the app tried to send one the instant the very first frame was captured, which could never build a sheet and was dropped with a misleading "compose failure" every session. It now waits until it has at least two frames, so previews are shared as intended. iPhone, iPad, Mac, and Apple TV.
- **The source list is smoother while sources are still loading on iPhone, iPad, and Mac.** As sources streamed in, the app re-sorted the whole list on every update, and the iPhone/iPad/Mac detail screen ran that sort several times per refresh, so a long list could stutter. The sorted list is now reused until something that actually affects the order changes, matching the Apple TV fix from earlier in this release. iPhone, iPad, and Mac.
- **On Apple TV, the audio and subtitle track you pick is check-marked instantly.** The check mark used to wait for the player to confirm the switch, so it lagged a beat behind your tap. It now moves the moment you choose a track, then reconciles with the player. Apple TV.
- **More small reliability fixes.** A sparse library entry no longer drops your whole Continue Watching list to empty; a cached single-file debrid torrent whose provider omitted filenames now resolves instead of failing; a 576p source is labelled and ranked as 576p instead of 540p; the Apple TV player re-arms its start watchdog after falling back to the built-in player so a stalled re-open can still recover; artwork from Fanart no longer stays blank for the whole session after one failed fetch; a series' episode list rebuilds when its episodes stream in after the page opens; and a garbage stream duration can no longer crash progress saving. iPhone, iPad, Mac, and Apple TV.
- **Continue Watching resumes without a long pause or needing you to reopen the title.** 0.3.11 stopped the app from re-sending detail data that had not changed, to cut redundant work, but a progress update no longer counted as a change worth acting on, so a resume could sit for about ten seconds, or need you to leave and reopen the title, before it played. Your progress, resume point, and the episode you are on now always count as a change, so Continue Watching resumes right away again. iPhone, iPad, Mac, and Apple TV.
- **The Streaming Services row no longer shows a service twice or drops one.** Apple TV+ could appear two times while another service went missing, because a handful of services are listed under two different provider IDs upstream and the row counted them as separate before trimming to a fixed number of tiles. Those duplicates are now merged to a single tile before the row is built, so each service appears once and the row stays complete. iPhone, iPad, Mac, and Apple TV.
- **Dolby Vision keeps playing through a slow debrid stretch instead of stopping early.** A Dolby Vision remux that had already started and shown its first frame could stop partway through when the debrid server delivered a slow chunk, because a brief read stall was treated as the end of the file. A stalled read is now retried a few times before giving up (the reconnect logic re-establishes the connection the same way the built-in player tolerates), so the movie plays through; a genuinely dead link still ends cleanly and falls back to the built-in player. iPhone, iPad, Mac, and Apple TV.
- **More reliable playback and sign-in under the hood.** A set of robustness fixes from a full fault sweep across all three apps: on iPhone and iPad an HLS stream that fails on Apple's player now falls back to the built-in player the same way it already did on Apple TV and Mac; a rare crash when the built-in player was torn down at the wrong moment is closed; a sign-in and profile-switch race is closed; and embedded subtitle styling that contains commas now parses correctly. iPhone, iPad, Mac, and Apple TV.
- **The ambient hero trailer no longer keeps playing behind the player.** Since the hero clip became the real full trailer in 0.3.9, starting playback left that muted looping 1080p clip decoding and re-downloading underneath the whole movie, because the browse screen (and its clip) stays alive under the fullscreen player. That caused constant micro stutter, audio crackle, a brief speed-up after pause and unpause, and doubled bandwidth on every stream started while a hero clip was up. The clip now stops the moment the player opens and comes back fresh when playback closes. Reported and fixed by @jbecker-it. Apple TV, iPhone, iPad, and Mac.
- **Streamed remuxes no longer build up frame drops and distorted audio minutes into playback.** Since 0.3.9, starting a stream whose file carries embedded text subtitles (remuxes, mostly) kicked off a background job that re-downloaded and demuxed the entire file alongside the player to share those subtitles with the community pool; on a 20+ GB remux that second full-rate stream starved playback, restarting or switching episodes stacked another copy, and it only ran smooth again once a copy finished during a long pause. Embedded subtitles are now shared from downloaded files only, where reading them is a quick local pass; streamed plays skip the job entirely, and nothing else about community subtitles changes. Reported and fixed by @jbecker-it. Apple TV, iPhone, iPad, and Mac.
- **Dolby Vision no longer crashes the app a few minutes into a movie.** True Dolby Vision playback could run for a few minutes and then crash the whole app. The on-device buffer that feeds Apple's player was reading past the end of its own memory once it began dropping already-watched data to stay small (which is why it only happened after a few minutes, never at the very start). It now reads from the correct place and reclaims that memory properly, so a Dolby Vision movie plays straight through. iPhone, iPad, Mac, and Apple TV.
- **Dolby Vision for MKV actually plays now.** Turning on "Dolby Vision for MKV (Beta)" in Settings and playing a Dolby Vision .mkv from debrid now plays it as true Dolby Vision through Apple's player, instead of silently falling back to HDR10. Several things were fixed end to end: the source now opens reliably on a slow debrid link, the on-device remux produces a valid Dolby Vision stream that Apple's player accepts, and the player now waits long enough for that remux to start (a Dolby Vision remux takes a little longer to show its first frame over debrid, and it was previously being dropped to the built-in player too early). The setting is also now per-device, so switching it on actually sticks instead of being reverted by sync. When a specific file genuinely cannot be remuxed it still falls back to HDR10 cleanly. iPhone, iPad, Mac, and Apple TV.
- **Trailers are steadier on Apple TV and no longer add to the memory pressure that can knock out the streaming server.** A trailer is a short clip, but a trailer played through the fallback resolver was being given the same large network read-ahead buffer as a full 4K movie. On Apple TV that extra buffer stacks toward the memory ceiling that can jetsam the whole app (which shows up as the streaming server going offline), after which the next thing you open can fail to load until you reopen the app. Trailers now use a small read-ahead like the on-device path already did, so they never contribute to that pressure. Trailers themselves have always resolved and played independently of the streaming server, on every build including the no-server Lite one.
- **Timeline scrub-preview thumbnails upload reliably for long movies and full series.** A long watch produced a preview sprite-sheet larger than the 3 MB upload limit, so it was silently dropped before it was ever sent and the server never stored it (short clips were unaffected, which is why the problem was easy to miss). The sheet is now unconditionally size-bounded: it decimates evenly across the whole duration and, if a dense sheet is still too large, re-decimates to fewer tiles until it fits, so a legitimate long capture is never dropped for size. The per-sheet tile budget was also lowered so the common case fits on the first try, and every previously-invisible drop (a compose or encode failure) is now logged. iPhone, iPad, Mac, and Apple TV.
- **Trailers no longer cut out partway through.** A trailer plays its picture and sound as two separate streams pulled from YouTube in small pieces, and a single hiccup on one of those pieces used to end that stream early, so the video or the audio would stop halfway while the other kept playing. Each piece is now retried a few times before giving up, so trailers play through to the end. Apple TV, and everywhere trailers play.
- **On Apple TV, community sources are back inside the source list.** With community sources turned on, they were appearing pinned above the Watch button before you opened the source list, instead of nested inside "All sources" with your other add-ons. They now sit in the source list where the rest of the sources are, matching iPhone, iPad, and Mac.
- **The Apple TV login field works with the Continuity keyboard.** The email and password fields on the Apple TV sign-in screen were asking the system for saved-password autofill, which stalled the Continuity keyboard handshake, so an iPhone or Mac would be detected but never actually type into the field. That autofill request is gone, so the Continuity keyboard connects and types. You can still sign in by QR code or link, which remains the easiest path.
- **The Collections hub no longer blanks on one screen when you turn it off on the other.** The Collections hub on Home and on Discover shared a single set of data, so turning it off on one screen also cleared it on the other until a refresh. Turning it off on one screen now leaves the other untouched.
- **Downloads recover from a transient "couldn't save" error on iPhone and iPad.** When the system's background download service briefly failed to create a download's file (an error that could appear even with plenty of free space), the download failed outright. It is now retried once automatically before showing an error, so a passing glitch no longer loses the download.

## 0.3.10 - build 151

A hotfix over 0.3.9 that ends the "tried several sources, none worked" flash on a source that was actually still loading, restores instant playback, makes trailers actually play (video and audio, straight from your device), plays dual-layer Dolby Vision as true DV, clears finished titles out of Continue Watching, gives the Streaming Services row full brand-colored tiles, sharpens the community source list, and hardens account sync. In-place update, nothing resets.

### Fixed

- **"Tried several sources, none worked" no longer flashes over a source that is still loading.** A start timer meant to give up on a truly dead source was firing the instant it was replaced instead of after its full wait, so opening a title could race through every source in a fraction of a second and show "tried several sources" even though the source you picked was seconds from playing (and it then played anyway). The timer now only acts when it genuinely times out, so a source that needs a few seconds to warm up is given those seconds and plays cleanly, with no false failure. iPhone, iPad, Mac, and Apple TV.
- **Playback starts instantly again.** A change in a late 0.3.8 beta began resolving every source through your debrid account before handing it to the player, so a tap could load for up to half a minute and show "source failed" before it played (and it hit TorBox and Real-Debrid alike, even a source you picked yourself). Playback now starts right away: a confirmed-cached pick still resolves to the fast direct link, but any other pick plays its own link immediately instead of waiting out the resolve, and a not-ready TorBox source now gives up in a couple of seconds like Real-Debrid already did. Separately, when a source is routed to Apple's player and mounts but never produces a frame, it now falls back to the built-in player on the same source in about five seconds instead of stalling and hopping to a lower-quality one; HLS and genuinely-playing Dolby Vision streams are never demoted, so your quality selector and true DV are preserved. Mirrored on iPhone, iPad, Mac, and Apple TV.
- **Trailers play, from your own device.** A trailer now resolves and plays straight from your device through YouTube at up to 1080p, playing the separate video and audio streams together (modern YouTube no longer serves a trailer as one combined file, which is why many used to show "this source didn't load"). A trailer that genuinely cannot be found shows "Trailer unavailable" instead of quietly starting the movie. The muted ambient trailer behind the hero uses the same path. Movies and series, on iPhone, iPad, Mac, and Apple TV.
- **Streaming Services logos are legible for every provider.** Each brand logo now fills its pill instead of sitting as a tiny mark on a big plate, so marks like Apple TV+ and Paramount+ read clearly. A provider with no available logo shows its full name (for example "Hulu", "Peacock", or "BBC iPlayer"), wrapping to two lines, and never a single-letter initial or a blank box. On iPhone, iPad, Mac, and Apple TV.
- **Landscape catalog art loads reliably on Apple TV.** The wide 16:9 catalog cards and the living hero backdrop now use the same dedicated image cache and off-main decoding as the portrait posters, so they no longer come back blank or stutter.
- **Poster Style works on Apple TV.** The poster width, corner radius, and hide-labels controls added on iPhone, iPad, and Mac now appear on Apple TV and actually change the grid, and the portrait/landscape choice no longer overlaps cards in the category grid.
- **Hub section headers are translated.** "Streaming Services", "Browse by Genre", and the related Discover headers now show in your language instead of English.
- **Continue Watching clears finished titles.** A movie you watched to the end, marked as watched, or finished on another device no longer lingers in the row. A series you are partway through still shows so you can pick up the next episode.
- **Community sources show up.** The toggle used to check the wrong sign-in, so community-corroborated sources never loaded. Sign in to VortX, turn on community sources in Settings, and they now appear in the source list alongside your own, on iPhone, iPad, Mac, and Apple TV.
- **Account sync no longer drops a simultaneous change.** When two devices saved at the same moment one change could be silently lost; the app now detects the conflict, re-merges onto the latest version, and retries. Your add-on order also stays consistent across your devices and the web dashboard.
- **Posters load reliably and the app is snappier on open.** Catalog and hero artwork used to be fetched through a tiny shared image cache with no limit on how many loaded at once, so on a full Home or Discover page many posters came back blank and decoding them on the main thread made the whole app lag on open (on iPhone, iPad, and the M-series Mac). Artwork now uses a dedicated large on-disk image cache, loads a handful at a time in the background, and decodes off the main thread, so posters stay filled and scrolling stays smooth. A blank card also retries once instead of latching the film placeholder. Toggling the Collections hub on Home or Discover on or off no longer starves the rows below it into losing their art. Home-screen catalog rows are also now rebuilt once per burst of engine updates instead of on every update, cutting main-thread work on launch.
- **The source you pick is the source that plays, including on resume.** The exact source you choose is now played by re-resolving that same debrid file directly, not by re-running the cross-source auto-pick, so picking up a title from Continue Watching replays the source you were watching instead of hunting for a new one and flashing a "tried several sources / this source did not load" cascade on a source that plays fine. When a pick is still starting, the player retries that exact source in place with extra first-buffer grace (and extends further while bytes are still arriving), so a specific 4K, HDR, or 1080p source no longer silently drops to a cached 480p or gets given up on mid-fill, and only surfaces a clear "choose another source" message if it genuinely fails. Where an automatic hop off a truly dead source is still needed it is capped so it never lands more than one resolution tier below a cached higher-quality option, preferring cached sources first, and the "tried several sources" overlay no longer flashes while a hop or a resolve is still in flight. Mirrored on iPhone, iPad, Mac, and Apple TV.
- **Scrub-preview thumbnails build and share from Mac and iPhone playback again, including 4K, HDR, and Dolby Vision.** On the built-in libmpv engine (the default for most 4K/HDR/DV playback on Mac and iPhone) the frame-capture callback ran on a background thread while the code that collects and shares those frames runs on the main thread, so a device could generate previews locally yet never contribute them to the shared pool. The capture now always hands off on the main thread on every engine and platform. A separate near-black-frame filter that could misread a wide-gamut or 10-bit frame and silently discard every capture is now format-aware, and both it and the hand-off are traceable in the logs, so timeline previews come together from all your devices.

### Changed

- **Streaming Services tiles in each service's own colours.** Each tile is now filled edge to edge with the service's own brand color, with its bundled logo centered on top, instead of the logo sitting on a uniform near-white card. Netflix is a white tile with its red wordmark, Disney+, Prime Video, and Paramount+ are blue, Apple TV+, Starz, MUBI, and AMC+ are black, Hulu is black with its green logo, Crunchyroll is orange, Max is blue-into-purple, and more; the logo is rendered white on the dark and saturated tiles and kept its own color on the light ones. A service without a curated brand color keeps its logo or full name on a neutral tile. On iPhone, iPad, Mac, and Apple TV.
- **Trailer clips use no server storage.** Trailers and the ambient hero clip resolve on demand from your own device, so nothing is pre-cut or stored on VortX's side.

## 0.3.9 - build 150

Build 149 adds offline HLS downloads on iPhone and iPad (adaptive .m3u8 sources now download properly as a system-managed bundle and play back offline, instead of failing), a fleet of reliability fixes from an adversarial code-review sweep of the 147 changes (a catalog category that could get stuck on an endless spinner when you switched between pills; a hub tile that could open twice on a slow connection; a hub detail whose action buttons could disagree with its body), and a hardened Discover edge cache that no longer freezes a missing rating from a transient upstream hiccup and no longer stampedes the shared key when a popular row goes stale.


A big, cross-cutting release: your language everywhere (over 100 languages, and titles, posters, and logos localized across every catalog), a Discover you can shape to your region and taste, a cleaner and more cinematic look on iPhone, iPad, and Mac, community subtitles with an "also available in" language row, Dolby Vision from MKV files, TorBox usenet and search, install add-ons by scanning a QR code, and plenty of player and detail-page polish. In-place update, nothing resets.

### Added

- **Over 100 languages.** The interface now speaks more than 100 languages (up from 64), with an in-app language picker and right-to-left layout for Arabic, Hebrew, Persian, and Urdu. Choose a specific language in Settings or follow your device automatically.
- **Titles, posters, and logos in your language.** Metadata now localizes across every catalog: a title's name, poster, and logo show in your language when the source has them, drawn from VortX's own localized-metadata service so it works without your own key.
- **A Discover you can shape.** New personalization controls put your region and taste first: order catalogs by your region, turn individual Discover categories on or off, and localize the rows to your language. Set it all in Settings.
- **Community subtitles, fast and in sync.** Subtitles now load quickly from a shared community pool and stay in sync, and every title shows an "also available in" row of the other languages a subtitle exists in, so you can tell at a glance what a title offers.
- **A working subtitle-sync control.** Nudge subtitles earlier or later in the player when a track runs ahead of or behind the audio, and the offset sticks for that title.
- **Dolby Vision from MKV files, including dual-layer Profile 7.** A Dolby Vision MKV now plays with true DV passthrough on a DV-capable display, alongside the MP4, MOV, and HLS containers that already did. Dual-layer Profile 7 files (the format most 4K Blu-ray rips use) are converted to Profile 8.1 on the fly so they play as true Dolby Vision instead of tone-mapping to HDR10. Turn it on in Settings, Playback; it still falls back to HDR10 automatically when a file genuinely cannot take that path.
- **TorBox usenet and search.** TorBox now resolves usenet (NZB) sources and runs its built-in search, so a TorBox key surfaces more cached and searchable results, not just torrents.
- **A debrid cache indicator.** A source that is already cached on your debrid account shows a clear "cached" marker in the list and ranks higher, so instant-playing sources are obvious at a glance.
- **Install add-ons by QR code.** Scan a QR code with your phone to install an add-on to your account, no typing on the TV. It syncs to your other devices like any other add-on.
- **Pick a trailer's language.** Choose which language a title's trailer prefers, so the in-hero and detail-page trailer matches how you watch.
- **Resume timestamps.** Continue Watching and the detail page now show where you left off as a timestamp, so you can see how far in you are before you resume.
- **Poster Style settings, with a live preview.** Settings -> Appearance -> Poster Style lets you set poster card width (Compact through Large, Balanced is the default), corner radius (Sharp through Pill, Rounded is the default), landscape 16:9 art, and hiding the title labels, with a sample poster that updates as you change each option. Defaults match today's look, so nothing changes unless you opt in. iPhone, iPad, and Mac.
- **Cast & Crew is now a tap-to-expand section on the title page.** It stays collapsed by default so the page reads cleaner, and expands smoothly to show the cast, director, and writer when you tap it. iPhone, iPad, and Mac.
- **Hide poster labels from Settings -> Appearance.** The toggle used to live only inside Poster Style; it is now surfaced in the main Appearance section too, and it applies consistently across every poster row (Discover, Home, Continue Watching, and More Like This). iPhone, iPad, and Mac.
- **Combine Discover and Search into one tab.** A new Settings -> Appearance toggle (off by default) folds Search into Discover, with a search field above the browse, so the tab bar is less crowded on phones. Turn it off any time to get the separate Search tab back. iPhone, iPad, and Mac.
- **A buffered-ahead indicator on the player scrubber.** A light grey track now sits behind the playhead showing how far playback has loaded ahead, just like YouTube. It works on every device and both playback engines, and stays out of the way of the seek-bar styles, chapter ticks, and skip markers. Apple TV, iPhone, iPad, and Mac.

### Changed

- **A cleaner, more cinematic look across the app.** Title pages now lead with full-bleed artwork that fades smoothly into the background, a circular back and more button over the art, a big high-contrast Play button, and a more spacious layout. The home billboard gets a rounded "View Details" pill, pager dots, and the same smooth artwork fade, and Continue Watching cards get a tidier progress bar. iPhone, iPad, and Mac.
- **Mac now uses the full width of the window.** A larger hero, a roomier reading column for the synopsis and cast, and the wordmark tucked clear of the window controls, so the Mac app reads as a desktop layout rather than a stretched phone.
- **Tap the active tab again to jump back to the top.** On Apple TV and on iPhone, iPad, and Mac, selecting the tab you are already on scrolls that screen back to the top.
- **The muted trailer behind the hero is now the real full trailer.** On Home and title pages, the quiet looping clip that plays behind the artwork now uses the same full trailer as the Trailer button (the app's native trailer resolver), instead of a separate short billboard snippet. It plays muted and loops, and when a title has no trailer the still artwork stays exactly as before. Apple TV, iPhone, iPad, and Mac.

### Fixed

- **The "More Like This" row on a title page now follows your poster style.** It was locked to portrait posters even when you had chosen landscape 16:9 art; it now matches the orientation, size, and label settings of every other poster row. iPhone, iPad, and Mac.
- **Add-ons page no longer clips at the edges or stacks an add-on's name one letter per line.** On a narrow phone the action buttons were squeezing the name and details into a sliver; each add-on now lays its icon and text across the full width, with the action buttons on their own row beneath.
- **Continue Watching resumes faster and more reliably, straight from your debrid account,** so picking up where you left off no longer stalls or asks you to choose a source again when the saved link has expired.
- **Apple TV focus fixes,** so moving through Home, Discover, and the Collections hub steps row by row in order; pressing down from the first hub row no longer skips the Streaming Services row.
- **Hardened how VortX fetches remote resources** so a malicious add-on or link cannot make the app reach an unintended internal address (SSRF protection).
- **Trending, genre, and streaming-service tiles now open to a full title page on iPhone, iPad, and Mac.** Tapping one of these hub tiles now resolves it to the same title the rest of the app uses, so the artwork, ratings, cast, and a working Play button all appear, the way they already did on Apple TV.
- **Catalogs keep showing posters and art even when a source is busy.** The catalog service now serves the last good response while it refreshes in the background, and keeps serving it if the upstream is rate-limited or down, so rows no longer go blank or stick on "Nothing here yet".
- **The synopsis no longer appears twice on a title page.** The full description below the action row now shows only when it is meaningfully longer than the excerpt already shown on the hero.
- **Apple TV now shows full language names in the "also available in" row** (English, Français, and so on) instead of two-letter codes, matching iPhone, iPad, and Mac.
- **More reliable downloads.** The Downloads folder is now created and verified before a file is saved, closing one cause of a "couldn't save this download" error. Thanks to a community member for contributing the fix.
- **Pause and Cancel keep working on a download after you quit and reopen the app.** A download that kept running in the background survived the app being killed, but the reopened app had lost its handle on it, so Pause and Cancel did nothing. On launch VortX now reconnects to those still-running transfers (both regular file downloads and offline HLS), so their controls act on the real download again; a download that could not be reconnected is left paused and resumable rather than stranded, and never deleted. iPhone and iPad.
- **Downloads now fail clearly on sources that can't be saved as a file.** A source that streams in segments (HLS) or resolves through a web page (some add-ons, for example ok.ru) no longer produces a broken few-KB file or an opaque error; it now reports plainly that it can't be saved for offline. True offline HLS download is planned. Thanks to the same community member for flagging it.
- **Scrub-preview thumbnails now generate correctly on Mac** during 4K and Dolby Vision playback.
- **Scrub-preview thumbnails now build and share from every title,** including plays started from Streaming Services, Trending, and genre collection tiles, and short watches now count toward the shared previews instead of being discarded.
- **Trailers play directly from your device at up to 1080p.** The app now resolves a title's trailer on the spot from your own connection and plays it straight, instead of routing through a server, so trailers start faster and look sharper; the ambient trailer behind the hero uses the same path, and a server fallback keeps trailers working if the direct resolve cannot.
- **Cached sources reach a playable one much faster.** RealDebrid retired the check that let VortX confirm a source was cached on your account, so a source could look cached (from the add-on's own label) yet not be ready; tapping it used to wait out a long timeout. The player now detects that within a couple of seconds and moves on, so a run of not-actually-cached sources no longer stalls you before one plays. Watch Now goes further: it now resolves the top few cached sources at once and plays the first one that is genuinely ready on your account, so instead of trying dead sources one at a time you land on a working cached source in a couple of seconds. Choosing a specific source yourself still resolves exactly that one. Apple TV, iPhone, iPad, and Mac.
- **What's New now has a page on Apple TV too,** under Settings, rendering the full changelog, matching iPhone, iPad, and Mac.

## 0.3.8 Beta 16 - 2026-06-30 (pre-release)

A fix-focused build over Beta 15 (build 138). The Mac crash is fully closed, brand-new releases show their sources from the hub, scrub previews capture on every kind of stream, downloads survive an app relaunch, and a batch of Apple TV playback fixes are in. In-place update, nothing resets. Please install it and report anything off, especially the Apple TV playback notes on real hardware.

### Fixed

- **Mac no longer crashes when you open Downloads, a title, a browse grid, or sign in.** Beta 15 fixed the search bar; this closes every remaining screen that built a window toolbar, so the Mac app is stable as you move through it.
- **Brand-new releases now show their sources from the Collections hub.** A title too new to be in the metadata catalog still loads its artwork and its streams from its IMDb id, instead of opening to an empty page with no sources.
- **Scrub-preview thumbnails capture on debrid and other direct streams.** They keyed off a length signal that some direct files never send, so those titles captured nothing; previews now start from the title's runtime and refine once playback reports the real length, on Apple TV, iPhone, iPad, and Mac.
- **A finished download saves even if the app was relaunched while it ran.** A background download that completed after the app restarted could not find where to save and failed; it now recovers the destination, so the file lands in your library.
- **Apple TV plays Dolby Vision through the right engine, keeps audio at 48 kHz, and restores the full streaming read-ahead buffer,** so large 4K files buffer well ahead again instead of stalling early.

### Changed

- **Downloads is one pill inside Library.** It is no longer a separate catalog and no longer sits on Home, Discover, or the top of Library, just a single pill in Library that opens your downloads.
- **Mac browsing has a visible search field and a Back button.** Search is easy to find, and Back, or the Escape key, returns you from any screen.
- **Catalog cards and hub pills share one size** so rows line up cleanly.

## 0.3.8 Beta 15 - 2026-06-29 (pre-release)

A big one: a Collections hub (Discover cards, Streaming Services with their logos, and Genres) on Home and Discover with a tap-to-browse grid, native debrid playback that plays cached torrents instantly, budget and box office on movies, spoiler-blurred unwatched episodes, an in-player AirPlay button, a download queue, upcoming-movie release dates, and the Apple TV 47-second crash plus the Mac crash fixes from your reports. In-place update, nothing resets. Please install it and report anything off, especially the Apple TV stability and the new hub on real hardware. Thanks to OrigamiSpace, whose open SkipDB and in-player editor several of these features build on.

### Fixed

- **Apple TV no longer crashes about 47 seconds into playback when the streaming cache is on.** The on-disk cache budget was being held as an in-memory buffer and pushed the Apple TV past its memory limit; it is now capped to a device-safe amount of RAM, so the cache can be on without the crash.
- **Mac no longer crashes from the search bar.** The macOS search field lived in the window toolbar, which could throw under rapid UI updates; macOS now uses an inline search field instead.
- **Title logos show for titles from any catalog.** A show or movie coming from a TMDB (or other non-IMDb) catalog now resolves its logo via the title's IMDb id, on the detail page and the Home hero, not only IMDb-catalog titles.
- **A series detail page no longer crops the hero image.** Series that only ship a portrait poster now fit the hero band instead of cropping with black bars, on Apple TV, iPhone, iPad, and Mac.
- **A finished download no longer fails with "cannot create file"** (the downloads folder is created before the file is saved).
- **Mac: arrow keys move focus on Home,** and the Home hero no longer flickers through titles when focus changes.
- **Video upscaling is now per-device** (standard on Apple TV, scaled on Mac if you choose) and no longer syncs over.
- **The streaming cache is Off by default** (the picker used to show 2 GB while it was actually off).

### Added

- **Scrub-preview thumbnails now generate on every player engine.** They previously did not capture when a title played through the AVPlayer engine (Dolby Vision and HLS on Auto), so those titles produced no previews; they are captured and contributed now, on Apple TV, iPhone, iPad, and Mac.
- **A Download button beside Quality** on the detail page (movies and episodes) downloads the auto-selected quality, with Download, Downloading, and Downloaded states and a Library badge that shows active downloads, on iPhone, iPad, and Mac.
- **Apple TV: an in-player skip-segment editor.** Mark and submit intro, recap, outro, and preview times right from the Apple TV player; submissions go to VortX's open skip database and the community SkipDB. Thanks to OrigamiSpace, whose iPhone and Mac editor this is the Apple TV version of.
- **Apple TV: offline downloads.** Download movies and episodes on Apple TV, with a note that the system can reclaim the space when storage runs low.
- **A Collections hub on Home and Discover.** A new band high on the screen with three rows: Discover cards (Trending, Popular, Latest, Upcoming), Streaming Services shown with their logos (Netflix, Disney+, Prime, and the services available in your region, including anime, K-drama, and regional ones), and Genres. Tap any tile to browse its catalogs, Movies, Shows, New Movies, New Shows, Top This Week, Month, and Year, and Trending, and every title plays through VortX as usual. You can reorder the streaming services, turn the hub on or off for Home and Discover separately, and choose how often it refreshes. Needs a TMDB key (Settings, Metadata). It replaces the older grouped streaming and genre rails. On Apple TV, iPhone, iPad, and Mac.
- **Budget and box office on a movie's page.** A movie now shows its budget, box office, and profit under the ratings. Movies only, needs a TMDB key, and you can hide it in Settings. On Apple TV, iPhone, iPad, and Mac.
- **Spoiler-safe episodes.** Episode thumbnails you have not watched yet are blurred so a future episode's art does not spoil you. Watched episodes stay clear; turn it off in Settings. On Apple TV, iPhone, iPad, and Mac.
- **AirPlay from the player.** iPhone and iPad now show an AirPlay button in the player overlay, so you can start AirPlay without leaving the app.
- **Download queue.** Downloads now run a few at a time and the rest wait in line, starting automatically as each one finishes, so queueing a season no longer hammers your connection all at once.
- **Player haptics on iPhone and iPad** for play/pause, accepting a skip, and copying a link.
- **Cached debrid torrents play instantly.** Add your Real-Debrid, TorBox, AllDebrid, or Premiumize key under Settings, Debrid, and a cached torrent now plays straight from your debrid account instead of starting the torrent, with more than one service checked at once.

## 0.3.8 Beta 14 - 2026-06-29 (pre-release)

The big one: the Apple TV crash/hang fix you asked for, offline downloads, our own skip database with an in-player editor, community scrub-preview thumbnails, grouped Home collections, a configurable streaming cache, and many sync and add-on improvements. In-place update, nothing resets. Please install it and report anything off, especially the Apple TV stability on real hardware.

### Fixed

- **Apple TV no longer hangs the whole device after finishing or stopping a title and opening another.** This is the main crash, and it hit debrid (and direct-link) playback, not just torrents. When you left a title, the player kept its full video buffer and decoder alive until the system happened to clean it up later, so the moment you opened the next title there were briefly two players running, which pushed a 2 GB Apple TV past its memory limit and the system killed the whole app (menu bar frozen, Back drops to Home, server shown offline on reopen). The player now shuts down immediately when you leave a title, before the next one starts, so the two never overlap. The 2 GB Apple TV also keeps a smaller rewind buffer for extra headroom.
- **Apple TV no longer hangs the whole device after watching a torrent.** A separate path: the streaming server keeps a memory cap that protects the Apple TV from running out of memory, but it was only set once at startup, with no confirmation it actually took. On a slow start it could silently miss, and the server then ran with a 2 GB cache that pushes the app past the Apple TV's memory limit. The cap is now confirmed and retried until it sticks, and re-applied right before each torrent starts.
- **A finished movie leaves Continue Watching on every profile.** A movie watched to the end could stay pinned in Continue Watching, most often on a second profile. It clears now.
- **Smoother second profile.** Watch progress was nudging the cross-device sync on every tick while you watched; it now waits until you pause or stop, which keeps a second profile from feeling laggy.
- **Apple TV: a movie's page opens on Watch Now again, not the Trailer button.** When you opened a movie while its sources were still loading, the focus landed on the Trailer chip instead of Watch Now. The page now seats focus on Watch Now from the moment it appears and keeps it there as the sources settle.
- **The player's top-right now shows the episode title, not just the season and episode number.**
- **Mac: arrow keys move focus on Home again.**

### Added

- **Upcoming Episodes on Home.** A new rail shows the next episode of the shows in your library that air within the next 45 days, soonest first, on Apple TV, iPhone, iPad, and Mac. It uses the same air-date data the new-episode reminders already gather, routes to the show when you open a card, and simply does not appear when nothing is upcoming.
- **Offline downloads.** Download movies and episodes to your iPhone, iPad, or Mac and play them with no connection, from debrid, direct links, or torrents. Downloads live in their own section with progress, pause and resume, and storage management.
- **Self-hosted skip database with an in-player editor.** Skip-intro, recap, and credits times are now fetched first from VortX's own database, then the open community sources. You can mark and submit segments yourself from a built-in player editor, and a submission goes to VortX and the open SkipDB at the same time. You can also add an API key for any other compatible provider to contribute there too. Thanks to OrigamiSpace, who created the open SkipDB and contributed the in-player editor this builds on (#98, #100).
- **Community scrub-preview thumbnails.** Seek-preview thumbnails are now shared across devices: once anyone has generated a title's previews, everyone else sees them instantly with no local work. It always falls back to your device's own capture, so there is never a regression. Thanks to OrigamiSpace, who contributed the original scrub-preview thumbnails.
- **Play straight from a cached debrid link.** If a source is already cached on your debrid account (Real-Debrid, AllDebrid, Premiumize, or TorBox), VortX now plays it directly from the cached link instead of starting the torrent, and cached sources show a "cached" chip and rank higher in the list. Without a debrid key nothing changes.
- **Grouped Home collections.** Home rails are now grouped (streaming services, genres, top new, and just new) for a cleaner browse, with a browse-by-streaming-service view.
- **Configurable streaming cache.** A new Settings option lets you set an on-disk streaming cache size (default off), so seeking back in a long title stays instant.
- **Add-on improvements.** Removing an add-on on one device now removes it everywhere, like settings sync. Add-ons also gained a Configure button, a change-URL option, drag-to-reorder on iPhone, iPad, and Mac, and better compatibility with manager add-ons (logo, order, and update-on-reinstall).
- **Logos on more art.** fanart.tv clearlogos now show across Apple TV, iPhone, and Mac.

### In progress

- **Trailers and hero clips** play where they resolve today; broader coverage is still rolling out.
- **Jellyfin media-server support** is groundwork only and not usable yet.

## 0.3.8 Beta 13 - 2026-06-28 (pre-release)

The big bug-fix release, plus the cinematic catalog rebuilt the right way. Trailers play again, Home rows keep loading, the catalog goes wide and cinematic, and a batch of Apple TV audio and HDR fixes that are worth testing on your own TV and sound system. In-place update, nothing resets. This is a beta, so please install it and report anything off, especially the Apple TV sound and HDR notes at the bottom.

### Fixed

- **Trailers play again, on Apple TV, iPhone, iPad, and Mac.** The in-app trailer resolver used a YouTube path that YouTube quietly shut off, so trailers silently failed. It now uses a current path that returns the actual video and plays it inline in the app's own player. The same fix makes trailer add-ons (like Streailer) playable, and a trailer can never be picked as the movie's source by mistake.
- **Home catalog rows keep loading.** A catalog row on Home (for example MyTraktSync) stopped after about 20 titles instead of scrolling on. It now loads more as you reach the end of the row, the same as the Discover grid already does (#95).
- **The Live TV filter is gone when Live TV is off.** Turning Live TV off left a stray "Channel" type filter on the Discover screen. With Live TV off, its content types no longer appear there.

### Added

- **Cinematic landscape catalog cards.** Catalog rows and the Discover and Library grids now show wide 16:9 cards built from clean, textless TMDB artwork, across Apple TV, iPhone, iPad, and Mac. It is on by default, with a switch in Settings, Appearance, "Cinematic catalog cards," to return to the classic portrait posters any time. It uses your TMDB key (set one under API keys); without a key the catalog stays on portrait posters so it never falls back to a worse-looking card. When a title has no TMDB backdrop, the card fills with a softly blurred copy of the poster behind a fit copy, so the frame still looks intentional.

### Please test on your Apple TV (fixes I cannot verify without the hardware)

- **No sound under Dolby Atmos.** If you set the Apple TV audio to Dolby Atmos or Best Available and a title was silent, this build has the fix. Please test it, and if it is still silent, send me the Console log line that starts with `[#78 audio]`.
- **HDR10 plus Dolby Vision.** A file that carries both should now play Dolby Vision, not just HDR10. Please confirm the Dolby Vision badge shows on your TV.
- **AirPods Spatial Audio.** Head-tracked Spatial Audio with AirPods should work in the player now. Please confirm.

## 0.3.8 Beta 12 - 2026-06-28 (pre-release)

The Beta 11 follow-up. A focused pass on the bugs you reported: trailers that actually play, Continue Watching that behaves, a Home you can tidy up, sharper resolution labels, and working keyboard navigation on the Mac. In-place update, nothing resets. This is a beta, so please install it and report anything off.

### Fixed

- **Trailers play the real trailer again, on iPhone, iPad, and Mac.** The Trailer button was loading a fragile path that often failed and then fell through to playing the actual movie. It now plays the official YouTube trailer inside the app the way the rest of the ecosystem does, and it finds a trailer for many more titles (it also looks them up on TMDB now). Apple TV is unchanged.
- **Finished titles leave Continue Watching.** A movie or episode watched to the end and then closed by hand used to stay in the row at its end position. It clears now, the same as when it plays out on its own.
- **Resuming from Continue Watching works far more often.** A title resumed straight from the Continue Watching row often showed "sources didn't load" and made you reopen it and pick a source again, most often with debrid, whose links expire between sessions. The resume now loads fresh sources in the background and, if the saved link has expired, switches to a working one on its own.
- **The resolution label is right on widescreen 4K.** A cinematic 4K film (a wide 2.40:1 frame) was labeled 1440p because the label read the picture height. It reads the width now, so 4K shows as 4K.
- **A tiny file can no longer pose as 4K.** A small stream that merely carries "2160p" or "4K" in its title is no longer trusted as real 4K, so it stops topping the source list and showing a 4K badge it cannot back up.
- **Mac: arrow keys move the selection on Home.** The keyboard highlight used to appear on a clicked card and then sit there; the arrow keys now move it across a row and between rows.

### Added

- **Hide the built-in Home rows.** The editorial rows (Critically Acclaimed, Hidden Gems, Modern Classics, Award Winners) are built in and used to show no matter what. A new switch in Settings, Appearance, "Show editorial Home rows," turns them off.
- **SkipDB for skip timestamps.** A new open skip-segment source you can pick in Settings, Playback, "Skip timestamps source," alongside the existing one. Thanks to OrigamiSpace for contributing this (#98).

## 0.3.8 Beta 11 - 2026-06-25 (pre-release)

The Beta 10 fixes release. It works through the reports that came back from Beta 10. In-place update, nothing resets.

### Fixed

- **The catalog goes back to poster cards.** The wide landscape cards from Beta 10 showed cropped and sometimes wrong art, so the catalogs return to the reliable poster grid while a proper cinematic treatment is built on a dependable art source.
- **The ERDB and fanart toggles stay off.** Turning them off used to flip back on within a second, because an incoming sync could overwrite a setting you just changed. Your toggle sticks now.
- **Title logos are back on the hero and detail pages.** They had dropped to plain text; with the toggles fixed, the add-on logos return.
- **Duplicate and reappearing profiles are cleaned up.** A second copy that a delete could not clear is removed and stays removed, and a deleted profile no longer comes back from a sync. Your main account profile stays non-deletable by design; you can rename it instead.
- **Settings sync no longer fights you.** The cause behind the toggles and the profiles was a sync change that could re-apply your account's old values over a change you just made; the guard that protects an in-flight edit is restored.
- **The Settings screen is fully translated** across all supported languages.

### Note

- **Dolby Vision plays through the built-in player on Apple TV,** confirmed on device, so you do not need anything else for true Dolby Vision.

## 0.3.8 Beta 10 - 2026-06-25 (pre-release)

The Beta 9 cleanup release. Beta 9 brought the account and playback changes, and this release fixes what you reported after it. The headline is a cinematic redesign of the catalogs into wide landscape cards on every platform, plus trailers that now play inside the app on iPhone, iPad, and Mac, settings that sync across your devices again, and a batch of Apple TV navigation and focus fixes. In-place update, nothing resets. This is a beta, so please install it and report anything off.

### Changed

- **Landscape catalog cards everywhere.** The catalog rows changed from tall portrait posters to wide, cinematic landscape cards on Apple TV, iPhone, iPad, and Mac. Each card shows the title backdrop, and titles that ship only a poster fall back to a clean blurred composite so the row always looks intentional.

### Fixed

- **Settings sync across your devices again.** Toggling a setting such as the Stremio mirror or the player engine on one device now reaches your other devices. A device was echoing every applied change straight back, which starved its own sync so a peer's settings never took; that loop is closed, and a strictly newer change always wins.
- **Trailers play inside the app on iPhone, iPad, and Mac.** The detail Trailer button no longer flashes an error and jumps out to the YouTube app; it plays the trailer in the built-in player. The home hero now autoplays a muted clip for the featured title after a short settle, the same as Apple TV. (#44)
- **Apple TV: Back returns to Home before it exits.** Pressing Menu on a non-Home tab used to drop you out to the tvOS home screen. It now returns to the VortX Home tab first, and only exits from Home. Pushed pages still step back one level at a time.
- **Apple TV: the Log Out button is reachable.** Moving down through the account settings no longer skips past Log Out.
- **Apple TV: the poster and ratings settings labels are readable.** Those toggles drew their label in the accent color over an accent fill, so the text vanished when unfocused. They are normal switches with a readable label now.
- **Apple TV: the Discover add-ons list takes focus and looks right.** Pressing down from the search field now moves into the results instead of getting stuck, and the focused row uses the app's own highlight rather than a plain white block.
- **Apple TV: the built-in player steps in faster.** When AVPlayer accepts a stream but never starts (some Dolby Vision debrid streams), it now hands off to the built-in player within a few seconds instead of stalling for about half a minute.
- **iPhone: a few screens stopped clipping.** What's New no longer cuts off at the top and bottom, debrid and source names read on one line instead of stacking a couple of letters per line, and the Discover add-ons screen no longer runs off both edges.
- **Catalog row names translate.** Compound names such as "Popular Movies" and "Top Series" now localize using the existing per-word vocabulary, so far fewer rows read as English in other languages.

### Added

- **ERDB posters with no token.** The optional VortX poster, backdrop, and logo art is now a simple on or off toggle. Our service is keyless, so you no longer need to paste a token; a token is only for a self-hosted setup. It stays opt-in.
- **Use fanart posters.** With ERDB on, a new toggle pulls posters from fanart.tv instead of the default source. It uses your own fanart key from the metadata key settings if you have set one, otherwise our service key.
- **The Show Live TV tab control is easier to find.** It now sits near the top of Appearance on iPhone, iPad, and Mac, and reads "Show Live TV tab" on Apple TV.

### What we're working on now

- Localizing the Settings labels across every language (the catalog names are done; the settings strings are next).
- Household sharing of add-ons and library across separate accounts, and finishing the two-way real-time sync.
- The precise Dolby Atmos fix that needs an on-device log capture.

## 0.3.8 Beta 9 - 2026-06-25 (pre-release)

The account and playback release. Two big steps land here. First, your VortX account now genuinely owns your add-ons, library, and sources, so the app loads them straight from your account and no longer goes empty or traps you when your Stremio session is logged out or slow. Second, Apple TV gets a first-class AVPlayer with the full player chrome, so true Dolby Vision, AirPlay, and Picture-in-Picture play through it on Auto, with the built-in player as a true fallback. Plus trailers play again on iPhone, iPad, and Mac, an Apple TV in-hero trailer on the detail page, posters now served by our own art service, and a batch of fixes. In-place update, nothing resets. This is a beta, so please install it and report anything off.

### Added

- **Your account owns your add-ons, library, and sources.** The app now hydrates them from your VortX account into the engine, so a logged-out or degraded Stremio session no longer shows zero sources and add-ons, and it no longer blocks you from logging out. Your full add-on list is held in your encrypted account, and the first time you import from Stremio it takes a snapshot. New per-category "Mirror from Stremio" toggles let you choose whether your add-ons, library, and Continue Watching stay in step with Stremio; they default off, so VortX keeps its own copy.
- **A first-class player on Apple TV.** The same player that runs on the other platforms now runs on Apple TV under the full player chrome. On Auto, Dolby Vision and HLS play through it with AirPlay, Picture-in-Picture, and true Dolby Vision, and the built-in player steps in only as a last resort. The old bare Apple TV playback path is gone.
- **A trailer on the Apple TV detail page.** The detail page now plays a muted trailer in the hero, so you get a moving preview while you decide. (#44)
- **Posters from our own art service.** The optional poster, backdrop, and logo art now comes from VortX's own service at erdb.vortx.tv instead of a third party. It stays opt-in and you set it up the same way.
- **A fanart.tv key.** You can add a fanart.tv API key in Settings for richer artwork; it syncs across your devices alongside your TMDB and MDBList keys.

### Fixed

- **Trailers play again on iPhone, iPad, and Mac.** YouTube began requiring a real referrer in July 2025, which silently broke embedded trailers. VortX now serves the embed so a proper referrer reaches YouTube, and trailers play again. Apple TV was never affected.
- **Your synced TMDB key no longer disappears.** Signing in on another device could blank out the TMDB key you had saved. Synced keys are now merged in rather than overwritten, so the key sticks.
- **Profile deletes stick across devices.** Deleting a profile could see it reappear after a sync from another device. Deletes are now durable tombstones that survive the merge, so a deleted profile stays gone. Your main account profile is never removed.
- **A saved magnet reopens the right file.** A saved magnet or playlist now reopens the exact file you saved, instead of fuzzy-matching and landing on the wrong show. (#81)
- **Apple TV stays audible under Dolby Atmos, and never freezes.** Multichannel audio is now driven by what your output device reports, with a safety net so the video never freezes if an audio route cannot open. A diagnostic log is in place to pin down the precise Atmos fix from an on-device capture. (#78)
- **Discover keeps paginating past a tricky catalog.** A catalog whose cursor went empty partway through a list (for example MyTraktSync) could stop loading more in Discover; it now keeps paginating. (#95)

### What we're working on now

- The remaining Apple TV audio work: a precise fix for Dolby Atmos that needs an on-device log capture.
- Carrying the account-owns-everything work the rest of the way, so the library is complete on the account and the same model reaches the dashboard, Android, and desktop.
- A home-screen hero trailer on Apple TV, and per-rail "load more" on the home screen.
- More of the in-app player and discovery experience landing on the web and desktop apps.

## 0.3.8 Beta 8 - 2026-06-25 (pre-release)

The Beta 7 cleanup release. Beta 7 brought big playback and discovery changes, and with them a batch of bugs. This release fixes them: the Mac crash, Apple TV playback, the add-on store, the duplicate "Main" profile, the language setting, the invisible buttons, and the trailer. It also makes the seek-bar styles actually come alive and brings the player-engine choice to Apple TV and Mac. In-place update, nothing resets.

### Fixed

- **Mac no longer crashes.** The Mac app could quit the instant you switched tabs, resized the window, or changed the language. Several browse screens were each trying to place the VortX wordmark into the single shared window title bar at once. The wordmark is now iPhone and iPad only; the Mac keeps its native title and the crash is gone. This also unsticks Mac language changes and keyboard navigation, which the crash had been swallowing.
- **Apple TV plays again.** Some streams opened to a black screen with no way out. When the native AVPlayer cannot open a stream, VortX now hands it straight to the built-in player instead of dead-ending, so playback always starts. You can also force the built-in player from Settings (see Added).
- **The duplicate "Main" profile is gone.** Signing in or reinstalling could leave a second "Main" profile behind, and it kept coming back. The account owner now has one fixed identity across every device and install, so it can never be duplicated again, and any existing duplicate is cleaned up automatically on launch. Your real profiles and your synced data are untouched; this was a profile-identity bug in the app.
- **The add-on store scrolls on Apple TV.** The Discover add-ons list could get stuck at the top because the already-installed rows that head the list were not focusable. Every row is reachable now, so the list scrolls all the way down.
- **Add-on names read normally on iPhone.** In the add-on store, long names like "Torrentio" could stack one letter per line. Names now stay on a single line beside their type tags and the Install button.
- **The language setting works, and you can find it.** Picking a language such as Hindi appeared to do nothing, because the app must relaunch to switch language and never offered to. It now offers to quit and reopen so the change actually applies, the picker sits near the top of Settings on iPhone, iPad, and Mac, and Apple TV finally has a language picker too, under Appearance.
- **Invisible buttons are visible again.** The "Install all add-ons" button and the update prompt's "Get the update" button showed white text on the gold accent, so the labels vanished. They now use the correct on-accent color.
- **Trailers play.** The in-hero and detail trailer errored within half a second and fell back to the still image for almost every title. It now ignores the transient errors that fire under the hood and only falls back when a video genuinely cannot be embedded.

### Added

- **A player-engine choice on Apple TV and Mac.** Settings, Playback now lets you choose how streams play: Auto, Always built-in, or Prefer AVPlayer for HLS and Dolby Vision. If a stream will not start in one engine, switch to Always built-in. iPhone and iPad already had this; now every platform does.
- **Seek-bar styles that actually move.** The fourteen seek-bar styles were nearly identical and sat still. They are genuinely distinct and animated now: the Wave flows, the Equalizer bounces, the Comet trails a glow, the Heartbeat sweeps like a monitor, Liquid sloshes, Ripple rings out from the playhead, and more. Pick yours in Settings, Playback, Seek bar style; each preview animates the real design.

### Dashboard (vortx.tv/dashboard)

- **One "Main" on the dashboard too.** The dashboard now collapses any leftover duplicate owner profile on sight, so your account shows a single "Main" while your devices update to the fixed app.

### What we're working on now

- True Dolby Vision and the full player chrome reaching more places, and the remaining Apple TV audio work.
- Bringing your add-ons, library, and sources fully into your VortX account so the app works from your account alone, independent of a live Stremio session.
- More of the in-app player and discovery experience landing on the web and desktop apps.

## 0.3.8 Beta 7 - 2026-06-21 (pre-release)

The playback and discovery release. The headline: the "Prefer AVPlayer (HLS/DV)" engine, with its true Dolby Vision and clean adaptive HLS, now reaches Apple TV and Mac, and on Apple TV it brings in-player Episodes and Sources panels so you can change what you are watching without leaving the player. There is also a new in-app add-on store, source pinning, a plain-language reason for every auto-picked source, and ratings baked onto your posters with no key to set up. In-place update, nothing resets. This is a beta, so please install it and report anything off.

### Added

- **Prefer-AVPlayer player on Apple TV and Mac.** The "Prefer AVPlayer (HLS/DV)" engine that iPhone and iPad already use for true Dolby Vision and clean adaptive HLS now reaches the other two platforms. On Mac, HLS and true Dolby Vision play through the same full player chrome as the rest of the app. On Apple TV, the player gains two in-player panels: swipe down on the Siri remote to jump to any episode of the show, or to switch to a different source or quality, all without leaving the player. Both resolve through the engine exactly as Play does, so your pinned source and preferred quality carry over. (#46)
- **Discover add-ons in the app.** A new browsable store (Add-ons, then Discover add-ons) lists the community add-on collection so you can find and install add-ons without ever leaving VortX. Each one shows whether it is reachable right now (Online, Slow, or Unreachable), search narrows the list by name, type, or description, and one tap installs it to your account so it syncs to your other devices. (#25)
- **Pin a source.** Long-press any source on a movie or show and pin it for just this title, for the whole show (every episode then prefers the same provider and quality), or for everything. A pinned source jumps to the top of one-press Watch and the source list, the next episode keeps using it, and automatic failover still moves on if it ever goes down. Clear pins anytime from Settings, Streams. (#15)
- **Know why a source was picked.** When VortX auto-picks the recommended source, a short line under Watch now explains the reason in plain terms, for example that it was picked for instant playback from cache or because it matches your preferred source type. (#16)
- **Ratings without setup.** IMDb, Rotten Tomatoes, Metacritic, and more now come straight from VortX, so there is no key to find or paste. Ratings appear on the detail screen automatically, and they are also baked right onto your posters, on by default, so you can see a title's score at a glance while you browse.
- **Smarter recommendations.** "More Like This" now leans on shared genres rather than raw popularity, so the suggestions feel closer to what you are actually watching, and "Top Picks" pulls from across your recent watches for more variety.
- **Your language, everywhere.** Add-on category and genre headers (Popular, Trending, Top, and the full list of genres and types) are now translated across all 64 languages, so the rows that organize your catalogs read in your language too.

### Fixed

- **Live TV no longer shows up empty.** When a live-TV add-on was installed and online, the Live tab could still look empty because its catalogs loaded outside the default Home window. VortX now reaches for those catalogs so live channels appear as expected. Fixed across iPhone, iPad, Mac, and Apple TV.
- **The whole interface now follows your language.** The tab bar and screen titles (Home, Live, Search) could stay in English even after you switched languages. They now translate properly along with the rest of the app.

- **Why a source was picked.** The recommended source now shows a short reason beneath Watch, so it is clear why it was chosen over the rest: that it plays instantly from your debrid cache, and that it is your preferred kind of source. (#16)

- **Ratings now come from VortX, no key needed.** Posters and the detail page show IMDb, Rotten Tomatoes, and Metacritic from VortX's own ratings service, so you no longer need your own MDBList key. The rating is baked onto your posters out of the box (on by default); you can still point at your own instance or turn it off in Settings.

- **Smarter recommendations.** "More like this" now ranks by how many genres a title actually shares with what you are viewing (and keeps same-series entries on top) instead of by raw popularity, so the suggestions are genuinely related rather than just whatever is most popular in the genre. "Top Picks for you" now mixes across the different shows you have been watching rather than piling up look-alikes of the most recent one.

### Fixed

- **Live TV add-ons now show up.** A Live TV add-on (for example MediaFusion) could report online yet leave the Live tab empty, because its channel catalog only loaded if you had scrolled the Home screen far enough first. The Live tab now pulls in every installed add-on's channels directly, so they appear as soon as you open it.

- **The whole interface is localized now, not just Settings.** The menus (Home, Discover, Search, Library, Live), the screen titles, and the category and genre headers your add-ons provide (Popular, Action, Top Movies, and the rest) are translated across all 64 languages. An add-on category we do not yet have a translation for is shown in its original wording.

### Web (web.vortx.tv)

The browser app is live at [web.vortx.tv](https://web.vortx.tv) and updates continuously, separate from the app betas. Recent additions: each local profile now keeps its own library and Continue Watching, so what one profile watches stays separate from the rest while your account library stays clean. The profile editor also got a polish pass so the avatar color swatches no longer spill out of the Settings card, and a security pass tightened how your encryption key is held in the browser, clamped key-derivation settings, and stopped the recovery code from ever leaving your device.

### Dashboard (vortx.tv/dashboard)

- **Add-on health you can trust.** The Add-ons page now checks each add-on through VortX, so the Online, Slow, and Unreachable status is accurate even for add-ons your browser could not reach directly.
- **Households just work.** Creating or joining a family now heals itself if an old membership was left behind, so you no longer get told you are "not in a family" while also being told you "already" are. A failed check now offers Retry instead of dropping you back to the create form.
- **Steadier syncing and cleaner polish.** Saving metadata and debrid settings from the web no longer races itself when two changes land close together, profile editors and add-on rows no longer overflow on small screens, status messages are announced to screen readers, touch targets are larger, and small text across the landing and login pages is easier to read.

### What we're working on now

- True Dolby Vision and the full player chrome reaching more places, and the remaining Apple TV audio work.
- Bringing your library and watch history into a single cross-device sync that keeps every profile in step.
- More of the in-app player and discovery experience landing on the web and desktop apps.

## 0.3.8 Beta 6 - 2026-06-21 (pre-release)

A fix-and-polish beta. The headline is that managing your account from [vortx.tv/dashboard](https://vortx.tv/dashboard) now works the way it should: your whole household, your profiles, and almost every per-profile setting are editable from the web and sync straight to your devices. In-place update, nothing resets. This is a beta, so please install it and report anything off.

### Fixed

- **Continue Watching tracks reliably again.** Progress now records and finished titles clear, even when you resume straight from the Continue Watching rail or after navigating away mid-playback. Two underlying causes are fixed: the engine player is now linked to the right library entry even when the played URL was proxied or routed through AVPlayer (so progress is no longer silently dropped), and a finished movie is marked watched through the library directly (so it leaves Continue Watching instead of lingering).
- **The duplicate "Main" profile is gone.** "Use online account data" could leave two account profiles (a real one plus a leftover "Main") that you could not remove. VortX now keeps a single account profile and quietly retires any leftover, so it becomes an ordinary profile you can delete from the dashboard. This also stops the duplicate from being created in the first place, and never drops your real account profile during the merge.
- **The family contradiction is fixed.** The household card could say you were "not in a family" while creating one said you "already" were. That mismatch (a leftover membership after a household was deleted) now heals itself, and deleting a household fully cleans up so it cannot happen again.

### Dashboard (vortx.tv/dashboard)

- **Every per-profile control is now on the web**, applied to your devices on the next sync: source priority, Kids Mode, stream filters (safe sources, max quality, max file size, instant-only, hide dead torrents, HDR/Dolby Vision only, skip AV1, hide/require words with regex), per-profile add-ons, and your debrid keys.
- **Add-on health at a glance.** The Add-ons page now shows an Online / Slow / Unreachable status for each add-on.
- **Cleaner Library and safer keys.** Library titles no longer appear twice (your VortX and imported Stremio copies are merged), and the metadata API-key fields are masked.

## 0.3.8 Beta 5 - 2026-06-20 (pre-release)

Building on the 0.3.8 account work. The headline is that VortX now speaks **40 languages**, alongside many per-profile and power-user controls: per-profile add-ons, in-app debrid keys, Kids Mode, one-tap quality presets, regex source filters, library export and import, Import from Stremio, Where to Watch, anime skipping, an in-player frame grab, true Dolby Vision on iPhone and iPad, and poster ratings. In-place update, nothing resets. This is a beta, so please install it and report anything off.

### Added

- **Automatic update notifications on every device.** When a newer build is available, VortX now shows a popup once per launch (on iPhone, iPad, Apple TV, and Mac) instead of only flagging it in Settings, and it re-checks once an hour while the app is open so you learn about a release without relaunching. "Get the update" takes you straight to the install. (#90)
- **64 languages.** The interface is now fully localized across 64 languages on top of English, adding Amharic, Armenian, Georgian, Kazakh, Khmer, Nepali, Punjabi, and Swahili to the existing set (Afrikaans, Albanian, Arabic, Azerbaijani, Basque, Bengali, Bulgarian, Catalan, Chinese Simplified and Traditional, Croatian, Czech, Danish, Dutch, Estonian, Filipino, Finnish, French, Galician, German, Greek, Gujarati, Hebrew, Hindi, Hungarian, Icelandic, Indonesian, Italian, Japanese, Kannada, Korean, Latvian, Lithuanian, Macedonian, Malay, Malayalam, Marathi, Norwegian, Persian, Polish, Portuguese, Romanian, Russian, Serbian, Slovak, Slovenian, Spanish, Swedish, Tamil, Telugu, Thai, Turkish, Ukrainian, Urdu, and Vietnamese). Choose a specific language in Settings, Language, or follow your device automatically; Arabic, Hebrew, Persian, and Urdu lay out right-to-left.
- **Per-profile add-ons.** Turn individual add-ons on or off per profile without removing them from your account, so one profile can drop sources another keeps (Add-ons).
- **Add-on health.** Each add-on shows an Online / Slow / Unreachable dot from a live check, with a Re-check button (Add-ons).
- **Kids Mode.** Mark a profile as a Kids profile to always hide adult and CAM/fake sources from it, however its filters are set (Profiles). Pair it with a PIN on your own profile for a full lock.
- **In-app debrid keys.** Add your Real-Debrid, AllDebrid, Premiumize, or TorBox key once; it's stored in your encrypted account and used everywhere, with no separate configuration site (Settings, Debrid services).
- **One-tap quality presets.** Best Quality, Balanced, and Data Saver set the source-type order and quality caps together, so you can pick a taste without tuning each control (Settings, Streams).
- **Regex source filters.** The Hide / Require words can now be full case-insensitive regular expressions (Settings, Streams).
- **Export and import a profile's library.** Save a profile's titles and watch progress to a file and bring it to another device or profile, no account needed (Settings, Backup & Restore).
- **Import from Stremio.** A guided screen that points you to sign-in (which pulls your add-ons, library, and history) and installs several add-ons at once from a list of manifest URLs (Settings).
- **Where to Watch.** The detail page shows where a title streams legally in your region, with provider logos and a link (needs a TMDB key).
- **Anime skip.** Intro, ending, and recap skipping now covers anime via AniSkip (keyed by MAL id), alongside the existing crowd timestamps.
- **In-player frame grab.** A Grab button captures the current frame at full quality and opens the share sheet to save or send it (iPhone, iPad, Mac).
- **True Dolby Vision on iPhone, iPad, Apple TV, and Mac.** A Dolby Vision stream in an MP4, MOV, or HLS container now plays through Apple's AVPlayer for true DV passthrough on a DV-capable display, instead of being tone-mapped to SDR. On iPhone and iPad it routes to the full-chrome AVPlayer surface; on Apple TV to a native AVPlayer screen; on Mac to a native video surface. Direct and debrid sources benefit; MKV releases and torrents stay on the built-in player (which has no Matroska path in AVPlayer), and an AVPlayer load failure falls back to it automatically. Force either engine in Settings, Playback. (#76)
- **Ratings on posters (XRDB).** Optionally overlay ratings, quality badges, and provider logos on your posters from an XRDB instance (Settings).
- **Fourteen seek-bar styles** for how the scrubber looks during playback: Classic, Gradient, Glow, Wave, Heartbeat, Pulse, Dots, Equalizer, Minimal, Neon, Ribbon, Comet, Segments, and Ladder (Settings).
- **One-tap sideload updates.** An AltStore / SideStore source so a sideloaded VortX updates in place.

### Fixed

- **Saved magnets and pasted links attach to the right title**, with a confidence-gated match so a save never lands on the wrong show. (#81)
- **Better audio over AirPods and Bluetooth**, with multichannel handled safely so spatial audio works and stereo-only routes don't drop out. This now applies on both player engines, so a Dolby Vision or HLS stream playing through the system AVPlayer (including on Apple TV) advertises multichannel for Dolby Atmos passthrough and AirPods head-tracked Spatial Audio too, instead of a stereo downmix. (#88, #78)

## 0.3.8 - 2026-06-19 (pre-release)

The big one: a free, end-to-end-encrypted **VortX account**. Sign in and your profiles and settings follow you between devices, the server only ever holds ciphertext. This build fixes the headline problem from the first beta: your devices now actually sync to each other. Plus in-app add-on management, a catalog manager, optional TMDB-powered recommendations, and a batch of fixes. This is a pre-release for testing; QR sign-in on Apple TV and one-tap Stremio sign-in are coming in 0.3.9.

### Added

- **VortX account (optional, end-to-end encrypted).** Create an account, sign in, or recover it from Settings; your password derives the encryption key on-device, so the server can never read your data. Your **profiles and settings sync** across devices, pulled automatically each time you open the app. Manage it (backup/restore, two-factor, change password, connect Stremio, library and add-ons) at [vortx.tv/dashboard](https://vortx.tv/dashboard).
- **Install add-ons in the app.** Paste an add-on's manifest URL in Add-ons to install it, no more leaving for the Stremio app.
- **Catalog manager.** Show, hide, and reorder the catalog rows on Home, per profile (Add-ons, Customize catalogs).
- **Smarter "More like this".** With your own TMDB key (Settings, Metadata), detail-page recommendations blend in TMDB's; without a key it uses the built-in genre and franchise matching. Builds on the new section contributed by [OrigamiSpace](https://github.com/OrigamiSpace). (#89)
- **Save magnets and pasted links for later**, per profile. A saved multi-file torrent reopens its file picker. (#81)
- **A max file-size limit** in Settings under Streams, alongside the max-quality cap. Ask for "1080p but not a 20 GB file."
- **Recent searches on Apple TV.** Contributed by [OrigamiSpace](https://github.com/OrigamiSpace). (#90)

### Fixed

- **Profiles and settings now sync between your devices live, without a relaunch.** Open the app and it pulls and applies the latest from your account, so a profile or setting you change on one device shows up on the others. An earlier beta pulled the data but did not apply it to the running app, so profiles could appear to flip back; that is fixed.
- **Two-factor no longer shows as off in the app** after you enable it; it refreshes its status from the server.
- **The sign-in field reads "Email or username,"** since either one works.
- **Your TMDB and MDBList keys are masked** in Settings instead of shown in plain text.
- **The catalog manager lists your catalogs in their current Home order,** not alphabetically.
- **A macOS crash tied to the window toolbar is fixed** (a conditional toolbar item that could crash during a view update).
- **Playback no longer dies when you lock the screen or leave the app on iPhone/iPad.** Keeping it playing also keeps the streaming server alive, so a torrent survives. Toggle in Settings, Playback. (#74)
- **The Apple TV top menu bar returns reliably** after you scroll a series and press Back. Contributed by [OrigamiSpace](https://github.com/OrigamiSpace). (#75, #91)
- **A macOS crash during trickplay in the background is fixed.** Contributed by [OrigamiSpace](https://github.com/OrigamiSpace). (#93)

## 0.3.7 - 2026-06-16

A small release: a multi-file magnet picker, a macOS search fix, and the move to the VortXTV GitHub organization.

### Added

- **Pick which file to play from a multi-file magnet.** Paste a season pack or playlist and choose a video from the list (name and size), on iPhone, iPad, Mac, and Apple TV. A single-video torrent still auto-plays the best file. (#81)

### Fixed

- **Searching from the home header on Mac now opens the Search tab.** Contributed by [OrigamiSpace](https://github.com/OrigamiSpace). (#80, #82)
- **Apple TV's smart search suggestions now also apply on iPhone, iPad, and Mac**, so a show you are typing surfaces sooner.

### Notes

- The project moved to the **VortXTV** GitHub organization. Old links redirect; stars, forks, issues, and releases carried over.

## 0.3.6 - 2026-06-15

The curvy vortex X everywhere, the VortX gold theme by default, and a macOS custom-server fix.

### Added

- **The curvy vortex X** (two swirling ribbons and a cream center) is now the app icon, the launch screen, and the in-app wordmark on every platform.
- **VortX gold is the default accent** for new installs. If you already picked a theme, it stays.

### Fixed

- **Plain-HTTP custom streaming servers now connect on macOS** (for example a server reached over Tailscale). The Mac build was missing the transport-security exception the iPhone and Apple TV builds already had. (#58)
- **Mac, iPhone, and iPad wait for all sources** before auto-playing the best one, matching Apple TV, so the genuinely best release wins instead of the first to arrive.

### Notes

- Remaining "StremioX" labels in Settings are now "VortX".

## 0.3.5 - 2026-06-15

This release puts on the new VortX name, a new gold-on-obsidian icon, and an animated VortX intro, and it adds Backup & Restore so your settings can travel with you. It is an in-place update: your library, add-ons, history, and settings stay exactly as they are. A handful of player and Apple TV fixes ride along too, including a smarter best-stream picker.

### Added

- **The app is now VortX.** A new name, a new gold-on-obsidian app icon, and an animated VortX launch screen on iPhone, iPad, Mac, and Apple TV. Same app and same account underneath, so nothing resets.
- **Backup & Restore on iPhone, iPad, and Mac.** In Settings you can save your profiles, theme, and playback preferences to a file and restore them later. It is built for the road ahead: your library and watch history always return when you sign in, and this carries your local settings across too. On Apple TV a scan-with-your-phone backup is on the way; for now signing in restores your library there.

### Fixed

- **The Apple TV "Up Next" prompt shows reliably at the end of an episode.** It now takes the corner the moment the credits begin, in place of the old Skip Credits button, so Play Now and Watch Credits are always there when you reach for them, and the buttons no longer wrap or look uneven.
- **The streaming server holds up better under load.** The in-app server gets a larger background worker pool, so busy moments (a torrent and subtitles fetching at once) are less likely to stall it.
- **Best stream is smarter: a true remux now beats a merely bigger file.** The picker ranks source type (remux over Blu-ray over web) and HDR/Dolby Vision and audio above raw file size, with size only breaking ties, so the highest-quality source wins instead of just the largest.
- **The Apple TV "All sources" list scrolls all the way down again** even when the first entry is a non-playable one (like a Ratings add-on).
- **The Apple TV top menu bar comes back reliably** after returning from the Home screen or switching profiles, instead of occasionally staying hidden.
- **Apple TV search suggestions interleave movies and series** instead of listing every movie before the first series, so a show you are typing surfaces sooner. Contributed by [OrigamiSpace](https://github.com/OrigamiSpace).

### Notes

- Next up is VortX in full: the repository and docs move to the new name, with a website, a subreddit, and a Discord to follow.

## 0.3.4 - 2026-06-15

A focused fix pass on top of 0.3.3, across iPhone, iPad, Mac, and Apple TV, clearing the issues found in 0.3.3 testing.

### Added

- **The Quality picker is now in the Apple TV player too.** Swap resolution (4K to 1080p to 720p) at your current position, the same one-tap switch the iPhone, iPad, and Mac player already had.
- **A default external-player picker on Mac and Apple TV.** Choose the external player you have installed, and direct and debrid streams open straight there.

### Fixed

- **The Skip step setting now shows your choice and takes effect** on iPhone, iPad, and Mac. It was reading the saved value in the wrong format, so the control looked blank.
- **Mac Settings shows the real audio and subtitle labels again,** instead of every row collapsing to "Size".
- **A source with no readable resolution now reads "Other", not "Best",** so a small file is never dressed up as the top pick. A file far too small to be 4K is also no longer tagged 4K.
- **The Apple TV player controls are rebalanced.** Aspect, speed, and source switching moved to the left next to the gear, so the right side is no longer crowded and the skip and audio buttons no longer overlap.
- **The Apple TV "Ends at" clock no longer cuts off** after its first couple of digits.

### Notes

- Landing next: an A/B loop, a frame grab to Photos, sharing a title, copy-all-source-links, a What's New sheet, and haptics.

## 0.3.3 - 2026-06-15

The big player and browse update on top of 0.3.1, across iPhone, iPad, Mac, and Apple TV. A new in-player quality picker, native adaptive-stream playback, a default external-player engine, new-episode alerts, smarter HDR, a full set of source filters, and a long list of on-device fixes (the subtitle freeze and blank posters among them).

### Added

- **An in-player Quality picker.** One tap swaps the resolution (4K to 1080p to 720p and back) at your current position, without reopening the source list.
- **Adaptive streams now play in AVPlayer on iPhone, iPad, and Apple TV.** An OK.ru-style HLS source ramps to the best quality your connection holds, instead of getting stuck at the lowest rendition.
- **A default external-player engine.** Pick the external player you use, and direct and debrid streams open straight there. A pre-flight check catches a dead link before the hand-off, and you can copy a torrent's magnet link from the same menu.
- **New-episode alerts.** Get notified when a show in your library has a new episode airing. On by default, scheduled on-device, no background tracking.
- **An Up Next band with a countdown** at the end of an episode on every platform, plus next-episode preload on iPhone, iPad, and Mac so the next one starts fast.
- **Smarter HDR and Dolby Vision.** An Auto / On / Off tone-mapping control that checks whether your display actually handles HDR, plus a Dolby Vision profile-7 to profile-8 fallback so more 4K remuxes play instead of failing.
- **Source filters and sorting.** Keyword include and exclude, a safety filter, and new toggles for Instant sources only, Hide dead torrents, HDR only, Hide AV1, and a Max quality cap. Sort the Sources list by Best, Size, or Seeders, and it remembers your choice.
- **A Chapters navigator** in the player with chapter ticks on the seek bar, an "Ends at" clock, and a configurable skip step (10, 15, or 30 seconds).
- **Lock Screen and Control Center controls** on iPhone and iPad (play, pause, skip, scrub, title and artwork), and **keyboard controls in the macOS player** (Space and arrows).
- **Auto-landscape on iPhone and iPad.** The player rotates to landscape the moment a stream opens, even with rotation lock on (with a toggle to turn it off).
- **A richer Playback Info sheet** (what is playing, the add-on it came from, the full release name and filename), a **Cast, Director, and Writer row** on the detail page, and **IMDb rating badges on catalog posters**.
- **Home catalog pagination**, so a large set of catalogs keeps loading as you scroll instead of stopping at the first batch, and **a more prominent update banner** on iPhone and Mac.
- **Seek-while-hidden on Apple TV.** With the controls hidden, Left/Right seek 10 seconds directly with a brief time pill. The options panel also closes after a one-shot pick so you land back on the video, and the Apple TV player buttons gained a frosted Liquid Glass look.

### Fixed

- **Add-on subtitles no longer freeze the app.** A slow or on-demand subtitle source (Submaker, or a laggy OpenSubtitles) used to lock the player while it downloaded. The download now runs in the background with a timeout.
- **Catalog posters no longer go blank.** Tiles that scrolled offscreen and back dropped their image with no retry; they now cache and reload reliably, on Apple TV too.
- **Plain-http custom streaming servers work,** including a server reached over a Tailscale address, which the network layer used to block.
- **The iPhone streaming server stays alive when the screen locks,** so audio keeps playing and the stream survives.
- **Add-on posters that are not 2:3 no longer look squished** on Home, and the Discover grid no longer drops cells when a catalog repeats a title across pages.

### Notes

- Landing next: an A/B loop, a frame grab to Photos, sharing a title, copy-all-source-links, a What's New sheet, and haptics.

## 0.3.1 - 2026-06-15

A bug-fix and polish pass on top of 0.3.0, driven by on-device testing across iPhone, iPad, Mac, and Apple TV. The headline wins: movies query every add-on again, and the embedded streaming server holds up on iPhone and Apple TV (debrid and torrent).

### Fixed

- **Movies now query ALL your add-ons (iPhone and Mac).** A title from a TMDB-based catalog carries a TMDB id, and stream add-ons keyed to IMDB ids were silently skipped for it, so only a couple answered. StremioX now resolves the title's IMDB id (the same one official Stremio uses) before requesting sources, so every add-on is queried. Apple TV was unaffected. If a movie still shows only a couple of add-ons, the Sources list names the ones that errored or returned nothing.
- **The embedded streaming server is harder to kill on iPhone and Apple TV, on debrid too.** On these platforms the server runs inside the app, and its memory footprint includes the player's read-ahead buffer, so even a debrid (direct) stream could push the whole app past the iOS/tvOS limit. The read-ahead is now smaller (128 MB, 96 MB on the 2 GB Apple TV HD) and the seek-back buffer trimmed, on top of the raised memory ceiling, fewer torrent connections, and the one-tap server restart in Settings.
- **Watched episodes tick again across a binge on Apple TV.** Auto-advancing through a season marked only the session's first episode watched; every episode now marks (the detail-page ticks update accordingly).
- **Source rows show the release filename again**, so you can tell "Part 1" from "Part 2" instead of just the quality tags.
- **HDR no longer washes out after an in-place episode switch.** Auto-advancing or skipping between two HDR episodes re-applies the HDR output reliably, instead of occasionally staying in SDR until a fresh replay.
- **Continue Watching, Next, and Previous now pick the best source, not the first to answer.** The player waits for add-ons to settle before choosing, so resuming or switching episodes lands on the quality you were watching (the 4K, not a stray 1080p), and the in-player Sources button reliably appears on a Continue Watching resume.
- **Continue Watching resume gets the in-player episode controls** (Next, Previous, and the episode list), the same as playing from the detail page.
- **Source rows no longer show the resolution twice** when an add-on is named after a quality.

### Added

- **Audio Passthrough**, now reachable both in Settings (Audio Output) and from the in-player Audio control: bitstream Dolby and DTS to an AV receiver that decodes them. Surround mode still decodes them to multichannel PCM, the fix for a soundbar that drops DTS to stereo.
- **Richer source rows**: the HDR variant (Dolby Vision, HDR10+, HDR10), audio (Atmos, TrueHD, DTS-HD), channel layout, and codec, matching what Stremio shows.
- **Local scrub-preview thumbnails**, captured while you watch, so dragging the seek bar shows a frame preview even without a server storyboard. Contributed by OrigamiSpace.
- **Scroll arrows on catalog rows** (Mac, and iPad with a pointer), so a long row is easy to page through without a trackpad swipe.
- **A bigger iPhone hero billboard**, and a sticky release group across episodes. Both iPhone and Mac keep the 0.3.0 translucent top bar (the immersive bleed treatments tried on each were reverted).
- **Binge continuity on Continue Watching**: resuming a series, and its in-player Next / Previous, now keep the same release group across episodes, not just the same resolution.

### Also fixed

- **The iPhone hero billboard rotates again** instead of occasionally freezing on one title after switching tabs.

### Notes

- New player and browse features (an in-player quality picker, a default external-player engine, an Up Next autoplay band, and more) is landing next.

## 0.3.0 - 2026-06-14

VortX is now a native app on iPhone, iPad, and Mac alongside Apple TV, all on a native Rust engine and libmpv player. This milestone retires the old iPhone and iPad web host. The beta entries below list the iPhone polish that led here; the headline additions and fixes are collected here.

### Added

- **In-player next and previous episode, an episode list, and end-of-episode auto-advance** on iPhone, iPad, and Mac (Apple TV already had it). Episodes switch in place, with no reload flash, and carry the resume position and quality forward.
- **Sleep timer.** Pause after 15 to 90 minutes, or stop at the end of the current episode.
- **A native macOS menu bar.** A Go menu with keyboard shortcuts (Command 1 to 5 for the tabs, Command F for Search), Settings on Command comma, and Check for Updates.
- **A translucent, frosted top bar on iPhone browse screens**, so the hero and content read as scrolling under the chrome.
- **A streaming-server log in Settings** (iPhone and iPad), so when the embedded server stops you can see and share why.
- **The launch animation now plays on iPhone, iPad, and Mac**, matching Apple TV.

### Fixed

- **The streaming server is far less likely to be killed mid-playback on iPhone.** Its torrent cache is now scaled to the device instead of a fixed 512 MB; on iPhone the server shares the app's memory, so an oversized cache plus 4K video could push the app past the system limit and force a restart.
- **Finishing one episode of a series no longer clears the whole series from Continue Watching.** Only finishing a movie or the last episode clears it.
- **Series and shows find their sources, not just movies**, and what you watch lands in Continue Watching and resumes where you stopped.
- **Source rows no longer show the resolution twice** and show a fuller release title.
- The iPhone detail and episode pages no longer clip at the screen edges; video fills the iPhone screen correctly; ratings and backdrops appear for TMDB-catalog titles; the featured hero shows one clean backdrop; the accent theme persists across relaunches; and upscaled video is sharp again (all detailed in the betas below).

### Notes

- Up next: next-episode pre-search and sticky release-group auto-play, an animated hero background, an HTTP/HLS quality selector, wider iPad and Mac layouts, a fuller accessibility pass, and more quality fixes.

## 0.3.0 beta 15 (prerelease) - 2026-06-14

More iPhone polish, all verified on an iOS build.

### Added

- **The launch animation now plays on iPhone, iPad, and Mac**, matching Apple TV, over the engine and streaming-server boot.
- **Continue Watching long-press now offers "Details".** A Continue Watching card plays on tap, so the menu now also opens the detail page where you can pick a different episode or source, alongside "Remove from Continue Watching".
- **A server log in Settings.** Settings > Streaming Server > Server log shows the embedded server's status and recent output (with copy), so when the server stops on a device you can see and share the exact reason.

### Fixed

- **The video fills the screen on iPhone.** A 16:9 stream left thick black bars on the sides in landscape; the iPhone player now fills the screen. iPad, Mac, and Apple TV keep the whole frame (letterboxed), and the player's Aspect control still switches between them.
- **Hero buttons stopped squishing into vertical slivers.** After the iPhone width fix, the Trailer / In Library / Sources chips on a detail page could compress until their labels stacked vertically; they now keep their shape and wrap to a new line when space is tight.

### Notes

- Next: pinning down the streaming server stopping on some devices (the new server log will show why), in-player next/previous episode, an HTTP/HLS quality selector, and the rest of the planned fixes.

## 0.3.0 beta 14 (prerelease) - 2026-06-14

The iPhone pass. Every fix below was reproduced and verified on an iOS build, not just the Mac.

### Fixed

- **Series and shows find their sources now, not just movies.** Movies resolved sources but episodes came up empty, because opening an episode pushed a new screen and the detail page behind it tore down the engine's loaded title a fraction of a second later, wiping the streams the episode page had just fetched. The detail page no longer does that, so an episode loads its full ranked source list (one test episode went from "no sources" to 65).
- **The detail and episode pages no longer clip off the screen edges on iPhone.** In portrait, the title, rating line, buttons, and synopsis were cut off on both sides. The page is now hard-pinned to the screen width and the facts line truncates cleanly, so nothing runs off the edge. (Landscape, iPad, and Mac were already fine.)
- **What you watch lands in Continue Watching, and remembers where you stopped.** The iPhone, iPad, and Mac player never told the engine your playback position, so nothing showed up in Continue Watching and resume did nothing. It now reports progress to the engine the same way Apple TV does.
- **Movie pages no longer show the Watch / Quality / Sources controls twice.** The hero already has them, so the source list below now shows just the grouped per-add-on sources.
- **Ratings, logos, and backdrops now appear for TMDB-catalog titles.** On Home, Discover, and Library, titles from a TMDB catalog (including everything in Continue Watching) showed no rating and no backdrop, because the hero looked for that art before your add-ons had finished loading and never tried again. It now refreshes once add-ons are ready, matching Apple TV.
- **The featured hero shows one clean backdrop.** It used to layer a sharp still over a blurred copy of the same image, which read as two overlapping pictures. It is now a single full-bleed backdrop.
- **Your theme color sticks.** Changing the accent color and reopening the app reset it to the default; the chosen color now persists across relaunches.
- **Sharper video.** The player had been forcing a low-quality "fast" scaling profile that softened upscaled video; that override is gone, restoring the crisp image from the 0.1.6 build.

### Notes

- Still sequenced for the next build: surfacing the embedded server's log in Settings to pin down the streaming server dying on some devices, in-player next/previous episode, an HTTP/HLS quality selector, a Continue Watching "Details" option, a startup animation on iPhone/iPad/Mac to match Apple TV, and the rest of the planned fixes.

## 0.3.0 beta 13 (prerelease) - 2026-06-14

The build that fixes "no sources", plus the macOS player and the featured hero.

### Fixed

- **Titles find their sources again, on iPhone, iPad, and Mac.** This was the big one: opening an episode (or a movie) often showed "no sources" even with stream add-ons installed and working, because the app was never actually asking the add-ons. When a series was already loaded, tapping an episode skipped the stream request entirely, and movies leaned on a fragile auto-guess. Both now request the right streams every time, so a title that has sources shows them. Game of Thrones S1E1 went from nothing to over 1,800 sources across every installed add-on.
- **The macOS player works.** It crashed the instant you pressed Play (a missing internal dependency once the player was lifted to fill the window), and the "play a link" dialog drew on top of it. The player now opens full-window inside the app, plays, and closes cleanly without resizing the window, with the same controls and engine as Apple TV.
- **The featured hero shows the whole backdrop.** On a wide Mac window the hero art was either zoomed into a sliver or boxed in by bars. It now shows the full still over a soft blurred fill, so nothing important is cut off, and the detail page got a taller, less-cropped band.
- **Shows display their logo as the title.** Where logo artwork exists, the hero uses the show's logo (Game of Thrones and friends) instead of plain text, and it appears right away.
- **"No sources" explains itself.** When nothing loads, the screen now says whether each add-on returned nothing, errored, or whether no stream add-on responded at all, and what to check, instead of a generic dead end.

### Notes

- Still sequenced for upcoming builds: the hero reading ratings and logos for every title from the engine, a translucent top bar so the backdrop flows under it, in-player next/previous episode, an HTTP/HLS quality selector, and the rest of the planned fixes.

## 0.3.0 beta 12 (prerelease) - 2026-06-14

The real fix for the streaming server dying, plus Continue Watching metadata.

### Fixed

- **The streaming server no longer dies seconds after launch (issue #56).** This was a crash, not a memory problem: it happened on an 8 GB iPhone with the torrent cache barely touched. Our embedded server starts a small reverse proxy on port 11471 so the older web UI can load over a loopback origin, and that proxy's listen() raised an unhandled EADDRINUSE error event when a previous instance still held the port (a fast relaunch, or force quit then reopen), which crashed the whole node runtime and took the streaming server down with it. The native iPhone, iPad, and Apple TV apps have no web UI, so they no longer start that proxy at all, and it now handles the error where it does run. The server otherwise runs the same configuration Stremio runs (an earlier attempt to disable its HTTPS and transcode subsystems was the wrong lead and has been reverted).
- **Continue Watching titles now show their details in the featured hero.** A title carried in from Continue Watching used to appear in the rotating hero with just its name and a Play button, no rating, year, genres, or synopsis. The hero now fetches that metadata up front, so it is ready before the title rotates into view.

## 0.3.0 beta 10 (prerelease) - 2026-06-14

More quality fixes, plus a dedicated macOS pass.

### Fixed

- **Finished titles now leave Continue Watching.** The player never told the engine a title was watched, so movies and episodes lingered in Continue Watching at their end position forever. It now marks a title watched at ~90% and, when a movie or the last episode finishes, removes it from the rail.
- **On macOS, closing the window quits the app.** Before, the red close button / Cmd-W left the app running headless with the streaming server still holding its port and no way to get the window back. Closing the last window now quits cleanly and shuts the server down.
- **Return submits on Mac.** Pressing Return in the password field or the streaming-server URL field now submits, instead of doing nothing.
- **Destructive red no longer reads as orange.** The Remove / Log Out / error red was warm enough to look like a leftover orange accent next to a cool theme; it is now a cooler red.
- **VoiceOver reads poster cards.** Each poster announces its title, that it opens details, and its watch progress.

### Notes

- Still sequenced for upcoming builds (each is a focused, separately-tested change): the macOS player presentation, in-player next/previous episode, an iPad/Mac wide-screen layout, engine thread-safety hardening, and the rest of the accessibility pass.

## 0.3.0 beta 9 (prerelease) - 2026-06-13

A big quality release. A check of layout, code, player, theming, server and accessibility found 97 issues; this build fixes their root causes and every crash.

### Fixed

- **The viewport clipping is fixed at the source, on every screen.** beta8 fixed Home/Discover/Library; the same root cause (a plain VStack inside a scroll view stretching to its widest row) still clipped the Profile editor, the "Who's watching?" picker, Search, and Sign In. All now pin to the screen width. The Add Profile screen, which rendered cut off on both edges, is verified correct on device.
- **The accent now fully recolors.** Button labels and on-accent text kept a warm/orange tint on top of any accent (the "still looks orange after switching to pink"). The on-accent ink is now derived from the accent itself, so a pink or blue theme is pink or blue throughout. Ember keeps its signature warm ink.
- **Two crashes removed.** Opening the Subtitles/Audio panel on a dual-track title, and any networking path that built a URL from a runtime value, are now guarded instead of force-unwrapped.
- **Sign-in is hardened further.** The signed-in flag is only written when it actually changes, closing the last path that could re-enter an observer (the class of bug behind the beta7 sign-in freeze).

### Notes

- This is the first of several quality-fix builds. Still to come: the macOS player presentation, in-player next/previous episode, marking titles watched so they leave Continue Watching, an iPad/Mac layout that uses the wider screen, and a full accessibility pass.

## 0.3.0 beta 8 (prerelease) - 2026-06-13

The one that fixes the phone. beta 7's real-device testing surfaced an app-freezing sign-in bug and a cluster of iPhone-only layout breakage, and this is the fix pass for all of it.

### Fixed

- **QR / link sign-in no longer freezes and crashes the app.** On iPhone and iPad, finishing a QR sign-in could hang the whole app (no buttons, the phone itself lagging) and then crash. Root cause: the sign-in handler wrote a value that re-triggered itself in an unbounded loop on the main thread. It now runs exactly once. (macOS was unaffected: it has no main-thread watchdog, which is why it only showed on the phone.)
- **Discover and Library no longer render shifted off the left edge.** On iPhone the whole screen (hero, filter chips, poster grid) could be pushed left and clipped on both edges, intermittently. The content column now pins to the screen width instead of stretching to its widest row. Verified on device.
- **The streaming server stops crashing seconds after launch on iPhone.** The embedded server was starting subsystems the phone build never needs (a second HTTPS server and its certificate stack), inflating its memory footprint until iOS killed it. The iPhone/iPad build now runs the same lean configuration the official Stremio iOS app uses.
- **The Add-ons screen and Streaming Server screen fit the phone.** They were using the 10-foot Apple TV screen inset and a fixed 1000pt-wide field, so content spilled off the edge and the "Remove" button was squeezed to one letter per line. They now use a phone-appropriate inset, the field fits, and the button keeps its width.
- **The featured hero no longer shows a flat black band** while its backdrop loads or if that image fails. It falls back to the poster art underneath.

### Notes

- "None of the add-ons returned a playable source": this means no streaming or debrid add-on is installed. Metadata-only add-ons do not provide playable streams. Install a stream or debrid add-on from the Stremio web or mobile app and it syncs down.

## 0.3.0 beta 7 (prerelease) - 2026-06-13

The one that actually plays. beta 6 shipped with a macOS player deadlock, and this fixes it.

### Fixed

- **The macOS player no longer freezes the whole app.** Starting a video could hang the entire app (spinning beachball, even Quit dead) and require a force-quit. Root cause: mpv's video-output thread set the layer's HDR/EDR flag via a blocking hop to the main thread _while holding the Metal layer lock_, exactly as the main thread tried to take that same lock to size the drawable, a hard deadlock at the first frame. The EDR flag now updates without blocking the render thread, so playback starts cleanly. Verified end-to-end (open → play → controls → close) with a real video stream.

## 0.3.0 beta 6 (prerelease) - 2026-06-13

A stability and polish pass over the native iPhone, iPad, and Mac apps, fixing the issues reported on beta 5.

### Fixed

- **The player can no longer trap you.** On a slow or dead source the controls used to auto-hide behind the spinner with no way out, so a stuck load meant force-quitting the app. There is now an always-present close button (and Escape on Mac) until playback starts, the controls stay on screen while loading, and every exit cleanly cancels in-flight work.
- **Torrent movies that hung at "loading" now start.** The player warms up a cold torrent (waiting for peers and the first few megabytes) before handing it to the engine instead of buffering forever, shows the live peer count while it does, and still fails over or errors out if the torrent is genuinely dead. The torrent prime also retries while the streaming server is still starting up.
- **Trailers play again.** The old in-app YouTube embed failed with "Error 153"; the Trailer button now opens the trailer reliably (and a real, non-YouTube trailer stream plays in the built-in player).
- **Settings no longer look unfinished.** The section cards use the app's dark surface and the accent colour instead of the system grey, on iPhone, iPad, and Mac.
- **The wordmark fits its pill.** The "StremioX" title in the Mac window bar no longer spills past its rounded background, and renders once instead of repeating.
- **A signed-out Home is now a real landing screen.** It shows the default Cinemeta catalogs with a full backdrop hero and rails, with the Sign In button still in place, instead of an empty "please sign in" page.
- **QR / link sign-in is safer.** A rejected or expired link code is rejected instead of flipping the app into a broken signed-in state.

### Changed

- **The featured hero is an ambient billboard.** It rotates through top titles on its own, never auto-selects or rings a catalog item, and pauses the moment you interact; tapping a poster just opens it.
- **Player polish toward Apple TV parity:** the Audio panel opens for any audio track (not only when there is more than one), and the screen stays awake during playback.

### Housekeeping

- Local builds now go to a single output location, so development builds stop registering several duplicate app copies with the system.

## 0.3.0 beta (prerelease) - 2026-06-13

The native iPhone, iPad, and Mac apps reach Apple TV parity, and VortX expands to desktop and Android. iPhone, iPad, and Mac now run the same native engine and libmpv player as VortX on Apple TV, with no web host.

### Added

- **Native iPhone, iPad, and Mac apps at Apple TV parity.** The cinematic detail page with the backdrop, the per-add-on source list with the two-level quality picker, full Settings (Profiles, Account, Playback, Streams, Streaming Server, Appearance, Audio and Subtitles, Subtitle Style), and a custom bottom tab bar so iPhone shows every tab instead of collapsing them into "More".
- **An interactive featured hero on Home, Library, and Discover.** It auto-rotates the top titles, shows the logo, rating, year, runtime, genres, and synopsis over the artwork, and plays a muted trailer behind it; tap a poster to feature it, tap again to open. Reduced-motion aware.
- **Trailers on every Apple device.** A Trailer button on the detail page and the muted in-hero autoplay; Apple TV plays trailers through the embedded server, iPhone, iPad, and Mac through an in-app player. (VortX only, not VortX Lite.)
- **Series done right on iPhone, iPad, and Mac.** Tapping an episode opens its own ranked source list with the quality picker; watched ticks, progress stripes, mark-watched (episode, season, whole series), a Resume S#E# button, and the first-unwatched season selected on open.
- **Torrents on Mac.** The Mac app bundles the streaming server, so it plays torrents, not just debrid and direct links.
- **Continue Watching one-tap resume** straight into the player at your saved position, poster long-press menus, Library type and sort filters, and grouped search with suggestions and a "play a link or magnet" entry.
- **Desktop (Windows, Linux, Mac) and Android in active development.** A native Tauri desktop app on the shared engine (detail page, ranked sources, the quality picker, and its own embedded torrent server) and an Android app scaffold.

### Fixed

- **macOS:** torrent and episode playback (the client now primes the streaming server before requesting a stream and carries add-on proxy headers); the window opens at a proper size and the player fills it in-app instead of a tiny floating panel; the keychain permission prompt is gone (the token is stored in a file on macOS); and the embedded server is shut down on quit instead of leaking.

## 0.2.49 (prerelease) - 2026-06-13

### Fixed

- Torrents play again, and the streaming server stops going offline. Auto-failover was leaving each tried torrent's engine running on the embedded server; a few hops piled up engines until the server's memory ballooned and it stopped responding, which broke torrent and direct-server playback until a relaunch. The player now cleanly shuts down a torrent's engine the moment it switches source, fails over, advances an episode, or closes, so only one runs at a time and the server stays healthy.
- App text size now actually changes, live. Settings, Appearance has a Smaller / Larger stepper (percent shown); it repaints the whole app immediately instead of doing nothing.
- Navigating into a title and back out no longer traps a tab. Returning to Search (or any tab) lands on its own page, not the detail page you opened earlier.
- Fake "4K" files are filtered out. A source that claims 4K (or 1080p) but is far too small to be real video is pushed below every genuine source, so a mislabelled tiny file is never auto-picked. Lower resolutions, where small files are normal, are left alone.

### Added

- Subtitle fine-size control. A Smaller / Bigger stepper in Settings and in the player's subtitle options nudges subtitle size around the chosen preset; the size follows your profile.
- The external-player handoff lists more players, and if none are detected it shows the full list so you can still pick the one you have.
- Header-gated add-on streams route through the embedded streaming server. Some add-ons front CDNs that only answer requests carrying a specific referer or browser identity and reject plain players; those streams now play by going through the same server-side proxy the official app uses. (VortX only; VortX Lite keeps the direct path.)
- Language-aware ranking. When a source clearly advertises a foreign audio language and you have a preferred audio language set, it ranks below a same-quality-tier source in your language, so a 1080p English source can be chosen over a 4K source in another language. Cached and your source-type order still come first.

## 0.2.48 - 2026-06-12

The 0.2.45 through 0.2.48 prereleases, consolidated.

### Added

- Auto-failover between sources. When a stream times out, keeps stalling, or dies before starting, the player hops to the next-best source on its own (up to four hops) and keeps your position, instead of dropping you at an error screen. A deliberate source pick or episode change resets the budget.
- Player settings panel. A gear button on the left of the control bar holds the player-wide tools: handoff of the playing stream to an installed external player app, a hardware/software decoder switch for clips whose video misbehaves, the playback info overlay, and the QR link share. The speed button now holds only speed.
- Live streams play properly. Live TV and event streams no longer end a few seconds in at each segment boundary: the player tunes its buffering for live playlists and reconnects over the brief gaps live providers produce. Contributed by [OrigamiSpace](https://github.com/OrigamiSpace).
- Subtitles from add-ons. The player's subtitles panel lists subtitles offered by your installed subtitle add-ons next to the file's embedded tracks; pick one and it loads on the spot, labelled with the add-on it came from.
- Swipe to navigate in the player. The remote's touch surface moves the selection across the controls and panels, exactly like the arrow presses.
- Source type priority in Settings, Streams. A reorderable list puts debrid, Usenet, torrent, or direct streams at the top (default Debrid, Usenet, Torrent, Direct). Your order is the top-level ranking key; cached streams get a strong boost within each type, so cached always beats uncached of the same type without overriding your order.
- Use add-on ranking order toggle. Passes stream order through unchanged, useful if a ranking add-on already sorts sources the way you want.
- Smarter ranking signals. Theatrical rips and fake upscales (CAM, telesync, screener families) sink below every legitimate stream and are labelled in the source list; AV1 video is demoted at 4K where the hardware cannot decode it; 3D releases, broadcast captures, and hardcoded-subtitle rips rank below clean releases; raw torrent health (seeder count) breaks ties within the torrent tier.
- Subtitle font choice. A new Modern style (clean sans with a thin outline and soft shadow) is the default; Classic keeps the previous heavier look. In Settings and in the player's subtitle options.
- App text size setting. UI text sits one step larger by default, and Settings, Appearance has a Smaller / Default / Larger control; takes effect after a relaunch.
- Languages follow the profile. Audio language, subtitle language, and the subtitle style belong to each profile, apply on switch, and sync across devices. Requested by [heinzgruber](https://github.com/heinzgruber).
- Profile edit guardrail. A profile with a PIN asks for that PIN before anyone else can edit it, so a kids profile cannot rename the parent profile or strip its PIN.
- Browse backdrops restored on all hardware. The moving artwork on the Home and catalog pages is no longer suppressed on the Apple TV HD; only the player-side buffers and animation rate remain lighter on that model.

### Fixed

- Add to Library genuinely works now. The save action was silently doing nothing (a wrong key when reading the page state), which is why no profile could save. Both the save and the immediate button update now happen everywhere.
- Stream ranking stops picking failures. Cached debrid streams no longer lose to uncached torrents of the same quality; cache tags are detected across every major add-on's format, including a variation-selector emoji form that previously never matched; uncached results that resolve through a debrid are no longer mistaken for cached ones; and debrid streams with unbracketed tags no longer fall into the direct tier and lose to raw torrents.
- The Watch button tells the truth. An explicit resolution in the name beats marketing tokens, so a 1080p encode of a UHD disc no longer reads or ranks as 4K, and the label carries the full picture, like "Watch in 4K · HDR · Remux", derived from the exact stream it plays.
- Streams that require special request headers now play. Some add-ons front servers that reject requests without a specific referer or browser identity; the player sends the headers the add-on declares, the same way the official clients do. Fixes "This source didn't load" on add-ons whose streams play fine elsewhere.
- Subtitles can no longer silently vanish. Both subtitle styles name fonts bundled with the app; naming a system-only font could fail on some devices and render no subtitles at all.
- The Continue Watching long-press menu is back on secondary profiles, and removing a title there touches only that profile's own history, never the main account's library.
- The detail page stays inside the TV-safe area. On TVs that crop the picture edges (overscan), the top of the detail page could be cut off; content now respects the safe margins while the backdrop artwork still fills the screen.
- Two rare crash paths in the player and engine teardown are hardened: a remote-control event arriving at the exact moment the player closes, and an engine event racing app shutdown, can no longer touch freed memory.

### Performance

- Ranking patterns compile once and each stream's score is computed once and remembered; a long source list re-ranked on every refresh had been doing thousands of pattern compilations on the thread that drives the remote. Detail pages also stop re-ranking on every periodic progress save, and an idle sources panel does no work at all.

### Changed

- The CJK subtitle font is trimmed to its practically-used coverage: 7.6 MB instead of 16 MB, with identical rendering for real-world subtitles. Every build gets smaller, and every build keeps full CJK subtitle support.
- Vendor downloads in the build script are now checksum-pinned, so a tampered or corrupted dependency fails the build instead of shipping.

## 0.2.44 - 2026-06-11

### Fixed

- Torrents no longer take the streaming server down. A torrent streams from the local server, which already buffers the file, so the player's large read-ahead was double-buffering it in memory until the system killed the app. Read-ahead is now sized to the source: small for local torrent playback, full for debrid and direct streams.

### Added

- Automatic performance mode for older Apple TVs. The app detects a memory-constrained Apple TV (the Apple TV HD) and switches to a lighter path on its own so the remote stays responsive: the play head updates less often, the moving backdrop is dropped on browse, and buffers are kept tight. Every Apple TV 4K is unaffected. Settable by hand under Settings, Appearance, Performance.

### Changed

- VortX Lite now has its own app identity. Installing 0.2.44 Lite over the previous Lite build creates a fresh app rather than updating in place. The main VortX build is unaffected.

## 0.2.43 - 2026-06-11

### Added

- Watch Now picks the genuinely best source. Ranking now weighs file size (a bitrate proxy) and lossless audio (Atmos, TrueHD, DTS-HD), so it stops settling for a basic 4K from whichever add-on answered first.
- Smooth, predictable scrubbing. Holding to seek glides across the timeline at an even pace instead of jumping by varying amounts.

### Fixed

- Audio reaches the TV and soundbars over HDMI eARC. The player now claims a movie-playback audio session, which fixes setups with no sound and lets multichannel audio reach a receiver.
- In Settings and the profile editor, pressing Down moves to the next row even when the focused item sits off to one side.

### Changed

- The slimmer Apple TV build is now StremioX Lite (it was StremioX Direct).

## 0.2.41 - 2026-06-11

A large consolidated release.

### Added

- Add to Library and Watch Later from any movie or series page and from Continue Watching.
- A Details action in the Continue Watching long-press menu.
- A stream-link QR code in the player to keep watching on your phone.
- A richer source list with size and quality per source, capped per add-on so one provider cannot bury the rest.
- An HDR and Dolby Vision compatibility toggle for displays that show a remux green or purple.

### Fixed

- Add-on torrents now receive the same TCP and TLS trackers as pasted magnets, so they can find peers where plain UDP discovery is blocked.
- The sources panel no longer freezes the player when opened.
- No more brief home screen flash before the profile picker on launch.
- Marking a whole series unwatched clears every episode tick.

## 0.2.35 - 2026-06-11

### Added

- A Direct Links Only mode and a separate lighter build (later renamed Lite) for debrid and direct links only.
- Per-series quality memory, so a series reopens in the quality you last played.
- HTTPS torrent trackers for peer discovery without UDP.

### Fixed

- Binge auto-next stays on the same release group, so quality never jumps mid-season.

## 0.2.24 to 0.2.27 - 2026-06-11

### Added

- Seamless watching: Continue Watching resumes the exact stream and position, the next episode is preloaded and warmed before the credits, and the embedded server wakes itself after sleep.
- A Relaunch button in Settings, playback speed, a live playback-info overlay, and a richer source picker.
- Paste any link to play it (magnet, direct URL, resolved debrid or usenet).

### Changed

- Profile PINs are stored as a salted hash and never shown.
- The update checker rechecks on a sensible schedule and surfaces new releases in Settings.

## 0.2.0 to 0.2.23 - 2026-06-09 to 2026-06-10

### Added

- The native Apple TV client on the engine: Home, Discover, Library, Detail, the full per-add-on source list, Search, and add-on management.
- Skip intro and outro from crowd-sourced timestamps merged with the file's chapters.
- The cinematic full-bleed redesign and the living backdrop on Home, Discover, and Library.
- The two-level quality picker and ranked Watch Now with instant preloaded auto-play next.
- Profiles: a "Who's watching?" picker, per-profile themes and history, an optional PIN, and per-profile accounts.
- Real HDR and Dolby Vision output, and the embedded streaming server for torrents.
- Brand identity, an animated splash, and QR sign-in.

### Fixed

- A device crash while a popular title's large source list loaded.
- A crash a fixed number of seconds into heavy 4K playback.

## 0.1.7.5 to 0.1.7.15 - 2026-06-08 to 2026-06-09

The player foundations.

### Added

- Smart audio and subtitle selection, language-grouped track pickers, subtitle styling and sync, and bundled fonts for every script.
- Long-press library menus, in-player source switching, and player auto-recovery on a stall.
- Eight accent themes plus a true-black OLED mode.
- Skip intro and outro from chapter markers, a seekable scrubber with hold-to-seek, and a screensaver hold-off during playback.
