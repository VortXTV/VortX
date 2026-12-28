import CryptoKit
import Foundation

/// A literal list, applied only after cue parsing and layout-run composition. Never rewrite a
/// subtitle file, its timing/reference data, the source track or a contribution.
struct SceneCaptionMask: Equatable, Sendable {
    private let words: Set<String>

    init(_ list: [String] = []) {
        words = Set(list.compactMap(Self.word).map(Self.fold))
    }

    var isEmpty: Bool { words.isEmpty }

    static func fold(_ text: String) -> String {
        text.replacingOccurrences(of: "’", with: "'")
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private static func joins(_ c: Character) -> Bool { c == "'" || c == "’" }
    private static func body(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    static func word(_ raw: String) -> String? {
        guard raw.utf8.count <= 256 else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard value.utf8.count <= 128, value.count <= 40,
              value.first.map(body) == true, value.last.map(body) == true,
              value.contains(where: { $0.isLetter || $0.isNumber }),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var joined = false
        for c in value {
            guard body(c) || (!joined && joins(c)) else { return nil }
            joined = joins(c)
        }
        return value
    }

    private func matches(_ text: String) -> [NSRange] {
        guard !isEmpty else { return [] }
        var result: [NSRange] = []
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard Self.body(text[cursor]) else { text.formIndex(after: &cursor); continue }
            let start = cursor
            repeat {
                text.formIndex(after: &cursor)
                if cursor < text.endIndex, Self.joins(text[cursor]) {
                    let next = text.index(after: cursor)
                    if next < text.endIndex, Self.body(text[next]) { cursor = next }
                }
            } while cursor < text.endIndex && Self.body(text[cursor])
            if text[start..<cursor].utf8.count <= 256, words.contains(Self.fold(String(text[start..<cursor]))) {
                result.append(NSRange(start..<cursor, in: text))
            }
        }
        return result
    }

    func display(_ text: String) -> String {
        guard !isEmpty else { return text }
        return display(NSAttributedString(string: text)).string
    }

    func display(_ text: NSAttributedString) -> NSAttributedString {
        let ranges = matches(text.string)
        guard !ranges.isEmpty else { return text }
        let masked = NSMutableAttributedString(attributedString: text)
        for range in ranges.reversed() { masked.replaceCharacters(in: range, with: "•••") }
        return masked
    }
}

struct SceneCareSettings: Equatable, Codable, Sendable {
    enum Action: String, Codable, CaseIterable, Sendable { case warn, mute, skip }

    struct Span: Identifiable, Codable, Equatable, Sendable {
        var id = UUID()
        var start, end: Int
        var action: Action

        func contains(_ t: Double) -> Bool { Double(start) <= t && t < Double(end) }
    }

    var enabled = false
    var maskWords = false
    private(set) var spans: [Span] = []
    private(set) var words: [String] = []
    var empty: Bool { spans.isEmpty && words.isEmpty }
    var captionMask: SceneCaptionMask { SceneCaptionMask(maskWords ? words : []) }

    static func seconds(_ input: String) -> Int? {
        guard input.utf8.count <= 16 else { return nil }
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var result = 0
        for (i, field) in parts.enumerated() {
            guard field.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(field),
                  number <= 604800, i == 0 || number < 60 else { return nil }
            result = result * 60 + number
            guard result <= 604800 else { return nil }
        }
        return result
    }

    static func clock(_ t: Int) -> String {
        String(format: "%lld:%02lld:%02lld", t / 3600, t / 60 % 60, t % 60)
    }

    @discardableResult mutating func put(_ span: Span, duration: Double) -> Bool {
        var list = spans.filter { $0.id != span.id }
        list.append(span)
        list.sort { $0.start < $1.start }
        guard Self.valid(list, duration: duration) else { return false }
        spans = list
        return true
    }

