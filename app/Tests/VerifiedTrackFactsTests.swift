import Foundation

// Host runner for verified track facts (app/SourcesShared/VerifiedTrackFacts.swift). scripts/test-verified-track-facts.sh
// compiles the real store with the real language policy and runs this against the shared fixture
// (test/fixtures/verified-track-facts-v1.json), which the Android unit test VerifiedTrackFactsTest.kt also reads.
// The first half checks what both platforms must agree on: file keys, normalising, folding, merging, saving and the
// least recently played eviction. The second half checks the Apple store itself on a defaults suite of its own,
// which the script removes again: it survives a restart, reads a damaged saved value entry by entry, forgets
// everything at once without an older save bringing anything back, and stays consistent under concurrent use.

// MARK: - Fixture shape

private struct Fixture: Decodable {
    struct Limits: Decodable { let audioTracks: Int; let subtitleLanguages: Int }
    struct TorrentInput: Decodable { let infoHash: String; let fileIndex: Int? }
    struct NZBInput: Decodable { let hash: String }
    struct FileKeyCase: Decodable { let id: String; let torrent: TorrentInput?; let nzb: NZBInput?; let key: String? }
    struct LanguageCase: Decodable { let raw: String?; let canonical: String? }
    struct LayoutCase: Decodable { let layout: String; let channels: Int? }
    struct ImmersiveCase: Decodable { let descriptors: [String]; let immersive: String? }
    struct DolbyVisionCase: Decodable { let codec: String; let profile: Int? }
    struct AudioInput: Decodable { let language: String?; let channels: Int?; let immersive: String? }
    struct ReadingInput: Decodable { let audio: [AudioInput]; let subtitles: [String?]; let dolbyVisionProfile: Int? }
    struct Expect: Decodable {
        let recorded: Bool?
        let audio: [AudioInput]?
        let subtitleLanguages: [String]?
        let audioLanguages: [String]?
        let maxChannels: Int?
        let hasAtmos: Bool?
        let hasDTSX: Bool?
        let dolbyVisionProfile: Int?
        let verifiedAt: Double?
    }
    struct ReadingCase: Decodable { let id: String; let reading: ReadingInput; let expect: Expect }
    struct TimedReading: Decodable { let at: Double; let reading: ReadingInput }
    struct MergeCase: Decodable { let id: String; let first: TimedReading; let then: TimedReading; let expect: Expect }
    struct Step: Decodable { let key: String; let at: Double; let empty: Bool? }
    struct Eviction: Decodable {
        let id: String
        let capacity: Int
        let reading: ReadingInput
        let empty: ReadingInput
        let steps: [Step]
        let kept: [String]
    }
    struct SavedEntry: Decodable { let id: String; let json: JSONValue; let expect: Expect? }
    struct Saved: Decodable { let entries: [SavedEntry] }

    let schemaVersion: Int
    let storeKey: String
    let capacity: Int
    let limits: Limits
    let fileKeys: [FileKeyCase]
    let languages: [LanguageCase]
    let channelLayouts: [LayoutCase]
    let immersive: [ImmersiveCase]
    let dolbyVision: [DolbyVisionCase]
    let readings: [ReadingCase]
    let merges: [MergeCase]
    let eviction: Eviction
    let saved: Saved
}

/// Any JSON value, kept so a saved entry can be written back out byte for byte as the fixture states it.
private indirect enum JSONValue: Decodable {
    case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    var foundation: Any {
        switch self {
        case let .object(value): return value.mapValues(\.foundation)
        case let .array(value): return value.map(\.foundation)
        case let .string(value): return value
        case let .number(value): return value
        case let .bool(value): return value
        case .null: return NSNull()
        }
    }
}

// MARK: - Helpers

private struct Failures {
    private(set) var lines: [String] = []
    private(set) var checks = 0
    mutating func check<T: Equatable>(_ id: String, _ field: String, _ got: T, _ want: T) {
        checks += 1
        guard got != want else { return }
        lines.append("FAIL \(id) \(field): got \(String(describing: got)) want \(String(describing: want))")
    }
    mutating func expect(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition { lines.append("FAIL \(message)") }
    }
}

private func immersive(_ raw: String?) -> VerifiedTrackFacts.Immersive? {
    raw.flatMap(VerifiedTrackFacts.Immersive.init(rawValue:))
}

private func reading(_ input: Fixture.ReadingInput) -> VerifiedTrackFacts.Reading {
    VerifiedTrackFacts.Reading(
        audio: input.audio.map {
            VerifiedTrackFacts.Reading.Audio(language: $0.language, channels: $0.channels,
                                             immersive: immersive($0.immersive))
        },
        subtitleLanguages: input.subtitles,
        dolbyVisionProfile: input.dolbyVisionProfile)
}

