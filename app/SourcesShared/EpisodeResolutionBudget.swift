import Foundation

/// A new episode starts at zero on Next. Going back and forward in this player
/// preserves progress, as does choosing an episode explicitly in the list.
struct EpisodeStartPosition: Equatable {
    private var viewed = Set<String>()
    private var fromBeginning: String?

    func resumesOnNext(_ id: String) -> Bool { viewed.contains(id) }

    mutating func firstFrame(_ id: String) {
        viewed.insert(id)
        if fromBeginning == id { fromBeginning = nil }
    }

    func promotesPick(_ id: String, origin: EpisodeResolutionBudget.Origin, nextButton: Bool) -> Bool {
        origin == .manual && !nextButton && fromBeginning == id
    }

    mutating func restore(_ id: String, resume: Bool) {
        fromBeginning = resume || resumesOnNext(id) ? nil : id
    }

    /// Read again at admission. A list pick can promote the existing search while it is suspended.
    func resumesPending(_ id: String) -> Bool { fromBeginning != id }

    mutating func shouldResume(_ budget: EpisodeResolutionBudget, nextButton: Bool) -> Bool {
        switch budget.origin {
        case .automatic: restore(budget.episodeID, resume: false)
        case .manual: restore(budget.episodeID, resume: !nextButton)
        case .languageRecovery, .sourceRecovery, .retry: break
        }
        return resumesPending(budget.episodeID)
    }
}

/// One monotonic budget, minted before episode discovery and inherited through callback-based
/// resolvers. A nested local NNTP/cloud wait cannot silently start a new full request window.
struct EpisodeResolutionBudget: Equatable, Sendable {
    enum Origin: String, Sendable { case automatic, manual, languageRecovery, sourceRecovery, retry }
    static let preferredUsenetSeconds: TimeInterval = 35
    static let fallbackSeconds: TimeInterval = 8
    static let admissionSeconds: TimeInterval = 2
    /// A large add-on was seen to need 32 seconds for one episode. When its first question got lost, the second one
    /// starts after 25 seconds and gets as long.
    static let slowAnswerSeconds: TimeInterval = 50
    static let maximumDuration = SourceSettlementPolicy.maximumWait
        + preferredUsenetSeconds + fallbackSeconds + admissionSeconds
    @TaskLocal static var current: EpisodeResolutionBudget?

    let episodeID: String
    let origin: Origin
    let startedAt: TimeInterval
    let deadline: TimeInterval

    init(episodeID: String, origin: Origin, now: TimeInterval) {
        self.episodeID = episodeID
        self.origin = origin
        startedAt = now
        deadline = now + Self.maximumDuration
    }

    var candidateDeadline: TimeInterval { deadline - Self.admissionSeconds }
    /// How long the first listing may take. The watched add-on alone gets the time a slow one needs, since nothing
    /// else can answer in its place. It is over as soon as that add-on answers.
    func firstDeadline(window: TimeInterval, asksWatchedAlone: Bool) -> TimeInterval {
        startedAt + (asksWatchedAlone ? max(window, Self.slowAnswerSeconds) : window)
    }
    var admissionDeadline: TimeInterval { deadline - 0.25 }
    func elapsed(at now: TimeInterval) -> TimeInterval { max(0, now - startedAt) }
    func canAdmit(at now: TimeInterval) -> Bool { now < admissionDeadline }

    static func protectsPendingResolution<Owner: Equatable>(deadlineScheduled: Bool,
        owner: Owner?, currentOwner: Owner?, admitted: Bool, exited: Bool) -> Bool {
        !exited && deadlineScheduled && owner != nil && owner == currentOwner && !admitted
    }

