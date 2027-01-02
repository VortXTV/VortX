// scripts/test-skip-transition.sh adds the production tick and manual action as an extension.
import Foundation

enum Haptics { static func success() {} }
enum DiagnosticsLog { static func log(_ group: String, _ event: String) {} }
enum Animation { case easeInOut(duration: Double) }
func withAnimation(_ animation: Animation? = nil, _ operation: () -> Void) { operation() }

@MainActor final class SkipTransitionPlayer {
    struct Party { var isFollowing = false }
    struct SubtitleTiming { var earTool: String? }
    var subtitleTiming = SubtitleTiming()
    var watchPartyPanelModel: Party?
    var skipTimeline = SkipTimeline(segments: [], protectedUntil: 0)
    var skipSegments: [SkipSegment] {
        get { skipTimeline.segments }
        set { skipTimeline = SkipTimeline(segments: newValue, protectedUntil: 0) }
    }
    var autoSkipKinds = AutoSkipKinds()
    var ownsSkipCountdown = true
    var skipActionDelayed = false, skipReduceMotion = false
    var autoSkipCountdownShown: AutoSkipCountdownState { autoSkipCountdown }
    var watchPartyModel: Party? { watchPartyPanelModel }
    var controlsHidden: Bool { !controlsVisible }
    var showOptions = false, stillWatching = false, skipPillFocusedCancel = false
    var skipLookupRefreshing = false, isCreditsUpNext = false
    var skipPillDismissedSegment: SkipSegment?

    func sample(_ time: Double) {
        currentTime = time
        updateCurrentSkip(at: time)
    }

    func offset(_ seconds: Int) {
        let suite = "SkipTransition.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let viewer = UUID()
        defaults.set(seconds, forKey: AutoSkipKinds.introKey(viewer) + ".promptOffsetSeconds")
        autoSkipKinds = AutoSkipKinds.read(profile: viewer, in: defaults)
    }
    var skipTimingPending = false
    var hasStartedPlaying = true, controlsVisible = false, isLocked = false, skipEditActive = false
    var isPaused = false, buffering = false, stillWatchingPrompt = false, loadFailed = false
    var upNextSuppressed = false, panel: String?, upNextRemaining: Double?
    var currentSkip: SkipSegment?, autoSkipCountdown = AutoSkipCountdownState()
    var autoSkipMediaIdentity = "episodeA"
    var currentTime = 20.0, duration = 1400.0, autoSkipDelaySeconds = 0.0
    var episodeSwitchGeneration = 0, sourceSwitchGeneration = 0
    var seeks = [Double]()
    var hasNext = false
    var advances = [Bool]()

    // Run the real closing-credits decision and both host button handlers against a
    // recorder. A refusal or prompt still owns the action and must not trigger a tail seek.
    enum Phase { case active }
    enum Direction { case next }
    struct Item { let videoId: String }
    struct EpisodePlaybackIdentity {
        static func engineWritesAllowed(boundVideoID: String, displayedVideoID: String) -> Bool {
            boundVideoID == displayedVideoID
        }
    }
    struct ScrobbleCoordinator {
        static let shared = Self()
        @MainActor func playbackStopped(_ item: Item, position: Double, duration: Double, sessionToken: SkipTransitionPlayer) {
            precondition(item.videoId == "one" && position == duration && duration == sessionToken.duration)
            sessionToken.events.append("finished")
        }
    }
    var isEpisodePlaybackContext = true, leftPlayback = false, playbackExited = false
    var allowsWholeEpisodeChoices = true, sleepAtEpisodeEnd = false, episodeEndAutoplay = true
    var watchPartyScenePhase = Phase.active, showPlaybackProblem = false
    var completedEpisodeLoad: Int?, markedWatched = false, activeLoadToken: Int? = 7
    var hasNextEpisode: Bool { hasNext }
    var hasAiredNextEpisode: Bool { hasNext }
    var curMeta: Item? = Item(videoId: "one")
    var automaticEpisodeRoute: (target: String?, skipsEpisodes: Bool) { (hasNext ? "two" : nil, false) }
    var coordinator: SkipTransitionPlayer { self }
    var player: SkipTransitionPlayer? { self }
    var assetSanityAttempt: SkipTransitionPlayer { self }
    var playbackDeadlineClock: SkipTransitionPlayer { self }
    var core: SkipTransitionPlayer { self }
    var playbackSessionID: SkipTransitionPlayer { self }
    var playbackMutationTarget = 1, engineWritesOpen = true, enginePlayerVideoId = "one"
    var events = [String]()
    var nextAccepted = true
    var switchingEpisode = false
    var pendingAdvance: Int?, pendingManualEpisodeNavigation: Int?
    func callbackBelongsToCommittedMedia(_ owner: Int) -> Bool { owner == 7 }
    func isAccepted(owner: Int) -> Bool { owner == 7 }
    func automaticHistoryDuration(owner: Int) -> Double? { duration }
    func holdsSeekProgress(_ owner: Int) -> Bool { false }
    func episodeHasAired(_ target: String) -> Bool { hasNext }
    func markPlaybackWatched(_ item: Item, target: Int, sessionToken: SkipTransitionPlayer, allowEngineWrite: Bool) {
        precondition(item.videoId == "one" && completedEpisodeLoad == 7 && markedWatched && allowEngineWrite)
        events.append("watched")
    }
    func requestManualEpisodeNavigation(_ direction: Direction) -> Bool { advance(false) }
    func autoAdvanceDecision() -> Bool { advance(true) }
    func advanceToAiredEpisode(_ target: String) -> Bool { advance(true) }
    func advance(_ automatic: Bool) -> Bool {
        advances.append(automatic)
        switchingEpisode = nextAccepted
        events.append("handoff")
        return nextAccepted
    }

