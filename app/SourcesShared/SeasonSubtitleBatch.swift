import Darwin
import Foundation

/// Review is memory-only. No file name, picker URL or unconverted input is part of a saved binding.
struct SeasonSubtitleBatch: Sendable {
    static let maxFiles = 64
    static let maxBytes = 32 * 1024 * 1024
    enum Failure: Error { case limit, invalid, changed }

    static func shouldRestore(language: String, preferences: TrackPreferences, audio: [MPVTrack],
                              subtitles: [MPVTrack], viewerPicked: Bool, seriesChoice: Bool) -> Bool {
        guard !viewerPicked, !seriesChoice, language != "und",
              preferences.subtitleLanguages.contains(where: { TrackSelector.matches(language, $0) }) else { return false }
        return TrackSelector.wantsExternalSubtitle(audio: audio, subtitles: subtitles, preferences: preferences)
    }

    struct Episode: Hashable, Sendable, Identifiable {
        let id: String
        let season: Int
        let number: Int

        init?(id: String, season: Int?, number: Int?) {
            guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, id.utf8.count <= 1024,
                  let season, season >= 0, let number, number >= 0 else { return nil }
            self.id = id
            self.season = season
            self.number = number
        }

        /// Some catalogues issue opaque video IDs. Where the ID itself encodes a full
        /// canonical pair, never let contradictory metadata silently retarget that ID.
        func consistent(with series: String) -> Bool {
            guard id != series else { return false }
            guard id.hasPrefix(series + ":") else {
                return id.range(of: #":[0-9]+:[0-9]+$"#, options: .regularExpression) == nil
            }
            let parts = id.dropFirst(series.count + 1).split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let s = Int(parts[0]), let e = Int(parts[1]) else { return true }
            return s == season && e == number
        }
    }

    struct Season: Equatable, Sendable {
        let series: String
        let current: Episode
        let episodes: [Episode]

        typealias Row = (id: String, season: Int?, number: Int?, allowed: Bool)

        init?(series: String, current: Episode, episodes: [Episode]) {
            self.init(series: series, current: current, launch: episodes.map { ($0.id, $0.season, $0.number, true) },
                      refreshed: nil, saved: false)
        }

        /// An identical row in a refresh confirms the original. Keep all other witnesses,
        /// including refused or incomplete rows, until after checking both IDs and coordinates.
        init?(series: String, current: Episode, launch: [Row], refreshed: [Row]?, saved: Bool) {
            guard !series.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, series.utf8.count <= 1024 else { return nil }
            var rows = launch
            if let refreshed {
                var seen = Dictionary(grouping: launch, by: \.id)
                for row in refreshed {
                    if let previous = seen.removeValue(forKey: row.id), previous.count == 1,
                       let original = previous.first, original.id.utf8.elementsEqual(row.id.utf8),
                       original.season == row.season, original.number == row.number, original.allowed == row.allowed { continue }
                    rows.append(row)
                }
            }
            if rows.isEmpty && saved { rows = [(current.id, current.season, current.number, true)] }
            let byID = Dictionary(grouping: rows, by: \.id)
            let byNumber = Dictionary(grouping: rows.filter { $0.season == current.season }, by: \.number)
            let verified = byNumber.values.compactMap { group -> Episode? in
                guard group.count == 1, let row = group.first, row.allowed, byID[row.id]?.count == 1,
                      let episode = Episode(id: row.id, season: row.season, number: row.number),
                      episode.consistent(with: series) else { return nil }
                return episode
            }
            guard verified.count <= 512, verified.contains(where: {
                $0.number == current.number && $0.id.utf8.elementsEqual(current.id.utf8)
            }) else { return nil }
            self.series = series
            self.current = current
            self.episodes = verified.sorted { $0.number < $1.number }
        }

