import Foundation

/// Pure, engine-agnostic decisions for the in-player skip-segment editor (the "contribute a skip time"
/// affordance). Kept Foundation-only, exactly like `RemuxResumePolicy`, so a standalone harness can call
/// the REAL functions rather than asserting on source text.
///
/// # Why this exists (the AVPlayer / Dolby-Vision lane)
///
/// The skip editor must be offered on EVERY playback engine (libmpv AND the AVFoundation / Dolby-Vision
/// remux lane): contribution is never gated to one engine. The single property that decides visibility is
/// CONTENT liveness (a live-TV / IPTV feed has no fixed episode timeline to submit a skip against), NOT the
/// player's reported duration or seekability.
///
/// A Dolby-Vision remux presents to AVPlayer as a growing HLS: the item duration can read INDEFINITE and the
/// item can report non-seekable for a while, even though it is a VOD file with a known runtime. Deciding
/// visibility on the player's duration/seekability would therefore WRONGLY hide the editor across the whole
/// AVPlayer/DV lane. Deciding it on content liveness keeps the editor correct on both engines. This type is
/// the one place both chromes ask, so the property is explicit, permanent, and unit-tested.
enum SkipEditPolicy {

    /// IMDb `tt#######` shape. The skip worker keys off `imdb:S:E`, so only an IMDb id has something to
    /// submit against; add-on / Kitsu / tmdb ids are excluded (there is nothing to key on).
    static func isSubmittableContentId(_ contentId: String) -> Bool {
        contentId.range(of: #"^tt[0-9]{7,8}\z"#, options: .regularExpression) != nil
    }

    /// Whether to OFFER the skip editor for the current title.
    ///
    /// - Parameter isLiveContent: the app's CONTENT-liveness flag (the meta type is live-TV / IPTV / events),
    ///   the same flag that drives resume/progress suppression. Deliberately NOT the player's
    ///   duration/seekability: a DV-remux VOD reports indefinite/non-seekable yet must show the editor.
    /// - Parameter contentId: the playing title's library id; must be an IMDb `tt` id to have a submit key.
    static func canEdit(isLiveContent: Bool, contentId: String) -> Bool {
        guard !isLiveContent else { return false }
        return isSubmittableContentId(contentId)
    }

    /// The `duration_ms` to attach to a submission.
    ///
    /// The chrome's `duration` (SOURCE seconds, already mapped through the remux timeline origin by
    /// `RemuxResumePolicy.reportedDuration`) is authoritative when finite and positive. In the INDEFINITE
    /// edge (a remux whose demuxer never yielded a source duration, so the chrome sits at 0), fall back to
    /// the title's SYNTHESIZED runtime, the meta / Cinemeta runtime the chrome already resolves for
    /// provisional trickplay, so the worker can still range-validate the segment. When neither is known,
    /// return `nil` (the worker accepts a null duration and bounds the span itself).
    static func submissionDurationMs(playerDurationSeconds: Double,
                                     fallbackRuntimeSeconds: Double?) -> Int? {
        if playerDurationSeconds.isFinite, playerDurationSeconds > 0 {
            return milliseconds(playerDurationSeconds)
        }
        if let runtime = fallbackRuntimeSeconds, runtime.isFinite, runtime > 0 {
            return milliseconds(runtime)
        }
        return nil
    }

    private static func milliseconds(_ seconds: Double) -> Int? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return Int32(exactly: (seconds * 1000).rounded()).map(Int.init)
    }

    /// Only the player's own catalogue can disambiguate an add-on's ordinary opaque episode ID.
    struct CatalogueEpisode: Sendable, Equatable {
        let seriesId: String
        let videoId: String
        let season: Int
        let episode: Int

