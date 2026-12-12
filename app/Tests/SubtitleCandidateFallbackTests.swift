import Foundation

// The quiet candidate check (design S4, task A8), with an injected alignment in place of the engine: the fair
// reference rule, the candidate order, the bounds of one check, and the coordinator's side of it, which only ever
// marks subtitles that fit and writes diagnostic lines. Uses the fake player and helpers of
// SubtitleTimingCoordinatorTests.swift. Run by scripts/test-subtitle-timing-surface.sh; no app build, player,
// engine or network.

private typealias C = SubtitleTimingContract
private typealias F = SubtitleCandidateFallback
private typealias Outcome = SubtitleReferenceNativeQuery.Outcome
private typealias Timing = SubtitleReferenceNativeQuery.Timing

/// A value written on other threads and read once their work has finished.
private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func update(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}

/// Runs async work to its end for the synchronous tests. The work never needs the main actor.
private func wait<T: Sendable>(_ work: @escaping @Sendable () async -> T) -> T {
    let box = Box<T?>(nil)
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let value = await work()
        box.update { $0 = value }
        done.signal()
    }
    done.wait()
    return box.value!
}

private enum Candidates {
    static let fair = SubtitleReferenceFacts(cueCount: 120, language: "en", forced: false)
    static let timings = (0..<120).map { Timing(startMs: UInt64($0) * 5000 + 1000, endMs: UInt64($0) * 5000 + 3000) }

    static func reference(_ facts: SubtitleReferenceFacts = fair) -> PlayerSubtitleReferenceSnapshot {
        PlayerSubtitleReferenceSnapshot(kind: .embedded, windowEndMs: 1_080_000,
                                        timings: Array(timings.prefix(facts.cueCount)), facts: facts)
    }

    static func aligned(_ confidence: UInt16) -> Outcome {
        .aligned(SubtitleReferenceNativeQuery.RetimedFile(originalJob: UUID(), srt: Data("1\n".utf8), cues: [],
                                                          offsetMs: 1200, driftPpm: 0, confidence: confidence), fair)
    }

    static let installed = URL(string: "https://addon.example/manifest.json")!

    static func addon(_ id: String, _ lang: String, url: String? = nil) -> AddonSubtitle {
        AddonSubtitle(id: id, url: url ?? "https://subs.example/\(id).srt", lang: lang, addonName: "Subs",
                      installedBaseURL: installed)
    }

    static func pooled(_ id: Int, _ lang: String) -> SubtitlePoolClient.PooledSubtitle {
        SubtitlePoolClient.PooledSubtitle(id: id, contentKey: "tt0000001:1:2", lang: lang, format: "srt",
                                          origin: "addon", score: 1, url: URL(string: "https://pool.example/\(id).srt")!)
    }

    /// A candidate whose file is `bytes` (its tag when nil is not asked for); reading it is recorded in `loads`
    /// and runs `onLoad` first.
    static func make(_ tag: String, bytes: Data?? = .none, loads: Box<[String]>,
                     onLoad: @escaping @Sendable () async -> Void = {}) -> F.Candidate {
        let file: Data? = bytes ?? Data(tag.utf8)
        let load: @Sendable () async -> Data? = {
            loads.update { $0.append(tag) }
            await onLoad()
            return file
        }
        return F.Candidate(key: "key:" + tag, language: "en", load: load)
    }
}

private struct Evaluation {
    let fits: [String]
    let aligned: [String]
    let findings: [F.Finding]
    let references: [[Timing]]
}

/// One check over `candidates`, whose alignment answers by the file's text.
private func evaluate(_ candidates: [F.Candidate], _ outcomes: [String: Outcome],
                      budget: Double = C.FALLBACK_BUDGET_S, cancelled: Box<Bool> = Box(false),
                      clock: @escaping @Sendable () -> Double = F.uptime) -> Evaluation {
    let aligned = Box<[String]>([])
    let references = Box<[[Timing]]>([])
    let findings = Box<[F.Finding]>([])
    let align: SubtitleCandidateAlign = { data, timings in
        let tag = String(decoding: data, as: UTF8.self)
        aligned.update { $0.append(tag) }
        references.update { $0.append(timings) }
        return outcomes[tag] ?? .engineUnavailable
    }
    let isCancelled: @Sendable () -> Bool = { cancelled.value }
    let report: @Sendable (F.Finding) -> Void = { finding in findings.update { $0.append(finding) } }
    let reference = Candidates.reference()
    let fits = wait {
        await F.evaluate(candidates, reference: reference, budgetSeconds: budget, isCancelled: isCancelled,
                         align: align, clock: clock, report: report)
    }
    return Evaluation(fits: fits, aligned: aligned.value, findings: findings.value, references: references.value)
}

