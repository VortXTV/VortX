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
        #if canImport(VortxEngine)
        RemoteConfig.snapshot.isFeatureOn(AutomaticCaptionChoice.feature, default: true)
        #else
        false
        #endif
    }

    static func forcedInstallation(_ sub: AddonSubtitle, series: String?) -> String? {
        guard AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced) else { return nil }
        return AutomaticCaptionChoice.forcedInstallation(series: series, base: sub.installedBaseURL.absoluteString,
                                                        language: sub.lang, canonical: TrackSelector.canonical)
    }

    static func rememberedForced(in offers: [AddonSubtitle], installation: String, series: String?,
                                 rejected: [String]) -> AddonSubtitle? {
        guard (1...128).contains(offers.count), rejected.count <= 64 else { return nil }
        var match: AddonSubtitle?
        for offer in offers {
            let title = offer.releaseName ?? ""
            guard title.utf8.count <= 512, !rejected.contains(where: {
                !$0.isEmpty && title.localizedCaseInsensitiveContains($0)
            }), forcedInstallation(offer, series: series) == installation else { continue }
            guard match == nil else { return nil }
            match = offer
        }
        return match
    }

    static func begin(offers: [AddonSubtitle], fallback: AddonSubtitle, languages: [String],
                      preferences: TrackPreferences, target: PlaybackMutationTarget, core: CoreBridge,
                      completion: @escaping @MainActor (AddonSubtitle) -> Void) -> Bool {
        guard enabled, currentViewer(target, core: core) else { return false }
        guard offers.contains(fallback), preferences == TrackPreferences.current else { return true }
        let preferAddon = TrackPreferences.prefersAddonSubtitles
        // Handling this request can mean leaving the viewer's current track alone. Never mount a
        // base-language fallback after rejecting its script, forced-only role or release label.
        let candidates = offers.count <= 128 ? offers : [fallback]
        guard let query = AutomaticCaptionChoice(languages: languages, labels: candidates.map { ($0.lang, $0.releaseName) },
                                                 rejected: preferences.rejectTerms, explicitlyForced: { candidates[$0].forced },
                                                 canonical: TrackSelector.canonical)
        else { return true }
        let safeFallback = candidates.firstIndex(of: fallback).flatMap(query.eligibleFallback)
        if candidates.count == 1 { return safeFallback == nil }
        Task { @MainActor in
            let index = await Task.detached(priority: .utility) { query.resolveIndex() }.value
            guard !Task.isCancelled, currentViewer(target, core: core), preferences == TrackPreferences.current,
                  preferAddon == TrackPreferences.prefersAddonSubtitles else { return }
            if let selected = enabled ? (index ?? safeFallback) : safeFallback { completion(candidates[selected]) }
        }
        return true
    }
}
