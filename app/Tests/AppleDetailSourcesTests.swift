// Run scripts/test-apple-detail-sources.sh. The runner compiles both production language
// refresh methods with synthetic stream groups and offline verification clients.
import Foundation

struct CoreStream: Sendable { let name: String?; var description: String? = nil }
struct Group: Sendable { let streams: [CoreStream] }
struct Details {
    let selected: CoreMetaSelection?
    init(id: String, stream: String?) {
        selected = .init(metaPath: .init(resource: "meta", type: "movie", id: id),
                         streamPath: stream.map { .init(resource: "stream", type: "movie", id: $0) })
    }
}

@MainActor final class Core {
    var profile = UUID()
    var streamsEpoch = 0
    var currentMetaLoadTarget: MetaLoadTarget?
    var metaDetails: Details?
    var groups: [Group] = []
    var reads = 0
    func streamGroups() -> [Group] { reads += 1; return groups }
}
struct PlaybackMutationTarget: Equatable {
    let profile: UUID
    @MainActor static func capture(core: Core) -> Self { Self(profile: core.profile) }
    @MainActor func stillOwnsCurrentContext(core: Core) -> Bool { core.profile == profile }
}
struct LivePage { var provider: String?; var isCurrent = true }
enum TMDBClient { static func spokenLanguages(imdbID: String?, type: String) async -> [String] { [] } }
enum LanguageIndexClient {
    @MainActor static var isEnabled = true
    @MainActor static var reads = 0
    @MainActor static var duringFetch: (() -> Void)?
    @MainActor static func fetch(contentKey: String) async -> [String] {
        reads += 1
        duringFetch?()
        duringFetch = nil
        return []
    }
    static func audioSubCodes(fromNames names: [String]) -> (audio: [String], sub: [String]) { (names, []) }
    static func verifiedAvailabilityChips(observedAudio: [String], observedSub: [String],
        availability: [String], tmdbSpoken: [String], limit: Int = 24) -> [(code: String, label: String)] {
        observedAudio.map { ($0, $0) }
    }
    static func contribute(contentKey: String, audioLangs: [String], subLangs: [String], provenance: String) async {}
}

@main @MainActor final class DetailFixture {
    let core = Core()
    let id = "tt123"
    let type = "movie"
    var metaRequestID: String { id }
    var liveChannelPage: LivePage?
    var languageContentKey: String? = "tt123"
    var ratingsImdbID: String? { languageContentKey }
    var langChips: [(code: String, label: String)] = []
    var langChipsDebounce: Task<Void, Never>?
    func displayGroups(_ groups: [Group]) -> [Group] { groups }
    // BEGIN DETAIL METHODS
    // END DETAIL METHODS

    static func main() async {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", CommandLine.arguments[1], label)
        }
        let page = DetailFixture()
        page.core.currentMetaLoadTarget = .init(metaID: page.id, streamID: page.id)
        page.core.metaDetails = .init(id: page.id, stream: page.id)
        for n in 1...32 {
            page.core.streamsEpoch += 1
            page.core.groups = [Group(streams: Array(repeating: CoreStream(name: "row-\(n)"), count: n))]
            page.refreshLanguageChips()
        }
        page.core.groups = [Group(streams: [CoreStream(name: "final", description: "sub")])]
        await page.langChipsDebounce?.value
        print("BURST", CommandLine.arguments[1], "32 updates, snapshots", page.core.reads, "index reads", LanguageIndexClient.reads)
        check(page.core.reads == 1 && page.langChips.map(\.code) == ["final", "sub"],
              "one post-debounce snapshot sees the final group")
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(LanguageIndexClient.reads == 1, "identical selection deduplicates requests")
        page.core.streamsEpoch += 1
        page.core.groups = [Group(streams: [CoreStream(name: "replacement")])]
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(page.langChips.map(\.code) == ["replacement"],
              "same-sized group replacement updates the result")
        let verifiedReads = LanguageIndexClient.reads
        page.core.streamsEpoch += 1
        page.core.groups.append(Group(streams: []))
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(LanguageIndexClient.reads == verifiedReads, "empty provider reply reuses verified language codes")
        page.core.streamsEpoch += 1
        page.core.groups = [Group(streams: [CoreStream(name: "expired")])]
        LanguageIndexClient.duringFetch = { page.core.profile = UUID() }
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(page.langChips.map(\.code) == ["replacement"] && LanguageIndexClient.duringFetch == nil,
              "profile switch during verification rejects a late result")
        page.core.groups = [Group(streams: [CoreStream(name: "new-profile")])]
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(page.langChips.map(\.code) == ["new-profile"], "new profile can refresh the same title")

        for cause in ["cancel", "profile", "episode", "title", "disabled", "live", "selection"] {
            let stale = DetailFixture()
            stale.core.currentMetaLoadTarget = page.core.currentMetaLoadTarget
            stale.core.metaDetails = page.core.metaDetails
            stale.core.groups = page.core.groups
            stale.refreshLanguageChips()
            switch cause {
            case "cancel": stale.langChipsDebounce?.cancel()
            case "profile": stale.core.profile = UUID()
            case "episode": stale.core.currentMetaLoadTarget = .init(metaID: page.id, streamID: "tt123:1:2")
            case "title": stale.languageContentKey = "tt456"
            case "live": stale.liveChannelPage = .init(provider: nil, isCurrent: false)
            case "selection": stale.core.metaDetails = .init(id: page.id, stream: "tt123:1:3")
            default: LanguageIndexClient.isEnabled = false
            }
            let reads = LanguageIndexClient.reads
            await stale.langChipsDebounce?.value
            check(stale.core.reads == 0 && stale.langChips.isEmpty && LanguageIndexClient.reads == reads,
                  cause + " prevents stale assembly and publication")
            LanguageIndexClient.isEnabled = true
        }
        // A covered page can be reopened with the same core epoch. Its display groups
        // (e.g. the Direct links only setting) can change without another provider event.
        page.core.groups = [Group(streams: [CoreStream(name: "reopened")])]
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(page.langChips.map(\.code) == ["reopened"], "reappearance refreshes a resident title without a new epoch")

        page.core.streamsEpoch += 1
        page.core.groups = [Group(streams: [CoreStream(name: "cancelled")])]
        let accepted = page.langChips.map(\.code)
        LanguageIndexClient.duringFetch = { page.langChipsDebounce?.cancel() }
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(page.langChips.map(\.code) == accepted && LanguageIndexClient.duringFetch == nil,
              "cancelled verification cannot replace the prior result")
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(page.langChips.map(\.code) == ["cancelled"], "cancelled request can retry without a new epoch")
        page.core.streamsEpoch += 1
        page.core.groups = [Group(streams: [CoreStream(name: "retired")])]
        LanguageIndexClient.duringFetch = { page.core.streamsEpoch += 1 }
        page.refreshLanguageChips()
        await page.langChipsDebounce?.value
        check(page.langChips.map(\.code) == ["cancelled"] && LanguageIndexClient.duringFetch == nil,
              "replacement during verification discards a stale reply")
        if failures > 0 { exit(1) }
    }
}
