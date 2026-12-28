import Foundation

/// Offline downloads: the device-local data model. These types are OS-agnostic and compile on every
/// Apple target, and the UI now lives on every target too (iOS/Mac in SourcesiOS, Apple TV in
/// SourcesTV's DetailView Download button + TVDownloadsView). A download is a
/// physical file on ONE device plus a row in the local JSON index: it is NEVER E2E-synced and NEVER
/// written into a `libraryItem` document. Playback of a downloaded file still flows through the normal
/// engine progress path (via `PlaybackMeta`), so per-profile watch history / Continue Watching keep
/// working exactly as for a streamed source.

// Ordinary copies are shared between adults. A download has no rating or source
// evidence with which to apply the Kids stream filters.
enum DownloadLibraryAccess {
    static func permits(isKids: Bool?, needsPicker: Bool) -> Bool {
        isKids == false && !needsPicker
    }

    enum Detail: Equatable {
        case unavailable, none, inProgress, done(String?)
    }

    static func detail(permitted: Bool, libraryID: String, videoID: String,
                       records: () -> [DownloadRecord]) -> Detail {
        guard permitted else { return .unavailable }
        guard let row = records().first(where: {
            $0.contentId == libraryID && $0.videoId == videoID &&
                $0.state != .failed && $0.remoteURL != "vortx-offline://server"
        }) else { return .none }
        return row.state == .completed ? .done(row.qualityText) : .inProgress
    }
}

/// Lifecycle of one download. `queued` exists for a future concurrency-limited queue (P2); the v1
/// manager starts a task immediately, so a record normally moves queued -> downloading on creation.
enum DownloadState: String, Codable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed
}

/// Rebuilt from the current free space and mounted tasks for each admission.
/// The visible file prefix has already reduced free space. Never add it again.
struct DownloadStorageBudget {
    static let progressWindow: Int64 = 8_000_000
    private var available: Int64

    init(freeBytes: Int64) {
        available = max(0, freeBytes) - 200 * 1024 * 1024
    }

    mutating func reserve(total: Int64, done: Int64) -> Bool {
        let remaining = total > 0 ? max(0, total - max(0, done)) : Self.progressWindow
        guard remaining > 0 else { return true }
        guard remaining <= available else { return false }
        available -= remaining
        return true
    }
}

/// Display only. A resume token or suspended task may allow byte reuse. The server can still refuse.
enum DownloadRetryAction: String {
    case start = "Start", retry = "Retry", resume = "Resume", restart = "Restart"

    static func forTransfer(state: DownloadState, bytesDone: Int64, canResume: Bool,
                            external: Bool, held: Bool, hasTimeCoverage: Bool = false) -> Self? {
        guard !held, state == .paused || state == .failed else { return nil }
        if external { return .restart }
        if canResume { return .resume }
        if bytesDone > 0 || hasTimeCoverage { return .restart }
        return state == .failed ? .retry : .start
    }

    var note: String? {
        switch self {
        case .restart: return String(localized: "Restart downloads the whole file again. Data charges may apply.")
        case .resume: return String(localized: "Resume may download the whole file again.")
        case .start, .retry: return nil
        }
    }
}

/// Exact unfinished local history eligible to open an indexed copy when connectivity is down.
struct DownloadedContinueWatchingTarget: Equatable {
    let libraryID: String
    let type: String
    let videoID: String
    let resumeSeconds: Double

    init?(
        libraryID: String, type: String, cardVideoID: String?,
        resumeSeconds: Double?, progress: Double, isUpNext: Bool
    ) {
        guard !libraryID.isEmpty, !isUpNext,
              let resumeSeconds, resumeSeconds.isFinite, resumeSeconds > 0 else { return nil }
        if EpisodePlaybackIdentity.usesSeriesLifecycle(type: type) {
            guard let cardVideoID, !cardVideoID.isEmpty, cardVideoID != libraryID else { return nil }
            videoID = cardVideoID
        } else {
            let exactMovieID = cardVideoID ?? libraryID
            guard type == "movie", progress.isFinite, progress >= 0, progress < 0.9,
                  !exactMovieID.isEmpty,
                  !EpisodePlaybackIdentity.isEpisodicContext(
                    type: type, season: nil, episode: nil, videoID: exactMovieID
                  ) else { return nil }
            videoID = exactMovieID
        }
        self.libraryID = libraryID
        self.type = type
        self.resumeSeconds = resumeSeconds
    }