private func audio(_ input: [Fixture.AudioInput]) -> [VerifiedTrackFacts.Audio] {
    input.map { VerifiedTrackFacts.Audio(language: $0.language, channels: $0.channels, immersive: immersive($0.immersive)) }
}

private func describe(_ tracks: [VerifiedTrackFacts.Audio]) -> [String] {
    tracks.map { "\($0.language ?? "-")/\($0.channels.map(String.init) ?? "-")/\($0.immersive?.rawValue ?? "-")" }
}

private func compare(_ failures: inout Failures, _ id: String, _ facts: VerifiedTrackFacts?, _ expect: Fixture.Expect) {
    guard let facts else {
        failures.expect(false, "\(id): no facts, want facts")
        return
    }
    if let want = expect.audio { failures.check(id, "audio", describe(facts.audio), describe(audio(want))) }
    if let want = expect.subtitleLanguages { failures.check(id, "subtitleLanguages", facts.subtitleLanguages, want) }
    if let want = expect.audioLanguages {
        // A reading case states its derived values together, a null maximum included.
        failures.check(id, "audioLanguages", facts.audioLanguages, want)
        failures.check(id, "maxChannels", facts.maxChannels, expect.maxChannels)
    }
    if let want = expect.hasAtmos { failures.check(id, "hasAtmos", facts.hasAtmos, want) }
    if let want = expect.hasDTSX { failures.check(id, "hasDTSX", facts.hasDTSX, want) }
    failures.check(id, "dolbyVisionProfile", facts.dolbyVisionProfile, expect.dolbyVisionProfile)
    if let want = expect.verifiedAt { failures.check(id, "verifiedAt", facts.verifiedAt, want) }
}

private func key(_ raw: String) -> VerifiedTrackFacts.FileKey {
    if raw.hasPrefix("nzb:") { return VerifiedTrackFacts.FileKey.nzb(hash: String(raw.dropFirst(4)))! }
    let parts = raw.split(separator: ":")
    return VerifiedTrackFacts.FileKey.torrent(infoHash: String(parts[1]), fileIndex: Int(parts[2])!)!
}

private let suiteName = "verified-track-facts-tests"

