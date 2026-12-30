import Foundation

struct CoreStream: Sendable {
    let name: String
    let url: String?
    let isUsenet: Bool
    var isTorrent = false
    var installedServiceID: UUID? = nil
    var infoHash: String? = nil
    func playableURL(isEpisode: Bool) -> URL? { url.flatMap(URL.init(string:)) }
}
// This fixture isolates routing after the selector has validated an indexed peer.
enum WatchedRelease {
    static func peerMediaURL(_ row: CoreStream) -> URL? {
        row.isTorrent ? row.playableURL(isEpisode: true) : nil
    }
}
struct DebridEpisode: Sendable { let season: Int; let episode: Int }
enum DebridService: String, CaseIterable, Sendable {
    case torBox, realDebrid
    var poolProviderTag: String { rawValue }
}
enum UsenetLocalResolver {
    struct NativeOwner: Sendable { let generation: Int }
}
struct DebridPlaybackRef: Sendable {
    struct Lease: Sendable { func close() {} }
    let url: URL
    var nativeUsenetLease: Lease? { nil }
}

@MainActor final class DebridCoordinator {
    static let shared = DebridCoordinator()
    var calls: [String] = []
    var lastGate: Set<String>?
    var dispatches: [DebridService] = []
    var generation = 1
    var revision: UInt64 = 7
    var submissions: [String] = []
    var resolved: [String: URL] = [:]
    var onResolve: (() -> Void)?
    var delay: Duration = .zero
    var delays: [String: Duration] = [:]
    func resolvedPlaybackRef(for stream: CoreStream, episode: DebridEpisode?,
        confirmedCachedHashes: Set<String>?, waitForLocalUsenetNode: Bool,
        usenetResolveTimeout: Duration, providerEvidence: DebridProviderEvidence? = nil,
        permitsProviderCreate: Bool = false) async -> DebridPlaybackRef? {
        lastGate = confirmedCachedHashes
        if let providerEvidence {
            guard providerEvidence.admits(stream, revision: revision),
                  providerEvidence.owner.generation == generation else { return nil }
        }
        if permitsProviderCreate { dispatches.append(providerEvidence?.service ?? .realDebrid) }
        if permitsProviderCreate { submissions.append(stream.name) }
        calls.append(stream.name)
        onResolve?()
        let delay = delays[stream.name] ?? delay
        if delay > .zero { try? await Task.sleep(for: delay) }
        return resolved[stream.name].map(DebridPlaybackRef.init(url:))
    }
}

