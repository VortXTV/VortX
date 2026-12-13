import Foundation

/// What a player found inside one exact file after it opened it: its audio tracks (language, channel count, Atmos
/// or DTS:X), its subtitle languages and its Dolby Vision profile. A release name only claims these; a file that
/// played shows them. Device-local and never synced (`VerifiedTrackFactsStore`).
///
/// Readings are normalised the same way on every platform (the shared fixture
/// `test/fixtures/verified-track-facts-v1.json`, also read by Android): languages take the canonical base code the
/// audio-language policy compares with, an undetermined tag says nothing, channel counts and Dolby Vision profiles
/// outside a sane range are left out, a track that says nothing is dropped, and a track another track of the same
/// file says more about folds into it, in place. Facts about one file only accumulate: a later player that cannot
/// see a track does not take it away.
struct VerifiedTrackFacts: Codable, Equatable, Sendable {
    /// An object-based audio format the decoder named, never the release name.
    enum Immersive: String, Codable, Sendable {
        case atmos
        case dtsX = "dtsx"
    }

    /// One audio track as the file holds it. Saved with short field names: the store keeps hundreds of files in
    /// the app's defaults, which are small on Apple TV.
    struct Audio: Codable, Equatable, Hashable, Sendable {
        /// Canonical base language (`en`, `ja`), nil when the track carried no usable tag.
        var language: String?
        /// Channel count: 2 for stereo, 6 for 5.1, 8 for 7.1. Nil when the player did not say.
        var channels: Int?
        var immersive: Immersive?

        private enum CodingKeys: String, CodingKey {
            case language = "l", channels = "c", immersive = "i"
        }

        init(language: String?, channels: Int?, immersive: Immersive?) {
            self.language = language
            self.channels = channels
            self.immersive = immersive
        }

        /// A value this build cannot read (a later immersive format, say) is left out of the track; the rest of
        /// the track is kept.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            language = try? container.decodeIfPresent(String.self, forKey: .language)
            channels = try? container.decodeIfPresent(Int.self, forKey: .channels)
            immersive = try? container.decodeIfPresent(Immersive.self, forKey: .immersive)
        }

        /// Says nothing at all: no language, no channel count, no immersive format.
        var isEmpty: Bool { language == nil && channels == nil && immersive == nil }

