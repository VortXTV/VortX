import Foundation

/// Picks the audio and subtitle track to auto-select from the available tracks and the user's
/// preferences. Pure and side-effect free, so it is unit-testable. Shared by both players.
enum TrackSelector {
    /// Track-list notifications also echo selection changes and unrelated metadata.
    /// Only a material inventory change within the same load can revisit the initial picks.
    struct Inventory<Owner: Equatable> {
        private var owner: Owner?
        private var previousAudio = [MPVTrack]()
        private var previousSubtitles = [MPVTrack]()

        private func same(_ lhs: [MPVTrack], _ rhs: [MPVTrack]) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { a, b in
                a.id == b.id && a.lang == b.lang && a.title == b.title && a.forced == b.forced &&
                a.isSelectable == b.isSelectable && a.original == b.original &&
                a.hearingImpaired == b.hearingImpaired && a.isAddedSubtitle == b.isAddedSubtitle
            }
        }

        mutating func publish(owner: Owner, first: Bool, audio: [MPVTrack], subtitles: [MPVTrack],
                              protectAudio: Bool, protectSubtitles: Bool) -> (audio: Bool, subtitles: Bool) {
            let continuing = !first && self.owner == owner
            let sound = audio.sorted { $0.id < $1.id }
            let captions = subtitles.sorted { $0.id < $1.id }
            let audioChanged = !same(previousAudio, sound)
            let subtitlesChanged = !same(previousSubtitles, captions)
            if audioChanged { previousAudio = sound }
            if subtitlesChanged { previousSubtitles = captions }
            if self.owner != owner { self.owner = owner }
            guard continuing else { return (false, false) }
            // Late audio can change whether the subtitle policy wants dialogue or forced captions.
            let chooseAudio = audioChanged && !protectAudio && !audio.isEmpty
            let chooseSubtitles = (subtitlesChanged || audioChanged) && !protectSubtitles &&
                !subtitles.isEmpty && !subtitles.contains(where: { $0.isAddedSubtitle && $0.selected })
            return (chooseAudio, chooseSubtitles)
        }
    }

    /// Selection setters may have side effects even when the requested row is already active (MPV arms a
    /// cache hold; AVPlayer's source-audio lane can remount). Make that no-op executable for both engines.
    static func shouldApplyAudioSelection(_ id: Int, to tracks: [MPVTrack]) -> Bool {
        !tracks.contains { $0.id == id && $0.selected }
    }

    /// A remux has already made its primary audio choice before AVPlayer can load its track inventory.
    /// Suppress only the automatic setter in that case; explicit picker actions call the engine directly.
    static func automaticAudioSelection(_ id: Int?,
                                        remuxOwnsInitialSelection: Bool) -> Int? {
        remuxOwnsInitialSelection ? nil : id
    }

    /// The audio and subtitle track ids to select. A subtitle id of -1 means "off"; a nil audio id
    /// means "leave the engine's default" (neither the user's chain nor the English fallback matched).
    static func select(audio: [MPVTrack], subtitles: [MPVTrack], preferences p: TrackPreferences) -> (audio: Int?, subtitle: Int?) {
        let (audioPick, preferred) = audioDecision(audio, preferences: p)
        let subtitle = selectSubtitle(subtitles, preferences: p, gotPreferredAudio: preferred)
        return (audioPick?.id, subtitle)
    }

    static func originalLanguage(in audio: [MPVTrack]) -> String? {
        let originals = audio.filter { $0.id >= 0 && $0.isSelectable &&
            ($0.original || TrackLanguage.isOriginal($0.title)) && !$0.title.localizedCaseInsensitiveContains("commentary") }
        let tags = originals.compactMap { TrackLanguage.resolve($0.lang, title: $0.title) }
        guard let first = tags.first, tags.count == originals.count,
              tags.allSatisfy({ $0.base == first.base }) else { return nil }
        return tags.allSatisfy({ $0 == first }) ? first.code : first.base
    }

    private static func audioDecision(_ tracks: [MPVTrack], preferences p: TrackPreferences) -> (MPVTrack?, Bool) {
        let eligible = tracks.filter { $0.isSelectable && $0.id >= 0 && !isRejected($0, p.rejectTerms) }
        if p.originalAudio {
            let originals = eligible.filter { $0.original || TrackLanguage.isOriginal($0.title) }
            let result = bestAudio(originals, languages: p.audioLanguages) ?? originals.first(where: \.selected)
                ?? originals.first ?? eligible.first(where: \.selected)
            let preferred = result.flatMap { bestAudio([$0], languages: p.audioLanguages) } != nil
            return (result, preferred)
        }
        if let track = bestAudio(eligible, languages: p.audioLanguages) {
            // The language heard so far is still foreign to a viewer who does not list it.
            return (track, p.viewerAudioLanguages.map { bestAudio([track], languages: $0) != nil } ?? true)
        }
        // An English fallback still counts as foreign for the subtitle policy.
        return (bestAudio(eligible, languages: ["en"]), false)
    }

    /// Whether the chrome should fall back to an EXTERNAL (add-on) subtitle for this load: the user's
    /// preferences wanted FULL subtitles but no embedded track matched the language chain. Mirrors
    /// `selectSubtitle`'s policy logic exactly, so the add-on fallback never fires when the user asked for
    /// subtitles off / forced-only while their preferred audio is present, and never fires when an embedded
    /// track already satisfies the chain (the embedded auto-select handles that case).
    static func wantsExternalSubtitle(audio: [MPVTrack], subtitles: [MPVTrack], preferences p: TrackPreferences,
                                      preferAddonSubtitles: Bool = false) -> Bool {
        let gotPreferredAudio = audioDecision(audio, preferences: p).1
        // With preferred audio present, only the "always" policy shows full subtitles; off/forced-only must
        // not trigger a full external sub. Foreign-language content (no preferred audio) always wants them.
        if gotPreferredAudio && p.forcedPolicy != .always { return false }
        return preferAddonSubtitles || firstMatch(subtitles, languages: p.subtitleLanguages, reject: p.rejectTerms, hearing: p.hearing) == nil
    }

    /// Resolve to the original row, preserving real track IDs, stable ties and provider order.
    /// Metadata is considered only after the caller has gated the inventory for this load.
    private static func best<T>(_ rows: [T], languages: [String],
                                candidate: (T) -> (TrackLanguage?, Int)?) -> T? {
        let wanted = languages.compactMap(TrackLanguage.init)
        guard !wanted.isEmpty else { return nil }
        var winner: T?
        var lowest = (Int.max, Int.max, Int.max)
        for row in rows {
            guard let (tag, tie) = candidate(row), let tag else { continue }
            for (index, language) in wanted.enumerated() {
                guard let rank = tag.rank(for: language) else { continue }
                let priority = (index, rank, tie)
                if priority < lowest { lowest = priority; winner = row }
                if lowest == (0, 0, 0) { return winner }
                break
            }
        }
        return winner
    }

    static func preferredSubtitle<T>(in items: [T], languages: [String], language: (T) -> String) -> T? {
        best(items, languages: languages) { (TrackLanguage(language($0)), 0) }
    }

    /// A provider's forced file can be picked by hand or restored by installation, never
    /// substituted for full dialogue. A hearing preference is softer than a language choice.
    static func dialogue<T>(in items: [T], languages: [String], reject: [String], hearing: TrackHearingPreference,
                            metadata: (T) -> (language: String, title: String?, forced: Bool)) -> T? {
        best(items, languages: languages) { item in
            let row = metadata(item)
            let title = row.title ?? ""
            guard !row.forced, title.utf8.count <= 512, !hasForcedLabel(title),
                  !hearing.rejects(title: title, terms: reject) else { return nil }
            return (TrackLanguage.resolve(row.language, title: title),
                    hearing.penalty(marked: TrackHearingPreference.isMarked(title)))
        }
    }

    static func preferredSelectableSubtitle(in tracks: [MPVTrack], language: String, rejectTerms: [String],
                                            hearing: TrackHearingPreference = .auto) -> MPVTrack? {
        firstMatch(tracks, languages: [language], reject: rejectTerms, hearing: hearing)
    }

    /// The active primary language. Dual-track engines supply their primary ID because a secondary can
    /// also have a selected flag; a single-track engine can use the selected row.
    static func primarySubtitleLanguage(in tracks: [MPVTrack], primaryID: Int?) -> String? {
        guard let track = tracks.first(where: { track in
            track.isSelectable && (primaryID.map { $0 == track.id } ?? track.selected)
        }) else { return nil }
        if let tag = TrackLanguage.resolve(track.lang, title: track.title), tag.isVariant { return tag.code }
        return track.lang
    }

    enum SubtitleShortcut { case off, loaded, addon, sibling, pooled }

    /// Use only the caller's eligible rows. For equal variants the active one toggles
    /// off, then the viewer's source preference and the original source order break ties.
    static func subtitleShortcut(for language: String, active: String?, loaded: MPVTrack?,
                                 addon: String?, sibling: String?, pooled: String?,
                                 preferAddon: Bool) -> SubtitleShortcut? {
        let embedded = loaded.flatMap { TrackLanguage.resolve($0.lang, title: $0.title)?.code }
        var choices: [(SubtitleShortcut, String?)] = [(.off, active), (.loaded, embedded), (.addon, addon),
                                                     (.sibling, sibling), (.pooled, pooled)]
        if preferAddon { choices.swapAt(1, 2) }
        return best(choices, languages: [language]) { ($0.1.flatMap(TrackLanguage.init), 0) }?.0
    }

    private static func bestAudio(_ tracks: [MPVTrack], languages: [String]) -> MPVTrack? {
        best(tracks, languages: languages) {
            (TrackLanguage.resolve($0.lang, title: $0.title), $0.selected ? 0 : 1)
        }
    }

    private static func firstMatch(_ tracks: [MPVTrack], languages: [String], reject: [String],
                                   hearing: TrackHearingPreference) -> MPVTrack? {
        best(tracks, languages: languages) { track in
            guard track.id >= 0, track.isSelectable, !hearing.rejects(title: track.title, terms: reject)
            else { return nil }
            return (TrackLanguage.resolve(track.lang, title: track.title),
                    hearing.penalty(marked: track.hearingImpaired || TrackHearingPreference.isMarked(track.title)))
        }
    }

    static func hasForcedLabel(_ title: String) -> Bool {
        title.lowercased().split { !$0.isLetter && !$0.isNumber }.contains("forced")
    }

    private static func selectSubtitle(_ subs: [MPVTrack], preferences p: TrackPreferences, gotPreferredAudio: Bool) -> Int? {
        func match(_ candidates: [MPVTrack]) -> MPVTrack? {
            firstMatch(candidates, languages: p.subtitleLanguages, reject: p.rejectTerms, hearing: p.hearing)
        }
        if !gotPreferredAudio || p.forcedPolicy == .always {
            // A signs-only track must not outrank full dialogue. Keep signs if there is nothing else.
            return (match(subs.filter { !$0.forced && !hasForcedLabel($0.title) }) ?? match(subs))?.id ?? -1
        }
        guard p.forcedPolicy == .forced else { return -1 }
        let forced = subs.filter { $0.forced && $0.isSelectable && $0.id >= 0 &&
            !p.hearing.rejects(title: $0.title, terms: p.rejectTerms) }
        if let selected = match(forced) { return selected.id }
        // The generic forced fallback can still be untagged or in another language.
        // A same-language row that failed the rank check has a conflicting script.
        let bases = Set(p.subtitleLanguages.compactMap { TrackLanguage($0)?.base })
        let fallback = forced.first { track in
            guard let tag = TrackLanguage.resolve(track.lang, title: track.title) else { return true }
            return !bases.contains(tag.base)
        }
        return (fallback ?? match(subs.filter { hasForcedLabel($0.title) }))?.id ?? -1
    }

    static func isRejected(_ track: MPVTrack, _ reject: [String]) -> Bool {
        TrackHearingPreference.auto.rejects(title: track.title, terms: reject)
    }

    static func matches(_ a: String, _ b: String) -> Bool {
        guard let row = TrackLanguage(a), let preferred = TrackLanguage(b) else { return false }
        return row.rank(for: preferred) != nil
    }

    /// Filter an external-subtitle list to the preferred subtitle languages when the opt-in
    /// `TrackPreferences.subtitlesOnlyPreferred` toggle is on; a no-op (returns `items` unchanged) otherwise.
    /// Unknown/undetermined languages ("", "und", "unknown") are ALWAYS kept so the filter can never hide every
    /// option (add-on and embedded-upload subs frequently report no language). Uses the tolerant `matches`, so
    /// "tur"/"tr-TR" still satisfy a "tr" preference. Generic over the row type via a `language` accessor so
    /// both the add-on rows (`AddonSubtitle`) and the community-pooled rows share one path.
    static func keepingPreferredSubtitleLanguages<T>(_ items: [T], languages: [String]? = nil, language: (T) -> String) -> [T] {
        guard TrackPreferences.subtitlesOnlyPreferred else { return items }
        let prefs = languages ?? TrackPreferences.current.subtitleLanguages
        guard !prefs.isEmpty else { return items }
        return items.filter { item in
            let raw = language(item).trimmingCharacters(in: .whitespaces).lowercased()
            if raw.isEmpty || raw == "und" || raw == "unknown" { return true }
            return prefs.contains { matches(language(item), $0) }
        }
    }

    /// Reduce a language code to its canonical base identity (eng → en, en-US → en, ja → ja).
    static func canonical(_ code: String) -> String {
        AudioLanguagePolicy.canonical(code)
    }
}
