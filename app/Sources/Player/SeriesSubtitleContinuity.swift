import Foundation

/// The primary subtitle decision taken once per load, when the track list first arrives (before the forward
/// cache has filled). Shared by both Apple player surfaces and every engine.
struct SubtitleLoadDecision: Equatable {
    enum Source: String {
        case seriesMemory = "series-memory"
        case policy
    }

    enum ExternalFallback: Equatable {
        /// No series memory: the add-on/community auto path keeps today's preference policy.
        case policy
        /// Never auto-load an external subtitle for this load.
        case none
        /// Load an add-on or community subtitle in exactly this language, even where the policy would veto it.
        case language(String)
    }

    /// Embedded track to hold selected, or -1 to leave the engine's current selection.
    let track: Int
    /// Whether the primary subtitle is shown. libmpv keeps `track` selected but hidden when false, so a later On
    /// flips only visibility; engines without that switch select Off instead.
    let visible: Bool
    let external: ExternalFallback
    let source: Source
    /// A forced file with no reliable identity still vetoes recovery by a reused download URL.
    struct ForcedFile: Equatable { let installation: String? }
    var forcedFile: ForcedFile? = nil
    var forcedInstallation: String? { forcedFile?.installation }
}

/// Per-series subtitle continuity. The viewer's remembered choice wins over the global policy (an explicit Off
/// stays off even under "always"); with no memory the policy runs exactly as before.
enum SeriesSubtitleContinuity {
    static func decide(audio: [MPVTrack], subtitles: [MPVTrack], preferences p: TrackPreferences,
                       memory: SeriesSubtitleChoice?, preferAddonSubtitles: Bool = false) -> SubtitleLoadDecision {
        let chainCandidate = firstMatch(subtitles, languages: p.subtitleLanguages, reject: p.rejectTerms, hearing: p.hearing)
        guard let memory else {
            let policy = TrackSelector.select(audio: audio, subtitles: subtitles, preferences: p).subtitle ?? -1
            if policy >= 0 {
                return SubtitleLoadDecision(track: policy, visible: true, external: .policy, source: .policy)
            }
            return SubtitleLoadDecision(track: chainCandidate?.id ?? -1, visible: false,
                                        external: .policy, source: .policy)
        }
        if memory.enabled && memory.kind == .addon && memory.forced {
            // Missing or unverified installation evidence must never turn signs into full dialogue.
            let installation = memory.language == nil ? nil : memory.forcedInstallation
            return SubtitleLoadDecision(track: -1, visible: false, external: .none, source: .seriesMemory,
                                        forcedFile: .init(installation: installation))
        }
        let language = memory.language.map { base in
            if let tag = memory.variant.flatMap(TrackLanguage.init), tag.base == base { return tag.code }
            return p.subtitleLanguages.first { TrackLanguage($0)?.base == base } ?? base
        }
        let remembered = language.flatMap {
            rememberedTrack(subtitles, language: $0, forced: memory.forced, reject: p.rejectTerms, hearing: p.hearing)
        }
        guard memory.enabled else {
            return SubtitleLoadDecision(track: (remembered ?? chainCandidate)?.id ?? -1, visible: false,
                                        external: .none, source: .seriesMemory)
        }
        // A profile choice carries no source. If its exact match is missing, leave the
        // device's normal policy in charge, including whether to look for external subtitles.
        if memory.kind == nil && remembered == nil {
            return decide(audio: audio, subtitles: subtitles, preferences: p, memory: nil,
                          preferAddonSubtitles: preferAddonSubtitles)
        }
        guard let language else {
            // An untagged track was chosen: keep subtitles on with the best track this file offers.
            let policy = TrackSelector.select(audio: audio, subtitles: subtitles, preferences: p).subtitle ?? -1
            let fallback = subtitles.first { $0.isSelectable && !$0.forced && !TrackSelector.isRejected($0, p.rejectTerms) }
            let track = policy >= 0 ? policy : (chainCandidate ?? fallback)?.id ?? -1
            return SubtitleLoadDecision(track: track, visible: track >= 0, external: .none, source: .seriesMemory)
        }
        if let remembered {
            // An explicit add-on/community pick keeps preferring that source when the viewer prefers add-ons:
            // the embedded track shows now and the external one replaces it when the list arrives.
            let external: SubtitleLoadDecision.ExternalFallback =
                preferAddonSubtitles && !memory.forced && (memory.kind == .addon || memory.kind == .community)
                    ? .language(language) : .none
            return SubtitleLoadDecision(track: remembered.id, visible: true, external: external, source: .seriesMemory)
        }
        // The remembered language is not embedded in this release: fetch it from an add-on or the community pool.
        // An embedded forced pick stays embedded-only.
        return SubtitleLoadDecision(track: chainCandidate?.id ?? -1, visible: false,
                                    external: memory.forced ? .none : .language(language), source: .seriesMemory)
    }

