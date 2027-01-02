import Foundation

// SeriesStickyFixtureSupport supplies the explicit MainActor/RAM collaborators.

@main enum BingeLanguageContinuityTests {
    @MainActor static func main() async throws {
        typealias P = BingeAudioContinuityPolicy
        precondition(P.canonical(" ENG ") == "en")
        precondition(P.canonical("en-US") == "en")
        precondition(P.canonical("fre") == "fr")
        precondition(P.canonical("unknown") == nil)
        precondition(P.inventoryLacksDesired(["fre", "jpn"], desired: "eng"))
        precondition(!P.inventoryLacksDesired(["eng", "jpn"], desired: "en"))
        precondition(!P.inventoryLacksDesired(["fre", "und"], desired: "en"))
        precondition(!P.inventoryLacksDesired([], desired: "en"))
        precondition(!P.inventoryLacksDesired([""], desired: "en"))
        let knownRelease = SeriesSourceSticky.Snapshot(seriesKey: "series", profile: "p",
            addon: "add", bingeGroup: "release", audioLanguage: nil, resolution: 1080, installation: "install")
        precondition(knownRelease.matchesRelease(installation: "install", group: "release"))
        precondition(!knownRelease.matchesRelease(installation: "other", group: "release"))
        precondition(!knownRelease.matchesRelease(installation: "install", group: nil))
        precondition(!knownRelease.matchesRelease(installation: "install", group: "different"))
        precondition(P.maximumRejectedSources == 3)
        precondition(P.shouldRetry(newlyRejected: true, rejectedCount: 1))
        precondition(P.shouldRetry(newlyRejected: true, rejectedCount: 2))
        precondition(!P.shouldRetry(newlyRejected: true, rejectedCount: 3))
        precondition(!P.shouldRetry(newlyRejected: false, rejectedCount: 1))
        precondition(!P.shouldRetry(newlyRejected: false, rejectedCount: 0))
        // Production first-frame gate: a frame can beat the asynchronous audio topology by 9 ms.
        // Empty discovery may never publish progress/watch, and an actual untagged row is different.
        var inventory = BingeAudioInventoryAdmission<String>()
        precondition(inventory.evaluate(owner: "mix", languages: [], desired: "en", now: 0) == .waiting)
        precondition(!inventory.mixWaitElapsed(owner: "mix", now: 2.9))
        precondition(inventory.mixWaitElapsed(owner: "mix", now: 3))
        precondition(inventory.evaluate(owner: "mix", languages: ["en", "eng"], desired: "en", now: 3,
            requireKnownMatch: true, selectingMix: true) == .waiting)
        precondition(inventory.requestSelection(owner: "mix", id: 2))
        precondition(inventory.mixWaitElapsed(owner: "mix", now: 3.01))
        precondition(!inventory.mixWaitElapsed(owner: "replacement", now: 3.01))
        var stalled = inventory
        precondition(stalled.evaluate(owner: "mix", languages: ["en", "eng"], desired: "en", now: 6,
            requireKnownMatch: true, selectingMix: true) == .unavailable)
        precondition(inventory.evaluate(owner: "mix", languages: ["en", "eng"], desired: "en", now: 3.1,
            requireKnownMatch: true, selectedLanguage: "eng") == .accepted)
        precondition(inventory.evaluate(owner: "replacement", languages: [], desired: "en", now: 9) == .waiting)
        precondition(!inventory.mixWaitElapsed(owner: "replacement", now: 9.1))

        precondition(inventory.evaluate(owner: "E27-old", languages: [], desired: "en", now: 100) == .waiting)
        precondition(!inventory.permitsCommit(owner: "E27-old"))
        precondition(inventory.evaluate(owner: "E27-old", languages: ["fre", "jpn"], desired: "en", now: 100.009) == .mismatch)
        precondition(!inventory.permitsCommit(owner: "E27-old"), "late French topology cannot commit the first frame")
        precondition(inventory.evaluate(owner: "E27-replacement", languages: [], desired: "en", now: 101) == .waiting)
        precondition(!inventory.permitsCommit(owner: "E27-old"), "retired topology cannot admit a replacement")
        precondition(inventory.evaluate(owner: "E27-replacement", languages: ["eng", "jpn"], desired: "en", now: 101.2) == .accepted)
        precondition(inventory.permitsCommit(owner: "E27-replacement"))
        for route in ["home", "recovery"] {
            precondition(inventory.evaluate(owner: route, languages: ["eng", "hin"], desired: "hi", now: 100) == .accepted)
            precondition(inventory.evaluate(owner: route, languages: ["eng"], desired: "hi", now: 101) == .mismatch)
            precondition(!inventory.permitsCommit(owner: route))
            precondition(inventory.evaluate(owner: route + "-late", languages: [], desired: "hi", now: 102) == .waiting)
            precondition(inventory.evaluate(owner: route + "-late", languages: [], desired: "hi", now: 105) == .unavailable)
            let parked = route + "-parked"
            var effects = 0
            for (time, tags) in [(100.0, [String]()), (100.2, []), (100.4, ["fra"])] {
                _ = inventory.evaluate(owner: parked, languages: tags, desired: "hi", now: time)
                if inventory.permitsCommit(owner: parked) { effects += 1 }
            }
            precondition(effects == 0, "a parked frame, duration, then wrong tracks cannot start playback")
            precondition(inventory.evaluate(owner: parked + "-good", languages: [], desired: "hi", now: 101) == .waiting)
            precondition(inventory.evaluate(owner: parked + "-good", languages: ["eng", "hin"], desired: "hi", now: 101.2) == .accepted)
            precondition(inventory.permitsCommit(owner: parked + "-good") && !inventory.permitsCommit(owner: parked))
        }
        precondition(inventory.evaluate(owner: "untagged", languages: [""], desired: "en", now: 102) == .accepted)
        precondition(inventory.evaluate(owner: "unlabelled", languages: ["und"], desired: "en", now: 103, requireKnownMatch: true) == .waiting)
        precondition(!inventory.permitsCommit(owner: "unlabelled"))
        precondition(inventory.evaluate(owner: "unlabelled", languages: ["eng"], desired: "en", now: 104,
                                        requireKnownMatch: true, selectedLanguage: "eng") == .accepted)
        // An exact successor from the viewer's release doesn't have to prove a missing
        // language twice. It still needs a real audio track under the current load.
        for desired in ["en", "und"] {
            for tag in ["", "unknown", "und", "mul", "zxx"] {
                let id = "installed-\(desired)-\(tag)"
                precondition(inventory.evaluate(owner: id, languages: [], desired: desired, now: 1,
                    requireKnownMatch: true, verifiedMember: true) == .waiting)
                precondition(!inventory.permitsCommit(owner: id))
                precondition(inventory.evaluate(owner: id, languages: [tag], desired: desired, now: 1.01,
                    requireKnownMatch: true, selectedLanguage: tag, verifiedMember: true) == .accepted)
                precondition(inventory.permitsCommit(owner: id))
            }
        }
        precondition(inventory.evaluate(owner: "unknown-to-known", languages: ["eng", "fre"], desired: "und",
            now: 3, requireKnownMatch: true, selectedLanguage: "fre", verifiedMember: true) == .accepted)
        precondition(inventory.evaluate(owner: "mixed", languages: ["jpn", "und"], desired: "en",
            now: 3, requireKnownMatch: true, selectedLanguage: "und", verifiedMember: true) == .accepted)
        precondition(inventory.evaluate(owner: "stay-specific", languages: ["eng", "und"], desired: "en",
            now: 3, requireKnownMatch: true, selectedLanguage: "und", verifiedMember: true) == .waiting)
        precondition(inventory.evaluate(owner: "stay-specific", languages: ["eng", "und"], desired: "en",
            now: 3.1, requireKnownMatch: true, selectedLanguage: "eng", verifiedMember: true) == .accepted)
        precondition(inventory.evaluate(owner: "no-sound", languages: [], desired: "und", now: 3,
            requireKnownMatch: true, verifiedMember: true) == .waiting)
        precondition(inventory.evaluate(owner: "no-sound", languages: [], desired: "und", now: 6.1,
            requireKnownMatch: true, verifiedMember: true) == .unavailable)
        precondition(inventory.evaluate(owner: "other", languages: ["fre"], desired: "en", now: 4,
            requireKnownMatch: true, selectedLanguage: "fre", verifiedMember: true) == .mismatch)
        precondition(inventory.evaluate(owner: "unknown-unrelated", languages: ["und"], desired: "und", now: 3,
            requireKnownMatch: true, selectedLanguage: "und") == .waiting)
        precondition(!inventory.permitsCommit(owner: "stay-specific"))
        // A valid track list is not confirmation of the playing track. A delayed/no-op
        // engine switch must never admit the wrong dub or dispatch the same request twice.
        precondition(inventory.evaluate(owner: "dual", languages: ["spa", "eng"], desired: "en", now: 104,
                                        requireKnownMatch: true, selectedLanguage: "spa") == .waiting)
        precondition(!inventory.permitsCommit(owner: "dual"))
        precondition(inventory.requestSelection(owner: "dual", id: 7))
        precondition(!inventory.requestSelection(owner: "dual", id: 7))
        precondition(inventory.evaluate(owner: "dual", languages: ["spa", "eng"], desired: "en", now: 104.1,
                                        requireKnownMatch: true, selectedLanguage: "eng") == .accepted)
        precondition(inventory.permitsCommit(owner: "dual"))
        precondition(inventory.evaluate(owner: "no-op", languages: ["spa", "eng"], desired: "en", now: 104,
                                        requireKnownMatch: true, selectedLanguage: "spa") == .waiting)
        precondition(!inventory.requestSelection(owner: "dual", id: 7))
        precondition(inventory.requestSelection(owner: "no-op", id: 7))
        precondition(inventory.evaluate(owner: "no-op", languages: ["spa", "eng"], desired: "en", now: 107,
                                        requireKnownMatch: true, selectedLanguage: "spa") == .unavailable)
        precondition(!inventory.permitsCommit(owner: "no-op"))
        precondition(inventory.evaluate(owner: "wrong", languages: ["fra"], desired: "en", now: 105, requireKnownMatch: true) == .mismatch)
        precondition(inventory.evaluate(owner: "missing", languages: ["fra", "und"], desired: "en", now: 106, requireKnownMatch: true) == .waiting)
        precondition(inventory.evaluate(owner: "missing", languages: ["und"], desired: "en", now: 109, requireKnownMatch: true) == .unavailable)
        precondition(!inventory.permitsCommit(owner: "missing"))
        precondition(inventory.evaluate(owner: "no-inventory", languages: [], desired: "en", now: 103) == .waiting)
        precondition(inventory.evaluate(owner: "no-inventory", languages: [], desired: "en", now: 105.999) == .waiting)
        precondition(inventory.evaluate(owner: "no-inventory", languages: [], desired: "en", now: 106) == .unavailable)
        precondition(!inventory.permitsCommit(owner: "no-inventory"), "bounded missing topology retries; it is not fabricated unknown audio")
        for explicit in [false, true] {
            for resume in [false, true] {
                for accepted in [false, true] {
                    precondition(P.shouldRecordManualSource(explicit: explicit, resume: resume, accepted: accepted)
                                 == (explicit && !resume && accepted))
                }
            }
        }

        // Randomly named RAM profiles; UserDefaults is the shared in-memory fixture, not Foundation's store.
        let profileA = UUID(), profileB = UUID(), series = "fixture-series"
        defer {
            for profile in [profileA, profileB] {
                UserDefaults.standard.removeObject(forKey: "stremiox.seriesSourceSticky.\(profile.uuidString)")
            }
        }
        ProfileStore.shared.activeID = profileA
        SeriesSourceSticky.record(seriesKey: series, addon: "Actual source group", bingeGroup: "opaque-pack")
        SeriesSourceSticky.recordAudio(seriesKey: series, language: "eng")
        let first = SeriesSourceSticky.snapshot(for: series)
        precondition(first.addon == "Actual source group" && first.audioLanguage == "en")
        // Live capture belongs to the owner, but the immutable value and TaskLocal transport must
        // remain usable by a detached worker without touching ProfileStore or hopping to main.
        let transported = await Task.detached { [first] in
            SeriesSourceSticky.$resolvingChoice.withValue(first) {
                SeriesSourceSticky.resolvingChoice
            }
        }.value
        precondition(transported == first, "detached work receives only the checked immutable choice")
        let warm = await SeriesSourceSticky.$resolvingChoice.withValue(first) {
            await Task.yield()
            return SeriesSourceSticky.snapshot(for: series)
        }
        precondition(warm == first, "prepare and admission share frozen choice")
        SeriesSourceSticky.recordAudio(seriesKey: series, language: "jpn")
        // Persistence must finish in this owner turn; no deferred writer may race a profile switch.
        let savedA = try JSONDecoder().decode([String: SeriesSourceSticky.Choice].self,
            from: UserDefaults.standard.data(forKey: "stremiox.seriesSourceSticky.\(profileA.uuidString)")!)
        precondition(savedA[series]?.audioLanguage == "ja" && savedA[series]?.addon == first.addon)
        precondition(SeriesSourceSticky.snapshot(for: series) != warm, "manual audio change retires prepared source")
        precondition(SeriesSourceSticky.preference(for: series)?.addon == first.addon,
                     "audio change must not learn automatic source provenance")
        ProfileStore.shared.activeID = profileB
        precondition(SeriesSourceSticky.snapshot(for: series).audioLanguage == nil)
        let otherProfile = SeriesSourceSticky.$resolvingChoice.withValue(first) {
            SeriesSourceSticky.snapshot(for: series)
        }
        precondition(otherProfile.profile == profileB.uuidString && otherProfile.addon == nil,
                     "frozen choice cannot cross profiles")
        SeriesSourceSticky.record(seriesKey: series, addon: "Profile B source", bingeGroup: "profile-b-pack")
        let savedB = try JSONDecoder().decode([String: SeriesSourceSticky.Choice].self,
            from: UserDefaults.standard.data(forKey: "stremiox.seriesSourceSticky.\(profileB.uuidString)")!)
        precondition(savedB[series]?.addon == "Profile B source" && savedB[series]?.audioLanguage == nil,
                     "same-turn profile edit persists only in its own namespace")
        ProfileStore.shared.activeID = profileA
        precondition(SeriesSourceSticky.snapshot(for: series).audioLanguage == "ja")
        precondition(SeriesSourceSticky.preference(for: series)?.addon == first.addon,
                     "another profile's synchronous write must not change this profile's cached choice")
        let old = Data(#"{"addon":"legacy","bingeGroup":"old-pack","ts":0}"#.utf8)
        let decoded = try JSONDecoder().decode(SeriesSourceSticky.Choice.self, from: old)
        precondition(decoded.addon == "legacy" && decoded.audioLanguage == nil,
                     "old source-only preferences remain decodable")
        precondition(decoded.watchedClass == nil, "old preferences decode with no watched source class")

        func captureEdition(_ explicit: Bool, install: String = "local", group: String = "cut",
                            grade: String? = nil, team: String? = nil) -> SeriesSourceSticky.Snapshot {
            SeriesSourceSticky.recordWatchedClass(seriesKey: "edition", watchedClass: .instant, explicit: explicit,
                decodedResolution: 1080, addon: "Same", bingeGroup: group, installation: install,
                displayedHeight: 1080, sourceGrade: grade, releaseTeamKey: team)
            return SeriesSourceSticky.currentSnapshot(for: "edition")
        }
        let firstEdition = captureEdition(true, grade: "bluRay", team: "team")
        precondition(firstEdition.sourceGrade == "bluRay" && firstEdition.releaseTeamKey == "team")
        precondition(captureEdition(false) == firstEdition, "a sparse automatic sibling cannot wash out the watched edition")
        precondition(captureEdition(false, grade: "remux").releaseTeamKey == "team" && !SeriesSourceSticky.admits(firstEdition))
        precondition(captureEdition(true).releaseTeamKey == nil, "an explicit pick resets the old team")
        _ = captureEdition(true, grade: "bluRay", team: "team")
        precondition(captureEdition(false, group: "other").sourceGrade == nil)
        _ = captureEdition(true, grade: "bluRay", team: "team")
        precondition(captureEdition(false, install: "other").releaseTeamKey == nil)

        // Owner rule, source class: the class of the episode being watched is recorded at its accepted first
        // frame and feeds automatic ranking. Only a raw torrent served peer to peer is P2P.
        typealias W = SeriesSourceSticky.WatchedClass
        precondition(SeriesSourceSticky.watchedClass(isTorrent: false, debridResolved: false, servedByTorrentEngine: false) == .instant,
                     "debrid links, usenet, media servers and direct HTTP are instant")
        precondition(SeriesSourceSticky.watchedClass(isTorrent: true, debridResolved: true, servedByTorrentEngine: false) == .instant,
                     "a raw torrent the debrid service resolved is instant")
        precondition(SeriesSourceSticky.watchedClass(isTorrent: true, debridResolved: false, servedByTorrentEngine: false) == .peerToPeer)
        precondition(SeriesSourceSticky.watchedClass(isTorrent: false, debridResolved: false, servedByTorrentEngine: true) == .peerToPeer,
                     "the local torrent engine serving the file is P2P whatever the row looked like")
        for existing in [nil, W.instant, W.peerToPeer] {
            for observed in [W.instant, W.peerToPeer] {
                for explicit in [false, true] {
                    let expected = existing != observed && (explicit || existing == nil || observed == .instant)
                    precondition(SeriesSourceSticky.shouldRecordWatchedClass(observed, existing: existing, explicit: explicit) == expected,
                                 "an automatic pick never moves an instant series to P2P; a viewer's pick or a first record does")
                }
            }
        }
        let observedSeries = "fixture-decoded-series"
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: observedSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 1080, addon: "Source", bingeGroup: "pack"))
        let observed = SeriesSourceSticky.snapshot(for: observedSeries)
        precondition(observed.resolution == 1080 && observed.addon == "Source" && observed.bingeGroup == "pack",
                     "an unlabeled automatic launch captures the actual watched source and resolution")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: observedSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 720, addon: "source", bingeGroup: "pack")
            && SeriesSourceSticky.admits(observed), "the same watched release never lowers its floor automatically")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: observedSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 2160)
            && SeriesSourceSticky.admits(observed), "the floor never rises from a source that was not anchored")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: observedSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 2160, addon: "Source", bingeGroup: "pack")
            && SeriesSourceSticky.snapshot(for: observedSeries).resolution == 2160,
            "the same watched release raises its floor from its decoded picture")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: observedSeries, watchedClass: .instant,
            explicit: true, decodedResolution: 720)
            && SeriesSourceSticky.snapshot(for: observedSeries).resolution == 720,
            "the viewer may choose a lower resolution and replace a misleading label")

        // ADV-1: binge follows what is on screen. A manual pick of X/RX followed by an automatic start that
        // lands on Y/RY (Watch Now, Random Episode, Up Next) re-anchors to Y/RY at its accepted first frame,
        // with Y's class and real resolution. A stale manual pick never steers the binge away from it.
        let anchorSeries = "fixture-anchor-series"
        SeriesSourceSticky.record(seriesKey: anchorSeries, addon: "X", bingeGroup: "RX", resolution: 1080)
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: true, decodedResolution: 1080, addon: "X", bingeGroup: "RX"))
        let manualAnchor = SeriesSourceSticky.currentSnapshot(for: anchorSeries)
        precondition(manualAnchor.addon == "X" && manualAnchor.bingeGroup == "RX" && manualAnchor.resolution == 1080
                     && manualAnchor.keepsInstantSource, "fixture: the manual pick is the anchor")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 2160, addon: "Y", bingeGroup: "RY"),
            "an automatic start on another source changes the anchor")
        let autoAnchor = SeriesSourceSticky.currentSnapshot(for: anchorSeries)
        precondition(autoAnchor.addon == "Y" && autoAnchor.bingeGroup == "RY" && autoAnchor.resolution == 2160
                     && autoAnchor.keepsInstantSource && !SeriesSourceSticky.admits(manualAnchor),
                     "the automatic start re-anchors the add-on, release and floor to what is on screen")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 1080, addon: "Y", bingeGroup: "RY")
            && SeriesSourceSticky.admits(autoAnchor), "the re-anchored release keeps its floor on a lower automatic decode")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .peerToPeer,
            explicit: false, decodedResolution: 720, addon: "Z", bingeGroup: nil),
            "an automatic start on a third source re-anchors again")
        let thirdAnchor = SeriesSourceSticky.currentSnapshot(for: anchorSeries)
        precondition(thirdAnchor.addon == "Z" && thirdAnchor.bingeGroup == nil && thirdAnchor.resolution == 720
                     && thirdAnchor.watchedClass == .peerToPeer,
                     "the new anchor drops the old release and takes the watched class and real resolution")
        // The floor is the picture actually watched, never above the anchor's own label, so the release that
        // is playing stays admissible (by label) and passes the decoded check (by picture) on the next episode.
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, labelResolution: 1080, addon: "W", bingeGroup: "RW")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).addon == "W"
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 720,
            "an automatic new anchor with unknown dimensions keeps the watched floor rather than its higher label")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 1080, labelResolution: 1080, addon: "T", bingeGroup: "RT")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 1080,
            "fixture: an automatic new anchor at a real 1080 raises the floor to it")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 1080, labelResolution: 2160, addon: "S", bingeGroup: "RS")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).addon == "S"
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 1080,
            "an automatic fallback labelled 2160 that decodes 1080 anchors the 1080 actually watched")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 1080, labelResolution: 2160, addon: "S", bingeGroup: "RS")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 1080,
            "the same mislabelled release keeps the 1080 floor its next episode decodes at")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 720, labelResolution: 1080, addon: "U", bingeGroup: "RU")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 720,
            "an automatic new anchor that decodes below its label anchors the picture actually watched")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, addon: "V", bingeGroup: "RV")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).addon == "V"
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 720,
            "an automatic new anchor with no known size keeps the watched floor")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 1080, labelResolution: 720, addon: "L", bingeGroup: "RL")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 720,
            "an automatic new anchor never sets a floor above its own label")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: anchorSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 1080, labelResolution: 720, addon: "L", bingeGroup: "RL")
            && SeriesSourceSticky.currentSnapshot(for: anchorSeries).resolution == 720,
            "the anchored release's decoded picture never lifts the floor above its own label")
        let freshSeries = "fixture-fresh-anchor-series"
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: freshSeries, watchedClass: .instant,
            explicit: false, labelResolution: 1080, addon: "W", bingeGroup: "RW")
            && SeriesSourceSticky.currentSnapshot(for: freshSeries).resolution == 1080,
            "with no watched floor yet, an automatic new anchor of unknown size takes its label")
        // Same add-on, another release: an automatic fallback inside the watched add-on is a new anchor too.
        let cropSeries = "fixture-crop-series"
        SeriesSourceSticky.record(seriesKey: cropSeries, addon: "X", bingeGroup: "RX", resolution: 2160)
        func acceptCrop(_ height: Int, manual: Bool) {
            _ = SeriesSourceSticky.recordWatchedClass(seriesKey: cropSeries, watchedClass: .instant,
                explicit: manual, decodedResolution: 2160, labelResolution: 2160,
                addon: "X", bingeGroup: "RX", installation: "token", displayedHeight: height)
        }
        acceptCrop(1744, manual: true)
        acceptCrop(1740, manual: false)
        precondition(SeriesSourceSticky.currentSnapshot(for: cropSeries).displayedHeight == 1744)
        acceptCrop(1740, manual: true)
        precondition(SeriesSourceSticky.currentSnapshot(for: cropSeries).displayedHeight == 1740)

        let releaseSeries = "fixture-release-anchor-series"
        SeriesSourceSticky.record(seriesKey: releaseSeries, addon: "X", bingeGroup: "RX", resolution: 1080)
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: releaseSeries, watchedClass: .instant,
            explicit: true, decodedResolution: 1080, addon: "X", bingeGroup: "RX"))
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: releaseSeries, watchedClass: .instant,
            explicit: false, decodedResolution: 720, labelResolution: 720, addon: "x", bingeGroup: "RY"),
            "an automatic first frame from another release of the watched add-on re-anchors")
        let releaseAnchor = SeriesSourceSticky.currentSnapshot(for: releaseSeries)
        precondition(releaseAnchor.addon == "x" && releaseAnchor.bingeGroup == "RY" && releaseAnchor.resolution == 720,
                     "the add-on keeps, the release and floor move to the one on screen")
        // Mid-play failover ranks against the stored anchor only once the playing item has anchored it at its
        // own first frame, or when the item was itself picked against it as a binge continuation. A viewer's
        // pick, a resume or a fresh start that fails before its first frame follows the source just chosen.
        let stored = SeriesSourceSticky.Snapshot(seriesKey: "fixture-failover", profile: "p", addon: "Old",
                                                 bingeGroup: "R-old", audioLanguage: "en", resolution: 4000,
                                                 watchedClass: .instant)
        let chosen = SeriesSourceSticky.failoverAnchor(stored: stored, itemAnchored: false, bingeContinuation: false,
                                                       playing: (addon: "New", bingeGroup: "R-new"), label: 1080,
                                                       playingClass: .peerToPeer)
        precondition(chosen.addon == "New" && chosen.bingeGroup == "R-new" && chosen.resolution == 1080
                     && chosen.watchedClass == .peerToPeer && chosen.audioLanguage == "en"
                     && chosen.seriesKey == stored.seriesKey && chosen.profile == stored.profile,
                     "a start that fails before its first frame fails over from the source just chosen, not an older floor or class")
        precondition(SeriesSourceSticky.failoverAnchor(stored: stored, itemAnchored: true, bingeContinuation: false,
                                                       playing: (addon: "New", bingeGroup: "R-new"), label: 1080,
                                                       playingClass: .peerToPeer) == stored,
                     "after its first frame the stored anchor is the playing item")
        precondition(SeriesSourceSticky.failoverAnchor(stored: stored, itemAnchored: false, bingeContinuation: true,
                                                       playing: (addon: "New", bingeGroup: "R-new"), label: 1080,
                                                       playingClass: .peerToPeer) == stored,
                     "a binge continuation was picked against the stored anchor and fails over against it")
        let classSeries = "fixture-class-series"
        precondition(SeriesSourceSticky.snapshot(for: classSeries).watchedClass == nil
                     && !SeriesSourceSticky.snapshot(for: classSeries).keepsInstantSource, "no record keeps no class")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: classSeries, watchedClass: .instant, explicit: false),
                     "the first accepted frame records the class")
        let instantChoice = SeriesSourceSticky.snapshot(for: classSeries)
        precondition(instantChoice.watchedClass == .instant && instantChoice.keepsInstantSource
                     && instantChoice.addon == nil && instantChoice.bingeGroup == nil,
                     "the class alone never teaches a source")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: classSeries, watchedClass: .instant, explicit: false)
                     && SeriesSourceSticky.admits(instantChoice), "an unchanged class writes nothing and keeps the prepared pick")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: classSeries, watchedClass: .peerToPeer, explicit: false)
                     && SeriesSourceSticky.admits(instantChoice), "one forced torrent episode cannot teach the binge to leave instant sources")
        SeriesSourceSticky.record(seriesKey: classSeries, addon: "Torrent add-on", bingeGroup: nil, resolution: 1080)
        SeriesSourceSticky.recordAudio(seriesKey: classSeries, language: "eng")
        precondition(SeriesSourceSticky.currentSnapshot(for: classSeries).watchedClass == .instant,
                     "a manual re-pick and an audio change keep the class until the pick's own first frame")
        let beforeManualTorrent = SeriesSourceSticky.currentSnapshot(for: classSeries)
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: classSeries, watchedClass: .peerToPeer, explicit: true),
                     "the viewer's own torrent pick records P2P")
        precondition(!SeriesSourceSticky.admits(beforeManualTorrent) && !SeriesSourceSticky.snapshot(for: classSeries).keepsInstantSource,
                     "a class change retires a pick prepared under the old class")
        let savedClass = try JSONDecoder().decode([String: SeriesSourceSticky.Choice].self,
            from: UserDefaults.standard.data(forKey: "stremiox.seriesSourceSticky.\(profileA.uuidString)")!)
        precondition(savedClass[classSeries]?.watchedClass == .peerToPeer && savedClass[classSeries]?.addon == "Torrent add-on"
                     && savedClass[classSeries]?.resolution == 1080 && savedClass[classSeries]?.audioLanguage == "en",
                     "the class persists in this owner turn beside the remembered pick")
        precondition(SeriesSourceSticky.recordWatchedClass(seriesKey: classSeries, watchedClass: .instant, explicit: false)
                     && SeriesSourceSticky.snapshot(for: classSeries).keepsInstantSource,
                     "an automatic instant episode moves the series back to instant")
        precondition(!SeriesSourceSticky.recordWatchedClass(seriesKey: "", watchedClass: .instant, explicit: true))

        // Exercise the production asynchronous admission gate with a resolver that deliberately ignores
        // cancellation. The user changes audio while E2 is suspended; E2 is restarted immediately, not E3
        // and not an EOF-driven request. Releasing the old completion must not publish/watch its result.
        SeriesSourceSticky.recordAudio(seriesKey: series, language: "eng")
        let frozen = SeriesSourceSticky.currentSnapshot(for: series)
        let exactEpisode = "fixture-series:1:27"
        var releaseOld: CheckedContinuation<String?, Never>?
        let oldResolution = Task { @MainActor in
            await SeriesSourceSticky.$resolvingChoice.withValue(frozen) {
                await SeriesSourceSticky.resolveIfCurrent(frozen) {
                    await withCheckedContinuation { releaseOld = $0 }
                }
            }
        }
        for _ in 0..<1_000 where releaseOld == nil { await Task.yield() }
        precondition(releaseOld != nil, "delayed resolver must have started before changing audio")
        SeriesSourceSticky.recordAudio(seriesKey: series, language: "jpn")
        let replacementChoice = SeriesSourceSticky.currentSnapshot(for: series)
        precondition(!SeriesSourceSticky.admits(nil), "nil cannot waive an automatic episode's requirement")
        let oldContextAdmitted = SeriesSourceSticky.$resolvingChoice.withValue(frozen) {
            SeriesSourceSticky.admits(frozen)
        }
        precondition(!oldContextAdmitted, "live admission must bypass the old task-local snapshot")
        let restarted = await SeriesSourceSticky.resolveIfCurrent(replacementChoice) { exactEpisode }
        releaseOld?.resume(returning: exactEpisode)
        let retired = await oldResolution.value
        precondition(retired == nil && restarted == exactEpisode,
                     "late completion is rejected while the exact episode can resolve with the new choice")
        let acceptedEpisodeIDs = [retired, restarted].compactMap { $0 }
        precondition(acceptedEpisodeIDs == [exactEpisode], "only the replacement may publish progress/watch")
        ProfileStore.shared.activeID = profileB
        let crossedProfile = await SeriesSourceSticky.resolveIfCurrent(replacementChoice) { exactEpisode }
        precondition(crossedProfile == nil, "even an unchanged language cannot cross profile ownership")
        ProfileStore.shared.activeID = profileA

        let player = try String(contentsOfFile: "app/Sources/PlayerScreen.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/TVPlayerView.swift", encoding: .utf8)
        for source in [player, tv] {
            precondition(source.contains("guard admitIncomingEpisodeAudio(loadToken: event.loadToken) else { return }"))
            precondition(source.contains("languageRejectedStreams.insert($0.id).inserted"))
            let admission = source.components(separatedBy: "private func admitIncomingEpisodeAudio").last!
                .components(separatedBy: "private func").first!
            precondition(admission.contains("guard !pending.terminal else { return false }"))
            precondition(admission.contains("let release = sourceOwner.watchedRelease(choice, watching: pendingAdvance?.selectionReceipt?.directNext?.current,") &&
                         admission.contains("episodeTitle: pendingAdvance?.selectionReceipt?.directNext?.episodeTitle,") &&
                         admission.contains("heard: copyLanguage) else {") &&
                         admission.contains("verifiedMember:") &&
                         !source.contains("currentPickWasExplicit || incomingEpisodeChoice?.audioLanguage == nil"),
                         "only the loaded episode can confirm audio, even when the previous file had no language")
            precondition(admission.contains("coordinator.player?.invalidateLoadToken()"),
                         "rejected file's queued frames must not terminate or commit its replacement")
            precondition(source.contains("rememberSeriesAudio(track.lang, explicit: true)"))
            precondition(source.contains("restartEpisodeResolutionForAudioChoice(choice)"))
            precondition(source.contains("currentPickWasExplicit || SeriesSourceSticky.admits(incomingEpisodeChoice)"))
            precondition(source.contains("incomingAudioInventory.permitsCommit(owner: loadToken)"))
            for boundary in ["settleAssetSanityIfPossible", "acceptIncompleteAssetSanityIfCurrent",
                             "publishAssetSanityStartEffectsIfNeeded", "publishAcceptedDurationSideEffectsIfNeeded"] {
                let body = source.components(separatedBy: "private func " + boundary + "(").last!
                    .components(separatedBy: "private func").first!
                precondition(body.contains("audioAllowsEffects(loadToken)"),
                             "committed duration or tracks cannot bypass the held audio inventory in " + boundary)
                if boundary == "settleAssetSanityIfPossible" {
                    precondition(body.contains("recheckParkedAssetAfterTelemetry(loadToken: loadToken)"),
                                 "late track and duration receipts re-enter admission")
                }
            }
            precondition(source.contains("assetSanityDeferredStartPosition = d\n                    guard admitIncomingEpisodeAudio"),
                         "an owned late track receipt must re-enter the held first frame")
            precondition(admission.contains("pendingAdvance?.loadToken == loadToken else { return }"),
                         "inventory timeout must not act on a replacement episode")
            precondition(source.contains("sameRelease: choice.matchesRelease(installation: mountedInstallation,") &&
                         !source.contains("sameRelease: pendingAdvance?.loadToken"),
                         "the same verified crop applies before commit and after an in-place reload")
            precondition(source.contains("mount.identity.matches(episode: episodeSwitchGeneration, source: sourceSwitchGeneration,") &&
                         !source.contains("mount.load == coordinator.player?.activeLoadToken"),
                         "a renewed source belongs to its exact episode and source across decoder retries")
            precondition(!source.contains("if explicit { incomingEpisodeChoice = nil }"))
            precondition(!source.contains("rememberSeriesAudio(selectedSubtitle"))
            precondition(source.contains("rememberWatchedSourceClass(seriesKey: key)\n        refreshTracks()"),
                         "the watched source class is recorded at the accepted first frame")
            let watched = source.components(separatedBy: "private func rememberWatchedSourceClass").last!
                .components(separatedBy: "private func").first!
            precondition(watched.contains("guard downloadedPlayback == nil else { return }")
                         && watched.contains("debridResolved: curDebridRef != nil")
                         && watched.contains("servedByTorrentEngine: currentTorrentHash != nil")
                         && watched.contains("explicit: currentPickWasExplicit,")
                         && watched.contains("decodedResolution: capped(decoded)")
                         && watched.contains("labelResolution: capped(label)"),
                         "the class comes from the rendered file, and only the viewer's own pick may record P2P over instant")
        }
        precondition(player.contains("initialSourceAddon"))
        precondition(player.contains("preparedEpisodeChoice == seriesStickyKey.map"))
        precondition(player.contains("await SeriesSourceSticky.$rejectedStreams.withValue(rejectedStreams)"))
        precondition(tv.contains("preloaded?.choice == choice"))
        precondition(player.contains("await SeriesSourceSticky.resolveIfCurrent(choice)"))
        precondition(tv.contains("let wantedAddon = choice?.addon"))
        let detailTV = try String(contentsOfFile: "app/SourcesTV/DetailView.swift", encoding: .utf8)
        precondition(!detailTV.contains("SeriesSourceSticky.record("))
        precondition(detailTV.components(separatedBy: "sourceAddon: launchOrigin?.addon").count >= 5
                     && detailTV.components(separatedBy: "sourceInstallation: launchOrigin.flatMap").count >= 5
                     && detailTV.contains("launchOrigin = admittedSourceOrigin(for: stream, clicked: sourceOrigin)"),
                     "Save the verified provider on automatic, selected, resolved and renewed launches")
        let rootTV = try String(contentsOfFile: "app/SourcesTV/RootTabView.swift", encoding: .utf8)
        precondition(rootTV.contains("initialSourceAddon: req.sourceAddon"))
        print("PASS actual/delayed/empty audio inventory, bounded retry, manual-source admission, profiles, migration, delayed resolver/audio-change admission, exact-episode restart, player wiring")
    }
}
