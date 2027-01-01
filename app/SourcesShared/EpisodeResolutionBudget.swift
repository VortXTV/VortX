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
        answeredFromPreparation: () -> Bool = { false },
        ifExhausted: () -> (groups: Groups, candidates: [Candidate])? = { nil },
        collect: (TimeInterval, Bool) async -> (groups: Groups, candidates: [Candidate])?
    ) async -> (groups: Groups, candidates: [Candidate])? {
        guard !Task.isCancelled, isCurrent(),
              let first = await collect(firstDeadline, false),
              !Task.isCancelled, isCurrent() else { return nil }
        guard first.candidates.isEmpty else { return first }
        // Only the transferred attempt can use the remaining copies. The
        // failed address/file is already excluded. Never re-list twice here.
        if (origin == .languageRecovery || origin == .sourceRecovery), verifiedMemberRetry, now() < candidateDeadline {
            if let rest = ifExhausted() { return rest }
            // Rows kept from preparation spent no question of this attempt, so its one listing is still due.
            guard answeredFromPreparation() else { return first }
            let current = now()
            let deadline = min(current + (firstDeadline - startedAt), candidateDeadline - Self.fallbackSeconds)
            guard deadline > current else { return first }
            guard let fresh = await collect(deadline, true),
                  !Task.isCancelled, isCurrent() else { return nil }
            guard fresh.candidates.isEmpty, now() < candidateDeadline else { return fresh }
            return ifExhausted() ?? fresh
        }
        guard origin == .automatic || (verifiedSelection && (origin == .manual || origin == .retry)) else { return first }
        // The alternate only reads the final listing. Never use the initial reply when
        // a refresh was requested but could not complete inside this attempt's budget.
        guard refindEnabled() else { return now() < candidateDeadline ? ifExhausted() ?? first : first }
        let current = now()
        let deadline = min(current + (firstDeadline - startedAt), candidateDeadline - Self.fallbackSeconds)
        guard deadline > current else { return first }
        guard let fresh = await collect(deadline, true),
              !Task.isCancelled, isCurrent() else { return nil }
        guard fresh.candidates.isEmpty, now() < candidateDeadline else { return fresh }
        return ifExhausted() ?? fresh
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
