import Foundation
import CoreFoundation

/// Local presentation choices. A change to Detail never changes playback's spoiler setting.
struct DetailPresentation: Codable, Equatable {
    enum Section: String, Codable, CaseIterable {
        case cast, providers, collection, relations, extras, related
    }
    var order = Section.allCases
    var hideSynopsis = false
    var hideCast = false
    var preferOriginalArtwork = false

    struct Reveal: Equatable {
        let title: String
        let id: String
        let season: Int?
        let episode: Int?
        let profile: UUID?

        init(title: String, video: CoreVideo, profile: UUID?) {
            self.title = title
            id = video.id
            season = video.season
            episode = video.episode
            self.profile = profile
        }

        func matches(title: String, video: CoreVideo, profile: UUID?) -> Bool {
            self.profile != nil && self.profile == profile && self.title.utf8.elementsEqual(title.utf8)
                && id.utf8.elementsEqual(video.id.utf8) && season == video.season && episode == video.episode
        }
    }

    static func read(_ data: Data?) -> Self {
        guard let data else { return .init() }
        guard data.count <= 1024, var value = try? JSONDecoder().decode(Self.self, from: data)
        else { return .init(hideSynopsis: true, hideCast: true) }
        if value.order.count != Section.allCases.count || Set(value.order) != Set(Section.allCases) {
            value.order = Section.allCases
        }
        return value
    }

    mutating func move(_ section: Section, by offset: Int) {
        guard offset == -1 || offset == 1, let index = order.firstIndex(of: section),
              order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
    }

    static func paragraphs(_ value: String) -> [String] {
        var rest = value[...]
        var result: [String] = []
        while !rest.isEmpty {
            let piece = rest.prefix(250)
            let boundary = piece.lastIndex(where: { $0.isWhitespace }).map { rest.index(after: $0) }
            let end = piece.endIndex == rest.endIndex ? rest.endIndex : (boundary ?? piece.endIndex)
            result.append(String(rest[..<end]))
            rest = rest[end...]
        }
        return result
    }

    static func page(_ index: Int, count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        let start = min(max(index, 0), (count - 1) / 20) * 20
        return start..<(start + min(count - start, 20))
    }

    static func cast(from rows: [CoreMetaItem.Credit]) -> [TMDBClient.CastMember] {
        rows.enumerated().map { index, row in
            // Missing provider IDs count down from -1. Keep local rows at the other end
            // of the negative range so SwiftUI never reuses an unrelated card's identity.
            .init(id: Int.min + index, name: row.name, character: row.character,
                  profileURL: nil, additionalRoles: row.additionalRoles)
        }
    }

    static func amounts(_ local: CoreMetaItem.BoxOffice?, tmdb: TMDBClient.Financials?) -> CoreMetaItem.BoxOffice? {
        guard let tmdb, tmdb.budget > 0 || tmdb.revenue > 0 else { return local }
        guard local == nil || local?.currency == "USD" else { return local }
        return .init(currency: "USD", budget: local?.budget ?? (tmdb.budget > 0 ? tmdb.budget : nil),
                     revenue: local?.revenue ?? (tmdb.revenue > 0 ? tmdb.revenue : nil))
    }
}

/// Public season facts are held on the detail page that requested them. No cross-title cache,
/// playback lookup or inferred identity. Guest rows need no score and scores need no guest row.
struct DetailSeason: Equatable, Sendable {
    var scores: [Int: EpisodeScores] = [:]
    var guests: [Int: [TMDBClient.CastMember]] = [:]

