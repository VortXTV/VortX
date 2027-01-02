import Foundation
import CryptoKit
import os

/// A non-reversible reference scoped to the viewer. Never save a configured transport URL.
enum PlaybackInstallation {
    // The device playback owner changes before account adoption is published.
    // Main profile IDs can be reused. Automatic proof belongs to both owners.
    static func token(for base: String, profile: String) -> String? {
        guard let account = UserDefaults.standard.string(forKey: "vortx.devicePlaybackMemory.owner"),
              !account.isEmpty, account != "unclaimed",
              let canonical = canonicalBase(base, profile: profile) else { return nil }
        return digest(canonical, namespace: "automatic-v2:" + profile + ":" + account)
    }

    // Manual pins are intentional preferences, including the app's local sources.
    // They survive an account boundary and cannot be used as automatic proof.
    static func pinToken(for base: String, profile: String) -> String? {
        guard !profile.isEmpty, profile != "default" else { return nil }
        if let canonical = canonicalBase(base, profile: profile) {
            return digest(canonical, namespace: "playback-install-v1:" + profile)
        }
        let media = "mediaserver:", plugin = "jsplugin:"
        guard (base.hasPrefix(media) && UUID(uuidString: String(base.dropFirst(media.count))) != nil)
                || (base.hasPrefix(plugin) && !base.dropFirst(plugin.count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                || base == "vortx.torbox.search" || base == "vortx.singularity.sources" else { return nil }
        return digest(base, namespace: "pin-local-v1:" + profile)
    }

    private static func canonicalBase(_ base: String, profile: String) -> String? {
        guard !profile.isEmpty, profile != "default", var parts = URLComponents(string: base),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil,
              parts.password == nil, parts.fragment == nil else { return nil }
        parts.host = host
        parts.scheme = scheme
        if parts.percentEncodedPath.hasSuffix("/manifest.json") {
            parts.percentEncodedPath = String(parts.percentEncodedPath.dropLast("/manifest.json".count))
        }
        if parts.percentEncodedPath == "/" { parts.percentEncodedPath = "" }
        return parts.string
    }

    private static func digest(_ canonical: String, namespace: String) -> String {
        let key = SymmetricKey(data: Data(namespace.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)).base64EncodedString()
    }
}


/// Ranks loaded streams so the strongest source surfaces first and "Watch Now" can auto-pick one.
///
/// For a debrid user the dominant signals are whether the source is **cached / direct** (instant, a
/// non-torrent URL) and its **resolution**; REMUX / BluRay / HDR act as tiebreakers. Quality is parsed
/// from the stream's name + description + filename, where add-ons put their tags. Deliberately simple:
/// seeders matter mainly for raw torrents, which a debrid user rarely lands on.
enum StreamRanking {
    // MARK: - Tier-step budget

    /// The within-tier seeder tiebreak cap, held STRICTLY below the headroom left under the 15000
    /// source-type tier step after the other within-tier lifts: 15000 - prefer(2500) - cache(8000) -
    /// max quality spread(4313) = 187, so any cap <= 186 keeps the sum strictly under 15000. The max
    /// quality spread is the EXACT worst case from computeScore: resolution 4000 (2160/4K/UHD, no 8K
    /// token) + remux 230 + DV 45 + size 12 + Atmos 26 = 4313 (providerOffset is 0, languageScore is
    /// never positive). Capping at 180 keeps a preferred, cached, top-quality torrent with a hot swarm
    /// (the corner case) at most at 14813 + 180 = 14993 < 15000, strictly inside its source-type tier,
    /// so this last within-tier bonus can never be what pushes the sum past the step and lets a lower
    /// tier leapfrog a higher one, and leaves a 6-point margin under the 186 ceiling. min() against it
    /// stays monotonic in seeders, so relative swarm-health order within the tier is preserved.
    ///
    /// Overflow safety: the seeder and size figures that feed this tier arithmetic are clamped at their PARSE
    /// boundaries (seederCount caps at 1,000,000; sizeGB caps at 100,000 GB), so `seeders * 8` and `Int(sizeGB * 0.15)`
    /// cannot overflow or trap from adversarial add-on text, and every realistic value scores exactly as before.
    static let seederTiebreakCap = 180

    /// Magnitude of BOTH the sticky-source bonus and the provider-failure penalty, deliberately the same
    /// number so they are exact mirrors: a remembered source that has just stalled nets zero and ranks on its
    /// own merit again instead of being re-picked purely because it answers fastest. 6000 sits above the binge
    /// (2500) and continuity (max 1600) hints AND above the max within-tier quality spread (4313), so a
    /// remembered provider holds the pick against a slightly better-tagged release from another add-on, and
    /// STRICTLY under the 15000 source-type tier step, so it can never cross the user's explicit source-type
    /// order (the anti-regression invariant documented in `computeScore`).
    static let stickyWeight = 6000

    /// Soft sticky weight for every AUTO-PICK lane that must YIELD to a MATERIALLY better source: FRESH plays,
    /// Continue-Watching launches. Explicit release continuity for binge/downloads is handled separately by
    /// `preserveChosenRelease`; a normal fresh recommendation must not keep
    /// beating an amazing cached debrid / usenet on a LATER episode - the reported "after I hand-pick a source it
    /// sticks to that choice over a better debrid or usenet on later episodes" report. Sized below the smallest
    /// labelled-resolution step (720 -> 1080 = 360), the DV bonus (45), the cached bonus (8000) and every 15000
    /// source-type tier step, so a better resolution, a cache hit, DV, or a higher source type always wins; it
    /// only floats the remembered source among otherwise near-identical releases (size/audio-level differences),
    /// so a binge does NOT thrash sources for a marginal gain - the diag-21 binge-consistency invariant. Still a
    /// bonus, never a filter (MIS-260731-03). `stickyWeight` (the default) stays AUTHORITATIVE only for the
    /// in-episode context - the same-episode failover among the remaining untried sources - so a source
    /// hand-picked for THIS episode holds within it.
    static let stickySoftWeight = 40

    // MARK: - Caches

    /// `String.range(of:options:.regularExpression)` recompiles the ICU pattern on EVERY call,
    /// and one score() runs ~15 patterns; a long stream list re-ranked per render meant
    /// thousands of regex compilations per pass (the 0.2.45 sluggishness). Patterns compile
    /// once, and each stream's parsed text and final score are memoized.
    // ICU tags depend on the original scalars at word boundaries. Swift String equality
    // alone would let canonically equivalent spellings share the wrong score.
    private struct RankText: Hashable, Sendable {
        let text: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            var a = lhs.text, b = rhs.text
            return a.withUTF8 { first in
                b.withUTF8 { second in
                    first.count == second.count &&
                        (first.baseAddress == second.baseAddress || first.elementsEqual(second))
                }
            }
        }

        func hash(into hasher: inout Hasher) {
            var value = text
            value.withUTF8 { bytes in
                hasher.combine(bytes.count)
                hasher.combine(bytes: UnsafeRawBufferPointer(bytes))
            }
        }
    }

    private struct TextKey: Hashable, Sendable {
        let name: RankText?
        let description: RankText?
        let filename: RankText?

        init(_ stream: CoreStream) {
            name = stream.name.map(RankText.init)
            description = stream.description.map(RankText.init)
            filename = stream.behaviorHints?.filename.map(RankText.init)
        }
    }

    /// Scoring reads these structural signals in addition to text. In particular, media-server provenance
    /// and the NZB-aware torrent classification must not share a memo entry with a different source type.
    private struct ScoreStreamKey: Hashable, Sendable {
        let text: TextKey
        let hasURL: Bool
        let hasInfoHash: Bool
        let hasProvider: Bool
        let isTorrent: Bool

        init(_ stream: CoreStream) {
            text = TextKey(stream)
            hasURL = stream.url != nil
            hasInfoHash = stream.infoHash != nil
            hasProvider = stream.vortxProvider != nil
            isTorrent = stream.isTorrent
        }
    }

    /// Freeze the preference values used by computeScore BEFORE lookup. A detached task can still be
    /// ranking an older profile snapshot after Settings invalidates the memo. That result belongs only to
    /// its own exact preference key, never the current profile's. The same capture drives the computation.
    private struct ScorePreferences: Sendable {
        struct Identity: Hashable, Sendable {
            let tierWeights: [Int]
            let preferTerms: [String]
            let avoidBehavior: String
            let keywordsAreRegex: Bool
            let excludeTerms: [String]
            let patternTerms: [String]
            let excludePattern: String?
            let excludeOptions: UInt?
        }

        let identity: Identity
        let excludeRegex: NSRegularExpression?

        init(_ prefs: SourcePrefsReading) {
            let regex = prefs.excludeRegex
            excludeRegex = regex
            identity = Identity(tierWeights: SourceType.allCases.map { prefs.tierWeight(for: $0) },
                                preferTerms: prefs.preferTerms, avoidBehavior: prefs.avoidBehavior,
                                keywordsAreRegex: prefs.keywordsAreRegex, excludeTerms: prefs.excludeTerms,
                                patternTerms: prefs.patternTerms, excludePattern: regex?.pattern, excludeOptions: regex?.options.rawValue)
        }

        func tierWeight(for type: SourceType) -> Int {
            guard let index = SourceType.allCases.firstIndex(of: type) else { return 0 }
            return identity.tierWeights[index]
        }
    }

    private struct ScoreKey: Hashable, Sendable {
        let stream: ScoreStreamKey
        let preferences: ScorePreferences.Identity
        let audioLanguages: [String]
        let confirmedCacheHit: Bool
    }

    private static let regexCache = RankingMemo<String, NSRegularExpression?>(capacity: 256)
    private static let textCache = RankingMemo<TextKey, String>(capacity: 32_768)
    private static let labelCache = RankingMemo<TextKey, String>(capacity: 32_768)
    private static let scoreCache = RankingMemo<ScoreKey, Int>(capacity: 32_768)

    // A session audio change or a cache confirmation can change the winner without changing
    // any of the file's attributes. Keep viewer preferences and account data out of this memo.
    private struct FileScore: Sendable {
        let points: Int
        let type: SourceType
        let reportedCached: Bool
    }
    private static let fileScoreCache = RankingMemo<ScoreStreamKey, FileScore>(capacity: 4_096)

    // Allow one large, cold group to use a second core. Other requests never wait for that slot.
    private static let scoringSlot = OSAllocatedUnfairLock()
    private static func rowScores(_ rows: [CoreStream], score: @Sendable (CoreStream) -> Int) -> [Int] {
        guard rows.count >= 128, !Task.isCancelled,
              fileScoreCache.existingValue(for: ScoreStreamKey(rows[rows.count / 2])) == nil,
              ProcessInfo.processInfo.activeProcessorCount >= 4,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState == .nominal else { return rows.map(score) }

        // Only the immutable row scores run concurrently. Preserve the input order for ties,
        // the engine order callback, pins, and the final pick.
        return scoringSlot.withLockIfAvailable {
            let halves = OSAllocatedUnfairLock(initialState: [[Int]](repeating: [], count: 2))
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                let mid = rows.count / 2
                let range = side == 0 ? 0..<mid : mid..<rows.count
                let chunk = rows[range].map(score)
                halves.withLock { $0[side] = chunk }
            }
            return halves.withLock { $0[0] + $0[1] }
        } ?? rows.map(score)
    }