// MARK: - The fair reference rule

@MainActor private func fairJudgeOnly() {
    let en = Candidates.fair
    check(F.isFairJudge(en, subtitleLanguage: "en"), "an English reference that is not forced judges English")
    check(F.isFairJudge(en, subtitleLanguage: "eng"), "language codes are compared canonically")
    check(F.isFairJudge(SubtitleReferenceFacts(cueCount: 120, language: "eng", forced: false),
                        subtitleLanguage: "en-US"), "a region suffix is the same language")
    for language in [nil, "", "und", "unknown", "mul", "zxx"] as [String?] {
        check(!F.isFairJudge(SubtitleReferenceFacts(cueCount: 120, language: language, forced: false),
                             subtitleLanguage: "en"), "a reference of unknown language \(language ?? "nil") judges nothing")
    }
    check(!F.isFairJudge(SubtitleReferenceFacts(cueCount: 120, language: "fr", forced: false), subtitleLanguage: "en"),
          "a reference in another language judges nothing")
    check(!F.isFairJudge(SubtitleReferenceFacts(cueCount: 120, language: "en", forced: true), subtitleLanguage: "en"),
          "a forced (signs only) reference judges nothing")
    check(!F.isFairJudge(SubtitleReferenceFacts(cueCount: 120, language: "en", forced: nil), subtitleLanguage: "en"),
          "a reference whose forced flag is unknown judges nothing")
    check(!F.isFairJudge(en, subtitleLanguage: "und"), "a subtitle of unknown language is never judged")
    check(!F.isFairJudge(en, subtitleLanguage: ""), "a subtitle with no language is never judged")
}

// MARK: - Candidate order

@MainActor private func orderIsAddonThenCommunityInTheSameLanguage() {
    let a = Candidates.addon("a", "en"), french = Candidates.addon("b", "fr"), chosen = Candidates.addon("c", "en")
    let d = Candidates.addon("d", "eng"), again = Candidates.addon("a-again", "en", url: a.url)
    let p11 = Candidates.pooled(11, "en"), german = Candidates.pooled(12, "de"), p13 = Candidates.pooled(13, "eng")
    let unknown = Candidates.pooled(14, "und")
    let loads = Box<[String]>([])
    let loadAddon: @Sendable (AddonSubtitle) async -> Data? = { sub in
        loads.update { $0.append(sub.id) }
        return Data(sub.id.utf8)
    }
    let loadPooled: @Sendable (SubtitlePoolClient.PooledSubtitle) async -> Data? = { sub in
        loads.update { $0.append("pool \(sub.id)") }
        return Data("pool \(sub.id)".utf8)
    }
    let list = F.order(failedKey: SubtitleTimingCoordinator.addonKey(url: chosen.url), language: "en",
                       addon: [a, french, chosen, d, again], pooled: [p11, german, p13, unknown],
                       loadAddon: loadAddon, loadPooled: loadPooled)
    check(list.map(\.key) == [SubtitleTimingCoordinator.addonKey(url: a.url), SubtitleTimingCoordinator.addonKey(url: d.url),
                              SubtitleTimingCoordinator.poolKey(id: "11"), SubtitleTimingCoordinator.poolKey(id: "13")],
          "add-on files in list order, then community files, same language only, the chosen one and repeats left out")
    check(loads.value.isEmpty, "ordering reads no file")
    let second = list[1], fourth = list[3]
    check(wait { await second.load() } == Data("d".utf8), "an add-on candidate reads its own file")
    check(wait { await fourth.load() } == Data("pool 13".utf8), "a community candidate reads its own file")
    let pooledChosen = F.order(failedKey: SubtitleTimingCoordinator.poolKey(id: "11"), language: "en", addon: [],
                               pooled: [p11, p13], loadAddon: loadAddon, loadPooled: loadPooled)
    check(pooledChosen.map(\.key) == [SubtitleTimingCoordinator.poolKey(id: "13")],
          "the chosen community file is not checked again")
    check(F.order(failedKey: "addon:none", language: "und", addon: [a], pooled: [p11], loadAddon: loadAddon,
                  loadPooled: loadPooled).isEmpty, "a subtitle of unknown language has no candidates")
}

