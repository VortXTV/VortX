import Foundation

// Run with scripts/test-episode-audio-selection.sh. Only the live profile, registry and
// transport are replaced. Selection, edition checks, ranking and audio admission are real.
@MainActor struct EpisodeSourceOwner {
    let installed: [(base: String, name: String)]
    var isCurrent = true
}

extension SeriesSourceSticky {
    static func admits(_ choice: Snapshot) -> Bool { true }
}

extension PlaybackSettings { static var directLinksOnly: Bool { false } }
extension SourcePreferences {
    static var shared: Self.Type { Self.self }
    static var titleMatchThreshold: Int { 90 }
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
    @MainActor static func main() {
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
                check(ranked(otherEditions + foreign, prepared: prepared).isEmpty,
                      "nine tracks with a conflicting foreign claim cannot confirm English")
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
                ("contradictory size", member("1712p")), ("unknown resolution", member("HDR", height: 0)), ("language", member("French")),
                ("cache", member("Uncached")), ("VFF before quality", member("HDR", extra: ["title": "Example.S01E02.VFF.2160p.WEB-DL"])),
                ("incompatible mixed audio", member("Multi.French.Japanese")),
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
            check(ranked([best, member("HDR.Atmos", folder: "mirror")], prepared: prepared).isEmpty,
                  "two addresses for one member remain ambiguous")
            check(ranked([best, member("HDR.Atmos", query: "?exp=4102444800")], prepared: prepared).isEmpty,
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
        check(ranked([best, fresh], prepared: false).isEmpty, "two simultaneous links to the same member remain ambiguous")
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
        EpisodeContinuationTests.run(check)
        if failures > 0 { print("FAIL \(failures) assertions"); exit(1) }
        print("PASS \(checks) checks for prepared and cold audio selection, unique member checks, ranking, retry and decoder admission")
    }
}
