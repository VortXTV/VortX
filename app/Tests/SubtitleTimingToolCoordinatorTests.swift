import Foundation

// The two hand tools through the subtitle timing coordinator (design S3, task A7), against the fake player of
// SubtitleTimingCoordinatorTests.swift: the line picker anchors on the viewer's own pause and lists the file a
// change applies to, read off the main thread; the ear bar takes its presses from an injected clock; both
// results take the normal hand path, and a new subtitle closes both with no change. Run by
// scripts/test-subtitle-timing-surface.sh.

private typealias C = SubtitleTimingContract

/// Mounts `Fixture.keyA` with its cues (lines at 1 s and 61 s) and lets the attempt end with no reference.
@MainActor private func showWithLines(_ coordinator: SubtitleTimingCoordinator, _ player: FakePlayer) {
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    player.calls = []
}

@MainActor private func delayWrites(_ player: FakePlayer) -> [String] {
    player.calls.filter { $0.hasPrefix("applyDelay") }
}

@MainActor private func toolRowsFollowTheSubtitle() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    let rows = coordinator.page().rows
    check(rows.contains(.line) && rows.contains(.tap), "an external subtitle with its cues offers both tools")
    let embedded = makeCoordinator(player)
    embedded.didMount(subtitleKey: "embedded:en:x", kind: .embedded, url: nil, mount: nil)
    check(!embedded.page().rows.contains(.line) && embedded.page().rows.contains(.tap),
          "an embedded track offers the ear tool only")
    embedded.openLineTool(paused: true, positionMs: 1000)
    check(embedded.linePicker == nil, "the line tool does not open without lines")
    player.externalDelayOnly = true
    let noDelay = makeCoordinator(player)
    noDelay.didMount(subtitleKey: "embedded:en:y", kind: .embedded, url: nil, mount: nil)
    noDelay.openEarTool(form: .touch, paused: false)
    check(noDelay.earTool == nil, "the ear tool does not open without a player delay")
}

@MainActor private func openedWhilePlayingWaitsForAPause() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: false, positionMs: 605_000)
    player.runJobs()
    check(coordinator.linePicker?.waitsForPause == true, "opened while playing, the picker waits for a pause")
    check(coordinator.linePicker?.shown.isEmpty == true, "no list is shown before the pause")
    check(!coordinator.pickLine(1) && delayWrites(player).isEmpty, "a pick with no pause changes nothing")
    check(coordinator.linePicker != nil, "the picker stays open after a pick with no pause")
}

@MainActor private func toolPauseAnchorsAndPickResumes() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: false, positionMs: 30_000)
    coordinator.playbackPaused(atMs: 62_000, byTool: true)
    coordinator.playbackPaused(atMs: 62_100, byTool: false)
    check(coordinator.linePicker?.tool.anchor?.pausedAtMs == 62_000 && coordinator.linePicker?.tool.anchor?.pausedByTool == true,
          "the player's echo of the tool's pause keeps the tool's anchor")
    check(coordinator.linePicker?.shown.isEmpty == true, "the list waits for its read")
    player.runJobs()
    check(coordinator.linePicker?.list?.cues == Fixture.cueList, "the list holds the subtitle's lines")
    check(coordinator.linePicker?.focus == 1, "the line nearest the pause is focused")
    check(coordinator.pickLine(1), "a pause the tool made resumes after the pick")
    check(delayWrites(player) == ["applyDelay(0.8)"], "the pick writes pause less the allowance less the line start")
    check(coordinator.state == .hand(Fixture.record(0.8, .none)), "the result is a plain hand value")
    check(coordinator.notice == SubtitleTimingLine(C.N_HAND, d: "+0.8"), "the result says the new timing")
    check(player.calls.contains("postCommunity(0.8)"), "a plain hand value from a tool takes the normal post path")
    check(coordinator.linePicker == nil, "the picker closes after the pick")
}

@MainActor private func viewerPauseNeverResumes() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: true, positionMs: 1_750)
    player.runJobs()
    check(coordinator.linePicker?.focus == 0, "opened while paused, the list is around the paused position")
    check(!coordinator.pickLine(0), "a pause the viewer made before opening never resumes")
    check(delayWrites(player) == ["applyDelay(0.5)"], "the pick is measured from the paused position")
}

