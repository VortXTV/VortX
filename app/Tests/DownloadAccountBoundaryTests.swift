// Standalone strict-concurrency contract for what an account boundary does to the downloads on this
// device. Compiles the real policy file alone. Run through scripts/test-download-account-boundary.sh.
//
// An unfinished transfer still holds the address it was resolved to and the request headers its add-on
// requires, and resuming it requests that address again. What is proven here:
//   1. a published sign-out ends every unfinished transfer;
//   2. an account taking the device (a launch that restores it, or an adoption) ends the unfinished
//      transfers another account started, keeps its own, and takes the ones the signed-out device queued;
//   3. a launch with no saved session ends the unfinished transfers an account started and keeps a
//      guest's own;
//   4. a finished download is never removed: it only loses the address and headers it no longer needs;
//   5. a record written before owners were recorded names neither an account nor the signed-out device,
//      so nobody knows who queued it: every boundary ends it while it is unfinished, and nobody takes it.

import Foundation

private typealias Item = DownloadAccountBoundary.Item

@main
struct DownloadAccountBoundaryTests {
    static func main() {
        var passed = 0
        var failed = 0
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
                print("PASS  \(message)")
            } else {
                failed += 1
                print("FAIL  \(message)")
            }
        }

        let mineUnfinished = UUID(), theirsUnfinished = UUID(), guestUnfinished = UUID()
        let mineFinished = UUID(), theirsFinished = UUID(), guestFinished = UUID(), forgotten = UUID()
        let items = [
            Item(id: mineUnfinished, ownerAccountID: "account-a", isFinished: false, holdsAddress: true),
            Item(id: theirsUnfinished, ownerAccountID: "account-b", isFinished: false, holdsAddress: true),
            Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, holdsAddress: true),
            Item(id: mineFinished, ownerAccountID: "account-a", isFinished: true, holdsAddress: true),
            Item(id: theirsFinished, ownerAccountID: "account-b", isFinished: true, holdsAddress: true),
            Item(id: guestFinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: true, holdsAddress: true),
            Item(id: forgotten, ownerAccountID: "account-b", isFinished: true, holdsAddress: false),
        ]
        let finishedWithAddress = [mineFinished, theirsFinished, guestFinished]

        // 1. A published sign-out.
        let signedOut = DownloadAccountBoundary.plan(for: .signedOut, items: items)
        expect(signedOut.retire == [mineUnfinished, theirsUnfinished, guestUnfinished],
               "a published sign-out ends every unfinished transfer, whoever is recorded for it")
        expect(signedOut.claim.isEmpty, "a published sign-out leaves no transfer to take")

        // 2. An account taking the device.
        let adopted = DownloadAccountBoundary.plan(for: .account("account-a"), items: items)
        expect(adopted.retire == [theirsUnfinished],
               "an account taking the device ends the unfinished transfers another account started")
        expect(!adopted.retire.contains(mineUnfinished), "an account keeps its own unfinished transfers")
        expect(adopted.claim == [guestUnfinished],
               "an account takes the unfinished transfers the signed-out device queued")
        let other = DownloadAccountBoundary.plan(for: .account("account-c"), items: items)
        expect(other.retire == [mineUnfinished, theirsUnfinished] && other.claim == [guestUnfinished],
               "a third account inherits no other account's unfinished transfer")

        // 3. A launch with no saved session.
        let noAccount = DownloadAccountBoundary.plan(for: .noAccount, items: items)
        expect(noAccount.retire == [mineUnfinished, theirsUnfinished],
               "a launch with no saved session ends the unfinished transfers an account started")
        expect(!noAccount.retire.contains(guestUnfinished) && noAccount.claim.isEmpty,
               "a launch with no saved session keeps a guest's own unfinished transfers as they are")

        // 4. Finished downloads.
        for (name, plan) in [("a published sign-out", signedOut), ("an account taking the device", adopted),
                             ("a launch with no saved session", noAccount)] {
            expect(finishedWithAddress.allSatisfy { !plan.retire.contains($0) && !plan.claim.contains($0) }
                    && !plan.retire.contains(forgotten),
                   "\(name) never removes or reassigns a finished download")
            expect(plan.forgetAddress == finishedWithAddress,
                   "\(name) forgets the address and headers every finished download still holds")
        }

        // 5. A record written before owners were recorded names neither an account nor the signed-out device,
        //    so nobody knows who queued it: it may be any account's.
        let unknownUnfinished = UUID(), unknownFinished = UUID()
        let unknown = [
            Item(id: unknownUnfinished, ownerAccountID: nil, isFinished: false, holdsAddress: true),
            Item(id: unknownFinished, ownerAccountID: nil, isFinished: true, holdsAddress: true),
        ]
        for (name, owner) in [("a published sign-out", DownloadAccountBoundary.Owner.signedOut),
                              ("an account taking the device", .account("account-a")),
                              ("a launch with no saved session", .noAccount)] {
            let plan = DownloadAccountBoundary.plan(for: owner, items: unknown)
            expect(plan.retire == [unknownUnfinished] && plan.claim.isEmpty,
                   "\(name) ends an unfinished transfer whose owner is unknown and gives it to nobody")
            expect(plan.forgetAddress == [unknownFinished] && !plan.retire.contains(unknownFinished),
                   "\(name) keeps a finished download whose owner is unknown and forgets only its address")
        }
        // The mark alone tells the signed-out device's own transfer apart from one whose owner is unknown.
        let marked = DownloadAccountBoundary.plan(for: .account("account-a"), items: [
            Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, holdsAddress: true),
            Item(id: unknownUnfinished, ownerAccountID: nil, queuedSignedOut: false, isFinished: false, holdsAddress: true),
        ])
        expect(marked.claim == [guestUnfinished] && marked.retire == [unknownUnfinished],
               "an account takes the signed-out device's transfer and ends the one nobody can name")
        expect(DownloadAccountBoundary.plan(for: .noAccount, items: [
            Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, holdsAddress: true),
        ]).isEmpty, "a launch with no saved session leaves the signed-out device's own transfer as it is")

        // Nothing to do is nothing done.
        let settled = [
            Item(id: mineUnfinished, ownerAccountID: "account-a", isFinished: false, holdsAddress: true),
            Item(id: forgotten, ownerAccountID: "account-b", isFinished: true, holdsAddress: false),
        ]
        expect(DownloadAccountBoundary.plan(for: .account("account-a"), items: settled).isEmpty
                && DownloadAccountBoundary.plan(for: .noAccount, items: []).isEmpty
                && !signedOut.isEmpty,
               "an owner's own transfers and already forgotten addresses need no work")

        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        if failed != 0 { exit(1) }
    }
}
