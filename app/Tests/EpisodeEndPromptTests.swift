import Foundation

private struct Candidate: EpisodeEndRow {
    let id: String
    let season: Int?
    let episode: Int?
    let endTitle: String?
    let overview: String? = nil
    let thumbnail: String? = nil
    let permitted: Bool
    func permitsEndDetails(_ seriesID: String) -> Bool { permitted && seriesID == "show" }
}

@main enum EpisodeEndPromptTests {
    static func main() throws {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            count += 1
        }

        let suite = "EpisodeEndPrompt.\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suite)!
        defer { storage.removePersistentDomain(forName: suite) }
        let viewer = UUID(), other = UUID()
        let image = "https://example.invalid/episode.jpg"
        let title = "S2E1 · A secret"
        let synopsis = "The ending"
        let defaults = EpisodeEndPreferences.read(profile: viewer, in: storage)
        check(defaults.autoplay && defaults.title && defaults.overview && defaults.artwork &&
              defaults.countdown && !defaults.compact, "Existing automatic playback and visibility defaults")
        for mask in 0..<64 {
            for (index, field) in EpisodeEndPreferences.Field.allCases.enumerated() {
                storage.set(mask & (1 << index) != 0, forKey: field.key(viewer))
            }
            let choices = EpisodeEndPreferences.read(profile: viewer, in: storage)
            check(EpisodeEndPreferences.read(profile: other, in: storage) == defaults, "Different profile")
            for concealed in [true, false] {
                let card = EpisodeEndPreview(season: 2, episode: 1, title: title, overview: synopsis, artwork: image,
                    choices: choices, concealed: concealed, remaining: 9, skipping: nil, paused: false, confirm: false)
                check(card.label == (!concealed && choices.title ? "S2 E1 · A secret" : "S2 E1"), "Spoiler safe coordinate")
                check(card.overview == (!concealed && choices.overview ? synopsis : nil), "Independent synopsis")
                check(card.artwork?.absoluteString == (!concealed && choices.artwork ? image : nil), "Independent artwork")
                check(card.compact == choices.compact, "Compact is independent of visibility")
                check(card.status == (choices.autoplay ? .automatic : .manual), "Status always present")
                check(card.seconds == (choices.autoplay && choices.countdown ? 9 : nil), "Countdown is display only")
                check(!card.spoken.contains("secret") || (!concealed && choices.title), "Speech respects title")
                check(!card.spoken.contains(synopsis) || (!concealed && choices.overview), "Speech respects synopsis")
                check(!card.spoken.contains("episode.jpg"), "Artwork never spoken")
            }
        }
        let hidden = EpisodeEndPreferences.read(profile: nil, in: storage)
        check(!hidden.title && !hidden.overview && !hidden.artwork, "No valid owner gives no metadata")
        func preview(_ title: String? = nil, artwork: String? = nil, confirm: Bool = false,
                     paused: Bool = false, skipping: Int? = nil, autoplay: Bool = true,
                     countdown: Bool = true) -> EpisodeEndPreview {
            var choices = defaults
            choices.autoplay = autoplay
            choices.countdown = countdown
            return EpisodeEndPreview(season: 3, episode: 4, title: title, overview: "private://address", artwork: artwork,
                choices: choices, concealed: false, remaining: 12, skipping: skipping, paused: paused, confirm: confirm)
        }
        for raw in ["http://example.invalid/1", image + "?signed=1", "https://user@example.invalid/a",
                    image + "#fragment", "file:///episode.jpg", "invalid", image + String(repeating: "x", count: 2048)] {
            check(preview(artwork: raw).artwork == nil, "No private or malformed art reference")
        }
        for raw in ["", " ", "untrusted\u{202e}text", "bad\u{0}title", image, String(repeating: "x", count: 513)] {
            check(preview(raw).label == "S3 E4" && preview(raw).overview == nil, "Untrusted text omitted")
        }
        check(preview("Name").label == "S3 E4 · Name", "TV title")
        check(preview("E4 · Name").label == "S3 E4 · Name", "Mac legacy label")
        check(preview(paused: true).paused && preview(paused: true).seconds == nil, "Pause or buffering spends no time")
        check(preview(confirm: true).status == .confirmation && preview(confirm: true).seconds == nil, "Idle check precedes advance")
        check(preview(skipping: 4).seconds == 4 && preview(skipping: 4).skipping, "Active credits countdown wins")
        check(preview(skipping: 4, autoplay: false).status == .manual, "Automatic credits skip is distinct from autoplay")
        check(preview(skipping: 4, countdown: false).skipping && preview(skipping: 4, countdown: false).seconds == nil,
              "Do not conceal an active skip when numbers are off")
        check(preview(skipping: 14).seconds == 12 && !preview(skipping: 14).skipping, "Do not count past EOF")
        check(preview(countdown: false).spoken != preview(autoplay: false, countdown: false).spoken, "Spoken autoplay notice")
        check(preview(autoplay: false).seconds == nil, "Disabled autoplay makes no promise")