// MARK: - The bounds of one check

@MainActor private func atMostThreeAreChecked() {
    let loads = Box<[String]>([])
    let list = ["c1", "c2", "c3", "c4", "c5"].map { Candidates.make($0, loads: loads) }
    let run = evaluate(list, ["c1": .rejected(Candidates.fair), "c2": .rejected(Candidates.fair),
                              "c3": .rejected(Candidates.fair), "c4": Candidates.aligned(900)])
    check(loads.value == ["c1", "c2", "c3"], "at most FALLBACK_MAX_CANDIDATES files are read")
    check(run.aligned == ["c1", "c2", "c3"], "at most FALLBACK_MAX_CANDIDATES files are scored")
    check(run.fits.isEmpty, "a fourth candidate is never reached")
    check(run.references.allSatisfy { $0 == Candidates.timings }, "every candidate is scored against the kept reference")
}

@MainActor private func oversizedAndFailedFilesAreSkippedAndCount() {
    let loads = Box<[String]>([])
    let big = Candidates.make("big", bytes: .some(Data(count: C.ALIGN_MAX_INPUT_BYTES + 1)), loads: loads)
    let list = [big] + ["c2", "c3", "c4"].map { Candidates.make($0, loads: loads) }
    let fit = Candidates.aligned(800)
    let run = evaluate(list, ["c2": fit, "c3": fit, "c4": fit])
    check(loads.value == ["big", "c2", "c3"], "a file over 1 MiB counts toward the limit")
    check(run.aligned == ["c2", "c3"], "a file over 1 MiB is never scored")
    check(run.fits == ["key:c2", "key:c3"], "the others are still checked")
    check(run.findings.first?.kind == .tooBig, "the oversized file is reported as skipped")

    let failedLoads = Box<[String]>([])
    let failed = Candidates.make("gone", bytes: .some(nil), loads: failedLoads)
    let rest = ["c2", "c3", "c4"].map { Candidates.make($0, loads: failedLoads) }
    let second = evaluate([failed] + rest, ["c2": fit, "c3": fit, "c4": fit])
    check(failedLoads.value == ["gone", "c2", "c3"], "a failed download counts toward the limit")
    check(second.fits == ["key:c2", "key:c3"], "a failed download is skipped")
    check(second.findings.first?.kind == .loadFailed, "the failed download is reported")

    let edgeLoads = Box<[String]>([])
    let exact = String(repeating: "a", count: C.ALIGN_MAX_INPUT_BYTES)
    let edge = evaluate([Candidates.make(exact, loads: edgeLoads)], [exact: fit])
    check(edge.fits == ["key:" + exact], "a file of exactly 1 MiB is scored")
}

@MainActor private func theCheckStopsAtTheFirstConfidentFit() {
    let loads = Box<[String]>([])
    let list = ["c1", "c2", "c3"].map { Candidates.make($0, loads: loads) }
    let run = evaluate(list, ["c1": Candidates.aligned(849), "c2": Candidates.aligned(850), "c3": Candidates.aligned(990)])
    check(run.fits == ["key:c1", "key:c2"], "a fit below 850 is kept and the check goes on to the first at 850")
    check(loads.value == ["c1", "c2"], "nothing is read after a fit at FALLBACK_EARLY_STOP_CONFIDENCE")
    check(run.findings.map(\.confidence) == [849, 850], "each fit is reported with its confidence")
}

@MainActor private func onlyAlignedOutcomesFit() {
    let loads = Box<[String]>([])
    let list = ["c1", "c2", "c3"].map { Candidates.make($0, loads: loads) }
    let none = evaluate(list, ["c1": .rejected(Candidates.fair), "c2": .invalidInput, "c3": .engineUnavailable])
    check(none.fits.isEmpty, "a rejection, a refused input and an engine that could not answer mark nothing")
    check(none.findings.map(\.kind) == [.rejected, .invalidInput, .engineUnavailable],
          "each outcome is reported as it came")
    check(none.findings.allSatisfy { $0.confidence == nil }, "only a fit carries a confidence")
    let some = evaluate(list, ["c1": .rejected(Candidates.fair), "c2": Candidates.aligned(700)])
    check(some.fits == ["key:c2"], "an aligned outcome fits")
}

