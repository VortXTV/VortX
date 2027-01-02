import Foundation

/// One explicit sound choice per profile. During account adoption the device
/// stamp can be missing or unclaimed, so even a matching profile UUID must wait.
@MainActor enum DeviceAudioPresetSlot {
    static let audioPresetPrefix = "vortx.audio.savedPreset."

    static func key(profile: UUID, account: UUID?, defaults: UserDefaults) -> String? {
        let owner = account?.uuidString.lowercased() ?? DevicePlaybackMemory.signedOutOwner
        guard defaults.string(forKey: DevicePlaybackMemory.ownerKey) == owner else { return nil }
        return audioPresetPrefix + profile.uuidString
    }
}

/// An opaque device cache generation survives profile changes. The seek-previews
/// family is excluded from sync and purged on sign-out or account replacement.
@MainActor enum DevicePreviewSlot {
    static let generationKey = "vortx.local.seekPreviews.v1.cacheGeneration"

    static func namespace(for account: UUID, unrestricted: Bool, defaults: UserDefaults) -> String? {
        let owner = account.uuidString.lowercased()
        guard unrestricted, defaults.string(forKey: DevicePlaybackMemory.ownerKey) == owner else { return nil }
        let generation: UUID
        if let raw = defaults.string(forKey: generationKey), let existing = UUID(uuidString: raw) {
            generation = existing
        } else {
            generation = UUID()
            defaults.set(generation.uuidString, forKey: generationKey)
        }
        return "account." + owner + "/" + generation.uuidString
    }
}

/// Caption looks predate the profile-first key layout. Font files are private, replaceable
/// cache entries. Command-line fixtures have no application container and use a supplied test root.
enum CaptionLookStorage {
    static let prefix = "stremiox.profile.subtitleLooks.v1."
    static var root: URL? {
        guard Bundle.main.bundleURL.pathExtension == "app", let id = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("CaptionFonts", isDirectory: true)
    }

