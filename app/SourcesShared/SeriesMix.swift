import Foundation

/// Local rotation only. Episode titles, posters, watched history and playback URLs stay with their owners.
struct SeriesMix: Codable, Identifiable, Equatable, Sendable {
    static let capacity = 20
    static let episodeLimit = 20_000
    let id: UUID
    var name: String
    var shows: [Show] = []
    private var lastShowID: String?

    init(name: String) {
        id = UUID()
        self.name = name
    }

    enum Mode: String, Codable, CaseIterable {
        case inOrder, shuffle, unwatched
    }

    struct Position: Codable, Comparable, Hashable {
        let season: Int
        let episode: Int

        init?(_ video: CoreVideo) {
            guard let season = video.season, let episode = video.episode else { return nil }
            self.season = season
            self.episode = episode
            guard isValid else { return nil }
        }

        var isValid: Bool { (1...100_000).contains(season) && (1...100_000).contains(episode) }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.season, lhs.episode) < (rhs.season, rhs.episode)
        }
    }

    struct Show: Codable, Identifiable, Equatable {
        let id: String
        var mode: Mode = .inOrder
        var last: Position?

        /// Use the same catalogue, provider and episode identity checks as the ordinary source page.
        /// Opaque IDs are legal. Contradictory title heads or episode numbers are not.
        private func matches(_ video: CoreVideo, defaultVideoID: String? = nil) -> Bool {
            guard SeriesMix.validID(video.id), video.id != id else { return false }
            let roles = SourceIndexIdentity.Roles(catalogID: id, defaultVideoID: defaultVideoID,
                                                   currentVideoID: video.id, kind: .series)
            let page = SourceIndexIdentity.publicationTarget(roles, season: video.season, episode: video.episode)
            return SourceIndexIdentity.mediaServerTarget(preferring: page, metaID: id, videoID: video.id,
                                                         season: video.season, episode: video.episode) != nil
        }

        func candidate(title: String, video: CoreVideo) -> PlaybackTitleQueuePolicy.Candidate? {
            guard SeriesMix.validID(id), matches(video), SeriesMix.safeText(title, limit: 512),
                  let position = Position(video) else { return nil }
            return .init(contentID: id, type: "series", title: title, videoIDHint: video.id,
                         episodeLabel: "S\(position.season) · E\(position.episode)")
        }

        /// A position is only a cursor. Every draw resolves the actual video in the current catalogue.
        func pick<R: RandomNumberGenerator>(videos: [CoreVideo], watched: Set<String>, now: Date,
                                            defaultVideoID: String? = nil, using generator: inout R) -> CoreVideo? {
            guard !Task.isCancelled, videos.count <= SeriesMix.episodeLimit,
                  videos.allSatisfy({ $0.id.utf8.count <= 1_024 && ($0.released?.utf8.count ?? 0) <= 128 })
            else { return nil }
            // A filtered future row must not turn a conflicting ID or position into a unique target.
            var identities: [String: Int] = [:]
            var positions: [Position: Int] = [:]
            for video in videos {
                guard !Task.isCancelled else { return nil }
                identities[video.id, default: 0] += 1
                if let position = Position(video) { positions[position, default: 0] += 1 }
            }
            var choices: [Position: CoreVideo] = [:]
            for video in RandomPickPolicy.eligibleEpisodes(videos, now: now) {
                guard !Task.isCancelled else { return nil }
                guard identities[video.id] == 1, let position = Position(video), positions[position] == 1,
                      ReleaseAgenda.episodeHasAired(video.released, now: now),
                      matches(video, defaultVideoID: defaultVideoID) else { continue }
                choices[position] = video
            }
            let ordered = choices.keys.sorted().filter { position in
                mode != .unwatched || choices[position].map { !watched.contains($0.id) } == true
            }
            guard let first = ordered.first else { return nil }
            if mode == .shuffle {
                let alternatives = ordered.count > 1 ? ordered.filter { $0 != last } : ordered
                return alternatives.randomElement(using: &generator).flatMap { choices[$0] }
            }
            let next = last.flatMap { cursor in ordered.first { $0 > cursor } } ?? first
            return choices[next]
        }
    }

    struct LibraryShow: Identifiable, Equatable {
        let id: String
        let name: String
    }

    static func library(_ items: [CoreCWItem]) -> [LibraryShow] {
        RandomPickPolicy.eligibleLibraryItems(items).compactMap {
            guard $0.type == "series", validID($0.id), safeText($0.name, limit: 512) else { return nil }
            return LibraryShow(id: $0.id, name: $0.name)
        }
    }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.first != "." && !id.contains("..")
            && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 58, 95].contains($0) }
    }

    private static func safeText(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= limit && !text.contains("://")
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0)
                || CharacterSet.newlines.contains($0) || $0.properties.isBidiControl }
    }

    var isValid: Bool {
        Self.safeText(name, limit: 256) && name.count <= 60
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && (2...Self.capacity).contains(shows.count) && Set(shows.map(\.id)).count == shows.count
            && shows.allSatisfy { Self.validID($0.id) && $0.last?.isValid != false }
            && (lastShowID == nil || shows.contains { $0.id == lastShowID && $0.last != nil })
    }

    @discardableResult
    mutating func add(_ id: String) -> Bool {
        guard shows.count < Self.capacity, Self.validID(id), !shows.contains(where: { $0.id == id }) else { return false }
        shows.append(Show(id: id))
        return true
    }

    mutating func remove(_ id: String) {
        shows.removeAll { $0.id == id }
        if lastShowID == id { lastShowID = nil }
    }

    @discardableResult
    mutating func move(_ id: String, by delta: Int) -> Bool {
        guard delta == -1 || delta == 1, let index = shows.firstIndex(where: { $0.id == id }),
              shows.indices.contains(index + delta) else { return false }
        shows.swapAt(index, index + delta)
        return true
    }

    func rotation(available: Set<String>, after preview: String? = nil) -> [Show] {
        let offset = shows.firstIndex { $0.id == (preview ?? lastShowID) }.map { $0 + 1 } ?? 0
        let ordered = (shows.dropFirst(offset) + shows.prefix(offset)).filter { available.contains($0.id) }
        return ordered.count >= 2 ? Array(ordered) : []
    }

    /// A round is a single opt-in queue transaction. A busy queue, missing member, duplicate or
    /// incomplete round must leave the viewer's existing order and the mix cursor untouched.
    func admitsRound(_ candidates: [PlaybackTitleQueuePolicy.Candidate], available: Set<String>,
                     emptyQueue: Bool) -> Bool {
        emptyQueue && candidates.count >= 2 && candidates.allSatisfy { $0.type == "series" && $0.videoIDHint != nil }
            && rotation(available: available).map(\.id) == candidates.map(\.contentID)
    }

    @discardableResult
    mutating func accept(show: Show, video: CoreVideo) -> Bool {
        guard let index = shows.firstIndex(of: show), let position = Position(video) else { return false }
        shows[index].last = position
        lastShowID = show.id
        return true
    }

    mutating func resetProgress() {
        lastShowID = nil
        for index in shows.indices { shows[index].last = nil }
    }
}

