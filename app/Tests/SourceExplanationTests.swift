import Foundation

// Just the player, account and settings boundaries. The ranker, model fields, projection,
// observation ledger, labels and full-record selection are the shipping implementations.
extension CoreStream {
    var playableURL: URL? { url.flatMap(URL.init(string:)) }
    var isYouTubeTrailer: Bool { url == nil && infoHash == nil && ytId != nil }
}
struct RankingAudioSnapshot { let audioLanguages: [String] }
enum TrackPreferences {
    @TaskLocal static var audioLanguagesOverride: [String]?
    static var current: RankingAudioSnapshot { .init(audioLanguages: audioLanguagesOverride ?? []) }
}
struct SourceBadgeViewer: Equatable { let profile: String }
struct SourceBadgeVisit: Equatable {
    let viewer: SourceBadgeViewer
    let selection: UInt64
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    nonisolated static func activeIsKids() -> Bool { false }
    var editableBadgeVisit: SourceBadgeVisit? = .init(viewer: .init(profile: "one"), selection: 1)
}
@MainActor final class DebridKeys {
    static let shared = DebridKeys()
    var revision: UInt64 = 0
}
@MainActor final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    var generation: UInt64 = 0
    func capture() -> Self { self }
}
struct PlaybackMeta {
    var libraryId: String
    var videoId: String
    var type: String = "series"
    var season: Int? = 1, episode: Int? = 1
}
@MainActor final class EpisodeReminderCenter {
    static let shared = EpisodeReminderCenter()
    var qualityConsent: UUID? = UUID()
}
private func prefs(order: Bool = false) -> StreamRanking.WorkerPreferences {
    let source = SourcePreferences.Snapshot(useAddonOrder: order, typeOrder: SourceType.allCases,
        noFiltersActive: false, keywordsAreRegex: false, excludeRegex: nil, includeRegex: nil,
        excludeTerms: ["rankdown"], includeTerms: [], preferTerms: ["secretword"], avoidBehavior: "rank",
        autoPickBest: false, safetyMode: "off", instantOnly: false, hideDeadTorrents: false,
        excludeAV1: false, hdrOnly: false, maxResolution: 0, minResolution: 0,
        hideUnknownResolution: false, preferredAudioOnly: false, maxFileSizeGB: 0)
    return .init(source: source, audioLanguages: ["en"], isKids: false)
}

@MainActor @main enum SourceExplanationTests {
    typealias Policy = SourceQuickFilterPolicy
    static func expect(_ result: @autoclosure () -> Bool, _ message: String) {
        guard result() else { print("FAIL", message); exit(1) }
        print("PASS", message)
    }