    init?(item: CoreCWItem) {
        guard !item.isFinished else { return nil }
        self.init(libraryID: item.id, type: item.type, cardVideoID: item.state.videoId,
                  resumeSeconds: item.resumeSeconds, progress: item.progress, isUpNext: item.isUpNext)
    }
}

/// A single admission result shared by value copies of the original player request.
@MainActor
final class DownloadedContinueWatchingInitialMount {
    private var admission: Bool?

    func admit(confirmedOffline: Bool, exactCopy: Bool) -> Bool {
        if let admission { return admission }
        let accepted = confirmedOffline && exactCopy
        admission = accepted
        return accepted
    }
}

/// A device-local, provider-verified transition between two canonical series episodes.
struct DownloadSeasonBoundary: Codable, Hashable, Sendable {
    let libraryID: String
    let finaleVideoID: String
    let successorVideoID: String
    let season: Int
    let finaleEpisode: Int
    let tmdbSeriesID: Int
    let tmdbFinaleID: Int
    let tmdbSuccessorID: Int

    enum Refresh: Sendable {
        case verified(DownloadSeasonBoundary)
        case contradicted
        case unavailable

        func replacement(for saved: DownloadSeasonBoundary?) -> DownloadSeasonBoundary? {
            switch self {
            case let .verified(boundary): return boundary
            case .contradicted: return nil
            case .unavailable: return saved
            }
        }
    }

    /// Keep independent authenticated facts even when a different endpoint is unavailable.
    struct RefreshObservations {
        let saved: DownloadSeasonBoundary?
        private var contradicted = false

        init(saved: DownloadSeasonBoundary?) { self.saved = saved }

        mutating func observe(seriesID: Int? = nil, finaleEpisode: Int? = nil,
                              finaleID: Int? = nil, successorID: Int? = nil) {
            guard let saved else { return }
            contradicted = contradicted || (seriesID.map { $0 != saved.tmdbSeriesID } ?? false)
                || (finaleEpisode.map { $0 != saved.finaleEpisode } ?? false)
                || (finaleID.map { $0 != saved.tmdbFinaleID } ?? false)
                || (successorID.map { $0 != saved.tmdbSuccessorID } ?? false)
        }

        var incompleteResult: Refresh { contradicted ? .contradicted : .unavailable }
    }

    enum SeriesID: Sendable {
        case imdb(String)
        case tmdb(Int)

        init?(_ libraryID: String) {
            let imdbDigits = libraryID.utf8.dropFirst(2)
            if libraryID.hasPrefix("tt"), (6...10).contains(imdbDigits.count),
               imdbDigits.allSatisfy({ (48...57).contains($0) }) {
                self = .imdb(libraryID)
            } else if libraryID.hasPrefix("tmdb:"), let id = Int(libraryID.dropFirst(5)),
                      id > 0, id <= Int(Int32.max), libraryID == "tmdb:\(id)" {
                self = .tmdb(id)
            } else {
                return nil
            }
        }
    }

    func matches(_ current: PlaybackMeta, successorVideoID: String) -> Bool {
        guard let title = SeriesID(libraryID) else { return false }
        if case let .tmdb(id) = title, id != tmdbSeriesID { return false }
        return libraryID == current.libraryId && finaleVideoID == current.videoId
            && season == current.season && finaleEpisode == current.episode
            && self.successorVideoID == successorVideoID
            && tmdbSeriesID > 0 && tmdbFinaleID > 0 && tmdbSuccessorID > 0
            && tmdbFinaleID != tmdbSuccessorID
    }
}

/// A malformed optional proof must never make an existing download index unreadable.
@propertyWrapper
struct DecodedDownloadSeasonBoundary: Codable, Hashable, Sendable {
    var wrappedValue: DownloadSeasonBoundary?
}

/// The download index uses whole-second ISO dates. This separate numeric instant
/// preserves fractional release times and a malformed value cannot erase the index.
@propertyWrapper
struct DownloadEpisodeRelease: Codable, Hashable, Sendable {
    var wrappedValue: Date?
}

