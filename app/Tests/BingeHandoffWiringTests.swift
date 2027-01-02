import Foundation

// Source contracts for the binge handoff: resume ownership after an advance, the first-frame and audio
// receipts, and the release diagnostics that time the next episode's open. PlayerScreen and the mpv controller
// cannot compile standalone, so these checks read the production files.
//
// Run: scripts/test-binge-handoff.sh

private func source(_ root: URL, _ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

private func region(_ text: String, from start: String, to end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}

private func precedes(_ text: String, _ first: String, _ second: String) -> Bool {
    guard let a = text.range(of: first),
          let b = text.range(of: second, range: a.upperBound..<text.endIndex) else { return false }
    return a.upperBound <= b.lowerBound
}

@main
private enum BingeHandoffWiringTests {
    static func main() {
        var passed = 0
        var failed = 0
        func expect(_ condition: Bool, _ name: String) {
            if condition {
                passed += 1
            } else {
                failed += 1
                print("FAIL  \(name)")
            }
        }
        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first
            ?? FileManager.default.currentDirectoryPath)
        let player = source(root, "app/Sources/PlayerScreen.swift")
        expect(!player.isEmpty, "the production player source is readable")

        // Resume ownership after an advance. The launch resume belongs to the episode the viewer opened.
        expect(
            player.contains("private var episodeResumeOrigin: Double {")
                && player.contains("RetryResumeTargetPolicy.episodeOrigin(")
                && player.contains("pendingAdvanceResume: pendingAdvance?.requestedResume")
                && player.contains("committedAdvanceResume: committedAdvanceResume")
                && player.contains("launchResume: resumeSeconds"),
            "the episode origin prefers the issued advance's own requested start over the launch resume"
        )
        let retry = region(player, from: "private func retryResumeTarget(", to: "/// Every accepted same-source reload")
        expect(
            retry.contains("fallbackResumeSeconds: midPlayFailureResume ?? episodeResumeOrigin")
                && !retry.contains("?? resumeSeconds"),
            "retryResumeTarget falls back to the issued episode's start, not the launch resume"
        )
        expect(
            player.contains("resumeEpisode: episodeStart.resumesPending(videoId)")
                && player.contains("savedResume: es.resume,")
                && player.contains("resumeOverride: incoming.requestedResume, debridRef: es.debridRef")
                && player.contains("nudgeResume(to: resume, retryOwner: priorPending == nil ? nil : issuedToken)")
                && player.contains("var requestedResume: Double { resumeEpisode ? savedResume : 0 }"),
            "an advance records its own requested start"
        )
        let commit = region(player, from: "private func commitPendingAdvanceOnFirstFrame(", to: "/// FOREGROUND RECONCILE")
        expect(
            precedes(commit, "let acceptedSubtitleTimingScope", "pendingAdvance = nil")
                && commit.contains("committedAdvanceResume = pending.requestedResume"),
            "the first-frame commit keeps the advanced episode's start as the episode origin"
        )
        let load = region(player, from: "let requestedResumeOrigin = live ? 0 : (", to: "return issuedToken")
        expect(
            load.contains("resumeOrigin ?? avSurfaceResumeOrigin ?? (hasStartedPlaying ? currentTime : episodeResumeOrigin)")
                && precedes(load, "let priorSurfaceResumeOrigin = avSurfaceResumeOrigin", "avSurfaceResumeOrigin = requestedResumeOrigin")
                && load.contains("if issuedToken == nil { avSurfaceResumeOrigin = priorSurfaceResumeOrigin }"),
            "a load the player did not issue leaves the playing file's surface origin in place"
        )
        expect(
            !player.contains("(avSurfaceResumeOrigin ?? resumeSeconds)")
                && !player.contains(".resumeOrigin(avSurfaceResumeOrigin ?? resumeSeconds)")
                && !player.contains("?? (hasStartedPlaying ? currentTime : resumeSeconds)"),
            "no surface or asset check falls back to the launch resume after an advance"
        )

        // The first-frame line names the framed load's own requested start. It printed the launch resume, so
        // every advanced episode logged the launch episode's offset (2026-12-13: E17 logged resume=865.031s
        // while it started at 0).
        let firstFrame = region(player, from: "format: \"first frame position=%.3fs", to: "autoSkipDelaySeconds > 0")
        expect(
            firstFrame.contains("avSurfaceResumeOrigin ?? episodeResumeOrigin")
                && !firstFrame.contains("resumeSeconds,"),
            "the first-frame line prints the issued load's requested start, not the launch resume"
        )

        // Release diagnostics that time the next episode's open (2026-12-13: an advance took 7.1 s on a Mac,
        // 6.7 s of it between loadfile and FILE_LOADED, and no line said where the time went).
        let controller = source(root, "app/Sources/Player/MPVMetalViewController.swift")
        let models = source(root, "app/SourcesShared/CoreModels.swift")
        let shared = source(root, "app/SourcesShared/BingeHandoffLog.swift")
        let snapshot = source(root, "app/Sources/Player/MPVDemuxerCacheSnapshot.swift")
        expect(!controller.isEmpty && !models.isEmpty && !snapshot.isEmpty, "the controller sources are readable")
        expect(models.contains("var diagnosticLabel: String {"), "a load token has a short diagnostic label")
        expect(shared.contains("static let recorder = BingeHandoffRecorder<PlayerLoadToken>(")
                   && shared.contains("DiagnosticsLog.log(\"binge\""),
               "one shared handoff recorder writes to the always-on binge channel")
        expect(controller.contains("private nonisolated var narratesLoadDiagnostics: Bool {")
                   && controller.contains("ownsSharedProbeState && !startMuted"),
               "only the real playback surface narrates load timing; trailers and muted previews stay quiet")
        let loadCommand = region(controller, from: "let commandResult = commandReturningNode(\"loadfile\"",
                                 to: "/// Decode only the command result map promised by mpv")
        expect(precedes(loadCommand, "if commandResult >= 0 {", "PlayerLoadDiagnostics.issuedLine(")
                   && loadCommand.contains("token: issuedToken.diagnosticLabel")
                   && loadCommand.contains("entryID: entryID")
                   && loadCommand.contains("kind: PlayerLoadTransportKind.classify(playURL, resolvedFinal: finalTransportOrigin != nil)")
                   && loadCommand.contains("url: playURL, start: loadStart")
                   && loadCommand.contains("BingeHandoff.recorder.mark(.loadfile, owner: issuedToken)")
                   && loadCommand.contains("$0.loadfileIssue = MPVLoadfileIssue("),
               "an accepted loadfile logs its token, entry, transport, redacted host and start, and stamps its time")
        let startFile = region(controller, from: "case MPV_EVENT_START_FILE:", to: "case MPV_EVENT_FILE_LOADED:")
        expect(precedes(startFile, "self.bindStartFile(entryID: start.playlist_entry_id)", "self.narrateStartFile(entryID: start.playlist_entry_id)"),
               "START_FILE is narrated after its entry is bound")
        let narrateStart = region(controller, from: "private nonisolated func narrateStartFile(entryID: Int64)", to: "private nonisolated func narrateOpenStats(")
        expect(narrateStart.contains("PlayerLoadDiagnostics.startFileLine(")
                   && narrateStart.contains("BingeHandoff.recorder.mark(.startFile, owner: token)")
                   && narrateStart.contains("DiagnosticsLog.log(\"player\""),
               "the start-file line and mark name the bound load")
        let fileLoaded = region(controller, from: "case MPV_EVENT_FILE_LOADED:", to: "self.probeEnhancementLayer(handle: handle)")
        expect(fileLoaded.contains("self.narrateOpenStats(loadToken: loadedToken, handle: handle)"),
               "FILE_LOADED narrates the open stats of the loaded token")
        let openStats = region(controller, from: "private nonisolated func narrateOpenStats(", to: "private nonisolated func loadToken(forEntryID")
        expect(openStats.contains("self.getString(\"file-format\", handle: handle)")
                   && openStats.contains("MPVDemuxerCacheSnapshot.read(from: handle).integer(\"debug-byte-level-seeks\")")
                   && openStats.contains("PlayerLoadDiagnostics.openStatsLine(")
                   && openStats.contains("BingeHandoff.recorder.mark(.loaded, owner: loadToken)")
                   && openStats.contains("DiagnosticsLog.log(\"player\""),
               "open stats carry the demuxer, the open time from loadfile and the byte-level seek count")
        let byteCounters = region(snapshot, from: "case \"raw-input-rate\" where includeMeterData,", to: "case \"debug-seeking\":")
        expect(byteCounters.contains("\"fw-bytes\", \"debug-low-level-seeks\", \"debug-byte-level-seeks\":")
                   && byteCounters.contains("value.format == MPV_FORMAT_INT64, value.u.int64 >= 0")
                   && byteCounters.contains("Int(exactly: value.u.int64) { integers[key] = integer }"),
               "the cache snapshot reads the byte-level seek counter")
        let audio = region(controller, from: "private nonisolated func pollNegotiatedAudio(", to: "private nonisolated func checkError(")
        expect(precedes(audio, "let ao = self.getString(\"current-ao\")", "if ao != nil { BingeHandoff.recorder.mark(.audio, owner: loadToken) }"),
               "the first open audio output marks the handoff's audio")

        let eof = region(player, from: "} else if canNextEpisode, !skipEditActive {", to: "} else if hasNext, !skipEditActive {")
        let advance = region(player, from: "private func advanceToAiredEpisode(", to: "\n    }\n")
        expect(precedes(eof, "let nextID = automaticEpisodeRoute.target", "advanceToAiredEpisode(nextID)")
               && precedes(advance, "presentStillWatching(pendingNext: nextID)", "return false")
               && precedes(advance, "return false", "BingeHandoff.recorder.armAtEOF()")
               && precedes(advance, "BingeHandoff.recorder.armAtEOF()", "goToEpisode(nextID, autoAdvance: true)"),
               "an end-of-episode auto-advance arms the handoff summary after the still-watching prompt")
        let bind = region(player, from: "if let issuedToken, pendingAdvance != nil {", to: "return issuedToken")
        expect(bind.contains("BingeHandoff.recorder.bind(owner: issuedToken, transport: opensFinalTransport ? .final : .addon)"),
               "an issued advance load binds the handoff with the transport it opened")
        let frame = region(player, from: "format: \"first frame position=%.3fs", to: "hasStartedPlaying = true\n")
        expect(frame.contains("BingeHandoff.recorder.mark(.frame, owner: event.loadToken)")
                   && frame.contains("scheduleBingeHandoffFinish(owner: event.loadToken)"),
               "the first frame marks the handoff and schedules its deadline")
        let finish = region(player, from: "private func scheduleBingeHandoffFinish(owner: PlayerLoadToken)", to: "\n    }\n")
        expect(finish.contains("DispatchQueue.main.asyncAfter(") && finish.contains("BingeHandoff.recorder.finish(owner: owner)"),
               "a lane without an audio mark still writes its handoff line")

        // The HTTP warm result of every prepare and rewarm.
        let preparer = source(root, "app/SourcesiOS/iOSNextEpisodePreparer.swift")
        expect(preparer.contains("let warmKind = request.nearCredits ? \"refresh\" : \"rewarm\"")
                   && preparer.contains("\"next prepare warm kind=\\(warmKind) target=")
                   && preparer.contains("\"next prepare warm kind=prepare target=")
                   && preparer.components(separatedBy: "receipt.logFields").count == 3,
               "iOS and macOS log the receipt of the prepare warm, the rewarm and the near-credits refresh")
        let tv = source(root, "app/SourcesTV/TVPlayerView.swift")
        let phoneCard = region(player, from: "private func playDisplayedNextEpisode()", to: "private func automaticReleaseDate(")
        expect(phoneCard.contains("if route.skipsEpisodes { goToEpisode(id, autoAdvance: true) }")
               && phoneCard.contains("else { requestManualEpisodeNavigation(.next) }"),
               "the phone and Mac Up Next card uses Next even when skipping episodes")
        expect(player.contains("selected: ep.id == curMeta?.videoId) { goToEpisode(ep.id) }"),
               "the phone and Mac episode row is a pick")
        expect(tv.contains("isSelected: ep.id == curMeta?.videoId) {\n                    play(episode: ep)\n"),
               "the TV episode row is a pick")
        expect(tv.contains("return play(episode: allEpisodes[next], origin: .automatic)"),
               "TV boundary advance uses the automatic route")
        for (name, view) in [("iOS and macOS", player), ("tvOS", tv)] {
            let card = region(view, from: "case .episode(let target):", to: "case .title(let destination):")
            let pick = name == "tvOS" ? "play(episode: video)" : "goToEpisode(target)"
            expect(card.contains("closePlayerBrowser()\n            \(pick)\n"),
                   "\(name) browser episode card is a pick")
            let seen = region(view, from: "if pendingAdvance == nil, assetSanityDeferredStartToken == loadToken,",
                              to: "let firstStart = firstFrameCover.revealedMedia")
            expect(seen.contains("assetSanityAttempt.isAccepted(owner: loadToken) {")
                   && seen.contains("coordinator.player?.activeLoadToken == loadToken, playbackMutationTarget.stillOwnsCurrentContext(core: core),")
                   && seen.contains("let id = curMeta?.videoId, !episodeStart.resumesOnNext(id) {\n                episodeStart.firstFrame(id)\n            }"),
                   "\(name) records a visit on an accepted first frame for the active viewer")
            let stay = region(view, from: "private func keepMountedEpisode(", to: "private func resumePendingPick(")
            expect(stay.contains("!hasUncommittedIssuedMedia, !loadFailed")
                   && stay.contains("owner == committedLoadToken")
                   && precedes(stay, "invalidateEpisodeResolution()", "pendingAdvance = nil")
                   && stay.contains("if completedEpisodeLoad == owner, endedEpisodeLoad == owner")
                   && stay.contains("retryLoad(replayingEpisode: true)"),
                   "\(name) keeps a live pick, cancels an unissued change and reloads a finished episode")
            if name == "tvOS" {
                let tick = region(view, from: "// Attribution gate (binge-desync fix): this ~20s", to: "// ~60s in")
                expect(precedes(tick, "admittedProgressPosition(d, owner: event.loadToken) != nil", "core.reportProgress("),
                       "periodic saves cannot undo Skip Credits while Next is still loading")
                let scrub = region(view, from: "private func commitScrub()", to: "private func commitScrubIfNeeded()")
                expect(precedes(scrub, "completedEpisodeLoad == owner && markedWatched", "core.reportProgress("),
                       "a scrub at the end cannot undo a completed episode")
            } else {
                let seek = region(view, from: "private func reportSeek(", to: "lastReported = target")
                expect(precedes(seek, "completedEpisodeLoad == owner, markedWatched", "onSeek(target"),
                       "a seek at the end cannot undo a completed episode")
            }
            let reload = region(view, from: "private func retryLoad(", to: "startLoadTimeout()")
            expect(reload.contains("replayingEpisode ? 0 :")
                   && precedes(reload, "pendingAdvance?.url = replacementURL", "playbackSessionID = UUID().uuidString"),
                   "\(name) gives a replay a new session only after the player takes the file")
            let route = region(view, from: name == "tvOS" ? "private func play(episode v:" : "private func goToEpisode(",
                               to: "private func commitPendingAdvanceOnFirstFrame(")
            expect(route.contains("keepMountedEpisode(")
                   && route.contains("sourceMeta")
                   && route.contains("expectSelectedEpisode(from: sourceMeta")
                   && route.contains("currentVideoID: sourceMeta")
                   && route.contains("currentURL: curURL, targetURL:"),
                   "\(name) verifies the outgoing pick against the issued file while the old label is visible")
            let jump = region(view, from: "private func handleDeferredResumeUserSeek(", to: "trackerAttempt.cancel()")
            expect(precedes(jump, "(coordinator.player as? MPVMetalViewController)?.hasOpenFile != false,", "completedEpisodeLoad = nil"),
                   "\(name) forgets an ended episode only while its file is still open")
            let close = name == "tvOS" ? "withAnimation { showOptions = false }" : "withAnimation { panel = nil }"
            let target = name == "tvOS" ? "v.id" : "videoId"
            expect(precedes(stay, close, "clearPendingManualEpisodeNavigation(reason: \"keeping current episode\")"),
                   "\(name) closes the list when the running episode is picked")
            expect(route.contains("let sourceMeta = opening?.issued == true && opening?.meta.videoId != \(target)")
                   && !route.contains("!advancesEpisode && opening?.issued == true"),
                   "\(name) compares a pick of any other episode with the file that is opening")
            expect(route.contains("held.") && precedes(route, "held.", "restoreSupersededAdvance()"),
                   "\(name) gives an opening file back when its episode is picked again")
            if name == "tvOS" {
                expect(stay.contains("hasStartedPlaying || pendingAdvance == nil"),
                       "tvOS keeps the running episode while its own file is still opening")
                let startClock = region(view, from: "private func beginEpisodeSearchClock()", to: "private var isReplacingDeadLink:")
                let beforeClock = region(route, from: "private func play(episode v:", to: "beginEpisodeSearchClock()")
                expect(beforeClock.contains("keepMountedEpisode(v.id) { return true }")
                       && !beforeClock.contains("playbackDeadlineClock.setPaused(false")
                       && precedes(startClock, "pauseBeforePick = playbackDeadlineClock.isPaused", "playbackDeadlineClock.setPaused(false"),
                       "tvOS keeps the viewer's pause when the running episode is picked")
                expect(route.contains("(openingRetry != nil && curURL != u) || EpisodePlaybackIdentity.canIssueEpisodeSwitch("),
                       "tvOS opens the next copy of an episode when its first copy is dead")
            } else {
                expect(route.contains("episodeResolveGeneration == nil, !loadFailed, !hasStartedPlaying,"),
                       "\(name) keeps the running episode while its own file is still opening")
            }
            let declinedStart = region(view, from: "guard ownsRelease,", to: "episode advance declined reason=")
            let busy = name == "tvOS" ? "pending.meta.videoId != v.id" : "activeID != videoId"
            expect(precedes(declinedStart, busy, "episodeStart = previousStart")
                   && precedes(declinedStart, "episodeStart = previousStart", "return false"),
                   "\(name) rolls back only for a different live request so Retry remembers the refused start")
            let manual = region(view, from: "private func chooseManualEpisodeSource(", to: "private func episodeEndPreview(")
            expect(precedes(declinedStart, busy, "if !ownsRelease, advancesEpisode,")
                   && declinedStart.contains("resolutionBudget.origin == .manual")
                   && precedes(declinedStart, "return chooseManualEpisodeSource(", "failedEpisodeResolution")
                   && manual.contains("allowsWholeEpisodeChoices") && manual.contains("episodeHasAired(")
                   && manual.contains("callbackBelongsToCommittedMedia(owner)") && manual.contains("ticket.manualSourceIndex(")
                   && manual.contains("ticket.sourceRequest(") && manual.contains("request.admits(")
                   && precedes(manual, "chooseEpisodeSources?(request) == true", "leavePlayback()")
                   && !manual.contains("presentTerminalLoadFailure()"),
                   "\(name) a manual episode without a known release can leave only for its accepted source page")
            if name != "tvOS" {
                let unavailable = region(route, from: "resolverRoute != nil else", to: "loadFailed = false")
                expect(unavailable.contains("!playbackExited, advancesEpisode, !autoAdvance, requestedOrigin == .manual")
                       && unavailable.contains("episodeResolutionTargetVideoID == nil")
                       && unavailable.contains("return chooseManualEpisodeSource(videoId)"),
                       "Missing metadata resolver offers the selected episode only on a manual request")
            }
            let repick = region(view, from: "private func resumePendingPick(", to: "pendingAdvance?.resumeEpisode = true")
            expect(repick.contains("resumingPendingPick: true")
                   && view.contains("(!pending.issued || resumingPendingPick)")
                   && (name == "tvOS" || view.contains("resumingPendingPick: resumingPendingPick")),
                   "\(name) forwards the audio hint when moving an opening file to its saved position")
            let issue = region(view, from: "private func loadIntoPlayer(", to: "return issuedToken")
            let accepted = region(issue, from: "if let issuedToken, pendingAdvance != nil {", to: "} else if let issuedToken {")
            expect(accepted.contains("pendingAdvance?.loadToken = issuedToken")
                   && accepted.contains("pendingAdvance?.issued = true")
                   && accepted.contains("pendingAdvance?.terminal = false")
                   && issue.components(separatedBy: "pendingAdvance?.loadToken =").count == 2
                   && !issue.contains("pendingAdvance?.issued = issuedToken != nil"),
                   "A rejected retry on \(name) keeps the pending episode and its token")
            let change = region(view, from: "private func switchStream(", to: "pendingAdvance?.loadToken = issuedToken")
            let refusal = region(change, from: "guard let issuedToken else {", to: "presentTerminalLoadFailure()")
            expect(precedes(refusal, "if restoreSupersededAdvance()", "canRetryMountedFile(")
                   && refusal.contains("pendingURL: previous.url, mountedURL: curURL")
                   && precedes(refusal, "previous.terminal = true", "pendingAdvance = previous"),
                   "A refused source switch on \(name) retains the failed incoming file without reviving it")
        }
        expect(tv.contains("\"preload warm receipt target=") && tv.contains("receipt.logFields"),
               "tvOS logs the receipt of its next-episode warm")

        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILED \(failed) of \(passed + failed) checks")
        if failed > 0 { exit(1) }
    }
}
