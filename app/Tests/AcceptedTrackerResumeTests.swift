// Offline fixture. The runner supplies the real shadow lookup, proposal and player start policy.
import Foundation

struct PlaybackMeta {
    let libraryId: String
    let videoId: String
    var type = "movie"
    var season: Int?
    var episode: Int?
    var usesSeriesLifecycle: Bool { type == "series" }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var local: Double?
    var generation = UUID()
    func engineResumeSeconds(for meta: PlaybackMeta) -> Double? { local }
}
struct PlaybackMutationTarget {
    let generation: UUID
    @MainActor static func capture(core: CoreBridge) -> Self { .init(generation: core.generation) }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { generation == core.generation }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile: Equatable { var id = UUID(); var isKids = false; var usesEngineHistory = true }
    var active: Profile? = Profile()
    var needsPicker = false
    func resumeOffset(for meta: PlaybackMeta) -> Double { 0 }
}
struct ProfileSelectionRead: Equatable {
    var activeProfile: ProfileStore.Profile?
    var activeID: UUID? { activeProfile?.id }
    @MainActor static func snapshot() -> Self? { .init(activeProfile: ProfileStore.shared.active) }
}
@MainActor enum TraktAuth { static var storedSessionID: TraktSessionID? = .random() }
@MainActor enum ExternalSyncToggle {
    static let traktResumeSuggestion = "fixture"
    static var enabled = false
    static func isOn(_ key: String, default fallback: Bool) -> Bool { enabled || fallback }
}

#if !BEFORE_CUT_RESUME
typealias PlayerLoadToken = Int
@MainActor class PlaybackSpy {
    var activeLoadToken: PlayerLoadToken? = 1
    var seeks = [Double]()
    func seekForResume(to value: Double) { seeks.append(value) }
}
@MainActor final class AVPlayerEngineController: PlaybackSpy {
    var currentItemGeneration: UInt64 = 1
    var remountOnSeek = false
    override func seekForResume(to value: Double) {
        super.seekForResume(to: value)
        if remountOnSeek { currentItemGeneration += 1 }
    }
}
@MainActor class PlayerFixture {
    let trackerResume: AcceptedTrackerResume?
    var trackerAttempt = TrackerResumeAttempt<PlayerLoadToken>()
    var curMeta: PlaybackMeta?
    var meta: PlaybackMeta? { curMeta }
    var player: PlaybackSpy? = PlaybackSpy()
    var coordinator: PlayerFixture { self }
    var pendingAdvance: Int?
    var assetSanityDeferredStartToken: Int? = 1
    var hasStartedPlaying = true, isSeekable = true, permitsDecoderResumeSeek = true
    var effectivelyLive = false, isCurrentLiveStream = false, castOwnsPlayback = false
    var isTrailer = false
    var downloadedPlayback: Int?
    var assetSanityRequestedResume = 0.0, currentTime = 0.0, lastSaved = 0.0, lastReported = 0.0
    var suppressedResumeFloor: Double?, inFlightSeekTarget: Double?
    struct RetiredFloor { let media: Int; let seconds: Double }
    var retiredResumePersistenceFloor: RetiredFloor?
    func resumeMediaIdentity(for owner: PlayerLoadToken?) -> Int? { owner }
    var inFlightSeekIssuedAt = 0.0, resumeSeconds = 321.0
    var startAtSeconds: Double? = 321
    var appliedResume = false, appliedInitialResume = false
    var watchdog: Double?
    var initialOrigin = -1.0
    func armPostFrameResumeSeekWatchdog(target: Double, owner: Int = 1) { watchdog = target }
    init(_ offer: AcceptedTrackerResume?, _ item: PlaybackMeta) {
        trackerResume = offer
        curMeta = item
    }
}

#endif