extension KeyedDecodingContainer {
    func decode(_ type: DownloadEpisodeRelease.Type, forKey key: Key) throws -> DownloadEpisodeRelease {
        guard contains(key) else { return .init(wrappedValue: nil) }
        guard let seconds = try? decode(Double.self, forKey: key), seconds.isFinite else {
            return .init(wrappedValue: .distantFuture)
        }
        return .init(wrappedValue: Date(timeIntervalSince1970: seconds))
    }

    func decode(_ type: DecodedDownloadSeasonBoundary.Type, forKey key: Key) throws -> DecodedDownloadSeasonBoundary {
        .init(wrappedValue: try? decodeIfPresent(DownloadSeasonBoundary.self, forKey: key))
    }
}

extension KeyedEncodingContainer {
    mutating func encode(_ value: DownloadEpisodeRelease, forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue?.timeIntervalSince1970, forKey: key)
    }

    mutating func encode(_ value: DecodedDownloadSeasonBoundary, forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue, forKey: key)
    }
}

struct DownloadSeasonSeries: Decodable {
    struct Season: Decodable {
        let id: Int
        let seasonNumber: Int
        let episodeCount: Int
    }

    struct ExternalIDs: Decodable { let imdbId: String? }

    let id: Int
    let seasons: [Season]
    let externalIds: ExternalIDs?

    func matches(_ title: DownloadSeasonBoundary.SeriesID, requestedID: Int) -> Bool {
        guard id == requestedID else { return false }
        switch title {
        case let .tmdb(id): return self.id == id
        case let .imdb(id): return externalIds?.imdbId == id
        }
    }

    func season(_ number: Int) -> Season? {
        let matches = seasons.filter { $0.seasonNumber == number }
        guard matches.count == 1, let match = matches.first, match.id > 0, match.episodeCount > 0,
              seasons.filter({ $0.id == match.id }).count == 1 else { return nil }
        return match
    }
}

struct DownloadSeasonDetails: Decodable {
    struct Episode: Decodable {
        let id: Int
        let showId: Int
        let seasonNumber: Int
        let episodeNumber: Int
    }

    let id: Int
    let seasonNumber: Int
    let episodes: [Episode]

    func completeEpisodes(seriesID: Int, season: DownloadSeasonSeries.Season) -> [Episode]? {
        guard id == season.id, seasonNumber == season.seasonNumber,
              episodes.count == season.episodeCount,
              Set(episodes.map(\.id)).count == episodes.count else { return nil }
        let ordered = episodes.sorted { $0.episodeNumber < $1.episodeNumber }
        guard ordered.enumerated().allSatisfy({ index, episode in
            episode.id > 0 && episode.showId == seriesID && episode.seasonNumber == seasonNumber
                && episode.episodeNumber == index + 1
        }) else { return nil }
        return ordered
    }
}

/// Retain the exact origin, proof, and selected file through deferred playback admission.
struct DownloadSeasonRolloverWitness {
    let originID: UUID
    let originMeta: PlaybackMeta
    let proof: DownloadSeasonBoundary
    let successorID: UUID

    func accepts(_ candidate: DownloadRecord, in records: [DownloadRecord],
                 fileExists: (DownloadRecord) -> Bool) -> Bool {
        guard candidate.id == successorID, candidate.season != originMeta.season,
              let origin = records.first(where: { $0.id == originID }), origin.state == .completed,
              origin.playbackMeta == originMeta, origin.seasonBoundary == proof else { return false }
        let current = DownloadRecord.playableSuccessor(after: originMeta, seasonBoundary: proof,
                                                        in: records, fileExists: fileExists)
        return current?.id == successorID && current?.playbackMeta == candidate.playbackMeta
    }
}

/// One offline download. Identifiable + Codable so it both persists in `index.json` and drives the
/// SwiftUI list directly. All playback-relevant ids (`contentId`/`videoId`/`season`/`episode`) are the
/// SAME values the streaming play path uses, so `playbackMeta` rebuilds a byte-equivalent `PlaybackMeta`
/// and the engine records progress against the right library item.
struct DownloadRecord: Codable, Identifiable, Hashable {
    /// Stable id; also the on-disk filename stem (`<id>.<ext>`), so the file is found without a path
    /// being persisted (paths move between app-container relocations; a relative stem does not).
    let id: UUID

