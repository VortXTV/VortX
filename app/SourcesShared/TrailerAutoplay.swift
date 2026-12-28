import Foundation

/// These choices affect the background preview only. The Trailer button and Extras
/// row keep their normal sources, language preference and full list.
struct TrailerAutoplay: Hashable, Sendable {
    enum Order: String, Sendable { case any, oldest, latest }

    var order: Order = .any
    var teasersOnly = false
    var sound = false

    /// With no filter, use the exact source the surface would have used before.
    var requiresSelection: Bool { order != .any || teasersOnly }

    func audioVolume(_ volume: Double, visible: Bool, muted: Bool) -> Double? {
        guard sound, visible, !muted, volume.isFinite, volume > 0 else { return nil }
        return min(volume, 100)
    }

    /// Input is the complete language-ranked list, before the Extras row's display limit.
    /// Only a known match can play under a filter, even when the metadata service is offline.
    func selectedID(from videos: [TMDBClient.TitleVideo]) -> String? {
        let eligible = videos.filter { video in
            let kind = video.kind.lowercased()
            guard kind == "trailer" || kind == "teaser", TrailerRequest.videoID(video.key) != nil else { return false }
            let name = video.name.lowercased()
            let tokens = name.split { !$0.isLetter && !$0.isNumber }
            let words = Set(tokens)
            let phrase = " " + tokens.joined(separator: " ") + " "
            guard !teasersOnly || (kind == "trailer" && words.contains("teaser")) else { return false }
            guard words.isDisjoint(with: ["short", "shorts", "vertical", "social", "tiktok", "reel", "reels", "promo",
                                          "promotional", "spot", "tickets", "ticket", "9x16", "advert",
                                          "advertisement", "commercial"]),
                  !phrase.contains(" 9 16 "), !phrase.contains(" 9 x 16 "),
                  !phrase.contains(" book now "), !phrase.contains(" now playing ") else { return false }
            return !words.contains("imax") || words.isDisjoint(with: ["watch", "see", "experience", "only", "now"])
        }
        if order == .any { return eligible.first?.key }

        // Compare instants across offsets, including fractional seconds. Unknown dates
        // sort behind dated videos in either direction. Ties never depend on API order.
        // ISO8601DateFormatter normalises impossible dates and accepts a valid
        // prefix of a malformed value. Parse the complete field without leniency.
        func formatter(_ format: String) -> DateFormatter {
            let result = DateFormatter()
            result.locale = Locale(identifier: "en_US_POSIX")
            result.calendar = Calendar(identifier: .gregorian)
            result.timeZone = TimeZone(secondsFromGMT: 0)
            result.isLenient = false
            result.dateFormat = format
            return result
        }
        let seconds = formatter("yyyy-MM-dd'T'HH:mm:ssXXXXX")
        let fractional = formatter("yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX")
        let day = formatter("yyyy-MM-dd")
        let dated = eligible.map { video in
            let date = video.published.flatMap { raw -> Date? in
                if raw.utf8.count == 10 { return day.date(from: raw) }
                return (raw.contains(".") ? fractional : seconds).date(from: raw)
            }
            return (video, date)
        }
        return dated.min { a, b in
            switch (a.1, b.1) {
            case let (left?, right?) where left != right:
                return order == .oldest ? left < right : left > right
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                if a.0.official != b.0.official { return a.0.official }
                return a.0.key < b.0.key
            }
        }?.0.key
    }
}
