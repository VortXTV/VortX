import Foundation

/// A queued operation inherits the already admitted native installation. Capturing a replacement
/// inside an actor or after an ID lookup would allow a different viewer to receive the old action.
struct TrackerViewer: Equatable, Sendable {
    let target: PlaybackMutationTarget
    let profileID: UUID
    private let permission: TrackerPermission?
    @TaskLocal static var origin: TrackerViewer?
    @TaskLocal static var removal: TrackerCheckInReceipt?

    @MainActor static func capture(_ key: String? = nil) -> Self? {
        let store = ProfileStore.shared
        guard !store.needsPicker, store.pickerPresentation().pinChallenge == nil,
              let profile = store.active, profile.usesEngineHistory, !profile.isKids else { return nil }
        let target = PlaybackMutationTarget.capture(core: .shared)
        guard case .native(let binding?) = target, binding.profileID == profile.id,
              store.nativePreferenceProjectionMatches(target) else { return nil }
        return Self(target: target, profileID: profile.id, permission: key.map(TrackerPermission.init))
    }

    func scoped(to key: String) -> Self {
        Self(target: target, profileID: profileID, permission: TrackerPermission(key))
    }

    @MainActor func isCurrent() -> Bool { !Task.isCancelled && Self.capture(permission?.key) == self }

    /// Only a saved watch with its original profile and the same provider session can resume after relaunch.
    @MainActor static func traktWrite(path: String, method: String = "POST") throws -> Self? {
        if path == "/sync/ratings" || path == "/sync/ratings/remove" ||
            path == "/sync/watchlist" || path == "/sync/watchlist/remove" {
            let key = path.hasPrefix("/sync/ratings") ? ExternalSyncToggle.traktRatings : ExternalSyncToggle.traktWatchlist
            guard TraktAuth.isConfigured, let viewer = capture(key), !Task.isCancelled, origin == viewer,
                  ExternalSyncToggle.isOn(key) else { throw TraktAuthError.sessionChanged }
            return viewer
        }
        let checkIn = path == "/checkin"
        guard checkIn || path.hasPrefix("/scrobble/") else { return nil }
        if checkIn && method == "DELETE" && removal?.valid() != true {
            throw TraktAuthError.sessionChanged
        }
        let key = checkIn ? ExternalSyncToggle.traktCheckin : ExternalSyncToggle.traktScrobble
        guard TraktAuth.isConfigured, let viewer = capture(key), !Task.isCancelled,
              checkIn ? ExternalSyncToggle.isOn(ExternalSyncToggle.traktCheckin, default: false)
                      : ExternalSyncToggle.isOn(ExternalSyncToggle.traktScrobble)
        else { throw TraktAuthError.sessionChanged }
        if let retry = TraktPlaybackRetry.profileID {
            guard path == "/scrobble/stop", retry == viewer.profileID, origin == nil || origin == viewer
            else { throw TraktAuthError.sessionChanged }
        } else if origin != viewer {
            throw TraktAuthError.sessionChanged
        }
        return viewer
    }
}