    /// `PlaybackMeta.libraryId`, the movie/series id (the libraryItem `_id`). For a movie this equals
    /// `videoId`; for an episode it is the series id.
    let contentId: String
    /// `PlaybackMeta.videoId`, the movie id, or `imdbId:season:episode` for an episode.
    let videoId: String
    /// The original `PlaybackMeta.type`. The beta lifecycle fence derives behavior without rewriting this
    /// persisted value or migrating the download index.
    let type: String

    let name: String
    let poster: String?
    let season: Int?
    let episode: Int?

    /// The add-on / source label this download came from (`stream.name`), for display.
    let sourceName: String?
    /// Quality signature (StreamRanking.signature) shown on the row + re-recorded on play, so a CW
    /// resume of a downloaded title keeps quality continuity like a streamed one.
    let qualityText: String?

    /// True when this was a torrent-to-disk download (loopback `127.0.0.1:11470/{hash}/{fileIdx}` via
    /// the `.default` foreground session). Debrid/direct/HTTP are false (true `.background` session).
    /// NOTE: a *finished* download always plays from the LOCAL file with `isTorrent: false`; this flag
    /// only records HOW it was fetched.
    let isTorrent: Bool

    /// `behaviorHints.proxyHeaders.request` the source declared, applied to the download request, since
    /// some CDNs 403 without a specific Referer / User-Agent (the player applies the same headers).
    /// Forgotten when the local copy finishes.
    var headers: [String: String]?

    /// The resolved remote URL the download fetched (debrid/direct https, or the loopback torrent URL).
    /// Only unfinished jobs need a transport. Playback uses the local filename or HLS package.
    var remoteURL: String

    var forLocalIndex: Self {
        guard state == .completed else { return self }
        var row = self
        if row.isHLSOffline { row.taskIdentifier = nil }
        row.headers = nil
        switch remoteURL {
        case "vortx-offline://server", "vortx-native-usenet:reselect-required", "vortx-native-peer:reselect-required":
            break
        default:
            row.remoteURL = ""
        }
        return row
    }

    /// The account that queued this download: an unfinished transfer does not outlive that account's
    /// ownership of the device. Nil when no account was signed in (then `queuedSignedOut` is set), and for
    /// an index written before this field (Codable-compatible).
    var ownerAccountID: String? = nil
    var originProfileID: UUID? = nil
    var originViewerStamp: String? = nil

    /// A fresh source may be selected only from the original viewer's own public catalog.
    /// Older transfers have no viewer proof and never gain this shortcut.
    var peerProfileID: UUID? = nil

    /// Set when the download was queued while no account was signed in. Every download queued since owners
    /// are recorded names its account or carries this mark, so a record with neither was written before:
    /// nobody knows who queued it, and an account boundary ends it while it is unfinished.
    var queuedSignedOut: Bool? = nil

    /// Set when a launch with no saved session found an unfinished record with neither an owner nor the
    /// signed-out mark: a build that recorded no owners wrote it, possibly for an account that signed out
    /// there. It runs while nobody is signed in, and no account ever takes it (see `DownloadAccountBoundary`).
    var ownerUnknown: Bool? = nil

    /// Set when an account boundary stopped this transfer because its account signed out. It stays paused,
    /// and nothing starts it, until that account owns the device again, which starts it again; another
    /// account taking the device ends it (see `DownloadAccountBoundary`).
    var heldForOwner: Bool? = nil

    /// On-disk filename (`<id>.<ext>`), relative to the Downloads directory. The full `URL` is rebuilt
    /// from the current container path so a relocated container can't strand the file. Unused for an HLS
    /// offline download (those live in a system-managed `.movpkg`, tracked by `hlsRelativePath` instead).
    let localFilename: String

    /// Mac-only destination selected when this transfer was queued. Older indexes decode this as nil.
    let macDownloadLocationID: UUID?
    /// Identifies the exact file reserved for the current or completed Mac transfer.
    var macDownloadAttemptID: UUID? = nil
    /// A completed byte count is published atomically with the completed state.
    var macDownloadStagedBytes: Int64? = nil
    /// The exact file identity is recorded before the transfer may write media.
    var macDownloadStagedFileID: UInt64? = nil

    /// Logical removal is persisted in the same local index as the record. No file is
    /// renamed or unlinked until a separate permanent removal is confirmed.
    struct DiskRemoval: Codable, Hashable, Sendable {
        struct Identity: Codable, Hashable, Sendable {
            let device: Int32
            let inode: UInt64
            let bytes: Int64
            let modified: Int
            let nanos: Int
            let created: Int
            let birthNanos: Int
        }
        let profile: UUID
        let viewer: String?
        let identity: Identity?
    }
    var diskRemoval: DiskRemoval? = nil