struct SeriesMixBook: Codable, Equatable, Sendable {
    static let capacity = 20
    static let prefix = "vortx.local.seriesMixes.v1."
    private static let byteLimit = 128 * 1024
    private(set) var mixes: [SeriesMix] = []

    mutating func save(_ mix: SeriesMix, available: Set<String>) -> Bool {
        guard mix.isValid, mix.shows.allSatisfy({ available.contains($0.id) }) else { return false }
        if let index = mixes.firstIndex(where: { $0.id == mix.id }) {
            mixes[index] = mix
        } else {
            guard mixes.count < Self.capacity else { return false }
            mixes.append(mix)
        }
        return true
    }

    /// A missing member stays editable without gaining permission to play it.
    mutating func advance(_ original: SeriesMix, show: SeriesMix.Show, video: CoreVideo,
                          available: Set<String>) -> Bool {
        guard let index = mixes.firstIndex(of: original),
              original.rotation(available: available).contains(show) else { return false }
        return mixes[index].accept(show: show, video: video)
    }

    mutating func remove(_ id: UUID) { mixes.removeAll { $0.id == id } }

    private func encoded() -> Data? {
        guard mixes.count <= Self.capacity, Set(mixes.map(\.id)).count == mixes.count,
              mixes.allSatisfy(\.isValid) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), data.count <= Self.byteLimit else { return nil }
        return data
    }

    static func load(viewer: String, defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: prefix + viewer) else { return Self() }
        guard data.count <= byteLimit, let book = try? JSONDecoder().decode(Self.self, from: data),
              book.encoded() == data else { return nil }
        return book
    }

    /// Don't let a draft retained by an older window overwrite a later edit or a deleted mix.
    func persist(replacing original: Self, viewer: String, defaults: UserDefaults = .standard,
                 current: () -> Bool) -> Bool {
        guard !Task.isCancelled, current(), let data = encoded(),
              Self.load(viewer: viewer, defaults: defaults) == original, current() else { return false }
        if mixes.isEmpty { Self.purge(viewer: viewer, defaults: defaults) }
        else { defaults.set(data, forKey: Self.prefix + viewer) }
        return Self.load(viewer: viewer, defaults: defaults) == self
    }

    static func purge(viewer: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + viewer)
    }
}

