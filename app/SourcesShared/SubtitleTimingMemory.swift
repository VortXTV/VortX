import Foundation

// Saved hand timings (design 5.9, task A3). Pure Foundation: one device-local value per profile in
// UserDefaults, never synced and never posted. Only viewer-set hand records are stored here; automatic
// results, verdicts, reference timings and the mount ledger live for one load only.

/// Where one saved hand timing belongs: one title or episode, one release and one subtitle.
///
/// The subtitle key is one of the contract forms: `addon:` plus a hash of the file address, `pool:` plus the
/// community id, `file:` plus a hash of the bytes, `embedded:` plus the language and a title hash. Only short
/// identifier characters are admitted, so a raw address, a path or free text can never be stored by mistake.
/// A scope whose parts hold the storage separator is refused, so two different keys never name one record.
struct SubtitleTimingKey: Hashable, Sendable {
    private typealias C = SubtitleTimingContract

    static let maxSubtitleKeyLength = 128
    private static let separator = "|"
    private static let subtitleKeyPrefixes = [
        C.SUBTITLE_KEY_ADDON_PREFIX, C.SUBTITLE_KEY_POOL_PREFIX, C.SUBTITLE_KEY_FILE_PREFIX, C.SUBTITLE_KEY_EMBEDDED_PREFIX,
    ]
    private static let identifierCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:-_."
    )

    let scope: SubtitleTimingScope
    let subtitleKey: String

    init?(scope: SubtitleTimingScope, subtitleKey: String) {
        guard subtitleKey.utf8.count <= Self.maxSubtitleKeyLength,
              let prefix = Self.subtitleKeyPrefixes.first(where: { subtitleKey.hasPrefix($0) }),
              subtitleKey.utf8.count > prefix.utf8.count,
              subtitleKey.unicodeScalars.allSatisfy({ Self.identifierCharacters.contains($0) }),
              !scope.contentKey.contains(Self.separator),
              !scope.releaseFingerprint.contains(Self.separator) else {
            return nil
        }
        self.scope = scope
        self.subtitleKey = subtitleKey
    }

    /// The release, as the adoption marker names it: the scope's own composite key.
    var releaseID: String { scope.storageKey }

    /// The record's name inside a profile's saved value: the release, then the subtitle.
    var storageID: String { releaseID + Self.separator + subtitleKey }

    /// Whether a record name belongs to `releaseID`. Exact, because neither scope part holds the separator.
    static func belongs(_ storageID: String, to releaseID: String) -> Bool {
        storageID.hasPrefix(releaseID + separator)
    }
}

/// The viewer's saved hand timings, one value per profile: `vortx.subtitleTiming.v3.<profile id>`.
///
/// The value holds the records by key and the adoption marker (the releases whose older per-release delay
/// was already adopted). It is device-local (`SettingsBackup.deviceLocalKeyPrefixes`) and belongs with the
/// device playback memory, whose profile key prefixes the account and profile boundaries remove. Nothing is
/// cached here, so a removal needs no invalidation.
///
/// Fail-soft: a profile id that is not a canonical UUID string stores and reads nothing, a malformed value
/// reads as empty and is replaced on the next save, and one unreadable record never hides the others.
enum SubtitleTimingMemory {
    private typealias C = SubtitleTimingContract

    /// Saved records per profile; the record saved least recently goes first.
    static let maxEntries = C.MEMORY_MAX_ENTRIES
    private static let handBoundTenths = Int64((C.HAND_MAX_ABS_S * 10).rounded())
    private static let lock = NSLock()

    /// The defaults key of a profile's value, or nil unless `profile` is a canonical `UUID.uuidString`: the
    /// form a profile purge matches, so a record can never outlive its profile under another spelling.
    static func storageKey(profile: String) -> String? {
        guard let id = UUID(uuidString: profile), id.uuidString == profile else { return nil }
        return C.MEMORY_KEY_PREFIX + profile
    }

    /// The saved hand timing for `key`, or nil when there is none.
    static func record(for key: SubtitleTimingKey, profile: String,
                       defaults: UserDefaults = .standard) -> SubtitleTimingRecord? {
        guard let storeKey = storageKey(profile: profile) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return Saved.load(storeKey, from: defaults).records[key.storageID]?.record
    }

    /// Saves a hand timing for `key`, stamped with `now`; nil forgets it. An explicit zero is a kept value.
    /// A value off the grid is saved on it; a value that cannot be a hand timing is not saved and leaves the
    /// saved one as it was.
    static func save(_ record: SubtitleTimingRecord?, for key: SubtitleTimingKey, profile: String,
                     defaults: UserDefaults = .standard, now: Date = Date()) {
        guard let storeKey = storageKey(profile: profile) else { return }
        lock.lock(); defer { lock.unlock() }
        var saved = Saved.load(storeKey, from: defaults)
        if let record {
            guard let stored = Stored(record, updated: now) else { return }
            saved.records[key.storageID] = stored
            saved.evictOldest()
        } else {
            guard saved.records.removeValue(forKey: key.storageID) != nil else { return }
        }
        saved.persist(storeKey, to: defaults)
    }