    static func removeFonts(profileID: UUID? = nil, root: URL? = root) {
        guard let root else { return }
        let directory = profileID.map { root.appendingPathComponent($0.uuidString, isDirectory: true) } ?? root
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Playback material that only this device remembers: the stream each title last played, the prepared
/// next-episode pick, the subtitle timings a viewer set by hand, the subtitle on and off choice per series, the
/// source list chips Remember filters keeps, the Live TV favourites, recent channels and reminders, the pending
/// external player handoffs, the usenet releases found missing or played, and the tracks a player verified
/// inside each file it opened. An entry can
/// carry a resolved address, the request headers its add-on requires and debrid identifiers, all obtained with
/// one account's own keys; the Live TV memory names the channels and programmes one account's viewers chose.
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
/// remembers stays its own. A purge records the memory as nobody's (`unclaimedOwner`) before it forgets
/// anything and never removes that record, so a missing record only ever means a build that recorded no
/// owner wrote the memory, also after a purge that stopped part way. That build kept it for whoever's
/// session was saved, so the first launch after the update claims it for the saved session as it is.
@MainActor
enum DevicePlaybackMemory {
    /// One saved value per profile: `<prefix><profile id>`, plus any suffixed copy kept under the same key.
    static let profileKeyPrefixes = [
        LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix, SubtitleTimingContract.MEMORY_KEY_PREFIX,
        SeriesSubtitleMemory.keyPrefix, SourceQuickFilterMemoryKeys.savedPrefix, DeviceAudioPresetSlot.audioPresetPrefix,
        "vortx.streams.shortlist.v1.",
        "vortx.streams.sourceLimits.patternSync.", "vortx.preferAddonSDH.", "vortx.local.trackOptions.v1.",
        "vortx.local.movieWatchCounts.v1.", "vortx.local.cinemaIntro.v1.", "vortx.local.sceneCare.v1.", "vortx.local.readingGlossary.v1.",
        "vortx.autoSkipIntro.", "vortx.autoSkipRecap.", "vortx.wholeEpisodes.",
        "vortx.local.episodeEnd.v1.",
        "vortx.local.episodeLinks.v1.",
        "vortx.local.videoShelf.v1.",
        "vortx.local.hiddenRecommendations.v1.", "vortx.local.contentAdvisories.v1.", "vortx.local.discoverDraws.v1.",
        "vortx.local.postPlay.v1.", "vortx.local.seekPreviews.v1.",
        "vortx.local.rewindCaptions.v1.",
        "vortx.local.downloadTrips.v1.", "vortx.local.detailPresentation.v1.",
    ] + LiveTVPreferences.profileKeyPrefixes
    /// Device-wide values of the same class: the pending external player handoffs, the usenet releases this
    /// device remembers as missing everywhere or played, its verified track facts and local playback undo.
    static let deviceKeys = [InfuseReturnPolicy.storeKey, UsenetReleaseMemory.storeKey, VerifiedTrackFactsStore.storeKey,
                             "vortx.playbackCheck.undo.v1"]
    /// Who the memory belongs to: an account id, `signedOutOwner` or `unclaimedOwner`. Absent means a build
    /// that recorded no owner wrote it.
    static let ownerKey = "vortx.devicePlaybackMemory.owner"
    /// The owner recorded while no account is signed in. Account ids are UUIDs, so it never names one.
    static let signedOutOwner = "signed-out-device"
    /// The owner a purge records: the memory is nobody's until a claim names its owner. Neither an account
    /// id nor `signedOutOwner`, so an absent record can only mean a build that recorded no owner wrote it.
    static let unclaimedOwner = "unclaimed"

    /// The account boundary. Forgets the whole class for every profile that ever used this device: the next
    /// account reuses the owner profile id, and a profile that left the roster leaves its keys behind. The
    /// memory is recorded as nobody's first, until a claim names its owner, and that record is never removed:
    /// a purge that stops part way, as a process that dies in it does, leaves memory the next launch forgets,
    /// never memory with no owner record, which it would take for memory from before the update and keep.
    static func purge(defaults: UserDefaults = .standard, recentPlayback: RecentPlayback = .shared) {
        defaults.set(unclaimedOwner, forKey: ownerKey)
        if defaults === UserDefaults.standard {
            recentPlayback.retire()
            LiveRecordingStorage.retire()
            CaptionLookStorage.removeFonts()
        }
        remove(from: defaults) { key in
            key.hasPrefix(CaptionLookStorage.prefix) || deviceKeys.contains(key) || profileKeyPrefixes.contains { key.hasPrefix($0) }
        }
    }

    /// The published sign-out. The account's memory goes, and the device is recorded as signed out, so
    /// what it remembers from then on is its own and survives a launch with no saved session.
    static func purgeForSignOut(defaults: UserDefaults = .standard) {
        purge(defaults: defaults)
        claim(accountID: nil, defaults: defaults)
    }

    /// Forget the deleted profile's entries and the anonymous summary, which cannot identify its profile.
    /// A pending handoff applies only to the profile that started it and expires within a day, so it stays.
    static func purge(profileID: UUID, defaults: UserDefaults = .standard) {
        if defaults === UserDefaults.standard {
            RecentPlayback.shared.retire()
            LiveRecordingStorage.retire(profileID: profileID)
            CaptionLookStorage.removeFonts(profileID: profileID)
        }
        let owned = profileKeyPrefixes.map { $0 + profileID.uuidString }
        remove(from: defaults) { key in
            (key.hasPrefix(CaptionLookStorage.prefix) && key.hasSuffix("." + profileID.uuidString)) ||
                owned.contains { key.hasPrefix($0) }
        }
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
    /// saved. The memory stays when it is recorded as that owner's (the account, or the signed-out device),
    /// or when it has no owner record at all: a build that recorded no owner wrote it and kept it for the
    /// saved session, so the first launch after the update claims it as it is. Anything else is forgotten
    /// and the device is recorded as that owner's. An unreadable saved session proves nothing about the
    /// owner, so the caller does not reconcile on it. Returns whether the memory was forgotten.
    @discardableResult
    static func reconcile(savedAccountID: String?, defaults: UserDefaults = .standard) -> Bool {
        if defaults === UserDefaults.standard {
            RecentPlayback.shared.removeExpired()
            LiveRecordingStorage.reconcile()
        }
        let recorded = defaults.string(forKey: ownerKey)
        guard recorded != (savedAccountID ?? signedOutOwner) else { return false }
        guard recorded != nil else {
            claim(accountID: savedAccountID, defaults: defaults)
            return false
        }
        purge(defaults: defaults)
        claim(accountID: savedAccountID, defaults: defaults)
        return true
    }

    private static func remove(from defaults: UserDefaults, where isOwned: (String) -> Bool) {
        for key in defaults.dictionaryRepresentation().keys where isOwned(key) {
            defaults.removeObject(forKey: key)
        }
        // The last stream store and the per-series subtitle memory keep a per-profile view in memory and write
        // the whole value back through it, so the view must go with the saved value or the next read would still
        // answer from it and the next write would restore what was purged.
        LastStreamStore.invalidateCache()
        PreparedEpisodePickStore.invalidateCache(where: isOwned)
        SeriesSubtitleMemory.invalidateCache()
        // The Live TV store publishes the active profile's lists to the Live screens and saves a whole list on each
        // change, so it reads them again: the next account's owner profile sees, and extends, only its own.
        LiveTVPreferences.shared.reload()
        // The release memory writes its whole value back the same way, from its own save queue. Forgetting
        // through it orders that save after any it already queued, so an older save cannot put back what this
        // removed. The local engine's device-wide book of releases goes too, asked off the main thread.
        if defaults === UserDefaults.standard, isOwned(UsenetReleaseMemory.storeKey) {
            UsenetReleaseMemory.shared.forgetAtAccountBoundary()
        }
        // The verified track facts keep an in-memory view and save the whole value from their own queue in the
        // same way: forgetting through the store drops the view and orders its save after any already queued.
        if defaults === UserDefaults.standard, isOwned(VerifiedTrackFactsStore.storeKey) {
            VerifiedTrackFactsStore.shared.forgetAll()
        }
    }
}
