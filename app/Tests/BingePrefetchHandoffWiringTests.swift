import Foundation

// Source contracts for the libmpv prefetch handoff. The mpv controller and PlayerScreen cannot compile
// standalone, so these checks read the production files: where the controller arms, observes the end of the
// file, orders the replace and the option writes, funnels every cap write through the arm-aware clamp, and
// where the player arms, disarms and reuses the frozen URL.
//
// Run: scripts/test-binge-prefetch-handoff.sh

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

private func count(_ text: String, _ needle: String) -> Int {
    text.components(separatedBy: needle).count - 1
}

@main
private enum BingePrefetchHandoffWiringTests {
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
        let controller = source(root, "app/Sources/Player/MPVMetalViewController.swift")
        let player = source(root, "app/Sources/PlayerScreen.swift")
        let snapshot = source(root, "app/Sources/Player/MPVDemuxerCacheSnapshot.swift")
        let remote = source(root, "app/SourcesShared/RemoteConfig.swift")
        let policy = source(root, "app/SourcesShared/PreparedEpisodeRetentionPolicy.swift")
        let android = source(root, "android/app/src/main/kotlin/com/vortx/android/config/RemoteConfig.kt")
        let androidHandoff = source(root, "android/app/src/main/kotlin/com/vortx/android/player/BingePrefetchHandoff.kt")
        let tv = source(root, "app/SourcesTV/TVPlayerView.swift")
        expect(!controller.isEmpty && !player.isEmpty && !snapshot.isEmpty, "the production sources were read")

        // MARK: Controller

        expect(controller.contains("\"eof-reached\", MPV_FORMAT_FLAG"),
               "the controller observes eof-reached, which keep-open turns into the only end-of-file signal")
        expect(controller.contains("BingePrefetchConfig.capBytes(for: .current)"),
               "the prefetch cap is the platform's (Mac 128 MiB, iPhone and iPad 64 MiB)")
        expect(controller.contains("func armBingePrefetch(") && controller.contains("func disarmBingePrefetch("),
               "the controller exposes arm and disarm")
        expect(controller.contains("PlayerMediaRequestIdentity.identity(for:"),
               "arming compares the next file's request identity with the applied one")

        let loadFile = region(controller, from: "    private func loadFile(", to: "    private func configureLiveMode(")
        expect(!loadFile.isEmpty, "the private loadFile body was found")
        expect(precedes(loadFile, "commandReturningNode(\"loadfile\"", "completeBingePrefetchReplace("),
               "the same-URL replace is issued FIRST")
        expect(precedes(loadFile, "completeBingePrefetchReplace(", "writeDemuxerMaxBytes(appliedCap)"),
               "keep-open and the playlist prefetch go off before the new file's cap is written")
        for option in ["demuxer-lavf", "demuxer-mkv", "\"demuxer\""] {
            expect(!loadFile.contains(option),
                   "loadFile writes no UPDATE_DEMUXER option (\(option)) that would drop a finished prefetch")
        }
        let liveMode = region(controller, from: "    private func configureLiveMode(", to: "    private func armDiskCacheReadaheadRamp(")
        expect(liveMode.contains("guard configuredLiveMode != live else { return }"),
               "configureLiveMode stays idempotent, so its demuxer-lavf-o write never repeats per load")

        expect(count(controller, "setString(\"demuxer-max-bytes\"") == 0
               && count(controller, "mpv_set_property_string(mpv, \"demuxer-max-bytes\"") == 0,
               "every runtime cap write goes through the arm-aware writeDemuxerMaxBytes")
        let capWrite = region(controller, from: "    private func writeDemuxerMaxBytes(", to: "\n    }\n")
        expect(capWrite.contains("setString(Self.demuxerMaxBytesOption, bingePrefetch.demuxerMaxBytesValue(requested: requested))"),
               "writeDemuxerMaxBytes sends the handoff's value: the prefetch cap or the shared cap while bounded")
        let arm = region(controller, from: "    func armBingePrefetch(", to: "\n    }\n")
        expect(arm.contains("diskCacheArmed: diskCacheOnDiskArmed"),
               "a core with cache-on-disk armed never arms (the byte cap would not bound the prefetch)")
        let observer = region(controller, from: "case \"eof-reached\":", to: "case MPVProperty.trackList")
        expect(observer.contains("let flag = UnsafePointer<Int32>(OpaquePointer(property.data))?.pointee")
                   && observer.contains("synthesizeKeptOpenEOF(owner: owner, flag: flag, seekEvidence: evidence)")
                   && !observer.contains("== 1"),
               "the eof-reached observer hands mpv's raw flag to the pure kept-open decision")
        let cacheSample = region(controller, from: "    private func observeBingePrefetchCache(", to: "\n    }\n")
        expect(cacheSample.contains("bingePrefetch.observeCache(owner: owner, demuxerEOF: MPVDemuxerCacheSnapshot.read(from: mpv).flag(\"eof\"))"),
               "the cache sample hands the raw eof flag to the handoff")
        let seek = region(controller, from: "    private func seekLeavesPrefetchCache(", to: "\n    }\n")
        expect(seek.contains("bingePrefetch.observeSeek(target: target, cachedStart: MPVDemuxerCacheSnapshot.read(from: mpv).double(\"seekable-start\"))"),
               "a seek hands its target and the cached start to the handoff, which decides whether it left the cache")