@MainActor private func previewIsReversibleUntilConfirmed() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.nudge(0.5)
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    player.runJobs()
    player.calls = []
    guard let list = coordinator.linePicker else { check(false, "list available"); return }
    coordinator.compareLine(1, from: list.presentation)
    guard let first = coordinator.linePicker?.comparison else { check(false, "comparison available"); return }
    check(first.text == Fixture.cueList[1].text && first.currentMs == 61_500 && first.adjustedMs == 61_800,
          "the same cue and the current hand adjustment are the comparison baseline")
    check(player.calls.isEmpty && coordinator.state == .hand(Fixture.record(0.5, .none)),
          "inspecting a proposed timing never writes the player, timing memory or community")
    check(!coordinator.finishComparison(first.id, apply: false) && coordinator.linePicker?.comparison == nil &&
          coordinator.linePicker?.focus == list.focus && player.calls.isEmpty && coordinator.handSeconds == 0.5,
          "cancel keeps the exact previous hand timing, focus and pause")
    coordinator.compareLine(1, from: list.presentation)
    guard let second = coordinator.linePicker?.comparison else { check(false, "second comparison available"); return }
    check(first.id != second.id && !coordinator.finishComparison(first.id, apply: true) && player.calls.isEmpty,
          "a stale button cannot commit a new preview of the same line")
    coordinator.playbackSeeked()
    check(!coordinator.finishComparison(second.id, apply: true) && player.calls.isEmpty &&
          coordinator.linePicker?.comparison == nil, "seeking removes comparison authority")
    coordinator.playbackPaused(atMs: 62_000, byTool: true)
    coordinator.compareLine(1, from: list.presentation)
    check(coordinator.linePicker?.comparison == nil, "a visible row from before the seek cannot return")
    guard let fresh = coordinator.linePicker else { check(false, "fresh list available"); return }
    coordinator.compareLine(1, from: fresh.presentation)
    guard let next = coordinator.linePicker?.comparison else { check(false, "fresh comparison available"); return }
    check(coordinator.finishComparison(next.id, apply: true) && delayWrites(player) == ["applyDelay(0.8)"] &&
          coordinator.handSeconds == 0.8, "only Apply writes once and resumes the tool's own pause")
    check(!coordinator.finishComparison(next.id, apply: true) && delayWrites(player).count == 1,
          "a second Apply is inert")
    coordinator.openLineTool(paused: true, positionMs: 605_000)
    player.runJobs()
    guard let gap = coordinator.linePicker else { check(false, "gap list available"); return }
    player.calls = []
    coordinator.compareLine(1, from: gap.presentation)
    check(coordinator.linePicker?.comparison == nil && coordinator.handSeconds == 0.8 && delayWrites(player).isEmpty,
          "a pause far beyond the last spoken line cannot change the current hand adjustment")
    coordinator.closeTool(.line)
    coordinator.openLineTool(paused: true, positionMs: 62_500)
    player.runJobs()
    guard let final = coordinator.linePicker else { check(false, "last list available"); return }
    coordinator.compareLine(1, from: final.presentation)
    guard let old = coordinator.linePicker?.comparison else { check(false, "last comparison available"); return }
    coordinator.didMount(subtitleKey: "embedded:en:2", kind: .embedded, url: nil, mount: nil)
    player.calls = []
    check(!coordinator.finishComparison(old.id, apply: true) && player.calls.isEmpty,
          "selecting another subtitle invalidates the old comparison")

    let secondPlayer = FakePlayer()
    let session = makeCoordinator(player)
    showWithLines(session, player)
    session.openLineTool(paused: true, positionMs: 62_500)
    player.runJobs()
    guard let rows = session.linePicker else { check(false, "session list available"); return }
    session.compareLine(1, from: rows.presentation)
    guard let draft = session.linePicker?.comparison else { check(false, "session draft available"); return }
    session.bind(player.port, player: player)
    check(session.linePicker?.comparison?.id == draft.id, "refreshing the same player preserves its comparison")
    session.bind(secondPlayer.port, player: secondPlayer)
    check(session.linePicker == nil && !session.finishComparison(draft.id, apply: true) && secondPlayer.calls.isEmpty,
          "the previous player's comparison cannot write to a replacement player")
}

