// Run with scripts/test-episode-source-isolation.sh. Only the page, contributors and
// detached worker are stand-ins. The offer, owner checks, wait and admission are spliced
// from SourceListModel so a test cannot authorize a tap the production model rejects.
import Foundation

private enum UsenetIndexerRefusals { typealias Snapshot = Int }
private struct CoreStream: Equatable {
    var url = "https://media.invalid/movie.mp4"
    var usenetURLs: [String] = []
    var headers = ["Accept": "video/mp4"]
    var installedServiceID: UUID?
}
@MainActor enum FixtureSettings { static var slots: [String: [String]] = [:] }
private enum PlaybackSettings { static let torrentsDisabled = false }
@MainActor private enum LastStreamStore {
    struct Entry {
        let debridService = "torbox", infoHash = "abc", url = "", videoId = "m:1:2"
        let torrent = false
    }
    static var saved: Entry?
    static func entry(for libraryID: String, profileID: UUID?) -> Entry? {
        libraryID == "m" && profileID == ProfileStore.shared.activeID ? saved : nil
    }
}
private struct SourceOrigin: Equatable {
    var id = "https://addon.invalid/manifest.json"
    let addon = "Local"
}
private typealias ResolvedPin = Int
@MainActor private final class ProfileStore {
    static let shared = ProfileStore()
    var activeID: UUID? = UUID()
}
@MainActor private final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    typealias Capture = Int
    var epoch = 0
    func isCurrent(_ capture: Capture) -> Bool { epoch == capture }
}
@MainActor private enum TrackPreferences {
    @TaskLocal static var audioLanguagesOverride: [String]? = nil
    static var current: (audioLanguages: [String], override: Bool) {
        (audioLanguagesOverride ?? ["en"], audioLanguagesOverride != nil)
    }
}

@MainActor private final class Page {
    struct Context { var metaId = "m"; var streamId: String? }
    struct Path { var id = "m"; var type = "movie" }
    struct Selection { var metaPath = Path(); var streamPath: Path? = Path(); var liveProvider: String? }
    struct Details { var selected: Selection? = Selection() }
    struct Bridge { var metaDetails: Details? = Details(); var streamsEpoch = 1 }

    // PRODUCTION_WATCH

    // Drive the real competing tvOS Auto-pick Best observer after a manual tap.
    private struct SourcePreferences {
        static let shared = Self()
        let autoPickBest = true
    }
    private struct WatchPartyLobby {
        static let shared = Self()
        func isPartyPage(_ page: Int) -> Bool { false }
    }
    private struct Presenter { var request: Int? }
    private var didAutoPick = false
    private let presenter = Presenter(), watchPartyPage = 0
    private let sourcePin: ResolvedPin? = nil
    private var groups: [CoreStream] { best.map { [$0] } ?? [] }
    private(set) var automaticStarts = 0
    private func playBest(_ best: CoreStream, in groups: [CoreStream], explicitSourceChoice: Bool) {
        if !explicitSourceChoice { automaticStarts += 1 }
    }
    func pressWatch(explicitSourceChoice: Bool = true) {
        // PRODUCTION_TV_PRESS
    }
    func observeAutoPick() async {
        let sourceList = self
        // PRODUCTION_TV_OBSERVER
    }

    struct Cache {
        var usenetURLs = Set<String>()
        var confirmedCacheSnapshot: Cache { self }
    }
    var debridCache: Cache? = Cache()
    var context = Context()
    var core: Bridge? = Bridge()
    var generation = 4
    var isSettled = false
    var secondaryEpoch = 1
    var scanCount = 0
    var publishedIdentity = 1
    var publishedSignature: Signature?
    var pendingSignature: Signature?
    var sessionAudioLanguages: [String]?
    var best: CoreStream? = CoreStream()
    let selectionUpdates = SourceSelectionUpdates()
    func outputIdentity(for context: Context) -> Int { 1 }
    func livePlaybackContext(pin: ResolvedPin?) -> Int { pin ?? 0 }
    func currentPlaybackSignature(context: Int) -> Signature? {
        guard let core else { return nil }
        return Signature(streamsEpoch: core.streamsEpoch, torboxEpoch: secondaryEpoch,
            searchOwner: nil, singularityEpoch: 0, mediaServerEpoch: 0, torboxSettlementEpoch: 0,
            singularitySettlementEpoch: 0, mediaServerSettlementEpoch: 0, jsProviderEpoch: 0,
            jsProviderSettlementEpoch: 0, settlementDeadlineExpired: false, refusals: 0, inputsHash: context)
    }
    func rebuild() {
        scanCount += 1
        pendingSignature = currentPlaybackSignature(context: 0)
        generation &+= 1
    }
    func publish(settled: Bool = false, stream: CoreStream = CoreStream(), origin: SourceOrigin? = SourceOrigin(),
                 replacing: CoreStream? = nil) {
        isSettled = settled
        best = replacing ?? stream
        let signature = pendingSignature ?? currentPlaybackSignature(context: 0)!
        pendingSignature = nil
        publishedSignature = signature
        publishWatch(origin.map { EarlyWatch(generation: generation, owner: watchOwner, metaID: context.metaId,
            episodeID: context.streamId, signature: signature, profile: ProfileStore.shared.activeID,
            viewer: CredentialScopeRegistry.shared.epoch, audioLanguages: ["en"], stream: stream, origin: $0, replacing: replacing) })
        selectionUpdates.published()
    }
    var storedOffer: Bool { earlyWatch != nil }
    func accepts(_ offer: EarlyWatch, pin: ResolvedPin? = nil) -> Bool {
        admittedEarlyWatchOrigin(CoreStream(), offer: offer, pin: pin) == SourceOrigin()
    }
    func start() -> EarlyWatch {
        publish()
        return earlyWatchOffer!
    }
    func update() {
        core?.streamsEpoch += 1
        rebuild()
    }
}

