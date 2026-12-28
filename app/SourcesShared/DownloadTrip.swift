import Foundation

/// A trip is a local projection. It has no transport, file path or server authority.
enum DownloadTrip {
    struct Owner: Equatable {
        let profile: UUID
        let account: String?
        let stamp: String
    }

    enum Key: Hashable {
        case movie(String)
        case episode(String, Int, Int)

        /// Only an explicitly typed movie slot may use the two catalogue spellings.
        /// Playback, watch marks and deletion always retain their exact original keys.
        var slot: Self {
            guard case .movie(let id) = self, id.hasPrefix("tmdb:movie:"),
                  let number = Int(id.dropFirst("tmdb:movie:".count)), number > 0,
                  id == "tmdb:movie:\(number)" else { return self }
            return .movie("tmdb:\(number)")
        }

        init?(_ record: DownloadRecord) {
            guard !record.contentId.isEmpty, !record.videoId.isEmpty else { return nil }
            if record.type == "movie", record.season == nil, record.episode == nil,
               !EpisodePlaybackIdentity.isEpisodicContext(type: record.type, season: nil, episode: nil,
                                                           videoID: record.videoId) {
                self = .movie(record.contentId)
            } else if record.type == "series", record.videoId != record.contentId,
                      let season = record.season, let number = record.episode, season >= 0, number >= 0 {
                self = .episode(record.contentId, season, number)
            } else { return nil }
        }
    }

    enum Quality: Int, CaseIterable, Codable {
        case all = 0, hd = 720, fullHD = 1080, ultraHD = 2160
        func accepts(_ resolution: Int) -> Bool { self == .all || resolution >= rawValue }
    }

    enum Budget: Equatable {
        case minutes(Int)
        case megabytes(Int)
    }

    struct Preferences: Codable, Equatable {
        var useTime = true
        var minutes = 180
        var megabytes = 5_000
        var quality = Quality.all
        var keep: [String: Int] = [:]
        var consent: Date?

        var budget: Budget { useTime ? .minutes(minutes) : .megabytes(megabytes) }

        static func restore(_ data: Data?) -> Self? {
            guard let data else { return Self() }
            guard data.count <= 32_768, let value = try? JSONDecoder().decode(Self.self, from: data),
                  (1...10_080).contains(value.minutes), (1...1_000_000).contains(value.megabytes),
                  value.keep.count <= 256, value.keep.allSatisfy({ entry in
                      entry.key.utf8.count == 64 && entry.key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                          && (1...20).contains(entry.value)
                  }), value.consent.map({ $0.timeIntervalSince1970 > 0 && $0 <= Date() }) ?? true
            else { return nil }
            return value
        }
    }

    struct Item: Identifiable {
        let id: UUID
        let key: Key
        let ready: Bool
        let runtime: UInt64?
        let left: UInt64?
        let bytes: Int64?
        let storage: Bool
    }

    /// A missing or private transfer can block a duplicate without disclosing its owner, title,
    /// source or progress. Existing shared completed copies still follow the adult library policy.
    enum Match: Equatable {
        case ready(UUID), pending(UUID), checkDownloads, chooseSource
        var id: UUID? {
            switch self {
            case let .ready(id), let .pending(id): return id
            default: return nil
            }
        }
    }

    /// Construct only from a current, verified saved-from-player receipt. These files carry
    /// their own measured duration and never acquire the authority of an ordinary transfer.
    struct PlayingCopy {
        let record: DownloadRecord
        let durationMS: UInt64

        init?(record: DownloadRecord, bytes: Int64, duration: Double?) {
            guard record.state == .completed, record.remoteURL.isEmpty, record.ownerAccountID == nil,
                  record.originProfileID == nil, record.originViewerStamp == nil, record.peerProfileID == nil,
                  !record.isHLSPackage, !record.isTorrent, bytes > 0, bytes == record.bytesTotal,
                  bytes == record.bytesDone, let duration, duration.isFinite, duration > 0, duration <= 31_536_000
            else { return nil }
            self.record = record
            durationMS = UInt64((duration * 1_000).rounded(.up))
        }
    }

    struct Inventory {
        private(set) var items = [Item]()
        private var status = [Key: Match]()
        private var videos = [Key: String]()
        private var occupied = Set<String>()

