import Foundation

// Compile the real session against isolated in-memory owners. An unrecognised
// dependency is a compile error instead of falling through to an app singleton.
@MainActor final class IntroDefaults {
    static let standard = IntroDefaults()
    var values: [String: Data] = [:]
    func data(forKey key: String) -> Data? { values[key] }
    func set(_ value: Data, forKey key: String) { values[key] = value }
}
@MainActor enum VortXSyncManager {
    static func suppressHousekeeping(_ writes: @escaping @MainActor () -> Void) { writes() }
}
enum RemoteConfig {
    struct Flags { func isFeatureOn(_ feature: String, default value: Bool) -> Bool { value } }
    static let snapshot = Flags()
}
struct TestProfile: Equatable { let profileID = UUID() }
enum TestTarget: Equatable { case native(TestProfile?) }
struct TestGrant: Equatable {
    let stamp = "fixture"
    @MainActor var target: TestTarget { AdvisoryViewer.current?.target ?? .native(nil) }
}
@MainActor final class RecommendationFeedback {
    static let shared = RecommendationFeedback()
    var viewer: TestGrant? { AdvisoryViewer.current?.grant }
}
@MainActor struct AdvisoryViewer: Equatable {
    static var current: Self? = Self()
    let grant = TestGrant()
    let key = "fixture-guide"
    var target: TestTarget = .native(TestProfile())
    func read() -> ContentAdvisory? { nil }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var activeID: UUID?
}
@MainActor final class WatchPartyLobby {
    static let shared = WatchPartyLobby()
    var connected = false
}
@MainActor final class FullscreenPlaybackGate {
    static let shared = FullscreenPlaybackGate()
    var playerActive = false
}
struct MetaLoadTarget: Equatable { let metaID: String }
struct TestDetails { var selectedEpisodeProvider: String?; var advisoryMetadata: CoreMetaItem? }
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var playerActive = false
    var currentMetaLoadTarget: MetaLoadTarget?
    var metaDetails: TestDetails?
}
@MainActor enum LastStreamStore {
    struct Entry: Equatable { let id = UUID() }
    static var saved: Entry?
    static func entry(for id: String, profileID: UUID?) -> Entry? { saved }
}
struct ResolvedPin: Equatable {}
struct SourceOrigin: Equatable {
    let id: String
    static func current(for stream: CoreStream, clicked: SourceOrigin?, groups: [Self]) -> Self? {
        guard groups.count == 1, clicked == nil || groups.first == clicked else { return nil }
        return groups.first
    }
}
@MainActor final class SourceListModel {
    struct EarlyWatch { let stream: CoreStream }
    struct PlaybackReceipt: Equatable { let id = UUID() }
    var groups = [SourceOrigin(id: "selected")]
    var best: CoreStream?
    var receipt: PlaybackReceipt? = .init()
    func playbackReceipt(pin: ResolvedPin?) -> PlaybackReceipt? { receipt }
    func playbackReceiptIsCurrent(_ value: PlaybackReceipt, pin: ResolvedPin?) -> Bool { receipt == value }
    func admittedEarlyWatchOrigin(_ source: CoreStream, offer: EarlyWatch, pin: ResolvedPin?) -> SourceOrigin? {
        source == best && source == offer.stream ? groups.first : nil
    }
}

