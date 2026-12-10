import Foundation

/// What an account boundary does to the downloads on this device.
///
/// A transfer that has not finished still holds the address it was resolved to and the request headers its
/// add-on requires, both obtained with one account's own keys, and resuming it requests that address
/// again. So an unfinished transfer runs only while the account that queued it owns the device. When that
/// account signs out, what it had running or waiting is held: stopped like a pause and kept, address and
/// partial bytes included, and the same account signing in again carries on where it stopped. Nothing
/// starts, resumes or reconnects it meanwhile, and another account taking the device ends it. A finished
/// download is a file the viewer chose to keep: it stays where it is and only loses the address and
/// headers, which nothing reads once the file is complete.
///
/// A record names the account that queued it, or is marked as queued on the signed-out device. This build
/// stores no record without one, so a record with neither was written by a build that recorded no owners
/// and ended nothing at any boundary: the one before this update, or an older one installed over it. A
/// launch that reads who owns the device keeps such a record for that owner, which is all that build ever
/// did with it. Any other boundary cannot tell whose it is, so it ends it while it is unfinished.
enum DownloadAccountBoundary {
    /// Who owns the device at the boundary.
    enum Owner: Equatable {
        /// An account's sign-out was just published.
        case signedOut
        /// A launch with no saved session.
        case noAccount
        /// The account of the saved session at launch, or the account adopting the device.
        case account(String)
    }

    struct Item: Equatable {
        let id: UUID
        /// The account that queued the download. Nil when none was signed in, and for an older index.
        let ownerAccountID: String?
        /// The download was queued while no account was signed in. Without this mark or an owner, nobody
        /// knows who queued it.
        let queuedSignedOut: Bool
        let isFinished: Bool
        /// True while the transfer runs or waits in the queue to run.
        let isActive: Bool
        /// True when a boundary held the transfer for its account while that account was away.
        let isHeld: Bool
        /// True while the record still holds a resolved address or request headers.
        let holdsAddress: Bool

        init(id: UUID, ownerAccountID: String?, queuedSignedOut: Bool = false, isFinished: Bool,
             isActive: Bool = false, isHeld: Bool = false, holdsAddress: Bool) {
            self.id = id
            self.ownerAccountID = ownerAccountID
            self.queuedSignedOut = queuedSignedOut
            self.isFinished = isFinished
            self.isActive = isActive
            self.isHeld = isHeld
            self.holdsAddress = holdsAddress
        }
    }

    struct Plan: Equatable {
        /// Unfinished transfers to cancel and remove: another account queued them, or nobody can say who did.
        var retire: [UUID] = []
        /// Running or waiting transfers whose account is away: stopped and kept for that account.
        var hold: [UUID] = []
        /// Transfers held for the account that owns the device again: they start again.
        var resumeHeld: [UUID] = []
        /// Finished downloads whose address and headers are forgotten. The files stay.
        var forgetAddress: [UUID] = []
        /// Unfinished transfers the account that owns the device takes: the ones the signed-out device
        /// queued, and at launch the ones a build that recorded no owners left.
        var claim: [UUID] = []
        /// At a launch with no saved session, unfinished transfers a build that recorded no owners left:
        /// they stay the signed-out device's.
        var keepForDevice: [UUID] = []

        var isEmpty: Bool {
            retire.isEmpty && hold.isEmpty && resumeHeld.isEmpty && forgetAddress.isEmpty
                && claim.isEmpty && keepForDevice.isEmpty
        }
    }

    /// - Parameter atLaunch: the owner was read from the saved session as this process launched.
    static func plan(for owner: Owner, items: [Item], atLaunch: Bool = false) -> Plan {
        var plan = Plan()
        for item in items {
            if item.isFinished {
                if item.holdsAddress { plan.forgetAddress.append(item.id) }
                continue
            }
            guard let queuedBy = item.ownerAccountID else {
                if item.queuedSignedOut {
                    // Queued on the signed-out device: the account that now owns the device takes it.
                    if case .account = owner { plan.claim.append(item.id) }
                    continue
                }
                // Written by a build that recorded no owners.
                switch owner {
                case .account where atLaunch: plan.claim.append(item.id)
                case .noAccount where atLaunch: plan.keepForDevice.append(item.id)
                case .signedOut, .noAccount, .account: plan.retire.append(item.id)
                }
                continue
            }
            switch owner {
            case .signedOut, .noAccount:
                // Its account is away: what runs or waits stops and waits for that account.
                if item.isActive { plan.hold.append(item.id) }
            case .account(let account):
                if queuedBy != account {
                    plan.retire.append(item.id)
                } else if item.isHeld {
                    plan.resumeHeld.append(item.id)
                }
            }
        }
        return plan
    }

    /// Whether a transfer may start, resume or reconnect while `owner` owns the device. Nil when the launch
    /// could not read the saved session: that proves nothing about who owns the device, so every account's
    /// transfer, every held one and every one whose owner is unknown waits until a boundary names the owner.
    /// Only what the signed-out device queued itself runs meanwhile.
    static func mayTransfer(_ item: Item, under owner: Owner?) -> Bool {
        guard let owner else { return item.ownerAccountID == nil && item.queuedSignedOut && !item.isHeld }
        guard let queuedBy = item.ownerAccountID else { return item.queuedSignedOut }
        guard case .account(let account) = owner else { return false }
        return queuedBy == account
    }
}
