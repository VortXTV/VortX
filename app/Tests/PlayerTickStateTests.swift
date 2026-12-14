import Combine
import Foundation

// The harness extracts PlayerScreen's production tick ledger, its forwarding properties and the leaf
// clocks into `PlayerTickFixture`. `ProbeState` stands in for SwiftUI's @State and counts writes, so a
// write here is exactly a write that would invalidate the player body if body read that value.
struct PlayerLoadToken: Hashable, Sendable { let id = UUID() }

@propertyWrapper
struct ProbeState<Value> {
    final class Storage {
        var value: Value
        var writes = 0
        init(_ value: Value) { self.value = value }
    }
    let storage: Storage
    init(wrappedValue: Value) { storage = Storage(wrappedValue) }
    var wrappedValue: Value {
        get { storage.value }
        nonmutating set { storage.value = newValue; storage.writes += 1 }
    }
    var projectedValue: Storage { storage }
}

@main
struct PlayerTickStateTests {
    @MainActor static func main() {
        steadyTicksTouchNoState()
        optionalMetadataRetriesStayBounded()
        forwardersKeepValueSemantics()
        autoSkipRendersOnlyVisibleChanges()
        bufferClockPublishesOnlyChanges()
        hoverPreviewForwardsToItsLeaf()
        upNextCountdownMatchesFormerFormula()
        print("PASS steady playback ticks write no view state; evidence, dwell, raw position, auto-skip, buffer and hover keep their semantics")
    }

    static func optionalMetadataRetriesStayBounded() {
        let policy = PlayerMetadataRetry<Int>()
        var audio = 0, previews = 0
        for tick in 0..<240 {
            let now = Double(tick) / 4
            if policy.shouldRetryAudio(owner: 1, now: now) { audio += 1 }
            if policy.shouldCheckPreview(owner: 1, hdr: true, now: now) {
                policy.previewDenied(owner: 1, hdr: true, now: now)
                previews += 1
            }
        }
        precondition(audio == 10 && previews == 20)
        precondition(!policy.shouldRetryAudio(owner: 1, now: 59.9))
        policy.audioTracksChanged()
        precondition(policy.shouldRetryAudio(owner: 1, now: 59.9))
        precondition(!policy.shouldRetryAudio(owner: 1, now: 59.9))
        precondition(policy.shouldRetryAudio(owner: 2, now: 59.9))
        precondition(!policy.shouldCheckPreview(owner: 1, hdr: true, now: 59.9))
        precondition(policy.shouldCheckPreview(owner: 2, hdr: true, now: 59.9))
        precondition(policy.shouldCheckPreview(owner: 1, hdr: false, now: 59.9))
        precondition(policy.shouldRetryAudio(owner: 2, now: 0))
        precondition(policy.shouldCheckPreview(owner: 1, hdr: true, now: 0))
        print("PASS 240 ticks with unknown audio and rejected HDR need 10 audio and 20 eligibility checks")
    }

    @MainActor static func steadyTicksTouchNoState() {
        let screen = PlayerTickFixture()
        let token = PlayerLoadToken()
        screen.completionEvidence.begin(owner: token, mountGeneration: 0)
        screen.completionEvidence.recordDuration(3_000, owner: token)
        var last = 0.0
        for tick in 0..<400 {
            let d = 100 + Double(tick) * 0.25
            last = d
            screen.completionEvidence.recordPosition(d, owner: token, transportSettled: true)
            screen.lastRawTimePos = d
            screen.lastRawTimePosOwner = token
            screen.lastRawTimePosMountGeneration = 0
            screen.watchedDwell.reset()
            _ = AutoSkipCountdownPolicy.advance(state: &screen.autoSkipCountdown, mediaID: "tt0000001",
                                                segment: nil, position: d, playbackActive: true, delaySeconds: 5)
            screen.bufferedTime = d + 30
        }
        precondition(screen.$tickLedger.writes == 0, "the ledger reference itself is never reassigned")
        precondition(screen.$bufferClock.writes == 0 && screen.$seekHoverPreview.writes == 0)
        precondition(screen.$autoSkipCountdownShown.writes == 1, "only binding the media identity renders: \(screen.$autoSkipCountdownShown.writes)")
        precondition(screen.completionEvidence.settledProgress(owner: token)! == (last, 3_000))
        precondition(screen.lastRawTimePos == last && screen.lastRawTimePosOwner == token)
        precondition(screen.bufferedTime == last + 30)
        precondition(screen.autoSkipCountdown.lastPosition == last, "the authoritative countdown still tracks every tick")
        precondition(screen.autoSkipCountdownShown.lastPosition == nil)
    }

