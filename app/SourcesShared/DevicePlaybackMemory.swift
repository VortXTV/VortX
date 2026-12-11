import Foundation

/// Playback material that only this device remembers: the stream each title last played, the prepared
/// next-episode pick and the pending external player handoffs. An entry can carry a resolved address, the
/// request headers its add-on requires and debrid identifiers, all obtained with one account's own keys.
///
/// The owner profile id is the same fixed value in every account (`UserProfile.ownerID`), so a per-profile
/// key alone does not keep two accounts on one device apart. This is the one purge for the whole class:
///  - `purgeForSignOut()` runs where the signed-out state is published;
///  - `purgeForAdoption` runs in the step that saves an adopting account's session, ahead of that save;
///  - `reconcile` runs once at launch, against the saved session;
///  - `purge(profileID:)` runs when a profile is deleted, so its entries do not outlive it.
/// Switching profile inside one account, a session renewal, a sync retry and going to the background call
/// none of them: the stores stay keyed by profile there.
///
/// The memory records the owner it belongs to (`ownerKey`): the account whose session is saved, or the
/// signed-out device. Each boundary writes that record only after the owner it names is durable, and a
/// launch compares it with the saved session, so a sign-out or an adoption that is cut short between its
/// saved step and its published step is settled at the next launch, while what a signed-out device
/// remembers stays its own.
@MainActor
enum DevicePlaybackMemory {
    /// One saved value per profile: `<prefix><profile id>`, plus any suffixed copy kept under the same key.
    static let profileKeyPrefixes = [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix]
    /// Device-wide values of the same class: the pending external player handoffs, and the usenet releases
    /// this device remembers as missing everywhere or played.
    static let deviceKeys = [InfuseReturnPolicy.storeKey, UsenetReleaseMemory.storeKey]
    /// Who the memory belongs to: an account id, or `signedOutOwner`. Absent means nothing proves who wrote it.
    static let ownerKey = "vortx.devicePlaybackMemory.owner"
    /// The owner recorded while no account is signed in. Account ids are UUIDs, so it never names one.
    static let signedOutOwner = "signed-out-device"

    /// The account boundary. Forgets the whole class for every profile that ever used this device: the next
    /// account reuses the owner profile id, and a profile that left the roster leaves its keys behind. The
    /// owner record goes with it.
    static func purge(defaults: UserDefaults = .standard) {
        remove(from: defaults) { key in
            key == ownerKey || deviceKeys.contains(key) || profileKeyPrefixes.contains { key.hasPrefix($0) }
        }
    }

    /// The published sign-out. The account's memory goes, and the device is recorded as signed out, so
    /// what it remembers from then on is its own and survives a launch with no saved session.
    static func purgeForSignOut(defaults: UserDefaults = .standard) {
        purge(defaults: defaults)
        claim(accountID: nil, defaults: defaults)
    }

    /// A deleted profile. Forgets only that profile's entries. A pending handoff names the profile that
    /// started it, is only ever applied to that mounted profile and expires within a day, so it stays.
    static func purge(profileID: UUID, defaults: UserDefaults = .standard) {
        let owned = profileKeyPrefixes.map { $0 + profileID.uuidString }
        remove(from: defaults) { key in owned.contains { key.hasPrefix($0) } }
    }

    /// An account about to be saved as this device's session. Only the account the memory already belongs
    /// to keeps it. Every other adoption purges it, including the first one on a signed-out device and one
    /// that finds no owner record: whatever is left there was not prepared by the adopting account.
    @discardableResult
    static func purgeForAdoption(adoptingAccountID: String, defaults: UserDefaults = .standard) -> Bool {
        guard defaults.string(forKey: ownerKey) != adoptingAccountID else { return false }
        purge(defaults: defaults)
        return true
    }

    /// Records who the memory belongs to: an account, once its session is saved, or nil for a device whose
    /// saved session is gone.
    static func claim(accountID: String?, defaults: UserDefaults = .standard) {
        let owner = accountID ?? signedOutOwner
        guard defaults.string(forKey: ownerKey) != owner else { return }
        defaults.set(owner, forKey: ownerKey)
    }

    /// Launch. `savedAccountID` is the account of the saved session, nil when it is confirmed that none is
    /// saved. The memory stays only when it is recorded as that owner's (the account, or the signed-out
    /// device); anything else is forgotten and the device is recorded as that owner's. An unreadable saved
    /// session proves nothing about the owner, so the caller does not reconcile on it.
    @discardableResult
    static func reconcile(savedAccountID: String?, defaults: UserDefaults = .standard) -> Bool {
        guard defaults.string(forKey: ownerKey) != (savedAccountID ?? signedOutOwner) else { return false }
        purge(defaults: defaults)
        claim(accountID: savedAccountID, defaults: defaults)
        return true
    }

    private static func remove(from defaults: UserDefaults, where isOwned: (String) -> Bool) {
        for key in defaults.dictionaryRepresentation().keys where isOwned(key) {
            defaults.removeObject(forKey: key)
        }
        // The last stream store keeps a per-profile view in memory and writes the whole value back through
        // it, so the view must go with the saved value or the next write would restore what was purged.
        LastStreamStore.invalidateCache()
        // The release memory writes its whole value back the same way, from its own save queue. Forgetting
        // through it orders that save after any it already queued, so an older save cannot put back what this
        // removed. The local engine's device-wide book of releases goes too, asked off the main thread.
        if defaults === UserDefaults.standard, isOwned(UsenetReleaseMemory.storeKey) {
            UsenetReleaseMemory.shared.forgetAtAccountBoundary()
        }
    }
}
