import Foundation

@main enum EpisodeDetailTrailerTests {
    @MainActor static func main() throws {
        let now = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01T00:00:00Z
        let parentID = "tt1234567"
        let episodeID = parentID + ":1:3"
        func item(_ overrides: [String: Any] = [:]) throws -> CoreMetaItem {
            var json: [String: Any] = ["id": parentID, "type": "series", "name": "Fixture"]
            json.merge(overrides) { _, new in new }
            return try JSONDecoder().decode(CoreMetaItem.self, from: JSONSerialization.data(withJSONObject: json))
        }
        func video(_ overrides: [String: Any] = [:]) throws -> CoreVideo {
            var json: [String: Any] = ["id": episodeID, "season": 1, "episode": 3, "seriesId": parentID]
            json.merge(overrides) { _, new in new }
            return try JSONDecoder().decode(CoreVideo.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let parent = try item()
        let aired = try video(["released": "2024-12-31"])
        func allows(_ parent: CoreMetaItem, _ video: CoreVideo, hidden: Bool = false) -> Bool {
            EpisodeDetailTrailer.permits(parent: parent, video: video, hidden: hidden, now: now)
        }

        precondition(allows(parent, aired), "a matching series can look up a missing trailer")
        precondition(!allows(parent, aired, hidden: true), "keep the episode veil until reveal")
        let undated = try video()
        precondition(allows(parent, undated))
        let dated = try video(["released": "2025-01-01T01:00:00+01:00"])
        precondition(allows(parent, dated))
        for row: [String: Any] in [["released": "2025-01-02"], ["released": "2025-01-01T00:00:01Z"],
            ["released": "2024-02-30"], ["released": "unknown"], ["seriesId": "tt9999999"], ["id": parentID],
            ["isReleased": false], ["is_released": false], ["id": ""], ["spoiler": true], ["isLive": true], ["hidden": true]] {
            let blocked = try video(row)
            precondition(!allows(parent, blocked), "disallowed episode \(row.keys)")
        }
        for row: [String: Any] in [["type": "movie"], ["type": "tv"], ["hidden": true], ["isLive": true],
            ["trailerStreams": [["ytId": "Abcdef01234", "isLive": true]]]] {
            let blocked = try item(row)
            precondition(!allows(blocked, aired), "disallowed parent \(row.keys)")
        }
        for name in ["SourcesTV/DetailView.swift", "SourcesiOS/iOSDetailView.swift"] {
            let detail = try String(contentsOfFile: "app/" + name, encoding: .utf8)
            let tv = name.contains("SourcesTV")
            let marker = tv ? "struct CoreEpisodeStreams: View" : "struct iOSEpisodeStreams: View"
            guard let start = detail.range(of: marker)?.upperBound,
                  let end = detail[start...].range(of: "\n}")?.lowerBound else { preconditionFailure("Missing episode screen") }
            let episode = detail[start..<end]
            let shown = tv ? "currentVideo" : "shownVideo"
            precondition(episode.contains("EpisodeDetailTrailer(parent: meta, video: \(shown), hidden: episodeHidden"))
            for modifier in [".trailerIdleScope()", ".trailerExpandControl()"] {
                precondition(episode.components(separatedBy: modifier).count - 1 == (tv ? 1 : 2),
                             "the scrolling and Mac banners each need their own preview controls")
            }
            precondition(episode.contains(".observeDetailTrailerCovers()"))
            precondition(!detail.contains(".trailerChrome()") && !detail.contains("fadesPage"),
                         "no title or episode page hides its controls or source search behind a trailer")
            if tv {
                precondition(episode.contains("presenter.request == nil, offeredVideoIsCurrent"))
                // Movie and single episode pages follow their title block.
                precondition(detail.components(separatedBy: ".modifier(TVDetailTrailerPosition())").count == 3)
                // A series page moves itself to the resume episode when it opens. Following its title
                // block would hide the trailer before the viewer touched anything.
                guard let list = detail.range(of: "CoreSeasonedEpisodes(meta: meta, videos: videos,"),
                      let follows = detail[list.upperBound...].range(of: ".modifier(TVDetailTrailerPosition(untilPassed: true))"),
                      let sections = detail[list.upperBound...].range(of: "orderedDetailSections") else {
                    preconditionFailure("Missing series trailer position")
                }
                precondition(follows.lowerBound < sections.lowerBound)
                precondition(detail.components(separatedBy: ".modifier(TVDetailTrailerPosition(untilPassed: true))").count == 3,
                             "both kinds of series list keep the trailer until they are scrolled past")
                precondition(detail.contains(".transformPreference(DetailTrailerCoverKey.self) { $0 = $0 || !visible }"),
                             "position must not replace a sheet's own block")
            } else {
                precondition(episode.contains("presentation == nil, !preparing, autoPickTask == nil, manualTrailerTask == nil"))
                precondition(detail.contains("if preparing || quickWatchTask != nil || manualTrailerTask != nil"),
                             "a manual trailer owns the decoder while the full player starts")
                precondition(detail.contains("result.id == lookup.id, result.type == lookup.type"))
                precondition(detail.contains(".task(id: trailerLookupTaskID) { await resolveTrailerIfNeeded() }"))
            }
        }
        var covered = false
        DetailTrailerCoverKey.reduce(value: &covered, nextValue: { true })
        DetailTrailerCoverKey.reduce(value: &covered, nextValue: { false })
        precondition(covered, "a second unobstructed sibling cannot lift another sheet's block")
        print("PASS Apple episode trailer parent identity, release, visibility, spoiler and presentation checks")
    }
}
