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
        // Automatic next-episode order: after the chosen audio language, the watched add-on and release lead the
        // watched source class, the viewer's pin and the generic rank. Android ranks in the same order.
        func automatic(_ a: (language: Bool, instant: Bool, pinned: Bool, watched: Bool, rank: Int, offset: Int),
                       _ b: (language: Bool, instant: Bool, pinned: Bool, watched: Bool, rank: Int, offset: Int)) -> Bool {
            P.precedesAutomatic(languageCompatible: a.language, instant: a.instant, pinned: a.pinned, watched: a.watched,
                                rank: a.rank, offset: a.offset, otherLanguageCompatible: b.language,
                                otherInstant: b.instant, otherPinned: b.pinned, otherWatched: b.watched,
                                otherRank: b.rank, otherOffset: b.offset)
        }
        precondition(automatic((true, true, false, true, 1, 3), (true, true, false, false, 100_000, 0)),
                     "the watched release beats any generic cache, tier or quality score")
        precondition(automatic((true, true, false, false, 2, 1), (true, true, false, false, 1, 0)),
                     "without the watched release the generic rank decides")
        precondition(automatic((true, true, false, true, 1, 1), (true, true, true, false, 1, 0)),
                     "the watched release leads the viewer's pin on another add-on")
        precondition(automatic((true, true, true, false, 1, 1), (true, true, false, false, 100_000, 0)),
                     "the viewer's pin leads the fallback")
        precondition(automatic((true, false, false, true, 1, 1), (true, true, false, false, 100_000, 0)),
                     "the watched release leads as a hash of unknown cache state; the resolver proves its debrid link")
        precondition(automatic((true, true, false, false, 1, 1), (true, false, true, false, 100_000, 0)),
                     "after a non-P2P episode a non-P2P row beats a pinned raw torrent outside the watched release")
        precondition(automatic((true, false, false, false, 1, 1), (false, true, true, true, 100_000, 0)),
                     "the chosen audio language comes first")
        precondition(automatic((true, true, false, true, 1, 0), (true, true, false, true, 1, 1)),
                     "ties keep list order")
        precondition(P.isWatchedRelease(addon: "aiostreams", bingeGroup: "rel-A", signatureMatches: false,
                                        watchedAddon: "AIOStreams", watchedRelease: "rel-A", unhealthy: false)
                     && !P.isWatchedRelease(addon: "Other", bingeGroup: "rel-A", signatureMatches: true,
                                            watchedAddon: "AIOStreams", watchedRelease: "rel-A", unhealthy: false)
                     && !P.isWatchedRelease(addon: "AIOStreams", bingeGroup: "rel-B", signatureMatches: true,
                                            watchedAddon: "AIOStreams", watchedRelease: "rel-A", unhealthy: false),
                     "a known release is the watched add-on's row in that opaque release, never a signature match")
        precondition(P.isWatchedRelease(addon: "Any", bingeGroup: "rel-A", signatureMatches: false,
                                        watchedAddon: nil, watchedRelease: "rel-A", unhealthy: false),
                     "with no watched add-on the opaque release alone identifies it")
        precondition(P.isWatchedRelease(addon: "AIOStreams", bingeGroup: nil, signatureMatches: true,
                                        watchedAddon: "aiostreams", watchedRelease: nil, unhealthy: false)
                     && !P.isWatchedRelease(addon: "AIOStreams", bingeGroup: nil, signatureMatches: false,
                                            watchedAddon: "AIOStreams", watchedRelease: nil, unhealthy: false)
                     && !P.isWatchedRelease(addon: "Other", bingeGroup: nil, signatureMatches: true,
                                            watchedAddon: "AIOStreams", watchedRelease: nil, unhealthy: false),
                     "with no release, the watched add-on's row with the watched signature stands in for it")
        precondition(!P.isWatchedRelease(addon: "AIOStreams", bingeGroup: "rel-A", signatureMatches: true,
                                         watchedAddon: "AIOStreams", watchedRelease: "rel-A", unhealthy: true),
                     "a provider that just failed holds no release")
        precondition(P.meetsFloor(resolution: 1080, floor: 1080) && P.meetsFloor(resolution: 2160, floor: 1080)
                     && !P.meetsFloor(resolution: 720, floor: 1080) && P.meetsFloor(resolution: 480, floor: nil)
                     && P.meetsFloor(resolution: 0, floor: 0),
                     "the floor is the chosen resolution or better; no recorded resolution means no floor")
        let paths = ["app/SourcesTV/TVPlayerView.swift", "app/SourcesiOS/iOSDetailView.swift", "app/SourcesiOS/iOSBatchDownloadCoordinator.swift", "app/SourcesiOS/iOSRootView.swift"]
        for path in paths where !path.contains("BatchDownload") {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            precondition(source.components(separatedBy: "preserveChosenRelease: true").count >= 3,
                         "both advance/preload or winner/fallback paths must preserve choice: \(path)")
        }
        let detail = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        precondition(detail.contains("playWithAddon:") && detail.contains("downloadWithAddon:"))
        precondition(detail.components(separatedBy: "sourceAddon: launchOrigin?.addon").count >= 4
                     && detail.components(separatedBy: "sourceInstallation: launchOrigin.flatMap").count >= 4
                     && detail.contains("launchOrigin = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups)")
                     && detail.contains("initialSourceAddon: launch.sourceAddon"))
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
                     && tvPlayer.contains("keepInstantSource: keepInstantSource,"),
                     "tvOS cold advance and preload keep the watched source class")
        // One pin per automatic lane, so reverting any single lane to the non-strict ranking fails on its own.
        func section(_ text: String, from start: String, to end: String) -> String {
            guard let tail = text.components(separatedBy: start).dropFirst().first else { return "" }
            return tail.components(separatedBy: end).first ?? ""
        }
        let tvColdAdvance = section(tvPlayer, from: "// Keep this in lockstep with resolvePreloadedEpisode.",
                                    to: "let hint = episodeHint(for: newMeta)")
        precondition(tvColdAdvance.contains("qualityFloor: choice?.resolution,")
                     && tvColdAdvance.contains("keepInstantSource: choice?.keepsInstantSource == true,")
                     && tvColdAdvance.contains("strictEpisode: true,"),
                     "the tvOS cold end-of-episode advance ranks through the strict automatic order")
        let tvPreload = section(tvPlayer, from: "Preload of the NEXT episode is an",
                                to: "for candidate in candidates where")
        precondition(tvPreload.contains("keepInstantSource: keepInstantSource,")
                     && tvPreload.contains("strictEpisode: true,"),
                     "the tvOS next-episode preload ranks through the strict automatic order")
        let applePlayer = try String(contentsOfFile: "app/Sources/PlayerScreen.swift", encoding: .utf8)
        for (name, player) in [("tvOS", tvPlayer), ("iOS and macOS", applePlayer)] {
            let failover = section(player, from: "private func failoverPick(", to: "\n    }\n")
            precondition(failover.contains("qualityFloor: choice.resolution,")
                         && failover.contains("keepInstantSource: keepInstant, strictEpisode: true,"),
                         "\(name) mid-play failover of a series ranks through the strict automatic order")
            // The first frame anchors the binge to the source on screen: its add-on, release, label and picture.
            let anchor = section(player, from: "private func rememberWatchedSourceClass(seriesKey key: String) {",
                                 to: "invalidate")
            precondition(anchor.contains("let stream = currentStream")
                         && anchor.contains("seriesKey: key, watchedClass: observed, explicit: currentPickWasExplicit,")
                         && anchor.contains("decodedResolution: capped(decoded), labelResolution: capped(label), addon: origin?.addon")
                         && anchor.contains("let first = currentPickWasExplicit || curSourceStream == watchedFile?.row ? nil : watchedFile\n")
                         && anchor.contains("bingeGroup: stream?.behaviorHints?.bingeGroup")
                         && anchor.contains("installation: origin?.installation")
                         && anchor.contains("displayedHeight: (summary?.height).map { min($0, lines ?? $0) }"),
                         "\(name) anchors the series to its actual installation, release and measured picture")
            precondition(anchor.contains("seriesItemAnchored = origin != nil")
                         && player.contains("WatchedRelease.mountedOrigin("),
                         "\(name) records only a proven scoped mount after its first frame")
            let untried = section(player, from: "private func nextUntriedStream()", to: "let remaining =")
            precondition(untried.contains("guard let key = seriesStickyKey")
                         && untried.contains("seriesItemAnchored || decodedQualityGateApplies")
                         && untried.contains("origin.installation == choice.installation")
                         && untried.contains("let target = pendingAdvance?.meta ?? curMeta")
                         && untried.contains("let audioCheck = target.map")
                         && untried.contains("let repairing = pendingAdvance == nil && (seriesItemAnchored || recoveringWatchedRelease)")
                         && untried.contains("watching: repairing ? currentStream : nil")
                         && untried.contains("proof.groups(currentSourceGroups, directOnly: true, advancing: pendingAdvance != nil,")
                         && untried.contains("audioCheck: audioCheck, audioFileHost: SourceIndexContract.isPublicPooledHost,")
                         && untried.contains("matchesTarget: { s in")
                         && untried.contains("!languageRejectedStreams.contains(s.id)")
                         && !failover.contains("StreamRanking.best("),
                         "\(name) requires a current scoped mount even before first frame and never uses an unscoped fallback")
            // A file that only has another language goes on in a copy of its own. The remembered language stays.
            let played = section(player, from: "private var playedOtherLanguage: String? {", to: "\n    }\n")
            let hop = section(player, from: "private func hopToNextSource(", to: "\n    }\n")
            precondition(played.contains("pendingAdvance == nil, !SourcePreferences.reading.preferredAudioOnly")
                         && played.contains("seriesItemAnchored ? BingeAudioContinuityPolicy.canonical(captureSelectedAudioChoice()?.language)")
                         && played.contains("recoveringWatchedRelease ? copyLanguage : nil")
                         && untried.components(separatedBy: "return nextUntriedStream(heard: nil)").first?
                            .contains("if let heard = playedOtherLanguage, let stream = nextUntriedStream(heard: heard) { return (stream, heard) }") == true
                         && !played.contains("recordAudio(")
                         && hop.contains("let (stream, otherLanguage) =")
                         && hop.contains("copyAudio = otherLanguage.map")
                         && player.contains("heard: copyLanguage) else {")
                         && player.contains("if explicit { copyAudio = nil }"),
                         "\(name) opens a copy in the language that was playing without storing it")
            precondition(player.contains("nativeUsenetLease?.isClosed == true")
                         && player.contains("waitGeneration ==") && player.contains("waitEpisode =="),
                         "\(name) retires closed local leases and stale lookup waits")
            precondition(player.components(separatedBy: "seriesItemAnchored = false").count
                         == player.components(separatedBy: "currentPickWasExplicit = ").count,
                         "\(name) clears the first-frame anchor mark at every load start")
        }
        precondition(detail.contains("keepInstantSource: preserveChosenRelease && choice.keepsInstantSource")
                     && detail.contains("keepInstantSource: choice.keepsInstantSource,"),
                     "iOS Continue Watching resolver and detail advance keep the watched source class")
        let preparer = try String(contentsOfFile: "app/SourcesiOS/iOSNextEpisodePreparer.swift", encoding: .utf8)
        let panel = try String(contentsOfFile: "app/SourcesTV/TVEpisodePanel.swift", encoding: .utf8)
        precondition(preparer.contains("strictEpisode: true") && panel.contains("strictEpisode: true")
                     && detail.contains("strictEpisode: preserveChosenRelease")
                     && detail.contains("strictEpisode: true")
                     && preparer.contains("EpisodePreparationSelection(best)")
                     && !preparer.contains("iOSResolveRankedEpisodeCandidate(")
                     && preparer.contains("keepInstantSource: choice.keepsInstantSource")
                     && panel.contains("keepInstantSource: choice.keepsInstantSource"),
                     "the next-episode preparer and the tvOS episode panel keep the watched source class")
        let batch = try String(contentsOfFile: paths[2], encoding: .utf8)
        precondition(!batch.contains("keepInstantSource"), "downloads are not binge picks")
        let policy = try String(contentsOfFile: "app/SourcesShared/DownloadSourcePolicy.swift", encoding: .utf8)
        precondition(batch.contains("let candidates = DownloadSourcePolicy.ranked(groups, continuity: job.continuity")
                     && batch.contains("sticky: job.sticky")
                     && policy.contains("sticky: sticky,")
                     && policy.contains("preserveChosenRelease: sticky != nil")
                     && policy.contains("strictEpisode: sticky != nil"))
        precondition(batch.contains("guard let ep, job.downloadOwner.isCurrent, let index = candidates.firstIndex(where: {")
                     && batch.contains("job.downloadOwner.allows($0) && DownloadSourcePolicy.permits($0, episode: ep, minimum: job.minimum)")
                     && batch.contains("DownloadSourcePolicy.permits(selected.stream, episode: ep, minimum: job.minimum, resolved: selected.url)")
                     && batch.contains("let first = candidates[index]"),
                     "the initial candidate must retain the captured download owner")
        precondition(batch.contains("iOSResolveRankedEpisodeCandidate(\n            [first], episode: ep"),
                     "a resolution miss cannot authorize another row")
        precondition(batch.contains("BatchDownloadMirror.find(for: best, in: candidates.dropFirst(index + 1)")
                     && batch.contains("plan.owner.allows(plan.alternate)"),
                     "only a verified mirror after the ranked selection can retry for the original owner")
        print("PASS production release priority/comparator, quality floor, provenance wiring, binge/preload/CW/batch fallback opt-in")
    }
}
