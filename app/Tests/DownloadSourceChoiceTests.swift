import Foundation

// In-memory collaborators only. test-download-source-choice.sh compiles the real picker,
// batch queue and failure handlers, stream model, episode parser and mirror admission.
struct DebridProviderEvidence {}
struct DebridProviderSnapshot {
    func evidence(for stream: CoreStream) -> DebridProviderEvidence? { stream.isTorrent ? .init() : nil }
}
struct Lease { func close() {} }
struct DebridPlaybackRef { let url: URL; let nativeUsenetLease: Lease? }
extension DebridCoordinator {
    @MainActor func resolvedPlaybackRef(for stream: CoreStream, episode: DebridEpisode?,
                                       providerEvidence: DebridProviderEvidence?, permitsProviderCreate: Bool) async -> DebridPlaybackRef? {
        precondition(permitsProviderCreate && (providerEvidence != nil) == stream.isTorrent)
        DownloadManager.shared.lookups.append(stream)
        if DownloadManager.shared.retireDuringLookup { NativeDownloadOwner.current = false }
        return nil
    }
}
extension StremioServer { static let isCustom = false }
func prepareTorrentStream(_ stream: CoreStream) -> Never { fatalError("Unexpected peer request") }
@MainActor enum BadSourceAutoRetrySetting {
    static var enabled = true
    static func isEnabled() -> Bool { enabled }
}
@MainActor struct NativeDownloadOwner {
    static var current = true
    var isCurrent: Bool { Self.current }
    func allows(_ stream: CoreStream) -> Bool { stream.mediaServerPlaybackURL == nil }
    static func isPersonalFile(_ url: String) -> Bool { url.contains("/library/parts/") }
    static func isLocalPeer(_ url: String, isTorrent: Bool) -> Bool { false }
}
@MainActor struct Job {
    let video = (id: "episode", season: Int?(1), episode: Int?(2), thumbnail: String?.none, released: String?("2035-05-02"))
    let seriesName = "Test", seriesId = "series"
    let fallbackPoster: String? = nil, desiredAudioLanguage: String? = "en"
    let providers = DebridProviderSnapshot(), downloadOwner = NativeDownloadOwner()
    let minimum = 1_080
    let permitsMirror: Bool
}
@MainActor func iOSResolveRankedEpisodeCandidate(
    _ streams: [CoreStream], episode: DebridEpisode?, providers: DebridProviderSnapshot,
    deadline: TimeInterval, stillCurrent: () -> Bool
) async -> (stream: CoreStream, url: URL, ref: DebridPlaybackRef?)? {
    precondition(streams.count == 1, "a failed resolve must not expose another ranked source")
    guard let first = streams.first, stillCurrent(), let url = first.playableURL else { return nil }
    return (first, DownloadManager.shared.forcedURL ?? url, nil)
}
struct Row {
    enum State { case queued, paused, failed, completed }
    let id = UUID()
    let meta: PlaybackMeta
    let remoteURL: String
    var state: State
    var retryNote: String?
    var bytesDone = 0
    let heldForOwner: Bool? = nil
    func matchesPlayback(_ target: PlaybackMeta) -> Bool { meta == target }
}
@MainActor final class DownloadStore {
    static let shared = DownloadStore()
    var records: [Row] = []
    func hasDownload(videoId: String) -> Bool { records.contains { $0.meta.videoId == videoId && $0.state != .failed } }
    func record(id: UUID) -> Row? { records.first { $0.id == id } }
    func update(id: UUID, _ update: (inout Row) -> Void) {
        if let i = records.firstIndex(where: { $0.id == id }) { update(&records[i]) }
    }
}
@MainActor final class DownloadManager {
    static let shared = DownloadManager()
    private(set) var lastRelease: Date?
    var forcedURL: URL?
    var calls: [CoreStream] = [], lookups: [CoreStream] = []
    var refused = false, unsaved = false, retireDuringLookup = false
    func download(stream: CoreStream, meta: PlaybackMeta, resolvedURL: URL, sourceName: String?, qualityText: String?,
                  nativeUsenetLease: Lease?, nativeOwner: NativeDownloadOwner, requiresNativeOwner: Bool = false,
                  replacingDownloadID: UUID? = nil, episodeReleaseDate: Date? = nil) async -> Row {
        lastRelease = episodeReleaseDate
        if replacingDownloadID != nil { precondition(requiresNativeOwner && nativeUsenetLease == nil) }
        calls.append(stream)
        let row = Row(meta: meta, remoteURL: resolvedURL.absoluteString, state: refused ? .failed : .queued)
        if !unsaved { DownloadStore.shared.records.append(row) }
        return row
    }
    func cancel(id: UUID) { DownloadStore.shared.records.removeAll { $0.id == id } }
    func reset() {
        DownloadStore.shared.records.removeAll()
        calls.removeAll()
        lastRelease = nil
        forcedURL = nil
        lookups.removeAll()
        refused = false
        unsaved = false
        retireDuringLookup = false
        BadSourceAutoRetrySetting.enabled = true
        NativeDownloadOwner.current = true
    }
}