@MainActor private func budgetExpiryReturnsWhatFitSoFar() {
    let now = Box<Double>(0)
    let clock: @Sendable () -> Double = { now.value }
    let loads = Box<[String]>([])
    let slow: @Sendable () async -> Void = { now.update { $0 += 8 } }
    let list = ["c1", "c2", "c3"].map { Candidates.make($0, loads: loads, onLoad: slow) }
    let fit = Candidates.aligned(800)
    let run = evaluate(list, ["c1": fit, "c2": fit, "c3": fit], clock: clock)
    check(run.fits == ["key:c1", "key:c2"], "a check past FALLBACK_BUDGET_S keeps what fit before it ran out")
    check(run.aligned == ["c1", "c2"], "a file read after the budget ran out is not scored")

    let later = Box<Double>(0)
    let lateClock: @Sendable () -> Double = { later.value }
    let lateLoads = Box<[String]>([])
    let spent: @Sendable () async -> Void = { later.update { $0 += 25 } }
    let first = evaluate([Candidates.make("c1", loads: lateLoads, onLoad: spent),
                          Candidates.make("c2", loads: lateLoads)], ["c1": fit, "c2": fit], clock: lateClock)
    check(first.fits.isEmpty && lateLoads.value == ["c1"], "a budget spent on the first read ends the check")

    // A read that never answers ends with the budget, in real time.
    let hangingLoads = Box<[String]>([])
    let hang: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 10_000_000_000) }
    let started = Date()
    let hung = evaluate([Candidates.make("c1", loads: hangingLoads, onLoad: hang)], ["c1": fit], budget: 0.3)
    check(hung.fits.isEmpty && hung.aligned.isEmpty, "a read still running at the budget is never scored")
    check(Date().timeIntervalSince(started) < 3, "the check ends at its budget, not when a slow read ends")
}

@MainActor private func cancelReturnsNothing() {
    let cancelled = Box(false)
    let loads = Box<[String]>([])
    let cancel: @Sendable () async -> Void = { cancelled.update { $0 = true } }
    let list = [Candidates.make("c1", loads: loads), Candidates.make("c2", loads: loads, onLoad: cancel),
                Candidates.make("c3", loads: loads)]
    let fit = Candidates.aligned(800)
    let run = evaluate(list, ["c1": fit, "c2": fit, "c3": fit], cancelled: cancelled)
    check(run.fits.isEmpty, "a cancelled check returns nothing, not even what fit before")
    check(loads.value == ["c1", "c2"] && run.aligned == ["c1"], "a cancelled check reads and scores nothing more")
    let early = Box<[String]>([])
    let before = evaluate([Candidates.make("c1", loads: early)], ["c1": fit], cancelled: Box(true))
    check(before.fits.isEmpty && early.value.isEmpty, "a check cancelled before it starts reads nothing")
    check(evaluate([], [:]).fits.isEmpty, "no candidates, no fits")
}

// MARK: - The coordinator's side (marks and diagnostics only)

/// A coordinator whose candidate check runs when the test says, with an injected alignment and a recorded
/// diagnostic log, bound to a fake player that keeps `reference` as its last attempt's reference.
@MainActor private final class CheckRig {
    let player = FakePlayer()
    var reference: PlayerSubtitleReferenceSnapshot? = Candidates.reference()
    var settingOn = true
    var jobs: [(work: @Sendable () async -> [String], done: @MainActor @Sendable ([String]) -> Void)] = []
    var providerCalls = 0
    let diagnostics = Box<[SubtitleTimingDiagnostic]>([])
    let aligned = Box<[String]>([])
    let loads = Box<[String]>([])
    private(set) var coordinator: SubtitleTimingCoordinator!

    init(_ outcomes: [String: Outcome] = [:]) {
        let worker: SubtitleCandidateWorker = { [unowned self] work, done in jobs.append((work, done)) }
        let aligned = aligned
        let align: SubtitleCandidateAlign = { data, _ in
            let tag = String(decoding: data, as: UTF8.self)
            aligned.update { $0.append(tag) }
            return outcomes[tag] ?? .engineUnavailable
        }
        let diagnostics = diagnostics
        let diagnose: SubtitleTimingDiagnosticSink = { line in diagnostics.update { $0.append(line) } }
        let check = SubtitleCandidateCheck(worker: worker, align: align, diagnose: diagnose)
        let setting: @MainActor () -> Bool = { [unowned self] in settingOn }
        let gate: @MainActor () -> Bool = { true }
        coordinator = SubtitleTimingCoordinator(settingOn: setting, communityGate: gate, defaults: freshDefaults(),
                                                timer: player.timer, worker: player.worker,
                                                lineWorker: player.lineWorker, clock: player.clock, candidates: check)
        var port = player.port
        let retained: @MainActor () -> PlayerSubtitleReferenceSnapshot? = { [unowned self] in reference }
        port.retainedReference = retained
        coordinator.bind(port, player: player)
        coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
        player.calls = []
    }

