import Foundation

@MainActor
enum PlayerAutomaticCaptionChoice {
    static func currentViewer(_ target: PlaybackMutationTarget, core: CoreBridge) -> Bool {
        guard case .native(let binding?) = target, target.stillOwnsCurrentContext(core: core),
              !ProfileStore.shared.needsPicker, ProfileStore.shared.pickerPresentation().pinChallenge == nil,
              let profile = ProfileStore.shared.active, !profile.isKids, !ProfileStore.activeIsKids(),
              binding.profileID == profile.id else { return false }
        return true
    }

    static var enabled: Bool {
        RemoteConfig.snapshot.isFeatureOn(AutomaticCaptionChoice.feature, default: false)
    }

    static func begin(offers: [AddonSubtitle], fallback: AddonSubtitle, languages: [String],
                      preferences: TrackPreferences, target: PlaybackMutationTarget, core: CoreBridge,
                      completion: @escaping @MainActor (AddonSubtitle) -> Void) -> Bool {
        guard enabled, (2...128).contains(offers.count), currentViewer(target, core: core),
              let preferred = languages.first(where: { TrackSelector.matches(fallback.lang, $0) }),
              let query = AutomaticCaptionChoice(preferred: preferred, labels: offers.map { ($0.lang, $0.releaseName) },
                                                 rejected: preferences.rejectTerms, canonical: TrackSelector.canonical)
        else { return false }
        Task { @MainActor in
            let index = await Task.detached(priority: .utility) { query.resolveIndex() }.value
            guard !Task.isCancelled, currentViewer(target, core: core), preferences == TrackPreferences.current else { return }
            completion(enabled ? index.map { offers[$0] } ?? fallback : fallback)
        }
        return true
    }
}
