// The source list reacting to a usenet release memory change made off the main thread (the 0.5.8 build 303
// Mac crash). The memory posts `didChange` on whichever thread changed it; a background lookup that takes
// the engine's answers posts it from the cooperative pool. SourceListModel is @MainActor, so a closure
// formed in its bind() is main-actor isolated and checks its executor before it runs: reached synchronously
// from a pool thread, that check traps the process.
//
// The runner splices the actual production `bind(...)` from app/SourcesShared/SourceListModel.swift in place
// of the PRODUCTION_BIND marker below, so the checked subscription is the shipped one. The per-screen sources
// are stand-ins that only offer the publishers bind() reads. The memory is the real one, on a defaults suite of
// its own that the check removes again. No app, network, engine or saved app data.
// Run from repository root: bash scripts/test-usenet-release-memory.sh

import Combine
import Foundation

@MainActor final class SourceIndexLifecycleScope {
    static let shared = SourceIndexLifecycleScope()
    func register(_ participant: SourceListModel) {}
}

@MainActor final class LiveStationPrivacy {
    static let shared = LiveStationPrivacy()
    @Published var revision: UInt64 = 0
}

@MainActor final class CoreBridge {
    @Published var addons: [String] = []
    private let streamsEpoch = CurrentValueSubject<Int, Never>(0)
    var streamsEpochPublisher: AnyPublisher<Int, Never> { streamsEpoch.eraseToAnyPublisher() }
    private(set) var hasReadyStreamRows = false
    private(set) var ordinaryStreamsComplete = false
    func publish(rows: Bool, complete: Bool = false) {
        hasReadyStreamRows = rows
        ordinaryStreamsComplete = complete
        streamsEpoch.send(streamsEpoch.value + 1)
    }
}

@MainActor final class TorBoxSearchSource {
    @Published var streams: [String] = []
    @Published var settlementEpoch = 0
    func retireSwarmCounts(_ hits: Set<String>) {}
}

@MainActor final class SourceIndexServeSource {
    @Published var streams: [String] = []
    @Published var settlementEpoch = 0
}

@MainActor final class MediaServerSource {
    @Published var groups: [String] = []
    @Published var settlementEpoch = 0
}

@MainActor final class DebridKeys: ObservableObject {
    static let shared = DebridKeys()
}

enum DebridService {}
struct DebridFile {}
typealias FileHits = [String: (service: DebridService, files: [DebridFile])]

@MainActor final class DebridCacheAwareness {
    var observeFileHits: ((FileHits) -> Void)?
    @Published var cachedHashes: Set<String> = []
    @Published var cachedUsenetURLs: Set<String> = []
}

@MainActor final class JSProviderSource {
    @Published var groups: [String] = []
    @Published var settlementEpoch = 0
}

@MainActor final class SourceListModel {
    private weak var core: CoreBridge?
    private weak var torbox: TorBoxSearchSource?
    private weak var singularity: SourceIndexServeSource?
    private weak var mediaServers: MediaServerSource?
    private weak var debridCache: DebridCacheAwareness?
    private weak var jsProvider: JSProviderSource?
    private var subscriptions: Set<AnyCancellable> = []
    private let trigger = PassthroughSubject<Void, Never>()
    static var coalesceMs = 250

    private(set) var rebuilds = 0
    private(set) var rebuildsOffMain = 0

    private func rebuild() {
        rebuilds += 1
        if pthread_main_np() == 0 { rebuildsOffMain += 1 }
    }

    private func projectQuickFilters() {}
    private func observeFileHits(_ hits: FileHits) {}

    // PRODUCTION_BIND
}

