#if os(iOS) || os(tvOS) || os(macOS)
import Combine
import CoreText
import Foundation
import QuartzCore
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

/// One ceiling for downloaded bytes, bounded local reads, and decoded subtitle parser input.
enum SubtitleFileBudget {
    nonisolated static let maximumBytes = 8 * 1024 * 1024
    nonisolated static let maximumScalars = maximumBytes
}

/// The guarded add-on receipt and the renderer must agree on the text. UTF-16
/// without a mark needs evidence of byte order, not just an even byte count.
enum SubtitleTextDecoder {
    enum Encoding: Sendable, Equatable { case utf8, utf16, isoLatin1 }

    static func decode(_ data: Data) -> (text: String, encoding: Encoding)? {
        guard !data.isEmpty, data.count <= SubtitleFileBudget.maximumBytes else { return nil }
        if data.starts(with: [0xef, 0xbb, 0xbf]) {
            return String(data: data.dropFirst(3), encoding: .utf8).map { ($0, .utf8) }
        }
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            guard data.count.isMultiple(of: 2) else { return nil }
            return String(data: data, encoding: .utf16).map { ($0, .utf16) }
        }
        if let order = unmarkedUTF16(data) {
            return String(data: data, encoding: order).map { ($0, .utf16) }
        }
        guard !data.contains(0) else { return nil }
        if let text = String(data: data, encoding: .utf8) { return (text, .utf8) }
        return String(data: data, encoding: .isoLatin1).map { ($0, .isoLatin1) }
    }

    /// UTF-16 without a mark: subtitle text is mostly digits, punctuation and line breaks, so one byte of nearly
    /// every pair is zero, always on the same side.
    static func unmarkedUTF16(_ data: Data) -> String.Encoding? {
        let sample = [UInt8](data.prefix(1024))
        let pairs = sample.count / 2
        guard data.count % 2 == 0, pairs >= 2 else { return nil }
        let evenZeros = stride(from: 0, to: pairs * 2, by: 2).filter { sample[$0] == 0 }.count
        let oddZeros = stride(from: 1, to: pairs * 2, by: 2).filter { sample[$0] == 0 }.count
        if oddZeros * 2 >= pairs, evenZeros * 10 < pairs { return .utf16LittleEndian }
        if evenZeros * 2 >= pairs, oddZeros * 10 < pairs { return .utf16BigEndian }
        return nil
    }
}

/// One timed subtitle cue: the [start, end] window (media seconds) plus the already-cleaned display text.
struct SubtitleCue: Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    var followsControls = true
}

/// Parses SRT and WebVTT text into `[SubtitleCue]`, and (given an AVPlayer clock time and a manual delay)
/// picks the cue that should be on screen. This is how VortX renders EXTERNAL (add-on / community-pooled) srt/vtt
/// subtitles on the AVPlayer engine: AVFoundation has no API to side-load or time-shift an external SRT, so the
/// app owns parsing + drawing (the same approach Infuse / VLC / Stremio use over their players), and a sub-delay
/// is just an offset applied to the lookup time.
///
/// Threading: created + mutated on the main actor (the engine owns it). Pure value work otherwise; never crashes
/// on malformed input (bad lines are skipped, blank cues dropped).
@MainActor
final class SubtitleCueRenderer {
    /// These are parser and renderer budgets, not format preferences.  They keep a malicious or accidentally
    /// enormous community subtitle from turning one foreground playback tick into unbounded allocation/work.
    nonisolated static let maximumInputBytes = SubtitleFileBudget.maximumBytes
    nonisolated static let maximumInputScalars = SubtitleFileBudget.maximumScalars
    nonisolated static let maximumCueCount = 12_000
    nonisolated static let maximumCueTextScalars = 4_096
    nonisolated static let maximumTimelineSeconds: TimeInterval = 7 * 24 * 60 * 60
    nonisolated static let maximumCueDuration: TimeInterval = 120
    nonisolated static let maximumSimultaneousCues = 3
    static let maximumManualOffset: TimeInterval = 120
    /// Active cues, sorted by start. Empty when no external sub is loaded (the overlay then shows nothing).
    private(set) var cues: [SubtitleCue] = []
    /// Manual sync offset in seconds. Positive pushes subtitles LATER (matches libmpv `sub-delay`): a cue at
    /// media time T is shown when `clock - offset` is inside [start, end], i.e. it appears `offset` seconds later.
    var offset: TimeInterval = 0 {
        didSet {
            if !offset.isFinite { offset = 0 }
            else if offset > Self.maximumManualOffset { offset = Self.maximumManualOffset }
            else if offset < -Self.maximumManualOffset { offset = -Self.maximumManualOffset }
        }
    }

    /// The next cue yet to begin and the bounded set still on screen, both in start order.
    private var searchHint = 0
    private var active: [SubtitleCue] = []
    /// The last shifted lookup time, to detect a backward seek and reset the cursor.
    private var lastLookupTime: TimeInterval = -.infinity

    /// Replace the loaded cues (e.g. after parsing a freshly downloaded file). Resets the search cursor.
    func load(cues newCues: [SubtitleCue]) {
        cues = Self.boundedCues(newCues)
        active.removeAll(keepingCapacity: true)
        searchHint = 0
        lastLookupTime = -.infinity
    }

    /// Drop all cues (external sub turned off / player torn down).
    func clear() {
        cues = []
        active.removeAll()
        searchHint = 0
        lastLookupTime = -.infinity
    }

    var hasCues: Bool { !cues.isEmpty }

    /// The cue text to display at AVPlayer clock time `clock`, or nil when none is active. Applies `offset`, then
    /// finds a cue whose [start, end] contains the shifted time; if two cues overlap, the first in start order wins.
    /// Forward playback visits each cue once. A backward jump resets the cursor before scanning.
    func activeText(atClock clock: TimeInterval) -> String? {
        activeCue(atClock: clock)?.text
    }