@MainActor enum CinemaIntroSessionFixture {
    static func run(_ title: CoreMetaItem, _ check: (Bool, String) -> Void) throws {
        let bridge = CoreBridge.shared
        let list = SourceListModel()
        var best = try JSONDecoder().decode(CoreStream.self, from: Data(#"{"url":"https://fixture.invalid/file.mp4"}"#.utf8))
        let another = try JSONDecoder().decode(CoreStream.self, from: Data(#"{"url":"https://fixture.invalid/other.mp4"}"#.utf8))
        list.best = best
        let base = MetaLoadTarget(metaID: title.id)
        bridge.currentMetaLoadTarget = base
        bridge.metaDetails = TestDetails(selectedEpisodeProvider: "selected", advisoryMetadata: title)
        let viewer = AdvisoryViewer.current!
        guard case .native(let owner?) = viewer.target else { fatalError() }
        ProfileStore.shared.activeID = owner.profileID
        let key = CinemaIntro.Preferences.key(profile: owner.profileID, stamp: viewer.grant.stamp)
        var route = true
        var launches = 0
        func session(early: Bool = false) -> CinemaIntroSession? {
            CinemaIntroSession(entry: .init(titleID: title.id), source: best,
                early: early ? .init(stream: best) : nil, list: list, pin: nil, rating: nil,
                routeIsCurrent: { route }, restoreFocus: {}, launch: { _ in launches += 1 })
        }
        check(!CinemaIntroSession.optedIn && session() == nil && IntroDefaults.standard.values.isEmpty, "default has no side effects")
        let stored = try JSONEncoder().encode(CinemaIntro.Preferences(enabled: true))
        IntroDefaults.standard.set(stored, forKey: key)
        let current = session()!
        check(CinemaIntroSession.optedIn && current.current && current.sourceIsCurrent(pin: nil), "current manual Watch")
        let ordinary = best
        for parameter in ["exp=1800000000", "EXPIRE=1800000000000", "expiry=1800000000",
                          "expires=1800000000000", "expires=1900000000&exp=1800000000"] {
            best = try JSONDecoder().decode(CoreStream.self,
                from: Data(#"{"url":"https://fixture.invalid/movie.mp4?\#(parameter)"}"#.utf8))
            list.best = best
            for early in [true, false] {
                let ticket = session(early: early)!
                check(ticket.sourceIsCurrent(pin: nil, now: Date(timeIntervalSince1970: 1799999999)),
                      "delivery still current at handoff")
                check(!ticket.sourceIsCurrent(pin: nil, now: Date(timeIntervalSince1970: 1800000000)),
                      "delayed Watch rejects expired delivery")
            }
        }
        best = ordinary
        list.best = best
        bridge.currentMetaLoadTarget = .init(metaID: "different")
        check(!current.current && session() == nil, "title replaced")
        bridge.currentMetaLoadTarget = base
        bridge.metaDetails?.selectedEpisodeProvider = "replacement"
        check(!current.current, "metadata provider replaced")
        bridge.metaDetails?.selectedEpisodeProvider = "selected"
        IntroDefaults.standard.set(Data("changed".utf8), forKey: viewer.key)
        check(!current.current, "advisory guide changed while visible")
        IntroDefaults.standard.values[viewer.key] = nil
        route = false
        check(!current.current, "route dismissed")
        route = true
        FullscreenPlaybackGate.shared.playerActive = true
        check(!current.current && session() == nil, "another player")
        FullscreenPlaybackGate.shared.playerActive = false
        WatchPartyLobby.shared.connected = true
        check(!current.current && session() == nil, "party")
        WatchPartyLobby.shared.connected = false
        AdvisoryViewer.current = nil
        check(!current.current && session() == nil, "adult grant revoked")
        AdvisoryViewer.current = .init()
        check(!current.current && session() == nil, "different viewer")
        AdvisoryViewer.current = viewer
        IntroDefaults.standard.values.removeAll()
        check(!current.current && session() == nil, "opt-out")
        IntroDefaults.standard.set(stored, forKey: key)
        list.groups = [.init(id: "other")]
        check(!current.sourceIsCurrent(pin: nil), "source installation replaced")
        list.groups = [.init(id: "selected")]
        list.best = another
        check(!current.sourceIsCurrent(pin: nil), "quality or release changed")
        list.best = best
        list.receipt = .init()
        check(!current.sourceIsCurrent(pin: nil), "same row, fresh generation")
        list.receipt = nil
        check(session() == nil, "ordinary Watch never borrows early admission")
        let early = session(early: true)!
        check(early.sourceIsCurrent(pin: nil), "early direct origin")
        list.best = another
        check(!early.sourceIsCurrent(pin: nil), "early direct choice no longer admitted")
        list.best = best
        list.receipt = .init()
        LastStreamStore.saved = .init()
        let rewatch = session()
        check(rewatch?.sourceIsCurrent(pin: nil) == true, "completed film with saved release and zero offset")
        LastStreamStore.saved = .init()
        check(rewatch?.sourceIsCurrent(pin: nil) == false, "saved release replaced before handoff")
        check(launches == 0 && IntroDefaults.standard.values == [key: stored], "no implicit launch or writes")
    }
}
