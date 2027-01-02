import Foundation

/// Isolated collaborators. The app's episode decoder, release checks, picker and admission run unchanged.
@MainActor final class ProfileStore {
    struct Profile { var isKids = false }
    struct Picker { var pinChallenge: String? }
    static let shared = ProfileStore()
    var active: Profile? = Profile()
    var activeID: UUID? = UUID()
    var activeUsesEngineHistory = true
    var needsPicker = false
    var locked = false
    var watched = Set<String>()
    func pickerPresentation() -> Picker { Picker(pinChallenge: locked ? "locked" : nil) }
    func watchedVideoIds(forMeta: String) -> Set<String> { watched }
}

struct PlaybackMutationTarget {
    static func capture(core: CoreBridge) -> Self { Self() }
}

@MainActor final class CoreBridge {
    struct Details { var meta: CoreMetaItem?; var watchedVideoIds: [String]? }
    static let shared = CoreBridge()
    var metaDetails: Details?
    var usesNativeProfileState = true
    var playerActive = false
    var bound = true
    func nativePlaybackTargetIsCurrent(_ value: PlaybackMutationTarget) -> Bool { bound }
    // A sync of the same viewer keeps this answer; the fixtures here have no sync running.
    func nativeViewerTargetIsCurrent(_ target: PlaybackMutationTarget) -> Bool { nativePlaybackTargetIsCurrent(target) }
    func effectiveWatchedVideoIDs(for details: Details) -> Set<String> { Set(details.watchedVideoIds ?? []) }
}

@MainActor final class WatchPartyLobby {
    static let shared = WatchPartyLobby()
    var connected = false
}

@MainActor enum TraktEpisodeShadow {
    static var marks = Set<String>()
    static func watchedVideoIDs(showIdentity: String, videos: [CoreVideo]) -> Set<String> {
        marks.intersection(videos.map(\.id))
    }
}

@MainActor final class WholeEpisodeStore {
    struct Snapshot {
        let target: PlaybackMutationTarget
        let choices: WholeEpisodeChoices?
        let revision: UUID
        let key: String
    }
    static let shared = WholeEpisodeStore()
    var revision = UUID()
    var viewer: String? = "viewer"
    func snapshot(_ target: PlaybackMutationTarget, core: CoreBridge) -> Snapshot? {
        guard let viewer, let meta = core.metaDetails?.meta, let videos = meta.videos else { return nil }
        var labels = WholeEpisodeChoices()
        let rows = videos.map { AppleManualEpisodeNavigationCandidate(id: $0.id, season: $0.season, episode: $0.episode) }
        let index = WholeEpisodeIndex(series: meta.id, rows: rows, choices: labels)
        for row in rows where row.id == "hidden" || row.id == "omit" {
            precondition(labels.mark(row.id == "hidden" ? .filler : .recap, episode: row, in: index))
        }
        labels.filler.hide = true
        labels.recap.omit = true
        return Snapshot(target: target, choices: labels, revision: revision, key: viewer)
    }
    func key(_ target: PlaybackMutationTarget, core: CoreBridge) -> String? { viewer }
}

