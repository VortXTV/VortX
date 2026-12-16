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

    /// A mounted add-on can appear again in the regular track picker without its provider's
    /// disposition flag. Keep receipts only in this player, and require its current native track.
    @MainActor
    struct MountedFiles {
        struct File {
            let identity: URL
            let language: String
            let installation: String?
        }

        private var files: [String: File] = [:]
        private var owner: ObjectIdentifier?
        private var lifetime: SubtitlePoolClient.ContributionLoad?
        private var series: String?

        mutating func record(_ sub: AddonSubtitle, identity: URL, key: String, series: String?,
                             player: any PlayerEngine, lifetime: SubtitlePoolClient.ContributionLoad) {
            guard let series, lifetime.isCurrent, player.activeLoadToken == lifetime.token else { return }
            if owner != ObjectIdentifier(player) || self.lifetime?.isCurrent != true ||
                self.lifetime?.token != lifetime.token || self.series != series {
                files.removeAll()
                owner = ObjectIdentifier(player)
                self.lifetime = lifetime
                self.series = series
            }
            guard AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced) else {
                files.removeValue(forKey: key)
                return
            }
            files[key] = File(identity: identity, language: sub.lang,
                              installation: PlayerAutomaticCaptionChoice.forcedInstallation(sub, series: series))
        }

        func forcedFile(track: Int, series: String, player: any PlayerEngine) -> File? {
            guard track >= 0, owner == ObjectIdentifier(player), self.series == series,
                  let lifetime, lifetime.isCurrent, player.activeLoadToken == lifetime.token else { return nil }
            var match: File?
            for (key, file) in files {
                let mounted: Bool
                if let mpv = player as? MPVMetalViewController {
                    mounted = mpv.isMountedAddonSubtitle(track: track, load: lifetime.token, url: file.identity, key: key)
                } else if let av = player as? AVPlayerEngineController {
                    mounted = track == AVPlayerEngineController.externalSubtitleTrackID && av.externalLocalSubtitleID == file.identity
                } else {
                    #if VORTX_AETHER_ENGINE
                    mounted = (player as? AetherEngineController)?.isDownloadSubtitle(track: track, file: file.identity) == true
                    #else
                    mounted = false
                    #endif
                }
                guard mounted else { continue }
                guard match == nil else { return nil }
                match = file
            }
            return match
        }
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