    /// HLS offline downloads (iOS only, via `AVAssetDownloadTask`) land in a system-managed `.movpkg`
    /// bundle whose path we do not choose; we persist its path RELATIVE to the home directory (the
    /// container UUID can change between launches) and rebuild the absolute URL on demand. Non-nil only
    /// for a COMPLETED HLS download; nil for a progressive/torrent file download and for an in-flight HLS
    /// download (which is identified by its `.m3u8` `remoteURL` until it finishes). Its presence is what
    /// routes offline playback through AVPlayer instead of libmpv (libmpv can't open a `.movpkg`).
    var hlsRelativePath: String?
    /// AVFoundation reports time coverage. A missing value also decodes indexes from earlier builds.
    private(set) var hlsProgress: Double?

    var bytesTotal: Int64
    var bytesDone: Int64
    var state: DownloadState
    let addedAt: Date
    /// Human-readable failure reason when `state == .failed`; nil otherwise.
    var errorText: String?

    /// A refusal is returned directly to the requester and never added to the download index.
    var admissionNotice: String? {
        state == .failed && localFilename.isEmpty && remoteURL.isEmpty ? errorText : nil
    }

    /// Honest note that this record is a batch auto-retry (#119): set when a batch-queued episode's first
    /// source failed and the coordinator swapped in the next-best source for it. Surfaces in the row
    /// subtitle so the user sees the episode was retried, not silently swapped. nil for every normal record.
    /// Optional + defaulted, so an index written before this field decodes it as nil (Codable-compatible).
    var retryNote: String?

    /// The live `URLSessionTask.taskIdentifier` of the transfer filling this record, persisted so a
    /// relaunch can map a still-running background task (byte-download OR HLS asset) back to its record
    /// and re-wire pause/cancel to the real task. `taskIdentifier` is stable for the life of a task on a
    /// background session and survives app suspend/relaunch (the OS keeps the task running). Nil for a
    /// record with no live task (queued / paused / completed / failed). This is a RECONNECT HINT only:
    /// reconciliation also falls back to matching `localFilename` (byte) / `id` (HLS) via `taskDescription`,
    /// so a stale or missing identifier never strands a good download.
    var taskIdentifier: Int?

    /// Missing on older indexes. This carries no path, account identifier, provider URL or token.
    @DecodedDownloadSeasonBoundary var seasonBoundary: DownloadSeasonBoundary? = nil
    @DownloadEpisodeRelease var episodeReleaseDate: Date? = nil

    /// A completed HLS offline download (its media is a `.movpkg`, playable only by AVPlayer).
    var isHLSOffline: Bool { hlsRelativePath != nil }

    init(id: UUID = UUID(), contentId: String, videoId: String, type: String, name: String,
         poster: String?, season: Int?, episode: Int?, sourceName: String?, qualityText: String?,
         isTorrent: Bool, headers: [String: String]?, remoteURL: String, localFilename: String,
         hlsRelativePath: String? = nil,
         bytesTotal: Int64 = 0, bytesDone: Int64 = 0, state: DownloadState = .queued,
         addedAt: Date = Date(), errorText: String? = nil, retryNote: String? = nil, taskIdentifier: Int? = nil,
         macDownloadLocationID: UUID? = nil) {
        self.id = id
        self.contentId = contentId
        self.videoId = videoId
        self.type = type
        self.name = name
        self.poster = poster
        self.season = season
        self.episode = episode
        self.sourceName = sourceName
        self.qualityText = qualityText
        self.isTorrent = isTorrent
        self.headers = headers
        self.remoteURL = remoteURL
        self.localFilename = localFilename
        self.macDownloadLocationID = macDownloadLocationID
        self.hlsRelativePath = hlsRelativePath
        self.bytesTotal = bytesTotal
        self.bytesDone = bytesDone
        self.state = state
        self.addedAt = addedAt
        self.errorText = errorText
        self.retryNote = retryNote
        self.taskIdentifier = taskIdentifier
    }

    /// Rebuild the `PlaybackMeta` for play-from-local. Identical to the meta the streaming play path
    /// builds, so the engine + account record progress against the same library item, Continue
    /// Watching / resume keep working offline.
    var playbackMeta: PlaybackMeta {
        PlaybackMeta(libraryId: contentId, videoId: videoId, type: type,
                     name: name, poster: poster, season: season, episode: episode)
    }