        let endFile = region(controller, from: "case MPV_EVENT_END_FILE:", to: "case MPV_EVENT_SHUTDOWN:")
        expect(precedes(endFile, "MPV_END_FILE_REASON_EOF", "claimEndOfFile(loadToken)"),
               "a real END_FILE eof is deduped per load")
        expect(controller.contains("func synthesizeKeptOpenEOF(") && controller.contains("private var bingeEOFDedupe = MPVEOFDedupe<PlayerLoadToken>()")
                   && controller.contains("bingeEOFDedupe.claim(owner)"),
               "eof-reached on the kept-open file runs through the same dedupe as the real END_FILE")
        let synth = region(controller, from: "func synthesizeKeptOpenEOF(", to: "\n    }\n")
        expect(synth.contains("bingeEOFDedupe.keptOpenEnd(flag: flag, keptOpenOwner: bingePrefetch.armed?.owner")
                   && synth.contains("activeOwner: mpv == nil ? nil : activeLoadToken")
                   && synth.contains("acceptsCurrentTerminalSeekEvent(seekEvidence, owner: owner)"),
               "the kept-open end is decided by the pure dedupe from the raw flag, the arm and the active load")
        expect(precedes(synth, "case .disarm:", "disarmBingePrefetch(owner: owner, reason: \"eof-unaccepted\")")
                   && precedes(synth, "case .end:", "handleEndFileEOF(loadToken: owner, seekEvidence: seekEvidence)"),
               "the synthesized end of file reuses handleEndFileEOF (premature reopen policy unchanged)")
        // The kept-open end has no route of its own: it reaches the players as the same endFileEof that mpv's
        // END_FILE eof posts, so the premature-end guard (issue 223) runs on it first.
        expect(!synth.contains("playDelegate") && !synth.contains("emitEndFileEOF(") && !synth.contains("propertyChange("),
               "the kept-open end never posts around handleEndFileEOF")
        let handleEOF = region(controller, from: "    private func handleEndFileEOF(", to: "\n    }\n")
        expect(handleEOF.contains("emitEndFileEOF(loadToken: loadToken, seekEvidence: seekEvidence)"),
               "handleEndFileEOF ends a file it does not reopen through emitEndFileEOF")
        let emitEOF = region(controller, from: "    private func emitEndFileEOF(", to: "\n    }\n")
        expect(count(emitEOF, "propertyName:") == 1 && emitEOF.contains("propertyName: MPVProperty.endFileEof,"),
               "emitEndFileEOF posts exactly the endFileEof the players guard")
        expect(precedes(endFile, "claimEndOfFile(loadToken)", "handleEndFileEOF(loadToken: loadToken"),
               "mpv's own END_FILE eof runs through the same handleEndFileEOF")
        // While the prefetch keeps the file open, mpv's own seek to its end (no frame on screen) reads the
        // duration; that sample must never reach progress or the premature-end guard.
        let emitter = region(controller, from: "    private nonisolated func emit(", to: "\n    }\n")
        expect(precedes(emitter, "self.deliversKeptOpenPosition(position.seconds, evidence: evidence, owner: capturedToken)",
                        "self.playDelegate?.propertyChange("),
               "every time-pos sample passes the kept-open rule before the player sees it")
        let keptOpenPosition = region(controller, from: "    private func deliversKeptOpenPosition(", to: "\n    }\n")
        expect(keptOpenPosition.contains("guard bingePrefetch.keepsOpen(owner: owner) else { return true }")
                   && keptOpenPosition.contains("MPVKeptOpenPositionPolicy.delivers(keptOpen: true, evidence: evidence, lastCommandGeneration: command,")
                   && keptOpenPosition.contains("position: seconds, duration: getDouble(MPVProperty.duration))"),
               "the rule reads the arm, the last accepted seek command, the sample and the file's duration")
        expect(precedes(keptOpenPosition, "loadTokenLock.lock()", "seekSettlement.lastAcceptedCommandGeneration")
                   && precedes(keptOpenPosition, "seekSettlement.lastAcceptedCommandGeneration", "loadTokenLock.unlock()"),
               "the command generation is read under the lock that orders command admission and dequeue")
        expect(controller.contains("bingePrefetch.unexpectedAdvance(startedEntryID:"),
               "START_FILE of the appended entry that the app never replaced into is removed")
        let stop = region(controller, from: "    func stop() {", to: "\n    }\n")
        expect(stop.contains("resetBingePrefetch("), "core destroy forgets the arm")
        expect(controller.contains("seekLeavesPrefetchCache("),
               "a backward seek out of cache restores the cap while bounded")
        expect(controller.contains("bingePrefetch.observeCache(owner:"),
               "the demuxer's cache EOF lowers the cap")
        expect(controller.contains("BingeHandoff.recorder.notePrefetch("),
               "the handoff line gets used, missed or not-armed")