    func activeCue(atClock clock: TimeInterval) -> SubtitleCue? {
        guard !cues.isEmpty, clock.isFinite else { return nil }
        let t = clock - offset
        if t < lastLookupTime {
            searchHint = 0
            active.removeAll(keepingCapacity: true)
        }
        lastLookupTime = t
        active.removeAll { $0.end < t }
        while searchHint < cues.count, cues[searchHint].start <= t {
            let cue = cues[searchHint]
            if cue.end >= t { active.append(cue) }
            searchHint += 1
        }
        guard var first = active.first else { return nil }
        // Keep the established inclusive text boundary, but touching endpoints are not an overlap.
        if active.dropFirst().contains(where: { $0.start < first.end && $0.end > t }) {
            first.followsControls = false
        }
        return first
    }

    // MARK: - Parsing

    /// Parse SRT or WebVTT bytes into cues. Format is detected from content (a leading `WEBVTT` header ⇒ VTT),
    /// but the timestamp grammar is unified so a mislabeled file still parses. Returns [] on undecodable data.
    nonisolated static func parse(data: Data) -> [SubtitleCue] {
        guard data.count <= maximumInputBytes, let decoded = SubtitleTextDecoder.decode(data) else { return [] }
        return parse(text: decoded.text)
    }

    /// Parse subtitle TEXT (already decoded) into cues. Robust to CRLF/CR, BOM, WEBVTT headers, NOTE/STYLE/REGION
    /// blocks, numeric SRT indices, and cue identifiers; malformed blocks are skipped, never fatal.
    nonisolated static func parse(text raw: String) -> [SubtitleCue] {
        guard raw.unicodeScalars.count <= maximumInputScalars else { return [] }
        // Normalize newlines and strip a leading BOM so line splitting is predictable across providers.
        var text = raw
        if text.first == "\u{FEFF}" { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        // ASS / SSA (Gap 5): an external add-on `.ass` subtitle used to fail to load entirely on the AVPlayer
        // lane (its grammar has no "-->" timing lines, so the SRT/VTT parser returned []). libmpv renders ASS
        // via libass; the VortX overlay is not libass, so parse the `[Events]` Dialogue lines into plain text
        // cues (override tags flattened). This is TEXT parity (the subtitle now shows), not full styled parity.
        // An existing timed cue may itself quote [Events] and a complete Dialogue row.
        if text.range(of: "[events]", options: .caseInsensitive) != nil {
            var script = false
            text.enumerateLines { rawLine, stop in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.caseInsensitiveCompare("[events]") == .orderedSame {
                    script = true
                    stop = true
                } else if line.hasPrefix("WEBVTT") || parseTiming(line) != nil {
                    stop = true
                }
            }
            if script {
                let assCues = parseASS(text: text)
                if !assCues.isEmpty { return assCues }
            }
        }

        var cues: [SubtitleCue] = []
        // Split into blocks on blank lines; each block is one cue (optionally with an index / id first line).
        let blocks = text.components(separatedBy: "\n\n")
        guard blocks.count <= maximumCueCount * 3 else { return [] }
        for rawBlock in blocks {
            guard cues.count < maximumCueCount else { break }
            let lines = rawBlock.components(separatedBy: "\n")
            // Drop the WEBVTT header and any VTT metadata block (NOTE / STYLE / REGION) wholesale.
            if let first = lines.first {
                let head = first.trimmingCharacters(in: .whitespaces).uppercased()
                if head.hasPrefix("WEBVTT") || head.hasPrefix("NOTE") || head.hasPrefix("STYLE") || head.hasPrefix("REGION") {
                    continue
                }
            }
            // Find the timing line ("start --> end"); everything after it is the cue body. A leading numeric
            // index (SRT) or cue identifier (VTT) sits before it and is ignored.
            guard let timingIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            guard let (start, end, plain) = parseTiming(lines[timingIdx]) else { continue }
            let bodyLines = Array(lines[(timingIdx + 1)...])
            let body = bodyLines.joined(separator: "\n")
            let cleaned = cleanText(body)
            guard !cleaned.isEmpty, cleaned.unicodeScalars.count <= maximumCueTextScalars,
                  start.isFinite, end.isFinite, start >= 0, end > start,
                  start <= maximumTimelineSeconds,
                  end - start <= maximumCueDuration,
                  end <= maximumTimelineSeconds else { continue }
            cues.append(SubtitleCue(start: start, end: end, text: cleaned,
                                    followsControls: plain && !body.contains("{\\")))
        }
        return boundedCues(stripLeakedASSMetadata(from: cues))
    }

    /// Parse ASS / SSA script text into cues (Gap 5). Reads the `[Events]` section: the `Format:` line names the
    /// field order (Start / End / Text indices, Text always last and may itself contain commas), and each
    /// `Dialogue:` line is one cue. Styling (`{\...}` override tags, `\N` line breaks) is FLATTENED to plain
    /// text, since the overlay is not libass. No `[Events]` / no valid Dialogue rows yields [] (the caller then
    /// falls through to the SRT/VTT parser). Robust to a missing Format line via the standard v4+ defaults.
    nonisolated private static func parseASS(text: String) -> [SubtitleCue] {
        var startIdx = 1, endIdx = 2, textIdx = 9, fieldCount = 10   // ASS v4+ Dialogue defaults
        var inEvents = false
        var cues: [SubtitleCue] = []
        for rawLine in text.components(separatedBy: "\n") {
            guard cues.count < maximumCueCount else { break }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {   // section header: [Events] enables Dialogue parsing, any other disables it
                inEvents = line.lowercased().hasPrefix("[events]")
                continue
            }
            guard inEvents else { continue }
            if line.lowercased().hasPrefix("format:") {
                let cols = line.dropFirst("format:".count)
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = cols.firstIndex(of: "start") { startIdx = s }
                if let e = cols.firstIndex(of: "end") { endIdx = e }
                if let t = cols.firstIndex(of: "text") { textIdx = t }
                if cols.count > 1 { fieldCount = cols.count }
                continue
            }
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            let payload = String(line.dropFirst("dialogue:".count))
            // Split into at most `fieldCount` fields so the trailing Text field keeps its embedded commas.
            let fields = payload.split(separator: ",", maxSplits: max(fieldCount - 1, 0),
                                       omittingEmptySubsequences: false).map(String.init)
            guard fields.count > textIdx, fields.count > startIdx, fields.count > endIdx else { continue }
            guard let start = parseTimestamp(fields[startIdx]), let end = parseTimestamp(fields[endIdx]),
                  start.isFinite, end.isFinite, start >= 0, end > start,
                  start <= maximumTimelineSeconds, end <= maximumTimelineSeconds,
                  end - start <= maximumCueDuration else { continue }
            let cleaned = cleanText(fields[textIdx])
            guard !cleaned.isEmpty, cleaned.unicodeScalars.count <= maximumCueTextScalars else { continue }
            cues.append(SubtitleCue(start: start, end: end, text: cleaned, followsControls: false))
        }
        return boundedCues(cues)
    }

    /// Sweep in timeline order with a bounded active set.  At most three overlay labels can ever be useful on
    /// one bottom-centre surface; retaining more does not improve rendering and makes later clock lookups
    /// attacker-amplifiable.  Sorting is the one O(n log n) step; the sweep itself is O(n), unlike repeatedly
    /// scanning all overlapping prior cues.
    nonisolated private static func boundedCues(_ raw: [SubtitleCue]) -> [SubtitleCue] {
        let ordered = raw.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
                && $0.end - $0.start <= maximumCueDuration && $0.end <= maximumTimelineSeconds
                && !$0.text.isEmpty && $0.text.unicodeScalars.count <= maximumCueTextScalars
        }.sorted {
            $0.start == $1.start ? ($0.end == $1.end ? $0.text < $1.text : $0.end < $1.end) : $0.start < $1.start
        }
        var accepted: [SubtitleCue] = []
        accepted.reserveCapacity(min(ordered.count, maximumCueCount))
        var active: [SubtitleCue] = []
        for cue in ordered {
            guard accepted.count < maximumCueCount else { break }
            active.removeAll { $0.end <= cue.start }
            guard active.count < maximumSimultaneousCues else { continue }
            accepted.append(cue)
            active.append(cue)
        }
        return accepted
    }

