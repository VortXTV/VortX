import Foundation

@main enum EpisodeResolutionBudgetTests {
    @MainActor
    static func main() async {
        let auto = EpisodeResolutionBudget(episodeID: "episode2", origin: .automatic, now: 100)
        let manual = EpisodeResolutionBudget(episodeID: "episode2", origin: .manual, now: 100)
        precondition(auto.deadline == 165 && auto.deadline == manual.deadline)
        var entry = EpisodeStartPosition()
        for origin in [EpisodeResolutionBudget.Origin.automatic, .manual] {
            let next = EpisodeResolutionBudget(episodeID: "episode2", origin: origin, now: 100)
            precondition(!entry.shouldResume(next, nextButton: origin == .manual))
            for retry in [EpisodeResolutionBudget.Origin.languageRecovery, .retry, .sourceRecovery] {
                let retryBudget = EpisodeResolutionBudget(episodeID: "episode2", origin: retry, now: 105)
                precondition(!entry.shouldResume(retryBudget, nextButton: false))
            }
            precondition(entry.shouldResume(manual, nextButton: false), "selecting the same episode in the panel takes priority")
            precondition(entry.shouldResume(EpisodeResolutionBudget(episodeID: "episode2", origin: .retry, now: 106), nextButton: false))
        }
        precondition(!entry.shouldResume(auto, nextButton: false))
        precondition(entry.shouldResume(EpisodeResolutionBudget(episodeID: "episode1", origin: .manual, now: 109), nextButton: false),
                     "Previous uses the target episode's saved position")
        // Only the first frame in this player permits Next to reuse a previous position.
        entry.firstFrame("episode1")
        precondition(entry.resumesOnNext("episode1") && !entry.resumesOnNext("episode2"))
        precondition(!entry.shouldResume(auto, nextButton: false))
        precondition(entry.promotesPick("episode2", origin: .manual, nextButton: false))
        precondition(!entry.promotesPick("episode2", origin: .manual, nextButton: true))
        precondition(!entry.promotesPick("episode2", origin: .retry, nextButton: false))
        precondition(!entry.promotesPick("episode3", origin: .manual, nextButton: false))
        // A refused pick of another target cannot change Next's pending start.
        let search = entry
        precondition(!entry.resumesPending("episode2"))
        precondition(entry.shouldResume(EpisodeResolutionBudget(episodeID: "episode8", origin: .manual, now: 110), nextButton: false))
        entry = search
        precondition(!entry.resumesPending("episode2"))
        // A list pick of the same target changes the pending start without marking it viewed.
        entry.restore("episode2", resume: true)
        precondition(entry.resumesPending("episode2") && !entry.resumesOnNext("episode2"))
        precondition(!entry.promotesPick("episode2", origin: .manual, nextButton: false))
        entry.restore("episode2", resume: false)
        let nextRetry = EpisodeResolutionBudget(episodeID: "episode2", origin: .retry, now: 111)
        precondition(!entry.shouldResume(nextRetry, nextButton: false))
        entry.restore("episode2", resume: true)
        precondition(entry.shouldResume(nextRetry, nextButton: false))
        entry.firstFrame("episode2")
        precondition(entry.shouldResume(auto, nextButton: false))
        precondition(entry.shouldResume(manual, nextButton: true))
        precondition(entry.shouldResume(nextRetry, nextButton: false))
        precondition(!entry.shouldResume(EpisodeResolutionBudget(episodeID: "episode3", origin: .automatic, now: 115), nextButton: false))
        entry.restore("episode2", resume: false)
        precondition(entry.shouldResume(nextRetry, nextButton: false), "a restored attempt cannot erase a confirmed watch")
        precondition(entry.resumesOnNext("episode1") && !entry.resumesOnNext("episode3"))
        var secondPlayer = EpisodeStartPosition()
        precondition(!secondPlayer.shouldResume(auto, nextButton: false))
        let detailRoutes = try! String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        let tvRoutes = try! String(contentsOfFile: "app/SourcesTV/TVPlayerView.swift", encoding: .utf8)
        let playerRoutes = try! String(contentsOfFile: "app/Sources/PlayerScreen.swift", encoding: .utf8)
        let preparer = try! String(contentsOfFile: "app/SourcesiOS/iOSNextEpisodePreparer.swift", encoding: .utf8)
        for client in [playerRoutes, tvRoutes] {
            let start = client.range(of: "episodeStart.shouldResume(")!
            let gate = client.range(of: "guard ownsRelease,", range: start.upperBound..<client.endIndex)
            precondition(gate != nil && client.contains("episodeStart.firstFrame(") && client.contains("episodeStart.restore("))
            let promote = client.range(of: "if pickingStart { return resumePendingPick(pending) }")!
            precondition(promote.lowerBound < start.lowerBound && client.contains("replaceWaiting: pickingStart"))
            precondition(client.contains("episodeStart = previousStart") && client.contains("pendingAdvance?.resumeEpisode = true")
                         && client.contains("pendingAdvance?.loadToken = replacement"))
        }
        precondition(playerRoutes.contains("if pickingStart { episodeStart.restore(videoId, resume: true) }") &&
                     playerRoutes.contains("resumeEpisode: episodeStart.resumesPending(videoId)") &&
                     playerRoutes.contains("savedResume: es.resume,") &&
                     playerRoutes.contains("resumeOnNext: episodeStart.resumesOnNext(nextID)"))
        precondition(preparer.contains("startAtSeconds: request.resumeOnNext ? retained.resume : 0,") &&
                     preparer.contains("startAtSeconds: request.resumeOnNext ? resume : 0,") &&
                     detailRoutes.contains("startAtSeconds: request.resumeOnNext ? resolvedResume : 0,") &&
                     tvRoutes.contains("episodeStart.resumesOnNext($0.videoId) ? localPreparedResumeOffset(for: $0) : 0"))
        for (source, expected) in [(detailRoutes, 2), (tvRoutes, 1)] {
            precondition(source.components(separatedBy: "resolutionBudget.collectRanked(").count - 1 == expected)
            precondition(source.components(separatedBy: "refind: refind, isCurrent: admitted").count - 1 == expected)
            precondition(source.components(separatedBy: "ifExhausted: {").count - 1 == expected)
            precondition(source.components(separatedBy: "firstCountedNext(v, choice:").count - 1 == expected)
            precondition(source.components(separatedBy: "recoverNext(v, from:").count - 1 == expected)
            precondition(source.components(separatedBy: "reusesAnswer: {").count - 1 == expected)
            precondition(source.components(separatedBy: "keptWithoutAsking: {").count - 1 == expected)
            precondition(source.components(separatedBy: "returnToPrepared: {").count - 1 == expected)
            precondition(source.components(separatedBy: "isUnanswered: {").count - 1 == expected)
        }
        // A provider returned 129 raw rows and zero acceptable releases after a pause.
        // A second list must replace the first, and must not start another playback budget.
        var deadlines: [TimeInterval] = []
        var active = true
        typealias Pick = (groups: Int, candidates: [String])
        func attempt(_ budget: EpisodeResolutionBudget, now: TimeInterval = 120, enabled: Bool = true,
                     first: [String] = [], fresh: [String] = ["match"], retireAt: Int? = nil) async -> Pick? {
            deadlines = []
            active = true
            return await budget.collectRanked(firstDeadline: 125, refindEnabled: { enabled },
                isCurrent: { active }, now: { now }) { deadline, refind in
                deadlines.append(deadline)
                precondition(refind == (deadlines.count == 2))
                if deadlines.count == retireAt { active = false }
                return (refind ? 131 : 129, refind ? fresh : first)
            }
        }
        let recovered = await attempt(auto)
        precondition(deadlines == [125, 145] && recovered?.groups == 131 && recovered?.candidates == ["match"])
        let none = await attempt(auto, fresh: [])
        precondition(deadlines.count == 2 && none?.candidates.isEmpty == true)
        let existing = await attempt(auto, first: ["chosen"])
        precondition(deadlines == [125] && existing?.candidates == ["chosen"])
        for origin in [EpisodeResolutionBudget.Origin.manual, .languageRecovery, .retry] {
            _ = await attempt(.init(episodeID: "episode2", origin: origin, now: 100))
            precondition(deadlines == [125])
        }
        _ = await attempt(auto, enabled: false)
        precondition(deadlines == [125])
        _ = await attempt(auto, now: 140)
        precondition(deadlines == [125, 155], "retain time to open a candidate")
        _ = await attempt(auto, now: 155)
        precondition(deadlines == [125])
        for stage in 1...2 {
            let stale = await attempt(auto, retireAt: stage)
            precondition(stale == nil && deadlines.count == stage)
        }

        // Automatic recovery can inspect only the final, still-owned listing. Re-listing never
        // changes the budget, and a successful strict result suppresses recovery entirely.
        var recoveredListings: [Int] = []
        func recovery(_ budget: EpisodeResolutionBudget, enabled: Bool = true, now: TimeInterval = 120,
                      strict: Int? = nil, retire: Bool = false, audioRetry: Bool = false, selected: Bool = false) async -> Pick? {
            var listing = 0
            active = true
            recoveredListings = []
            return await budget.collectRanked(firstDeadline: 125, refindEnabled: { enabled },
                isCurrent: { active }, now: { now }, verifiedMemberRetry: audioRetry, verifiedSelection: selected, ifExhausted: {
                    recoveredListings.append(listing)
                    return (listing, ["direct"])
                }) { _, refind in
                listing += 1
                precondition(refind == (listing == 2))
                if refind && retire { active = false }
                return (listing, strict == listing ? ["strict"] : [])
            }
        }
        for origin in [EpisodeResolutionBudget.Origin.automatic, .manual, .sourceRecovery, .languageRecovery] {
            let budget = EpisodeResolutionBudget(episodeID: "episode2", origin: origin, now: 100)
            for expired in [false, true] {
                var clock: TimeInterval = 120
                var owned = true
                let found: Pick? = await budget.collectRanked(firstDeadline: 125, refindEnabled: { false },
                    isCurrent: { owned }, now: { clock }, verifiedMemberRetry: true, verifiedSelection: true,
                    ifExhausted: {
                        await Task.yield()
                        if expired { clock = budget.candidateDeadline } else { owned = false }
                        return (1, ["too late"])
                    }) { _, _ in (1, []) }
                precondition(expired ? found?.candidates.isEmpty == true : found == nil,
                             "suspended alternate cannot override owner or deadline")
            }
        }
        let final = await recovery(auto)
        precondition(final?.candidates == ["direct"] && recoveredListings == [2])
        let single = await recovery(auto, enabled: false)
        precondition(single?.candidates == ["direct"] && recoveredListings == [1])
        for stage in 1...2 {
            let preferred = await recovery(auto, strict: stage)
            precondition(preferred?.candidates == ["strict"] && preferred?.groups == stage && recoveredListings.isEmpty)
        }
        for origin in [EpisodeResolutionBudget.Origin.manual, .retry, .languageRecovery, .sourceRecovery] {
            let other = await recovery(.init(episodeID: "episode2", origin: origin, now: 100))
            precondition(other?.candidates.isEmpty == true && recoveredListings.isEmpty)
        }
        let opening = EpisodeResolutionBudget(episodeID: "episode2", origin: .sourceRecovery, now: 100)
        let sibling = await recovery(opening, audioRetry: true)
        precondition(sibling?.candidates == ["direct"] && recoveredListings == [1])
        // Rows an earlier answer left spent no question. Without a usable one the add-on is asked.
        for (kept, usable, listings) in [(true, 2, 2), (false, 2, 1), (true, 1, 1)] {
            var listing = 0
            let result: Pick? = await opening.collectRanked(firstDeadline: 125, refindEnabled: { false },
                isCurrent: { true }, now: { 120 }, verifiedMemberRetry: true,
                reusesAnswer: { kept && listing == 1 }) { deadline, refind in
                listing += 1
                precondition(refind == (listing == 2) && deadline == (refind ? 155 : 125),
                             "the time a slow add-on needs, within what is left to open a file")
                return (listing, listing == usable ? ["copy"] : [])
            }
            precondition(listing == listings && result?.candidates == (usable == listings ? ["copy"] : []))
        }
        // The watched add-on alone may be slow from the first question on, a list of many add-ons settles as before.
        precondition(opening.firstDeadline(window: 25, asksWatchedAlone: true) == 150 && opening.firstDeadline(window: 25, asksWatchedAlone: false) == 125)
        for origin in [EpisodeResolutionBudget.Origin.automatic, .sourceRecovery] {
            let budget = EpisodeResolutionBudget(episodeID: "episode2", origin: origin, now: 100)
            var clock = 100.0, asked: [TimeInterval] = []
            let slow: Pick? = await budget.collectRanked(firstDeadline: budget.firstDeadline(window: 25, asksWatchedAlone: true),
                refindEnabled: { true }, isCurrent: { true }, now: { clock }, verifiedMemberRetry: origin == .sourceRecovery,
                isUnanswered: { true }) { deadline, _ in
                asked.append(deadline)
                let found = clock + 32 <= deadline
                clock = min(clock + 32, deadline)
                return (asked.count, found ? ["copy"] : [])
            }
            precondition(asked == [150] && slow?.candidates == ["copy"] && clock == 132, "an add-on that needs 32 seconds is waited for")
        }
        // A silent add-on gets one more question while there is time, whatever was kept before. An answer ends it.
        for (kept, silent, clock, limits) in [(false, [1], 120.0, [125, 155]), (false, [1, 2], 120, [125, 155]), (false, [], 120, [125]),
                                              (true, [2], 120, [125, 155, 155]), (true, [2, 3], 120, [125, 155, 155]),
                                              (true, [], 120, [125, 155]), (false, [1], 155, [125])] as [(Bool, Set<Int>, TimeInterval, [TimeInterval])] {
            var asked: [TimeInterval] = []
            let result: Pick? = await opening.collectRanked(firstDeadline: 125, refindEnabled: { false },
                isCurrent: { true }, now: { clock }, verifiedMemberRetry: true,
                reusesAnswer: { kept && asked.count == 1 }, isUnanswered: { silent.contains(asked.count) }) { deadline, _ in
                asked.append(deadline)
                return (asked.count, [])
            }
            precondition(asked == limits && result?.groups == limits.count && result?.candidates.isEmpty == true,
                         "kept \(kept) silent \(silent): \(asked)")
        }
        let expired = await recovery(opening, now: opening.candidateDeadline, audioRetry: true)
        precondition(expired?.candidates.isEmpty == true && recoveredListings.isEmpty)
        let audio = EpisodeResolutionBudget(episodeID: "episode2", origin: .languageRecovery, now: 100)
        let retry = await recovery(audio, audioRetry: true)
        precondition(retry?.candidates == ["direct"] && recoveredListings == [1],
                     "an authenticated track mismatch checks the new listing exactly once")
        let strictRetry = await recovery(audio, strict: 1, audioRetry: true)
        precondition(strictRetry?.candidates == ["strict"] && recoveredListings.isEmpty)
        for origin in [EpisodeResolutionBudget.Origin.manual, .retry] {
            let other = await recovery(.init(episodeID: "episode2", origin: origin, now: 100), audioRetry: true)
            precondition(other?.candidates.isEmpty == true && recoveredListings.isEmpty)
        }
        let requested = await recovery(manual, strict: 2, selected: true)
        precondition(requested?.groups == 2 && requested?.candidates == ["strict"] && recoveredListings.isEmpty)
        let direct = await recovery(manual, strict: 1, selected: true)
        precondition(direct?.groups == 1 && direct?.candidates == ["strict"] && recoveredListings.isEmpty)
        let dropped = await recovery(manual, retire: true, selected: true)
        precondition(dropped == nil && recoveredListings.isEmpty)
        let expiredRetry = await recovery(audio, now: audio.candidateDeadline, audioRetry: true)
        precondition(expiredRetry?.candidates.isEmpty == true && recoveredListings.isEmpty)
        let retired = await recovery(auto, retire: true)
        precondition(retired == nil && recoveredListings.isEmpty)
        let tooLate = await recovery(auto, now: 155)
        precondition(tooLate?.candidates.isEmpty == true && recoveredListings.isEmpty)

        // Exact observed ordering: contributors take their full20s, then the preferred local
        // NNTP leg can use35s without losing a race to the old30s surface timer.
        let preferred = EpisodeResolutionBudget.candidateLegDeadline(
            overallDeadline: auto.candidateDeadline, now: 120, isUsenet: true, remainingCandidates: 2)
        precondition(preferred == 155 && auto.canAdmit(at: 155))
        precondition(auto.candidateDeadline - preferred! == 8, "failure leaves8s for an alternate")
        let fallback = EpisodeResolutionBudget.candidateLegDeadline(
            overallDeadline: auto.candidateDeadline, now: 155, isUsenet: false, remainingCandidates: 1)
        precondition(fallback == 160 && auto.admissionDeadline > fallback!)
        precondition(auto.canAdmit(at: 138), "late candidate within owned budget is not falsely terminal at30s")
        precondition(!auto.canAdmit(at: 165))
        precondition(EpisodeResolutionBudget.candidateLegDeadline(
            overallDeadline: auto.candidateDeadline, now: 163, isUsenet: true, remainingCandidates: 1) == nil)
        let inherited = await EpisodeResolutionBudget.$current.withValue(auto) {
            await Task { EpisodeResolutionBudget.current }.value
        }
        precondition(inherited == auto && EpisodeResolutionBudget.current == nil,
                     "nested resolver inherits exact absolute budget, not a renewed duration")
        let owner = EpisodeResolutionOwner(episodeGeneration: 1, sourceGeneration: 1, videoID: "episode2")
        let replacement = EpisodeResolutionOwner(episodeGeneration: 2, sourceGeneration: 2, videoID: "episode3")
        precondition(EpisodeResolutionDeadlinePolicy.decision(captured: owner, current: replacement,
            pendingVideoID: "episode3", admitted: false, exited: false) == .ignore)
        precondition(EpisodeResolutionDeadlinePolicy.decision(captured: owner, current: owner,
            pendingVideoID: "episode2", admitted: true, exited: false) == .ignore)
        precondition(EpisodeResolutionDeadlinePolicy.decision(captured: owner, current: owner,
            pendingVideoID: "episode2", admitted: false, exited: true) == .ignore)
        precondition(EpisodeResolutionDeadlinePolicy.decision(captured: owner, current: owner,
            pendingVideoID: "episode2", admitted: false, exited: false) == .timeOut)
        precondition(EpisodeResolutionBudget.protectsPendingResolution(deadlineScheduled: true,
            owner: owner, currentOwner: owner, admitted: false, exited: false),
                     "TV20s EOF escape must not cancel a valid35s local leg")
        // The main actor may deliver the prepared continuation BEFORE its overdue timer.
        // Keep ownership/timer state unchanged and exercise the production time admission itself.
        precondition(auto.canAdmit(at: 100), "an immediate prepared hit remains admissible")
        precondition(!auto.canAdmit(at: auto.admissionDeadline)
                     && !auto.canAdmit(at: auto.deadline + 1),
                     "an expired prepared hit is rejected even while its owner and timer remain current")
        for (scheduled, current, admitted, exited) in [
            (false, owner, false, false), (true, replacement, false, false),
            (true, owner, true, false), (true, owner, false, true)
        ] {
            precondition(!EpisodeResolutionBudget.protectsPendingResolution(deadlineScheduled: scheduled,
                owner: owner, currentOwner: current, admitted: admitted, exited: exited))
        }

        let ios = try! String(contentsOfFile: "app/Sources/PlayerScreen.swift", encoding: .utf8)
        let tv = try! String(contentsOfFile: "app/SourcesTV/TVPlayerView.swift", encoding: .utf8)
        let detail = try! String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        // EOF can claim the preload before Play Now arrives, while pendingAdvance is still nil.
        // A duplicate at 99 ms must join before either the preparation or the deadline is replaced.
        let advance = ios.components(separatedBy: "private func goToEpisode(_ videoId: String,").last!
        for surface in [ios, tv] {
            precondition(!surface.contains("if let held = preparedAlternate, held.videoID ==")
                && surface.contains("ticket.groups != nil"),
                "a spare can survive a silent retry but cannot block the next scheduled preparation")
        }
        let beforeTake = advance.components(separatedBy: "let retainedPreparedEpisode = takePreparedEpisode(").first!
        let join = beforeTake.components(separatedBy: "if origin != .retry, origin != .languageRecovery,").last!
        precondition(join != beforeTake && join.contains("owner.videoID == videoId")
                     && join.contains("episodeResolveGeneration == owner.episodeGeneration")
                     && join.contains("episodeResolutionTask?.isCancelled == false")
                     && join.contains("episodeResolutionSourceIsCurrent?() == true")
                     && advance.contains("episodeResolutionSourceIsCurrent = { sourceOwner.isCurrent && SeriesSourceSticky.admits(choice) }")
                     && advance.contains("if episodeResolutionOwner == resolutionOwner {\n                    episodeResolutionSourceIsCurrent = nil")
                     && join.contains("EpisodeResolutionBudget.protectsPendingResolution(")
                     && join.contains("deadlineScheduled: episodeResolutionDeadlineTask?.isCancelled == false")
                     && join.contains("currentOwner: currentEpisodeResolutionOwner")
                     && join.contains("admitted: episodeResolutionAdmitted, exited: playbackExited")
                     && join.contains("return true"), "a second Next must keep the first unissued resolution")
        let tvAdvance = tv.components(separatedBy: "private func play(episode v:").last!
        precondition(tvAdvance.contains("pending.meta.videoId == v.id,")
                     && tvAdvance.contains("!pending.terminal")
                     && tvAdvance.components(separatedBy: "suspendNextEpisodePreparationForAdmission(")
                         .first!.contains("pending resolution retained"),
                     "Apple TV holds the pending identity before scheduling resolution")
        let tvTake = tv.components(separatedBy: "let preparedEpisode: PreloadedEpisode?").last!
            .components(separatedBy: "let buffered = nextVideo.take(").first!
        let phoneTake = advance.components(separatedBy: "else if let retainedPreparedEpisode,").last!
            .components(separatedBy: "await AppleEpisodeResolverAdmission.resolve(resolverRoute)").first!
        precondition(tvTake.contains("handoff.admitsMemberForPlayback(pre.stream,")
                     && tvTake.contains("preparedEpisode = nil")
                     && phoneTake.contains("admit(retainedPreparedEpisode, prepared: true)")
                     && phoneTake.contains("retirePreparedTorrentEngine(")
                     && advance.contains("usingPreparedEpisode || admit(es, prepared: false)"),
                     "a refused preparation resolves normally without spending the winning receipt twice")
        let selector = try! String(contentsOfFile: "app/SourcesShared/EpisodePreparationSelection.swift", encoding: .utf8)
        for surface in [ios, tv] {
            precondition(surface.contains("let verifiedCurrentHash = EpisodeCacheWitness.hash(for: currentStream, url: curURL,")
                && surface.components(separatedBy: "verifiedCurrentHash: verifiedCurrentHash, currentService: currentCachedService)").count == 3
                && surface.contains("EpisodeCacheWitness.watchedHash(for: episodeViewerRetry.source, service: service,")
                && surface.contains("verifiedCurrentHash: watchedHash, currentService: service)")
                && selector.contains("current: retry.source, url: retry.watchedURL,")
                && surface.contains("verifiedCachedService: "),
                "manual selection, automatic Next and explicit retry must recheck the outgoing and incoming cache service")
            precondition(surface.contains(".expectSelectedEpisode(from:") && surface.contains(".admitsMemberForPlayback(")
                         && selector.contains("return !prepared && admitsFreshResolution("),
                         "the episode browser can open an exact one-use link without broadening automatic Next")
            precondition(surface.contains(".expectDirectNext(from:") && selector.contains("guard !prepared, !resolved, admitsDirectNext(")
                         && selector.contains("directNext?.issuedInstallation = proof.installation")
                         && selector.contains("directNext?.issuedResolutionURL = url")
                         && surface.contains("audio: choice?.audioLanguage, episodeTitle:")
                         && !surface.contains("audio: choice?.audioLanguage ?? selected?.lang")
                         && surface.components(separatedBy: surface == tv
                            ? "episodeTitle: targetTitle, verifiedCurrentHash:"
                            : "episodeTitle: catalogueTitle(for: videoId), verifiedCurrentHash:").count == 3
                         && surface.contains("exhausted: exhaustedURLs"),
                         "both cold players bind the recovery to watched tracks, blocked media and issue-time admission")
            // End-file and premature EOF mark the issued mount terminal before handleLoadFailure.
            // Recovery is still about that same mount until a different command owns the player.
            let hop = surface.components(separatedBy: "private func hopToNextSource(").last!
                .components(separatedBy: "let retry = receipt.openingRetry(").first!
            precondition(hop.contains("if let pending = pendingAdvance, pending.issued, !hasStartedPlaying,") &&
                         !hop.contains("!pending.terminal") &&
                         hop.contains("pending.generation == episodeSwitchGeneration, pending.url == curURL") &&
                         hop.contains("coordinator.player?.activeLoadToken == token") &&
                         surface.contains("sourceHops = \(surface == tvRoutes ? "handoff" : "sourceReceipt").directNext?.failedOpenings ?? 0"),
                         "terminal open and ordinary timeout must see the original release and a shared hop limit")
            precondition(surface.contains("hopToNextSource(reason: \"episode link failed to open\")") &&
                         surface.contains("receipt.openingRetry(after: currentStream, url: pending.url,") &&
                         surface.contains("origin: .sourceRecovery, openingRetry: retry)") &&
                         surface.contains(".resumeDirectNext(openingRetry, choice: choice)") &&
                         surface.contains("audioCheck: audioCheck, audioFileHost: SourceIndexContract.isPublicPooledHost,"),
                         "a failed link or a timeout retries the same pending episode and verifies unlabelled siblings")
            precondition(surface.contains("pendingAdvance?.selectionReceipt")
                         && surface.contains(".audioRetry(after: currentStream, url: pendingAdvance?.url, choice: choice)")
                         && surface.contains(".resumeDirectNext(")
                         && surface.contains("currentStream.map {")
                         && surface.contains("$0.behaviorHints?.bingeGroup != choice.bingeGroup")
                         && surface.contains(".accept([winner], videoID:"),
                         "prepared and cold failures must reuse the original verified release and recheck actual audio")
            let replacement = surface.components(separatedBy: "let retry = receipt.openingRetry(").last!
                .components(separatedBy: "\n        }").first!
            precondition(replacement.contains("resumeAfterLanguageRetry = resumeAfterLanguageRetry || !isPaused\n            coordinator.player?.pause()\n            incomingAudioHold.finish()\n            retireSceneCare()\n            coordinator.player?.invalidateLoadToken()"),
                         "quiet the rejected file before releasing the audio hold and retiring its token")
            let terminal = surface.components(separatedBy: "private func presentTerminalLoadFailure()").last!
                .components(separatedBy: "publish: {").first!
            precondition(terminal.contains("defer { incomingAudioHold.finish() }") &&
                         terminal.contains("mpv.parkAfterTerminalFailure(owner: owner)") && terminal.contains("else { mpv.pause() }"),
                         "a retired token cannot leave the player running behind a terminal overlay")
            precondition(surface.contains("episodeResolutionDeadlineSeconds = EpisodeResolutionBudget.maximumDuration"))
            precondition(surface.contains("budget.deadline - ProcessInfo.processInfo.systemUptime"))
            precondition(surface.contains("origin=\\(budget.origin.rawValue)"))
            precondition(surface.contains("budget: resolutionBudget"))
        }
        let commit = tvRoutes.components(separatedBy: "private func commitPendingAdvanceOnFirstFrame(").last!
            .components(separatedBy: "private func ").first!
        precondition(!tvRoutes.contains("hydrateEpisodeSourcesForPlayerUI(newMeta, remaining: handoff)") &&
                     commit.contains("hydrateEpisodeSourcesForPlayerUI(pending.meta, remaining: receipt)"),
                     "the active tvOS handoff keeps its fresh provider reply until the picture commits")
        precondition(ios.contains("EpisodeResolutionBudget.$current.withValue(resolutionBudget)"))
        let preparedLimit = "deadline: resolutionBudget.candidateDeadline, rank: rank"
        precondition(detail.components(separatedBy: preparedLimit).count == 3 && tv.contains(preparedLimit),
                     "each retained alternate uses the candidate deadline on the press")
        let ordinary = detail.replacingOccurrences(of: preparedLimit, with: "")
        precondition(ordinary.components(separatedBy: "deadline: resolutionBudget.candidateDeadline").count == 3,
                     "CW and detail callbacks pass the same deadline into actual candidate helper")
        precondition(tv.contains("ref = await BoundedPreloadWorkPool.valueBeforeDeadline(legDeadline)"))
        precondition(tv.contains("isUsenet: candidate.isUsenet, remainingCandidates: candidates.count - index"))
        precondition(detail.contains("isUsenet: stream.isUsenet, remainingCandidates: candidates.count - index"))
        precondition(tv.contains("resolutionBudget.admissionDeadline") && detail.contains("resolutionBudget.admissionDeadline"))
        precondition(detail.contains("SeriesSourceSticky.admits(choice)") && tv.contains("episodeSwitchIsCurrent("))
        precondition(tv.contains("guard !hasOwnedEpisodeResolutionDeadline else { return }"))
        precondition(tv.contains("if let target = failedEpisodeResolutionTarget {\n            play(episode: target, origin: .retry)"))
        precondition(ios.contains("if !goToEpisode(target, origin: .retry)"))
        precondition(tv.contains("play(episode: episode, origin: .languageRecovery)"))
        precondition(tv.contains("failedEpisodeResolutionTarget = v") && tv.contains("episodeResolutionAdmitted = true\n        failedEpisodeResolutionTarget = nil"))
        let preparedStart = tv.range(of: "// The preload already fetched and ranked this episode across every add-on")!.lowerBound
        let beforePreparedLoad = tv[preparedStart...].components(separatedBy: "guard let issuedToken = loadIntoPlayer(")[0]
        precondition(beforePreparedLoad.components(separatedBy: "resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime)").count == 3,
                     "prepared continuation and pre-issue guards both execute the production deadline admission")
        precondition(beforePreparedLoad.contains("discardPreparedEpisode(pre, reason: \"episode admission became stale or expired\")")
                     && beforePreparedLoad.contains("discardPreparedEpisode(pre, reason: \"episode admission became stale or expired before issue\")"),
                     "expired prepared ownership is retired before pending source mutation and physical admission")
        print("PASS actual episode budget:20s settlement+35s NNTP+8s fallback+2s admission, automatic/manual parity, late candidate, owner/cancel fences")
    }
}