    func issueSeek(to destination: Double, reason: String) {
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown)
        if let visible = currentSkip, !visible.contains(destination) { currentSkip = nil }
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
        let opening = SkipSegment(kind: .intro, start: 30, end: 60.125)
        let lead = SkipTransitionPlayer()
        lead.offset(-5)
        lead.skipSegments = [opening]
        lead.sample(24.999)
        check(lead.currentSkip == nil, "a lead has a lower bound")
        lead.sample(25)
        check(lead.currentSkip == opening && lead.autoSkipCountdown.activeSegment == nil,
              "an early prompt leaves the countdown inactive")
        let early = lead.makeTap(opening)
        lead.sourceSwitchGeneration += 1
        early()
        check(lead.seeks.isEmpty, "an old early action cannot move a replacement source")
        let beforeRewind = lead.makeTap(opening)
        lead.currentTime = 10
        beforeRewind()
        check(lead.seeks.isEmpty, "a held early action rechecks the playhead")
        lead.sample(25)
        lead.makeTap(opening)()
        check(lead.seeks == [opening.end] && lead.autoSkipCountdown.isSuppressed(for: opening),
              "the early action seeks to the original fractional end exactly once")

        let late = SkipTransitionPlayer()
        late.offset(10)
        let brief = SkipSegment(kind: .intro, start: 0, end: 5.25, manualOnly: true)
        late.skipSegments = [brief]
        late.sample(4.249)
        check(late.skipActionDelayed, "a short intro can delay its manual action")
        #if tv
        check(late.skipPillSegment == nil, "no remote action while the only button is delayed")
        #endif
        late.makeTap(brief)()
        check(late.seeks.isEmpty, "a hidden manual action cannot skip")
        late.sample(4.25)
        check(late.currentSkip == brief && !late.skipActionDelayed, "a short intro leaves its last second")
        late.makeTap(brief)()
        check(late.seeks == [5.25], "delayed action keeps the admitted target")

        let barrier = SkipTransitionPlayer()
        barrier.offset(-10)
        let recapBefore = SkipSegment(kind: .recap, start: 22, end: 26)
        barrier.skipSegments = [recapBefore, opening]
        barrier.sample(20)
        check(barrier.currentSkip == nil, "a lead cannot jump across a future recap")
        barrier.sample(24)
        check(barrier.currentSkip == recapBefore, "a lead cannot replace the active recap")
        barrier.sample(26)
        check(barrier.currentSkip == opening, "an early intro becomes available after the recap")
        barrier.skipTimeline = SegmentResolver.timeline([
            .story(start: 21, end: 28.125, source: .chapter),
            SegmentCandidate(kind: .intro, start: 30, end: 60, source: .chapter, confidence: 1)
        ], duration: 300)
        barrier.sample(20)
        check(barrier.currentSkip == nil, "a lead cannot jump over an upcoming protected scene")
        barrier.sample(28)
        check(barrier.currentSkip == nil, "a lead cannot cut a protected scene short")
        barrier.sample(28.125)
        check(barrier.currentSkip?.kind == .intro, "a lead opens at the exact end of protection")
        barrier.hasStartedPlaying = false
        barrier.sample(29)
        check(barrier.currentSkip == nil, "a lead cannot expose an unstarted load")
        barrier.hasStartedPlaying = true
        barrier.sample(30)
        barrier.sample(60)
        check(barrier.currentSkip == nil, "the prompt ends at the real boundary")

