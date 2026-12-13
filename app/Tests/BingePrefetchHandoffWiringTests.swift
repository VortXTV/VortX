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
        expect(controller.contains("bingePrefetch.clamp(requestedBytes:"),
               "writeDemuxerMaxBytes clamps to the prefetch cap while a prefetch is bounded")

        let endFile = region(controller, from: "case MPV_EVENT_END_FILE:", to: "case MPV_EVENT_SHUTDOWN:")
        expect(precedes(endFile, "MPV_END_FILE_REASON_EOF", "claimEndOfFile(loadToken)"),
               "a real END_FILE eof is deduped per load")
        expect(controller.contains("func synthesizeKeptOpenEOF(") && controller.contains("claimEndOfFile(owner)"),
               "eof-reached on the kept-open file runs through the same dedupe")
        let synth = region(controller, from: "func synthesizeKeptOpenEOF(", to: "\n    }\n")
        expect(synth.contains("handleEndFileEOF("),
               "the synthesized end of file reuses handleEndFileEOF (premature reopen policy unchanged)")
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
        let arm = region(player, from: "    private func armBingePrefetchIfEligible(", to: "\n    }\n")
        expect(arm.contains("BingePrefetchArmGate.hold("), "arming goes through the pure gate")
        expect(arm.contains("BingePrefetchArmGate.stillWatchingDue("), "arming mirrors the still-watching count")
        expect(arm.contains("isTransportSettled("), "arming waits for the last rewarm or refresh")
        expect(arm.contains("episodeAdvanceInFlightTarget == nil"), "arming never races an advance")

        let eof = region(player, from: "        case MPVProperty.endFileEof:", to: "        default: break")
        expect(precedes(eof, "defer", "disarmBingePrefetch("),
               "every end-of-episode branch that does not advance disarms")
        expect(precedes(eof, "keepsBingePrefetch = true", "goToEpisode(allEpisodeRefs[i + 1].id, autoAdvance: true)"),
               "only the auto-advance keeps the arm for its replace")
        expect(player.contains(".finalTransport(forEpisode: es.meta.videoId, sourceURL: es.url"),
               "the advance opens the frozen armed URL")

        // MARK: Policy, remote switch, parity

        expect(policy.contains("func isTransportSettled("), "the attempt policy says when the final URL settles")
        expect(remote.contains("let bingePrefetchHandoff: Bool?") && remote.contains("put(\"bingePrefetchHandoff\""),
               "Apple RemoteConfig decodes the switch")
        expect(android.contains("FEATURE_BINGE_PREFETCH_HANDOFF"),
               "Android carries the same key, with why it has no handoff yet")
        expect(tv.contains("BingePrefetchConfig"),
               "Apple TV reads the same switch (baked off)")

        print("BingePrefetchHandoffWiringTests: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
