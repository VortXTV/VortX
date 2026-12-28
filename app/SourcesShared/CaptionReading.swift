import Combine
import Foundation

/// Apple's word tokenizer supplies contextual Mandarin readings on device. A glyph it
/// cannot read stays in the original caption and never becomes a made-up glossary entry.
enum CaptionReading {
    struct Word: Codable, Hashable, Identifiable, Sendable {
        let han: String
        let pinyin: String
        var id: Self { self }

        var valid: Bool {
            !han.isEmpty && han.utf8.count <= 64 && han.unicodeScalars.allSatisfy(\.properties.isIdeographic)
                && !pinyin.isEmpty && pinyin.utf8.count <= 128 && pinyin.unicodeScalars.allSatisfy {
                    switch $0.value {
                    case 97...122, 0x00e0...0x00ff, 0x0100...0x024f, 0x0300...0x036f, 0x27, 0x2019: true
                    default: false
                    }
                }
        }
    }

    struct Line: Equatable, Sendable {
        let words: [Word]
        let pinyin: String
        let partial: Bool
    }

    static func line(_ caption: String?, language: String) -> Line? {
        guard let caption, !caption.isEmpty, caption.utf8.count <= 2048,
              caption.unicodeScalars.count <= 512 else { return nil }
        let tag = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .prefix { $0 != "-" && $0 != "_" }
        guard ["", "und", "unknown", "mul", "zh", "chi", "zho", "cmn", "yue", "chs", "cht", "chinese",
               "mandarin", "cantonese", "simplified chinese", "traditional chinese", "chinese (simplified)",
               "chinese (traditional)", "中文", "简体中文", "繁體中文"].contains(tag),
              !caption.unicodeScalars.contains(where: {
                  switch $0.value {
                  case 0x1100...0x11ff, 0x3040...0x30ff, 0x3130...0x318f, 0x31f0...0x31ff,
                       0xa960...0xa97f, 0xac00...0xd7ff, 0xff66...0xffdc, 0x1b000...0x1b16f: true
                  default: false
                  }
              }) else { return nil }
        let ideographs = caption.unicodeScalars.filter(\.properties.isIdeographic).count
        guard ideographs > 0 else { return nil }

        // The zh_CN lexicon recognizes many more multi-character traditional terms in
        // simplified form. Only use that projection where source ranges still line up.
        let simplified = caption.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false)
        let text = simplified.flatMap { converted in
            converted.utf16.count == caption.utf16.count ? converted : nil
        } ?? caption
        guard let tokenizer = CFStringTokenizerCreate(nil, text as CFString, CFRangeMake(0, text.utf16.count),
                    kCFStringTokenizerUnitWord, Locale(identifier: "zh_CN") as CFLocale) else { return nil }
        var words: [Word] = [], seen = Set<Word>(), readings: [String] = []
        var covered = 0
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            guard !Task.isCancelled else { return nil }
            let extent = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard let range = Range(NSRange(location: extent.location, length: extent.length), in: caption),
                  caption[range].unicodeScalars.allSatisfy(\.properties.isIdeographic),
                  let raw = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer,
                            kCFStringTokenizerAttributeLatinTranscription) as? String else { continue }
            // The tokenizer sometimes spells ü as v plus a combining tone mark.
            let pinyin = raw.lowercased().replacingOccurrences(of: "v", with: "ü", options: .literal)
                .precomposedStringWithCanonicalMapping
            let word = Word(han: String(caption[range]), pinyin: pinyin)
            guard word.valid else { continue }
            covered += word.han.unicodeScalars.count
            readings.append(pinyin)
            if seen.insert(word).inserted { words.append(word) }
        }
        guard !words.isEmpty else { return nil }
        return Line(words: words, pinyin: readings.joined(separator: " "), partial: covered != ideographs)
    }
}

/// Only individual, explicitly chosen words persist. The owning device stamp must
/// match at both read and write, including when two accounts share the owner profile ID.
@MainActor struct CaptionGlossary {
    static let limit = 200
    let key: String
    private let owner: String

