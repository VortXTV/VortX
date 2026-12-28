import Foundation

/// Issue #81: when a user plays a magnet / torrent from "Play a link", try to recognise WHAT it is
/// (clean the torrent name, match it to a real Cinemeta title) and save THAT to the library, so the
/// thing they just watched shows up in their library like any catalog item.
///
/// Hard invariant (see SavedLinksStore + ProfileSync.swift): a raw magnet has no catalog meta id, and
/// injecting a synthetic item into the stremio-core library corrupts account-wide sync for the official
/// Stremio clients. So we ONLY ever add a *resolved* item (a real `tt…` / `tmdb:…` id from Cinemeta). If
/// nothing matches, we add nothing here; the raw link still lives in SavedLinksStore. Per-profile
/// invariant is honoured: the main profile goes through the engine (account library); overlay profiles
/// go to their private ProfileStore overlay and never touch the account library.
@MainActor
enum PlayedLinkLibrary {
    /// Best-effort, fire-and-forget. Resolve `displayName` (a magnet `dn=` / torrent file name) to a
    /// Cinemeta title and save it to the active profile's library. No-op on no confident match.
    static func savePlayedTorrent(displayName raw: String) async {
        let parsed = cleanTitle(raw)
        guard parsed.query.count >= 2, !isPlaceholder(parsed.query) else { return }

        let client = AddonClient.forTitleSearch()
        // Filenames misclassify, so try the guessed type first, then the other.
        let primary = parsed.isSeries ? "series" : "movie"
        let secondary = parsed.isSeries ? "movie" : "series"
        // #81: accept a hit ONLY when its title confidently matches the cleaned torrent name. A fan-sub
        // magnet (e.g. "Kamen Rider [FanSub]") must not adopt an unrelated catalog title just because it
        // was the first search result. No confident match → leave the raw link in SavedLinksStore only.
        var preview = bestMatch(in: (try? await client.search(type: primary, query: parsed.query)) ?? [],
                                query: parsed.query)
        if preview == nil {
            preview = bestMatch(in: (try? await client.search(type: secondary, query: parsed.query)) ?? [],
                                query: parsed.query)
        }
        guard let preview, client.titleSearch?(preview.type, parsed.query) == true else { return }   // unknown title: leave it in SavedLinksStore only

        if ProfileStore.shared.activeUsesEngineHistory {
            // Main profile → account library. Hand the engine the full Cinemeta meta object (the same
            // shape addDetailToLibrary dispatches); a real catalog id, safe for official-client sync.
            if let meta = await rawMeta(type: preview.type, id: preview.id),
               client.titleSearch?(preview.type, parsed.query) == true {
                CoreBridge.shared.addRawMetaToLibrary(meta)
            }
        } else {
            // Overlay profile → private local overlay only.
            ProfileStore.shared.addLibraryEntry(metaId: preview.id, name: preview.name,
                                                type: preview.type, poster: preview.poster)
        }
    }

    /// Fetch Cinemeta's raw `meta` object untyped, so it can be handed straight to the engine without
    /// re-encoding a decoded model (and losing fields the engine's library item expects).
    private static func rawMeta(type: String, id: String) async -> [String: Any]? {
        let safeId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        guard let url = URL(string: "\(AddonClient.cinemeta)/meta/\(type)/\(safeId).json"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = obj["meta"] as? [String: Any] else { return nil }
        return meta
    }

    /// Turn a torrent / magnet display name into a searchable title and a movie-vs-series guess.
    /// The clean title is whatever precedes the earliest "junk" marker (release year, resolution,
    /// source, codec) or season/episode marker. Uses NSRegularExpression (works on every SDK CI runs).
    static func cleanTitle(_ raw: String) -> (query: String, isSeries: Bool) {
        var s = raw
        // Drop a trailing file extension (".mkv", ".mp4", …).
        if let dot = s.lastIndex(of: "."), s.distance(from: dot, to: s.endIndex) <= 5 {
            let ext = s[s.index(after: dot)...]
            if !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }) { s = String(s[..<dot]) }
        }
        // Separators → spaces.
        s = s.components(separatedBy: CharacterSet(charactersIn: "._[](){}+-")).joined(separator: " ")