    func candidates(_ tags: [String]) -> SubtitleCandidateProvider {
        let list = tags.map { Candidates.make($0, loads: loads) }
        let provide: SubtitleCandidateProvider = { [unowned self] in
            providerCalls += 1
            return list
        }
        return provide
    }

    /// Picks add-on file A in `language`, lets the player show it and start its attempt.
    func pick(key: String = Fixture.keyA, url: String = Fixture.urlA, language: String = "en",
              offering tags: [String] = ["x", "y"]) {
        coordinator.didMount(subtitleKey: key, kind: .addon, url: url, mount: player.action(key),
                             language: language, candidates: candidates(tags))
        coordinator.didReceive(.mounted(url: url))
    }

    func verdict(_ verdict: SubtitleTimingVerdict, url: String = Fixture.urlA) {
        coordinator.didReceive(.verdict(url: url, verdict))
    }

    func runJobs() {
        while !jobs.isEmpty {
            let job = jobs.removeFirst()
            job.done(wait(job.work))
        }
    }
}

private let fairRejection = SubtitleTimingVerdict.rejected(Candidates.fair)

@MainActor private func aFairNoFitOnlyMarksWhatFits() {
    let rig = CheckRig(["x": .rejected(Candidates.fair), "y": Candidates.aligned(800)])
    rig.pick()
    let calls = rig.player.calls, mounts = rig.player.mounts.count, timers = rig.player.timers.count
    rig.verdict(fairRejection)
    check(rig.providerCalls == 1 && rig.jobs.count == 1, "a fair noFit starts one check")
    rig.runJobs()
    let coordinator = rig.coordinator!
    check(coordinator.fits == ["key:y"], "only the candidate that lines up is marked")
    check(coordinator.fitBadge("key:y") == C.B_FITS.text, "a marked subtitle carries Fits this video")
    check(coordinator.fitBadge("key:x") == nil && coordinator.fitBadge(Fixture.keyA) == nil,
          "a candidate that failed and the chosen subtitle carry no mark at all")
    check(rig.loads.value == ["x", "y"] && rig.aligned.value == ["x", "y"], "the candidates are read and scored")
    check(coordinator.state == .noFit, "the chosen subtitle stays in noFit")
    check(coordinator.status == C.ST_ORIGINAL_NOMATCH.text, "its status is the neutral no correction line")
    check(coordinator.notice == nil, "no notice")
    check(rig.player.calls == calls, "no player call: nothing is mounted, selected, switched or timed")
    check(rig.player.mounts.count == mounts && rig.player.prepared.isEmpty && rig.player.preparedFiles.isEmpty,
          "nothing is mounted for a candidate and the ledger is untouched")
    check(rig.player.timers.count == timers, "no notice or save is scheduled")
    let lines = rig.diagnostics.value
    check(lines.map(\.origin) == [.attempt, .candidate, .candidate], "the verdict and each candidate are logged")
    check(lines.first?.outcome == "rejected" && lines.first?.reference == Candidates.fair
          && lines.first?.subtitleLanguage == "en" && lines.first?.thinReferenceDropped == false,
          "the verdict line carries the outcome, the reference facts and the subtitle language")
    check(lines.dropFirst().map(\.outcome) == ["rejected", "aligned"] && lines.last?.confidence == 800,
          "a candidate line carries its outcome and, when it fits, its confidence")
    let text = lines.last?.line(redact: { _ in "<id>" }) ?? ""
    check(text.contains("<id>") && !text.contains("key:y"), "a logged key is redacted")
    for field in ["outcome=aligned", "refCues=120", "refLang=en", "refForced=false", "lang=en", "confidence=800",
                  "thinDrop=false"] {
        check(text.contains(field), "the candidate line has \(field)")
    }
}

