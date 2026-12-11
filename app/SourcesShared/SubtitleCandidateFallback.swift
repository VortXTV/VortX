import Foundation

// The quiet candidate check (design S4, task A8). After the engine positively rejected the chosen subtitle against a
// reference that is a fair judge, up to FALLBACK_MAX_CANDIDATES other subtitles of the same language are scored from
// their bytes against the reference timings kept for the load, with the same engine query, one at a time and within
// FALLBACK_BUDGET_S. The only results are marks on the subtitles that fit ("Fits this video", for this load) and
// lines in the local diagnostic log: nothing is mounted, selected, switched or said. Foundation only; the players
// hand over the candidate files, the coordinator the verdict and the kept reference.

/// Hands a check's work off the main actor and its result back on it. Injected so tests decide when work runs.
typealias SubtitleCandidateWorker = @MainActor (_ work: @escaping @Sendable () async -> [String],
                                                _ done: @escaping @MainActor @Sendable ([String]) -> Void) -> Void

/// The other subtitles a check may read, built on the main actor only once a fair check starts.
typealias SubtitleCandidateProvider = @MainActor () -> [SubtitleCandidateFallback.Candidate]

/// Scores one candidate file (plain SRT) against the kept reference timings: the engine query in production.
typealias SubtitleCandidateAlign = @Sendable (Data, [SubtitleReferenceNativeQuery.Timing])
    -> SubtitleReferenceNativeQuery.Outcome

/// Writes one diagnostic line to the local log, from any thread.
typealias SubtitleTimingDiagnosticSink = @Sendable (SubtitleTimingDiagnostic) -> Void

enum SubtitleCandidateFallback {
    private typealias C = SubtitleTimingContract

    /// One other subtitle: its timing key, its language and how to read its file as plain SRT (nil when it
    /// cannot be read).
    struct Candidate: Sendable {
        let key: String
        let language: String
        let load: @Sendable () async -> Data?
    }

    /// What one candidate came to, for the diagnostic log.
    struct Finding: Hashable, Sendable {
        enum Kind: String, Hashable, Sendable {
            case aligned, rejected, invalidInput, engineUnavailable, tooBig, loadFailed
        }

        let key: String
        let language: String
        let kind: Kind
        /// The engine's confidence, for a fit only.
        let confidence: Int?
    }

