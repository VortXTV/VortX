// Standalone strict-concurrency contract for complete-set source settlement.
//
//   xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
//     -o /tmp/source-settlement-policy \
//     app/SourcesShared/SourceSettlementPolicy.swift \
//     app/Tests/SourceSettlementPolicyTests.swift && /tmp/source-settlement-policy

import Foundation

@main
enum SourceSettlementPolicyTests {
    static func main() {
        expect(
            SourceSettlementPolicy.decide(
                raw: .pending,
                auxiliary: [.inactive, .inactive, .inactive], deadlineExpired: false
            ) == .waiting,
            "registration window remains pending instead of settling vacuously"
        )
        expect(
            SourceSettlementPolicy.decide(
                raw: .pending,
                auxiliary: [.terminal, .terminal, .inactive], deadlineExpired: false
            ) == .waiting,
            "a late raw contributor keeps the complete set closed"
        )
        expect(
            SourceSettlementPolicy.decide(
                raw: .terminal,
                auxiliary: [.terminal, .pending, .inactive], deadlineExpired: false
            ) == .waiting,
            "a registered auxiliary contributor keeps the complete set closed"
        )
        expect(
            SourceSettlementPolicy.decide(
                raw: .terminal,
                auxiliary: [.terminal, .terminal, .inactive], deadlineExpired: false
            ) == .settledAll,
            "delivered and terminally failed contributors settle together"
        )
        expect(
            SourceSettlementPolicy.decide(
                raw: .pending,
                auxiliary: [.pending, .terminal, .inactive], deadlineExpired: true
            ) == .settledDeadline,
            "the meaningful maximum wait bounds a hung generation"
        )
        expect(
            SourceSettlementPolicy.decide(
                raw: .terminal,
                auxiliary: [.terminal], deadlineExpired: true
            ) == .settledAll,
            "full completion wins even when the deadline fires at the same boundary"
        )
        expect(
            SourceSettlementPolicy.decide(
                raw: .inactive,
                auxiliary: [.terminal, .inactive, .inactive], deadlineExpired: false
            ) == .settledAll,
            "a known auxiliary-only page does not wait for a nonexistent raw contributor"
        )
        expect(
            SourceSettlementPolicy.shouldRearmDeadline(
                previous: .settledAll,
                hasPendingContributor: true,
                deadlineTaskActive: false
            ),
            "a new same-identity retry after full completion receives a fresh bounded deadline"
        )
        expect(
            !SourceSettlementPolicy.shouldRearmDeadline(
                previous: .settledDeadline,
                hasPendingContributor: true,
                deadlineTaskActive: false
            ),
            "an unchanged deadline-settled pending generation cannot restart forever"
        )
        expect(
            !SourceSettlementPolicy.shouldRearmDeadline(
                previous: .settledAll,
                hasPendingContributor: true,
                deadlineTaskActive: true
            ),
            "an already-owned retry deadline is never duplicated"
        )
        expect(
            SourceContributorCompletionOwnership.accepts(
                completedKey: "old", shownKey: "old", inFlightKey: "old", canceled: false
            ),
            "the exact live contributor generation may publish"
        )
        expect(
            !SourceContributorCompletionOwnership.accepts(
                completedKey: "old", shownKey: nil, inFlightKey: nil, canceled: false
            ),
            "clearing a contributor rejects its late completion"
        )
        expect(
            !SourceContributorCompletionOwnership.accepts(
                completedKey: "old", shownKey: "new", inFlightKey: "new", canceled: false
            ),
            "a replacement generation cannot receive the old task's rows"
        )
        expect(
            !SourceContributorCompletionOwnership.accepts(
                completedKey: "old", shownKey: "old", inFlightKey: "old", canceled: true
            ),
            "a canceled exact task cannot publish"
        )
        undispatchedLoadTests()
        redispatchBudgetTests()
        print("ALL PASS")
    }

    /// The 13:07 episode page: the page asked for this episode, native admission never accepted the Load,
    /// and the resident selection still names the previous episode. That is not "pending registration".
    private static func undispatchedLoadTests() {
        func raw(loaded: Int = 0, total: Int = 0, matches: Bool = false, streams: Bool = true,
                 page: String? = "tt1:1:6", selected: String? = "tt1:1:5", requested: Bool = true,
                 inFlight: Bool = false) -> SourceContributorSettlement {
            SourceSettlementPolicy.rawStreamSettlement(loaded: loaded, total: total, metadataMatchesTitle: matches,
                providesStreams: streams, pageStreamID: page, selectedStreamID: selected,
                pageLoadRequested: requested, loadInFlight: inFlight)
        }
        expect(raw() == .notDispatched,
               "a requested episode Load that was never admitted is named, not left pending until the empty deadline")
        expect(raw(matches: true) == .notDispatched,
               "a resident title with the previous episode selected is still an undispatched Load")
        expect(raw(inFlight: true) == .pending,
               "an admitted or retrying Load is pending, never re-issued")
        expect(raw(selected: "tt1:1:6") == .pending,
               "the selected episode is this page's: the Load was admitted and its legs are registering")
        expect(raw(requested: false) == .pending,
               "the brief window before the page records its Load stays pending")
        expect(raw(page: nil, selected: nil) == .pending,
               "a movie page without a stream path keeps the registration answer")
        expect(raw(matches: true, streams: false) == .inactive,
               "an auxiliary-only install is still inactive once the title is resident")
        expect(raw(loaded: 1, total: 2) == .pending && raw(loaded: 2, total: 2) == .terminal,
               "registered stream legs decide on progress alone")
        expect(SourceContributorSettlement.notDispatched.isUnsettled && SourceContributorSettlement.pending.isUnsettled
               && !SourceContributorSettlement.terminal.isUnsettled && !SourceContributorSettlement.inactive.isUnsettled,
               "only pending and not-dispatched keep a generation open")
        expect(SourceSettlementPolicy.decide(raw: .notDispatched, auxiliary: [.terminal], deadlineExpired: false) == .waiting,
               "an undispatched raw contributor cannot settle the complete set as empty")
        expect(SourceSettlementPolicy.decide(raw: .notDispatched, auxiliary: [.terminal], deadlineExpired: true) == .settledDeadline,
               "the deadline still bounds an undispatched Load that recovery could not admit")
    }

    private static func redispatchBudgetTests() {
        let first = UUID(), second = UUID()
        var budget = MetadataRedispatchBudget()
        expect(budget.claim(.refusedForOwnerTransition, request: first),
               "a refused request receives one redispatch after the transition settles")
        expect(!budget.claim(.refusedForOwnerTransition, request: first),
               "a refused redispatch is never retried in a loop")
        expect(budget.claim(.identityChanged, request: first),
               "an identity change after a refusal retry still replays the same request once")
        expect(!budget.claim(.identityChanged, request: first),
               "an identity change replays a request at most once")
        expect(budget.claim(.refusedForOwnerTransition, request: second),
               "a new host request starts with a fresh budget")
        expect(!budget.claim(.refusedForOwnerTransition, request: second),
               "the fresh budget is still one per cause")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else {
            fputs("FAIL  \(message)\n", stderr)
            exit(1)
        }
        print("PASS  \(message)")
    }
}