private func freshDefaults(_ name: String = suiteName) -> UserDefaults {
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

// MARK: - Shared fixture

private func runFixture(_ fixture: Fixture, _ failures: inout Failures) async {
    failures.check("fixture", "schemaVersion", fixture.schemaVersion, 1)
    failures.check("store", "storeKey", VerifiedTrackFactsStore.storeKey, fixture.storeKey)
    failures.check("store", "capacity", VerifiedTrackFactsStore.capacity, fixture.capacity)
    failures.check("limits", "audioTracks", VerifiedTrackFacts.maxAudioTracks, fixture.limits.audioTracks)
    failures.check("limits", "subtitleLanguages", VerifiedTrackFacts.maxSubtitleLanguages, fixture.limits.subtitleLanguages)

    for entry in fixture.fileKeys {
        let got: VerifiedTrackFacts.FileKey?
        if let torrent = entry.torrent {
            got = VerifiedTrackFacts.FileKey.torrent(infoHash: torrent.infoHash, fileIndex: torrent.fileIndex)
        } else if let nzb = entry.nzb {
            got = VerifiedTrackFacts.FileKey.nzb(hash: nzb.hash)
        } else {
            got = nil
        }
        failures.check(entry.id, "key", got?.rawValue, entry.key)
    }
    for entry in fixture.languages {
        failures.check("language \(entry.raw.map { "\"\($0)\"" } ?? "nil")", "canonical",
                       VerifiedTrackFacts.canonicalLanguage(entry.raw), entry.canonical)
    }
    for entry in fixture.channelLayouts {
        failures.check("layout \"\(entry.layout)\"", "channels", VerifiedTrackFacts.channels(fromLayout: entry.layout),
                       entry.channels)
    }
    for entry in fixture.immersive {
        failures.check("descriptors \(entry.descriptors)", "immersive",
                       VerifiedTrackFacts.immersive(fromDescriptors: entry.descriptors)?.rawValue, entry.immersive)
    }
    for entry in fixture.dolbyVision {
        failures.check("codec \"\(entry.codec)\"", "profile", VerifiedTrackFacts.dolbyVisionProfile(fromCodec: entry.codec),
                       entry.profile)
    }
    for entry in fixture.readings {
        let facts = VerifiedTrackFacts(reading: reading(entry.reading), at: 1_000)
        failures.check(entry.id, "recorded", facts != nil, entry.expect.recorded ?? true)
        if entry.expect.recorded != false { compare(&failures, entry.id, facts, entry.expect) }
    }
    for entry in fixture.merges {
        let store = VerifiedTrackFactsStore(defaults: freshDefaults())
        let fileKey = key("bt:0123456789abcdef0123456789abcdef01234567:1")
        store.record(reading(entry.first.reading), for: fileKey, now: Date(timeIntervalSince1970: entry.first.at))
        store.record(reading(entry.then.reading), for: fileKey, now: Date(timeIntervalSince1970: entry.then.at))
        compare(&failures, entry.id, store.facts(for: fileKey), entry.expect)
        await store.savesWritten()
    }

    // Eviction: the least recently played file goes first.
    let eviction = fixture.eviction
    let store = VerifiedTrackFactsStore(defaults: freshDefaults(), capacity: eviction.capacity)
    for step in eviction.steps {
        let recorded = store.record(reading(step.empty == true ? eviction.empty : eviction.reading), for: key(step.key),
                                    now: Date(timeIntervalSince1970: step.at))
        failures.check(eviction.id, "recorded \(step.key) at \(step.at)", recorded, step.empty != true)
    }
    failures.check(eviction.id, "kept", store.snapshot().keys.sorted(), eviction.kept.sorted())
    await store.savesWritten()
    let reopened = VerifiedTrackFactsStore(defaults: UserDefaults(suiteName: suiteName)!, capacity: eviction.capacity)
    failures.check(eviction.id, "kept after a restart", reopened.snapshot().keys.sorted(), eviction.kept.sorted())

    // The saved shape both platforms write and read.
    for entry in fixture.saved.entries {
        let defaults = freshDefaults()
        let saved = ["bt:0123456789abcdef0123456789abcdef01234567:1": entry.json.foundation,
                     "bt:0123456789abcdef0123456789abcdef01234567:2": JSONValue.object([
                        "a": .array([.object(["l": .string("en"), "c": .number(2)])]), "s": .array([]), "t": .number(1),
                     ]).foundation]
        let data = try! JSONSerialization.data(withJSONObject: ["files": saved], options: [.sortedKeys])
        defaults.set(data, forKey: VerifiedTrackFactsStore.storeKey)
        let store = VerifiedTrackFactsStore(defaults: defaults)
        let got = store.facts(for: key("bt:0123456789abcdef0123456789abcdef01234567:1"))
        if let expect = entry.expect {
            compare(&failures, "saved: \(entry.id)", got, expect)
        } else {
            failures.check("saved: \(entry.id)", "dropped", got == nil, true)
        }
        failures.check("saved: \(entry.id)", "the other entry is kept",
                       store.facts(for: key("bt:0123456789abcdef0123456789abcdef01234567:2"))?.audioLanguages, ["en"])
    }
}

// MARK: - The Apple store

private let sampleReading = VerifiedTrackFacts.Reading(
    audio: [.init(language: "eng", channels: 6, immersive: .atmos), .init(language: "jpn", channels: 2, immersive: nil)],
    subtitleLanguages: ["eng", "fre"], dolbyVisionProfile: 8)

