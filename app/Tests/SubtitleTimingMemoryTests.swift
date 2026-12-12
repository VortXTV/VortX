import Foundation

// Executable contract for the saved hand timings (design 5.9, task A3): the device-local value
// `vortx.subtitleTiming.v3.<profile id>`, the subtitle timing key, the one-time adoption of the older
// per-release delay and the settings sync exclusion. Every check runs on a private defaults file that the
// runner names inside its own temporary build folder (SUBTITLE_TIMING_MEMORY_DEFAULTS, an absolute path),
// emptied before and after each group; the app's own saved data and the user's preferences folder are never
// touched. No player, engine or network. Called from SubtitleTimingMathTests.main
// (scripts/test-subtitle-timing-core.sh).

private typealias C = SubtitleTimingContract

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: @autoclosure () -> String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name())")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

// MARK: - Fixtures

private struct MemoryContractFile: Decodable {
    struct Persistence: Decodable {
        struct LegacyKeys: Decodable { let apple: String }
        let nativeKeyPrefix: String
        let synced: Bool
        let recordFields: [String]
        let legacyKeys: LegacyKeys
    }
    let persistence: Persistence
}

private enum Fixture {
    /// The older per-release store (`SubtitleOffsetMemory`), read only by this wave.
    static let legacyStoreKey = "vortx.subtitleOffsetMemory.v2"
    /// The fixed owner profile id every account shares (`UserProfile.ownerID`).
    static let owner = "00000000-0000-0000-0000-00000000A11C"
    static let second = "5B0E6A4C-3C1D-4F7B-9E2A-0D7C1B2A3F4E"

    static let release = scope("imdb:tt0903747:1:1", "1a2b3c4d5e6f")
    static let otherRelease = scope("imdb:tt0903747:1:1", "0f0e0d0c0b0a")
    static let otherTitle = scope("imdb:tt0111161", "1a2b3c4d5e6f")
    static let a = key(release, "addon:3f2a9c1d")
    static let b = key(release, "pool:4821")

    static func scope(_ contentKey: String, _ fingerprint: String) -> SubtitleTimingScope {
        guard let value = SubtitleTimingScope(contentKey: contentKey, releaseFingerprint: fingerprint) else {
            fatalError("fixture scope is invalid: \(contentKey) \(fingerprint)")
        }
        return value
    }

    static func key(_ scope: SubtitleTimingScope, _ subtitleKey: String) -> SubtitleTimingKey {
        guard let value = SubtitleTimingKey(scope: scope, subtitleKey: subtitleKey) else {
            fatalError("fixture key is invalid: \(subtitleKey)")
        }
        return value
    }

    static func record(_ hand: Double, _ base: SubtitleTimingRecord.BaseKind = .none, ratio: String? = nil,
                       shift: Int64 = 0, folded: Bool = false) -> SubtitleTimingRecord {
        SubtitleTimingRecord(handSeconds: hand, baseKind: base, ratioId: ratio, baseShiftMs: shift, folded: folded)
    }