        expect(snapshot.contains("\"eof\""), "the demuxer cache snapshot reads the cache node's eof flag")

        // MARK: Player

        expect(player.contains("armBingePrefetchIfEligible("), "PlayerScreen arms from the playback tick")
        let playerArm = region(player, from: "    private func armBingePrefetchIfEligible(", to: "\n    }\n")
        expect(playerArm.contains("BingePrefetchArmGate.hold("), "arming goes through the pure gate")
        expect(playerArm.contains("BingePrefetchArmGate.stillWatchingDue("), "arming mirrors the still-watching count")
        expect(playerArm.contains("transportSettled: nextEpisodeAttemptPolicy.isTransportSettled("),
               "arming waits for the last rewarm or refresh")
        expect(playerArm.contains("let advanceIdle = episodeAdvanceInFlightTarget == nil")
                   && playerArm.contains("advanceInFlight: !advanceIdle,"), "arming never races an advance")
        expect(playerArm.contains("autoplayAdvances: BingeEpisodeEndRoute.route(endState) == .nextEpisode,"),
               "arming asks the same end-of-episode route the end-of-file branch takes")
        for field in ["sleepAtEpisodeEnd: sleepAtEpisodeEnd", "upNextSuppressed: upNextSuppressed",
                      "skipEditActive: skipEditActive", "PlaybackTitleQueue.shared.ownsActive(playbackQueueToken",
                      "downloadedEpisode: downloadedPlayback != nil && isEpisodePlaybackContext",
                      "nextEpisodeAvailable: canNextEpisode", "playbackExited: playbackExited"] {
            expect(playerArm.contains(field), "the arm's end state reads \(field)")
        }
        expect(playerArm.contains("resolvedAt: finalTransport == nil ? nil : prepared.transport?.resolvedAt"),
               "the arm record keeps the frozen final URL's capture time for its age limit")