    /// The embedded track a subtitle toggle turns On for `language`. libmpv may hold a track selected but hidden
    /// (an Off, or the load decision's ready track): turning that one on flips visibility only, while any other
    /// track writes `sid` and makes mpv refresh-seek its demuxer. With nothing held in this language the load
    /// decision's own rule applies: a full track first, a forced one only when the file has nothing else.
    static func toggleOnTrack(_ tracks: [MPVTrack], language: String, rejectTerms: [String],
                              heldHiddenID: Int, hearing: TrackHearingPreference = .auto) -> MPVTrack? {
        let best = TrackSelector.preferredSelectableSubtitle(
            in: tracks.filter { !$0.forced && !TrackSelector.hasForcedLabel($0.title) },
            language: language, rejectTerms: rejectTerms, hearing: hearing)
            ?? TrackSelector.preferredSelectableSubtitle(in: tracks, language: language, rejectTerms: rejectTerms,
                                                        hearing: hearing)
        if heldHiddenID > 0, let held = tracks.first(where: { $0.id == heldHiddenID && $0.isSelectable }),
           let wanted = TrackLanguage(language),
           let rank = TrackLanguage.resolve(held.lang, title: held.title)?.rank(for: wanted) {
            let bestRank = best.flatMap { TrackLanguage.resolve($0.lang, title: $0.title)?.rank(for: wanted) }
            if rank <= (bestRank ?? Int.max) { return held }
        }
        return best
    }

    /// The external auto path's languages for this load, or nil when it must not run at all.
    static func externalLanguages(_ fallback: SubtitleLoadDecision.ExternalFallback, policyWants: () -> Bool,
                                  policyLanguages: [String]) -> [String]? {
        switch fallback {
        case .none: return nil
        case let .language(language): return [language]
        case .policy: return policyWants() ? policyLanguages : nil
        }
    }

    /// Only a previously listed add-on may fill this gap. This is never a request for a community lookup.
    static func installedDialogueLanguages(_ fallback: SubtitleLoadDecision.ExternalFallback, audio: [MPVTrack],
                                           subtitles: [MPVTrack], preferences: TrackPreferences,
                                           episodeAudioLanguage: String? = nil) -> [String]? {
        // Evaluate the existing audio policy without treating a signs-only track as dialogue.
        var policy = preferences
        // Preferences that name the viewer's own languages already hold the one heard in this series.
        if policy.viewerAudioLanguages == nil, let episodeAudioLanguage { policy.audioLanguages = [episodeAudioLanguage] }
        guard fallback == .policy,
              TrackSelector.wantsExternalSubtitle(audio: audio, subtitles: [], preferences: policy) else { return nil }
        let matches = subtitles.filter { track in
            track.isSelectable && !preferences.hearing.rejects(title: track.title, terms: preferences.rejectTerms) &&
                preferences.subtitleLanguages.contains {
                    TrackSelector.matches(TrackLanguage.resolve(track.lang, title: track.title)?.code ?? "", $0)
                }
        }
        guard !matches.isEmpty, matches.allSatisfy({ track in
            track.forced || track.title.lowercased().split { !$0.isLetter && !$0.isNumber }.contains("forced")
        }) else { return nil }
        return preferences.subtitleLanguages
    }

    /// A track in the remembered language of the remembered kind (forced or full). Prefers a title the reject
    /// terms allow, but the only matching track is still used: the viewer chose it last episode.
    private static func rememberedTrack(_ tracks: [MPVTrack], language: String, forced: Bool,
                                        reject: [String], hearing: TrackHearingPreference) -> MPVTrack? {
        let sameKind = tracks.filter { track in
            let isForced = track.forced || TrackSelector.hasForcedLabel(track.title)
            return track.isSelectable && isForced == forced
        }
        return TrackSelector.preferredSelectableSubtitle(in: sameKind, language: language, rejectTerms: reject, hearing: hearing)
            ?? TrackSelector.preferredSelectableSubtitle(in: sameKind, language: language, rejectTerms: [], hearing: hearing)
    }

    private static func firstMatch(_ tracks: [MPVTrack], languages: [String], reject: [String],
                                   hearing: TrackHearingPreference) -> MPVTrack? {
        for language in languages {
            if let track = TrackSelector.preferredSelectableSubtitle(in: tracks.filter { !$0.forced },
                                                                     language: language, rejectTerms: reject, hearing: hearing) {
                return track
            }
        }
        return nil
    }
}