    /// Backward-compatible beta lifecycle classification. Computed fields do not alter `index.json`, and
    /// the raw catalog type remains available to API and storage call sites.
    var usesSeriesLifecycle: Bool {
        EpisodePlaybackIdentity.usesSeriesLifecycle(type: type)
    }

    /// Display title, episode-aware (matches the streaming episode title format).
    var displayTitle: String {
        if usesSeriesLifecycle, let s = season, let e = episode {
            return "\(name)  ·  S\(s)E\(e)"
        }
        return name
    }

    /// A show-like record groups under its durable title id, while a movie remains a standalone video.
    var groupingKey: String {
        usesSeriesLifecycle ? "series:\(contentId)" : "movie:\(videoId)"
    }

    /// Season-then-episode ascending. Unknown numbers sort last, then insertion time stabilizes ties.
    static func episodeOrder(_ a: DownloadRecord, _ b: DownloadRecord) -> Bool {
        let seasonA = a.season ?? Int.max, seasonB = b.season ?? Int.max
        if seasonA != seasonB { return seasonA < seasonB }
        let episodeA = a.episode ?? Int.max, episodeB = b.episode ?? Int.max
        if episodeA != episodeB { return episodeA < episodeB }
        return a.addedAt < b.addedAt
    }

    /// Completed progressive transfers record their final length. Legacy rows can have only
    /// a progress estimate. External Mac files have their own staged size and file identity.
    func acceptsProgressivePlaybackSize(_ size: Int) -> Bool {
        size > 0 && (macDownloadLocationID != nil || bytesTotal <= 0 || Int64(size) == bytesTotal)
    }

    static func isManagedProgressiveFilename(_ filename: String, id: UUID) -> Bool {
        let name = filename as NSString
        return !filename.contains("/") && !filename.contains("\\")
            && UUID(uuidString: name.deletingPathExtension) == id
            && !name.pathExtension.isEmpty
            && name.pathExtension.unicodeScalars.allSatisfy {
                (48...57).contains($0.value) || (65...90).contains($0.value) || (97...122).contains($0.value)
            }
    }

    #if os(macOS)
    var macDownloadFilename: String? {
        if let attempt = macDownloadAttemptID { return macDownloadFilename(for: attempt) }
        // The first implementation kept completed files under the record's original filename.
        guard state == .completed, macDownloadStagedBytes != nil, macDownloadStagedFileID != nil else { return nil }
        return macDownloadFilename(for: id)
    }

    func macDownloadFilename(for attempt: UUID) -> String? {
        guard macDownloadLocationID != nil, hlsRelativePath == nil,
              Self.isManagedProgressiveFilename(localFilename, id: id) else { return nil }
        return "\(attempt.uuidString).\((localFilename as NSString).pathExtension)"
    }
    #endif