        let eof = region(player, from: "        case MPVProperty.endFileEof:", to: "        default: break")
        expect(precedes(eof, "defer", "disarmBingePrefetch("),
               "every end-of-episode branch that does not advance disarms")
        // The whole guard, its early return included: a guard that runs and falls through would still reach every
        // watched, scrobble and advance effect below.
        let premature = "if let loadToken, rejectPrematureEOFIfNeeded(loadToken: loadToken,\n"
            + "                seekEOF: data as? SeekEOFRecoveryExhaustion) { return }"
        expect(count(eof, premature) == 1 && precedes(eof, "defer {", premature),
               "the premature-end guard runs once and returns, after the disarm is in place, so a premature end disarms")
        for effect in ["terminalAction(for: loadToken, kind: .eof)", "core.markPlaybackWatched(",
                       "ScrobbleCoordinator.shared.playbackStopped(",
                       "keepsBingePrefetch = advanceToAiredEpisode(nextID)",
                       "onNext()"] {
            expect(precedes(eof, premature, effect),
                   "the premature-end guard runs before \(effect) on every end, the kept-open one included")
        }
        expect(eof.contains("var keepsBingePrefetch = false\n"), "an end of file disarms unless it advances")
        let handoff = region(player, from: "private func advanceToAiredEpisode(", to: "\n    }\n")
        expect(count(eof, "keepsBingePrefetch = advanceToAiredEpisode(nextID)") == 2
                   && precedes(handoff, "let issued = goToEpisode(nextID, autoAdvance: true)", "return issued")
                   && !eof.contains("keepsBingePrefetch = true"),
               "a refused auto-advance must disarm the outgoing prefetch")
        expect(tv.contains("return playNext()") && tv.contains("return play(episode: allEpisodes[next], origin: .automatic)")
                   && !tv.contains("playNext()\n                return true"),
               "Apple TV also propagates a refused advance to the EOF disarm")
        expect(player.contains("BingePrefetchArmRecord.advanceTransport(\n                bingePrefetchArm,"
                               + " reusableURL: (coordinator.player as? MPVMetalViewController)?.bingePrefetchReusableURL,")
                   && player.contains("episodeID: es.meta.videoId, sourceURL: es.url, now: Date(), adopt: adoptTransport)"),
               "the advance opens the frozen armed URL only while mpv can still reuse it and it is fresh")
        let endFileError = region(player, from: "case MPVProperty.endFileError:", to: "case MPVProperty.endFileEof:")
        expect(endFileError.contains(
            "if finalTransportFallback.takeFallback(failedOwner: loadToken, hasStartedPlaying: hasStartedPlaying) {"),
               "a final URL that fails before its first frame takes its one add-on link reopen")

        // MARK: Apple TV