@MainActor private func anUnfairReferenceStartsNoCheck() {
    let unfair: [(String, SubtitleReferenceFacts)] = [
        ("a forced (signs only) reference", SubtitleReferenceFacts(cueCount: 120, language: "en", forced: true)),
        ("a reference whose forced flag is unknown", SubtitleReferenceFacts(cueCount: 120, language: "en", forced: nil)),
        ("a reference of unknown language", SubtitleReferenceFacts(cueCount: 120, language: nil, forced: false)),
        ("a reference marked und", SubtitleReferenceFacts(cueCount: 120, language: "und", forced: false)),
        ("a reference in another language", SubtitleReferenceFacts(cueCount: 120, language: "fr", forced: false)),
    ]
    for (name, facts) in unfair {
        let rig = CheckRig(["x": Candidates.aligned(900)])
        rig.reference = Candidates.reference(facts)
        rig.pick()
        rig.verdict(.rejected(facts))
        rig.runJobs()
        check(rig.coordinator.state == .noFit, "\(name): the chosen subtitle is in noFit")
        check(rig.providerCalls == 0 && rig.loads.value.isEmpty, "\(name): no check")
        check(rig.coordinator.fits.isEmpty, "\(name): no mark")
        check(rig.coordinator.notice == nil, "\(name): no notice")
        check(rig.coordinator.status == C.ST_ORIGINAL_NOMATCH.text, "\(name): the neutral status")
    }
    let french = CheckRig(["x": Candidates.aligned(900)])
    french.pick(language: "fr")
    french.verdict(fairRejection)
    check(french.providerCalls == 0 && french.coordinator.fits.isEmpty, "a French subtitle against English: no check")
    let missing = CheckRig(["x": Candidates.aligned(900)])
    missing.reference = nil
    missing.pick()
    missing.verdict(fairRejection)
    check(missing.providerCalls == 0, "no kept reference: no check")
    let other = CheckRig(["x": Candidates.aligned(900)])
    other.reference = Candidates.reference(SubtitleReferenceFacts(cueCount: 90, language: "en", forced: false))
    other.pick()
    other.verdict(fairRejection)
    check(other.providerCalls == 0, "a kept reference other than the one the verdict read: no check")
}

@MainActor private func onlyAFairNoFitWithTheSettingOnStartsACheck() {
    let off = CheckRig(["x": Candidates.aligned(900)])
    off.settingOn = false
    off.pick()
    check(off.player.mounts.last?.attempt == nil, "setting off: the pick has no attempt")
    off.verdict(fairRejection)
    check(off.providerCalls == 0 && off.jobs.isEmpty && off.coordinator.fits.isEmpty, "setting off: no check")
    let turnedOff = CheckRig(["x": Candidates.aligned(900)])
    turnedOff.pick()
    turnedOff.settingOn = false
    turnedOff.verdict(fairRejection)
    check(turnedOff.providerCalls == 0 && turnedOff.jobs.isEmpty, "setting turned off before the verdict: no check")
    let thin = SubtitleReferenceFacts(cueCount: 20, language: "en", forced: false)
    let thinRig = CheckRig(["x": Candidates.aligned(900)])
    thinRig.reference = Candidates.reference(thin)
    thinRig.pick()
    thinRig.verdict(.rejected(thin))
    check(thinRig.coordinator.state == .original(.noReference) && thinRig.providerCalls == 0,
          "a rejection against fewer than 40 timings is no noFit and starts no check")
    for verdict in [SubtitleTimingVerdict.noReference, .engineUnavailable, .playerCannot, .notEligible] {
        let rig = CheckRig(["x": Candidates.aligned(900)])
        rig.pick()
        rig.verdict(verdict)
        check(rig.providerCalls == 0 && rig.coordinator.fits.isEmpty, "\(verdict): no check and no mark")
    }
}

@MainActor private func anAcceptedAttemptMarksItsOwnSubtitle() {
    let rig = CheckRig()
    rig.pick()
    rig.verdict(Fixture.corrected(shiftMs: 2300))
    check(rig.coordinator.fits == [Fixture.keyA], "a subtitle its own attempt accepted fits")
    check(rig.providerCalls == 0, "an accepted attempt starts no check")
    let line = rig.diagnostics.value.first
    check(line?.outcome == "corrected" && line?.confidence == 900 && line?.thinReferenceDropped == false,
          "the accepted verdict is logged with its confidence")
    let thin = SubtitleReferenceFacts(cueCount: 20, language: "en", forced: false)
    let dropped = CheckRig()
    dropped.pick()
    dropped.verdict(.corrected(SubtitleCorrectionSummary(shiftMs: 6000, ratePpm: 0, spreadMs: 0, foldable: true,
                                                         confidence: 900), correctedSRT: Data("1\n".utf8), thin))
    check(dropped.coordinator.state == .original(.noReference), "a large shift on a thin reference is dropped")
    check(dropped.coordinator.fits.isEmpty, "a dropped correction is no mark")
    let droppedLine = dropped.diagnostics.value.first
    check(droppedLine?.thinReferenceDropped == true && droppedLine?.confidence == nil,
          "the thin-reference drop is logged, with no confidence")
}