    /// Re-list once for automatic Next or an exact viewer selection. The same owner, ranking closure
    /// and monotonic budget cover both attempts. No file is opened by this step.
    @MainActor
    func collectRanked<Groups, Candidate>(
        firstDeadline: TimeInterval,
        refindEnabled: () -> Bool,
        isCurrent: () -> Bool,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        verifiedMemberRetry: Bool = false,
        verifiedSelection: Bool = false,
        reusesAnswer: () -> Bool = { false },
        keptWithoutAsking: () -> Bool = { false },
        returnToPrepared: () -> Bool = { false },
        isUnanswered: () -> Bool = { false },
        ifExhausted: @MainActor () async -> (groups: Groups, candidates: [Candidate])? = { nil },
        collect: (TimeInterval, Bool) async -> (groups: Groups, candidates: [Candidate])?
    ) async -> (groups: Groups, candidates: [Candidate])? {
        guard !Task.isCancelled, isCurrent(),
              let first = await collect(firstDeadline, false),
              !Task.isCancelled, isCurrent() else { return nil }
        guard first.candidates.isEmpty else { return first }
        // The shared order may suspend. A profile, source or episode change
        // during selection retires the answer, including any held alternatives.
        func lastChoice(_ empty: (groups: Groups, candidates: [Candidate])) async
            -> (groups: Groups, candidates: [Candidate])? {
            guard !Task.isCancelled, isCurrent() else { return nil }
            guard now() < candidateDeadline else { return empty }
            let choice = await ifExhausted()
            guard !Task.isCancelled, isCurrent() else { return nil }
            return now() < candidateDeadline ? choice ?? empty : empty
        }
        // Only the transferred attempt can use the remaining copies. The
        // failed address/file is already excluded.
        if (origin == .languageRecovery || origin == .sourceRecovery), verifiedMemberRetry, now() < candidateDeadline {
            // What is only a last resort waits until the add-on was asked.
            if !keptWithoutAsking() {
                guard let rest = await lastChoice(first) else { return nil }
                if !rest.candidates.isEmpty { return rest }
            }
            // The add-on's new answer had nothing that fits. Rows kept from preparation go on.
            func keptRows(after answer: (groups: Groups, candidates: [Candidate])) async -> (groups: Groups, candidates: [Candidate])? {
                guard returnToPrepared() else { return answer }
                guard let kept = await collect(candidateDeadline, false), !Task.isCancelled, isCurrent() else { return nil }
                return kept.candidates.isEmpty ? await lastChoice(answer) : kept
            }
            // Ask the add-on when nothing of an earlier answer fits, and once more when it was silent: it often goes on
            // with its search and answers the second question at once. It gets the time it needs.
            var answer = first, questions = isUnanswered() || !reusesAnswer() ? 1 : 0
            while questions < 2, questions == 0 || isUnanswered() {
                let current = now()
                let deadline = min(current + max(firstDeadline - startedAt, Self.slowAnswerSeconds),
                                   candidateDeadline - Self.fallbackSeconds)
                guard deadline > current else { return await lastChoice(answer) }
                questions += 1
                guard let fresh = await collect(deadline, true),
                      !Task.isCancelled, isCurrent() else { return nil }
                guard fresh.candidates.isEmpty, now() < candidateDeadline else { return fresh }
                guard let rest = await lastChoice(fresh) else { return nil }
                if !rest.candidates.isEmpty { return rest }
                answer = fresh
            }
            return await keptRows(after: answer)
        }
        guard origin == .automatic || (verifiedSelection && (origin == .manual || origin == .retry)) else { return first }
        // The alternate only reads the final listing. Never use the initial reply when
        // a refresh was requested but could not complete inside this attempt's budget.
        guard refindEnabled() else { return await lastChoice(first) }
        let current = now()
        let deadline = min(current + (firstDeadline - startedAt), candidateDeadline - Self.fallbackSeconds)
        guard deadline > current else { return first }
        guard let fresh = await collect(deadline, true),
              !Task.isCancelled, isCurrent() else { return nil }
        guard fresh.candidates.isEmpty, now() < candidateDeadline else { return fresh }
        return await lastChoice(fresh)
    }

    /// Preserve the real 35s first local NNTP phase after 20s contributor settlement. When
    /// another candidate exists, reserve fallback time; every later leg uses only what remains.
    static func candidateLegDeadline(overallDeadline: TimeInterval, now: TimeInterval,
                                     isUsenet: Bool, remainingCandidates: Int) -> TimeInterval? {
        let remaining = overallDeadline - now
        guard remaining > 0, remaining.isFinite, remainingCandidates > 0 else { return nil }
        let reserve = remainingCandidates > 1 ? min(fallbackSeconds, remaining / 2) : 0
        return now + min(isUsenet ? preferredUsenetSeconds : 5, remaining - reserve)
    }
}
