import Foundation

struct FixtureBoardRow { let items: [CoreMeta] }
struct FixtureMetaDetails { let meta: CoreMetaItem? }
struct FixtureVideo { let id: String; let season: Int?; let episode: Int? }
struct CoreMetaItem {
    let id: String
    let type: String
    var runtime: String? = nil
    var releaseInfo: String? = nil
    var videos: [FixtureVideo]? = nil
    var background: String? = nil
    var description: String? = nil
    var imdbRating: String? = nil
    var genres: [String]? = nil
}
enum HomeCacheCounters {
    static var selectionPasses = 0
    static var cardPasses = 0
}

@main
@MainActor
struct AppleHomePresentationCacheTests {
    static var checks = 0
    /// One instant for every fixture item. Stamping each item with `Date()` let a 1000-item build
    /// cross a second boundary, so later items ranked as more recent and pushed watch-0009 out of the
    /// 100-card window at random (reproduced by forcing the boundary at index 500).
    static let watchedAt = ISO8601DateFormatter().string(from: Date())
    static func expect(_ value: @autoclosure () -> Bool, _ label: String) {
        precondition(value(), label)
        checks += 1
    }
    static func item(_ index: Int, offset: Double = 10_000, poster: String? = nil) -> CoreCWItem {
        CoreCWItem(id: String(format: "watch-%04d", index), type: "movie", name: "Watch \(index)",
            poster: poster ?? "https://fixture.invalid/watch/\(index)",
            state: CoreLibState(timeOffset: offset, duration: 100_000, videoId: nil,
                lastWatched: watchedAt))
    }
    static func main() {
        let core = CoreBridge.shared
        core.usesNativeProfileState = false
        let profiles = ProfileStore.shared
        let profileID = UUID()
        profiles.activeID = profileID
        profiles.activeUsesEngineHistory = false
        profiles.active = UserProfile(id: profileID, usesEngineHistory: false,
            discovery: .init(continueWatchingSource: "local", continueWatchingWindow: "100"))
        core.nativeBinding = .init(profileID: profileID,
            credential: CredentialScopeRegistry.shared.capture(), sessionGeneration: UUID(), accountGeneration: UUID())
        UserDefaults.standard.reset()
        UserDefaults.standard.set("local", forKey: ContinueWatchingPreferences.sourceKey)
        UserDefaults.standard.set("100", forKey: ContinueWatchingPreferences.windowKey)
        let source = (0..<1000).map { item($0) }
        let home = ProductionHomePresentation(core: core, profiles: profiles)
        expect(home.continueWatchingRenderSnapshot.items.isEmpty
            && !home.continueWatchingSnapshot.intent.isCurrent(core: core, profiles: profiles),
            "newly mounted Home has no producer admission before a source refresh")
        home.overlayHistory.accept([:], owner: profileID) { (cw: source, library: source) }
        home.refreshContinueWatchingPresentation()
        expect(home.continueWatchingRenderSnapshot.items.count == 100, "production Home cache preserves the selected 100-card window")
        expect(HomeCacheCounters.selectionPasses == 1 && HomeCacheCounters.cardPasses == 1,
               "production Home refresh performs one selection and one conversion pass")
        for _ in 0..<1000 { _ = home.continueWatchingRenderSnapshot; _ = home.continueWatchingSnapshot }
        expect(HomeCacheCounters.selectionPasses == 1 && HomeCacheCounters.cardPasses == 1,
               "1000 unrelated body reads neither reselect nor reconvert Home cards")
        home.refreshContinueWatchingPresentation(localItems: source)
        home.refreshContinueWatchingAfterHistoryReceipt()
        expect(HomeCacheCounters.selectionPasses == 1 && HomeCacheCounters.cardPasses == 1,
               "identical history payload and its following receipt neither sort nor reconvert Home cards")

        var changed = source
        changed[9] = item(9, offset: 25_000, poster: "https://fixture.invalid/replaced-art")
        home.refreshContinueWatchingPresentation(localItems: changed)
        let card = home.continueWatchingRenderSnapshot.items.first { $0.id == "watch-0009" }
        expect(card?.progress == 0.25 && card?.resumeSeconds == 25 && card?.poster == "https://fixture.invalid/replaced-art",
               "one real interior source publication updates progress, resume and artwork")
        expect(HomeCacheCounters.selectionPasses == 2 && HomeCacheCounters.cardPasses == 2,
               "one real history refresh adds exactly one selection/conversion pass")
        core.boardRows = [FixtureBoardRow(items: [CoreMeta(id: "watch-0009", type: "movie", name: "Catalog name",
            poster: "https://fixture.invalid/catalog-poster", posterShape: nil, logo: nil,
            background: "https://fixture.invalid/resident-background", description: "Resident synopsis", releaseInfo: "2026", links: nil)])]
        home.refreshContinueWatchingPresentation(selectionChanged: false)
        let enriched = home.continueWatchingRenderSnapshot.items.first { $0.id == "watch-0009" }
        expect(enriched?.background == "https://fixture.invalid/resident-background" && enriched?.description == "Resident synopsis",
               "same-ID resident metadata enriches the retained history card")
        expect(enriched?.poster == "https://fixture.invalid/replaced-art" && enriched?.progress == 0.25,
               "resident catalog enrichment preserves history artwork and resume authority")
        expect(HomeCacheCounters.selectionPasses == 2 && HomeCacheCounters.cardPasses == 3,
               "metadata publication reconverts without sorting or selecting history again")

        let rendered = home.continueWatchingRenderSnapshot
        expect(rendered.provenance.intent.isCurrent(core: core, profiles: profiles), "cached producer is current before a boundary")
        profiles.activeID = UUID()
        expect(home.continueWatchingRenderSnapshot.items.isEmpty, "profile boundary synchronously hides cached history")
        expect(!rendered.provenance.intent.isCurrent(core: core, profiles: profiles), "rendered action retains its original retired profile intent")
        profiles.activeID = profileID
        ContinueWatchingPreferences.retireSelection()
        expect(home.continueWatchingRenderSnapshot.items.isEmpty, "preference epoch retirement hides cached history before refresh")
        home.refreshContinueWatchingPresentation()
        expect(home.continueWatchingRenderSnapshot.items.count == 100, "acknowledged refresh replaces retired presentation")
        CredentialScopeRegistry.shared.generation += 1
        expect(home.continueWatchingRenderSnapshot.items.isEmpty, "credential replacement retires the cached producer")

        // A metadata/receipt refresh can reselect after an epoch boundary. The new selection
        // must carry its own input key, so returning to the old payload is not a cache hit.
        core.usesNativeProfileState = true
        profiles.activeUsesEngineHistory = true
        profiles.active = UserProfile(id: profileID, usesEngineHistory: true,
            discovery: .init(continueWatchingSource: "local", continueWatchingWindow: "100"))
        core.nativeBinding = .init(profileID: profileID,
            credential: CredentialScopeRegistry.shared.capture(), sessionGeneration: UUID(), accountGeneration: UUID())
        core.continueWatching = source
        let race = ProductionHomePresentation(core: core, profiles: profiles)
        race.refreshContinueWatchingPresentation()
        ContinueWatchingPreferences.retireSelection()
        core.continueWatching = changed
        race.refreshContinueWatchingPresentation(selectionChanged: false)
        expect(race.cachedContinueWatching?.localInput == AppleHomeHistoryProjection.inputKey(changed),
               "retired-context reselection stores the new payload key alongside the new snapshot")
        expect(race.continueWatchingRenderSnapshot.items.first { $0.id == "watch-0009" }?.progress == 0.25,
               "metadata refresh after epoch retirement reselects the committed incoming history")
        race.refreshContinueWatchingPresentation(localItems: source)
        let restored = race.continueWatchingRenderSnapshot.items.first { $0.id == "watch-0009" }
        expect(restored?.progress == 0.1 && restored?.poster == "https://fixture.invalid/watch/9",
               "return to the previous payload replaces the newer snapshot instead of falsely hitting its old key")
        ContinueWatchingPreferences.retireSelection()
        race.refreshContinueWatchingAfterHistoryReceipt()
        expect(race.continueWatchingRenderSnapshot.items.count == 100,
               "receipt still admits a newly settled or retired producer using the committed source")
        bindingSettlesWithoutHistoryChange(core: core, profiles: profiles, source: source)
        waitingPlaceholderIsNeverReused(core: core, profiles: profiles, profileID: profileID, source: source)
        waitingDiagnosticNamesOnlyTheReason(core: core, profiles: profiles, profileID: profileID, source: source)
        print("AppleHomePresentationCacheTests: \(checks) checks passed; production Home selection, card conversion, stale-intent guard and waiting placeholder recapture")
    }

