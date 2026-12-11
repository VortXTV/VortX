// Standalone strict-concurrency contract for what an account boundary does to the downloads on this
// device. Compiles the real policy file alone. Run through scripts/test-download-account-boundary.sh.
//
// An unfinished transfer still holds the address it was resolved to and the request headers its add-on
// requires, and resuming it requests that address again. What is proven here:
//   1. a published sign-out holds every running or waiting transfer of the account for that account, ends
//      nothing, and the same account signing in again carries on where it stopped;
//   2. an account taking the device (a launch that restores it, or an adoption) ends the unfinished
//      transfers another account started, held or not, keeps its own, and takes the ones the signed-out
//      device queued;
//   3. a launch with no saved session holds the unfinished transfers an account started and keeps a
//      guest's own;
//   4. a finished download is never removed: it only loses the address and headers it no longer needs;
//   5. a record that names neither an account nor the signed-out device was written by a build that
//      recorded no owners. Only the owner a launch read from the saved session settles it, at the first
//      boundary: an account keeps it, so a single account keeps every unfinished download across the update.
//      A launch with no saved session keeps it as owned by nobody known: the signed-out device runs it, and
//      no account ever takes it. A launch that could not read the saved session settles nothing, and no
//      account signing in after it takes such a record, the same account included. Any other boundary ends it,
//      and before it ends any, records each as owned by nobody known with no address, in one write, so a
//      boundary that stops part way leaves nothing a later launch could give an account;
//   6. only the owner a boundary named may start, resume or reconnect a transfer, and a launch that could
//      not read who owns the device holds nothing back. Only while that owner is the one whose credentials
//      are bound: between a change of credential owner and the boundary for it, nothing runs, except the
//      signed-out device's own transfer while its own credentials are bound, as when a saved account's
//      credentials never bind at launch;
//   7. a transfer the system finishes anyway completes only for an owner that may keep it. One whose account
//      is away keeps no bytes and stays held for that account; one nobody here may keep ends. A launch that
//      could not read who owns the device settles nothing: one nobody named keeps no bytes and waits, paused,
//      for the boundary that names the owner.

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
        let minePaused = UUID(), theirsPaused = UUID()
        let mineFinished = UUID(), theirsFinished = UUID(), guestFinished = UUID(), forgotten = UUID()
        let items = [
            Item(id: mineUnfinished, ownerAccountID: "account-a", isFinished: false, isActive: true, holdsAddress: true),
            Item(id: theirsUnfinished, ownerAccountID: "account-b", isFinished: false, isActive: true, holdsAddress: true),
            Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, isActive: true, holdsAddress: true),
            Item(id: minePaused, ownerAccountID: "account-a", isFinished: false, holdsAddress: true),
            Item(id: theirsPaused, ownerAccountID: "account-b", isFinished: false, holdsAddress: true),
            Item(id: mineFinished, ownerAccountID: "account-a", isFinished: true, holdsAddress: true),
            Item(id: theirsFinished, ownerAccountID: "account-b", isFinished: true, holdsAddress: true),
            Item(id: guestFinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: true, holdsAddress: true),
            Item(id: forgotten, ownerAccountID: "account-b", isFinished: true, holdsAddress: false),
        ]
        let finishedWithAddress = [mineFinished, theirsFinished, guestFinished]

        // 1. A published sign-out.
        let signedOut = DownloadAccountBoundary.plan(for: .signedOut, items: items)
        expect(signedOut.retire.isEmpty, "a published sign-out ends no unfinished transfer")
        expect(signedOut.hold == [mineUnfinished, theirsUnfinished],
               "a published sign-out holds every running or waiting transfer an account started")
        expect(!signedOut.hold.contains(minePaused) && !signedOut.hold.contains(guestUnfinished),
               "a transfer the viewer paused stays as it is, and so does the signed-out device's own")
        expect(signedOut.claim.isEmpty && signedOut.resumeHeld.isEmpty,
               "a published sign-out leaves no transfer to take or to restart")
        // The same account signs in again: what its sign-out held is paused and marked held.
        let back = [
            Item(id: mineUnfinished, ownerAccountID: "account-a", isFinished: false, isHeld: true, holdsAddress: true),
            Item(id: minePaused, ownerAccountID: "account-a", isFinished: false, holdsAddress: true),
        ]
        let sameAgain = DownloadAccountBoundary.plan(for: .account("account-a"), items: back)
        expect(sameAgain.resumeHeld == [mineUnfinished] && sameAgain.retire.isEmpty,
               "the same account signing in again restarts what its sign-out held")
        expect(!sameAgain.resumeHeld.contains(minePaused), "a transfer the viewer paused stays paused for its account")
        let someoneElse = DownloadAccountBoundary.plan(for: .account("account-c"), items: back)
        expect(someoneElse.retire == [mineUnfinished, minePaused] && someoneElse.resumeHeld.isEmpty,
               "another account signing in after the sign-out ends what the previous account left, held or not")
        expect(DownloadAccountBoundary.plan(for: .noAccount, items: back).isEmpty
                && DownloadAccountBoundary.plan(for: .signedOut, items: back).isEmpty,
               "a held transfer stays held while nobody signs in")

        // 2. An account taking the device.
        let adopted = DownloadAccountBoundary.plan(for: .account("account-a"), items: items)
        expect(adopted.retire == [theirsUnfinished, theirsPaused],
               "an account taking the device ends the unfinished transfers another account started")
        expect(!adopted.retire.contains(mineUnfinished) && !adopted.retire.contains(minePaused),
               "an account keeps its own unfinished transfers")
        expect(adopted.claim == [guestUnfinished],
               "an account takes the unfinished transfers the signed-out device queued")
        let other = DownloadAccountBoundary.plan(for: .account("account-c"), items: items)
        expect(other.retire == [mineUnfinished, theirsUnfinished, minePaused, theirsPaused] && other.claim == [guestUnfinished],
               "a third account inherits no other account's unfinished transfer")
        expect(adopted.hold.isEmpty && other.hold.isEmpty, "an account taking the device holds nothing")
        expect(adopted.disown.isEmpty && other.disown.isEmpty,
               "another account's transfer an account ends keeps the owner it names: the next boundary ends it as well")

        // 3. A launch with no saved session.
        let noAccount = DownloadAccountBoundary.plan(for: .noAccount, items: items, firstOwner: true)
        expect(noAccount.hold == [mineUnfinished, theirsUnfinished] && noAccount.retire.isEmpty,
               "a launch with no saved session holds the running or waiting transfers an account started")
        expect(!noAccount.hold.contains(guestUnfinished) && noAccount.claim.isEmpty && noAccount.keepUnknown.isEmpty,
               "a launch with no saved session keeps a guest's own unfinished transfers as they are")

        // 4. Finished downloads.
        for (name, plan) in [("a published sign-out", signedOut), ("an account taking the device", adopted),
                             ("a launch with no saved session", noAccount)] {
            expect(finishedWithAddress.allSatisfy { !plan.retire.contains($0) && !plan.claim.contains($0) && !plan.hold.contains($0) }
                    && !plan.retire.contains(forgotten),
                   "\(name) never removes, holds or reassigns a finished download")
            expect(plan.forgetAddress == finishedWithAddress,
                   "\(name) forgets the address and headers every finished download still holds")
        }

        // 5. A record that names neither an account nor the signed-out device: written by a build that
        //    recorded no owners, which ended nothing at any boundary.
        let legacyQueued = UUID(), legacyRunning = UUID(), legacyPartial = UUID(), legacyFailed = UUID(), legacyFinished = UUID()
        let legacy = [
            Item(id: legacyQueued, ownerAccountID: nil, isFinished: false, isActive: true, holdsAddress: true),
            Item(id: legacyRunning, ownerAccountID: nil, isFinished: false, isActive: true, holdsAddress: true),
            Item(id: legacyPartial, ownerAccountID: nil, isFinished: false, holdsAddress: true),
            Item(id: legacyFailed, ownerAccountID: nil, isFinished: false, holdsAddress: true),
            Item(id: legacyFinished, ownerAccountID: nil, isFinished: true, holdsAddress: true),
        ]
        let legacyUnfinished = [legacyQueued, legacyRunning, legacyPartial, legacyFailed]
        let afterUpdate = DownloadAccountBoundary.plan(for: .account("account-a"), items: legacy, firstOwner: true)
        expect(afterUpdate.claim == legacyUnfinished && afterUpdate.retire.isEmpty && afterUpdate.hold.isEmpty,
               "the first owner after the update keeps every unfinished download of a single account as that account's")
        expect(afterUpdate.forgetAddress == [legacyFinished] && !afterUpdate.claim.contains(legacyFinished),
               "the first owner after the update keeps a finished download and forgets only its address")
        expect(afterUpdate.disown.isEmpty, "the first owner after the update records none of them as owned by nobody known")
        let guestAfterUpdate = DownloadAccountBoundary.plan(for: .noAccount, items: legacy, firstOwner: true)
        expect(guestAfterUpdate.keepUnknown == legacyUnfinished && guestAfterUpdate.retire.isEmpty && guestAfterUpdate.claim.isEmpty
                && guestAfterUpdate.disown.isEmpty,
               "the first launch after the update with no saved session keeps every unfinished download as owned by nobody known")
        for (name, owner) in [("a published sign-out", DownloadAccountBoundary.Owner.signedOut),
                              ("an account signing in", .account("account-a"))] {
            let plan = DownloadAccountBoundary.plan(for: owner, items: legacy)
            expect(plan.retire == legacyUnfinished && plan.claim.isEmpty && plan.keepUnknown.isEmpty,
                   "\(name) cannot tell whose an unrecorded transfer is, so it ends it and gives it to nobody")
            expect(plan.disown == legacyUnfinished && !plan.disown.contains(legacyFinished),
                   "\(name) first records each one it ends as owned by nobody known, so stopping part way gives none to an account")
            expect(plan.forgetAddress == [legacyFinished] && !plan.retire.contains(legacyFinished),
                   "\(name) keeps a finished download whose owner is unknown and forgets only its address")
        }
        // The mark alone tells the signed-out device's own transfer apart from one whose owner is unknown.
        let marked = DownloadAccountBoundary.plan(for: .account("account-a"), items: [
            Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, isActive: true, holdsAddress: true),
            Item(id: legacyQueued, ownerAccountID: nil, queuedSignedOut: false, isFinished: false, isActive: true, holdsAddress: true),
        ])
        expect(marked.claim == [guestUnfinished] && marked.retire == [legacyQueued] && marked.disown == [legacyQueued],
               "an account signing in takes the signed-out device's transfer and ends the one nobody can name")
        expect(DownloadAccountBoundary.plan(for: .noAccount, items: [
            Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, isActive: true, holdsAddress: true),
        ], firstOwner: true).isEmpty, "a launch with no saved session leaves the signed-out device's own transfer as it is")

        // A download a launch with no saved session kept as owned by nobody known. An account may have queued
        // it and signed out on the build before the update, which held nothing: no account ever takes it.
        let keptUnknown = Item(id: legacyPartial, ownerAccountID: nil, ownerUnknown: true, isFinished: false,
                               isActive: true, holdsAddress: true)
        let keptFinished = Item(id: legacyFinished, ownerAccountID: nil, ownerUnknown: true, isFinished: true, holdsAddress: true)
        for owner in [DownloadAccountBoundary.Owner.signedOut, .noAccount] {
            expect(DownloadAccountBoundary.mayTransfer(keptUnknown, under: owner)
                    && DownloadAccountBoundary.plan(for: owner, items: [keptUnknown]).isEmpty,
                   "while nobody is signed in, the signed-out device runs a download nobody can name and keeps it")
        }
        for first in [false, true] {
            let signIn = DownloadAccountBoundary.plan(for: .account("account-b"), items: [keptUnknown, keptFinished], firstOwner: first)
            expect(signIn.retire == [legacyPartial] && signIn.claim.isEmpty && signIn.keepUnknown.isEmpty && signIn.disown.isEmpty,
                   "an account signing in never takes a download nobody can name and ends it (first owner: \(first))")
            expect(signIn.forgetAddress == [legacyFinished] && !signIn.retire.contains(legacyFinished),
                   "a finished download nobody can name stays and forgets only its address (first owner: \(first))")
        }
        expect(!DownloadAccountBoundary.mayTransfer(keptUnknown, under: .account("account-b"))
                && !DownloadAccountBoundary.mayTransfer(keptUnknown, under: nil),
               "a download nobody can name never runs for an account, nor while the owner is unread")

        // The first owner this process learns: only the owner the launch read from the saved session.
        let accountA = DownloadAccountBoundary.Owner.account("account-a")
        let accountB = DownloadAccountBoundary.Owner.account("account-b")
        expect(DownloadAccountBoundary.isFirstOwner(accountA, previous: nil, launchOwner: accountA)
                && DownloadAccountBoundary.isFirstOwner(.noAccount, previous: nil, launchOwner: .noAccount),
               "the launch owner applied first is the first owner")
        // A launch that could not read the saved session proves nothing about who queued a record that names
        // nobody, so no owner a later boundary names settles it: not the account that signs in first, whoever
        // that is, and not a sign-out.
        expect(![accountA, accountB, .signedOut, .noAccount].contains {
                   DownloadAccountBoundary.isFirstOwner($0, previous: nil, launchOwner: nil)
               },
               "after a launch that could not read the saved session, no owner a boundary names is the first owner")
        for owner in [accountA, accountB] {
            let unreadSignIn = DownloadAccountBoundary.plan(
                for: owner, items: legacy,
                firstOwner: DownloadAccountBoundary.isFirstOwner(owner, previous: nil, launchOwner: nil))
            expect(unreadSignIn.claim.isEmpty && unreadSignIn.keepUnknown.isEmpty && unreadSignIn.retire == legacyUnfinished
                    && unreadSignIn.disown == legacyUnfinished,
                   "an account signing in after a launch that could not read the saved session takes no unfinished download from before the update and ends them")
            expect(unreadSignIn.forgetAddress == [legacyFinished] && !unreadSignIn.retire.contains(legacyFinished),
                   "and keeps the finished one, which forgets only its address")
        }
        expect(!DownloadAccountBoundary.isFirstOwner(accountB, previous: nil, launchOwner: accountA)
                && !DownloadAccountBoundary.isFirstOwner(accountB, previous: nil, launchOwner: .noAccount),
               "an account replacing the launch owner before it was applied is not the first owner")
        expect(!DownloadAccountBoundary.isFirstOwner(accountA, previous: .signedOut, launchOwner: nil)
                && !DownloadAccountBoundary.isFirstOwner(accountA, previous: accountA, launchOwner: accountA),
               "once a boundary named an owner, no later one is the first")

        // 6. Who may start, resume or reconnect a transfer.
        let mine = Item(id: mineUnfinished, ownerAccountID: "account-a", isFinished: false, isActive: true, holdsAddress: true)
        let theirs = Item(id: theirsUnfinished, ownerAccountID: "account-b", isFinished: false, isActive: true, holdsAddress: true)
        let guest = Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, isActive: true, holdsAddress: true)
        let unknown = Item(id: legacyQueued, ownerAccountID: nil, isFinished: false, isActive: true, holdsAddress: true)
        expect(DownloadAccountBoundary.mayTransfer(mine, under: .account("account-a"))
                && !DownloadAccountBoundary.mayTransfer(theirs, under: .account("account-a")),
               "only the account that queued a transfer may run it while it owns the device")
        for owner in [DownloadAccountBoundary.Owner.signedOut, .noAccount] {
            expect(!DownloadAccountBoundary.mayTransfer(mine, under: owner) && DownloadAccountBoundary.mayTransfer(guest, under: owner),
                   "while nobody is signed in, no account's transfer runs and the signed-out device's own does")
        }
        expect(DownloadAccountBoundary.mayTransfer(guest, under: .account("account-a")),
               "the signed-out device's transfer runs for the account that takes it")
        expect(!DownloadAccountBoundary.mayTransfer(unknown, under: .account("account-a"))
                && !DownloadAccountBoundary.mayTransfer(unknown, under: .signedOut),
               "a transfer nobody can name never runs while the owner of the device is known")
        // A launch that could not read the saved session knows nothing about who owns the device: every
        // account's transfer waits for a boundary to name the owner, and only the signed-out device's own runs.
        let heldMine = Item(id: mineUnfinished, ownerAccountID: "account-a", isFinished: false, isHeld: true, holdsAddress: true)
        let heldGuest = Item(id: guestUnfinished, ownerAccountID: nil, queuedSignedOut: true, isFinished: false, isHeld: true, holdsAddress: true)
        expect(DownloadAccountBoundary.mayTransfer(guest, under: nil),
               "a launch that could not read who owns the device still runs what the signed-out device queued")
        expect(![mine, theirs, unknown, heldMine, heldGuest].contains { DownloadAccountBoundary.mayTransfer($0, under: nil) },
               "a launch that could not read who owns the device runs no account's transfer, no held one and none whose owner is unknown")
        // The owner the last boundary named and the owner whose credentials are bound now. An account binds its
        // credentials before the boundary for it applies, and a sign-out binds the signed-out device first, so
        // for a while they differ; nothing runs until they agree again.
        expect(DownloadAccountBoundary.isCredentialOwner(accountA, credentialAccountID: "account-a"),
               "an account's boundary is the credential owner while that account's credentials are bound")
        expect(!DownloadAccountBoundary.isCredentialOwner(accountA, credentialAccountID: "account-b")
                && !DownloadAccountBoundary.isCredentialOwner(accountA, credentialAccountID: nil),
               "it is not while another account's or the signed-out device's credentials are bound")
        let signedOutBoundaries: [DownloadAccountBoundary.Owner?] = [.signedOut, .noAccount, nil]
        expect(signedOutBoundaries.allSatisfy { DownloadAccountBoundary.isCredentialOwner($0, credentialAccountID: nil) },
               "a sign-out, a launch with no saved session and one that could not read it are the credential owner while the signed-out device's credentials are bound")
        expect(!signedOutBoundaries.contains { DownloadAccountBoundary.isCredentialOwner($0, credentialAccountID: "account-a") },
               "none of them is while an account's credentials are bound")
        // Whether a transfer may run now: the owner the last boundary named and the credentials bound now.
        let everyItem = [mine, theirs, guest, unknown, keptUnknown, heldMine, heldGuest]
        let everyOwner: [DownloadAccountBoundary.Owner?] = [.signedOut, .noAccount, accountA, .account("account-b"), nil]
        let everyCredential: [String?] = [nil, "account-a", "account-b"]
        expect(everyItem.allSatisfy { item in everyOwner.allSatisfy { owner in
                    everyCredential.filter { DownloadAccountBoundary.isCredentialOwner(owner, credentialAccountID: $0) }.allSatisfy {
                        DownloadAccountBoundary.mayTransfer(item, under: owner, credentialAccountID: $0)
                            == DownloadAccountBoundary.mayTransfer(item, under: owner)
                    }
               } },
               "while the owner the last boundary named is the credential owner, the owner alone decides")
        expect(DownloadAccountBoundary.mayTransfer(guest, under: accountA, credentialAccountID: nil),
               "a saved account whose credentials never bound leaves the signed-out device's credentials bound, and the signed-out device's own transfer runs on them")
        expect(![mine, theirs, unknown, keptUnknown, heldMine, heldGuest].contains {
                    DownloadAccountBoundary.mayTransfer($0, under: accountA, credentialAccountID: nil)
               },
               "no account's transfer, no held one and none whose owner is unknown runs then")
        expect(!everyItem.contains { item in
                    [DownloadAccountBoundary.Owner.signedOut, .noAccount, .account("account-b")].contains {
                        DownloadAccountBoundary.mayTransfer(item, under: $0, credentialAccountID: "account-a")
                    }
               },
               "nothing runs on an account's credentials before the boundary for that account, the signed-out device's own transfer included")

        // 7. A transfer the system finishes anyway: a background task that ended outside this process, or
        //    one that finished as a boundary stopped it.
        for owner in [DownloadAccountBoundary.Owner.signedOut, .noAccount] {
            expect(DownloadAccountBoundary.finish(heldMine, under: owner) == .hold
                    && DownloadAccountBoundary.finish(mine, under: owner) == .hold,
                   "while nobody is signed in, an account's transfer that finishes keeps nothing on the device and stays held for that account")
            expect(DownloadAccountBoundary.finish(guest, under: owner) == .complete
                    && DownloadAccountBoundary.finish(keptUnknown, under: owner) == .complete,
                   "while nobody is signed in, the signed-out device's own transfer completes")
            expect(DownloadAccountBoundary.finish(unknown, under: owner) == .retire,
                   "while nobody is signed in, a transfer nobody can name and nobody kept ends with its file")
        }
        expect(DownloadAccountBoundary.finish(mine, under: .account("account-a")) == .complete
                && DownloadAccountBoundary.finish(heldMine, under: .account("account-a")) == .complete
                && DownloadAccountBoundary.finish(guest, under: .account("account-a")) == .complete,
               "the account that owns the device keeps its own transfer and the one the signed-out device gave it")
        expect(DownloadAccountBoundary.finish(theirs, under: .account("account-a")) == .retire
                && DownloadAccountBoundary.finish(keptUnknown, under: .account("account-a")) == .retire,
               "another account's transfer, or one nobody can name, ends with its file")
        expect(DownloadAccountBoundary.finish(heldMine, under: nil) == .hold
                && DownloadAccountBoundary.finish(heldGuest, under: nil) == .hold,
               "a launch that could not read who owns the device keeps a held transfer held, with nothing kept")
        expect(DownloadAccountBoundary.finish(mine, under: nil) == .complete
                && DownloadAccountBoundary.finish(guest, under: nil) == .complete,
               "and completes an account's transfer, or the signed-out device's: its owner is most likely the one whose session it could not read")
        expect(DownloadAccountBoundary.finish(unknown, under: nil) == .pause
                && DownloadAccountBoundary.finish(keptUnknown, under: nil) == .pause,
               "but one nobody named keeps nothing and waits for the boundary that names the owner: that launch settles nothing")
        for owner in [DownloadAccountBoundary.Owner.signedOut, .noAccount, .account("account-a")] {
            let items = [mine, heldMine, guest, heldGuest, theirs, unknown, keptUnknown]
            expect(!items.contains { DownloadAccountBoundary.finish($0, under: owner) == .pause },
                   "a boundary that names an owner settles every transfer the system finishes")
        }

        // Nothing to do is nothing done.
        let settled = [
            Item(id: mineUnfinished, ownerAccountID: "account-a", isFinished: false, isActive: true, holdsAddress: true),
            Item(id: forgotten, ownerAccountID: "account-b", isFinished: true, holdsAddress: false),
        ]
        expect(DownloadAccountBoundary.plan(for: .account("account-a"), items: settled).isEmpty
                && DownloadAccountBoundary.plan(for: .noAccount, items: [], firstOwner: true).isEmpty
                && !signedOut.isEmpty,
               "an owner's own transfers and already forgotten addresses need no work")

        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        if failed != 0 { exit(1) }
    }
}
