import Foundation

@main enum ChosenReleaseContinuityTests {
    static func main() throws {
        typealias P = ChosenReleaseContinuityPolicy
        precondition(P.priority(addon: "AIOStreams", bingeGroup: "release-A", preferredAddon: "aiostreams", preferredBingeGroup: "release-A") == 3)
        precondition(P.priority(addon: "AIOStreams", bingeGroup: "release-B", preferredAddon: "AIOStreams", preferredBingeGroup: "release-A") == 2)
        precondition(P.priority(addon: "Other", bingeGroup: "release-A", preferredAddon: "AIOStreams", preferredBingeGroup: "release-A") == 0, "opaque IDs cannot collide across known add-ons")
        precondition(P.priority(addon: "Other", bingeGroup: "release-a", preferredAddon: nil, preferredBingeGroup: "release-A") == 0, "opaque group IDs are case-sensitive")
        precondition(P.priority(addon: "AIOStreams", bingeGroup: "release-A", preferredAddon: "AIOStreams", preferredBingeGroup: "release-A", unhealthy: true) == 0)
        precondition(P.precedes(pinned: false, priority: 3, rank: 1, offset: 3,
                               otherPinned: false, otherPriority: 0, otherRank: 100_000, otherOffset: 0), "chosen release must not lose to generic cache/quality score")
        precondition(!P.precedes(pinned: false, priority: 3, rank: 1, offset: 0,
                                otherPinned: true, otherPriority: 0, otherRank: 1, otherOffset: 1), "explicit pin stays authoritative")
        precondition(P.precedes(pinned: false, priority: 0, rank: 2, offset: 1,
                               otherPinned: false, otherPriority: 0, otherRank: 1, otherOffset: 0), "missing release uses generic ranking")
        precondition(P.precedes(pinned: false, priority: 0, rank: 1, offset: 0,
                               otherPinned: false, otherPriority: 0, otherRank: 1, otherOffset: 1), "ties preserve original order")
        // Quality floor (the explicit pick's resolution). Without one every stream meets it, so the orders above hold.
        precondition(P.precedes(pinned: false, priority: 2, rank: 1, offset: 1, meetsFloor: true,
                               otherPinned: false, otherPriority: 3, otherRank: 100_000, otherOffset: 0, otherMeetsFloor: false),
                     "in the chosen add-on, a release at the chosen resolution beats a lower fallback that only matches the group")
        precondition(P.precedes(pinned: false, priority: 2, rank: 1, offset: 1, meetsFloor: false,
                               otherPinned: false, otherPriority: 0, otherRank: 100_000, otherOffset: 0, otherMeetsFloor: true),
                     "the floor never moves the binge off the chosen add-on")
        precondition(!P.precedes(pinned: false, priority: 0, rank: 1, offset: 1, meetsFloor: true,
                                otherPinned: false, otherPriority: 0, otherRank: 100_000, otherOffset: 0, otherMeetsFloor: false),
                     "with the chosen add-on absent, the label floor does not reorder: the source-type tier and cache order decide")
        precondition(P.precedes(pinned: false, priority: 0, rank: 100_000, offset: 1, meetsFloor: false,
                               otherPinned: false, otherPriority: 0, otherRank: 1, otherOffset: 0, otherMeetsFloor: true),
                     "outside the chosen add-on a cached debrid row labelled below the floor beats a raw torrent labelled at it")
        precondition(P.precedes(pinned: false, priority: 2, rank: 1, offset: 1, meetsFloor: true,
                               otherPinned: false, otherPriority: 2, otherRank: 100_000, otherOffset: 0, otherMeetsFloor: false),
                     "inside the chosen add-on the floor still orders its own rows")
        precondition(!P.precedes(pinned: false, priority: 3, rank: 1, offset: 1, meetsFloor: true,
                                otherPinned: true, otherPriority: 0, otherRank: 1, otherOffset: 0, otherMeetsFloor: false),
                     "an explicit pin stays authoritative over the floor")
        // Source class: after a non-P2P episode an automatic pick never takes a raw P2P torrent while any
        // non-P2P row exists. Every row is instant unless the caller asked to keep the class, so the orders above hold.
        precondition(P.precedes(pinned: false, priority: 0, rank: 1, offset: 1,
                               otherPinned: false, otherPriority: 3, otherRank: 100_000, otherOffset: 0,
                               instant: true, otherInstant: false),
                     "an instant row beats the chosen add-on's own raw torrent after an instant episode")
        precondition(P.precedes(pinned: false, priority: 0, rank: 1, offset: 1,
                               otherPinned: true, otherPriority: 0, otherRank: 1, otherOffset: 0,
                               instant: true, otherInstant: false),
                     "a pinned raw torrent still yields to an instant row after an instant episode")
        precondition(P.precedes(pinned: false, priority: 3, rank: 1, offset: 1,
                               otherPinned: false, otherPriority: 0, otherRank: 100_000, otherOffset: 0,
                               instant: false, otherInstant: false),
                     "between raw torrents the chosen release still leads")
        precondition(!P.precedes(pinned: false, priority: 0, rank: 1, offset: 1,
                                otherPinned: false, otherPriority: 0, otherRank: 1, otherOffset: 0,
                                languageCompatible: false, otherLanguageCompatible: true,
                                instant: true, otherInstant: false),
                     "the chosen audio language still comes first")
        precondition(P.meetsFloor(resolution: 1080, floor: 1080) && P.meetsFloor(resolution: 2160, floor: 1080)
                     && !P.meetsFloor(resolution: 720, floor: 1080) && P.meetsFloor(resolution: 480, floor: nil)
                     && P.meetsFloor(resolution: 0, floor: 0),
                     "the floor is the chosen resolution or better; no recorded resolution means no floor")
        let paths = ["app/SourcesTV/TVPlayerView.swift", "app/SourcesiOS/iOSDetailView.swift", "app/SourcesiOS/iOSBatchDownloadCoordinator.swift", "app/SourcesiOS/iOSRootView.swift"]
        for path in paths {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            let minimum = path.contains("BatchDownload") ? 2 : 3
            precondition(source.components(separatedBy: "preserveChosenRelease: true").count >= minimum,
                         "both advance/preload or winner/fallback paths must preserve choice: \(path)")
        }
        let detail = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        precondition(detail.contains("playWithAddon:") && detail.contains("downloadWithAddon:"))
        precondition(detail.components(separatedBy: "sourceAddon: sourceOrigin?.addon").count >= 3 && detail.contains("initialSourceAddon: launch.sourceAddon"))
        let playPath = detail.components(separatedBy: "struct iOSEpisodeStreams:").last!
            .components(separatedBy: "private func play(").last!
            .components(separatedBy: "private func downloadStream").first!
        precondition(!playPath.contains("SeriesSourceSticky.record(seriesKey: meta.id, addon: sourceAddon")
                     && !playPath.contains("SeriesSourceSticky.record(seriesKey: meta.id, addon: sourceOrigin?.addon"),
                     "launch cannot persist a source before accepted playback")
        // Every automatic binge lane ranks with the watched source class: prepare, the cold advance, the
        // preload, the episode panel and the Continue Watching resolver. Fresh picks and downloads never do.
        let tvPlayer = try String(contentsOfFile: paths[0], encoding: .utf8)
        precondition(tvPlayer.components(separatedBy: "keepInstantSource: choice?.keepsInstantSource == true").count >= 3
                     && tvPlayer.components(separatedBy: "strictEpisode: true").count >= 3
                     && tvPlayer.contains("keepInstantSource: keepInstantSource,"),
                     "tvOS cold advance and preload keep the watched source class")
        precondition(detail.contains("keepInstantSource: preserveChosenRelease && choice.keepsInstantSource")
                     && detail.contains("keepInstantSource: choice.keepsInstantSource,"),
                     "iOS Continue Watching resolver and detail advance keep the watched source class")
        let preparer = try String(contentsOfFile: "app/SourcesiOS/iOSNextEpisodePreparer.swift", encoding: .utf8)
        let panel = try String(contentsOfFile: "app/SourcesTV/TVEpisodePanel.swift", encoding: .utf8)
        precondition(preparer.contains("strictEpisode: true") && panel.contains("strictEpisode: true")
                     && detail.contains("strictEpisode: preserveChosenRelease")
                     && detail.contains("strictEpisode: true")
                     && preparer.contains("requireInstant: choice.keepsInstantSource")
                     && preparer.contains("keepInstantSource: choice.keepsInstantSource")
                     && panel.contains("keepInstantSource: choice.keepsInstantSource"),
                     "the next-episode preparer and the tvOS episode panel keep the watched source class")
        let batch = try String(contentsOfFile: paths[2], encoding: .utf8)
        precondition(!batch.contains("keepInstantSource"), "downloads are not binge picks")
        precondition(batch.contains("sticky: job.sticky"))
        precondition(batch.contains("let downloadCandidates = candidates.filter { job.downloadOwner.allows($0) }"),
                     "batch candidates must retain the captured download owner")
        precondition(batch.contains("iOSResolveRankedEpisodeCandidate(\n            downloadCandidates, episode: ep"),
                     "the selected index must belong to the owner-filtered candidate list")
        precondition(batch.contains("downloadCandidates.dropFirst(selected.index + 1)"),
                     "transfer retry must use that same list and not resurrect earlier resolution failures")
        print("PASS production release priority/comparator, quality floor, provenance wiring, binge/preload/CW/batch fallback opt-in")
    }
}