@MainActor private func aSeekAfterThePauseIsNoAnchor() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.playbackPaused(atMs: 10_000, byTool: false)
    coordinator.playbackSeeked()
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    player.runJobs()
    check(coordinator.linePicker?.waitsForPause == true, "paused, then a seek: the picker waits for a new pause")
    coordinator.closeTool(.line)
    coordinator.playbackResumed()
    coordinator.playbackPaused(atMs: 62_000, byTool: false)
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    player.runJobs()
    check(coordinator.linePicker?.focus == 1, "a pause after the seek anchors again")
    check(SubtitleTimingCoordinator.positionMs(seconds: 61.4996) == 61_500, "positions round to the millisecond")
    check(SubtitleTimingCoordinator.positionMs(seconds: .nan) == 0 && SubtitleTimingCoordinator.positionMs(seconds: -3) == 0,
          "a position off the clock reads as zero")
    check(SubtitleTimingCoordinator.positionMs(seconds: 1e300) == C.CUE_TIMELINE_MAX_MS, "a position past the timeline is held")
}

@MainActor private func seekWhileOpenDropsTheAnchor() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    player.runJobs()
    coordinator.playbackSeeked()
    check(coordinator.linePicker?.waitsForPause == true && coordinator.linePicker?.shown.isEmpty == true,
          "a seek drops the anchor and hides the list")
    check(!coordinator.pickLine(1) && delayWrites(player).isEmpty, "a pick after the seek changes nothing")
    coordinator.playbackResumed()
    coordinator.playbackPaused(atMs: 61_450, byTool: false)
    check(coordinator.linePicker?.focus == 1, "the next pause anchors again")
    check(!coordinator.pickLine(1), "a viewer pause does not resume")
    check(delayWrites(player) == ["applyDelay(0.2)"], "the new anchor is measured")
}

@MainActor private func theListFollowsTheFileOnScreen() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.nudge(0.5)
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    player.runJobs()
    check(coordinator.linePicker?.list?.handSeconds == 0.5, "the list is shifted by the hand value on screen")
    check(coordinator.pickLine(1) == false && coordinator.state == .hand(Fixture.record(0.8, .none)),
          "a pick adds to the hand value on screen")

    let drifting = FakePlayer()
    let corrected = makeCoordinator(drifting)
    mountAndShow(corrected, drifting, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    corrected.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 430)))
    corrected.openLineTool(paused: true, positionMs: 1_700)
    drifting.runJobs()
    check(corrected.linePicker?.list?.cues == [SubtitleTimedCue(startMs: 1430, endMs: 2512, text: "corrected")]
          && corrected.linePicker?.list?.handSeconds == 0, "after a drifting correction the corrected file is listed")
    drifting.calls = []
    _ = corrected.pickLine(0)
    drifting.runJobs()
    drifting.finishPrepared()
    check(drifting.calls == ["prepare(\(Fixture.keyA), engineCorrected)", "applyDelay(0.0)"],
          "the result is written on the corrected file once it is on screen")

    let moving = FakePlayer()
    let late = makeCoordinator(moving)
    mountAndShow(late, moving, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    late.openLineTool(paused: true, positionMs: 62_000)
    moving.runJobs()
    check(late.linePicker?.list?.handSeconds == 0, "checking lists the original file")
    late.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 430)))
    check(late.linePicker?.list == nil && late.linePicker?.tool.anchor?.pausedAtMs == 62_000,
          "a verdict while open reads the list again and keeps the anchor")
    moving.runJobs()
    check(late.linePicker?.list?.cues.first?.text == "corrected", "the new list is the corrected file")
}