@main @MainActor private enum EarlyWatchRankTests {
    @MainActor private final class Installation { var attached = true }

    private static func installedWatch(_ original: CoreStream) {
        let page = Page(), access = InstalledDebridAccess.shared, install = Installation()
        let slot = InstalledDebridAccess.slot(namespace: "viewer", profile: ProfileStore.shared.activeID!,
                                              transport: "https://index.example/manifest.json")
        let choice = access.bind(slot: slot, current: { install.attached })
        var installed = original
        installed.installedServiceID = choice.id
        page.publish(settled: true, replacing: installed)
        let displayed = page.earlyWatchOffer!
        precondition(page.accepts(displayed) && page.best == installed && !page.accepts(displayed, pin: 1))
        LastStreamStore.saved = .init()
        precondition(!page.watchCanSkipRenewal(for: "m") &&
                     !page.watchCanSkipRenewal(for: "m", episodeID: "m:1:2") &&
                     page.watchCanSkipRenewal(for: "m", episodeID: "m:1:3"))
        LastStreamStore.saved = nil
        page.debridCache?.usenetURLs.formUnion(installed.usenetURLs)
        precondition(page.earlyWatchOffer == nil && !page.accepts(displayed))
        page.debridCache?.usenetURLs.removeAll()
        install.attached = false
        precondition(page.earlyWatchOffer == nil && !page.accepts(displayed))
        page.publish(settled: true, replacing: installed)
        precondition(!page.storedOffer)
        install.attached = true
        precondition(page.earlyWatchOffer == nil)
        page.publish(settled: true, replacing: installed)
        let revoked = page.earlyWatchOffer!
        precondition(access.save([.torBox], replacing: choice))
        precondition(page.earlyWatchOffer == nil && !page.accepts(revoked))
        let restricted = access.bind(slot: slot, current: { true })
        precondition(restricted.id != choice.id)
        for id in [choice.id, restricted.id, InstalledDebridAccess.unresolved, UUID()] {
            installed.installedServiceID = id
            page.publish(settled: true, replacing: installed)
            precondition(!page.storedOffer && !page.accepts(revoked))
        }
        print("PASS installed Watch at publish and tap, cache, saved choice, expired, revoked, restricted and unresolved IDs")
    }