    // MARK: - Leaked ASS metadata repair (issue #76)

    /// Anchored shapes of raw ASS/SSA event METADATA opening a cue line. TWO leak families exist in the
    /// wild and both must strip:
    ///  - STANDARD rows dumped raw by the pre-0.3.11 extractor's split-on-9 fallback
    ///    (`ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,text`). This is the GROUND-TRUTHED
    ///    live pool poison: the embedded-origin entries for imdb:tt32278481 carry exactly
    ///    `N,0,Default,,0,0,0,,text` on ~65-85% of their cue lines (the rest are wrapped continuations).
    ///  - NONSTANDARD-Format leftovers of any fixed-count split (0.3.11-0.3.13 uploads): trimmed-format
    ///    raw rows (`7,0,0,0,,text`, `5,Default,text`), missing-field rows (`12,0,Default,0,0,0,,text`),
    ///    and partial-split tails (`0,,text`, `,text`).
    /// Ordered most-specific first so the longest metadata run is consumed. The tail shapes are
    /// individually loose, which is why matching is NEVER per-line alone: the per-file vote below has to
    /// pass before anything is stripped.
    nonisolated private static let leakedASSPrefixPatterns = [
        // Full script Dialogue row (Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,): the two
        // H:MM:SS.cc timestamps make it unmistakable.
        #"^(?:Dialogue:\s*)?\d+,\d+:\d{2}:\d{2}[.:]\d{1,3},\d+:\d{2}:\d{2}[.:]\d{1,3},[^,\n]*,[^,\n]*,\d+,\d+,\d+,[^,\n]*,"#,
        // Standard FFmpeg event row (ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,): two
        // leading integers, two free fields, three integer margins, one free field, comma-terminated.
        #"^\d+,\d+,[^,\n]*,[^,\n]*,\d+,\d+,\d+,[^,\n]*,"#,
        // Missing-Name 7-field row (ReadOrder,Layer,Style,MarginL,MarginR,MarginV,Effect,).
        #"^\d+,\d+,[^,\n]*,\d+,\d+,\d+,[^,\n]*,"#,
        // Trimmed-format raw row: a leading run of 2-8 integers ending in an EMPTY field (`7,0,0,0,,`).
        #"^\d+(?:,\d+){1,7},,"#,
        // Trimmed ReadOrder,Style row (`5,Default,`): digits, then a style-ish token that starts with a
        // letter DIRECTLY after the comma, so prose like "5, Default, ..." never matches.
        #"^\d+,[A-Za-z][A-Za-z0-9 _@-]*,"#,
        // Partial-split tails of a wrong-count split (`0,,text` from a v4++ MarginB row, bare `,text`).
        #"^\d+,,"#,
        #"^,"#,
    ]

    /// The range of a leaked ASS metadata prefix at the start of `line`, or nil.
    nonisolated private static func leakedASSPrefixRange(in line: String) -> Range<String.Index>? {
        for pattern in leakedASSPrefixPatterns {
            if let r = line.range(of: pattern, options: .regularExpression), r.lowerBound == line.startIndex {
                return r
            }
        }
        return nil
    }

