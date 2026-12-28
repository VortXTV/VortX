import Foundation

@main
enum WholeEpisodeWiringTests {
    static func main() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOfFile: "app/" + path + ".swift", encoding: .utf8)
        }
        var failures: [String] = []
        func check(_ result: Bool, _ name: String) {
            if !result { failures.append(name) }
        }
        for (detail, settings, player) in [
            ("SourcesiOS/iOSDetailView", "SourcesiOS/iOSSettingsView", "Sources/PlayerScreen"),
            ("SourcesTV/DetailView", "SourcesTV/SettingsView", "SourcesTV/TVPlayerView")
        ] {
            let page = try source(detail), preferences = try source(settings), play = try source(player)
            check(page.contains("WholeEpisodeControls(") && page.contains("WholeEpisodeActions(") &&
                  page.contains("revealAllEpisodes") &&
                  (page.contains(".present(page.episodes, reveal:") || page.contains("!hidden.contains($0.id)")) &&
                  page.contains(".labeledTitle("), detail + " visible labels, undo and reveal")
            check(page.contains("All episodes in this season are hidden."), detail + " hidden-season explanation")
            check(play.contains("disarmBingePrefetch(owner: owner, reason: \"episode target changed\""), player + " retire only owned preload")
            check(preferences.contains("WholeEpisodeSettingsLink("), settings + " independent settings")
            check(play.contains("private var automaticEpisodeRoute:") &&
                  play.components(separatedBy: "route: automaticEpisodeRoute").count >= 5,
                  player + " same release gate for advance, prepare, join and buffer")
            check(play.contains("automaticEpisodeRoute.next") && play.contains("playDisplayedNextEpisode()") &&
                  play.contains("requestManualEpisodeNavigation(.next)"), player + " Up Next vs manual navigation")
            check(play.contains("privatePlayback == nil && downloadedPlayback == nil && playbackQueueToken == nil") &&
                  play.contains("!partyLobby.connected") && play.contains("!watchPartySleepHold"), player + " protected routes")
        }
        let device = try source("SourcesShared/DevicePlaybackMemory")
        check(device.contains("\"vortx.wholeEpisodes.\""), "device sign-out, account adoption and profile-deletion purge")
        let shared = (try? source("SourcesShared/WholeEpisodeControls")) ?? ""
        check(shared.contains("PlayerAutomaticCaptionChoice.preferenceProfile(") &&
              shared.contains("!core.playerActive") && shared.contains("target.stillOwnsCurrentContext") &&
              shared.contains("hasScheduledVideos != true"), "current non-kids owner and exact series at edit")
        check(shared.components(separatedBy: ".sheet(item: $presented)").count == 3,
              "settings sheets freeze viewer and series at activation")
        let tv = try source("SourcesTV/DetailView")
        check(tv.contains(".onChange(of: hiddenEpisodeIDs)") && tv.contains("if presenter.request == nil { refreshEpisodePage() }") &&
              tv.contains("pendingFocusEpisode?.videoID ?? focusedEpisode") && tv.contains("seasonFocusRequest &+= 1"),
              "restore filtered grid and retire hidden pending focus on dismissal")
        if !failures.isEmpty {
            failures.forEach { print("FAIL \($0)") }
            exit(1)
        }
        print("PASS whole-episode wiring")
    }
}
