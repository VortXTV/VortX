import Foundation

/// Playback material that only this device remembers: the stream each title last played, the prepared
/// next-episode pick and the pending external player handoffs. An entry can carry a resolved address, the
/// request headers its add-on requires and debrid identifiers, all obtained with one account's own keys.
///
/// The owner profile id is the same fixed value in every account (`UserProfile.ownerID`), so a per-profile
/// key alone does not keep two accounts on one device apart. This is the one purge for the whole class:
///  - `purge()` runs where the signed-out state is published and when another account adopts the device;
///  - `purge(profileID:)` runs when a profile is deleted, so its entries do not outlive it.
/// Switching profile inside one account, a relaunch that restores the saved session, a session renewal, a
/// sync retry and going to the background call neither: the stores stay keyed by profile there.
@MainActor
enum DevicePlaybackMemory {
    /// One saved value per profile: `<prefix><profile id>`, plus any suffixed copy kept under the same key.
    static let profileKeyPrefixes = [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix]
    /// Device-wide values of the same class: the pending external player handoffs.
    static let deviceKeys = [InfuseReturnPolicy.storeKey]

    /// The account boundary. Forgets the whole class for every profile that ever used this device: the next
    /// account reuses the owner profile id, and a profile that left the roster leaves its keys behind.
    static func purge(defaults: UserDefaults = .standard) {
        remove(from: defaults) { key in
            deviceKeys.contains(key) || profileKeyPrefixes.contains { key.hasPrefix($0) }
        }
    }

    /// A deleted profile. Forgets only that profile's entries. A pending handoff names the profile that
    /// started it, is only ever applied to that mounted profile and expires within a day, so it stays.
    static func purge(profileID: UUID, defaults: UserDefaults = .standard) {
        let owned = profileKeyPrefixes.map { $0 + profileID.uuidString }
        remove(from: defaults) { key in owned.contains { key.hasPrefix($0) } }
    }

    /// An account adopting this device. Only the same account signing in again while it is still signed in
    /// keeps the memory. Every other adoption purges it, including the first one on a signed-out device:
    /// whatever is left there was not prepared by the adopting account.
    @discardableResult
    static func purgeForAdoption(
        signedInAccountID: String?,
        adoptingAccountID: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard signedInAccountID != adoptingAccountID else { return false }
        purge(defaults: defaults)
        return true
    }

    private static func remove(from defaults: UserDefaults, where isOwned: (String) -> Bool) {
        for key in defaults.dictionaryRepresentation().keys where isOwned(key) {
            defaults.removeObject(forKey: key)
        }
        // The last stream store keeps a per-profile view in memory and writes the whole value back through
        // it, so the view must go with the saved value or the next write would restore what was purged.
        LastStreamStore.invalidateCache()
    }
}
