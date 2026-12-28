import Foundation

/// What the reference track told the adapter: how many timings it held and, where the player can say, its
/// language and forced flag. Unknown values are nil, and every rule that needs them fails closed. App-side only:
/// none of it is sent to the engine or anywhere else.
struct SubtitleReferenceFacts: Hashable, Sendable {
    let cueCount: Int
    let language: String?
    let forced: Bool?
}

/// Transport-only adapter for the additive pure native query. It grants no player/account/track
/// authority. Call from the bounded subtitle worker, never from a foreground playback tick.
enum SubtitleReferenceNativeQuery {
    /// Estimate from the COMPLETE external 0...900-second scoring window. The
    /// embedded reference's 0...1080-second envelope retains the original prefix
    /// denominator and covers the native offset/drift search margin; it is not
    /// a replacement scoring window or a crop of the external sidecar. Require
    /// the engine to confirm later cues before applying the opening correction to them.
    static let scoringWindowStartMs: UInt64 = 0
    static let scoringWindowEndMs: UInt64 = 900_000
    static let referenceWindowEndMs: UInt64 = 1_080_000
    private static let verifiedCoverage = "verified_windows_v1"

    struct Timing: Codable, Sendable, Equatable {
        let startMs: UInt64
        let endMs: UInt64
    }

    struct RetimedCue: Decodable, Sendable, Equatable {
        let startMs: UInt64
        let endMs: UInt64
        let text: String
    }

    struct RetimedFile: Sendable {
        let originalJob: UUID
        let srt: Data
        /// The exact validated complete output. Render preparation must consume these owned values,
        /// not round-trip through the ordinary permissive parser (which drops unsupported cues).
        let cues: [RetimedCue]
        let offsetMs: Int64
        let driftPpm: Int32
        let confidence: UInt16
        /// The query starts at zero. Cues after this prefix retain their original timing.
        let correctedCueCount: Int

        init(originalJob: UUID, srt: Data, cues: [RetimedCue], offsetMs: Int64, driftPpm: Int32,
             confidence: UInt16, correctedCueCount: Int? = nil) {
            self.originalJob = originalJob
            self.srt = srt
            self.cues = cues
            self.offsetMs = offsetMs
            self.driftPpm = driftPpm
            self.confidence = confidence
            self.correctedCueCount = correctedCueCount ?? cues.count
        }
    }

    /// The four adapter outcomes (design 5.5). Only `rejected` says the engine looked and found that the pair
    /// does not line up; `invalidInput` and `engineUnavailable` never claim anything about the subtitle.
    enum Outcome: Sendable {
        case aligned(RetimedFile, SubtitleReferenceFacts)
        case rejected(SubtitleReferenceFacts)
        /// The adapter or the engine refused the input itself; nothing was judged.
        case invalidInput
        /// No usable answer: an error reply, an unreadable or oversized reply, a thrown transport error, or an
        /// engine that could not decide (too little or ambiguous evidence, its work budget, its arithmetic).
        case engineUnavailable

        var file: RetimedFile? {
            if case .aligned(let file, _) = self { return file }
            return nil
        }
    }

    /// Engine refusal reasons, read by the minimal rejection decode. Only a confident "these do not line up"
    /// is a rejection, so a subtitle is never marked as not fitting because the evidence was thin or ambiguous.
    static let mismatchReasons: Set<String> = ["low_confidence"]
    /// The engine refused the input before judging it.
    static let inputRefusalReasons: Set<String> = [
        "payload_limit", "invalid_payload", "external_file_limit", "unsupported_or_repaired_file",
        "invalid_external_cues", "too_many_cues", "invalid_retimed_cues", "invalid_options", "invalid_cues",
        "time_range",
    ]

    private struct External: Encodable, Sendable {
        let kind = "srt"
        let text: String
    }
    private struct Payload: Encodable, Sendable {
        let version = 1
        let originalJob: String
        let external: External
        let referenceCues: [Timing]
        let windowStartMs = SubtitleReferenceNativeQuery.scoringWindowStartMs
        let windowEndMs = SubtitleReferenceNativeQuery.scoringWindowEndMs
        let allowDrift = true
        let coveragePolicy = SubtitleReferenceNativeQuery.verifiedCoverage
    }
    private struct Query: Encodable, Sendable {
        let kind = "subtitle_reference"
        let payload: String
    }
    private struct Correction: Decodable, Sendable {
        let offsetMs: Int64
        let driftPpm: Int32
        let confidence: UInt16
        let matched: Int
        let total: Int
    }
    private struct Result: Decodable, Sendable {
        let version: Int
        let status: String
        let originalJob: String
        let coveragePolicy: String
        let correctedCueCount: Int
        let correction: Correction
        let medianResidualMs: UInt64
        let workUsed: UInt32
        let cues: [RetimedCue]
    }
    private struct Reply: Decodable, Sendable {
        let kind: String
        let result: Result
    }
    /// The minimal decode every reply must pass (the recorded rejection carries no job id, correction, cues,
    /// residual or work fields). A job id, when present, must be this query's.
    private struct Status: Decodable, Sendable {
        let version: Int
        let status: String
        let reason: String?
        let originalJob: String?
    }
    private struct StatusReply: Decodable, Sendable {
        let kind: String
        let result: Status
    }