    /// The steady clock a check's budget is read from, in seconds.
    static let uptime: @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }

    /// How often a file read in flight looks at the budget and the cancel flag.
    private static let pollNanoseconds: UInt64 = 100_000_000
    private static let unknownLanguages: Set<String> = ["", "und", "unknown", "mul", "zxx"]

    /// A language code in its canonical form; nil when it says nothing.
    static func canonicalLanguage(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unknownLanguages.contains(trimmed.lowercased()) else { return nil }
        let code = AudioLanguagePolicy.canonical(trimmed)
        return unknownLanguages.contains(code) ? nil : code
    }

    /// The reference may judge a subtitle only when its language is known and is the subtitle's, and it is known
    /// not to be forced. Anything unknown fails closed: a signs-only, forced-heavy or other-language track fails a
    /// good dialogue subtitle honestly, and a signs-only candidate could then "fit".
    static func isFairJudge(_ facts: SubtitleReferenceFacts, subtitleLanguage: String) -> Bool {
        guard facts.forced == false, let reference = canonicalLanguage(facts.language),
              let subtitle = canonicalLanguage(subtitleLanguage) else { return false }
        return reference == subtitle
    }

    /// The candidates for the pick `failedKey` in `language`: add-on files in list order, then community files, in
    /// that language only, each once, the pick itself left out. Nothing is read here.
    static func order(failedKey: String, language: String, addon: [AddonSubtitle],
                      pooled: [SubtitlePoolClient.PooledSubtitle],
                      loadAddon: @escaping @Sendable (AddonSubtitle) async -> Data?,
                      loadPooled: @escaping @Sendable (SubtitlePoolClient.PooledSubtitle) async -> Data?) -> [Candidate] {
        guard let wanted = canonicalLanguage(language) else { return [] }
        var seen: Set<String> = [failedKey]
        var list: [Candidate] = []
        for sub in addon where canonicalLanguage(sub.lang) == wanted {
            let key = SubtitleTimingCoordinator.addonKey(url: sub.url)
            guard seen.insert(key).inserted else { continue }
            let load: @Sendable () async -> Data? = { await loadAddon(sub) }
            list.append(Candidate(key: key, language: sub.lang, load: load))
        }
        for sub in pooled where canonicalLanguage(sub.lang) == wanted {
            let key = SubtitleTimingCoordinator.poolKey(id: String(sub.id))
            guard seen.insert(key).inserted else { continue }
            let load: @Sendable () async -> Data? = { await loadPooled(sub) }
            list.append(Candidate(key: key, language: sub.lang, load: load))
        }
        return list
    }

    /// Scores `candidates` in order against `reference`, one at a time, from their bytes. At most
    /// FALLBACK_MAX_CANDIDATES files are read (one that fails or is over ALIGN_MAX_INPUT_BYTES is skipped and
    /// counts), only an aligned outcome fits, and the check stops at the first fit at
    /// FALLBACK_EARLY_STOP_CONFIDENCE. Returns the keys that fit, in order: what fit so far once `budgetSeconds`
    /// has passed (a read still running then is dropped), and nothing once cancelled. `report` hears every file
    /// read.
    static func evaluate(_ candidates: [Candidate], reference: PlayerSubtitleReferenceSnapshot, budgetSeconds: Double,
                         isCancelled: @escaping @Sendable () -> Bool, align: SubtitleCandidateAlign,
                         clock: @escaping @Sendable () -> Double = uptime,
                         report: @Sendable (Finding) -> Void = { _ in }) async -> [String] {
        let deadline = clock() + budgetSeconds
        var fits: [String] = []
        for candidate in candidates.prefix(C.FALLBACK_MAX_CANDIDATES) {
            guard !isCancelled(), clock() < deadline,
                  case .loaded(let file) = await read(candidate, until: deadline, clock: clock, isCancelled: isCancelled),
                  !isCancelled(), clock() < deadline else { break }
            guard let file, !file.isEmpty else {
                report(Finding(key: candidate.key, language: candidate.language, kind: .loadFailed, confidence: nil))
                continue
            }
            guard file.count <= C.ALIGN_MAX_INPUT_BYTES else {
                report(Finding(key: candidate.key, language: candidate.language, kind: .tooBig, confidence: nil))
                continue
            }
            let outcome = align(file, reference.timings)
            guard !isCancelled() else { break }
            guard case .aligned(let retimed, _) = outcome else {
                report(Finding(key: candidate.key, language: candidate.language, kind: kind(of: outcome), confidence: nil))
                continue
            }
            let confidence = Int(retimed.confidence)
            report(Finding(key: candidate.key, language: candidate.language, kind: .aligned, confidence: confidence))
            fits.append(candidate.key)
            if confidence >= C.FALLBACK_EARLY_STOP_CONFIDENCE { break }
        }
        return isCancelled() ? [] : fits
    }

    private static func kind(of outcome: SubtitleReferenceNativeQuery.Outcome) -> Finding.Kind {
        switch outcome {
        case .aligned: .aligned
        case .rejected: .rejected
        case .invalidInput: .invalidInput
        case .engineUnavailable: .engineUnavailable
        }
    }

    // MARK: - One file read, bounded by the budget

    private enum Read: Sendable {
        case loaded(Data?)
        case stopped
    }

    /// Reads one candidate's file. A read still running when the budget runs out or the check is cancelled is
    /// cancelled and never waited for.
    private static func read(_ candidate: Candidate, until deadline: Double, clock: @escaping @Sendable () -> Double,
                             isCancelled: @escaping @Sendable () -> Bool) async -> Read {
        let first = FirstRead()
        let reading = Task { first.offer(.loaded(await candidate.load())) }
        let watching = Task {
            while !first.isSettled {
                if isCancelled() || clock() >= deadline {
                    first.offer(.stopped)
                    return
                }
                try? await Task.sleep(nanoseconds: pollNanoseconds)
            }
        }
        let result = await first.value()
        reading.cancel()
        watching.cancel()
        return result
    }

    /// The first answer of a read or of its watch; a later answer is dropped.
    private final class FirstRead: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Read?
        private var waiter: CheckedContinuation<Read, Never>?

        var isSettled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return result != nil
        }

        func offer(_ answer: Read) {
            lock.lock()
            guard result == nil else {
                lock.unlock()
                return
            }
            result = answer
            let waiting = waiter
            waiter = nil
            lock.unlock()
            waiting?.resume(returning: answer)
        }

        func value() async -> Read {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(returning: result)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }
    }
}

