import Foundation

// Exercise lease and retry admission using only synchronous, local listener receipts.
@MainActor
final class VXTrailerNetworkOwner {
    static let test = VXTrailerNetworkOwner()
    static func shared() -> VXTrailerNetworkOwner { test }
    var registrations = [(String, String, UInt64)]()
    var starts = 0
    var report: (@Sendable (String) -> Void)?
    func observeTransfers(_ report: @escaping @Sendable (String) -> Void) { self.report = report }
    func startLease(_ lease: UInt64, userAgent: String,
                    completion: (UInt64, UInt16, Bool) -> Void, failure: (UInt64) -> Void) {
        starts += 1
        completion(lease, UInt16(8200 + starts), true)
    }
    func registerUpstreamURL(_ url: String, userAgent: String, leaseID: UInt64) {
        registrations.append((url, userAgent, leaseID))
    }
    func stopLease(_ lease: UInt64) {}
    func drainLease(_ lease: UInt64) {}
}

enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {
        precondition(category == "trailer" && message == "proxy fixture")
    }
}

enum YouTubeDirectResolver {
    static func requiredUserAgent(for url: URL) -> String { url.lastPathComponent }
}

/// What happens to a YouTube clip between its lookup and the player.
@MainActor func opening() async {
    var steps = [String](), owned = true
    func open(refused: Bool, app: Bool = true, leaves: String? = nil) async -> TrailerOpening {
        steps = []
        owned = true
        return await TrailerOpening.choose(stopsEarly: {
            steps.append("read")
            if leaves == "read" { owned = false }
            return refused
        }, openApp: {
            steps.append("app")
            if leaves == "app" { owned = false }
            return app
        }, current: { owned })
    }
    let whole = await open(refused: false)
    precondition(whole == .whole && whole.plays && steps == ["read"], "a whole or unknown clip plays as before")
    let refused = await open(refused: true)
    precondition(refused == .handedOver && !refused.plays && steps == ["read", "app"], "no player opens for a refused clip")
    let missing = await open(refused: true, app: false)
    precondition(missing == .firstMinute && missing.plays && steps == ["read", "app"], "the app is offered once")
    for result in [false, true] {
        let gone = await open(refused: result, leaves: "read")
        precondition(gone == .abandoned && !gone.plays && steps == ["read"], "a viewer who left gets no other app")
    }
    let left = await open(refused: true, app: false, leaves: "app")
    precondition(left == .abandoned)
    print("Trailer opening passed")
}