/// A remote's search (design S3): the picker lists the matching lines, keeps the search through a new read of
/// the list, and a pick from the matches takes the normal hand path.
@MainActor private func aRemoteSearchKeepsToTheMatches() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    player.runJobs()
    check(coordinator.linePicker?.focus == 1, "the line nearest the pause is the viewer's line")
    coordinator.searchLines("ONE")
    check(coordinator.linePicker?.listing.lines == [0] && coordinator.linePicker?.focus == 0,
          "a search lists the matching line and focuses it")
    coordinator.searchLines("")
    check(coordinator.linePicker?.focus == 1 && coordinator.linePicker?.listing.lines == [0, 1],
          "clearing the search returns to the viewer's line")
    coordinator.searchLines("ONE")
    coordinator.moveLineFocus(1)
    check(coordinator.linePicker?.focus == 0, "the remote never moves onto a line the search hides")
    coordinator.searchLines("")
    check(coordinator.linePicker?.focus == 0, "the line the remote is on becomes the viewer's line")
    coordinator.searchLines("one")
    coordinator.playbackSeeked()
    coordinator.playbackPaused(atMs: 62_000, byTool: false)
    player.runJobs()
    check(coordinator.linePicker?.query == "one" && coordinator.linePicker?.focus == 0,
          "a new pause keeps the search")
    coordinator.searchLines("nobody")
    check(coordinator.linePicker?.listing.lines == [] && coordinator.linePicker?.focus == nil,
          "a search with no match lists nothing")
    coordinator.searchLines("t w o")
    check(coordinator.linePicker?.listing.lines == [], "the words are compared as typed, spaces and all")
    coordinator.searchLines("two")
    check(coordinator.pickLine(1) == false && delayWrites(player) == ["applyDelay(0.8)"],
          "a pick from the matches takes the normal hand path")

    let moving = FakePlayer()
    let late = makeCoordinator(moving)
    mountAndShow(late, moving, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    late.openLineTool(paused: true, positionMs: 1_700)
    moving.runJobs()
    late.searchLines("Corrected")
    check(late.linePicker?.listing.lines == [], "the original file has no such line")
    late.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 430)))
    moving.runJobs()
    check(late.linePicker?.query == "Corrected" && late.linePicker?.listing.lines == [0]
          && late.linePicker?.focus == 0, "a new read of the list keeps the search and lists its match")
}

@MainActor private func listsAreReadOffTheMainThreadOnly() {
    let player = FakePlayer()
    let onMain: SubtitleTimingLineWorker = { read, done in done(read()) }
    let coordinator = makeCoordinator(player, lineWorker: onMain)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    check(coordinator.linePicker?.list?.cues == [], "a read on the main thread is refused")
    check(!coordinator.pickLine(1) && delayWrites(player).isEmpty, "nothing is picked from a refused read")

    let later = FakePlayer()
    let stale = makeCoordinator(later)
    showWithLines(stale, later)
    stale.openLineTool(paused: true, positionMs: 62_000)
    stale.closeTool(.line)
    stale.openLineTool(paused: false, positionMs: 70_000)
    later.runJobs()
    check(stale.linePicker?.waitsForPause == true && stale.linePicker?.list?.cues == Fixture.cueList,
          "a read for a closed picker never lands on the next one")
}

@MainActor private func tooFarIsRefused() {
    let defaults = freshDefaults()
    let saved = FakePlayer()
    let first = makeCoordinator(saved, defaults: defaults)
    showWithLines(first, saved)
    for _ in 0..<239 { first.nudge(0.5) }
    first.flush()
    check(first.state == .hand(Fixture.record(119.5, .none)), "a hand value near the bound is saved")
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA),
                         prepare: player.prepareAction(), cues: Fixture.cues)
    player.mounts.last?.done(true)
    // The first line is shown at 120.5 s; a pause at 121.4 s puts it 0.65 s early, past the 120 s bound.
    coordinator.openLineTool(paused: true, positionMs: 121_400)
    player.runJobs()
    player.calls = []
    check(coordinator.linePicker?.focus == 0, "the shifted first line is nearest")
    check(!coordinator.pickLine(0), "a pick past the bound does not resume")
    check(delayWrites(player).isEmpty && coordinator.state == .hand(Fixture.record(119.5, .none)),
          "a pick past the bound changes nothing")
    check(coordinator.notice == SubtitleTimingLine(C.N_TOO_FAR), "a pick past the bound says so")
    check(coordinator.linePicker == nil, "the picker closes after a refusal")
}

