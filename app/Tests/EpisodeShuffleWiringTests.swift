import Foundation

/// Keep both Detail entry points on the same admission rules and the existing confirmed direct-source path.
@main enum EpisodeShuffleWiringTests {
    static func main() throws {
        func source(_ file: String) throws -> String {
            try String(contentsOfFile: "app/\(file).swift", encoding: .utf8)
        }
        var failures = [String]()
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }
        let admission = try source("SourcesShared/RandomPickPreview")
        let browser = try source("SourcesShared/PlayerBrowserView")
        let remote = try source("SourcesShared/PlayerBrowseMenu")
        for file in ["SourcesiOS/iOSDetailView", "SourcesTV/DetailView"] {
            let page = try source(file)
            check(page.contains("EpisodeShuffleButton(season: season") && page.contains("randomEpisodeShuffle = shuffle"),
                  "\(file) pick from the season selector")
            check(page.contains("randomEpisodeSession.selectEpisode(") && page.contains("shuffle.candidates(")
                    && page.contains("shuffle.permits("), "\(file) refresh eligibility and recheck the queued video")
            check(page.contains("shuffle: randomEpisodeShuffle?.choice") && page.contains("episodeShuffleNotice("),
                  "\(file) preview scope and recoverable empty state")
            check(page.contains("orderedEpisodes: (currentMeta.videos ?? []).orderedBySeasonEpisode")
                    && page.contains("suppressPreferenceAutoPlay: true"), "\(file) preserve natural order and source choice")
            check(page.contains("PrivatePlaybackOffer(stream: stream, url: url, sourceCurrent: current")
                    && page.contains("privatePlayback: session"), "\(file) keep the confirmed private player route")
        }
        check(admission.contains("index.hidden") && admission.contains("index.omitted")
                && admission.contains("snapshot.revision == store.revision") && admission.contains("profiles.active?.isKids == false"),
              "current viewer and label filters")
        check(admission.contains("core.effectiveWatchedVideoIDs(for:") && admission.contains("profiles.watchedVideoIds(forMeta:")
                && admission.contains("TraktEpisodeShadow.watchedVideoIDs("), "read only accepted viewer marks")
        check(admission.contains("Button(\"Choose a source\", action: onOpen)") &&
              admission.contains("shuffle == nil ? ticket.record.title : ticket.record.subtitle"),
              "no automatic private play and no spoiler title in the shuffle preview")
        check(browser.contains("showSort: true, canRank: snapshot.policy.canRank") &&
              remote.contains("policy.cycleEpisodeOrder()") && remote.contains("policy.navigation.order.label"),
              "touch, keyboard and remote player sorting")
        check(admission.contains("$0.labelScope.allows(meta.id)") && admission.contains("ReleaseAgenda.episodeHasAired("),
              "explicit provider flags and release gates")
        for file in ["Sources/PlayerScreen", "SourcesTV/TVPlayerView"] {
            let player = try source(file)
            check(player.contains("canShuffle: allowsWholeEpisodeChoices") &&
                  player.contains("guard let pick = playerBrowser?.pick(cell)"),
                  file + " private, queue, party and current source checks")
        }
        check(browser.contains("PlayerShuffleSheet(") && browser.contains("menu?.policy.confirmShuffle(")
                && browser.contains("activate(request.drawer, cell)") && remote.contains("shuffleRequest ="),
              "the in-player picker is preview first and reuses the admitted manual episode action")
        check(try source("SourcesTV/TVPlayerView").contains("playerBrowser?.shuffleRequest == nil"),
              "TV yields its exclusive remote catcher to shuffle controls")
        if !failures.isEmpty {
            failures.forEach { print("FAIL \($0)") }
            exit(1)
        }
        print("PASS both episode pickers, ordered navigation, viewer filters, guarded shuffles and private source path")
    }
}