@main enum RankedEpisodeResolutionTests {
    @MainActor static func main() async {
        let bad = CoreStream(name: "chosen-nzb", url: "https://example.invalid/file.nzb", isUsenet: true)
        let good = CoreStream(name: "alternate-video", url: "https://example.invalid/video.mkv", isUsenet: false)
        let backend = DebridCoordinator.shared
        let hash = CoreStream(name: "[RD+] claimed cached", url: "http://localhost/file", isUsenet: false, isTorrent: true)
        let episode = DebridEpisode(season: 1, episode: 2)
        let ranked = (1...4).map { CoreStream(name: "row-\($0)", url: nil, isUsenet: false, isTorrent: true) }
        for origin: EpisodeResolutionBudget.Origin in [.manual, .automatic, .languageRecovery, .retry] {
            backend.submissions = []
            let intent = EpisodeResolutionBudget(episodeID: "ep", origin: origin, now: ProcessInfo.processInfo.systemUptime)
            _ = await EpisodeResolutionBudget.$current.withValue(intent) {
                await iOSResolveRankedEpisodeCandidate(ranked, episode: episode, requireInstant: true)
            }
            guard backend.submissions == (origin == .manual ? ["row-1"] : []) else {
                print("FAIL ranked episode resolution \(origin) submitted \(backend.submissions)")
                exit(1)
            }
        }
        print("PASS only the first manual episode leg may submit")
        let rawOnly = await iOSResolveRankedEpisodeCandidate([hash], episode: episode, requireInstant: true)
        precondition(rawOnly == nil, "a missing debrid link must never fall back to P2P")
        let usable = await iOSResolveRankedEpisodeCandidate([hash, good], episode: episode, requireInstant: true)
        precondition(usable?.stream.name == good.name, "a failed hash must leave the next eligible link reachable")
        let explicit = await iOSResolveRankedEpisodeCandidate([hash], episode: episode)
        precondition(explicit?.stream.isTorrent == true, "unrestricted choices still allow torrents")
        var attributed = hash
        attributed.infoHash = "OWNED"
        let providers = DebridProviderSnapshot(hashes: ["owned"], tags: ["owned": "torBox"],
            revision: 7, owner: .init(generation: 1))
        let manual = EpisodeResolutionBudget(episodeID: "ep", origin: .manual, now: ProcessInfo.processInfo.systemUptime)
        backend.dispatches = []
        let denied = await EpisodeResolutionBudget.$current.withValue(manual) {
            await iOSResolveRankedEpisodeCandidate([attributed], episode: episode, providers: providers)
        }
        precondition(backend.dispatches == [.torBox] && backend.lastGate == ["owned"],
            "losing aggregate cache state must not redirect the first submission")
        let peer = CoreStream(name: "local", url: "http://127.0.0.1:11470/\(String(repeating: "f", count: 40))/2",
                              isUsenet: false, isTorrent: true)
        let callsBeforePeer = backend.calls
        let indexed = await EpisodeResolutionBudget.$current.withValue(manual) {
            await iOSResolveRankedEpisodeCandidate([peer], episode: episode, continuePeer: true)
        }
        let instantOnly = await iOSResolveRankedEpisodeCandidate([peer], episode: episode,
                                                                  requireInstant: true, continuePeer: true)
        let vetoed = await iOSResolveRankedEpisodeCandidate([peer], episode: episode,
                                                             continuePeer: true, allowsRawTorrentFallback: { _ in false })
        precondition(indexed?.url == peer.playableURL(isEpisode: true) && indexed?.ref == nil &&
                     instantOnly == nil && vetoed == nil && backend.calls == callsBeforePeer,
                     "continuing a verified peer never asks the cloud resolver to create a job")
        let afterMiss = await iOSResolveRankedEpisodeCandidate([attributed, peer, good], episode: episode,
            providers: providers, allowsRawTorrentFallback: { _ in false })
        let firstPeer = await iOSResolveRankedEpisodeCandidate([peer], episode: episode, allowsRawTorrentFallback: { _ in false })
        backend.resolved[peer.name] = URL(string: "https://cdn.invalid/selected")
        let remote = await iOSResolveRankedEpisodeCandidate([attributed, peer], episode: episode,
            providers: providers, allowsRawTorrentFallback: { _ in false })
        backend.resolved[peer.name] = nil
        guard afterMiss?.index == 2, firstPeer?.index == 0, remote?.url.host == "cdn.invalid" else {
            print("FAIL a ranked download miss must skip local peers, retaining a first choice and resolved CDN")
            exit(1)
        }
        print("PASS a ranked download miss skips local peers, retaining a first choice and resolved CDN")
        for (generation, revision) in [(1, UInt64(8)), (2, UInt64(7))] {
            backend.generation = generation
            backend.revision = revision
            let stale = await EpisodeResolutionBudget.$current.withValue(manual) {
                await iOSResolveRankedEpisodeCandidate([attributed], episode: episode, providers: providers)
            }
            precondition(stale == nil && backend.dispatches == [.torBox],
                "stale facts must not reach a provider or peer fallback")
        }
        backend.generation = 1
        backend.revision = 7
        guard denied == nil else { print("FAIL known cached episode denial reached peer fallback"); exit(1) }
        print("PASS known cached episode refusal blocks peer fallback")
        var unknown = attributed
        unknown.infoHash = "NEW"
        precondition(providers.evidence(for: attributed)?.admits(unknown, revision: 7) == false)
        precondition(providers.evidence(for: good) == nil)
        let other = await iOSResolveRankedEpisodeCandidate([unknown], episode: episode, providers: providers)
        guard other?.stream.infoHash == "NEW", backend.lastGate == nil else {
            print("FAIL unrelated positive cache facts must not gate an unseen torrent")
            exit(1)
        }
        print("PASS unrelated cache facts do not gate an unseen torrent")
        backend.resolved[hash.name] = URL(string: "https://example.invalid/cached.mkv")!
        let cached = await iOSResolveRankedEpisodeCandidate([hash], episode: episode, requireInstant: true)
        precondition(cached?.url == backend.resolved[hash.name], "only the resolved debrid link may play")
        backend.calls = []
        backend.resolved = [:]
        let result = await iOSResolveRankedEpisodeCandidate([bad, good], episode: .init(season: 1, episode: 2))
        precondition(result?.index == 1 && result?.stream.name == good.name)
        precondition(result?.url == URL(string: good.url!))
        precondition(backend.calls == [bad.name, good.name], "initial resolution failure must try the next candidate")
        backend.calls = []
        backend.resolved[bad.name] = URL(string: "https://example.invalid/resolved.mkv")!
        let preferred = await iOSResolveRankedEpisodeCandidate([bad, good], episode: .init(season: 1, episode: 2))
        precondition(preferred?.index == 0 && backend.calls == [bad.name], "playable chosen release wins without resolving alternates")
        backend.calls = []
        backend.delay = .seconds(2)
        let started = ProcessInfo.processInfo.systemUptime
        let timedOut = await iOSResolveRankedEpisodeCandidate([bad], episode: .init(season: 1, episode: 2),
                                                              deadline: started + 0.05)
        precondition(timedOut == nil && ProcessInfo.processInfo.systemUptime - started < 1, "whole local+cloud resolution must obey owner deadline")
        backend.delay = .zero
        backend.resolved = [:]
        backend.calls = []
        backend.delays[bad.name] = .seconds(35)
        let fallbackStart = ProcessInfo.processInfo.systemUptime
        let boundedFallback = await iOSResolveRankedEpisodeCandidate([bad, good], episode: .init(season: 1, episode: 2),
            deadline: fallbackStart + 0.4)
        precondition(boundedFallback?.index == 1 && ProcessInfo.processInfo.systemUptime - fallbackStart < 0.4,
                     "cooperative35s NNTP fault cannot consume the alternate's reserved budget")
        backend.delays = [:]
        let inheritedBudget = EpisodeResolutionBudget(episodeID: "episode2", origin: .automatic,
                                                       now: ProcessInfo.processInfo.systemUptime - 40)
        let lateCandidate = await EpisodeResolutionBudget.$current.withValue(inheritedBudget) {
            await iOSResolveRankedEpisodeCandidate([good], episode: .init(season: 1, episode: 2))
        }
        precondition(lateCandidate?.stream.name == good.name,
                     "late candidate at40s is admitted inside the same request, not canceled by old30s timer")
        backend.calls = []
        let expired = await iOSResolveRankedEpisodeCandidate([bad, good], episode: nil,
                                                            deadline: ProcessInfo.processInfo.systemUptime - 1)
        precondition(expired == nil && backend.calls.isEmpty)
        var current = true
        backend.onResolve = { current = false }
        let replaced = await iOSResolveRankedEpisodeCandidate([bad, good], episode: .init(season: 1, episode: 2),
                                                             stillCurrent: { current })
        precondition(replaced == nil, "replacement during resolve must not enqueue/play its stale result")
        backend.onResolve = nil
        let cancelled = Task { await iOSResolveRankedEpisodeCandidate([bad, good], episode: nil) }
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        precondition(cancelledResult == nil)
        print("PASS production candidate resolver: chosen release, NZB-failure fallback, exact URL, expiry, owner replacement, cancellation; no network/media")
        // LC-7: the cold end-of-episode advance waits for the remembered add-on at most about 25 s of its
        // 65 s budget, so at least about 35 s remain for resolving and starting the source. Background
        // preparation keeps its 40 s window, and no attempt timeout grows to buy budget.
        let coldWindow = NextEpisodePreparationBudget.sourceWindow(
            wantedAddon: "AIOStreams", ordinary: SourceSettlementPolicy.maximumWait)
        precondition(coldWindow <= 25 && coldWindow >= SourceSettlementPolicy.maximumWait,
                     "the cold advance waits for the remembered add-on at most about 25 s")
        precondition(EpisodeResolutionBudget.maximumDuration - coldWindow >= 35,
                     "the cold advance keeps at least about 35 s to resolve and start the source")
        precondition(NextEpisodePreparationBudget.sourceWindow(wantedAddon: nil, ordinary: 20) == 20
                     && NextEpisodePreparationBudget.sourceWindow(wantedAddon: "", ordinary: 20) == 20,
                     "without a remembered add-on the ordinary settlement window applies")
        precondition(NextEpisodePreparationBudget.wantedAddonFetchBudget == 40
                     && NextEpisodePreparationBudget.attemptTimeout == 50
                     && EpisodeResolutionBudget.maximumDuration == 65,
                     "background preparation keeps its 40 s window and no timeout grows")
        print("PASS cold advance budget: remembered add-on window \(Int(coldWindow)) s of \(Int(EpisodeResolutionBudget.maximumDuration)) s; background window 40 s")
    }
}
