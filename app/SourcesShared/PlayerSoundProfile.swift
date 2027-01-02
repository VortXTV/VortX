import Foundation

/// Keep the profile's saved preset and its automation independent, under the same
/// owner-checked prefix so profile deletion, account adoption and sign-out remove both.
@MainActor struct PlayerSoundProfile {
    private let viewer: PlaybackMutationTarget
    private let core: CoreBridge
    private let owner: CoreBridge.NativeNavigationTarget
    private let defaults: UserDefaults
    private let key: String
    private let original: Data?
    let preferences: PlayerSoundPreferences
    let canEdit: Bool

    init?(viewer: PlaybackMutationTarget, core: CoreBridge, defaults: UserDefaults = .standard) {
        guard let owner = core.captureNativeNavigationTarget(),
              let slot = SavedPlayerAudioPreset.slot(viewer: viewer, core: core, defaults: defaults) else { return nil }
        self.core = core
        self.viewer = viewer
        self.owner = owner
        self.defaults = defaults
        key = slot + ".sound.v1"
        original = defaults.data(forKey: key)
        preferences = PlayerSoundPreferences.read(original)
        canEdit = ProfileStore.shared.active?.isKids == false
    }

    /// The same owner-checked device namespace also contains per-output settings.
    var outputDelaySlot: String? { canEdit && current ? key : nil }

    var current: Bool {
        guard canEdit == (ProfileStore.shared.active?.isKids == false), core.nativeNavigationTargetIsCurrent(owner),
              let slot = SavedPlayerAudioPreset.slot(viewer: viewer, core: core, defaults: defaults)
        else { return false }
        return key == slot + ".sound.v1" && defaults.data(forKey: key) == original
    }

    /// A preview may finish resolving after the player or viewer changed.
    func previewVolume(_ requested: Double) -> Double? {
        guard current else { return nil }
        let level = preferences.volume(requested)
        return level > 0 ? level : nil
    }

    func save(_ next: PlayerSoundPreferences) -> Bool {
        guard canEdit, ProfileStore.shared.active?.isKids == false, current,
              let data = try? JSONEncoder().encode(next), PlayerSoundPreferences.read(data) == next else { return false }
        defaults.set(data, forKey: key)
        return defaults.data(forKey: key) == data
    }
}

struct PlayerSoundOpening {
    var preferences = PlayerSoundPreferences()
    var level = 100.0
    var muted = false
    var allowsReceiverRequests = false

    init() {}

    @MainActor init(viewer: PlaybackMutationTarget, core: CoreBridge, level: Double, muted: Bool,
                    privateSession: Bool, defaults: UserDefaults = .standard) {
        if let profile = PlayerSoundProfile(viewer: viewer, core: core, defaults: defaults) {
            if privateSession || !profile.canEdit {
                preferences.ceiling = min(100, profile.preferences.ceiling)
            } else {
                preferences = profile.preferences
                allowsReceiverRequests = true
            }
        }
        self.level = preferences.volume(level)
        self.muted = muted
    }
}