    static func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    /// Writes the older store the way 0.5.7 does: `{ "<content>|<release>": { seconds, updated } }`.
    static func writeLegacy(_ values: [SubtitleTimingScope: Double], to defaults: UserDefaults) {
        var map: [String: [String: Double]] = [:]
        for (scope, seconds) in values { map[scope.storageKey] = ["seconds": seconds, "updated": 1_700_000_000] }
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]) else {
            fatalError("legacy fixture did not encode")
        }
        defaults.set(data, forKey: legacyStoreKey)
    }

    /// The saved timing values in the suite, by defaults key.
    static func memoryKeys(_ defaults: UserDefaults) -> Set<String> {
        Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("vortx.subtitleTiming") })
    }

    static func storedObject(_ defaults: UserDefaults, profile: String) -> [String: Any] {
        guard let data = defaults.data(forKey: C.MEMORY_KEY_PREFIX + profile),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

/// The private defaults file the runner named; nil when it named none, and then no group runs.
@MainActor private var defaultsPath: String?

/// A fresh, empty suite for one group; emptied again afterwards so nothing outlives the run.
@MainActor private func withDefaults(_ body: (UserDefaults) -> Void) {
    guard let path = defaultsPath, let defaults = UserDefaults(suiteName: path) else {
        check("the test defaults file opens", false)
        return
    }
    defaults.removePersistentDomain(forName: path)
    check("the test defaults file starts empty", Fixture.memoryKeys(defaults).isEmpty
        && defaults.object(forKey: Fixture.legacyStoreKey) == nil)
    body(defaults)
    defaults.removePersistentDomain(forName: path)
}

// MARK: - Runner

enum SubtitleTimingMemoryTests {
    /// Runs the saved timing checks; returns this file's check counts.
    @MainActor static func run(contractData: Data, repositoryRoot: URL) throws -> (checks: Int, failures: Int) {
        let contract = try JSONDecoder().decode(MemoryContractFile.self, from: contractData)
        // A path-named suite keeps its file at that path, inside the runner's temporary build folder.
        let path = ProcessInfo.processInfo.environment["SUBTITLE_TIMING_MEMORY_DEFAULTS"] ?? ""
        let preferences = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences").path
        guard path.hasPrefix("/"), !path.hasPrefix(preferences) else {
            check("the runner names a private defaults file (SUBTITLE_TIMING_MEMORY_DEFAULTS)", false)
            return (checks, failures)
        }
        defaultsPath = path

        group("saved timing keys mirror the shared contract") { checkContractKeys(contract.persistence) }
        group("subtitle timing keys admit only the contract key forms") { checkKeyForms() }
        group("a saved record reads back exactly, with the contract's fields") { checkRoundTrip(contract.persistence) }
        group("an explicit zero is a kept hand value") { checkExplicitZero() }
        group("saved values stay on the grid and inside the bounds") { checkBounds() }
        group("forgetting a record leaves every other record") { checkForget() }
        group("two files, two releases and two profiles never share a record") { checkIsolation() }
        group("the oldest record is evicted past the per-profile limit") { checkEviction() }
        group("a malformed saved value reads as empty and is replaced on the next save") { checkMalformed() }
        group("only a canonical profile id is stored, under the prefix plus that id") { checkProfileKeys() }
        group("a removed value is gone at once: nothing is cached") { checkNoCache() }
        group("an older delay is adopted once per release and left in place") { checkLegacyAdoption() }
        group("an older delay never lands on a release already timed in this version") { checkAdoptionAfterTiming() }
        group("an adopted delay shows as the viewer's timing with the way back") { checkAdoptedShowsAsHand() }
        group("settings sync keeps saved hand timings on the device") { checkSettingsSync(repositoryRoot) }
        return (checks, failures)
    }

    // MARK: Contract

    @MainActor private static func checkContractKeys(_ persistence: MemoryContractFile.Persistence) {
        check("prefix is the contract's", C.MEMORY_KEY_PREFIX == persistence.nativeKeyPrefix)
        check("saved timings are never synced", persistence.synced == false)
        check("the older store is the contract's Apple legacy key", persistence.legacyKeys.apple == Fixture.legacyStoreKey)
        check("storage key is the prefix plus the profile id",
              SubtitleTimingMemory.storageKey(profile: Fixture.owner) == C.MEMORY_KEY_PREFIX + Fixture.owner)
        check("the per-profile limit is the contract's", SubtitleTimingMemory.maxEntries == C.MEMORY_MAX_ENTRIES)
    }

    // MARK: Keys

    @MainActor private static func checkKeyForms() {
        let release = Fixture.release
        for subtitleKey in ["addon:3f2a9c1d", "pool:4821", "file:9e107d9d372bb6826bd81d3542a419d6", "embedded:pt-BR:7c4a8d09"] {
            let key = SubtitleTimingKey(scope: release, subtitleKey: subtitleKey)
            check("\(subtitleKey) is admitted", key?.subtitleKey == subtitleKey && key?.scope == release)
        }
        let refused = [
            "", " addon:3f2a", "addon:3f2a ", "addon:", "pool:", "file:", "embedded:", "subtitle:3f2a", "Addon:3f2a",
            "addon:https://example.com/subs/a.srt", "addon:/private/var/a.srt", "addon:3f 2a", "addon:3f\n2a",
            "addon:3f2a?token=1", "pool:" + String(repeating: "7", count: 200),
        ]
        for subtitleKey in refused {
            check("\(subtitleKey.debugDescription) is refused", SubtitleTimingKey(scope: release, subtitleKey: subtitleKey) == nil)
        }
        let joined = Fixture.scope("imdb:tt0903747|x", "1a2b3c4d5e6f")
        check("a scope that could collide with another in storage is refused",
              SubtitleTimingKey(scope: joined, subtitleKey: "addon:3f2a") == nil)
        let joinedRelease = Fixture.scope("imdb:tt0903747", "1a2b|3c4d")
        check("a release that could collide with another in storage is refused",
              SubtitleTimingKey(scope: joinedRelease, subtitleKey: "addon:3f2a") == nil)
        check("keys of one scope differ by subtitle", Fixture.a != Fixture.b)
        check("keys of one subtitle differ by release",
              Fixture.key(Fixture.otherRelease, "addon:3f2a9c1d") != Fixture.a)
    }

    // MARK: Records

    @MainActor private static func checkRoundTrip(_ persistence: MemoryContractFile.Persistence) {
        withDefaults { defaults in
            let records: [(SubtitleTimingKey, SubtitleTimingRecord)] = [
                (Fixture.a, Fixture.record(1.5)),
                (Fixture.b, Fixture.record(-2.3, .ratio, ratio: "r25_23976")),
                (Fixture.key(Fixture.release, "file:9e107d9d"), Fixture.record(0.4, .automatic, shift: 1800)),
                (Fixture.key(Fixture.release, "embedded:en:7c4a"), Fixture.record(3.1, .none, shift: 1200, folded: true)),
            ]
            for (key, record) in records {
                SubtitleTimingMemory.save(record, for: key, profile: Fixture.owner, defaults: defaults, now: Fixture.date(1))
            }
            for (key, record) in records {
                check("\(key.subtitleKey) reads back", SubtitleTimingMemory.record(for: key, profile: Fixture.owner,
                                                                                    defaults: defaults) == record)
            }
            check("one value per profile, nothing else written",
                  Fixture.memoryKeys(defaults) == [C.MEMORY_KEY_PREFIX + Fixture.owner])

            let stored = Fixture.storedObject(defaults, profile: Fixture.owner)
            let saved = (stored["records"] as? [String: [String: Any]]) ?? [:]
            check("every saved record is in the value", saved.count == records.count)
            let ratioFields = saved.values.first { $0["ratioId"] != nil }.map { Set($0.keys) }
            check("a ratio record carries exactly the contract's fields", ratioFields == Set(persistence.recordFields))
            check("every record carries its update time",
                  saved.values.allSatisfy { ($0["updated"] as? Double) == Fixture.date(1).timeIntervalSince1970 })
            check("no raw address is stored", !String(decoding: defaults.data(forKey: C.MEMORY_KEY_PREFIX
                + Fixture.owner) ?? Data(), as: UTF8.self).contains("://"))
        }
    }

    @MainActor private static func checkExplicitZero() {
        withDefaults { defaults in
            let zero = Fixture.record(0)
            SubtitleTimingMemory.save(zero, for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            check("an explicit original timing is kept", SubtitleTimingMemory.record(for: Fixture.a,
                profile: Fixture.owner, defaults: defaults) == zero)
            let negativeZero = Fixture.record(-0.04)
            SubtitleTimingMemory.save(negativeZero, for: Fixture.b, profile: Fixture.owner, defaults: defaults)
            check("a value that rounds to zero is kept as zero", SubtitleTimingMemory.record(for: Fixture.b,
                profile: Fixture.owner, defaults: defaults)?.handTenths == 0)
        }
    }

    @MainActor private static func checkBounds() {
        withDefaults { defaults in
            func saved(_ record: SubtitleTimingRecord) -> SubtitleTimingRecord? {
                SubtitleTimingMemory.save(record, for: Fixture.a, profile: Fixture.owner, defaults: defaults)
                return SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            }
            check("an off-grid value is saved on the grid", saved(Fixture.record(1.26)) == Fixture.record(1.3))
            check("the hand bound is kept", saved(Fixture.record(-120)) == Fixture.record(-120))
            let kept = Fixture.record(2.5)
            _ = saved(kept)
            check("a value past the hand bound is not saved", saved(Fixture.record(120.1)) == kept)
            check("a non-finite value is not saved", saved(Fixture.record(.nan)) == kept
                && saved(Fixture.record(.infinity)) == kept)
            check("a ratio record without a known ratio is not saved",
                  saved(Fixture.record(1, .ratio, ratio: "r30_25")) == kept && saved(Fixture.record(1, .ratio)) == kept)
            check("a shift past the engine bound is not saved",
                  saved(Fixture.record(1, .automatic, shift: C.ALIGN_MAX_ABS_OFFSET_MS + 1)) == kept)
            check("a ratio id outside a ratio record is dropped",
                  saved(Fixture.record(1, .none, ratio: "r25_24")) == Fixture.record(1, .none))
            check("the engine shift bound is kept",
                  saved(Fixture.record(1, .automatic, shift: -C.ALIGN_MAX_ABS_OFFSET_MS))
                  == Fixture.record(1, .automatic, shift: -C.ALIGN_MAX_ABS_OFFSET_MS))
        }
    }

    @MainActor private static func checkForget() {
        withDefaults { defaults in
            SubtitleTimingMemory.save(Fixture.record(1), for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            SubtitleTimingMemory.save(Fixture.record(2), for: Fixture.b, profile: Fixture.owner, defaults: defaults)
            SubtitleTimingMemory.save(nil, for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            check("the forgotten record is gone",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults) == nil)
            check("the other record stays",
                  SubtitleTimingMemory.record(for: Fixture.b, profile: Fixture.owner, defaults: defaults) == Fixture.record(2))
            SubtitleTimingMemory.save(nil, for: Fixture.b, profile: Fixture.owner, defaults: defaults)
            check("an empty value is removed, not kept as an empty blob", Fixture.memoryKeys(defaults).isEmpty)
            SubtitleTimingMemory.save(nil, for: Fixture.b, profile: Fixture.owner, defaults: defaults)
            check("forgetting a missing record writes nothing", Fixture.memoryKeys(defaults).isEmpty)
        }
    }

    @MainActor private static func checkIsolation() {
        withDefaults { defaults in
            let otherReleaseA = Fixture.key(Fixture.otherRelease, Fixture.a.subtitleKey)
            let otherTitleA = Fixture.key(Fixture.otherTitle, Fixture.a.subtitleKey)
            SubtitleTimingMemory.save(Fixture.record(1.5), for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            check("another file of the same release reads nothing",
                  SubtitleTimingMemory.record(for: Fixture.b, profile: Fixture.owner, defaults: defaults) == nil)
            check("the same file in another release reads nothing",
                  SubtitleTimingMemory.record(for: otherReleaseA, profile: Fixture.owner, defaults: defaults) == nil)
            check("the same file and release of another title reads nothing",
                  SubtitleTimingMemory.record(for: otherTitleA, profile: Fixture.owner, defaults: defaults) == nil)
            check("another profile reads nothing",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.second, defaults: defaults) == nil)
            SubtitleTimingMemory.save(Fixture.record(-0.7), for: Fixture.b, profile: Fixture.owner, defaults: defaults)
            SubtitleTimingMemory.save(Fixture.record(4), for: Fixture.a, profile: Fixture.second, defaults: defaults)
            check("each file keeps its own value",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults) == Fixture.record(1.5)
                  && SubtitleTimingMemory.record(for: Fixture.b, profile: Fixture.owner, defaults: defaults) == Fixture.record(-0.7))
            check("each profile keeps its own value",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.second, defaults: defaults) == Fixture.record(4))
        }
    }

    @MainActor private static func checkEviction() {
        withDefaults { defaults in
            let limit = SubtitleTimingMemory.maxEntries
            let keys = (0...limit).map { Fixture.key(Fixture.release, "pool:\($0)") }
            for (index, key) in keys.dropLast().enumerated() {
                SubtitleTimingMemory.save(Fixture.record(1), for: key, profile: Fixture.owner, defaults: defaults,
                                          now: Fixture.date(Double(index)))
            }
            func has(_ key: SubtitleTimingKey) -> Bool {
                SubtitleTimingMemory.record(for: key, profile: Fixture.owner, defaults: defaults) != nil
            }
            check("the limit itself is kept", keys.dropLast().allSatisfy(has))
            // Saving the oldest again makes it the newest, so the second oldest goes when one more arrives.
            SubtitleTimingMemory.save(Fixture.record(2), for: keys[0], profile: Fixture.owner, defaults: defaults,
                                      now: Fixture.date(Double(limit)))
            check("re-saving an existing record adds nothing", keys.dropLast().allSatisfy(has))
            SubtitleTimingMemory.save(Fixture.record(3), for: keys[limit], profile: Fixture.owner, defaults: defaults,
                                      now: Fixture.date(Double(limit + 1)))
            check("one past the limit evicts the oldest", !has(keys[1]))
            check("the refreshed and the new record stay", has(keys[0]) && has(keys[limit]))
            check("every other record stays", keys[2..<limit].allSatisfy(has))
            let stored = Fixture.storedObject(defaults, profile: Fixture.owner)
            check("the value holds exactly the limit", (stored["records"] as? [String: Any])?.count == limit)
            check("another profile's records are not counted",
                  SubtitleTimingMemory.record(for: keys[1], profile: Fixture.second, defaults: defaults) == nil)
        }
    }

    @MainActor private static func checkMalformed() {
        let profileKey = C.MEMORY_KEY_PREFIX + Fixture.owner
        let malformed: [(String, Any)] = [
            ("bytes that are not JSON", Data("not json".utf8)),
            ("a JSON list", Data("[1,2,3]".utf8)),
            ("records of the wrong type", Data(#"{"records":[1],"adopted":"x"}"#.utf8)),
            ("a string instead of bytes", "a string"),
            ("a number instead of bytes", 42),
        ]
        for (name, value) in malformed {
            withDefaults { defaults in
                defaults.set(value, forKey: profileKey)
                check("\(name) reads as empty",
                      SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults) == nil)
                SubtitleTimingMemory.save(Fixture.record(1.5), for: Fixture.a, profile: Fixture.owner, defaults: defaults)
                check("\(name) is replaced on the next save",
                      SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults)
                      == Fixture.record(1.5))
            }
        }
        withDefaults { defaults in
            SubtitleTimingMemory.save(Fixture.record(1.5), for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            SubtitleTimingMemory.save(Fixture.record(2.5), for: Fixture.b, profile: Fixture.owner, defaults: defaults)
            guard let data = defaults.data(forKey: profileKey),
                  var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var records = object["records"] as? [String: [String: Any]],
                  let bKey = records.first(where: { ($0.value["handSeconds"] as? Double) == 2.5 })?.key else {
                check("the saved value has the expected shape", false)
                return
            }
            records[bKey]?["baseKind"] = "later"
            records["unreadable"] = ["handSeconds": "x"]
            object["records"] = records
            guard let edited = try? JSONSerialization.data(withJSONObject: object) else { return }
            defaults.set(edited, forKey: profileKey)
            check("one unreadable record does not hide the others",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults) == Fixture.record(1.5))
            check("the unreadable record reads as absent",
                  SubtitleTimingMemory.record(for: Fixture.b, profile: Fixture.owner, defaults: defaults) == nil)
        }
    }

    @MainActor private static func checkProfileKeys() {
        withDefaults { defaults in
            for profile in ["", "default", Fixture.owner.lowercased(), " " + Fixture.owner, Fixture.owner + "\n"] {
                SubtitleTimingMemory.save(Fixture.record(1), for: Fixture.a, profile: profile, defaults: defaults)
                check("\(profile.debugDescription) stores nothing", Fixture.memoryKeys(defaults).isEmpty)
                check("\(profile.debugDescription) has no storage key", SubtitleTimingMemory.storageKey(profile: profile) == nil)
            }
            SubtitleTimingMemory.save(Fixture.record(1), for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            check("a lower-case id never reads the canonical id's record",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner.lowercased(), defaults: defaults) == nil)
            SubtitleTimingMemory.save(Fixture.record(2), for: Fixture.a, profile: Fixture.second, defaults: defaults)
            let keys = Fixture.memoryKeys(defaults)
            check("one value per profile", keys == [C.MEMORY_KEY_PREFIX + Fixture.owner, C.MEMORY_KEY_PREFIX + Fixture.second])
            // The rule DevicePlaybackMemory.purge(profileID:) applies to a listed prefix: prefix plus the id.
            for profile in [Fixture.owner, Fixture.second] {
                let owned = keys.filter { $0.hasPrefix(C.MEMORY_KEY_PREFIX + profile) }
                check("a profile purge of \(profile) matches only its own value", owned == [C.MEMORY_KEY_PREFIX + profile])
            }
            check("an account purge of the prefix matches every value", keys.allSatisfy { $0.hasPrefix(C.MEMORY_KEY_PREFIX) })
        }
    }

    @MainActor private static func checkNoCache() {
        withDefaults { defaults in
            SubtitleTimingMemory.save(Fixture.record(1), for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            defaults.removeObject(forKey: C.MEMORY_KEY_PREFIX + Fixture.owner)
            check("a purged record is not read back",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults) == nil)
            SubtitleTimingMemory.save(Fixture.record(2), for: Fixture.b, profile: Fixture.owner, defaults: defaults)
            check("the next save does not restore a purged record",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults) == nil)
        }
    }

    // MARK: Legacy adoption

    @MainActor private static func checkLegacyAdoption() {
        withDefaults { defaults in
            let otherA = Fixture.key(Fixture.otherRelease, Fixture.a.subtitleKey)
            Fixture.writeLegacy([Fixture.release: 1.5, Fixture.otherRelease: -0.7], to: defaults)
            let legacyBefore = defaults.data(forKey: Fixture.legacyStoreKey)
            func adopt(_ scope: SubtitleTimingScope, _ key: SubtitleTimingKey,
                       _ profile: String = Fixture.owner) -> SubtitleTimingRecord? {
                SubtitleTimingMemory.adoptLegacy(scope: scope, into: key, profile: profile, defaults: defaults)
            }
            func read(_ key: SubtitleTimingKey, _ profile: String = Fixture.owner) -> SubtitleTimingRecord? {
                SubtitleTimingMemory.record(for: key, profile: profile, defaults: defaults)
            }

            check("the older value is read for its full scope",
                  SubtitleOffsetMemory.legacyValue(for: Fixture.release, defaults: defaults) == 1.5)
            check("a key of another release adopts nothing", adopt(Fixture.otherRelease, Fixture.a) == nil && read(Fixture.a) == nil)
            check("an unknown profile adopts nothing", adopt(Fixture.release, Fixture.a, "default") == nil)

            let adopted = adopt(Fixture.release, Fixture.a)
            check("the first subtitle adopts the value as a plain hand value", adopted == Fixture.record(1.5))
            check("and it is saved", read(Fixture.a) == Fixture.record(1.5))
            check("a second subtitle of the release adopts nothing", adopt(Fixture.release, Fixture.b) == nil && read(Fixture.b) == nil)
            SubtitleTimingMemory.save(nil, for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            check("going back to automatic is not undone by a second adoption",
                  adopt(Fixture.release, Fixture.a) == nil && read(Fixture.a) == nil)
            check("another release adopts its own value once", adopt(Fixture.otherRelease, otherA) == Fixture.record(-0.7)
                && adopt(Fixture.otherRelease, otherA) == nil)
            check("another profile adopts the release once of its own",
                  adopt(Fixture.release, Fixture.b, Fixture.second) == Fixture.record(1.5)
                  && adopt(Fixture.release, Fixture.a, Fixture.second) == nil)

            let marker = Fixture.storedObject(defaults, profile: Fixture.owner)["adopted"] as? [String]
            check("the release marker lives in the same per-profile value",
                  Set(marker ?? []) == [Fixture.release.storageKey, Fixture.otherRelease.storageKey])
            check("nothing but the per-profile values is written",
                  Fixture.memoryKeys(defaults) == [C.MEMORY_KEY_PREFIX + Fixture.owner, C.MEMORY_KEY_PREFIX + Fixture.second])
            check("the older entry is left in place, byte for byte",
                  legacyBefore != nil && defaults.data(forKey: Fixture.legacyStoreKey) == legacyBefore)

            let fresh = Fixture.scope("imdb:tt0111161", "aaaaaaaaaaaa")
            let freshA = Fixture.key(fresh, "addon:5e5e")
            check("a release with no older value adopts nothing", adopt(fresh, freshA) == nil && read(freshA) == nil)
            Fixture.writeLegacy([Fixture.release: 1.5, Fixture.otherRelease: -0.7, fresh: 2], to: defaults)
            check("an older value that arrives later is adopted by the next mount", adopt(fresh, freshA) == Fixture.record(2))

            let zero = Fixture.scope("imdb:tt0111161", "bbbbbbbbbbbb")
            let far = Fixture.scope("imdb:tt0111161", "cccccccccccc")
            Fixture.writeLegacy([zero: 0, far: 150], to: defaults)
            check("an older zero is not adopted", adopt(zero, Fixture.key(zero, "addon:1")) == nil)
            check("an older value past the bound is not adopted", adopt(far, Fixture.key(far, "addon:1")) == nil)
        }
        withDefaults { defaults in
            defaults.set(Data("not json".utf8), forKey: Fixture.legacyStoreKey)
            check("a malformed older store adopts nothing",
                  SubtitleTimingMemory.adoptLegacy(scope: Fixture.release, into: Fixture.a, profile: Fixture.owner,
                                                   defaults: defaults) == nil)
            check("and is left as it was", defaults.data(forKey: Fixture.legacyStoreKey) == Data("not json".utf8))
        }
    }

    @MainActor private static func checkAdoptionAfterTiming() {
        withDefaults { defaults in
            Fixture.writeLegacy([Fixture.release: 1.5], to: defaults)
            SubtitleTimingMemory.save(Fixture.record(0.4), for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            check("a subtitle with its own record adopts nothing",
                  SubtitleTimingMemory.adoptLegacy(scope: Fixture.release, into: Fixture.a, profile: Fixture.owner,
                                                   defaults: defaults) == nil)
            check("its record is unchanged",
                  SubtitleTimingMemory.record(for: Fixture.a, profile: Fixture.owner, defaults: defaults) == Fixture.record(0.4))
            check("another subtitle of a release already timed adopts nothing",
                  SubtitleTimingMemory.adoptLegacy(scope: Fixture.release, into: Fixture.b, profile: Fixture.owner,
                                                   defaults: defaults) == nil)
            SubtitleTimingMemory.save(nil, for: Fixture.a, profile: Fixture.owner, defaults: defaults)
            check("nor later, once that timing is gone",
                  SubtitleTimingMemory.adoptLegacy(scope: Fixture.release, into: Fixture.b, profile: Fixture.owner,
                                                   defaults: defaults) == nil)
        }
    }

    @MainActor private static func checkAdoptedShowsAsHand() {
        withDefaults { defaults in
            Fixture.writeLegacy([Fixture.release: 1.5], to: defaults)
            let context = SubtitleTimingContext(settingOn: true, communityGate: true, playerCanCheck: true,
                                                delayAvailable: true, postsCommunity: true)
            let adopted = SubtitleTimingMemory.adoptLegacy(scope: Fixture.release, into: Fixture.a,
                                                           profile: Fixture.owner, defaults: defaults)
            var machine = SubtitleTimingMachine(context: context)
            let effects = machine.apply(.mount(SubtitleTimingMount(subtitleKey: Fixture.a.subtitleKey, kind: .addon,
                                                                   eligible: true, record: adopted)))
            check("the adopted value is applied on mount", effects.contains(.applyDelay(1.5)))
            check("no automatic attempt starts", !effects.contains { if case .startAttempt = $0 { true } else { false } })
            check("the first status line is the viewer's timing",
                  machine.statusText == C.ST_HAND.filled(d: "+1.5") && adopted.map { machine.state == .hand($0) } == true)
            check("the way back to automatic is offered at once",
                  machine.rows(settingOn: true, delayAvailable: true, externalActive: true).contains(.backToAutomatic))
        }
    }

    // MARK: Settings sync

    @MainActor private static func checkSettingsSync(_ root: URL) {
        let url = root.appendingPathComponent("app/SourcesShared/SettingsBackup.swift")
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            check("SettingsBackup.swift is readable at \(url.path)", false)
            return
        }
        func section(_ start: String, _ end: String) -> String {
            guard let from = source.range(of: start),
                  let to = source.range(of: end, range: from.upperBound..<source.endIndex) else { return "" }
            return String(source[from.lowerBound..<to.lowerBound])
        }
        let prefixes = section("static let deviceLocalKeyPrefixes: [String] = [", "\n    ]")
        check("the saved timing prefix is a device-local prefix", prefixes.contains("\"\(C.MEMORY_KEY_PREFIX)\","))
        let syncable = section("static func isSyncable(_ key: String) -> Bool {", "\n    }")
        check("isSyncable still excludes every device-local prefix",
              syncable.contains("&& !deviceLocalKeyPrefixes.contains { key.hasPrefix($0) }"))
        check("the older store still rides the settings blob (removing it would delete 0.5.7 delays)",
              !source.contains("\"\(Fixture.legacyStoreKey)\""))
    }
}