    /// Strip raw ASS/SSA event fields that LEAKED into cue text (the issue #76 "0,0,0default…" prefixes):
    /// a subtitle converted from ASS with a wrong field count carries event metadata glued to the front
    /// of its lines. Community-pooled SRTs are the known live case (ground truth above: the pre-0.3.11
    /// extractor poisoned STANDARD rows, and nonstandard-Format files leak under any fixed-count split;
    /// the pool still serves both), and a provider-side bad conversion has the same shape. This is a
    /// per-FILE decision, not per-line: only when the leak shape opens at least 3 lines
    /// AND at least 20% of all lines is the file treated as corrupted and scrubbed, so a legitimate
    /// one-off comma-run line ("1,2,3,4,5,6,7,8!") in a healthy file is never touched. Runs inside
    /// `parse`, the single parser behind `addExternalSubtitle`, so the auto-selected and manually
    /// re-selected paths render identically. Fail-soft: only prefixes are removed; a cue left with no
    /// text is dropped (it carried nothing but metadata).
    nonisolated private static func stripLeakedASSMetadata(from cues: [SubtitleCue]) -> [SubtitleCue] {
        guard !cues.isEmpty else { return cues }
        var totalLines = 0
        var leakedLines = 0
        for cue in cues {
            for line in cue.text.components(separatedBy: "\n") {
                totalLines += 1
                if leakedASSPrefixRange(in: line) != nil { leakedLines += 1 }
            }
        }
        guard leakedLines >= 3, leakedLines * 5 >= totalLines else { return cues }
        return cues.compactMap { cue in
            let cleanedLines = cue.text.components(separatedBy: "\n")
                .map { line -> String in
                    guard let r = leakedASSPrefixRange(in: line) else { return line }
                    return String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                .filter { !$0.isEmpty }
            guard !cleanedLines.isEmpty else { return nil }
            return SubtitleCue(start: cue.start, end: cue.end, text: cleanedLines.joined(separator: "\n"),
                               followsControls: cue.followsControls)
        }
    }

    /// Parse a timing line "HH:MM:SS,mmm --> HH:MM:SS,mmm" (SRT) or "HH:MM:SS.mmm --> HH:MM:SS.mmm ..." (VTT,
    /// possibly with trailing cue settings). Settings opt the cue out of automatic positioning.
    nonisolated private static func parseTiming(_ line: String) -> (TimeInterval, TimeInterval, Bool)? {
        guard let arrowRange = line.range(of: "-->") else { return nil }
        let lhs = String(line[..<arrowRange.lowerBound])
        // The end side may carry cue settings after a space; take the first token only.
        let rhsFull = String(line[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        let parts = rhsFull.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let rhs = parts.first, let start = parseTimestamp(lhs), let end = parseTimestamp(String(rhs)) else { return nil }
        return (start, end, parts.count == 1)
    }

    /// Parse one timestamp: `[HH:]MM:SS[,.]mmm`. Accepts both `,` (SRT) and `.` (VTT) as the millisecond
    /// separator, and 2- or 3-digit fractional parts. Returns nil on garbage.
    nonisolated private static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        // Separate the fractional part on the last ',' or '.'.
        var whole = s
        var millis = 0.0
        if let sepIdx = s.lastIndex(where: { $0 == "," || $0 == "." }) {
            whole = String(s[..<sepIdx])
            let frac = String(s[s.index(after: sepIdx)...])
            if let f = Double(frac), !frac.isEmpty {
                // "500" -> 0.5s, "50" -> 0.05s; scale by the digit count.
                millis = f / pow(10, Double(frac.count))
            }
        }
        let parts = whole.split(separator: ":").map(String.init)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var seconds = 0.0
        for part in parts {
            guard let v = Double(part) else { return nil }
            seconds = seconds * 60 + v
        }
        return seconds + millis
    }

    /// Strip inline markup so the drawn text is clean: SRT/VTT tags (`<i>`, `<b>`, `<font ...>`, `<c.foo>`),
    /// ASS override blocks (`{\an8}`), and HTML entities. libmpv/libass would style these; our overlay renders
    /// plain text, so we remove the tags rather than half-render them. Leaves the line breaks intact.
    nonisolated private static func cleanText(_ input: String) -> String {
        var out = PlainCaptionText.display(input)
        // Remove any angle-bracket tag: <i>, </i>, <b>, <font color="...">, <c.yellow>, <00:00:01.000>, etc.
        out = out.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        // Decode the handful of entities that show up in subtitle text.
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " "]
        for (entity, value) in entities { out = out.replacingOccurrences(of: entity, with: value) }
        // Trim trailing whitespace per line and collapse a fully-blank result to empty.
        let trimmedLines = out.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return trimmedLines.joined(separator: "\n")
    }
}

/// Downloads external subtitle bytes for the AVPlayer overlay path. Remote fetches go through the pinned
/// untrusted-content transport (`PinnedHTTPClient`): the hostname is resolved once, every answer is validated
/// as public, and the socket connects to the vetted numeric peer while the original hostname is preserved for
/// TLS SNI and the HTTP Host header. The address inspected by policy is therefore the address used by the
/// socket, so a rebinding host cannot swap the peer after validation. Redirects fail closed (the transport
/// does not follow them), plain HTTP fails closed (HTTPS only), and non-2xx or empty bodies fail closed. One
/// retry on a failed/empty response. It returns the raw `Data` (the AVPlayer path parses cues in-process,
/// unlike libmpv which is handed a local file path). A `file://` URL (used by the community-pool path, which
/// already downloaded to disk) is read straight off disk with no network.
enum SubtitleFileFetcher {
    /// Raised from 2 MiB: long films ship SDH-heavy SRT / styled ASS well past 2 MiB, and the old cap made
    /// those subtitle downloads fail exactly on big files. Still bounded so a hostile add-on cannot make the
    /// player parse unbounded input.
    private static let maximumBytes = SubtitleFileBudget.maximumBytes
    private static let maximumHeaderBytes = 32 * 1024

    /// Fetch the subtitle bytes for `url`, calling `done` on a background thread with the data (or nil on
    /// failure). `file://` URLs read from disk; https URLs download through the pinned transport with a
    /// timeout + one retry.
    static func fetch(_ url: URL, timeout: TimeInterval, done: @escaping @Sendable (Data?) -> Void) {
        if url.isFileURL {
            // Community subtitles are already local, but reading them can still block the UI actor.
            // Read at most the shared ceiling plus one sentinel byte before accepting the file.
            Task.detached(priority: .utility) { done(readLocalFile(url)) }
            return
        }
        guard SubtitleRemoteURLPolicy.accepts(url) else { done(nil); return }
        download(url, timeout: timeout, retriesLeft: 1, done: done)
    }

    private static func readLocalFile(_ url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var data = Data()
        do {
            while data.count <= maximumBytes {
                let count = min(64 * 1024, maximumBytes + 1 - data.count)
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
                data.append(chunk)
            }
        } catch { return nil }
        guard !data.isEmpty, data.count <= maximumBytes else { return nil }
        return data
    }

