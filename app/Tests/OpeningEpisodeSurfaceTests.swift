import Foundation

// Runs the two players' own handover code. `OpeningEpisodeSurface.swift` is cut from TVPlayerView and
// PlayerScreen by scripts/test-opening-episode-surface.sh, so a handover that forgets the opening
// episode fails here with the players' real terminal route and first-frame rule.
enum MPVProperty { static let timePos = "time-pos" }

struct SurfaceContext: Equatable { var episode = 1, source = 1, resume = 1 }

@MainActor protocol OpeningEpisodeSurface: AnyObject {
    init()
    var active: PlayerLoadToken? { get set }
    var generation: Int { get set }
    func issue(_ token: PlayerLoadToken, outgoing: PlayerLoadToken)
    func supersede(with token: PlayerLoadToken?, issued: Bool)
    func demote(from old: PlayerLoadToken)
    func receive(_ token: PlayerLoadToken)
    func mounted(_ token: PlayerLoadToken)
    func route(_ token: PlayerLoadToken) -> EpisodePlaybackIdentity.TerminalEventRoute
    func canCommit(_ token: PlayerLoadToken) -> Bool
    func canHop() -> Bool
    var owner: PlayerLoadToken? { get }
    var keepsOldFacts: Bool { get }
    var heldSound: PlayerLoadToken? { get }
}

@main @MainActor enum OpeningEpisodeSurfaceTests {
    static var failures = 0
    static func check(_ value: Bool, _ name: String) {
        if !value { failures += 1 }
        print(value ? "PASS  \(name)" : "FAIL  \(name)")
    }

    static func run(_ name: String, _ make: () -> any OpeningEpisodeSurface) {
        let outgoing = PlayerLoadToken(), av = PlayerLoadToken(), mpv = PlayerLoadToken()
        /// The next episode opened in AVPlayer, AVPlayer gave up, and libmpv mounted with a token of its own.
        func handedOver() -> any OpeningEpisodeSurface {
            let surface = make()
            surface.issue(av, outgoing: outgoing)
            surface.active = av
            check(surface.route(av) == .pending, "\(name): the first player owns the opening episode")
            surface.demote(from: av)
            surface.active = mpv
            return surface
        }
        do {
            let surface = handedOver()
            surface.receive(mpv)
            check(surface.route(mpv) == .pending, "\(name): a failure of the second player belongs to the opening episode")
            check(surface.canHop(), "\(name): that failure may try the next copy")
            check(surface.route(av) == .stale, "\(name): a late message of the first player stays out")
        }
        do {
            let surface = handedOver()
            surface.receive(mpv)
            check(surface.canCommit(mpv), "\(name): the second player's first picture publishes the episode")
            check(!surface.canCommit(av), "\(name): the first player cannot publish it any more")
            check(!surface.keepsOldFacts, "\(name): length and tracks of the first attempt are dropped")
            check(surface.heldSound == mpv, "\(name): the sound stays held until the language is checked")
        }
        do {
            let surface = handedOver()
            surface.mounted(mpv)
            check(surface.canHop(), "\(name): a second player that stays silent can still be left at the time limit")
        }
        do {
            let surface = handedOver(), later = PlayerLoadToken()
            surface.supersede(with: later, issued: true)
            surface.generation += 1
            surface.receive(mpv)
            surface.mounted(mpv)
            check(surface.owner == later, "\(name): a later pick keeps its own player")
        }
        do {
            let surface = handedOver()
            surface.supersede(with: nil, issued: false)
            surface.receive(mpv)
            surface.mounted(mpv)
            check(surface.owner == nil && surface.route(mpv) != .pending,
                  "\(name): an episode that is still being searched is not given to the old file")
        }
    }

    static func main() {
        run("TV") { TVSurface() }
        run("iPhone and Mac") { PhoneSurface() }
        print(failures == 0 ? "PASS opening episode follows the player" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
