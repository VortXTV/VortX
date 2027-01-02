import Foundation

// Run with scripts/test-episode-audio-selection.sh. Only the live profile, registry and
// transport are replaced. Selection, edition checks, ranking and audio admission are real.
@MainActor struct EpisodeSourceOwner {
    let installed: [(base: String, name: String)]
    var isCurrent = true

    func canPlayOtherMain(_ release: WatchedRelease, row: CoreStream?, url: URL?,
                          meta: PlaybackMeta?, ref: DebridPlaybackRef?, providers: DebridProviderSnapshot?,
                          receipt: EpisodeSourceReceipt?, preparedLaunch: Bool = false) -> Bool {
        audioAdmission(release, row: row, url: url, meta: meta, ref: ref, providers: providers,
                       receipt: receipt, preparedLaunch: preparedLaunch, episode: 0, source: 0,
                       committed: nil)?.permitsOtherMain == true
    }
}

extension SeriesSourceSticky {
    static func admits(_ choice: Snapshot) -> Bool { true }
}

extension PlaybackSettings { @TaskLocal static var directLinksOnly = false }
extension SourcePreferences {
    static var shared: Self.Type { Self.self }
    nonisolated(unsafe) static var titleMatchThreshold = 90
}
@MainActor enum SourcePinStore {
    static var shared: Self.Type { Self.self }
    static var pin: ResolvedPin?
    static func effectivePin(_ context: SourcePinContext?) -> ResolvedPin? { pin }
}

@MainActor enum DiagnosticsLog {
    static var lines: [String] = []
    static func log(_ category: String, _ message: String) { lines.append(message) }
}

