import Foundation

/// What an account boundary does to the downloads on this device.
///
/// A transfer that has not finished still holds the address it was resolved to and the request headers its
/// add-on requires, both obtained with one account's own keys, and resuming it requests that address
/// again. So an unfinished transfer lives only while the account that queued it owns the device. A
/// finished download is a file the viewer chose to keep: it stays where it is and only loses the address
/// and headers, which nothing reads once the file is complete.
///
/// A record names the account that queued it, or is marked as queued on the signed-out device. A record
/// with neither was written before owners were recorded, so nobody knows who queued it: it may be any
/// account's, and every boundary ends it while it is unfinished.
enum DownloadAccountBoundary {
    /// Who owns the device at the boundary.
    enum Owner: Equatable {
        /// An account's sign-out was just published. Every transfer still unfinished ran under it.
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
        /// True while the record still holds a resolved address or request headers.
        let holdsAddress: Bool

        init(id: UUID, ownerAccountID: String?, queuedSignedOut: Bool = false, isFinished: Bool, holdsAddress: Bool) {
            self.id = id
            self.ownerAccountID = ownerAccountID
            self.queuedSignedOut = queuedSignedOut
            self.isFinished = isFinished
            self.holdsAddress = holdsAddress
        }
    }

    struct Plan: Equatable {
        /// Unfinished transfers to cancel and remove.
        var retire: [UUID] = []
        /// Finished downloads whose address and headers are forgotten. The files stay.
        var forgetAddress: [UUID] = []
        /// Unfinished transfers the signed-out device queued, taken by the account that owns the device.
        var claim: [UUID] = []

        var isEmpty: Bool { retire.isEmpty && forgetAddress.isEmpty && claim.isEmpty }
    }

    static func plan(for owner: Owner, items: [Item]) -> Plan {
        var plan = Plan()
        for item in items {
            if item.isFinished {
                if item.holdsAddress { plan.forgetAddress.append(item.id) }
                continue
            }
            guard item.ownerAccountID != nil || item.queuedSignedOut else {
                // Written before owners were recorded: it may be any account's, so nobody takes it.
                plan.retire.append(item.id)
                continue
            }
            switch owner {
            case .signedOut:
                plan.retire.append(item.id)
            case .noAccount:
                // What the signed-out device queued itself stays with the device.
                if item.ownerAccountID != nil { plan.retire.append(item.id) }
            case .account(let account):
                guard let queuedBy = item.ownerAccountID else {
                    // Queued on the signed-out device: the account that now owns the device takes it.
                    plan.claim.append(item.id)
                    continue
                }
                if queuedBy != account { plan.retire.append(item.id) }
            }
        }
        return plan
    }
}