    @discardableResult mutating func addWord(_ value: String) -> Bool {
        guard words.count < 32, let word = SceneCaptionMask.word(value),
              !words.contains(where: { SceneCaptionMask.fold($0) == SceneCaptionMask.fold(word) }) else { return false }
        words.append(word)
        return true
    }

    fileprivate mutating func restoreWord(_ word: String, at index: Int) -> Bool {
        guard addWord(word) else { return false }
        words.removeLast()
        words.insert(word, at: min(index, words.count))
        return true
    }

    fileprivate mutating func remove(_ span: Span) { spans.removeAll { $0 == span } }
    fileprivate mutating func removeWord(_ word: String) { words.removeAll { $0 == word } }

    private static func valid(_ spans: [Span], duration: Double) -> Bool {
        guard duration.isFinite, duration > 0, duration <= 604800,
              spans.count <= 64, Set(spans.map(\.id)).count == spans.count else { return false }
        var previous = 0
        for span in spans {
            guard previous <= span.start, span.start < span.end,
                  Double(span.end) <= duration - (span.action == .skip ? 2 : 0) else { return false }
            previous = span.end
        }
        return true
    }

    func valid(duration: Double) -> Bool {
        Self.valid(spans, duration: duration) && words.count <= 32 &&
            words.allSatisfy { SceneCaptionMask.word($0) == $0 } &&
            Set(words.map(SceneCaptionMask.fold)).count == words.count
    }
}

/// All edits are provisional until Save. Undo restores only the removed entry, keeping
/// subsequent changes to unrelated switches, words and spans.
struct SceneCareDraft {
    var settings: SceneCareSettings
    private enum Removed { case word(String, Int), span(SceneCareSettings.Span) }
    private var removed: [Removed] = []
    var canUndo: Bool { !removed.isEmpty }

    init(settings: SceneCareSettings) { self.settings = settings }

    mutating func remove(_ span: SceneCareSettings.Span) {
        guard settings.spans.contains(span) else { return }
        removed.append(.span(span))
        settings.remove(span)
    }

    mutating func removeWord(_ word: String) {
        guard let i = settings.words.firstIndex(of: word) else { return }
        removed.append(.word(word, i))
        settings.removeWord(word)
    }

    @discardableResult mutating func undo() -> Bool {
        guard let last = removed.last else { return false }
        switch last {
        case .word(let word, let i): guard settings.restoreWord(word, at: i) else { return false }
        case .span(let span): guard settings.put(span, duration: 604800) else { return false }
        }
        removed.removeLast()
        return true
    }
}

/// Only an explicit edit makes a record. A key commits to the unmodified identifiers,
/// the exact release description and source runtime. No title, locator or playhead is stored.
struct SceneCareTitle: Equatable {
    let id: String
    let duration: Int

    init?(type: String, library: String, video: String, season: Int?, episode: Int?,
          release: String, duration: Double) {
        guard duration.isFinite, (1...604800).contains(duration),
              [library, video, release].allSatisfy({ value in
                  guard value.utf8.count <= 8192 else { return false }
                  let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                  return !text.isEmpty && text.lowercased() != "unknown"
              }) else { return nil }
        switch type {
        case "movie": guard season == nil, episode == nil else { return nil }
        case "series", "anime": guard let season, season >= 0, let episode, episode > 0 else { return nil }
        default: return nil
        }
        self.duration = Int(duration)
        let parts = [type, library, video, String(season ?? -1), String(episode ?? -1), release, String(self.duration)]
        let bytes = parts.map { String($0.utf8.count) + ":" + $0 }.joined()
        id = Data(SHA256.hash(data: Data(bytes.utf8))).base64EncodedString()
    }
}

@MainActor struct SceneCareStore {
    private struct Book: Codable {
        let stamp: String
        var titles: [String: SceneCareSettings] = [:]
    }

    static let prefix = "vortx.local.sceneCare.v1."
    let key: String
    private let stamp: String
    private let defaults: UserDefaults