    static func main() throws {
        func row(_ name: String, _ url: String? = "https://test.invalid/f?key=private", header: String? = nil) -> CoreStream {
            var input: [String: Any] = ["name": name]
            if let url { input["url"] = url } else { input["infoHash"] = String(repeating: "a", count: 40) }
            if let header { input["behaviorHints"] = ["proxyHeaders": ["request": ["X-Test": header]]] }
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: input))
        }
        let a = row("Film 2026 1080p English x264 secretword")
        let b = row("Film 2026 2160p French AV1 rankdown")
        let c = row("Film 2026 HEVC")
        let unknown = row("Unlabelled")
        let unresolved = row("Film 1080p x264", nil)
        let conflicting = row("Film HEVC AV1")
        let machine = Policy.Device(hardware: [.h264, .hevc])
        let rows = [unknown, a, b, unresolved, c, conflicting, row("Relative HEVC", "/bad"), row("Link HEVC", "file:///test")]
        let group = CoreStreamSourceGroup(id: "first", addon: "Provider", streams: rows)
        var calls = 0
        let index = Policy.Index(groups: [group], includeReportedTags: false, reportedTags: { _ in calls += 1; return [] })
        let choice = Policy.Selection(device: machine)
        expect(choice.isActive && choice.requiresReportedTags && !choice.pills.isActive, "device mode is temporary and triggers detached preparation")
        expect(index.project(choice, cachedHashes: [], cachedUsenetURLs: []).isEmpty && calls == 0, "pending preparation never implies a match")
        let prepared = index.prepared(for: choice, reportedTags: { calls += 1; return StreamRanking.flavorTags($0) })!
        let visible = prepared.project(choice, cachedHashes: [], cachedUsenetURLs: [])
        expect(visible.first?.group.streams == [a, c], "show only direct links with one reported hardware codec")
        expect(visible.first?.rows.map(\.id) == [index.groups[0].rows[1].id, index.groups[0].rows[4].id], "identity and order survive filtering")
        expect(prepared.project(.init(), cachedHashes: [], cachedUsenetURLs: []).map(\.group) == [group] && calls == rows.count, "show all restores every candidate without another scan")
        expect(prepared.project(.init(codec: .av1, device: machine), cachedHashes: [], cachedUsenetURLs: []).isEmpty, "combines with codec choice")
        let badReports = ["Film no HEVC", "Film not H.264", "Film without x265", "Movie non-AVC",
                          "H264 MPEG-2", "H.264 H-265", "AV1 VP-9", "HEVC not supported", "AVC H.266"]
        let mixed = Policy.Index(groups: [.init(id: "mixed", addon: "Provider", streams: badReports.map { row($0) })],
                                 reportedTags: StreamRanking.flavorTags)
        let allDecoders = Policy.Selection(device: .init(hardware: [.hevc, .av1, .h264]))
        expect(mixed.project(allDecoders, cachedHashes: [], cachedUsenetURLs: []).isEmpty,
               "negations and conflicting formats never earn a hardware match")
        let large = CoreStreamSourceGroup(id: "second", addon: "Provider", streams: Array(repeating: a, count: 1200))
        var parsed = 0
        let many = Policy.Index(groups: [large], reportedTags: { _ in parsed += 1; return ["H.264"] })
        for _ in 0..<4 {
            expect(many.project(choice, cachedHashes: [], cachedUsenetURLs: []).first?.rows.count == 1200 && parsed == 1200, "1,200 rows keep their parsed reports")
        }
        let worker = prefs()
        let fit = StreamRanking.choiceFactors(a, preferences: worker)
        let demotion = StreamRanking.choiceFactors(b, preferences: worker)
        expect(fit.preferred && fit.audioMatch && !fit.audioPenalty && !fit.avoided, "uses actual preferred word and positive audio evidence")
        expect(demotion.audioPenalty && !demotion.audioMatch && demotion.avoided, "reports the actual Avoid and language penalties")
        let plain = StreamRanking.choiceFactors(b, preferences: prefs(order: true))
        expect(!plain.audioPenalty && !plain.avoided, "add-on order never claims a score penalty")
        let publication = SourceExplanations(preferences: worker, best: a, bestGroup: "first", manualOnly: [],
            pin: nil, continuity: nil, sticky: nil, viewer: .current)
        let top = publication.caption(index.groups[0].rows[1], available: true, confirmed: false, meta: nil)
        let lower = publication.caption(index.groups[0].rows[2], available: true, confirmed: false, meta: nil)
        let unavailable = publication.caption(index.groups[0].rows[3], available: false, confirmed: false, meta: nil)
        expect(top.contains("Top pick") && top.contains("Preferred audio") && !top.contains("secretword")
              && !top.contains("private") && !top.contains("cached"), "a direct link and preference terms are not cache proof or display text")
        expect(publication.recommendation(a)?.contains("Ranked as a ready link") == true
              && lower.contains("Lower rank for AV1"), "direct-link boost and AV1 demotion describe the active scoring path")
        let addonOrder = SourceExplanations(preferences: prefs(order: true), best: b, bestGroup: "first", manualOnly: [],
            pin: nil, continuity: nil, sticky: nil, viewer: .current)
        let ordered = addonOrder.recommendation(b) ?? ""
        expect(ordered.contains("Follows add-on order") && !ordered.contains("Lower rank") && !ordered.contains("ready link"),
               "manual add-on order omits score-specific reasons")
        expect(lower.contains("Avoid") && lower.contains("audio") && !lower.contains("Top pick"), "candidate explains actual negative score factors")
        expect(unavailable.contains("Unavailable") && !unavailable.contains("Top pick"), "unavailable routes carry an explicit reason")
        let player = SourceExplanations.player(stream: a, group: "first", meta: nil, audio: "en", viewer: .current)
        expect(player().contains("Selected audio") && !player().contains("Top pick"), "player panel explains its own audio ordering without asserting a Watch decision")
        try observations(a, b, row(a.name!, header: "two"))
        measuredReleases(a, b)
        TouchObservationHost().exercise(a, "touch")
        TVObservationHost().exercise(a, "tv")
        let menu = SourceExplanations.player(stream: a, group: "one", meta: PlaybackMeta(libraryId: "tt7654321", videoId: "tt7654321:1:1"),
                                              audio: "en", viewer: .current)
        expect(menu().contains("Playback was interrupted") && menu().contains("Audio seen at start"),
               "a matching menu reads the exact source's latest observation")
        ProfileStore.shared.editableBadgeVisit = nil
        expect(menu().isEmpty, "a retained player menu rechecks the visit")
        let locked = SourceExplanations(preferences: worker, best: a, bestGroup: "first", manualOnly: [],
            pin: nil, continuity: nil, sticky: nil, viewer: .current)
        let restricted = locked.caption(index.groups[0].rows[1], available: true, confirmed: true, meta: nil)
        expect(locked.recommendation(a) == nil && !restricted.contains("Top pick") && !restricted.contains("Preferred")
               && !restricted.contains("cache"), "a missing visit cannot reveal personalized labels")
    }

    static func measuredReleases(_ a: CoreStream, _ b: CoreStream) {
        typealias Notes = SourcePlaybackNotes
        let notes = Notes()
        let viewer = Notes.Viewer.current!
        let meta = PlaybackMeta(libraryId: "tt1234567", videoId: "tt1234567:1:1")
        let now = Date()
        let consent = UUID(), registry = UUID()
        func result(_ id: String = "tt1234567:1:1", type: String = "series", permission: UUID? = consent,
                    generation: UUID? = registry, elapsed: TimeInterval = 0) -> Notes.Quality? {
            notes.firstQuality(viewer: viewer, type: type, titleID: "tt1234567", videoID: id, consent: permission,
                               registry: generation, now: now.addingTimeInterval(elapsed))
        }
        func start(_ row: CoreStream, _ width: Int, _ height: Int, permission: UUID? = consent) {
            notes.record(.started(audio: true, captions: false), viewer: viewer, meta: meta, group: "one", stream: row,
                         measurement: .init(width: width, height: height, consent: permission, registry: registry), now: now)
        }
        var disputed = meta
        disputed.episode = 2
        notes.record(.started(audio: true, captions: false), viewer: viewer, meta: disputed, group: "one", stream: a,
                     measurement: .init(width: 3840, height: 2160, consent: consent, registry: registry), now: now)
        expect(result() == nil, "player coordinates must agree with the claimed episode ID")
        start(b, 0, 0)
        expect(result() == nil, "a 2160p label is not measured video")
        start(b, 3840, 2160, permission: nil)
        expect(result() == nil, "a start without consent cannot be revived")
        start(a, 1280, 720)
        expect(result() == .hd, "actual HD from an exact accepted start")
        expect(notes.qualityDeadlines == [now.addingTimeInterval(86_400)], "an open badge retires at the measured start deadline")
        expect(result("different") == nil && result(type: "movie") == nil, "separate episodes and media types")
        expect(result(permission: nil) == nil && result(permission: UUID()) == nil &&
               result(generation: UUID()) == nil && result(generation: nil) == nil, "consent and installation retirement")
        expect(result(elapsed: 86_400) == nil && result(elapsed: -1) == nil, "never stale or future evidence")
        start(b, 3840, 2160)
        expect(result() == .ultraHD, "a verified 4K start supersedes HD")
        notes.record(.interrupted, viewer: viewer, meta: meta, group: "one", stream: b, now: now)
        expect(result() == .hd, "a failed route loses only its own quality signal")
        notes.record(.mismatch, viewer: viewer, meta: meta, group: "one", stream: a, now: now)
        expect(result() == nil && notes.qualityDeadlines.isEmpty, "no valid route remains")
        start(a, 720, 480)
        expect(result() == nil, "SD never earns HD")
        start(a, 1920, 1080)
        CredentialScopeRegistry.shared.generation += 1
        expect(result() == nil, "retired viewer loses visible evidence immediately")
    }

    static func observations(_ a: CoreStream, _ b: CoreStream, _ variant: CoreStream) throws {
        typealias Notes = SourcePlaybackNotes
        let viewer = Notes.Viewer.current!
        let ledger = Notes()
        let meta = PlaybackMeta(libraryId: "m", videoId: "v")
        let now = Date()
        func lookup(_ stream: CoreStream, _ seconds: Double = 0, group: String = "one", media: PlaybackMeta? = nil) -> Notes.Status? {
            ledger.status(viewer: viewer, meta: media ?? meta, group: group, stream: stream, now: now.addingTimeInterval(seconds))
        }
        expect(lookup(a) == nil, "selection and manual pins are never playback evidence")
        ledger.record(.started(audio: true, captions: false), viewer: viewer, meta: meta, group: "one", stream: a, now: now)
        expect(lookup(a)?.lastStarted == true && lookup(a)?.audio == true && lookup(a)?.captions == false, "accepted start and observed tracks")
        expect(lookup(variant) == nil && lookup(a, group: "other") == nil && lookup(a, media: .init(libraryId: "m", videoId: "v2")) == nil, "headers, provider and episode are exact")
        ledger.record(.failedToStart, viewer: viewer, meta: meta, group: "one", stream: b, now: now)
        expect(lookup(b)?.failure == .failedToStart && lookup(a)?.lastStarted == true, "failure does not replace the last working source")
        ledger.record(.interrupted, viewer: viewer, meta: meta, group: "one", stream: a, now: now)
        expect(lookup(a)?.failure == .interrupted && lookup(a, 1801)?.failure == nil && lookup(a, 1801)?.lastStarted == true, "failure and success expire independently")
        ledger.record(.started(audio: false, captions: true), viewer: viewer, meta: meta, group: "one", stream: b, now: now.addingTimeInterval(1))
        expect(lookup(b, 2)?.lastStarted == true && lookup(b, 2)?.failure == nil && lookup(a, 2)?.lastStarted == false, "successful retry clears the failure and updates the latest source")
        expect(lookup(b, 86_402) == nil && lookup(a, -100) == nil, "expired and future timestamps cannot become proof")
        let visit = ProfileStore.shared.editableBadgeVisit
        ProfileStore.shared.editableBadgeVisit = nil
        expect(Notes.Viewer.current == nil && lookup(a) == nil, "Kids and locked profiles see no evidence")
        ProfileStore.shared.editableBadgeVisit = visit
        DebridKeys.shared.revision += 1
        expect(lookup(a) == nil, "provider revision retires earlier evidence")
        CredentialScopeRegistry.shared.generation += 1
        ledger.record(.failedToStart, viewer: viewer, meta: meta, group: "one", stream: a, now: now)
        expect(ledger.status(viewer: .current, meta: meta, group: "one", stream: a, now: now) == nil, "late record cannot cross the account boundary")
        for i in 0...Notes.capacity {
            ledger.record(.failedToStart, viewer: .current, meta: meta, group: "provider-\(i)", stream: a, now: now.addingTimeInterval(Double(i)))
        }
        expect(ledger.count == Notes.capacity && ledger.status(viewer: .current, meta: meta, group: "provider-0", stream: a, now: now) == nil, "fixed capacity evicts the oldest entry")
    }
}