        let seriesPatterns = ["[sS][0-9]{1,2} ?[eE][0-9]{1,2}", "\\b[0-9]{1,2}x[0-9]{1,2}\\b", "\\b[sS]eason\\b"]
        let junkPatterns = [
            "\\b(19|20)[0-9]{2}\\b",
            "\\b(480p|576p|720p|1080p|1440p|2160p|4k|uhd)\\b",
            "\\b(bluray|blu ?ray|brrip|bdrip|webrip|web ?dl|web|hdrip|dvdrip|hdtv|hdcam|cam|ts)\\b",
            "\\b(x264|x265|h264|h265|hevc|avc|xvid|divx|aac|ac3|dts|ddp?5 1|atmos)\\b",
            "\\b(remux|proper|repack|extended|unrated|imax|multi|dual)\\b",
        ]
        let ns = s as NSString
        var cut = ns.length
        var isSeries = false
        func scan(_ patterns: [String], markSeries: Bool) {
            for p in patterns {
                guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
                      let m = re.firstMatch(in: s, options: [], range: NSRange(location: 0, length: ns.length))
                else { continue }
                if markSeries { isSeries = true }
                if m.range.location < cut { cut = m.range.location }
            }
        }
        scan(seriesPatterns, markSeries: true)
        scan(junkPatterns, markSeries: false)

        let title = ns.substring(to: cut)
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (title, isSeries)
    }

    /// Generic placeholders the magnet resolver hands back when it has no real name.
    private static func isPlaceholder(_ q: String) -> Bool {
        ["torrent", "file", "stream", "video", "magnet link"].contains(q.lowercased())
    }

    /// The result whose title confidently matches the cleaned torrent name, highest score first; nil
    /// when nothing clears the bar. This is the #81 guard: a fan-sub magnet must not adopt an unrelated
    /// catalog title just because it was the first search hit.
    static func bestMatch(in results: [MetaPreview], query: String) -> MetaPreview? {
        let q = normalize(query)
        guard !q.isEmpty else { return nil }
        return results
            .compactMap { p -> (MetaPreview, Double)? in matchScore(q, normalize(p.name)).map { (p, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    /// A confidence score in (0, 1] when `name` is a trustworthy match for the already-normalized query
    /// `q`, else nil. Exact match = 1; otherwise an edit-distance similarity must clear 0.82.
    ///
    /// #81: a bare prefix match is NOT enough on its own. The old rule scored any prefix where the shorter
    /// was >= 70% of the longer as 0.95, which let a franchise root adopt a different entry: "kamen rider"
    /// (11) is a strict prefix of "kamen rider w" (13) at 85%, and of "kamen rider geats" too, so a generic
    /// magnet got mapped to whichever sequel happened to come back first. Now a prefix is only trusted when
    /// the tail it omits is trivial (a year, a colon, an edition word folded to a few chars): the absolute
    /// gap must be tiny (<= 2 chars) AND the shorter must still be the dominant share (>= 88%). Anything
    /// looser falls through to the edit-distance bar, which a real sequel title cannot clear against a bare
    /// root, so an unmatched franchise magnet stays in SavedLinksStore only rather than poisoning the library.
    private static func matchScore(_ q: String, _ name: String) -> Double? {
        guard !q.isEmpty, !name.isEmpty else { return nil }
        if q == name { return 1.0 }
        let shorter = q.count <= name.count ? q : name
        let longer  = q.count <= name.count ? name : q
        if longer.hasPrefix(shorter) {
            // A trivial omitted tail (a year, a colon, an edition word folded to a couple of chars) is a
            // safe subtitle/suffix difference: trust it. Anything larger is a franchise root sitting in
            // front of a distinct sequel ("kamen rider" vs "kamen rider geats") -> reject outright, and do
            // NOT let edit-distance rescue it (1 - 6/17 still clears 0.82 for a short tail), or the magnet
            // would adopt the wrong show.
            if longer.count - shorter.count <= 2, Double(shorter.count) >= 0.88 * Double(longer.count) {
                return 0.95
            }
            return nil
        }
        let sim = similarity(q, name)
        return sim >= 0.82 ? sim : nil
    }

    /// Lowercased, non-alphanumerics folded to single spaces, trimmed, so "Kamen.Rider_Gavv" and
    /// "kamen rider gavv" compare equal.
    private static func normalize(_ s: String) -> String {
        let mapped = String(s.lowercased().map { ($0.isLetter || $0.isNumber) ? $0 : " " })
        return mapped.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// 1 - (Levenshtein distance / longer length), in [0, 1].
    private static func similarity(_ a: String, _ b: String) -> Double {
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 1 }
        return 1.0 - Double(levenshtein(a, b)) / Double(maxLen)
    }

    /// Classic edit distance, two-row variant (cheap on short title strings).
    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }
}