        typealias Ticket = EpisodeEndTicket<Int>
        typealias Row = FailedEpisodeSourceTarget.Row
        let current = Row(id: "current", season: 1, episode: 3)
        let next = Row(id: "opaque", season: 2, episode: 1)
        let conflict = Row(id: "opaque", season: 2, episode: 2)
        let duplicate = Row(id: "different", season: 2, episode: 1)
        let good = [current, next]
        func ticket(_ video: Row = next, episode: Int = 8, source: Int = 2, epoch: UInt64 = 10,
                    load: Int = 1) -> Ticket {
            Ticket(series: "show", current: "current", video: video, episode: episode, source: source, epoch: epoch, load: load)
        }
        let displayed = ticket()
        check(displayed.sourceTarget(rows: good, refreshed: nil)?.video == next, "Opaque exact target")
        check(displayed.sourceTarget(rows: good, refreshed: good)?.video == next, "Verified refreshed destination")
        for stale in [[current], [current, next, next], [current, next, duplicate], [current, conflict], []] {
            check(displayed.sourceTarget(rows: stale, refreshed: nil) == nil, "Reject stale local inventory")
            check(displayed.sourceTarget(rows: good, refreshed: stale) == nil, "Reject a conflicting refresh")
        }
        check(ticket(current).sourceTarget(rows: good, refreshed: nil) == nil, "Cannot choose the outgoing episode")
        for stale in [ticket(conflict), ticket(episode: 7), ticket(source: 3), ticket(epoch: 12), ticket(load: 4)] {
            check(displayed != stale, "Reject stale controls on a replacement player, source, timeline or destination")
        }
        for ids in [("tt7654321:1:1", "tt1234567:1:2"), ("tt1234567:1:1", "tt1234567:4:7"),
                    ("tt1234567:1:1", "tt7654321:1:2"), ("tt1234567:4:7", "tt1234567:1:2")] {
            let rows = [Row(id: ids.0, season: 1, episode: 1), Row(id: ids.1, season: 1, episode: 2)]
            let unsafe = Ticket(series: "tt1234567", current: ids.0, video: rows[1], episode: 0, source: 0, epoch: 0, load: 0)
            check(unsafe.sourceTarget(rows: rows, refreshed: nil) == nil, "Deny a foreign or contradictory handoff")
        }
        let origin = Candidate(id: current.id, season: current.season, episode: current.episode, endTitle: nil, permitted: true)
        let release = Candidate(id: "opaque", season: 2, episode: 1, endTitle: "First", permitted: true)
        let updated = Candidate(id: "opaque", season: 2, episode: 1, endTitle: "Second", permitted: true)
        let veto = Candidate(id: "opaque", season: 2, episode: 1, endTitle: "Veto", permitted: false)
        let moved = Candidate(id: "opaque", season: 2, episode: 2, endTitle: "Moved", permitted: true)
        let collision = Candidate(id: "other", season: 2, episode: 1, endTitle: "Wrong", permitted: true)
        let original = [origin, release]
        // A manual press after a saved-link launch can lack release evidence. The
        // source page must still belong to these two episodes, including any launch veto.
        func pick(_ rows: [Candidate], launch: [Candidate] = [], playing: Row = current) -> Int? {
            displayed.manualSourceIndex(playing: playing, rows: rows, launch: launch)
        }
        check(pick(original) == 1, "Next after a direct resume with no launch rows")
        check(pick([updated, origin], launch: original) == 0, "Fresh titles and new order keep the exact pick")
        check(pick(original, playing: Row(id: current.id, season: nil, episode: nil)) == 1,
              "A sparse resume gets its missing numbers from the accepted inventory")
        check(pick(original, playing: next) == nil, "An old card cannot steer the replacement episode")
        check(pick(original, playing: Row(id: current.id, season: 1, episode: 6)) == nil, "Conflicting current episode")
        for stale in [[origin], [release], [origin, origin, release], [origin, moved], [origin, veto],
                      [origin, release, release], [origin, release, collision]] {
            check(pick(stale) == nil, "A stale or ambiguous destination cannot open a source page")
        }
        for bad in [[origin, veto], [origin, moved], [origin, release, collision]] {
            check(pick(original, launch: bad) == nil, "A new inventory cannot override a disputed launch")
        }
        func denied(_ fresh: [Candidate], _ initial: [Candidate]? = nil) -> Set<String> {
            EpisodeHandoffEvidence.denied(series: "show", ordered: original, launch: initial ?? original, refreshed: fresh)
        }
        check(denied([origin, updated]).isEmpty, "Presentation-only change is safe")
        check(denied([origin, veto]) == ["opaque"], "A same-size refresh can revoke a row")
        check(denied([origin, updated], [origin, veto]) == ["opaque"], "A larger listing cannot erase a veto")
        check(denied([origin, moved]) == ["opaque"], "Same ID moved")
        check(denied([origin]) == ["opaque"], "Absent from refresh")
        check(denied([origin, release, collision]) == ["opaque", "other"], "Conflicting slots")
        check(denied([origin, origin, release]) == ["current"], "Duplicate origin")
        check(displayed.metadata(in: [origin, release], index: 1, refreshed: nil)?.endTitle == "First", "Exact metadata")
        check(displayed.metadata(in: [origin, release], index: 1, refreshed: ("show", "series", [origin, updated]))?.endTitle == "Second",
              "A refresh with the same ID and count replaces old artwork and text")
        for evidence in [[], [veto], [moved], [release, collision], [release, updated]] {
            check(displayed.metadata(in: [origin, release], index: 1, refreshed: ("show", "series", [origin] + evidence)) == nil,
                  "A missing, vetoed, ambiguous or reassigned target cannot reveal metadata")
        }
        check(displayed.metadata(in: [origin, release], index: 1, refreshed: ("other", "series", [origin, updated])) == nil,
              "Wrong series refresh")
        check(displayed.metadata(in: [origin, release], index: 1, refreshed: ("show", "movie", [updated])) == nil,
              "Wrong type refresh")
        check(displayed.metadata(in: [veto], index: 0, refreshed: ("show", "series", [origin, updated])) == nil,
              "Launch veto")
        check(displayed.metadata(in: [release, collision], index: 0, refreshed: nil) == nil, "Duplicate launch coordinates")
        check(displayed.metadata(in: [release], index: 1, refreshed: nil) == nil, "Removed row")
        check(EpisodeEndAction.play.moved(right: true, hasSource: true) == .source, "Remote reaches source")
        check(EpisodeEndAction.source.moved(right: true, hasSource: true) == .credits, "Remote reaches credits")
        check(EpisodeEndAction.credits.moved(right: false, hasSource: true) == .source, "Remote can move back")
        check(EpisodeEndAction.play.moved(right: true, hasSource: false) == .credits, "No unavailable focus stop")
        check(EpisodeEndAction.credits.moved(right: false, hasSource: false) == .play, "No unavailable focus trap")
        print("PASS \(count) end-of-episode checks")
    }
}