    /// Adopts the older per-release delay (`SubtitleOffsetMemory`, read only) as a plain hand timing for the
    /// first subtitle mounted for the release, once per release and profile. Returns the adopted record, or
    /// nil when nothing was adopted. The older entry is never written or removed.
    ///
    /// A release this profile has already timed in this version never adopts: the marker is set instead, so
    /// an older value can neither land on another file of that release nor come back after the viewer went
    /// back to automatic timing. A release with no older value is not marked, so a value that arrives later
    /// through the settings blob is adopted by the next mount.
    static func adoptLegacy(scope: SubtitleTimingScope, into key: SubtitleTimingKey, profile: String,
                            defaults: UserDefaults = .standard, now: Date = Date()) -> SubtitleTimingRecord? {
        guard key.scope == scope, let storeKey = storageKey(profile: profile) else { return nil }
        lock.lock(); defer { lock.unlock() }
        var saved = Saved.load(storeKey, from: defaults)
        let release = key.releaseID
        guard !saved.adopted.contains(release) else { return nil }
        guard !saved.records.keys.contains(where: { SubtitleTimingKey.belongs($0, to: release) }) else {
            saved.markAdopted(release)
            saved.persist(storeKey, to: defaults)
            return nil
        }
        guard let seconds = SubtitleOffsetMemory.legacyValue(for: scope, defaults: defaults),
              let stored = Stored(SubtitleTimingRecord(handSeconds: seconds, baseKind: .none, ratioId: nil,
                                                       baseShiftMs: 0, folded: false), updated: now) else {
            return nil
        }
        saved.records[key.storageID] = stored
        saved.evictOldest()
        saved.markAdopted(release)
        saved.persist(storeKey, to: defaults)
        return stored.record
    }

    /// The record as it is saved: on the 0.1 s grid, within the hand bound, with a shift within the engine
    /// bound and a ratio id only for a known ratio. Nil when it cannot be a hand timing.
    private static func normalized(_ record: SubtitleTimingRecord) -> SubtitleTimingRecord? {
        guard let tenths = record.handTenths, tenths.magnitude <= UInt64(handBoundTenths),
              record.baseShiftMs.magnitude <= UInt64(C.ALIGN_MAX_ABS_OFFSET_MS) else {
            return nil
        }
        let ratioId: String?
        switch record.baseKind {
        case .ratio:
            guard let ratio = record.ratio else { return nil }
            ratioId = ratio.rawValue
        case .none, .automatic:
            ratioId = nil
        }
        return SubtitleTimingRecord(handSeconds: Double(tenths) / 10, baseKind: record.baseKind, ratioId: ratioId,
                                    baseShiftMs: record.baseShiftMs, folded: record.folded)
    }

    // MARK: - Saved shape

    /// One saved record: the contract's record fields (`handSeconds`, `baseKind`, `ratioId`, `baseShiftMs`,
    /// `folded`, `updated`).
    private struct Stored: Codable {
        let handSeconds: Double
        let baseKind: SubtitleTimingRecord.BaseKind
        let ratioId: String?
        let baseShiftMs: Int64
        let folded: Bool
        /// Seconds since 1970, for eviction.
        let updated: Double

        init?(_ record: SubtitleTimingRecord, updated: Date) {
            guard let record = SubtitleTimingMemory.normalized(record), updated.timeIntervalSince1970.isFinite else {
                return nil
            }
            handSeconds = record.handSeconds
            baseKind = record.baseKind
            ratioId = record.ratioId
            baseShiftMs = record.baseShiftMs
            folded = record.folded
            self.updated = updated.timeIntervalSince1970
        }

        /// The record, or nil when what was read cannot be a hand timing.
        var record: SubtitleTimingRecord? {
            guard updated.isFinite else { return nil }
            return SubtitleTimingMemory.normalized(SubtitleTimingRecord(handSeconds: handSeconds, baseKind: baseKind,
                ratioId: ratioId, baseShiftMs: baseShiftMs, folded: folded))
        }
    }

    /// Decodes a value when it can, and stands for an unreadable one otherwise.
    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: any Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    /// One profile's value: records by `SubtitleTimingKey.storageID`, and the adopted releases, oldest first.
    private struct Saved: Codable {
        private enum CodingKeys: String, CodingKey {
            case records, adopted
        }

        var records: [String: Stored]
        var adopted: [String]

        init() {
            records = [:]
            adopted = []
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let records = (try? container.decode([String: Lossy<Stored>].self, forKey: .records)) ?? [:]
            self.records = records.compactMapValues(\.value).filter { $0.value.record != nil }
            let adopted = (try? container.decode([Lossy<String>].self, forKey: .adopted)) ?? []
            self.adopted = adopted.compactMap(\.value)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(records, forKey: .records)
            try container.encode(adopted, forKey: .adopted)
        }

        static func load(_ key: String, from defaults: UserDefaults) -> Saved {
            guard let data = defaults.data(forKey: key),
                  let saved = try? JSONDecoder().decode(Saved.self, from: data) else {
                return Saved()
            }
            return saved
        }

        /// Writes the value, or removes it when it holds nothing.
        func persist(_ key: String, to defaults: UserDefaults) {
            guard !records.isEmpty || !adopted.isEmpty else {
                defaults.removeObject(forKey: key)
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(self) else { return }
            defaults.set(data, forKey: key)
        }

        mutating func evictOldest() {
            let overflow = records.count - SubtitleTimingMemory.maxEntries
            guard overflow > 0 else { return }
            let oldest = records.sorted { ($0.value.updated, $0.key) < ($1.value.updated, $1.key) }.prefix(overflow)
            for (key, _) in oldest { records.removeValue(forKey: key) }
        }

        mutating func markAdopted(_ release: String) {
            guard !adopted.contains(release) else { return }
            adopted.append(release)
            let overflow = adopted.count - SubtitleTimingMemory.maxEntries
            if overflow > 0 { adopted.removeFirst(overflow) }
        }
    }
}
