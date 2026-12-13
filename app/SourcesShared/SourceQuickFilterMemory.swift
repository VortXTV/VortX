import Foundation

/// Remember filters: with the setting on, the source list's last chips (Cache, Reported range, Reported
/// codec) carry to the next title for the same profile on this device. Off by default. The search is never
/// stored, so a new title always opens with an empty search.
///
/// Both keys are device-local (SettingsBackup.deviceLocalKeys): they never sync and never go into a backup
/// file. Android keeps the same key names in its own SourceQuickFilterMemory.kt.
enum SourceQuickFilterMemory {
    static let enabledKey = "vortx.streams.rememberQuickFilters"
    static let savedKey = "vortx.streams.savedQuickFilters"

    private struct Saved: Codable {
        var cache: Bool?
        var range: String?
        var codec: String?
    }

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// The chips to start a new title with: the remembered ones when the setting is on, otherwise none. An
    /// unreadable entry or a value this build does not know restores nothing rather than a guess.
    static func restored(profile: UUID?, defaults: UserDefaults = .standard) -> SourceQuickFilterPolicy.Selection {
        guard isEnabled(defaults: defaults), let saved = load(defaults)[key(profile)] else { return .init() }
        return SourceQuickFilterPolicy.Selection(
            confirmedCacheOnly: saved.cache == true,
            range: saved.range.flatMap(SourceQuickFilterPolicy.Range.init(rawValue:)),
            codec: saved.codec.flatMap(SourceQuickFilterPolicy.Codec.init(rawValue:)))
    }

    /// Keeps the chips of `selection` for this profile. Does nothing while the setting is off; clearing
    /// every chip forgets this profile's entry.
    static func remember(_ selection: SourceQuickFilterPolicy.Selection, profile: UUID?,
                         defaults: UserDefaults = .standard) {
        guard isEnabled(defaults: defaults) else { return }
        let pills = selection.pills
        var all = load(defaults)
        if pills.isActive {
            all[key(profile)] = Saved(cache: pills.confirmedCacheOnly ? true : nil,
                                      range: pills.range?.rawValue, codec: pills.codec?.rawValue)
        } else {
            all[key(profile)] = nil
        }
        store(all, defaults)
    }

    /// Turning the setting off forgets every profile's chips on this device.
    static func forgetAll(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: savedKey)
    }

    private static func key(_ profile: UUID?) -> String { profile?.uuidString ?? "default" }

    private static func load(_ defaults: UserDefaults) -> [String: Saved] {
        guard let text = defaults.string(forKey: savedKey), let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: Saved].self, from: data) else { return [:] }
        return decoded
    }

    private static func store(_ all: [String: Saved], _ defaults: UserDefaults) {
        guard !all.isEmpty else { defaults.removeObject(forKey: savedKey); return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(all), let text = String(data: data, encoding: .utf8) else { return }
        defaults.set(text, forKey: savedKey)
    }
}