        let chapterIntro = SegmentCandidate(kind: .intro, start: 30, end: 90, source: .chapter, confidence: 1)
        let original = SkipSegment(kind: .intro, start: 30, end: 90)
        for pending in [true, false] {
            let reason = pending ? "a pending lookup" : "an incomplete cache"
            let unconfirmed = SegmentResolver.timeline(
                pending ? [chapterIntro] : [chapterIntro, .incompleteCache], duration: 300)
            let held = SkipTransitionPlayer()
            held.offset(-10)
            held.skipSegments = [original]
            held.sample(20)
            let press = held.makeTap(original)
            held.skipTimingPending = pending
            held.skipTimeline = unconfirmed
            press()
            check(held.seeks.isEmpty, "a held lead rechecks \(reason) before seeking")

            let blocked = SkipTransitionPlayer()
            blocked.offset(-10)
            blocked.skipTimingPending = pending
            blocked.skipTimeline = unconfirmed
            blocked.sample(20)
            check(blocked.currentSkip == nil, "no leading prompt with \(reason)")
            blocked.sample(30)
            check(blocked.currentSkip == original && !blocked.skipActionDelayed,
                  "\(reason) preserves the true intro start")
            blocked.makeTap(original)()
            check(blocked.seeks == [90], "\(reason) preserves the admitted manual end")

            let refreshed = SkipTransitionPlayer()
            refreshed.offset(-10)
            refreshed.skipTimingPending = pending
            refreshed.skipTimeline = unconfirmed
            refreshed.sample(20)
            refreshed.skipTimingPending = false
            refreshed.skipTimeline = SegmentResolver.timeline([
                chapterIntro, .story(start: 25, end: 28, source: .crowdAPI)
            ], duration: 300)
            refreshed.sample(20)
            check(refreshed.currentSkip == nil, "a scene arriving after \(reason) protects the lead")
            refreshed.sample(28)
            check(refreshed.currentSkip == original, "a complete refresh unlocks only the safe lead")
        }