        init?<Row>(seriesId: String?, videoId: String, rows: [Row],
                   refreshed: (id: String, type: String, rows: [Row])? = nil,
                   identity: (Row) -> (id: String, season: Int?, episode: Int?)) {
            guard let seriesId, isSubmittableContentId(seriesId), !videoId.contains(":"),
                  !videoId.lowercased().hasPrefix("tt"),
                  !videoId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            // A canonical alias can supply navigation but cannot authorise edits for the launch title.
            if let refreshed, refreshed.id != seriesId || refreshed.type.lowercased() != "series" { return nil }
            var match: (Int, Int)?
            for row in refreshed?.rows ?? rows {
                let item = identity(row)
                guard item.id == videoId else { continue }
                guard match == nil, let season = item.season, season > 0, let episode = item.episode else { return nil }
                match = (season, episode)
            }
            guard let match else { return nil }
            self.seriesId = seriesId
            self.videoId = videoId
            self.season = match.0
            self.episode = match.1
        }
    }

    /// Keep media type separate from the optional coordinates. An unidentified episode is never a film.
    struct Submission: Sendable, Equatable {
        let mediaType: String
        let imdbId: String
        let videoId: String
        let saved: Bool
        let declaredSeason: Int?
        let episode: Int?
        let kind: String
        let startSeconds: Double
        let endSeconds: Double
        let durationMs: Int?
        var catalogueEpisode: CatalogueEpisode? = nil

        /// Refresh the evidence before each send without changing the frozen draft or its timing.
        func retainsCatalogueEpisode(_ current: @autoclosure () -> Self) -> Bool {
            guard let catalogueEpisode else { return true }
            return current().catalogueEpisode == catalogueEpisode
        }

        // A missing season may represent a special, but only the mounted episode can prove it.
        var season: Int? {
            if declaredSeason == nil, mediaType.lowercased() == "series", let episode,
               videoId == "\(imdbId):0:\(episode)" { return 0 }
            return declaredSeason
        }

        var startMs: Int? { milliseconds(startSeconds) }
        var endMs: Int? { milliseconds(endSeconds) }

        var issue: String? {
            guard isSubmittableContentId(imdbId), ["intro", "recap", "outro", "preview"].contains(kind) else {
                return "Unavailable for this title."
            }
            switch mediaType.lowercased() {
            case "movie" where season == nil && episode == nil && videoId == imdbId:
                if kind == "recap" { return "Recaps require an episode." }
            case "series":
                guard let season, (0...1000).contains(season), let episode, (1...100000).contains(episode)
                else { return "Check the season and episode." }
                let opaque = !saved && catalogueEpisode?.seriesId == imdbId && catalogueEpisode?.videoId == videoId &&
                    catalogueEpisode?.season == season && catalogueEpisode?.episode == episode
                guard opaque || videoId == "\(imdbId):\(season):\(episode)" else {
                    return "Check the title and episode."
                }
            default: return "Check the title and episode."
            }
            guard let startMs, let endMs, endMs > startMs else { return "Check the start and end times." }
            if let durationMs, endMs > durationMs || durationMs > Int32.max { return "Check the stream duration." }
            return nil
        }

        /// A recap or a changed start must never move this episode’s recorded end.
        func suggestedIntroEnd(timestampMs: Int?) -> Double? {
            guard kind == "intro", issue == nil, let startMs, let endMs, let durationMs,
                  let timestampMs, timestampMs > startMs, timestampMs <= durationMs,
                  (5_000...300_000).contains(timestampMs - startMs), abs(timestampMs - endMs) > 3_000
            else { return nil }
            return Double(timestampMs) / 1_000
        }

        /// Compatible mirrors have per-kind limits. They must not narrow the primary worker's contract.
        var compatible: Bool {
            guard issue == nil, let startMs, let endMs else { return false }
            let maximum = kind == "intro" || kind == "recap" ? 300_000 : 900_000
            return (5000...maximum).contains(endMs - startMs)
        }
    }

    /// A values-free, typed diagnostic line for the editor-visibility decision. Carries only booleans plus
    /// the engine tag, never a content id or a time, so it is safe for the always-on diagnostics sink.
    static func visibilityDiagnostic(canEdit: Bool, isLiveContent: Bool,
                                     hasSubmittableId: Bool, engine: String) -> String {
        "editor visibility: canEdit=\(canEdit) liveContent=\(isLiveContent) hasTT=\(hasSubmittableId) engine=\(engine)"
    }
}