@main @MainActor
private enum SourceListUsenetChangeTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: \(name)") } else { failures += 1; print("FAIL: \(name)") }
    }

    /// Give the normal throttle a long interval so this checks delivery order without a timing race.
    static func firstResults() async {
        SourceListModel.coalesceMs = 60_000
        defer { SourceListModel.coalesceMs = 250 }
        let core = CoreBridge(), model = SourceListModel()
        let torbox = TorBoxSearchSource(), singularity = SourceIndexServeSource()
        let mediaServers = MediaServerSource(), debridCache = DebridCacheAwareness()
        model.bind(core: core, torbox: torbox, singularity: singularity, mediaServers: mediaServers,
                   debridCache: debridCache)
        func drain() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        await drain()
        let startup = model.rebuilds
        core.publish(rows: false)
        await drain()
        check(model.rebuilds == startup, "loading does not bypass the coalescer")
        core.publish(rows: true)
        await drain()
        check(model.rebuilds == startup + 1, "first rows wake ranking within the startup interval")
        for _ in 0..<21 { core.publish(rows: true) }
        await drain()
        check(model.rebuilds == startup + 1, "later replies still share the trailing window")
        core.publish(rows: false)
        core.publish(rows: true)
        await drain()
        check(model.rebuilds == startup + 2, "clearing the sources re-arms the next first result")
        var before = model.rebuilds
        core.publish(rows: true, complete: true)
        await drain()
        check(model.rebuilds == before + 1, "the last add-on wakes ranking even with rows already visible")
        before = model.rebuilds
        for _ in 0..<21 { core.publish(rows: true, complete: true) }
        await drain()
        check(model.rebuilds == before, "repeated terminal snapshots share the trailing window")
        core.publish(rows: true)
        await drain()
        check(model.rebuilds == before, "a pending retry with resident rows stays coalesced")
        core.publish(rows: true, complete: true)
        await drain()
        check(model.rebuilds == before + 1, "a retry re-arms the final reply")
        before = model.rebuilds
        core.publish(rows: false)
        core.publish(rows: false, complete: true)
        await drain()
        check(model.rebuilds == before + 1, "a terminal empty list wakes ranking")
        before = model.rebuilds
        core.publish(rows: false)
        core.publish(rows: true, complete: true)
        await drain()
        check(model.rebuilds == before + 1, "a combined first and final reply wakes ranking only once")
        before = model.rebuilds
        core.publish(rows: true)
        core.publish(rows: true, complete: true)
        core.publish(rows: false)
        await drain()
        check(model.rebuilds == before, "a replaced generation drops its queued terminal wake")
        core.publish(rows: true)
        core.publish(rows: true, complete: true)
        await drain()
        check(model.rebuilds == before + 1, "back-to-back first and final replies wake the current rank once")
        check(model.rebuildsOffMain == 0, "early ranks stay on the main queue")
    }

    // An auxiliary provider can be first while every ordinary add-on is still loading.
    // Hold the trailing coalescer open so these checks require a distinct, prompt wake.
    static func auxiliaryResults() async {
        SourceListModel.coalesceMs = 60_000
        defer { SourceListModel.coalesceMs = 250 }
        let core = CoreBridge(), model = SourceListModel()
        let torbox = TorBoxSearchSource(), index = SourceIndexServeSource()
        let media = MediaServerSource(), cache = DebridCacheAwareness(), community = JSProviderSource()
        model.bind(core: core, torbox: torbox, singularity: index, mediaServers: media,
                   debridCache: cache, jsProvider: community)
        func drain() async { try? await Task.sleep(for: .milliseconds(40)) }
        await drain()
        for (name, publish, finish) in [
            ("server", { media.groups = $0 }, { media.settlementEpoch += 1 }),
            ("community", { community.groups = $0 }, { community.settlementEpoch += 1 }),
            ("search", { torbox.streams = $0 }, { torbox.settlementEpoch += 1 }),
            ("index", { index.streams = $0 }, { index.settlementEpoch += 1 }),
        ] as [(String, ([String]) -> Void, () -> Void)] {
            let before = model.rebuilds
            publish(["first"])
            await drain()
            check(model.rebuilds == before + 1, "\(name) first rows wake ranking before a slower peer")
            let visible = model.rebuilds
            for _ in 0..<21 { publish(["first", "later"]) }
            await drain()
            check(model.rebuilds == visible, "\(name) intermediate results stay coalesced")
            finish()
            await drain()
            check(model.rebuilds == visible + 1, "\(name) settlement wakes selection without changing rows")
            let terminal = model.rebuilds
            publish([])
            publish(["replacement"])
            finish()
            await drain()
            check(model.rebuilds == terminal + 1, "\(name) refresh combines first and final publication")
            publish([])
            await drain()
        }
        check(model.rebuildsOffMain == 0, "auxiliary wakes stay on the main queue")
        withExtendedLifetime((core, torbox, index, media, cache, community)) {}
    }

    static func main() async {
        await firstResults()
        await auxiliaryResults()
        let suite = "usenet-release-memory-tests.source-list"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let memory = UsenetReleaseMemory(defaults: defaults)
        let core = CoreBridge(), torbox = TorBoxSearchSource(), singularity = SourceIndexServeSource()
        let mediaServers = MediaServerSource(), debridCache = DebridCacheAwareness(), jsProvider = JSProviderSource()
        let model = SourceListModel()
        model.bind(core: core, torbox: torbox, singularity: singularity, mediaServers: mediaServers,
                   debridCache: debridCache, jsProvider: jsProvider)
        // The publishers' current values pass the coalescer first.
        await waitForCoalescer()
        let link = "https://indexer.example/api?t=get&id=source-list&apikey=KEY"

        // The crash path: a background task takes the engine's answers (UsenetReleaseLookups.ask), and the
        // memory posts didChange on that pool thread from changeEngine.
        var settled = model.rebuilds
        let now = Date().timeIntervalSince1970
        let answer = UsenetReleaseMemory.EngineAnswer(nzbURL: link, postHash: nil, verdict: .dead, at: now,
                                                      expires: now + 3_600)
        let answeredOffMain = await Task.detached(priority: .utility) { () -> Bool in
            memory.applyEngineAnswers([answer])
            return pthread_main_np() == 0
        }.value
        check(answeredOffMain, "the engine's answers were taken on a background thread")
        check(await rebuilt(model, after: settled),
              "engine answers taken off the main thread rebuild the source list")

        // A change of this device's own marks posts from mutate, here on a plain background thread.
        settled = model.rebuilds
        let markedOffMain = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                memory.recordPlayed(nzbURLs: [link], postHash: nil)
                done.resume(returning: pthread_main_np() == 0)
            }
        }
        check(markedOffMain, "the played mark was recorded on a background thread")
        check(await rebuilt(model, after: settled),
              "a mark recorded off the main thread rebuilds the source list")

        // The same change made on the main thread still rebuilds once the coalescer runs.
        settled = model.rebuilds
        memory.forgetAll()
        check(await rebuilt(model, after: settled), "a change made on the main thread rebuilds the source list")
        check(model.rebuildsOffMain == 0, "every rebuild ran on the main thread")

        // Suspending lets the main queue run what the saves posted, so they finish before the suite goes.
        settled = model.rebuilds
        NotificationCenter.default.post(name: UsenetIndexerRefusals.didChange, object: nil)
        check(await rebuilt(model, after: settled), "an indexer refusal refreshes the current source rows")

        await memory.savesWritten()
        defaults.removePersistentDomain(forName: suite)
        withExtendedLifetime((core, torbox, singularity, mediaServers, debridCache, jsProvider)) {}
        if failures > 0 {
            print("\(failures) source list usenet change check(s) failed")
            exit(1)
        }
        print("Source list usenet change checks passed")
    }

    /// Waits past the 250 ms coalescing window, so the next change starts a fresh window.
    static func waitForCoalescer() async {
        try? await Task.sleep(for: .milliseconds(600))
    }

    /// Whether the list rebuilt after `settled` within five seconds, then lets the coalescer settle.
    static func rebuilt(_ model: SourceListModel, after settled: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while model.rebuilds == settled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let moved = model.rebuilds > settled
        await waitForCoalescer()
        return moved
    }
}
