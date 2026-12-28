import Foundation
import MediaPlayer

@main
enum NowPlayingNextTrackTests {
    @MainActor static func main() {
        func check(_ condition: Bool, _ message: String) {
            guard condition else { print("FAIL  \(message)"); exit(1) }
            print("PASS  \(message)")
        }

        let first = AppleManualEpisodeNavigationCandidate(id: "first", season: 1, episode: 1)
        let second = AppleManualEpisodeNavigationCandidate(id: "second", season: 1, episode: 2)
        let ambiguous = AppleManualEpisodeNavigationCandidate(id: "alt", season: 1, episode: 2)
        check(NowPlayingNextTrackOffer.successor(of: "first", inventory: [first, second]) == "second",
              "only the existing adjacent episode is offered")
        check(NowPlayingNextTrackOffer.successor(of: "second", inventory: [first, second]) == nil,
              "last episode has no Next")
        check(NowPlayingNextTrackOffer.successor(of: "legacy-first", inventory: [first, second]) == nil,
              "a partly identified current episode has no system action")
        check(NowPlayingNextTrackOffer.successor(of: "first", inventory: [first, first, second]) == nil,
              "duplicate current identity is ambiguous")
        check(NowPlayingNextTrackOffer.successor(of: "first", inventory: [first, second, second]) == nil,
              "duplicate successor identity is ambiguous")
        check(NowPlayingNextTrackOffer.successor(of: "first", inventory: [first, second, ambiguous]) == nil,
              "competing successor coordinates are ambiguous")

        let unknownCurrent = AppleManualEpisodeNavigationCandidate(id: "first", season: nil, episode: 1)
        let duplicateCurrent = AppleManualEpisodeNavigationCandidate(id: "alt-first", season: 1, episode: 1)
        let third = AppleManualEpisodeNavigationCandidate(id: "third", season: 1, episode: 3)
        let seasonFinale = AppleManualEpisodeNavigationCandidate(id: "finale", season: 1, episode: 9)
        let nextPremiere = AppleManualEpisodeNavigationCandidate(id: "premiere", season: 2, episode: 1)
        let nextAfterPremiere = AppleManualEpisodeNavigationCandidate(id: "next-season-e2", season: 2, episode: 2)
        let skippedPremiere = AppleManualEpisodeNavigationCandidate(id: "later-premiere", season: 3, episode: 1)
        check(NowPlayingNextTrackOffer.successor(of: "first", inventory: [first, third]) == nil,
              "a partial same-season inventory cannot jump over an unknown episode")
        check(NowPlayingNextTrackOffer.successor(of: "first", inventory: [duplicateCurrent, first, second]) == nil,
              "competing coordinates disqualify the current episode even when its ID is unique")
        check(NowPlayingNextTrackOffer.successor(of: "first", inventory: [unknownCurrent, second]) == nil,
              "system Next requires proven coordinates for the current episode")
        check(NowPlayingNextTrackOffer.successor(of: "finale", inventory: [seasonFinale, nextPremiere]) == "premiere",
              "the first episode of the immediately following season is a valid successor")
        check(NowPlayingNextTrackOffer.successor(of: "finale", inventory: [seasonFinale, nextAfterPremiere]) == nil,
              "an incomplete new season cannot skip its premiere")
        check(NowPlayingNextTrackOffer.successor(of: "finale", inventory: [seasonFinale, skippedPremiere]) == nil,
              "a partial inventory cannot skip an entire season")

        let load = PlayerLoadToken()
        let offer = NowPlayingNextTrackOffer(load: load, episodeGeneration: 0, sourceGeneration: 0, episodeID: "second")
        let nextLoad = NowPlayingNextTrackOffer(load: PlayerLoadToken(), episodeGeneration: 0, sourceGeneration: 0, episodeID: "second")
        let afterCancellation = NowPlayingNextTrackOffer(load: load, episodeGeneration: 1, sourceGeneration: 0, episodeID: "second")
        let owner = UUID()
        let otherOwner = UUID()
        let registration = NowPlayingNextTrackRegistration()
        var liveOffer: NowPlayingNextTrackOffer? = offer
        var liveChecks = 0
        var presses = 0
        var accepts = true
        func context(for offer: NowPlayingNextTrackOffer) -> NowPlayingNextTrackContext {
            .init(load: offer.load, episodeGeneration: offer.episodeGeneration, sourceGeneration: offer.sourceGeneration,
                  episodeID: "first", videoReady: true, sourceAnchored: true, paused: false, endPromptPossible: false)
        }
        func refresh(_ proposed: NowPlayingNextTrackOffer?, owner newOwner: UUID = owner, revalidate: Bool = false) -> UUID? {
            registration.update(owner: newOwner, context: proposed.map(context(for:)), revalidate: revalidate, current: {
                liveChecks += 1
                return liveOffer
            }, perform: {
                presses += 1
                return accepts
            })
        }

        let original = refresh(offer)!
        let steadyOffer = (0..<1_200).allSatisfy { _ in refresh(offer) == original }
        check(steadyOffer && liveChecks == 1, "steady renders and ticks do not repeat full admission")
        check(registration.dispatch(original, revokeTarget: {}) && presses == 1, "valid Next reaches the manual action once")
        check(presses == 1 && liveChecks == 2, "registered Next validates the live offer before invoking")
        check(!registration.dispatch(original, revokeTarget: {}) && presses == 1, "duplicate queued input cannot start a second request")

        let cancelledVisit = refresh(offer)!
        liveOffer = nil
        check(!registration.dispatch(cancelledVisit, revokeTarget: {}) && presses == 1,
              "a live presentation or viewer change rejects a queued command")
        let priorCheck = liveChecks
        let steadyRejection = (0..<1_200).allSatisfy { _ in refresh(offer) == nil }
        check(steadyRejection && liveChecks == priorCheck + 1, "steady ineligible ticks do not repeat full admission")
        liveOffer = offer
        let rebuilt = refresh(offer, revalidate: true)
        check(rebuilt != nil && liveChecks == priorCheck + 2, "an inventory or registry edit reruns full admission")
        _ = refresh(nil)
        check(!registration.dispatch(rebuilt!, revokeTarget: {}) && presses == 1,
              "a blocking presentation transition retires the prior command")
        liveOffer = afterCancellation
        let restored = refresh(afterCancellation)!
        check(!registration.dispatch(cancelledVisit, revokeTarget: {}) && presses == 1, "cancel and restore cannot revive an old callback")

        liveOffer = nextLoad
        check(!registration.dispatch(restored, revokeTarget: {}) && presses == 1, "a replaced load rejects an existing target")
        let replacement = refresh(nextLoad, owner: otherOwner)!
        registration.clear(owner: owner)
        accepts = false
        var retired = 0
        check(!registration.dispatch(replacement, revokeTarget: { retired += 1 }) && presses == 2 && retired == 1,
              "an old owner cannot clear its replacement and failed manual admission is returned")
        check(!registration.dispatch(replacement, revokeTarget: {}) && presses == 2, "even a failed admission consumes its callback")
        accepts = true
        let renewed = refresh(nextLoad, owner: otherOwner)!
        registration.clear(owner: otherOwner)
        check(!registration.dispatch(renewed, revokeTarget: {}) && presses == 2, "teardown drops the current owner and action")

        let commands = MPRemoteCommandCenter.shared()
        func wire(_ owner: UUID) {
            NowPlayingCenter.wireCommands(owner: owner, play: {}, pause: {}, togglePause: {},
                                          seekBy: { _ in }, seekTo: { _ in }, stepSeconds: 10, canScrub: true)
        }
        wire(owner)
        check(!commands.nextTrackCommand.isEnabled && commands.skipForwardCommand.isEnabled,
              "a wired player without a successor offers regular seeking")
        NowPlayingCenter.setNextTrack(owner: otherOwner, context: context(for: offer), current: { offer }, perform: { true })
        check(!commands.nextTrackCommand.isEnabled, "another player cannot activate system Next")
        NowPlayingCenter.setNextTrack(owner: owner, context: context(for: offer), current: { offer }, perform: { true })
        check(commands.nextTrackCommand.isEnabled && !commands.previousTrackCommand.isEnabled
              && commands.skipForwardCommand.isEnabled, "the real MediaPlayer command enables only Next")
        wire(otherOwner)
        check(!commands.nextTrackCommand.isEnabled, "rewiring retires the earlier player's target")
        NowPlayingCenter.setNextTrack(owner: otherOwner, context: context(for: nextLoad), current: { nextLoad }, perform: { true })
        NowPlayingCenter.clear(owner: owner)
        check(commands.nextTrackCommand.isEnabled, "stale player teardown leaves the current command available")
        NowPlayingCenter.disableNextTrack(owner: otherOwner)
        check(!commands.nextTrackCommand.isEnabled, "revoked playback disables the actual system control")
        NowPlayingCenter.clear(owner: otherOwner)
    }
}