    private static func download(_ url: URL, timeout: TimeInterval, retriesLeft: Int, done: @escaping @Sendable (Data?) -> Void) {
        // The pinned transport is HTTPS-only by design. Plain HTTP subtitle URLs fail closed rather than
        // falling back to a transport that re-resolves the hostname at connect time.
        guard url.scheme?.lowercased() == "https" else { done(nil); return }
        Task.detached(priority: .utility) {
            var limits = PinnedHTTPClient.Limits()
            limits.maximumBodyBytes = maximumBytes
            limits.maximumStreamBytes = maximumBytes
            limits.maximumWireBytes = maximumBytes + maximumHeaderBytes
            limits.timeout = max(0.1, timeout)
            do {
                let response = try await PinnedHTTPClient.execute(.init(url: url), limits: limits)
                // Redirects (3xx) fail closed: the pinned transport does not follow them, and following
                // would require repeating the full resolve/vet/pin sequence for every hop.
                guard (200..<300).contains(response.statusCode),
                      !response.body.isEmpty,
                      response.body.count <= maximumBytes else { done(nil); return }
                done(response.body)
            } catch {
                if retriesLeft > 0 { download(url, timeout: timeout, retriesLeft: retriesLeft - 1, done: done) }
                else { done(nil) }
            }
        }
    }

}

/// A subtitle URL is content supplied by an add-on, not a trusted app endpoint. Reject non-web schemes and
/// direct private/loopback/link-local literals before any network work. This is the cheap pre-filter: the
/// pinned transport re-validates the hostname itself (every DNS answer must be public) and connects to the
/// vetted numeric peer, so this pre-filter is defense-in-depth and never the only gate.
private enum SubtitleRemoteURLPolicy {
    static func accepts(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.user == nil, url.password == nil, url.fragment == nil,
              let host = url.host, !host.isEmpty else { return false }
        return isPublicLiteral(host)
    }

    private static func isPublicLiteral(_ host: String) -> Bool {
        let text = host.lowercased()
        if text == "localhost" || text.hasSuffix(".localhost") { return false }
        if text.contains(":") {
            return !(text == "::" || text == "::1" || text.hasPrefix("fe80:")
                || text.hasPrefix("fc") || text.hasPrefix("fd") || text.hasPrefix("ff"))
        }
        let parts = text.split(separator: ".")
        guard parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]) else { return true }
        if a == 0 || a == 10 || a == 127 || a >= 224 || (a == 169 && b == 254)
            || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
            || (a == 100 && (64...127).contains(b)) { return false }
        return true
    }
}

#if canImport(UIKit)
private typealias SubtitleOverlayFont = UIFont
private typealias SubtitleOverlayColor = UIColor
#elseif canImport(AppKit)
private typealias SubtitleOverlayFont = NSFont
private typealias SubtitleOverlayColor = NSColor
#endif

/// Converts only the current immutable active set, once per identity/style change. The preparation
/// layer has already validated the complete native result; this seam must not parse, trim, sort,
/// merge, or apply the ordinary renderer's smaller text/overlap limits to its cues.
@MainActor
private enum SubtitlePreparedOverlayText {
    static func make(
        _ presentation: SubtitleReferencePresentation.Presentation,
        defaultFont: SubtitleOverlayFont,
        defaultColor: SubtitleOverlayColor
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let result = NSMutableAttributedString(string: "")
        // Only four font combinations are needed. This cache lives for one active-set build;
        // it does not accumulate attributed strings for the full subtitle timeline.
        var fonts: [Int: [NSAttributedString.Key: Any]] = [:]
        var firstCue = true
        presentation.forEachCue { cue in
            if !firstCue {
                result.append(NSAttributedString(string: "\n", attributes: [
                    .font: defaultFont, .foregroundColor: defaultColor, .paragraphStyle: paragraph
                ]))
            }
            firstCue = false
            for run in cue.runs {
                let key = (run.style.bold ? 1 : 0) | (run.style.italic ? 2 : 0)
                var attributes: [NSAttributedString.Key: Any]
                if let cached = fonts[key] {
                    attributes = cached
                } else {
                    attributes = fontAttributes(
                        defaultFont, bold: run.style.bold, italic: run.style.italic)
                    fonts[key] = attributes
                }
                let foreground = run.style.foregroundRGB.map { Self.color(fromRGB: $0) } ?? defaultColor
                attributes[.foregroundColor] = foreground
                attributes[.paragraphStyle] = paragraph
                if run.style.underline {
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attributes[.underlineColor] = foreground
                }
                result.append(NSAttributedString(string: run.text, attributes: attributes))
            }
        }
        return result
    }

