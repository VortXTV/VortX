// scripts/test-skip-transition.sh adds the production tick and manual action as an extension.
import Foundation

enum Haptics { static func success() {} }
enum DiagnosticsLog { static func log(_ group: String, _ event: String) {} }
enum Animation { case easeInOut(duration: Double) }
func withAnimation(_ animation: Animation? = nil, _ operation: () -> Void) { operation() }

@MainActor final class SkipTransitionPlayer {
    struct Party { var isFollowing = false }
    var watchPartyPanelModel: Party?
    var skipSegments = [SkipSegment]()
    var skipTimingPending = false
    var hasStartedPlaying = true, controlsVisible = false, isLocked = false, skipEditActive = false
    var isPaused = false, buffering = false, stillWatchingPrompt = false, loadFailed = false
    var upNextSuppressed = false, panel: String?, upNextRemaining: Double?
    var currentSkip: SkipSegment?, autoSkipCountdown = AutoSkipCountdownState()
    var autoSkipMediaIdentity = "episodeA"
    var currentTime = 20.0, duration = 1400.0, autoSkipDelaySeconds = 0.0
    var episodeSwitchGeneration = 0, sourceSwitchGeneration = 0
    var seeks = [Double]()

    func issueSeek(to destination: Double, reason: String) {
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown)
        seeks.append(destination)
    }

    func show(_ segment: SkipSegment) {
        skipSegments = [segment]
        updateCurrentSkip(at: currentTime)
    }
}