/// One line of the S4 diagnostics: what an automatic attempt or a candidate came to, the reference it was judged
/// against and the subtitle's language. Written only to the local diagnostic log, with the key redacted there.
struct SubtitleTimingDiagnostic: Hashable, Sendable {
    enum Origin: String, Hashable, Sendable {
        case attempt, candidate
    }

    let origin: Origin
    let subtitleKey: String
    let outcome: String
    let reference: SubtitleReferenceFacts?
    let subtitleLanguage: String?
    /// The engine's confidence, for an accepted result only.
    let confidence: Int?
    /// The thin-reference bar dropped this correction.
    let thinReferenceDropped: Bool

    private static let fieldCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")

    /// The verdict of a pick's own attempt.
    static func attempt(_ verdict: SubtitleTimingVerdict, subtitleKey: String, language: String?) -> Self {
        let outcome: String
        var facts: SubtitleReferenceFacts?
        var confidence: Int?
        var dropped = false
        switch verdict {
        case .corrected(let summary, _, let reference):
            outcome = "corrected"
            facts = reference
            dropped = SubtitleTimingMachine.thinReferenceDrops(summary, referenceCues: reference.cueCount)
            if !dropped { confidence = Int(summary.confidence) }
        case .rejected(let reference):
            outcome = "rejected"
            facts = reference
        case .noReference: outcome = "noReference"
        case .playerCannot: outcome = "playerCannot"
        case .engineUnavailable: outcome = "engineUnavailable"
        case .notEligible: outcome = "notEligible"
        }
        return Self(origin: .attempt, subtitleKey: subtitleKey, outcome: outcome, reference: facts,
                    subtitleLanguage: language, confidence: confidence, thinReferenceDropped: dropped)
    }

    /// One candidate of a quiet check, judged against `reference`.
    static func candidate(_ finding: SubtitleCandidateFallback.Finding, reference: SubtitleReferenceFacts) -> Self {
        Self(origin: .candidate, subtitleKey: finding.key, outcome: finding.kind.rawValue, reference: reference,
             subtitleLanguage: finding.language, confidence: finding.confidence, thinReferenceDropped: false)
    }

    /// The log line. `redact` stands in for the subtitle key; languages are reduced to plain code characters.
    func line(redact: (String) -> String) -> String {
        let cues = reference.map { String($0.cueCount) } ?? "-"
        let forced = reference?.forced.map { String($0) } ?? "-"
        let score = confidence.map { String($0) } ?? "-"
        return "subtitle timing \(origin.rawValue) key=\(redact(subtitleKey)) outcome=\(outcome) refCues=\(cues)"
            + " refLang=\(Self.field(reference?.language)) refForced=\(forced) lang=\(Self.field(subtitleLanguage))"
            + " confidence=\(score) thinDrop=\(thinReferenceDropped)"
    }

    private static func field(_ raw: String?) -> String {
        let scalars = (raw ?? "").unicodeScalars.filter { fieldCharacters.contains($0) }.prefix(16)
        return scalars.isEmpty ? "-" : String(String.UnicodeScalarView(scalars))
    }
}

/// The coordinator's side of S4. It reads the pick's own verdict once the machine has taken it: a subtitle its own
/// attempt accepted is marked, and after a fair noFit with the setting on the quiet check starts. Any change drops
/// the check in flight. It only ever hands marks back and writes diagnostic lines.
@MainActor
final class SubtitleCandidateCheck {
    private let worker: SubtitleCandidateWorker
    private let align: SubtitleCandidateAlign?
    private let clock: @Sendable () -> Double
    private let budgetSeconds: Double
    private let diagnose: SubtitleTimingDiagnosticSink
    private var flag: CancelFlag?
    private var ticket = 0

    static let detachedWorker: SubtitleCandidateWorker = { work, done in
        Task.detached(priority: .utility) {
            let fits = await work()
            await MainActor.run { done(fits) }
        }
    }