        let tvArm = region(tv, from: "    private func armBingePrefetchIfEligible(", to: "\n    }\n")
        expect(tvArm.contains("autoplayAdvances: BingeEpisodeEndRoute.route(endState) == .nextEpisode,")
                   && tvArm.contains("nextEpisodeAvailable: hasNextEpisode")
                   && tvArm.contains("sleepAtEpisodeEnd: sleepAtEpisodeEnd, upNextSuppressed: upNextSuppressed"),
               "Apple TV arms on the same end-of-episode route as its autoAdvance")
        expect(tvArm.contains("advanceInFlight: pendingAdvance != nil,")
                   && tvArm.contains("transportSettled: preloadPolicy.isReady(for: target)"),
               "Apple TV arming never races an advance and waits for its refresh")
        expect(tvArm.contains("resolvedAt: finalTransport == nil ? nil : pre.transport?.resolvedAt"),
               "the Apple TV arm record keeps the frozen final URL's capture time")
        expect(tv.contains("guard !autoAdvanceDecision() else { return }\n        (coordinator.player as? MPVMetalViewController)?.disarmBingePrefetch("),
               "every Apple TV end that does not hand off to playNext disarms")
        expect(tv.contains("BingePrefetchArmRecord.advanceTransport(\n                    bingePrefetchArm,"
                           + " reusableURL: (coordinator.player as? MPVMetalViewController)?.bingePrefetchReusableURL,"),
               "the Apple TV advance reuses the frozen URL only while mpv can and it is fresh")
        let tvEOF = region(tv, from: "        case MPVProperty.endFileEof:", to: "        default: break")
        let park = region(tvEOF, from: "let endedWhilePlaying =", to: "autoAdvance()")
        expect(park.contains("coordinator.player is AVPlayerEngineController")
               && park.contains("(isEpisodePlaybackContext || completionEvidence.holdsEndSeekProgress(owner: loadToken))")
               && park.contains("&& allowsWholeEpisodeChoices &&")
               && park.contains("!playbackDeadlineClock.isPaused") && park.contains("watchPartyScenePhase == .active")
               && precedes(park, "if isPaused && !endedWhilePlaying", "pendingBoundaryAdvanceAfterPlay = true"),
               "a final AV rate-zero echo must not strand an episode or film end seek, or cancel a viewer pause")
        for (host, route, advance) in [(player, eof, "keepsBingePrefetch = advanceToAiredEpisode(nextID)"),
                                       (tv, tvEOF, "if !autoAdvanceDecision()")] {
            let closing = region(host, from: "private func takeClosingEpisode(", to: "\n    }\n")
            let short = region(route, from: "!(data is SeekEOFRecoveryExhaustion)", to: "if let loadToken, rejectPrematureEOFIfNeeded(")
            expect(precedes(short, "takeClosingEpisode(loadToken: loadToken)", advance)
                && precedes(short, advance, "return") && !short.contains("markPlaybackWatched(")
                && !short.contains("playbackStopped("),
                "only a claimed short tail may hand off before completion, and it must return")
            let jump = "completionEvidence.takeEndSeek("
            for required in ["allowsWholeEpisodeChoices", "!playbackDeadlineClock.isPaused", "!sleepAtEpisodeEnd",
                             "!upNextSuppressed", "episodeEndAutoplay", "kind: .error) == .handleCommitted",
                             "assetSanityAttempt.isAccepted", "episodeHasAired(target)", "automaticHistoryDuration(owner: loadToken)"] {
                expect(precedes(closing, required, jump), "viewer end jump must check \(required) before advancing")
            }
            let hold = region(host, from: "private func holdsSeekProgress(", to: "\n    }\n")
            let save = region(host, from: "private func admittedProgressPosition(", to: "\n    }\n")
            let stop = region(host, from: "private func admittedStopPosition(", to: "\n    }\n")
            expect(hold.contains("completionEvidence.holdsEndSeekProgress(owner: owner)") &&
                   [save, stop].allSatisfy { $0.contains("if holdsSeekProgress(owner) { return nil }") },
                   "progress and stop saves withhold an unlanded seek even when the engine has no preview gate")
            let command = region(host, from: "private func issueSeek(", to: "\n    }\n")
            expect(precedes(command, "completionEvidence.noteSeek(", "coordinator.player?.seekExactly(")
                   && precedes(closing, jump, "!holdsSeekProgress(loadToken)"),
                   "a jump is bound before dispatch and may end before its position settles")
            for required in ["allowsWholeEpisodeChoices", "!isPaused", "!sleepAtEpisodeEnd", "!upNextSuppressed",
                             "episodeEndAutoplay", "kind: .error) == .handleCommitted", "!holdsSeekProgress(loadToken)",
                             "assetSanityAttempt.isAccepted", "!skipTimeline.holdsAdvance", "episodeHasAired(target)",
                             "automaticHistoryDuration(owner: loadToken)", "episodeFileTailReached("] {
                expect(precedes(closing, required, "completionEvidence.takeClosingEpisode("),
                       "short tail must check \(required) before advancing")
            }
        }
        let tvPremature = "if let loadToken, rejectPrematureEOFIfNeeded(loadToken: loadToken,\n"
            + "                seekEOF: data as? SeekEOFRecoveryExhaustion) { return }"
        expect(count(tvEOF, tvPremature) == 1, "Apple TV guards its end of file once and returns on a premature end")
        for effect in ["terminalAction(for: loadToken, kind: .eof)", "core.markPlaybackWatched(",
                       "ScrobbleCoordinator.shared.playbackStopped(", "autoAdvance()"] {
            expect(precedes(tvEOF, tvPremature, effect), "Apple TV's premature-end guard runs before \(effect)")
        }
        let tvRejection = region(tv, from: "    private func rejectPrematureEOFIfNeeded(", to: "\n    }\n")
        let tvEarly = region(tvRejection, from: "case let .premature(position, duration):", to: "if let seekEOF,")
        expect(tvEarly.contains(".disarmBingePrefetch(owner: loadToken,") && tvEarly.contains("bingePrefetchArm = nil"),
               "Apple TV drops the rejected load's prefetch and frozen URL before either recovery path")
        let tvEndFileError = region(tv, from: "case MPVProperty.endFileError:", to: "case MPVProperty.endFileEof:")
        expect(tvEndFileError.contains(
            "if finalTransportFallback.takeFallback(failedOwner: loadToken, hasStartedPlaying: hasStartedPlaying) {"),
               "Apple TV takes the same one add-on link reopen")

        // MARK: Policy, remote switch, parity

        expect(policy.contains("func isTransportSettled("), "the attempt policy says when the final URL settles")
        expect(remote.contains("let bingePrefetchHandoff: Bool?") && remote.contains("put(\"bingePrefetchHandoff\""),
               "Apple RemoteConfig decodes the switch")
        expect(android.contains("FEATURE_BINGE_PREFETCH_HANDOFF"),
               "Android carries its own baked switch, with why it is off")
        // Apple TV turns on only by a remote true of Apple's key. Android's libmpv has no kept-open position rule
        // (MPVKeptOpenPositionPolicy), so that remote true must not reach it: Android reads a key of its own.
        expect(androidHandoff.contains("const val REMOTE_CONFIG_KEY = \"bingePrefetchHandoffAndroid\""),
               "Android's switch is its own key, never Apple's")
        expect(tv.contains("BingePrefetchConfig"),
               "Apple TV reads the same switch (baked off)")

        print("BingePrefetchHandoffWiringTests: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