        init(records: [DownloadRecord], ready: Set<UUID>, server: Set<UUID>, owner: Owner, time: WatchTimePlan,
             measured: [UUID: UInt64], sizes: [UUID: Int64], space: Set<UUID>,
             fromPlayer: [PlayingCopy] = [], now: Date = Date()) {
            let records = records + fromPlayer.map(\.record)
            let counts = records.reduce(into: [UUID: Int]()) { $0[$1.id, default: 0] += 1 }
            let playing = Dictionary(fromPlayer.map { ($0.record.id, $0.durationMS) }, uniquingKeysWith: { a, _ in a })
            for row in records where row.state != .failed {
                occupied.insert(row.videoId)
                guard let key = Key(row)?.slot else { continue }
                if status[key] == nil { status[key] = .checkDownloads }
                guard counts[row.id] == 1, (row.episodeReleaseDate ?? .distantPast) <= now else { continue }
                let done = row.state == .completed
                let archived = row.remoteURL == "vortx-offline://server"
                if done {
                    guard playing[row.id] != nil || (archived ? server.contains(row.id) :
                        (ready.contains(row.id) && row.visibleInTrip(by: owner))) else { continue }
                    if case .ready = status[key] { continue }
                } else {
                    guard status[key] == .checkDownloads, row.ownedForTrip(by: owner) else { continue }
                }
                let times = archived ? nil : time.times(for: row, measured: playing[row.id] ?? measured[row.id])
                let fileSize = playing[row.id] == nil ? sizes[row.id] : row.bytesTotal
                let size = done ? fileSize : (row.isHLSPackage || row.bytesTotal <= 0 ? nil : row.bytesTotal)
                let item = Item(id: row.id, key: key, ready: done, runtime: times?.runtime, left: times?.left,
                                bytes: size, storage: done || space.contains(row.id))
                status[key] = done ? .ready(row.id) : .pending(row.id)
                videos[key] = row.videoId
                items.append(item)
            }
            let final = status
            items.removeAll { final[$0.key]?.id != $0.id }
        }

        func match(_ key: Key, aliases: [String] = [], video: String? = nil) -> Match {
            if let video, let indexed = videos[key], indexed != video { return .checkDownloads }
            var options = [key]
            if case .movie = key { options += aliases.map(Key.movie) }
            let matches = options.compactMap { status[$0.slot] }
            for option in matches { if case .ready = option { return option } }
            for option in matches { if case .pending = option { return option } }
            if matches.isEmpty, !occupied.contains(video ?? ""), occupied.isDisjoint(with: aliases) {
                return .chooseSource
            }
            return .checkDownloads
        }
    }

    enum Reason { case space, unknown, over, review, excluded }

    struct Plan {
        var items: [Item] = []
        var reason: [UUID: Reason] = [:]
        var chosen: [UUID] = []
        var playable: UInt64 = 0
        var remaining: UInt64 = 0
        var unknownReady = 0
        var left: UInt64 = 0
        var bytes: Int64 = 0
        var unknownTime = 0
        var unknownSize = 0
        var pending = 0
        var minutes: UInt64 { left == 0 ? 0 : (left - 1) / 60_000 + 1 }
    }

