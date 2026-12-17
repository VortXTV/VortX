import Foundation

/// Generation-scoped completion state for one source contributor. A contributor is inactive only when its
/// feature is not registered for the current page. Registered work remains pending until it publishes a result
/// (including an empty result) or reaches a terminal failure.
enum SourceContributorSettlement: String, Equatable, Sendable {
    case inactive
    case pending
    case terminal
    /// Raw add-on streams only: the page recorded a Load for this episode, but native admission never
    /// accepted it and nothing replayed it. Waiting cannot end in rows, so the source list re-issues it once.
    case notDispatched

    /// Work that may still produce rows keeps the generation open until the bounded deadline.
    var isUnsettled: Bool { self == .pending || self == .notDispatched }
}

/// The one settlement decision shared by source-list ranking and auto-pick. Partial availability never counts
/// as completion: either every registered contributor is terminal, or the bounded page deadline expires.
enum SourceSettlementDecision: Equatable, Sendable {
    case waiting
    case settledAll
    case settledDeadline

    var isSettled: Bool {
        self != .waiting
    }
}

enum SourceSettlementPolicy {
    /// Long enough for the measured 9-12 second aggregator tail, while still bounding a hung contributor.
    static let maximumWait: TimeInterval = 20

    static func decide(
        raw: SourceContributorSettlement,
        auxiliary: [SourceContributorSettlement],
        deadlineExpired: Bool,
        resolve: ((_ pending: Bool, _ deadline: Bool) -> String?)? = nil
    ) -> SourceSettlementDecision {
        let pending = ([raw] + auxiliary).contains(where: \.isUnsettled)
        // A pending contributor before the deadline never authorises selection or a poll-time query.
        if pending && !deadlineExpired { return .waiting }
        switch resolve?(pending, deadlineExpired) {
        case "wait": return .waiting
        case "complete" where !pending: return .settledAll
        case "deadline" where pending && deadlineExpired: return .settledDeadline
        default: return pending ? .settledDeadline : .settledAll
        }
    }

    /// Raw add-on stream contributor state for one page target. Registered legs decide on progress. With no
    /// legs, a requested episode Load that is not in flight while the resident selection still names another
    /// episode was never admitted (refused or retired): that is `notDispatched`, never `pending`. Otherwise zero
    /// legs remain the registration window, or `inactive` for a resident title with no stream add-on.
    static func rawStreamSettlement(
        loaded: Int,
        total: Int,
        metadataMatchesTitle: Bool,
        providesStreams: Bool,
        pageStreamID: String?,
        selectedStreamID: String?,
        pageLoadRequested: Bool,
        loadInFlight: Bool
    ) -> SourceContributorSettlement {
        if total > 0 { return loaded >= total ? .terminal : .pending }
        if let pageStreamID, providesStreams, pageLoadRequested, !loadInFlight, selectedStreamID != pageStreamID {
            return .notDispatched
        }
        guard metadataMatchesTitle else { return .pending }
        return providesStreams ? .pending : .inactive
    }

    /// Only a previously complete generation can become a new same-identity generation. A deadline receipt
    /// with contributors still pending remains final for that generation; unrelated rebuild events must not
    /// restart the deadline forever.
    static func shouldRearmDeadline(
        previous: SourceSettlementDecision,
        hasPendingContributor: Bool,
        deadlineTaskActive: Bool
    ) -> Bool {
        previous == .settledAll && hasPendingContributor && !deadlineTaskActive
    }
}

/// Exact identity fence for contributor task completions. Clearing or replacing an owner invalidates both
/// tokens before cancellation; a late task can therefore neither publish rows nor mutate terminal state.
enum SourceContributorCompletionOwnership {
    static func accepts(
        completedKey: String,
        shownKey: String?,
        inFlightKey: String?,
        canceled: Bool
    ) -> Bool {
        !canceled && shownKey == completedKey && inFlightKey == completedKey
    }
}

/// One-shot recovery budget for an owned metadata host request. Each cause may re-dispatch a given request at
/// most once, so a refusal and an identity change can each recover the page, but neither can loop. A new host
/// request starts with a fresh budget. (The source list's own re-issue issues a NEW request, so it is bounded
/// per page target by the source list instead.)
struct MetadataRedispatchBudget: Equatable, Sendable {
    enum Cause: Hashable, Sendable {
        /// Native admission refused the request while an owner transition was pending.
        case refusedForOwnerTransition
        /// A committed identity change retired the request's admitted selection.
        case identityChanged
    }

    private(set) var request: UUID?
    private(set) var spent: Set<Cause> = []
    /// Request whose refused dispatch still owes its one retry once native mutations settle.
    private(set) var retryOwed: UUID?

    mutating func claim(_ cause: Cause, request: UUID) -> Bool {
        if self.request != request {
            self.request = request
            spent = []
            retryOwed = nil
        }
        return spent.insert(cause).inserted
    }

    /// Claims the refusal cause and records the retry as owed until settlement or admission.
    mutating func scheduleRefusalRetry(request: UUID) -> Bool {
        guard claim(.refusedForOwnerTransition, request: request) else { return false }
        retryOwed = request
        return true
    }

    func retryIsPending(request: UUID) -> Bool { retryOwed == request }

    /// Native admission accepted the request by any path (for example the identity-change replay), so the
    /// owed refusal retry has nothing left to recover. Settling it here keeps that retry from detaching and
    /// restarting the admitted legs. A replay that is itself refused leaves the retry owed.
    mutating func admitted(request: UUID) {
        if retryOwed == request { retryOwed = nil }
    }

    /// Native mutations settled: true only when the retry is still owed for this request and the request is
    /// not already admitted. Either way the owed retry is spent.
    mutating func takeRefusalRetry(request: UUID, admitted: Bool) -> Bool {
        guard retryOwed == request else { return false }
        retryOwed = nil
        return !admitted
    }
}