        /// Whether `other` is the same track with at least as much said about it, and more.
        func folds(into other: Audio) -> Bool {
            self != other && language == other.language
                && (channels == nil || channels == other.channels)
                && (immersive == nil || immersive == other.immersive)
        }
    }

    /// One exact file: a torrent's info hash with the index of the file inside it, or an NZB's own hash. A torrent
    /// with no file index names no exact file (a season pack holds many), so it has no key.
    struct FileKey: Hashable, Sendable, CustomStringConvertible {
        let rawValue: String

        private init(rawValue: String) { self.rawValue = rawValue }

        var description: String { rawValue }

        /// `bt:<40 lowercase hex>:<file index>`. A base32 info hash (as some magnet links carry it) is read as
        /// the same hash in hex.
        static func torrent(infoHash: String, fileIndex: Int?) -> FileKey? {
            guard let fileIndex, fileIndex >= 0, let hash = hexInfoHash(infoHash) else { return nil }
            return FileKey(rawValue: "bt:\(hash):\(fileIndex)")
        }

        /// `nzb:<lowercase hex>`: the NZB's md5 an add-on names, or the post hash the engine names. Never a link,
        /// which can carry an indexer key.
        static func nzb(hash: String) -> FileKey? {
            let value = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard (32...128).contains(value.count), value.allSatisfy(isASCIIHex) else { return nil }
            return FileKey(rawValue: "nzb:\(value)")
        }

        /// A saved key read back: only a key in the exact form this build writes.
        static func saved(_ raw: String) -> FileKey? {
            let key: FileKey?
            if raw.hasPrefix("nzb:") {
                key = nzb(hash: String(raw.dropFirst(4)))
            } else {
                let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
                key = parts.count == 3 && parts[0] == "bt" && parts[2].allSatisfy(isASCIIDigit) && parts[2].count <= 6
                    ? torrent(infoHash: String(parts[1]), fileIndex: Int(parts[2]))
                    : nil
            }
            return key?.rawValue == raw ? key : nil
        }

        private static let base32Alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")

        private static func hexInfoHash(_ raw: String) -> String? {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value.count == 40, value.allSatisfy(isASCIIHex) { return value }
            guard value.count == 32 else { return nil }
            var bytes: [UInt8] = []
            var buffer = 0
            var bits = 0
            for character in value {
                guard let digit = base32Alphabet.firstIndex(of: character) else { return nil }
                buffer = (buffer << 5) | digit
                bits += 5
                if bits >= 8 {
                    bits -= 8
                    bytes.append(UInt8((buffer >> bits) & 0xFF))
                }
                buffer &= (1 << bits) - 1
            }
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// What a player reports after it opened a file, before it is normalised.
    struct Reading: Sendable, Equatable {
        struct Audio: Sendable, Equatable {
            /// The track's language tag as the player gives it (`eng`, `en-US`, `und`).
            var language: String?
            var channels: Int?
            var immersive: Immersive?

            init(language: String?, channels: Int?, immersive: Immersive?) {
                self.language = language
                self.channels = channels
                self.immersive = immersive
            }
        }

        var audio: [Audio]
        /// Each subtitle track's language tag, in the file's order.
        var subtitleLanguages: [String?]
        var dolbyVisionProfile: Int?

        init(audio: [Audio] = [], subtitleLanguages: [String?] = [], dolbyVisionProfile: Int? = nil) {
            self.audio = audio
            self.subtitleLanguages = subtitleLanguages
            self.dolbyVisionProfile = dolbyVisionProfile
        }
    }

    static let maxAudioTracks = 12
    static let maxSubtitleLanguages = 24
    static let channelRange = 1...32
    static let dolbyVisionProfileRange = 1...99

    /// The file's audio tracks, in the order they were first seen.
    var audio: [Audio]
    /// The file's subtitle languages, canonical, each once, in the order first seen.
    var subtitleLanguages: [String]
    var dolbyVisionProfile: Int?
    /// When the latest reading of this file was taken (Unix seconds): the store's recency order.
    var verifiedAt: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case audio = "a", subtitleLanguages = "s", dolbyVisionProfile = "dv", verifiedAt = "t"
    }

    private init(audio: [Audio], subtitleLanguages: [String], dolbyVisionProfile: Int?, verifiedAt: TimeInterval) {
        self.audio = audio
        self.subtitleLanguages = subtitleLanguages
        self.dolbyVisionProfile = dolbyVisionProfile
        self.verifiedAt = verifiedAt
    }

    /// The facts in one reading, nil when it holds nothing usable.
    init?(reading: Reading, at: TimeInterval) {
        let raw = VerifiedTrackFacts(
            audio: reading.audio.map { Audio(language: $0.language, channels: $0.channels, immersive: $0.immersive) },
            subtitleLanguages: reading.subtitleLanguages.compactMap { $0 },
            dolbyVisionProfile: reading.dolbyVisionProfile, verifiedAt: at)
        guard let facts = raw.sanitised() else { return nil }
        self = facts
    }

    /// A saved entry: the track lists must be lists and the time must be there; single values that cannot be read
    /// are left out. The store sanitises what it reads before it uses it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        audio = try container.decodeIfPresent([Audio].self, forKey: .audio) ?? []
        subtitleLanguages = try container.decodeIfPresent([String].self, forKey: .subtitleLanguages) ?? []
        dolbyVisionProfile = try? container.decodeIfPresent(Int.self, forKey: .dolbyVisionProfile)
        verifiedAt = try container.decode(TimeInterval.self, forKey: .verifiedAt)
    }

    /// The audio languages, each once, in track order.
    var audioLanguages: [String] { Self.distinct(audio.compactMap(\.language)) }
    /// The most channels any audio track carries.
    var maxChannels: Int? { audio.compactMap(\.channels).max() }
    var hasAtmos: Bool { audio.contains { $0.immersive == .atmos } }
    var hasDTSX: Bool { audio.contains { $0.immersive == .dtsX } }

    /// This file's facts with a newer reading of the same file: every track either saw, the newer Dolby Vision
    /// profile when it named one, and the newer time.
    func merged(with newer: VerifiedTrackFacts) -> VerifiedTrackFacts {
        VerifiedTrackFacts(
            audio: audio + newer.audio, subtitleLanguages: subtitleLanguages + newer.subtitleLanguages,
            dolbyVisionProfile: newer.dolbyVisionProfile ?? dolbyVisionProfile, verifiedAt: newer.verifiedAt
        ).sanitised() ?? newer
    }

    /// Normalised, folded and capped; nil when nothing usable is left or the time is not a time.
    func sanitised() -> VerifiedTrackFacts? {
        guard verifiedAt.isFinite else { return nil }
        let tracks = audio.map {
            Audio(language: Self.canonicalLanguage($0.language),
                  channels: $0.channels.flatMap { Self.channelRange.contains($0) ? $0 : nil },
                  immersive: $0.immersive)
        }.filter { !$0.isEmpty }
        let facts = VerifiedTrackFacts(
            audio: Array(Self.folded(tracks).prefix(Self.maxAudioTracks)),
            subtitleLanguages: Array(Self.distinct(subtitleLanguages.compactMap(Self.canonicalLanguage))
                .prefix(Self.maxSubtitleLanguages)),
            dolbyVisionProfile: dolbyVisionProfile.flatMap { Self.dolbyVisionProfileRange.contains($0) ? $0 : nil },
            verifiedAt: verifiedAt)
        let isEmpty = facts.audio.isEmpty && facts.subtitleLanguages.isEmpty && facts.dolbyVisionProfile == nil
        return isEmpty ? nil : facts
    }

    // MARK: Normalising what players report

    private static let unknownLanguages: Set<String> = ["", "und", "unknown", "mul", "zxx"]

    /// Canonical base language, the form the audio-language policy compares with; nil for an empty or
    /// undetermined tag, and for anything whose base is not a two or three letter code. A full name such as
    /// `german` is refused rather than cut down to its first letters, which would record a wrong language.
    static func canonicalLanguage(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        guard !unknownLanguages.contains(base), isLanguageCode(base) else { return nil }
        let code = AudioLanguagePolicy.canonical(trimmed)
        guard !unknownLanguages.contains(code), isLanguageCode(code) else { return nil }
        return code
    }

    /// Two or three ASCII lower case letters.
    private static func isLanguageCode(_ text: String) -> Bool {
        (2...3).contains(text.count) && text.allSatisfy { $0.asciiValue.map { (97...122).contains($0) } ?? false }
    }

    /// A channel layout as a decoder names it (`5.1(side)`, `7.1`, `5.1.4`, `stereo`, `6ch`) as a channel count.
    static func channels(fromLayout layout: String) -> Int? {
        let text = layout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var count: Int?
        switch text {
        case "mono": count = 1
        case "stereo": count = 2
        default:
            let head = text.prefix { $0 != "(" }.trimmingCharacters(in: .whitespaces)
            let parts = head.split(separator: ".", omittingEmptySubsequences: false)
            if (2...3).contains(parts.count), parts.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(isASCIIDigit) }) {
                count = parts.compactMap { Int($0) }.reduce(0, +)
            } else {
                let digits = head.prefix(while: isASCIIDigit)
                let unit = head.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
                if (1...2).contains(digits.count), ["ch", "channel", "channels"].contains(unit) { count = Int(digits) }
            }
        }
        return count.flatMap { channelRange.contains($0) ? $0 : nil }
    }

    /// Atmos or DTS:X from what the decoder names: codec, codec profile, MIME type. Pass those, never a track's
    /// free-text title, which is the release's claim.
    static func immersive(fromDescriptors descriptors: [String]) -> Immersive? {
        let text = descriptors.joined(separator: " ").lowercased()
        if ["atmos", "joc", "ec+3"].contains(where: { text.contains($0) }) { return .atmos }
        if ["dts:x", "dts-x", "dtsx", "dts.uhd"].contains(where: { text.contains($0) }) { return .dtsX }
        return nil
    }

    private static let dolbyVisionCodecs: Set<String> = ["dvhe", "dvh1", "dvav", "dva1", "dav1"]

    /// The Dolby Vision profile in a codec string (`dvhe.08.06` is profile 8), nil when it names none.
    static func dolbyVisionProfile(fromCodec codec: String) -> Int? {
        let parts = codec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, dolbyVisionCodecs.contains(String(parts[0])), (1...2).contains(parts[1].count),
              parts[1].allSatisfy(isASCIIDigit), let profile = Int(parts[1]),
              dolbyVisionProfileRange.contains(profile) else { return nil }
        return profile
    }

    // MARK: Helpers

    /// Each track that folds into a fuller one is replaced, in place, by the first fullest track it folds into;
    /// then each track is kept once.
    private static func folded(_ tracks: [Audio]) -> [Audio] {
        let fullest = tracks.filter { track in !tracks.contains { track.folds(into: $0) } }
        var seen = Set<Audio>()
        var out: [Audio] = []
        for track in tracks {
            let kept = fullest.first { track == $0 || track.folds(into: $0) } ?? track
            if seen.insert(kept).inserted { out.append(kept) }
        }
        return out
    }

    private static func distinct(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

private func isASCIIDigit(_ character: Character) -> Bool {
    character.asciiValue.map { (48...57).contains($0) } ?? false
}

private func isASCIIHex(_ character: Character) -> Bool {
    character.asciiValue.map { (48...57).contains($0) || (97...102).contains($0) } ?? false
}

/// This device's verified track facts, one entry per exact file, kept in the app's defaults (`storeKey`) and never
/// synced: `SettingsBackup.deviceLocalKeys` keeps the key on this device.
///
/// Bounded: at most `capacity` files, the least recently played first out. A file is played again when a player
/// opens it again and records its reading, which also refreshes its place. Reading facts never writes.
///
/// Account-scoped through the device playback memory: `DevicePlaybackMemory` forgets the saved value at every
/// account boundary (sign-out, another account adopting the device, a launch that finds another owner) and drops
/// this store's in-memory view with it (`forgetAll`). Facts belong to the account, not to one profile, so deleting
/// a profile keeps them.
///
/// Thread-safe. Reads never touch storage, and no thread ever waits on a save while holding the store's lock: a
/// defaults write can wait on the main thread (the settings sync observes every change there), which may itself be
/// waiting for this lock to read a source row. Saves run in order on their own queue and write the newest state.
final class VerifiedTrackFactsStore: @unchecked Sendable {
    /// An immutable view for reading many rows at once, off the main thread too.
    struct Snapshot: Sendable, Equatable {
        static let empty = Snapshot(files: [:], revision: 0)
        let files: [String: VerifiedTrackFacts]
        let revision: Int

        var keys: [String] { Array(files.keys) }
        var count: Int { files.count }

        func facts(for key: VerifiedTrackFacts.FileKey) -> VerifiedTrackFacts? { files[key.rawValue] }
    }

    static let shared = VerifiedTrackFactsStore(defaults: .standard)
    static let storeKey = "vortx.verifiedTrackFacts.v1"
    /// Files kept. A typical entry is about 120 bytes, so a full store stays well under 64 KB.
    static let capacity = 300

    private let defaults: UserDefaults
    private let capacity: Int
    /// Guards `files` and `changes` only. Never held across a defaults call.
    private let lock = NSLock()
    private var files: [String: VerifiedTrackFacts]
    private var changes = 0
    private let saver = DispatchQueue(label: "vortx.verifiedTrackFacts.save", qos: .utility)
    /// The revision the last save wrote. Read and written only on `saver`.
    private var savedRevision = 0

    init(defaults: UserDefaults, capacity: Int = VerifiedTrackFactsStore.capacity) {
        self.defaults = defaults
        self.capacity = max(1, capacity)
        files = Self.load(defaults, capacity: max(1, capacity))
    }

    var revision: Int { lock.withLock { changes } }
    var count: Int { lock.withLock { files.count } }

    func snapshot() -> Snapshot {
        lock.withLock { Snapshot(files: files, revision: changes) }
    }

    func facts(for key: VerifiedTrackFacts.FileKey) -> VerifiedTrackFacts? {
        lock.withLock { files[key.rawValue] }
    }

    /// A player opened the file and read its tracks. Merged with what this device already knew about the same
    /// file; a reading with nothing usable changes nothing. Returns whether anything was recorded.
    @discardableResult
    func record(_ reading: VerifiedTrackFacts.Reading, for key: VerifiedTrackFacts.FileKey, now: Date = Date()) -> Bool {
        guard let fresh = VerifiedTrackFacts(reading: reading, at: now.timeIntervalSince1970) else { return false }
        lock.withLock {
            files[key.rawValue] = files[key.rawValue].map { $0.merged(with: fresh) } ?? fresh
            files = Self.trimmed(files, capacity: capacity)
            changes &+= 1
        }
        scheduleSave()
        return true
    }

    /// The account boundary: every file's facts go, in memory at once and from the saved value after any save
    /// already queued, so an older save cannot put back what this removed.
    func forgetAll() {
        lock.withLock {
            files = [:]
            changes &+= 1
        }
        scheduleSave()
    }

    /// Returns once every change made before the call is saved. Suspends instead of blocking a thread; tests use
    /// it before reading the saved value. The app never needs to wait for a save.
    func savesWritten() async {
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            saver.async { finished.resume() }
        }
    }

    private func scheduleSave() {
        saver.async { [self] in
            let (latest, revision) = lock.withLock { (files, changes) }
            guard revision != savedRevision else { return }
            savedRevision = revision
            Self.save(latest, to: defaults)
        }
    }

    /// Keeps the `capacity` most recently played files; equal times keep the lower key, so every platform evicts
    /// the same file.
    private static func trimmed(_ files: [String: VerifiedTrackFacts], capacity: Int) -> [String: VerifiedTrackFacts] {
        guard files.count > capacity else { return files }
        let kept = files.sorted {
            $0.value.verifiedAt != $1.value.verifiedAt ? $0.value.verifiedAt > $1.value.verifiedAt : $0.key < $1.key
        }.prefix(capacity)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    private struct Saved: Encodable {
        let files: [String: VerifiedTrackFacts]
    }

    /// One saved value, or nil when it cannot be read.
    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    private struct SavedLossy: Decodable {
        let files: [String: Lossy<VerifiedTrackFacts>]?
    }

    /// Reads the saved value entry by entry: an entry this build cannot read, or one under a key it would not
    /// write, is dropped and the rest is kept. A value that cannot be read at all starts an empty store, and the
    /// next reading replaces it: losing facts costs one more play, never playback.
    private static func load(_ defaults: UserDefaults, capacity: Int) -> [String: VerifiedTrackFacts] {
        guard let data = defaults.data(forKey: storeKey),
              let saved = try? JSONDecoder().decode(SavedLossy.self, from: data) else { return [:] }
        var files: [String: VerifiedTrackFacts] = [:]
        for (raw, entry) in saved.files ?? [:] {
            guard let key = VerifiedTrackFacts.FileKey.saved(raw), let facts = entry.value?.sanitised() else { continue }
            files[key.rawValue] = facts
        }
        return trimmed(files, capacity: capacity)
    }

    private static func save(_ files: [String: VerifiedTrackFacts], to defaults: UserDefaults) {
        if files.isEmpty {
            defaults.removeObject(forKey: storeKey)
        } else if let data = try? JSONEncoder().encode(Saved(files: files)) {
            defaults.set(data, forKey: storeKey)
        }
    }
}