    static func isSafeHLSPackageRelativePath(_ path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "movpkg"
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Play only the exact durable title and video. Coordinates protect against stale ID reuse.
    func matchesPlayback(_ target: PlaybackMeta) -> Bool {
        contentId == target.libraryId && videoId == target.videoId
            && type == target.type
            && season == target.season && episode == target.episode
    }

    /// A missing local file cannot block another completed copy of the same exact video.
    static func playableCopy(
        of target: PlaybackMeta, in records: [Self], fileExists: (Self) -> Bool
    ) -> Self? {
        records.first { $0.state == .completed && $0.matchesPlayback(target) && fileExists($0) }
    }

    static func offlineContinueWatchingCopy(
        for target: DownloadedContinueWatchingTarget, in records: [Self],
        fileExists: (Self) -> Bool
    ) -> Self? {
        let matches = records.filter {
            $0.state == .completed && $0.contentId == target.libraryID
                && $0.type == target.type && $0.videoId == target.videoID
        }
        if target.type == "movie" {
            return matches.first { $0.season == nil && $0.episode == nil && fileExists($0) }
        }
        guard let first = matches.first,
              let numbers = EpisodePlaybackIdentity.provenEpisodeNumbers(season: first.season, episode: first.episode),
              matches.allSatisfy({ $0.season == first.season && $0.episode == first.episode }) else { return nil }
        // The indexed coordinates must agree when the exact video ID also carries this title's numbers.
        // An opaque video ID still needs its own exact indexed row with valid stored coordinates.
        let prefix = "\(target.libraryID):"
        if target.videoID.hasPrefix(prefix) {
            let suffix = target.videoID.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
            if suffix.count == 2, let season = Int(suffix[0]), let episode = Int(suffix[1]) {
                guard season == numbers.season && episode == numbers.episode else { return nil }
            }
        }
        return matches.first(where: fileExists)
    }

    /// A stored file URL is a hint for one indexed copy. Never open or resolve that path itself.
    static func rememberedPlayableCopy(
        of target: PlaybackMeta, rememberedFile: URL,
        in records: [Self], externalURL: (Self) -> URL? = { _ in nil }, fileExists: (Self) -> Bool
    ) -> Self? {
        guard rememberedFile.isFileURL, [nil, "", "localhost"].contains(rememberedFile.host),
              !target.libraryId.isEmpty, !target.videoId.isEmpty else { return nil }
        let path = rememberedFile.pathComponents
        let matches = records.filter { copy in
            guard copy.state == .completed, copy.matchesPlayback(target) else { return false }
            if copy.macDownloadLocationID != nil {
                return externalURL(copy)?.standardizedFileURL.path == rememberedFile.standardizedFileURL.path
            }
            if let relative = copy.hlsRelativePath {
                guard isSafeHLSPackageRelativePath(relative) else { return false }
                let components = relative.split(separator: "/").map(String.init)
                return path.suffix(components.count).elementsEqual(components)
            }
            return isManagedProgressiveFilename(copy.localFilename, id: copy.id)
                && path.suffix(3).elementsEqual(["Application Support", "Downloads", copy.localFilename])
        }
        guard matches.count == 1, let match = matches.first, fileExists(match) else { return nil }
        return match
    }

    /// Gate the local handoff after its player has admitted a genuine EOF event.
    static func permitsDownloadedAdvance(position: Double?, duration: Double) -> Bool {
        guard let position, position.isFinite, position > 0,
              duration.isFinite, duration > 0 else { return false }
        return position >= duration * 0.9
    }

    /// The index can identify a candidate for verification, but cannot prove the current season ended.
    static func seasonRolloverSuccessorID(after current: PlaybackMeta, in records: [Self]) -> String? {
        guard current.usesSeriesLifecycle, DownloadSeasonBoundary.SeriesID(current.libraryId) != nil,
              let season = current.season, season > 0, season < Int.max,
              let episode = current.episode, episode > 0,
              current.videoId == "\(current.libraryId):\(season):\(episode)" else { return nil }
        let successorID = "\(current.libraryId):\(season + 1):1"
        let series = records.filter { $0.contentId == current.libraryId && $0.usesSeriesLifecycle }
        guard !series.contains(where: { $0.season == season && ($0.episode ?? 0) > episode }),
              !series.contains(where: { $0.season == season && $0.episode == episode && $0.videoId != current.videoId }),
              !series.contains(where: { $0.season == season + 1 && $0.episode == 1 && $0.videoId != successorID }),
              series.contains(where: {
                  $0.videoId == successorID && $0.type == current.type && $0.season == season + 1
                      && $0.episode == 1 && $0.state != .failed
              }) else { return nil }
        return successorID
    }

    /// A newly indexed canonical later episode retires earlier stored finale evidence even offline.
    func contradictsSeasonBoundary(of origin: Self) -> Bool {
        guard origin.seasonBoundary != nil, usesSeriesLifecycle,
              contentId == origin.contentId, type == origin.type,
              let season, season == origin.season, let episode, let earlier = origin.episode,
              episode > earlier else { return false }
        return videoId == "\(contentId):\(season):\(episode)"
    }

    static func playableSuccessor(
        after current: PlaybackMeta, seasonBoundary: DownloadSeasonBoundary? = nil,
        in records: [Self], now: Date = Date(), fileExists: (Self) -> Bool
    ) -> Self? {
        guard current.usesSeriesLifecycle, let season = current.season, season >= 0,
              let episode = current.episode, episode >= 0, episode < Int.max else { return nil }
        let candidates = records.filter {
            $0.state == .completed && $0.usesSeriesLifecycle && $0.contentId == current.libraryId
                && $0.videoId != current.videoId && $0.season == season && $0.episode == episode + 1
                && fileExists($0)
        }
        if !candidates.isEmpty {
            // If two distinct video identities claim the coordinate, don't guess a provider alias.
            guard Set(candidates.map(\.videoId)).count == 1,
                  candidates.allSatisfy({ ($0.episodeReleaseDate ?? .distantPast) <= now }) else { return nil }
            return candidates.first
        }
        guard let seasonBoundary,
              let successorID = seasonRolloverSuccessorID(after: current, in: records),
              seasonBoundary.matches(current, successorVideoID: successorID) else { return nil }
        let premieres = records.filter {
            $0.contentId == current.libraryId && $0.type == current.type && $0.videoId == successorID
                && $0.season == season + 1 && $0.episode == 1 && $0.state == .completed && fileExists($0)
        }
        guard premieres.allSatisfy({ ($0.episodeReleaseDate ?? .distantPast) <= now }) else { return nil }
        return premieres.first
    }

    var isHLSPackage: Bool {
        if isHLSOffline || hlsProgress != nil || localFilename.hasSuffix(".movpkg") { return true }
        // Reconnected legacy tasks can have a generic filename and the old time denominator.
        return !isTorrent && state != .completed && bytesTotal == 10_000
            && URL(string: remoteURL)?.pathExtension.lowercased() == "m3u8"
    }

    mutating func setHLSProgress(_ fraction: Double) {
        hlsProgress = fraction.isFinite ? min(1, max(0, fraction)) : 0
        bytesDone = 0
        bytesTotal = 0
    }

    /// 0...1 download progress; 0 until a total is known (a torrent's total is unknown up front).
    var fractionComplete: Double {
        if isHLSPackage {
            if state == .completed { return 1 }
            if let hlsProgress { return min(1, max(0, hlsProgress)) }
            // Older indexes used 10,000 time units. Read those as coverage only.
            guard bytesTotal == 10_000 else { return 0 }
        }
        guard bytesTotal > 0 else { return 0 }
        return min(1, max(0, Double(bytesDone) / Double(bytesTotal)))
    }
}

/// One snapshot per completed package. File lengths are suitable for the download list.
/// Allocated blocks can differ for sparse or compressed segments, and may be unavailable.
struct DownloadPackageSize: Sendable, Equatable {
    let logicalBytes: Int64
    let allocatedBytes: Int64?

