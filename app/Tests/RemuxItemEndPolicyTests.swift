// Executable contract for AVPlayer's remux-item end notification.
//
//   xcrun swiftc -strict-concurrency=complete -warnings-as-errors \
//     -o /tmp/remux-item-end-policy-test \
//     app/Sources/Player/VortXRemuxBuffer.swift \
//     app/Sources/Player/AudioLanguagePolicy.swift \
//     app/Sources/Player/MultiAudioPolicy.swift \
//     app/Tests/RemuxItemEndPolicyTests.swift && \
//     /tmp/remux-item-end-policy-test

import Foundation

struct RemoteConfig {
    struct Snapshot { let dvRemuxWindowMiB: Int }
    static let snapshot = Snapshot(dvRemuxWindowMiB: 64)
}

enum DiagnosticsLog {
    static func log(_ tag: String, _ message: String) {}
}

@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

private func sourceSection(_ source: String?, from start: String, to end: String) -> String? {
    guard let source,
          let startRange = source.range(of: start),
          let endRange = source.range(of: end, range: startRange.upperBound..<source.endIndex) else {
        return nil
    }
    return String(source[startRange.lowerBound..<endRange.lowerBound])
}

private func containsInOrder(_ source: String?, _ needles: [String]) -> Bool {
    guard let source else { return false }
    var cursor = source.startIndex
    for needle in needles {
        guard let range = source.range(of: needle, range: cursor..<source.endIndex) else { return false }
        cursor = range.upperBound
    }
    return true
}