    /// A concrete existing-C/JSON-ABI implementation returning one typed outcome (design 5.5). The reference
    /// language and forced flag are carried into the outcome for the app's own rules and are never sent. Never
    /// emulate drift with repeated sub-delay nudges or claim an old native asset supports this query just
    /// because its seven legacy C symbols link successfully.
    nonisolated static func align(
        externalSRT: Data,
        reference: [Timing],
        originalJob: UUID,
        referenceLanguage: String? = nil,
        referenceForced: Bool? = nil,
        resolve: @Sendable (String) throws -> String = resolveWithEphemeralRuntime
    ) -> Outcome {
        guard !externalSRT.isEmpty, externalSRT.count <= 1024 * 1024,
              let text = String(data: externalSRT, encoding: .utf8),
              (8...1024).contains(reference.count) else { return .invalidInput }
        // Equal-start dialogue and long whole cues are real evidence. Keep every occurrence;
        // the native estimator separately requires independent temporal evidence.
        var previousReferenceStart: UInt64?
        for cue in reference {
            guard cue.startMs < cue.endMs, cue.endMs <= referenceWindowEndMs,
                  previousReferenceStart.map({ cue.startMs >= $0 }) ?? true else { return .invalidInput }
            previousReferenceStart = cue.startMs
        }
        let facts = SubtitleReferenceFacts(cueCount: reference.count, language: referenceLanguage,
                                           forced: referenceForced)
        let encoder = JSONEncoder()
        guard let payload = try? encoder.encode(Payload(
            originalJob: originalJob.uuidString, external: External(text: text), referenceCues: reference
        )), payload.count <= 8 * 1024 * 1024,
              let payloadText = String(data: payload, encoding: .utf8),
              let query = try? encoder.encode(Query(payload: payloadText)),
              query.count <= 16 * 1024 * 1024,
              let queryText = String(data: query, encoding: .utf8) else { return .invalidInput }
        guard let raw = try? resolve(queryText), raw.utf8.count <= 16 * 1024 * 1024 else { return .engineUnavailable }
        let replyData = Data(raw.utf8)
        guard let status = try? JSONDecoder().decode(StatusReply.self, from: replyData),
              status.kind == "subtitle_reference", status.result.version == 1,
              status.result.originalJob.map({ $0 == originalJob.uuidString }) ?? true else { return .engineUnavailable }
        guard status.result.status == "aligned" else {
            guard status.result.status == "rejected", let reason = status.result.reason else { return .engineUnavailable }
            if mismatchReasons.contains(reason) { return .rejected(facts) }
            if inputRefusalReasons.contains(reason) { return .invalidInput }
            return .engineUnavailable
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: replyData),
              reply.result.originalJob == originalJob.uuidString,
              reply.result.coveragePolicy == verifiedCoverage else { return .engineUnavailable }
        let correction = reply.result.correction
        guard correction.offsetMs >= -120_000, correction.offsetMs <= 120_000,
              correction.driftPpm >= -50_000, correction.driftPpm <= 50_000,
              (700...1000).contains(correction.confidence), correction.matched >= 8,
              (8...1024).contains(correction.total), correction.total >= correction.matched,
              correction.confidence == UInt16(correction.matched * 1000 / correction.total),
              reply.result.medianResidualMs <= 150,
              (1...40_000_000).contains(reply.result.workUsed),
              (1...12_000).contains(reply.result.cues.count) else { return .rejected(facts) }
        // A returned cue list the app cannot write back is a broken reply, not evidence about the subtitle.
        guard (1...reply.result.cues.count).contains(reply.result.correctedCueCount),
              let srt = serialize(reply.result.cues) else { return .engineUnavailable }
        return .aligned(RetimedFile(originalJob: originalJob, srt: srt, cues: reply.result.cues,
            offsetMs: correction.offsetMs, driftPpm: correction.driftPpm, confidence: correction.confidence,
            correctedCueCount: reply.result.correctedCueCount), facts)
    }

    /// Empty in-memory runtime only; no hydration, disk checkpoint, migration, account binding or
    /// saved profile is accessed. The resolve entry is pure and the handle closes lexically.
    nonisolated private static func resolveWithEphemeralRuntime(_ query: String) throws -> String {
        let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: "subtitle-reference-query", ownerName: "Subtitle query")
        defer { _ = runtime.close() }
        return try runtime.resolve(query)
    }

    nonisolated private static func serialize(_ cues: [RetimedCue]) -> Data? {
        var result = Data()
        var previous: UInt64?
        for (index, cue) in cues.enumerated() {
            guard cue.endMs <= 91_000_000, cue.startMs < cue.endMs,
                  previous.map({ cue.startMs >= $0 }) ?? true,
                  !cue.text.isEmpty, cue.text.utf8.count <= 16_384, !cue.text.contains("\0") else {
                return nil
            }
            let block = "\(index + 1)\n\(timestamp(cue.startMs)) --> \(timestamp(cue.endMs))\n\(cue.text)\n\n"
            let bytes = Data(block.utf8)
            guard bytes.count <= 8 * 1024 * 1024 - result.count else { return nil }
            result.append(bytes)
            previous = cue.startMs
        }
        return result
    }

    nonisolated private static func timestamp(_ milliseconds: UInt64) -> String {
        String(format: "%02llu:%02llu:%02llu,%03llu", milliseconds / 3_600_000,
               milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }
}