@main enum DownloadSourceChoiceTests {
    static let filename = "Program.S01E02.2160p.WEB-DL.mkv"
    static func source(_ path: String, name: String = "2160p WEB-DL English", host: String = "cdn.invalid",
                       file: String = filename, hints: [String: Any] = [:], extras: [String: Any] = [:]) -> CoreStream {
        let defaults: [String: Any] = ["bingeGroup": "A", "filename": file, "videoSize": 234_567_890]
        let json: [String: Any] = ["name": name, "url": "https://\(host)/\(path)/\(file)",
                                   "behaviorHints": defaults.merging(hints) { _, value in value }]
        return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
            json.merging(extras) { _, value in value }))
    }
    @MainActor static func main() async {
        let manager = DownloadManager.shared, store = DownloadStore.shared
        let selected = source("a"), mirror = source("b")
        let wrong = source("c", name: "720p", file: "Program.S01E02.720p.mkv")
        let hash = String(repeating: "a", count: 40)
        let raw = source("raw", extras: ["url": NSNull(), "infoHash": hash, "fileIdx": 1])
        let misleading = source("smaller", file: "Program.S01E02.720p.mkv")
        let unknown = source("unknown", name: "Episode", file: "Episode.mkv")
        let choice = [wrong, misleading, raw, selected, mirror, unknown]
        precondition(DownloadSourcePolicy.filter(choice, minimum: 1_080, instant: false, cached: []) == [selected, mirror])
        precondition(DownloadSourcePolicy.filter([wrong, raw], minimum: 1_080, instant: false, cached: []).isEmpty)
        precondition(DownloadSourcePolicy.filter([raw], minimum: 1_080, instant: true, cached: []).isEmpty)
        precondition(DownloadSourcePolicy.filter([raw], minimum: 1_080, instant: true, cached: [hash]) == [raw])
        precondition(DownloadSourcePolicy.filter([unknown], minimum: 0, instant: false, cached: []) == [unknown])
        precondition(DownloadSourcePolicy.filter([mirror, selected], minimum: 2_160, instant: true, cached: []) == [mirror, selected])
        func named(_ path: String) -> CoreStream {
            source("checked", extras: ["url": "https://example.invalid/" + path])
        }
        for path in ["Program.S01E02.480p.mp4", "Program.S01E02.720p.mkv", "file?filename=Show.720p.mp4"] {
            precondition(DownloadSourcePolicy.filter([named(path)], minimum: 1_080, instant: false, cached: []).isEmpty)
        }
        precondition(DownloadSourcePolicy.filter([selected], minimum: 1_080, instant: false, cached: []) == [selected])
        print("PASS download floors preserve ranked releases, real file height and instant transport")
        let episode = DebridEpisode(season: 1, episode: 2)
        let meta = PlaybackMeta(libraryId: "series", videoId: "episode", type: "series", name: "Test",
                                poster: nil, season: 1, episode: 2)
        for test in ["refused", "late", "missing", "owner", "cache"] {
            manager.reset()
            manager.refused = test == "refused"
            manager.unsaved = test == "missing"
            manager.retireDuringLookup = test == "owner"
            let choice = test == "cache" ? source("raw", extras: ["url": NSNull(), "infoHash": String(repeating: "a", count: 40), "fileIdx": 1]) : selected
            let started = await DownloadPickCoordinator.startDownload(chosen: choice, providers: .init(),
                                                                     meta: meta, episode: episode, owner: .init())
            if test == "late" { store.records[0].state = .failed }
            await Task.yield()
            precondition(started == (test == "late") && manager.lookups == [choice], test)
            precondition(manager.calls == (["owner", "cache"].contains(test) ? [] : [choice]), test)
            if ["late", "refused"].contains(test) { precondition(store.records.count == 1 && store.records[0].state == .failed) }
        }
        print("PASS explicit source only, refusal, late failure, missing row, owner change and cache miss")
        manager.reset()
        func group(_ items: [CoreStream], id: String = "installed") -> CoreStreamSourceGroup {
            .init(id: id, addon: "Same label", streams: items)
        }
        func ranked(_ sources: [CoreStream], minimum: Int, instant: Bool = false) -> [CoreStream] {
            DownloadSourcePolicy.ranked([group(sources)], continuity: nil, pin: nil,
                sticky: ("Same label", "A"), language: "en", minimum: minimum, instant: instant, cached: [])
        }
        precondition(ranked([wrong, selected, misleading], minimum: 1_080) == [selected])
        precondition(ranked([wrong, raw], minimum: 1_080).isEmpty)
        precondition(ranked([raw], minimum: 1_080, instant: true).isEmpty)
        precondition(DownloadSourcePolicy.floor(preference: 720, label: 4_000, decoded: 1_080) == 2_160)
        precondition(DownloadSourcePolicy.floor(preference: 720, label: nil, decoded: 1_080) == 1_080)
        print("PASS ranked episode choices use download and measured quality without trading transport")
        func admits(_ other: CoreStream, in groups: [CoreStreamSourceGroup]? = nil) -> Bool {
            BatchDownloadMirror.find(for: selected, in: [other], groups: groups ?? [group([selected, other])],
                                     episode: episode, language: "en") != nil
        }
        let denied = [selected, wrong, source("b", name: "720p English"), source("b", name: "2160p 720p English"),
                      source("b", name: "2160p Italian"), source("b", name: "2160p English Uncached"),
                      source("b", name: "Program.S01E03.2160p English"), source("b", host: "other.invalid"),
                      source("b", hints: ["bingeGroup": "B"]), source("b", hints: ["videoSize": 999]),
                      source("b", hints: ["videoHash": "3456789abcdf0123"]),
                      source("b", hints: ["proxyHeaders": ["request": ["Referer": "synthetic"]]]),
                      source("b", extras: ["infoHash": "mixed"]), source("b", extras: ["nzbUrl": "https://nzb.invalid"]),
                      source("b", extras: ["vortxProvider": "jsplugin:test"])]
        precondition(admits(mirror), "a direct mirror of the same episode must remain reachable")
        precondition(!admits(mirror, in: [group([selected]), group([mirror], id: "other")]))
        precondition(!admits(mirror, in: [group([selected, mirror]), group([mirror], id: "ambiguous")]))
        let violations = denied.indices.filter { admits(denied[$0]) }
        if !violations.isEmpty { print("FAIL unsafe automatic choices at", violations); exit(1) }
        print("PASS exact origin, file and episode, quality and audio, no transport or provider change")
        for filename in ["Show.S01E03.2160p.mp4", "Show.S01E02-E03.2160p.mp4",
                         "Show.S01E02.sample.mp4", "Show.S01E02.720p.mp4"] {
            for redirect in [true, false] {
                manager.reset()
                let challenged = named(filename)
                let proposed = redirect ? selected : challenged
                manager.forcedURL = redirect ? challenged.url.flatMap(URL.init(string:)) : nil
                let outcome = await Batch().start(Job(permitsMirror: false), [proposed], groups: [group([proposed])])
                precondition(outcome != .queued && manager.calls.isEmpty)
            }
        }
        print("PASS direct and resolved members reject wrong episodes, packs, samples and lower real quality")
        for test in ["allowed", "wrong", "disabled", "revoked", "paused", "partial", "retired", "removed", "other", "refused", "missing"] {
            manager.reset()
            let batch = Batch()
            let rows = test == "wrong" ? [selected, wrong] : [selected, wrong, mirror]
            let outcome = await batch.start(Job(permitsMirror: test != "disabled"), rows, groups: [group(rows)])
            precondition(outcome == .queued && manager.calls == [selected])
            precondition(manager.lastRelease == ReleaseAgenda.automaticEpisodeDate("2035-05-02"))
            let id = store.records[0].id
            if test == "paused" { store.records[0].state = .paused; batch.handleBatchDownloadStates() }
            if test == "partial" { store.records[0].bytesDone = 100 }
            store.records[0].state = .failed
            batch.handleBatchDownloadStates()
            batch.handleBatchDownloadStates()
            switch test {
            case "revoked": BadSourceAutoRetrySetting.enabled = false
            case "retired": NativeDownloadOwner.current = false
            case "removed": store.records.removeAll()
            case "other": store.records.append(Row(meta: meta, remoteURL: wrong.url!, state: .queued))
            case "refused": manager.refused = true
            case "missing": manager.unsaved = true
            default: break
            }
            for _ in 1...20 { await Task.yield() }
            let retried = ["allowed", "refused", "missing"].contains(test)
            precondition(manager.calls == (retried ? [selected, mirror] : [selected]), test)
            precondition(manager.lookups.isEmpty, "a mirror never opens a provider")
            precondition((store.record(id: id) == nil) == ["allowed", "removed"].contains(test), test)
            if test == "allowed" { precondition(store.records.count == 1 && store.records[0].retryNote != nil) }
        }
        print("PASS one-shot batch, opt-out, late revocation, partial, pause, retire, delete, supersede and refusal")
    }
}