extension CoreMetaDetails {
    func seriesMixSelected(showID: String, videoID: String) -> Bool {
        guard let selected, selected.liveProvider == nil, let stream = selected.streamPath else { return false }
        let title = selected.metaPath
        return title.resource == "meta" && title.type == "series" && title.id == showID
            && stream.resource == "stream" && stream.type == "series" && stream.id == videoID
    }

    /// Metadata must have settled on the exact episode route. Stream ranking remains with the source page.
    func seriesMixPlayReady(showID: String, video: CoreVideo) -> Bool {
        guard seriesMixSelected(showID: showID, videoID: video.id),
              let item = appleCWTerminalFullMeta(for: showID), item.type == "series",
              item.behaviorHints?.hasScheduledVideos != true else { return false }
        return appleCWLaunchEpisodes(for: showID).contains(video)
    }
}

/// The episode page can issue a single launch after ordinary source admission. Its weak receipt
/// cannot outlive the mix route or be copied onto a later attempt after cancellation.
@MainActor
final class SeriesMixStart {
    struct Launch {
        fileprivate weak var owner: SeriesMixStart?

        @MainActor func accept(_ meta: PlaybackMeta) {
            guard let owner, owner.issued else { return }
            let advance = owner.advance
            owner.revoke()
            if !Task.isCancelled && owner.matches(meta) { advance?() }
        }
    }

    private let ticketID: UUID
    private let showID: String
    private let video: CoreVideo
    private var advance: (() -> Void)?
    private var issued = false

    init(ticketID: UUID, showID: String, video: CoreVideo, advance: @escaping () -> Void) {
        self.ticketID = ticketID
        self.showID = showID
        self.video = video
        self.advance = advance
    }

    /// Re-dispatching an already prepared route would retire the owner of the one-shot Play.
    func isPrepared(ticketID: UUID?, showID: String, video: CoreVideo) -> Bool {
        !issued && advance != nil && self.ticketID == ticketID && self.showID == showID && self.video == video
    }

    func handoff(ticketID: UUID?, meta: PlaybackMeta?) -> Launch? {
        guard self.ticketID == ticketID, !issued, advance != nil else { return nil }
        guard !Task.isCancelled, let meta, matches(meta) else { revoke(); return nil }
        issued = true
        return Launch(owner: self)
    }

    private func matches(_ meta: PlaybackMeta) -> Bool {
        meta.type == "series" && meta.libraryId == showID && meta.videoId == video.id
            && meta.season == video.season && meta.episode == video.episode
    }

    // Presenting the player hides the episode page. Preserve only the receipt already on that launch.
    func cancelUnlessPresented() {
        if !issued { revoke() }
    }

    func revoke() {
        advance = nil
        issued = false
    }
}