@MainActor private func anyChangeCancelsTheCheck() {
    let changes: [(String, @MainActor (CheckRig) -> Void)] = [
        ("a step", { $0.coordinator.nudge(0.5) }),
        ("another pick", { $0.pick(key: Fixture.keyB, url: Fixture.urlB) }),
        ("subtitles off", { $0.coordinator.subtitleEnded() }),
        ("Use original timing", { $0.coordinator.useOriginal() }),
        ("a new load", { $0.coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false) }),
        ("another player", { $0.coordinator.bind(FakePlayer().port, player: FakePlayer()) }),
    ]
    for (name, change) in changes {
        let rig = CheckRig(["x": Candidates.aligned(900), "y": Candidates.aligned(900)])
        rig.pick()
        rig.verdict(fairRejection)
        check(rig.jobs.count == 1, "\(name): the check is in flight")
        change(rig)
        let job = rig.jobs.removeFirst()
        let fits = wait(job.work)
        check(fits.isEmpty && rig.loads.value.isEmpty, "\(name): the cancelled check reads nothing and returns nothing")
        job.done(["key:x"])
        check(rig.coordinator.fits.isEmpty, "\(name): a late result of the cancelled check marks nothing")
    }
}

@MainActor private func marksLiveForTheLoad() {
    let rig = CheckRig(["x": Candidates.aligned(900)])
    rig.pick()
    rig.verdict(Fixture.corrected(shiftMs: 2300))
    rig.pick(key: Fixture.keyB, url: Fixture.urlB, offering: ["x"])
    rig.verdict(fairRejection, url: Fixture.urlB)
    rig.runJobs()
    check(rig.coordinator.fits == [Fixture.keyA, "key:x"], "every subtitle accepted in this load keeps its mark")
    rig.coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    check(rig.coordinator.fits.isEmpty, "marks end with the load")
}

@MainActor private func noNegativeCopyExists() {
    let negative = ["not fit", "n't fit", "no fit", "mismatch", "wrong", "switched", "does not match", "doesn't match"]
    for copy in C.allCopy {
        let text = (copy.text + " " + (copy.detail ?? "")).lowercased()
        for word in negative where text.contains(word) {
            check(false, "\(copy.id) speaks against a subtitle: \(word)")
        }
    }
    check(C.allCopy.filter { $0.role == .badge } == [C.B_FITS], "the one badge is Fits this video")
}

@MainActor func runCandidateFallbackTests() {
    group("only a known, matching, not forced reference judges", fairJudgeOnly)
    group("candidates are add-on files, then community files, in the same language", orderIsAddonThenCommunityInTheSameLanguage)
    group("at most three candidates are checked", atMostThreeAreChecked)
    group("files over 1 MiB and failed downloads are skipped and count", oversizedAndFailedFilesAreSkippedAndCount)
    group("the check stops at the first fit at 850", theCheckStopsAtTheFirstConfidentFit)
    group("only aligned outcomes fit", onlyAlignedOutcomesFit)
    group("budget expiry returns what fit so far", budgetExpiryReturnsWhatFitSoFar)
    group("a cancelled check returns nothing", cancelReturnsNothing)
    group("a fair noFit only marks what fits", aFairNoFitOnlyMarksWhatFits)
    group("an unfair reference starts no check", anUnfairReferenceStartsNoCheck)
    group("only a fair noFit with the setting on starts a check", onlyAFairNoFitWithTheSettingOnStartsACheck)
    group("an accepted attempt marks its own subtitle", anAcceptedAttemptMarksItsOwnSubtitle)
    group("any change cancels the check", anyChangeCancelsTheCheck)
    group("marks live for the load", marksLiveForTheLoad)
    group("no viewer string speaks against a subtitle", noNegativeCopyExists)
}