    /// A sync merge can finish after the same history has already arrived. There is no
    /// second history receipt, setting edit, view appearance or tab change to bail us out.
    static func bindingSettlesWithoutHistoryChange(core: CoreBridge, profiles: ProfileStore, source: [CoreCWItem]) {
        let original = core.nativeBinding!
        let obsolete = core.captureNativePlaybackTarget()
        core.nativeBinding = nil
        core.continueWatching = source
        let home = ProductionHomePresentation(core: core, profiles: profiles)
        home.refreshContinueWatchingPresentation()
        expect(showsWaiting(home), "no native binding must keep local history hidden")
        core.nativeBinding = .init(profileID: original.profileID, credential: original.credential,
                                   sessionGeneration: original.sessionGeneration, accountGeneration: UUID())
        let published = core.captureNativePlaybackTarget()
        let before = HomeCacheCounters.selectionPasses
        home.profilePublished(obsolete)
        expect(showsWaiting(home) && HomeCacheCounters.selectionPasses == before,
               "a late receipt from a revoked account generation cannot select history")
        home.playbackGate.playerActive = true
        home.profilePublished(published)
        expect(showsWaiting(home) && HomeCacheCounters.selectionPasses == before,
               "no hidden home work while playback is active")
        home.playbackGate.playerActive = false
        home.profilePublished(published)
        expect(home.continueWatchingRenderSnapshot.items.count == 100,
               "settled native publication alone restores history without changing tabs")
        let accepted = HomeCacheCounters.selectionPasses
        home.profilePublished(published)
        expect(HomeCacheCounters.selectionPasses == accepted,
               "an unchanged profile cannot repeat a settled selection")
        core.nativeBinding = nil
        expect(!home.continueWatchingRenderSnapshot.provenance.intent.isCurrent(core: core, profiles: profiles),
               "previous actions cannot survive a second retirement")
        core.nativeBinding = original
    }