    /// Ready copies have priority even if an older, unfinished copy appeared first. Spend exact
    /// milliseconds or decimal bytes, rounding only the final display. Check unknowns per dimension.
    static func plan(_ input: [Item], budget: Budget, reviewed: Set<UUID> = [], excluded: Set<UUID> = []) -> Plan {
        var plan = Plan()
        var seen = Set<Key>()
        var ids = Set<UUID>()
        for item in input.filter(\.ready) + input.filter({ !$0.ready }) {
            guard ids.insert(item.id).inserted, seen.insert(item.key.slot).inserted else { continue }
            plan.items.append(item)
            if item.ready {
                if let runtime = item.runtime, let left = item.left, (1...31_536_000_000).contains(runtime),
                   left > 0, left <= runtime, runtime <= UInt64.max - plan.playable {
                    plan.playable += runtime
                    plan.remaining += left
                } else {
                    plan.unknownReady += 1
                }
            }
            if excluded.contains(item.id) { plan.reason[item.id] = .excluded; continue }
            if !item.ready {
                guard reviewed.contains(item.id) else { plan.reason[item.id] = .review; continue }
                guard item.storage else { plan.reason[item.id] = .space; continue }
            }
            let left = item.left.flatMap { (1...31_536_000_000).contains($0) ? $0 : nil }
            let bytes = item.bytes.flatMap { $0 > 0 ? $0 : nil }
            switch budget {
            case let .minutes(limit):
                guard let left else { plan.reason[item.id] = .unknown; continue }
                guard (1...10_080).contains(limit), left <= UInt64(limit) * 60_000 - plan.left else {
                    plan.reason[item.id] = .over
                    continue
                }
            case let .megabytes(limit):
                guard let bytes else { plan.reason[item.id] = .unknown; continue }
                guard (1...1_000_000).contains(limit), bytes <= Int64(limit) * 1_000_000 - plan.bytes else {
                    plan.reason[item.id] = .over
                    continue
                }
            }
            plan.chosen.append(item.id)
            if !item.ready { plan.pending += 1 }
            if let left { plan.left += left } else { plan.unknownTime += 1 }
            if let bytes, bytes <= Int64.max - plan.bytes { plan.bytes += bytes } else { plan.unknownSize += 1 }
        }
        return plan
    }

    /// The scheduler may probe a transfer of unknown length. It cannot promise that transfer
    /// will fit the trip. Each location must cover all commitments on the same physical volume.
    static func space(free: Int64?, pending: [(total: Int64, done: Int64)]) -> Bool {
        guard let free, free > 0 else { return false }
        var budget = DownloadStorageBudget(freeBytes: free)
        for row in pending {
            guard row.total > 0, row.done >= 0, row.done <= row.total,
                  budget.reserve(total: row.total, done: row.done) else { return false }
        }
        return true
    }

    struct Episode {
        let id: String
        let season: Int?
        let episode: Int?
        let release: Date?
        let allowed: Bool
    }

    /// Always prove uniqueness across the full inventory, before excluding watched or hidden rows.
    static func episodes(_ all: [Episode], watched: Set<String>, omit: Set<String>, keep: Int, now: Date) -> [Episode] {
        var ids = Set<String>(), disputed = Set<String>()
        var slots = Set<Key>(), conflicts = Set<Key>()
        for row in all {
            if !ids.insert(row.id).inserted { disputed.insert(row.id) }
            guard let season = row.season, let number = row.episode else { continue }
            let key = Key.episode("", season, number)
            if !slots.insert(key).inserted { conflicts.insert(key) }
        }
        let ordered = all.filter { row in
            guard row.allowed, !row.id.isEmpty, !disputed.contains(row.id), !omit.contains(row.id),
                  !watched.contains(row.id), let season = row.season, let number = row.episode,
                  season > 0, number > 0, let date = row.release, date <= now else { return false }
            return !conflicts.contains(.episode("", season, number))
        }.sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
        return keep > 0 ? Array(ordered.prefix(min(keep, 20))) : ordered
    }

    /// Exact native watch marks only. In particular, a series badge never finishes an episode.
    struct History {
        private var movies = Set<String>()
        private var episodes = [String: Set<String>]()
        private var resumed = Set<String>()
        private var ambiguous = Set<String>()
        private let log: [String: VortxJSON]