    /// `align` nil scores with the engine query; `diagnose` receives every diagnostic line.
    init(worker: @escaping SubtitleCandidateWorker = SubtitleCandidateCheck.detachedWorker,
         align: SubtitleCandidateAlign? = nil,
         clock: @escaping @Sendable () -> Double = SubtitleCandidateFallback.uptime,
         budgetSeconds: Double = SubtitleTimingContract.FALLBACK_BUDGET_S,
         diagnose: @escaping SubtitleTimingDiagnosticSink = { _ in }) {
        self.worker = worker
        self.align = align
        self.clock = clock
        self.budgetSeconds = budgetSeconds
        self.diagnose = diagnose
    }

    /// A viewer timing change, which ends a check in flight (design 5.8). A new load, pick, player or Off ends it
    /// through the coordinator's own drop of work in flight (rule 6).
    static func isTimingChange(_ event: SubtitleTimingEvent) -> Bool {
        switch event {
        case .step, .toolDelta, .chooseRatio, .useOriginal, .backToAutomatic: true
        default: false
        }
    }

    /// Drops the check in flight: its work reads nothing more and its result is never used.
    func cancel() {
        flag?.cancel()
        flag = nil
        ticket &+= 1
    }

    /// The verdict of pick `subtitleKey`'s own attempt, after the machine took it and is in `state`.
    func judge(_ verdict: SubtitleTimingVerdict, subtitleKey: String, language: String?, state: SubtitleTimingState,
               settingOn: Bool, reference: PlayerSubtitleReferenceSnapshot?, candidates: SubtitleCandidateProvider?,
               mark: @escaping @MainActor @Sendable ([String]) -> Void) {
        diagnose(.attempt(verdict, subtitleKey: subtitleKey, language: language))
        switch state {
        case .corrected(.reference, _, _), .correctedRate:
            if case .corrected = verdict { mark([subtitleKey]) }
        case .noFit:
            let allowed = SubtitleTimingContract.allowance(settingOn: settingOn, gateOn: true).candidateCheck
            guard allowed, case .rejected(let facts) = verdict, let reference, reference.facts == facts,
                  let language, SubtitleCandidateFallback.isFairJudge(facts, subtitleLanguage: language),
                  let candidates else { return }
            start(candidates(), reference: reference, mark: mark)
        default:
            break
        }
    }

    private func start(_ list: [SubtitleCandidateFallback.Candidate], reference: PlayerSubtitleReferenceSnapshot,
                       mark: @escaping @MainActor @Sendable ([String]) -> Void) {
        cancel()
        guard !list.isEmpty else { return }
        let flag = CancelFlag()
        self.flag = flag
        let current = ticket
        let align = aligner(for: reference.facts)
        let budget = budgetSeconds
        let clock = clock
        let diagnose = diagnose
        let isCancelled: @Sendable () -> Bool = { flag.isCancelled }
        let report: @Sendable (SubtitleCandidateFallback.Finding) -> Void = { finding in
            guard !flag.isCancelled else { return }
            diagnose(.candidate(finding, reference: reference.facts))
        }
        let work: @Sendable () async -> [String] = {
            await SubtitleCandidateFallback.evaluate(list, reference: reference, budgetSeconds: budget,
                                                     isCancelled: isCancelled, align: align, clock: clock,
                                                     report: report)
        }
        let done: @MainActor @Sendable ([String]) -> Void = { [weak self] fits in
            guard let self, self.ticket == current, !flag.isCancelled else { return }
            self.flag = nil
            if !fits.isEmpty { mark(fits) }
        }
        worker(work, done)
    }

    /// The injected alignment, or the engine query with the reference's own facts (which never leave the app).
    private func aligner(for facts: SubtitleReferenceFacts) -> SubtitleCandidateAlign {
        if let align { return align }
        let engine: SubtitleCandidateAlign = { file, timings in
            SubtitleReferenceNativeQuery.align(externalSRT: file, reference: timings, originalJob: UUID(),
                                               referenceLanguage: facts.language, referenceForced: facts.forced)
        }
        return engine
    }
}

/// Set once when a check is dropped; read by the check's work on any thread.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

extension SubtitleTimingCoordinator {
    /// The list badge of subtitle `subtitleKey`: "Fits this video" once it was accepted in this load (by its own
    /// attempt or by the quiet check), otherwise nothing. There is no other badge.
    func fitBadge(_ subtitleKey: String) -> String? {
        fits.contains(subtitleKey) ? SubtitleTimingContract.B_FITS.text : nil
    }
}
