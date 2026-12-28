import Foundation

@main
enum TrailerAutoplayTests {
    static func main() {
        let normal = TrailerAutoplay()
        let first = TrailerAutoplay(order: .oldest)
        let last = TrailerAutoplay(order: .latest)
        let teasers = TrailerAutoplay(teasersOnly: true)
        let latestTeaser = TrailerAutoplay(order: .latest, teasersOnly: true)
        precondition(!normal.sound && !normal.requiresSelection && !normal.teasersOnly)
        precondition(first.requiresSelection && last.requiresSelection && teasers.requiresSelection)
        precondition(!TrailerAutoplay(sound: true).requiresSelection)
        precondition(normal.audioVolume(100, visible: true, muted: false) == nil)
        let audible = TrailerAutoplay(sound: true)
        // The player retains a positive slider value when the viewer toggles mute.
        let volumes = [false, true, false].map { audible.audioVolume(35, visible: true, muted: $0) }
        precondition(volumes == [35, nil, 35])
        precondition(audible.audioVolume(150, visible: true, muted: true) == nil)
        precondition(audible.audioVolume(35, visible: true, muted: false) == 35)
        precondition(audible.audioVolume(150, visible: true, muted: false) == 100)
        precondition(audible.audioVolume(0, visible: true, muted: false) == nil)
        precondition(audible.audioVolume(.nan, visible: true, muted: false) == nil)
        precondition(audible.audioVolume(100, visible: false, muted: false) == nil)

        func video(_ id: String, _ name: String, _ date: String?, type: String = "Trailer") -> [String: Any] {
            var row: [String: Any] = ["site": "YouTube", "key": id, "name": name,
                                      "type": type, "official": true, "iso_639_1": "en"]
            row["published_at"] = date
            return row
        }
        func videos(_ rows: [[String: Any]]) -> [TMDBClient.TitleVideo] {
            TMDBClient.rankTitleVideos(rows, preferredLanguages: ["en"], limit: .max)
        }
        let old = video("earliest000", "Official TEASER Trailer", "2025-12-31T23:30:00.250Z")
        let new = video("final000000", "Final Trailer", "2025-12-31T20:01:00-04:00")
        let teaser = video("teaser00000", "First look", "2026-01-01T00:00:00Z", type: "Teaser")
        let junk = [
            video("extra000000", "First scene", "2023-01-01T00:00:00Z", type: "Clip"),
            video("invalid/id", "Teaser", "2023-01-01T00:00:00Z"),
            video("feature0000", "Behind the scenes", "2032-01-01T00:00:00Z", type: "Featurette"),
        ]
        let ads = ["#Shorts", "9:16", "Vertical", "Promo", "Tickets out now", "Book tickets",
                   "Watch on IMAX", "See it in IMAX", "TV Spot", "Get Tickets Now", "TikTok",
                   "Book now", "Now Playing", "Commercial", "Advert", "9 : 16", "Reel"]
            .enumerated().map { video(String(format: "ad%09d", $0.offset),
                                      "Teaser - " + $0.element, "2030-01-01T00:00:00Z") }
        for label in ["Social Teaser", "Teaser – Spot"] {
            let filtered = videos([video("adspot00001", label, "2026-01-01T00:00:00Z", type: "Teaser")])
            precondition(filtered.count == 1)
            for choice in [first, last, teasers, latestTeaser] {
                precondition(choice.selectedID(from: filtered) == nil, label)
            }
        }
        let rows = videos(junk + ads + [new, old, teaser])
        precondition(first.selectedID(from: rows) == "earliest000")
        precondition(last.selectedID(from: rows) == "final000000")
        precondition(latestTeaser.selectedID(from: rows) == "earliest000")
        // TMDB's separate Teaser category includes portrait promos, even ones named "Official Teaser".
        let portrait = video("portrait001", "Official Teaser", "2027-01-01", type: "Teaser")
        let named = video("named000001", "Official_Teaser_2", "2026-02-01")
        let ordered = videos([portrait, named, old, teaser])
        for choice in [teasers, TrailerAutoplay(order: .oldest, teasersOnly: true), latestTeaser] {
            let promos = ["TeaserÉ", "Vertical_Teaser_2", "Social_Teaser_9x16", "Watch_IMAX_Teaser"].enumerated().map { index, name in
                video("suffix0000" + String(index), name, nil)
            }
            precondition(choice.selectedID(from: videos([portrait, teaser, new] + promos)) == nil)
        }
        precondition(TrailerAutoplay(order: .oldest, teasersOnly: true).selectedID(from: ordered) == "earliest000")
        precondition(latestTeaser.selectedID(from: ordered) == "named000001")
        precondition(last.selectedID(from: videos([teaser])) == "teaser00000")
        precondition(teasers.selectedID(from: videos([old])) == "earliest000")
        precondition(teasers.selectedID(from: videos([new, video("regular0000", "Nonteaser", nil)])) == nil)
        precondition(teasers.selectedID(from: videos(junk + ads)) == nil)
        precondition(first.selectedID(from: videos(junk + ads)) == nil)
        precondition(last.selectedID(from: []) == nil)
        let undated = [video("undated0002", "Trailer B", nil), video("undated0001", "Trailer A", "bad")]
        for choice in [first, last] {
            precondition(choice.selectedID(from: videos(undated)) == "undated0001")
            precondition(choice.selectedID(from: videos(undated.reversed())) == "undated0001")
            precondition(choice.selectedID(from: videos(undated + [old])) == "earliest000")
        }
        let invalid = [video("badCalendar", "Teaser", "2020-02-30T10:00:00Z"),
                       video("badSuffix00", "Teaser", "2040-05-01T10:00:00Z...")]
        precondition(first.selectedID(from: videos(invalid + [old])) == "earliest000")
        precondition(last.selectedID(from: videos(invalid + [new])) == "final000000")
        let dateOnly = video("dateonly000", "Trailer", "2024-01-01")
        precondition(first.selectedID(from: videos([new, dateOnly])) == "dateonly000")
        let many = (0..<25).map { video(String(format: "full%07d", $0), "Trailer", "2026-01-01T00:00:00Z") }
        precondition(first.selectedID(from: videos(many + [old])) == "earliest000")
        precondition(teasers.selectedID(from: videos([video("teaser00003", "IMAX Official Teaser", nil)])) == "teaser00003")
        print("Apple trailer autoplay defaults, sound, chronology, full list, teaser names and ad exclusions passed")
    }
}