    static func main() async {
        let fresh = Page()
        let nzb = "https://index.invalid/movie.nzb"
        let original = CoreStream(url: "", usenetURLs: [nzb])
        installedWatch(original)
        fresh.publish(settled: true, replacing: original)
        let ready = fresh.earlyWatchOffer!
        precondition(fresh.best == original && fresh.accepts(ready) && !fresh.accepts(ready, pin: 1))
        fresh.debridCache?.usenetURLs.insert(nzb)
        precondition(fresh.earlyWatchOffer == nil && !fresh.accepts(ready))
        fresh.debridCache?.usenetURLs.removeAll()
        fresh.update()
        precondition(!fresh.accepts(ready))
        fresh.publish(settled: true, replacing: original)
        precondition(!fresh.accepts(ready) && fresh.accepts(fresh.earlyWatchOffer!))
        let changed = fresh.earlyWatchOffer!
        fresh.best = CoreStream()
        precondition(fresh.earlyWatchOffer == nil && !fresh.accepts(changed))

        let immediate = Page(), offer = immediate.start()
        await immediate.awaitEarlyWatchRank(offer, pin: nil)
        precondition(immediate.accepts(offer) && immediate.scanCount == 0)
        precondition(immediate.playbackReceipt(pin: nil) == nil)
        let other = Page()
        _ = other.start()
        precondition(!other.accepts(offer))

        for settled in [false, true] {
            for stage in 0...2 {
                let page = Page(), displayed = page.start()
                page.core?.streamsEpoch += 1
                if stage >= 1 {
                    page.rebuild()
                    precondition(page.earlyWatchOffer?.generation == displayed.generation && !page.accepts(displayed))
                }
                if stage == 2 { page.publish(settled: settled) }
                let tap = Task {
                    await page.awaitEarlyWatchRank(displayed, pin: nil)
                    return page.accepts(displayed)
                }
                if stage < 2 {
                    for _ in 0..<200 where page.scanCount == 0 { await Task.yield() }
                    precondition(page.scanCount == 1)
                    page.publish(settled: settled)
                }
                let admitted = await tap.value
                precondition(admitted && page.scanCount == 1)
                precondition((page.earlyWatchOffer == nil) == settled)
                precondition((page.playbackReceipt(pin: nil) != nil) == settled)
                page.update()
                page.publish()
                precondition(!page.accepts(displayed))
            }
        }

        let changes: [(Page) -> Void] = [
            { $0.publish(stream: CoreStream(url: "https://media.invalid/new.mp4")) },
            { $0.publish(stream: CoreStream(headers: ["Accept": "other"])) },
            { $0.publish(origin: SourceOrigin(id: "https://other.invalid/manifest.json")) },
            { $0.publish(origin: nil) },
            { $0.publish(); $0.context.streamId = "m:1:2" },
            { $0.publish(); $0.core?.metaDetails?.selected?.streamPath?.id = "changed" },
            { $0.publish(); $0.core?.metaDetails?.selected?.liveProvider = "live" },
            { $0.publish(); $0.sessionAudioLanguages = ["es"] },
            { $0.publish(); $0.secondaryEpoch += 1 },
            { $0.publish(settled: true); $0.core?.streamsEpoch += 1 },
            { $0.publish(); $0.publishedIdentity = 2 },
            { $0.publish(); CredentialScopeRegistry.shared.epoch += 1 },
            { $0.publish(); ProfileStore.shared.activeID = UUID() }
        ]
        for change in changes {
            let page = Page(), displayed = page.start()
            page.update()
            change(page)
            precondition(!page.accepts(displayed))
        }
        for manual in [false, true] {
            let page = Page(), displayed = page.start()
            let automatic = Task { await page.observeAutoPick() }
            await Task.yield()
            if manual { page.pressWatch() }
            page.update()
            page.publish(settled: true, stream: CoreStream(url: "https://media.invalid/different.mp4"))
            await automatic.value
            precondition(!page.accepts(displayed))
            precondition(page.automaticStarts == (manual ? 0 : 1), "Manual Watch must suppress preference auto-pick")
        }
        let refreshed = Page(), old = refreshed.start()
        refreshed.rebuild()
        refreshed.publish()
        precondition(!refreshed.accepts(old))
        let scoped = Page(), prior = scoped.start()
        precondition(!scoped.accepts(prior, pin: 2))
        scoped.secondaryEpoch += 1
        scoped.core?.streamsEpoch += 1
        await scoped.awaitEarlyWatchRank(prior, pin: nil)
        precondition(scoped.scanCount == 0 && !scoped.accepts(prior))

        let cancelled = Page(), obsolete = cancelled.start()
        cancelled.update()
        let task = Task {
            await cancelled.awaitEarlyWatchRank(obsolete, pin: nil)
            return cancelled.accepts(obsolete)
        }
        await Task.yield()
        task.cancel()
        cancelled.publish()
        let reused = await task.value
        precondition(!reused)
        let stalled = Page(), waiting = stalled.start()
        let preference = Task { await stalled.observeAutoPick() }
        stalled.pressWatch()
        stalled.core?.streamsEpoch += 1
        let clock = ContinuousClock(), start = clock.now
        await stalled.awaitEarlyWatchRank(waiting, pin: nil)
        precondition(start.duration(to: clock.now) >= .milliseconds(550))
        precondition(stalled.scanCount == 1 && !stalled.accepts(waiting))
        stalled.publish(settled: true)
        await preference.value
        precondition(stalled.automaticStarts == 0)
        print("PASS early Watch and preference collision before, during and after ranking, settled and partial, ownership, cancellation and timeout")
    }
}
