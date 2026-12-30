import Foundation

// Exercise the actual cold receipt after the strict pass and any refind have settled.
@MainActor enum EpisodeContinuationTests {
    static func run(_ check: (Bool, String) -> Void) {
        let base = "https://provider.example.org/configuration", addon = "Provider", profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let video = CoreVideo(id: "next", title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
        let meta = PlaybackMeta(libraryId: "series", videoId: video.id, type: "series", name: "Example",
                                poster: nil, season: video.season, episode: video.episode)
        func row(_ tags: String, release: String = "new", team: String = "Group", service: String = "[RD+]",
                 episode: Int = 2, title: String = "Example", path: String = "media", query: String = "",
                 hash: String? = nil, size: Int64 = 3_000_000_000, extra: [String: Any] = [:]) -> CoreStream {
            let suffix = team.isEmpty ? "" : "-\(team)"
            let name = "\(title).S01E0\(episode).\(tags).HEVC\(suffix).mkv"
            var hints: [String: Any] = ["filename": name, "bingeGroup": release, "videoSize": size]
            hints["videoHash"] = hash
            let data: [String: Any] = ["url": "https://cdn.example.org/\(path)/\(name)\(query)",
                                       "name": "\(service) 4K", "behaviorHints": hints]
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
                data.merging(extra) { _, value in value }))
        }
        let current = row("2160p.WEB-DL", release: "watched", episode: 1, hash: "1111111111111111")
        let file = StreamRanking.episodeFile(current)
        let choice = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
            bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
            installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 2160,
            displayedHeight: 1744, sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
        func receipt(_ rows: [CoreStream], from mounted: CoreStream = current, source: String = base,
                     audio: String = "en", active: EpisodeSourceOwner = owner) -> EpisodeSourceReceipt {
            let receipt = EpisodeSourceReceipt(videoID: video.id, owner: active)
            receipt.directNext = .init(seriesID: meta.libraryId, title: meta.name, season: 1, episode: 2,
                                       current: mounted, excluded: [mounted.playableURL!], audio: audio)
            receipt.acceptWatched(.init(id: source, addon: addon, streams: rows), seriesID: meta.libraryId,
                provider: .init(source: .init(base: source, name: addon), videoID: video.id, streamID: video.id,
                                metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
            return receipt
        }
        func recover(_ input: EpisodeSourceReceipt, snapshot: SeriesSourceSticky.Snapshot = choice,
                     excluding: CoreStream? = nil) -> [CoreStream] {
            DiagnosticsLog.lines = []
            return input.recoverDirectNext(video, choice: snapshot) { groups in
                StreamRanking.rankedCandidates(groups, continuity: nil, binge: snapshot.bingeGroup, pin: SourcePinStore.pin,
                    sticky: snapshot.source, stickyAuthoritative: false, preserveChosenRelease: true,
                    desiredAudioLanguage: snapshot.audioLanguage, qualityFloor: snapshot.resolution,
                    keepInstantSource: snapshot.keepsInstantSource, strictEpisode: true).filter { $0 != excluding }
            }?.candidates ?? []
        }
        // A–K. One installation returns 88 other releases and nine named
        // members. Both the early and end-of-episode paths see the same reply.
        let filler = (0..<88).map { row("2160p.WEB-DL.English.V\($0)", release: "alternative\($0)") }
        for shape in ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K"] {
            let audio = shape == "I" ? "ja" : (shape == "J" ? "fr" : "en")
            let service = ["F", "G"].contains(shape) ? "" : "[RD+]"
            let team = shape == "H" ? "" : "Group"
            let language = ["B", "E", "G"].contains(shape) ? ".MULTi" : (shape == "C" ? ".French" : "")
            let quality = shape == "K" ? "WEB-DL" : "2160p.WEB-DL"
            let outgoing = row("2160p.WEB-DL", release: "watched", team: team, service: service, episode: 1)
            let snapshot = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: "watched", audioLanguage: audio, resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: choice.sourceGrade, releaseTeamKey: StreamRanking.episodeFile(outgoing).teamKey)
            func variant(_ index: Int, path: String = "media") -> CoreStream {
                row("\(quality)\(language).V\(index)", release: "watched", team: team, service: service, path: path)
            }
            let distinct = (0..<9).map { variant($0) }
            let response = filler + distinct + (["D", "E"].contains(shape) ? [variant(0, path: "mirror")] : [])
            let input = receipt(response, from: outgoing, audio: audio)
            let expected = shape == "C" ? [] : distinct
            for prepared in [true, false] {
                let groups = owner.automaticGroups(input.groups ?? [], choice: snapshot, season: 1, episode: 2,
                    directOnly: prepared, cold: prepared ? nil : input, watching: outgoing, checkingAudioFor: meta.name)
                let files = StreamRanking.rankedCandidates(groups, continuity: nil, binge: snapshot.bingeGroup,
                    sticky: snapshot.source, stickyAuthoritative: false, preserveChosenRelease: true,
                    desiredAudioLanguage: audio, qualityFloor: snapshot.resolution, keepInstantSource: true, strictEpisode: true)
                check(files.count == expected.count && expected.allSatisfy(files.contains),
                      "shape \(shape), prepared=\(prepared), retain exactly the verified files")
                check(files.allSatisfy {
                    owner.watchedRelease(snapshot)?.admitsPrepared($0, url: $0.playableURL!, base: base) == true
                }, "shape \(shape) also passes the actual handoff")
            }
            let fallback = recover(input, snapshot: snapshot)
            check(fallback.count == expected.count && expected.allSatisfy(fallback.contains),
                  "shape \(shape) has the same evidence after a refind")
        }
        for tags in ["2160p.WEB-DL.English", "2160p.WEB-DL.MULTi"] {
            let wrongService = row(tags, release: "watched", service: "[AD+]")
            let response = receipt([wrongService])
            let prepared = owner.automaticGroups(response.groups ?? [], choice: choice, season: 1, episode: 2,
                watching: current, checkingAudioFor: meta.name)
            check(prepared.isEmpty, "a prepared member cannot change the service on the watched release")
            let stale = row("2160p.WEB-DL", release: "watched", service: "[AD+]", episode: 1)
            let cold = owner.automaticGroups(response.groups ?? [], choice: choice, season: 1, episode: 2,
                directOnly: false, cold: response, watching: stale, checkingAudioFor: meta.name)
            check(cold.isEmpty, "an armed receipt outranks a different current row from the view")
        }
        let background = (0..<84).map { row("2160p.WEB-DL.English.V\($0)", release: "other\($0)") }
        let sameMixes = (0..<5).map { row("2160p.WEB-DL.MULTi.V\($0)", release: "watched") }
        let complete = background + [row("2160p.WEB-DL.French", release: "watched")] + sameMixes
        let shape = receipt(complete)
        let strictGroups = owner.automaticGroups(shape.groups ?? [], choice: choice, season: 1, episode: 2,
            directOnly: false, cold: shape, checkingAudioFor: meta.name)
        check(strictGroups.flatMap(\.streams) == sameMixes && DiagnosticsLog.lines.last(where: { $0.contains("input=90") })?.hasSuffix("release=84 foreignAudio=1 unprovenAudio=5") == true,
              "the strict pass retains five same-release mixes for decoder verification")
        let kept = recover(shape)
        check(kept.count == 5 && sameMixes.allSatisfy(kept.contains), "prefer the five verified same-release mixes")
        check(DiagnosticsLog.lines.contains("continuing tier=1 rows=5") &&
              DiagnosticsLog.lines.contains("continuation refused release=84 foreign=1") && DiagnosticsLog.lines.count == 2,
              "diagnostics contain only fixed counters and the selected tier")
        let alternatives = (0..<87).map { row("2160p.WEB-DL.English.V\($0)") }
        check(recover(receipt(alternatives)).count == alternatives.count,
              "87 independently named members of one alternative release can be ranked")
        let japanese = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
            bingeGroup: choice.bingeGroup, audioLanguage: "ja", resolution: 2160, watchedClass: .instant,
            installation: choice.installation, measuredResolution: 2160, displayedHeight: 1744,
            sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey)
        let untagged = row("2160p.WEB-DL")
        check(recover(receipt([untagged], audio: "ja"), snapshot: japanese) == [untagged],
              "the selected Japanese track can be confirmed by the decoder on an unlabelled file")
        check(recover(receipt([row("2160p.WEB-DL.English")], audio: "ja"), snapshot: japanese).isEmpty,
              "an English-only label cannot establish a Japanese session")
        let candidate = row("2160p.WEB-DL.English")
        let second = row("2160p.WEB-DL.HDR", team: "Other")
        let request = receipt([candidate])
        check(recover(request) == [candidate], "recover an exact successor in another release from the same service")
        check(request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
              "the ranked direct file is revalidated at issue time")
        check(!request.admitsDirectNext(second, url: second.playableURL!, base: base, meta: meta, choice: choice)
              && !request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base + "/new", meta: meta, choice: choice),
              "another file or installation cannot borrow the final receipt")
        check(owner.watchedRelease(choice)?.admitsPrepared(candidate, url: candidate.playableURL!, base: base) == false,
              "a fallback is never a prepared or saved cross-release pick")
        let same = row("2160p.WEB-DL.MULTi", release: "watched")
        let noTeam = row("2160p.WEB-DL", release: "watched", team: "")
        check(recover(receipt([candidate, same])) == [same], "same release with provisional audio has priority")
        check(recover(receipt([candidate, noTeam])) == [noTeam], "a proven release can lack a team name")
        check(recover(receipt([candidate, same]), excluding: same).isEmpty,
              "a refused same-release file cannot authorize a different release")
        for refused in ["2160p.WEB-DL.French", "2160p.WEB-DL.VFF", "1080p.WEB-DL", "2160p.WEBRip"] {
            check(recover(receipt([candidate, row(refused, release: "watched")])).isEmpty,
                  "a same-release refusal must leave other editions unavailable")
        }
        check(recover(receipt([row("2160p.WEBRip")])).isEmpty, "a lower grade cannot replace the release")
        check(recover(receipt([second, candidate])) == [candidate], "prefer the matching release team within the service")
        check(recover(receipt([row("2160p.WEB-DL", service: "[AD+]")])).isEmpty,
              "never move to another service on the same installation")
        check(recover(receipt([candidate], from: row("2160p.WEB-DL", release: "watched", service: "", episode: 1))).isEmpty,
              "a missing mounted service cannot be treated as a match")
        check(recover(receipt([candidate], audio: "fr")).isEmpty && recover(receipt([candidate], source: base + "/other")).isEmpty,
              "the live selected track and exact installation must match")
        let crop = row("2160p.3840x1740.WEB-DL")
        check(recover(receipt([crop])) == [crop], "permit small padding variance within the measured tier")
        let rejected = [
            ("crop below allowance", row("2160p.3840x1720.WEB-DL")), ("different resolution", row("1080p.WEB-DL")),
            ("contradictory height", row("2160p.1712p.WEB-DL")), ("tiny video", row("2160p.WEB-DL", size: 1024)),
            ("missing file height", row("WEB-DL")), ("unconfirmed service", row("2160p.WEB-DL", service: "")),
            ("mixed service", row("2160p.WEB-DL", service: "[RD+] [AD+]")), ("different title", row("2160p.WEB-DL", title: "Other")),
            ("wrong coordinate", row("2160p.WEB-DL", episode: 3)), ("foreign", row("2160p.WEB-DL.French")), ("VFF", row("2160p.WEB-DL.VFF")),
            ("incompatible dual", row("2160p.WEB-DL.French.Japanese.Dual")),
            ("foreign-only field", row("2160p.WEB-DL.English", extra: ["title": "Audio: French"])),
            ("subtitle claim", row("2160p.WEB-DL.ENG.SUBS")), ("uncached", row("2160p.WEB-DL.uncached")),
            ("current hash", row("2160p.WEB-DL", hash: "1111111111111111")), ("sample", row("2160p.WEB-DL.Sample")),
            ("resolver", row("2160p.WEB-DL", path: "resolve")), ("expired", row("2160p.WEB-DL", query: "?exp=1")),
            ("mixed transport", row("2160p.WEB-DL", extra: ["infoHash": String(repeating: "b", count: 40)]))
        ]
        for (reason, bad) in rejected {
            check(recover(receipt([bad])).isEmpty, "reject fallback for \(reason)")
        }
        let hash = "0123456789abcdef"
        let original = row("2160p.WEB-DL", hash: hash)
        let mirror = row("2160p.WEB-DL", path: "mirror", hash: hash)
        check(recover(receipt([mirror, original])) == [mirror], "verified mirrors count as one file")
        check(recover(receipt([original, row("2160p.WEB-DL", path: "mirror", hash: hash, size: 2_000_000_000)])).isEmpty,
              "a size disagreement defeats a mirror claim")
        check(recover(receipt([original, row("2160p.WEB-DL", path: "mirror")])).isEmpty,
              "a second address without a verified hash is ambiguous")
        check(recover(receipt([original, row("2160p.WEB-DL", query: "?exp=4102444800", hash: hash)])).isEmpty,
              "two simultaneous claims for one media path remain ambiguous")
        let distinct = row("2160p.WEB-DL.HDR", release: "watched")
        let repeated = row("2160p.WEB-DL", release: "watched")
        let conflict = row("2160p.WEB-DL", release: "watched", path: "mirror", size: 3_000_000_001)
        check(recover(receipt([distinct, repeated, conflict])) == [distinct],
              "one disputed file cannot remove an independent candidate")
        check(recover(receipt([row("2160p.WEB-DL", release: "watched", service: "[AD+]")])).isEmpty,
              "same release does not override a service contradiction")
        let other = row("2160p.WEB-DL.HDR", release: "competing")
        check(recover(receipt([original, other])).isEmpty, "distinct releases tied on evidence require a picker")
        var prefs = StubPrefs()
        prefs.preferredAudioOnly = true
        SourcePreferences.$stub.withValue(prefs) {
            check(recover(receipt([same])).isEmpty, "strict audio preference keeps the fallback closed")
        }
        let pin = SourcePin(installation: PlaybackInstallation.pinToken(for: base, profile: profile),
                            addon: addon, quality: "4K", flavor: "", bingeGroup: "watched")
        SourcePinStore.pin = .init(pin: pin, scope: .entry, profile: profile)
        check(recover(receipt([candidate])).isEmpty, "entry pin cannot be crossed by a release fallback")
        check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
              "a pin changed before issue must invalidate the candidate")
        SourcePinStore.pin = nil
        check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: japanese),
              "a changed language cannot reuse an earlier receipt")
        var filtered = StubPrefs()
        filtered.noFiltersActive = false
        filtered.excludeTerms = ["english"]
        SourcePreferences.$stub.withValue(filtered) {
            check(recover(receipt([candidate, second])) == [second], "rank the still eligible tier under live filters")
            check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
                  "a changed user filter blocks issue")
        }
        check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta,
                                        choice: nil), "a missing active snapshot invalidates the old admission")
        check(recover(request, excluding: candidate).isEmpty &&
              !request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
              "a new failed pass clears stale ranking authority")
        let first = receipt([original, mirror])
        _ = recover(first)
        check(first.audioRetry(after: candidate, url: candidate.playableURL, choice: choice) == nil,
              "a rejected row must have belonged to this attempt")
        let token = first.audioRetry(after: original, url: original.playableURL, choice: choice)
        let retry = receipt([mirror, row("2160p.WEB-DL", query: "?exp=4102444800", hash: hash), second])
        retry.directNext = nil
        check(retry.resumeDirectNext(token, choice: choice), "carry the verified original mount through an audio retry")
        check(retry.directNext?.current == current && recover(retry) == [second],
              "skip both the refused URL with a rotated signature and a mirror of the refused file")
        let stale = receipt([original])
        stale.directNext = nil
        check(!stale.resumeDirectNext(token, choice: choice), "a retry receipt can only be used once")
        let next = retry.audioRetry(after: second, url: second.playableURL, choice: choice)
        let third = receipt([original, mirror, second, candidate])
        third.directNext = nil
        check(third.resumeDirectNext(next, choice: choice) && recover(third) == [candidate],
              "a second retry retains the full rejection history")
        check(third.audioRetry(after: candidate, url: candidate.playableURL, choice: choice) == nil,
              "the third refusal stops automatic retries")
        let changed = receipt([candidate])
        _ = recover(changed)
        let changedToken = changed.audioRetry(after: candidate, url: candidate.playableURL, choice: choice)
        let wrongVideo = EpisodeSourceReceipt(videoID: "different", owner: owner)
        check(!wrongVideo.resumeDirectNext(changedToken, choice: choice) && !stale.resumeDirectNext(changedToken, choice: choice),
              "a wrong target consumes the stale retry without granting a later attempt")
        let switched = receipt([candidate])
        _ = recover(switched)
        let prior = switched.audioRetry(after: candidate, url: candidate.playableURL, choice: choice)
        var otherProfile = owner
        otherProfile.isCurrent = false
        check(!EpisodeSourceReceipt(videoID: video.id, owner: otherProfile).resumeDirectNext(prior, choice: choice),
              "a changed profile cannot resume another viewer's verified release")
        let held = row("2160p.WEB-DL.English", release: "watched", hash: hash)
        let prepared = receipt([held])
        prepared.accept([.init(id: base, addon: addon, streams: [held])], videoID: video.id)
        let pending = prepared.audioRetry(after: held, url: held.playableURL, choice: choice)
        check(stale.resumeDirectNext(pending, choice: choice), "a verified prepared source can carry its outgoing mount")
        let sameReload = row("2160p.WEB-DL.English", release: "watched", query: "?exp=4102444800")
        let strict = owner.automaticGroups([.init(id: base, addon: addon, streams: [sameReload])], choice: choice,
            season: 1, episode: 2, directOnly: false, cold: stale, checkingAudioFor: meta.name)
        check(strict.isEmpty, "strict re-selection cannot reopen a rejected link after query rotation")
        let renamed = row("2160p.WEB-DL.English.HDR", release: "watched", path: "other", hash: hash)
        let untouched = row("2160p.WEB-DL.SDR", release: "watched")
        let subfolder = row("2160p.WEB-DL.English", release: "watched", path: "mirror", extra: [
            "behaviorHints": ["filename": "collection/" + held.behaviorHints!.filename!, "bingeGroup": "watched"]])
        check(stale.directNext?.permitsRetry(subfolder) == false, "a changed folder cannot revive the refused media member")
        let strictRetry = owner.automaticGroups([.init(id: base, addon: addon, streams: [renamed, untouched])],
            choice: choice, season: 1, episode: 2, directOnly: false, cold: stale, checkingAudioFor: meta.name)
        check(strictRetry.flatMap(\.streams) == [untouched],
              "a refused hash cannot hide an eligible provisional member on the first strict retry")

    }
}