@MainActor private func earToolOnARemote() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: true, positionMs: 1000)
    coordinator.openEarTool(form: .remote, paused: false)
    check(coordinator.linePicker == nil && coordinator.earTool == SubtitleEarTool(form: .remote),
          "the ear bar opens alone, the line picker closes")
    player.now = 200_000
    coordinator.earPress(.mark, positionMs: player.now)
    player.now = 200_400
    coordinator.earPress(.mark, positionMs: player.now)
    check(coordinator.earTool?.awaitsAnswer == true && delayWrites(player).isEmpty, "two marks ask which came first")
    coordinator.moveEarAnswer(1)
    check(coordinator.earTool?.focusedAnswer == .subtitle, "the answer focus moves")
    coordinator.earAnswer(.sound)
    check(delayWrites(player) == ["applyDelay(-0.4)"], "the sound first means the subtitle is late")
    check(coordinator.notice == SubtitleTimingLine(C.N_HAND, d: "-0.4"), "the result says the new timing")
    check(coordinator.earTool == nil, "the bar closes after a result")
}

@MainActor private func earInterruptedWhileOpen() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openEarTool(form: .remote, paused: true)
    check(coordinator.earTool?.prompt == C.T_EAR_PROMPT_PAUSED && coordinator.earTool?.remoteControls == [C.T_EAR_PLAY] && player.calls.isEmpty,
          "opening on pause offers Play without resuming")
    coordinator.earPress(.mark, positionMs: player.now)
    check(coordinator.earTool?.isHalfway == false, "Select cannot start a measurement while paused")
    coordinator.playbackResumed()
    check(coordinator.earTool?.prompt == C.T_EAR_PROMPT_REMOTE && coordinator.earTool?.remoteControls == [C.T_EAR_MARK],
          "resuming starts at the first press")
    coordinator.moveEarAnswer(1)
    check(coordinator.earTool?.focusedAnswer == .sound, "arrows before the question cannot preselect a different answer")
    player.now = 20_000
    coordinator.earPress(.mark, positionMs: player.now)
    check(coordinator.earTool?.prompt == C.T_EAR_PROMPT_AGAIN && coordinator.earTool?.remoteControls == [C.T_EAR_MARK_AGAIN],
          "the first press advances the label and instruction")
    player.now += 500
    coordinator.earPress(.mark, positionMs: player.now)
    check(coordinator.earTool?.awaitsAnswer == true && coordinator.earTool?.prompt == C.T_EAR_QUESTION,
          "two live presses reach the question")
    check(coordinator.earTool?.remoteControls == [C.T_EAR_SOUND, C.T_EAR_SUBTITLE],
          "VoiceOver can only choose dialogue or subtitle after both presses")
    coordinator.moveEarAnswer(1)
    check(coordinator.earTool?.focusedControl == C.T_EAR_SUBTITLE, "the accessible and visible choices share focus")
    coordinator.playbackSeeked()
    check(coordinator.notice == SubtitleTimingLine(C.N_TAPS_APART), "seeking at the question explains the discarded marks")
    coordinator.earAnswer(.subtitle)
    check(coordinator.earTool == SubtitleEarTool(form: .remote) && delayWrites(player).isEmpty,
          "a seek invalidates both marks and a queued answer")
    coordinator.earPress(.mark, positionMs: player.now)
    coordinator.closeTool(.ear)
    coordinator.earPress(.mark, positionMs: player.now)
    coordinator.earAnswer(.sound)
    check(coordinator.earTool == nil && delayWrites(player).isEmpty, "Back discards a measurement without changing playback")
    coordinator.openEarTool(form: .remote, paused: false)
    check(coordinator.earTool == SubtitleEarTool(form: .remote), "reopening after Back starts on the first press")
}