    static func relativePath(for package: URL, home: URL = URL(fileURLWithPath: NSHomeDirectory())) -> String? {
        guard package.isFileURL, home.isFileURL else { return nil }
        let prefix = home.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let path = package.standardizedFileURL.resolvingSymlinksInPath().path
        guard path.hasPrefix(prefix),
              let kind = try? package.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              kind.isDirectory == true, kind.isSymbolicLink == false else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        // Accept the system's spelling of the home directory or its canonical root, but never
        // a link inside it. A late duplicate callback must not delete an installed package by alias.
        guard package.path == path || package.path == home.appendingPathComponent(relative).path,
              DownloadRecord.isSafeHLSPackageRelativePath(relative) else { return nil }
        return relative
    }

    /// Only invoked off the UI thread. A partial enumeration is an unknown measurement.
    static func measure(_ package: URL) -> Self? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                         .fileSizeKey, .fileAllocatedSizeKey]
        guard package.isFileURL, package.pathExtension.lowercased() == "movpkg",
              let root = try? package.resourceValues(forKeys: keys),
              root.isDirectory == true, root.isSymbolicLink == false else { return nil }
        var failed = false
        guard let contents = FileManager.default.enumerator(
            at: package, includingPropertiesForKeys: Array(keys), options: [],
            errorHandler: { _, _ in failed = true; return false }
        ) else { return nil }
        var logical: Int64 = 0
        var allocated: Int64? = 0
        for case let file as URL in contents {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink == false else { return nil }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true, let bytes = values.fileSize, bytes >= 0,
                  logical <= Int64.max - Int64(bytes) else { return nil }
            logical += Int64(bytes)
            if let running = allocated, let blocks = values.fileAllocatedSize, blocks >= 0,
               running <= Int64.max - Int64(blocks) {
                allocated = running + Int64(blocks)
            } else {
                allocated = nil
            }
        }
        return failed ? nil : Self(logicalBytes: logical, allocatedBytes: allocated)
    }
}
