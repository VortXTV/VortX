import Foundation

/// Remember filters: with the setting on, the source list's last chips (Cache, Reported range, Reported
/// codec) carry to the next title for the same profile on this device. The search is never
/// stored, so a new title always opens with an empty search.
///
/// Each profile's chips are their own saved value (`storageKey`), so an entry this build cannot read costs only
/// that profile's chips. Every account has the same owner profile id, so the chips belong with the device
/// playback memory: `DevicePlaybackMemory` forgets them at sign-out, account adoption and profile deletion, by
/// `keyPrefix`. The setting itself stays. Both are device-local (SettingsBackup): they never sync and never go
/// into a backup file. Android keeps the same key names in its own SourceQuickFilterMemory.kt.
enum SourceQuickFilterMemory {
    static let enabledKey = SourceQuickFilterMemoryKeys.enabled
    static let keyPrefix = SourceQuickFilterMemoryKeys.savedPrefix

    private struct Saved: Codable {
        var cache: Bool?
        var range: String?
        var codec: String?
    }

    static func storageKey(_ profile: UUID?) -> String { keyPrefix + (profile?.uuidString ?? "default") }

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    /// The chips to start a new title with: the remembered ones when the setting is on, otherwise none. An
    /// unreadable entry or a value this build does not know restores nothing rather than a guess.
    static func restored(profile: UUID?, defaults: UserDefaults = .standard) -> SourceQuickFilterPolicy.Selection {
        guard isEnabled(defaults: defaults), let saved = load(storageKey(profile), defaults) else { return .init() }
        return SourceQuickFilterPolicy.Selection(
            confirmedCacheOnly: saved.cache == true,
            range: saved.range.flatMap(SourceQuickFilterPolicy.Range.init(rawValue:)),
            codec: saved.codec.flatMap(SourceQuickFilterPolicy.Codec.init(rawValue:)))
    }

    /// Keeps the chips of `selection` for this profile. Does nothing while the setting is off; clearing
    /// every chip forgets this profile's entry. Only this profile's saved value is written.
    static func remember(_ selection: SourceQuickFilterPolicy.Selection, profile: UUID?,
                         defaults: UserDefaults = .standard) {
        guard isEnabled(defaults: defaults) else { return }
        let pills = selection.pills
        let key = storageKey(profile)
        guard pills.isActive else {
            defaults.removeObject(forKey: key)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let saved = Saved(cache: pills.confirmedCacheOnly ? true : nil,
                          range: pills.range?.rawValue, codec: pills.codec?.rawValue)
        guard let data = try? encoder.encode(saved), let text = String(data: data, encoding: .utf8) else { return }
        defaults.set(text, forKey: key)
    }

    /// Turning the setting off forgets every profile's chips on this device.
    static func forgetAll(defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(keyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    private static func load(_ key: String, _ defaults: UserDefaults) -> Saved? {
        guard let text = defaults.string(forKey: key), let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }
}