@MainActor private func earToolOnTouch() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openEarTool(form: .touch, paused: false)
    player.now = 0
    check(coordinator.earTool?.prompt == C.T_EAR_PROMPT_TOUCH, "touch explains when to use both buttons")
    coordinator.earPress(.hear, positionMs: player.now)
    check(coordinator.earTool?.prompt == C.T_EAR_PROMPT_SEE, "hearing first asks for the words")
    player.now = 20_001
    coordinator.earPress(.see, positionMs: player.now)
    check(coordinator.notice == SubtitleTimingLine(C.N_TAPS_APART) && delayWrites(player).isEmpty,
          "presses too far apart are refused")
    check(coordinator.earTool == SubtitleEarTool(form: .touch), "the bar stays open for another try")
    player.now = 30_000
    coordinator.earPress(.see, positionMs: player.now)
    check(coordinator.earTool?.prompt == C.T_EAR_PROMPT_HEAR, "seeing first asks for the same dialogue")
    coordinator.playbackPaused(atMs: 31_000, byTool: false)
    check(coordinator.notice == SubtitleTimingLine(C.N_TAPS_APART) && coordinator.earTool == SubtitleEarTool(form: .touch, paused: true),
          "a pause between the presses cancels them")
    coordinator.earPress(.see, positionMs: player.now)
    check(coordinator.earTool?.isHalfway == false, "touch cannot mark until playback resumes")
    coordinator.playbackResumed()
    player.now = 40_000
    coordinator.earPress(.see, positionMs: player.now)
    coordinator.playbackSeeked()
    check(coordinator.earTool == SubtitleEarTool(form: .touch) && delayWrites(player).isEmpty,
          "a seek between the presses cancels them")
    player.now = 50_000
    coordinator.earPress(.see, positionMs: player.now)
    player.now = 50_300
    coordinator.earPress(.hear, positionMs: player.now)
    check(delayWrites(player) == ["applyDelay(0.3)"] && coordinator.earTool == nil, "heard after seen moves it later")
}

@MainActor private func earMeasurementsFollowTheDisplayedTiming() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.openEarTool(form: .touch, paused: false)
    player.now = 10_000
    coordinator.earPress(.see, positionMs: player.now)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: -3000)))
    check(coordinator.earTool?.isHalfway == false && coordinator.notice == SubtitleTimingLine(C.N_TAPS_APART),
          "a correction between marks starts over with a notice")
    player.calls = []
    player.now += 3000
    coordinator.earPress(.hear, positionMs: player.now)
    check(coordinator.state == .corrected(source: .reference, shiftMs: -3000, foldable: true)
          && coordinator.earTool?.isHalfway == true && player.calls.isEmpty,
          "a mark measured against the previous file cannot double a reference correction or save a hand value")

    let second = FakePlayer()
    let remote = makeCoordinator(second)
    showWithLines(remote, second)
    remote.openEarTool(form: .remote, paused: false)
    second.now = 50_000
    remote.earPress(.mark, positionMs: second.now)
    second.now += 500
    remote.earPress(.mark, positionMs: second.now)
    remote.communityShiftArrived(ms: 1500)
    second.calls = []
    remote.earAnswer(.sound)
    check(remote.state == .corrected(source: .community, shiftMs: 1500, foldable: true)
          && remote.earTool == SubtitleEarTool(form: .remote) && second.calls.isEmpty,
          "a community correction invalidates an unanswered pair")
}

@MainActor private func earMarksUsePlaybackTime() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openEarTool(form: .remote, paused: false)
    player.now = 2000
    coordinator.earPress(.mark, positionMs: 60_000)
    player.now += 2000
    coordinator.earPress(.mark, positionMs: 63_000)
    coordinator.earAnswer(.sound)
    check(delayWrites(player) == ["applyDelay(-3.0)"], "at 1.5x two elapsed seconds move the subtitle by three video seconds")

    let later = FakePlayer()
    let touch = makeCoordinator(later)
    showWithLines(touch, later)
    touch.openEarTool(form: .touch, paused: false)
    later.now = 80_000
    touch.earPress(.see, positionMs: 9000)
    later.now += 20_001
    touch.earPress(.hear, positionMs: 10_000)
    check(touch.notice == SubtitleTimingLine(C.N_TAPS_APART) && delayWrites(later).isEmpty,
          "a stall cannot bypass the elapsed two-press limit")
    touch.earPress(.hear, positionMs: 10_000)
    later.now += 1000
    touch.earPress(.see, positionMs: 10_000)
    check(touch.earTool?.isHalfway == false && delayWrites(later).isEmpty, "a frozen playhead cannot save a zero offset")
    touch.earPress(.see, positionMs: 10_200)
    later.now += 2000
    touch.earPress(.hear, positionMs: 10_700)
    check(delayWrites(later) == ["applyDelay(0.5)"], "a brief stall contributes only the elapsed video time")
}