        init?(playback: VortxJSON, library: VortxJSON) {
            guard case .object = library, case .object(let log) = library["watchLog"] ?? .object([:]),
                  case .object(let titles) = playback["watchedTitles"],
                  case .object(let videos) = playback["watchedVideoIdsByTitle"],
                  case .object(let points) = playback["resumeById"],
                  let history = playback["history"]?.array, let current = playback["continueWatching"]?.array else { return nil }
            self.log = log
            for (id, value) in titles {
                guard !id.isEmpty, let count = value.projectedUInt64 else { return nil }
                // Untyped numeric TMDB IDs can also identify a series. A title mark on
                // its own cannot grant permission to delete such a movie.
                if count > 0, !(id.hasPrefix("tmdb:") && Int(id.dropFirst(5)) != nil) { movies.insert(id) }
            }
            var parents = [String: String]()
            for (id, group) in videos {
                guard !id.isEmpty, let entries = group.array else { return nil }
                for entry in entries {
                    guard let video = entry.stringValue, !video.isEmpty else { return nil }
                    if let parent = parents.updateValue(id, forKey: video), parent != id { ambiguous.insert(video) }
                    if video != id { episodes[id, default: []].insert(video) }
                }
            }
            for (id, value) in points where value != .null {
                guard let offset = value["offsetMs"]?.projectedUInt64 else { return nil }
                if offset > 0 { resumed.insert(id) }
            }
            for row in history + current {
                guard let id = row["metaId"]?.stringValue else { return nil }
                let video = row["videoId"]?.stringValue ?? id
                if let parent = parents[video], parent != id { ambiguous.insert(video) }
                if row["type"] == .string("series") { movies.remove(id) }
                if row["type"] == .string("movie"), episodes[id] != nil { ambiguous.insert(id) }
            }
            for row in current where row["watched"] != .bool(true) {
                if let id = row["videoId"]?.stringValue ?? row["metaId"]?.stringValue,
                   (row["offsetMs"]?.projectedUInt64 ?? 0) > 0 { resumed.insert(id) }
            }
            movies.subtract(episodes.keys)
            movies.subtract(resumed)
            movies.subtract(ambiguous)
        }

        func watchedMovie(_ id: String) -> Bool { movies.contains(id) }

        func watchedEpisodes(_ id: String) -> Set<String> {
            guard !ambiguous.contains(id) else { return [] }
            return (episodes[id] ?? []).subtracting(resumed).subtracting(ambiguous)
        }

        func finished(_ row: DownloadRecord) -> Bool {
            guard let key = Key(row) else { return false }
            switch key {
            case .movie(let id):
                return row.videoId == id && watchedMovie(id)
            case .episode(let id, let season, let number):
                return row.videoId == "\(id):\(season):\(number)" && !ambiguous.contains(id)
                    && episodes[id]?.contains(row.videoId) == true && !resumed.contains(row.videoId)
                    && !ambiguous.contains(row.videoId)
            }
        }

        /// A device-wide switch is not consent to delete a different viewer's file. Require a
        /// fresh mark after both opt-in and admission, with no later reset, removal or resume.
        func mayDelete(_ row: DownloadRecord, owner: Owner, consent: Date?, now: Date) -> Bool {
            guard let consent, row.state == .completed, row.ownedForTrip(by: owner), finished(row),
                  let signal = log[row.videoId], let watched = signal["watched_at"]?.projectedUInt64,
                  Double(watched) > max(row.addedAt, consent).timeIntervalSince1970,
                  Double(watched) <= now.timeIntervalSince1970 else { return false }
            for id in [row.contentId, row.videoId] {
                guard let clock = log[id] else { continue }
                guard case .object = clock else { return false }
                for name in ["reset_at", "removed_at", "resume_at"] {
                    guard let value = clock[name], value != .null else { continue }
                    // A completion writes its final playhead at the same instant as its watch mark.
                    guard let time = value.projectedUInt64,
                          time < watched || (name == "resume_at" && id == row.videoId && time == watched)
                    else { return false }
                }
            }
            return true
        }
    }
}

extension DownloadRecord {
    /// Completed ordinary downloads can be shared by adults on this account. Local peers are
    /// private to the originating profile and legacy copies of uncertain ownership stay in Downloads.
    func visibleInTrip(by owner: DownloadTrip.Owner) -> Bool {
        state == .completed && ownerAccountID == owner.account && (queuedSignedOut == true) == (owner.account == nil)
            && ownerUnknown != true && heldForOwner != true && (peerProfileID == nil || peerProfileID == owner.profile)
            && remoteURL != "vortx-offline://server"
    }

    func ownedForTrip(by owner: DownloadTrip.Owner) -> Bool {
        originProfileID == owner.profile && !owner.stamp.isEmpty && originViewerStamp == owner.stamp
            && ownerAccountID == owner.account && (queuedSignedOut == true) == (owner.account == nil)
            && ownerUnknown != true && heldForOwner != true && (peerProfileID == nil || peerProfileID == owner.profile)
            && remoteURL != "vortx-offline://server"
    }
}
