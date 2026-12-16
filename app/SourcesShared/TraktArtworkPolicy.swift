import Foundation

/// Foundation-only artwork admission and caching policy with no third-party metadata lookup.
///
/// HARD PRIVACY INVARIANT (preserved from the fold's original design): a private Trakt playback row
/// must never drive a new third-party metadata or image request. Artwork may come only from:
/// (a) an HTTPS URL in the Trakt response's documented `images` object (available when the
///     endpoint is requested with `extended=full`; no extra request is made) or
/// (b) artwork already cached locally for the SAME title, joined by exact identity only — never by
///     name, and never across the movie/series divide.
///
/// No CoreBridge, engine, or settings dependency: this file exists so both the fold (writer side)
/// and `TraktPlaybackShadow` (join side) share one set of rules, and so the rules are testable with
/// the system Swift toolchain.
enum TraktArtworkPolicy {
    /// Per-task redirect admission, shared by the private artwork fetch and its Foundation-only tests.
    /// A resource deadline also applies, but must not be the only bound on a same-host redirect loop.
    final class RedirectBudget: @unchecked Sendable {
        static let maximumHops = 3
        private let lock = NSLock()
        private var counts: [Int: Int] = [:]

        func admit(taskID: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let count = counts[taskID, default: 0]
            guard count < Self.maximumHops else { return false }
            counts[taskID] = count + 1
            return true
        }

        func finish(taskID: Int) {
            lock.lock()
            defer { lock.unlock() }
            counts.removeValue(forKey: taskID)
        }
    }

    /// A locally cached row usable for the artwork join (a projection of `CoreCWItem`).
    struct Candidate: Equatable, Sendable {
        let id: String
        /// Engine type vocabulary ("movie" / "series"), used to block cross-type joins.
        let type: String
        let poster: String?
    }

    // MARK: - Source-supplied artwork (no request involved)

    /// Trakt's image payload omits the URL scheme, so accept only a documented first-party Trakt
    /// image URL and normalize it to HTTPS. The host/path gate is intentionally narrow: a private
    /// playback row is allowed to carry art only when Trakt itself supplied an HTTPS CDN URL under
    /// `*.trakt.tv/images/`. This prevents a row from smuggling an arbitrary third-party URL into a
    /// private card or the Top Shelf cache. Explicit non-HTTPS schemes, userinfo, non-default ports,
    /// scheme-relative URLs, relative paths, and bare filenames are rejected. This performs no lookup
    /// or network access.
    static func sourceSuppliedArtwork(_ value: String?) -> String? {
        guard let value,
              !value.isEmpty,
              !value.contains(where: { $0.isWhitespace }) else { return nil }

        let candidate: String
        if value.contains("://") {
            // A supplied scheme is authoritative: only HTTPS is safe to carry forward.
            guard value.lowercased().hasPrefix("https://") else { return nil }
            candidate = value
        } else {
            // Trakt returns scheme-less absolute URLs (for example
            // `walter.trakt.tv/images/poster.webp`). Do not accept `//host`, `/path`, or a
            // bare filename as if they were hosts.
            guard !value.hasPrefix("//"), !value.hasPrefix("/"), value.contains("."), value.contains("/") else {
                return nil
            }
            candidate = "https://" + value
        }

        return validatedFirstPartyArtwork(candidate)
    }

    /// Whether an already-normalized URL is a first-party Trakt CDN image URL.
    ///
    /// This is separate from `sourceSuppliedArtwork(_:)` because callers that receive a joined local
    /// poster must not normalize or otherwise rewrite it. A `true` result means the caller may use
    /// the exact supplied string for a normal cache-backed image load; a `false` result keeps the
    /// caller on the warm-only local-art path.
    static func isFirstPartyArtwork(_ value: String?) -> Bool {
        guard let value, !value.isEmpty, !value.contains(where: { $0.isWhitespace }) else { return false }
        return validatedFirstPartyArtwork(value) != nil
    }

    private static func validatedFirstPartyArtwork(_ value: String) -> String? {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              host.count > ".trakt.tv".count,
              host.hasSuffix(".trakt.tv"),
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              components.fragment == nil,
              components.path.lowercased().hasPrefix("/images/"),
              let url = components.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == host
        else { return nil }
        return value
    }

    /// Extract artwork from the documented Trakt `images` object, if present. Trakt image values
    /// are commonly arrays of scheme-less URLs; they are normalized to HTTPS. Flat ad-hoc fields are
    /// intentionally ignored because they are not part of the current API contract.
    static func artwork(fromRowMedia media: [String: Any]?) -> String? {
        guard let media else { return nil }
        guard let images = media["images"] as? [String: Any] else { return nil }
        for key in ["poster", "banner", "background", "clearart", "logo"] {
            if let hit = sourceSuppliedArtwork(images[key] as? String) { return hit }
            if let list = images[key] as? [Any] {
                for entry in list {
                    if let hit = sourceSuppliedArtwork(entry as? String) { return hit }
                }
            }
        }
        return nil
    }

    // MARK: - Identity alias join

    /// Dedupe alias id forms, preserving first occurrence and never including the primary id.
    static func dedupedAliases(_ aliases: [String]?, primary: String) -> [String] {
        var seen: Set<String> = [primary]
        var out: [String] = []
        for alias in aliases ?? [] where !alias.isEmpty && seen.insert(alias).inserted {
            out.append(alias)
        }
        return out
    }

    /// The type-safe identity join used to reuse locally cached artwork.
    ///
    /// The primary id is tried first, then every alias, but a candidate is usable ONLY when its own
    /// type string matches the seed's. The untyped `tmdb:<n>` form is shared by movies and series,
    /// so without the type check the same TMDB number would cross-match a movie library row onto a
    /// series card (and vice versa); the typed forms carry the type but local rows are often keyed
    /// untyped, which is exactly the gap this join closes. There is no name-only matching, ever.
    struct CandidateIndex {
        private struct Identity: Hashable {
            let id: String
            let type: String
        }
        private var artwork: [Identity: Candidate] = [:]

        init(_ candidates: [Candidate]) {
            for candidate in candidates where candidate.poster?.isEmpty == false {
                let key = Identity(id: candidate.id, type: candidate.type)
                if artwork[key] == nil { artwork[key] = candidate }
            }
        }

        func match(seedID: String, seedAliases: [String], seedType: String) -> Candidate? {
            if let first = artwork[Identity(id: seedID, type: seedType)] { return first }
            for id in seedAliases {
                if let hit = artwork[Identity(id: id, type: seedType)] { return hit }
            }
            return nil
        }
    }
}
