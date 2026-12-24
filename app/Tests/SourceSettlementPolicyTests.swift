// Standalone strict-concurrency contract for complete-set source settlement.
//
//   xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
//     -o /tmp/source-settlement-policy \
//     app/SourcesShared/SourceSettlementPolicy.swift \
//     app/Tests/SourceSettlementPolicyTests.swift && /tmp/source-settlement-policy

import Foundation

@main
enum SourceSettlementPolicyTests {
    @MainActor static func main() async {
        // The store can retain just a renewable service/hash after expiring a link,
        // without an offset or a release hint. Only a matching episode can renew it.
        func savedSourcePreempts(_ episode: String? = nil, service: String? = "torbox",
                                 hash: String? = "abc", url: String = "", blockedTorrent: Bool = false) -> Bool {
            SourceSettlementPolicy.savedSourceMayOverrideWatch(
                service: service, infoHash: hash, url: url, blockedTorrent: blockedTorrent,
                savedVideoID: "s:1:1", episodeID: episode)
        }
        expect(savedSourcePreempts(), "a movie's saved service and hash preempt a partial Watch result")
        expect(savedSourcePreempts("s:1:1"), "a renewable source can override this episode's displayed row")
        expect(!savedSourcePreempts("s:1:2"), "a different episode cannot renew the saved source")
        expect(!savedSourcePreempts(service: nil) && !savedSourcePreempts(hash: ""),
               "a direct source without a saved service or hash leaves Watch available")
        expect(!savedSourcePreempts(url: "file:///example.mkv") && !savedSourcePreempts(blockedTorrent: true),
               "a local download and a disabled torrent cannot trigger the saved-source resolver")
        expect(savedSourcePreempts(service: ""), "even an empty service slot enters the tvOS renewal branch")
        var queries = 0
        let wait: (Bool, Bool) -> String? = { _, _ in queries += 1; return "wait" }
        expect(SourceSettlementPolicy.decide(raw: .pending, auxiliary: [], deadlineExpired: false,
                                             resolve: wait) == .waiting && queries == 0,
               "a pending contributor suppresses the query until the deadline")
        expect(SourceSettlementPolicy.decide(raw: .terminal, auxiliary: [], deadlineExpired: false,
                                             resolve: wait) == .waiting && queries == 1,
               "a wait decision vetoes an otherwise complete automatic selection")
        expect(SourceSettlementPolicy.decide(raw: .terminal, auxiliary: [], deadlineExpired: true,
                                             resolve: { _, _ in nil }) == .settledAll,
               "a missing decision preserves the normal completion priority")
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
        await selectionUpdateTests()
        print("ALL PASS")
    }

    @MainActor private static func selectionUpdateTests() async {
        let updates = SourceSelectionUpdates()
        let observer = updates.observe()
        var iterator = observer.makeAsyncIterator()
        let initial: Void? = await iterator.next()
        expect(initial != nil, "an already-ready selection is checked immediately")
        updates.published()
        updates.published()
        let latest: Void? = await iterator.next()
        expect(latest != nil, "updates during a selection check retain the latest rank")

        // The first provider is playable. A second, preferred provider has not yet returned.
        // Release it only after the automatic consumer has seen the partial generation.
        var evaluations = 0
        var peer: SourceContributorSettlement = .pending
        let automatic = Task { @MainActor in
            for await _ in updates.observe() {
                evaluations += 1
                let decision = SourceSettlementPolicy.decide(raw: .terminal, auxiliary: [peer], deadlineExpired: false)
                if decision.isSettled { return peer == .terminal ? "preferred" : "fast" }
            }
            return "timed out"
        }
        while evaluations == 0 { await Task.yield() }
        expect(evaluations == 1, "partial publication keeps the preferred peer in contention")
        peer = .terminal
        updates.published()
        let chosen = await automatic.value
        expect(chosen == "preferred" && evaluations == 2, "one final publication wakes automatic selection without polling")

        let waiting = updates.observe()
        let cancelled = Task { @MainActor in
            for await _ in waiting where !Task.isCancelled { return true }
            return false
        }
        cancelled.cancel()
        updates.published()
        let fired = await cancelled.value
        expect(!fired, "cancellation stops an outstanding Watch before a late reply")
        let expired = updates.observe(timeout: .zero)
        var count = 0
        for await _ in expired { count += 1 }
        expect(count == 1, "a timeout ends observation without granting another selection")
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

        // Replay then retry: a refused Load waits for native settlement, but the identity-change replay
        // admits it first. The settled retry must not detach and re-dispatch the admitted Load.
        let refused = UUID()
        var order = MetadataRedispatchBudget(), dispatches = 0
        expect(order.scheduleRefusalRetry(request: refused) && order.retryIsPending(request: refused),
               "a refusal for a pending owner transition owes one retry after settlement")
        expect(!order.scheduleRefusalRetry(request: refused),
               "a second refusal of the same request schedules no second retry")
        if order.claim(.identityChanged, request: refused) { dispatches += 1; order.admitted(request: refused) }
        expect(!order.retryIsPending(request: refused), "admission by the replay settles the owed retry")
        if order.takeRefusalRetry(request: refused, admitted: true) { dispatches += 1 }
        expect(dispatches == 1, "replay then settled retry dispatches the request exactly once")

        // Admission observed only through the live selection still cancels the owed retry.
        let observed = UUID()
        var live = MetadataRedispatchBudget()
        _ = live.scheduleRefusalRetry(request: observed)
        expect(!live.takeRefusalRetry(request: observed, admitted: true) && !live.retryIsPending(request: observed),
               "a request already admitted when settlement arrives is not re-dispatched")

        // A replay that is itself refused leaves the retry owed, so the request is never stranded.
        let stranded = UUID()
        var again = MetadataRedispatchBudget()
        _ = again.scheduleRefusalRetry(request: stranded)
        expect(again.claim(.identityChanged, request: stranded) && !again.scheduleRefusalRetry(request: stranded),
               "a refused replay spends its own cause and cannot schedule a second retry")
        expect(again.takeRefusalRetry(request: stranded, admitted: false),
               "the owed retry still runs once settlement arrives without any admission")
        expect(!again.takeRefusalRetry(request: stranded, admitted: false), "the owed retry runs at most once")

        // A newer host request retires the older request's owed retry.
        let older = UUID(), newer = UUID()
        var superseded = MetadataRedispatchBudget()
        _ = superseded.scheduleRefusalRetry(request: older)
        _ = superseded.claim(.identityChanged, request: newer)
        expect(!superseded.takeRefusalRetry(request: older, admitted: false),
               "a newer host request retires the older request's owed retry")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else {
            fputs("FAIL  \(message)\n", stderr)
            exit(1)
        }
        print("PASS  \(message)")
    }
}
