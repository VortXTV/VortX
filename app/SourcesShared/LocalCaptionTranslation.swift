import Foundation
#if canImport(Translation) && (os(iOS) || os(macOS))
import Translation
#endif

/// The model only receives plain lines. IDs are scoped to this one operation, never to a viewer or title.
enum LocalCaptionTranslation {
    enum Failure: Error { case unavailable, invalid }
    typealias Line = (key: Int, text: String)

    static func validate(_ cues: [SubtitleTimedCue]) throws {
        var size = 0
        guard (1...SubtitleTimingContract.LINE_LIST_MAX_CUES).contains(cues.count) else { throw Failure.invalid }
        for cue in cues {
            try Task.checkCancellation()
            size += cue.text.utf8.count
            guard size <= 1_048_576, cue.startMs >= 0, cue.startMs < cue.endMs,
                  cue.endMs <= SubtitleTimingContract.CUE_TIMELINE_MAX_MS,
                  cue.endMs - cue.startMs <= 120_000, valid(cue.text) else { throw Failure.invalid }
        }
    }

    private static func valid(_ text: String) -> Bool {
        text.utf8.count <= 4096 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            text.unicodeScalars.allSatisfy { $0 == "\n" || ($0 != "\u{fffd}" && !CharacterSet.controlCharacters.contains($0)) }
    }

    static func translate(_ cues: [SubtitleTimedCue], permits: @Sendable () -> Bool,
                          batch: ([Line]) async throws -> [(Int, String)]) async throws -> [SubtitleTimedCue] {
        guard permits() else { throw CancellationError() }
        try validate(cues)
        var result: [SubtitleTimedCue] = []
        var bytes = 0
        for base in stride(from: 0, to: cues.count, by: 16) {
            guard !Task.isCancelled, permits() else { throw CancellationError() }
            let range = base..<min(base + 16, cues.count)
            let replies = try await batch(range.map { ($0, cues[$0].text) })
            guard !Task.isCancelled, permits() else { throw CancellationError() }
            var byID: [Int: String] = [:]
            guard replies.count <= range.count else { throw Failure.invalid }
            for (key, text) in replies {
                guard range.contains(key), byID[key] == nil else { throw Failure.invalid }
                byID[key] = text
            }
            // A missing line leaves a gap. Every following cue keeps its own start and end.
            for index in range {
                guard let text = byID[index], !text.isEmpty else { continue }
                bytes += text.utf8.count
                guard bytes <= 2_097_152, valid(text) else { throw Failure.invalid }
                let cue = cues[index]
                result.append(.init(startMs: cue.startMs, endMs: cue.endMs, text: text))
            }
        }
        guard !result.isEmpty else { throw Failure.invalid }
        return result
    }

    #if canImport(Translation) && (os(iOS) || os(macOS))
    @available(iOS 26, macOS 26, *)
    static func languages() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    @available(iOS 26, macOS 26, *)
    static func installed(_ cues: [SubtitleTimedCue], from source: Locale.Language, to target: Locale.Language,
                          permits: @escaping @Sendable () -> Bool) async throws -> [SubtitleTimedCue] {
        guard source != target, !Task.isCancelled, permits(),
              await LanguageAvailability().status(from: source, to: target) == .installed,
              !Task.isCancelled, permits() else { throw Failure.unavailable }
        let session = TranslationSession(installedSource: source, target: target)
        defer { session.cancel() }
        guard !session.canRequestDownloads, await session.isReady else { throw Failure.unavailable }
        return try await translate(cues, permits: permits) { lines in
            let requests = lines.map {
                TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.key))
            }
            return try await session.translations(from: requests).map { reply in
                guard let key = reply.clientIdentifier.flatMap(Int.init) else { throw Failure.invalid }
                return (key, reply.targetText)
            }
        }
    }
    #endif
}
