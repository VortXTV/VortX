import CryptoKit
import Foundation

/// Device-only primary subtitle memory. Never serialise this record into a profile field.
struct SeriesSubtitleChoice: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case embedded, addon, community
    }

    /// On or Off. An explicit Off is remembered just like an explicit pick.
    var enabled: Bool
    /// Canonical base language (`en`, `ja`), nil when the chosen track carried no usable tag.
    var language: String?
    /// Where the chosen subtitle came from. A choice adopted from the profile has no source.
    var kind: Kind?
    /// Whether the chosen track was a forced (foreign-parts-only) subtitle.
    var forced: Bool
    /// When it was chosen, so the cap evicts the least recently chosen series.
    var ts: Date
    /// Local fingerprint of the installation and language variant for an explicit forced file.
    var forcedInstallation: String? = nil
    /// Local refinement only. The existing profile register still carries just the base language.
    var variant: String? = nil
}

/// Per-profile, per-series subtitle memory: the next episode follows the viewer's last explicit subtitle choice
/// (on in a language, or off) instead of re-running the global policy on every load, which turned subtitles back
/// off at the start of every episode.
///
/// Deliberately a SIBLING of `SeriesSourceSticky`, never a field of its `Snapshot`: binge preparation admits a
/// prepared next episode only while that snapshot is unchanged, so a subtitle toggle stored there would discard
/// the prepared episode. Only explicit viewer picks are recorded (never an automatic selection), and the store is
/// device-local (`SettingsBackup.deviceLocalKeyPrefixes`). Same namespace, cap and main-actor ownership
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

    struct Review: Equatable {
        let series: String
        let profile: UUID
        let choice: SeriesSubtitleChoice?

        var summary: String {
            guard let choice else { return "Profile defaults" }
            guard choice.enabled else { return "Off" }
            let code = choice.language.flatMap { code in
                (2...3).contains(code.utf8.count) && code.utf8.allSatisfy { (97...122).contains($0) } ? code : nil
            }
            let variant = choice.variant.flatMap(TrackLanguage.init).flatMap { $0.base == code ? $0.code : nil }
            let name = variant.flatMap { Locale.current.localizedString(forIdentifier: $0) }
                ?? code.flatMap { Locale.current.localizedString(forLanguageCode: $0) } ?? "On"
            return choice.forced ? name + " (forced)" : name
        }
    }

    @MainActor static func review(for series: String) -> Review? {
        guard let profile = ProfileStore.shared.activeID,
              !series.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Review(series: series, profile: profile, choice: choice(for: series))
    }

    /// Clear only the local, explicit override the viewer confirmed. A profile preference is independent.
    @MainActor static func reset(_ review: Review, for series: String, current: () -> Bool) -> Bool {
        guard current(), review.series == series, let expected = review.choice,
              self.review(for: series) == review else { return false }
        let key = storageKey(review.profile.uuidString)
        guard let data = UserDefaults.standard.data(forKey: key),
              let original = try? JSONDecoder().decode([String: SeriesSubtitleChoice].self, from: data),
              original[series] == expected,
              var rows = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              rows.removeValue(forKey: series) != nil,
              let updated = try? JSONSerialization.data(withJSONObject: rows),
              current(), ProfileStore.shared.activeID == review.profile,
              UserDefaults.standard.data(forKey: key) == data else { return false }
        UserDefaults.standard.set(updated, forKey: key)
        invalidateCache()
        return UserDefaults.standard.data(forKey: key) == updated
    }

    /// The viewer explicitly turned a subtitle on.
    @MainActor
    static func recordOn(seriesKey: String, language: String?, kind: SeriesSubtitleChoice.Kind, forced: Bool,
                         forcedInstallation: String? = nil) {
        store(seriesKey: seriesKey) { _ in
            let fingerprint = forcedInstallation.flatMap { value in
                kind == .addon && forced && value.utf8.count == 64 && value.allSatisfy(\.isHexDigit) ? value : nil
            }
            let tag = language.flatMap(TrackLanguage.init)
            return SeriesSubtitleChoice(enabled: true, language: tag?.base, kind: kind,
                                        forced: forced, ts: Date(), forcedInstallation: fingerprint,
                                        variant: tag?.isVariant == true ? tag?.code : nil)
        }
    }

    /// The viewer explicitly turned subtitles off. The last language is kept, so the next episode still holds
    /// that track ready (hidden) and turning it back on costs nothing.
    @MainActor
    static func recordOff(seriesKey: String) {
        store(seriesKey: seriesKey) { previous in
            SeriesSubtitleChoice(enabled: false, language: previous?.language, kind: previous?.kind,
                                 forced: previous?.forced ?? false, ts: Date(), variant: previous?.variant)
        }
    }

    /// Only an explicit Use action imports a profile preference. No originating track or provider is implied.
    @MainActor
    fileprivate static func adopt(series: String, language: String?, forced: Bool) {
        guard let language else { return recordOff(seriesKey: series) }
        store(seriesKey: series) { _ in
            SeriesSubtitleChoice(enabled: true, language: language, kind: nil, forced: forced, ts: Date())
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

/// A single explicit transfer between this device and one signed-in profile. Neither opening
/// the page nor the arrival of a newer cloud register can change the current player or memory.
struct SeriesSubtitleShare: Equatable, Sendable {
    static let prefix = "seriesSubtitles.v1."
    static func field(account: UUID, profile: UUID, series: String) -> String? {
        guard (1...160).contains(series.utf8.count), series.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [45, 46, 58, 95].contains($0)
        }) else { return nil }
        let identity = "\(account.uuidString)/\(profile.uuidString)/\(series)"
        return prefix + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    enum Action: String, Sendable { case save, use, remove }
    private struct Preference: Equatable, Sendable {
        private static let knownCodes = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))
        let language: String?
        let forced: Bool
        var wire: String { language.map { (forced ? "forced." : "full.") + $0 } ?? "off" }
        var label: String {
            guard let language else { return "Off" }
            return language.uppercased() + (forced ? " (forced)" : "")
        }

        init?(_ wire: String) {
            if wire == "off" { language = nil; forced = false; return }
            guard wire.utf8.count <= 10 else { return nil }
            let parts = wire.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "full" || parts[0] == "forced" else { return nil }
            let code = String(parts[1])
            guard (2...3).contains(code.utf8.count), code.utf8.allSatisfy({ (97...122).contains($0) }),
                  SeriesSubtitleMemory.canonicalLanguage(code) == code, Self.knownCodes.contains(code) else { return nil }
            language = code
            forced = parts[0] == "forced"
        }

        init?(_ choice: SeriesSubtitleChoice) {
            if !choice.enabled { self.init("off"); return }
            guard let code = choice.language else { return nil }
            self.init((choice.forced ? "forced." : "full.") + code)
        }
    }

    private let original: SeriesSubtitleChoice?
    private let device: Preference?
    private let saved: Preference?
    var localValue: String? { device?.wire }
    init?(local: SeriesSubtitleChoice?, saved: String?) {
        original = local
        device = local.flatMap { Preference($0) }
        if let saved {
            guard let parsed = Preference(saved) else { return nil }
            self.saved = parsed
        } else {
            self.saved = nil
        }
    }

    var actions: [Action] {
        var result: [Action] = []
        if device != saved {
            if device != nil { result.append(.save) }
            if saved != nil { result.append(.use) }
        }
        if saved != nil { result.append(.remove) }
        return result
    }

    func row(_ action: Action) -> (label: String, detail: String) {
        switch action {
        case .save: return ("Save to profile", device?.label ?? "")
        case .use: return ("Use on next load", saved?.label ?? "")
        case .remove: return ("Remove from profile", saved?.label ?? "")
        }
    }

    @MainActor
    func adopt(series: String, profile: UUID, holdForCurrentLoad: (SeriesSubtitleChoice?) -> Void = { _ in }) -> Bool {
        guard let saved, actions.contains(.use), !series.isEmpty, ProfileStore.shared.activeID == profile,
              SeriesSubtitleMemory.choice(for: series) == original else { return false }
        holdForCurrentLoad(original)
        SeriesSubtitleMemory.adopt(series: series, language: saved.language, forced: saved.forced)
        return true
    }
}

/// A Use action persists immediately, but this load's first track pass and any late
/// add-on or pool callback must keep the same decision. A frozen nil means global policy.
struct SeriesSubtitleLoadHold<Load: Equatable> {
    private var held: (series: String, load: Load, choice: SeriesSubtitleChoice?)?

    mutating func freeze(_ original: SeriesSubtitleChoice?, series: String, load: Load) {
        guard held?.series != series || held?.load != load else { return }
        held = (series, load, original)
    }

    func memory(series: String?, load: Load?, current: @autoclosure () -> SeriesSubtitleChoice?) -> SeriesSubtitleChoice? {
        guard let series else { return nil }
        guard let held, held.series == series, held.load == load else { return current() }
        return held.choice
    }

    mutating func clear() { held = nil }
}
