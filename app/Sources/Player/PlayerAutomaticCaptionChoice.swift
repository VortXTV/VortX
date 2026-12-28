import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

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

    /// The main profile ID is shared by different accounts. A local choice is usable only
    /// while its live credential, published account and durable device owner agree.
    static func preferenceProfile(_ target: PlaybackMutationTarget, core: CoreBridge) -> UUID? {
        guard case .native(let binding?) = target, currentViewer(target, core: core) else { return nil }
        let sync = VortXSyncManager.shared
        let owner: String
        switch binding.credential.scope {
        case .signedOutDevice:
            guard !sync.isSignedIn, sync.account == nil else { return nil }
            owner = DevicePlaybackMemory.signedOutOwner
        case .account(let id):
            owner = id.uuidString.lowercased()
            guard sync.isSignedIn, sync.account?.id == owner else { return nil }
        }
        guard UserDefaults.standard.string(forKey: DevicePlaybackMemory.ownerKey) == owner else { return nil }
        return binding.profileID
    }

    nonisolated static func forcedInstallation(_ sub: AddonSubtitle, series: String?) -> String? {
        guard AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced) else { return nil }
        return AutomaticCaptionChoice.forcedInstallation(series: series, base: sub.installedBaseURL.absoluteString,
                                                        language: sub.lang, canonical: TrackSelector.canonical)
    }

    nonisolated private static func rememberedForcedIndex(in offers: [AddonSubtitle], installation: String,
                                                        series: String, rejected: [String]) -> Int? {
        guard !offers.isEmpty, rejected.count <= 64 else { return nil }
        var match: Int?
        for (index, offer) in offers.enumerated() {
            let title = offer.releaseName ?? ""
            guard title.utf8.count <= 512, !rejected.contains(where: {
                !$0.isEmpty && title.localizedCaseInsensitiveContains($0)
            }), forcedInstallation(offer, series: series) == installation else { continue }
            guard match == nil else { return nil }
            match = index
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

    enum Request: Sendable {
        case dialogue(AddonSubtitle)
        case forced(installation: String, series: String)

        var fallback: AddonSubtitle? {
            if case .dialogue(let offer) = self { return offer }
            return nil
        }
    }

    static func dialogue(in offers: [AddonSubtitle], languages: [String], preferences: TrackPreferences,
                         target: PlaybackMutationTarget, core: CoreBridge) -> AddonSubtitle? {
        var hearing = preferences.hearing
        if hearing == .auto, enabled, let profile = preferenceProfile(target, core: core),
           TrackPreferences.prefersAddonSDH(for: profile) { hearing = .prefer }
        return TrackSelector.dialogue(in: offers, languages: languages, reject: preferences.rejectTerms,
            hearing: hearing, metadata: { ($0.lang, $0.releaseName, $0.forced) })
    }

    static func begin(offers: [AddonSubtitle], request: Request, languages: [String],
                      preferences: TrackPreferences, target: PlaybackMutationTarget, core: CoreBridge,
                      currentPreferences: @escaping @MainActor () -> TrackPreferences,
                      completion: @escaping @MainActor (AddonSubtitle) -> Void) -> Bool {
        guard enabled, currentViewer(target, core: core) else { return false }
        guard !offers.isEmpty, preferences == currentPreferences() else { return true }
        let preferAddon = TrackPreferences.prefersAddonSubtitles
        func hearingPreference() -> Bool? {
            preferenceProfile(target, core: core).map { profile in
                switch preferences.hearing {
                case .auto: return TrackPreferences.prefersAddonSDH(for: profile)
                case .prefer: return true
                case .avoid: return false
                }
            }
        }
        let preferSDH = hearingPreference()
        let rejected = preferences.rejectTerms
        let makeQuery: @Sendable () -> AutomaticCaptionChoice? = {
            guard !languages.isEmpty, let selected = request.fallback,
                  let variant = TrackLanguage.resolve(selected.lang, title: selected.releaseName) else { return nil }
            // Bind the native tie-break to the local variant and role. No release names or URLs
            // are sent to the chooser, and all indices still address the original inventory.
            let role = TrackHearingPreference.isMarked(selected.releaseName ?? "")
            let mode = preferences.hearing
            let terms = mode == .auto ? rejected : rejected.filter { $0.lowercased() != "sdh" }
            return AutomaticCaptionChoice(languages: [variant.code], count: offers.count, rejected: terms,
                preferSDH: preferSDH == true, label: { index in
                    let row = offers[index]
                    guard TrackLanguage.resolve(row.lang, title: row.releaseName) == variant,
                          mode == .auto || role == TrackHearingPreference.isMarked(row.releaseName ?? "")
                    else { return ("", nil, false) }
                    return (variant.code, row.releaseName, row.forced)
                }, canonical: TrackSelector.canonical)
        }
        // A rejected single offer cannot become a base-language fallback. Keep all larger scans
        // and native work off the main actor, with the installed inventory fixed for this request.
        if offers.count == 1, let fallback = request.fallback {
            return offers[0] != fallback || makeQuery()?.eligibleFallback(0) == nil
        }
        Task { @MainActor in
            let (index, safeFallback) = await Task.detached(priority: .utility) { () -> (Int?, Int?) in
                if case let .forced(installation, series) = request {
                    return (rememberedForcedIndex(in: offers, installation: installation, series: series,
                                                  rejected: rejected), nil)
                }
                guard let fallback = request.fallback, let fallbackIndex = offers.firstIndex(of: fallback),
                      let query = makeQuery() else { return (nil, nil) }
                return (query.resolveIndex(), query.eligibleFallback(fallbackIndex))
            }.value
            guard !Task.isCancelled, currentViewer(target, core: core), preferences == currentPreferences(),
                  preferAddon == TrackPreferences.prefersAddonSubtitles,
                  preferSDH == hearingPreference() else { return }
            if let selected = enabled ? (index ?? safeFallback) : safeFallback { completion(offers[selected]) }
        }
        return true
    }
}

#if canImport(SwiftUI)
/// Bind the switch to the viewer who opened it, including when two accounts reuse a profile ID.
struct AddonSubtitleHearingToggle: View {
    private let core: CoreBridge
    private let target: PlaybackMutationTarget
    private let profile: UUID
    @AppStorage private var enabled: Bool

    init?(core: CoreBridge) {
        let target = core.captureNativePlaybackTarget()
        guard PlayerAutomaticCaptionChoice.enabled,
              let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) else { return nil }
        self.core = core
        self.target = target
        self.profile = profile
        _enabled = AppStorage(wrappedValue: false, TrackPreferences.Key.preferAddonSDH(profile))
    }

    private var isCurrent: Bool {
        PlayerAutomaticCaptionChoice.enabled &&
            PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile
    }

    var body: some View {
        Toggle("Prefer SDH or CC add-on subtitles", isOn: Binding(get: {
            isCurrent && enabled && TrackPreferences.prefersAddonSDH(for: profile)
        }, set: { value in
            guard isCurrent else { return }
            enabled = value
        }))
    }
}
#endif
