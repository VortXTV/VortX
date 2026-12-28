import Foundation

@main enum EpisodeEndPromptWiringTests {
    static func main() throws {
        var failures = [String]()
        func read(_ file: String) -> String {
            (try? String(contentsOfFile: "app/" + file + ".swift", encoding: .utf8)) ?? ""
        }
        func check(_ result: Bool, _ message: String) { if !result { failures.append(message) } }
        let touch = read("Sources/PlayerScreen"), tv = read("SourcesTV/TVPlayerView")
        let settings = read("SourcesShared/EpisodeEndControls")
        let sources = read("SourcesShared/FailedEpisodeSources")
        let model = read("SourcesShared/CoreModels")
        check(sources.contains("self = video.preview(showTitle: visibility.title, showOverview: visibility.overview, showArtwork: visibility.artwork)")
              && model.contains("var copy = self\n        if !showTitle { copy.title = nil }\n        if !showOverview { copy.overview = nil }\n        if !showArtwork { copy.thumbnail = nil }\n        return copy"),
              "A redacted next episode must preserve provider restrictions")
        for (name, player, preferences) in [("Touch", touch, read("SourcesiOS/iOSSettingsView")),
                                            ("TV", tv, read("SourcesTV/SettingsView"))] {
            check(preferences.contains("EpisodeEndSettings("), "\(name) playback settings")
            check(player.contains("ticket.preview(") && settings.contains("EpisodeEndPreview(") && !player.contains("private var nextEpisodeLabel:"),
                  "\(name) project every visible or spoken field through one privacy policy")
            check(player.contains("episodeEndTicket") && player.contains("allowsWholeEpisodeChoices") &&
                  player.contains("episodeEndPreferences") && player.contains("episodeEndAutoplay"),
                  "\(name) current player, owner, route and autoplay")
            check(player.contains("chooseNextEpisodeSource(") && player.contains("chooseEpisodeSources?(request) == true") &&
                  player.contains("request.admits(episode: episodeSwitchGeneration, source: sourceSwitchGeneration)"),
                  "\(name) exact explicit source destination")
            check(player.contains("!episodeEndAutoplay") && player.contains("guard episodeEndAutoplay") &&
                  player.contains("!sleepAtEpisodeEnd && !upNextSuppressed && episodeEndAutoplay"),
                  "\(name) EOF, armed prefetch and buffered advance agree")
            check(player.contains("reason: \"watch credits\"") && player.contains("AutoSkipCountdownPolicy.cancel") &&
                  player.contains("nextSourceJoin?.withdraw()"), "\(name) cancel prefetch and skip")
        }
        check(touch.contains("chooseSource:") && touch.contains("skipReduceMotion ? .identity") &&
              touch.contains("accessibilityHint("), "Accessible reduced-motion touch actions")
        check(tv.contains("\"up-next.source\"") && tv.contains("upNextAction.moved(") &&
              tv.contains("case .source:") && tv.contains("preview.spoken"), "TV visible, spoken and remote controls")
        check(settings.contains("PlayerAutomaticCaptionChoice.preferenceProfile(") &&
              settings.contains("SpoilerBlurSetting.isEnabled") && settings.contains("SourcePreferences.spoilerSafeKey"),
              "Local viewer ownership and existing spoiler controls")
        check(settings.contains("PosterImageLoader.cached(") && !settings.contains("PosterImageLoader.load(") &&
              !settings.contains("AsyncImage("), "Artwork performs no network reads")
        check(sources.contains("init?(next:") && sources.contains("request.target.index(in: rows)") &&
              sources.components(separatedBy: "suppressPreferenceAutoPlay: true").count == 3 &&
              sources.contains("request.preview"), "Exact source page, safe details, no automatic playback")
        for file in ["SourcesShared/DevicePlaybackMemory", "SourcesShared/SettingsBackup"] {
            check(read(file).contains("\"vortx.local.episodeEnd.v1.\""), "Local-only owner retirement in \(file)")
        }
        if !failures.isEmpty {
            failures.forEach { print("FAIL \($0)") }
            exit(1)
        }
        print("PASS episode end settings, source handoff, cancellation and accessibility wiring")
    }
}