/// Every path a failing trailer can take to a fresh pair of addresses.
@MainActor func freshPair(_ clip: URL) async {
    typealias Pair = TrailerReplacement.Pair
    let fresh = Pair(video: URL(string: "https://media.invalid/fresh.mp4")!, audio: URL(string: "https://media.invalid/fresh.m4a")!)
    final class Log { var asked = 0, answers: [Pair?] = [] }
    func settle(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // Found while the clip played: the answer is ready and nobody is asked twice.
    let early = TrailerReplacement(), first = Log()
    early.prepare(for: clip) { _ in first.asked += 1; return fresh }
    early.prepare(for: clip) { _ in first.asked += 1; return nil }
    early.answer(after: clip, find: { _ in first.asked += 1; return nil }) { first.answers.append($0); return .over }
    precondition(early.isAnswering)
    early.answer(after: clip, find: { _ in nil }) { _ in preconditionFailure("a second failure of the same clip is ignored") }
    await settle { !first.answers.isEmpty }
    precondition(first.answers == [fresh] && first.asked == 1 && !early.isAnswering)
    precondition(early.audio(for: fresh.video) == nil, "nothing is mounted before the player accepts it")
    early.mount(fresh)
    precondition(early.audio(for: fresh.video) == fresh.audio && early.audio(for: clip) == nil,
                 "a picture only ever gets the sound of its own answer")

    // Nothing found while it looked healthy: the failure itself is a reason to ask again.
    let late = TrailerReplacement(), second = Log()
    late.prepare(for: clip) { _ in second.asked += 1; return nil }
    late.answer(after: clip, find: { _ in second.asked += 1; return fresh }) { second.answers.append($0); return .over }
    await settle { !second.answers.isEmpty }
    precondition(second.answers == [fresh] && second.asked == 2)

    // A provider that never answers cannot keep the viewer waiting, and a late answer changes nothing.
    let slow = TrailerReplacement(), third = Log()
    slow.answer(after: clip, within: 0.05, find: { _ in
        try? await Task.sleep(for: .milliseconds(150))
        third.asked += 1
        return fresh
    }) { third.answers.append($0); return .over }
    await settle { third.asked == 1 }
    try? await Task.sleep(for: .milliseconds(60))
    precondition(third.answers == [nil] && !slow.isAnswering)

    // A clip that was only slow and moves again is left alone. One that failed for good is not.
    let resumed = TrailerReplacement(), kept = Log()
    resumed.answer(after: clip, within: 0.05, slowAt: .init(seconds: 40, drawables: 900), find: { _ in
        kept.asked += 1
        try? await Task.sleep(for: .milliseconds(20))
        return fresh
    }) { _ in preconditionFailure("a healthy clip was replaced") }
    precondition(!resumed.movedOn(to: 40.3, drawables: 901) && resumed.isAnswering, "a repeated clock reading is not movement")
    precondition(!resumed.movedOn(to: 44, drawables: 900) && resumed.isAnswering, "sound under a frozen picture is not movement")
    precondition(resumed.movedOn(to: 44, drawables: 901) && !resumed.isAnswering && !resumed.movedOn(to: 45, drawables: 950))
    try? await Task.sleep(for: .milliseconds(80))
    // It stops again. What the first search found is still there, so nobody is asked twice.
    resumed.answer(after: clip, find: { _ in kept.asked += 1; return nil }) { kept.answers.append($0); return .over }
    await settle { !kept.answers.isEmpty }
    precondition(kept.answers == [fresh] && kept.asked == 1)
    // Slow to start: nothing was open. The first picture is enough, and a hidden window leaves only the clock.
    let opening = TrailerReplacement(), hidden = TrailerReplacement()
    for replacement in [opening, hidden] {
        replacement.answer(after: clip, slowAt: .init(seconds: -1, drawables: nil), find: { _ in nil }) { _ in
            preconditionFailure("a clip that started was given up")
        }
    }
    precondition(!opening.movedOn(to: 0.1, drawables: 0) && opening.movedOn(to: 0.2, drawables: 1))
    precondition(hidden.movedOn(to: 0.1, drawables: nil))
    // The same when the window is covered later. Once it is visible, the stall check looks at the picture again.
    let covered = TrailerReplacement()
    covered.answer(after: clip, slowAt: .init(seconds: 40, drawables: 900), find: { _ in nil }) { _ in
        preconditionFailure("a clip was given up because its window was covered")
    }
    precondition(!covered.movedOn(to: 44, drawables: 900) && covered.movedOn(to: 44, drawables: nil))
    // It fails for good while the search runs. Nothing keeps it any more, and the next question starts clean.
    let lost = TrailerReplacement(), end = Log()
    lost.lose()
    precondition(!lost.isLost, "a clip that nobody asked about cannot be lost")
    lost.answer(after: clip, slowAt: .init(seconds: 40, drawables: 900), find: { _ in fresh }) { pair in
        precondition(lost.isLost, "the answer must know that the clip is gone")
        end.answers.append(pair)
        return .over
    }
    lost.lose()
    precondition(!lost.movedOn(to: 44, drawables: 950) && lost.isAnswering, "a late sample revived a closed clip")
    await settle { !end.answers.isEmpty }
    lost.answer(after: fresh.video, slowAt: .init(seconds: 41, drawables: 1), find: { _ in nil }) { end.answers.append($0); return .over }
    precondition(!lost.isLost)
    await settle { end.answers.count == 2 }
    precondition(end.answers == [fresh, nil])
    // Paused before the answer came: the player puts it back, and the next stall gets it at once.
    let paused = TrailerReplacement(), sixth = Log()
    paused.answer(after: clip, slowAt: .init(seconds: 40, drawables: 900), find: { _ in fresh }) { pair in
        paused.prepare(for: clip) { _ in pair }
        sixth.answers.append(pair)
        return .kept
    }
    await settle { !sixth.answers.isEmpty }
    paused.answer(after: clip, find: { _ in preconditionFailure("found already") }) { sixth.answers.append($0); return .over }
    await settle { sixth.answers.count == 2 }
    precondition(sixth.answers == [fresh, fresh])
    let broken = TrailerReplacement(), fourth = Log()
    broken.answer(after: clip, find: { _ in fresh }) { fourth.answers.append($0); return .over }
    precondition(!broken.movedOn(to: 90, drawables: 1000) && broken.isAnswering)
    await settle { !fourth.answers.isEmpty }
    precondition(fourth.answers == [fresh])

    // Missing sound is looked after quietly, and gives way when the picture fails too.
    let silent = TrailerReplacement(), fifth = Log()
    silent.answer(after: clip, quietly: true, find: { _ in
        fifth.asked += 1
        try? await Task.sleep(for: .milliseconds(30))
        return fresh
    }) { _ in preconditionFailure("the quiet question was answered after a real failure") }
    precondition(!silent.isAnswering, "nobody is waiting while the picture plays")
    silent.answer(after: clip, quietly: true, find: { _ in nil }) { _ in preconditionFailure("one quiet question at a time") }
    silent.answer(after: clip, find: { _ in fifth.asked += 1; return nil }) { fifth.answers.append($0); return .over }
    precondition(silent.isAnswering)
    await settle { !fifth.answers.isEmpty }
    precondition(fifth.answers == [fresh] && fifth.asked == 1)

    // An address is given up with its clip, never because the clip was slow or silent for a moment.
    final class Fate { var over = 0 }
    let standstill = TrailerReplacement.Standstill(seconds: 40, drawables: 900)
    func ask(_ replacement: TrailerReplacement, _ fate: Fate, quietly: Bool = false,
             then outcome: TrailerReplacement.Outcome = .over) {
        replacement.answer(after: clip, slowAt: quietly ? nil : standstill, quietly: quietly,
                           find: { _ in try? await Task.sleep(for: .milliseconds(20)); return fresh },
                           giveUp: { fate.over += 1 }) { _ in
            precondition(fate.over == 0 || replacement.isLost, "the answer decides, unless the clip closed before")
            if outcome == .kept { replacement.prepare(for: clip) { _ in fresh } }
            return outcome
        }
    }
    let moves = TrailerReplacement(), movesFate = Fate()
    ask(moves, movesFate)
    precondition(movesFate.over == 0 && moves.movedOn(to: 44, drawables: 901))
    let returns = TrailerReplacement(), returnsFate = Fate()   // paused, or its sound came back
    ask(returns, returnsFate, then: .kept)
    let sound = TrailerReplacement(), soundFate = Fate()
    ask(sound, soundFate, quietly: true, then: .kept)
    let replaced = TrailerReplacement(), replacedFate = Fate()
    ask(replaced, replacedFate)
    let mute = TrailerReplacement(), muteFate = Fate()
    ask(mute, muteFate, quietly: true)
    let closes = TrailerReplacement(), closesFate = Fate()
    ask(closes, closesFate)
    closes.lose()
    precondition(closesFate.over == 1, "a clip that closed for good is over at once")
    let leaves = TrailerReplacement(), leavesFate = Fate()     // closed by the viewer while it stood still
    ask(leaves, leavesFate)
    leaves.cancel()
    precondition(leavesFate.over == 1, "a clip that never moved again is not opened from that address next time")
    try? await Task.sleep(for: .milliseconds(120))
    for replacement in [moves, returns, sound, replaced, mute, closes, leaves] { replacement.cancel() }
    precondition([movesFate, returnsFate, soundFate].allSatisfy { $0.over == 0 }, "a clip that plays on keeps its address")
    precondition([replacedFate, muteFate, closesFate, leavesFate].allSatisfy { $0.over == 1 }, "a clip is given up once")

    // Leaving the player ends the question without an answer.
    let left = TrailerReplacement()
    left.answer(after: clip, within: 0.05, find: { _ in
        try? await Task.sleep(for: .milliseconds(20))
        return fresh
    }) { _ in preconditionFailure("a closed player was answered") }
    left.cancel()
    precondition(!left.isAnswering)
    try? await Task.sleep(for: .milliseconds(120))
    print("A trailer that stops early gets one fresh pair, within a limit and never after the player closes")
}

@main
enum TrailerPlaybackPolicyTests {
    @MainActor
    static func main() async {
        var moving = false
        TrailerBackdropMovingKey.reduce(value: &moving, nextValue: { true })
        TrailerBackdropMovingKey.reduce(value: &moving, nextValue: { false })
        precondition(moving && !TrailerBackdropPlayingKey.defaultValue)
        // Idle changes authorize output on the current preview, without another load.
        for mask in 0..<16 {
            let play = TrailerPreviewAudio.mayReveal(visible: mask & 1 != 0, allowed: mask & 2 != 0,
                                                     volume: mask & 4 != 0 ? 40 : nil, covered: mask & 8 != 0)
            precondition(play == (mask == 7))
        }
        for level: Double in [0, -1, .nan, .infinity] {
            precondition(!TrailerPreviewAudio.mayReveal(visible: true, allowed: true, volume: level, covered: false))
        }
        for option in [("mute", "yes"), ("volume", "0"), ("aid", "no"), ("audio", "NO"), ("ao", "null")] {
            precondition(!TrailerPreviewAudio(options: [option]).permitted)
        }
        let custom = TrailerPreviewAudio(options: [("volume", "18.5"), ("audio-samplerate", "44100"), ("aid", "2")])
        precondition(custom.permitted && custom.volumeLimit == 18.5)
        precondition(custom.routeRate(48000) == nil && custom.customTrack)
        var sound = TrailerPreviewAudio()
        precondition(sound.routeRate(48000) == 48000 && sound.routeRate(44100) == 44100)
        precondition(sound.routeRate(.nan) == nil && sound.routeRate(.infinity) == nil && sound.routeRate(0) == nil)
        // Decoded audio is insufficient. The output must be both open and unmuted.
        precondition(TrailerPreviewAudio.output(muted: false, volume: 50, driver: "avfoundation", rate: 48000) == .ready)
        precondition(TrailerPreviewAudio.output(muted: true, volume: 50, driver: "avfoundation", rate: 48000) == .muted)
        precondition(TrailerPreviewAudio.output(muted: false, volume: 0, driver: "avfoundation", rate: 48000) == .muted)
        for driver in [nil, "", "null", "pcm"] {
            precondition(TrailerPreviewAudio.output(muted: false, volume: 50, driver: driver, rate: 48000) == .noOutput)
        }
        precondition(TrailerPreviewAudio.output(muted: false, volume: 50, driver: "coreaudio", rate: nil) == .noOutput)
        // A mute is sent without waiting, and the engine may answer it out of order. Sound waits for that answer.
        var order = TrailerPreviewAudio()
        order.requestSound(true)
        precondition(order.mayUnmute, "nothing is on its way")
        order.requestSound(false)
        let mute = order.beginMute()
        precondition(mute != nil && !order.mayUnmute && order.beginMute() == nil, "one mute at a time")
        order.requestSound(true)
        precondition(!order.mayUnmute, "a newer unmute must not overtake the mute")
        precondition(!order.muteFinished(mute! + 1) && !order.mayUnmute, "another reply changes nothing")
        precondition(order.muteFinished(mute!) && order.mayUnmute, "and it follows the answer")
        precondition(!order.muteFinished(mute!), "an answer counts once")
        order.requestSound(false)
        let second = order.beginMute()
        precondition(second != nil && second != mute, "an old answer cannot release a new mute")
        order.requestSound(true)
        order.requestSound(false)
        precondition(order.muteFinished(second!) && !order.mayUnmute, "sound the viewer took back stays off")
        // The engine refused the request, so there is no answer to wait for.
        let refused = order.beginMute()
        order.muteRefused()
        order.requestSound(true)
        precondition(refused != nil && order.mayUnmute && !order.muteFinished(refused!))
        // A failed session or output reset must be recoverable. Lifting the idle gate or
        // leaving the scene cancels outstanding repairs, even if a late callback arrives.
        precondition(!sound.takeActivationRetry())
        sound.requestSound(true)
        sound.activationFailed()
        precondition(sound.takeActivationRetry())
        sound.activationFailed()
        precondition(sound.takeActivationRetry())
        sound.activationFailed()
        precondition(!sound.takeActivationRetry())
        sound.requestSound(false)
        sound.activationFailed()
        precondition(!sound.takeActivationRetry())
        sound.requestSound(true)
        precondition(!sound.takeActivationRetry())
        sound.activationFailed()
        precondition(sound.takeActivationRetry())
        sound.requestSound(false)
        precondition(!sound.takeActivationRetry())
        // Repair an omitted adaptive audio leg once. A custom track, an explicitly
        // muted request, or an already attached stream is never replaced.
        precondition(!sound.takeSidecarRetry(hasTrack: false))
        sound.requestSound(true)
        precondition(!sound.takeSidecarRetry(hasTrack: true))
        precondition(sound.takeSidecarRetry(hasTrack: false))
        sound.requestSound(false)
        sound.requestSound(true)
        precondition(!sound.takeSidecarRetry(hasTrack: false))
        var pinned = custom
        pinned.requestSound(true)
        precondition(!pinned.takeSidecarRetry(hasTrack: false))
        print("Trailer visual signal, idle sound gate, route rate, output evidence and bounded session repair passed")

        // A brief refill holds the visible title without restarting or taking audio ownership.
        let opened = ContinuousClock.now
        var grace = TrailerBufferingGrace<Int>()
        grace.cachePauseChanged(true, owner: 1, revealed: false, audible: false, now: opened)
        precondition(grace.ticket == nil && grace.isCachePaused(1))
        grace.cachePauseChanged(false, owner: 1, revealed: false, audible: false, now: opened)
        grace.cachePauseChanged(true, owner: 1, revealed: true, audible: true, now: opened)
        let refill = grace.ticket!
        precondition(refill.holdsRotation && grace.isCachePaused(1))
        grace.rendered(owner: 1)
        precondition(grace.ticket == refill, "a drawable received during the wait cannot retire it")
        grace.cachePauseChanged(false, owner: 1, revealed: true, audible: true, now: opened + .seconds(2))
        precondition(grace.ticket == refill)
        grace.cachePauseChanged(true, owner: 1, revealed: true, audible: true, now: opened + .seconds(3))
        precondition(grace.ticket == refill)
        precondition(!grace.expire(refill, owner: 1, now: opened + .seconds(5)))
        precondition(!grace.expire(refill, owner: 2, now: opened + .seconds(10)))
        grace.cachePauseChanged(false, owner: 1, revealed: true, audible: true, now: opened + .seconds(5))
        grace.rendered(owner: 1)
        precondition(grace.ticket == nil && !grace.expire(refill, owner: 1, now: opened + .seconds(6)))

        grace.cachePauseChanged(true, owner: 2, revealed: true, audible: false, now: opened)
        let silent = grace.ticket!
        precondition(!silent.holdsRotation)
        precondition(grace.expire(silent, owner: 2, now: opened + .seconds(6)) && grace.isCachePaused(2))
        grace.cachePauseChanged(false, owner: 2, revealed: false, audible: false)
        precondition(!grace.isCachePaused(2) && grace.ticket == nil)
        grace.cachePauseChanged(true, owner: 3, revealed: true, audible: true, now: opened)
        let retiring = grace.ticket!
        grace.cachePauseChanged(true, owner: 4, revealed: false, audible: false, now: opened)
        precondition(grace.ticket == nil && grace.isCachePaused(4))
        precondition(!grace.expire(retiring, owner: 4, now: opened + .seconds(6)))
        print("Trailer cache grace preserves the audible title through a short refill and expires once for its owner")

        var recovery = TrailerRenditionRecovery()
        let clip = URL(string: "https://media.invalid/clip.mp4")!
        let master = URL(string: "https://media.invalid/main.m3u8")!
        precondition(recovery.take(current: clip, alternate: nil, position: 54) == nil)
        precondition(recovery.take(current: clip, alternate: clip, position: 54) == nil)
        precondition(recovery.take(current: clip, alternate: master, position: .nan) == nil)
        precondition(recovery.take(current: clip, alternate: master, position: -1) == nil)
        precondition(recovery.take(current: clip, alternate: URL(string: "file:///local"), position: 54) == nil)
        precondition(recovery.take(current: clip, alternate: master, position: 54.4)
                     == .init(url: master, position: 54.4))
        precondition(recovery.take(current: master, alternate: clip, position: 61) == nil)
        precondition(recovery.take(current: master, alternate: clip, position: 0) == nil)
        var nextPresentation = TrailerRenditionRecovery()
        precondition(nextPresentation.take(current: clip, alternate: master, position: 0)?.position == 0)
        print("A trailer can change rendition once, without restarting a partially watched clip")
        await freshPair(clip)
        await opening()
        precondition([TrailerOpening.whole, .handedOver, .firstMinute].map(\.rawValue) == ["whole", "app", "first-minute"], "the words of the log")
        // A visible preview must relinquish the hero even if the engine emits no next event.
        let preview = TrailerVideoProgress<Int>()
        func frame(_ time: Double, _ position: Double, _ count: UInt64,
                   owner: Int = 1) -> TrailerVideoProgress<Int>.Action {
            preview.observe(owner: owner, seconds: position, drawables: count, uptime: time, active: true)
        }
        precondition(frame(0, 0, 100) == .waiting)
        precondition(preview.previewTimeRemaining(owner: 1, uptime: 0) == nil)
        let quietTrack = TrailerVideoProgress<Int>()
        var alarms = 0
        for sample in 1...60 where quietTrack.soundIsGone(true) { alarms += 1; precondition(sample == 4 || sample == 24) }
        precondition(alarms == 2 && !quietTrack.soundIsGone(false))
        precondition((1...3).allSatisfy { _ in !quietTrack.soundIsGone(true) } && !quietTrack.soundIsGone(false)
            && (1...3).allSatisfy { _ in !quietTrack.soundIsGone(true) } && quietTrack.soundIsGone(true), "a short gap is not a failure")
        precondition(preview.reachedPosition(owner: 1) == nil)
        precondition(frame(1, 1, 101) == .moving)
        precondition(preview.reachedPosition(owner: 1) == 1 && preview.reachedPosition(owner: 2) == nil)
        precondition(preview.previewTimeRemaining(owner: 1, uptime: 2.5) == 0.5)
        precondition(frame(2.5, 2.5, 102) == .moving)
        precondition(preview.previewTimeRemaining(owner: 1, uptime: 3) == 1.5)
        precondition(frame(3, 3, 102) == .waiting, "audio alone cannot renew the deadline")
        precondition(frame(3.5, 3, 103) == .waiting, "a redraw of a stalled playhead is insufficient")
        precondition(preview.previewTimeRemaining(owner: 1, uptime: 4.5) == 0)
        precondition(preview.previewTimeRemaining(owner: 2, uptime: 4.5) == nil)
        precondition(frame(7, 3.5, 104) == .waiting, "the first sample after a long gap is a baseline")
        precondition(frame(7.5, 4, 105) == .moving)
        preview.interrupted(owner: 2)
        precondition(preview.previewTimeRemaining(owner: 1, uptime: 8) == 1.5)
        preview.interrupted(owner: 1)
        precondition(preview.previewTimeRemaining(owner: 1, uptime: 8) == nil, "cache grace now owns the wait")
        precondition(frame(8, 4.5, 106) == .waiting)
        precondition(frame(8.5, 5, 107) == .moving)
        precondition(frame(9, 0, 1, owner: 2) == .waiting)
        precondition(preview.previewTimeRemaining(owner: 1, uptime: 9) == nil)
        precondition(preview.previewTimeRemaining(owner: 2, uptime: 9) == nil)
        let oldWait = await preview.waitForPreviewStall(owner: 1)
        precondition(!oldWait)
        let now = ProcessInfo.processInfo.systemUptime
        precondition(frame(now - 4, 6, 2, owner: 3) == .waiting)
        precondition(frame(now - 3, 7, 3, owner: 3) == .moving)
        let noEvents = await preview.waitForPreviewStall(owner: 3)
        precondition(noEvents, "complete callback silence must expire without an EOF or a new playhead")
        precondition(frame(now, 8, 4, owner: 3) == .waiting)
        precondition(frame(now + 0.25, 8.25, 5, owner: 3) == .moving)
        let teardown = Task { await preview.waitForPreviewStall(owner: 3) }
        await Task.yield()
        teardown.cancel()
        let cancelled = await teardown.value
        precondition(!cancelled)
        print("Ambient trailer deadlines follow real video, recover after silence and yield to refill and teardown")

        let probe = TrailerVideoProgress<Int>()
        // Advancing audio alone cannot reveal or unmute a preview.
        func tick(_ time: Double, _ count: UInt64, owner: Int = 1, active: Bool = true,
                  position: Double? = nil) -> TrailerVideoProgress<Int>.Action {
            probe.observe(owner: owner, seconds: position ?? time, drawables: count,
                          uptime: time, active: active)
        }
        precondition(tick(0, 11) == .waiting)
        precondition(tick(1, 11) == .waiting)
        precondition(tick(2, 26) == .moving)
        for i in 3...7 { precondition(tick(Double(i), 26) == .waiting) }
        precondition(tick(8, 26) == .recover)
        // A user pause, menu, background or seek must clear stale observation time.
        for i in 9...20 { precondition(tick(Double(i), 26, active: false) == .waiting) }
        precondition(tick(21, 26) == .waiting)
        precondition(tick(22, 30) == .moving)
        precondition(tick(23, 30, position: 100) == .waiting)
        precondition(tick(24, 30, position: 0) == .waiting)
        precondition(tick(50, 30) == .waiting)
        for i in 51...55 { precondition(tick(Double(i), 30) == .waiting) }
        precondition(tick(56, 30) == .stop)
        precondition(tick(57, 30) == .waiting)
        // A newly mounted clip gets its own baseline and bounded recovery.
        precondition(tick(58, 96, owner: 2) == .waiting)
        for i in 59...79 { precondition(tick(Double(i), 96, owner: 2, position: 58) == .waiting) }
        for i in 80...85 { precondition(tick(Double(i), 96, owner: 2) == .waiting) }
        precondition(tick(86, 96, owner: 2) == .recover)
        precondition(tick(87, 106, owner: 2) == .moving)
        precondition(tick(88, 110, owner: 2, position: .nan) == .waiting)

        // A full trailer has sound. If the picture stops, restore the last visible
        // position instead of jumping past a scene that only played on the audio leg.
        let picture = TrailerVideoProgress<Int>()
        for time in 52...60 {
            let action = picture.observe(owner: 1, seconds: Double(time), drawables: UInt64(min(time, 54)),
                                         uptime: Double(time), active: true)
            if time == 60 { precondition(action == .recover) }
        }
        precondition(picture.resumePosition(owner: 1, at: 60) == 54)
        var stalled = TrailerRenditionRecovery()
        let frozen = picture.resumePosition(owner: 1, at: 60)
        precondition(stalled.take(current: clip, alternate: master, position: frozen)
                     == .init(url: master, position: 54))
        // The clip stalls at the same spot again. Never go around the loop in reverse.
        precondition(stalled.take(current: master, alternate: clip, position: frozen) == nil)
        precondition(picture.resumePosition(owner: 2, at: 60) == 60)
        precondition(picture.resumePosition(owner: 1, at: 20) == 20)
        _ = picture.observe(owner: 1, seconds: 60, drawables: 54, uptime: 61, active: false)
        precondition(picture.resumePosition(owner: 1, at: 60) == 60)
        _ = picture.observe(owner: 1, seconds: 13, drawables: 55, uptime: 62, active: true)
        _ = picture.observe(owner: 1, seconds: 14, drawables: 56, uptime: 63, active: true)
        precondition(picture.resumePosition(owner: 1, at: 14) == 14)
        _ = picture.observe(owner: 1, seconds: 53, drawables: 56, uptime: 64, active: true)
        precondition(picture.resumePosition(owner: 1, at: 53) == 53)
        for time in 54...57 {
            _ = picture.observe(owner: 1, seconds: Double(time), drawables: 56,
                                uptime: Double(time + 11), active: true)
        }
        precondition(picture.resumePosition(owner: 1, at: 57) == 53)

        let proxy = VXTrailerProxy.shared
        precondition(VXTrailerNetworkOwner.test.report != nil)
        VXTrailerNetworkOwner.test.report?("proxy fixture")
        let owner = proxy.registerOwner()!
        let candidate = proxy.registerOwner()!
        let video = URL(string: "https://fixture.googlevideo.com/video")!
        let audio = URL(string: "https://fixture.googlevideo.com/audio")!
        func warm(_ id: UInt64) -> VXTrailerPreparedURLs? {
            proxy.prepareIfReady(video: video, audio: audio, owner: id)
        }
        precondition(warm(owner) == nil)
        let first = await proxy.prepare(video: video, audio: audio, owner: owner)
        precondition(first.video?.host == "127.0.0.1" && first.audio?.port == first.video?.port)
        let retry = warm(owner)
        precondition(retry?.video == first.video && retry?.audio == first.audio)
        precondition(warm(candidate) == nil)
        let other = await proxy.prepare(video: video, audio: nil, owner: candidate)
        precondition(other.video == first.video && other.audio == nil)
        precondition(VXTrailerNetworkOwner.test.starts == 1)
        precondition(VXTrailerNetworkOwner.test.registrations.map { $0.1 } ==
                     ["video", "audio", "video", "audio", "video"])
        proxy.release(owner: owner)
        precondition(warm(owner) == nil && warm(candidate) != nil)
        proxy.invalidate()
        precondition(warm(candidate) == nil)
        let rebound = await proxy.prepare(video: video, audio: audio, owner: candidate)
        precondition(rebound.video?.port != first.video?.port && warm(candidate)?.video == rebound.video)
        proxy.release(owner: candidate)
        print("Trailer video progress, bounded recovery and proxy admission passed")
    }
}