    /// Mac Home kept "Waiting for this profile's acknowledged account and Continue Watching settings"
    /// until a tab switch remounted it. A full refresh that lands while the profile's stored Continue
    /// Watching settings are out of step with the flat keys caches that placeholder with a real captured
    /// context, and that context turns current once the settings settle. Every later publication path
    /// must then select again instead of keeping the placeholder as accepted data.
    static func waitingPlaceholderIsNeverReused(core: CoreBridge, profiles: ProfileStore, profileID: UUID, source: [CoreCWItem]) {
        let settled = UserProfile(id: profileID, usesEngineHistory: true,
            discovery: .init(continueWatchingSource: "local", continueWatchingWindow: "100"))
        let outOfStep = UserProfile(id: profileID, usesEngineHistory: true,
            discovery: .init(continueWatchingSource: "local", continueWatchingWindow: "20"))
        core.continueWatching = source
        var latched: [String] = []
        let paths = ["board or metadata publication", "unchanged history publication", "history receipt"]
        for (index, path) in paths.enumerated() {
            profiles.active = settled
            let home = ProductionHomePresentation(core: core, profiles: profiles)
            home.refreshContinueWatchingPresentation()
            expect(home.continueWatchingRenderSnapshot.items.count == 100, path + ": the settled profile shows its row")
            profiles.active = outOfStep
            home.refreshContinueWatchingPresentation()
            expect(showsWaiting(home), path + ": a full refresh while the stored settings are out of step shows the waiting placeholder")
            publish(index, to: home, source: source)
            expect(showsWaiting(home), path + ": out-of-step stored settings still refuse the row on this path")
            profiles.active = settled
            publish(index, to: home, source: source)
            if home.continueWatchingRenderSnapshot.items.count != 100 { latched.append(path) }
        }
        expect(latched.isEmpty, "the settled row replaces the waiting placeholder on every publication path; still waiting after: "
            + latched.joined(separator: ", "))
    }

