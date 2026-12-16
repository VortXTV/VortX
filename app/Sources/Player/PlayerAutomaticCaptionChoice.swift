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
        guard enabled, currentViewer(target, core: core),
              let preferred = languages.first(where: { TrackSelector.matches(fallback.lang, $0) })
        else { return false }
        // Handling this request can mean leaving the viewer's current track alone. Never mount a
        // base-language fallback after rejecting its script, forced-only role or release label.
        let candidates = offers.count <= 128 ? offers : [fallback]
        guard let query = AutomaticCaptionChoice(preferred: preferred, labels: candidates.map { ($0.lang, $0.releaseName) },
                                                 rejected: preferences.rejectTerms, canonical: TrackSelector.canonical)
        else { return true }
        let safeFallback = candidates.firstIndex(of: fallback).flatMap(query.eligibleFallback)
        if candidates.count == 1 { return safeFallback == nil }
        Task { @MainActor in
            let index = await Task.detached(priority: .utility) { query.resolveIndex() }.value
            guard !Task.isCancelled, currentViewer(target, core: core), preferences == TrackPreferences.current else { return }
            if !enabled { completion(fallback) }
            else if let selected = index ?? safeFallback { completion(candidates[selected]) }
        }
        return true
    }
}