@main @MainActor enum SkipTransitionPlaybackTests {
    static func main() {
        var failures = 0
        func check(_ value: Bool, _ name: String) {
            if !value { failures += 1 }
            print(value ? "PASS" : "FAIL", name)
        }
        let chapter = SkipSegment(kind: .intro, start: 0, end: 60)
        for corrected in [SkipSegment(kind: .intro, start: 0, end: 90),
                          SkipSegment(kind: .intro, start: 0, end: 45),
                          SkipSegment(kind: .recap, start: 0, end: 55),
                          SkipSegment(kind: .intro, start: 6, end: 91)] {
            let p = SkipTransitionPlayer()
            p.show(chapter)
            let heldTap = p.makeTap(chapter)
            p.show(corrected)
            check(p.currentSkip == corrected, "prompt follows refreshed \(corrected.kind) end \(corrected.end)")
            heldTap()
            if corrected.kind == .intro {
                check(p.seeks == [corrected.end], "tap during correction seeks to updated end \(corrected.end)")
            } else {
                check(p.seeks.isEmpty, "a stale intro tap cannot skip a recap")
                p.makeTap(corrected)()
            }
            heldTap()
            check(p.seeks == [corrected.end] && p.currentSkip == nil,
                  "one manual seek to refreshed \(corrected.kind) end \(corrected.end)")
        }
        let p = SkipTransitionPlayer()
        p.show(chapter)
        let old = p.makeTap(chapter)
        p.autoSkipMediaIdentity = "episodeB"
        p.show(chapter)
        old()
        check(p.seeks.isEmpty, "identical marker on a later episode refuses the old tap")
        let wrongSource = p.makeTap(chapter)
        p.sourceSwitchGeneration += 1
        wrongSource()
        check(p.seeks.isEmpty, "new cut of the episode cannot use the old tap")
        let wrongEpisode = p.makeTap(chapter)
        p.episodeSwitchGeneration += 1
        wrongEpisode()
        check(p.seeks.isEmpty, "a repeated media ID still requires the same episode load")
        p.controlsVisible = true
        p.isPaused = true
        let pending = p.makeTap(chapter)
        AutoSkipCountdownPolicy.invalidatePending(state: &p.autoSkipCountdown)
        pending()
        check(p.seeks == [60], "paused manual action works despite an invalidated countdown")

        let scrub = SkipTransitionPlayer()
        scrub.show(chapter)
        let beforeScrub = scrub.makeTap(chapter)
        scrub.currentTime = 300
        AutoSkipCountdownPolicy.invalidatePending(state: &scrub.autoSkipCountdown)
        beforeScrub()
        check(scrub.seeks.isEmpty, "scrubbing away before release never seeks backwards")
        let paused = SkipTransitionPlayer()
        paused.show(chapter)
        let beforeCancel = paused.makeTap(chapter)
        AutoSkipCountdownPolicy.cancel(state: &paused.autoSkipCountdown, segment: chapter)
        beforeCancel()
        check(paused.seeks.isEmpty, "the cancelled pill cannot skip")
        for (start, end) in [(25.0, 105.0), (147.0, 238.0)] {
            let player = SkipTransitionPlayer()
            let recap = SkipSegment(kind: .recap, start: 0, end: start)
            let intro = SkipSegment(kind: .intro, start: start, end: end)
            player.skipSegments = [recap, intro]
            player.updateCurrentSkip(at: player.currentTime)
            player.makeTap(recap)()
            check(player.seeks == [start] && player.currentSkip == intro, "recap stops at this episode’s intro \(start)")
            player.makeTap(intro)()
            check(player.seeks == [start, end] && player.currentSkip == nil, "intro seeks to this episode’s end \(end)")
        }

        let chain = [10.0, 18, 26].map { SegmentCandidate(kind: .intro, start: $0, end: $0 + 10,
                                                        source: .chapter, confidence: 0.8) }
        let orders = [[0,1,2], [0,2,1], [1,0,2], [1,2,0], [2,0,1], [2,1,0]]
        for order in orders {
            check(SegmentResolver.resolve(order.map { chain[$0] }, duration: 100).map(\.start) == [10, 26],
                  "observed boundaries survive a chain in order \(order)")
        }
        let credits = SegmentCandidate(kind: .credits, start: 68, end: 100, source: .crowdAPI, confidence: 0.95)
        let file = [MPVChapter(title: "Post-credits scene", start: 78.125),
                    MPVChapter(title: "Crédits", start: 83), MPVChapter(title: "Mid Credits Scene", start: 94),
                    MPVChapter(title: "Ending a friendship", start: 96)]
        let protected = SegmentResolver.resolve([credits] + SkipSegments.chapterCandidates(chapters: file, duration: 100),
                                                duration: 100)
        check(protected == [SkipSegment(kind: .credits, start: 68, end: 78.125, manualOnly: true),
                            SkipSegment(kind: .credits, start: 83, end: 94)],
              "two story scenes survive a broad estimate and a misleading chapter")
        for raw in [file, Array(file.reversed())] {
            let plan = SegmentResolver.timeline(SkipSegments.chapterCandidates(chapters: Array(raw), duration: 100),
                                                duration: 100)
            check(plan.permitsHistory(at: 75, duration: 100, pending: false) &&
                  !plan.permitsHistory(at: 90, duration: 100, pending: false) &&
                  plan.permitsHistory(at: 96, duration: 100, pending: false) &&
                  !plan.permitsHistory(at: 96, duration: 100, pending: true),
                  "save ordinary resume progress without treating an outstanding scene as watched")
            check(plan.holdsAdvance(at: 94.1) && plan.holdsAdvance(at: 78) && !plan.holdsAdvance(at: 96),
                  "before and between scenes the end band cannot offer to move on")
        }
        let openScene = SegmentCandidate.story(start: 94, end: nil, source: .crowdAPI)
        let open = SegmentResolver.timeline([openScene, credits], duration: 100)
        check(open.holdsAdvance(at: 100), "an unknown scene end waits for real EOF")
        let longScene = SegmentCandidate.story(start: 94, end: 101, source: .crowdAPI)
        check(SegmentResolver.timeline([longScene], duration: 100).protectedUntil == 100,
              "known protection stops at the runtime while missing ends stay open")
        for score in [-0.1, 0, 0.01] {
            let cue = SegmentCandidate(kind: .intro, start: 1, end: 25, source: .crowdAPI,
                                       confidence: score, releaseMatched: true)
            check(SegmentResolver.resolve([cue], duration: 100).first?.manualOnly == (score <= 0),
                  "an exact release needs positive evidence for automatic action \(score)")
        }
        let stories = ["Mid-Credit", "Mid-Credit 2", "Post-Credits Scene 1", "Stinger 99", "彩蛋 9"]
        let ordinary = ["Stinger 0", "Stinger 01", "Stinger 100", "Stinger1", "Stinger 4 2",
                        "Post credits scene of the year", "Ending 2", "Preview 3", "Intro 1", "Main 99"]
        for label in stories + ordinary {
            let cues = SkipSegments.chapterCandidates(chapters: [MPVChapter(title: label, start: 85)], duration: 100)
            check(stories.contains(label) ? (cues.count == 1 && cues[0].kind == nil) : cues.isEmpty,
                  "recognise only exact numbered story stems \(label)")
        }
        let refreshed = SegmentResolver.timeline([], duration: 100.001)
        check(refreshed.segments.isEmpty && refreshed.terminalBoundary(pending: true).isInfinite &&
              refreshed.terminalBoundary(pending: false) == 0,
              "a duration refresh retires all old targets while awaiting the latest story")
        let cleared = refreshed.retiringDuration(pending: true).retiringDuration(pending: false)
        check(cleared.segments.isEmpty && cleared.terminalBoundary(pending: false).isInfinite,
              "a terminal clock reset during refresh preserves the effective hold without old buttons")
        let settled = SegmentResolver.timeline([credits, longScene], duration: 100).retiringDuration(pending: false)
        check(settled.segments.isEmpty && settled.protectedUntil == 100,
              "an already settled closing clock retains only the confirmed story limit")
        let player = SkipTransitionPlayer()
        player.currentTime = 69
        player.duration = 100
        player.skipSegments = protected
        player.updateCurrentSkip(at: 69)
        player.autoSkipDelaySeconds = 2
        for position in 70...73 {
            player.currentTime = Double(position)
            player.updateCurrentSkip(at: player.currentTime)
        }
        check(player.seeks.isEmpty && player.currentSkip != nil, "title-only markers always wait for a tap")
        if let current = player.currentSkip { player.makeTap(current)() }
        check(player.seeks == [78.125], "visible manual credits button stops at the first story")
        let lateCredits = SkipTransitionPlayer()
        lateCredits.autoSkipDelaySeconds = 2
        lateCredits.skipTimingPending = true
        lateCredits.duration = 100
        lateCredits.currentTime = 69
        lateCredits.show(SkipSegment(kind: .credits, start: 68, end: 99))
        for position in 70...74 {
            lateCredits.currentTime = Double(position)
            lateCredits.updateCurrentSkip(at: lateCredits.currentTime)
        }
        check(lateCredits.seeks.isEmpty && lateCredits.currentSkip != nil, "a late scene response holds automatic credits")
        let earlyTap = lateCredits.currentSkip.map { lateCredits.makeTap($0) }
        lateCredits.skipTimingPending = false
        lateCredits.skipSegments = protected
        lateCredits.updateCurrentSkip(at: lateCredits.currentTime)
        earlyTap?()
        check(lateCredits.seeks == [78.125], "a tap captured during lookup uses the current safe boundary")
        let split = SkipSegments.chapterCandidates(chapters: [
            MPVChapter(title: "Recap", start: 0), MPVChapter(title: "OP", start: 40),
            MPVChapter(title: "Main", start: 120),
        ], duration: 1400)
        let across = SegmentCandidate(kind: .intro, start: 0, end: 90, source: .crowdAPI, confidence: 0.95)
        let correction = SegmentCandidate(kind: .intro, start: 40, end: 125, source: .crowdAPI, confidence: 0.95, releaseMatched: true)
        let expectedRecap = SkipSegment(kind: .recap, start: 0, end: 40)
        for input in [split + [across], [across] + split] {
            check(SegmentResolver.resolve(input, duration: 1400) == [
                expectedRecap, SkipSegment(kind: .intro, start: 40, end: 120),
            ], "one estimate cannot swallow this file’s separate recap and opening")
        }
        check(SegmentResolver.resolve(split + [correction], duration: 1400) == [
            expectedRecap, SkipSegment(kind: .intro, start: 40, end: 125),
        ], "a compatible timing update can still improve the end")
        let otherCut = SegmentCandidate(kind: .intro, start: 180, end: 260, source: .crowdAPI, confidence: 1)
        check(SegmentResolver.resolve(split + [otherCut], duration: 1400).count == 2,
              "the opening on another cut cannot create a second skip inside a scene")
        let sceneNames = ["Stop", "Introduction to algebra", "Reopening the shop", "The neverending story", "Scene"]
        let chapters = zip(sceneNames, [1.0, 40, 80, 800, 930]).map { MPVChapter(title: $0, start: $1) }
        check(SkipSegments.detect(chapters: chapters, duration: 1400).isEmpty,
              "partial words in normal chapter titles do not create a skip")
        let guest = SkipTransitionPlayer()
        guest.watchPartyPanelModel = .init(isFollowing: true)
        guest.autoSkipDelaySeconds = 2
        for _ in 0..<6 {
            guest.show(chapter)
            guest.currentTime += 1
        }
        check(guest.seeks.isEmpty && guest.autoSkipCountdown.accruedPlaybackSeconds == 0,
              "a follower never advances automatically")
        if let visible = guest.currentSkip { guest.makeTap(visible)() }
        check(guest.seeks == [60], "a follower can use a visible manual button locally")
        if failures > 0 { exit(1) }
    }
}