    private static func fontAttributes(
        _ base: SubtitleOverlayFont, bold: Bool, italic: Bool
    ) -> [NSAttributedString.Key: Any] {
        #if canImport(UIKit)
        let weighted = bold ? UIFont.systemFont(ofSize: base.pointSize, weight: .bold) : base
        guard italic else { return [.font: weighted] }
        let traits = weighted.fontDescriptor.symbolicTraits.union(.traitItalic)
        if let descriptor = weighted.fontDescriptor.withSymbolicTraits(traits) {
            return [.font: UIFont(descriptor: descriptor, size: weighted.pointSize)]
        }
        // Keep authored italic visible even if a future default font lacks an italic face.
        return [.font: weighted, .obliqueness: 0.2]
        #elseif canImport(AppKit)
        var font = base
        if bold { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return [.font: font]
        #endif
    }

    private static func color(fromRGB value: UInt32) -> SubtitleOverlayColor {
        let red = CGFloat((value >> 16) & 0xFF) / 255
        let green = CGFloat((value >> 8) & 0xFF) / 255
        let blue = CGFloat(value & 0xFF) / 255
        #if canImport(UIKit)
        return UIColor(red: red, green: green, blue: blue, alpha: 1)
        #elseif canImport(AppKit)
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        #endif
    }
}

#if canImport(UIKit)
/// Bottom-centre subtitle overlay for the AVPlayer engine (iOS + tvOS). A plain, non-interactive `UILabel`
/// host that sits ABOVE the `AVPlayerLayer`; the engine's periodic time observer pushes the active cue text in.
/// Styling mirrors the app's `SubtitleStyle` (colour + a shaded/box/outline background) so external subs on
/// AVPlayer look like the libmpv ones. `isUserInteractionEnabled = false` keeps it out of the tvOS focus engine
/// and off touch handling.
final class SubtitleOverlayView: UIView {
    private let label = UILabel()
    /// Bottom constraint of the label. Its constant is the base inset PLUS the current letterbox bar height, so
    /// the cue tracks the bottom of the actual picture rather than the host view when the video is letterboxed
    /// (e.g. a 2.39:1 film in .resizeAspect on a 16:9 screen). Updated live via `setVideoBottomInset`.
    private var labelBottom: NSLayoutConstraint!
    private var labelTop: NSLayoutConstraint!
    private var captionLook = SubtitleStyle.Look()
    private var localFace: CTFont?
    private var fontAuthority: AnyCancellable?
    private var styledSize = CGSize.zero
    /// The letterbox bar height (points) between the picture's bottom edge and the host view's bottom, for the
    /// current gravity. Zero when the video fills the height (fill/zoom/stretch, or an exact aspect match).
    private var letterboxBottom: CGFloat = 0
    private var controlsHeight: CGFloat = 0
    private var followsControls = true
    /// Last text pushed into the label, so `setText` can skip the reassign (and its layout invalidation) on the
    /// ~99% of ~4 Hz ticks where the active cue is unchanged.
    private var lastText: String?
    private var sceneFilter: ((NSAttributedString) -> NSAttributedString)?
    /// Retain the exact active-set object, not just its boundary number (numbers repeat per file).
    private var preparedPresentation: SubtitleReferencePresentation.Presentation?
    /// Distinguishes a prepared clear from ordinary text, so either path can always replace the other.
    private var usesPreparedPresentation = false
    /// Never inherit the preceding attributed run's font/colour from the platform label accessors.
    private var preparedDefaultFont: SubtitleOverlayFont = .systemFont(ofSize: 17)
    private var preparedDefaultColor: SubtitleOverlayColor = .white

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        label.numberOfLines = 0
        label.textAlignment = .center
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        labelTop = label.topAnchor.constraint(equalTo: topAnchor)
        labelBottom = label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomInset)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            // Sit above the picture's bottom (base inset + letterbox bar) so it clears home indicators / safe
            // areas / TV overscan AND stays over the video, not down in a black bar.
            label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            labelBottom,
        ])
        applyStyle()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var bottomInset: CGFloat {
        #if os(tvOS)
        return 60
        #else
        return 44
        #endif
    }

    /// Set the height of the bottom letterbox bar (the gap from the video picture's lower edge to the host
    /// view's bottom) so the cue rides just above the picture. Called from the AVPlayerLayer host on layout /
    /// gravity change, computed from the layer's `videoRect`. Idempotent and cheap; no-op when unchanged.
    func setVideoBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset)
        guard abs(clamped - letterboxBottom) > 0.5 else { return }
        letterboxBottom = clamped
        refreshAppearance()
    }

    /// Set (or clear) the displayed cue. Empty / nil hides the label. Called on the main actor.
    /// The overlay is refreshed ~4x/second while an external sub is active, but the cue text is unchanged on
    /// the vast majority of ticks (a cue spans many ticks); early-return on an unchanged value so we don't
    /// invalidate the label's intrinsic size / re-run auto-layout on every tick for no visual change.
    func setText(_ text: String?, followsControls: Bool = true) {
        updateClearance(followsControls)
        let wasPrepared = usesPreparedPresentation
        usesPreparedPresentation = false
        preparedPresentation = nil
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard wasPrepared || value != lastText else { return }
        lastText = value
        let visible = sceneFilter?(NSAttributedString(string: value)).string ?? value
        label.attributedText = nil
        label.font = fittedFont(for: visible)
        if wasPrepared { label.textColor = preparedDefaultColor }
        label.text = visible
        applyStrongEdge()
        label.isHidden = visible.isEmpty
    }

    /// Render the complete prepared active set. Identical ticks perform no string/font/layout work.
    func setPreparedPresentation(_ presentation: SubtitleReferencePresentation.Presentation?) {
        guard !usesPreparedPresentation || preparedPresentation !== presentation else { return }
        updateClearance(presentation?.activeCueCount == 1)
        usesPreparedPresentation = true
        preparedPresentation = presentation
        lastText = nil
        redrawPreparedPresentation()
    }

    private func redrawPreparedPresentation() {
        guard let presentation = preparedPresentation else {
            label.attributedText = nil
            label.text = nil
            label.isHidden = true
            return
        }
        label.attributedText = fittedPresentation(presentation)
        applyStrongEdge()
        label.isHidden = false
    }

    /// Apply the current `SubtitleStyle` (size / colour / background). Re-called live when the user changes it.
    func applyStyle() {
        captionLook = SubtitleStyle.activeLook
        refreshLocalFace()
        refreshAppearance()
    }

    override func layoutSubviews() {
        if styledSize != bounds.size { refreshAppearance() }
        super.layoutSubviews()
    }

    private func refreshAppearance() {
        styledSize = bounds.size
        let scaled = updatePlacement(fontScale: fontScale)
        let classic = captionLook.font == "classic"
        let weight: UIFont.Weight = captionLook.adjustments.bold ? (classic ? .heavy : .bold) : (classic ? .bold : .semibold)
        let font = localFace.map { CTFontCreateCopyWithAttributes($0, scaled, nil, nil) as UIFont }
            ?? UIFont.systemFont(ofSize: scaled, weight: weight)
        let color = (uiColor(fromHex: captionLook.rgb) ?? .white).withAlphaComponent(captionLook.textAlpha)
        preparedDefaultFont = font
        preparedDefaultColor = color
        label.textColor = color
        label.font = font
        label.backgroundColor = (uiColor(fromHex: captionLook.boxRGB) ?? .black).withAlphaComponent(captionLook.boxAlpha)
        setShadow(on: captionLook.drawsShadow, heavy: captionLook.deepShadow)
        if usesPreparedPresentation {
            redrawPreparedPresentation()
        } else if let text = lastText {
            lastText = nil
            setText(text, followsControls: followsControls)
        }
    }

    private var fontScale: CGFloat {
        #if os(tvOS)
        return 0.6
        #else
        return 0.42
        #endif
    }

    private func setShadow(on: Bool, heavy: Bool = false) {
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowOpacity = on ? 0.9 : 0
        label.layer.shadowRadius = on ? (heavy ? 4 : 3) : 0   // Classic carries a wider border-like shadow
        label.layer.shadowOffset = CGSize(width: 0, height: heavy ? 2 : 1)
        label.layer.masksToBounds = false
    }

    private func uiColor(fromHex hex: String) -> UIColor? {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
#elseif canImport(AppKit)
/// macOS bottom-centre subtitle overlay for the AVPlayer engine. AppKit twin of the UIKit host above.
final class SubtitleOverlayView: NSView {
    private let label = NSTextField(labelWithString: "")
    /// Bottom constraint of the label; constant is the base inset plus the current letterbox bar height so the
    /// cue tracks the bottom of the picture, not the host view, when the video is letterboxed. See the UIKit twin.
    private var labelBottom: NSLayoutConstraint!
    private var labelTop: NSLayoutConstraint!
    private var captionLook = SubtitleStyle.Look()
    private var localFace: CTFont?
    private var fontAuthority: AnyCancellable?
    private var styledSize = CGSize.zero
    private var letterboxBottom: CGFloat = 0
    private var controlsHeight: CGFloat = 0
    private var followsControls = true
    /// Last text pushed into the label; lets `setText` skip the reassign (and its layout invalidation) on the
    /// ~99% of ~4 Hz ticks where the active cue is unchanged. See the UIKit twin.
    private var lastText: String?
    private var sceneFilter: ((NSAttributedString) -> NSAttributedString)?
    /// Retain the exact active-set object, not just its boundary number (numbers repeat per file).
    private var preparedPresentation: SubtitleReferencePresentation.Presentation?
    /// Distinguishes a prepared clear from ordinary text, so either path can always replace the other.
    private var usesPreparedPresentation = false
    /// Never inherit the preceding attributed run's font/colour from the platform label accessors.
    private var preparedDefaultFont: SubtitleOverlayFont = .systemFont(ofSize: 17)
    private var preparedDefaultColor: SubtitleOverlayColor = .white
    private static let baseInset: CGFloat = 44

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        label.alignment = .center
        label.isBezeled = false
        label.isEditable = false
        label.drawsBackground = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        labelTop = label.topAnchor.constraint(equalTo: topAnchor)
        labelBottom = label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.baseInset)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            labelBottom,
        ])
        applyStyle()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Set the bottom letterbox bar height so the cue rides just above the picture. Called from the AVPlayerLayer
    /// host on layout / gravity change, computed from the layer's `videoRect`. See the UIKit twin.
    func setVideoBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset)
        guard abs(clamped - letterboxBottom) > 0.5 else { return }
        letterboxBottom = clamped
        refreshAppearance()
    }

    // The overlay never eats clicks (playback tap-to-toggle passes through to the video surface below).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setText(_ text: String?, followsControls: Bool = true) {
        updateClearance(followsControls)
        let wasPrepared = usesPreparedPresentation
        usesPreparedPresentation = false
        preparedPresentation = nil
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard wasPrepared || value != lastText else { return }
        lastText = value
        let visible = sceneFilter?(NSAttributedString(string: value)).string ?? value
        label.stringValue = visible
        label.font = fittedFont(for: visible)
        if wasPrepared { label.textColor = preparedDefaultColor }
        applyStrongEdge()
        label.isHidden = visible.isEmpty
    }

    /// AppKit uses the same complete active-set projection as UIKit, without a parser round trip.
    func setPreparedPresentation(_ presentation: SubtitleReferencePresentation.Presentation?) {
        guard !usesPreparedPresentation || preparedPresentation !== presentation else { return }
        updateClearance(presentation?.activeCueCount == 1)
        usesPreparedPresentation = true
        preparedPresentation = presentation
        lastText = nil
        redrawPreparedPresentation()
    }

    private func redrawPreparedPresentation() {
        guard let presentation = preparedPresentation else {
            label.stringValue = ""
            label.isHidden = true
            return
        }
        label.attributedStringValue = fittedPresentation(presentation)
        applyStrongEdge()
        label.isHidden = false
    }

    func applyStyle() {
        captionLook = SubtitleStyle.activeLook
        refreshLocalFace()
        refreshAppearance()
    }

    override func layout() {
        if styledSize != bounds.size { refreshAppearance() }
        super.layout()
    }

    private func refreshAppearance() {
        styledSize = bounds.size
        let scaled = updatePlacement(fontScale: 0.42)
        let classic = captionLook.font == "classic"
        let weight: NSFont.Weight = captionLook.adjustments.bold ? (classic ? .heavy : .bold) : (classic ? .bold : .semibold)
        let font = localFace.map { CTFontCreateCopyWithAttributes($0, scaled, nil, nil) as NSFont }
            ?? NSFont.systemFont(ofSize: scaled, weight: weight)
        let color = (nsColor(fromHex: captionLook.rgb) ?? .white).withAlphaComponent(captionLook.textAlpha)
        preparedDefaultFont = font
        preparedDefaultColor = color
        label.textColor = color
        label.font = font
        label.drawsBackground = captionLook.boxAlpha > 0
        label.backgroundColor = (nsColor(fromHex: captionLook.boxRGB) ?? .black).withAlphaComponent(captionLook.boxAlpha)
        setShadow(on: captionLook.drawsShadow, heavy: captionLook.deepShadow)
        if usesPreparedPresentation {
            redrawPreparedPresentation()
        } else if let text = lastText {
            lastText = nil
            setText(text, followsControls: followsControls)
        }
    }

    private func setShadow(on: Bool, heavy: Bool = false) {
        if on {
            let shadow = NSShadow()
            shadow.shadowColor = .black
            shadow.shadowBlurRadius = heavy ? 4 : 3   // Classic carries a wider border-like shadow
            shadow.shadowOffset = NSSize(width: 0, height: heavy ? -2 : -1)
            label.shadow = shadow
        } else {
            label.shadow = nil
        }
    }

    private func nsColor(fromHex hex: String) -> NSColor? {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        return NSColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
#endif

extension SubtitleOverlayView {
    /// Use the actual displayed glyphs, including any prepared overlapping lines.
    var readingCaptionText: String? {
        guard !label.isHidden else { return nil }
        #if canImport(UIKit)
        return label.attributedText?.string ?? label.text
        #else
        return label.stringValue
        #endif
    }

    func setCue(_ cue: SubtitleCue?) {
        setText(cue?.text, followsControls: cue?.followsControls == true)
    }

    private func updateClearance(_ allowed: Bool) {
        guard followsControls != allowed else { return }
        followsControls = allowed
        if controlsHeight > 0 { refreshAppearance() }
    }

    /// Only this app's text overlay follows the transport. No embedded, bitmap or
    /// authored subtitle track is modified and the viewer's saved position stays intact.
    func setControlsHeight(_ value: CGFloat) {
        let height = value.isFinite ? max(0, value) : 0
        guard abs(height - controlsHeight) > 0.5 else { return }
        controlsHeight = height
        refreshAppearance()
    }
}

extension SubtitleOverlayView {
    /// Reproject the active cue immediately, including paused and prepared captions. The
    /// original remains the renderer’s cache key, so a later change can restore it exactly.
    func setSceneFilter(_ filter: ((NSAttributedString) -> NSAttributedString)?) {
        sceneFilter = filter
        if usesPreparedPresentation {
            redrawPreparedPresentation()
        } else if let original = lastText {
            lastText = nil
            setText(original, followsControls: followsControls)
        }
    }
}

private extension SubtitleOverlayView {
    func refreshLocalFace() {
        #if !os(tvOS)
        fontAuthority = nil
        localFace = nil
        guard captionLook.adjustments.fontID != nil, let menu = SubtitleAppearanceActions(),
              let grant = menu.grant, let face = menu.localFont() else { return }
        localFace = face
        fontAuthority = RecommendationFeedback.shared.$revision.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if RecommendationFeedback.shared.viewer != grant { self?.applyStyle() }
            }
        #endif
    }

    func updatePlacement(fontScale: CGFloat) -> CGFloat {
        #if canImport(UIKit)
        let normal = bottomInset
        #else
        let normal = Self.baseInset
        #endif
        let position = captionLook.adjustments.position(in: bounds.size)
        let saved = position.inset(height: bounds.height, letterbox: letterboxBottom, normal: normal)
        let top = position == .top
        let clearance = min(bounds.height * 0.48, controlsHeight + 12)
        let inset = top || !followsControls || controlsHeight == 0 ? saved : max(saved, clearance)
        if labelTop.isActive != top {
            if top { labelBottom.isActive = false } else { labelTop.isActive = false }
            if top { labelTop.isActive = true } else { labelBottom.isActive = true }
        }
        if top { labelTop.constant = inset } else { labelBottom.constant = -inset }
        let preferred = CGFloat(captionLook.points) * fontScale
        guard bounds.height > 0, bounds.width > 48 else { return preferred }
        // Reserve two full lines and the opposite picture edge on short, letterboxed screens.
        let vertical = max(0, bounds.height - letterboxBottom - inset) / 2.8
        return min(preferred, max(12, min(vertical, (bounds.width - 48) / 8)))
    }

    // A two-line cue may wrap to several lines in a small window. Fit the current
    // cue only, so the next short line gets the viewer's requested size back.
    func fittedFont(for text: String) -> SubtitleOverlayFont {
        guard !text.isEmpty else { return preparedDefaultFont }
        return fitCue { $0 } measure: { font, size in
            (text as NSString).boundingRect(
                with: size, options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font], context: nil).height
        }
    }

    func fittedPresentation(_ presentation: SubtitleReferencePresentation.Presentation) -> NSAttributedString {
        fitCue { font in
            let cues = SubtitlePreparedOverlayText.make(
                presentation, defaultFont: font, defaultColor: preparedDefaultColor)
            return sceneFilter?(cues) ?? cues
        } measure: { value, size in
            value.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading],
                               context: nil).height
        }
    }

    private func fitCue<T>(_ render: (SubtitleOverlayFont) -> T, measure: (T, CGSize) -> CGFloat) -> T {
        let base = preparedDefaultFont
        let preferred = render(base)
        let inset = labelTop.isActive ? labelTop.constant : -labelBottom.constant
        let height = bounds.height - inset - letterboxBottom - 4
        let width = bounds.width - 56
        guard width > 0, height > 0, base.pointSize > 12 else { return preferred }
        let size = CGSize(width: width, height: .greatestFiniteMagnitude)
        if ceil(measure(preferred, size)) <= height { return preferred }
        func resized(_ size: CGFloat) -> SubtitleOverlayFont {
            #if canImport(UIKit)
            return base.withSize(size)
            #else
            return CTFontCreateCopyWithAttributes(base as CTFont, size, nil, nil) as NSFont
            #endif
        }
        var lower: CGFloat = 12
        var upper = floor(base.pointSize)
        var best: T?
        while lower < upper {
            let middle = ceil((lower + upper) / 2)
            let candidate = render(resized(middle))
            if ceil(measure(candidate, size)) <= height {
                lower = middle
                best = candidate
            } else {
                upper = middle - 1
            }
        }
        return best ?? render(resized(lower))
    }

    func applyStrongEdge() {
        guard captionLook.boxAlpha == 0, captionLook.edgeWidth > 0,
              captionLook.adjustments.edge == .strong || captionLook.adjustments.shadow != nil else { return }
        #if canImport(UIKit)
        guard let source = label.attributedText else { return }
        #else
        let source = label.attributedStringValue
        #endif
        let decorated = NSMutableAttributedString(attributedString: source)
        decorated.addAttributes([.strokeColor: SubtitleOverlayColor.black,
                                 .strokeWidth: captionLook.adjustments.edge == .strong ? -4.0 : -2.0],
                                range: NSRange(location: 0, length: decorated.length))
        #if canImport(UIKit)
        label.attributedText = decorated
        #else
        label.attributedStringValue = decorated
        #endif
    }
}
#endif