@main @MainActor enum EpisodeShuffleAdmissionTests {
    static func main() throws {
        let core = CoreBridge.shared, profiles = ProfileStore.shared
        let rows = """
        [{"id":"first","season":1,"episode":1},{"id":"two","season":1,"episode":2},
         {"id":"marked","season":1,"episode":3},{"id":"hidden","season":1,"episode":4},
         {"id":"omit","season":1,"episode":5},{"id":"special","season":1,"episode":6,"isSpecial":true},
         {"id":"future","season":1,"episode":7,"isReleased":false},
         {"id":"other","season":1,"episode":8,"seriesId":"different"},
         {"id":"partial","season":1,"episode":9,"partId":true},
         {"id":"invalid","season":1,"episode":10,"released":"2026-02-31T00:00:00Z"},
         {"id":"later","season":1,"episode":11,"released":"2999-01-01"},
         {"id":"foreign","season":1,"episode":12,"behaviorHints":{"isLive":true}},
         {"id":"alias-special","season":1,"episode":13,"is_special":true},
         {"id":"alias-unreleased","season":1,"episode":14,"behaviorHints":{"is_released":false}},
         {"id":"alias-part","season":1,"episode":15,"part_id":"part"},
         {"id":"alias-number","season":1,"episode":16,"behaviorHints":{"part_number":2}},
         {"id":"alias-scheduled","season":1,"episode":17,"is_scheduled":true},
         {"id":"alias-part-upper","season":1,"episode":18,"partID":"part"},
         {"id":"alias-part-flag","season":1,"episode":19,"isPart":true},
         {"id":"alias-part-snake","season":1,"episode":20,"behaviorHints":{"is_part":true}},
         {"id":"alias-trailer","season":1,"episode":21,"trailer":true},
         {"id":"three","season":2,"episode":1,"released":"2001-01-01","is_released":true,"is_special":false,
          "trailer":"https://example.invalid/preview.mp4","isPart":false}]
        """
        func metadata(live: Bool = false) throws -> CoreMetaItem {
            let data = Data("""
            {"id":"series","type":"series","name":"Test","hasScheduledVideos":\(live),"videos":\(rows)}
            """.utf8)
            return try JSONDecoder().decode(CoreMetaItem.self, from: data)
        }
        let meta = try metadata()
        core.metaDetails = CoreBridge.Details(meta: meta, watchedVideoIds: ["two"])
        TraktEpisodeShadow.marks = ["marked"]
        let choice = RandomPickPolicy.Shuffle(season: 1, avoidRepeats: true)
        func capture(_ pick: RandomPickPolicy.Shuffle, player: Bool = false) -> EpisodeShuffleAdmission? {
            EpisodeShuffleAdmission(choice: pick, meta: meta, core: core, profiles: profiles, inPlayer: player)
        }
        let offer = capture(choice)!
        func ids(_ admission: EpisodeShuffleAdmission) -> [String] {
            admission.candidates(core: core, profiles: profiles).map(\.id)
        }
        let flagged = meta.videos!.filter { $0.id.hasPrefix("alias-") }
        guard flagged.count == 9, flagged.allSatisfy({ $0.labelScope.allows(meta.id) && $0.advisoryScope.allows(meta.id) }),
              !ids(offer).contains(where: { $0.hasPrefix("alias-") }) else {
            print("FAIL provider aliases must veto shuffle only")
            exit(1)
        }
        precondition(ids(offer) == ["first"])
        let row = meta.videos![0]
        precondition(offer.permits(row, core: core, profiles: profiles))
        core.metaDetails?.watchedVideoIds = ["two", "first"]
        precondition(!offer.permits(row, core: core, profiles: profiles))
        core.metaDetails?.watchedVideoIds = nil
        precondition(ids(offer).isEmpty)
        let all = capture(.init(season: nil, avoidRepeats: false))!
        precondition(ids(all) == ["first", "two", "marked", "three"])
        core.metaDetails?.watchedVideoIds = []
        core.bound = false
        precondition(ids(offer).isEmpty)
        core.bound = true
        profiles.locked = true
        precondition(ids(all).isEmpty && capture(choice) == nil)
        profiles.locked = false
        profiles.active?.isKids = true
        precondition(ids(all).isEmpty && capture(choice) == nil)
        profiles.active?.isKids = false
        WatchPartyLobby.shared.connected = true
        precondition(ids(all).isEmpty)
        WatchPartyLobby.shared.connected = false
        core.playerActive = true
        precondition(ids(all).isEmpty)
        let playing = capture(choice, player: true)!
        precondition(ids(playing) == ["first", "two"])
        WholeEpisodeStore.shared.revision = UUID()
        precondition(ids(playing).isEmpty)
        core.playerActive = false
        WholeEpisodeStore.shared.viewer = nil
        precondition(capture(choice) == nil)
        WholeEpisodeStore.shared.viewer = "overlay"
        core.usesNativeProfileState = false
        profiles.activeUsesEngineHistory = false
        profiles.watched = ["first"]
        precondition(ids(capture(choice)!) == ["two"])
        let scheduled = try metadata(live: true)
        guard EpisodeShuffleAdmission(choice: choice, meta: scheduled, core: core, profiles: profiles) == nil else {
            print("FAIL scheduled series cannot become a shuffle")
            exit(1)
        }
        let mismatches = Data("""
        {"id":"tt1111111","type":"series","name":"Example","videos":[
         {"id":"tt1111111","season":1,"episode":1},{"id":"tt9999999:1:2","season":1,"episode":2},
         {"id":"tt1111111:2:3","season":1,"episode":3},{"id":"opaque-A","season":1,"episode":4},
         {"id":"opaque-B","season":1,"episode":4},{"id":"permitted-opaque","season":1,"episode":5},
         {"id":"tt1111111:1:6","season":1,"episode":6}]}
        """.utf8)
        let mixed = try JSONDecoder().decode(CoreMetaItem.self, from: mismatches)
        core.metaDetails = .init(meta: mixed, watchedVideoIds: [])
        let exact = EpisodeShuffleAdmission(choice: choice, meta: mixed, core: core, profiles: profiles)!
        guard ids(exact) == ["permitted-opaque", "tt1111111:1:6"] else {
            print("FAIL conflicting episode identities or ambiguous slots admitted")
            exit(1)
        }
        let alias = try JSONDecoder().decode(CoreMetaItem.self, from: Data("""
        {"id":"kitsu:32","type":"series","name":"Example","videos":[
         {"id":"tt1111111:1:1","season":1,"episode":1},{"id":"kitsu:32:2","season":1,"episode":2}]}
        """.utf8))
        core.metaDetails = .init(meta: alias, watchedVideoIds: [])
        let resolved = EpisodeShuffleAdmission(choice: choice, meta: alias, core: core, profiles: profiles)!
        precondition(ids(resolved) == ["tt1111111:1:1", "kitsu:32:2"])
        print("PASS production admission with synthetic metadata, profile changes, missing history, vetoes, labels and player state")
    }
}