    init(key: String, owner: String) {
        self.key = key
        self.owner = owner
    }

    func words(in defaults: UserDefaults = .standard) -> [CaptionReading.Word]? {
        guard defaults.string(forKey: DevicePlaybackMemory.ownerKey) == owner else { return nil }
        guard let data = defaults.data(forKey: key) else { return defaults.object(forKey: key) == nil ? [] : nil }
        guard data.count <= 64 * 1024,
              let words = try? JSONDecoder().decode([CaptionReading.Word].self, from: data),
              words.count <= Self.limit, words.allSatisfy(\.valid), Set(words).count == words.count else { return nil }
        return words
    }

    func set(_ word: CaptionReading.Word, saved: Bool, in defaults: UserDefaults = .standard) -> [CaptionReading.Word]? {
        guard word.valid, var result = words(in: defaults) else { return nil }
        if result.contains(word) == saved { return result }
        if saved {
            guard result.count < Self.limit else { return nil }
            result.insert(word, at: 0)
        } else { result.removeAll { $0 == word } }
        if result.isEmpty { defaults.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(result) { defaults.set(data, forKey: key) }
        else { return nil }
        return words(in: defaults) == result ? result : nil
    }
}

/// The surface drives this with accepted media-clock samples. It never changes the
/// player, the primary subtitle or its delay. Only a changed line needs tokenization.
@MainActor final class CaptionReadingPlayback: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var pinyin: String?
    @Published private(set) var companion: String?
    @Published private(set) var hasCompanion = false
    @Published private(set) var delayTenths = 0
    private let renderer = SubtitleCueRenderer()
    @Published private(set) var maskRevision = 0
    private(set) var mask: @MainActor (String) -> String
    private var previousText: String?
    private var previousLanguage = ""
    private var generation = 0
    private(set) var work: Task<Void, Never>?

    init(mask: @escaping @MainActor (String) -> String = { $0 }) { self.mask = mask }

    func updateMask(_ newMask: @escaping @MainActor (String) -> String) {
        mask = newMask
        clearLine()
        companion = nil
        maskRevision &+= 1
    }

    func setPinyin(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        clearLine()
    }

    func use(_ cues: [SubtitleCue]) {
        guard !cues.isEmpty else { return }
        removeCompanion()
        renderer.load(cues: cues)
        hasCompanion = renderer.hasCues
    }

    func adjust(tenths: Int) {
        delayTenths = min(1200, max(-1200, delayTenths + tenths))
        renderer.offset = Double(delayTenths) / 10
    }

    func removeCompanion() {
        renderer.clear()
        renderer.offset = 0
        delayTenths = 0
        hasCompanion = false
        companion = nil
    }

    func refresh(clock: Double, language: String, hasNativeSecond: Bool, read: () -> String?) {
        let next = hasCompanion && !hasNativeSecond ? renderer.activeText(atClock: clock).map(mask) : nil
        if companion != next { companion = next }
        guard enabled else { return }
        guard !hasNativeSecond, let text = read(), !text.isEmpty, text.utf8.count <= 2048 else {
            if previousText != nil { clearLine() }
            return
        }
        guard previousText != text || previousLanguage != language else { return }
        clearLine()
        previousText = text
        previousLanguage = language
        let revision = generation
        work = Task { [weak self] in
            let result = await CaptionReading.read(text, language: language)
            guard !Task.isCancelled, let self, generation == revision else { return }
            pinyin = result.map { mask($0.pinyin) }
        }
    }

    func clearLine() {
        generation &+= 1
        work?.cancel()
        work = nil
        previousText = nil
        if pinyin != nil { pinyin = nil }
    }

    func retire() {
        setPinyin(false)
        removeCompanion()
    }
}

extension CaptionReading {
    static func read(_ text: String, language: String) async -> Line? {
        let task = Task.detached(priority: .userInitiated) { line(text, language: language) }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}