        for offset in [-10, 0, 10] {
            let viewer = SkipTransitionPlayer()
            viewer.offset(offset)
            viewer.skipSegments = [opening]
            viewer.autoSkipDelaySeconds = 5
            for time in 20...33 { viewer.sample(Double(time)) }
            check(viewer.seeks.isEmpty && viewer.autoSkipRemaining(for: opening) == 1,
                  "automatic clock and cancellation stay available at offset \(offset)")
            check(viewer.skipActionDelayed == (offset > 0), "only the manual action can wait at offset \(offset)")
            viewer.sample(34)
            check(viewer.seeks == [opening.end], "fixed automatic trigger at offset \(offset)")
        }
        #if tv
        let focus = SkipTransitionPlayer()
        focus.offset(2)
        focus.autoSkipDelaySeconds = 5
        focus.skipSegments = [opening]
        focus.sample(30)
        check(focus.skipPillSegment == opening && focus.skipActionDelayed,
              "the remote can cancel during the manual delay")
        focus.sample(31)
        focus.sample(32)
        check(focus.skipPillFocusedCancel && !focus.skipActionDelayed,
              "adding the manual button keeps remote focus on the visible Cancel action")
        #endif
        let cancel = SkipTransitionPlayer()
        cancel.autoSkipDelaySeconds = 5
        cancel.offset(10)
        cancel.skipSegments = [opening]
        cancel.sample(30)
        cancel.cancelAutomaticSkip(opening)
        for time in 31...41 { cancel.sample(Double(time)) }
        cancel.makeTap(opening)()
        check(cancel.seeks.isEmpty && cancel.autoSkipCountdown.isSuppressed(for: opening),
              "cancel during a delay also suppresses the eventual manual action")
        let reset = SkipTransitionPlayer()
        reset.offset(-100)
        reset.skipSegments = [opening]
        reset.sample(19.999)
        check(reset.currentSkip == nil, "out-of-range stored offsets are bounded")
        reset.sample(20)
        check(reset.currentSkip == opening, "a stored lead is limited to ten seconds")
        let held = reset.makeTap(opening)
        reset.offset(0)
        reset.sample(20)
        held()
        check(reset.currentSkip == nil && reset.seeks.isEmpty, "reset withdraws a lead and its stale action")
        reset.sample(30)
        check(reset.currentSkip == opening && !reset.skipActionDelayed, "zero restores the original start")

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
        #if !tv
        p.controlsVisible = true
        #endif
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
            #if tv
            player.sample(start)
            #endif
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
            check(plan.sceneHints == [.mid, .post], "distinct chapter markers without plot details")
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
        check(open.sceneHints == [.post], "positive provider marker")
        check(SegmentResolver.timeline([.incompleteCache, credits], duration: 100).sceneHints.isEmpty,
              "credits alone and incomplete caches never imply a scene")
        check(SegmentResolver.timeline([.story(start: 101, end: nil, source: .crowdAPI)], duration: 100).sceneHints.isEmpty,
              "discard out-of-range provider markers")
        check(open.retiringDuration(pending: true).sceneHints.isEmpty, "retire badges with their load")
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
            if label == "Stinger 99" || label == "彩蛋 9" {
                let scene = SegmentResolver.timeline(cues, duration: 100)
                check(scene.sceneHints.isEmpty && scene.holdsAdvance(at: 90), "generic scene protects without a timing claim")
            }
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
        let closingCue = SkipSegment(kind: .credits, start: 3400, end: 3437)
        for auto in [false, true] {
            let closing = SkipTransitionPlayer()
            closing.duration = 3438.464
            closing.currentTime = 3406
            closing.hasNext = true
            closing.autoSkipDelaySeconds = auto ? 2 : 0
            closing.show(closingCue)
            if auto {
                for position in 3407...3410 { closing.sample(Double(position)) }
            } else {
                closing.makeTap(closingCue)()
            }
            check(closing.advances == [auto] && closing.seeks.isEmpty,
                  "closing credits hand off once without a tail seek, automatic=\(auto)")
        }
        for manual in [false, true] {
            for accepted in [false, true] {
                let player = SkipTransitionPlayer()
                player.duration = 1000
                player.currentTime = 860
                player.hasNext = true
                player.nextAccepted = accepted
                player.autoSkipDelaySeconds = 2
                let cue = SkipSegment(kind: .credits, start: 860, end: 994, manualOnly: manual)
                player.show(cue)
                for position in 861...865 { player.sample(Double(position)) }
                if manual {
                    check(player.events.isEmpty, "manual-only credits never count down")
                    player.makeTap(cue)()
                }
                check(player.advances == [!manual] && player.seeks.isEmpty &&
                      player.events == ["watched", "finished", "handoff"],
                      "complete before a prompt or rejected switch, manual=\(manual), accepted=\(accepted)")
                _ = player.advancePastClosingCredits(cue, automatic: !manual)
                let retry = manual && !accepted
                check(player.events == ["watched", "finished", "handoff"] + (retry ? ["handoff"] : []),
                      "only a rejected manual handoff retries and never completes twice")
                player.switchingEpisode = false
                player.pendingAdvance = 1
                player.nextAccepted = true
                let before = player.events
                _ = player.advancePastClosingCredits(cue, automatic: false)
                player.pendingAdvance = nil
                player.pendingManualEpisodeNavigation = 1
                _ = player.advancePastClosingCredits(cue, automatic: false)
                check(player.events == before, "a pending lookup or inventory request owns the handoff")
                player.pendingManualEpisodeNavigation = nil
                _ = player.advancePastClosingCredits(cue, automatic: false)
                check(player.events == before + ["handoff"], "tap retries a failed accepted handoff once")
            }
        }
        let finalEpisode = SkipTransitionPlayer()
        finalEpisode.duration = 3438.464
        finalEpisode.currentTime = 3406
        finalEpisode.show(closingCue)
        finalEpisode.makeTap(closingCue)()
        check(finalEpisode.advances.isEmpty && finalEpisode.seeks == [3437],
              "no next episode leaves the final seek in charge")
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
        let disputed = SkipTransitionPlayer()
        disputed.autoSkipDelaySeconds = 2
        disputed.skipTimeline = SegmentResolver.timeline([chapterIntro,
            SegmentCandidate(kind: .intro, start: 31, end: 99, source: .crowdAPI,
                             confidence: 0.9, releaseMatched: true, identityConfirmed: true)], duration: 1400)
        for tick in 32...36 { disputed.sample(Double(tick)) }
        check(disputed.seeks.isEmpty && disputed.autoSkipRemaining(for: disputed.skipSegments[0]) == nil,
              "disagreeing exact timings cannot move playback even with the ordinary delay")
        if let cue = disputed.currentSkip { disputed.makeTap(cue)() }
        check(disputed.seeks == [90], "disagreement preserves an explicit skip to the admitted end")
        let override = SkipTransitionPlayer()
        override.autoSkipKinds.title.intro.mode = .automatic
        override.autoSkipKinds.title.intro.showButton = false
        override.skipSegments = [opening]
        override.sample(30)
        check(override.skipActionDelayed && override.autoSkipRemaining(for: opening) == 5,
              "hidden manual button leaves a cancellable countdown even if global Auto is off")
        override.makeTap(opening)()
        check(override.seeks.isEmpty, "a tap captured while the button is hidden cannot skip")
        override.cancelAutomaticSkip(opening)
        for t in 31...37 { override.sample(Double(t)) }
        check(override.seeks.isEmpty, "Cancel still wins over the title override")
        check(override.manualTitleSkip == opening && override.autoSkipCountdown.isSuppressed(for: opening),
              "Cancel suppresses the pill but retains an explicit action in the title menu")
        override.sample(65)
        check(override.manualTitleSkip == nil, "the menu cannot reuse Cancel after leaving the segment")
        override.sample(33)
        check(override.manualTitleSkip == opening && override.autoSkipRemaining(for: opening) == nil,
              "returning to a cancelled segment keeps only the explicit menu action")
        AutoSkipCountdownPolicy.complete(state: &override.autoSkipCountdown, segment: opening)
        check(override.manualTitleSkip == nil, "completed menu skip cannot repeat")
        override.autoSkipMediaIdentity = "episodeB"
        for t in 30...35 { override.sample(Double(t)) }
        check(override.seeks == [opening.end], "the next episode starts its own full countdown")
        let strict = SkipTransitionPlayer()
        strict.autoSkipKinds.title.requireAgreement = true
        strict.autoSkipDelaySeconds = 2
        strict.skipTimeline = SegmentResolver.timeline([chapterIntro], duration: 1400)
        for t in 30...34 { strict.sample(Double(t)) }
        check(strict.seeks.isEmpty && !strict.skipActionDelayed && strict.autoSkipRemaining(for: strict.currentSkip!) == nil,
              "one verified chapter still offers a manual action under strict agreement")
        strict.skipTimeline = SegmentResolver.timeline([chapterIntro,
            SegmentCandidate(kind: .intro, start: 30, end: 90, source: .crowdAPI,
                             confidence: 0.9, releaseMatched: true, identityConfirmed: true)], duration: 1400)
        strict.sample(35)
        strict.ownsSkipCountdown = false
        for t in 36...40 { strict.sample(Double(t)) }
        check(strict.seeks.isEmpty && strict.autoSkipRemaining(for: strict.currentSkip!) == nil,
              "a retired viewer or replacement load cannot use a saved Auto choice")
        strict.ownsSkipCountdown = true
        strict.sample(41)
        check(strict.seeks.isEmpty, "a returning owner cannot spend the retired countdown")
        for t in 42...44 { strict.sample(Double(t)) }
        check(strict.seeks == [90], "two independent same-cut timings admit the selected countdown")
        for completed in [false, true] {
            let adjusted = SkipTransitionPlayer()
            adjusted.autoSkipDelaySeconds = 2
            adjusted.skipSegments = [original]
            adjusted.sample(30)
            if completed { AutoSkipCountdownPolicy.complete(state: &adjusted.autoSkipCountdown, segment: original) }
            else { adjusted.cancelAutomaticSkip(original) }
            let replacement = SkipSegment(kind: .intro, start: 31, end: 92)
            adjusted.skipSegments = [replacement]
            for t in 31...35 { adjusted.sample(Double(t)) }
            check(adjusted.seeks.isEmpty && adjusted.autoSkipRemaining(for: replacement) == nil &&
                  adjusted.autoSkipCountdown.isSuppressed(for: replacement),
                  "a corrected cue cannot re-arm a cancelled or completed countdown")
            check(adjusted.manualTitleSkip == (completed ? nil : replacement),
                  "only Cancel keeps deliberate control over an equivalent replacement")
            for distinct in [SkipSegment(kind: .recap, start: 30, end: 90),
                             SkipSegment(kind: .intro, start: 32.001, end: 90),
                             SkipSegment(kind: .intro, start: 30, end: 92.001)] {
                check(!adjusted.autoSkipCountdown.isSuppressed(for: distinct),
                      "different kinds and distinct cues stay independent")
            }
            adjusted.autoSkipMediaIdentity = "episodeB"
            for t in 31...34 { adjusted.sample(Double(t)) }
            check(adjusted.seeks == [92], "equivalent timing on a new episode starts its own countdown")
        }
        let silent = SkipTransitionPlayer()
        silent.autoSkipDelaySeconds = 1
        silent.autoSkipKinds.title.intro.mode = .never
        silent.skipSegments = [opening]
        for t in 30...35 { silent.sample(Double(t)) }
        check(silent.seeks.isEmpty && silent.skipActionDelayed && silent.autoSkipRemaining(for: opening) == nil,
              "Never leaves the timeline intact without prompting or seeking")
        if failures > 0 { exit(1) }
    }
}