@MainActor @main
enum RemuxItemEndPolicyTests {
    static func main() {
        var tailBudget = VortXPublishedTailRecoveryBudget()
        tailBudget.claim()
        check("tail retry: immediately repeated failure cannot retry again", tailBudget.used)
        for _ in 0..<40 { _ = tailBudget.observe(position: 844, eligible: true) }
        check("tail retry: frozen callbacks do not rearm", tailBudget.used)
        for value in 0..<30 { _ = tailBudget.observe(position: 844 + Double(value) / 4, eligible: false) }
        check("tail retry: paused or unrestored time cannot rearm", tailBudget.used)
        _ = tailBudget.observe(position: 1000, eligible: true)
        _ = tailBudget.observe(position: 2000, eligible: true)
        check("tail retry: seek discontinuity cannot rearm", tailBudget.used)
        for value in 1...24 { _ = tailBudget.observe(position: 2000 + Double(value) / 4, eligible: true) }
        check("tail retry: six seconds of restored forward playback permits a separate pause cycle", !tailBudget.used)
        tailBudget.claim()
        _ = tailBudget.observe(position: .nan, eligible: true)
        check("tail retry: second cycle consumes budget and invalid time cannot rearm", tailBudget.used)
        for value in 0...24 { _ = tailBudget.observe(position: 844 + Double(value) / 4, eligible: true) }
        check("tail retry: second independently recovered cycle rearms", !tailBudget.used)
        check("finalized producer: middle of title resumes, not EOF",
              VortXRemuxItemEndPolicy.canResumeFinalizedWindow(position: 844, servedStart: 800, producedEdge: 2880)
                && !VortXRemuxItemEndPolicy.isAtFinalizedEdge(position: 844, producedEdge: 2880))
        check("finalized producer: actual end is EOF",
              !VortXRemuxItemEndPolicy.canResumeFinalizedWindow(position: 2880, servedStart: 800, producedEdge: 2880)
                && VortXRemuxItemEndPolicy.isAtFinalizedEdge(position: 2880, producedEdge: 2880))
        check("finalized producer: evicted, missing, invalid windows never resume or fabricate EOF",
              !VortXRemuxItemEndPolicy.canResumeFinalizedWindow(position: 700, servedStart: 800, producedEdge: 2880)
                && !VortXRemuxItemEndPolicy.canResumeFinalizedWindow(position: 844, servedStart: nil, producedEdge: 2880)
                && !VortXRemuxItemEndPolicy.isAtFinalizedEdge(position: .nan, producedEdge: 2880)
                && !VortXRemuxItemEndPolicy.isAtFinalizedEdge(position: 0, producedEdge: 0))
        var deferred = VortXPlaybackEndNotificationPolicy.DeferredTerminal()
        deferred.reset(generation: 7)
        var deferredEOFLatch = VortXPlaybackTerminalLatch(generation: 7)
        check(
            "paused genuine non-remux EOF is delivered exactly once only after an explicit later Play",
            deferred.capture(.eof, generation: 7)
                && !deferredEOFLatch.hasEmitted
                && deferred.consume(generation: 7) == .eof
                && deferredEOFLatch.claim(generation: 7)
                && !deferredEOFLatch.claim(generation: 7)
                && deferred.consume(generation: 7) == nil)
        deferred.reset(generation: 8)
        check(
            "paused clean producer EOF is deferred exactly once",
            deferred.capture(.eof, generation: 8)
                && deferred.consume(generation: 8) == .eof
                && deferred.consume(generation: 8) == nil)
        deferred.reset(generation: 9)
        check(
            "a healthy producer's temporary published tail is recoverable and never fabricated as EOF",
            VortXRemuxItemEndPolicy.classify(
                isRemux: true,
                producerEnded: false,
                producerFailureReason: nil) == .recoverablePublishedTail)
        deferred.reset(generation: 10)
        check(
            "generation reset cannot replay an old deferred terminal",
            deferred.capture(.error("real failure"), generation: 10)
                && { deferred.reset(generation: 11); return deferred.consume(generation: 10) == nil }())
        deferred.reset(generation: 12)
        check(
            "a real deferred failure remains an error when explicitly consumed",
            deferred.capture(.error("real failure"), generation: 12)
                && deferred.consume(generation: 12) == .error("real failure"))
        deferred.reset(generation: 13)
        check(
            "paused status failures defer one exact-generation error without claiming a terminal",
            deferred.capture(.error("producer failed"), generation: 13)
                && !deferred.capture(.error("duplicate"), generation: 13)
                && deferred.consume(generation: 13) == .error("producer failed")
                && deferred.consume(generation: 13) == nil)
        deferred.reset(generation: 14)
        check(
            "paused status failure receipts cannot cross an item-generation replacement",
            deferred.capture(.error("old item failed"), generation: 14)
                && { deferred.reset(generation: 15); return deferred.consume(generation: 14) == nil }())

        deferred.reset(generation: 16)
        check("same-item rewind discards paused EOF", deferred.capture(.eof, generation: 16))
        deferred.discardEOF(generation: 16)
        check("Play after rewind cannot consume old EOF", deferred.consume(generation: 16) == nil)
        check("capture concrete failure before rewind", deferred.capture(.error("producer failed"), generation: 16))
        deferred.discardEOF(generation: 16)
        check("rewind preserves real failure", deferred.consume(generation: 16) == .error("producer failed"))
        check("capture newer item EOF", deferred.capture(.eof, generation: 16))
        deferred.discardEOF(generation: 15)
        check("stale seek cannot discard new item EOF", deferred.consume(generation: 16) == .eof)

        var seekBoundary = VortXPlaybackEndNotificationPolicy.SeekBoundary()
        seekBoundary.begin(requestID: 100)
        check("queued tail cannot pass while seek is pending", seekBoundary.isPending)
        seekBoundary.begin(requestID: 101)
        seekBoundary.finish(requestID: 100)
        check("old completion cannot release newest seek", seekBoundary.isPending)
        seekBoundary.finish(requestID: 101)
        check("newest completion releases terminal observation", !seekBoundary.isPending)
        seekBoundary.begin(requestID: 102)
        seekBoundary.reset()
        check("replacement retires seek boundary", !seekBoundary.isPending)

        check(
            "raw AVPlayer end remains content EOF",
            VortXRemuxItemEndPolicy.classify(
                isRemux: false,
                producerEnded: false,
                producerFailureReason: "ignored") == .contentEOF)

        let completedLegacyProducer = VortXRemuxItemEndPolicy.producerEnded(
            indexedHLS: false,
            indexedEnd: false,
            streamFinished: true,
            streamFailureReason: nil)
        check(
            "a clean legacy progressive completion remains content EOF",
            completedLegacyProducer
                && VortXRemuxItemEndPolicy.classify(
                    isRemux: true,
                    producerEnded: completedLegacyProducer,
                    producerFailureReason: nil) == .contentEOF)

        let prematureLegacyProducer = VortXRemuxItemEndPolicy.producerEnded(
            indexedHLS: false,
            indexedEnd: false,
            streamFinished: false,
            streamFailureReason: nil)
        check(
            "a premature legacy progressive item end remains recoverable while its producer is active",
            !prematureLegacyProducer
                && VortXRemuxItemEndPolicy.classify(
                    isRemux: true,
                    producerEnded: prematureLegacyProducer,
                    producerFailureReason: nil) == .recoverablePublishedTail)

        check(
            "same-source replacement carries intent only from an active playable nonterminal item",
            PlaybackIntentPolicy.carriesIntentForOwnedRecovery(
                recoveryTokenMatchesActiveLoad: true,
                sameRequestMetadata: true,
                hasCurrentItem: true,
                hasProducedPlayback: true,
                fatalErrorEmitted: false,
                terminalClaimed: false)
                && !PlaybackIntentPolicy.carriesIntentForOwnedRecovery(
                    recoveryTokenMatchesActiveLoad: false,
                    sameRequestMetadata: true,
                    hasCurrentItem: true,
                    hasProducedPlayback: true,
                    fatalErrorEmitted: false,
                    terminalClaimed: false)
                && !PlaybackIntentPolicy.carriesIntentForOwnedRecovery(
                    recoveryTokenMatchesActiveLoad: true,
                    sameRequestMetadata: false,
                    hasCurrentItem: true,
                    hasProducedPlayback: true,
                    fatalErrorEmitted: true,
                    terminalClaimed: false))

        check(
            "paused published tail is reclassified from active to clean EOF on Play",
            VortXRemuxItemEndPolicy.classify(
                isRemux: true,
                producerEnded: false,
                producerFailureReason: nil) == .recoverablePublishedTail
                && VortXRemuxItemEndPolicy.classify(
                    isRemux: true,
                    producerEnded: true,
                    producerFailureReason: nil) == .contentEOF)
        check(
            "paused published tail is reclassified from active to exact producer failure on Play",
            VortXRemuxItemEndPolicy.classify(
                isRemux: true,
                producerEnded: false,
                producerFailureReason: nil) == .recoverablePublishedTail
                && VortXRemuxItemEndPolicy.classify(
                    isRemux: true,
                    producerEnded: false,
                    producerFailureReason: "socket read failed") == .remuxFailure("socket read failed"))

        var replacementIntent = PlaybackIntentPolicy.Intent(
            sourceSeconds: 232.375,
            playbackRequested: false,
            requestedRate: 1.25,
            audioSelectionKnown: true,
            audioSourceIndex: 7,
            nativeAudioIndex: nil,
            subtitle: .embedded(sourceIndex: 19))
        replacementIntent.bind(generation: 42, mountIdentity: 3)
        check(
            "stall replacement carries exact playhead pause audio ID and subtitle ID",
            replacementIntent.consume(generation: 42, mountIdentity: 3) == .init(
                sourceSeconds: 232.375,
                playbackRequested: false,
                requestedRate: 1.25,
                audioSelectionKnown: true,
                audioSourceIndex: 7,
                nativeAudioIndex: nil,
                subtitle: .embedded(sourceIndex: 19)))

        check(
            "a failed legacy producer cannot masquerade as clean completion",
            !VortXRemuxItemEndPolicy.producerEnded(
                indexedHLS: false,
                indexedEnd: false,
                streamFinished: true,
                streamFailureReason: "read failed"))

        check(
            "indexed HLS trusts only its terminal index receipt",
            VortXRemuxItemEndPolicy.producerEnded(
                indexedHLS: true,
                indexedEnd: true,
                streamFinished: false,
                streamFailureReason: nil)
                && !VortXRemuxItemEndPolicy.producerEnded(
                    indexedHLS: true,
                    indexedEnd: false,
                    streamFinished: true,
                    streamFailureReason: nil))

        check(
            "the producer's concrete failure reason wins",
            VortXRemuxItemEndPolicy.classify(
                isRemux: true,
                producerEnded: false,
                producerFailureReason: "HLS spool admission failed") == .remuxFailure(
                    "HLS spool admission failed"))
        check(
            "a concrete remux failure outranks a contradictory ended receipt",
            VortXRemuxItemEndPolicy.classify(
                isRemux: true,
                producerEnded: true,
                producerFailureReason: "trailer write failed") == .remuxFailure(
                    "trailer write failed"))

        var duplicateEOF = VortXPlaybackTerminalLatch(generation: 7)
        check(
            "terminal latch: duplicate EOF emits exactly once for one item generation",
            duplicateEOF.claim(generation: 7)
                && !duplicateEOF.claim(generation: 7))
        var eofThenError = VortXPlaybackTerminalLatch(generation: 8)
        check(
            "terminal latch: EOF followed by error stays one terminal event",
            eofThenError.claim(generation: 8)
                && !eofThenError.claim(generation: 8))
        var errorThenEOF = VortXPlaybackTerminalLatch(generation: 9)
        check(
            "terminal latch: error followed by EOF stays one terminal event",
            errorThenEOF.claim(generation: 9)
                && !errorThenEOF.claim(generation: 9))
        var generationMismatch = VortXPlaybackTerminalLatch(generation: 30)
        check(
            "terminal latch: a mismatched generation is rejected without consuming the current event",
            !generationMismatch.claim(generation: 29)
                && !generationMismatch.hasEmitted
                && generationMismatch.claim(generation: 30))
        generationMismatch.reset(generation: 31)
        check(
            "terminal latch: reset rejects the stale generation without consuming the fresh event",
            !generationMismatch.claim(generation: 30)
                && !generationMismatch.hasEmitted
                && generationMismatch.claim(generation: 31))
        errorThenEOF.reset(generation: 10)
        check(
            "terminal latch: a fresh exact item generation owns a fresh terminal event",
            errorThenEOF.claim(generation: 10))

        var replacement = RemuxAudioReplacementPolicy.State(
            rollbackSourceIndex: 2,
            targetSourceIndex: 5,
            sourceSeconds: 90,
            generation: 20)
        var replacementTerminal = VortXPlaybackTerminalLatch(generation: 20)
        check(
            "item-end recovery: accepted replacement rollback emits no terminal event",
            replacement.failureAction(generation: 20)
                == .remountRollback(sourceIndex: 2, sourceSeconds: 90)
                && !replacementTerminal.hasEmitted)
        replacement.bind(to: 21)
        replacementTerminal.reset(generation: 21)
        check(
            "item-end recovery: rollback failure emits one error with no terminal loop",
            replacement.failureAction(generation: 21) == .noFurtherRetry
                && replacementTerminal.claim(generation: 21)
                && !replacementTerminal.claim(generation: 21))

        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let engine = try? String(
            contentsOf: appRoot.appendingPathComponent("Sources/Player/AVPlayerEngine.swift"),
            encoding: .utf8)
        let server = try? String(
            contentsOf: appRoot.appendingPathComponent("Sources/Player/VortXRemuxHLSServer.swift"),
            encoding: .utf8)
        let stream = try? String(
            contentsOf: appRoot.appendingPathComponent("Sources/Player/VortXMKVRemuxStream.swift"),
            encoding: .utf8)
        let iosSurface = try? String(
            contentsOf: appRoot.appendingPathComponent("Sources/PlayerScreen.swift"),
            encoding: .utf8)
        let tvSurface = try? String(
            contentsOf: appRoot.appendingPathComponent("SourcesTV/TVPlayerView.swift"),
            encoding: .utf8)
        let endHandler = sourceSection(
            engine,
            from: "private func handleDidPlayToEnd",
            to: "private func handleFailedToEnd")
        check(
            "wiring: paused item-end evidence is classified then deferred before terminal-latch claim",
            containsInOrder(endHandler, [
                "currentRemuxItemEndDecision()",
                "if !playbackRequested {",
                "deferredTerminal.capture(terminal, generation: itemGeneration)",
            ]) && endHandler?.contains("terminalLatch.claim(generation: itemGeneration)") == false)
        check(
            "wiring: explicit Play consumes a deferred terminal before asking AVPlayer to run again",
            containsInOrder(engine, [
                "func play() {",
                "deferredTerminal.consume(generation: itemGeneration)",
                "deliverTerminal(deferred, loadToken: loadToken, generation: itemGeneration)",
                "player.rate = requestedRate",
            ]))
        let seekHandler = sourceSection(engine, from: "func seek(to seconds: Double)", to: "func seek(by seconds: Double)")
        check("wiring: both the pending and ordinary seek require the served final video edge",
              engine?.components(separatedBy: "finalized: remuxHLSServer?.hasServedFinalVideoWindow(endingAt: mountedWindow.producedEdge) == true").count == 3
              && containsInOrder(server, ["private func serveMedia(", "publication.ended ? publication.videoWindow.segments.last?.id : nil",
                  "respond(connection, body: body", "self.deliveredFinalVideoID = lastID"])
              && containsInOrder(server, ["private func respond(", "let sentBody = delivery.wantsBody",
                  "if sentBody, error == nil { bodySent?() }"])
              && containsInOrder(server, ["func hasServedFinalVideoWindow(", "publishedVideoWindow?.segments.last",
                  "deliveredFinalVideoID == last.id && last.end == edge"]))
        check("wiring: both interruption and timeout allow one retry on the same owned mount",
              engine?.components(separatedBy: "if self.retryMountedLanding(repairSourceSeconds) { return }").count == 3
              && containsInOrder(engine, ["private func retryMountedLanding(", "!retriedMountedLanding", "isRemuxMounted",
                  "RemuxResumePolicy.ownsSeekMount(restoringSeekMountTarget, target: seconds)",
                  "retriedMountedLanding = true", "seek(to: seconds, recoveryTicket: nil)"])
              && containsInOrder(engine, ["restoringSeekMountTarget = target", "retriedMountedLanding = false"]))
        check("wiring: rewind retires old EOF and tail recovery before issuing the new seek",
              containsInOrder(seekHandler, ["supersedeSeekRequest()", "eventOwnedRecoveryTask?.cancel()",
                  "deferredEventOwnedRecovery = nil", "deferredTerminal.discardEOF", "guard isReady else",
                  "seekEndBoundary.begin", "armSeekCompletionDeadline", "server.prepareForSeek"]))
        let completion = sourceSection(seekHandler, from: "private func commitPlayerSeek", to: "let reported = RemuxResumePolicy.presented")
        check("wiring: stale seek completions cannot cancel the current deadline or release its EOF fence",
              containsInOrder(completion, ["self.seekRequestGeneration == requestID",
                  "self.itemGeneration == seekGeneration", "self.item === seekItem",
                  "self.activeLoadToken == seekLoadToken", "self.cancelSeekAdmission",
                  "self.seekCompletionTimeoutTask?.cancel()", "guard finished, landing.isFinite else"]))
        check("wiring: unfinished current seek retires ownership and recovers the exact requested source target",
              containsInOrder(completion, ["guard finished, landing.isFinite else",
                  "let recoveryRepair = self.recoverySeekSettlement.fail(requestID: requestID)",
                  "self.invalidateSeekRequests()", "seekItem?.cancelPendingSeeks()",
                  "let repairSourceSeconds = recoveryRepair?.sourceSeconds ?? sourceSeconds",
                  "if !self.remountForSeek(sourceSeconds: repairSourceSeconds), let seekLoadToken",
                  "self.emitUnfinishedSeekFailure(sourceSeconds: repairSourceSeconds, loadToken: seekLoadToken)",
                  "return", "self.seekEndBoundary.finish", "self.completeSeekAdmission"])
              && containsInOrder(sourceSection(engine, from: "private func emitUnfinishedSeekFailure(",
                                               to: "private func registerSeekAdmission("), [
                  "guard loadToken == activeLoadToken",
                  "seekDestination.record(sourceSeconds: sourceSeconds, ownership: seekDestinationOwnership)",
                  "emit(MPVProperty.endFileError", "loadToken: loadToken, seekRequestID: seekRequestGeneration"]))
        check("wiring: successful seek corrects paused position and cue from the producer's same actual landing",
              containsInOrder(completion, ["let landing = self.player.currentTime().seconds",
                  "self.completeSeekAdmission", "playerSeconds: landing", "self.publishSeekPosition(playerSeconds: landing, positionSettled: true)"]))
        let seekDeadline = sourceSection(engine, from: "private func armSeekCompletionDeadline", to: "private func registerSeekAdmission")
        check("wiring: deadline checks owner then invalidates before native cancellation and target-only remount",
              containsInOrder(seekDeadline, ["Task.sleep", "self.seekRequestGeneration == requestID",
                  "self.itemGeneration == generation", "self.item === seekItem",
                  "self.activeLoadToken == loadToken", "self.seekEndBoundary.requestID == requestID",
                  "let recoveryRepair = self.recoverySeekSettlement.fail(requestID: requestID)",
                  "self.invalidateSeekRequests()", "seekItem?.cancelPendingSeeks()",
                  "let repairSourceSeconds = recoveryRepair?.sourceSeconds ?? sourceSeconds",
                  "self.remountForSeek(sourceSeconds: repairSourceSeconds)"])
                && seekDeadline?.contains("player.play()") == false)
        check("wiring: completion reanchors producer immediately from accepted actual landing",
              containsInOrder(sourceSection(server, from: "func completePreparedSeek(",
                                           to: "func cancelPreparedSeek("), [
                  "playbackClockLock.lock()", "let hadProvisionalReservation = seekAnchorState.pendingReceipt?.requestID == requestID",
                  "let previousEpoch = seekAnchorState.playbackReceiptEpoch",
                  "let completed = seekAnchorState.completeSeek(requestID: requestID, playerSeconds: playerSeconds)",
                  "if completed || (hadProvisionalReservation && seekAnchorState.playbackReceiptEpoch != previousEpoch)",
                  "reanchorProducerAfterSeekChange()", "playbackClockLock.unlock()"])
              && containsInOrder(sourceSection(server, from: "private func reanchorProducerAfterSeekChange(",
                                               to: "func prepareForSeek("), [
                  "producerLeadNeedsReanchor = true",
                  "refreshProducerLeadGate(playbackReceipt: seekAnchorState.producerBudgetAnchorSeconds)"]))
        check(
            "wiring: explicit Play during recovery updates intent but cannot start before restoration",
            containsInOrder(engine, [
                "func play() {",
                "refreshPendingIntentTransport()",
                "if pendingPlaybackIntent != nil {",
                "play -> deferred until recovery restoration",
                "return",
                "player.rate = requestedRate",
            ]))
        check(
            "wiring: a deliberate pause clears consumer-stall evidence before a later Play",
            containsInOrder(engine, [
                "func pause() {",
                "playbackRequested = false",
                "resetSurfaceStallEvidence()",
                "refreshPendingIntentTransport()",
            ]))
        check(
            "wiring: healthy remux tail replaces only after its own producer receipt advances, while concrete failure remains terminal",
            server?.contains("stream.hlsSnapshot().ended") == true
                && containsInOrder(endHandler, [
                    "currentRemuxItemEndDecision()",
                    "case .recoverablePublishedTail:",
                    "schedulePublishedTailRecovery(",
                    "case .remuxFailure(let reason):",
                    "guard !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }",
                ])
                && engine?.contains("return VortXRemuxItemEndPolicy.classify(") == true
                && engine?.contains("emit(MPVProperty.endFileError, reason") == true)
        check(
            "wiring: the legacy progressive remux loader contributes its producer-ended receipt",
            engine?.contains("else if let loader = remuxLoader") == true
                && engine?.contains("let progress = loader.mountProgress") == true
                && stream?.contains("VortXRemuxItemEndPolicy.producerEnded(") == true)
        check(
            "wiring: remote and legacy failed progress become typed item-end failures",
            engine?.components(separatedBy:
                "progress.failed ? VortXRemuxItemEndPolicy.producerFailedReason : nil").count == 3)
        check(
            "wiring: item-end audio rollback runs before immediate terminal delivery",
            containsInOrder(endHandler, [
                "recoverAudioReplacementIfNeeded(",
                "terminal = .error(reason)",
                "deliverTerminal(terminal, loadToken: loadToken, generation: itemGeneration)",
            ]))
        let tailRecovery = sourceSection(
            engine,
            from: "private func retryFreshItemOnHealthyMount",
            to: "private func refreshPendingIntentTransport")
        let loadFile = sourceSection(
            engine,
            from: "func loadFile(_ url: URL",
            to: "private func attachPreparedItem")
        check(
            "wiring: surface same-source replacement captures intent before teardown and keeps exact resume origin",
            containsInOrder(loadFile, [
                "PlaybackIntentPolicy.carriesIntentForOwnedRecovery(",
                "pendingPlaybackIntent = beginPlaybackRemountIntent(from: item)",
                "RemuxResumePolicy.originForLoad(",
                "retryFreshItemOnHealthyMount(",
                "return existingToken",
                "teardownRemux()",
                "disableExternalSubtitle(discardingCues: !isIntentRemount)",
            ]))
        check(
            "wiring: both Apple stall surfaces pass the active AVPlayer recovery token explicitly",
            containsInOrder(iosSurface, [
                "private func recoverFromStall(",
                "let recoveryToken = coordinator.player is AVPlayerEngineController",
                "reusing: recoveryToken, resumeOrigin: resume",
            ])
                && containsInOrder(tvSurface, [
                    "private func reloadAtPlayhead()",
                    "let recoveryToken = coordinator.player is AVPlayerEngineController",
                    "reusing: recoveryToken, resumeOrigin: recoveryOrigin",
                ]))
        let readyHandler = sourceSection(
            engine,
            from: "private func handleStatus(_ item: AVPlayerItem",
            to: "private func handleDidPlayToEnd")
        let statusFailure = sourceSection(
            engine,
            from: "case .failed:",
            to: "default:")
        check(
            "wiring: recovery ready releases position before transport without blocking on unbounded group discovery",
            containsInOrder(readyHandler, [
                "releasePendingPlaybackIntentAtReady(for: item)",
                "loadSelectionGroups()",
                "if !didStart {",
                "applyCommittedTransport()",
            ])
                && containsInOrder(engine, [
                    "private func loadSelectionGroups()",
                    "switch restore.subtitle",
                    "applyCommittedTransport()",
                ]))
        check(
            "wiring: same-mount tail recovery binds preserved selection intent and reapplies committed transport after selection",
            containsInOrder(tailRecovery, [
                "pendingPlaybackIntent = beginPlaybackRemountIntent(from: currentItem)",
                "let freshItem = AVPlayerItem(asset: AVURLAsset(url: playlistURL))",
                "pendingPlaybackIntent?.bind(",
                "replaceContributionPlayerItem(with: freshItem)",
                "publishSubtitleContributionLoad(for: loadToken)",
                "observe(freshItem, loadToken: loadToken)",
            ])
                && containsInOrder(sourceSection(engine, from: "private func replaceContributionPlayerItem(",
                                                 to: "private func publishSubtitleContributionLoad("), [
                    "retireSubtitleContributionLoad()", "player.replaceCurrentItem(with: replacement)",
                ])
                && containsInOrder(engine, [
                    "private func loadSelectionGroups()",
                    "let restore = replacementReady",
                    "item.select(option, in: group)",
                    "switch restore.subtitle",
                    "applyCommittedTransport()",
                ]))
        check(
            "wiring: paused published-tail recovery stores exact event ownership and waits for explicit Play",
            containsInOrder(endHandler, [
                "case .recoverablePublishedTail:",
                "if !playbackRequested {",
                "deferredEventOwnedRecovery == nil",
                "schedulePublishedTailRecovery(endedItem: endedItem, loadToken: loadToken)",
                "return",
            ])
                && containsInOrder(engine, [
                    "func play() {",
                    "if let deferred = deferredEventOwnedRecovery",
                    "deferredEventOwnedRecovery = nil",
                    "scheduleEventOwnedRecovery(",
                ])
                && containsInOrder(engine, [
                    "func play() {",
                    "deferredTerminal.consume(generation: itemGeneration)",
                    "if let deferred = deferredEventOwnedRecovery",
                    "currentRemuxItemEndDecision()",
                ]))
        check(
            "wiring: Play during deferred recovery publishes resumed intent before returning",
            containsInOrder(engine?.components(separatedBy:
                "logTransport(\"play -> resumed deferred event-owned recovery observation\")").dropFirst().first?
                .components(separatedBy: "return").first, ["emit(MPVProperty.pause, false)"]))
        check(
            "wiring: deferred and immediate EOF/error delivery share the exact-generation terminal latch",
            engine?.contains("private func deliverTerminal(") == true
                && engine?.contains("terminalLatch.claim(generation: generation)") == true
                && engine?.contains("case .eof:") == true
                && engine?.contains("case .error(let reason):") == true
                && engine?.components(separatedBy:
                    "deferredTerminal.reset(generation: itemGeneration)").count == 5)
        check(
            "wiring: a paused AVPlayer status failure defers before every retry or demotion path",
            containsInOrder(statusFailure, [
                "if !playbackRequested {",
                "switch currentRemuxItemEndDecision()",
                "case .recoverablePublishedTail:",
                "makeEventOwnedRecoveryReceipt(for: item, loadToken: loadToken)",
                "deferredEventOwnedRecovery = DeferredEventOwnedRecovery(",
                "case .remuxFailure(let reason):",
                "deferredTerminal.capture(.error(reason), generation: itemGeneration)",
                "case .contentEOF:",
                "deferredTerminal.capture(.error(reason), generation: itemGeneration)",
                "return",
                "if shouldRetryViaPlainRemux",
            ]))
        check(
            "wiring: paused healthy status tail keeps an exact token-generation-mount event receipt",
            containsInOrder(statusFailure, [
                "case .recoverablePublishedTail:",
                "eventReceiptStillOwnsCurrentItem(deferred.receipt, item: item) { return }",
                "deferredEventOwnedRecovery = nil",
                "let receipt = makeEventOwnedRecoveryReceipt(for: item, loadToken: loadToken)",
                "deferredEventOwnedRecovery = DeferredEventOwnedRecovery(",
            ])
                && containsInOrder(engine, [
                    "func play() {",
                    "deferred.receipt.loadToken == loadToken",
                    "deferred.receipt.generation == itemGeneration",
                    "deferred.receipt.mountIdentity == playbackMountIdentity",
                ]))

        let failedEnd = sourceSection(engine, from: "private func handleFailedToEnd", to: "private func emit(")
        check("wiring: paused failed-to-end coalesces healthy recovery before any terminal capture",
              containsInOrder(failedEnd, ["if !playbackRequested", "switch currentRemuxItemEndDecision()",
                "case .recoverablePublishedTail:",
                "eventReceiptStillOwnsCurrentItem(deferred.receipt, item: failedItem) { return }",
                "makeEventOwnedRecoveryReceipt(for: failedItem, loadToken: loadToken)",
                "deferredEventOwnedRecovery = DeferredEventOwnedRecovery(", "return",
                "case .remuxFailure(let reason):", "deferredTerminal.capture(.error(reason)",
                "case .contentEOF:", "deferredTerminal.capture(.error(message)"]))
        check("wiring: Play after a paused playlist expiry replaces at once when useful media is published",
              failedEnd?.contains("reason: Self.pausedExpiryRecoveryReason,") == true
                && containsInOrder(engine, [
                    "func play() {",
                    "let ownsDeferred = deferred.receipt.loadToken == loadToken",
                    "if ownsDeferred, deferred.reason == Self.pausedExpiryRecoveryReason,",
                    "pausedExpiryAdmitsImmediateReplacement(currentItem),",
                    "retryFreshItemOnHealthyMount(reason: deferred.reason,",
                    "logTransport(\"play -> replaced paused-expired item without observation wait\")",
                    "emit(MPVProperty.pause, false)",
                    "return",
                    "if ownsDeferred,",
                    "scheduleEventOwnedRecovery(",
                ])
                && containsInOrder(engine, [
                    "private func pausedExpiryAdmitsImmediateReplacement(",
                    "AVPlayerEventRecoveryPolicy.admitsFreshItem(",
                    "producerAdvanced: false,",
                    "inputOpenInFlight: progress.inputOpenInFlight,",
                ]))
        check("wiring: explicit Play and observation finalization share consumer-position validation",
              containsInOrder(engine, ["func play() {", "case .contentEOF:", "resumeFinalizedEvent("])
                && containsInOrder(engine, ["private func scheduleEventOwnedRecovery", "if current.failed",
                    "deliverTerminal(", "if current.ended", "resumeFinalizedEvent("])
                && containsInOrder(engine, ["private func resumeFinalizedEvent", "eventReceiptStillOwnsCurrentItem",
                    "canResumeFinalizedWindow", "retryFreshItemOnHealthyMount", "isAtFinalizedEdge",
                    "deliverTerminal(.eof"]))
        check("wiring: tail budget rearm requires frame, playing intent, restored position and no seek",
              containsInOrder(engine, ["publishedTailRecoveryBudget.observe(", "videoFrameEverProduced",
                  "playbackRequested", "timeControlStatus == .playing", "pendingPlaybackIntent == nil",
                  "!self.seekEndBoundary.isPending"]))

        let coreMediaRecovery = sourceSection(
            engine,
            from: "private func makeEventOwnedRecoveryReceipt",
            to: "private func refreshPendingIntentTransport")
        let coreMediaFailure = sourceSection(
            statusFailure,
            from: "if isMidPlaybackCoreMediaResourceUnavailable,",
            to: "if recoverAudioReplacementIfNeeded")
        let coreMediaProofFailure = sourceSection(
            engine,
            from: "CoreMedia -1008 lacked healthy local-HLS ownership proof -> terminal/source-hop path",
            to: "if recoverAudioReplacementIfNeeded")
        let coreMediaFailureChain = sourceSection(
            engine,
            from: "CoreMedia -1008 lacked healthy local-HLS ownership proof -> terminal/source-hop path",
            to: "finishFailure()")
        check(
            "wiring: CoreMedia -1008 consumes its one-shot budget before an event-owned healthy local-HLS observation",
            containsInOrder(coreMediaFailure, [
                "!coreMediaReloadRetried",
                "coreMediaReloadRetried = true",
                "scheduleCoreMediaResourceUnavailableRecovery(",
            ]))
        check(
            "wiring: CoreMedia -1008 keeps input-open non-admission above closed-playlist advance and rich-window recovery",
            coreMediaRecovery?.contains("activeLoadToken == loadToken") == true
                && coreMediaRecovery?.contains("item === eventItem") == true
                && coreMediaRecovery?.contains("player.currentItem === eventItem") == true
                && coreMediaRecovery?.contains("remuxHLSServer?.isMountHealthy == true") == true
                && coreMediaRecovery?.contains("let publishedURL = localRemuxPlaylistURL") == true
                && coreMediaRecovery?.contains("EventOwnedRecoveryReceipt(") == true
                && coreMediaRecovery?.contains("generation: itemGeneration") == true
                && coreMediaRecovery?.contains("mountIdentity: playbackMountIdentity") == true
                && coreMediaRecovery?.contains("eventReceiptStillOwnsCurrentItem(") == true
                && coreMediaRecovery?.contains("AVPlayerEventRecoveryPolicy.observationWindowSeconds") == true
                && coreMediaRecovery?.contains("while !Task.isCancelled") == true
                && coreMediaRecovery?.contains("publishedWindow") == true
                && coreMediaRecovery?.contains("playlistAdvanced(current, after: receipt.progress)") == true
                && coreMediaRecovery?.contains("producerAdvanced(current, after: receipt.progress)") == false
                && coreMediaRecovery?.contains("AVPlayerEventRecoveryPolicy.admitsFreshItem(") == true
                && coreMediaRecovery?.contains("!current.inputOpenInFlight && (playlistAdvanced || (timedOut") == true
                && coreMediaRecovery?.contains("inputOpenInFlight: current.inputOpenInFlight") == true
                && coreMediaRecovery?.contains("Task.sleep(for: AVPlayerEventRecoveryPolicy.observationPollInterval)") == true
                && coreMediaRecovery?.contains("retryFreshItemOnHealthyMount(") == true
                && coreMediaRecovery?.contains("loadFile(") == false
                && coreMediaRecovery?.contains("teardownRemux(") == false
                && tailRecovery?.contains("loadFile(") == false
                && tailRecovery?.contains("teardownRemux(") == false
                && tailRecovery?.contains("remuxHLSServer?.invalidate()") == false
                && tailRecovery?.contains("remuxRemoteMount?.invalidate()") == false)
        check(
            "wiring: a CoreMedia -1008 without ownership proof falls through the existing bounded audio-HDR-terminal chain",
            containsInOrder(coreMediaFailure, [
                "scheduleCoreMediaResourceUnavailableRecovery(",
                "CoreMedia -1008 lacked healthy local-HLS ownership proof -> terminal/source-hop path",
            ])
                && coreMediaFailure?.contains("loadFile(") == false
                && coreMediaProofFailure?.contains("return") == false
                && containsInOrder(coreMediaFailureChain, [
                    "if recoverAudioReplacementIfNeeded(",
                    "let finishFailure:",
                    "if retryFreshHDRItemOnHealthyMount(",
                ])
                && engine?.contains("if retryFreshHDRItemOnHealthyMount(\n                error: ns,\n                onUnavailable: finishFailure) {\n                return\n            }\n            finishFailure()") == true
                && engine?.contains("localRemuxPlaylistURL = mounted.playlistURL") == true
                && engine?.contains("localRemuxPlaylistURL = adopted.playlistURL") == true)

        print("")
        if failures == 0 {
            print("ALL PASS")
            exit(0)
        }
        print("\(failures) FAILED")
        exit(1)
    }
}