private func runStore(_ failures: inout Failures) async {
    let fileKey = key("bt:0123456789abcdef0123456789abcdef01234567:4")
    let other = key("nzb:d41d8cd98f00b204e9800998ecf8427e")

    // A restart reads back what was saved, in the shape the fixture states.
    var defaults = freshDefaults()
    var store = VerifiedTrackFactsStore(defaults: defaults)
    failures.expect(store.facts(for: fileKey) == nil && store.count == 0, "a new store holds no facts")
    failures.expect(store.record(sampleReading, for: fileKey, now: Date(timeIntervalSince1970: 50)),
                    "a reading with tracks is recorded")
    let recorded = store.facts(for: fileKey)
    failures.expect(recorded?.audioLanguages == ["en", "ja"] && recorded?.subtitleLanguages == ["en", "fr"]
                        && recorded?.hasAtmos == true && recorded?.dolbyVisionProfile == 8 && recorded?.verifiedAt == 50,
                    "the recorded facts read back at once, normalised")
    failures.expect(store.facts(for: other) == nil, "another file has no facts")
    await store.savesWritten()
    let raw = defaults.data(forKey: VerifiedTrackFactsStore.storeKey).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    failures.expect(raw.contains("\"files\"") && raw.contains("\"bt:0123456789abcdef0123456789abcdef01234567:4\"")
                        && raw.contains("\"l\":\"en\"") && raw.contains("\"i\":\"atmos\"") && raw.contains("\"dv\":8"),
                    "the saved value uses the shared short shape (saved: \(raw))")
    store = VerifiedTrackFactsStore(defaults: UserDefaults(suiteName: suiteName)!)
    failures.expect(store.facts(for: fileKey) == recorded, "a restart reads back the same facts")

    // A damaged saved value costs nothing but itself.
    defaults = freshDefaults()
    defaults.set(Data("not json {{{".utf8), forKey: VerifiedTrackFactsStore.storeKey)
    store = VerifiedTrackFactsStore(defaults: defaults)
    failures.expect(store.count == 0, "a saved value that cannot be read starts an empty store")
    store.record(sampleReading, for: fileKey, now: Date(timeIntervalSince1970: 60))
    await store.savesWritten()
    failures.expect(VerifiedTrackFactsStore(defaults: defaults).facts(for: fileKey)?.verifiedAt == 60,
                    "and the next reading replaces the damaged value")

    // Forgetting everything at once, the account boundary's forget.
    store.record(sampleReading, for: other, now: Date(timeIntervalSince1970: 70))
    let revision = store.revision
    store.forgetAll()
    failures.expect(store.count == 0 && store.facts(for: fileKey) == nil && store.revision != revision,
                    "forgetting drops every file's facts in memory at once")
    await store.savesWritten()
    failures.expect(defaults.object(forKey: VerifiedTrackFactsStore.storeKey) == nil,
                    "and removes the saved value")
    // Saves queued before the forget must not bring anything back: many records, then a forget, with no wait.
    for index in 0..<40 {
        store.record(sampleReading, for: key("bt:0123456789abcdef0123456789abcdef01234567:\(index)"),
                     now: Date(timeIntervalSince1970: 100 + Double(index)))
    }
    store.forgetAll()
    await store.savesWritten()
    failures.expect(defaults.object(forKey: VerifiedTrackFactsStore.storeKey) == nil
                        && VerifiedTrackFactsStore(defaults: defaults).count == 0,
                    "a save queued before the forget does not bring back what it forgot")
    store.record(sampleReading, for: other, now: Date(timeIntervalSince1970: 200))
    failures.expect(store.snapshot().keys.sorted() == [other.rawValue],
                    "a reading after the forget starts from an empty store")
    store.forgetAll()
    await store.savesWritten()

    // Readings from many threads while lists read: nothing lost, nothing over capacity.
    defaults = freshDefaults()
    let busy = VerifiedTrackFactsStore(defaults: defaults, capacity: 64)
    await withTaskGroup(of: Void.self) { group in
        for index in 0..<200 {
            group.addTask {
                let fileKey = VerifiedTrackFacts.FileKey.torrent(
                    infoHash: "fedcba9876543210fedcba9876543210fedcba98", fileIndex: index)!
                busy.record(sampleReading, for: fileKey, now: Date(timeIntervalSince1970: 1_000 + Double(index)))
                _ = busy.snapshot().count
            }
        }
    }
    let kept = busy.snapshot()
    failures.expect(kept.count == 64, "concurrent readings keep exactly the capacity (kept \(kept.count))")
    let newest = (136..<200).map { "bt:fedcba9876543210fedcba9876543210fedcba98:\($0)" }
    failures.expect(Set(kept.keys) == Set(newest), "and the ones kept are the most recently played")
    await busy.savesWritten()
    failures.expect(Set(VerifiedTrackFactsStore(defaults: defaults, capacity: 64).snapshot().keys) == Set(newest),
                    "the last save holds the same files")
    busy.forgetAll()
    await busy.savesWritten()
}

// MARK: - Runner

@main
struct VerifiedTrackFactsTests {
    static func main() async {
        guard CommandLine.arguments.count == 2,
              let data = FileManager.default.contents(atPath: CommandLine.arguments[1]) else {
            print("usage: verified-track-facts <fixture.json>")
            exit(2)
        }
        let fixture: Fixture
        do {
            fixture = try JSONDecoder().decode(Fixture.self, from: data)
        } catch {
            print("FAIL the fixture did not decode: \(error)")
            exit(1)
        }
        var failures = Failures()
        await runFixture(fixture, &failures)
        await runStore(&failures)
        UserDefaults().removePersistentDomain(forName: suiteName)
        for line in failures.lines { print(line) }
        if failures.lines.isEmpty {
            print("VERIFIED_TRACK_FACTS_GREEN (\(failures.checks) checks)")
        } else {
            print("FAILURES: \(failures.lines.count) of \(failures.checks) checks")
            exit(1)
        }
    }
}