    static func parse(_ response: [String: Any], series: Int, season: Int) -> Self {
        func matches(_ raw: Any?) -> Bool {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return false }
            return Int(value.stringValue) == season
        }
        guard LocalizedMeta.allowsDetail(response), matches(response["season_number"]), let rows = response["episodes"] as? [Any] else { return .init() }
        var result = Self()
        var seen = Set<Int>()
        for case let row as [String: Any] in rows {
            guard let number = HomeProjection.providerID(row["episode_number"]) else { continue }
            guard seen.insert(number).inserted, LocalizedMeta.allowsDetail(row), matches(row["season_number"]),
                  HomeProjection.providerID(row["show_id"]) == series else {
                result.scores[number] = nil
                result.guests[number] = nil
                continue
            }
            if let average = row["vote_average"] as? NSNumber, CFGetTypeID(average) != CFBooleanGetTypeID(),
               let rating = EpisodeNavigator.rating(average.doubleValue),
               (HomeProjection.providerID(row["vote_count"]) ?? 0) >= 5 {
                result.scores[number] = EpisodeScores(tmdb: Int((rating * 10).rounded()))
            }
            if let guests = row["guest_stars"] as? [Any] {
                let people = TMDBClient.CastMember.read(guests.compactMap { $0 as? [String: Any] })
                if !people.isEmpty { result.guests[number] = people }
            }
        }
        return result
    }

    struct Appearance: Equatable {
        var member: TMDBClient.CastMember
        var targets: [EpisodeChart.Target]
    }

    func cast(in item: CoreMetaItem, episode: Int, id: String) -> [TMDBClient.CastMember] {
        guard item.showDetailCredits, item.type == "series", !item.indicatesLive,
              let videos = item.videos else { return [] }
        var matched = false
        for video in videos where video.id == id {
            guard !matched, video.permitsDetailPreview, video.episode == episode else { return [] }
            matched = true
        }
        return matched ? credits(in: item, episode: episode, id: id) : []
    }

    private func credits(in item: CoreMetaItem, episode: Int, id: String) -> [TMDBClient.CastMember] {
        let provider = guests[episode] ?? []
        let local = DetailPresentation.cast(from: item.episodeGuests[id] ?? [])
        return provider + local
    }

    /// An episode address is eligible only once, in the selected series and season. Even the
    /// presence of a guest is withheld until the episode is eligible for the ordinary preview.
    func rows(for item: CoreMetaItem, season: Int, watched: Set<String>, revealed: Set<String>,
              hidden: Set<String>, spoilerSafe: Bool) -> [Appearance] {
        guard item.showDetailCredits, item.type == "series", !guests.isEmpty || !item.episodeGuests.isEmpty,
              !item.indicatesLive, let videos = item.videos else { return [] }
        // Count the whole inventory once. Even a hidden or out-of-season duplicate
        // invalidates the ID, just as it does when the chart rechecks a chosen target.
        var ids: [String: Int] = [:]
        var numbers: [Int: Int] = [:]
        for video in videos {
            ids[video.id, default: 0] += 1
            if video.season == season, let episode = video.episode { numbers[episode, default: 0] += 1 }
        }
        var indices: [Int: Int] = [:]
        var rows: [Appearance] = []
        for video in videos where video.season == season && video.permitsDetailPreview && !hidden.contains(video.id) {
            guard !spoilerSafe || watched.contains(video.id) || revealed.contains(video.id),
                  video.advisoryScope.allows(item.id), let episode = video.episode,
                  guests[episode] != nil || item.episodeGuests[video.id] != nil else { continue }
            let target = EpisodeChart.Target(title: item.id, videoID: video.id, season: season, episode: episode)
            guard ids[video.id] == 1, numbers[episode] == 1,
                  target.isCurrent(title: item.id, videos: [video]) else { continue }
            for member in credits(in: item, episode: episode, id: video.id) {
                if member.id > 0, let index = indices[member.id] {
                    let existing = Set(rows[index].member.roleNames)
                    rows[index].member.additionalRoles += member.roleNames.filter { !existing.contains($0) }
                    rows[index].targets.append(target)
                } else {
                    if member.id > 0 { indices[member.id] = rows.count }
                    rows.append(.init(member: member, targets: [target]))
                }
            }
        }
        return rows
    }
}