@MainActor private func aNewSubtitleClosesTheTools() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    showWithLines(coordinator, player)
    coordinator.openLineTool(paused: true, positionMs: 62_000)
    mountAndShow(coordinator, player, key: Fixture.keyB, url: Fixture.urlB, prepares: true)
    player.runJobs()
    check(coordinator.linePicker == nil, "another subtitle closes the line picker")
    coordinator.openEarTool(form: .touch, paused: false)
    coordinator.earPress(.hear, positionMs: player.now)
    coordinator.subtitleEnded()
    check(coordinator.earTool == nil && delayWrites(player).isEmpty, "subtitles off closes the ear bar with no change")
    showWithLines(coordinator, player)
    coordinator.openEarTool(form: .remote, paused: false)
    check(coordinator.earTool != nil, "the ear bar opens again on the next subtitle")
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    check(coordinator.earTool == nil, "a new load closes the ear bar")
}

@MainActor private func driftFromConfirmedLines() {
    for reversed in [false, true] { checkDriftOrder(reversed: reversed) }
}

@MainActor private func checkDriftOrder(reversed: Bool) {
    let player = FakePlayer()
    let defaults = freshDefaults()
    let coordinator = makeCoordinator(player, defaults: defaults)
    func scope(_ cut: String) -> SubtitleTimingScope {
        let fingerprint = SubtitleReleaseFingerprint.releaseFingerprint(releaseName: cut + ".1080p.x264")
        return SubtitleTimingScope(contentKey: "tt0000001:1:2", releaseFingerprint: fingerprint)!
    }
    let first = scope("Theatrical"), second = scope("Extended")
    check(first == second, "the release-quality fingerprint cannot identify an edit")
    coordinator.didLoad(scope: first, profile: Fixture.profile, resetsDelay: false)
    let key = SubtitleTimingKey(scope: first, subtitleKey: Fixture.keyA)!
    func saved() -> SubtitleTimingRecord? {
        coordinator.flush()
        return SubtitleTimingMemory.record(for: key, profile: Fixture.profile, defaults: defaults)
    }
    let cues = [SubtitleTimedCue(startMs: 24_000, endMs: 25_000, text: "First"),
                SubtitleTimedCue(startMs: 504_000, endMs: 505_000, text: "Second")]
    func mount() {
        coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA,
            mount: player.action(Fixture.keyA), prepare: player.prepareAction(), cues: { cues })
        coordinator.didReceive(.mounted(url: Fixture.urlA))
        coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    }
    func match(_ index: Int, heard: Int64, apply: Bool = true) {
        coordinator.openLineTool(paused: false, positionMs: 0)
        coordinator.playbackPaused(atMs: heard + C.LINE_REACTION_MS, byTool: false)
        player.runJobs()
        guard let list = coordinator.linePicker else { check(false, "missing line list"); return }
        coordinator.compareLine(index, from: list.presentation)
        guard let comparison = coordinator.linePicker?.comparison else { check(false, "missing preview"); return }
        _ = coordinator.finishComparison(comparison.id, apply: apply)
        coordinator.closeTool(.line)
    }
    mount()
    if reversed { coordinator.nudge(0.3) }
    let manual = saved()
    check(manual == (reversed ? Fixture.record(0.3, .none) : nil), "independent nudges persist before measuring")
    player.calls = []
    match(0, heard: 25_500, apply: false)
    match(reversed ? 1 : 0, heard: reversed ? 525_500 : 25_500)
    check(coordinator.driftOffer == nil, "a cancelled line is never an anchor")
    check(saved() == manual && !player.calls.contains { $0.hasPrefix("postCommunity") },
          "the first mark belongs to its physical mount only")
    match(reversed ? 0 : 1, heard: reversed ? 25_500 : 525_500)
    check(saved() == manual && !player.calls.contains { $0.hasPrefix("postCommunity") },
          "neither order can save or share the second match")
    guard let offer = coordinator.driftOffer else { check(false, "missing measured correction"); return }
    check(offer.ratio == .r25_24 && offer.tenths == 5, "both lines need a rate change plus half a second")
    check(player.prepared.isEmpty, "the measured suggestion never applies itself")
    player.calls = []
    coordinator.applyDrift(offer.id)
    player.runJobs()
    check(player.prepared.count == 1 && delayWrites(player).isEmpty, "wait for the exact retimed file")
    check(contents(player.preparedFiles.last) == SubtitleTimingMath.retimed(cues, by: .r25_24).flatMap(SubtitleTimingMath.srt),
          "the actual subtitle cues are retimed")
    player.finishPrepared()
    check(delayWrites(player) == ["applyDelay(0.5)"] && !player.calls.contains { $0.hasPrefix("postCommunity") },
          "the intercept replaces the old hand value and does not become a community offset")
    check(coordinator.driftOffer == nil, "a consumed offer is retired")
    check(saved() == manual, "the measured ratio and intercept never overwrite the manual preference")
    coordinator.nudge(0.1)
    check(saved() == manual, "nudging from a measured ratio remains mount-only")
    coordinator.chooseRatio(nil)
    coordinator.nudge(0.1)
    check(saved() == manual && !player.calls.contains { $0.hasPrefix("postCommunity") },
          "ratio-off and derived nudges cannot escape the measured mount")
    coordinator.didLoad(scope: second, profile: Fixture.profile, resetsDelay: false)
    player.calls = []
    coordinator.applyDrift(offer.id)
    check(player.calls.isEmpty, "a stale action cannot retime another load")
    mount()
    check(coordinator.handSeconds == (manual?.handSeconds ?? 0) && !player.calls.contains { $0.hasPrefix("prepare(") },
          "a matching release signature on another cut restores no line-derived adjustment")
    coordinator.nudge(0.1)
    check(saved() == Fixture.record(reversed ? 0.4 : 0.1, .none),
          "a new mount restores ordinary hand timing behavior")
    check(SubtitleTimingMath.measuredDrift(.init(videoMs: 1000, cueMs: 1000),
          .init(videoMs: 627_080, cueMs: 601_000)) == nil, "reject an offset jump outside the measured residual")
    check(SubtitleTimingMath.measuredDrift(.init(videoMs: 1000, cueMs: 1000),
          .init(videoMs: 601_000, cueMs: 601_000)) == nil, "no drift stays unchanged")
    check(SubtitleTimingMath.measuredDrift(.init(videoMs: 1000, cueMs: 1000),
          .init(videoMs: 26_000, cueMs: 25_000)) == nil, "nearby lines are insufficient evidence")
    check(SubtitleTimingMath.measuredDrift(.init(videoMs: .min, cueMs: 0),
          .init(videoMs: .max, cueMs: .max)) == nil, "hostile inputs fail closed")
}

