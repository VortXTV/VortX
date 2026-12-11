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
/// and ended nothing at any boundary: the one before this update, or an older one installed over it. Only
/// the owner a launch read from the saved session settles such a record, at the first boundary of this
/// process. An account keeps it, which is all that build ever did with it. A device with no saved session
/// cannot say who queued it: an account may have signed out on that build, which held nothing. It keeps it
/// marked as owned by nobody known, runs it while nobody is signed in, and no account ever takes it: the first
/// account boundary ends it. A launch that could not read the saved session settles nothing and proves nothing
/// about who queued it, so an account signing in after it takes none, the same account included: like one
/// owned by nobody known, it ends at that boundary, and a finished one only forgets its address. Any later
/// boundary that finds a record with neither mark ends it while it is unfinished. Before it ends any, it records
/// each as owned by nobody known with no address, in one write, and so does the step before an adopting
/// account's session is saved: a process that stops part way, or between that save and the boundary, leaves
/// the next launch nothing it could give the account it reads.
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
        /// A build that recorded no owners left it and a launch with no saved session kept it: nobody knows
        /// who queued it. It runs only while nobody is signed in, and no account ever takes it.
        let ownerUnknown: Bool
        let isFinished: Bool
        /// True while the transfer runs or waits in the queue to run.
        let isActive: Bool
        /// True when a boundary held the transfer for its account while that account was away.
        let isHeld: Bool
        /// True while the record still holds a resolved address or request headers.
        let holdsAddress: Bool

        init(id: UUID, ownerAccountID: String?, queuedSignedOut: Bool = false, ownerUnknown: Bool = false,
             isFinished: Bool, isActive: Bool = false, isHeld: Bool = false, holdsAddress: Bool) {
            self.id = id
            self.ownerAccountID = ownerAccountID
            self.queuedSignedOut = queuedSignedOut
            self.ownerUnknown = ownerUnknown
            self.isFinished = isFinished
            self.isActive = isActive
            self.isHeld = isHeld
            self.holdsAddress = holdsAddress
        }
    }

    struct Plan: Equatable {
        /// Unfinished transfers to cancel and remove: another account queued them, or nobody can say who did
        /// and an account now owns the device.
        var retire: [UUID] = []
        /// Running or waiting transfers whose account is away: stopped and kept for that account.
        var hold: [UUID] = []
        /// Transfers held for the account that owns the device again: they start again.
        var resumeHeld: [UUID] = []
        /// Finished downloads whose address and headers are forgotten. The files stay.
        var forgetAddress: [UUID] = []
        /// Unfinished transfers the account that owns the device takes: the ones the signed-out device
        /// queued, and for the account a launch read from the saved session the ones a build that recorded no
        /// owners left.
        var claim: [UUID] = []
        /// For a first owner that is a launch with no saved session, unfinished transfers a build that
        /// recorded no owners left: they are kept as owned by nobody known.
        var keepUnknown: [UUID] = []
        /// Of `retire`, the unfinished transfers a build that recorded no owners left. Before anything else they
        /// are recorded as owned by nobody known and forget their address and headers, so a boundary that stops
        /// part way leaves nothing a later launch could give an account: it ends them instead.
        var disown: [UUID] = []

        var isEmpty: Bool {
            retire.isEmpty && hold.isEmpty && resumeHeld.isEmpty && forgetAddress.isEmpty
                && claim.isEmpty && keepUnknown.isEmpty && disown.isEmpty
        }
    }

    /// - Parameter firstOwner: this boundary is the first of this process and names the owner the launch read
    ///   from the saved session. Never after a launch that could not read it.
    static func plan(for owner: Owner, items: [Item], firstOwner: Bool = false) -> Plan {
        var plan = Plan()
        for item in items {
            if item.isFinished {
                if item.holdsAddress { plan.forgetAddress.append(item.id) }
                continue
            }
            guard let queuedBy = item.ownerAccountID else {
                if item.ownerUnknown {
                    // Nobody knows who queued it, so no account takes it: an account owning the device ends it.
                    if case .account = owner { plan.retire.append(item.id) }
                    continue
                }
                if item.queuedSignedOut {
                    // Queued on the signed-out device: the account that now owns the device takes it.
                    if case .account = owner { plan.claim.append(item.id) }
                    continue
                }
                // Written by a build that recorded no owners.
                switch owner {
                case .account where firstOwner: plan.claim.append(item.id)
                case .noAccount where firstOwner: plan.keepUnknown.append(item.id)
                case .signedOut, .noAccount, .account:
                    plan.disown.append(item.id)
                    plan.retire.append(item.id)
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
        guard let queuedBy = item.ownerAccountID else {
            // One nobody can name runs only while nobody is signed in.
            if item.ownerUnknown { return owner == .signedOut || owner == .noAccount }
            return item.queuedSignedOut
        }
        guard case .account(let account) = owner else { return false }
        return queuedBy == account
    }

    /// Whether `owner`, the owner the last boundary named, is the owner whose credentials are bound now.
    /// `credentialAccountID` is that account's id, nil for the signed-out device. An account binds its
    /// credentials before the boundary for it applies, and a sign-out binds the signed-out device first, so
    /// for a while the two differ, also for good when an adoption stops in between. Nothing starts, resumes
    /// or reconnects then, for either owner: everything waits as it is until a boundary names the credential
    /// owner. A sign-out, a launch with no saved session and one that could not read it are the signed-out
    /// device's.
    static func isCredentialOwner(_ owner: Owner?, credentialAccountID: String?) -> Bool {
        guard case .account(let account)? = owner else { return credentialAccountID == nil }
        return credentialAccountID == account
    }

    /// Whether a transfer may start, resume or reconnect now, with `owner` the owner the last boundary named
    /// and `credentialAccountID` the account whose credentials are bound, nil for the signed-out device. While
    /// the two agree, the owner alone decides. While they differ, only the signed-out device's own transfer
    /// runs, and only on its own credentials: a saved account whose credentials never bind at launch leaves
    /// the device on them for good, and nothing it queues then belongs to any account.
    static func mayTransfer(_ item: Item, under owner: Owner?, credentialAccountID: String?) -> Bool {
        guard mayTransfer(item, under: owner) else { return false }
        if isCredentialOwner(owner, credentialAccountID: credentialAccountID) { return true }
        return credentialAccountID == nil && item.ownerAccountID == nil && item.queuedSignedOut && !item.isHeld
    }

    /// What a transfer the system finished anyway becomes: a background task that ended outside this process,
    /// or one that finished as a boundary stopped it.
    enum Finish: Equatable, Sendable {
        /// The owner of the device may keep it: it completes with its file.
        case complete
        /// Its account is away: no bytes are kept on the device, and it stays held for that account, which
        /// starts it again when it signs in.
        case hold
        /// Nobody here may keep it: it ends, file included.
        case retire
        /// Nobody named it and no boundary has named the owner yet: no bytes are kept, and it waits, paused,
        /// for the boundary that does, which settles it.
        case pause
    }

    /// A launch that could not read the saved session proves nothing about who owns the device: a held
    /// transfer stays held, and an account's transfer, or the signed-out device's, completes, since its owner
    /// is most likely the one whose session could not be read. That launch settles nothing about one nobody
    /// named, so it keeps no bytes and waits. Otherwise a transfer the owner may run completes; an account's
    /// transfer while nobody is signed in is held for it, and anything else ends.
    static func finish(_ item: Item, under owner: Owner?) -> Finish {
        guard let owner else {
            if item.isHeld { return .hold }
            return item.ownerAccountID == nil && !item.queuedSignedOut ? .pause : .complete
        }
        if mayTransfer(item, under: owner) { return .complete }
        switch owner {
        case .signedOut, .noAccount: return item.ownerAccountID == nil ? .retire : .hold
        case .account: return .retire
        }
    }

    /// Whether this boundary names the first owner this process learns, the one that settles what a build
    /// that recorded no owners left. `launchOwner` is the owner the saved session named at launch, nil when
    /// the launch could not read it; `previous` is the owner the last boundary named, nil before any. Only the
    /// first boundary naming the owner the launch read is first. An unread launch proves nothing about who
    /// queued those records, so no boundary after it is first, and one that replaces the launch owner before
    /// it was applied is first only when it names that same owner.
    static func isFirstOwner(_ owner: Owner, previous: Owner?, launchOwner: Owner?) -> Bool {
        guard previous == nil, let launchOwner else { return false }
        return launchOwner == owner
    }
}