@main enum EpisodeAudioSelectionTests {
    @MainActor static func main() async {
        UserDefaults.standard.register(defaults: ["vortx.devicePlaybackMemory.owner": "selection-fixture"])
        var failures = 0, checks = 0
        func check(_ ok: Bool, _ label: String) {
            checks += 1
            if !ok { print("FAIL \(label)"); failures += 1 }
        }
        let base = "https://provider.example.org", addon = "Provider"
        let profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        func group(_ rows: [CoreStream], origin: String = base) -> CoreStreamSourceGroup {
            .init(id: origin, addon: addon, streams: rows)
        }
        func member(_ tag: String, episode: Int = 2, team: String = "TeamOne",
                    release: String = "edition", folder: String = "media", host: String = "cdn.example.org",
                    leaf: String? = nil, query: String = "", hash: String? = nil, height: Int = 2160,
                    extra: [String: Any] = [:]) -> CoreStream {
            let name = "Example.S01E0\(episode).\(height)p.WEB-DL.\(tag).HEVC-\(team).mkv"
            var hints: [String: Any] = ["filename": name, "bingeGroup": release, "videoSize": 3_000_000_000]
            hints["videoHash"] = hash
            let row: [String: Any] = ["url": "https://\(host)/\(folder)/\(leaf ?? name)\(query)",
                                      "name": "4K", "behaviorHints": hints]
            let fields = row.merging(extra) { _, replacement in replacement }
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let launched = member("HDR", episode: 1, query: "?exp=4102444800")
        let watched = StreamRanking.episodeFile(launched)
        let choice = SeriesSourceSticky.Snapshot(seriesKey: "series", profile: profile, addon: addon,
            bingeGroup: "edition", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
            installation: PlaybackInstallation.token(for: base, profile: profile),
            measuredResolution: 2160, displayedHeight: 2160, sourceGrade: watched.grade?.rawValue,
            releaseTeamKey: watched.teamKey)
        guard let proof = owner.watchedRelease(choice) else { print("FAIL missing installed release"); exit(1) }
        func ranked(_ rows: [CoreStream], prepared: Bool, excluding: CoreStream? = nil,
                    origin: String = base, selected: SeriesSourceSticky.Snapshot? = nil) -> [CoreStream] {
            DiagnosticsLog.lines = []
            let snapshot = selected ?? choice, reply = group(rows, origin: origin)
            let cold = prepared ? nil : EpisodeSourceReceipt(videoID: "second", owner: owner)
            cold?.directNext = .init(seriesID: snapshot.seriesKey, title: "Example", season: 1, episode: 2,
                                     current: launched, excluded: [launched.playableURL!], audio: TrackLanguage(snapshot.audioLanguage ?? "")?.base ?? "")
            cold?.acceptWatched(reply, seriesID: snapshot.seriesKey, provider: .init(source: .init(base: origin, name: addon),
                videoID: "second", streamID: "second", metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
            let groups = owner.automaticGroups([reply], choice: snapshot, season: 1, episode: 2,
                directOnly: prepared, cold: cold, checkingAudioFor: "Example", allowing: { $0 != excluding })
            return StreamRanking.rankedCandidates(groups, continuity: nil, binge: snapshot.bingeGroup,
                sticky: snapshot.source, stickyAuthoritative: false, preserveChosenRelease: true,
                desiredAudioLanguage: snapshot.audioLanguage, qualityFloor: snapshot.resolution,
                keepInstantSource: snapshot.keepsInstantSource, strictEpisode: true)
        }
        let best = member("HDR.Atmos"), other = member("SDR")
        // The episode has already played. Its dead row is still in the panel and
        // there is no pending advance or fresh provider receipt to vouch for a copy.
        let repairMeta = PlaybackMeta(libraryId: choice.seriesKey, videoId: "first", type: "series",
                                      name: "Example", poster: nil, season: 1, episode: 1)
        func repair(_ rows: [CoreStream], heard: String? = nil, source: String = base,
                    mounted: CoreStream? = launched) -> [CoreStream] {
            guard let release = owner.watchedRelease(choice, heard: heard) else { return [] }
            let eligible = release.groups([group([mounted ?? launched] + rows, origin: source)], directOnly: true, advancing: false,
                audioCheck: .init(title: repairMeta.name, season: 1, episode: 1),
                audioFileHost: SourceIndexContract.isPublicPooledHost, watching: mounted,
                matchesTarget: { $0 != mounted && WatchedRelease.matchesEpisode($0, season: 1, episode: 1) })
            let remaining = StreamRanking.automaticEpisodeGroups(eligible, qualityFloor: choice.resolution,
                keepInstantSource: true, allowDebridResolution: false)
            return StreamRanking.rankedCandidates(remaining, continuity: nil, sticky: choice.source,
                stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: release.confirmedLanguage,
                qualityFloor: choice.resolution, keepInstantSource: true, strictEpisode: true)
        }
        let mirror = member("HDR", episode: 1, folder: "mirror")
        let english = member("English", episode: 1), french = member("French", episode: 1)
        check(repair([mirror]) == [mirror], "a dead link can be replaced mid-episode by a copy with no language label")
        let fingerprint = "0102030405060708"
        let hashed = member("HDR", episode: 1, hash: fingerprint)
        let identical = member("HDR", episode: 1, folder: "mirror", hash: fingerprint)
        check(repair([identical], mounted: hashed) == [identical],
              "the playing file can corroborate an unlabelled mirror with the same media hash")
        check(repair([member("SDR", episode: 1, folder: "mirror", hash: fingerprint)], mounted: hashed).isEmpty,
              "a shared media hash cannot prove a differently named file")
        let differentService = member("HDR", episode: 1, folder: "mirror", hash: fingerprint, extra: ["name": "[AD+] 4K"])
        check(repair([differentService], mounted: hashed).isEmpty && repair([identical, differentService], mounted: hashed).isEmpty,
              "a conflicting service or disputed address still refuses a mirror")
        let differentSize = member("HDR", episode: 1, folder: "mirror", extra: ["behaviorHints": [
            "bingeGroup": "edition", "filename": hashed.behaviorHints!.filename!, "videoHash": fingerprint, "videoSize": 1_000_000_000]])
        check(repair([differentSize], mounted: hashed).isEmpty, "a size disagreement cannot identify the playing file")
        for label in ["unknown", "und", "MULTi"] {
            let copy = member("HDR", episode: 1, folder: "copy", extra: ["title": "Audio: " + label])
            check(repair([copy]) == [copy], "a non-specific audio label permits an exact repair (\(label))")
        }
        check(repair([mirror, english]) == [english], "a copy advertising the playing track comes before missing audio")
        check(repair([english, mirror], heard: "fr") == [mirror] && repair([english, mirror, french], heard: "fr") == [french],
              "repair uses the heard language before the series memory even if a copy has no label")
        let admitted = owner.audioAdmission(proof, row: mirror, url: mirror.playableURL, meta: repairMeta, ref: nil,
            providers: nil, receipt: nil, preparedLaunch: false, episode: 1, source: 2, committed: nil)
        var repairTracks = BingeAudioInventoryAdmission<String>()
        check(admitted != nil && repairTracks.evaluate(owner: "copy", languages: ["und"], desired: proof.language,
            now: 0, requireKnownMatch: true, selectedLanguage: "und", verifiedMember: admitted != nil) == .accepted
            && BingeAudioContinuityPolicy.canonical("und") == nil, "an untagged track can play without becoming language history")
        check(repair([mirror], source: base + "/other").isEmpty && repair([mirror], mounted: nil).isEmpty &&
              repair([mirror], mounted: best).isEmpty &&
              repair([mirror], mounted: member("HDR", episode: 1, release: "elsewhere")).isEmpty,
              "only the mounted installation and release can vouch for a repair")
        for wrong in [best, member("HDR", episode: 1, release: "elsewhere"), member("HDR", episode: 1, team: "Another"),
                      member("HDR", episode: 1, height: 720), member("HDR", episode: 1, leaf: "Example.S01E02.mkv"),
                      member("HDR", episode: 1, host: "127.0.0.1"), member("HDR", episode: 1, query: "?exp=1")] {
            check(repair([wrong]).isEmpty, "missing audio never waives the episode, file, picture or delivery checks")
        }
        var only = StubPrefs()
        only.preferredAudioOnly = true
        SourcePreferences.$stub.withValue(only) {
            check(repair([french]).isEmpty && repair([mirror, french]) == [mirror],
                  "My audio still excludes a known foreign file and accepts a verified unknown copy")
        }
        // Reproduce the rejection counts with synthetic files. These counts alone cannot
        // reveal how many files actually pass the title, team and member checks.
        for (total, unknown, foreign) in [(85, 7, 0), (86, 7, 0), (89, 7, 0), (90, 5, 1), (91, 5, 1), (92, 6, 0)] {
            let unrelated = (0..<(total - unknown - foreign)).map { member("Alt\($0)", release: "other") }
            let rejected = (0..<(unknown - 2)).map { member("Alt\($0)", team: "Elsewhere") }
            let background = unrelated + rejected + (foreign == 0 ? [] : [member("French")])
            for prepared in [true, false] {
                let path = "\(total) \(prepared ? "prepared" : "cold")"
                for candidates in [[other, best], [best, other]] {
                    let result = ranked(background + candidates, prepared: prepared)
                    check(DiagnosticsLog.lines.first?.contains("input=\(total) installation=\(total) eligible=0 release=\(unrelated.count)") == true &&
                          DiagnosticsLog.lines.first?.contains("unprovenAudio=\(unknown)") == true &&
                          (foreign == 0 || DiagnosticsLog.lines.first?.contains("foreignAudio=1") == true), "\(path) distribution")
                    check(result == [best, other], "\(path) rank distinct members independently of provider order")
                    check(result.allSatisfy { row in
                        guard let selection = EpisodePreparationSelection(row) else { return false }
                        return selection.speculativeURL == nil && proof.admitsPrepared(row, url: selection.url, base: base)
                            && !proof.admits(row) && !StreamRanking.advertisesAudio(row, language: proof.language)
                    }, "\(path) unconfirmed files can only proceed to decoder admission")
                }
                let siblings = [best, other, member("HDR"), member("SDR.DTS"), member("HDR.DDP"),
                                member("SDR.AAC"), member("SDR.DDP")].prefix(unknown)
                let retained = ranked(unrelated + (foreign == 0 ? [] : [member("French")]) + siblings.reversed(),
                                      prepared: prepared)
                check(retained.count == unknown && retained.first == best && siblings.allSatisfy(retained.contains),
                      "\(path) all independently verified files are ranked")
                check(DiagnosticsLog.lines.last?.hasSuffix("pending audio inventory=\(unknown)") == true,
                      "\(path) report the real count without revealing the files")
                if let winner = retained.first {
                    let needsConfirmation = !StreamRanking.advertisesAudio(winner, language: proof.language)
                        && StreamRanking.declaredEpisodeAudio(winner, language: proof.language) == nil
                    var admission = BingeAudioInventoryAdmission<String>()
                    check(admission.evaluate(owner: winner.id, languages: ["eng", "fra"], desired: proof.language,
                        now: 0, requireKnownMatch: needsConfirmation, selectedLanguage: "fra") == .waiting
                        && !admission.permitsCommit(owner: winner.id), "\(path) wait for the requested track")
                    check(admission.evaluate(owner: winner.id, languages: ["eng", "fra"], desired: proof.language,
                        now: 1, requireKnownMatch: needsConfirmation, selectedLanguage: "eng") == .accepted
                        && admission.permitsCommit(owner: winner.id), "\(path) accept only the verified track")
                }
                check(ranked(background + [best, other], prepared: prepared, excluding: best) == [other],
                      "\(path) retry excludes a failed file")
            }
        }
        // Four prepared attempts and two cold replies all had this distribution.
        // The diagnostics do not distinguish omitted language tags from MULTi.
        let otherEditions = (0..<88).map { member("Alt\($0)", release: "other") }
        for prepared in [true, false] {
            for code in ["en", "ja", "pt-BR", "tr"] {
                let snapshot = SeriesSourceSticky.Snapshot(seriesKey: choice.seriesKey, profile: profile,
                    addon: addon, bingeGroup: choice.bingeGroup, audioLanguage: code, resolution: choice.resolution,
                    watchedClass: .instant, installation: choice.installation, measuredResolution: choice.measuredResolution,
                    displayedHeight: choice.displayedHeight, sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey)
                for marker in ["", "MULTi."] {
                    let winner = member(marker + "HDR.Atmos")
                    let variants = (0..<8).map { member(marker + "SDR.V\($0)") } + [winner]
                    let files = ranked(otherEditions + variants, prepared: prepared, selected: snapshot)
                    check(DiagnosticsLog.lines.first?.hasSuffix("input=97 installation=97 eligible=0 release=88 unprovenAudio=9") == true,
                          "97 rows have nine matching members awaiting track confirmation")
                    let counts = marker.isEmpty ? "unlabelled=9 multi=0 other=0" : "unlabelled=0 multi=9 other=0"
                    check(DiagnosticsLog.lines.contains(where: { $0.hasSuffix("pending audio " + counts) }),
                          "reason counts distinguish omitted from multilingual labels")
                    check(files.count == 9 && files.first == winner && variants.allSatisfy(files.contains),
                          "choose the best same-edition member from nine with and without a mix label")
                    check(owner.watchedRelease(snapshot)?.admitsPrepared(winner, url: winner.playableURL!, base: base) == true,
                          "the second check permits opening this file for decoder confirmation")
                }
            }
            for marker in ["VFF", "French"] {
                let foreign = (0..<9).map { member(marker + ".V\($0)") }
                let remaining = ranked(otherEditions + foreign, prepared: prepared)
                check(prepared ? remaining.isEmpty : remaining.count == foreign.count && foreign.allSatisfy(remaining.contains),
                      "only a witnessed transition can play a conflicting language as a last resort")
                check(DiagnosticsLog.lines.contains(where: { $0.hasSuffix("pending audio unlabelled=0 multi=0 other=9") }),
                      "count conflicting labels without exposing names")
            }
            for marker in ["French.MULTi", "VFF.MULTi", "MULTi.TRUEFRENCH", "DUAL.VFF.ENG"] {
                let mixed = (0..<9).map { member(marker + ".V\($0)") }
                check(ranked(otherEditions + mixed, prepared: prepared).count == mixed.count,
                      "a mix can still contain the selected language")
                check(!proof.admits(mixed[0]), "a mixed marker does not become a confirmed language")
            }
            let evidence = ["name": "[RD+] 4K"]
            let original = member("MULTi", hash: "0123456789abcdef", extra: evidence)
            let copy = member("MULTi", folder: "mirror", hash: "0123456789abcdef", extra: evidence)
            check(ranked(otherEditions + [copy, original], prepared: prepared) == [copy] &&
                  ranked(otherEditions + [original, copy], prepared: prepared) == [original],
                  "two verified deliveries of one physical file count once")
            check(ranked([copy, member("MULTi", hash: "0123456789abcdef", extra: ["name": "[AD+] 4K"])],
                         prepared: prepared).isEmpty, "different services cannot assert a mirror")
            let labelled = member("English", extra: evidence)
            let labelledCopy = member("English", folder: "mirror", extra: evidence)
            let independent = member("English.HDR", extra: evidence)
            check(ranked([labelled, labelledCopy, independent], prepared: prepared) == [independent, labelled],
                  "verified deliveries of an advertised track count once")
            check(ranked([member("English.1712p")], prepared: prepared).isEmpty,
                  "advertised audio cannot mask a contradictory file height")
            check(ranked([member("MULTi", extra: evidence), member("MULTi", folder: "mirror",
                         extra: ["name": "[AD+] 4K"]), independent], prepared: prepared) == [independent],
                  "a verified independent file remains available when two addresses conflict")
            let oldRows = (0..<13).map { member("Alt\($0)", release: "other") }
                + (0..<7).map { member("Alt\($0)", team: "Elsewhere") }
            let single = ranked(oldRows + [best, member("English", query: "?exp=1")], prepared: prepared)
            check(single == [best] && DiagnosticsLog.lines.first?.hasSuffix("release=13 unprovenAudio=8 link=1") == true,
                  "one verified file among eight unlabelled members remains eligible")
            check(ranked([best, other], prepared: prepared, origin: base + "/other").isEmpty,
                  "a different installation cannot inherit the release")
            var p2p = choice
            p2p.watchedClass = .peerToPeer
            check(ranked([best, other], prepared: prepared, selected: p2p).isEmpty,
                  "unproven instant class cannot authorise an audio check")
            var restricted = StubPrefs()
            restricted.preferredAudioOnly = true
            SourcePreferences.$stub.withValue(restricted) {
                check(ranked([best, other], prepared: prepared) == [best, other],
                      "My audio keeps unlabelled members of the watched release")
                check(ranked([member("French")], prepared: prepared).isEmpty, "My audio preserves positive conflicts")
                check(ranked([member("SDR", release: "different")], prepared: prepared).isEmpty,
                      "another release cannot borrow the missing-tag rule")
            }
            let unsafeRows = [
                ("episode", member("HDR", episode: 3)), ("low resolution", member("HDR", height: 1080)),
                ("contradictory size", member("1712p")), ("unknown resolution", member("HDR", height: 0)),
                ("cache", member("Uncached")), ("foreign wrong team", member("French", team: "Other")),
                ("local host", member("HDR", host: "127.0.0.1")), ("redirect", member("HDR", folder: "redirect")),
                ("delivery target", member("HDR", query: "?target=other")), ("protected", member("HDR", extra: ["requiresAuth": true])),
                ("mixed torrent", member("HDR", extra: ["infoHash": String(repeating: "a", count: 40)]))
            ]
            for (reason, unsafe) in unsafeRows {
                check(ranked([unsafe], prepared: prepared).isEmpty, "reject conflicting member for \(reason)")
                check(ranked([unsafe, other, best], prepared: prepared) == [best, other],
                      "ignore \(reason) when two valid files remain")
            }
            let neutral = member("HDR", leaf: "opaque.mkv")
            check(ranked([best, neutral], prepared: prepared) == [best, neutral],
                  "the named member can prove an episode when its delivery path is neutral")
            let subs = member("ENG.SUBS")
            check(ranked([subs], prepared: prepared) == [subs] && !proof.admits(subs),
                  "a subtitle tag cannot confirm or deny the selected audio")
            check(ranked([best, other, member("SDR", release: "other", query: "?exp=4102444800")],
                         prepared: prepared) == [best], "only the disputed delivery path is excluded")
            let expectedMirror = prepared ? [] : [best] // Only the cold receipt here has a mounted file.
            check(ranked([best, member("HDR.Atmos", folder: "mirror")], prepared: prepared) == expectedMirror,
                  "a mounted file can corroborate mirrors while an unowned pair remains ambiguous")
            check(ranked([best, member("HDR.Atmos", query: "?exp=4102444800")], prepared: prepared) == expectedMirror,
                  "rotated delivery credentials do not make a new file")
            check(ranked([member("SDR", hash: "0102030405060708"), member("HDR", hash: "0102030405060708")],
                         prepared: prepared).isEmpty, "same media hash cannot establish distinct files")
            check(ranked([member("Other", release: "other")], prepared: prepared).isEmpty,
                  "another release cannot replace the selected release")
            check(ranked([best, member("English")], prepared: prepared) == [member("English")],
                  "an advertised match has priority")
        }
        let resume = WatchedRelease.resumeEvidence(titleID: choice.seriesKey, videoID: "first", scopedGroups: [],
            stream: launched, url: launched.playableURL, resolvedHash: nil, profile: profile, installation: choice.installation,
            installed: owner.installed, suppliedBy: addon, season: 1, episode: 1)
        let origin = WatchedRelease.mountedOrigin(stream: launched, url: launched.playableURL, resolvedHash: nil,
            groups: resume?.evidence ?? [], profile: profile, selectedInstallation: resume?.resumeInstallation)
        var resumed = choice
        resumed.installation = origin?.installation
        let fresh = member("HDR.Atmos", folder: "new", query: "?exp=4102444800")
        check(origin?.installation == choice.installation && resume?.groups.isEmpty == true,
              "resume carries the mounted installation without inventing a source list")
        for prepared in [true, false] {
            check(ranked([fresh, member("HDR", release: "other")], prepared: prepared, selected: resumed) == [fresh],
                  "resume follows a fresh link for the exact next release")
            check(ranked([other, fresh], prepared: prepared, selected: resumed) == [fresh, other],
                  "resume permits distinct named members from that installation")
        }
        check(ranked([best, fresh], prepared: false) == [best] && ranked([best, fresh], prepared: true).isEmpty,
              "same-authority copies require a mounted witness and keep the first equally ranked link")
        check(ranked([best, other, member("HDR")], prepared: false, excluding: best) == [member("HDR"), other],
              "a cold retry ranks the remaining verified members")
        var inventory = BingeAudioInventoryAdmission<String>()
        check(inventory.evaluate(owner: "a", languages: ["fra"], desired: proof.language, now: 0,
            requireKnownMatch: true, selectedLanguage: "fra") == .mismatch && !inventory.permitsCommit(owner: "a"),
            "a foreign track cannot commit the episode")
        check(inventory.evaluate(owner: "b", languages: ["fra", "eng"], desired: proof.language, now: 1,
            requireKnownMatch: true, selectedLanguage: "fra") == .waiting && !inventory.permitsCommit(owner: "b"),
            "an unselected English track cannot commit the episode")
        check(inventory.evaluate(owner: "b", languages: ["fra", "eng"], desired: proof.language, now: 2,
            requireKnownMatch: true, selectedLanguage: "eng") == .accepted && inventory.permitsCommit(owner: "b")
            && !inventory.permitsCommit(owner: "a"), "only the confirmed replacement can commit")
        check(inventory.evaluate(owner: "fallback", languages: ["fra"], desired: "en", now: 4,
            selectedLanguage: nil, otherMain: true) == .waiting &&
            inventory.evaluate(owner: "fallback", languages: ["fra"], desired: "en", now: 5,
            selectedLanguage: "de", otherMain: true) == .waiting,
            "no fallback until the selected main track is in this inventory")
        check(inventory.evaluate(owner: "fallback", languages: ["fra"], desired: "en", now: 6,
            selectedLanguage: "fr", otherMain: true) == .accepted && inventory.permitsCommit(owner: "fallback"),
            "a verified main track may be the only language on the matching release")
        check(inventory.evaluate(owner: "unavailable", languages: [], desired: "en", now: 7,
            selectedLanguage: "fr", otherMain: true) == .waiting &&
            inventory.evaluate(owner: "unavailable", languages: [], desired: "en", now: 11,
            selectedLanguage: "fr", otherMain: true) == .unavailable && !inventory.permitsCommit(owner: "fallback"),
            "a stale selection or empty inventory cannot reveal a silent file")
        check(inventory.evaluate(owner: "new", languages: ["fra"], desired: "en", now: 12,
            selectedLanguage: "fr") == .mismatch, "last resort is never carried to the next file")
        witnessedDeliveryChecks(check)
        watchedPeerChecks(check)
        await namelessChecks(check)
        EpisodeContinuationTests.run(check)
        await EpisodeContinuationTests.ladder(check)
        if failures > 0 { print("FAIL \(failures) assertions"); exit(1) }
        print("PASS \(checks) checks for prepared and cold audio selection, unique member checks, ranking, retry and decoder admission")
    }
}

extension EpisodeAudioSelectionTests {
    @MainActor private static func witnessedDeliveryChecks(_ check: (Bool, String) -> Void) {
        let base = "https://provider.example.org", addon = "Provider", profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let standard = "https://cdn.example.org"
        func row(_ episode: Int, series: String = "Example", grade: String = "WEB-DL", height: Int = 2160,
                 label: String = "", server: String = standard, path: String = "media", leaf: String? = nil,
                 query: String = "", release: String = "watched", size: Int = 3_000_000_000,
                 extra: [String: Any] = [:], credit: String = ".HEVC-Group") -> CoreStream {
            let name = "\(series).S01E0\(episode).\(height)p.\(grade)\(label)\(credit).mkv"
            let data: [String: Any] = [
                "url": "\(server)/\(path)/\(leaf ?? name)\(query)", "name": "[RD+] 4K",
                "behaviorHints": ["filename": name, "bingeGroup": release, "videoSize": size] as [String: Any]
            ]
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
                data.merging(extra) { _, value in value }))
        }
        let previous = row(1)
        let file = StreamRanking.episodeFile(previous)
        let choice = SeriesSourceSticky.Snapshot(seriesKey: "series", profile: profile, addon: addon,
            bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
            installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 2160,
            displayedHeight: 2160, sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
        func select(_ rows: [CoreStream], watching: CoreStream?, title: String = "Example", prepared: Bool = false,
                    origin: String = base, allow: (CoreStream) -> Bool = { _ in true }) -> [CoreStream] {
            let result = owner.automaticGroups([.init(id: origin, addon: addon, streams: rows)], choice: choice,
                season: 1, episode: 2, directOnly: prepared, watching: watching, checkingAudioFor: title, allowing: allow)
            return StreamRanking.rankedCandidates(result, continuity: nil, binge: choice.bingeGroup,
                sticky: choice.source, stickyAuthoritative: false, preserveChosenRelease: true,
                desiredAudioLanguage: "en", qualityFloor: 2160, keepInstantSource: true, strictEpisode: true)
        }
        let lan = "http://192.168.1.5:3000"
        let port = standard + ":8443"
        let query = "?key=abc123&d=77"
        let mp4 = row(2, leaf: "Example.S01E02.2160p.WEB-DL.HEVC-Group.mp4")
        let rip = row(2, grade: "WEBRip")
        let opaque = row(2, path: "playback", leaf: "a1234xy2")
        let mountedOpaque = row(1, path: "playback", leaf: "a1234xy1")
        let variants: [(String, CoreStream, CoreStream, String, Bool)] = [
            ("country qualifier", row(1, series: "Example.US"), row(2, series: "Example.US"), "Example", false),
            ("translated name", row(1, series: "Local.Name"), row(2, series: "Local.Name"), "Example", false),
            ("opaque route", mountedOpaque, opaque, "Example", true),
            ("custom HTTPS port", row(1, server: port), row(2, server: port), "Example", false),
            ("home server", row(1, server: lan), row(2, server: lan), "Example", true),
            ("matched query", row(1, query: query), row(2, query: query), "Example", false),
            ("different video container", previous, mp4, "Example", false),
            ("same web edition", previous, rip, "Example", false)
        ]
        let proof = owner.watchedRelease(choice)!
        for (description, mounted, next, name, liveOnly) in variants {
            let url = next.playableURL!
            check(proof.admitsWatchedMember(next, url: url, base: base, watching: mounted,
                season: 1, episode: 2, title: name) == !liveOnly &&
                  proof.admitsFreshMember(next, url: url, base: base, watching: mounted,
                season: 1, episode: 2, title: name) == liveOnly, "issue uses the same receipt for \(description)")
            check(!proof.admitsWatchedMember(next, url: url, base: base, watching: mounted,
                season: 1, episode: 3, title: name) && !proof.admitsFreshMember(next,
                url: url, base: base, watching: mounted, season: 1, episode: 3, title: name),
                  "a changed target cannot borrow \(description)")
            if liveOnly {
                check(!proof.admitsPrepared(next, url: url, base: base), "a fresh delivery cannot be a generic prepared link")
            }
            for prepared in [false, true] {
                let chosen = select([next], watching: mounted, title: name, prepared: prepared)
                check(chosen == (prepared && liveOnly ? [] : [next]), "witnessed \(description) prepared=\(prepared)")
            }
            check(select([next], watching: nil, title: name).isEmpty,
                  "a missing active link cannot vouch for \(description)")
            check(select([next], watching: mounted, title: name, origin: base + "/other").isEmpty &&
                  select([next], watching: mounted, title: name, allow: { _ in false }).isEmpty,
                  "ownership and caller filters remain binding for \(description)")
        }
        let folder = "http://media-room.local:8024"
        let custom = "https://media.example.org:9443"
        let alt = "Example.S01E02.2160p.WEB-DL.HEVC-Group.mkv"
        let named = row(2)
        let textOnly = row(2, path: "d", leaf: "abc2.mkv", extra:
            ["description": "4K\n" + alt, "behaviorHints": ["bingeGroup": "watched"]])
        let extensionless = row(2, extra: ["behaviorHints": ["filename": String(alt.dropLast(4)), "bingeGroup": "watched"]])
        let differentlySpelled = row(2, leaf: "Example.S01E02.2160p.WEB-DL.x265.Group.mkv", extra:
            ["behaviorHints": ["filename": "Example S01E02 (2160p WEB-DL x265 Group).mkv", "bingeGroup": "watched"]])
        for (variant, pair) in [(row(1, server: folder, path: "item/a"), row(2, server: folder, path: "item/b")),
                                (row(1, server: custom, path: "x"), row(2, server: custom, path: "z/different-depth")),
                                (row(1, server: lan, path: "item1"), row(2, server: lan, path: "item2/files")),
                                (previous, row(2, query: "?grantKey=abc&part=7")),
                                (previous, row(2, path: "client/abc/resolve-member", leaf: "x3y7_42")),
                                (previous, row(2, path: "go", leaf: "next")),
                                (previous, row(2, query: "?token=opaque")),
                                (previous, extensionless), (previous, textOnly), (previous, differentlySpelled)].enumerated() {
            let (mounted, next) = pair
            check(select([next], watching: mounted) == [next], "a verified alternate spelling survives cold ranking \(variant)")
            let direct = proof.admitsWatchedMember(next, url: next.playableURL!, base: base, watching: mounted,
                                                    season: 1, episode: 2, title: "Example")
            let live = proof.admitsFreshMember(next, url: next.playableURL!, base: base, watching: mounted,
                                                season: 1, episode: 2, title: "Example")
            check(direct != live && (!live || select([next], watching: mounted, prepared: true).isEmpty),
                  "a witnessed member carries exactly one kind of admission \(variant)")
        }
        check(select([row(2, server: lan, path: "s2/files")], watching: row(1, server: lan, path: "s1")).isEmpty,
              "a conflicting season folder is still positive evidence on a known home server")
        for bad in [row(2, server: "http://other.local:8024"), row(2, server: "http://media-room.local:8100"),
                    row(2, server: "http://localhost:8024"), row(2, server: folder, path: "proxy"),
                    row(2, server: folder, query: "?go=https%3A%2F%2Fother.example.org"),
                    row(2, server: folder, query: "?skip=1&exp=bad")] {
            check(select([bad], watching: row(1, server: folder)).isEmpty,
                  "a familiar route cannot authorize a private redirect or change the server")
        }
        let noService = row(2, path: "a", extra: ["name": "4K"])
        let duplicate = row(2, path: "b", extra: ["name": "4K"])
        let missingSize = row(2, path: "b", extra: ["behaviorHints": ["bingeGroup": "watched", "filename": alt]])
        for prepared in [false, true] {
            check(select([noService, duplicate], watching: row(1, extra: ["name": "4K"]), prepared: prepared).count == 1,
                  "same-release mirrors have one representative even without a service label")
            check(select([missingSize, named], watching: previous, prepared: prepared) == [named],
                  "the better-described copy wins when the other omits its size")
            check(select([named, row(2, extra: ["name": "[RD+] 4K WEB"])], watching: previous,
                         prepared: prepared).count == 1, "two labels for the same live URL are one choice")
        }
        for tags in ["2160p.iT.WEB-DL", "2160p.WEB-DL.SUBFRENCH", "2160p.WEB-DL.German.Subbed",
                     "2160p.BluRay.with.French.Commentary", "2160p.WEB-DL.Spanish.Subs", "2160p.WEB-DL.SubItalian"] {
            let name = "Example.S01E02.\(tags).HEVC-Group.mkv"
            let candidate = row(2, leaf: name, extra: ["behaviorHints": ["bingeGroup": "watched", "filename": name]])
            var prefs = StubPrefs()
            prefs.preferredAudioOnly = true
            prefs.noFiltersActive = false
            check(!StreamRanking.continuityLanguageMismatch(candidate, desired: "en") &&
                  select([candidate], watching: previous) == [candidate] && SourcePreferences.$stub.withValue(prefs) {
                    select([candidate], watching: previous) == [candidate]
                  }, "an audio-neutral store, subtitle or commentary label stays viable \(tags)")
        }
        for about in ["4K Ultra HD, HDR10", "2160p, HD Audio 7.1", "4K | DTS:X HD MA", "S01E02 (E12)",
                      "Ultra HD", "True HD Atmos", "4K DTS HD audio", "S01E02 (E103)"] {
            let candidate = row(2, extra: ["description": about])
            check(select([candidate], watching: previous) == [candidate],
                  "a package, audio format or absolute episode cannot contradict a numbered file \(about)")
        }
        let id = row(2, path: "d/25dd4f14-e332-4108-9e2c-530031816ebd")
        check(select([id], watching: previous) == [id], "an identifier containing e and digits is not episode evidence")
        func anonymous(_ number: Int, description: String, service: String = "[RD+] 4K") -> CoreStream {
            row(number, leaf: "member\(number).mkv", extra: ["name": service, "description": description,
                "behaviorHints": ["bingeGroup": "watched"]])
        }
        let anonymousPrevious = anonymous(1, description: "2160p WEB-DL English")
        let meta = PlaybackMeta(libraryId: "series", videoId: "next", type: "series", name: "Example",
            poster: nil, season: 1, episode: 2)
        func live(_ next: CoreStream, deadline: TimeInterval = .infinity, armed: Bool = true,
                  watching: CoreStream = anonymousPrevious, siblings: [CoreStream] = []) -> EpisodeSourceReceipt {
            let receipt = EpisodeSourceReceipt(videoID: meta.videoId, owner: owner)
            if armed {
                receipt.directNext = .init(seriesID: meta.libraryId, title: meta.name, season: 1, episode: 2,
                    current: watching, excluded: [watching.playableURL!], audio: "en")
            }
            receipt.acceptWatched(.init(id: base, addon: addon, streams: [next] + siblings), seriesID: meta.libraryId,
                provider: .init(source: .init(base: base, name: addon), videoID: meta.videoId, streamID: meta.videoId,
                                metadataID: nil, matchesWatchedInstallation: true), deadline: deadline)
            return receipt
        }
        func picked(_ receipt: EpisodeSourceReceipt) -> [CoreStream] {
            owner.automaticGroups(receipt.groups ?? [], choice: choice, season: 1, episode: 2, directOnly: false,
                cold: receipt, watching: anonymousPrevious, checkingAudioFor: meta.name).flatMap(\.streams)
        }
        func opens(_ next: CoreStream, _ receipt: EpisodeSourceReceipt, prepared: Bool = false) -> Bool {
            receipt.admitsMemberForPlayback(next, url: next.playableURL!, base: base, meta: meta, choice: choice,
                                            resolved: false, prepared: prepared)
        }
        for next in [anonymous(2, description: "2160p WEB-DL English"), anonymous(2, description: "", service: "")] {
            let receipt = live(next)
            check(picked(receipt) == [next] && !opens(next, receipt, prepared: true) &&
                  opens(next, receipt) && !opens(next, receipt), "a fresh, unnumbered reply authorizes exactly one play")
            check(picked(live(next, deadline: 0)).isEmpty && picked(live(next, armed: false)).isEmpty &&
                  !opens(next, live(next, deadline: 0)) && !opens(next, live(next, armed: false)),
                  "an unnumbered file needs a live installation reply and the exact target")
        }
        var languageOnly = StubPrefs()
        languageOnly.preferredAudioOnly = true
        let otherAudio = anonymous(2, description: "2160p French")
        let otherReply = live(otherAudio)
        check(picked(otherReply) == [otherAudio] && !opens(otherAudio, otherReply, prepared: true)
              && opens(otherAudio, otherReply) && !opens(otherAudio, otherReply),
              "an anonymous last choice remains bound to one fresh playback")
        func decoderAllows(_ next: CoreStream, _ ticket: EpisodeSourceReceipt, watching: CoreStream) -> Bool {
            guard let proof = owner.watchedRelease(choice, watching: watching) else { return false }
            return owner.canPlayOtherMain(proof, row: next, url: next.playableURL, meta: meta,
                ref: nil, providers: nil, receipt: ticket)
        }
        check(decoderAllows(otherAudio, otherReply, watching: anonymousPrevious) &&
              !decoderAllows(otherAudio, live(otherAudio), watching: anonymousPrevious),
              "a nameless last-resort member needs its own issued address in the decoder")
        let ripDub = row(2, grade: "WEBRip", label: ".French")
        let ripReply = live(ripDub, watching: previous)
        check(picked(ripReply) == [ripDub] && opens(ripDub, ripReply) && decoderAllows(ripDub, ripReply, watching: previous),
              "a verified same-team WEB alternative can keep playing after its audio opens")
        SourcePreferences.$stub.withValue(languageOnly) {
            check(!decoderAllows(otherAudio, otherReply, watching: anonymousPrevious) &&
                  !decoderAllows(ripDub, ripReply, watching: previous), "an issued member respects a new audio restriction")
            check(picked(live(otherAudio)).isEmpty, "anonymous audio still respects an explicit language restriction")
        }
        for bad in [anonymousPrevious, anonymous(2, description: "Another.Show.S01E02.2160p.WEB-DL.mkv"),
                    anonymous(2, description: "Example.S01E03.2160p.WEB-DL.mkv"), anonymous(2, description: "720p French"),
                    anonymous(2, description: "720p WEB-DL"), anonymous(2, description: "English", service: "[AD+]")] {
            let receipt = live(bad)
            check(picked(receipt).isEmpty && !opens(bad, receipt), "an opaque link never defeats a positive contradiction")
        }
        let namedFile = row(2).behaviorHints!.filename!
        func withHeaders(_ headers: Any, extra: [String: Any] = [:]) -> CoreStream {
            row(2, extra: ["behaviorHints": ["filename": namedFile, "bingeGroup": "watched",
                "proxyHeaders": headers] as [String: Any]].merging(extra) { _, new in new })
        }
        let blank = withHeaders([String: String]())
        check(blank.blocksOfflineCopy && blank.requestHeaders == nil && select([blank], watching: previous) == [blank],
              "an empty playback header object neither blocks a watched member nor authorizes offline use")
        for restricted in [withHeaders(["cookie": "fixture"]), withHeaders(["response": [:]]),
                           withHeaders(["request": ["Authorization": "fixture"]]),
                           withHeaders([String: String](), extra: ["drm": true]), withHeaders(NSNull())] {
            check(select([restricted], watching: previous).isEmpty, "unsupported and restricted headers remain ineligible")
        }
        for detail in ["Folder: Example S01E02", "Title: Example S01E02", "File S01E02 3 GB",
                       "WEB-DL - 02 (GB)", "P2P 3 GB", "Example Complete Season 1"] {
            let next = row(2, extra: ["description": detail])
            let receipt = live(next, watching: previous)
            check(picked(receipt) == [next] && opens(next, receipt), "display metadata preserves a numbered file \(detail)")
        }
        for detail in ["Folder: Other S01E02", "Title: Example S01E03", "File S01E01 3 GB",
                       "File: Other S01E02", "P2P", "[P2P]", "Peer-to-peer", "P2P\n3 GB",
                       "Type: P2P", "Source: P2P", "P2P 34 3 GB", "P2P | 34 seeders"] {
            let next = row(2, extra: ["description": detail])
            let receipt = live(next, watching: previous)
            check(picked(receipt).isEmpty && !opens(next, receipt), "contradictory detail \(detail) cannot authorize playback")
        }
        for marker in ["S01.E0", "S01_E0", "S01EP0", "S01 E0", "S01E0"] {
            func marked(_ n: Int) -> CoreStream {
                let name = "Example.\(marker)\(n)v2.2160p.WEB-DL.HEVC-Group.mkv"
                return row(n, leaf: name, extra: ["behaviorHints": ["filename": name, "bingeGroup": "watched"]])
            }
            let earlier = marked(1), next = marked(2), wrong = marked(3)
            let receipt = live(wrong, watching: earlier, siblings: [next])
            check(picked(receipt) == [next] && !opens(wrong, receipt) && opens(next, receipt),
                  "a versioned episode with \(marker) must still match its own number")
        }
        do {
            func headed(_ episode: Int, _ heading: String, path: String = "media") -> CoreStream {
                row(episode, path: path, extra: ["description": heading + "\n" + row(episode).behaviorHints!.filename!])
            }
            let withYear = row(2, series: "Example.2024")
            let exact = row(2)
            check(select([withYear], watching: previous) == [withYear] &&
                  select([withYear, exact], watching: previous) == [exact],
                  "a single added year is allowed but an exact spelling comes first")
            let watched = headed(1, "Example US S01 COMPLETE")
            let right = headed(2, "Example US S01")
            let good = live(right, watching: watched)
            check(picked(good) == [right] && opens(right, good), "the observed regional edition can be repeated")
            for detail in ["Example UK S01 COMPLETE", "📁 Example (UK) (2001) S01 1080p",
                           "Example UK S01 E01-E08", "Example UK 2160p", "Example (UK) (2001) 2160p",
                           "Example.UK.2160p", "Example UK (2001) Season One"] {
                let wrong = headed(2, detail)
                for old in [previous, watched] {
                    let receipt = live(wrong, watching: old)
                    check(picked(receipt).isEmpty && !opens(wrong, receipt) &&
                          select([wrong], watching: old, prepared: true).isEmpty,
                          "a matching filename cannot overrule a conflicting regional edition \(detail)")
                }
            }
            let plain = headed(2, "Example S01", path: "plain")
            let severance = row(1, series: "Severance")
            let member = row(2, series: "Severance").behaviorHints!.filename!
            for heading in ["1.44 GB . S01 E02", "Half Loop (S01 E02)", "Severance - Half Loop - S01 E02",
                            "English . S01 E02", "52m . S01 E02", "Title: Half Loop (S1 E2) 52m", "Half Loop · 1x02 · 52m"] {
                for detail in [heading, heading + "\n" + member] {
                    let next = row(2, series: "Severance", extra: ["description": detail])
                    check(StreamRanking.perFileSeries(next, title: "Severance", required: true) &&
                          select([next], watching: severance, title: "Severance") == [next] &&
                          select([next], watching: severance, title: "Severance", prepared: true) == [next],
                          "a display line can spell the member's episode number differently \(heading)")
                }
            }
            for heading in ["Half Loop (S01 E03)", "Half Loop (S02 E02)", "English . S01 E02 . S01 E03",
                            "Other Show S01 E02 2160p.mkv", "Another.Show.S01E02.mp4", "File: Other S01 E02"] {
                let wrong = row(2, series: "Severance", extra: ["description": heading + "\n" + member])
                check(select([wrong], watching: severance, title: "Severance").isEmpty,
                      "a heading cannot conceal another episode or a second video's name \(heading)")
            }
            for (series, label, wrong) in [("The.Office", "The Office", "The Office UK"),
                                           ("Battlestar.Galactica", "Battlestar Galactica (2004)", "Battlestar Galactica (1978)"),
                                           ("Doctor.Who", "Doctor Who (2005)", "Doctor Who (1963)")] {
                let title = series.replacingOccurrences(of: ".", with: " ")
                func labelled(_ n: Int, _ name: String, path: String = "media") -> CoreStream {
                    let file = row(n, series: series).behaviorHints!.filename!
                    return row(n, series: series, path: path,
                               extra: ["description": "\(name) S01E0\(n)\n3 GB\n\(file)"])
                }
                let mounted = labelled(1, label), good = labelled(2, label), bad = labelled(2, wrong, path: "wrong")
                check(!StreamRanking.permitsEpisodeHeadings(bad, title: title,
                          watchedFilename: mounted.behaviorHints?.filename, watching: mounted) &&
                      select([bad], watching: mounted, title: title).isEmpty &&
                      select([bad, good], watching: mounted, title: title, prepared: true) == [good],
                      "the numbered heading preserves the watched country and remake year \(wrong)")
                check(select([good], watching: mounted, title: title) == [good],
                      "the witnessed numbered edition remains available \(label)")
            }
            for heading in ["Ted Lasso S01E02", "Another Show S01E02", "Another.Show.S01E02"] {
                let unknown = headed(2, heading)
                check(select([unknown], watching: previous) == [unknown] &&
                      select([unknown, plain], watching: previous) == [plain],
                      "an unrelated numbered heading is a last resort on the proven episode \(heading)")
            }
            for (series, title, label, conflicting) in [
                ("Severance.2022", "Severance", "Severance (2022-2025)", "Severance (2010-2019)"),
                ("Severance.2024", "Severance", "Severance (2022–2025)", "Severance (2025–2027)"),
                ("Battlestar.Galactica.2003", "Battlestar Galactica", "Battlestar Galactica (2004)", "Battlestar Galactica (1978)"),
                ("Battlestar.Galactica.2004", "Battlestar Galactica", "Battlestar Galactica (2003)", "Battlestar Galactica (1978)"),
                ("House.of.Cards.2013", "House of Cards", "House of Cards (2014)", "House of Cards (2011)"),
                ("The.Office.US", "The Office", "The Office USA", "The Office UK"),
                ("The.Office.USA", "The Office", "The Office US", "The Office UK")
            ] {
                let playing = row(1, series: series)
                let observed = StreamRanking.WatchedSeries(watching: playing, title: title)
                for marker in ["S01", "S01 E02"] {
                    func labelled(_ name: String) -> CoreStream {
                        let file = row(2, series: series).behaviorHints!.filename!
                        return row(2, series: series, extra: ["description": "\(name) \(marker)\n\(file)"])
                    }
                    let next = labelled(label), wrong = labelled(conflicting)
                    check(observed.hasPlainHeading(next) && select([next], watching: playing, title: title) == [next] &&
                          select([next], watching: playing, title: title, prepared: true) == [next],
                          "a compatible edition heading still identifies the watched release \(label) \(marker)")
                    check(!observed.admits(wrong) && select([wrong], watching: playing, title: title).isEmpty,
                          "an incompatible year range, remake or country cannot pass \(conflicting) \(marker)")
                }
            }
            check(select([row(2, series: "House.of.Cards.2014")], watching: row(1, series: "House.of.Cards.2013"),
                         title: "House of Cards").isEmpty,
                  "one-year tolerance for a display heading cannot change the actual file edition")
            let translated = headed(2, "La Casa de Papel S01E02")
            check(select([translated], watching: headed(1, "La Casa de Papel S01E01")) == [translated],
                  "a repeated translated numbered heading does not change the show")
            for heading in ["1.44 GB (S01 pack)", "1.2 GB | Season 1", "42 min | S01 | 2160p",
                            "Half Loop - Season 1, Episode 2", "E02 S01", "Title: Half Loop",
                            "Example The Complete Season 1", "Example MULTi S01", "Example (Apple TV+) S01",
                            "Example TV Series S01", "[ TorrentCouch.net ] Example S01", "{TGx} Example S01",
                            "Other Show S01", "Other Show Season 1", "Title: Other Show", "9-1-1 S01 COMPLETE"] {
                let odd = headed(2, heading)
                let only = live(odd, watching: previous)
                check(picked(only) == [odd] && opens(odd, only) && select([odd], watching: previous, prepared: true) == [odd],
                      "the numbered release survives an unfamiliar display heading \(heading)")
                let pair = live(odd, watching: previous, siblings: [plain])
                check(picked(pair) == [plain] && select([odd, plain], watching: previous, prepared: true) == [plain],
                      "an ordinary heading comes first across duplicate deliveries \(heading)")
                check(select([odd, row(2, height: 1080)], watching: previous) == [odd],
                      "an ineligible plain file cannot displace a verified member \(heading)")
            }
            for (series, title, heading) in [("House.of.Cards.2013", "House of Cards", "House of Cards (2014) S01"),
                                              ("Battlestar.Galactica", "Battlestar Galactica (2003)", "Battlestar Galactica (2004) S01")] {
                let mounted = row(1, series: series, extra: ["description": heading])
                let next = row(2, series: series, extra: ["description": heading])
                check(select([next], watching: mounted, title: title) == [next],
                      "a repeated witnessed heading wins before comparing catalogue and folder years \(title)")
                let other = row(2, series: series, extra: ["description": heading.replacingOccurrences(
                    of: #"\([0-9]{4}\)"#, with: "(1978)", options: .regularExpression)])
                check(select([other], watching: mounted, title: title).isEmpty, "a different known edition stays refused \(title)")
            }
            for detail in ["Example S01 E01 to E08", "Example S01 (E01-E08) 2160p", "Example S01 E01-E08"] {
                let episode = headed(2, detail)
                let receipt = live(episode, watching: previous)
                check(picked(receipt) == [episode] && opens(episode, receipt),
                      "allow a numbered member under a covering pack heading \(detail)")
            }
            let run = "Example S01 E01-E03 + E05-E08"
            check(DebridFile.packCovers(run, season: 1, episode: 2) &&
                  DebridFile.packCovers(run, season: 1, episode: 8) &&
                  !DebridFile.packCovers(run, season: 1, episode: 4), "a gap between ranges must stay empty")
            for detail in ["Example S01 E01 to E08", "Example S01 E01-E08 1080p", run] {
                let episode = row(2, path: detail.replacingOccurrences(of: " ", with: "%20"))
                let receipt = live(episode, watching: previous)
                check(picked(receipt) == [episode] && opens(episode, receipt),
                      "a covering pack directory is not another episode \(detail)")
            }
            func file(_ number: Int, _ stem: String) -> CoreStream {
                let name = "Example.\(stem).2160p.WEB-DL.HEVC-Group.mkv"
                return row(number, leaf: name, extra: ["behaviorHints": ["filename": name, "bingeGroup": "watched"]])
            }
            for stem in ["S01.E02.03", "S01_E02_03", "S01.E02~E04", "S01.E02,E03", "S01 E02 (E03)", "S01 E02 03"] {
                let wrong = file(2, stem)
                let receipt = live(wrong, watching: previous)
                check(picked(receipt).isEmpty && !opens(wrong, receipt), "a multi-episode file cannot play for just E2 \(stem)")
            }
            func numbered(_ n: Int, _ folder: String) -> CoreStream {
                let name = "Example - 0\(n) (2160p).mkv"
                return row(n, path: folder.replacingOccurrences(of: " ", with: "%20"), leaf: name,
                           extra: ["behaviorHints": ["filename": name, "bingeGroup": "watched"]])
            }
            let absolute = numbered(1, "Example Season 1")
            let correct = numbered(2, "Example Season 1")
            check(WatchedRelease.matchesEpisode(correct, season: 1, episode: 2),
                  "an absolute episode in the correct season remains eligible")
            for folder in ["Example Season 2", "Example S2", "Example 2nd Season", "Season 2"] {
                let wrong = numbered(2, folder)
                let receipt = live(wrong, watching: absolute)
                check(!WatchedRelease.matchesEpisode(wrong, season: 1, episode: 2) &&
                      picked(receipt).isEmpty && !opens(wrong, receipt), "absolute numbers respect the season folder \(folder)")
            }
            for (one, two) in [(".Regraded", ".AI.Upscaled"), (".AI.Upscaled", ".AI.Enhanced"),
                               (".Upscaled", ".AI.Enhanced"), (".AI.Enhanced", ".Regraded")] {
                let wrong = row(2, label: two)
                let old = row(1, label: one)
                let receipt = live(wrong, watching: old)
                check(picked(receipt).isEmpty && !opens(wrong, receipt), "a different picture treatment is a different cut \(one) \(two)")
            }
        }
        let priorType = row(1, label: ".Upscaled")
        let sameType = row(2, label: ".Upscaled")
        check(select([sameType], watching: previous).isEmpty &&
              select([sameType], watching: priorType) == [sameType],
              "a matching treatment follows the watched release only")
        func requests(_ n: Int, _ headers: [String: String], server: String? = nil) -> CoreStream {
            let file = row(n).behaviorHints!.filename!
            return row(n, server: server ?? standard, extra: ["behaviorHints": [
                "filename": file, "bingeGroup": "watched", "proxyHeaders": ["request": headers]] as [String: Any]])
        }
        let publicHeaders = ["User-Agent": "Player", "Accept": "*/*"]
        let accepted = requests(2, publicHeaders)
        let start = requests(1, publicHeaders)
        check(select([accepted], watching: start) == [accepted] && select([accepted], watching: previous).isEmpty &&
              select([requests(2, publicHeaders, server: "https://other.example.org")], watching: start).isEmpty,
              "the simple media header belongs to this HTTPS origin and witnessed release")
        for headers in [["Cookie": "fixture"], ["Referer": "http://example.org/"], ["Referer": "https://example.org/?q=fixture"]] {
            let next = requests(2, headers), ticket = live(next, watching: requests(1, headers))
            check(picked(ticket).isEmpty && !opens(next, ticket),
                  "unverified request identity cannot displace a playable file")
        }
        for shown in ["Example S01E02 2160p WEB-DL HEVC-Group.mkv", "[www.site.org] " + namedFile,
                      namedFile.replacingOccurrences(of: ".mkv", with: "[site.org].mkv"),
                      namedFile.replacingOccurrences(of: ".mkv", with: ".mp4"),
                      namedFile.replacingOccurrences(of: "E02.", with: "E02.Arrival.")] {
            let next = row(2, extra: ["description": "\(shown)\n3 GB"])
            let ticket = live(next, watching: previous)
            check(picked(ticket) == [next] && opens(next, ticket),
                  "the add-on can format its display name differently from its verified file \(shown)")
        }
        for wrong in ["Other.S01E02.2160p.WEB-DL.HEVC-Group.mkv", "Example.S01E02.720p.WEB-DL.HEVC-Other.mkv"] {
            let next = row(2, extra: ["description": "Example S01E02\n\(wrong)\n3 GB"])
            check(picked(live(next, watching: previous)).isEmpty, "conflicting files still veto a repeated label")
        }
        let sampleName = namedFile.replacingOccurrences(of: "E02.", with: "E02.Sample.")
        let sampleLabel = row(2, extra: ["description": "\(sampleName)\n3 GB"])
        let sampleReply = live(sampleLabel, watching: previous)
        check(picked(sampleReply).isEmpty && !opens(sampleLabel, sampleReply),
              "a sample label contradicts a clean filename even in the episode title slot")
        for (number, expected) in [(2, true), (3, false)] {
            let name = "Example - S01E02 - 3 Days.2160p.WEB-DL.HEVC-Group.mkv"
            let item = row(2, path: "tt12345678/1/\(number)", leaf: name,
                           extra: ["behaviorHints": ["filename": name, "bingeGroup": "watched"]])
            let reply = live(item, watching: previous)
            check(picked(reply) == (expected ? [item] : []) && opens(item, reply) == expected,
                  "the numeric episode title exception still checks numbered routes \(number)")
        }
        let routeHash = String(repeating: "d", count: 40)
        for route in ["cfg/playback/\(routeHash)/0/0", "playback/realdebrid/\(routeHash)",
                      "play/realdebrid/auth/\(routeHash)", "tt12345678"] {
            for named in [true, false] {
                let prior = row(1, path: route + "/1", leaf: named ? "1/" + previous.behaviorHints!.filename! : "1")
                for (season, number) in [(1, 2), (1, 3), (2, 2)] {
                    let entry = row(2, path: route + "/\(season)", leaf: "\(number)" + (named ? "/" + namedFile : ""))
                    let ticket = live(entry, watching: prior)
                    if season == 1 && number == 2 {
                        check(picked(ticket) == [entry] && opens(entry, ticket),
                              "a matching provider coordinate remains playable \(route) \(named)")
                    } else {
                        check(picked(ticket).isEmpty && !opens(entry, ticket) &&
                              !WatchedRelease.matchesEpisode(entry, season: 1, episode: 2),
                              "a filename cannot overrule the provider season or episode \(route) \(named) \(season) \(number)")
                    }
                }
            }
        }
        for path in ["media/123/4", "files/\(routeHash)/3", "api/torrentio/\(routeHash)/1/3"] {
            let next = row(2, path: path)
            check(WatchedRelease.matchesEpisode(next, season: 1, episode: 2),
                  "unrelated numeric directories and single file indexes are not episode claims")
        }
        for marker in ["S01E02", "S01 E02", "S01.E02", "S01 EP02", "1x02"] {
            for label in ["", ".English"] {
                let name = row(2, label: label).behaviorHints!.filename!
                for text in ["Example \(marker)\n\(name)\n3 GB",
                             "🎬 Example \(marker)\n🎥 WEB-DL 🎞 HEVC\n📦 3 GB\n📄 \(name)"] {
                    let next = row(2, label: label, extra: ["description": text])
                    let ticket = live(next, watching: previous)
                    check(select([next], watching: previous) == [next] && picked(ticket) == [next] && opens(next, ticket),
                          "the heading and named member can agree on the same episode \(text)")
                }
            }
        }
        for other in ["S01E03", "S02 E02", "S01 E02E03", "1x02-03", "S01E02v2-E03",
                      "S01E02.x265 E03", "S01E02/03", "S01E02 / 03", "S01E02/03 2160p", "S01E02/03.WEB-DL",
                      "S01E02%2F03.mkv", "S01E02/03-English", "S01E02-E03.mkv"] {
            for text in ["Example \(other)\n\(namedFile)\n3 GB", "\(namedFile)\nExample \(other)\n3 GB"] {
                let next = row(2, extra: ["description": text])
                let ticket = live(next, watching: previous)
                check(select([next], watching: previous).isEmpty && picked(ticket).isEmpty && !opens(next, ticket),
                      "a conflicting label or a second episode vetoes the member \(text)")
            }
        }
        for range in ["S01 E01-E10", "S01.E01-E10", "S01 E01 - E10", "S01EP01-EP10",
                      "S01E01-E10", "S01E01-10", "S01E01-S01E10", "S01 E02–S01 E10", "S01E01-E02"] {
            let pack = "Example \(range) 2160p"
            for text in [pack, pack + "\n" + namedFile, pack + "\n" + namedFile + "\n3 GB",
                         pack + "\n" + namedFile + "\n👥 23\n💾 3.6 GB",
                         namedFile + "\n" + pack + "\n3 GB · 14 seeders",
                         pack + "\n" + namedFile + "\n👤 120 💾 3 GB ⚙️ Tracker",
                         "🎬 Example\n" + pack + "\n" + namedFile + "\n👤 89 💾 2.71 GB ⚙️ 1337x",
                         pack + "\n" + namedFile + "\n🎥 WEB-DL 🎞️ HEVC 📺 HDR10\n📦 2.7 GB ⏱️ 52m\n🌐 English",
                         pack + "\n" + namedFile + "\n🇬🇧 / 🇫🇷", pack + " 👤 89 💾 2.71 GB",
                         pack + "\n" + namedFile + "\n⚡ Ready 📦 2.7 GB 🔎 Site"] {
                let next = row(2, extra: ["description": text])
                let ticket = live(next, watching: previous)
                check(select([next], watching: previous) == [next] && picked(ticket) == [next] && opens(next, ticket),
                      "the proven member inside a season pack plays \(text)")
                let sibling = row(3, extra: ["description": text])
                check(picked(live(sibling, watching: previous)).isEmpty,
                      "a pack heading never proves an adjacent file \(text)")
            }
            let combined = "Example.\(range).2160p.WEB-DL.HEVC-Group.mkv"
            let ranged = row(2, leaf: combined, extra: ["description": pack,
                "behaviorHints": ["filename": combined, "bingeGroup": "watched"]])
            check(picked(live(ranged, watching: previous)).isEmpty, "never open a range as a member \(range)")
        }
        for suffix in ["/03", " / 03", "\\03", " - 11"] {
            check(!DebridFile.packCovers("Example S01 E01-E10" + suffix, season: 1, episode: 2, displayOnly: true),
                  "a pack with a third ordinal cannot be removed from the description")
        }
        for heading in ["Example S01E02-03", "Example S01 E02 - 3", "Example S01E01-10 2160p S02",
                        "Example S01 E01-E10/03", "Example S01 E01-E10 / 03", "Example S01 E01-E10 - 11",
                        "Example S01 E01-E10\n👤 120 💾 3 GB ⚙️ Tracker.S01E03",
                        "Example S01 E01-E10\nanother.mkv", "Example S01 E01-E10\nanother%2emkv",
                        "Example S01 E05-E10", "Example S01 E03-E01", "Example S02 E01-E10",
                        "Example S01E01-S02E10", "Other S01 E01-E10", "Example S01 E01-E10 S01E03",
                        "Example S01 E01-E10 E03", "Example S01 E01-E10\nE03",
                        "Example S01 E01-E10\nExample.S01E03.mkv", "Example S01 E01-E10\nSeason 2",
                        "Example S01 E01-E10\nExample S01E05-E09", "Example S01 E01-E10-E11"] {
            let next = row(2, extra: ["description": heading + "\n" + namedFile + "\n3 GB"])
            check(picked(live(next, watching: previous)).isEmpty, "a range cannot mask a conflict \(heading)")
        }
        let decorated = "[Crew] Example S01E02 [E5B2C3D4] 2160p.WEB-DL.HEVC-Group.mkv"
        func filename(_ value: String) -> CoreStream {
            row(2, leaf: value, extra: ["behaviorHints": ["filename": value, "bingeGroup": "watched"]])
        }
        for text in ["Episode: S01E02", "It's Always Sunny in Philadelphia\n3.1 GB", "La Casa de Papel\n3.1 GB",
                     "Example.S01E01-E10.2160p.WEB-DL.HEVC-Group\n" + namedFile] {
            let next = row(2, extra: ["description": text])
            let ticket = live(next, watching: previous)
            check(picked(ticket) == [next] && opens(next, ticket), "a matching metadata heading cannot veto an exact member " + text)
        }
        check(select([filename(decorated)], watching: previous) == [filename(decorated)],
              "a bracketed release credit and checksum keep the same verified team")
        for audio in ["Audio: DE", "Italian"] {
            let other = row(2, extra: ["description": audio])
            check(picked(live(other, watching: previous)) == [other], "a description can label the last available dub")
            SourcePreferences.$stub.withValue(languageOnly) {
                check(picked(live(other, watching: previous)).isEmpty, "My audio enforces the language in a description")
            }
        }
        for text in ["Episode: S01E03", "Example.S01E03-E10.2160p.WEB-DL\n" + namedFile,
                     "Other.S01E01-E10.2160p.WEB-DL\n" + namedFile, "Example.S01E03.2160p.WEB-DL\n" + namedFile] {
            let next = row(2, extra: ["description": text])
            check(picked(live(next, watching: previous)).isEmpty, "contradictory text cannot authorize the requested file")
        }
        for text in [decorated.replacingOccurrences(of: "-Group", with: "-Wrong"),
                     decorated.replacingOccurrences(of: "Example", with: "Other")] {
            check(select([filename(text)], watching: previous).isEmpty, "decorative credits cannot replace another series or team")
        }
        func pack(_ episode: Int, id: String, collection: String = "133", token: String = "fixture") -> CoreStream {
            row(episode, path: "media/bundle", leaf: "member",
                query: "?token=\(token)&torrent_id=\(collection)&file_id=\(id)")
        }
        let oldPack = pack(1, id: "32"), nextPack = pack(2, id: "37")
        let packGrant = live(nextPack, watching: oldPack)
        check(picked(packGrant) == [nextPack] && !opens(nextPack, packGrant, prepared: true) &&
              opens(nextPack, packGrant) && !opens(nextPack, packGrant),
              "one witnessed pack can serve a different verified episode by its explicit file ID")
        for bad in [pack(2, id: "32"), pack(2, id: "032"), pack(2, id: "37", collection: "134"),
                    pack(2, id: "37&file_id=38"), pack(2, id: "-2"), pack(3, id: "37"), pack(2, id: "37", token: "new"),
                    row(2, path: "media/bundle", leaf: "member", query: "?token=new&file_id=37")] {
            check(picked(live(bad, watching: oldPack)).isEmpty, "credential rotation or a conflicting pack is not a distinct file")
        }
        func requested(_ episode: Int, _ query: String) -> CoreStream {
            row(episode, path: "media/bundle", leaf: "member", query: "?token=fixture&" + query)
        }
        for key in ["torrent_id", "usenet_id"] {
            let prior = requested(1, key + "=25&file_id=0")
            for ids in ["=25&file_id=1", "=26&file_id=0"] {
                let next = requested(2, key + ids)
                let ticket = live(next, watching: prior)
                check(picked(ticket) == [next] && !opens(next, ticket, prepared: true) &&
                      !opens(next, live(next, deadline: 0, watching: prior)) && opens(next, ticket) && !opens(next, ticket),
                      "one supported pack or member change is live-only and exact")
                let refused = live(next, watching: prior)
                refused.directNext?.rejected = [EpisodeSourceReceipt.DirectNext.refusal(of: next)]
                check(picked(refused).isEmpty && !opens(next, refused), "a previously refused query member stays refused")
            }
            for ids in ["=25&file_id=0", "=26&file_id=1", "=025&file_id=0", "=0&file_id=0", "=-1&file_id=0",
                        "=26&file_id=0&redirect=true", "=26&file_id=0&target=other", "=26&file_id=0&action=delete",
                        "=26&file_id=0&file_id=1", "=26&file_id=0&usenet_id=77", "=26&file_id=0&torrent_id=77"] {
                let bad = requested(2, key + ids)
                check(picked(live(bad, watching: prior)).isEmpty && !opens(bad, live(bad, watching: prior)),
                      "ambiguous, unchanged and indirect query members stay blocked")
            }
        }
        for other in ["usenet_id=133&file_id=37", "other_id=133&file_id=37", "torrent_id=133&other=37"] {
            check(picked(live(requested(2, other), watching: oldPack)).isEmpty, "a query cannot switch locator type")
        }
        func labelled(_ name: String, _ episode: Int, about: String? = nil) -> CoreStream {
            var extra: [String: Any] = ["behaviorHints": ["filename": name, "bingeGroup": "watched"]]
            extra["description"] = about
            return row(episode, leaf: name, extra: extra)
        }
        let bareStart = labelled("S01E01.2160p.WEB-DL.HEVC-Group.mkv", 1)
        let bareNext = labelled("S01E02.2160p.WEB-DL.HEVC-Group.mkv", 2)
        let bareOther = labelled("S01E02.2160p.WEB-DL.French.HEVC-Group.mkv", 2)
        for item in [bareNext, bareOther] {
            let stale = live(item, armed: false, watching: bareStart)
            check(!opens(item, stale, prepared: true) && !opens(item, stale),
                  "an unarmed receipt cannot reuse a bare release after losing its live witness")
            let grant = live(item, watching: bareStart)
            check(picked(grant) == [item] && !opens(item, grant, prepared: true) &&
                  opens(item, grant) && !opens(item, grant),
                  "two bare season filenames from the same release need a live reply for the requested episode")
        }
        check(picked(live(bareOther, watching: bareStart, siblings: [bareNext])) == [bareNext],
              "the untagged bare file precedes a confirmed different language")
        SourcePreferences.$stub.withValue(languageOnly) {
            check(picked(live(bareOther, watching: bareStart)).isEmpty, "an explicit audio filter still wins on bare files")
        }
        for bad in [labelled("S01E03.2160p.WEB-DL.HEVC-Group.mkv", 2),
                    labelled("S01E02.2160p.WEB-DL.HEVC-Other.mkv", 2),
                    labelled("S01E02.2160p.WEB-DL.HEVC-Group.mkv", 2, about: "Unrelated.S01E02.2160p"),
                    labelled("Other.S01E02.2160p.WEB-DL.HEVC-Group.mkv", 2)] {
            check(picked(live(bad, watching: bareStart)).isEmpty, "a bare start cannot mask a release or title conflict")
        }
        for text in ["3 Days", "012 - The Storm"] {
            let next = labelled("Example - S01E02 - " + text + ".2160p.WEB-DL.HEVC-Group.mkv", 2)
            let grant = live(next, watching: previous)
            check(picked(grant) == [next] && opens(next, grant), "a number in an episode title is not a second episode")
        }
        let stats = "👤 47 💾 2.8 GB ⚙️ Tracker"
        for name in ["Example.S01E02.Let.It.Go.2160p.WEB-DL.HEVC-Group.mkv",
                     "Example - S01E02 - 3 Days.2160p.WEB-DL.HEVC-Group.mkv",
                     "Example - S01E02 - 012 - The Storm.2160p.WEB-DL.HEVC-Group.mkv"] {
            for about in [name, stats, name + "\n" + stats, name + "\n💾 3 GB"] {
                let next = labelled(name, 2, about: about)
                let ticket = live(next, watching: previous)
                check(picked(ticket) == [next] && opens(next, ticket), "an echoed filename or transfer stats do not change a numbered title")
            }
            for suffix in ["Audio: IT", "French", "Example.S01E03.2160p.WEB-DL.HEVC-Group.mkv",
                           "Other.S01E02.2160p.WEB-DL.HEVC-Group.mkv", stats + " S01E03", "💾 3 GB French"] {
                let bad = labelled(name, 2, about: name + "\n" + suffix)
                if suffix.contains("S01E0") {
                    check(picked(live(bad, watching: previous)).isEmpty, "an echoed filename never hides conflicting media")
                } else {
                    SourcePreferences.$stub.withValue(languageOnly) {
                        check(picked(live(bad, watching: previous)).isEmpty, "an echoed filename never hides conflicting audio")
                    }
                }
            }
        }
        for text in ["03", "E03", "3 WEB-DL", "3", "03 - Other", "3 Days S01E03"] {
            let bad = labelled("Example - S01E02 - " + text + ".2160p.WEB-DL.HEVC-Group.mkv", 2)
            check(picked(live(bad, watching: previous)).isEmpty, "a real range or contradictory number stays closed")
        }
        for separator in [" ", "_"] {
            func numbered(_ number: Int, series: String = "Example", crew: String = "Crew") -> CoreStream {
                let text = "[\(crew)] \(series) - 0\(number) [2160p][HEVC].mkv"
                return labelled(text.replacingOccurrences(of: " ", with: separator), number)
            }
            let current = numbered(1), next = numbered(2), third = numbered(3)
            let profileFile = StreamRanking.episodeFile(current)
            let snapshot = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: profileFile.grade?.rawValue, releaseTeamKey: profileFile.teamKey,
                numberedFileKey: profileFile.numberedFileKey)
            func numberedPick(_ rows: [CoreStream], season: Int = 1) -> [CoreStream] {
                let receipt = live(rows[0], watching: current, siblings: Array(rows.dropFirst()))
                let picked = owner.automaticGroups(receipt.groups ?? [], choice: snapshot, season: season, episode: 2,
                    directOnly: false, cold: receipt, checkingAudioFor: meta.name).flatMap(\.streams)
                if let first = picked.first {
                    check(receipt.admitsMemberForPlayback(first, url: first.playableURL!, base: base, meta: meta,
                        choice: snapshot, resolved: false, prepared: false), "the witnessed numbered file passes the one-shot issue")
                }
                return picked
            }
            check(numberedPick([third, next]) == [next], "direct first-season absolute numbering selects only the requested member")
            let name = next.behaviorHints!.filename!
            let japanese = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: "watched", audioLanguage: "ja", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: profileFile.grade?.rawValue, releaseTeamKey: profileFile.teamKey)
            func opensNumbered(_ text: String, manual: Bool) -> Bool {
                let item = labelled(name, 2, about: text)
                let input = live(item, watching: current)
                input.directNext = .init(seriesID: meta.libraryId, title: meta.name, season: 1, episode: 2,
                    current: current, excluded: [current.playableURL!], audio: "ja", selectedByViewer: manual)
                let selected = owner.automaticGroups(input.groups ?? [], choice: japanese, season: 1, episode: 2,
                    directOnly: false, cold: input, checkingAudioFor: meta.name).flatMap(\.streams)
                return selected == [item] && input.admitsMemberForPlayback(item, url: item.playableURL!, base: base,
                    meta: meta, choice: japanese, resolved: false, prepared: false)
            }
            for manual in [true, false] {
                for detail in ["Japanese", "Audio: Japanese", "🇯🇵", "🔊 Japanese", "Dual Audio", "MULTi",
                               "👤 47", "⚙️ Tracker", "🔍 Nyaa.si", "📺 2160p", "HEVC 10bit", "3.1 GB", "HDR", "Nyaa.si",
                               "👥 12", "Nyaa", "HEVC | AAC", "HEVC | EAC3 5.1"] {
                    check(opensNumbered(name + "\n" + stats + "\n" + detail, manual: manual) &&
                          opensNumbered(detail, manual: manual),
                          "a numbered episode tolerates a separate metadata line \(detail)")
                }
                for detail in ["OVA", "Movie", "Special", "Example - 03", "S01E03", "Another Show",
                               "⚙️ OVA", "👤 2 - 03", "👥 2 - 03", "Nyaa - 03", "HEVC | Movie",
                               "Other.Show.mkv", "Movie.mkv", "Japanese (E03)", "💾 3 GB\n03"] {
                    check(!opensNumbered(name + "\n" + stats + "\n" + detail, manual: manual),
                          "a conflicting edition or number cannot hide in the metadata \(detail)")
                }
            }
            for about in [stats, name + "\n" + stats, name + "\n💾 3 GB"] {
                let item = labelled(name, 2, about: about)
                check(numberedPick([item]) == [item], "season-one numbering survives a transfer summary")
            }
            check(numberedPick([labelled(name, 2, about: name + "\n" + stats + " - 03")]).isEmpty,
                  "a conflicting absolute number cannot hide in a transfer summary")
            for bad in [current, third, numbered(2, series: "Other"), numbered(2, crew: "Wrong")] {
                check(numberedPick([bad]).isEmpty, "an absolute filename cannot override the title, team or episode")
            }
        }
        do {
            func offered(_ number: Int, _ id: String, heading: String = "", team: String = "Ghost",
                         prefix: String = "", size: Int = 1_400_000_000) -> CoreStream {
                let title = number == 1 ? "An Old Friend" : "The Next Day"
                let file = "Example - S01E0\(number) - \(prefix)\(title) (2160p WEB-DL x265 \(team)).mkv"
                return row(number, path: id, leaf: file, extra: [
                    "description": heading.isEmpty ? file : heading + "\n" + file,
                    "behaviorHints": ["filename": file, "bingeGroup": "watched", "videoSize": size] as [String: Any]])
            }
            let playing = offered(1, "old")
            let facts = StreamRanking.episodeFile(playing)
            let snapshot = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile,
                addon: addon, bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: facts.grade?.rawValue, releaseTeamKey: facts.teamKey)
            func chosen(_ rows: [CoreStream], episodeTitle: String? = nil) -> CoreStream? {
                let ticket = live(rows[0], watching: playing, siblings: Array(rows.dropFirst()))
                let groups = owner.automaticGroups(ticket.groups ?? [], choice: snapshot, season: 1, episode: 2,
                    episodeTitle: episodeTitle, directOnly: false, cold: ticket, checkingAudioFor: meta.name)
                guard let selected = groups.first?.streams.first,
                      ticket.admitsMemberForPlayback(selected, url: selected.playableURL!, base: base, meta: meta,
                          choice: snapshot, resolved: false, prepared: false) else { return nil }
                return selected
            }
            func unmeasured(_ title: String, label: String = "", team: String = "Ghost") -> CoreStream {
                let file = "Example - S01E02 - \(title) (\(label)2160p WEB-DL x265 \(team)).mkv"
                return row(2, leaf: file, extra: ["description": file,
                    "behaviorHints": ["filename": file, "bingeGroup": "watched"]])
            }
            for label in ["MULTi ", "DUAL ", "ITA ENG ", "10bit "] {
                let episode = unmeasured("The Next Day", label: label)
                for title in ["Interview", "Recap", "Inside the Episode", "Previously On"] {
                    let clip = unmeasured(title)
                    check(chosen([clip, episode]) == episode && chosen([episode, clip]) == episode,
                          "with no sizes the full \(label)episode should win over \(title)")
                }
            }
            let ghost = unmeasured("The Next Day"), silence = unmeasured("The Next Day", team: "Silence")
            for name in [nil, "Le lendemain"] {
                check(chosen([silence, ghost], episodeTitle: name) == ghost &&
                      chosen([ghost, silence], episodeTitle: name) == ghost,
                      "a missing or translated catalogue title preserves the watched encoder")
            }
            for title in ["The Interview", "Inside the Episode", "Recap"] {
                let match = unmeasured(title)
                for name in [nil, "Le lendemain"] {
                    if title == "Inside the Episode" {
                        check(chosen([silence, match], episodeTitle: name) != match &&
                              chosen([match, silence], episodeTitle: name) != match &&
                              chosen([match], episodeTitle: title) == match,
                              "an explicit companion feature needs a matching catalogue title")
                        continue
                    }
                    check(chosen([silence, match], episodeTitle: name) == match &&
                          chosen([match, silence], episodeTitle: name) == match,
                          "another team cannot suppress an unmeasured episode named \(title)")
                }
            }
            let recap = unmeasured("Recap")
            check(chosen([recap, silence], episodeTitle: "Recap") == recap && chosen([recap]) == recap,
                  "keep a real episode called Recap and a sole unmeasured match")
            let exact = offered(2, "full", heading: "[ Archive ] Example S01")
            for rival in [offered(2, "different", team: "Silence"), offered(2, "dub", heading: "French"),
                          offered(2, "extra", prefix: "Interview - ", size: 130_000_000)] {
                check(chosen([rival, exact]) == exact && chosen([exact, rival]) == exact,
                      "the heading cannot promote another cut, language or short clip over the watched release \(rival.url ?? "")")
            }
        }
        for path in ["api/debrid/playback", "api/proxy", "direct"] {
            func member(_ episode: Int, _ suffix: String, _ id: String, size: Int = 1_400_000_000) -> CoreStream {
                let name = "Example.S01E0\(episode).2160p.WEB-DL.\(suffix).mkv"
                return row(episode, path: "\(path)/\(id)", leaf: name, extra: [
                    "behaviorHints": ["filename": name, "bingeGroup": "watched", "videoSize": size] as [String: Any]])
            }
            let other = member(2, "H.265.DDP5.1.Atmos-Other", "x", size: 7_900_000_000)
            for suffix in ["HEVC-Group", "x265.10bit.HDR.DDP5.1-NTb", "H264-ETHEL[EZTVx.to]"] {
                let watching = member(1, suffix, "old")
                let facts = StreamRanking.episodeFile(watching)
                let frozen = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile,
                    addon: addon, bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                    installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                    sourceGrade: facts.grade?.rawValue, releaseTeamKey: facts.teamKey)
                func winner(_ rows: [CoreStream]) -> CoreStream? {
                    let receipt = live(rows[0], watching: watching, siblings: Array(rows.dropFirst()))
                    let groups = owner.automaticGroups(receipt.groups ?? [], choice: frozen, season: 1, episode: 2,
                        directOnly: false, cold: receipt, checkingAudioFor: meta.name)
                    guard let selected = StreamRanking.rankedCandidates(groups, continuity: nil, binge: frozen.bingeGroup,
                        sticky: frozen.source, stickyAuthoritative: false, preserveChosenRelease: true,
                        desiredAudioLanguage: "en", qualityFloor: 2160, keepInstantSource: true, strictEpisode: true).first,
                        receipt.admitsMemberForPlayback(selected, url: selected.playableURL!, base: base, meta: meta,
                            choice: frozen, resolved: false, prepared: false) else { return nil }
                    return selected
                }
                let exact = member(2, suffix, "a"), rounded = member(2, suffix, "b", size: 1_410_000_000)
                for peers in [[other], [rounded], [other, rounded]] {
                    check(winner(peers + [exact]) == exact && winner([exact] + peers) == exact,
                          "the watched cut wins over another upload or a larger file \(path) \(suffix) \(peers.count)")
                }
                for label in ["Interview", "Previously.On", "Inside.The.Episode", "Bonus", "Extras"] {
                    let clip = member(2, label + "." + suffix, "clip", size: 300_000_000)
                    check(winner([clip, exact]) == exact && winner([exact, clip]) == exact,
                          "a clip label after the height must not inherit the size exception \(label) \(path) \(suffix)")
                }
                let bonus = member(2, "Behind.the.Scenes." + suffix, "c", size: 18_000_000)
                check(winner([bonus, other]) == other, "an extra must not defeat the complete episode")
                for reported in [1_360_000_000, 14_000_000_000] {
                    let mirror = member(2, suffix, "b", size: reported)
                    check(winner([mirror, other, exact]) == exact && winner([exact, other, mirror]) == exact,
                          "the same filename can carry a rounded size or the size of the season pack \(path) \(suffix)")
                }
            }
        }
        do {
            // Some rows report the size of the whole season pack. The right file with its own size is not a clip.
            let pack = 30_000_000_000
            let prior = row(1, size: pack), own = row(2, path: "play", size: 3_000_000_000)
            let other = row(2, path: "play", size: pack, credit: ".HEVC-Other")
            let french = row(2, label: ".FRENCH", path: "play", size: pack)
            let interview = row(2, label: ".Clip", path: "play", size: 300_000_000, extra: ["behaviorHints":
                ["filename": "Example.S01E02.Interview.2160p.WEB-DL.HEVC-Group.mkv", "bingeGroup": "watched",
                 "videoSize": 300_000_000] as [String: Any]])
            for peers in [[other], [french], [other, french], [interview, other]] {
                for rows in [peers + [own], [own] + peers] {
                    let ticket = live(rows[0], watching: prior, siblings: Array(rows.dropFirst()))
                    let chosen = owner.automaticGroups(ticket.groups ?? [], choice: choice, season: 1, episode: 2,
                        directOnly: false, cold: ticket, watching: prior, checkingAudioFor: meta.name).flatMap(\.streams)
                    check(chosen.first == own, "a pack size on the other rows cannot turn the right file into a clip")
                    check(select(rows, watching: prior).first == own, "the same for a list that is already loaded")
                }
            }
            func member(_ edition: String, team: String = "Group", size: Int = 3_000_000_000) -> CoreStream {
                let name = "Example.S01E02.\(edition).2160p.WEB-DL.HEVC-\(team).mkv"
                return row(2, path: "play", leaf: name, extra: ["behaviorHints":
                    ["filename": name, "bingeGroup": "watched", "videoSize": size] as [String: Any]])
            }
            for edition in ["REPACK", "PROPER", "REAL", "RERIP", "INTERNAL", "MULTi", "DUAL",
                            "ITA.ENG", "HDR", "Atmos", "PROPER.MULTi"] {
                let revised = member(edition)
                check(!StreamRanking.isExtra(revised, largest: Int64(pack), watched: Int64(pack), watchedFile: prior),
                      "a revision label cannot turn a member of the watched pack into a sample \(edition)")
                check(!StreamRanking.isNamedLike(prior, revised, episodeTitles: []),
                      "a revision alone cannot renew a saved link \(edition)")
                check(select([other, revised], watching: prior).first == revised,
                      "choose the revised member over another team's pack \(edition)")
            }
            for stray in [member("Interview.REPACK"), member("MULTi", team: "Other"),
                          member("REPACK", size: 95_000_000)] {
                check(StreamRanking.isExtra(stray, largest: Int64(pack), watched: Int64(pack), watchedFile: prior),
                      "a technical label cannot excuse a clip, foreign team or undersized file")
            }
            check(StreamRanking.isExtra(interview, largest: Int64(pack), watched: Int64(pack), watchedFile: prior) &&
                  StreamRanking.isNamedLike(prior, own, episodeTitles: []) &&
                  !StreamRanking.isNamedLike(prior, interview, episodeTitles: ["Half Loop"]) &&
                  StreamRanking.isNamedLike(prior, interview, episodeTitles: ["Interview"]) &&
                  !StreamRanking.isNamedLike(prior, french, episodeTitles: []) &&
                  !StreamRanking.isNamedLike(prior, other, episodeTitles: []), "only the watched name counts")
            let near = Int64(3_000_000_000)
            check(StreamRanking.isExtra(row(2, size: 60_000_000), largest: near, watched: near, watchedFile: row(1)) &&
                  !StreamRanking.isExtra(row(2, size: 300_000_000), largest: near, watched: near, watchedFile: row(1)),
                  "a tiny file with the right name does not replace a full episode")
        }
        let nearest = row(2, path: "one", size: 3_010_000_000)
        let farther = row(2, path: "two", size: 3_100_000_000)
        for preparing in [false, true] {
            for uploads in [[nearest, farther], [farther, nearest]] {
                check(select(uploads, watching: previous, prepared: preparing) == [nearest],
                      "for two verified uploads prefer the size nearest the watched file")
            }
            check(select([nearest, row(2, path: "one", size: 3_100_000_000)], watching: previous,
                         prepared: preparing).isEmpty, "conflicting sizes on one file path are ambiguous")
        }
        do {
            let ordinary = row(2, path: "play", leaf: "fileOne")
            for (host, count) in [(standard, 3_020_000_000), ("https://second.example.org", 3_000_000_000)] {
                let dub = row(2, server: host, path: "play", leaf: "fileTwo", size: count, extra: ["description": "French"])
                for pair in [[ordinary, dub], [dub, ordinary]] {
                    let ticket = live(pair[0], watching: previous, siblings: [pair[1]])
                    check(picked(ticket) == [ordinary] && opens(ordinary, ticket),
                          "a different dub cannot make an admitted named member ambiguous \(host)")
                }
            }
        }
        do {
            let prior = row(1, path: "dld", leaf: "before", query: "?token=zero")
            let first = row(2, path: "dld", leaf: "first", query: "?token=one")
            let clip = row(2, path: "dld", leaf: "interview", query: "?token=extra",
                           extra: ["behaviorHints": ["filename": "Example.S01E02.Interview.2160p.WEB-DL.HEVC-Group.mkv",
                               "bingeGroup": "watched", "videoSize": 300_000_000] as [String: Any]])
            for host in [standard, "https://store2.example.org"] {
                let second = row(2, server: host, path: "dld", leaf: "second", query: "?token=two", size: 3_500_000_000)
                for pair in [[first, second], [second, first]] {
                    for rows in [pair, [clip] + pair, pair + [clip]] {
                        let ticket = live(rows[0], watching: prior, siblings: Array(rows.dropFirst()))
                        check(picked(ticket).isEmpty && !opens(clip, ticket),
                              "contradictory deliveries cannot promote a clip to the full episode")
                    }
                }
            }
            let conflict = row(2, path: "dld", leaf: "first", query: "?token=one", size: 3_500_000_000)
            check(picked(live(first, watching: prior, siblings: [conflict])).isEmpty,
                  "conflicting sizes on one opaque handle stay blocked")
        }
        let previousHTTP = row(1, server: "http://a.example.org")
        let otherHTTP = row(2, server: "http://b.example.org")
        let longID = row(2, path: "movie/lookup", leaf: "19403859")
        func onePlay(_ next: CoreStream, watching: CoreStream = previous) -> Bool {
            let receipt = live(next, watching: watching)
            return picked(receipt) == [next] && select([next], watching: watching, prepared: true).isEmpty &&
                !opens(next, receipt, prepared: true) && opens(next, receipt) && !opens(next, receipt) &&
                !opens(next, live(next, deadline: 0, watching: watching)) &&
                !proof.admitsPrepared(next, url: next.playableURL!, base: base)
        }
        for next in [row(2, query: "?download"), row(2, label: ".English", query: "?name=&key=abc"),
                     row(2, query: "?inline&part=2"), row(2, query: "?filename=&part=2"),
                     longID, row(2, path: "item", leaf: "10000")] {
            check(onePlay(next), "an ordinary empty option or long storage ID stays live-only")
        }
        for bad in [row(2, query: "?token"), row(2, query: "?exp="), row(2, query: "?expires=&download"),
                    row(2, query: "?url="), row(2, query: "?target"), row(2, query: "?action=delete&inline"),
                    row(2, query: "?action"), row(2, query: "?sig=&name="), row(2, query: "?name=&name=another"),
                    row(2, path: "play", leaf: "0023"), row(2, path: "item", leaf: "9999"), otherHTTP] {
            let receipt = live(bad, watching: previous)
            check(picked(receipt).isEmpty && !opens(bad, receipt), "a control field, downgrade or conflicting coordinate stays closed")
        }
        check(onePlay(otherHTTP, watching: previousHTTP), "an already HTTP public transfer may rotate public delivery hosts")
        for bad in [row(2, server: "http://127.0.0.1:8080"), row(2, server: lan), row(2, server: folder)] {
            check(picked(live(bad, watching: previousHTTP)).isEmpty, "HTTP origin changes cannot reach a private network")
        }
        func unknown(_ leaf: String, digest: String? = nil) -> CoreStream {
            var hints: [String: Any] = ["bingeGroup": "watched", "videoSize": 3_000_000_000]
            hints["videoHash"] = digest
            return row(2, path: "play", leaf: leaf, extra: ["behaviorHints": hints])
        }
        let linkA = unknown("opaqueA"), linkB = unknown("opaqueB")
        check(picked(live(linkA, siblings: [linkB])) == [linkA], "two unknown handles for the wanted episode are a choice, not a contradiction")
        let onRoute = row(1, path: "play", leaf: "opaque0")
        let noName = unknown("opaque0")
        for watched in [onRoute, noName] {
            let offered = live(linkA, watching: watched, siblings: [linkB])
            check(picked(offered) == [linkA] && !opens(linkB, offered) && !opens(linkA, offered, prepared: true) &&
                  opens(linkA, offered) && !opens(linkB, offered) && !opens(linkA, offered),
                  "two compatible handles on the watched route grant one foreground open")
            check(picked(live(linkA, deadline: 0, watching: watched, siblings: [linkB])).isEmpty &&
                  picked(live(linkA, watching: watched, siblings: [linkB, noName])).isEmpty,
                  "an expired or repeated list cannot identify the next episode")
        }
        func handle(_ key: String, _ episode: Int, label: String = "Server 4K", host: String = standard,
                    path: String = "v3/assets") -> CoreStream {
            row(episode, server: host, path: path, leaf: key, extra: ["name": label,
                "description": "Example S01E0\(episode) 2160p", "behaviorHints": ["bingeGroup": "watched"]])
        }
        let mounted = handle("before", 1), firstHandle = handle("first", 2), other = handle("second", 2)
        let handles = live(firstHandle, watching: mounted, siblings: [other])
        check(picked(handles) == [firstHandle] && opens(firstHandle, handles) && !opens(other, handles),
              "a text-only episode may have equivalent delivery handles")
        for bad in [handle("other", 2, label: "[TB+] 4K"), handle("other", 2, label: "Server 1080p"),
                    handle("other", 2, host: "https://new.example.org"), handle("other", 2, path: "other"),
                    handle("other", 3), handle("other", 2, label: "[RD+] [TB+] 4K")] {
            check(picked(live(firstHandle, watching: mounted, siblings: [bad])) == [firstHandle],
                  "another server, picture, service or episode beside it does not hide the handle like the watched one")
        }
        let copyA = unknown("opaqueA", digest: "0123456789abcdef"), copyB = unknown("opaqueB", digest: "0123456789abcdef")
        let mirrors = live(copyA, siblings: [copyB])
        check(picked(mirrors) == [copyA] && !opens(copyB, mirrors) && opens(copyA, mirrors) && !opens(copyA, mirrors),
              "two unlabelled deliveries with one matching content identity have one live representative")
        check(picked(live(copyA, siblings: [unknown("opaqueB", digest: "1123456789abcdef")])).isEmpty &&
              picked(live(copyA, siblings: [linkB])).isEmpty, "missing or contradictory content identity remains ambiguous")
        let routed = "api/v1/proxy/"
        for label in ["", ".English", ".MULTi", ".English.French"] {
            let prior = row(1, label: label, path: routed + "cGxheTE")
            let next = row(2, label: label, path: routed + "cGxheTI")
            let active = live(next, watching: prior)
            check(select([next], watching: prior, prepared: true).isEmpty && picked(active) == [next] &&
                  !opens(next, live(next, deadline: 0, watching: prior)) && !opens(next, live(next, watching: previous)) &&
                  !opens(next, active, prepared: true) && opens(next, active) && !opens(next, active) &&
                  active.confirmsIssuedResolution(next, url: next.playableURL!, meta: meta),
                  "a mounted file proxy can issue the exact successor once, never from preparation")
        }
        let keyA = "Avb9Xh9zR2caHlzL0TrgVb", keyB = "Zn0yuH16izMCGF3GMgYeSQ"
        let mountedFile = row(1, path: routed + "e." + keyA + "." + keyB)
        let nextFile = row(2, path: routed + "e." + keyB + "." + keyA)
        check(onePlay(nextFile, watching: mountedFile),
              "a sealed path handle leaves the verified last filename intact for one live playback")
        for prefix in ["", "e.", "u."] {
            let prior = row(1, path: routed + prefix + keyA + "." + keyB)
            let next = row(2, path: routed + prefix + keyB + "-E7a-" + keyA + "." + keyA)
            let conflict = row(2, path: routed + prefix + keyB + "-E7-" + keyA + "." + keyA)
            check(onePlay(next, watching: prior), "changing a sealed delivery key cannot change the numbered episode")
            check(picked(live(conflict, watching: prior)).isEmpty && !opens(conflict, live(conflict, watching: prior)),
                  "a separate episode label inside a sealed key remains a contradiction")
            for season in ["-S3-", "_s08_", "-S2019_", "-S3_07-"] {
                let sealed = row(2, path: routed + prefix + keyB + season + keyA + "." + keyA)
                let watched = row(1, path: routed + prefix + keyA + season + keyB + "." + keyB)
                check(onePlay(sealed, watching: prior) && onePlay(next, watching: watched),
                      "a season spelled by a sealed key names no folder")
            }
            for label in ["-S3-E7-", "-S3E7-"] {
                let sealed = row(2, path: routed + prefix + keyB + label + keyA + "." + keyA)
                check(picked(live(sealed, watching: prior)).isEmpty, "a full episode label inside a sealed key remains a contradiction")
            }
        }
        let directory = row(2, path: "media/3f2a91bc-e123-4c1d-9a7e-0b1c2d3e4f52")
        let identified = live(directory, watching: previous)
        check(picked(identified) == [directory] && opens(directory, identified),
              "a UUID folder stays opaque even when one field spells an episode label")
        let numericAuth = row(2, path: routed + "e.4-aaaaaaaaaaaaaaaaaaaab." + keyB)
        check(onePlay(numericAuth, watching: mountedFile), "the envelope prefix is not an episode marker")
        for key in ["e..data", "e.auth.", "other.auth.data", "e.a.b.c", "e.bad%2Ftoken.member", "e.S01E03." + keyA,
                    "proxy", "resolve", "e." + keyA + "-S01E03-" + keyB + "." + keyB, String(repeating: "z", count: 4097)] {
            let item = row(2, path: routed + key)
            let ticket = live(item, watching: mountedFile)
            check(picked(ticket).isEmpty && !opens(item, ticket), "a malformed handle or conflicting coordinate is not a proxy file")
        }
        let play = "api/v1/debrid/playback/"
        let stream = "api/v1/engine/stream"
        // Some providers print the folder and the exact filename on a single line.
        for (earlier, later) in [("media", "media"), (routed + keyA, routed + keyB),
                               (play + keyA + "/-/" + keyA, play + keyB + "/-/" + keyB)] {
            for manual in [false, true] {
                func accepts(_ prefix: String) -> Bool {
                    let watching = row(1, path: earlier, extra: ["description": prefix + previous.behaviorHints!.filename! + "\n3 GB"])
                    let next = row(2, path: later, extra: ["description": prefix + namedFile + "\n3 GB"])
                    let reply = live(next, watching: watching)
                    reply.directNext?.selectedByViewer = manual
                    return picked(reply) == [next] && opens(next, reply)
                }
                for delimiter in [">", "→", "➜", "|", "»", "—", "-"] {
                    check(accepts("Example S01 2160p WEB-DL \(delimiter) "),
                          "an exact member can follow the folder on the same line \(delimiter)")
                }
                check(accepts("Name: "), "a file label may name the same episode")
                for prefix in ["Example.S01E03 > ", "Example.1x03 | ", "Example.S01E02.mkv → ",
                               "Other.mp4 — ", "Name: Other.Show."] {
                    check(!accepts(prefix), "the preceding text cannot conceal another file or episode \(prefix)")
                }
            }
        }
        // The decoder is the first place we may learn the file has only the wrong language.
        // Only a new reply may issue a sibling, even when all six use the same provider.
        // A failed open says nothing about the audio of a mirror. Two or more
        // copies can have exactly the same filename and different delivery URLs.
        func openingCopies(_ route: String, label: String, count: Int, manual: Bool) {
            func copy(_ number: Int, _ index: Int, suffix: String = "") -> CoreStream {
                let key = number == 1 ? keyA : keyB
                switch route {
                case "play": return row(number, label: label + suffix, path: play + key + "/-/" + key + "\(index)/" + keyA)
                case "proxy": return row(number, label: label + suffix, path: routed + key + "\(index)")
                case "engine": return row(number, label: label + suffix, path: stream, leaf: key + "\(index)")
                default: return row(number, label: label + suffix, path: "media/\(key)\(index)")
                }
            }
            let rows = (0..<count).map { copy(2, $0) }
            let first = rows[0], mounted = copy(1, 0)
            let issued = live(first, watching: mounted, siblings: Array(rows.dropFirst()))
            issued.directNext?.selectedByViewer = manual
            let caseName = "\(route) \(count) \(label) \(manual ? "selected" : "automatic")"
            guard picked(issued).contains(first), opens(first, issued) else {
                check(false, "the first file starts \(caseName)")
                return
            }
            check(issued.openingRetry(after: first, url: mounted.playableURL, choice: choice, maxHops: 4) == nil &&
                  issued.openingRetry(after: first, url: first.playableURL, choice: choice, maxHops: 0) == nil,
                  "no open retry after a URL change or with no remaining budget \(caseName)")
            let attempt = issued.openingRetry(after: first, url: first.playableURL, choice: choice, maxHops: 4)
            let next = EpisodeSourceReceipt(videoID: meta.videoId, owner: owner)
            guard next.resumeDirectNext(attempt, choice: choice) else {
                check(false, "a failed open advances only this release \(caseName)")
                return
            }
            check(next.directNext?.failedOpenings == 1 && next.directNext?.selectedByViewer == manual &&
                  !EpisodeSourceReceipt(videoID: meta.videoId, owner: owner).resumeDirectNext(attempt, choice: choice),
                  "an opening receipt can be spent once \(caseName)")
            let provider = EpisodeSourceProvider(source: .init(base: base, name: addon), videoID: meta.videoId,
                streamID: meta.videoId, metadataID: nil, matchesWatchedInstallation: true)
            let retained = next.remainingReply(seriesID: meta.libraryId, provider: provider)
            check((count == 1 ? retained == nil : retained?.streams == rows) &&
                  next.remainingReply(seriesID: meta.libraryId, provider: provider) == nil,
                  "only a still-live multi-file reply can save one lookup \(caseName)")
            if retained == nil {
                next.acceptWatched(.init(id: base, addon: addon, streams: rows), seriesID: meta.libraryId,
                                   provider: provider, deadline: .infinity)
            }
            let remaining = picked(next)
            // The ranker intentionally collapses equivalent names. Each new
            // pass must expose the first unspent copy in provider order.
            check(remaining.first == rows.dropFirst().first && remaining.allSatisfy { rows.dropFirst().contains($0) } &&
                  !opens(first, next) && (count == 1 || opens(rows[1], next)),
                  "an unopened mirror stays available \(caseName)")
            guard count > 1 else { return }
            if count == 2 {
                // A file the decoder has already identified as wrong cannot be tried again on a mirror.
                let mirrors = live(first, watching: mounted, siblings: [rows[1]])
                check(!mirrors.hasDifferentFile(after: first), "another address cannot repair the same low-resolution file")
                let replacement = copy(2, 2, suffix: ".REPACK")
                let wrong = live(first, watching: mounted, siblings: [rows[1], replacement])
                wrong.directNext?.selectedByViewer = manual
                let repaired = EpisodeSourceReceipt(videoID: meta.videoId, owner: owner)
                check(picked(wrong).contains(first) && opens(first, wrong), "decoder opens first member \(caseName)")
                check(wrong.hasDifferentFile(after: first), "an actual alternative can repair a decoded quality failure")
                let rejected = wrong.openingRetry(after: first, url: first.playableURL, choice: choice,
                                                  maxHops: 4, rejectedFile: true)
                check(repaired.resumeDirectNext(rejected, choice: choice) &&
                      repaired.remainingReply(seriesID: meta.libraryId, provider: provider) != nil &&
                      repaired.qualityFailure?.contains("resolution") == true && repaired.directNext?.failedOpenings == 1 &&
                      repaired.directNext?.selectedByViewer == manual &&
                      picked(repaired) == [replacement] &&
                      !opens(rows[1], repaired) && opens(replacement, repaired),
                      "a rejected picture skips its mirrors but can open a different matching file \(caseName)")
                for different in [true, false] {
                    let failed = live(first, watching: mounted, siblings: [rows[1]])
                    guard picked(failed).contains(first), opens(first, failed) else {
                        check(false, "the original address must open before the handoff")
                        return
                    }
                    if !different {
                        failed.acceptWatched(.init(id: base, addon: addon, streams: rows), seriesID: meta.libraryId,
                                             provider: provider, deadline: 0)
                    }
                    let another = EpisodeSourceReceipt(videoID: meta.videoId, owner: owner)
                    let fresh = failed.openingRetry(after: first, url: first.playableURL, choice: choice, maxHops: 4)
                    check(another.resumeDirectNext(fresh, choice: choice) &&
                          another.remainingReply(seriesID: different ? "other" : meta.libraryId, provider: provider) == nil &&
                          another.remainingReply(seriesID: meta.libraryId, provider: provider) == nil && picked(another).isEmpty,
                          "expired or foreign replies cannot grant a second play \(caseName)")
                }
            }
            check(next.openingRetry(after: rows[1], url: rows[1].playableURL, choice: choice, maxHops: 1) == nil,
                  "failed opens share one hop limit \(caseName)")
            var ticket = next
            for i in 1..<min(count, 5) {
                let again = ticket.openingRetry(after: rows[i], url: rows[i].playableURL, choice: choice, maxHops: 4)
                if i == 4 {
                    check(again == nil, "nine copies cannot restart the hop budget \(caseName)")
                    break
                }
                let fresh = EpisodeSourceReceipt(videoID: meta.videoId, owner: owner)
                guard fresh.resumeDirectNext(again, choice: choice) else {
                    check(false, "another failed mirror reuses only this target \(caseName)")
                    break
                }
                fresh.acceptWatched(.init(id: base, addon: addon, streams: rows), seriesID: meta.libraryId,
                    provider: .init(source: .init(base: base, name: addon), videoID: meta.videoId, streamID: meta.videoId,
                           metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
                let available = picked(fresh)
                check(available.first == rows.dropFirst(i+1).first &&
                      available.allSatisfy { rows.dropFirst(i+1).contains($0) } &&
                      (i+1 == count || opens(rows[i+1], fresh)), "skip every spent mirror \(caseName) \(i)")
                ticket = fresh
            }
        }
        for route in ["play", "proxy", "engine", "direct"] {
            for label in ["", ".English", ".MULTi"] {
                for count in [1, 2, 3, 9] {
                    for manual in [false, true] {
                        openingCopies(route, label: label, count: count, manual: manual)
                    }
                }
            }
        }
        func retryOpening(_ mounted: CoreStream, _ rows: [CoreStream], rotated: CoreStream, manual: Bool) {
            let refused = rows[0], second = rows[1]
            let issued = live(refused, watching: mounted, siblings: Array(rows.dropFirst()))
            issued.directNext?.selectedByViewer = manual
            check(select(rows, watching: mounted, prepared: true).isEmpty && !opens(refused, issued, prepared: true)
                  && picked(issued).contains(refused) && opens(refused, issued),
                  "the first \(manual ? "manual" : "automatic") provider action is only opened at play")
            check(issued.audioRetry(after: second, url: second.playableURL, choice: choice) == nil &&
                  issued.audioRetry(after: refused, url: second.playableURL, choice: choice) == nil,
                  "a different action cannot claim the decoder result")
            let retry = issued.audioRetry(after: refused, url: refused.playableURL, choice: choice)
            let newer = EpisodeSourceReceipt(videoID: meta.videoId, owner: owner)
            check(newer.resumeDirectNext(retry, choice: choice) && newer.directNext?.current == mounted &&
                  newer.directNext?.selectedByViewer == manual && newer.directNext?.excluded == [mounted.playableURL!] &&
                  newer.directNext?.issuedFreshResolution == nil && newer.directNext?.ranked.isEmpty == true &&
                  newer.directNext?.rejected.count == 1 && !opens(second, newer),
                  "carry only the watched source and a denial, never the spent provider link or another grant")
            func reply(_ rows: [CoreStream], expires: TimeInterval = .infinity) {
                newer.acceptWatched(.init(id: base, addon: addon, streams: rows), seriesID: meta.libraryId,
                    provider: .init(source: .init(base: base, name: addon), videoID: meta.videoId, streamID: meta.videoId,
                                    metadataID: nil, matchesWatchedInstallation: true), deadline: expires)
            }
            reply(rows, expires: 0)
            check(picked(newer).isEmpty && !opens(second, newer), "expired replies cannot revive provider permissions")
            reply([rotated])
            check(picked(newer).isEmpty && !opens(rotated, newer), "another handle cannot revive the refused filename")
            reply(rows)
            let eligible = picked(newer)
            check(!eligible.contains(refused) && !opens(refused, newer) && eligible.contains(second) &&
                  !opens(second, newer, prepared: true) && opens(second, newer) && !opens(second, newer),
                  "a fresh provider reply must open the verified sibling once after a decoder mismatch")
            let duplicate = EpisodeSourceReceipt(videoID: meta.videoId, owner: owner)
            check(!duplicate.resumeDirectNext(retry, choice: choice), "a provider retry cannot be spent twice")
        }
        let requests = ["", ".AAC", ".DDP", ".HDR", ".DTS", ".HEVC"].enumerated().map { i, tag in
            row(2, label: tag, path: play + keyB + "/-/" + keyB + "\(i)/" + keyA)
        }
        for manual in [false, true] {
            retryOpening(row(1, path: play + keyA + "/-/" + keyA + "/" + keyB), requests,
                         rotated: row(2, path: play + keyB + "/-/" + keyA + "/" + keyB), manual: manual)
        }
        // Opaque engine handles must also retry correctly after decoder refusal.
        for manual in [false, true] {
            retryOpening(row(1, path: stream, leaf: keyA),
                         [row(2, path: stream, leaf: keyB), row(2, label: ".DDP", path: stream, leaf: keyB + keyA)],
                         rotated: row(2, path: stream, leaf: keyA + keyB), manual: manual)
        }
        for label in ["", ".English"] {
            let source = row(1, label: label, path: play + keyA + "/-/" + keyA + "/" + keyB)
            let member = row(2, label: label, path: play + keyB + "/-/" + keyB + "/" + keyA)
            check(onePlay(member, watching: source), "opening a provider request is never a preparation step")
            let engine = row(2, label: label, path: stream, leaf: keyB)
            check(onePlay(engine, watching: row(1, label: label, path: stream, leaf: keyA)),
                  "a matching redirected media handle is live only")
            let leaf = row(2, label: label, path: stream, leaf: keyB + ".mkv")
            check(onePlay(leaf, watching: row(1, label: label, path: stream, leaf: keyA + ".mkv")),
                  "a media extension never converts a playback action to a preparable link")
        }
        for value in [keyA + "-E7a-" + keyB, keyB + "_2x" + keyA, keyB + "-04" + keyA] {
            let link = row(2, path: stream, leaf: value + ".mkv")
            check(StreamRanking.perFileURLLabel(link) == nil, "random locator characters are not an episode name")
        }
        for value in [keyA + "-S01E03-" + keyB, keyA + "-E7-" + keyB, keyA + "-French-" + keyB,
                      "Example.Season.1.Episode.03.2160p.WEB-DL.mkv", "Example.2x03.mkv"] {
            let item = row(2, path: stream, leaf: value)
            check(StreamRanking.perFileURLLabel(item) != nil && !opens(item, live(item, watching: previous)),
                  "an explicit episode or readable filename inside a delivery path retains its meaning")
        }
        let explicitAudio = row(2, path: stream, leaf: keyB + ".French")
        let wrongAudio = live(explicitAudio, watching: row(1, path: stream, leaf: keyA))
        SourcePreferences.$stub.withValue(languageOnly) {
            check(picked(wrongAudio).isEmpty && !opens(explicitAudio, wrongAudio),
                  "a language suffix after a handle still names the audio")
        }
        check(picked(wrongAudio) == [explicitAudio] && opens(explicitAudio, wrongAudio),
              "a verified language suffix is allowed when nothing else is available")
        let priorProxy = row(1, path: routed + "old")
        let dubbedProxy = row(2, label: ".French", path: routed + "new")
        let dubbedTicket = live(dubbedProxy, watching: priorProxy)
        check(picked(dubbedTicket) == [dubbedProxy] && opens(dubbedProxy, dubbedTicket),
              "the same verified proxy is usable when the only member is dubbed")
        for bad in [row(2, path: routed + "old"), row(2, path: "changed/proxy/new"), row(2, path: routed + "new/other"),
                    row(2, path: routed + "new", leaf: "another.mkv"), row(3, path: routed + "new"),
                    row(2, server: "https://other.example.org", path: routed + "new"),
                    row(2, server: "https://cdn.example.org:8443", path: routed + "new"),
                    row(2, server: "https://127.0.0.1", path: routed + "new"),
                    row(2, server: "http://cdn.example.org", path: routed + "new"),
                    row(2, path: routed + "new", query: "?target=another"), row(2, path: routed + "new", query: "?exp=1"),
                    row(2, path: routed + "new", query: "?redirect=true"), row(2, path: routed + "https%3A%2F%2Fexample.org"),
                    row(2, path: routed + "new", extra: ["requiresAuth": true]),
                    row(2, grade: "WEBRip", path: routed + "new"), row(2, height: 720, path: routed + "new"),
                    row(3, label: ".French", path: routed + "new"), row(2, path: routed + "new", release: "other")] {
            let ticket = live(bad, watching: priorProxy)
            check(picked(ticket).isEmpty && !opens(bad, ticket), "a proxy route, authority, opaque ID or member conflict fails closed")
        }
        func permanent(_ episode: Int, flag: String = "true", path: String = "v1/api/torrents", token: String = "fixture",
                       id: Int? = nil, server: String = standard) -> CoreStream {
            row(episode, server: server, path: path, leaf: "requestdl",
                query: "?token=\(token)&torrent_id=33&file_id=\(id ?? episode)&redirect=\(flag)")
        }
        let permanentPrior = permanent(1), permanentNext = permanent(2)
        check(onePlay(permanentNext, watching: permanentPrior) && !opens(permanentNext, live(permanentNext, watching: previous)),
              "a literal redirect option only continues the mounted file request")
        for bad in [permanent(2, flag: "false"), permanent(2, flag: "TRUE"), permanent(2, flag: "true&redirect=true"),
                    permanent(2, flag: "true&url=other"), permanent(2, flag: "true&action=delete"),
                    permanent(2, token: "changed"), permanent(2, id: 1), permanent(3),
                    permanent(2, server: "https://elsewhere.example.org")] {
            let ticket = live(bad, watching: permanentPrior)
            check(picked(ticket).isEmpty && !opens(bad, ticket), "an altered request never inherits the mounted flag")
        }
        for path in ["play", "v1/api/usenet", "v1/api/torrents/redirect"] {
            let bad = permanent(2, path: path), ticket = live(bad, watching: permanent(1, path: path))
            check(picked(ticket).isEmpty && !opens(bad, ticket), "a flag outside its supported endpoint is not a playback grant")
        }
        func proxy(_ episode: Int, host: String = "https://relay.example.org", profile: String = "home",
                   nested: String? = nil, additional: String = "", label: String = "") -> CoreStream {
            var components = URLComponents()
            components.queryItems = [.init(name: "d", value: nested ?? row(episode, label: label).url!),
                                     .init(name: "profile", value: profile)]
            return row(episode, label: label, server: host, path: "proxy", leaf: "stream",
                       query: "?" + components.percentEncodedQuery! + additional)
        }
        func namedRelay(_ n: Int, inner: Int? = nil, remote: String? = nil, account: String = "one") -> CoreStream {
            var components = URLComponents()
            components.queryItems = [.init(name: "d", value: row(inner ?? n, server: remote ?? standard).url),
                                     .init(name: "profile", value: account)]
            return row(n, server: "https://relay.example.org", path: "proxy/stream",
                       query: "?" + components.percentEncodedQuery!)
        }
        let known = namedRelay(1)
        check(onePlay(namedRelay(2), watching: known), "named stream proxy uses the same outer and inner member once")
        for bad in [namedRelay(2, inner: 3), namedRelay(2, account: "other"),
                    namedRelay(2, remote: "https://another.example.org"), namedRelay(2, remote: "https://127.0.0.1")] {
            let ticket = live(bad, watching: known)
            check(picked(ticket).isEmpty && !opens(bad, ticket), "changed profile, host or inner episode is not the mounted stream")
        }
        let rotated = row(1, path: "_token_abc1234/proxy/stream")
        check(onePlay(row(2, path: "_token_def4567/proxy/stream"), watching: rotated) &&
              !onePlay(row(2, path: "S01E03_abc1234/proxy/stream"), watching: rotated),
              "only the opaque handle can rotate on a verified stream route")
        let mountedProxy = proxy(1), nextProxy = proxy(2)
        for manual in [false, true] {
            retryOpening(mountedProxy, [nextProxy, proxy(2, label: ".AAC")],
                         rotated: proxy(2, nested: row(2, query: "?exp=4102444800").url), manual: manual)
        }
        check(onePlay(nextProxy, watching: mountedProxy), "only a previously used proxy may deliver the verified public file once")
        let declined = EpisodeSourceReceipt.DirectNext(seriesID: "series", title: "Example", season: 1, episode: 2,
            current: mountedProxy, excluded: [mountedProxy.playableURL!, nextProxy.playableURL!], audio: "en")
        check(!declined.permitsRetry(row(2)) &&
              !declined.permitsRetry(proxy(2, nested: row(2, query: "?exp=4102444800").url)),
              "a new wrapper or rotated signature cannot revive a refused file")
        check(!opens(nextProxy, live(nextProxy, watching: previous)) &&
              !opens(nextProxy, live(nextProxy, watching: proxy(1, profile: "other"))),
              "a new proxy or a changed configuration has no authority")
        for bad in [proxy(2, nested: row(1).url), proxy(2, nested: row(3).url),
                    proxy(2, nested: row(2, series: "Other").url), proxy(2, nested: row(2, height: 720).url),
                    proxy(2, nested: row(2, server: "https://192.168.1.5").url),
                    proxy(2, nested: row(2, server: "https://127.0.0.1").url),
                    proxy(2, nested: row(2, server: "http://public.example.org").url),
                    proxy(2, nested: row(2, query: "?exp=1").url), proxy(2, nested: row(2, query: "?target=other").url),
                    proxy(2, nested: row(2, path: "redirect").url), proxy(2, nested: nextProxy.url),
                    proxy(2, additional: "&go=https%3A%2F%2Fother.example.org"),
                    proxy(2, host: "https://other.example.org"), proxy(2, host: "https://192.168.1.5")] {
            let request = live(bad, watching: mountedProxy)
            check(picked(request).isEmpty && !opens(bad, request), "a proxy cannot conceal a contradictory or indirect destination")
        }
        let labelledRedirect = row(2, label: ".English", query: "?continue=https%3A%2F%2Fother.example.org")
        for prepared in [false, true] {
            check(select([labelledRedirect], watching: previous, prepared: prepared).isEmpty,
                  "even a labelled member cannot carry a nested destination")
        }
        let labelledLAN = row(2, label: ".English", server: lan)
        check(!proof.admitsPrepared(labelledLAN, url: labelledLAN.playableURL!, base: base) &&
              select([labelledLAN], watching: previous).isEmpty && select([labelledLAN], watching: row(1, server: lan),
              prepared: true).isEmpty, "a known-language label cannot bypass a local playback grant")
        let signed = row(2, query: "?sig=a"), second = row(2, query: "?sig=b")
        for label in ["", ".English"] {
            let a = row(2, label: label, query: "?sig=a"), b = row(2, label: label, query: "?sig=b")
            check(select([a, b], watching: previous) == [a] && select([b, a], watching: previous) == [b],
                  "two rotated signatures identify one live file in provider order")
            check(select([a, b], watching: previous, prepared: true).isEmpty && select([a], watching: nil).isEmpty &&
                  select([a], watching: previous) == [a] &&
                  proof.admitsFreshMember(a, url: a.playableURL!, base: base, watching: previous,
                      season: 1, episode: 2, title: "Example") && !proof.admitsPrepared(a, url: a.playableURL!, base: base),
                  "a single current signature is live only and cannot grant a stored pick")
        }
        for other in [signed, row(2, query: "?sig=b", size: 400_000_000),
                      row(2, query: "?sig=b", release: "other"), row(2, query: "?sig=b&exp=1"),
                      row(2, query: "?sig=b&exp=invalid"), row(2, query: "?sig=b&target=other"),
                      row(2, query: "?sig=b", extra: ["token": "fixture"])] {
            check(select([signed, other], watching: previous).isEmpty, "a disputed signature does not authorize either copy")
        }
        let signedHints = ["behaviorHints": ["bingeGroup": "watched", "filename": "Example.S01E02.2160p.WEB-DL.HEVC-Group.mkv",
            "videoSize": 3_000_000_000, "videoHash": "0123456789abcdef"] as [String: Any]]
        let hashed = row(2, query: "?sig=a", extra: signedHints)
        check(select([hashed, row(2, query: "?sig=b", extra: signedHints)], watching: previous) == [hashed],
              "matching video hashes corroborate rotated signatures")
        check(select([signed, row(2, query: "?signature=a")], watching: previous) == [signed],
              "rotating the signature field never creates two candidates")
        check(select([signed, second, row(2, query: "?sig=c", size: 9)], watching: previous).isEmpty,
              "a third conflicting row defeats signature grouping")
        for bad in [row(2, server: "http://127.0.0.1:3000"), row(2, server: "http://169.254.169.254:3000"),
                    row(2, server: "http://192.168.1.6:3000"), row(2, server: "http://192.168.1.5:3001"),
                    row(2, server: lan, path: "redirect"), row(2, server: lan, query: "?url=other"),
                    row(2, server: lan, query: "?exp=1"), row(2, label: ".French", server: lan),
                    row(2, server: lan, extra: ["requiresAuth": true])] {
            check(select([bad], watching: row(1, server: lan)).isEmpty, "a home delivery cannot change authority or evidence")
        }
        check(select([row(2, server: "http://127.0.0.1:3000")], watching: row(1, server: "http://127.0.0.1:3000")).isEmpty,
              "even a witnessed loopback address cannot authorize another request")
        check(select([row(2, server: port)], watching: nil).isEmpty &&
              select([row(2, query: query)], watching: nil).isEmpty,
              "an unowned port or query is not a witnessed delivery")
        check(select([opaque], watching: nil).isEmpty &&
              select([row(2, path: "playback", leaf: "a1234xy1")], watching: mountedOpaque).isEmpty,
              "a new route or repeat opaque locator cannot name the next file")
        let translated = row(1, series: "Local.Name")
        for wrong in [row(2, series: "Different"), row(3, series: "Local.Name"),
                      row(2, series: "Local.Name", extra: ["description": "Different.S01E02"]),
                      row(2, series: "Local.Name", leaf: "Different.S01E02.2160p.WEB-DL.HEVC-Group.mkv")] {
            check(select([wrong], watching: translated).isEmpty, "the watched title cannot excuse a contradictory member")
        }
        let replay = EpisodeSourceReceipt(videoID: "next", owner: owner)
        replay.directNext = .init(seriesID: "series", title: "Example", season: 1, episode: 2,
            current: previous, excluded: [previous.playableURL!], audio: "en")
        let video = CoreVideo(id: "next", title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
        for (rows, expected) in [([rip], [rip]), ([mp4], [mp4]), ([signed, second], []), ([opaque], [])] {
            replay.acceptWatched(.init(id: base, addon: addon, streams: rows), seriesID: "series",
                provider: .init(source: .init(base: base, name: addon), videoID: "next", streamID: "next",
                                metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
            let result = replay.recoverDirectNext(video, choice: choice) { $0.flatMap(\.streams) }
            check((result?.candidates ?? []) == expected && replay.directNext?.ranked == expected,
                  "only verified direct members may survive a final cold refind")
        }
        // A changed file-specific release token is useful only with an unchanged
        // namespace, service, edition, installation and verified episode.
        for tag in ["MULTi", "DUAL", "English", "French", "ENG.FRE", "MULTi.Ukr"] {
            let file = "Example.S01E02.1080p.WEB-DL.DDP5.1.H.264.\(tag)-FLUX.mkv".lowercased()
            check(StreamRanking.perFileTeam(file) == "flux", "an audio label after the codec preserves the team \(tag)")
        }
        for suffix in ["H.264.Subtitles-FLUX", "H.264.Other-FLUX", "H.264.MULTi.ENG.FRE-FLUX",
                       "MULTi-FLUX", "H.264.MULTi-French", "H.264-Hungarian", "H.264-Ukr"] {
            let file = "[MULTi] Example.S01E02.1080p.WEB-DL.\(suffix).mkv".lowercased()
            check(StreamRanking.perFileTeam(file) == nil, "neither an arbitrary tag nor a language can prove a team \(suffix)")
        }
        for namespace in ["provider", "multisource|service"] {
            let playing = namespace + "|" + String(repeating: "a", count: 40)
            let following = namespace + "|" + String(repeating: "b", count: 40)
            let current = row(1, release: playing)
            let watched = WatchedRelease(installed: [(base, addon)], profile: profile, installation: choice.installation,
                addon: addon, release: playing, language: "en", resolution: 2160, measured: 2160, instant: true,
                sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)!
            func perFile(_ next: CoreStream, mine: Bool = false) -> [CoreStream] {
                var prefs = StubPrefs()
                prefs.preferredAudioOnly = mine
                prefs.noFiltersActive = !mine
                return SourcePreferences.$stub.withValue(prefs) {
                    watched.directNextGroups([.init(id: base, addon: addon, streams: [next])],
                        title: meta.name, season: 1, episode: 2, watching: current, audio: "en",
                        excluding: [current.playableURL!]).flatMap(\.streams)
                }
            }
            for label in ["", ".English"] {
                let item = row(2, label: label, release: following)
                check(perFile(item) == [item] && perFile(item, mine: true) == [item],
                      "a verified series edition may use a new file-specific token")
            }
            func runRequest(_ language: String?, manual: Bool, label: String = "", deadline: TimeInterval = .infinity,
                            mismatch: Bool = false, noTeam: Bool = false, offer: CoreStream? = nil,
                            before: [CoreStream] = [], priorCredit: String? = nil) -> Bool {
                let credit = noTeam ? "" : ".HEVC-Group"
                let current = row(1, release: playing, credit: priorCredit ?? credit)
                let file = StreamRanking.episodeFile(current)
                let snapshot = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                    bingeGroup: playing, audioLanguage: language, resolution: 2160, watchedClass: .instant,
                    installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                    sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
                let next = offer ?? row(2, label: label, release: following, credit: credit)
                let ticket = live(before.first ?? next, deadline: deadline, watching: current,
                                  siblings: before.isEmpty ? [] : Array(before.dropFirst()) + [next])
                ticket.directNext = .init(seriesID: meta.libraryId, title: meta.name, season: 1, episode: 2, current: current,
                    excluded: [current.playableURL!], audio: language ?? "und", selectedByViewer: manual)
                let result = ticket.recoverDirectNext(video, choice: snapshot) { $0.flatMap(\.streams) }
                guard result?.candidates == [next] else { return false }
                if mismatch {
                    ticket.acceptWatched(.init(id: base, addon: addon, streams: [row(3, release: following)]),
                        seriesID: meta.libraryId, provider: .init(source: .init(base: base, name: addon),
                        videoID: meta.videoId, streamID: meta.videoId, metadataID: nil, matchesWatchedInstallation: true),
                        deadline: .infinity)
                }
                func issue() -> Bool {
                    ticket.admitsMemberForPlayback(next, url: next.playableURL!, base: base, meta: meta,
                                                   choice: snapshot, resolved: false, prepared: false)
                }
                guard let proof = ticket.owner.watchedRelease(snapshot, watching: current) else { return false }
                func confirms(_ row: CoreStream, at url: URL) -> Bool {
                    ticket.owner.confirmsMember(proof, row: row, url: url, meta: meta, ref: nil,
                                                providers: nil, receipt: ticket)
                }
                check(!confirms(next, at: next.playableURL!), "a choice alone cannot admit an unlabelled track")
                let opened = issue()
                if opened {
                    check(confirms(next, at: next.playableURL!),
                          "the exact issued file can play even when its audio track has no language")
                    check(!confirms(next, at: current.playableURL!)
                          && !confirms(row(3, release: following), at: next.playableURL!),
                          "no other file, episode or address can use the same receipt")
                    if SourcePreferences.reading.preferredAudioOnly {
                        check(!ticket.owner.canPlayOtherMain(proof, row: next, url: next.playableURL, meta: meta,
                              ref: nil, providers: nil, receipt: ticket), "My audio still forbids another main track")
                        return !issue() && ticket.confirmsIssuedResolution(next, url: next.playableURL!, meta: meta)
                    }
                    check(ticket.owner.canPlayOtherMain(proof, row: next, url: next.playableURL, meta: meta,
                        ref: nil, providers: nil, receipt: ticket) == (language != nil),
                        "a proven per-file release can play its only real main track")
                    let granted = ticket.owner.audioAdmission(proof, row: next, url: next.playableURL,
                        meta: meta, ref: nil, providers: nil, receipt: ticket, preparedLaunch: false,
                        episode: 3, source: 5, committed: nil)
                    func reopen(_ saved: EpisodeSourceOwner.AudioAdmission?, _ stream: CoreStream,
                                episode: Int = 3, source: Int = 5, url: URL? = nil,
                                target: PlaybackMeta? = nil) -> EpisodeSourceOwner.AudioAdmission? {
                        ticket.owner.audioAdmission(proof, row: stream, url: url ?? stream.playableURL,
                            meta: target ?? meta, ref: nil, providers: nil, receipt: nil, preparedLaunch: false,
                            episode: episode, source: source, committed: saved)
                    }
                    check(reopen(granted, next)?.permitsOtherMain == (language != nil),
                          "the exact committed episode reopens without retaining its source collection")
                    let rebound = granted?.reissuingMount(episode: 3, source: 5)
                    let twice = rebound?.reissuingMount(episode: 3, source: 6)
                    check(reopen(rebound, next, source: 6)?.permitsOtherMain == (language != nil) &&
                          reopen(twice, next, source: 7)?.permitsOtherMain == (language != nil),
                          "same-file retries keep the approved main track on the new generation")
                    check(granted?.reissuingMount(episode: 4, source: 5) == nil &&
                          rebound?.reissuingMount(episode: 3, source: 5) == nil &&
                          reopen(rebound, next) == nil && reopen(rebound, current, source: 6) == nil &&
                          reopen(rebound, next, source: 6, url: current.playableURL) == nil,
                          "reissuing cannot skip a generation, change files or authorize a different address")
                    check(reopen(nil, next) == nil && reopen(granted, next, episode: 4) == nil &&
                          reopen(granted, next, source: 6) == nil && reopen(granted, next, url: current.playableURL) == nil &&
                          reopen(granted, current, url: next.playableURL) == nil &&
                          reopen(granted, next, target: PlaybackMeta(libraryId: meta.libraryId, videoId: "off-target",
                              type: meta.type, name: meta.name, poster: nil, season: 1, episode: 3)) == nil,
                          "admission cannot cross episode, file, address or selection generations")
                    SourcePreferences.$stub.withValue(languageOnly) {
                        check(reopen(rebound, next, source: 6)?.permitsOtherMain != true,
                              "retries honor a newly selected language-only filter")
                        check(reopen(granted, next)?.permitsOtherMain != true,
                              "enabling a language-only filter supersedes the stored permission")
                    }
                    let rotated = row(2, label: label, query: "?sig=renewed", release: following, credit: credit)
                    let panel = WatchedRelease.Panel(titleID: meta.libraryId, videoID: meta.videoId, groups: [],
                        evidence: [.init(id: base, addon: addon, streams: [rotated])],
                        resumeInstallation: proof.installation)
                    func renew(_ old: CoreStream, _ replacement: CoreStream, _ evidence: WatchedRelease.Panel?)
                        -> EpisodeSourceOwner.AudioAdmission? {
                        granted?.renewed(from: old, at: next.playableURL!, to: replacement,
                                         url: replacement.playableURL!, evidence: evidence)
                    }
                    let renewed = renew(next, rotated, panel)
                    let refreshed = rebound?.renewed(from: next, at: next.playableURL!, to: rotated,
                                                       url: rotated.playableURL!, evidence: panel)
                    check(reopen(refreshed, rotated, source: 6)?.permitsOtherMain == (language != nil) &&
                          reopen(refreshed, next, source: 6) == nil, "a verified refresh can follow a reload")
                    check(reopen(renewed, rotated)?.permitsOtherMain == (language != nil) &&
                          reopen(renewed, next) == nil && renew(next, rotated, nil) == nil &&
                          renew(current, rotated, panel) == nil && renew(next, current, panel) == nil,
                          "only fresh evidence of the same installed file updates its address")
                    let installation = ticket.directNext?.issuedInstallation
                    ticket.directNext?.issuedInstallation = "another"
                    check(!confirms(next, at: next.playableURL!), "a different installation cannot grant a decoder track")
                    ticket.directNext?.issuedInstallation = installation
                    check(!issue() && ticket.confirmsIssuedResolution(next, url: next.playableURL!, meta: meta),
                          "one verified per-file member authorizes only the issued address")
                }
                return opened
            }
            for manual in [false, true] {
                let codec = ".DDP5.1.H.264"
                func follows(_ from: String, _ to: String, audio: String? = "en", before: [CoreStream] = []) -> Bool {
                    runRequest(audio, manual: manual, offer: row(2, release: following, credit: to),
                               before: before, priorCredit: from)
                }
                func beforeHeight(_ labels: String, team: String = "", note: String = "") -> CoreStream {
                    let filename = "Example.S01E02.\(labels).2160p.WEB-DL\(codec)\(team).mkv"
                    return row(2, leaf: filename, extra: [
                        "description": note, "behaviorHints": ["filename": filename, "bingeGroup": following,
                        "videoSize": 3_000_000_000] as [String: Any]])
                }
                SourcePreferences.$stub.withValue(languageOnly) {
                    for labels in ["MULTi", "Half.Loop.MULTi", "dual", "ITA.ENG", "ENG.HIN", "ENG"] {
                        for team in ["", "-FLUX"] {
                            check(runRequest("en", manual: manual, offer: beforeHeight(labels, team: team),
                                             priorCredit: codec + team),
                                  "the same numbered file can gain a leading audio list \(labels) \(team)")
                        }
                    }
                    for labels in ["ITA.HIN", "French", "ITA.ENG.SUBS"] {
                        check(!runRequest("en", manual: manual, offer: beforeHeight(labels), priorCredit: codec),
                              "a foreign file or subtitles alone cannot satisfy My audio \(labels)")
                    }
                    for field in ["Audio: French", "Audio: Italian | Subs: English"] {
                        check(!runRequest("en", manual: manual, offer: beforeHeight("ITA.ENG", note: field),
                                          priorCredit: codec), "an explicit different track is checked independently")
                    }
                }
                let plain = codec + "-FLUX"
                for label in ["MULTi", "DUAL", "English", "French", "English.French"] {
                    let labelled = codec + "." + label + "-FLUX"
                    check(follows(plain, labelled) && follows(labelled, plain) && follows(plain, labelled, audio: nil),
                          "an audio marker before the same team survives a new file ID in either direction \(label)")
                }
                SourcePreferences.$stub.withValue(languageOnly) {
                    check(!follows(plain, codec + ".French-FLUX"), "a team after the audio label cannot bypass My audio")
                }
                for label in ["MULTi", "DUAL"] {
                    check(follows(codec, "." + label + codec) && follows("." + label + codec, codec),
                          "an uncredited technical ending also permits \(label) before the codec")
                    for ending in ["", codec] {
                        let marked = ending + "." + label
                        check(follows(ending, marked) && follows(marked, ending),
                              "only a mixed marker changed on an uncredited technical ending \(label)")
                        let alternate = row(2, release: namespace + "|" + String(repeating: "c", count: 40), credit: marked)
                        check(follows(ending, ending, before: [alternate]), "an exact uncredited ending still wins over \(label)")
                    }
                }
                check(!follows(plain, codec + ".MULTi-Other") && !follows(plain, codec + ".Unexpected-FLUX") &&
                      !follows(codec, ".DDP5.1.H.265.MULTi"), "a changed team or codec cannot borrow a release")
                check(!follows(codec, codec + ".French") && !follows(codec + ".French.MULTi", codec + ".French"),
                      "a changed uncredited filename cannot establish a single different language")
                check(runRequest(nil, manual: manual, noTeam: true),
                      "a missing player language and team credit do not veto a numbered per-file match")
                let alternative = row(2, label: ".English", release: namespace + "|" + String(repeating: "c", count: 40), credit: "")
                check(runRequest("en", manual: manual, noTeam: true, before: [alternative]),
                      "an uncredited file with the same technical ending precedes one with an added language")
                check(!runRequest("en", manual: manual, label: ".French", noTeam: true),
                      "a changed filename without a team cannot establish a different-language fallback")
                let otherTrack = row(2, release: following, extra: ["description": "Audio: French"], credit: "")
                check(runRequest("en", manual: manual, noTeam: true, offer: otherTrack),
                      "a confirmed different track remains playable on the matching uncredited filename")
                SourcePreferences.$stub.withValue(languageOnly) {
                    check(!runRequest("en", manual: manual, noTeam: true, offer: otherTrack),
                          "language-only still declines a confirmed different track")
                }
                check(!runRequest(nil, manual: manual, deadline: 0, noTeam: true),
                      "an expired reply cannot identify an uncredited per-file match")
                for conflict in [row(2, series: "Other", release: following, credit: ""),
                                 row(3, release: following, credit: ""),
                                 row(2, grade: "WEBRip", release: following, credit: ""),
                                 row(2, height: 1080, release: following, credit: ""),
                                 row(2, release: following, extra: ["name": "[AD+] 4K"], credit: ""),
                                 row(2, release: "other|" + following, credit: ""),
                                 row(2, release: following)] {
                    check(!runRequest(nil, manual: manual, noTeam: true, offer: conflict),
                          "unknown audio never establishes the identity of a conflicting per-file member")
                }
                check(runRequest("en", manual: manual, label: ".French"),
                      "unattended and drawer switches both admit the final same-team dub")
                for language in ["en", nil] {
                    check(runRequest(language, manual: manual), "a live per-file proof works for initiated and manual advances")
                    check(!runRequest(language, manual: manual, deadline: 0) && !runRequest(language, manual: manual, mismatch: true),
                          "a stale or superseded per-file reply grants no playback")
                }
            }
            for label in ["", ".English"] {
                let otherCut = row(2, grade: "BluRay.REMUX", label: label, release: following)
                let rightCut = row(2, label: label, release: following)
                let reply = CoreStreamSourceGroup(id: base, addon: addon, streams: [otherCut, rightCut])
                let eligible = watched.directNextGroups([reply], title: meta.name, season: 1, episode: 2,
                    watching: current, audio: "en", excluding: [current.playableURL!]).flatMap(\.streams)
                check(perFile(otherCut).isEmpty && eligible == [rightCut],
                      "a higher grade is a different release when only the group prefix is stable")
            }
            let dubbed = row(2, label: ".French", release: following)
            let unwritten = row(2, release: following)
            func issuedStart(_ item: CoreStream, prepared: Bool = true, url: URL? = nil) -> Bool {
                owner.canPlayOtherMain(watched, row: item, url: url ?? item.playableURL, meta: meta,
                                       ref: nil, providers: nil, receipt: nil, preparedLaunch: prepared)
            }
            check(issuedStart(dubbed) && issuedStart(unwritten), "a verified cold launch can play the only main track")
            check(!issuedStart(dubbed, prepared: false) && !issuedStart(dubbed, url: current.playableURL) &&
                  !issuedStart(row(3, label: ".French", release: following)) &&
                  !issuedStart(row(2, label: ".French", release: "elsewhere|" + String(repeating: "b", count: 40))),
                  "cold audio fallback cannot outlive its launch or change episode, origin or address")
            SourcePreferences.$stub.withValue(languageOnly) {
                check(!issuedStart(dubbed), "an explicit audio filter stays in force on the first decoder admission")
            }
            check(perFile(dubbed) == [dubbed] && perFile(dubbed, mine: true).isEmpty,
                  "only an unlocked final reply can offer a matching per-file dub")
            let perFileChoice = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile,
                addon: addon, bingeGroup: playing, audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
            let english = row(2, label: ".English", release: namespace + "|" + String(repeating: "c", count: 40))
            let local = row(2, label: ".English", server: "https://localhost", release: following)
            func recover(_ first: CoreStream, watching prior: CoreStream, siblings: [CoreStream],
                         rejected: Bool = false, allow: (CoreStream) -> Bool = { _ in true }) -> [CoreStream] {
                let ticket = live(first, watching: prior, siblings: siblings)
                if rejected { ticket.directNext?.rejected = [EpisodeSourceReceipt.DirectNext.refusal(of: first)] }
                let result = ticket.recoverDirectNext(video, choice: perFileChoice) { groups in
                    StreamRanking.rankedCandidates(groups, continuity: nil, binge: playing,
                        sticky: perFileChoice.source, stickyAuthoritative: false, preserveChosenRelease: true,
                        desiredAudioLanguage: "en", qualityFloor: 2160, keepInstantSource: true,
                        strictEpisode: true).filter(allow)
                }
                guard let result, let winner = result.candidates.first,
                      ticket.admitsMemberForPlayback(winner, url: winner.playableURL!, base: base, meta: meta,
                          choice: perFileChoice, resolved: false, prepared: false) else { return [] }
                return result.candidates
            }
            for rows in [[dubbed, unwritten], [unwritten, dubbed]] {
                check(recover(rows[0], watching: current, siblings: [rows[1]]) == [unwritten],
                      "an unlabelled matching member stays ahead of a per-file dub")
            }
            let foreign = dubbed
            for offers in [[unwritten, english], [english, unwritten]] {
                check(recover(offers[0], watching: current, siblings: [offers[1], foreign]).first == english,
                      "the heard language beats an unlabelled upload even when each file has a separate ID")
            }
            var addonOrder = StubPrefs()
            addonOrder.useAddonOrder = true
            SourcePreferences.$stub.withValue(addonOrder) {
                check(recover(unwritten, watching: current, siblings: [english]).first == unwritten,
                      "per-file audio ranking respects explicit add-on order")
            }
            do {
                defer { SourcePinStore.pin = nil }
                let pinned = SourcePin(installation: PlaybackInstallation.pinToken(for: base, profile: profile),
                                       addon: addon, quality: "4K", flavor: "", bingeGroup: following)
                SourcePinStore.pin = ResolvedPin(pin: pinned, scope: .entry, profile: profile)
                check(recover(english, watching: current, siblings: [unwritten]) == [unwritten],
                      "an exact file pin is applied before comparing languages across groups")
                check(recover(english, watching: current, siblings: []).isEmpty,
                      "the language label cannot bypass a file pin")
            }
            check(recover(english, watching: current, siblings: [foreign]) == [english],
                  "a playable preferred per-file member wins")
            check(recover(english, watching: current, siblings: [foreign], rejected: true) == [foreign],
                  "a previously refused dub cannot displace the remaining member")
            check(recover(english, watching: current, siblings: [foreign], allow: { $0 != english }) == [foreign],
                  "a host rejection is applied before choosing the preferred audio")
            check(recover(local, watching: current, siblings: [foreign]) == [foreign],
                  "a private URL cannot displace the playable last member")
            let original = row(1, series: "Example.2014", release: playing)
            for label in [".French", ".English", ""] {
                let older = row(2, series: "Example.2014", label: label, release: following)
                let remake = row(2, series: "Example.2024", label: label, release: following)
                check(recover(older, watching: original, siblings: []) == [older]
                      && recover(remake, watching: original, siblings: []).isEmpty,
                      "a per-file member cannot cross a proven remake year \(label)")
            }
            for bad in [row(2, release: "other|" + following), row(2, release: following + "0"),
                        row(2, release: following, extra: ["name": "[AD+] 4K"]),
                        row(2, label: ".French", release: "elsewhere|" + following), row(3, release: following),
                        row(2, series: "Other", release: following), row(2, height: 1080, release: following)] {
                check(perFile(bad).isEmpty, "a file-specific release never permits a conflicting namespace or file")
            }
        }
        // The series and episode names can contain real language codes. They
        // describe what is playing, even on a line separate from the filename.
        do {
            let format = "provider.example.org|2160p|WEB-DL"
            let watched = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: format, audioLanguage: "ja", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
            func pick(_ heading: String, series: String = "DAN DA DAN", member: String = "DAN.DA.DAN",
                      letter: String = "", episodeTitle: String? = nil, strict: Bool = true,
                      other: Bool = false, prepared: Bool = false, manual: Bool = false) -> [CoreStream] {
                let prior = row(1, series: member, release: format, extra: ["description": "\(series) S01"])
                let filename = "\(member).S01E02\(letter).2160p.WEB-DL.HEVC-Group.mkv"
                let candidate = row(2, series: member, leaf: filename, release: format,
                    extra: ["description": heading + "\n" + filename,
                            "behaviorHints": ["filename": filename, "bingeGroup": format, "videoSize": 3_000_000_000]])
                let sibling = row(2, series: member, release: format, credit: ".HEVC-Other")
                var prefs = StubPrefs()
                prefs.preferredAudioOnly = strict
                prefs.noFiltersActive = !strict
                return SourcePreferences.$stub.withValue(prefs) {
                    let input = live(candidate, watching: prior, siblings: other ? [sibling] : [])
                    input.directNext = .init(seriesID: meta.libraryId, title: series, season: 1, episode: 2,
                        current: prior, excluded: [prior.playableURL!], audio: "ja", selectedByViewer: manual)
                    let selected = owner.automaticGroups(input.groups ?? [], choice: watched, season: 1, episode: 2,
                        episodeTitle: episodeTitle, directOnly: prepared, cold: prepared ? nil : input,
                        watching: prior, checkingAudioFor: series)
                    return StreamRanking.rankedCandidates(selected, continuity: nil, binge: watched.bingeGroup,
                        sticky: watched.source, stickyAuthoritative: false, preserveChosenRelease: true,
                        desiredAudioLanguage: "ja", qualityFloor: 2160, keepInstantSource: true, strictEpisode: true, episodeTitle: episodeTitle)
                }
            }
            for (prepared, manual) in [(true, false), (false, false), (false, true)] {
                for heading in ["Dan Da Dan S01", "DAN DA DAN Season 1", "DAN DA DAN S01E02", "Title: DAN DA DAN S01"] {
                    check(pick(heading, prepared: prepared, manual: manual).count == 1,
                          "a show name cannot turn missing audio into Danish \(heading)")
                    let selected = pick(heading, strict: false, other: true, prepared: prepared, manual: manual)
                    check(selected.first?.behaviorHints?.filename?.hasSuffix("-Group.mkv") == true,
                          "the watched group stays ahead when the heading contains Dan \(heading)")
                }
                for (heading, series, member) in [
                    ("[www.Example.org] - DAN DA DAN S01", "Dandadan", "Dandadan"),
                    ("[Judas] IT Welcome to Derry (Season 1)", "IT Welcome to Derry", "IT.Welcome.to.Derry"),
                    ("[Judas] IT Welcome to Derry [S01]", "IT Welcome to Derry", "IT.Welcome.to.Derry"),
                    ("[Judas] IT Welcome to Derry: Season 1", "IT Welcome to Derry", "IT.Welcome.to.Derry"),
                    ("[Judas] IT Welcome to Derry — Season 1", "IT Welcome to Derry", "IT.Welcome.to.Derry"),
                    ("[TGx] IT Welcome to Derry The Complete Series Seasons 1-2", "IT Welcome to Derry", "IT.Welcome.to.Derry"),
                    ("www.Example.org - Russian Doll (2025) S01", "Russian Doll", "Russian.Doll"),
                    ("[Archive] La Casa de Papel Complete Series Season 1", "La Casa de Papel", "La.Casa.de.Papel"),
                    ("Source\n[Archive] The IT Crowd S01", "The IT Crowd", "The.IT.Crowd")
                ] {
                    check(pick(heading, series: series, member: member, prepared: prepared, manual: manual).count == 1,
                          "a site credit cannot turn a show name into an audio claim \(heading)")
                    let selected = pick(heading, series: series, member: member, strict: false, other: true,
                                        prepared: prepared, manual: manual)
                    check(selected.first?.behaviorHints?.filename?.hasSuffix("-Group.mkv") == true,
                          "keep the watched team when the other heading has no site prefix \(heading)")
                    check(pick(heading + "\nAudio: French", series: series, member: member,
                               prepared: prepared, manual: manual).isEmpty,
                          "a language line is independent of the credited show name \(heading)")
                }
                check(pick("[HD] Example S01", series: "Example", member: "Example",
                           prepared: prepared, manual: manual).isEmpty,
                      "the credited show name cannot conceal a lower resolution label")
                for heading in ["Ron & Tammy", "Ron and Tammy", "Ron, Tammy", "Ron (Tammy)", "Ron! Tammy", "Ron/Tammy"] {
                    let selected = pick(heading, series: "Example", member: "Example", episodeTitle: "Ron and Tammy",
                                        prepared: prepared, manual: manual)
                    check(selected.count == 1, "a punctuation change in the episode name is not Romanian audio \(heading)")
                    let competing = pick(heading, series: "Example", member: "Example", episodeTitle: "Ron & Tammy",
                                         strict: false, other: true, prepared: prepared, manual: manual)
                    check(competing.first?.behaviorHints?.filename?.hasSuffix("-Group.mkv") == true,
                          "the same release wins over an unlabelled rival \(heading)")
                }
                for heading in ["Ron & Tammy\nAudio: French", "Ron\nTammy", "Ron & Tammy | Romanian"] {
                    check(pick(heading, series: "Example", member: "Example", episodeTitle: "Ron & Tammy",
                               prepared: prepared, manual: manual).isEmpty,
                          "a title match never swallows a language declaration or crosses a line \(heading)")
                }
                check(pick("DAN DA DAN S01", series: "Dandadan", member: "Dandadan",
                           prepared: prepared, manual: manual).count == 1, "joined title matches its split heading")
                check(pick("German Crime Story S01", series: "German Crime Story", member: "German.Crime.Story",
                           prepared: prepared, manual: manual).count == 1, "My audio must keep the file through final ranking")
                for heading in ["Dan Da Dan S01 | Danish", "DAN DA DAN S01\nAudio: Danish",
                                "DAN DA DAN S01\n2160p DAN", "DAN DA DAN S01\n🇫🇷"] {
                    check(pick(heading, prepared: prepared, manual: manual).isEmpty,
                          "the title cannot hide a separate audio claim \(heading)")
                }
                check(pick("S01E02 Danish", series: "Example", member: "Example", letter: ".Danish",
                           episodeTitle: "Danish", prepared: prepared, manual: manual).count == 1,
                      "the episode title immediately after the episode marker is not an audio tag")
                check(pick("S01E02 Danish\n2160p Danish", series: "Example", member: "Example", letter: ".Danish",
                           episodeTitle: "Danish", prepared: prepared, manual: manual).isEmpty,
                      "an audio label after the height still applies when the episode shares its name")
            }
        }
        let normal = row(2)
        let right = row(2, label: ".V2")
        do {
            let format = "provider.example.org|2160p|WEB-DL"
            let playing = row(1, release: format)
            let sibling = row(2, release: format, credit: ".HEVC-Other")
            let chosen = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: format, audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
            func titled(_ title: String, size: Int, marker: String = "S01E02") -> CoreStream {
                let name = "Example.\(marker).\(title).2160p.WEB-DL.HEVC-Group.mkv"
                return row(2, leaf: name, extra: ["behaviorHints": ["filename": name, "bingeGroup": format, "videoSize": size]])
            }
            func selected(_ ticket: EpisodeSourceReceipt, prepared: Bool, episodeTitle: String? = nil) -> [CoreStream] {
                owner.automaticGroups(ticket.groups ?? [], choice: chosen, season: 1, episode: 2,
                    episodeTitle: episodeTitle, directOnly: prepared, cold: prepared ? nil : ticket, watching: playing,
                    checkingAudioFor: meta.name).flatMap(\.streams)
            }
            let actual = titled("Previously.On", size: 0)
            let dubbed = titled("ITALIAN", size: 0)
            for prepared in [false, true] {
                for pair in [[actual, dubbed], [dubbed, actual]] {
                    let ticket = live(pair[0], watching: playing, siblings: [pair[1]])
                    check(selected(ticket, prepared: prepared, episodeTitle: "Le lendemain").first == actual,
                          "a different dub must not suppress a possible translated episode title")
                }
            }
            for title in ["The.Interview", "Inside.The.Episode"] {
                let match = titled(title, size: 0)
                for prepared in [false, true] {
                    let ticket = live(sibling, watching: playing, siblings: [match])
                    if title == "Inside.The.Episode" {
                        check(!selected(ticket, prepared: prepared, episodeTitle: "Le lendemain").contains(match) &&
                              selected(ticket, prepared: prepared, episodeTitle: "Inside the Episode").first == match,
                              "keep a feature label only when the catalogue confirms that episode name")
                        continue
                    }
                    check(selected(ticket, prepared: prepared, episodeTitle: "Le lendemain").first == match,
                          "an unmeasured \(title) still belongs to the watched team")
                }
            }
            let unexpected = row(2, release: format, extra: ["description": "Other Series S01"])
            let plainSibling = live(unexpected, watching: playing, siblings: [sibling])
            check(selected(plainSibling, prepared: true) == [unexpected] && selected(plainSibling, prepared: false) == [unexpected],
                  "a plain heading on another team cannot displace the watched release")
            let plainTeam = row(2, label: ".V2", release: format)
            for text in ["1.2 GB | Season 1", "Example MULTi S01", "Half Loop (S1:E2)", "Other Series S01"] {
                let ours = row(2, release: format, extra: ["description": text])
                for manual in [true, false] {
                    for order in [[ours, sibling], [sibling, ours]] {
                        let input = live(order[0], watching: playing, siblings: [order[1]])
                        input.directNext?.selectedByViewer = manual
                        check(selected(input, prepared: false) == [ours] &&
                              input.admitsMemberForPlayback(ours, url: ours.playableURL!, base: base,
                                  meta: meta, choice: chosen, resolved: false, prepared: false),
                              "prefer the watched team under a display heading \(text)")
                    }
                    let copies = live(ours, watching: playing, siblings: [sibling, plainTeam])
                    copies.directNext?.selectedByViewer = manual
                    check(selected(copies, prepared: false) == [plainTeam],
                          "the plain copy wins within the watched team \(text)")
                }
            }
            check(selected(live(unexpected, watching: playing), prepared: false) == [unexpected],
                  "an unfamiliar heading can still play its verified file when it is alone")
            let supplements = ["Behind.the.Scenes", "Bonus.Behind.the.Scenes", "(Behind.the.Scenes)", "[Behind.the.Scenes]",
                               "Deleted.Scenes", "Featurette"]
            let ambiguous = ["Recap", "The.Promo", "Preview", "Teaser", "The.Trailer", "Sneak.Peek", "Making.Of", "Bloopers"]
            for title in supplements + ambiguous {
                let clip = titled(title, size: 300_000_000)
                let ticket = live(clip, watching: playing, siblings: [sibling])
                check(selected(ticket, prepared: true).isEmpty && selected(ticket, prepared: false) == [sibling],
                      "a short numbered \(title) clip cannot displace another team's complete episode")
                check(!ticket.admitsMemberForPlayback(clip, url: clip.playableURL!, base: base, meta: meta,
                      choice: chosen, resolved: false, prepared: false),
                      "a clip cannot be issued as a retained or fresh file \(title)")
                let refound = live(clip, watching: playing)
                check(refound.recoverDirectNext(video, choice: chosen) { $0.flatMap(\.streams) } == nil,
                      "refinding a numbered \(title) clip cannot turn it into a full episode")
                let full = titled(title, size: 2_400_000_000)
                let complete = live(full, watching: playing, siblings: [sibling])
                let catalogue = SourceTitleMatch.normalized(title)
                let known = live(full, watching: playing, siblings: [sibling])
                check(!StreamRanking.isExtra(full, largest: 3_000_000_000, watched: 3_000_000_000, episodeTitle: catalogue) &&
                      selected(known, prepared: true, episodeTitle: catalogue) == [full] &&
                      selected(known, prepared: false, episodeTitle: catalogue) == [full] &&
                      known.admitsMemberForPlayback(full, url: full.playableURL!, base: base, meta: meta,
                          choice: chosen, resolved: false, prepared: false),
                      "an episode named \(title) in the catalogue keeps its team through admission")
                let namedVideo = CoreVideo(id: video.id, title: catalogue, released: nil, overview: nil,
                                           thumbnail: nil, season: 1, episode: 2)
                let namedTicket = live(full, watching: playing)
                check(namedTicket.recoverDirectNext(namedVideo, choice: chosen) { $0.flatMap(\.streams) }?.candidates == [full] &&
                      namedTicket.admitsMemberForPlayback(full, url: full.playableURL!, base: base, meta: meta,
                          choice: chosen, resolved: false, prepared: false),
                      "a catalogue title can distinguish a real episode from an extra during recovery \(title)")
                if supplements.contains(title) {
                    check(StreamRanking.isExtra(full, largest: 4_000_000_000, watched: 4_000_000_000) &&
                          selected(complete, prepared: true, episodeTitle: "Half Loop").isEmpty &&
                          selected(complete, prepared: false) == [sibling],
                          "a large explicitly labelled \(title) cannot displace a complete episode")
                    let unknown = titled(title, size: 0)
                    check(StreamRanking.isEpisodeSupplement(unknown, watched: 0) &&
                          selected(live(unknown, watching: playing), prepared: false).isEmpty,
                          "an explicit \(title) is still a supplement without size data")
                } else {
                    check(!StreamRanking.isExtra(full, largest: 3_000_000_000, watched: 3_000_000_000) &&
                          selected(complete, prepared: true) == [full] && selected(complete, prepared: false) == [full],
                          "a real full-size episode titled \(title) keeps its team")
                    check(!StreamRanking.isEpisodeSupplement(clip, watched: 0) &&
                          StreamRanking.isEpisodeSupplement(clip, watched: 600_000_000) &&
                          !StreamRanking.isEpisodeSupplement(clip, watched: 599_999_999),
                          "an ambiguous \(title) needs a known size at most half the watched episode")
                }
            }
            let partial = titled("Behind.the.Scenes.Bonus", size: 2_400_000_000)
            let wrong = titled("Behind.the.Scenes", size: 2_400_000_000, marker: "S01E03")
            for candidate in [partial, wrong] {
                let ticket = live(candidate, watching: playing)
                check(selected(ticket, prepared: false, episodeTitle: "Behind the Scenes").isEmpty,
                      "a catalogue title cannot excuse an additional bonus tag or another episode")
            }
            for title in ["(Behind.the.Scenes)", "[Behind.the.Scenes]"] {
                let clip = titled(title, size: 300_000_000)
                let full = row(2, release: "alternate", credit: ".HEVC-Other")
                let ticket = live(clip, watching: playing, siblings: [full])
                let result = ticket.recoverDirectNext(video, choice: chosen) { $0.flatMap(\.streams) }
                check(result?.candidates == [full] &&
                      ticket.admitsMemberForPlayback(full, url: full.playableURL!, base: base, meta: meta,
                          choice: chosen, resolved: false, prepared: false),
                      "a \(title) supplement alone cannot hide a verified full episode in the final same-service reply")
                let manual = live(clip, watching: playing, siblings: [full])
                manual.directNext = .init(seriesID: meta.libraryId, title: meta.name, season: 1, episode: 2,
                    current: playing, excluded: [playing.playableURL!], audio: "en", selectedByViewer: true)
                check(manual.recoverDirectNext(video, choice: chosen) { $0.flatMap(\.streams) } == nil,
                      "a supplement cannot authorize a manual switch to another release")
            }
            for label in [".Behind.the.Scenes", ".Bonus.Behind.the.Scenes", ".Deleted.Scenes", ".Featurette"] {
                let clip = row(2, label: label, release: format, size: 2_400_000_000)
                let ticket = live(clip, watching: playing, siblings: [sibling])
                check(selected(ticket, prepared: true).isEmpty && selected(ticket, prepared: false) == [sibling],
                      "post-quality supplement \(label) still yields to the complete episode")
            }
            for marker in ["S01E02v2", "Season.1.Episode.2"] {
                let full = titled("Half.Loop", size: 3_000_000_000, marker: marker)
                let clip = titled("Behind.the.Scenes", size: 300_000_000, marker: marker)
                check(selected(live(full, watching: playing), prepared: false) == [full],
                      "the numbered full episode still plays \(marker)")
                let ticket = live(clip, watching: playing, siblings: [sibling])
                check(selected(ticket, prepared: true).isEmpty && selected(ticket, prepared: false) == [sibling],
                      "the numbered supplement yields to a full episode \(marker)")
            }
            let show = "Behind.the.Scenes"
            let short = row(2, series: show, size: 300_000_000)
            check(select([short], watching: row(1, series: show), title: "Behind the Scenes") == [short],
                  "words in the series title cannot make a short episode a clip")
            for label in [".Subs.Preview", ".English.Subs.Behind.the.Scenes", ".PromoCode"] {
                let episode = row(2, label: label, size: 300_000_000)
                check(select([episode], watching: previous) == [episode], "a caption or credit is not a clip \(label)")
            }
            check(!StreamRanking.isEpisodeSupplement(row(2, size: 300_000_000, credit: ".HEVC-Preview"), watched: 3_000_000_000),
                  "a release team isn't the title of a supplement")
        }
        let digest = String(repeating: "f", count: 40)
        let trailer = "Example.S01E02.Trailer.2160p.WEB-DL.HEVC-Group.mkv"
        var wrong = [
            row(2, leaf: trailer, extra: ["behaviorHints": ["filename": trailer, "bingeGroup": "watched", "videoSize": 45_000_000]]),
            row(2, label: ".English", extra: ["name": "[P2P] 4K"]),
            row(2, label: ".English", extra: ["name": "Peer-to-peer 4K"]),
            row(2, leaf: "stream", query: "?link=\(digest)&index=1"),
            row(2, query: "?infoHash=\(digest)&fileIdx=2"),
            row(2, path: "gateway/" + digest, leaf: "1"),
            row(2, path: "files/S01", leaf: "E03.mkv"), row(2, path: "files", leaf: "s01ep03.mkv"),
            row(2, path: "files/S01E02", leaf: "E03.mkv"), row(2, path: "files/E03"),
            row(2, extra: ["description": "Example.S01E02\nE03.mkv"]),
            row(2, path: "files", leaf: "Episode_3.mkv"), row(2, path: "files/episode", leaf: "3.mkv"),
            row(2, label: ".English", extra: ["name": "[RD download] 4K"]),
            row(2, label: ".English", extra: ["name": "[RD+] Uncached"]),
            row(2, label: ".English.Upscaled"), row(2, series: "Another.Show", label: ".English"),
            row(2, label: ".English", server: "http://127.0.0.1:11470")
        ]
        for name in ["Example.S01.E03", "Example.S01EP03", "Another.Show.S01E02", "Example.Unnumbered"] {
            let leaf = name + ".2160p.WEB-DL.English.HEVC-Group.mkv"
            let hints = ["filename": leaf, "bingeGroup": "watched"]
            wrong.append(row(2, leaf: leaf, extra: ["behaviorHints": hints]))
            wrong.append(row(2, extra: ["behaviorHints": hints, "description": normal.behaviorHints!.filename!]))
        }
        for label in ["1080p60", "720p50", "1920x1080p25", "FHD", "FullHD", "HD1080", "HD", "SD"] {
            let leaf = "Example.S01E02.\(label).WEB-DL.HEVC-Group.mkv"
            let hints = ["filename": leaf, "bingeGroup": "watched"]
            wrong.append(row(2, leaf: leaf, extra: ["behaviorHints": hints, "name": "[RD+]"]))
            wrong.append(row(2, label: ".English", extra: ["description": leaf]))
        }
        for (i, candidate) in wrong.enumerated() {
            for prepared in [true, false] {
                check(select([candidate, right], watching: previous, prepared: prepared) == [right],
                      "a conflicting row cannot hide the next sibling case \(i) prepared=\(prepared)")
                check(select([candidate], watching: previous, prepared: prepared).isEmpty,
                      "a conflicting row cannot open alone case \(i) prepared=\(prepared)")
            }
        }
        for label in ["2160p60", "3840x2160p25", "TrueHD", "DTS-HD.MA", "UHD", "24p"] {
            check(select([row(2, label: "." + label)], watching: previous).count == 1,
                  "a valid picture or audio tag is not a lower resolution \(label)")
        }
        var failed = EpisodeSourceReceipt.DirectNext(seriesID: "series", title: "Example", season: 1, episode: 2,
            current: previous, excluded: [previous.playableURL!, normal.playableURL!], audio: "en")
        check(!failed.permitsRetry(normal) && !failed.permitsRetry(row(2, query: "?exp=4102444800")) && failed.permitsRetry(right),
              "a failed path stays excluded before an audio refusal")
        failed.rejected = [EpisodeSourceReceipt.DirectNext.refusal(of: normal)]
        check(!failed.permitsRetry(row(2, path: "mirror")), "a rejected member cannot return through a mirror")
        check(select([rip, normal], watching: previous) == [normal], "keep the original grade before considering the web fallback")
        check(select([row(2, grade: "WEBRip", height: 1080)], watching: previous).isEmpty &&
              select([row(2, grade: "WEBRip", release: "other")], watching: previous).isEmpty,
              "the web fallback does not change quality class or release")
    }
}

extension EpisodeAudioSelectionTests {
    @MainActor private static func watchedPeerChecks(_ check: (Bool, String) -> Void) {
        let base = "https://provider.example.org", addon = "Provider", profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let firstHash = String(repeating: "a", count: 40), secondHash = String(repeating: "b", count: 40)
        func peer(_ episode: Int, label: String = "", hash: String = secondHash, index: Int? = 0,
                  series: String = "Example", release: String = "watched", height: Int = 2160,
                  extra: [String: Any] = [:]) -> CoreStream {
            let name = "\(series).S01E0\(episode).\(height)p.WEB-DL\(label).HEVC-Group.mkv"
            var data: [String: Any] = ["name": "4K", "infoHash": hash,
                "behaviorHints": ["filename": name, "bingeGroup": release]]
            data["fileIdx"] = index
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
                data.merging(extra) { _, value in value }))
        }
        let previous = peer(1, hash: firstHash), next = peer(2), named = peer(2, label: ".English")
        let file = StreamRanking.episodeFile(previous)
        let choice = SeriesSourceSticky.Snapshot(seriesKey: "series", profile: profile, addon: addon,
            bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .peerToPeer,
            installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 2160,
            displayedHeight: 2160, sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
        func ranked(_ rows: [CoreStream], watching: CoreStream = previous,
                    snapshot: SeriesSourceSticky.Snapshot = choice, origin: String = base,
                    prepared: Bool = false, deadline: TimeInterval = .infinity, viewer: Bool = false,
                    armed: Bool = true, active: Bool = true, cached: Set<String> = [],
                    refused: Set<URL> = [], allow: Bool = true) -> [CoreStream] {
            let reply = CoreStreamSourceGroup(id: origin, addon: addon, streams: rows)
            let receipt = EpisodeSourceReceipt(videoID: "next", owner: owner)
            if armed {
                receipt.directNext = .init(seriesID: "series", title: "Example", season: 1, episode: 2, current: watching,
                    excluded: Set([watching.playableURL].compactMap { $0 }).union(refused), audio: snapshot.audioLanguage ?? "und",
                    selectedByViewer: viewer)
            }
            if active {
                receipt.acceptWatched(reply, seriesID: "series", provider: .init(source: .init(base: origin, name: addon),
                    videoID: "next", streamID: "next", metadataID: nil, matchesWatchedInstallation: true), deadline: deadline)
            }
            let groups = owner.automaticGroups([reply], choice: snapshot, season: 1, episode: 2, cachedHashes: cached,
                directOnly: prepared, cold: prepared ? nil : receipt, watching: watching, checkingAudioFor: "Example",
                allowing: { _ in allow })
            return StreamRanking.rankedCandidates(groups, continuity: nil, binge: snapshot.bingeGroup, sticky: snapshot.source,
                stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: snapshot.audioLanguage,
                qualityFloor: 2160, keepInstantSource: snapshot.keepsInstantSource, strictEpisode: true)
        }
        var instant = choice
        instant.watchedClass = .instant
        for member in [named, next, peer(2, hash: firstHash, index: 1)] {
            check(ranked([member]) == [member] && ranked([member], viewer: true) == [member],
                  "a watched peer advances only to the proven next file, including a different index in one pack")
            check(ranked([member], prepared: true).isEmpty && EpisodePreparationSelection(member) == nil &&
                  ranked([member], snapshot: instant).isEmpty, "no peer preparation or downgrade from instant")
            check(ranked([member], deadline: 0).isEmpty && ranked([member], armed: false).isEmpty &&
                  ranked([member], active: false).isEmpty && ranked([member], origin: base + "/other").isEmpty &&
                  ranked([member], allow: false).isEmpty, "a peer needs the current installed reply and authorization")
            check(ranked([member], refused: [member.playableURL!]).isEmpty,
                  "an excluded peer member cannot repeat in a retry")
        }
        let unknown = SeriesSourceSticky.Snapshot(seriesKey: "series", profile: profile, addon: addon,
            bingeGroup: "watched", audioLanguage: nil, resolution: 2160, watchedClass: .peerToPeer,
            installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
            sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey)
        let noMember = peer(1, hash: firstHash, extra: ["behaviorHints": ["bingeGroup": "watched"]])
        check(ranked([next], snapshot: unknown) == [next] && ranked([next], watching: noMember, snapshot: unknown).isEmpty &&
              ranked([next], snapshot: unknown, armed: false).isEmpty && owner.watchedRelease(unknown) == nil,
              "a blank previous audio label needs a real playing peer and a numbered successor")
        // Use the same admission and one-use reply as a real skip or episode picker.
        let before = PlaybackMeta(libraryId: "series", videoId: "before", type: "series", name: "Example",
                                  poster: nil, season: 1, episode: 1)
        let after = PlaybackMeta(libraryId: "series", videoId: "next", type: "series", name: before.name,
                                 poster: nil, season: 1, episode: 2)
        let nav: [AppleManualEpisodeNavigationCandidate] = [
            .init(id: "before", season: 1, episode: 1), .init(id: "next", season: 1, episode: 2)
        ]
        func direct(_ item: CoreStream, location: String? = nil) -> CoreStream {
            peer(2, extra: ["infoHash": NSNull(), "fileIdx": NSNull(), "name": "[RD+] 4K",
                "url": location ?? "https://cdn.example.org/media/" + item.behaviorHints!.filename!,
                "behaviorHints": ["bingeGroup": item.behaviorHints!.bingeGroup!, "filename": item.behaviorHints!.filename!]])
        }
        let prefix = "installed|", pack = prefix + firstHash, separate = prefix + secondHash
        let packStart = peer(1, hash: firstHash, release: pack)
        let packNext = peer(2, hash: firstHash, index: 1, release: pack), single = peer(2, release: separate)
        for language in ["en", nil] {
            let source = SeriesSourceSticky.Snapshot(seriesKey: "series", profile: profile, addon: addon,
                bingeGroup: pack, audioLanguage: language, resolution: 2160, watchedClass: .peerToPeer,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey, numberedFileKey: file.numberedFileKey)
            func members(_ rows: [CoreStream]) -> [CoreStream] {
                ranked(rows, watching: packStart, snapshot: source)
            }
            check(members([single]) == [single] && members([packNext]) == [packNext] &&
                  members([single, packNext]) == [packNext], "prefer the watched pack, otherwise prove the next file separately")
            let otherTeam = peer(2, release: separate, extra: ["behaviorHints": ["bingeGroup": separate,
                "filename": "Example.S01E02.2160p.WEB-DL.HEVC-Other.mkv"]])
            let otherGrade = peer(2, release: separate, extra: ["behaviorHints": ["bingeGroup": separate,
                "filename": "Example.S01E02.2160p.BluRay.HEVC-Group.mkv"]])
            for rejected in [peer(2, hash: firstHash, index: 0, release: pack), peer(2, index: nil, release: separate),
                             peer(2, release: "other|" + secondHash), peer(2, release: pack), peer(3, release: separate),
                             peer(2, series: "Other", release: separate), peer(2, release: separate, height: 1080),
                             peer(2, release: separate, extra: ["name": "[RD+] 4K"]), otherTeam, otherGrade] {
                check(members([rejected]).isEmpty, "a file-specific group must verify its hash, index, series, edition and service")
            }
            check(members([single, peer(3, release: separate)]).isEmpty &&
                  ranked([single], watching: packStart, snapshot: source, prepared: true).isEmpty &&
                  ranked([single], watching: packStart, snapshot: source, armed: false).isEmpty,
                  "a distinct torrent never qualifies for early playback or an ambiguous index")
            if language != nil {
                check(members([peer(2, label: ".French", release: separate)]).isEmpty,
                      "a positive audio mismatch cannot use the per-file allowance")
            }
            var held = source
            held.watchedClass = .instant
            let playing = direct(packStart).playableURL!
            for manual in [false, true] {
                func ticket(_ member: CoreStream, url: URL = playing, hash: String? = firstHash,
                            service: DebridService? = .torBox) -> EpisodeSourceReceipt {
                    let result = EpisodeSourceReceipt(videoID: after.videoId, owner: owner)
                    if manual {
                        result.expectSelectedEpisode(from: before, rows: nav, current: packStart, url: url, exhausted: [],
                            choice: held, verifiedCurrentHash: hash, currentService: service)
                    } else {
                        result.expectDirectNext(from: before, route: .init(after: 0, rows: nav), rows: nav,
                            current: packStart, url: url, exhausted: [], audio: language,
                            verifiedCurrentHash: hash, currentService: service)
                    }
                    result.acceptWatched(.init(id: base, addon: addon, streams: [member]), seriesID: "series",
                        provider: .init(source: .init(base: base, name: addon), videoID: after.videoId, streamID: after.videoId,
                            metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
                    return result
                }
                func candidates(_ receipt: EpisodeSourceReceipt, hashes: Set<String>, recording: Bool = true) -> [CoreStream] {
                    owner.automaticGroups(receipt.groups ?? [], choice: held, season: 1, episode: 2, cachedHashes: hashes,
                        directOnly: false, cold: receipt, checkingAudioFor: before.name, recordingPeerCache: recording)
                        .flatMap(\.streams)
                }
                check(ticket(single, hash: nil).directNext == nil && ticket(single, service: nil).directNext == nil &&
                      ticket(single, hash: secondHash).directNext == nil && ticket(single, url: packStart.playableURL!).directNext == nil &&
                      ticket(single, url: direct(single).playableURL!).directNext == nil,
                      "a held mount needs the outgoing service, hash and actual member address")
                let reused = peer(2, hash: firstHash, index: 0, release: pack)
                let bare = ticket(single, url: packStart.playableURL!, hash: nil, service: nil)
                check(candidates(ticket(reused), hashes: [firstHash]).isEmpty &&
                      candidates(bare, hashes: [firstHash, secondHash]).isEmpty &&
                      candidates(ticket(single), hashes: [firstHash]).isEmpty,
                      "a reused index, a bare cache lookup or an uncached successor cannot advance a held episode")
                for member in [single, packNext] {
                    let receipt = ticket(member), hash = member.infoHash!, address = direct(member).playableURL!
                    func issue(_ url: URL, verified: String? = hash, service: DebridService? = .torBox,
                               prepared: Bool = false) -> Bool {
                        receipt.admitsMemberForPlayback(member, url: url, base: base, meta: after, choice: held,
                            resolved: true, prepared: prepared, verifiedCachedHash: verified, verifiedCachedService: service)
                    }
                    check(candidates(receipt, hashes: [hash], recording: false) == [member] && !issue(address) &&
                          candidates(receipt, hashes: [hash]) == [member] && !issue(address, prepared: true) &&
                          !issue(address, service: nil) && !issue(address, verified: nil) && !issue(member.playableURL!) &&
                          !issue(playing), "a held successor needs a newly resolved member from the same service")
                    check(issue(address) && !issue(address) && receipt.confirmsIssuedResolution(member, url: address, meta: after),
                          "both a different file in a pack and a separate held torrent bind one issued address")
                    guard let proof = owner.watchedRelease(held, watching: packStart) else {
                        check(false, "the decoder needs the original held release")
                        continue
                    }
                    let cached = owner.audioAdmission(proof, row: member, url: address, meta: after,
                        ref: .init(service: .torBox, hash: hash), providers: nil, receipt: receipt,
                        preparedLaunch: false, episode: 3, source: 5, committed: nil)
                    func reopens(_ at: URL, hash actual: String?) -> Bool {
                        owner.audioAdmission(proof, row: member, url: at, meta: after,
                            ref: actual.map { DebridPlaybackRef(service: .torBox, hash: $0) }, providers: nil,
                            receipt: nil, preparedLaunch: false, episode: 3, source: 5, committed: cached) != nil
                    }
                    let rotated = URL(string: address.absoluteString + "?sig=rotated&exp=4102444800")!
                    check(!reopens(URL(string: address.absoluteString + "?sig=rotated&exp=1")!, hash: hash),
                          "a renewed provider address cannot already be expired")
                    check(cached != nil && reopens(address, hash: hash), "the admitted cached file reopens")
                    check(reopens(rotated, hash: hash), "the new provider address reopens the exact file")
                    check(!reopens(playing, hash: hash), "a new provider address cannot name the outgoing episode")
                    check(!reopens(rotated, hash: nil), "a provider address still needs an active account")
                    check(!reopens(rotated, hash: String(repeating: "8", count: 40)),
                          "a refresh from a different provider file is refused")
                    func confirms(_ confirmed: String?, at url: URL = address) -> Bool {
                        owner.confirmsMember(proof, row: member, url: url, meta: after,
                            ref: confirmed.map { DebridPlaybackRef(service: .torBox, hash: $0) },
                            providers: nil, receipt: receipt)
                    }
                    check(confirms(hash) && !confirms(nil) && !confirms(hash, at: playing)
                        && !confirms(hash == firstHash ? secondHash : firstHash),
                        "an unlabelled held decoder track must still belong to the same issued cache member")
                    guard let retry = receipt.viewerRetry(from: before, choice: held) else {
                        check(false, "a held member can offer an explicit retry")
                        continue
                    }
                    let restarted = EpisodeSourceReceipt(videoID: after.videoId, owner: owner)
                    check(!restarted.restartSelection(retry, from: before, rows: nav, choice: held, exhausted: []) &&
                          !restarted.restartSelection(retry, from: before, rows: nav, choice: held, exhausted: [],
                            verifiedCurrentHash: secondHash, currentService: .torBox) &&
                          restarted.restartSelection(retry, from: before, rows: nav, choice: held, exhausted: [],
                            verifiedCurrentHash: firstHash, currentService: .torBox) &&
                          restarted.directNext?.watchedURL == playing && restarted.directNext?.watchedURL != address &&
                          restarted.directNext?.currentCachedService == .torBox &&
                          restarted.directNext?.peerCachedHashes.isEmpty == true && restarted.directNext?.issuedFreshResolution == nil,
                          "retry must re-confirm the outgoing reference and discard the incoming cache grant")
                }
            }
        }
        for snapshot in [choice, unknown] {
            for manual in [false, true] {
                func issueReceipt(_ deadline: TimeInterval, rows: [CoreStream] = [next]) -> EpisodeSourceReceipt {
                    let ticket = EpisodeSourceReceipt(videoID: after.videoId, owner: owner)
                    if manual {
                        ticket.expectSelectedEpisode(from: before, rows: nav, current: previous, url: previous.playableURL,
                                                     exhausted: [], choice: snapshot)
                    } else {
                        ticket.expectDirectNext(from: before, route: .init(after: 0, rows: nav), rows: nav,
                            current: previous, url: previous.playableURL, exhausted: [], audio: snapshot.audioLanguage)
                    }
                    ticket.acceptWatched(.init(id: base, addon: addon, streams: rows), seriesID: "series",
                        provider: .init(source: .init(base: base, name: addon), videoID: "next", streamID: "next",
                                        metadataID: nil, matchesWatchedInstallation: true), deadline: deadline)
                    return ticket
                }
                let live = issueReceipt(.infinity)
                func opens(_ ticket: EpisodeSourceReceipt, _ item: CoreStream = next, prepared: Bool = false,
                           resolved: Bool = false, address: URL? = nil, verified: String? = nil) -> Bool {
                    ticket.admitsMemberForPlayback(item, url: address ?? item.playableURL!, base: base, meta: after,
                                                   choice: snapshot, resolved: resolved, prepared: prepared,
                                                   verifiedCachedHash: verified)
                }
                check(!opens(issueReceipt(0)) && !opens(live, prepared: true) && !opens(live, resolved: true) &&
                      !opens(live, named) && !opens(live, address: previous.playableURL),
                      "no early transfer, expired ticket, new provider, unobserved peer or substituted address")
                check(opens(live) && !opens(live) &&
                      live.confirmsIssuedResolution(next, url: next.playableURL!, meta: after) &&
                      !live.confirmsIssuedResolution(next, url: previous.playableURL!, meta: after),
                      "an active peer continues once by picker or Next, with or without an audio tag")
                for upgrade in [direct(next), direct(named)] {
                    let ticket = issueReceipt(.infinity, rows: [upgrade])
                    check(ranked([upgrade], snapshot: snapshot, viewer: manual) == [upgrade] &&
                          ranked([upgrade], snapshot: snapshot, prepared: true).isEmpty &&
                          !opens(ticket, upgrade, prepared: true) && !opens(ticket, upgrade, resolved: true) &&
                          opens(ticket, upgrade) && !opens(ticket, upgrade) &&
                          ticket.confirmsIssuedResolution(upgrade, url: upgrade.playableURL!, meta: after),
                          "one live direct file of the same release can follow a peer")
                }
                func lookup(_ ticket: EpisodeSourceReceipt, recording: Bool) -> [CoreStream] {
                    owner.automaticGroups(ticket.groups ?? [], choice: snapshot, season: 1, episode: 2,
                        cachedHashes: [secondHash, firstHash], directOnly: false, cold: ticket,
                        checkingAudioFor: before.name, recordingPeerCache: recording).flatMap(\.streams)
                }
                let held = issueReceipt(.infinity), address = direct(next).playableURL!
                check(lookup(held, recording: false) == [next] && held.directNext?.peerCachedHashes.isEmpty == true &&
                      !opens(held, resolved: true, address: address, verified: secondHash),
                      "independent eligibility checks never create a provider receipt")
                check(lookup(held, recording: true) == [next] && held.directNext?.peerCachedHashes == [secondHash] &&
                      !opens(held) && !opens(held, resolved: true, address: address) &&
                      !opens(held, resolved: true, address: address, verified: firstHash) &&
                      !opens(held, resolved: true, address: next.playableURL!, verified: secondHash),
                      "a known cache hit needs a matching live reference and cannot fall back to the local engine")
                for rejected in [direct(peer(3)).playableURL!, direct(peer(2, series: "Other")).playableURL!,
                                 direct(peer(2, height: 720)).playableURL!, URL(string: "https://127.0.0.1/file.mkv")!,
                                 URL(string: address.absoluteString + "?exp=1")!] {
                    check(!opens(held, resolved: true, address: rejected, verified: secondHash),
                          "a live provider reference cannot authorize another file, an expired link or a private host")
                }
                check(opens(held, resolved: true, address: address, verified: secondHash) &&
                      !opens(held, resolved: true, address: address, verified: secondHash) &&
                      held.confirmsIssuedResolution(next, url: address, meta: after) &&
                      !held.confirmsIssuedResolution(next, url: next.playableURL!, meta: after),
                      "a cached upgrade binds the exact open and decoder address")
            }
        }
        let dubbedPeer = peer(2, label: ".French")
        var limited = StubPrefs()
        limited.preferredAudioOnly = true
        for dubbed in [dubbedPeer, direct(dubbedPeer)] {
            check(ranked([dubbed]) == [dubbed], "only the exact watched release can relax peer audio")
            SourcePreferences.$stub.withValue(limited) {
                check(ranked([dubbed]).isEmpty, "a peer cannot relax My audio")
            }
        }
        for bad in [direct(peer(3)), direct(peer(2, height: 720)), direct(peer(2, release: "unrelated")),
                    direct(peer(2, series: "Other")), direct(peer(3, label: ".French")),
                    direct(next, location: "https://127.0.0.1/file.mkv"), direct(next, location: "https://cdn.example.org/redirect/file.mkv")] {
            check(ranked([bad]).isEmpty, "direct upgrades cannot widen peer identity, language or transport")
        }
        let digest = "1234567812345678"
        let sameHash = [1, 2].map { episode in
            peer(episode, hash: episode == 1 ? firstHash : secondHash, index: episode,
                extra: ["behaviorHints": ["filename": peer(episode).behaviorHints!.filename!,
                                           "bingeGroup": "watched", "videoHash": digest]])
        }
        check(ranked([sameHash[1]], watching: sameHash[0]).isEmpty,
              "a different link and file index do not supersede the same media hash")
        check(ranked([peer(2, hash: firstHash, index: 1), peer(2, hash: firstHash, index: 2)]).isEmpty,
              "one pack cannot assign two unverified indices to the same named episode")
        for bad in [peer(2, hash: firstHash), peer(2, hash: "abc"), peer(2, hash: String(repeating: "z", count: 40)),
                    peer(2, index: nil), peer(2, index: -1), peer(3), peer(2, series: "Another.Show"),
                    peer(2, release: "other"), peer(2, height: 720), peer(3, label: ".French"),
                    peer(2, extra: ["behaviorHints": ["bingeGroup": "watched"]]), peer(2, extra: ["token": "fixture"]),
                    peer(2, extra: ["url": "http://127.0.0.1:11470/fixture/0"]),
                    peer(2, extra: ["externalUrl": "https://example.org/other"]),
                    peer(2, extra: ["name": "[RD+] 4K"]), peer(2, extra: ["drm": true])] {
            check(ranked([bad]).isEmpty, "a peer still needs an exact, unprotected, distinct member and matching class")
        }
        check(ranked([next, peer(3)]).isEmpty && ranked([next, next]).isEmpty,
              "a duplicate hash and index cannot authorize two peer rows")
        var instantOnly = StubPrefs()
        instantOnly.noFiltersActive = false
        instantOnly.instantOnly = true
        check(SourcePreferences.$stub.withValue(instantOnly) { ranked([next]).isEmpty },
              "the explicit instant-only filter remains binding on a peer continuation")
        var preferred = StubPrefs()
        preferred.noFiltersActive = false
        preferred.preferredAudioOnly = true
        check(SourcePreferences.$stub.withValue(preferred) { ranked([next]) == [next] },
              "My audio admits the unlabelled peer on the watched release")
    }
}