    init(profile: UUID, stamp: String, defaults: UserDefaults = .standard) {
        key = Self.prefix + profile.uuidString
        self.stamp = stamp
        self.defaults = defaults
    }

    private func book() -> Book? {
        guard !stamp.isEmpty else { return nil }
        guard let stored = defaults.object(forKey: key) else { return Book(stamp: stamp) }
        guard let data = stored as? Data, data.count <= 128 * 1024,
              let saved = try? JSONDecoder().decode(Book.self, from: data),
              saved.stamp == stamp, saved.titles.count <= 128 else { return nil }
        return saved
    }

    func read(_ title: SceneCareTitle) -> SceneCareSettings? {
        guard let book = book() else { return nil }
        let rules = book.titles[title.id] ?? SceneCareSettings()
        return rules.valid(duration: Double(title.duration)) ? rules : nil
    }

    func write(_ settings: SceneCareSettings, title: SceneCareTitle, replacing old: SceneCareSettings) -> Bool {
        guard var book = book(), settings.valid(duration: Double(title.duration)),
              (book.titles[title.id] ?? SceneCareSettings()) == old else { return false }
        book.titles[title.id] = settings.empty ? nil : settings
        guard book.titles.count <= 128, let data = try? JSONEncoder().encode(book),
              data.count <= 128 * 1024 else { return false }
        if book.titles.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(data, forKey: key) }
        return read(title) == (settings.empty ? SceneCareSettings() : settings)
    }

    static func forget(_ profile: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + profile.uuidString)
    }

    static func reconcile(retaining ids: Set<UUID>, defaults: UserDefaults = .standard) {
        let keep = Set(ids.map { prefix + $0.uuidString })
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) && !keep.contains(key) {
            defaults.removeObject(forKey: key)
        }
    }

    func discardReplacedBinding() {
        if defaults.object(forKey: key) != nil && book() == nil { defaults.removeObject(forKey: key) }
    }
}

/// One mounted video. A held decision cannot issue repeated jumps while a decoder is
/// seeking or after a failed landing. An explicit choice wins until the viewer exits its span.
struct SceneCareClock {
    enum Effect: Equatable { case none, warning(SceneCareSettings.Action), mute, skip(Double) }
    private var bypass: SceneCareSettings.Span?

    mutating func override(_ settings: SceneCareSettings, at position: Double) {
        bypass = settings.spans.first { $0.contains(position) }
    }

    mutating func seek(to target: Double, rules: SceneCareSettings) {
        guard target.isFinite else { return }
        override(rules, at: target)
    }

    mutating func advance(_ rules: SceneCareSettings, at position: Double, duration: Double, settled: Bool,
                          paused: Bool, blocked: Bool, timeline: SkipTimeline, pending: Bool,
                          canSeek: (Double) -> Bool) -> Effect {
        guard rules.enabled, !blocked, settled, !paused, position.isFinite, position >= 0,
              duration.isFinite, position < duration else { return .none }
        let span = rules.spans.first { $0.contains(position) }
        if let bypass, bypass == span { return .none }
        bypass = nil
        guard let span else {
            if let next = rules.spans.first(where: { Double($0.start) > position && Double($0.start) - position <= 5 }) {
                return .warning(next.action)
            }
            return .none
        }
        guard Double(span.end) <= duration else { return .none }
        switch span.action {
        case .warn: return .warning(.warn)
        case .mute: return .mute
        case .skip:
            let end = Double(span.end)
            guard end <= duration - 2, !pending, !timeline.hasIncompleteCache,
                  !timeline.segments.contains(where: { $0.start <= end && $0.end > position }),
                  !timeline.protectedScenes.contains(where: { $0.lowerBound < end && $0.upperBound > position }),
                  !timeline.protectedScenes.isEmpty || !timeline.holdsAdvance(at: position),
                  canSeek(end) else { return .warning(.warn) }
            bypass = span
            return .skip(end)
        }
    }
}