@main enum AcceptedTrackerResumeTests {
    @MainActor static func main() {
        let film = PlaybackMeta(libraryId: "film", videoId: "film")
        let episode = PlaybackMeta(libraryId: "show", videoId: "show:1:2", type: "series", season: 1, episode: 2)
        let shadow = TraktPlaybackShadow.shared
        shadow.storage.progressByID = ["film": 50, "show|s1e2": 50]
        #if BEFORE_CUT_RESUME
        ExternalSyncToggle.enabled = true
        let suggestion = shadow.suggestion(for: film, localSeconds: nil, durationSeconds: 6000)!
        var gate = OneShotResumeAdmissionGate<TraktSessionID>()
        let seconds = gate.admit(suggestion.proposal, currentSessionID: TraktAuth.storedSessionID)?.seconds
        guard seconds == 3600 else { print("FAIL accepted 50% on 7200s has only the provisional 3000s"); exit(1) }
        #else
        func offer(_ meta: PlaybackMeta = film) -> AcceptedTrackerResume? {
            AcceptedTrackerResume.offer(for: meta, localSeconds: CoreBridge.shared.local, durationSeconds: 6000)
        }
        var count = 0
        func check(_ valid: Bool, _ message: String) {
            guard valid else { print("FAIL " + message); exit(1) }
            count += 1
            print("PASS " + message)
        }
        check(offer() == nil, "default off")
        ExternalSyncToggle.enabled = true
        let accepted = offer()!
        var gate = OneShotResumeAdmissionGate<TraktSessionID>()
        check(gate.admit(accepted.proposal, currentSessionID: .random()) == nil && !gate.isConsumed, "wrong session before launch")
        check(gate.admit(accepted.proposal, currentSessionID: TraktAuth.storedSessionID)?.seconds == 3000, "provisional timecode shown to the viewer")
        func measured(_ value: AcceptedTrackerResume, _ seconds: Double = 7200, _ meta: PlaybackMeta = film) -> Double? {
            var attempt = TrackerResumeAttempt<Int>()
            attempt.bind(1)
            return attempt.consume(value, owner: 1, meta: meta, duration: seconds)
        }
        check(measured(accepted) == 3600, "accepted 50% on 7200s")
        for surface in [TVSurface.self, TouchSurface.self] as [PlayerFixture.Type] {
            func run(_ offer: AcceptedTrackerResume?, _ configure: (PlayerFixture) -> Void = { _ in }) -> PlayerFixture {
                let view = surface == TVSurface.self ? TVSurface(offer, film) as PlayerFixture : TouchSurface(offer, film)
                configure(view)
                view.trackerAttempt.bind(1, generation: (view.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0)
                if let tv = view as? TVSurface { tv.dispatch() } else { (view as! TouchSurface).dispatch() }
                return view
            }
            let ordinary = run(nil)
            check(ordinary.player?.seeks == [] && ordinary.initialOrigin == 321, "ordinary offset is unaffected")
            let fresh = run(accepted)
            check(fresh.initialOrigin == 0 && fresh.player?.seeks == [3600] && fresh.watchdog == 3600 &&
                  fresh.currentTime == 3600 && fresh.suppressedResumeFloor == 3600,
                  "production player delays launch then seeks exactly once on the selected cut")
            let remux = run(accepted) { view in
                let player = AVPlayerEngineController()
                player.remountOnSeek = true
                view.player = player
            }
            check(remux.initialOrigin == 0 && remux.player?.seeks == [3600] && remux.watchdog == nil,
                  "remount uses measured source time, without arming a retired item watchdog")
            check(run(accepted) { $0.player = AVPlayerEngineController() }.player?.seeks == [3600],
                  "seekable AV mount uses measured duration")
            if surface == TouchSurface.self {
                check(run(accepted) { $0.castOwnsPlayback = true }.player?.seeks == [], "cast owns playback")
            }
            CoreBridge.shared.local = 1800
            let withLocal = offer()!
            CoreBridge.shared.local = 4000
            ExternalSyncToggle.enabled = false
            let revoked = run(withLocal)
            check(revoked.player?.seeks == [4000] && revoked.suppressedResumeFloor == 4000,
                  "toggle revoked during launch preserves newer local progress")
            let unavailable = run(withLocal) { $0.isSeekable = false }
            check(unavailable.player?.seeks == [] && unavailable.suppressedResumeFloor == 4000 &&
                  unavailable.retiredResumePersistenceFloor?.media == 1,
                  "unseekable source cannot write over newer local progress")
            let replacement = run(withLocal) { $0.trackerAttempt.bind(9) }
            check(replacement.player?.seeks == [] && replacement.suppressedResumeFloor == 4000,
                  "handover to a fallback protects local history without replaying the chip")
            let manual = run(withLocal) { $0.trackerAttempt.cancel() }
            check(manual.player?.seeks == [] && manual.suppressedResumeFloor == nil,
                  "manual seek retires both the chip and its automatic floor")
            ExternalSyncToggle.enabled = true
            shadow.storage.progressByID["film"] = 75
            check(run(withLocal).player?.seeks == [4000],
                  "a different cached percentage cannot replace the current local position")
            CoreBridge.shared.local = nil
            shadow.storage.progressByID["film"] = 50
            check(run(accepted) { $0.trackerAttempt.bind(9) }.player?.seeks == [],
                  "handover never replays an otherwise current percentage")
            check(run(accepted) { $0.effectivelyLive = true; $0.isCurrentLiveStream = true }.player?.seeks == [] &&
                  run(accepted) { $0.isSeekable = false }.player?.seeks == [] &&
                  run(accepted) { $0.isTrailer = true }.player?.seeks == [] &&
                  run(accepted) { $0.pendingAdvance = 1 }.player?.seeks == [] &&
                  run(accepted) { $0.downloadedPlayback = 1 }.player?.seeks == [] &&
                  run(accepted) { $0.assetSanityDeferredStartToken = 2 }.player?.seeks == [] &&
                  run(accepted) { $0.player?.activeLoadToken = 2 }.player?.seeks == [] &&
                  run(accepted) { $0.hasStartedPlaying = false }.player?.seeks == [],
                  "live, unseekable, trailer, pending, offline, stale and cold callbacks do not seek")
        }
        var remounted = TrackerResumeAttempt<Int>()
        remounted.bind(1, generation: 1)
        check(remounted.consume(accepted, owner: 1, generation: 2, meta: film, duration: 7200) == nil,
              "same-token AV replacement is not the original item")
        check(measured(accepted, 4800) == 2400, "shorter cut")
        check(measured(offer(episode)!, 7200, episode) == 3600, "same episode measured length")
        var wrong = episode
        wrong.episode = 3
        check(measured(offer(episode)!, 7200, wrong) == nil, "episode mismatch even with same title and video id")
        check(measured(accepted, 7200, episode) == nil, "wrong media")
        for seconds in [0.0, -1.0, Double.nan, Double.infinity, 100] {
            check(measured(accepted, seconds) == nil, "unusable or trivial measured time")
        }
        var attempt = TrackerResumeAttempt<Int>()
        attempt.bind(1)
        check(attempt.consume(accepted, owner: 2, meta: film, duration: 7200) == nil &&
              attempt.consume(accepted, owner: 1, meta: film, duration: 7200) == 3600 &&
              attempt.consume(accepted, owner: 1, meta: film, duration: 9000) == nil, "one seek on the admitted load only")
        attempt.cancel()
        check(attempt.applied == nil, "later user seek clears the launch target")
        var changed = TrackerResumeAttempt<Int>()
        changed.bind(1); changed.bind(2); changed.bind(1)
        check(changed.consume(accepted, owner: 1, meta: film, duration: 7200) == nil, "replacement and ABA")
        var manual = TrackerResumeAttempt<Int>()
        manual.cancel(); manual.bind(1)
        check(manual.consume(accepted, owner: 1, meta: film, duration: 7200) == nil, "user seek before duration")
        CoreBridge.shared.local = 4000
        check(!accepted.isCurrent(for: film) && measured(accepted) == 4000, "newer local position wins")
        CoreBridge.shared.local = 1800
        check(measured(accepted) == 1800, "even newer local progress behind the suggestion wins")
        let withLocal = offer()!
        check(measured(withLocal, 3700) == 1800, "re-evaluate local lead on the actual cut")
        check(measured(withLocal, 7200) == 3600, "explicit opt-in still works with unchanged older local progress")
        CoreBridge.shared.local = nil
        check(measured(withLocal) == nil, "rewind or reset is not overwritten")
        ExternalSyncToggle.enabled = false
        check(measured(accepted) == nil, "revoked toggle")
        ExternalSyncToggle.enabled = true
        shadow.storage.progressByID["film"] = 75
        check(measured(accepted) == nil, "a replacement remote value was never accepted")
        shadow.storage.progressByID["film"] = 50
        ProfileStore.shared.needsPicker = true
        check(measured(accepted) == nil, "profile picker")
        ProfileStore.shared.needsPicker = false
        ProfileStore.shared.active?.isKids = true
        check(measured(accepted) == nil, "Kids boundary")
        ProfileStore.shared.active?.isKids = false
        CoreBridge.shared.generation = UUID()
        check(measured(accepted) == nil, "owner replacement")
        let beforeLogout = offer()!
        TraktAuth.storedSessionID = .random()
        check(measured(beforeLogout) == nil, "session retired after source selection")
        CoreBridge.shared.local = 1300
        check(measured(beforeLogout) == 1300, "expired tracker does not erase independent local progress")
        CoreBridge.shared.generation = UUID()
        check(measured(beforeLogout) == nil, "local fallback cannot cross a viewer boundary")
        print("ALL PASS \(count)")
        #endif
    }
}
