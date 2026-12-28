import Foundation

/// Pure admission and timing for a single press of the movie detail Watch button.
/// No presentation text, media URL or title history belongs to the saved preference.
struct CinemaIntro {
    struct Preferences: Codable, Equatable {
        var enabled = false
        var ratings = true
        var facts = true
        var trailer = false

        static func key(profile: UUID, stamp: String) -> String {
            "vortx.local.cinemaIntro.v1." + profile.uuidString + "." + stamp
        }

        static func read(_ bytes: Data?) -> Self {
            guard let bytes, bytes.count <= 256, let saved = try? JSONDecoder().decode(Self.self, from: bytes)
            else { return Self() }
            return saved
        }
    }

    struct Entry {
        let titleID: String
        var offset: Double = 0
        var resume = false
        var episode = false
        var automatic = false
        var linked = false
        var party = false
        var queued = false
        var playerOverride = false
        var otherPlayback = false

        var eligible: Bool {
            offset == 0 && !resume && !episode && !automatic && !linked && !party && !queued && !playerOverride && !otherPlayback
        }
    }

    enum Card: Equatable {
        case ratings(certificate: String?, imdbTenths: Int?, advisory: ContentAdvisory.Report?)
        case facts(year: Int?, minutes: Int?)
        case preview
    }

    let cards: [Card]
    let trailer: TrailerRequest?

    init?(preferences: Preferences, entry: Entry, item: CoreMetaItem, guide: ContentAdvisory?,
          enrichedIMDb: Double?, trailersAllowed: Bool) {
        guard preferences.enabled, entry.eligible, item.type == "movie", (item.videos?.count ?? 0) <= 1,
              item.videos?.first?.season == nil, item.videos?.first?.episode == nil,
              let subject = ContentAdvisory.Subject(type: "movie", id: entry.titleID),
              subject.matches(item) else { return nil }

        var cards: [Card] = []
        if preferences.ratings {
            let certificate = Self.certificate(item)
            let score = Self.score(enrichedIMDb) ?? Self.score(Self.metadataScore(item))
            var advisory: ContentAdvisory.Report?
            if let guide, guide.duration != .detailOnly,
               let report = guide.report(subject, metadata: item, reveal: false), !report.rows.isEmpty {
                advisory = report
            }
            if certificate != nil || score != nil || advisory != nil {
                cards.append(.ratings(certificate: certificate, imdbTenths: score, advisory: advisory))
            }
        }
        if preferences.facts {
            let year = Self.releaseYear(item.releaseInfo)
            let minutes = Self.runtimeMinutes(item)
            if year != nil || minutes != nil { cards.append(.facts(year: year, minutes: minutes)) }
        }
        trailer = preferences.trailer && trailersAllowed ? TrailerRequest.from(meta: item, explicit: true) : nil
        if cards.isEmpty, trailer != nil { cards.append(.preview) }
        guard !cards.isEmpty else { return nil }
        self.cards = cards
    }

    /// The provider supplies only bounded numeric facts or an exact recognised certificate.
    /// A conflicting list never supplies a rating just because one item came first.
    private static func certificate(_ item: CoreMetaItem) -> String? {
        guard let links = item.links, links.count <= 256 else { return nil }
        let categories: Set<String> = ["certification", "mpaa", "mpaa rating", "rated", "age rating", "content rating"]
        let allowed: Set<String> = ["G", "PG", "PG-13", "R", "NC-17", "U", "12A", "12", "15", "18",
                                    "TV-Y", "TV-Y7", "TV-G", "TV-PG", "TV-14", "TV-MA"]
        var result: String?
        for link in links where link.category.utf8.count <= 24 && categories.contains(link.category.lowercased()) {
            guard link.name.utf8.count <= 8 else { return nil }
            let value = link.name.uppercased()
            guard allowed.contains(value), result == nil || result == value else { return nil }
            result = value
        }
        return result
    }

    private static func metadataScore(_ item: CoreMetaItem) -> Double? {
        guard let links = item.links, links.count <= 256 else { return nil }
        var result: Double?
        for link in links where link.category.utf8.count == 4 && link.category.lowercased() == "imdb" {
            guard link.name.utf8.count <= 4,
                  link.name.range(of: #"\A[0-9]{1,2}(?:\.[0-9])?\z"#, options: .regularExpression) != nil,
                  let value = Double(link.name), result == nil || result == value else { return nil }
            result = value
        }
        return result
    }

    private static func score(_ value: Double?) -> Int? {
        guard let value, value.isFinite, value > 0, value <= 10 else { return nil }
        return Int((value * 10).rounded())
    }

    private static func releaseYear(_ value: String?) -> Int? {
        guard let value, value.utf8.count == 4, let year = Int(value), (1888...2100).contains(year) else { return nil }
        return year
    }

    private static func runtimeMinutes(_ item: CoreMetaItem) -> Int? {
        guard let raw = item.runtime, raw.utf8.count <= 24,
              raw.lowercased().range(of: #"\A(?:[0-9]{1,3} *(?:m|min|mins|minutes)|[0-9]{1,2} *h(?: *[0-5]?[0-9] *(?:m|min|mins))?|[0-9]{1,2}:[0-5][0-9]:[0-5][0-9])\z"#,
                                     options: .regularExpression) != nil,
              let seconds = item.runtimeSeconds, (60...43_200).contains(seconds) else { return nil }
        return Int((seconds / 60).rounded())
    }

    enum Stage: Hashable { case card(Int), loading, playing, unavailable, finished }
    enum Event: Equatable { case elapsed(Stage), skip, back, trailer, ready, ended, failed }
    enum Action { case none, resolve, play, cancel }

    private(set) var stage = Stage.card(0)

    func duration(voiceOver: Bool) -> Int {
        switch stage {
        case .card: voiceOver ? 12 : 5
        case .loading: 6
        case .playing: 15
        case .unavailable: voiceOver ? 5 : 2
        case .finished: 0
        }
    }

    /// Each timer names its own stage. Skip, natural completion, Back and late
    /// player callbacks compete for one terminal action.
    mutating func send(_ event: Event) -> Action {
        guard stage != .finished else { return .none }
        switch event {
        case .skip: stage = .finished; return .play
        case .back: stage = .finished; return .cancel
        case .trailer:
            guard case .card = stage, trailer != nil else { return .none }
            stage = .loading
            return .resolve
        case .ready:
            if stage == .loading { stage = .playing }
        case .failed:
            if stage == .loading || stage == .playing { stage = .unavailable }
        case .ended:
            guard stage == .playing else { return .none }
            stage = .finished
            return .play
        case .elapsed(let expected):
            guard expected == stage else { return .none }
            if case let .card(index) = stage, cards.indices.contains(index + 1) {
                stage = .card(index + 1)
            } else if stage == .loading {
                stage = .unavailable
            } else {
                stage = .finished
                return .play
            }
        }
        return .none
    }
}
