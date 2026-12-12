import Foundation

/// The viewer's last explicit primary subtitle state for one series. Codable plain values only, so the same
/// record can later travel in a sync document without a schema change.
struct SeriesSubtitleChoice: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case embedded, addon, community
    }

    /// On or Off. An explicit Off is remembered just like an explicit pick.
    var enabled: Bool
    /// Canonical base language (`en`, `ja`), nil when the chosen track carried no usable tag.
    var language: String?
    /// Where the chosen subtitle came from. Kept for add-on preference and a later synced model.
    var kind: Kind?
    /// Whether the chosen track was a forced (foreign-parts-only) subtitle.
    var forced: Bool
    /// When it was chosen, so the cap evicts the least recently chosen series.
    var ts: Date
}

/// Per-profile, per-series subtitle memory: the next episode follows the viewer's last explicit subtitle choice
/// (on in a language, or off) instead of re-running the global policy on every load, which turned subtitles back
/// off at the start of every episode.
///
/// Deliberately a SIBLING of `SeriesSourceSticky`, never a field of its `Snapshot`: binge preparation admits a
/// prepared next episode only while that snapshot is unchanged, so a subtitle toggle stored there would discard
/// the prepared episode. Only explicit viewer picks are recorded (never an automatic selection), and the store is
/// device-local for now (`SettingsBackup.deviceLocalKeyPrefixes`). Same namespace, cap and main-actor ownership
/// as `SeriesSourceSticky`.
///
/// Every account has the same owner profile id, so the choices belong with the device playback memory:
/// `DevicePlaybackMemory` forgets them at sign-out, account adoption and profile deletion, by `keyPrefix`, and
/// drops the in-memory view with them (`invalidateCache()`).
enum SeriesSubtitleMemory {
    private static let maxSeries = 200
    private static let keepSeries = 180

    /// One saved value per profile: `<keyPrefix><profile id>`.
    static let keyPrefix = "stremiox.seriesSubtitleMemory."

    static func storageKey(_ profile: String) -> String { keyPrefix + profile }

    @MainActor
    private static var activeProfileKey: String { ProfileStore.shared.activeID?.uuidString ?? "default" }

    @MainActor
    private static var cache: [String: SeriesSubtitleChoice]?
    @MainActor
    private static var cachedProfile: String?

    /// Drops the in-memory view. A removal of the saved values must drop it too, or the next read would still
    /// answer from it and the next write would put back what was removed.
    @MainActor
    static func invalidateCache() {
        cache = nil
        cachedProfile = nil
    }

    /// Decoded once per profile and kept in memory; the player reads this on every load.
    @MainActor
    private static func loaded() -> (profile: String, choices: [String: SeriesSubtitleChoice]) {
        let profile = activeProfileKey
        if cachedProfile == profile, let hit = cache { return (profile, hit) }
        var decoded: [String: SeriesSubtitleChoice] = [:]
        if let data = UserDefaults.standard.data(forKey: storageKey(profile)) {
            if let blob = try? JSONDecoder().decode([String: SeriesSubtitleChoice].self, from: data) {
                decoded = blob
            } else {
                // Fail open: a preference loss costs one re-pick, never playback.
                DiagnosticsLog.log("subs", "series subtitle memory did not decode; \(data.count) bytes replaced on next write")
            }
        }
        cachedProfile = profile
        cache = decoded
        return (profile, decoded)
    }

    /// The remembered choice for `seriesKey`, nil when the viewer never chose a subtitle for this show.
    @MainActor
    static func choice(for seriesKey: String) -> SeriesSubtitleChoice? {
        guard !seriesKey.isEmpty else { return nil }
        return loaded().choices[seriesKey]
    }

    /// The viewer explicitly turned a subtitle on.
    @MainActor
    static func recordOn(seriesKey: String, language: String?, kind: SeriesSubtitleChoice.Kind, forced: Bool) {
        store(seriesKey: seriesKey) { _ in
            SeriesSubtitleChoice(enabled: true, language: canonicalLanguage(language), kind: kind,
                                 forced: forced, ts: Date())
        }
    }

    /// The viewer explicitly turned subtitles off. The last language is kept, so the next episode still holds
    /// that track ready (hidden) and turning it back on costs nothing.
    @MainActor
    static func recordOff(seriesKey: String) {
        store(seriesKey: seriesKey) { previous in
            SeriesSubtitleChoice(enabled: false, language: previous?.language, kind: previous?.kind,
                                 forced: previous?.forced ?? false, ts: Date())
        }
    }

    @MainActor
    private static func store(seriesKey: String, _ make: (SeriesSubtitleChoice?) -> SeriesSubtitleChoice) {
        guard !seriesKey.isEmpty else { return }
        let (profile, existing) = loaded()
        var dict = existing
        dict[seriesKey] = make(existing[seriesKey])
        if dict.count > maxSeries {   // cap per profile, least recently chosen out
            dict = Dictionary(uniqueKeysWithValues:
                dict.sorted { $0.value.ts > $1.value.ts }.prefix(keepSeries).map { ($0.key, $0.value) })
        }
        cachedProfile = profile
        cache = dict
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: storageKey(profile))
        }
        let choice = dict[seriesKey]
        DiagnosticsLog.log("subs", "series memory recorded enabled=\(choice?.enabled == true) lang=\(choice?.language ?? "-") kind=\(choice?.kind?.rawValue ?? "-") forced=\(choice?.forced == true)")
    }

    /// Canonical base language, or nil for an empty / undetermined tag.
    static func canonicalLanguage(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let unknown: Set<String> = ["", "und", "unknown", "mul", "zxx"]
        guard !unknown.contains(trimmed.lowercased()) else { return nil }
        let code = AudioLanguagePolicy.canonical(trimmed)
        return unknown.contains(code) ? nil : code
    }
}