    /// The forwarders must behave exactly like the former @State value types.
    @MainActor static func forwardersKeepValueSemantics() {
        let screen = PlayerTickFixture()
        var evidence = PlaybackCompletionEvidence<PlayerLoadToken>()
        var dwell = WatchedPlaybackDwell<PlayerLoadToken>()
        let tokens = [PlayerLoadToken(), PlayerLoadToken()]
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        var clock = 0.0
        for _ in 0..<5_000 {
            let token = tokens[next(2)]
            let position = Double(next(3_100))
            clock += 0.25
            switch next(7) {
            case 0:
                let generation = UInt64(next(2))
                evidence.begin(owner: token, mountGeneration: generation)
                screen.completionEvidence.begin(owner: token, mountGeneration: generation)
            case 1:
                let settled = next(2) == 0
                evidence.recordPosition(position, owner: token, transportSettled: settled)
                screen.completionEvidence.recordPosition(position, owner: token, transportSettled: settled)
            case 2:
                evidence.recordDuration(3_000, owner: token)
                screen.completionEvidence.recordDuration(3_000, owner: token)
            case 3:
                evidence.invalidateSettledPosition(owner: token)
                screen.completionEvidence.invalidateSettledPosition(owner: token)
            case 4:
                let expected = evidence.consumeEOF(owner: token, isLive: false, isTrailer: false)
                precondition(screen.completionEvidence.consumeEOF(owner: token, isLive: false, isTrailer: false) == expected)
            case 5:
                let context = WatchedPlaybackDwell<PlayerLoadToken>.Context(
                    owner: token, libraryID: "tt0000001", videoID: "tt0000001:1:1",
                    episodeGeneration: 1, sourceGeneration: 1, seekGeneration: nil)
                let near = 2_700 + Double(next(300))
                let expected = dwell.observe(context: context, time: clock, position: near, duration: 3_000, rate: 1, eligible: true)
                precondition(screen.watchedDwell.observe(context: context, time: clock, position: near, duration: 3_000,
                                                         rate: 1, eligible: true) == expected)
            default:
                dwell.reset()
                screen.watchedDwell.reset()
            }
            for owner in tokens {
                let expected = evidence.settledProgress(owner: owner)
                let actual = screen.completionEvidence.settledProgress(owner: owner)
                precondition(expected?.position == actual?.position && expected?.duration == actual?.duration)
                precondition(evidence.observedDuration(owner: owner) == screen.completionEvidence.observedDuration(owner: owner))
            }
        }
        precondition(screen.$tickLedger.writes == 0)
    }

    @MainActor static func autoSkipRendersOnlyVisibleChanges() {
        let screen = PlayerTickFixture()
        let intro = SkipSegment(kind: .intro, start: 10, end: 70)
        var rendered = screen.autoSkipCountdownShown
        var expectedRenders = 0
        var skipped = false
        for tick in 0...320 {
            let d = Double(tick) * 0.25
            let segment = d >= intro.start && d < intro.end ? intro : nil
            let decision = AutoSkipCountdownPolicy.advance(state: &screen.autoSkipCountdown, mediaID: "tt0000002",
                                                           segment: segment, position: d, playbackActive: true, delaySeconds: 5)
            if case .skip = decision { skipped = true }
            let visible = screen.autoSkipCountdown.renderedState
            if visible != rendered { expectedRenders += 1; rendered = visible }
            precondition(screen.autoSkipCountdownShown == visible, "the rendered copy fell behind at \(d)")
        }
        precondition(skipped, "the countdown must still complete on playback time alone")
        precondition(screen.$autoSkipCountdownShown.writes == expectedRenders)
        precondition(expectedRenders < 40, "plain ticks rendered: \(expectedRenders) of 321")
        let before = screen.$autoSkipCountdownShown.writes
        AutoSkipCountdownPolicy.cancel(state: &screen.autoSkipCountdown, segment: intro)
        precondition(screen.$autoSkipCountdownShown.writes == before + 1 && screen.autoSkipCountdownShown.isSuppressed(for: intro))
        precondition(screen.autoSkipCountdownShown.epoch == screen.autoSkipCountdown.epoch)
    }

    @MainActor static func bufferClockPublishesOnlyChanges() {
        let screen = PlayerTickFixture()
        var published = 0
        let subscription = screen.bufferClock.objectWillChange.sink { _ in published += 1 }
        screen.bufferedTime = 42
        screen.bufferedTime = 42
        precondition(published == 1 && screen.bufferedTime == 42)
        screen.bufferedTime = 44.5
        screen.bufferedTime = 0   // a reload clears the band
        precondition(published == 3 && screen.bufferClock.bufferedTime == 0)
        subscription.cancel()
    }

    @MainActor static func hoverPreviewForwardsToItsLeaf() {
        let screen = PlayerTickFixture()
        var published = 0
        let subscription = screen.seekHoverPreview.objectWillChange.sink { _ in published += 1 }
        screen.hoverPreviewRatio = 0.5
        screen.hoverPreviewTime = 1_350
        precondition(screen.seekHoverPreview.ratio == 0.5 && screen.seekHoverPreview.time == 1_350)
        precondition(published == 2 && screen.$seekHoverPreview.writes == 0)
        screen.hoverPreviewTime = nil; screen.hoverPreviewRatio = nil
        precondition(screen.seekHoverPreview.time == nil && screen.seekHoverPreview.ratio == nil)
        subscription.cancel()
    }

    static func upNextCountdownMatchesFormerFormula() {
        func former(duration: Double, position: Double) -> Int? {
            guard duration > 60, position > 0 else { return nil }
            let remaining = duration - position
            guard remaining > 0, remaining <= 20 else { return nil }
            return Int(remaining.rounded(.up))
        }
        let durations: [Double] = [0, 59, 60, 61, 1_500, 2_700.4, .nan, .infinity, -1]
        for duration in durations {
            var positions: [Double] = [-1, 0, 0.1, .nan, .infinity]
            if duration.isFinite { positions += stride(from: max(0, duration - 25), through: duration + 2, by: 0.125).map { $0 } }
            for position in positions {
                precondition(PlayerTickPresentation.upNextRemainingSeconds(duration: duration, position: position)
                             == former(duration: duration, position: position), "\(duration) \(position)")
            }
        }
    }
}
