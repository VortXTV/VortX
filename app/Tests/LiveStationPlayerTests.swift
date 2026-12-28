import Foundation

// Small engine doubles. The player adapter, delay ownership, station settings and track matching
// are compiled from production. No player, preferences domain or account is opened.
enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }
struct PlayerLoadToken: Equatable { let id = UUID() }
@MainActor final class CoreBridge { static let shared = CoreBridge() }
struct PlaybackMutationTarget: Equatable {
    let id: Int
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { id == 1 }
}
@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    func setAudioDelay(_ value: Double)
    func setVideoSize(_ value: String)
    func setAudioTrack(_ id: Int)
    func audioAndSubtitleTracks() -> (audio: [MPVTrack], subtitles: [MPVTrack])
}
@MainActor class MPVMetalViewController: PlayerEngine {
    var activeLoadToken: PlayerLoadToken? = PlayerLoadToken()
    var tracks = [MPVTrack]()
    var commands = [String]()
    var didSetSize: (() -> Void)?
    func audioAndSubtitleTracks() -> (audio: [MPVTrack], subtitles: [MPVTrack]) { (tracks, []) }
    func setAudioDelay(_ value: Double) { commands.append("delay \(value)") }
    func setVideoSize(_ value: String) { commands.append(value); didSetSize?() }
    func setAudioTrack(_ id: Int) { commands.append("audio \(id)") }
    func audioDelayReading(for token: PlayerLoadToken) -> (entry: Int64, track: Int, seconds: Double)? {
        guard token == activeLoadToken, let track = tracks.first else { return nil }
        return (1, track.id, 0)
    }
}
@MainActor final class AVPlayerEngineController: MPVMetalViewController { let isRemuxMounted = true }
struct TrackPreferences {
    static var current: Self { .init() }
    let rejectTerms = ["commentary"]
}
enum TrackSelector {
    static func isRejected(_ track: MPVTrack, _ words: [String]) -> Bool { words.contains(track.title) }
}
@MainActor final class LiveStationSession {
    struct Navigation { let owner = PlaybackMutationTarget(id: 1) }
    let navigation = Navigation()
    let load = PlayerLoadToken()
    var settings = LiveStationSettings(language: "fr", delay: -2, size: "fill")
    var canRestore = true
    var delayApplied = false
    var restore = LiveStationRestore()
    func audioChoice(tracks: [MPVTrack], manual: Bool, pending: String?) -> Int? {
        restore.audio(settings, tracks: tracks, manual: manual, pending: pending)
    }
}

@main @MainActor enum LiveStationPlayerTests {
    static func main() {
        let player = MPVMetalViewController()
        let session = LiveStationSession()
        var languages = [String]()
        func apply(_ engine: MPVMetalViewController, frame: Bool = false, viewer: Int = 1) {
            session.applySettings(to: engine, viewer: .init(id: viewer), firstFrame: frame, audioReady: true,
                                  manual: false, pending: nil, revision: 0, selected: { languages.append($0) })
        }
        apply(player, frame: true)
        player.activeLoadToken = session.load
        apply(player, frame: true, viewer: 2)
        session.canRestore = false
        apply(player, frame: true)
        precondition(player.commands.isEmpty)
        session.canRestore = true
        apply(player, frame: true)
        precondition(player.commands == ["fill"])
        player.tracks = [MPVTrack(id: 4, type: "audio", title: "commentary", lang: "fra", selected: false),
                         MPVTrack(id: 7, type: "audio", title: "", lang: "fr", selected: false)]
        apply(player)
        apply(player)
        precondition(player.commands == ["fill", "audio 7", "delay -0.2"] && languages == ["fr"])
        print("PASS active mount restores aspect, deferred language and signed sync exactly once")
        // The general preference can be retried when another language is discovered.
        // It must leave a valid, already-selected station language alone.
        session.restore = .init()
        let french = MPVTrack(id: 7, type: "audio", title: "", lang: "fr", selected: true)
        let english = MPVTrack(id: 8, type: "audio", title: "", lang: "en", selected: false)
        player.tracks = [french]
        apply(player)
        player.tracks.append(english)
        precondition(session.protectsAudio(player.tracks))
        apply(player)
        precondition(player.commands == ["fill", "audio 7", "delay -0.2"])
        precondition(!session.protectsAudio([english]))
        precondition(!session.protectsAudio([french, french]))
        precondition(!session.protectsAudio([.init(id: 4, type: "audio", title: "commentary", lang: "fr", selected: false)]))
        session.canRestore = false
        precondition(!session.protectsAudio([french]))
        session.canRestore = true
        print("PASS late languages cannot override a current station's eligible track")
        session.delayApplied = false
        session.restore = .init()
        let remux = AVPlayerEngineController()
        remux.tracks = player.tracks
        remux.activeLoadToken = session.load
        apply(remux)
        precondition(remux.commands == ["delay -0.2"])
        session.delayApplied = false
        player.commands = []
        player.didSetSize = { session.canRestore = false }
        apply(player, frame: true)
        precondition(player.commands == ["fill"])
        print("PASS remux keeps its own audio and a revoked session cannot issue more commands")
    }
}