        /// Only one explicit season/episode token is evidence. Never infer an episode from a
        /// sort position, a bare number, a date, a range or a second conflicting token.
        func match(_ name: String) -> Episode? {
            guard name.utf8.count <= 1024, !name.contains("/"), !name.contains("\\"),
                  ViewerSubtitleFile.takesDrop(named: name) else { return nil }
            let stem = (name as NSString).deletingPathExtension.lowercased()
            let fullRange = NSRange(stem.startIndex..., in: stem)
            guard let marker = try? NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}])(?:tt[0-9]{5,12}|(?:tmdb|tvdb|kitsu|anidb|anilist|imdb|mal)[ .:_-]+(?:(?:series|tv|movie|show)[ .:_-]+)?(?:tt)?[0-9]{1,12})(?![\p{L}\p{N}])"#)
            else { return nil }
            let seriesKey = series.lowercased().filter { $0.isLetter || $0.isNumber }
            for hit in marker.matches(in: stem, range: fullRange) {
                guard let token = Range(hit.range, in: stem),
                      stem[token].filter({ $0.isLetter || $0.isNumber }) == seriesKey else { return nil }
            }
            // An exact catalogue ID is stronger than an inferred S/E. Refuse an additional
            // coordinate anywhere in the same name, even if one of them appears to agree.
            let prefix = NSRegularExpression.escapedPattern(for: series.lowercased())
            let regex = try? NSRegularExpression(pattern:
                #"(?<![\p{L}\p{N}])(?:s([0-9]{1,3})[ ._-]?e|([0-9]{1,3})x|\#(prefix):([0-9]{1,3}):)([0-9]{1,4})(?![\p{L}\p{N}])"#)
            guard let hits = regex?.matches(in: stem, range: fullRange),
                  hits.count == 1, let hit = hits.first, let whole = Range(hit.range, in: stem),
                  let s = (1...3).compactMap({ Range(hit.range(at: $0), in: stem) }).first,
                  let e = Range(hit.range(at: 4), in: stem), Int(stem[s]) == current.season,
                  let number = Int(stem[e]), let episode = episodes.first(where: { $0.number == number }) else { return nil }
            if hit.range(at: 3).location != NSNotFound, stem[whole] != episode.id.lowercased() { return nil }
            let remainder = String(stem[whole.upperBound...])
            guard remainder.range(of: #"^[^\p{L}\p{N}]*(?:(?:to|and|through|thru)[^\p{L}\p{N}]*)?(?:e(?:p(?:isode)?)?[^\p{L}\p{N}]*)?[0-9]+(?![0-9p])"#,
                                  options: .regularExpression) == nil,
                  stem.replacingCharacters(in: whole, with: " ").range(
                    of: #"(?<![\p{L}\p{N}])(?:s[0-9]+|e[0-9]+|[0-9]+x[0-9]+)"#,
                    options: .regularExpression) == nil else { return nil }
            return episode
        }
    }

    struct Store: Sendable {
        let root: URL
        let namespace: String
        let profile: UUID
        let roster: String
        let viewer: String
        let series: String

        func slot(_ episode: Episode) -> DownloadSubtitleFile {
            DownloadSubtitleFile(root: root, namespace: namespace, profile: profile, roster: roster, viewer: viewer,
                                 series: series, video: episode.id, season: episode.season, episode: episode.number)
        }

        func revisions(_ episodes: [Episode]) -> [Episode: UInt64] {
            var result: [Episode: UInt64] = [:]
            for episode in episodes { result[episode] = slot(episode).revision }
            return result
        }
    }

    struct Item: Identifiable, Sendable {
        let id = UUID()
        let title: String
        let srt: Data
        var episode: Episode?
    }

    let season: Season
    var items: [Item] = []
    private(set) var refused = 0
    private var consumed = 0

    init(season: Season) { self.season = season }

    var assigned: [Episode] { items.compactMap(\.episode) }
    var canSave: Bool {
        let selected = assigned
        return !selected.isEmpty && Set(selected).count == selected.count
            && Set(selected).isSubset(of: Set(season.episodes))
    }

    /// The TV transfer already bounded and converted this file. Its phone deliberately sent no name.
    mutating func append(title: String, srt: Data, episode: Episode?) throws {
        guard items.count < Self.maxFiles, !srt.isEmpty, srt.count <= SubtitleTimingContract.VIEWER_FILE_MAX_BYTES,
              srt.count <= Self.maxBytes - consumed else { throw Failure.limit }
        consumed += srt.count
        items.append(Item(title: title, srt: srt, episode: episode))
    }

    static func read(_ urls: [URL], season: Season, permits: @Sendable () -> Bool) throws -> Self {
        guard urls.count <= maxFiles else { throw Failure.limit }
        var batch = Self(season: season)
        var remaining = maxBytes
        for url in urls {
            guard !Task.isCancelled, permits() else { throw CancellationError() }
            let name = url.lastPathComponent
            guard url.isFileURL, [nil, "", "localhost"].contains(url.host), ViewerSubtitleFile.takesDrop(named: name),
                  !name.contains("\\"), let data = localBytes(url) else {
                batch.refused += 1
                continue
            }
            guard data.count <= remaining else { throw Failure.limit }
            remaining -= data.count
            guard case .success(let file) = ViewerSubtitleFile.load(data, fileName: name) else {
                batch.refused += 1
                continue
            }
            try batch.append(title: file.title, srt: file.source.data, episode: season.match(name))
        }
        return batch
    }

    static func admitsVolume(local: Bool?, ubiquitous: Bool?) -> Bool {
        local == true && ubiquitous != true
    }

    private static func localBytes(_ url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
                                                            .volumeIsLocalKey, .isUbiquitousItemKey]),
              admitsVolume(local: values.volumeIsLocal, ubiquitous: values.isUbiquitousItem),
              values.isSymbolicLink == false, values.isRegularFile == true,
              let size = values.fileSize, size <= SubtitleTimingContract.VIEWER_FILE_MAX_BYTES else { return nil }
        // The selected path could change after inspection. Recheck the open descriptor and
        // never follow a replacement link or block the worker on a pipe.
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size,
              let bytes = try? handle.read(upToCount: size + 1), bytes.count == size else { return nil }
        return bytes
    }

    struct Pending: Sendable {
        fileprivate var writes: [(slot: DownloadSubtitleFile, draft: DownloadSubtitleFile.Draft, original: UInt64?)] = []
        func discard() { for write in writes { write.draft.discard() } }

        @MainActor func commit(isCurrent: () -> Bool) throws {
            guard isCurrent(), writes.allSatisfy({ $0.slot.revision == $0.original }) else { throw Failure.changed }
            for write in writes {
                try write.slot.commit(write.draft, replacing: write.original, isCurrent: isCurrent)
            }
        }
    }

    /// Stage every approved copy off the main thread before the first replace. An intervening
    /// change, including replacing an empty slot, invalidates the whole review at admission.
    func stage(in store: Store, language: String, replacing revisions: [Episode: UInt64],
               permits: @Sendable () -> Bool) throws -> Pending {
        guard canSave, store.series == season.series else { throw Failure.invalid }
        var pending = Pending()
        do {
            for item in items {
                guard !Task.isCancelled, permits() else { throw CancellationError() }
                guard let episode = item.episode else { continue }
                let slot = store.slot(episode)
                let draft = try slot.stage(bytes: item.srt, language: language)
                pending.writes.append((slot, draft, revisions[episode]))
            }
            return pending
        } catch {
            pending.discard()
            throw error
        }
    }
}