    /// Why the placeholder shows is logged by failed check and source kind only, once per change of
    /// reason, so a refresh loop cannot flood the always-on log and no line carries an identifier.
    static func waitingDiagnosticNamesOnlyTheReason(core: CoreBridge, profiles: ProfileStore, profileID: UUID, source: [CoreCWItem]) {
        let settled = UserProfile(id: profileID, usesEngineHistory: true,
            discovery: .init(continueWatchingSource: "local", continueWatchingWindow: "100"))
        let outOfStep = UserProfile(id: profileID, usesEngineHistory: true,
            discovery: .init(continueWatchingSource: "local", continueWatchingWindow: "20"))
        let unsupported = "unsupported-fixture-source"
        let identifiers = [profileID.uuidString, profileID.uuidString.lowercased(), "watch-", "Watch ",
                           "fixture.invalid", CredentialScopeRegistry.shared.namespace, unsupported]
        func waitingLines() -> [String] { DiagnosticsLog.lines.filter { $0.hasPrefix("[cw] ") } }
        core.continueWatching = source
        profiles.active = settled
        let home = ProductionHomePresentation(core: core, profiles: profiles)
        home.refreshContinueWatchingPresentation()
        expect(home.continueWatchingRenderSnapshot.items.count == 100, "diagnostic fixture starts from a settled row")
        let before = waitingLines().count
        profiles.active = outOfStep
        for path in 0..<3 {
            home.refreshContinueWatchingPresentation()
            publish(path, to: home, source: source)
        }
        var logged = Array(waitingLines().dropFirst(before))
        expect(logged.count == 1 && logged.first?.contains("reason=profile_settings source=local") == true,
               "repeated refreshes for one reason log one line naming the failed check and source kind")
        UserDefaults.standard.set(unsupported, forKey: ContinueWatchingPreferences.sourceKey)
        home.refreshContinueWatchingPresentation()
        home.refreshContinueWatchingPresentation()
        logged = Array(waitingLines().dropFirst(before))
        expect(logged.count == 2 && logged.last?.contains("reason=unsupported_source") == true,
               "a different failed check logs exactly one new line")
        UserDefaults.standard.set("local", forKey: ContinueWatchingPreferences.sourceKey)
        profiles.active = settled
        home.refreshContinueWatchingPresentation()
        expect(home.continueWatchingRenderSnapshot.items.count == 100, "the settled row returns and clears the waiting reason")
        for path in 0..<3 {
            home.refreshContinueWatchingPresentation()
            publish(path, to: home, source: source)
        }
        logged = Array(waitingLines().dropFirst(before))
        expect(logged.count == 3 && logged.last == "[cw] Home Continue Watching is back: source=local",
               "a row that returns logs one line, and refreshing the settled row logs nothing more")
        profiles.active = outOfStep
        home.refreshContinueWatchingPresentation()
        logged = Array(waitingLines().dropFirst(before))
        expect(logged.count == 4 && logged.last?.contains("reason=profile_settings") == true,
               "a new wait after the row settled logs its reason again")
        // Local-only side reads (Top Shelf signer, download target checks) neither log nor clear Home's
        // reason, so a side read that succeeds while Home waits cannot make each alternation log again.
        profiles.active = settled
        home.refreshContinueWatchingPresentation()
        let sideBefore = waitingLines().count
        profiles.active = outOfStep
        let sideWaiting = HomeContinueWatchingSelection.current(core: core, profiles: profiles, localOnly: true)
        expect(sideWaiting.awaitsProducer && waitingLines().count == sideBefore, "a waiting local-only side read logs nothing")
        home.refreshContinueWatchingPresentation()
        expect(waitingLines().count == sideBefore + 1, "Home's own waiting selection logs its reason")
        profiles.active = settled
        let side = HomeContinueWatchingSelection.current(core: core, profiles: profiles, localOnly: true)
        profiles.active = outOfStep
        home.refreshContinueWatchingPresentation()
        expect(!side.awaitsProducer && side.selection.items.count == 100 && waitingLines().count == sideBefore + 1,
               "a settled local-only side read does not clear Home's reason, so the same wait is not logged twice")
        logged = Array(waitingLines().dropFirst(before))
        let format = #"^\[cw\] Home Continue Watching is waiting: reason=[a-z_]+ source=(local|trakt|simkl)$"#
        let back = #"^\[cw\] Home Continue Watching is back: source=(local|trakt|simkl)$"#
        for line in logged {
            expect((line.range(of: format, options: .regularExpression) != nil || line.range(of: back, options: .regularExpression) != nil)
                   && !identifiers.contains { line.contains($0) },
                   "the waiting diagnostic carries no profile, account, item or title identifier: " + line)
        }
        for reason in HomeContinueWatchingSelection.WaitingReason.allCases {
            for kind in ContinueWatchingService.allCases {
                let line = "[cw] " + HomeContinueWatchingSelection.waitingDiagnostic(reason, source: kind)
                expect(line.range(of: format, options: .regularExpression) != nil,
                       "every waiting reason formats as a reason-only line: " + line)
            }
        }
        profiles.active = settled
        home.refreshContinueWatchingPresentation()
    }

    static func showsWaiting(_ home: ProductionHomePresentation) -> Bool {
        let render = home.continueWatchingRenderSnapshot
        return render.items.isEmpty && render.status?.hasPrefix("Waiting for this profile's") == true
    }

    /// The three Home publications that reuse a cached selection rather than recapturing one.
    static func publish(_ path: Int, to home: ProductionHomePresentation, source: [CoreCWItem]) {
        switch path {
        case 0: home.refreshContinueWatchingPresentation(selectionChanged: false)
        case 1: home.refreshContinueWatchingPresentation(localItems: source)
        default: home.refreshContinueWatchingAfterHistoryReceipt()
        }
    }
}