@MainActor func runToolCoordinatorTests() {
    group("measured drift stays on the accepted subtitle and release", driftFromConfirmedLines)
    group("the tool rows follow the subtitle and the player", toolRowsFollowTheSubtitle)
    group("opened while playing, the line tool waits for a pause", openedWhilePlayingWaitsForAPause)
    group("the tool's own pause anchors and a pick resumes", toolPauseAnchorsAndPickResumes)
    group("the viewer's own pause never resumes", viewerPauseNeverResumes)
    group("line comparison holds the current delay until confirmed", previewIsReversibleUntilConfirmed)
    group("a seek after the pause is no anchor", aSeekAfterThePauseIsNoAnchor)
    group("a seek while open drops the anchor", seekWhileOpenDropsTheAnchor)
    group("the line list follows the file on screen", theListFollowsTheFileOnScreen)
    group("line lists are read off the main thread only", listsAreReadOffTheMainThreadOnly)
    group("a remote search keeps to the matches and survives a new pause", aRemoteSearchKeepsToTheMatches)
    group("a tool result past the bound is refused", tooFarIsRefused)
    group("the ear tool on a remote marks twice and asks", earToolOnARemote)
    group("pauses, seeks and Back discard stale marks", earInterruptedWhileOpen)
    group("the ear tool on touch takes one press each", earToolOnTouch)
    group("both marks must use one displayed timing", earMeasurementsFollowTheDisplayedTiming)
    group("marks follow playback speed and stalls", earMarksUsePlaybackTime)
    group("a new subtitle or load closes the tools with no change", aNewSubtitleClosesTheTools)
}
