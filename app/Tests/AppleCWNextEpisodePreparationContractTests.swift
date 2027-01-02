import Foundation

/// Source-level receipt for the CW/direct-resume prewarm handoff. This is intentionally independent of an
/// engine/provider fixture: it protects the launch contract that otherwise silently leaves PlayerScreen's
/// `warmNextIfNeeded` guard with a nil callback.
@main
enum AppleCWNextEpisodePreparationContractTests {
    static func main() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let iosRoot = read(root.appendingPathComponent("app/SourcesiOS/iOSRootView.swift"))
        let detail = read(root.appendingPathComponent("app/SourcesiOS/iOSDetailView.swift"))
        let preparer = read(root.appendingPathComponent("app/SourcesiOS/iOSNextEpisodePreparer.swift"))
        expect(iosRoot.contains("warmNextEpisode: item.warmNextEpisode"), "CW cover forwards prewarm callback")
        expect(iosRoot.contains("let preparer = iOSNextEpisodePreparer()"), "CW owns a launch-local provider scope")
        expect(iosRoot.contains("appleCWNavigationMeta(for: item.id, streamID: entry.videoId)"), "late metadata uses request-owned CW alias inventory")
        expect(iosRoot.contains("ProfileStore.shared.activeID == pid") && iosRoot.contains("account.credentialBoundaryGeneration == accountBoundary"), "CW fences profile and account changes")
        expect(iosRoot.contains("cancelNextEpisodePreparation") && iosRoot.contains("item.cancelNextEpisodePreparation?()"), "player teardown cancels its launch owner")
        expect(detail.contains("@StateObject private var nextEpisodePreparer = iOSNextEpisodePreparer()"), "detail uses the same reusable preparer")
        expect(preparer.contains("never dispatches `loadMeta`") && !preparer.contains("core.loadMeta")
            && !preparer.contains("loadEnginePlayer"), "preparation leaves current meta and source identity unchanged")
        expect(preparer.contains("SeriesSourceSticky.snapshot") && preparer.contains("desiredAudioLanguage: choice.audioLanguage")
            && preparer.contains("preserveChosenRelease: true"), "sticky addon, language, and release are retained")
        expect(!preparer.contains("prepareWarmTorrentEngine(") && !preparer.contains("iOSResolveRankedEpisodeCandidate(")
            && preparer.contains("EpisodePreparationSelection(best)"), "CW preparation selects without provider resolution")
        expect(preparer.contains("withTaskCancellationHandler") && preparer.contains("task.cancel()"), "parent cancellation stops owned provider work")
        expect(preparer.contains("selection.speculativeURL == url") && preparer.contains("guard admitted() else { return nil }"),
               "preparation checks transport authority and source ownership")
        expect(preparer.contains("stale after remux readiness") && preparer.contains("attachment?.abandon"), "late remux admission abandons its handle")
        countedOwnershipCoordinatorTests()
        upNextPreparedPickContract(root: root, iosRoot: iosRoot)
        print("ALL PASS")
    }

    /// Apple TV: the player keeps its prepared next episode for Continue Watching "Up next", and Home starts it
    /// directly under the same profile, PIN and Kids rules, one start at a time.
    private static func upNextPreparedPickContract(root: URL, iosRoot: String) {
        let tv = read(root.appendingPathComponent("app/SourcesTV/TVPlayerView.swift"))
        let home = read(root.appendingPathComponent("app/SourcesTV/HomeView.swift"))
        let phone = read(root.appendingPathComponent("app/Sources/PlayerScreen.swift"))

        // Persisted from the player, with the facts the start is checked against.
        let persist = body(of: "private func persistPreparedPick(", in: tv)
        expect(persist.contains("PreparedEpisodePickStore.record(PreparedEpisodePick("),
               "Apple TV keeps its prepared next episode for Up next")
        expect(persist.contains("PreparedEpisodePickPolicy.isPersistable(")
            && persist.contains("nativeUsenetLease != nil"),
               "a link owned by the player's own lease is never kept past exit")
        expect(persist.contains("supplyingAddon:") && persist.contains("watchedClass: choice.watchedClass?.rawValue")
            && persist.contains("stickyResolution: choice.resolution"),
               "the pick records the watched supplier, class and resolution floor for the keep-source check")
        expect(persist.contains("preparedForKids: kidsAtRank") && persist.contains("kidsAtRank == ProfileStore.activeIsKids()"),
               "the pick records the Kids setting it was ranked under, unchanged across the ranking")
        expect(persist.contains("!leftPlayback") && persist.contains("playbackMutationTarget.stillOwnsCurrentContext(core: core)"),
               "only the player that still owns its profile writes a pick")
        expect(tv.contains("persistPreparedPick(") && tv.contains("kidsAtRank"),
               "the ready value is kept with the Kids setting captured before ranking")

        // Thirty-minute freshness: never consumed stale, prepared again once in the credits window.
        expect(tv.contains("let preparedAt: Date"), "the prepared value carries its wall-clock age")
        let play = body(of: "private func play(episode v: CoreVideo", in: tv)
        expect(play.contains("PreparedEpisodeAttemptPolicy.preparedValueIsFresh(preparedAt: pre.preparedAt"),
               "an advance never consumes a prepared value older than thirty minutes")
        let preload = body(of: "private func preloadNextIfNeeded()", in: tv)
        expect(preload.contains("preloadPolicy.preparedValueExpired(for:")
            && preload.contains("keepPersistedPick: true"),
               "an expired value is dropped in session while its Up next pick stays for the re-mint rule")

        // Retirement: exit keeps the pick, a consumed or changed preparation retires it.
        expect(tv.contains("invalidateNextEpisodePreparation(reason: \"playback exit\", keepPersistedPick: true)")
            && tv.contains("invalidateNextEpisodePreparation(reason: \"player view disappeared\", keepPersistedPick: true)"),
               "leaving the player keeps the pick for Up next")
        expect(tv.contains("invalidateNextEpisodePreparation(reason: \"episode switch\", keepPersistedPick: true)"),
               "a cold advance keeps the pick, as on iPhone")
        expect(tv.contains("invalidateNextEpisodePreparation(reason: \"accepted manual source\")")
            && tv.contains("invalidateNextEpisodePreparation(reason: \"watched source class changed\")"),
               "a manual source or class change retires the pick")
        expect(body(of: "private func consumePreparedEpisode(", in: tv).contains("removePersistedPreparedPick()"),
               "a consumed value retires its pick, so a failed advance resolves cold")
        let invalidate = body(of: "private func invalidateNextEpisodePreparation(", in: tv)
        expect(invalidate.contains("if !keepPersistedPick { removePersistedPreparedPick() }"),
               "every other invalidation retires the pick")
        let remove = body(of: "private func removePersistedPreparedPick()", in: tv)
        expect(remove.contains("!leftPlayback") && remove.contains("playbackMutationTarget.stillOwnsCurrentContext(core: core)"),
               "a pick is retired only under the profile that wrote it")

        // Home starts the pick directly, decided at the press.
        expect(!home.contains("LastStreamStore.logResume(\"upNext\", libraryId: item.id, profileID: pid); return nil"),
               "Up next no longer always opens the detail page")
        // The press decision takes the series' current choice and the active Kids setting whole: the shared
        // policy runs both checks (PreparedEpisodePickStoreTests), and its Kids argument is not optional.
        let entry = squeezed(body(of: "private func preparedUpNextEntry(", in: home))
        let phoneEntry = squeezed(body(of: "private func iOSPreparedUpNextEntry(", in: iosRoot))
        for entry in [entry, phoneEntry] {
            expect(entry.contains("let sticky = SeriesSourceSticky.currentSnapshot(for: item.id)"),
                   "The Up next card reads the series' live source choice, not a frozen ranking context")
            expect(entry.contains("PreparedEpisodePickPolicy.upNextDecision( pick: pick, seriesID: item.id,"),
                   "The Up next card runs the shared Up next decision for this series")
            expect(entry.contains("choice: PreparedEpisodePickPolicy.KeepSourceChoice( addon: sticky.addon, "
                    + "bingeGroup: sticky.bingeGroup, audioLanguage: sticky.audioLanguage, resolution: sticky.resolution, "
                    + "watchedClass: sticky.watchedClass?.rawValue, installation: sticky.installation, "
                          + "measuredResolution: sticky.measuredResolution, displayedHeight: sticky.displayedHeight ),")
                   && entry.contains(".admitsPick(pick, choice: sticky)"),
                   "The Up next card passes the whole keep-source choice: add-on, release, language, resolution floor and class")
            expect(entry.contains("activeIsKids: ProfileStore.activeIsKids()"),
                   "The Up next card passes the active profile's Kids setting")
            expect(!entry.contains("stickyMatches:") && !entry.contains("activeIsKids: nil"),
                   "The Up next card never decides the keep-source match itself or skips the Kids check")
        }
        let start = body(of: "private func startPreparedUpNext(", in: home)
        expect(!start.contains("openDetails(") && squeezed(start).contains(
            "guard preparedUpNextEntry(item, profileID: pid) == rendered else { resolveResume(item) return }"),
               "TV resolves a stale pick once for the same card without opening the episode list")
        expect(squeezed(iosRoot).contains(
            "guard let upNext = iOSPreparedUpNextEntry(for: item, profileID: pid) else { return await resolveFresh() }"),
               "iPhone and iPad resolve a missing prepared pick from the same card")
        expect(start.contains("let lock = currentProfileLock()")
            && body(of: "private func currentProfileLock()", in: home).contains(
                "PreparedEpisodePickPolicy.ProfileLock(profileID: profile.id, pin: profile.pin, isKids: profile.isKids)"),
               "the press captures the profile, PIN and Kids state")
        expect(start.contains("preparedUpNextEntry(item, profileID: pid) == rendered"),
               "the pick is decided again at the press, not only when the card rendered")
        let started = body(of: "private func startRemembered(", in: home)
        expect(started.contains("await bridge.awaitCWLaunchEpisodes(for: item.id,")
            && started.contains("isCurrent: launchIsCurrent") && !home.contains("private func prefetchEpisodes("),
               "the TV press uses the current request and committed metadata instead of polling")
        expect([started, iosRoot].allSatisfy { $0.contains("sourceReady: {") && $0.contains(".preparedRow(in:") },
               "prepared launches check the selected source as well as the episode inventory")
        expect(occurrences(of: "upNextStartIsCurrent(", in: started) >= 4,
               "the profile, PIN and Kids state are checked again after every wait")
        let admitted = body(of: "private func upNextStartIsCurrent(", in: home)
        expect(admitted.contains("PreparedEpisodePickPolicy.admitsUpNextStart(")
            && admitted.contains("pickerOwed: profiles.needsPicker")
            && admitted.contains("playerPresented: presenter.request != nil"),
               "the start waits for an owed picker or PIN and never runs beside another player")

        // Both touch/Mac presenters pass this check through every await and run it again before presentation.
        let pending = squeezed(body(of: "private struct iOSContinueWatchingStart", in: iosRoot))
        expect(pending.contains("PreparedEpisodePickPolicy.ProfileLock(profileID: profile.id, pin: profile.pin, isKids: profile.isKids)")
            && pending.contains("profiles.activeID == profile.id")
            && pending.contains("pickerOwed: profiles.needsPicker")
            && pending.contains("PreparedEpisodePickPolicy.admitsUpNextStart("),
               "a pending iOS Up next press rechecks the profile, PIN, Kids state and picker")
        expect(pending.contains("SeriesSourceSticky.currentSnapshot(for: item.id)")
            && pending.contains("SeriesSourceSticky.admits(choice)"),
               "a pending iOS Up next press rejects a changed keep-source choice")
        for (marker, player) in [("private func handleContinueWatchingTap(", "player"),
                                ("private func resumeLibraryContinueWatching(", "downloadPlayer")] {
            let caller = squeezed(body(of: marker, in: iosRoot))
            let capture = caller.range(of: "let start = iOSContinueWatchingStart(for: item, profiles: profiles)")
            let task = caller.range(of: "Task { @MainActor in")
            expect(capture != nil && task != nil && capture!.lowerBound < task!.lowerBound,
                   "Home and Library capture the choice at the press, before work can suspend")
            expect(caller.contains("start.isCurrent(profiles: profiles, playerPresented: " + player + " != nil)")
                && caller.contains("stillCurrent: stillCurrent ) guard stillCurrent() else { return }"),
                   "Home and Library reject stale results both inside direct resume and before presentation")
        }
        let resume = squeezed(body(of: "private func iOSDirectResume(", in: iosRoot))
        expect(resume.contains("await CWResume.resolvedURL(for: entry) guard stillCurrent()")
            && resume.contains("await account.resumeOffset(for: meta) guard stillCurrent()")
            && resume.contains("if needsLaunchMetadata { core.loadMeta(")
            && resume.contains("if needsLaunchMetadata || startsPreparedUpNext {")
            && resume.contains("await core.awaitCWLaunchEpisodes(for: item.id,")
            && resume.contains("guard stillCurrent(), !Task.isCancelled, ProfileStore.shared.activeID == pid,")
            && !resume.contains("await Task.sleep(for: .milliseconds(250))")
            && resume.contains("account.credentialBoundaryGeneration == accountBoundary else { return nil } return iOSPlayerLaunch("),
               "link refresh, resume lookup and episode loading all recheck the press before launching")

        // iPhone, iPad and Mac record the same facts.
        let phonePersist = body(of: "private func persistPreparedPick(", in: phone)
        expect(phonePersist.contains("preparedForKids: kidsAtRank")
            && phonePersist.contains("kidsAtRank == ProfileStore.activeIsKids()")
            && phonePersist.contains("PreparedEpisodePickPolicy.isPersistable("),
               "the iPhone, iPad and Mac pick records its Kids setting and skips lease-owned links")
    }

    /// The text of the declaration that starts at `marker`, through its matching closing brace.
    private static func body(of marker: String, in source: String) -> String {
        guard let start = source.range(of: marker) else { return "" }
        guard let open = source[start.upperBound...].firstIndex(of: "{") else { return "" }
        var depth = 0
        var index = open
        while index < source.endIndex {
            let character = source[index]
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 { return String(source[start.lowerBound ... index]) }
            }
            index = source.index(after: index)
        }
        return ""
    }

    /// The source with every run of whitespace made one space, so a pinned call reads the same however it wraps.
    private static func squeezed(_ source: String) -> String {
        source.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }
    /// Pure executable model of the two resources acquired across awaits. This protects the lifecycle rule
    /// independent of network/media frameworks: cancellation after either acquisition must clean it once;
    /// replacement must not let an old owner cancel a future owner.
    private static func countedOwnershipCoordinatorTests() {
        final class Counted { var releases = 0; func release() { releases += 1 } }
        final class Owner {
            var generation = 0; var lease: Counted?; var remux: Counted?
            func replace() { cancel(generation); generation += 1 }
            func cancel(_ owner: Int) {
                guard owner == generation else { return }
                lease?.release(); lease = nil; remux?.release(); remux = nil
            }
            func attachLease(_ resource: Counted, owner: Int) { if owner != generation { resource.release() } else { lease = resource } }
            func attachRemux(_ resource: Counted, owner: Int) { if owner != generation { resource.release() } else { remux = resource } }
        }
        let owner = Owner(); let lease = Counted(); let remux = Counted()
        owner.attachLease(lease, owner: 0); owner.replace()
        expect(lease.releases == 1, "parent cancellation cleans lease exactly once")
        owner.attachRemux(remux, owner: 0)
        expect(remux.releases == 1, "stale remux is cleaned without touching future scope")
        let currentRemux = Counted(); owner.attachRemux(currentRemux, owner: 1); owner.cancel(1)
        expect(currentRemux.releases == 1, "current owner cleans remux exactly once")
    }
    private static func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    private static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        guard value() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
        print("PASS: \(message)")
    }
}