    /// Initialise the same immutable parsers used for a first result. There is
    /// no sample stream, provider data, preference or score in this preparation.
    static func prepareSourcePatterns() async {
        guard !Task.isCancelled else { return }
        _ = diagnosticPattern
        _ = heightPattern
        _ = resolutionMeasurements
        guard !Task.isCancelled else { return }
        _ = gradePatterns
        _ = negatedRange
    }

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        regexCache.value(for: pattern) { try? NSRegularExpression(pattern: pattern) }
    }

    /// Whether `pattern` matches anywhere in `text`, via the compiled-pattern cache.
    static func matches(_ text: String, _ pattern: String) -> Bool {
        guard let re = regex(pattern) else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The first match of `pattern` in `text`, via the compiled-pattern cache.
    private static func firstMatch(_ text: String, _ pattern: String) -> String? {
        guard let re = regex(pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range, in: text) else { return nil }
        return String(text[r])
    }

    /// The audio preference contributes to a stream score, so score's memo identity must carry the same
    /// canonical value that languageScore evaluates. The picker and persisted values are user input: normalize
    /// case and whitespace, drop blanks, then remove order/duplicate noise because the ranking treats them as a
    /// membership set rather than a priority list.
    private static func canonicalAudioLanguagePreference() -> [String] {
        canonicalAudioLanguagePreference(TrackPreferences.current.audioLanguages)
    }
    private static func canonicalAudioLanguagePreference(_ languages: [String]) -> [String] {
        Array(Set(languages.compactMap { language in
            let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized.isEmpty ? nil : normalized
        })).sorted()
    }

    /// Drop memoized scores; called when ranking preferences change (scores embed them).
    static func invalidateCaches() {
        scoreCache.invalidate()
    }

    /// The stream's quality text, exposed for source-continuity hints.
    static func signature(_ s: CoreStream) -> String { qualityText(s) }

    /// The base rank and automatic continuity share this ladder. Persist the name so
    /// tuning a weight cannot change the meaning of an existing watched choice.
    enum SourceGrade: String, Sendable {
        case remux, bluRay, webDL, webRip, hdtv, dvdRip, tvRip

        var bonus: Int {
            switch self {
            case .remux: 230
            case .bluRay: 150
            case .webDL: 75
            case .webRip: 50
            case .hdtv: -150
            case .dvdRip: -200
            case .tvRip: -300
            }
        }

        var displayTag: String? {
            switch self {
            case .remux: "Remux"
            case .bluRay: "BluRay"
            case .webDL, .webRip: "WEB"
            case .hdtv, .dvdRip, .tvRip: nil
            }
        }
    }

    /// The same release class drives the score, pin, badges and quality picker.
    /// A broadcast marker outweighs a lone "Web" in the title. Explicit WEB-DL and WEBRip still win.
    private static let gradePatterns: [(SourceGrade, NSRegularExpression?)] = [
        (.remux, #"(?:bd|uhd|blu[ ._-]?ray)?remux"#),
        (.bluRay, #"blu[ ._-]?ray|b[dr][ ._-]?rip"#),
        (.webDL, #"web[ ._-]?(?:dl|hd|cap)"#),
        (.webRip, #"web[ ._-]?rip"#),
        (.hdtv, "hdtv"),
        (.dvdRip, #"dvd[ ._-]?rip"#),
        (.tvRip, "tvrip|satrip|pdtv"),
        // A bare Web in a title carries no class. Keep a standalone tag, a service
        // tag or a WEB next to a height, codec, container or size.
        (.webDL, #"^\s*web\s*$|amzn[ ._-]web|[0-9]{1,6}(?:[.,][0-9]{1,3})?\s*[gm]i?b\s+web\s*$|(?:4k|uhd|(?:[0-9]{3,5}\s*[x×]\s*)?(?:2160|1440|1080|720|576|540|480)[pi]?)[\s._-]+web(?=\s*$|[\s._-]+(?:(?:aac|eac3|ac3|dts|ddp?)(?:[12567][.][01])?|[xh][._-]?26[45]|av1|hevc|atmos|hdr10\+?|dv)(?![a-z0-9])|[\s·]+(?:💾\s*)?[0-9]{1,6}(?:[.,][0-9]{1,3})?\s*[gm]i?b(?![a-z0-9]|\s*\/))"#)
    ].map { ($0, regex(boundedPattern($1))) }

    static func sourceGrade(_ text: String) -> SourceGrade? {
        let range = NSRange(text.startIndex..., in: text)
        for (grade, pattern) in gradePatterns {
            if pattern?.firstMatch(in: text, range: range) != nil { return grade }
        }
        return nil
    }

    /// Extra evidence inside a sometimes very broad add-on bingeGroup. Never parse
    /// transport URLs or treat a bare episode number as a resolution.
    struct EpisodeFile: Sendable {
        let height: Int?
        let grade: SourceGrade?
        let teamKey: String?
        let numberedFileKey: String?
    }

    /// All explicit heights count when deciding whether a file meets a promised minimum.
    static func minimumEpisodeHeight(_ name: String) -> Int? {
        // A lower explicit size in the basename wins over marketing labels such as UHD.
        let sizes = regex(#"(?<![a-z0-9])(?:[0-9]{3,5}\s*[x×]\s*|(?=[0-9]{3,4}[pi]))(2160|1440|1080|720|576|540|480|360|240)(?:[pi][0-9]{0,3})?(?![a-z0-9])"#)
        return sizes?.matches(in: name, range: NSRange(name.startIndex..., in: name)).compactMap { match in
            Range(match.range(at: 1), in: name).flatMap { Int(name[$0]) }
        }.min() ?? (boundedMatch(name, "4k|uhd") ? 2160 : nil)
    }

    /// Only an explicit picture tag can contradict a measured resolution.
    /// Audio package names such as DTS-HD do not describe video height.
    static func watchedPictureHeight(_ text: String) -> Int? {
        let text = text.lowercased()
        if let height = minimumEpisodeHeight(text) { return height }
        if boundedMatch(text, #"ultra[ ._-]*hd"#) { return 2160 }
        let tags = text.replacingOccurrences(of: #"\b(?:(?:dts(?::x)?|true|dolby)[ ._-]*hd|hd[ ._-]+(?:audio|ma))\b"#,
                                             with: " ", options: .regularExpression)
        if boundedMatch(tags, "sd") { return 480 }
        if boundedMatch(tags, #"fhd|full[ ._-]?hd|hd[ ._-]?1080[pi]?"#) { return 1080 }
        return boundedMatch(tags, "hd") ? 720 : nil
    }

    // A 4K heading cannot override a conflicting member or description.
    static func watchedPictureHeight(_ stream: CoreStream) -> Int? {
        [stream.name, stream.description, stream.behaviorHints?.filename, perFileURLLabel(stream)]
            .compactMap { $0 }.flatMap { $0.split(whereSeparator: \.isNewline) }
            .compactMap { watchedPictureHeight(perFileTags($0.lowercased())) }.min()
    }

    private static func episodeBasename(_ stream: CoreStream) -> String {
        let base = stream.behaviorHints?.filename?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last
        return stripTemplateBlobs(base?.lowercased() ?? "")
    }

    static func episodeFile(_ stream: CoreStream) -> EpisodeFile {
        episodeFile(stream, basename: episodeBasename(stream))
    }

    static func episodeFile(_ stream: CoreStream, basename name: String) -> EpisodeFile {
        let height = minimumEpisodeHeight(name)
        let grade = sourceGrade(name) ?? sourceGrade(technicalTags(signature(stream)))
        func key(_ value: String) -> String {
            Data(SHA256.hash(data: Data(value.utf8)).prefix(16)).base64EncodedString()
        }
        // Recognise a repeat without guessing how absolute episodes map to seasons.
        let numbered = matches(name, #"(?:^|\s+\p{Pd}\s+)[0-9]{1,4}(?:v[0-9]+)?(?=[ ._\[]|$)"#)
        return EpisodeFile(height: height, grade: grade, teamKey: fileTeam(name).map(key),
                           numberedFileKey: numbered ? key(name) : nil)
    }

    /// Some per-file releases use a final parenthesized encoder credit, e.g.
    /// "(2160p x265 10bit Team)". Compare it locally without changing saved team keys.
    static func perFileTeam(_ file: String) -> String? {
        fileTeam(file) ?? firstMatch(file, #"(?<=\b(?:8|10|12)bit )[a-z][a-z0-9]{2,23}(?=\)\.(?:mkv|mp4|m4v|webm|mov)$)"#)
    }

    private static let episodeMarker = #"(?i)(?<![a-z0-9])(?:s[0-9]{1,4}[ ._-]?ep?|[0-9]{1,3}x)[0-9]{1,4}(?:v[0-9]+)?(?![a-z0-9])"#

    /// Read each numbered member on its own. A provider's quality-only heading
    /// cannot turn the series title on the next line into a technical tag.
    static func perFileTags(_ text: String, audioOnly: Bool = false) -> String {
        guard let episode = firstMatch(text, episodeMarker),
              let end = text.range(of: episode)?.upperBound else { return text }
        let suffix = String(text[end...])
        guard audioOnly else { return suffix }
        guard let marker = technicalTagsStart(suffix) else { return suffix }
        // A descriptive episode title can intervene before the height. A
        // language alongside a release or encoding tag is technical evidence
        // regardless of which order the provider printed those tags in.
        let prefix = suffix[..<marker].trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if bareEpisodeCodes.contains(prefix) { return String(suffix[marker...]) }
        if prefix.hasPrefix("german"), matches(prefix, #"^german[._ -]+dl[0-9]+$"#) { return suffix }
        if declaredAudioCodes[prefix] != nil || episodeAudioLabels[prefix] != nil || sourceGrade(prefix) != nil || hdrTag(prefix) != nil
            || boundedMatch(prefix, #"audio|[xh][ ._-]?26[45]|hevc|avc|av1|[0-9]{1,2}bit|aac|e-?ac3|ac3|dts|truehd|atmos"#) {
            return suffix
        }
        let technical = String(suffix[marker...])
        guard !prefix.isEmpty, matches(technical, #"^(?:2160|1080|720|480)p?(?![0-9])"#) else { return technical }
        // Keep a run of language tags next to the height, including a
        // trailing REPACK. Earlier words still belong to the episode title.
        // The first language can be inside a technical block following
        // the episode title, e.g. "Half Loop (FRENCH 1080p WEB-DL)".
        var words = prefix.split(whereSeparator: { " ._-+/([{".contains($0) })[...]
        if words.last == "repack" || words.last == "proper" { words = words.dropLast() }
        var start: String.Index?
        while let word = words.last, word.count != 2 || word == "cz",
              sceneAudioLabels.contains(String(word)) || episodeAudioLabels[String(word)] != nil {
            start = word.startIndex
            words = words.dropLast()
        }
        guard let start else { return technical }
        let labels = String(prefix[start...])
        // Names such as "Pol" and phrases such as "Going Dutch" precede the
        // height too. Keep explicit audio badges, lists and technical tags.
        if bareEpisodeCodes.contains(labels)
            || (!words.isEmpty && episodeAudioLabels[labels] != nil && sceneLanguages[labels] == nil
                && declaredAudioCodes[labels] == nil
                && labels.count > 3 && labels.first?.isLetter == true) {
            return technical
        }
        guard withoutSubtitleLabels(prefix, pattern: episodeSubtitleLabelPattern).hasSuffix(labels) else { return technical }
        return labels + "." + technical
    }

    // A prefix such as ITA.ENG.1080p can name the audio, even when a bare
    // three-letter token elsewhere could be the release team. Only strip a
    // complete language list containing the requested track, before height.
    static func afterAudioList(_ tags: String, including language: String) -> String? {
        guard let digit = tags.firstIndex(where: \.isNumber), digit != tags.startIndex,
              matches(String(tags[digit...]), #"^(?:2160|1080|720|480)p?(?![0-9])"#) else { return nil }
        let labels = tags[..<digit].split(whereSeparator: { " ._-+/".contains($0) })
        guard !labels.isEmpty, let code = TrackLanguage(language)?.base else { return nil }
        var heard = false
        for word in labels {
            let label = String(word)
            guard word.count >= 3, let track = declaredAudioCodes[label] ?? episodeAudioLabels[label] else { return nil }
            if track == code { heard = true }
        }
        return heard ? String(tags[digit...]) : nil
    }

    static func perFileTags(_ stream: CoreStream) -> String {
        [stream.name, stream.description, stream.behaviorHints?.filename].compactMap { $0 }
            .flatMap { $0.lowercased().split(whereSeparator: \.isNewline) }
            .map { perFileTags(String($0)) }.joined(separator: " ")
    }

    enum PerFileService: Equatable {
        case unlabelled, identified(String)

        func admits(_ next: Self?, recovering: Bool) -> Bool {
            // An already proven release can omit both labels. The alternate
            // needs a positive service match even when its token is unchanged.
            self == next && (!recovering || self != .unlabelled)
        }
    }

    /// A ranking preference can choose the first service it recognizes. An
    /// automatic change of file must account for every service claim instead.
    static func perFileService(_ stream: CoreStream, addon: String, includeTorrent: Bool = false) -> PerFileService? {
        let url = stream.playableURL
        guard url != nil || (includeTorrent && stream.isTorrent) else { return nil }
        let raw = [signature(stream), addon, url?.host ?? "", url?.path ?? ""].joined(separator: " ").lowercased()
        let tags = [perFileTags(stream), addon, url?.host ?? "", url?.deletingLastPathComponent().path ?? "",
                    perFileTags(url?.lastPathComponent.lowercased() ?? "")].joined(separator: " ").lowercased()
        var claims = Set<String>()
        let services: [(String, String?)] = [
            ("rd", "real[ ._-]?debrid|rd"), ("ad", "all[ ._-]?debrid"), ("pm", "premiumize"),
            ("tb", "torbox"), ("dl", "debrid[ ._-]?link"), ("oc", "offcloud"), ("ed", "easy[ ._-]?debrid"),
            ("pp", "pikpak"), ("putio", "put[.]?io"), ("st", nil), ("db", nil)
        ]
        guard let markers = regex(#"\[([a-z]{2,8})(?:[+⚡⏳⬇🔄]|\s+download|\s+[cu]\])"#) else { return nil }
        for match in markers.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)) {
            guard let range = Range(match.range(at: 1), in: raw),
                  services.contains(where: { $0.0 == raw[range] }) else { return nil }
        }
        for (code, name) in services {
            if name.map({ boundedMatch(tags, $0) }) == true
                || matches(raw, #"\[\#(code)(?![a-z0-9])|(?<![a-z0-9])\#(code)\s*[+⚡⏳⬇🔄]|\(\s*\#(code)\s*\)"#) {
                claims.insert(code)
            }
        }
        guard claims.count <= 1 else { return nil }
        return claims.first.map(PerFileService.identified) ?? .unlabelled
    }

    // The engine stream endpoint names an opaque handle, not a release.
    // A plainly numbered file or an explicit quality claim still has weight.
    private static func isStreamHandle(_ url: URL) -> Bool {
        guard url.pathComponents.suffix(3).dropLast().elementsEqual(["engine", "stream"]),
              ["", "mkv", "mp4", "m4v", "webm", "mov", "avi", "ts", "m2ts", "m3u8", "mpd"]
                .contains(url.pathExtension.lowercased()) else { return false }
        let token = url.deletingPathExtension().lastPathComponent
        guard (20...4096).contains(token.utf8.count),
              token.utf8.contains(where: { (65...90).contains($0) }),
              token.utf8.contains(where: { (97...122).contains($0) }),
              token.utf8.contains(where: { (48...57).contains($0) }) else { return false }
        let key = token.lowercased()
        return matches(key, #"^[a-z0-9_-]+$"#) && !matches(key, #"s[0-9]{1,4}[_-]*e[0-9]{1,4}"#) &&
            !boundedMatch(key, #"season|episode|(?:s|ep?)?[0-9]{1,4}|[0-9]{1,3}x[0-9]{1,4}|sample|trailer|audio"#) &&
            !namesFrenchDub(key) && !langTokens.keys.contains(where: { claimsAudioLanguage(key, $0) }) &&
            minimumEpisodeHeight(key) == nil && sourceGrade(key) == nil
    }

    static func perFileURLLabel(_ stream: CoreStream) -> String? {
        stream.playableURL.flatMap { perFileURLLabel($0) }
    }

    static func perFileURLLabel(_ url: URL) -> String? {
        // A simple opaque transport key such as play.mkv supplies no title.
        if isStreamHandle(url) { return nil }
        let key = url.deletingPathExtension().lastPathComponent.lowercased()
        if matches(key, #"^[a-z0-9]+$"#) || UUID(uuidString: key) != nil { return nil }
        if key.contains("-"), key.contains("_"), matches(key, #"^[a-z0-9]+(?:[-_][a-z0-9]+)+$"#),
           !boundedMatch(key, #"s[0-9]{1,4}(?:e[0-9]{1,4})?|[0-9]{1,3}x[0-9]{1,4}|(?:19|20)[0-9]{2}|season|episode|movie|sample|trailer"#),
           minimumEpisodeHeight(key) == nil, sourceGrade(key) == nil, junkClass(key) == nil { return nil }
        return url.lastPathComponent
    }

    static func withoutReleasePrefix(_ name: String) -> String {
        name.replacingOccurrences(of: #"^\[[a-zA-Z0-9_-]{2,24}\][ ._-]+"#, with: "", options: .regularExpression)
    }

    // A year before the episode belongs to the series. The catalogue's display
    // scorer instead treats a year as the end of the title. Keep that distinction
    // local to continuation. The caller still has to prove the actual coordinates.
    static func numberedTitle(_ label: String) -> String? {
        let range = NSRange(label.startIndex..., in: label)
        // An absolute number can end the title or lead into file tags. A
        // decimal size or a channel count after a dash is not an episode.
        let absolute = #"(?i)[ _]+\p{Pd}[ _]+[0-9]{1,3}(?:v[0-9]+)?(?=$|[._](?![0-9])|[ _]*[\[(]|[ ._]+(?:4k|[0-9]{3,4}[pi]))"#
        let marker = regex(episodeMarker)?.firstMatch(in: label, range: range)
            ?? regex(absolute)?.firstMatch(in: label, range: range)
        guard let marker, let match = Range(marker.range, in: label) else { return nil }
        var prefix = String(label[..<match.lowerBound].drop { !$0.isLetter && !$0.isNumber && $0 != "[" })
        if prefix.hasPrefix("[") { prefix = withoutReleasePrefix(prefix) }
        let name = SourceTitleMatch.normalized(prefix)
        if name == "episode", prefix.contains(":") { return nil }
        return name.isEmpty ? nil : name
    }

    // A display line may use a site tag, different separators/container or
    // an episode name between the coordinate and the same technical tags.
    static func isEpisodeDisplayName(_ leaf: String, of member: String) -> Bool {
        if leaf.hasSuffix(member) {
            let lead = leaf.dropLast(member.count)
            let words = lead.filter { $0.isLetter || $0.isNumber }
            if words.isEmpty || words == "file" || words == "filename" || words == "name" { return true }
            // A pack heading may share a line with the exact member. Keep the
            // separator, so a longer filename cannot pass by its suffix alone.
            let prefix = lead.trimmingCharacters(in: .whitespaces)
            if let separator = prefix.last, ">›»→➜➤➡|:–—-".contains(separator),
               !matches(prefix, episodeMarker),
               !matches(prefix, #"(?i)(?<![a-z0-9])(?:e(?:p(?:isode)?)?[ ._-]*[0-9]{1,4})(?![a-z0-9])|\.(?:mkv|mp4|avi|mov|ts|m2ts|webm|wmv|flv|m4v)(?![a-z0-9])"#) {
                return true
            }
        }
        func tokens(_ file: String) -> [Substring] {
            let stem = (file as NSString).deletingPathExtension.replacingOccurrences(
                of: #"^\[(?:[a-z0-9-]+\.)+[a-z]{2,12}\]|\[(?:[a-z0-9-]+\.)+[a-z]{2,12}\]$"#,
                with: " ", options: .regularExpression)
            return SourceTitleMatch.normalized(stem).split(separator: " ")
        }
        let expected = tokens(member), shown = tokens(leaf)
        if expected == shown { return true }
        guard shown.count > expected.count,
              let index = expected.firstIndex(where: { matches(String($0), #"^s[0-9]{1,4}ep?[0-9]{1,4}$"#) }),
              index + 1 < expected.count, matches(String(expected[index + 1]), #"^(?:[0-9]{3,4}[pi]|4k)$"#),
              shown.starts(with: expected[...index]), shown.suffix(expected.count - index - 1).elementsEqual(expected[(index + 1)...])
        else { return false }
        return shown[(index + 1)...].prefix(shown.count - expected.count).allSatisfy { $0.allSatisfy(\.isLetter) }
    }

    /// Check each direct filename and numbered line independently. A pack
    /// heading without an episode cannot overrule a proven numbered member.
    static func perFileSeries(_ stream: CoreStream, title: String, required: Bool, watchedYear: Int? = nil) -> Bool {
        let target = SourceTitleMatch.Target(title: title)
        let expected = SourceTitleMatch.normalized(title)
        var year = watchedYear ?? SourceTitleMatch.year(from: expected)
        let file = episodeBasename(stream)
        var proven = false
        var numberedFile = false
        for (field, direct) in [(file, true), (perFileURLLabel(stream) ?? "", true),
                                (stream.description ?? "", false), (stream.name ?? "", false)] {
            for line in field.split(whereSeparator: \.isNewline) {
                if numberedFile && line.lowercased() == file { continue }
                var label = String(line)
                if !direct && numberedFile {
                    let display = label.trimmingCharacters(in: .whitespaces).lowercased()
                    if !file.isEmpty, (display.hasPrefix("[") || display.hasSuffix(file)),
                       isEpisodeDisplayName(display, of: file) { continue }
                    // A display heading can surround the number with an episode
                    // title or a size. EpisodeHeadings compares the edition.
                    func coordinates(_ marker: String) -> [Int] {
                        marker.split(whereSeparator: { !$0.isNumber }).prefix(2).compactMap { Int($0) }
                    }
                    if let marker = firstMatch(label, episodeMarker), let member = firstMatch(file, episodeMarker),
                       coordinates(marker) == coordinates(member),
                       label.contains(where: \.isWhitespace) || field.lowercased().contains(file),
                       !matches(label, #"(?i)^\s*(?:file|folder)\s*:|[/\\]|\.(?:mkv|mp4|avi|mov|ts|m2ts|webm|wmv|flv|m4v)(?![a-z0-9])"#) {
                        continue
                    }
                    // Strip only presentation labels. The series and episode after
                    // them still veto the file when either conflicts.
                    if let tag = label.range(of: #"(?i)^\s*(?:folder|file|title)\s*:\s*"#, options: .regularExpression) {
                        label.removeSubrange(tag)
                    }
                    if matches(label, #"(?i)^\s*file\s+s[0-9]{1,4}[ ._-]?ep?[0-9]{1,4}(?:\s+[0-9.,]+\s*[kmgt]i?b)?\s*$"#)
                        || matches(label, #"(?i)^\s*(?:web[ ._-]?dl|blu[ ._-]?ray|webrip)\s*-\s*[0-9.,]+\s*\([kmgt]i?b\)\s*$"#) {
                        continue
                    }
                }
                let name = numberedTitle(label)
                if let name {
                    if let stated = SourceTitleMatch.year(from: name) {
                        if let year, year != stated { return false }
                        // The display matcher stops at the first year. An
                        // intervening year must not hide additional title words.
                        guard name == expected || name.hasSuffix(" \(stated)") else { return false }
                        year = stated
                    }
                    if direct { numberedFile = true }
                    if name == expected { proven = true; continue }
                } else if (!direct && numberedFile) || matches(label, #"(?i)^\s*episode\s*:\s*s[0-9]{1,4}e[0-9]{1,4}\s*$"#) {
                    continue
                }
                guard let score = SourceTitleMatch.score(texts: [label], target: target) else {
                    if name != nil { return false }
                    continue
                }
                guard score == 100 || SourceTitleMatch.score(texts: [withoutReleasePrefix(label)], target: target) == 100
                else { return false }
                proven = true
            }
        }
        return proven || !required
    }

    /// Compute the watched side once for this reply. A translated name must
    /// be corroborated by both numbered files, including any edition year.
    // A country or remake year can be stated only on the folder line. Compare
    // it with the catalogue and observed edition, never with a provider name.
    private struct EpisodeHeadings {
        let names: Set<String>
        let watched: Set<String>
        let year: Int?

        private static func years(_ name: String) -> ClosedRange<Int>? {
            guard let first = SourceTitleMatch.year(from: name) else { return nil }
            // Heading punctuation has already been normalized to spaces.
            if let last = Int(name.suffix(4)), first < last, last <= 2099, name.hasSuffix(" \(first) \(last)") {
                return first...last
            }
            return first...first
        }

        private static func edition(_ name: String) -> String {
            var title = name
            if let span = years(name), name.hasSuffix(" \(span.upperBound)") {
                title.removeLast(span.lowerBound == span.upperBound ? 5 : 10)
            }
            if title.hasSuffix(" usa") { title.removeLast() }
            return title
        }

        private static let regions = Set(Locale.Region.isoRegions.map { $0.identifier.lowercased() })
            .union(["uk", "usa", "aus"]).subtracting(["tv", "nf"])

        private static func base(_ name: String) -> String {
            guard let space = name.lastIndex(of: " "),
                  regions.contains(String(name[name.index(after: space)...])) else { return name }
            return String(name[..<space])
        }

        private static func labels(_ row: CoreStream, for catalogue: String) -> [String] {
            var titles: [String] = []
            for case let field? in [row.name, row.description] where field.utf8.count <= 4096 {
                for line in field.split(whereSeparator: \.isNewline) {
                    if let filename = row.behaviorHints?.filename, line == filename { continue }
                    let label = String(line.drop { !$0.isLetter && !$0.isNumber && $0 != "[" })
                    let number = label.range(of: episodeMarker, options: .regularExpression)
                    let season = label.range(
                        of: #"(?i)(?<![a-z0-9])(?:s(?:eason)?[ ._-]*[0-9]{1,4}|[0-9]{1,4}(?:st|nd|rd|th)[ ._-]+season|season[ ._-]+(?:one|two|three|four|five|six|seven|eight|nine|ten))(?![a-z0-9])"#,
                        options: .regularExpression)
                    let marker = [season?.lowerBound, number?.lowerBound].compactMap { $0 }.min()
                    let explicit = label.range(of: #"(?i)^(?:folder|title)\s*:\s*"#, options: .regularExpression)
                    if marker == nil && explicit == nil &&
                        !label.contains(where: { $0.isWhitespace || "(._-".contains($0) }) { continue }
                    var prefix = withoutReleasePrefix(String(label[..<(marker ?? label.endIndex)]))
                    if marker == nil {
                        if let tag = prefix.range(of: #"(?i)(?<![a-z0-9])(?:[0-9]{3,4}[pi]|4k|web[ ._-]?(?:dl|rip)|blu[ ._-]?ray)\b"#,
                                                  options: .regularExpression) {
                            prefix = String(prefix[..<tag.lowerBound])
                        }
                    }
                    prefix = prefix.replacingOccurrences(
                        of: #"(?i)^(?:(?:folder|file|title)\s*:\s*|(?:www\.)?[\w.-]+\.[a-z]{2,}\s+-\s+)"#,
                        with: "", options: .regularExpression)
                    let name = SourceTitleMatch.normalized(prefix.replacingOccurrences(
                        of: #"(?i)\b(?:complete(?:[ ._-]+series)?|serie[ ._-]+completa)[ ._-]*$"#,
                        with: "", options: .regularExpression))
                    guard !name.isEmpty, !["file", "episode", "folder", "season"].contains(name),
                          minimumEpisodeHeight(name) == nil else { continue }
                    if marker == nil && explicit == nil {
                        guard !catalogue.isEmpty, name.hasPrefix(catalogue + " ") else { continue }
                        let tail = String(name.dropFirst(catalogue.count + 1))
                        guard matches(tail, #"^(?:[a-z]{2,3}(?: (?:19|20)[0-9]{2})?|(?:19|20)[0-9]{2})$"#) else { continue }
                    }
                    titles.append(name)
                }
            }
            return titles
        }

        let catalogue: String
        init(title: String, filename: String?, watching current: CoreStream? = nil) {
            let name = filename.flatMap(numberedTitle)
            let title = SourceTitleMatch.normalized(title)
            let base = Self.edition(title)
            catalogue = base
            let labels = current.map { Self.labels($0, for: base) } ?? []
            watched = Set(labels)
            year = SourceTitleMatch.year(from: name) ?? SourceTitleMatch.year(from: title)
                ?? labels.lazy.compactMap { SourceTitleMatch.year(from: $0) }.first
            names = Set(([title, name].compactMap { $0 } + labels).map(Self.edition))
        }

        enum Match { case plain, unfamiliar, conflict }

        func match(_ row: CoreStream) -> Match {
            var unfamiliar = false
            for label in Self.labels(row, for: catalogue) {
                if watched.contains(label) { continue }
                let edition = Self.edition(label)
                let base = Self.base(edition)
                let known = names.contains(edition)
                if names.contains(where: { Self.base($0) == base }) {
                    if !known && base != edition { return .conflict }
                    if let year, let stated = Self.years(label), !stated.contains(year) {
                        // Providers can use a production or premiere year. A
                        // stated run of seasons must include the known year.
                        if stated.lowerBound != stated.upperBound || abs(year - stated.lowerBound) > 1 { return .conflict }
                    }
                }
                if !known { unfamiliar = true }
            }
            guard unfamiliar else { return .plain }
            // A folder label, duration or episode title is weaker evidence than
            // a matching numbered filename. It cannot prove a bare member.
            guard let name = numberedTitle(episodeBasename(row)), names.contains(Self.edition(name)) else { return .conflict }
            return .unfamiliar
        }
    }

    /// The watched row can carry a translated heading of its own. The same one above the next file is no conflict.
    static func permitsEpisodeHeadings(_ row: CoreStream, title: String, watchedFilename: String?,
                                       watching current: CoreStream? = nil) -> Bool {
        EpisodeHeadings(title: title, filename: watchedFilename, watching: current).match(row) != .conflict
    }

    static func preferringPlainHeadings(_ rows: [CoreStream], watching current: CoreStream?, title: String? = nil) -> [CoreStream] {
        let file = current.map(episodeBasename)
        guard rows.count > 1, let title = title ?? file.flatMap(numberedTitle) else { return rows }
        let headings = EpisodeHeadings(title: title, filename: file, watching: current)
        let plain = rows.filter { headings.match($0) == .plain }
        return plain.isEmpty ? rows : plain
    }

    static func sameSeriesSpelling(_ rows: [CoreStream], watching current: CoreStream) -> [CoreStream] {
        guard rows.count > 1, let name = numberedTitle(episodeBasename(current)) else { return rows }
        let rows = preferringPlainHeadings(rows, watching: current, title: name)
        let identical = rows.filter { numberedTitle(episodeBasename($0)) == name }
        return identical.isEmpty ? rows : identical
    }

    struct WatchedSeries {
        private let headings: EpisodeHeadings
        private let title: String
        private let witnessed: String?
        private let year: Int?
        private let matchesCatalogue: Bool

        init(watching current: CoreStream, title: String) {
            self.title = title
            let file = episodeBasename(current)
            let name = numberedTitle(file)
            headings = EpisodeHeadings(title: title, filename: name != nil ? file : perFileURLLabel(current), watching: current)
            year = headings.year
            matchesCatalogue = perFileSeries(current, title: title, required: false)
            let catalogueYear = SourceTitleMatch.year(from: title)
            if !matchesCatalogue, let name, year == nil || catalogueYear == nil || year == catalogueYear,
               perFileSeries(current, title: name, required: true) {
                witnessed = name
            } else {
                witnessed = nil
            }
        }

        func admits(_ stream: CoreStream) -> Bool {
            guard headings.match(stream) != .conflict else { return false }
            if let witnessed {
                return numberedTitle(episodeBasename(stream)) == witnessed &&
                    perFileSeries(stream, title: witnessed, required: true)
            }
            return matchesCatalogue && perFileSeries(stream, title: title, required: true, watchedYear: year)
        }

        func hasPlainHeading(_ stream: CoreStream) -> Bool { headings.match(stream) == .plain }
    }

    static func witnessedSeries(_ stream: CoreStream, watching current: CoreStream, title: String) -> Bool {
        WatchedSeries(watching: current, title: title).admits(stream)
    }

    private static let sceneAudioLabels = Set(declaredAudioCodes.keys).union(sceneLanguages.keys)
        .union(["multi", "dual", "multiaudio", "dualaudio", "vff", "vfq", "vfi"])
    private static let sceneTeamSuffix: String = {
        let audio = sceneAudioLabels.sorted().map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return #"(?<![a-z0-9])(?:[xh]\.?26[45]|hevc|avc|av1)(?:[ ._](?:\#(audio))){0,2}-[a-z][a-z0-9]{2,23}(?=\.(?:mkv|mp4|m4v|webm|mov)$)"#
    }()

    private static func fileTeam(_ file: String) -> String? {
        // Fansub prefix or a terminal scene suffix after a codec. Bracketed
        // checksums, language, audio and encoding tags are not team names.
        let prefix = firstMatch(file, #"(?<=^\[)[a-z][a-z0-9]{2,23}(?:-raws)?(?=\][ ._-])"#)
        let suffix = firstMatch(file, sceneTeamSuffix)?.split(separator: "-").last.map(String.init)
        let teams = Set([prefix, suffix].compactMap { $0 }.filter { value in
            !matches(value, #"^(?:[a-f0-9]{8}|[xh]26[45]|hevc|avc|av1|web|webrip|bluray|remux|aac\d*|ac3|eac3|flac|opus|dts|truehd|hdr\d*|uhd|sdr|(?:dual|multi)(?:audio|subs?|dub)?|audio|subs?|dub(?:bed)?|eng|jpn|ita|rus|fre|fra|deu|ger|spa|hin|[a-z]{3}dub)$"#)
                && !sceneAudioLabels.contains(value) && !subtitleContextTokens.contains(value)
        })
        return teams.isEmpty ? nil : teams.sorted().joined(separator: "|")
    }

    /// Prefer the next episode from the same release family as what is playing:
    /// same resolution and flavor usually means the same release group, which the
    /// provider often already has hot.
    static func continuityBonus(_ s: CoreStream, hint: String?) -> Int {
        guard let hint, !hint.isEmpty else { return 0 }
        return continuityBonus(text: qualityText(s), hint: hint)
    }

    private static func continuityBonus(text: String, hint: String) -> Int {
        var bonus = 0
        if let height = explicitResolution(hint), [4000, 1080, 720].contains(height),
           explicitResolution(text) == height { bonus += 800 }
        if let tag = sourceGrade(hint)?.displayTag, sourceGrade(text)?.displayTag == tag {
            if tag == "Remux" { bonus += 500 }
            else if tag == "WEB" { bonus += 300 }
        }
        // Keep the watched signature's original vocabulary. A plain DV token
        // can inform the HDR filter without tightening automatic next admission.
        func continuityHDR(_ value: String) -> Bool {
            hdrTag(value) != nil || boundedMatch(positiveRangeEvidence(value), "dovi|dolby ?vision")
        }
        if continuityHDR(hint), continuityHDR(text) { bonus += 300 }
        return bonus
    }

    /// An exact bingeGroup match is the strongest next-episode signal there is:
    /// the add-on is telling us this stream is the same release as the last one,
    /// so auto-next stays on the same group with no quality jump mid-binge.
    static func bingeBonus(_ s: CoreStream, group: String?) -> Int {
        guard let group, !group.isEmpty, s.behaviorHints?.bingeGroup == group else { return 0 }
        return 2500
    }

    /// A user-pinned source floats above everything else. The bonus dwarfs the entire score range (the
    /// quality spread is 4313, cached is +8000, the source-type tier gap is 15000) so a matching stream
    /// wins the one-press auto-pick and tops the list - yet it is still only a *score*, so the player's
    /// invisible failover hops straight off it if it turns out to be dead. See `SourcePinStore.matches`.
    static func pinBonus(_ s: CoreStream, addon: String, groupID: String, pin: ResolvedPin?) -> Int {
        guard let pin, SourcePinStore.matches(s, addon: addon, groupID: groupID, pin: pin) else { return 0 }
        return 1_000_000
    }

    // MARK: Remembered usenet releases

    /// How far a release missing on every provider sinks: below every junk and avoid demotion and every caller
    /// bonus, so it is tried last but stays listed (never hidden). Smaller than a pin, which is the viewer's
    /// explicit "play THIS" and still wins, exactly as it does in add-on order.
    static let deadReleaseSink = -500_000

    /// What is remembered about a usenet row's release: the local engine's verdict for one of its links when
    /// the engine holds one (a dead hint never counts), else this device's own marks; nil for every other row
    /// and whenever nothing is remembered. The off-main source-list worker passes its captured snapshot;
    /// everything else reads the device memory.
    static func releaseVerdict(_ s: CoreStream, in snapshot: UsenetReleaseMemory.Snapshot? = nil) -> UsenetReleaseMemory.Verdict? {
        guard s.isUsenet else { return nil }
        // Another row can share this link. A saved-only lookup cannot establish
        // absence on the add-on's original providers, including rejected hints.
        let memory = snapshot ?? UsenetReleaseMemory.readingOverride.get() ?? UsenetReleaseMemory.shared.snapshot()
        return memory.verdict(forNZBURLs: s.usenetURLs, includesMissing: s.servers?.isEmpty != false, fileIdx: s.fileIdx)
    }

    /// Opening the listing and rendering the first frame are different observations.
    static func releaseLabel(_ s: CoreStream, in snapshot: UsenetReleaseMemory.Snapshot? = nil) -> String? {
        guard s.isUsenet else { return nil }
        let memory = snapshot ?? UsenetReleaseMemory.readingOverride.get() ?? UsenetReleaseMemory.shared.snapshot()
        switch releaseVerdict(s, in: memory) {
        case .dead?: return "Unavailable"
        case .opened?: return "Opened"
        case .played?: return memory.releaseOutcomes ? "Playback started" : "Opened"
        case nil: return nil
        }
    }

    private static func releaseSink(_ s: CoreStream, in snapshot: UsenetReleaseMemory.Snapshot? = nil) -> Int {
        releaseVerdict(s, in: snapshot) == .dead ? deadReleaseSink : 0
    }

    /// Add-on order is the viewer's "don't re-rank", so only a known-dead release moves, to the end, and the
    /// rest keep the add-on's order.
    private static func knownDeadLast(_ streams: [CoreStream], in snapshot: UsenetReleaseMemory.Snapshot? = nil) -> [CoreStream] {
        var live: [CoreStream] = []
        var dead: [CoreStream] = []
        for stream in streams {
            if releaseVerdict(stream, in: snapshot) == .dead { dead.append(stream) } else { live.append(stream) }
        }
        return dead.isEmpty ? streams : live + dead
    }

    static func knownDeadLast(_ groups: [CoreStreamSourceGroup],
                                      in snapshot: UsenetReleaseMemory.Snapshot? = nil) -> [CoreStreamSourceGroup] {
        groups.map { CoreStreamSourceGroup(id: $0.id, addon: $0.addon, streams: knownDeadLast($0.streams, in: snapshot)) }
    }

    /// Only an explicit session choice changes provider order within a manual list.
    /// A positive audio match moves ahead of other rows, with ties left exactly as supplied.
    static func manualSourceOrder(_ groups: [CoreStreamSourceGroup], language: String?,
                                  releases: UsenetReleaseMemory.Snapshot) -> [CoreStreamSourceGroup] {
        let hinted: [CoreStreamSourceGroup]
        if let language, !language.isEmpty {
            hinted = groups.map { group in
                var matches: [CoreStream] = [], other: [CoreStream] = []
                for stream in group.streams {
                    if advertisesAudio(stream, language: language) { matches.append(stream) }
                    else { other.append(stream) }
                }
                guard !matches.isEmpty, !other.isEmpty else { return group }
                return .init(id: group.id, addon: group.addon, streams: matches + other)
            }
        } else { hinted = groups }
        return releases.isEmpty ? hinted : knownDeadLast(hinted, in: releases)
    }

    /// The add-on-order pick: the first playable row, skipping a known-dead release while another is left.
    static func firstPlayable(_ groups: [CoreStreamSourceGroup]) -> CoreStream? {
        knownDeadLast(groups.flatMap { $0.streams }).first { $0.isPlaybackCandidate && !$0.isYouTubeTrailer }
    }

    /// The source the viewer last chose BY HAND for this show, remembered across episodes and launches
    /// (`SeriesSourceSticky`). Either signal earns the bonus ONCE: the add-on name - the app-owned identity,
    /// matched the same case-insensitive way a pin matches it - or the add-on's own bingeGroup id. A stream
    /// carrying both is not paid twice; the point is "same source", not "how many ways it looks the same".
    /// Strictly a bonus: stickiness must never become a filter, or the episode the remembered add-on has
    /// nothing for strands the viewer (MIS-260731-03).
    static func stickyBonus(_ s: CoreStream, addon: String, sticky: (addon: String?, bingeGroup: String?)?,
                            authoritative: Bool = true) -> Int {
        guard let sticky else { return 0 }
        let weight = authoritative ? stickyWeight : stickySoftWeight
        if let a = sticky.addon, !a.isEmpty, addon.caseInsensitiveCompare(a) == .orderedSame { return weight }
        if let g = sticky.bingeGroup, !g.isEmpty, s.behaviorHints?.bingeGroup == g { return weight }
        return 0
    }

    /// Demote an add-on that JUST failed (`ProviderHealth.penaltyActive`), so auto-next stops handing the next
    /// episode to a provider that has just true-stalled. A penalty, never an exclusion: the least-bad provider
    /// still wins when it is the only one that answers. Taken as a closure over the add-on name so the ranker
    /// stays free of the health store and tests can drive it, and applied by the callers BELOW rather than
    /// inside `computeScore`, whose memo is keyed only by stream fields plus a cached bit and has no time
    /// dimension - baked in there, a ten-minute penalty would outlive the failure for the life of the cache.
    static func healthPenalty(addon: String, isUnhealthy: ((String) -> Bool)?) -> Int {
        isUnhealthy?(addon) == true ? -stickyWeight : 0
    }

    /// Ceiling on the SUM of the caller-applied POSITIVE bonuses (continuity + binge + sticky).
    ///
    /// Each term is individually sized under the 15000 source-type tier step, but they ADD: continuity (max
    /// 1600) + binge (2500) + sticky (6000) is 10100 on one stream, and on top of `computeScore`'s own 14993
    /// that is 25093 against a 15000 step - enough for three hints to carry a stream across TWO steps of the
    /// user's explicit source-type order. That order is the anti-regression invariant `computeScore` documents,
    /// so the sum gets a ceiling rather than each term getting a smaller weight (shrinking the terms would
    /// weaken exactly the sticky signal diag-21 needs).
    ///
    /// 8000 keeps the OVERSHOOT bounded at 7993 (14993 + 8000 - 15000), which is under one step: a stream can
    /// still out-rank a slightly better-placed rival within the neighbouring step, exactly as the pre-existing
    /// continuity+binge pair already could (its overshoot was 4093, retained here by design - narrowing it
    /// would be a silent ranking change nobody asked for), but it can never reach two steps up.
    static let callerBonusCeiling = 8000

    /// The clamped caller-applied bonus block, used IDENTICALLY by `best` and `rankedCandidates` so the two
    /// cannot drift: the failover and the batch auto-retry both rely on `rankedCandidates.first` being exactly
    /// the stream `best` would have auto-picked.
    ///
    /// `pinBonus` is deliberately NOT in the sum: a pin is the user's explicit "play THIS" and is sized
    /// (1000000) to dominate every tier. `healthPenalty` is deliberately NOT in it either: it is negative, and
    /// clamping a sum that includes it would let the ceiling silently cancel a demotion - it is applied by the
    /// callers AFTER this, unclamped, so a penalized provider always loses exactly its `stickyWeight`.
    static func callerBonuses(_ s: CoreStream, addon: String, hint: String?, binge: String?,
                              sticky: (addon: String?, bingeGroup: String?)?,
                              stickyAuthoritative: Bool = true) -> Int {
        let sum = continuityBonus(s, hint: hint)
            + bingeBonus(s, group: binge)
            + stickyBonus(s, addon: addon, sticky: sticky, authoritative: stickyAuthoritative)
        return min(sum, callerBonusCeiling)
    }

    /// Coarse release flavor for a pin's human label only: Remux > BluRay > WEB, "" when none is tagged.
    static func releaseFlavor(_ s: CoreStream) -> String {
        sourceGrade(qualityText(s))?.displayTag ?? ""
    }

    /// best() with the continuity and bingeGroup bonuses applied on top of the base
    /// score. bingeGroup (exact, from the add-on) outweighs the quality-signature
    /// heuristic; both fall back to the plain best when absent.
    ///
    /// `sticky` is the source the viewer chose by hand for this show (`SeriesSourceSticky.preference`) and
    /// `providerPenalty` answers "has this add-on just failed" (`ProviderHealth.penaltyActive`). Both are
    /// optional and default to nil, so every existing caller ranks exactly as before, and both are applied
    /// HERE rather than inside the memoized `computeScore`, which is keyed only by stream fields.
    /// The user's explicit add-on-order mode is untouched by either: there, only a pin overrides the order.
    /// The positive hints go through `callerBonuses`, whose ceiling is what keeps their SUM from crossing more
    /// than one step of the user's source-type order.
    static func best(_ groups: [CoreStreamSourceGroup], continuity hint: String?, binge: String? = nil,
                     pin: ResolvedPin? = nil, episodeTitle: String? = nil, sticky: (addon: String?, bingeGroup: String?)? = nil,
                     stickyAuthoritative: Bool = true,
                     preserveChosenRelease: Bool = false,
                     desiredAudioLanguage: String? = nil,
                     qualityFloor: Int? = nil,
                     keepInstantSource: Bool = false,
                     providerPenalty: ((String) -> Bool)? = nil,
                     debridCachedHashes: Set<String> = []) -> CoreStream? {
        if preserveChosenRelease {
            return rankedCandidates(groups, continuity: hint, binge: binge, pin: pin, sticky: sticky,
                                    stickyAuthoritative: stickyAuthoritative, preserveChosenRelease: true,
                                    desiredAudioLanguage: desiredAudioLanguage, qualityFloor: qualityFloor,
                                    keepInstantSource: keepInstantSource,
                                    providerPenalty: providerPenalty, debridCachedHashes: debridCachedHashes).first
        }
        let groups = applyUserFilters(groups, debridCachedHashes: debridCachedHashes, episodeTitle: episodeTitle)
        if SourcePreferences.reading.useAddonOrder {
            // Add-on order is the user's explicit "don't re-rank" choice, but a pin is an even more
            // explicit "play THIS" - so an applicable pin still wins, falling back to add-on order.
            if pin != nil, let hit = firstPinned(groups, pin: pin) { return hit }
            return firstPlayable(groups)
        }
        let hasHint = hint?.isEmpty == false
        let hasBinge = binge?.isEmpty == false
        // The sticky record and the health penalty are ranking signals in their own right, so either one
        // alone must keep this scoring path instead of falling through to the plain best().
        let hasSticky = sticky?.addon?.isEmpty == false || sticky?.bingeGroup?.isEmpty == false
        guard hasHint || hasBinge || pin != nil || hasSticky || providerPenalty != nil else {
            return best(groups, pin: pin, episodeTitle: episodeTitle, debridCachedHashes: debridCachedHashes)
        }
        let candidates = playablePairs(groups)
        return candidates.max { lhs, rhs in
            (score(lhs.stream, debridCachedHashes: debridCachedHashes)
                + callerBonuses(lhs.stream, addon: lhs.addon, hint: hint, binge: binge, sticky: sticky,
                                stickyAuthoritative: stickyAuthoritative)
                + pinBonus(lhs.stream, addon: lhs.addon, groupID: lhs.groupID, pin: pin)
                + healthPenalty(addon: lhs.addon, isUnhealthy: providerPenalty)) <
            (score(rhs.stream, debridCachedHashes: debridCachedHashes)
                + callerBonuses(rhs.stream, addon: rhs.addon, hint: hint, binge: binge, sticky: sticky,
                                stickyAuthoritative: stickyAuthoritative)
                + pinBonus(rhs.stream, addon: rhs.addon, groupID: rhs.groupID, pin: pin)
                + healthPenalty(addon: rhs.addon, isUnhealthy: providerPenalty))
        }?.stream
    }

    /// The full playable candidate list ranked EXACTLY as `best(_:continuity:binge:pin:sticky:providerPenalty:)`
    /// picks its winner (score + the `callerBonuses` block + pin + health penalty), best-first, de-duplicated
    /// by playable URL. Feeds the batch-download
    /// auto-retry (#119 remainder): on a failed episode it drops the winning source and queues the NEXT distinct
    /// source with the identical ranking the batch used. Returns [] when nothing is playable. In the user's
    /// explicit add-on-order mode the list keeps add-on/list order (the "don't re-rank" choice) but still fronts
    /// an applicable pin, matching best()'s add-on-order branch, so candidates.first is best()'s winner.
    /// Every term above must stay in lockstep with best(): the failover and auto-retry rely on
    /// candidates.first being exactly the stream best() would have auto-picked.
    static func rankedCandidates(_ groups: [CoreStreamSourceGroup], continuity hint: String?, binge: String? = nil,
                                 pin: ResolvedPin? = nil, sticky: (addon: String?, bingeGroup: String?)? = nil,
                                 stickyAuthoritative: Bool = true,
                                 preserveChosenRelease: Bool = false,
                                 desiredAudioLanguage: String? = nil,
                                 qualityFloor: Int? = nil,
                                 keepInstantSource: Bool = false,
                                 strictEpisode: Bool = false, episodeTitle: String? = nil,
                                 providerPenalty: ((String) -> Bool)? = nil,
                                 debridCachedHashes: Set<String> = []) -> [CoreStream] {
        // The actual selected audio owns binge ranking, including the optional preferred-audio filter.
        // Install it for this synchronous transaction without changing the viewer's saved global setting.
        if preserveChosenRelease, let desiredAudioLanguage, TrackLanguage(desiredAudioLanguage) != nil,
           TrackPreferences.current.audioLanguages != [desiredAudioLanguage] {
            return TrackPreferences.$audioLanguagesOverride.withValue([desiredAudioLanguage]) {
                rankedCandidates(groups, continuity: hint, binge: binge, pin: pin, sticky: sticky,
                                 stickyAuthoritative: stickyAuthoritative, preserveChosenRelease: true,
                                 desiredAudioLanguage: desiredAudioLanguage, qualityFloor: qualityFloor,
                                 keepInstantSource: keepInstantSource, strictEpisode: strictEpisode, episodeTitle: episodeTitle,
                                 providerPenalty: providerPenalty, debridCachedHashes: debridCachedHashes)
            }
        }
        // Automatic episode transitions admit only sources that keep the watched class and resolution. The
        // watched add-on and release lead below; any other admitted source is the fallback, so a silent or
        // incomplete watched add-on never strands the viewer at the source list.
        let eligible = strictEpisode ? automaticEpisodeGroups(groups, qualityFloor: qualityFloor,
            keepInstantSource: keepInstantSource) : groups
        let groups = applyUserFilters(eligible, debridCachedHashes: debridCachedHashes,
                                      episodeTitle: strictEpisode ? episodeTitle : nil)
        let pairs = playablePairs(groups)
        // Only binge/preload and batch callers opt in. Source-list presentation and fresh auto-picks
        // retain their normal ordering. This partition orders only candidates that passed admission.
        // Batch downloads keep their existing fallback list.
        // `keepInstantSource` is the owner's source-class rule for automatic binge picks: the episode being
        // watched played from a non-P2P source, so raw P2P torrents follow every non-P2P row.
        let releaseOrdered: [CoreStream]
        if strictEpisode {
            releaseOrdered = automaticEpisodeOrder(pairs, hint: hint, binge: binge, pin: pin, sticky: sticky,
                stickyAuthoritative: stickyAuthoritative, desiredAudioLanguage: desiredAudioLanguage,
                keepInstantSource: keepInstantSource, providerPenalty: providerPenalty,
                debridCachedHashes: debridCachedHashes)
        } else if preserveChosenRelease, sticky != nil || desiredAudioLanguage != nil || keepInstantSource {
            // Keep the group beside its stream: identical URLs/stream IDs from two add-ons do not
            // identify which add-on supplied the row. Avoid an O(n²) reverse lookup as well.
            releaseOrdered = pairs.enumerated().map { entry in
                let stream = entry.element.stream
                let addon = entry.element.addon
                let pinned = pinBonus(stream, addon: addon, groupID: entry.element.groupID, pin: pin) > 0
                let priority = ChosenReleaseContinuityPolicy.priority(
                    addon: addon, bingeGroup: stream.behaviorHints?.bingeGroup,
                    preferredAddon: sticky?.addon, preferredBingeGroup: sticky?.bingeGroup,
                    unhealthy: providerPenalty?(addon) == true
                )
                let rank = SourcePreferences.reading.useAddonOrder ? 0 :
                    score(stream, debridCachedHashes: debridCachedHashes)
                    + callerBonuses(stream, addon: addon, hint: hint, binge: binge, sticky: sticky,
                                    stickyAuthoritative: stickyAuthoritative)
                    + pinBonus(stream, addon: addon, groupID: entry.element.groupID, pin: pin)
                    + healthPenalty(addon: addon, isUnhealthy: providerPenalty)
                let compatible = !continuityLanguageMismatch(stream, desired: desiredAudioLanguage)
                let meetsFloor = ChosenReleaseContinuityPolicy.meetsFloor(resolution: resolutionRank(stream), floor: qualityFloor)
                let instant = !keepInstantSource || !isPeerToPeer(stream, debridCachedHashes: debridCachedHashes)
                return (stream: stream, offset: entry.offset, pinned: pinned, priority: priority, rank: rank,
                        compatible: compatible, meetsFloor: meetsFloor, instant: instant)
            }.sorted {
                ChosenReleaseContinuityPolicy.precedes(
                    pinned: $0.pinned, priority: $0.priority, rank: $0.rank, offset: $0.offset, meetsFloor: $0.meetsFloor,
                    otherPinned: $1.pinned, otherPriority: $1.priority, otherRank: $1.rank, otherOffset: $1.offset,
                    otherMeetsFloor: $1.meetsFloor,
                    languageCompatible: $0.compatible, otherLanguageCompatible: $1.compatible,
                    instant: $0.instant, otherInstant: $1.instant
                )
            }.map { $0.stream }
        } else if SourcePreferences.reading.useAddonOrder {
            // Mirror best()'s add-on-order branch EXACTLY: an applicable pin is the user's explicit
            // "play THIS", so front the pinned stream ahead of add-on/list order. The URL de-dup below
            // drops the pinned stream's second appearance, so candidates.first == best()'s winner.
            if pin != nil, let hit = firstPinned(groups, pin: pin) {
                releaseOrdered = [hit] + knownDeadLast(pairs.map { $0.stream })
            } else {
                releaseOrdered = knownDeadLast(pairs.map { $0.stream })
            }
        } else {
            releaseOrdered = pairs.enumerated()
                .map { (offset: $0.offset,
                        stream: $0.element.stream,
                        score: score($0.element.stream, debridCachedHashes: debridCachedHashes)
                            + callerBonuses($0.element.stream, addon: $0.element.addon,
                                            hint: hint, binge: binge, sticky: sticky,
                                            stickyAuthoritative: stickyAuthoritative)
                            + pinBonus($0.element.stream, addon: $0.element.addon, groupID: $0.element.groupID, pin: pin)
                            + healthPenalty(addon: $0.element.addon, isUnhealthy: providerPenalty)) }
                .sorted { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }   // stable within ties
                .map { $0.stream }
        }
        var seenURLs = Set<String>()
        return releaseOrdered.filter { s in
            if s.needsMovieFile, let hash = s.infoHash { return seenURLs.insert("movie:" + hash.lowercased()).inserted }
            guard let u = s.playableURL?.absoluteString else { return false }
            return seenURLs.insert(u).inserted
        }
    }

    /// The order of an automatic next-episode pick, after admission: the chosen audio language, then the watched
    /// add-on and release, then the watched source class (raw P2P follows every non-P2P row after a non-P2P
    /// episode), then the viewer's pin, then the generic rank (source-type tier, cache state, quality and
    /// continuity with the watched release). Rows outside the watched release get no add-on loyalty.
    ///
    /// The watched release leads whatever its row looks like: its hash often arrives before any debrid check, so
    /// it reads as a raw torrent. Every automatic resolver proves the debrid link of an instant series' hash and
    /// moves on to the next row when it cannot. A release hint names the watched release only when the anchored
    /// add-on carries it: the detail page and Continue Watching keep the last group they saw, which an in-player
    /// switch to another add-on does not update.
    private static func automaticEpisodeOrder(
        _ pairs: [(addon: String, groupID: String, stream: CoreStream)], hint: String?, binge: String?,
        pin: ResolvedPin?, sticky: (addon: String?, bingeGroup: String?)?, stickyAuthoritative: Bool,
        desiredAudioLanguage: String?, keepInstantSource: Bool, providerPenalty: ((String) -> Bool)?,
        debridCachedHashes: Set<String>
    ) -> [CoreStream] {
        let binge = anchoredReleaseHint(binge, anchoredAddon: sticky?.addon, pairs: pairs)
        let anchorRelease = [sticky?.bingeGroup, binge].lazy.compactMap { $0 }.first { !$0.isEmpty }
        let ordered = pairs.enumerated().map { entry in
            let stream = entry.element.stream
            let addon = entry.element.addon
            let rank = SourcePreferences.reading.useAddonOrder ? 0 :
                score(stream, debridCachedHashes: debridCachedHashes)
                + callerBonuses(stream, addon: addon, hint: hint, binge: binge, sticky: sticky,
                                stickyAuthoritative: stickyAuthoritative)
                + pinBonus(stream, addon: addon, groupID: entry.element.groupID, pin: pin)
                + healthPenalty(addon: addon, isUnhealthy: providerPenalty)
            return (stream: stream, offset: entry.offset, rank: rank,
                    compatible: !continuityLanguageMismatch(stream, desired: desiredAudioLanguage),
                    instant: !keepInstantSource || !isPeerToPeer(stream, debridCachedHashes: debridCachedHashes),
                    pinned: pinBonus(stream, addon: addon, groupID: entry.element.groupID, pin: pin) > 0,
                    watched: ChosenReleaseContinuityPolicy.isWatchedRelease(
                        addon: addon, bingeGroup: stream.behaviorHints?.bingeGroup,
                        signatureMatches: continuityMatchesFully(stream, hint: hint),
                        watchedAddon: sticky?.addon, watchedRelease: anchorRelease,
                        unhealthy: providerPenalty?(addon) == true))
        }.sorted {
            ChosenReleaseContinuityPolicy.precedesAutomatic(
                languageCompatible: $0.compatible, instant: $0.instant, pinned: $0.pinned, watched: $0.watched,
                rank: $0.rank, offset: $0.offset,
                otherLanguageCompatible: $1.compatible, otherInstant: $1.instant, otherPinned: $1.pinned,
                otherWatched: $1.watched, otherRank: $1.rank, otherOffset: $1.offset)
        }
        guard ordered.count > 1 else { return ordered.map(\.stream) }
        // Refine only the slots already earned by equivalent copies. Comparing
        // audio conditionally inside the global sort would not be transitive.
        struct Copies: Hashable {
            let source: String, addon: String, release: String
            let resolution: Int
            let instant: Bool, pinned: Bool, compatible: Bool
        }
        var positions: [Copies: [Int]] = [:]
        for (index, row) in ordered.enumerated() {
            // Without a group, the same named team tells equal copies apart from other releases.
            let group = row.stream.behaviorHints?.bingeGroup ?? ""
            guard let release = group.isEmpty ? episodeFile(row.stream).teamKey.map({ "team " + $0 }) : group else { continue }
            let pair = pairs[row.offset]
            let key = Copies(source: pair.groupID, addon: pair.addon, release: release,
                             resolution: resolutionRank(row.stream), instant: row.instant, pinned: row.pinned,
                             compatible: row.compatible)
            positions[key, default: []].append(index)
        }
        var result = ordered.map(\.stream)
        for slots in positions.values where slots.count > 1 {
            let largest = slots.compactMap { ordered[$0].stream.behaviorHints?.videoSize }.max() ?? 0
            let copies = slots.map { index in
                let stream = ordered[index].stream
                // With no previous size, only an explicit clip label can
                // affect ordering. All the original rows remain selectable.
                let extra = isEpisodeSupplement(stream, watched: largest)
                return (index: index, extra: extra, audio: episodeAudioPriority(stream, desired: desiredAudioLanguage),
                        picture: pictureChange(qualityText(stream), from: hint))
            }.sorted {
                if $0.extra != $1.extra { return !$0.extra }
                if $0.audio != $1.audio { return $0.audio > $1.audio }
                if $0.picture != $1.picture { return $0.picture < $1.picture }
                return $0.index < $1.index
            }
            for (slot, copy) in zip(slots, copies) { result[slot] = ordered[copy.index].stream }
        }
        return result
    }

    private static let episodeExtra = #"(?:inside|behind|about|after|beyond|making[ ._-]+of)[ ._-]+(?:the[ ._-]+)?episode"#
    private static let supplementLabel = episodeExtra + #"|behind[ ._-]+the[ ._-]+scenes|deleted[ ._-]+scenes?|featurettes?"#
    private static let competingLabel = #"interviews?|previously[ ._-]+on"#
    private static let shortLabel = #"recap|teaser|promo|preview|trailers?|sneak[ ._-]+peek|making[ ._-]+of|bloopers?"#

    // A short label needs a size comparison, or a competing full episode
    // when sizes are missing. The catalogue can name a real episode.
    static func isEpisodeSupplement(_ stream: CoreStream, watched: Int64, episodeTitle: String? = nil,
                                    competing: Bool = false) -> Bool {
        let size = stream.behaviorHints?.videoSize ?? 0
        let short = competing || (size > 0 && size <= watched / 2)
        var labels = short ? supplementLabel + "|" + shortLabel : supplementLabel
        if competing { labels += "|" + competingLabel }
        let name = episodeBasename(stream)
        let file = name.isEmpty ? perFileURLLabel(stream)?.lowercased() ?? "" : name
        guard boundedMatch(file, labels) else { return false }
        let longForm = #"(?<![a-z0-9])season[ ._-]+[0-9]{1,4}[ ._-]+episode[ ._-]+[0-9]{1,4}(?![a-z0-9])"#
        guard let marker = firstMatch(file, episodeMarker) ?? firstMatch(file, longForm),
              let end = file.range(of: marker)?.upperBound else { return false }
        let tags = String(file[end...])
        let extraTitle = #"(?:[\[(]\s*)?(?:bonus[ ._-]+)?(?:the[ ._-]+)?(?:\#(labels))(?![a-z0-9])"#
        let title = String(tags[..<(technicalTagsStart(tags) ?? tags.endIndex)])
        // This label also follows the episode's own title or REPACK.
        if matches(tags, #"^[ ._-]+\#(extraTitle)"#) || boundedMatch(title, episodeExtra) {
            guard let episodeTitle else { return true }
            return SourceTitleMatch.normalized(episodeTitle) != SourceTitleMatch.normalized(title)
        }
        // A provider can put the label after the height. Ignore captions
        // and preserve a hyphenated team credit such as HEVC-Preview.
        guard let start = technicalTagsStart(tags) else { return false }
        let technical = withoutSubtitleLabels(String(tags[start...]), pattern: episodeSubtitleLabelPattern)
        return matches(technical, #"[ ._]+\#(extraTitle)"#)
    }

    static func isExtra(_ stream: CoreStream, largest: Int64, watched: Int64, watchedFile: CoreStream? = nil,
                        episodeTitle: String? = nil) -> Bool {
        if isEpisodeSupplement(stream, watched: watched, episodeTitle: episodeTitle) { return true }
        let size = stream.behaviorHints?.videoSize ?? 0
        guard size > 0 && size <= watched / 4 && size < largest / 4 else { return false }
        guard let watchedFile else { return true }
        let titles = [episodeTitle].compactMap { $0 }
        return !isNamedLike(watchedFile, stream, episodeTitles: titles, allowRevisedEdition: true)
    }

    /// A whole pack can dwarf an individual member. Keep a named episode, but
    /// never rescue an apparent sample under 100 MB on the strength of its name.
    static func isNamedLike(_ watched: CoreStream, _ stream: CoreStream, episodeTitles: [String],
                            allowRevisedEdition: Bool = false) -> Bool {
        func parts(_ row: CoreStream) -> (words: String, technical: Substring)? {
            let name = episodeBasename(row)
            let file = name.isEmpty ? perFileURLLabel(row)?.lowercased() ?? "" : name
            guard let marker = firstMatch(file, episodeMarker), let end = file.range(of: marker)?.upperBound else { return nil }
            let tags = String(file[end...])
            guard let start = technicalTagsStart(tags) else { return nil }
            return (SourceTitleMatch.normalized(String(tags[..<start])), tags[start...])
        }
        guard stream.behaviorHints?.videoSize ?? 0 >= 100_000_000,
              let last = parts(watched), let next = parts(stream) else { return false }
        let named = next.words.isEmpty || episodeTitles.contains { SourceTitleMatch.normalized($0) == next.words }
        if named && last.technical == next.technical { return true }
        // The prior size may be the whole season. Allow a revised member from
        // the same team only for Next, never to establish a remembered link.
        guard allowRevisedEdition, let team = episodeFile(watched).teamKey, team == episodeFile(stream).teamKey else { return false }
        // A real episode title precedes the height. A clip label among
        // the technical tags cannot justify the season-pack size allowance.
        let labels = supplementLabel + "|" + shortLabel + "|" + competingLabel
            + "|sample|bonus|extras?|clips?|(?:audio[ ._-]+|cast[ ._-]+)?commentary|gag[ ._-]+reel"
            + "|outtakes?|bts|after[ ._-]?show|table[ ._-]+read|webisodes?|minisodes?|podcast"
        let suffix = withoutSubtitleLabels(String(next.technical), pattern: episodeSubtitleLabelPattern)
        if matches(suffix, #"[ ._]+(?:[\[(]\s*)?(?:\#(labels))(?![a-z0-9])"#) { return false }
        if named { return true }
        let revisions = ["repack", "proper", "real", "rerip", "internal", "hdr", "hdr10", "atmos"]
        var words = next.words.split(separator: " ")
        while let tag = words.last, revisions.contains(String(tag)) || (tag.count > 2 && sceneAudioLabels.contains(String(tag))) {
            words.removeLast()
        }
        return words.isEmpty || episodeTitles.contains { SourceTitleMatch.normalized($0) == words.joined(separator: " ") }
    }

    // Single-language labels help order continuation copies and enforce the
    // explicit audio filter on numbered files. They do not prove a decoded track.
    private static let bareEpisodeCodes: Set<String> = [
        "nld", "dut", "pol", "tur", "swe", "heb", "hrv", "srp", "bul", "slk"
    ]
    private static let sceneLanguages = [
        "🇮🇹": "it", "🇪🇸": "es", "🇷🇺": "ru", "🇨🇿": "cs", "🇫🇷": "fr", "🇩🇪": "de",
        "🇹🇷": "tr", "🇳🇱": "nl", "🇵🇱": "pl", "🇸🇪": "sv", "🇵🇹": "pt", "🇧🇷": "pt",
        "🇯🇵": "ja", "🇰🇷": "ko", "🇨🇳": "zh", "czech": "cs", "čeština": "cs", "ces": "cs", "cze": "cs", "cz": "cs",
        "hungarian": "hu", "hun": "hu", "ukrainian": "uk", "ukr": "uk", "danish": "da", "dan": "da",
        "greek": "el", "ell": "el", "gre": "el", "romanian": "ro", "ron": "ro", "rum": "ro",
        "thai": "th", "tha": "th", "tamil": "ta", "tam": "ta"
    ]

    // More audio names can occur in a track list than in a release suffix.
    // A new alias must not invalidate a previously saved team fingerprint.
    private static let episodeAudioLabels = sceneLanguages.merging([
        "dutch": "nl", "nederlands": "nl", "flemish": "nl", "nld": "nl", "dut": "nl",
        "polish": "pl", "polski": "pl", "pol": "pl", "turkish": "tr", "türkçe": "tr", "tur": "tr",
        "swedish": "sv", "svenska": "sv", "swe": "sv", "norwegian": "no", "norsk": "no",
        "finnish": "fi", "suomi": "fi", "hebrew": "he", "heb": "he",
        "vietnamese": "vi", "indonesian": "id",
        "croatian": "hr", "hrv": "hr", "serbian": "sr", "srp": "sr", "bulgarian": "bg", "bul": "bg",
        "slovak": "sk", "slk": "sk", "icelandic": "is",
        "telugu": "te", "malayalam": "ml",
        "kannada": "kn", "bengali": "bn", "vf2": "fr"
    ]) { existing, _ in existing }

    // These short codes have historically been accepted on the watched member.
    // Do not use two-letter words as general filename evidence.
    private static let watchedAudioAliases = ["tr", "nl", "pl", "sv"]

    /// Read language claims without counting the show or episode name as a
    /// track. This is only a view of the text. The actual file, URL, group and
    /// identity checks continue to use the untouched provider response.
    struct EpisodeAudioText {
        private static let languageWords = Set(episodeAudioLabels.keys).union(declaredAudioCodes.keys)
            .union(watchedAudioAliases)

        let name: String?
        let description: String?
        let filename: String?
        let leaf: String?

        init?(_ stream: CoreStream, series: String?, episode: String?) {
            let file = stream.behaviorHints?.filename
            let last = stream.playableURL.flatMap { isStreamHandle($0) ? nil : $0.lastPathComponent }
            let seriesInFile = (file ?? last).flatMap { $0.utf8.count <= 1024 ? numberedTitle($0) : nil }
            // The add-on may join the words in the file (Dandadan) but
            // separate them in a heading (Dan Da Dan S01).
            let packSuffix = #"(?=[^\p{L}\p{N}\r\n]++(?:(?:(?:19|20)\d{2}|the|complete|series)[^\p{L}\p{N}\r\n]++){0,4}s(?:easons?[ \t._-]*)?\d{1,4}(?:e\d+)?(?![\p{L}\p{N}]))"#
            func heading(_ field: String?) -> String? {
                guard let field, field.utf8.count <= 8192, field.utf8.contains(32),
                      let re = regex(#"(?i)(?<=[^\p{L}\p{N}\r\n])s(?:easons?[ \t._-]*+)?\d{1,4}(?:e\d++)?(?![\p{L}\p{N}])"#),
                      let match = re.firstMatch(in: field, range: NSRange(field.startIndex..., in: field)),
                      let start = Range(match.range, in: field)?.lowerBound else { return nil }
                // Read only the line that actually names a season.
                let prefix = field.utf8[..<start].suffix(256)
                let lineStart = prefix.lastIndex { $0 == 10 || $0 == 13 }.map { prefix.index(after: $0) } ?? prefix.startIndex
                let line = String(decoding: prefix[lineStart...], as: UTF8.self)
                var words = line.lowercased().split { !$0.isLetter && !$0.isNumber }
                let names = [series, seriesInFile].compactMap { name -> String? in
                    guard let name, !name.isEmpty, name.utf8.count <= 256 else { return nil }
                    return name.lowercased().filter { $0.isLetter || $0.isNumber }
                }
                for _ in 0...4 {
                    for key in names {
                        var start = words.endIndex, length = 0
                        while start > 0, length < key.count {
                            start -= 1
                            length += words[start].count
                        }
                        if length > 0, words[start...].joined() == key { return words[start...].joined(separator: " ") }
                    }
                    guard let last = words.last, ["the","complete","series"].contains(String(last)) ||
                            (last.count == 4 && (1900...2099).contains(Int(last) ?? 0)) else { break }
                    words.removeLast()
                }
                return nil
            }
            var names = Set<String>()
            var patterns = [NSRegularExpression]()
            let titles = [series, seriesInFile, episode, heading(stream.name), heading(stream.description)]
            for case let title? in titles where !title.isEmpty && title.utf8.count <= 256 {
                let words = title.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0 != "and" }.map(String.init)
                guard !words.isEmpty, words.count <= 32, names.insert(words.joined(separator: " ")).inserted,
                      words.contains(where: Self.languageWords.contains) else { continue }
                // Keep the separator (including a flag), and leave real language
                // tags after the height and in explicit audio fields untouched.
                // Metadata and file names can alternate between "and", "&"
                // and punctuation. Never join a title across metadata lines.
                let phrase = words.map(NSRegularExpression.escapedPattern(for:))
                    .joined(separator: #"[^\p{L}\p{N}\r\n]+(?:and[^\p{L}\p{N}\r\n]+)?"#)
                // Search for the title first. Scanning every character with
                // the full episode and season patterns stalls long catalogues.
                let after = title == episode ? "" : "(?:(" + packSuffix + "))?"
                if let re = regex(#"(?i)(?<![\p{L}\p{N}])"# + phrase + #"(?![\p{L}\p{N}])"# + after) {
                    patterns.append(re)
                }
            }
            let position = #"(?i)(?:(?:^|(?<=[\r\n\u2028\u2029\u0085]))(?:[^\p{L}\p{N}\n]*+title[ \t]*+:)?|"# + episodeMarker + #")[^\p{L}\p{N}\n]*+\z"#
            guard !patterns.isEmpty, let prefix = regex(position) else { return nil }
            func read(_ field: String?) -> String? {
                guard var text = field, text.utf8.count <= 8192 else { return field }
                for pattern in patterns {
                    let hits = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
                    var previous = 0
                    let remove = hits.filter { hit in
                        // An earlier occurrence already contains a word, so
                        // no longer prefix could lead up to this title.
                        let window = NSRange(location: previous, length: hit.range.location - previous)
                        previous = hit.range.location
                        return (hit.numberOfRanges > 1 && hit.range(at: 1).location != NSNotFound) ||
                            prefix.firstMatch(in: text, range: window) != nil
                    }
                    for hit in remove.reversed() {
                        if let r = Range(hit.range, in: text) { text.removeSubrange(r) }
                    }
                }
                return text
            }
            name = read(stream.name)
            description = read(stream.description)
            filename = read(file)
            leaf = last == file ? filename : read(last)
        }
    }

    static func episodeAudioPriority(_ stream: CoreStream, desired: String?, text: EpisodeAudioText? = nil) -> Int {
        guard let desired, let code = TrackLanguage(desired)?.base,
              let label = singleEpisodeAudio(in: [text?.name ?? stream.name, text?.description ?? stream.description,
                                                  text?.filename ?? stream.behaviorHints?.filename])
        else { return 0 }
        return label == code ? 1 : -1
    }

    private static func episodeAudioEvidence(_ line: String) -> String {
        var suffix = perFileTags(line, audioOnly: true)
        // A release credit after the picture codec is a team name, even if
        // it happens to spell a language. Keep the untouched file for identity.
        if suffix.contains("-"),
           matches(suffix, #"(?:[xh][._ ]?26[45]|hevc|avc|av1)-[\p{L}\p{N}]+(?:\.(?:mkv|mp4|m4v|webm|mov))?\s*$"#),
           let dash = suffix.lastIndex(of: "-") {
            suffix = String(suffix[..<dash])
        }
        // GERMAN.DL denotes a dual-language release, with the other track
        // unspecified. Do not infer a second track from WEB-DL or DL2.
        if suffix.contains("german"), let pair = regex(#"(?<![\p{L}\p{N}])german[._ -]+dl(?![\p{L}\p{N}])"#) {
            suffix = pair.stringByReplacingMatches(in: suffix, range: NSRange(suffix.startIndex..., in: suffix), withTemplate: " ")
        }
        return suffix
    }

    /// Whether a file is labelled with a language, alone or beside others as in "iTA.ENG".
    static func labelsEpisodeAudio(_ stream: CoreStream, language: String) -> Bool {
        guard let code = TrackLanguage(language)?.base else { return false }
        return episodeAudioLanguages(in: [stream.name, stream.description, stream.behaviorHints?.filename]).contains(code)
    }

    /// Whether a label says that the file has several languages, without having to name them.
    static func labelsSeveralLanguages(_ stream: CoreStream) -> Bool {
        [stream.name, stream.description, stream.behaviorHints?.filename].contains { text in
            // "MULTi.SUBS" speaks of subtitles. It has to go before the word for them is taken out.
            let audio = (text ?? "").lowercased().replacingOccurrences(
                of: #"(?<![a-z0-9])(?:multi|dual)(?:[ ._-]*(?:lang(?:uages?)?|soft|e))?[ ._-]*(?:sub[a-z]*|srt)(?![a-z0-9])"#, with: " ", options: .regularExpression)
            return withoutSubtitleLabels(audio, pattern: episodeSubtitleLabelPattern).split(whereSeparator: \.isNewline)
                .contains { boundedMatch(episodeAudioEvidence(String($0)), severalLanguages) }
        }
    }

    private static let severalLanguages = #"multi(?:lang|audio)?|dual(?:audio)?"#

    private static func singleEpisodeAudio(in fields: [String?]) -> String? {
        let languages = episodeAudioLanguages(in: fields)
        return languages.count == 1 ? languages.first : nil
    }

    /// Every language that the labels name. Empty when one of them says that there are more.
    private static func episodeAudioLanguages(in fields: [String?]) -> Set<String> {
        var languages = Set<String>()
        for case let text? in fields {
            let audio = withoutSubtitleLabels(text.lowercased(), pattern: episodeSubtitleLabelPattern)
            for line in audio.split(whereSeparator: \.isNewline) {
                if let tracks = declaredAudioTracks(in: line) { languages.formUnion(tracks); continue }
                let tags = episodeAudioEvidence(String(line))
                if boundedMatch(tags, severalLanguages) { return [] }
                for word in tags.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                    let key = String(word)
                    if let code = episodeAudioLabels[key] { languages.insert(code) }
                    else if word.count > 2 || word == line, let code = declaredAudioCodes[key] { languages.insert(code) }
                }
                for flag in tags where !flag.isASCII && !flag.isLetter {
                    let key = String(flag)
                    if let code = episodeAudioLabels[key] ?? declaredAudioCodes[key] { languages.insert(code) }
                }
            }
        }
        return languages
    }

    // A flag alone does not mean the parser recognizes the language's name
    // in a mixed release. Preserve unrecognized viewer preferences (#136).
    private static let namedEpisodeLanguages = Set(langTokens.keys).union(
        episodeAudioLabels.compactMap { $0.key.count > 1 ? $0.value : nil })

    private static func episodeFilenameAudio(_ stream: CoreStream, text: EpisodeAudioText?) -> String? {
        if let file = text?.filename ?? stream.behaviorHints?.filename, matches(file, episodeMarker) {
            return singleEpisodeAudio(in: [file])
        }
        // Some providers show the filename on its own line and deliver a handle.
        for case let field? in [text?.description ?? stream.description, text?.name ?? stream.name] where field.utf8.count <= 4096 {
            for line in field.split(whereSeparator: \.isNewline) {
                let file = String(line)
                if matches(file, #"(?i)\.(?:mkv|mp4|m4v|webm|mov)\s*$"#), matches(file, episodeMarker) {
                    return singleEpisodeAudio(in: [file])
                }
            }
        }
        return nil
    }

    /// The release hint an automatic pick may use: with a known anchored add-on, only a group that add-on's own
    /// rows carry for this episode. Anything else is a leftover from a source the viewer has since left.
    static func anchoredReleaseHint(_ binge: String?, anchoredAddon: String?,
                                    pairs: [(addon: String, groupID: String, stream: CoreStream)]) -> String? {
        guard let binge, !binge.isEmpty else { return nil }
        guard let anchoredAddon, !anchoredAddon.isEmpty else { return binge }
        let carried = pairs.contains {
            $0.addon.caseInsensitiveCompare(anchoredAddon) == .orderedSame && $0.stream.behaviorHints?.bingeGroup == binge
        }
        return carried ? binge : nil
    }

    /// Whether a row carries every continuity trait the watched signature has (its resolution token, remux or
    /// web flavor and HDR), and at least one. Stands in for the release when an add-on publishes no groups.
    static func continuityMatchesFully(_ s: CoreStream, hint: String?) -> Bool {
        guard let hint = hint?.lowercased(), !hint.isEmpty else { return false }
        let full = continuityBonus(text: hint, hint: hint)
        return full > 0 && continuityBonus(s, hint: hint) == full
    }

    /// Automatic next-episode admission, the owner's binge rule: after a non-P2P episode a raw torrent is only
    /// a candidate an asynchronous resolver may turn into a debrid link (and must reject when it cannot), and a
    /// synchronous failure hop, which cannot resolve hashes, never sees one. A row labelled below the watched
    /// resolution never qualifies; an unlabelled row must prove its size when decoded. The watched add-on and
    /// release are an order, not a filter: when they are missing, every other qualifying row is the fallback.
    static func automaticEpisodeGroups(
        _ groups: [CoreStreamSourceGroup],
        qualityFloor: Int?, keepInstantSource: Bool, allowDebridResolution: Bool = true
    ) -> [CoreStreamSourceGroup] {
        groups.compactMap { group in
            let rows = group.streams.filter { stream in
                if keepInstantSource && !allowDebridResolution && stream.isTorrent { return false }
                if let floor = qualityFloor, floor > 0 {
                    if let label = knownResolution(qualityText(stream)),
                       !ChosenReleaseContinuityPolicy.meetsFloor(resolution: label, floor: floor) { return false }
                    // As on prepared handoff, an explicit high title cannot hide a smaller file.
                    if stream.behaviorHints?.filename != nil, let file = minimumEpisodeHeight(episodeBasename(stream)),
                       !ChosenReleaseContinuityPolicy.meetsFloor(resolution: file, floor: floor) { return false }
                }
                return true
            }
            return rows.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: rows)
        }
    }

    /// Prepared starts may have no live episode rows yet at the first frame. Keep a bounded
    /// set of direct alternatives from that same ranked response for a quality retry.
    static func episodeAlternatives(_ groups: [CoreStreamSourceGroup], ranked: [CoreStream],
                                    selected: CoreStream) -> [CoreStreamSourceGroup] {
        let rows = Array(ranked.lazy.filter {
            $0.url != nil && !$0.isUsenet && !$0.isTorrent && $0.playableURL != selected.playableURL
        }.prefix(12))
        guard !rows.isEmpty else { return [] }
        var remaining = rows
        return groups.compactMap { group in
            let matches = remaining.filter { group.streams.contains($0) }
            guard !matches.isEmpty else { return nil }
            remaining.removeAll { matches.contains($0) }
            return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: matches)
        }
    }

    /// Streams paired with their source group's add-on, the form pin matching needs (a flattened stream
    /// loses which add-on it came from, which the `global`/provider pin keys on).
    private static func playablePairs(_ groups: [CoreStreamSourceGroup]) -> [(addon: String, groupID: String, stream: CoreStream)] {
        groups.flatMap { g in g.streams.map { (addon: g.addon, groupID: g.id, stream: $0) } }
            .filter { $0.stream.isPlaybackCandidate && !$0.stream.isYouTubeTrailer }
    }

    /// The first playable stream that matches a pin, in add-on/list order. Used by the add-on-order path.
    private static func firstPinned(_ groups: [CoreStreamSourceGroup], pin: ResolvedPin?) -> CoreStream? {
        guard let pin else { return nil }
        return playablePairs(groups).first { SourcePinStore.matches($0.stream, addon: $0.addon, groupID: $0.groupID, pin: pin) }?.stream
    }

    /// Raw-engine callers do not own SourceListModel's auxiliary contributor receipt, but they still must not
    /// commit a partial raw set. This ceiling bounds a hung add-on and matches the complete-set policy.
    static let completeSetDeadline: TimeInterval = SourceSettlementPolicy.maximumWait

    /// Whether a streams-loading wait should stop now and hand the result to `best(continuity:)`.
    ///
    /// Quality and sticky hints affect ranking only after settlement. They are intentionally not early-open
    /// conditions: a preferred provider or matching quality in a partial list says nothing about a superior
    /// contributor that has not delivered yet.
    static func resolveSettled(_ groups: [CoreStreamSourceGroup], loaded: Int, total: Int,
                               secondsSinceRequestStart seconds: TimeInterval,
                               rememberedQuality: String?,
                               wantedAddon: String? = nil) -> Bool {
        guard !groups.isEmpty else { return false }
        _ = rememberedQuality
        _ = wantedAddon
        if total > 0, loaded >= total { return true }
        return seconds >= completeSetDeadline
    }

    static func score(_ s: CoreStream, debridCachedHashes: Set<String> = []) -> Int {
        // `TrackPreferences.current` may be task-local for an in-player source-language choice. Freeze its
        // semantic value before building the memo identity AND before computing the score: reading it once for
        // the key and again in languageScore would cache the result under the wrong preference.
        let preferredAudioLanguages = canonicalAudioLanguagePreference()
        let preferences = ScorePreferences(SourcePreferences.reading)
        // A remembered dead release sinks outside the memo: the memo is keyed only by stream fields and
        // preferences, and the memory changes on its own.
        return score(s, debridCachedHashes: debridCachedHashes,
                     preferredAudioLanguages: preferredAudioLanguages, preferences: preferences)
            + releaseSink(s)
    }

    /// The TV player's two manual pickers share the score memo but only Sources
    /// honours the session language override. Never read a live profile on the worker.
    struct PanelScoring: Equatable, Sendable {
        private let preferences: ScorePreferences
        private let sourceAudio: [String]
        private let qualityAudio: [String]
        private let releases: UsenetReleaseMemory.Snapshot

        init(source: SourcePrefsReading, sourceAudio: [String], qualityAudio: [String],
             releases: UsenetReleaseMemory.Snapshot) {
            preferences = ScorePreferences(source)
            self.sourceAudio = canonicalAudioLanguagePreference(sourceAudio)
            self.qualityAudio = canonicalAudioLanguagePreference(qualityAudio)
            self.releases = releases
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.preferences.identity == rhs.preferences.identity && lhs.sourceAudio == rhs.sourceAudio
                && lhs.qualityAudio == rhs.qualityAudio && lhs.releases.revision == rhs.releases.revision
        }

        func manualSources(_ groups: [CoreStreamSourceGroup], language: String?) -> [CoreStreamSourceGroup] {
            StreamRanking.manualSourceOrder(groups, language: language, releases: releases)
        }

        func rank(_ stream: CoreStream, quality: Bool) -> Int {
            score(stream, debridCachedHashes: [], preferredAudioLanguages: quality ? qualityAudio : sourceAudio,
                  preferences: preferences) + releaseSink(stream, in: releases)
        }
    }

    // Fixed lowercase ASCII release tags only. A literal miss skips a full Character search on long
    // emoji-rich summaries. Confirm every hit so a combining mark cannot create a false match.
    private static func hasTag(_ text: String, _ tag: String) -> Bool {
        text.range(of: tag, options: .literal) != nil && text.contains(tag)
    }

    /// Pure shared memo path. Both UI-live and explicit worker captures use the
    /// same semantic key/computation; this helper never reads mutable preferences.
    private static func score(_ s: CoreStream, debridCachedHashes: Set<String>,
                              preferredAudioLanguages: [String], preferences: ScorePreferences) -> Int {
        // Display-only refusals follow ordinary rows, including unavailable releases.
        guard s.archive == nil else { return -1_000_000 }
        // A coordinator-confirmed debrid cache hit adjusts the score, so it must NOT share a memo entry with
        // the same stream scored without the cached set (that would leak a hit-adjusted score into an empty-set
        // call and vice-versa). Earlier this BYPASSED the memo for cached hits, but that made every cached
        // stream re-run full computeScore on every call: on iOS the control bar re-ranks per body eval, so
        // 4000 cached streams times N evals of unmemoized regex scoring saturated the main thread. Keep the
        // confirmed-cache bit in the value key so both variants coexist and both stay memoized.
        // Folding a single BIT is sound because computeScore reads the set only through membership of this
        // stream's own infoHash (the isCached +8000 override), so the score depends on the set through
        // exactly that bit. Exact value equality, rather than an Int hash as identity, keeps unrelated
        // streams and preference snapshots separate even when their dictionary hashes collide.
        let isCachedHit = !debridCachedHashes.isEmpty
            && (s.infoHash?.lowercased()).map(debridCachedHashes.contains) == true
        let key = ScoreKey(stream: ScoreStreamKey(s), preferences: preferences.identity,
                           audioLanguages: preferredAudioLanguages, confirmedCacheHit: isCachedHit)
        return scoreCache.value(for: key) {
            let file = fileScoreCache.value(for: key.stream) { fileScore(s) }
            return computeScore(s, file: file, confirmed: isCachedHit,
                                preferredAudioLanguages: Set(preferredAudioLanguages), preferences: preferences)
        }
    }

    private static func computeScore(_ s: CoreStream, file: FileScore, confirmed: Bool,
                                     preferredAudioLanguages: Set<String>, preferences: ScorePreferences) -> Int {
        let text = qualityText(s)
        var score = file.points
        // Preferred-language demotion: a release that clearly advertises a foreign audio
        // language (and no preferred one) sinks 5,000 points, enough to fall below a
        // same-cache, same-type peer one resolution tier down. So a 4K labelled Chinese
        // loses to a 1080p English when the viewer's audio preference is English, which is
        // exactly the reported case. Smaller than the cached (+8000) and tier (15000) gaps,
        // so cache and the source-type order still win first. Untagged releases (most
        // English originals) are never penalised.
        score += languageScore(s, text: text, preferredAudioLanguages: preferredAudioLanguages)
        // Smart Source Selection (Lane A): the Prefer boost and, in "rank" mode, the Avoid demotion. Read
        // through SourcePreferences.reading so the off-main rank uses the frozen Snapshot (race contract).
        // Prefer +2500 lifts a matching source WITHIN its tier but is sized so prefer + cache (+8000) + the
        // max quality spread (4313) stays UNDER the 15000 source-type tier step, so a preferred-and-cached
        // lower-tier source can never leapfrog a higher tier (the anti-regression invariant that source-type
        // order is the top-level key). Avoid -20000 sinks a matching source well past the quality spread yet
        // stays above the -100000 junk floor, so an avoided source is demoted but still VISIBLE (the whole
        // point of "rank"). Neither touches the HARD junkClass / Kids drops, which remain in passesUserFilters.
        score += chipScoreOffset(text, preferences: preferences)
        // Cached dominates WITHIN its tier: +8000 clears the maximum quality spread (4313), so
        // a cached stream always beats an uncached one of the same source type, which is the
        // "uncached debrid kept winning" fix. It stays SMALLER than the 15k tier gap on purpose:
        // the user's source-type order is the top-level key, so someone who ranks Torrent or
        // Usenet above Debrid genuinely gets that order, cached or not.
        if confirmed || file.reportedCached { score += 8000 }
        // Source type is the dominant sort key: user-ranked tier (debrid > usenet > torrent >
        // direct by default) contributes a 15k-spaced weight that overrules quality and cache.
        // A coordinator-confirmed cached raw torrent KEEPS its .torrent type here: this is an
        // awareness-only slice, so it still plays via the torrent server, not debrid. The +8000 cached
        // bonus above lifts it WITHIN the torrent tier; the .debrid retag waits for the cached-PLAY path.
        score += preferences.tierWeight(for: file.type)
        return score
    }

    private static func fileScore(_ s: CoreStream) -> FileScore {
        let text = qualityText(s)
        let height = resolution(text)
        var score = height
        // Source ladder: STRICT and the dominant WITHIN-resolution key (issue #68, a remux must beat
        // a bigger WEB-DL). The gaps (remux->bluray 80, bluray->web 75) both exceed the most a lower
        // source can earn from features + size (56 + 12 = 68), so source type strictly outranks them.
        // remux > bluray > web-dl > webrip > hdtv > dvdrip > tv captures.
        score += sourceGrade(text)?.bonus ?? 0
        // Video range, fine-grained: DV > HDR10+ > HDR10/HLG > SDR. Checked specific-first so HDR10+
        // is not swallowed by the generic "hdr" test. Any HDR is effectively strict over SDR.
        //
        // DV uses the SAME wide predicate the engine router trusts (isDolbyVision), not a narrow
        // "dolby vision"/"dovi" token match. Two reasons: (1) a source labeled only by profile
        // (DV.P8, Profile 8, BL+RPU, DoViHDR) routes to the true-DV AVPlayer lane at play time but,
        // under the old narrow match, scored as pure SDR here, so any "hdr" peer (+18) outranked it
        // and the auto-pick took HDR10 over a real DV source; using isDolbyVision makes ranking and
        // routing agree. (2) The bonus is raised to +45 so a real DV source beats an equal-resolution
        // HDR10 source (+18) by MORE than the size tiebreak can swing (cap +12 below), so an equal-res
        // HDR10 file cannot overtake DV on file size alone. +45 still sits well below the source and
        // resolution tiers (remux +230, bluray +150, and the resolution ladder), so a 1080p DV source
        // never leapfrogs a 4K HDR10 remux: DV stays a within-tier preference, not a cross-tier override.
        let range = positiveRangeEvidence(text)
        if isDolbyVision(range) || (range.contains("_") && isDolbyVisionDisplay(range)) { score += 45 }
        else if boundedMatch(range, #"hdr10(?:\+|plus)"#) { score += 24 }
        else if hdrTag(range) != nil || boundedMatch(range, "hlg") { score += 18 }
        // File size is now a SMALL final tiebreaker (cap +12), not a primary signal: it only orders
        // otherwise-equal streams (same resolution, source, and features) toward the bigger, higher-
        // bitrate file. It used to score up to +600 and could lift a big WEB-DL over a smaller remux
        // (the #68 bug); source type and features now sit strictly above it.
        // Compute the size tiebreak in Double and clamp BEFORE converting to Int, so the conversion can never
        // trap even if sizeGB's parse-boundary ceiling ever moved; the cap of 12 is reached at ~80 GB, so all
        // realistic sizes score identically to the old min(Int(...), 12).
        let size = sizeGB(text)
        score += Int(min(size * 0.15, 12))
        // Audio quality ladder (object-based > lossless > lossy), additive with the video range above.
        if hasAtmos(text) { score += 26 }
        else if hasTag(text, "dts:x") || hasTag(text, "dtsx") || hasTag(text, "dts-x") { score += 24 }
        else if hasTag(text, "truehd") || hasTag(text, "true-hd") { score += 20 }
        else if hasTag(text, "dts-hd ma") || hasTag(text, "dts-hd.ma") || hasTag(text, "dts-ma") { score += 16 }
        else if hasTag(text, "dts-hd") || hasTag(text, "dts hd") || hasTag(text, "dtshd")
            || hasTag(text, "flac") || hasTag(text, "lpcm") || boundedMatch(text, "pcm") { score += 12 }
        else if hasTag(text, "eac3") || hasTag(text, "e-ac3") || hasTag(text, "dd+") || hasTag(text, "ddp") { score += 8 }
        else if hasTag(text, "dts") { score += 6 }
        else if hasTag(text, "ac3") || boundedMatch(text, "dd") || hasTag(text, "dolby digital") { score += 4 }
        // Apple TV has no AV1 hardware decode on any model, so 4K AV1 lands on software decode
        // and struggles; 1080p AV1 is fine but still worth a nudge toward HEVC/H.264 peers.
        if boundedMatch(text, "av1") {
            score -= height == 4000 ? 1500 : 150
        }
        // 3D releases render as a split frame on a flat TV. Bare "sbs" is NOT matched: it is
        // also a broadcaster tag on perfectly flat TV releases; the 3D forms below suffice.
        if boundedMatch(text, "3d") || boundedMatch(text, #"hsbs|half[ .\-_]?sbs|sbs[ .\-_]?3d"#) { score -= 2000 }
        // Hardcoded subtitle rips are watchable but defaced; nudge below clean peers.
        if hasTag(text, "korsub") || boundedMatch(text, "hc") { score -= 200 }
        let cached = isCached(s, text)
        let type = sourceType(s, text, reportedCached: cached)
        // Provider ordering is neutral. Only parse the provider if the offset actually needs it.
        score += providerOffset(for: provider(text))
        // Raw torrents live or die by swarm health; cached/debrid streams don't care. A dead
        // swarm sinks within its tier, a hot one earns a capped tiebreak bonus. The cap is held
        // below the tier-step headroom (see seederTiebreakCap) so a preferred + cached + top-quality
        // hot-swarm torrent still cannot cross its source-type tier step.
        if type == .torrent, let seeders = seederCount(text) {
            score += seeders == 0 ? -800 : min(seeders * 8, seederTiebreakCap)
        }
        // Fake-quality guard: a file far too small for the resolution it claims is mislabelled
        // (Comet and other raw-passthrough add-ons surface these; a 50 MB "4K" has been seen
        // labelled and auto-picked as best). Only fires when the size is KNOWN and implausibly
        // small for the claimed resolution, so a genuinely small low-res episode is never hit.
        if implausibleForResolution(text, gb: size) { score -= 100_000 }
        // Theatrical rips and fake "quality" releases rank below every legitimate stream of any
        // tier, cached or not (the legit ceiling is ~60k). The shift is uniform, so if only
        // junk exists the least-bad junk still wins.
        if junkClass(text) != nil { score -= 100_000 }
        return FileScore(points: score, type: type, reportedCached: cached)
    }

    /// Smart Source Selection (Lane A) score offset for a stream's quality text: a Prefer-term boost plus,
    /// when Avoid behavior is "rank", an Avoid-term demotion. Both magnitudes are chosen against the same
    /// ladder the cache/junk bonuses use (see `computeScore`): +2500 is a within-tier lift small enough that
    /// prefer + cache (+8000) + the max quality spread (4313) stays under the 15000 tier step (so a
    /// preferred-and-cached source never crosses its source-type tier); -20000 sinks a source below the
    /// quality spread but keeps it above the -100000 junk floor so it stays visible.
    static func chipScoreOffset(_ text: String) -> Int {
        chipScoreOffset(text, preferences: ScorePreferences(SourcePreferences.reading))
    }

    private static func chipScoreOffset(_ text: String, preferences: ScorePreferences) -> Int {
        let prefs = preferences.identity
        var offset = 0
        if !prefs.preferTerms.isEmpty, prefs.preferTerms.contains(where: { text.contains($0) }) {
            offset += 2500
        }
        if prefs.avoidBehavior == "rank" {
            let avoided: Bool
            if prefs.keywordsAreRegex {
                avoided = preferences.excludeRegex.map {
                    $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
                } ?? false
            } else {
                avoided = prefs.excludeTerms.contains(where: { text.contains($0) })
            }
            if avoided || prefs.patternTerms.contains(where: { text.contains($0) }) { offset -= 20_000 }
        }
        return offset
    }

    /// `pattern` matched only at delimiter boundaries: no alphanumeric on either side, so "ts"
    /// can't fire inside DTS, "cam" inside camera, or "hc" inside HEVC tags. Text is lowercase.
    static func boundedMatch(_ text: String, _ pattern: String) -> Bool {
        matches(text, boundedPattern(pattern))
    }

    private static func boundedPattern(_ pattern: String) -> String {
        "(?<![a-z0-9])(?:\(pattern))(?![a-z0-9])"
    }

    /// Theatrical-rip / fake-release class parsed from the stream text, nil for anything
    /// legitimate. Two pattern lists, after the Radarr / parse-torrent-title playbook:
    /// long unambiguous forms always match; bare ambiguous tokens (cam/ts/tc/scr) only count
    /// when NO good-source marker is present, so "Cam.2018.1080p.WEB-DL" stays a WEB-DL.
    static func junkClass(_ text: String) -> String? {
        if boundedMatch(text, #"h[dq][ .\-_]?cam(rip)?|cam[ .\-_]?rip|s[ .\-]+print"#) { return "CAM" }
        if boundedMatch(text, #"telesynch?|hd[ .\-_]?ts(rip)?|ts[ .\-_]?rip"#) { return "TS" }
        if boundedMatch(text, #"telecine|hd[ .\-_]?tc"#) { return "TC" }
        // "screener" by substring: run-together compounds (DVDScreener) defeat the boundary check.
        if hasTag(text, "screener") || boundedMatch(text, #"(dvd|bd|br|web|hd)[ .\-_]?scr|p(re)?dvd(rip)?"#) { return "SCR" }
        if hasTag(text, "workprint") { return "Workprint" }
        if boundedMatch(text, "r5") { return "R5" }
        // Negation guard: "real 4K, NOT upscaled" advertises the opposite.
        if boundedMatch(text, #"1xbet|read[ .\-_]?note|(?<!not[ .\-_])(?<!non[ .\-_])(upscaled?|up[ .\-_]?rez)|ai[ .\-_]?(upscaled?|enhanced?)|re[ .\-_]?graded?"#) {
            return "Upscaled"
        }
        // Bare tokens: honoured only when nothing marks the release as a real source.
        guard boundedMatch(text, "cam|ts|scr") else { return nil }
        if let grade = sourceGrade(text), grade != .tvRip { return nil }
        if boundedMatch(text, "cam") { return "CAM" }
        if boundedMatch(text, "ts") { return "TS" }
        if boundedMatch(text, "scr") { return "SCR" }
        return nil
    }

    /// Audio-language markers per ISO code. Full words use substring matching; short codes and
    /// CJK glyphs are checked too. Deliberately conservative: only strong, unambiguous tokens,
    /// so an untagged English release is never flagged foreign.
    private static let langTokens: [String: [String]] = [
        "en": ["english", "🇬🇧", "🇺🇸"],
        "es": ["spanish", "español", "espanol", "castellano", "latino"],
        "fr": ["french", "français", "francais", "truefrench", "vostfr"],
        "de": ["german", "deutsch"],
        "it": ["italian", "italiano"],
        "pt": ["portuguese", "português", "portugues", "dublado", "legendado"],
        "hi": ["hindi", "🇮🇳"],
        "ja": ["japanese", "日本", "日本語"],
        "ko": ["korean", "한국", "korsub"],
        "zh": ["chinese", "mandarin", "cantonese", "中文", "中字", "国语", "粤语", "简体", "繁體"],
        "ar": ["arabic", "العربية"],
        "ru": ["russian", "русск"],
    ]

    /// Demote ONLY a release that clearly advertises a single foreign audio language (and not the
    /// viewer's). Priority is the viewer's SELECTED audio language, not English; a release carrying
    /// that language, or any multi-language release, is never demoted. So a 4K that is ONLY Chinese
    /// loses to a 1080p in the viewer's language, but a multi-language 4K (which almost always
    /// carries or can select the viewer's track) keeps its resolution rank. The earlier version
    /// only exempted the literal words "multi"/"dual", so a release tagging several real languages
    /// it could not perfectly match was wrongly sunk below a single-language lower resolution.
    private static func languageScore(_ s: CoreStream, text: String,
                                      preferredAudioLanguages preferred: Set<String>, audio: EpisodeAudioText? = nil) -> Int {
        guard !preferred.isEmpty else { return 0 }
        // Carries the viewer's selected language (anywhere): rank normally.
        if preferred.contains(where: { claimsLanguage(text, $0) }) { return 0 }
        // Multi-language release: never demote (it likely carries or can select the viewer's track).
        if isMultiLanguage(text) { return 0 }
        // We can only judge a release "clearly foreign" against a viewer language we can actually detect.
        // `langTokens` covers 12 languages, but the audio picker (and device locales) allow codes it has no
        // tokens for (Turkish, Dutch, Polish, Swedish, ...). For such a viewer the allowed-language check
        // above can NEVER match, so a release that DOES carry their language (e.g. a Turkish+English dual for
        // a Turkish viewer, which isMultiLanguage misses when only the English token is detectable) would
        // fall through and be demoted purely on its English tag - hiding a source that advertises the allowed
        // language (#136). If NONE of the preferred codes are detectable, we cannot tell whether the release
        // carries the viewer's audio, so KEEP it (score 0) rather than over-hide. Viewers on a covered
        // language (the default English included) are unaffected: their guard passes and demotion is unchanged.
        guard preferred.contains(where: { langTokens[$0] != nil }) else { return 0 }
        // Single, clearly-foreign release: demote so the viewer's language wins over resolution.
        // Only match the foreign token in the TECHNICAL-TAGS portion (after the year/resolution), not
        // the title, so a foreign word in an English title is not mistaken for foreign audio
        // ("The French Dispatch" / "The Italian Job" are English). Conservative: if no year or
        // resolution marker is present, the whole text is treated as tags (current behaviour).
        // streamTechnicalTags also skips the title after an add-on name that carries only the quality.
        let sourceTags = streamTechnicalTags(s, text: audio)
        let tags = s.behaviorHints?.bingeGroup == nil ? sourceTags : withoutSubtitleLabels(sourceTags)
        let foreign = langTokens.keys.filter { !preferred.contains($0) }
        return foreign.contains(where: { claimsAudioLanguage(tags, $0) }) ? -5000 : 0
    }

    /// Automatic episode continuity only. Unknown and multi-audio claims stay viable; a positive
    /// single foreign-audio claim cannot outrank them through an add-on, release, or saved pin.
    /// A release counts as foreign only when both readings agree: the whole text's tags, and the reading the
    /// source list ranks, filters and labels with (streamTechnicalTags). So binge never drops a release the
    /// list showed as fine, and the second reading can only remove a rejection, never add one.
    static func continuityLanguageMismatch(_ stream: CoreStream, desired: String?, text: EpisodeAudioText? = nil) -> Bool {
        guard let desired else { return false }
        let code = AudioLanguagePolicy.canonical(desired)
        guard langTokens[code] != nil else { return false }
        let quality = text.map { cleanedText([$0.name, $0.description, $0.filename]) } ?? qualityText(stream)
        guard continuityLanguageMismatch(tags: technicalTags(quality), code: code),
              continuityLanguageMismatch(tags: streamTechnicalTags(stream, text: text), code: code) else { return false }
        // A filename echoed in the description puts a second copy of the
        // episode title after the first resolution. Read its technical tags
        // once, keeping every independent audio declaration.
        if let name = text?.filename ?? stream.behaviorHints?.filename, let description = text?.description ?? stream.description,
           description.utf8.count <= 4096, description.split(whereSeparator: \.isNewline).contains(Substring(name)) {
            let tags = technicalTags(cleanedText([text?.name ?? stream.name])) + " " + technicalTags(cleanedText([description]))
            return continuityLanguageMismatch(tags: tags, code: code)
        }
        return true
    }

    /// Positive audio evidence for automatic playback, independent of source score bonuses.
    static func advertisesAudio(_ stream: CoreStream, language: String, text: EpisodeAudioText? = nil) -> Bool {
        advertisesAudio(in: streamTechnicalTags(stream, text: text), language: language)
    }

    static func advertisesAudio(in text: String, language: String) -> Bool {
        advertisesTaggedAudio(in: technicalTags(text.lowercased()), language: language)
    }

    private static func advertisesTaggedAudio(in raw: String, language: String) -> Bool {
        let code = AudioLanguagePolicy.canonical(language)
        let tags = withoutSubtitleLabels(raw)
        if (langTokens[code] ?? []).contains(where: {
            !subtitleContextTokens.contains($0) && boundedMatch(tags, $0)
        }) { return true }
        // Isolated ISO codes can be release groups. Require an explicit audio
        // field, still present after removing any subtitle lists.
        guard tags.contains("audio"), let field = audioFields[code] else { return false }
        return boundedMatch(raw, field) && boundedMatch(tags, field)
    }

    private static let audioAliases: [String: String] = ["en": "en|eng", "fr": "fr|fre|fra", "ja": "ja|jpn",
                                        "es": "es|spa", "de": "de|ger|deu", "it": "it|ita",
                                        "pt": "pt|por", "hi": "hi|hin", "ko": "ko|kor",
                                        "zh": "zh|chi|zho", "ar": "ar|ara", "ru": "ru|rus"]

    private static let audioCode = "(?:" + audioAliases.values.sorted().joined(separator: "|") + ")"

    private static let audioFields = audioAliases.mapValues { aliases in
        #"audio[ .:_=-]+(?:\#(audioCode)[ \t]*[+/,&|][ \t]*){0,11}(?:\#(aliases))"#
    }

    /// Some add-ons put a complete Audio field before the filename's year or resolution.
    /// Read only intact lines of original metadata. A flattened signature can invent a
    /// language from an empty "Audio:" and the start of a filename, or remove an extension.
    static func declaredEpisodeAudio(_ stream: CoreStream, language: String?) -> String? {
        guard let language, qualityText(stream).contains("audio") else { return nil }
        let code = AudioLanguagePolicy.canonical(language)
        for case let value? in [stream.name, stream.description] {
            let raw = value.lowercased().replacingOccurrences(of: "\u{FE0F}", with: "")
            guard raw.contains("audio") else { continue }
            let allowed = Set(withoutSubtitleLabels(raw).split(whereSeparator: \.isNewline))
            for line in raw.split(whereSeparator: \.isNewline) where allowed.contains(line) {
                if declaredAudioTracks(in: line)?.contains(code) == true { return code }
            }
        }
        return nil
    }

    /// Only a complete list of known languages can be separated from episode labels.
    static func declaredAudioTracks(in line: Substring) -> [String]? {
        guard let colon = line.firstIndex(where: { ":=：＝".contains($0) }),
              line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "audio" else { return nil }
        let fields = line[line.index(after: colon)...].split(maxSplits: 12, omittingEmptySubsequences: false,
                                                            whereSeparator: { "+/,&|".contains($0) })
        guard fields.count <= 12 else { return nil }
        let tracks = fields.compactMap {
            declaredAudioCodes[$0.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "\u{FE0F}", with: "")]
        }
        return tracks.count == fields.count ? tracks : nil
    }

    /// The slash in "Japanese / English" opens no folder. Only the slash goes, and only in front of a known language.
    static func joiningLanguageLists(_ text: String) -> String {
        let fields = text.components(separatedBy: " / ")
        return fields.dropFirst().reduce(into: fields[0]) { joined, field in
            let word = field.split(whereSeparator: \.isWhitespace).first.map {
                $0.lowercased().replacingOccurrences(of: "\u{FE0F}", with: "")
            } ?? ""
            let language = declaredAudioCodes[word] != nil || episodeAudioLabels[word] != nil
            joined += (language && !field.prefix { !$0.isNewline }.contains(where: \.isNumber) ? " " : " / ") + field
        }
    }

    static func groupAudioTracks(_ fields: ArraySlice<Substring>) -> [String]? {
        guard !fields.isEmpty, fields.count <= 12 else { return nil }
        let line = "Audio: " + fields.joined(separator: "|")
        if let tracks = declaredAudioTracks(in: line[...]) { return tracks }
        let tracks = fields.compactMap { field -> String? in
            let word = field.trimmingCharacters(in: .whitespaces).lowercased()
            return declaredAudioCodes[word] ?? episodeAudioLabels[word]
        }
        return tracks.count == fields.count ? tracks : nil
    }

    private static let declaredAudioCodes: [String: String] = {
        var codes: [String: String] = [:]
        for (code, tokens) in langTokens {
            for token in tokens where !subtitleContextTokens.contains(token) { codes[token] = code }
            for alias in audioAliases[code]?.split(separator: "|") ?? [] { codes[String(alias)] = code }
        }
        return codes
    }()

    private static let subtitleLabelPattern = makeSubtitleLabelPattern(adding: [])
    private static let episodeSubtitleLabelPattern = makeSubtitleLabelPattern(adding: Array(episodeAudioLabels.keys))

    private static func makeSubtitleLabelPattern(adding labels: [String]) -> String {
        let names = (langTokens.values.flatMap { $0 } + labels).map { NSRegularExpression.escapedPattern(for: $0) }
        let languages = "(?:" + (names + Array(audioAliases.values)).sorted().joined(separator: "|") + ")"
        let separator = #"[^\p{L}\p{N}]+"#
        let trailingList = languages + #"(?:\s*[,/+&|]\s*"# + languages + "){0,11}"
        let label = #"(?:subtitles?|subs?|cc|sdh|captions?|hardsubs?)"#
        let assignment = #"\s*[:=：＝]\s*+"#
        let end = #"(?![\p{L}\p{N}])"#
        // "English Subs" and "English Subs: Yes" are both captions. In
        // "French | Subs: English" the divider starts a separate field.
        let suffix = trailingList + separator + label + "(?!" + assignment + ")"
        let adjacent = trailingList + #"[^\p{L}\p{N}|·•\r\n]+"# + label
        let status = adjacent + "(?=" + assignment + "(?!" + languages + end + "))"
        // Unknown names and regional codes can occur anywhere in a caption list.
        // Only an explicit new audio field establishes audio after a subtitle label.
        let marker = "(?:" + suffix + "|" + status + "|" + label + ")" + end
        let audio = #"(?<![\p{L}\p{N}])audio(?:\s*[:=：＝]|[ .:_=-]+"# + languages + end + ")"
        return #"(?<![\p{L}\p{N}])"# + marker + #"(?s:.*?)(?="# + audio + #"|\z)"#
    }

    // Keep explicit audio declarations. A store before WEB-DL, an embedded
    // subtitle label and a commentary credit do not identify the main track.
    private static let nonAudioLabel: String = {
        let names = (langTokens.values.flatMap { $0 } + episodeAudioLabels.keys).map { NSRegularExpression.escapedPattern(for: $0) }
        let language = "(?:" + (names + Array(audioAliases.values)).sorted().joined(separator: "|") + ")"
        return #"(?<![\p{L}\p{N}])(?:sub(?:s|titles?)?\#(language)|\#(language)[ ._-]+(?:subbed|commentar(?:y|ies))|(?<!audio[ ._:=\-])it(?=[ ._-]+web(?:[ ._-]?(?:dl|rip))?\b))(?![\p{L}\p{N}])"#
    }()

    private static func withoutSubtitleLabels(_ text: String, pattern: String = subtitleLabelPattern) -> String {
        guard let subtitles = regex(pattern), let labels = regex(nonAudioLabel) else { return "" }
        let audio = labels.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        return subtitles.stringByReplacingMatches(in: audio, range: NSRange(audio.startIndex..., in: audio), withTemplate: " ")
    }

    private static func continuityLanguageMismatch(tags text: String, code: String) -> Bool {
        let tags = withoutSubtitleLabels(text)
        if boundedMatch(tags, #"multi(?:lang|[ ._-]?audio)?|dual(?:[ ._-]?audio)?"#) { return false }
        let advertised = langTokens.keys.filter {
            claimsAudioLanguage(tags, $0) || boundedMatch(tags, audioAliases[$0] ?? $0)
        }
        if advertised.contains(code) || advertised.count != 1 || flagCount(tags) >= 2 { return false }
        return true
    }

    static func namesFrenchDub(_ tags: String) -> Bool {
        boundedMatch(tags, "vff|vfq|vfi|truefrench")
    }

    // Only the exact watched release can rely on its upcoming track inventory.
    // A caption list or a codec is not an assertion about available dubs.
    private static func permitsWatchedAudio(_ line: String, code: String) -> Bool {
        let text = withoutSubtitleLabels(episodeAudioEvidence(line), pattern: episodeSubtitleLabelPattern)
        let raw = withoutSubtitleLabels(perFileTags(line), pattern: episodeSubtitleLabelPattern)
        // Short ISO codes in ordinary prose can be a pronoun or preposition.
        // Keep explicit track fields, language words, flags and technical labels.
        let prose = matches(text, #"^\s*[\p{L}’']+(?:\s+[\p{L}’']+){2,}\s*$"#)
            && !boundedMatch(text, #"audio|dub(?:bed)?|lang(?:uage)?|tracks?|dual|multi|web|blu[ ._-]?ray"#)
        var labels = Set(langTokens.keys.filter {
            claimsAudioLanguage(text, $0) || (!prose && boundedMatch(text, audioAliases[$0] ?? $0))
        })
        if namesFrenchDub(raw) { labels.insert("fr") }
        for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let key = String(word)
            if let language = episodeAudioLabels[key] { labels.insert(language) }
            else if watchedAudioAliases.contains(key) { labels.insert(key) }
        }
        for flag in text where !flag.isASCII && !flag.isLetter {
            if let language = episodeAudioLabels[String(flag)] { labels.insert(language) }
        }
        if labels.isEmpty || labels.contains(code) { return true }
        return labels.count == 1 && boundedMatch(raw, #"multi(?:lang|[ ._-]?audio)?|dual(?:[ ._-]?audio)?"#)
    }

    /// A per-file group gives no cross-episode audio assurance. Check the original
    /// fields too, including complete Audio lines before the first quality tag.
    static func permitsPerFileAudio(_ stream: CoreStream, language: String, advertised: Bool,
                                    confirmingSelection: Bool = false, watchedMember: Bool = false,
                                    text: EpisodeAudioText? = nil) -> Bool {
        guard let code = TrackLanguage(language)?.base, confirmingSelection || langTokens[code] != nil else { return false }
        // My audio keeps unknown and multi-language files (#117). Only a
        // witnessed member can carry that exception through to the decoder.
        if !advertised {
            if !confirmingSelection && code != "en" { return false }
            if SourcePreferences.reading.preferredAudioOnly && !(confirmingSelection && watchedMember) { return false }
        }
        let leaf = stream.playableURL.flatMap { isStreamHandle($0) ? nil : $0.lastPathComponent }
        for case let field? in [text?.name ?? stream.name, text?.description ?? stream.description,
                                text?.filename ?? stream.behaviorHints?.filename, text?.leaf ?? leaf] {
            for line in field.lowercased().split(whereSeparator: \.isNewline) {
                if let tracks = declaredAudioTracks(in: line) {
                    guard tracks.contains(code) else { return false }
                    continue
                }
                if confirmingSelection && watchedMember {
                    guard permitsWatchedAudio(String(line), code: code) else { return false }
                    continue
                }
                let tags = episodeAudioEvidence(String(line))
                // Each independent claim must support the observed language. An
                // English/French member does not override a French-only URL.
                if advertisesTaggedAudio(in: tags, language: code) { continue }
                if tags != line, let tail = afterAudioList(tags, including: code),
                   permitsWatchedAudio(tail, code: code) { continue }
                if !advertised {
                    // A known service may omit its track list or say MULTi. Actual
                    // selection must still be observed. Never infer audio from subtitles.
                    let pendingMix = confirmingSelection && boundedMatch(tags, #"multi(?:lang|[ ._-]?audio)?|dual(?:[ ._-]?audio)?"#)
                    if boundedMatch(tags, #"sub(?:title)?s?"#) || flagCount(tags) != 0
                        || (!pendingMix && (isMultiLanguage(tags) || boundedMatch(tags, #"audio|dub(?:bed)?"#))) { return false }
                }
                let text = withoutSubtitleLabels(tags)
                if confirmingSelection && code != "fr" && namesFrenchDub(perFileTags(String(line))) { return false }
                // The other common picker languages have no positive ranker aliases.
                if boundedMatch(text, #"tr|tur|turkish|türkçe|nl|nld|dut|dutch|nederlands|pl|pol|polish|polski|sv|swe|swedish|svenska"#) { return false }
                if langTokens.keys.contains(where: {
                    $0 != code && (claimsAudioLanguage(text, $0) || boundedMatch(text, audioAliases[$0] ?? $0))
                }) { return false }
            }
        }
        return true
    }

    /// The technical-tags substring (from the first year or resolution marker onward), where audio
    /// language tags live. The title precedes it; a language WORD in the title is not an audio claim.
    private static func technicalTags(_ text: String) -> String {
        guard let start = technicalTagsStart(text) else { return text }
        return String(text[start...])
    }

    /// Where the first year or resolution marker starts in `text`, or nil when it has none.
    private static func technicalTagsStart(_ text: String) -> String.Index? {
        guard let marker = firstMatch(text, #"(?:19|20)\d{2}|2160p?|1080p?|720p?|480p?"#) else { return nil }
        return text.range(of: marker)?.lowerBound
    }

    /// The technical tags of a whole stream: the one reading the audio language demotion, the "Only my audio
    /// language" filter and the row's language codes share. An add-on name often carries only the quality
    /// ("Lantern\n1080p") ahead of the release name, so when the rest (description and file name) has its own
    /// year or resolution, the title words between the two are skipped too and "The.French.Harbor.2026" claims
    /// no French. Tags in the name after its quality still count. Otherwise it reads the whole text as
    /// technicalTags does. Matches the web's streamTechnicalTags and Android's, read by the shared vectors.
    private static func streamTechnicalTags(_ s: CoreStream, text: EpisodeAudioText? = nil) -> String {
        let name = cleanedText([text?.name ?? s.name])
        let rest = cleanedText([text?.description ?? s.description, text?.filename ?? s.behaviorHints?.filename])
        guard let nameStart = technicalTagsStart(name), let restStart = technicalTagsStart(rest) else {
            return technicalTags(text.map { cleanedText([$0.name, $0.description, $0.filename]) } ?? qualityText(s))
        }
        return String(name[nameStart...]) + " " + String(rest[restStart...])
    }

    /// True when `text` advertises audio language `code` (full words by substring, short codes and
    /// CJK glyphs boundary-checked).
    private static func claimsLanguage(_ text: String, _ code: String) -> Bool {
        (langTokens[code] ?? []).contains { token in
            token.count <= 3 ? boundedMatch(text, token) : text.contains(token)
        }
    }

    /// Subtitle-context tokens that also live in `langTokens` (korsub = Korean SUBS, vostfr = French SUBS,
    /// legendado = Portuguese SUBS). They stay in `langTokens` so `languageCodesAdvertised` and the subtitle
    /// index keep detecting them, but they must NOT drive the foreign-AUDIO demotion: such a release is
    /// usually the original audio with those subtitles burned in, not that language's audio.
    private static let subtitleContextTokens: Set<String> = ["korsub", "vostfr", "legendado", "中字"]

    /// True when `text` advertises AUDIO language `code`. Like `claimsLanguage`, but ignores subtitle-context
    /// tokens so a burned-in-subtitle release (korsub / vostfr / legendado) is never read as foreign audio.
    private static func claimsAudioLanguage(_ text: String, _ code: String) -> Bool {
        (langTokens[code] ?? []).contains { token in
            guard !subtitleContextTokens.contains(token) else { return false }
            return token.count <= 3 ? boundedMatch(text, token) : text.contains(token)
        }
    }

    /// PUBLIC reuse point for the language-index client: the ISO codes `text` plausibly advertises, using the
    /// SAME `langTokens` map + boundary matching the ranker uses (single source of truth, no duplication). Case
    /// insensitive; returns the sorted, de-duplicated set of matched codes. Empty when none match. No user data
    /// is involved -- only language codes derived from the passed strings.
    static func languageCodesAdvertised(in text: String) -> [String] {
        let lowered = text.lowercased()
        return langTokens.keys.filter { claimsLanguage(lowered, $0) }.sorted()
    }

    /// True when a release advertises more than one audio language, so demoting it for "not being
    /// in your language" would be wrong. Catches the explicit markers (multi, multilang,
    /// multi-audio, dual, dual audio), any release tagging two or more distinct languages, and any
    /// release carrying two or more country flags (a common multi-audio convention).
    static func isMultiLanguage(_ text: String) -> Bool {
        if hasTag(text, "multi") || hasTag(text, "dual") { return true }
        if langTokens.keys.filter({ claimsLanguage(text, $0) }).count >= 2 { return true }
        return flagCount(text) >= 2
    }

    /// Number of country-flag emoji in `text`. A flag is a pair of Unicode regional-indicator
    /// scalars (U+1F1E6 to U+1F1FF), so the scalar count over two is the flag count, regardless of
    /// which countries, and works for flags not listed in langTokens.
    private static func flagCount(_ text: String) -> Int {
        text.unicodeScalars.filter { (0x1F1E6...0x1F1FF).contains($0.value) }.count / 2
    }

    /// True when the stream advertises a resolution but its KNOWN file size is far too small to
    /// be real at that resolution (a mislabelled or fake file). Conservative floors, well below
    /// any legitimate release, so real content is never caught; returns false when no size is
    /// parseable (we can't judge) or for sub-1080p where small files are normal.
    static func implausibleForResolution(_ text: String) -> Bool {
        implausibleForResolution(text, gb: sizeGB(text))
    }

    private static func implausibleForResolution(_ text: String, gb: Double) -> Bool {
        let mb = gb > 0 ? gb * 1024 : sizeMB(text)
        guard mb > 0 else { return false }   // unknown size: cannot judge
        // An episode is a fraction of a feature's runtime, so it gets a lower floor than a movie. The
        // SxxEyy token (or "season"/"episode") is the only content-type signal in the stream text.
        let isEpisode = firstMatch(text, #"s\d{1,2}[ ._-]?e\d{1,2}"#) != nil
            || hasTag(text, "season") || hasTag(text, "episode")
        return implausibleForResolution(height: knownResolution(text), megabytes: mb, isEpisode: isEpisode)
    }

    /// Share this floor with exact-file checks. The ranker represents 2160p with a 4000 score.
    static func implausibleForResolution(height: Int?, megabytes mb: Double, isEpisode: Bool) -> Bool {
        if height == 4000 || height == 2160 {
            // A real 4K movie is multi-GB; a 4K episode is hundreds of MB. A 720p file merely TAGGED 4K
            // (the "200 MB 4K" case) sits far below these floors and is distrusted.
            return mb < (isEpisode ? 700 : 1800)
        }
        if height == 1080 {
            return mb < (isEpisode ? 150 : 600)   // a 1080p feature/episode below this is not real video
        }
        return false           // 720p and below: small files are legitimately common
    }

    /// File size in MB parsed from the add-on's stream text, when given in MB (not GB).
    private static func sizeMB(_ t: String) -> Double {
        guard let m = firstMatch(t, #"(\d+(?:\.\d+)?)\s*m(i)?b"#) else { return 0 }
        let digits = m.lowercased()
            .replacingOccurrences(of: "mib", with: "").replacingOccurrences(of: "mb", with: "")
            .trimmingCharacters(in: .whitespaces)
        return Double(digits) ?? 0
    }

    /// Seeder count parsed from the stream text, where torrent add-ons print it
    /// (e.g. "👤 47" or "Seeders: 47"). The emoji form wins over the worded form, and the
    /// worded form requires its colon, so a title like "The Bad Seed 2018" can't supply a
    /// phantom count. nil when absent.
    static func seederCount(_ text: String) -> Int? {
        let patterns = [#"👤[:\s]*([0-9]+)"#, #"(?<![a-z0-9])seed(er)?s?\s*:\s*([0-9]+)"#]
        for pattern in patterns {
            if let m = firstMatch(text, pattern) {
                // Clamp at the PARSE boundary: no real swarm exceeds ~1M peers, and the raw value
                // feeds `seeders * 8` at line 350, which TRAPS on overflow for a 19-digit count from
                // adversarial add-on text. The clamp only changes absurd counts; every realistic
                // value (< 1M) is returned unchanged, and nil is still returned above Int.max.
                return Int(m.filter(\.isNumber)).map { min($0, 1_000_000) }
            }
        }
        return nil
    }

    /// File size in GB for a user-chosen "by size" sort of the source list, folding both spellings an
    /// add-on uses ("12.4 GB" or "850 MB"); 0 when no size is advertised, so unknown-size streams sink
    /// to the bottom of a size sort instead of floating to the top.
    static func sizeForSort(_ s: CoreStream) -> Double {
        let text = qualityText(s)
        let gb = sizeGB(text)
        return gb > 0 ? gb : sizeMB(text) / 1024
    }

    /// Seeder count for a user-chosen "by seeders" sort; -1 when none is advertised (debrid / direct
    /// streams never print one), so health-sorting keeps real torrents above link-only sources.
    static func seedersForSort(_ s: CoreStream) -> Int { seederCount(qualityText(s)) ?? -1 }

    /// Classify a stream into the four source categories used for user-rankable tier scoring.
    /// The tag grammar below is verified against the formatter source of the four major
    /// stream add-ons; missing a form here drops a debrid stream into the DIRECT tier
    /// (weight 0, below raw torrents), which is exactly the "played a torrent over my
    /// debrid" failure.
    static func sourceType(_ s: CoreStream, _ text: String) -> SourceType {
        sourceType(s, text, reportedCached: isCached(s, text))
    }

    private static func sourceType(_ s: CoreStream, _ text: String, reportedCached: @autoclosure () -> Bool) -> SourceType {
        // Media-server provenance is the FIRST, structural check: a synthetic Plex/Jellyfin/Emby stream carries
        // a non-nil `vortxProvider` and belongs to its own top tier, regardless of the text below (its direct
        // `url` would otherwise fall through to `.direct` at the bottom).
        if s.vortxProvider != nil { return .mediaServer }
        // Usenet first: a debrid service's usenet results carry the same service code.
        if hasTag(text, "usenet") || hasTag(text, "nzb") || hasTag(text, "easynews")
            || hasTag(text, "📰") { return .usenet }
        // Resolved torrent = debrid/cached, detected STRUCTURALLY (add-on-agnostic). A RAW torrent has an
        // infoHash and NO url; once a debrid/cached service resolves it, the stream gains a direct `url`
        // while keeping the original infoHash. So url + infoHash together means "a torrent a service already
        // resolved to an instant link" -> debrid tier, no matter how the add-on formats its service tag.
        // This is the fix for a debrid stream sinking to .direct (tier 0, BELOW raw torrents) when its tag
        // text is not in the grammar below: every add-on / user config writes those tags differently, so the
        // structural signal is the reliable one. Raw torrents (url == nil) still fall to .torrent below.
        if s.url != nil, s.infoHash != nil { return .debrid }
        // A reported hit already settles a non-torrent after the media server and Usenet checks.
        let torrent = s.isTorrent
        if !torrent, reportedCached() { return .debrid }
        // Bracketed service tag with any cache suffix: [RD+], [AD⚡], [TB⏳], [PM download],
        // [RD⬇], [RD C]/[RD U] (kodi forms), [RD🔄].
        if matches(text, #"\[(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)([+⚡⏳⬇🔄]|\s+download|\s+[cu])?\]"#) {
            return .debrid
        }
        // Unbracketed short code adjacent to a cache marker: "RD ⚡" / "AD ⏳" (MediaFusion),
        // "(Instant RD)" / "(RD)" (AIOStreams torbox format).
        if matches(text, #"(?<![a-z0-9])(rd|ad|pm|tb|dl|oc|ed|st|db|pp)(?![a-z0-9])\s*[⚡⏳⬇)]"#)
            || matches(text, #"\(instant\s+(rd|ad|pm|tb|dl|oc|ed|st|db|pp)\)"#) {
            return .debrid
        }
        // Full service names ("debrid" covers realdebrid / alldebrid / debrid-link / easydebrid).
        if hasTag(text, "debrid") || hasTag(text, "premiumize") || hasTag(text, "torbox")
            || hasTag(text, "offcloud") || hasTag(text, "pikpak") || hasTag(text, "put.io") {
            return .debrid
        }
        return torrent ? .torrent : .direct
    }

    /// Known debrid / usenet services detected from the stream text. Foundation for a future
    /// user-rankable provider order (like the source-type order); for now only the default
    /// offsets below apply.
    enum ServiceProvider {
        case realDebrid, allDebrid, premiumize, torbox, debridLink, offcloud, easynews, unknown
    }

    /// Service detection. The two-letter tags are only honoured with their "+" suffix or in
    /// brackets: bare "ad" is an Audio Description tag and bare "tb" is a terabyte size, so the
    /// loose forms misclassified ordinary streams as debrid. "rd" alone stays matched (no
    /// release-name collision in practice, and AIOStreams prints it unbracketed).
    static func provider(_ text: String) -> ServiceProvider {
        if isRealDebrid(text) { return .realDebrid }
        if text.contains("alldebrid") || text.contains("all-debrid") || text.contains("[ad+]")
            || matches(text, #"\bad\+"#) { return .allDebrid }
        if text.contains("premiumize") || text.contains("[pm+]")
            || matches(text, #"\bpm\+"#) { return .premiumize }
        if text.contains("torbox") || text.contains("[tb+]")
            || matches(text, #"\btb\+"#) { return .torbox }
        if text.contains("debrid-link") || text.contains("debridlink") || text.contains("[dl+]") { return .debridLink }
        if text.contains("offcloud") || text.contains("[oc+]") { return .offcloud }
        if text.contains("easynews") { return .easynews }
        return .unknown
    }

    /// Intra-tier provider preference. NEUTRAL: no service is favoured or penalised, so debrid providers
    /// rank purely by the user's source-type order + quality. The old Real-Debrid -150 penalty was removed
    /// (do not single out any one service). Kept as the hook for a future user-configurable per-provider
    /// order, which will populate this table.
    static func providerOffset(for provider: @autoclosure () -> ServiceProvider) -> Int {
        _ = provider
        return 0
    }

    /// File size in GB parsed from the add-on's stream text (name / description / filename),
    /// where most add-ons print it (e.g. "💾 54.3 GB"). 0 when absent or only MB-sized.
    private static func sizeGB(_ t: String) -> Double {
        guard let m = firstMatch(t, #"(\d+(?:\.\d+)?)\s*g(i)?b"#) else { return 0 }
        let digits = m.lowercased()
            .replacingOccurrences(of: "gib", with: "")
            .replacingOccurrences(of: "gb", with: "")
            .trimmingCharacters(in: .whitespaces)
        // Clamp at the PARSE boundary: an unbounded Double from adversarial text (e.g. "99999999999999999999 GB"
        // yields ~1e20) TRAPS the `Int(...)` initializer at line 292 and any downstream Int conversion. No
        // legitimate release exceeds ~1 TB, so 100k GB is a generous ceiling; every realistic size passes through
        // unchanged. This one clamp also protects the sizeForSort (575) and implausibleForResolution (529, 740) callers.
        return min(Double(digits) ?? 0, 100_000)
    }

    /// Matches the Real-Debrid service name plus the bracketed/delimited "RD"/"RD+" tags add-ons
    /// put in stream names; the word-boundary regex cannot match inside words like HDR. Feeds the
    /// provider() detection. All providers currently have the same weight.
    static func isRealDebrid(_ qualityText: String) -> Bool {
        if qualityText.contains("realdebrid") || qualityText.contains("real-debrid")
            || qualityText.contains("real debrid") { return true }
        return matches(qualityText, #"\brd\+?\b"#)
    }

    /// Each group's streams sorted best-first, stable within equal scores (so add-on order is preserved
    /// among ties). Scores are computed once per stream, not per comparison.
    /// Whether a stream survives the user's keyword + safety filters (Settings > Streams). Default
    /// preferences pass everything, so this is a no-op until the user opts in.
    static func passesUserFilters(_ s: CoreStream, debridCachedHashes: Set<String> = [],
                                  episodeTitle: String? = nil) -> Bool {
        passesUserFilters(s, debridCachedHashes: debridCachedHashes,
            preferences: SourcePreferences.reading,
            preferredAudioLanguages: Set(canonicalAudioLanguagePreference()), kids: ProfileStore.activeIsKids(),
            episodeTitle: episodeTitle)
    }

    /// Capture once per manual listing, including during a filter or audio preference change.
    static func manualFilter(debridCachedHashes: Set<String> = []) -> (CoreStream) -> Bool {
        let preferences = SourcePreferences.reading
        let kids = ProfileStore.activeIsKids()
        guard kids || !preferences.noFiltersActive else { return { _ in true } }
        let audio = Set(canonicalAudioLanguagePreference())
        return {
            passesUserFilters($0, debridCachedHashes: debridCachedHashes, preferences: preferences,
                              preferredAudioLanguages: audio, kids: kids)
        }
    }

    /// Shared filter body. Snapshot callers never dispatch to a live preference
    /// owner or profile; the protocol witness here is their immutable Snapshot.
    private static func passesUserFilters(_ s: CoreStream, debridCachedHashes: Set<String>,
                                          preferences prefs: SourcePrefsReading,
                                          preferredAudioLanguages: Set<String>, kids: Bool, episodeTitle: String? = nil) -> Bool {
        if !kids, prefs.noFiltersActive { return true }   // fast path: nothing opted in (and not a Kids profile)
        let text = qualityText(s)
        if kids {
            // Kids profile: always hide explicit content and CAM/fake junk, whatever the user filters say.
            if isAdultContent(text) || junkClass(text) != nil { return false }
        }
        if prefs.noFiltersActive { return true }
        // Smart Source Selection (Lane A): the Require (include / "Only") terms are ALWAYS a hard require in
        // both Avoid modes. The Hide (exclude / "Avoid") terms only DROP here when avoidBehavior == "hide"
        // (today's exact behavior); in "rank" mode they stop dropping and instead sink the score in
        // computeScore, so the avoided source stays visible but demoted.
        // On a Kids profile the Avoid words are a PARENTAL hide tool: they always DROP here, never merely
        // demote, whatever avoidBehavior says, so a parent can hard-hide words for a child even when the
        // profile (or a synced setting) has Avoid behavior on "rank". Defense in depth over the per-profile
        // fold: the guard holds even if a "rank" value ever reaches a Kids profile's flat keys.
        let avoidRanks = prefs.avoidBehavior == "rank" && !kids
        if !avoidRanks, prefs.patternTerms.contains(where: { text.contains($0) }) { return false }
        if prefs.keywordsAreRegex {
            // Power-user regex mode: Hide = drop on match, Require = drop on no-match. An invalid pattern
            // compiled to nil, so it imposes no constraint (fail-open).
            if !avoidRanks, let rx = prefs.excludeRegex, prefs.matches(rx, text) { return false }
            if let rx = prefs.includeRegex, !prefs.matches(rx, text) { return false }
        } else {
            let exclude = prefs.excludeTerms, include = prefs.includeTerms
            if !avoidRanks, exclude.contains(where: { text.contains($0) }) { return false }
            if !include.isEmpty, !include.contains(where: { text.contains($0) }) { return false }
        }
        switch prefs.safetyMode {
        case "balanced": if junkClass(text) != nil { return false }
        case "strict":   if junkClass(text) != nil || implausibleForResolution(text) { return false }
        default: break
        }
        // Instant-only keeps cached debrid + plain direct links; a media-server direct play from your own box is
        // instant by definition, so exempt it (its provenance marker) or it would be hidden by this filter.
        if prefs.instantOnly, s.vortxProvider == nil, !isCached(s, text, debridCachedHashes: debridCachedHashes) { return false }
        if prefs.hideDeadTorrents, sourceType(s, text) == .torrent,
           let seeders = seederCount(text), seeders == 0 { return false }               // explicitly-dead swarm
        if prefs.excludeAV1, boundedMatch(text, "av1") { return false }                 // no Apple AV1 hw decode
        if prefs.hdrOnly, !advertisedHDR(text) { return false }
        if prefs.maxResolution > 0, resolution(text) > prefs.maxResolution { return false }  // cap known resolutions
        if prefs.minResolution > 0, let res = knownResolution(text),
           res < prefs.minResolution { return false }   // floor KNOWN resolutions; unlabelled sources are kept (#117)
        if prefs.hideUnknownResolution, knownResolution(text) == nil { return false }  // no recognizable resolution token (#117)
        // Best-effort audio-language filter (#117): drop ONLY when the parse POSITIVELY identifies a
        // single foreign-audio release. A subtitle in the preferred language
        // must not mask a different dub in the episode's technical tags.
        if prefs.preferredAudioOnly {
            let audio = EpisodeAudioText(s, series: nil, episode: episodeTitle)
            let labels = audio.map { cleanedText([$0.name, $0.description, $0.filename]) } ?? text
            if languageScore(s, text: labels, preferredAudioLanguages: preferredAudioLanguages, audio: audio) < 0 { return false }
            if !preferredAudioLanguages.isEmpty, let label = episodeFilenameAudio(s, text: audio) {
                let wanted = Set(preferredAudioLanguages.compactMap { TrackLanguage($0)?.base })
                if !wanted.contains(label), !wanted.isDisjoint(with: namedEpisodeLanguages) { return false }
            }
        }
        if prefs.maxFileSizeGB > 0 {                                                          // cap advertised file size
            let gb = sizeGB(text) > 0 ? sizeGB(text) : sizeMB(text) / 1024
            if gb > 0, gb > prefs.maxFileSizeGB { return false }                              // unknown-size sources pass
        }
        return true
    }

    /// Explicit-content blocklist for Kids profiles, matched as bounded tokens in the lowercased
    /// name+description+filename so an ordinary title is not tripped while an adult release is. This is a
    /// best-effort source guard (it can't see a catalog's age rating); pair it with PIN-locked adult
    /// profiles and per-profile add-on hiding for fuller parental control.
    private static func isAdultContent(_ text: String) -> Bool {
        let terms = ["xxx", "porn", "porno", "hentai", "brazzers", "onlyfans", "nsfw", "jav", "camgirl"]
        return terms.contains { boundedMatch(text, $0) }
    }

    /// Drop streams that fail the user filters, and any group left empty. No-op when nothing is set.
    /// Aggregator "reasons / statistics" pseudo-streams (AIOStreams Stream-Expression output, SeaDex/SEL
    /// setups, etc.) are a filter EXPLANATION, not playable video. They inherit the resolution-group tag
    /// they describe (often "4K"), which wrongly made them the top "Watch in 4K" pick and inflated the 4K
    /// bucket while every real stream was 1080p. Detect by the diagnostic headings these add-ons emit and
    /// drop them from EVERY path (ranking, the quality buckets, the Watch-in label, the dropdown).
    private static let diagnosticMarkers = [
        "included reasons", "removal reasons", "excluded resolution", "stream expression",
        "year matching", "no streams found", "no results found", "stream statistics"
    ]
    private static let diagnosticPattern = regex(
        diagnosticMarkers.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|"))

    static func isNonVideo(_ s: CoreStream) -> Bool {
        let text = qualityText(s)
        // Reject common misses in one scan. Keep the original Character boundaries on a hit.
        if let diagnosticPattern,
           diagnosticPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil {
            return false
        }
        return diagnosticMarkers.contains { text.contains($0) }
    }

    private static func stripNonVideo(_ groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        groups.compactMap { group in
            let kept = group.streams.filter { !isNonVideo($0) }
            return kept.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: kept)
        }
    }

    /// The optional title-match filter (#172): hide streams whose release name matches `target` below
    /// `threshold` percent. A stream naming no release always stays, and so does every stream when the filter
    /// would leave none, so a strict setting can never make a title look like it has no sources.
    static func titleMatched(_ groups: [CoreStreamSourceGroup], target: SourceTitleMatch.Target?,
                             threshold: Int) -> [CoreStreamSourceGroup] {
        guard threshold > 0, let target else { return groups }
        let kept = groups.compactMap { group -> CoreStreamSourceGroup? in
            let streams = group.streams.filter {
                $0.archive != nil || SourceTitleMatch.passes(texts: [$0.behaviorHints?.filename, $0.description, $0.name],
                                        target: target, threshold: threshold)
            }
            return streams.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
        }
        // Keep refusal rows visible, but they cannot suppress the fallback for ordinary sources.
        return kept.contains { group in group.streams.contains { $0.archive == nil } } ? kept : groups
    }

    static func applyUserFilters(_ groups: [CoreStreamSourceGroup], debridCachedHashes: Set<String> = [],
                                 episodeTitle: String? = nil) -> [CoreStreamSourceGroup] {
        let groups = stripNonVideo(groups)   // always: diagnostic/info pseudo-streams are never real video
        let prefs = SourcePreferences.reading
        // A Kids profile must run passesUserFilters even with zero manual filters (its content guard
        // lives there), so only take the no-op fast path when not a Kids profile.
        guard !prefs.noFiltersActive || ProfileStore.activeIsKids() else { return groups }
        return groups.compactMap { group in
            let kept = group.streams.filter { passesUserFilters($0, debridCachedHashes: debridCachedHashes, episodeTitle: episodeTitle) }
            return kept.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: kept)
        }
    }

    static func rankedGroups(_ groups: [CoreStreamSourceGroup], pin: ResolvedPin? = nil,
                             debridCachedHashes: Set<String> = []) -> [CoreStreamSourceGroup] {
        let groups = applyUserFilters(groups, debridCachedHashes: debridCachedHashes)
        guard !SourcePreferences.reading.useAddonOrder else { return knownDeadLast(groups) }
        return groups.map { group in
            var scored: [(stream: CoreStream, score: Int, index: Int)] = []
            for (i, stream) in group.streams.enumerated() {
                scored.append((stream: stream, score: score(stream, debridCachedHashes: debridCachedHashes) + pinBonus(stream, addon: group.addon, groupID: group.id, pin: pin), index: i))
            }
            scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
            return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: scored.map { $0.stream })
        }
    }

    /// The single best playable stream across all groups, for the one-press "Watch Now".
    static func best(_ groups: [CoreStreamSourceGroup], pin: ResolvedPin? = nil,
                     episodeTitle: String? = nil, debridCachedHashes: Set<String> = []) -> CoreStream? {
        let groups = applyUserFilters(groups, debridCachedHashes: debridCachedHashes, episodeTitle: episodeTitle)
        if SourcePreferences.reading.useAddonOrder {
            if pin != nil, let hit = firstPinned(groups, pin: pin) { return hit }
            return firstPlayable(groups)
        }
        return playablePairs(groups).max { (score($0.stream, debridCachedHashes: debridCachedHashes) + pinBonus($0.stream, addon: $0.addon, groupID: $0.groupID, pin: pin)) < (score($1.stream, debridCachedHashes: debridCachedHashes) + pinBonus($1.stream, addon: $1.addon, groupID: $1.groupID, pin: pin)) }?.stream
    }

    /// Availability only: exactly the picker eligibility/labels, without scoring, flattening or sorting.
    static func hasMultipleResolutions(_ groups: [CoreStreamSourceGroup]) -> Bool {
        var firstLabel: String?
        for group in groups {
            for stream in group.streams where stream.isPlaybackCandidate && !stream.isYouTubeTrailer {
                let label = qualityLabel(stream)
                if let firstLabel, firstLabel != label { return true }
                if firstLabel == nil { firstLabel = label }
            }
        }
        return false
    }

    /// The player only needs to know whether the Quality menu has any playable entry.
    static func hasResolutionOption(_ groups: [CoreStreamSourceGroup]) -> Bool {
        groups.contains { group in
            group.streams.contains { $0.isPlaybackCandidate && !$0.isYouTubeTrailer }
        }
    }

    /// The best playable stream for each distinct resolution (4K, 1080p, …), best-first.
    static func resolutionOptions(_ groups: [CoreStreamSourceGroup]) -> [(label: String, stream: CoreStream)] {
        resolutionOptions(groups, scoring: { score($0) })
    }
    private static func resolutionOptions(_ groups: [CoreStreamSourceGroup],
                                          scoring: (CoreStream) -> Int) -> [(label: String, stream: CoreStream)] {
        let playable = groups.flatMap { $0.streams }.filter { $0.isPlaybackCandidate && !$0.isYouTubeTrailer }
        guard playable.count > 1 else { return playable.map { (qualityLabel($0), $0) } }
        var bestByLabel: [String: (stream: CoreStream, score: Int)] = [:]
        for s in playable {
            if Task.isCancelled { return [] }
            let label = qualityLabel(s)
            let rank = scoring(s)
            if let existing = bestByLabel[label], existing.score >= rank { continue }
            bestByLabel[label] = (s, rank)
        }
        return bestByLabel.sorted { $0.value.score > $1.value.score }
            .map { (label: $0.key, stream: $0.value.stream) }
    }


    /// Captured source-list worker inputs only. No UI payload or singleton gains
    /// Sendable. TaskLocal/live getters are deliberately absent from this path.
    struct WorkerPreferences: Sendable {
        let source: SourcePreferences.Snapshot
        let audioLanguages: [String]
        let isKids: Bool
        /// The remembered usenet releases, captured with the rest; empty ranks exactly as before.
        var releases: UsenetReleaseMemory.Snapshot = .empty
        var indexerRefused: @Sendable (CoreStream) -> Bool = { _ in false }
    }

    /// Display only. Share the score predicates and the exact worker snapshot. Avoid
    /// exposing filter terms, provider text or numeric scores in presentation strings.
    struct ChoiceFactors {
        let preferred, avoided, audioMatch, audioPenalty, preferredType, cacheClaim: Bool
        let linkBoost, av1Penalty: Bool
    }

    static func choiceFactors(_ stream: CoreStream, preferences: WorkerPreferences) -> ChoiceFactors {
        let prefs = preferences.source
        let audio = canonicalAudioLanguagePreference(preferences.audioLanguages)
        let text = qualityText(stream)
        let ranked = !prefs.useAddonOrder
        let offset = ranked ? chipScoreOffset(text, preferences: ScorePreferences(prefs)) : 0
        let marker = cacheMarker(stream, text)
        return ChoiceFactors(
            preferred: offset > 0, avoided: offset < 0,
            audioMatch: audio.contains { advertisesAudio(stream, language: $0) },
            audioPenalty: ranked && languageScore(stream, text: text, preferredAudioLanguages: Set(audio)) < 0,
            preferredType: ranked && prefs.typeOrder.first == sourceType(stream, text),
            cacheClaim: stream.vortxProvider == nil && marker == true,
            linkBoost: ranked && marker == nil && stream.url != nil && stream.infoHash == nil,
            av1Penalty: ranked && boundedMatch(text, "av1"))
    }

    /// Only for an explicit press on the displayed, already filtered winner. A pending
    /// provider must not turn a preference fallback into a one-press recommendation.
    static func canWatchWhileLoading(_ stream: CoreStream, preferences: WorkerPreferences,
                                     debridCachedHashes: Set<String>) -> Bool {
        let prefs = preferences.source
        guard !prefs.useAddonOrder, stream.archive == nil, stream.vortxProvider == nil,
              stream.mediaServerPlaybackURL == nil, stream.installedServiceID == nil,
              stream.communityPlaybackGrant == nil, stream.ytId == nil,
              let raw = stream.url, let url = URL(string: raw), url.host?.isEmpty == false,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        let text = qualityText(stream)
        guard !deniesInstant(stream, text), isCached(stream, text, debridCachedHashes: debridCachedHashes),
              junkClass(text) == nil, knownResolution(text) != nil,
              prefs.typeOrder.first(where: { $0 != .mediaServer }) == sourceType(stream, text),
              chipScoreOffset(text, preferences: ScorePreferences(prefs)) >= (prefs.preferTerms.isEmpty ? 0 : 1)
        else { return false }
        let languages = canonicalAudioLanguagePreference(preferences.audioLanguages)
        return languages.isEmpty || languages.contains { advertisesAudio(stream, language: $0) }
    }

    /// Only an explicit fresh Watch can offer this link. Keep the ranked winner,
    /// the manual list, saved releases and unattended selection unchanged.
    static func orderedWatchLink(in groups: [CoreStreamSourceGroup], insteadOf first: CoreStream?,
                                 preferences: WorkerPreferences, continuity: String?, pin: ResolvedPin?,
                                 sticky: (addon: String?, bingeGroup: String?)?,
                                 manualOnlyGroups: Set<String>, providerPenalty: (String) -> Bool,
                                 allowsInstalled: (CoreStream) -> Bool = { _ in false }) -> CoreStream? {
        guard preferences.source.useAddonOrder, pin == nil, sticky == nil, continuity == nil,
              let first, first.isUsenet,
              releaseVerdict(first, in: preferences.releases) == nil, !isCachedSource(first),
              let minimum = watchHeight(qualityText(first)),
              first.installedServiceID == nil || allowsInstalled(first) else { return nil }
        let grade = sourceGrade(qualityText(first))
        let tags = Set(flavorTags(first)).subtracting([grade?.displayTag, "Cached"].compactMap { $0 })
        var languages = Set(audioLanguageCodes(first))
        if qualityText(first).contains("audio") {
            languages.formUnion(audioAliases.keys.filter { advertisesAudio(first, language: $0) })
        }
        let preferred = canonicalAudioLanguagePreference(preferences.audioLanguages).map(AudioLanguagePolicy.canonical)
        let needsPreference = !preferred.isEmpty && languages.isDisjoint(with: preferred)
        for group in groups where !manualOnlyGroups.contains(group.id) && !providerPenalty(group.addon) {
            for stream in group.streams {
                guard let raw = stream.url, stream.archive == nil, stream.vortxProvider == nil,
                      stream.installedServiceID == nil, stream.communityPlaybackGrant == nil,
                      stream.mediaServerPlaybackURL == nil, stream.ytId == nil,
                      stream.nzbUrl == nil, stream.nzbUrls?.isEmpty != false else { continue }
                let text = qualityText(stream)
                // Reject unrelated Audio fields before inspecting every release. A possible
                // language still has to pass the full audio and subtitle checks below.
                func couldAdvertise(_ code: String) -> Bool {
                    if langTokens[code]?.contains(where: text.contains) == true { return true }
                    guard text.contains("audio"), let field = audioFields[code] else { return false }
                    return boundedMatch(streamTechnicalTags(stream), field)
                }
                guard let height = watchHeight(text), height >= minimum,
                      languages.allSatisfy(couldAdvertise), !needsPreference || preferred.contains(where: couldAdvertise),
                      grade.map({ (sourceGrade(text)?.bonus ?? Int.min) >= $0.bonus }) ?? true,
                      let url = URL(string: raw), url.host?.isEmpty == false, url.user == nil, url.password == nil,
                      let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                      !["nzb", "torrent"].contains(url.pathExtension.lowercased()),
                      !deniesInstant(stream, text), isCached(stream, text), sourceType(stream, text) != .usenet,
                      junkClass(text) == nil, !implausibleForResolution(text),
                      (tags.isEmpty || tags.isSubset(of: flavorTags(stream))), !preferences.indexerRefused(stream),
                      languages.allSatisfy({ advertisesAudio(stream, language: $0) }),
                      !needsPreference || preferred.contains(where: { advertisesAudio(stream, language: $0) }),
                      stream.isPlaybackCandidate else { continue }
                return stream
            }
        }
        return nil
    }

    /// Mixed-height labels may describe a pack or contradict the actual filename.
    /// Unlike a sort key, a replacement needs one unambiguous advertised height.
    private static func watchHeight(_ text: String) -> Int? {
        let label = resolutionText(text)
        var value: Int?
        var conflict = false
        heightPattern?.enumerateMatches(in: label, range: NSRange(label.startIndex..., in: label)) { match, _, stop in
            guard let match, let digits = Range(match.range(at: 1), in: label),
                  let height = Int(label[digits]), heights.contains(height) || height == 360 || height == 240 else { return }
            // A small explicit file height vetoes an advertised upgrade even when
            // that height is outside the normal Quality menu.
            if height < 480 || (value != nil && value != height) {
                conflict = true
                stop.pointee = true
            }
            value = height
        }
        if conflict { return nil }
        if boundedMatch(label, "4k") || boundedMatch(label, "uhd") {
            return value == nil || value == 2160 ? 2160 : nil
        }
        return value
    }

    /// The normal published rows are already scored unless automatic playback follows
    /// add-on order. Retain only that publication's frozen ranking inputs for manual Best.
    static func manualBestScore(preferences: WorkerPreferences, pin: ResolvedPin?,
                                debridCachedHashes: Set<String>) -> (@Sendable (CoreStreamSourceGroup, CoreStream) -> Int)? {
        guard preferences.source.useAddonOrder else { return nil }
        let audio = canonicalAudioLanguagePreference(preferences.audioLanguages)
        let scoring = ScorePreferences(preferences.source)
        let releases = preferences.releases
        return { group, stream in
            score(stream, debridCachedHashes: debridCachedHashes,
                  preferredAudioLanguages: audio, preferences: scoring)
                + releaseSink(stream, in: releases)
                + pinBonus(stream, addon: group.addon, groupID: group.id, pin: pin)
        }
    }

    /// Exact SourceList presentation policy: ordinary (non-preserveChosenRelease)
    /// ranking with no binge override, stickyAuthoritative=false. Existing UI and
    /// binge/preload entry points retain their richer live policy unchanged.
    static func capturedPresentation(_ input: [CoreStreamSourceGroup], preferences: WorkerPreferences,
                                     continuity hint: String?, pin: ResolvedPin?,
                                     sticky: (addon: String?, bingeGroup: String?)?,
                                     providerPenalty: (@Sendable (String) -> Bool)?,
                                     debridCachedHashes: Set<String>,
                                     titleMatch: SourceTitleMatch.Target? = nil, titleMatchThreshold: Int = 0,
                                     manualOnlyGroups: Set<String> = [],
                                     orderRows: (([Int], [Int]) -> [Int]?)? = nil,
                                     observeOrder: (([CoreStreamSourceGroup],
                                         [(addon: String, groupID: String, stream: CoreStream)]) -> Void)? = nil)
        -> ([CoreStreamSourceGroup], CoreStream?, [String], @Sendable () -> [(label: String, stream: CoreStream)]) {
        let prefs = preferences.source
        let audio = canonicalAudioLanguagePreference(preferences.audioLanguages)
        let scorePreferences = ScorePreferences(prefs)
        let admitted: [CoreStreamSourceGroup]
        let playableInput = stripNonVideo(input)
        if prefs.noFiltersActive && !preferences.isKids { admitted = playableInput }
        else {
            admitted = playableInput.compactMap { group in
                let kept = group.streams.filter {
                    passesUserFilters($0, debridCachedHashes: debridCachedHashes,
                        preferences: prefs, preferredAudioLanguages: Set(audio), kids: preferences.isKids)
                }
                return kept.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: kept)
            }
        }
        // The optional fallback can restore only rows admitted by all ordinary/parental filters.
        var groups = titleMatched(admitted, target: titleMatch, threshold: titleMatchThreshold)
        if !manualOnlyGroups.isEmpty, groups.allSatisfy({ group in
            manualOnlyGroups.contains(group.id) || group.streams.allSatisfy { $0.archive != nil }
        }) {
            // Without the pending file every settled row missed the optional
            // title filter. Preserve that fallback until all servers reply.
            let matched = groups
            groups = admitted.compactMap { group in
                guard manualOnlyGroups.contains(group.id) else { return group }
                return matched.first { $0.id == group.id }
            }
        }
        let releases = preferences.releases
        let ranked: [CoreStreamSourceGroup]
        if prefs.useAddonOrder { ranked = knownDeadLast(groups, in: releases) }
        else {
            @Sendable func baseScore(_ stream: CoreStream) -> Int {
                score(stream, debridCachedHashes: debridCachedHashes,
                      preferredAudioLanguages: audio, preferences: scorePreferences)
            }
            func adjustment(_ stream: CoreStream, _ group: CoreStreamSourceGroup) -> Int {
                releaseSink(stream, in: releases)
                    + pinBonus(stream, addon: group.addon, groupID: group.id, pin: pin)
            }
            // Submit one batch of scores after filtering. Manual ordering and auto-pick stay independent.
            var scores: [Int] = []
            var order: [Int]?
            let count = groups.reduce(0) { $0 + $1.streams.count }
            if (2...4096).contains(count), orderRows != nil || count >= 128 {
                scores = groups.flatMap { group in
                    var values = rowScores(group.streams, score: baseScore)
                    // Release history and pin lookups stay in provider order.
                    for (i, stream) in group.streams.enumerated() {
                        values[i] += adjustment(stream, group)
                    }
                    return values
                }
                order = orderRows?(scores, groups.map { $0.streams.count })
            }
            var offset = 0
            ranked = groups.map { group in
                defer { offset += group.streams.count }
                if let order {
                    let streams = group.streams.indices.map { group.streams[order[offset + $0] - offset] }
                    return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
                }
                var scored: [(stream: CoreStream, score: Int, index: Int)] = []
                for (index, stream) in group.streams.enumerated() {
                    scored.append((stream, scores.isEmpty ? baseScore(stream) + adjustment(stream, group) : scores[offset + index], index))
                }
                scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
                return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: scored.map(\.stream))
            }
        }
        let automatic = manualOnlyGroups.isEmpty ? ranked : ranked.filter { !manualOnlyGroups.contains($0.id) }
        let best: CoreStream?
        if prefs.useAddonOrder {
            if pin != nil, let hit = firstPinned(automatic, pin: pin) { best = hit }
            else {
                best = knownDeadLast(automatic.flatMap(\.streams), in: releases)
                    .first { $0.isPlaybackCandidate && !$0.isYouTubeTrailer }
            }
        } else {
            let eligible = playablePairs(automatic)
            if manualOnlyGroups.isEmpty { observeOrder?(groups, eligible) }
            func penalty(_ stream: CoreStream, _ addon: String) -> Int {
                healthPenalty(addon: addon) { preferences.indexerRefused(stream) || providerPenalty?($0) == true }
            }
            best = eligible.max { lhs, rhs in
                (score(lhs.stream, debridCachedHashes: debridCachedHashes,
                    preferredAudioLanguages: audio, preferences: scorePreferences)
                    + releaseSink(lhs.stream, in: releases)
                    + callerBonuses(lhs.stream, addon: lhs.addon, hint: hint, binge: nil,
                        sticky: sticky, stickyAuthoritative: false)
                    + pinBonus(lhs.stream, addon: lhs.addon, groupID: lhs.groupID, pin: pin)
                    + penalty(lhs.stream, lhs.addon))
                < (score(rhs.stream, debridCachedHashes: debridCachedHashes,
                    preferredAudioLanguages: audio, preferences: scorePreferences)
                    + releaseSink(rhs.stream, in: releases)
                    + callerBonuses(rhs.stream, addon: rhs.addon, hint: hint, binge: nil,
                        sticky: sticky, stickyAuthoritative: false)
                    + pinBonus(rhs.stream, addon: rhs.addon, groupID: rhs.groupID, pin: pin)
                    + penalty(rhs.stream, rhs.addon))
            }?.stream
        }
        // Preserve the old resolutionOptions(groups) behavior: its score() call
        // used an empty cache set even when the main source rank used cache hits.
        // The list and the Quality menu must use the same captured audio, preferences and releases.
        // Add-on order already has its winner before the first per-resolution score is needed.
        return (ranked, best, tiers(ranked), {
            resolutionOptions(ranked, scoring: {
                score($0, debridCachedHashes: [], preferredAudioLanguages: audio, preferences: scorePreferences)
                    + releaseSink($0, in: releases)
            })
        })
    }

    /// The stream's resolution as a comparable tier number (4000 / 2160 / 1080 / 720 / …), the same
    /// scale `resolution(_:)` scores on, exposed so the player's auto-failover can compare how far a
    /// candidate would drop below the best cached option and refuse a >1-tier quality plunge (the
    /// "picked 4K, got 480p" report). Reads only the parsed quality text, so it is add-on-agnostic.
    static func resolutionRank(_ s: CoreStream) -> Int { resolution(qualityText(s)) }

    /// Whether a source plays instantly (debrid-cached / direct), the convenience form of `isCached`
    /// that parses the quality text for the caller. Used by the player's failover to prefer a cached
    /// source over an uncached one when hopping automatically.
    static func isCachedSource(_ s: CoreStream, debridCachedHashes: Set<String> = []) -> Bool {
        isCached(s, qualityText(s), debridCachedHashes: debridCachedHashes)
    }

    /// A raw torrent that would play peer to peer: no add-on link, and not held cached by the viewer's debrid
    /// service (a confirmed-cached hash resolves through debrid at play time). Cached and uncached debrid
    /// links, usenet, media servers and direct HTTP are never peer to peer. The binge source-class rule keys on it.
    static func isPeerToPeer(_ s: CoreStream, debridCachedHashes: Set<String> = []) -> Bool {
        guard s.isTorrent else { return false }
        // A release name claiming "cached" cannot turn a raw hash into a debrid link.
        guard let hash = s.infoHash?.lowercased() else { return true }
        return !debridCachedHashes.contains(hash)
    }

    /// The resolution tier of the best CACHED (instant) playable source across the loaded groups, or 0
    /// when nothing cached is loaded yet. The auto-failover uses this as the ceiling reference so it
    /// never hops down more than one tier below a genuinely-cached higher-quality option that exists.
    static func bestCachedResolution(_ groups: [CoreStreamSourceGroup],
                                     debridCachedHashes: Set<String> = []) -> Int {
        var best = 0
        for group in groups {
            for s in group.streams where s.isPlaybackCandidate && !s.isYouTubeTrailer {
                guard isCached(s, qualityText(s), debridCachedHashes: debridCachedHashes) else { continue }
                best = max(best, resolution(qualityText(s)))
            }
        }
        return best
    }

    /// The coarse resolution TIER for the one-tier-drop cap: adjacent labelled tiers are one step apart
    /// (4K → 1080p → 720p → 480p → lower), so a hop that lands more than one step below the best cached
    /// option is the silent quality plunge we refuse on the auto path. Unknown/low resolutions collapse
    /// into the bottom step, so a bare-tag source is treated as low, not promoted.
    static func resolutionTierStep(_ res: Int) -> Int {
        switch res {
        case 4000...: return 4
        case 2160...: return 4
        case 1440...: return 3
        case 1080...: return 3
        case 720...:  return 2
        case 480...:  return 1
        default:      return 0
        }
    }

    /// Distinct choices for the visible quality picker: the best stream per resolution-and-flavor
    /// combination, labeled the way people actually choose ("4K · Dolby Vision · Remux",
    /// "1080p · BluRay · Atmos"). Best-first, so the top option is what Watch Now would play.
    static func qualityOptions(_ groups: [CoreStreamSourceGroup]) -> [(label: String, stream: CoreStream)] {
        let playable = groups.flatMap { $0.streams }.filter { $0.isPlaybackCandidate && !$0.isYouTubeTrailer }
        var best: [String: (label: String, score: Int, stream: CoreStream)] = [:]
        for s in playable {
            let t = qualityText(s)
            var tags = [qualityLabel(s)]
            if isDolbyVisionDisplay(t) {
                tags.append("Dolby Vision")
            } else if hdrTag(t) != nil {
                tags.append("HDR")
            }
            if let tag = sourceGrade(t)?.displayTag { tags.append(tag) }
            if hasAtmos(t) { tags.append("Atmos") }
            else if t.contains("truehd") { tags.append("TrueHD") }
            else if t.contains("dts-hd") || t.contains("dts hd") { tags.append("DTS-HD") }
            if s.mediaServerSelectionID != nil, let name = s.name { tags.insert(name, at: 0) }
            let label = tags.joined(separator: " · ")
            let sc = score(s)
            let key = s.mediaServerSelectionID != nil ? s.id : label
            if let current = best[key], current.score >= sc { continue }
            best[key] = (label, sc, s)
        }
        return best.values.sorted {
            $0.score == $1.score ? $0.label < $1.label : $0.score > $1.score
        }.map { (label: $0.label, stream: $0.stream) }
    }

    /// The resolution tiers that actually have playable sources, in fixed order, for the first
    /// level of the quality picker. Everything that is not 4K/1080p/720p lands in "Others".
    static func tiers(_ groups: [CoreStreamSourceGroup]) -> [String] {
        let playable = groups.flatMap { $0.streams }.filter { $0.isPlaybackCandidate && !$0.isYouTubeTrailer }
        var present = Set<String>()
        for s in playable { present.insert(tier(of: s)) }
        return ["4K", "1080p", "720p", "Others"].filter { present.contains($0) }
    }

    /// Second level of the quality picker: distinct flavor variants inside one resolution tier
    /// ("Dolby Vision · Remux", "HDR · Atmos", "BluRay"), best variant of each, best-first, capped.
    static func variantOptions(_ groups: [CoreStreamSourceGroup], tier wanted: String)
        -> [(label: String, stream: CoreStream, addon: String, groupID: String)] {
        let playable = playablePairs(groups).filter { tier(of: $0.stream) == wanted }
        let prefs = ScorePreferences(SourcePreferences.reading)
        let audio = canonicalAudioLanguagePreference()
        var best: [String: (label: String, score: Int, stream: CoreStream, addon: String, groupID: String)] = [:]
        for pair in playable {
            let s = pair.stream
            let t = qualityText(s)
            var tags: [String] = []
            if isDolbyVisionDisplay(t) {
                tags.append("Dolby Vision")
            } else if hdrTag(t) != nil {
                tags.append("HDR")
            }
            if let tag = sourceGrade(t)?.displayTag { tags.append(tag) }
            if hasAtmos(t) { tags.append("Atmos") }
            else if t.contains("truehd") { tags.append("TrueHD") }
            else if t.contains("dts-hd") || t.contains("dts hd") { tags.append("DTS-HD") }
            if s.mediaServerSelectionID != nil, let name = s.name { tags.insert(name, at: 0) }
            let label = tags.isEmpty ? "Standard" : tags.joined(separator: " · ")
            let sc = score(s, debridCachedHashes: [], preferredAudioLanguages: audio, preferences: prefs) + releaseSink(s)
            let key = s.mediaServerSelectionID != nil ? s.id : label
            if let current = best[key], current.score >= sc { continue }
            best[key] = (label, sc, s, pair.addon, pair.groupID)
        }
        // Keep the usual cap for generic flavours. A server edition is an
        // explicit choice even if eight other copies have identical tags.
        var genericCount = 0
        return best.values.sorted {
            $0.score == $1.score ? $0.label < $1.label : $0.score > $1.score
        }.compactMap { entry in
            if entry.stream.mediaServerSelectionID == nil {
                guard genericCount < 8 else { return nil }
                genericCount += 1
            }
            let size = sourceDetail(entry.stream).size
            let label = size.map { "\(entry.label)  ·  \($0)" } ?? entry.label
            return (label: label, stream: entry.stream, addon: entry.addon, groupID: entry.groupID)
        }
    }

    private static func tier(of s: CoreStream) -> String {
        switch qualityLabel(s) {
        case "4K": return "4K"
        case "1080p": return "1080p"
        case "720p": return "720p"
        default: return "Others"
        }
    }

    /// Everything a switcher row should say about a source: parsed tags
    /// (resolution, remux/web class, DV/HDR, audio, codec, cached) and the file
    /// size when the add-on includes one.
    /// The flavour tags WITHOUT the resolution label: Remux · HDR · Atmos · HEVC · Cached (+ a junk
    /// class when the source ranks at the bottom). For rows that show the resolution *separately*,
    /// the iOS/Mac source row renders it as a prominent badge, so repeating it in the tag line read
    /// as a doubled "4K · 4K · HDR". The in-player lists, which have no badge, use `sourceDetail`.
    static func flavorTags(_ s: CoreStream) -> [String] {
        rowTags(s).tags
    }

    private static func rowTags(_ s: CoreStream) -> (tags: [String], cacheClaim: Bool) {
        let t = qualityText(s)
        var tags: [String] = []
        // Source / encode
        if let tag = sourceGrade(t)?.displayTag { tags.append(tag) }
        // HDR formats are layered (Dolby Vision often sits over an HDR10 base), so they're additive
        // rather than exclusive, mirrors Stremio's "HDR10 | DV | HDR" line.
        // The DV tag uses the display test, not the router's wide `isDolbyVision`, so a bare profile token
        // ("x264 p5") draws no DV.
        if isDolbyVisionDisplay(t) { tags.append("DV") }
        if let hdr = hdrTag(t) { tags.append(hdr) }
        // Audio format (one, best-first)
        if hasAtmos(t) { tags.append("Atmos") }
        else if t.contains("truehd") || t.contains("true-hd") { tags.append("TrueHD") }
        else if matches(t, #"dts[ .-]?hd[ .-]?ma"#) { tags.append("DTS-HD MA") }
        else if t.contains("dts-hd") || t.contains("dts hd") || t.contains("dtshd") { tags.append("DTS-HD") }
        else if t.contains("dts") { tags.append("DTS") }
        else if t.contains("eac3") || t.contains("e-ac3") || t.contains("ddp") || t.contains("dd+") { tags.append("DD+") }
        // "DD5.1": the channel digits right after DD defeat a word boundary, so DD is bounded by hand.
        else if t.contains("ac3") || matches(t, #"(?<![a-z0-9])dd(?=[ .]?[257]\.[01]|(?![a-z0-9]))"#) { tags.append("DD") }
        // No letter on either side: "AAC2.0" and "HE-AAC" read AAC, a name such as Isaac does not.
        else if matches(t, #"(?<![a-z])aac(?![a-z])"#) { tags.append("AAC") }
        // Channel layout. Bounded so a size ("17.1 GB", "7.1 GB") or "p7.1080p" is not read as channels.
        if matches(t, #"(?<![0-9])7\.1(?![0-9])(?!\s*(gb|gib|mb|mib))"#) { tags.append("7.1") }
        else if matches(t, #"(?<![0-9])5\.1(?![0-9])(?!\s*(gb|gib|mb|mib))"#) { tags.append("5.1") }
        // Video codec
        if boundedMatch(t, #"hevc|[xh]\.?265"#) { tags.append("HEVC") }
        // A whole token, as ranking and Hide AV1 read it: "SVT-AV1" is AV1, the dav1d decoder's name is not.
        else if boundedMatch(t, "av1") { tags.append("AV1") }
        else if boundedMatch(t, #"[xh]\.?264|avc"#) {
            tags.append("H.264")
        }
        // The viewer's own media server plays directly from their server, so it reads Direct, never Cached.
        let marker = s.vortxProvider == nil ? cacheMarker(s, t) : nil
        if s.vortxProvider != nil { tags.append("Direct") }
        else if marker ?? (s.url != nil && s.infoHash == nil) { tags.append("Cached") }
        // Why this source sits at the bottom. `score` sinks a junk name on a media server too, so it shows there.
        if let junk = junkClass(t) { tags.append(junk) }
        return (tags, marker == true)
    }

    /// The parsed file size ("12.4 GB" / "850 MB"), or nil when the add-on didn't advertise one.
    static func sizeText(_ s: CoreStream) -> String? {
        let t = qualityText(s)
        if let m = firstMatch(t, #"(\d+(?:\.\d+)?)\s*(gb|gib)"#) {
            return m.uppercased().replacingOccurrences(of: "GIB", with: "GB")
        } else if let m = firstMatch(t, #"(\d+(?:\.\d+)?)\s*(mb|mib)"#) {
            return m.uppercased().replacingOccurrences(of: "MIB", with: "MB")
        }
        return nil
    }

    /// The parsed tags and size of a source, as the Watch button, the download picker and the source rows read
    /// them. It never carries a release label: a source row adds one (`sourceRowDetail`).
    static func sourceDetail(_ s: CoreStream) -> (tags: String, size: String?) {
        let tags = [qualityLabel(s)] + flavorTags(s)
        return (tags.joined(separator: " · "), sizeText(s))
    }

    /// A source row's detail line: the release this device remembers ("Unavailable", "Opened" or "Playback started") first,
    /// then `sourceDetail`. `showsRelease` false leaves the label out (a row that already says it played).
    static func sourceRowDetail(_ s: CoreStream, showsRelease: Bool = true) -> (tags: String, size: String?) {
        let detail = rowParseCache.existingValue(for: ScoreStreamKey(s)).map { parse in
            (tags: ([parse.quality ?? "Other"] + parse.tags).joined(separator: " · "), size: parse.size)
        } ?? sourceDetail(s)
        guard showsRelease, let label = releaseLabel(s) else { return detail }
        return ("\(label) · \(detail.tags)", detail.size)
    }

    // MARK: - Source row facts (display only; nothing here feeds ranking)

    /// Range tags in the order the row draws them: DV, then at most one of the others.
    private static let rangePillTags = ["DV", "HDR10+", "HDR10", "HDR"]
    /// Audio format tags as `flavorTags` emits them (it already keeps only the best one), with the pill text.
    private static let audioPillText: [String: String] = [
        "Atmos": "ATMOS", "TrueHD": "TRUEHD", "DTS-HD MA": "DTS-HD MA", "DTS-HD": "DTS-HD", "DTS": "DTS",
        "DD+": "DD+", "DD": "DD", "AAC": "AAC",
    ]
    /// `junkClass` values in plain words. The word takes the audio pill's place on the row.
    private static let junkWords: [String: String] = [
        "CAM": "CAM", "TS": "TELESYNC", "TC": "TELECINE", "SCR": "SCREENER", "Workprint": "WORKPRINT",
        "R5": "R5", "Upscaled": "UPSCALED",
    ]
    private static let sourceClassTags: Set<String> = ["Remux", "BluRay", "WEB"]
    private static let codecTags: Set<String> = ["HEVC", "AV1", "H.264"]

    /// What one source row shows besides the add-on's own text: the quality pill (nil when the quality is
    /// unknown), the range and audio pills (or a junk word in the audio pill's place), the quiet facts
    /// (source class, codec, Direct, size, seeders for torrents, advertised audio languages) and whether
    /// the CACHED pill shows. `debridCached` is the coordinator's proof for a raw torrent. A media server
    /// is never shown as cached: it plays directly from the viewer's own server.
    static func rowFacts(_ s: CoreStream, debridCached: Bool = false, checkedSwarms: [String: Int] = [:],
                         now: Date = Date()) -> SourceRowFacts {
        let parse = rowParseCache.value(for: ScoreStreamKey(s)) { parseRow(s) }
        return projectRow(s, parse: parse, debridCached: debridCached, checkedSwarms: checkedSwarms, now: now)
    }

    /// The chooser and player borrow only an already drawn row. Reapply the
    /// current viewer's ordering and cache evidence without matching text again.
    /// Player menus lack a live scoped cache check. Pass nil there so a
    /// previously cached torrent cannot become an apparent swarm on reopen.
    static func displayedRowFacts(_ s: CoreStream, debridCached: Bool?) -> SourceRowFacts? {
        guard let parse = rowParseCache.existingValue(for: ScoreStreamKey(s)) else { return nil }
        return displayFacts(s, parse: parse, debridCached: debridCached)
    }

    /// The custom player can open directly on an unseen source. Project only advertised
    /// facts, just as for a warm menu, without populating the detail list's row memo.
    static func customBadgeFacts(_ s: CoreStream) -> SourceRowFacts {
        displayFacts(s, parse: parseRow(s), debridCached: nil)
    }

    private static func displayFacts(_ s: CoreStream, parse: RowParse, debridCached: Bool?) -> SourceRowFacts {
        var result = projectRow(s, parse: parse, debridCached: debridCached == true)
            .admitted(showSwarm: debridCached != nil)
        // Direct URLs retain their existing instant-play ranking. A new
        // preview or player badge needs an actual cache marker or account hit.
        result.showsCached = s.vortxProvider == nil && (debridCached == true || parse.cacheClaim)
        return result
    }

    private static func projectRow(_ s: CoreStream, parse: RowParse, debridCached: Bool,
                                   checkedSwarms: [String: Int] = [:], now: Date = Date()) -> SourceRowFacts {
        let codes = viewerFirst(parse.languageCodes)
        let languages = codes.isEmpty ? [] : [codes.map { $0.uppercased() }.joined(separator: " ")]
        let cached = s.vortxProvider == nil && (debridCached || parse.tags.contains("Cached"))
        var result = SourceRowFacts(quality: parse.quality, pills: parse.pills, facts: parse.facts + languages,
                                    showsCached: cached, languageCodes: codes, flavorTags: parse.tags, size: parse.size)
        result.reportedSeeders = parse.reportedSeeders
        // A missing cache hit is unknown. Read only this viewer's live direct-search observation,
        // separately from the text memo, and reject copied rows with mixed or resolved transport.
        if !cached, parse.supportsSwarm, s.url == nil, s.externalUrl == nil, s.ytId == nil,
           s.fileIdx == nil, s.vortxProvider == nil, s.nzbUrl == nil, s.nzbUrls == nil,
           s.servers == nil, s.fileMustInclude == nil,
           let sampled = s.waitingObservedAt, sampled <= now, now.timeIntervalSince(sampled) < 120,
           let hash = s.infoHash, hash.utf8.count == 40, hash.contains(where: { $0 != "0" }),
           hash.allSatisfy({ $0.isASCII && $0.isHexDigit }),
           let count = checkedSwarms[hash.lowercased()], count == s.waitingSeeders,
           (1...1_000_000).contains(count), parse.validCount, parse.reportedSeeders == seedersText(count) {
            result.isSwarm = true
            result.seeders = parse.reportedSeeders
        }
        return result
    }

    /// The part of a row's facts that depends on the stream alone. The viewer's languages and the
    /// coordinator's cache proof are applied on every call instead.
    private struct RowParse: Sendable {
        let quality: String?
        let pills: [String]
        /// The facts line without the language codes.
        let facts: [String]
        let tags: [String]
        let size: String?
        let reportedSeeders: String?
        let supportsSwarm: Bool
        let validCount: Bool
        let cacheClaim: Bool
        /// Sorted; `rowFacts` puts the viewer's languages first.
        let languageCodes: [String]
    }

    /// One parse per stream. A row's body runs again on every focus move, scroll and list update, and those
    /// runs only look the parse up. Keyed like the score memo (the text plus the URL, info hash, media server
    /// and torrent flags), which covers everything `parseRow` reads: the cache and Direct tags and the
    /// torrent-only seeder count. Only drawn rows land here, so it is bounded well below the ranking memos.
    private static let rowParseCache = RankingMemo<ScoreStreamKey, RowParse>(capacity: 4_096)

    private static func parseRow(_ s: CoreStream) -> RowParse {
        let (tags, cacheClaim) = rowTags(s)
        let label = qualityLabel(s)
        var pills = rangePillTags.filter(tags.contains).prefix(2).map { $0 }
        if let junk = tags.lazy.compactMap({ junkWords[$0] }).first {
            pills.append(junk)
        } else if let format = tags.lazy.compactMap({ audioPillText[$0] }).first {
            let channels = tags.first { $0 == "7.1" || $0 == "5.1" }
            pills.append(channels.map { "\(format) \($0)" } ?? format)
        }
        var facts = tags.filter { sourceClassTags.contains($0) } + tags.filter { codecTags.contains($0) }
        if s.vortxProvider != nil { facts.append("Direct") }
        let size = sizeText(s)
        if let size { facts.append(size) }
        let text = qualityText(s)
        // The direct account search calls itself "TorBox Search" even for raw torrents.
        let supportsSwarm = s.isTorrent && sourceType(s, text) != .usenet
            && !advertisesCache(text) && !boundedMatch(text, "cached")
        let count = s.isTorrent ? displaySeeders(s) : nil
        let reported = count.map(seedersText)
        if let reported { facts.append(reported) }
        return RowParse(quality: label == "Other" ? nil : label, pills: pills, facts: facts, tags: tags, size: size,
                        reportedSeeders: reported, supportsSwarm: supportsSwarm,
                        validCount: supportsSwarm && (count.map { exactCount($0, in: s) } ?? false),
                        cacheClaim: cacheClaim, languageCodes: audioLanguageCodes(s))
    }

    /// Speak the checked fact once. Keep the full add-on text visible and all other title details audible.
    static func spokenSourceText(_ text: String) -> String {
        let pattern = #"(?i)(?:👤️?[:\h]*|\bseed(?:er)?s?\h*:\h*|\b(?:seeds|seeders)\h+(?=\d+\h*[|,/]?\h*(?:peers?|leech(?:ers|es)?)(?![a-z])))[+-]?\d[\d,.\x{202f}]*(?:e[+-]?\d+|k)?|\b\d[\d,.\x{202f}]*(?:e[+-]?\d+|k)?\h+(?:seeds|seeders?)\b"#
        return regex(pattern)?.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                        withTemplate: " ").trimmingCharacters(in: .whitespacesAndNewlines) ?? text
    }

    /// Ranking can clamp a numeric prefix. A displayed count needs a whole,
    /// positive integer with no contradictory report on the same source.
    private static func exactCount(_ count: Int, in s: CoreStream) -> Bool {
        let peer = #"(?:peers?|leech(?:ers|es)?)(?![a-z])"#
        let label = #"(?:👤[:\h]*|(?<![\p{L}\p{N}])seed(?:er)?s?\h*:\h*|(?<![\p{L}\p{N}])seed(?:s|ers)\h+(?=\d+\h*(?:[|,/]\h*)?\#(peer)))"#
        // Only a field end, another recognised label or a layout separator
        // may follow. An unmatched label invalidates the whole report.
        let value = #"([0-9]{1,7}(?=\h*(?:$|[\r\n|•·\p{So}]|(?:[,/]\h*)?\#(peer))))?"#
        guard (1...1_000_000).contains(count), let marker = regex(label + value) else { return false }
        var found = false
        for field in [s.name, s.description, s.behaviorHints?.filename].compactMap({ $0 }) {
            let text = field.lowercased().replacingOccurrences(of: "\u{FE0F}", with: "")
            for match in marker.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text), Int(text[range]) == count else { return false }
                found = true
            }
        }
        return found
    }

    /// The audio language codes a row shows, read the way the ranker reads audio (`languageScore`): only in
    /// the technical tags after the year or resolution, so a title word ("The English Patient") is not a
    /// language, and without the subtitle tags (VOSTFR, legendado, korsub), which name subtitles, not audio.
    /// Always a subset of `languageCodesAdvertised`, which the language index keeps using.
    private static func audioLanguageCodes(_ s: CoreStream) -> [String] {
        let tags = streamTechnicalTags(s)
        return langTokens.keys.filter { claimsAudioLanguage(tags, $0) }.sorted()
    }

    /// The viewer's own audio languages first, in the viewer's order, then the rest sorted. The viewer's
    /// preference is read only for a row that names languages.
    private static func viewerFirst(_ codes: [String]) -> [String] {
        guard !codes.isEmpty else { return [] }
        var seen = Set<String>()
        let lead = TrackPreferences.current.audioLanguages.compactMap { language -> String? in
            let code = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return codes.contains(code) && seen.insert(code).inserted ? code : nil
        }
        return lead + codes.filter { !seen.contains($0) }.sorted()
    }

    /// Seeder count for the facts line only. It reads `seederCount` first (the colon and emoji forms), then
    /// the plural worded form without a colon ("Seeds 212 Peers 19", "Seeders 640 | Leechers 51"), but only
    /// when a peers or leech token follows, so a title such as "The Bad Seeds 2018" never reads as a count.
    /// Ranking, Sort by Seeders, the hide-dead filter and the source-index upload keep `seederCount`.
    static func displaySeeders(_ s: CoreStream) -> Int? {
        let t = qualityText(s)
        if let count = seederCount(t) { return count }
        guard let re = regex(#"(?<![a-z0-9])seed(?:s|ers)\s+([0-9]{1,7})(?=\s*[|,/]?\s*(?:peers?|leech(?:ers|es)?)(?![a-z]))"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r = Range(m.range(at: 1), in: t), let count = Int(t[r]) else { return nil }
        return min(count, 1_000_000)
    }

    /// "1 seeder", "1,402 seeders". Grouped with commas on every device so every platform prints the same text.
    static func seedersText(_ n: Int) -> String {
        guard n != 1 else { return "1 seeder" }
        let digits = Array(String(n.magnitude))
        var grouped = n < 0 ? "-" : ""
        for (i, digit) in digits.enumerated() {
            if i > 0, (digits.count - i) % 3 == 0 { grouped.append(",") }
            grouped.append(digit)
        }
        return grouped + " seeders"
    }

    // Spoken forms for VoiceOver, so a screen reader says "Dolby Vision" instead of spelling D, V.
    private static let spokenRanges = ["DV": "Dolby Vision", "HDR10+": "HDR10 plus", "HDR10": "HDR10", "HDR": "HDR"]
    private static let spokenAudio: [(pill: String, spoken: String)] = [
        ("DTS-HD MA", "DTS-HD Master Audio"), ("DTS-HD", "DTS-HD"), ("DTS", "DTS"), ("ATMOS", "Dolby Atmos"),
        ("TRUEHD", "Dolby TrueHD"), ("DD+", "Dolby Digital Plus"), ("DD", "Dolby Digital"), ("AAC", "AAC"),
    ]
    private static let spokenJunk = ["CAM": "cam", "TELESYNC": "telesync", "TELECINE": "telecine",
                                     "SCREENER": "screener", "WORKPRINT": "workprint", "R5": "R5", "UPSCALED": "upscaled"]
    private static let spokenLanguageLocale = Locale(identifier: "en_US")

    /// The spoken form of one range, audio or junk pill.
    static func spokenPill(_ pill: String) -> String {
        if let range = spokenRanges[pill] { return range }
        if let junk = spokenJunk[pill] { return junk }
        if let audio = spokenAudio.first(where: { pill == $0.pill || pill.hasPrefix($0.pill + " ") }) {
            return audio.spoken + pill.dropFirst(audio.pill.count)
        }
        return pill
    }

    /// The spoken form of the facts line: sizes in words, Blu-ray, and language names instead of codes.
    static func spokenFacts(_ f: SourceRowFacts) -> String {
        let languagePiece = f.languageCodes.map { $0.uppercased() }.joined(separator: " ")
        return f.facts.map { piece in
            if !f.languageCodes.isEmpty, piece == languagePiece {
                return f.languageCodes.map { spokenLanguageLocale.localizedString(forLanguageCode: $0) ?? $0 }
                    .joined(separator: ", ")
            }
            switch piece {
            case "BluRay": return "Blu-ray"
            case "WEB": return "web"
            default: break
            }
            // `sizeText` keeps the add-on's spacing: "18.4 GB" and "5.1GB" are both sizes.
            for (unit, word) in spokenSizeUnits where piece.hasSuffix(unit) {
                let number = piece.dropLast(unit.count).trimmingCharacters(in: .whitespaces)
                if Double(number) != nil { return number + " " + word }
            }
            return piece
        }.joined(separator: ", ")
    }
    private static let spokenSizeUnits = [("GB", "gigabytes"), ("MB", "megabytes")]

    /// A bare number can label a resolution, but it can also be a file size or a seeder count.
    /// Keep the measurements in the original text for their own filters and scoring.
    private static let resolutionMeasurements: [NSRegularExpression] = {
        let column = #"(?:seed(?:er)?s?|peers?|leech(?:er)?s?)"#
        // Remove sizes first so "2160 seeders 960 MB" cannot report 960 seeders and 4K.
        // Read labelled counts before suffixes so "1080 Seeds 2160" preserves the bare 1080.
        return [
            #"(?<![a-z0-9])[0-9]+(?:\.[0-9]+)?\s*[gm]i?b(?![a-z0-9])"#,
            #"(?:👤\uFE0F?|(?<![a-z0-9])\#(column))\s*(?:[:=]\s*)?[0-9]+(?![a-z0-9])"#,
            #"(?<![a-z0-9])[0-9]+\s*\#(column)(?![a-z0-9])"#
        ].compactMap { regex("(?i)" + $0) }
    }()
    private static let heights = [2160, 1440, 1080, 720, 576, 540, 480]
    // Consume a complete dimension even when its height is unknown. A following
    // x264 or x265 is a codec, so it must not erase a preceding bare height.
    private static let heightPattern = regex(boundedPattern(
        #"(?:[0-9]{3,5}\s*(?:x(?!26[45]\b)|×)\s*)?([0-9]{3,5})[pi]?"#))

    /// Most labels have an explicit scan suffix and ordinary measurements. Only run
    /// the measurement regex when a number could change a resolution decision.
    private static func mayMeasureHeight(_ text: String) -> Bool {
        var digits = 0
        for byte in text.utf8 {
            if (48...57).contains(byte) {
                // Keep at most four digits even for an arbitrarily large count.
                digits = (digits % 1000) * 10 + Int(byte - 48)
            } else if digits != 0 {
                if byte != 112, byte != 105, heights.contains(digits) { return true } // ASCII p or i
                digits = 0
            }
        }
        return heights.contains(digits)
    }

    private static func resolutionText(_ text: String) -> String {
        guard mayMeasureHeight(text) else { return text }
        return resolutionMeasurements.reduce(text) { label, pattern in
            pattern.stringByReplacingMatches(in: label, range: NSRange(label.startIndex..., in: label), withTemplate: " ")
        }
    }

    /// Numeric height drives the same quality tier for interlaced and progressive sources.
    /// It must WIN over the marketing tokens ("UHD", "4K"): a "UHD.BluRay.1080p.Remux" is a
    /// 1080p encode OF a UHD disc, and reading it as 4K both mislabelled the Watch button
    /// and made best() pick that 1080p file over genuine peers.
    private static func explicitResolution(_ t: String) -> Int? {
        let label = resolutionText(t)
        let range = NSRange(label.startIndex..., in: label)
        // Consume the whole dimension so the width in "720 × 576" is never a second height.
        var highest = 0
        heightPattern?.enumerateMatches(in: label, range: range) { match, _, stop in
            guard let match, let digits = Range(match.range(at: 1), in: label),
                  let height = Int(label[digits]), heights.contains(height) else { return }
            highest = max(highest, height)
            if highest == 2160 { stop.pointee = true }
        }
        return highest == 0 ? nil : (highest == 2160 ? 4000 : highest)
    }

    /// A short resolution tag for the Watch-Now button ("4K" / "1080p" / …), or "Other" when the
    /// resolution can't be determined. ("Other", not "Best": an untagged source is unknown quality,
    /// not the best one.) A bare "4k"/"uhd" tag is only trusted when the file size isn't implausibly
    /// small for 4K, so a low-res file that merely carries a 4k tag isn't promoted to the 4K bucket.
    static func qualityLabel(_ s: CoreStream) -> String {
        labelCache.value(for: TextKey(s)) { uncachedQualityLabel(qualityText(s)) }
    }

    private static func uncachedQualityLabel(_ t: String) -> String {
        if let r = explicitResolution(t) {
            // Even an explicit "2160p" token is only badged 4K when the file size isn't implausibly
            // small for 4K, so a 720p file carrying a "2160p" tag isn't shown as 4K.
            if r >= 4000 { return implausibleForResolution(t) ? "Other" : "4K" }
            return "\(r)p"
        }
        if (boundedMatch(t, "4k") || boundedMatch(t, "uhd")), !implausibleForResolution(t) { return "4K" }
        return "Other"
    }

    /// Enriched label for the Watch-Now button, derived from the EXACT stream best() will
    /// play so the button can never promise a quality it doesn't deliver:
    /// "4K · HDR · Remux", "1080p · WEB".
    static func watchLabel(_ s: CoreStream) -> String {
        let t = qualityText(s)
        var tags = [qualityLabel(s)]
        if isDolbyVisionDisplay(t) { tags.append("DV") }
        else if hdrTag(t) != nil { tags.append("HDR") }
        if let tag = sourceGrade(t)?.displayTag { tags.append(tag) }
        if s.mediaServerSelectionID != nil, let name = s.name { tags.append(name) }
        return tags.joined(separator: " · ")
    }

    /// A one-line rationale for WHY the auto-pick chose this source (#16), shown ONCE on the recommended
    /// pick - never per row, so it explains the ranking DECISION instead of duplicating the per-row
    /// attribute tags (`flavorTags`). It surfaces the two decisive factors those tags do not convey as a
    /// reason: that the source is instant (resolved from a debrid cache, so it beats uncached peers of the
    /// same quality), and that it sits at the top of the viewer's own source-type order. Returns nil when
    /// neither applies, so the caption only appears when there is a real reason to show.
    ///
    /// NOTE (bitrate / ping, the rest of #16): a true bitrate weight needs per-stream runtime the add-on
    /// protocol does not carry, and a ping/latency weight needs an async per-source probe; both belong in
    /// the engine (structured stream metadata + async I/O), see [[vortx-engine-needs]] #2 and #4. They are
    /// deliberately NOT faked here.
    static func pickReason(_ s: CoreStream) -> String? {
        let prefs = SourcePreferences.reading
        let t = qualityText(s)
        var why: [String] = []
        if isCached(s, t) { why.append(s.vortxProvider != nil ? "instant from your server" : "instant from cache") }
        if prefs.typeOrder.first == sourceType(s, t) { why.append("your preferred source type") }
        // Smart Source Selection (Lane A): surface WHY the chips nudged this source, using the actual term
        // that matched so the reason is concrete. Prefer applies in both modes; "ranked down" only in "rank".
        if let term = prefs.preferTerms.first(where: { t.contains($0) }) { why.append("preferred: \(term)") }
        // "ranked down" whenever the Avoid demotion actually applied (avoidBehavior == "rank"), derived the
        // SAME way computeScore's -20000 demotion decides it: substring terms in plain mode, the compiled
        // excludeRegex in regex mode. The regex badge is generic (a regex match has no single "term").
        if prefs.avoidBehavior == "rank", !prefs.useAddonOrder {
            if prefs.patternTerms.contains(where: { t.contains($0) }) {
                why.append("ranked down")
            } else if prefs.keywordsAreRegex {
                if let rx = prefs.excludeRegex, prefs.matches(rx, t) { why.append("ranked down") }
            } else if let term = prefs.excludeTerms.first(where: { t.contains($0) }) {
                why.append("ranked down: \(term)")
            }
        }
        guard !why.isEmpty else { return nil }
        return why.joined(separator: " · ")
    }

    /// True when a stream's quality text advertises Dolby Vision. This is the only DV signal available
    /// before playback (a text parse); the engine router uses it to route DV to AVPlayer for true DV
    /// passthrough, which libmpv/MoltenVK cannot do (it only tone-maps DV to SDR). HDR10 is intentionally
    /// NOT included: libmpv's gpu-next renders HDR10 correctly, so only DV needs the AVPlayer path.
    static func isDolbyVision(_ text: String) -> Bool {
        let t = text.lowercased()
        // Widened token set so DV actually FIRES: many DV releases never write "dolby vision"/"dovi" - they
        // only label the profile (DV.P8, Profile 8, 8.1/8.4, DoViHDR, DVHDR, BL+RPU). The \b / \bp guards keep
        // "2160p" from reading as profile 5. A false positive is harmless here: it only routes to AVPlayer
        // (which plays the file regardless) and the AVPlayer -> libmpv fallback backstops any mis-route.
        return matches(t, #"(dolby[ ._-]?vision|dolbyvision|\bdovi\b|dovihdr|\bdv\b|\bdvhdr\b|bl\+?rpu|\bp(?:rofile[ ._-]?)?[578](?:\.[0-9])?\b|\bdv[ ._-]?p?[578]\b)"#)
    }

    /// The Dolby Vision test for what the viewer READS (the DV pill, `flavorTags`, `watchLabel`). It is the
    /// router's test above without the bare profile branch: a profile only counts next to DV ("dv.p8") or
    /// with its FEL / MEL layer ("p7 fel"), so "x264 p5", "| p8" or "s01e05.p7" never draw a DV pill. Routing
    /// and the ranking bonus keep `isDolbyVision`, where a false positive is harmless.
    static func isDolbyVisionDisplay(_ text: String) -> Bool {
        let text = positiveRangeEvidence(text.lowercased())
        return boundedMatch(text, #"dolby[ ._-]?vision|dovi(?:hdr)?|dv(?:hdr)?|bl\+?rpu|dv[ ._-]?p?[578]|p(?:rofile[ ._-]?)?7(?:\.[0-9])?[ ._-]?(?:fel|mel)"#)
    }

    // Remove the denied tag only. An independent HDR claim survives "No.DV",
    // and a positive file tag can still stand on its own. Routing reads the original text.
    private static let negatedRange = regex(boundedPattern(
        #"(?:no|not|non|without)[ ._-]+(?:(?:dv|dovi|dolby[ ._-]?vision)(?:hdr|[ ._-]?p?[578](?:\.[0-9])?(?:[ ._-]?(?:fel|mel))?)?|hdr(?:10(?:\+|plus|p)?)?|hlg)"#))

    private static func positiveRangeEvidence(_ text: String) -> String {
        guard text.contains("no") || text.contains("without"), let negatedRange else { return text }
        return negatedRange.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                      withTemplate: " | ")
    }

    static func hdrTag(_ text: String) -> String? {
        guard text.contains("hdr") else { return nil }
        let text = positiveRangeEvidence(text)
        if boundedMatch(text, #"hdr10(?:\+|plus|p)"#) { return "HDR10+" }
        if boundedMatch(text, "hdr10") { return "HDR10" }
        return boundedMatch(text, "(?:dv|dovi)?hdr") ? "HDR" : nil
    }

    /// How far a copy is from the kind of picture being watched. One team often posts an episode with and without
    /// HDR or Dolby Vision, and a switch between them makes the screen change mode in the middle of a series.
    static func pictureChange(_ text: String, from watched: String?) -> Int {
        guard let watched, !watched.isEmpty else { return 0 }
        func kind(_ value: String) -> (vision: Bool, range: Bool) {
            let value = value.lowercased()
            return (isDolbyVisionDisplay(value), hdrTag(value) != nil || boundedMatch(positiveRangeEvidence(value), "hlg"))
        }
        let before = kind(watched), after = kind(text)
        return (before.vision == after.vision ? 0 : 1) + (before.range == after.range ? 0 : 1)
    }

    private static func advertisedHDR(_ text: String) -> Bool {
        hdrTag(text) != nil || isDolbyVisionDisplay(text)
    }

    static func hasAtmos(_ text: String) -> Bool {
        text.contains("atmos") && boundedMatch(text, #"(?:dolby|truehd|e-?ac3|ddp|dd\+)?atmos(?:[257]\.[01])?"#)
    }

    private static func qualityText(_ s: CoreStream) -> String {
        textCache.value(for: TextKey(s)) { uncachedQualityText(s) }
    }

    private static func uncachedQualityText(_ s: CoreStream) -> String {
        cleanedText([s.name, s.description, s.behaviorHints?.filename])
    }

    /// The given stream fields joined and lower-cased, cleaned the way qualityText reads a whole stream.
    private static func cleanedText(_ fields: [String?]) -> String {
        // Container extensions are stripped from the WHOLE text, not just the filename field:
        // add-ons embed file names in the stream name or description too, and a plain ".ts"
        // (MPEG-TS) must never read as a TeleSync marker to the junk detector. Boundary-checked
        // so only a real dot-extension token disappears.
        // The variation selector comes off first: add-ons emit "⚡️" (U+26A1 U+FE0F), and Swift's
        // grapheme-cluster contains() would never match a bare "⚡" against it.
        // A count or negation in one field cannot consume evidence in another.
        // A wrapped count inside one field remains a count.
        var text = ""
        for case let field? in fields {
            if !text.isEmpty {
                let numeric = field.first(where: { !$0.isWhitespace })?.isNumber == true
                let afterCount = numeric && matches(text, #"(?i)(?:👤\uFE0F?|(?<![a-z0-9])(?:seed(?:er)?s?|peers?|leech(?:er)?s?))\s*(?:[:=]\s*)?$"#)
                let afterNegation = matches(text, #"(?i)(?<![a-z0-9])(?:no|not|non|without)[ ._-]*$"#)
                text += afterCount || afterNegation ? " | " : " "
            }
            text += field
        }
        text = text.lowercased().replacingOccurrences(of: "\u{FE0F}", with: "")
        // Strip add-on TEMPLATE BLOBS first (H6): a failed add-on template can leak a raw expression like
        // "{cannot_apply_modifier_to_null(replace('2160p','4k'))}" into the stream text. Its literal "2160p"/
        // "4k" then POISONS resolution classification (a 720p file mislabelled 4K and auto-picked). Any
        // "{ ... }" run is a template artifact, never real release-name text, so remove every one BEFORE any
        // resolution / quality / source token is parsed. Non-greedy so adjacent blobs are each removed.
        text = stripTemplateBlobs(text)
        if let re = regex(#"\.(ts|m2ts|mkv|mp4|avi|webm|mov)(?![a-z0-9])"#) {
            text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                               withTemplate: "")
        }
        return text
    }

    /// Remove add-on template blobs, any `{ ... }` run, from stream text before it is classified (H6). A
    /// broken add-on template (AIOStreams stream-expressions and similar) can emit a raw, unevaluated
    /// expression such as `{cannot_apply_modifier_to_null(replace('2160p','4k'))}`; left in place its literal
    /// resolution tokens poison `resolution` / `qualityLabel`. Non-greedy per-blob removal, up to a small cap
    /// of blobs so a pathological string can never loop; a single unmatched `{` (no closing brace) is left as
    /// harmless text. Nested braces are rare in these artifacts; the innermost-first non-greedy pass clears
    /// the common single-level case.
    static func stripTemplateBlobs(_ text: String) -> String {
        guard text.contains("{"), let re = regex(#"\{[^{}]*\}"#) else { return text }
        var out = text
        // A blob can itself contain a nested blob; a few passes flattens realistic nesting depth. Bounded so
        // a degenerate input can't spin.
        for _ in 0..<4 {
            guard out.contains("{") else { break }
            let replaced = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                       withTemplate: " ")
            if replaced == out { break }
            out = replaced
        }
        return out
    }

    /// The parsed resolution when the text carries a recognizable token (an explicit "1080p"-style
    /// number, or a bare 4K/UHD marketing tag), nil when the release advertises none. The minimum-
    /// resolution floor needs "unknown" kept apart from "low" (an unlabelled source must never be
    /// dropped as if it were small), which `resolution(_:)`'s scoring sentinel deliberately conflates.
    static func knownResolution(_ t: String) -> Int? {
        if let r = explicitResolution(t) { return r }
        if boundedMatch(t, "4k") || boundedMatch(t, "uhd") { return 4000 }
        return nil
    }

    private static func resolution(_ t: String) -> Int {
        knownResolution(t) ?? 100   // unknown resolution: below any labelled stream, above nothing
    }

    /// Whether this stream plays instantly. Explicit add-on markers override the URL-shape
    /// heuristic: an UNCACHED debrid result is ALSO a plain URL (the resolve link), which the
    /// old shape-only check happily called cached, so Watch Now kept picking sources that then
    /// had to download into the debrid first (the "first pick always fails" reports).
    /// Marker sets verified against the four major add-ons' formatter source.
    /// Order matters: "uncached" contains "cached", so the negative markers test first.
    ///
    /// `debridCachedHashes` is an OPTIONAL set of infoHashes the user's own debrid account confirmed
    /// cached (via `DebridCoordinator.cacheCheck`), lowercased. A raw torrent whose infoHash is in it
    /// gets the SAME instant treatment as a text-marked cached stream. The set defaults to empty, in
    /// which case this is byte-identical to the marker/URL heuristic alone.
    static func isCached(_ s: CoreStream, _ text: String, debridCachedHashes: Set<String> = []) -> Bool {
        // Coordinator-confirmed cache: the user's debrid account holds this exact torrent, so it plays
        // instantly even if the add-on text carries no cache marker. Checked first (a positive override),
        // and a no-op when the set is empty.
        if !debridCachedHashes.isEmpty, let hash = s.infoHash?.lowercased(),
           debridCachedHashes.contains(hash) {
            return true
        }
        return cacheMarker(s, text) ?? (s.url != nil && s.infoHash == nil)
    }

    private static func cacheMarker(_ stream: CoreStream, _ text: String) -> Bool? {
        if deniesInstant(stream, text) { return false }
        return advertisesCache(text) ? true : nil
    }

    static func deniesInstant(_ stream: CoreStream, _ text: String) -> Bool {
        // Preserve a literal negative status before template cleanup. A formatter
        // expression mentioning a possible status is not an actual status.
        if [stream.name, stream.description, stream.behaviorHints?.filename].contains(where: { field in
            guard let field, field.utf8.contains(123) else { return false }
            return matches(field, #"(?i)\{\s*(?:uncached|not[ ._-]+cached)\s*\}"#)
        }) { return true }
        return hasTag(text, "⏳") || hasTag(text, "⬇") || hasTag(text, "🎟") || hasTag(text, "❌")
            || boundedMatch(text, #"(?:un|non)[ ._-]*cached|not[ ._-]+(?:cached|instant|available|ready)|cached[\s:=._()\[\]-]+false"#)
            || (text.utf8.contains(91) && matches(text, #"\[(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\s+download\]"#))
    }

    static func advertisesCache(_ text: String) -> Bool {
        // "[RD+]"-style plus tags, "⚡" bolt, "(Instant RD)" (instant bound to a service code, so the movie
        // title "Instant Family" is not read as cached, T9), a bounded "cached" inside the technical tags
        // (after the year/resolution marker, so a title word does not force it), "🎫" ticket.
        // The "+" plus tag only counts bound to a known service code inside brackets; a bare "+]"
        // substring occurs in ordinary release names and would misclassify them as cached.
        hasTag(text, "⚡") || matches(text, #"\[(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\+\]"#)
            || matches(text, #"instant\s*(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)(?![a-z0-9])"#)
            || boundedMatch(technicalTags(text), "cached") || hasTag(text, "🎫")
    }
}

/// One source row's parsed facts, from `StreamRanking.rowFacts`. Every Apple surface splits the tags the
/// same way, and the shared fixture test/fixtures/source-row-facts-v1.json pins the result on every platform.
struct SourceRowFacts: Equatable, Sendable {
    /// The quality pill, nil when the quality is unknown (no pill).
    let quality: String?
    /// Range pills (at most two), then the junk word or the audio pill.
    let pills: [String]
    /// Source class, codec, Direct, size, seeders (torrents only) and advertised audio language codes.
    var facts: [String]
    /// The CACHED pill: text marker or coordinator proof, never on the viewer's own media server.
    var showsCached: Bool
    /// Advertised audio language codes, the viewer's language first.
    let languageCodes: [String]
    /// Every parsed tag (`StreamRanking.flavorTags`) and the size, so the Compact labels line reuses this parse.
    let flavorTags: [String]
    let size: String?
    var factsLine: String { facts.joined(separator: " · ") }

    fileprivate var reportedSeeders: String?
    var isSwarm = false
    var seeders: String?
    var swarmDescription: String? { isSwarm ? (seeders ?? "Seeder count unavailable") : nil }

    /// Keep the shared raw parse and sort contract intact. Only admitted
    /// evidence may reach a displayed or spoken source row.
    func admitted(showSwarm: Bool = true) -> Self {
        var row = self
        if !showSwarm {
            row.isSwarm = false
            row.seeders = nil
        }
        if let reportedSeeders, row.seeders == nil {
            row.facts.removeAll { $0 == reportedSeeders }
        }
        return row
    }
}

/// Opaque add-on binge groups are compared for equality only, and scoped to their add-on when known.
/// No previous episode URL or provider-specific parsing participates in next-episode selection.
enum ChosenReleaseContinuityPolicy {
    /// After the chosen audio language, the source class: when the watched episode played from a non-P2P source
    /// the caller marks raw P2P torrents `instant: false`, and they follow every non-P2P row, pinned, chosen or
    /// not. Then the pin and the chosen add-on lead. Within the chosen add-on the chosen resolution or better
    /// leads, so one fallback episode can never become the next episode's baseline; outside it the label floor
    /// does not reorder rows, the source-type tier and cache order (the generic rank) decide. Then the exact
    /// release, then the generic rank.
    static func precedes(pinned: Bool, priority: Int, rank: Int, offset: Int, meetsFloor: Bool = true,
                         otherPinned: Bool, otherPriority: Int, otherRank: Int, otherOffset: Int, otherMeetsFloor: Bool = true,
                         languageCompatible: Bool = true, otherLanguageCompatible: Bool = true,
                         instant: Bool = true, otherInstant: Bool = true) -> Bool {
        if languageCompatible != otherLanguageCompatible { return languageCompatible }
        if instant != otherInstant { return instant }
        if pinned != otherPinned { return pinned }
        let chosenAddon = priority >= 2, otherChosenAddon = otherPriority >= 2
        if chosenAddon != otherChosenAddon { return chosenAddon }
        if chosenAddon, meetsFloor != otherMeetsFloor { return meetsFloor }
        if priority != otherPriority { return priority > otherPriority }
        if rank != otherRank { return rank > otherRank }
        return offset < otherOffset
    }

    /// The explicitly chosen release's resolution is a floor: equal or better meets it. No recorded
    /// resolution means no floor.
    static func meetsFloor(resolution: Int, floor: Int?) -> Bool {
        guard let floor, floor > 0 else { return true }
        // A bare 4K label uses the ranking sentinel 4000. It means 2160 lines.
        return (resolution == 4000 ? 2160 : resolution) >= (floor == 4000 ? 2160 : floor)
    }

    /// Automatic next-episode order: the chosen audio language, then the watched add-on and release, then the
    /// watched source class, then the viewer's pin, then the generic rank, then list order. Android
    /// `StreamRanking.rankedCandidates` keeps the same order.
    static func precedesAutomatic(languageCompatible: Bool, instant: Bool, pinned: Bool, watched: Bool,
                                  rank: Int, offset: Int,
                                  otherLanguageCompatible: Bool, otherInstant: Bool, otherPinned: Bool,
                                  otherWatched: Bool, otherRank: Int, otherOffset: Int) -> Bool {
        if languageCompatible != otherLanguageCompatible { return languageCompatible }
        if watched != otherWatched { return watched }
        if instant != otherInstant { return instant }
        if pinned != otherPinned { return pinned }
        if rank != otherRank { return rank > otherRank }
        return offset < otherOffset
    }

    /// Whether a row is the release being watched: the watched add-on's row in the watched opaque release
    /// (scoped to the add-on when known), or, when the add-on publishes no release, the watched add-on's row
    /// carrying the watched quality signature. A provider that just failed holds no release.
    static func isWatchedRelease(addon: String, bingeGroup: String?, signatureMatches: Bool,
                                 watchedAddon: String?, watchedRelease: String?, unhealthy: Bool) -> Bool {
        guard !unhealthy else { return false }
        let hasAddon = watchedAddon?.isEmpty == false
        let addonMatches = hasAddon && addon.caseInsensitiveCompare(watchedAddon ?? "") == .orderedSame
        if let watchedRelease, !watchedRelease.isEmpty {
            return bingeGroup == watchedRelease && (!hasAddon || addonMatches)
        }
        return addonMatches && signatureMatches
    }

    static func priority(addon: String, bingeGroup: String?, preferredAddon: String?,
                         preferredBingeGroup: String?, unhealthy: Bool = false) -> Int {
        guard !unhealthy else { return 0 }
        let hasAddon = preferredAddon?.isEmpty == false
        let addonMatches = hasAddon && addon.caseInsensitiveCompare(preferredAddon ?? "") == .orderedSame
        let groupMatches = preferredBingeGroup?.isEmpty == false && bingeGroup == preferredBingeGroup
        if groupMatches && (!hasAddon || addonMatches) { return 3 }
        if addonMatches { return 2 }
        return 0
    }
}
