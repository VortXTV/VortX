// Static integration contract for the Apple external-source reliability path.
//
// Run from the repository root:
//   mkdir -p app/build && xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
//     -o app/build/tv-source-reliability-contract \
//     app/Tests/TVSourceReliabilityContractTests.swift && \
//   app/build/tv-source-reliability-contract
//
// This deliberately reads the production surface rather than duplicating the routing ladder. It protects the
// privacy and fidelity contract that a community source's declared headers reach both Apple engines unchanged,
// while diagnostics describe only safe header characteristics.

import Foundation

@main @MainActor
private enum TVSourceReliabilityContractTests {
    private static var failures = 0

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if condition() {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)")
        }
    }

    private static func member(_ declaration: String, in source: String) -> String {
        guard let start = source.range(of: declaration),
              let end = source.range(of: "\n    }", range: start.upperBound..<source.endIndex)
        else { return "" }
        return String(source[start.lowerBound..<end.upperBound])
    }

    private static func ordered(_ fragments: [String], in source: String) -> Bool {
        var cursor = source.startIndex
        for fragment in fragments {
            guard let match = source.range(of: fragment, range: cursor..<source.endIndex) else { return false }
            cursor = match.upperBound
        }
        return true
    }

    static func main() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let tvPlayer = try String(
            contentsOf: root.appendingPathComponent("app/SourcesTV/TVPlayerView.swift"),
            encoding: .utf8
        )
        let playerScreen = try String(
            contentsOf: root.appendingPathComponent("app/Sources/PlayerScreen.swift"),
            encoding: .utf8
        )
        let mpv = try String(
            contentsOf: root.appendingPathComponent("app/Sources/Player/MPVMetalViewController.swift"),
            encoding: .utf8
        )

        check(
            "AVPlayer receives the original URL and declared headers",
            tvPlayer.contains("url, headers: headers, live: live, audioSidecar: sidecar")
        )
        check(
            "header-gated libmpv streams use the embedded proxy with the original header map",
            tvPlayer.contains("StremioServer.proxiedURL(for: url, headers: h)")
        )
        let activeTuple = [
            "let useActiveTuple = avEngineFailed || engineSurfaceUsesActiveTuple",
            "let activeURL = useActiveTuple ? (curURL ?? url) : url",
            "let activeHeaders = useActiveTuple ? curHeaders : headers"
        ]
        let play = ".play(mpvSurfacePlayback.url, headers: mpvSurfacePlayback.headers,"
        for (label, view, declaration, host) in [
            ("iOS/Mac mpv", playerScreen, "private var mpvSurface:", "MPVMetalPlayerView"),
            ("tvOS mpv", tvPlayer, "private var playerSurface:", "MPVMetalPlayerView"),
            ("iOS/Mac Aether", playerScreen, "private var aetherSurface:", "AetherEngineView"),
            ("tvOS Aether", tvPlayer, "private var aetherSurface:", "AetherEngineView")
        ] {
            let surface = member(declaration, in: view)
            check("\(label) projects the current proxy URL, headers and source hints once per render",
                  ordered(["let mpvSurfacePlayback = self.mpvSurfacePlayback", "\(host)(coordinator: coordinator)",
                           play, "audioSidecar: mpvSurfacePlayback.audioSidecar",
                           "isDolbyVision: mpvSurfacePlayback.isDolbyVision", ".live(mpvSurfacePlayback.live)"],
                          in: surface) && surface.components(separatedBy: "self.mpvSurfacePlayback").count == 2)
        }
        check(
            "direct libmpv fallback preserves the active raw URL and only proxies declared headers",
            ordered(activeTuple + [
                "if let activeHeaders, !activeHeaders.isEmpty,",
                "let proxied = StremioServer.proxiedURL(for: activeURL, headers: activeHeaders)",
                "input = (proxied, nil)", "else {", "input = (activeURL, activeHeaders)",
                "input.url,", "input.headers,", "activeURL == url ? audioSidecarURL : nil",
                "useActiveTuple ? curIsLive : initialLiveMode"
            ], in: member("private var mpvSurfacePlayback:", in: tvPlayer)) && tvPlayer.contains(play)
        )
        check(
            "diagnostics report header characteristics without interpolating header values",
            tvPlayer.contains("safeHeaderReceipt")
                && tvPlayer.contains("hasRange=")
                && !tvPlayer.contains("headers=\\(headers)")
        )
        check(
            "source-hop diagnostics use a fixed failure class instead of a source label",
            tvPlayer.contains("reason=\\(safeFailureClass(reason)) next=candidate")
                && !tvPlayer.contains("source hop \\(hops)/\\(maxSourceHops) (\\(reason)) -> \\(sourceLabel(stream).prefix(40))")
        )
        check(
            "direct AVPlayer no-frame records a generation-fenced one-source fallback",
            tvPlayer.contains("DirectAVNoFrameRecovery(")
                && tvPlayer.contains("episodeGeneration: episodeSwitchGeneration")
                && tvPlayer.contains("sourceGeneration: sourceSwitchGeneration")
        )
        check(
            "a second frame-less engine attempt uses the normal source-hop choke point",
            tvPlayer.contains("direct AVPlayer and libmpv produced no frame")
                && tvPlayer.contains("hopToNextSource(reason:")
        )
        check(
            "a frame-less fallback terminals explicit picks only after its one native-debrid fresh-link recovery",
            tvPlayer.contains("if currentPickWasExplicit {")
                && tvPlayer.contains("This source didn't produce playable media. Choose another source.")
                && tvPlayer.contains("recoverCurrentNativeDebridLink(reason: \"fallback MPV produced no frame\")")
                && tvPlayer.contains("nativeDebridFreshLinkRecovery.freshLinkUsed")
        )
        let nudge = member("private func startLibmpvResumeWatchdog(target: Double)", in: tvPlayer)
        let resume = member("func seekForResume(to seconds: Double)", in: mpv)
        // A multipart resume consumes the edition timeline. Other controllers use their own playback clock.
        let clock = resume.contains("multipartPlayback?.seek(seconds, on: self, resume: true)")
            ? "editionPositionSeconds" : "playbackPositionSeconds"
        check(
            "cold resume nudges the armed source once without engaging manual scrub cache holds",
            tvPlayer.contains("return nudgeAlreadyIssued ? .hop : .nudge")
                && ordered([
                    "guard let armedToken = coordinator.player?.activeLoadToken",
                    "coordinator.player?.activeLoadToken == armedToken",
                    "switch TVLibMPVStartupNudgePolicy.decision(", "case .nudge:",
                    "libmpvStartupNudgeIssued = true", "if let position = coordinator.player?.\(clock),",
                    "position.isFinite, position >= 0", "coordinator.player?.seekForResume(to: position + 0.1)",
                    "guard await waitForPlaybackTime(4)", "coordinator.player?.activeLoadToken == armedToken",
                    "directAVNoFrameRecovery?.mpvLoadToken == armedToken", ") == .hop {", "handleStartTimeout()"
                ], in: nudge)
                && nudge.components(separatedBy: "seekForResume(to:").count == 2 && !nudge.contains("seek(by:")
                && ordered([#"command("seek", args: [String(seconds), "absolute"]"#, "origin: .resume"], in: resume)
                && !resume.contains("seekLeavesPrefetchCache(")
        )
        check(
            "AV-to-mpv fallback waits for a producer acknowledgement before mounting",
            tvPlayer.contains("stopForMPVFallback()")
                && tvPlayer.contains("await quiescence.wait(timeout: .seconds(2))")
                && tvPlayer.contains("VortXRemuxHandoffPolicy.canMountMPV")
                && tvPlayer.contains("avToMPVHandoff != nil")
        )
        check(
            "the replacement watchdog is armed only after the mounted mpv owns a token",
            tvPlayer.contains("awaitReplacementMPVMount(for: handoff)")
                && tvPlayer.contains("let mpvToken = mounted.token")
                && tvPlayer.contains("mpv.activeLoadToken == mpvToken")
                && tvPlayer.contains("stage=mpv-load outcome=issued")
        )
        check(
            "fallback attempt diagnostics carry an opaque non-content identity across the handoff",
            tvPlayer.contains("attemptID: UUID().uuidString")
                && tvPlayer.contains("fallback attempt=\\(fallbackAttemptID) stage=av-retire")
                && tvPlayer.contains("fallback attempt=\\(handoff.attemptID) stage=mpv-load")
        )
        check(
            "prepared remux cannot survive an AV-to-mpv handoff",
            tvPlayer.contains(#"invalidateNextEpisodePreparation(reason: "AV-to-mpv handoff")"#)
                && tvPlayer.contains("VortXRemuxHandoffPolicy.canRetainPreparedTransport")
        )
        check(
            "iOS and macOS use the same producer receipt before constructing their MPV fallback",
            ordered([
                #"invalidatePreparedEpisode(reason: "AV-to-mpv handoff")"#,
                "let quiescence = retiringAVPlayer.stopForMPVFallback()",
                "let quiescent = await quiescence.wait(timeout: .seconds(2))",
                "guard !Task.isCancelled", "avToMPVHandoff == handoff",
                "guard VortXRemuxHandoffPolicy.canMountMPV(", "producerQuiescent: quiescent",
                "avEngineFailed = true", "let mounted = await awaitReplacementMPVMount(for: handoff)",
                "guard !Task.isCancelled", "!playbackExited", "handoff.episodeGeneration == episodeSwitchGeneration",
                "handoff.sourceGeneration == sourceSwitchGeneration", "handoff.resumeGeneration == resumeRetryGeneration",
                "handoff.url == (curURL ?? url)", "let mounted,", "coordinator.player === mounted.controller,",
                "mounted.controller.activeLoadToken == mounted.token else { return }",
                "let mpv = mounted.controller", "let token = mounted.token", "adoptResumeSurfaceIfCurrent(loadToken: token)"
            ], in: member("private func demoteAVPlayerToMPV(silent: Bool)", in: playerScreen))
        )
        check(
            "iOS and macOS mount MPV with the live source tuple rather than the immutable launch tuple",
            ordered(["#if os(iOS) || os(macOS)"] + activeTuple + [
                "let input = playback(for: activeURL, headers: activeHeaders)",
                "input.url,", "input.headers,", "activeURL == url ? audioSidecarURL : nil",
                "useActiveTuple ? isLive : initialIsLive"
            ], in: member("private var mpvSurfacePlayback:", in: playerScreen))
                && ordered([
                    "if let h, !h.isEmpty, let proxied = StremioServer.proxiedURL(for: u, headers: h)",
                    "return (proxied, nil)", "return (u, h)"
                ], in: member("private func playback(for u: URL, headers h:", in: playerScreen))
                && playerScreen.contains(play)
        )
        check(
            "fallback MPV terminal failures bind the active MPV token and bypass ordinary same-source retry",
            tvPlayer.contains("recovery.mpvLoadToken == loadToken")
                && tvPlayer.contains("loadToken == coordinator.player?.activeLoadToken")
                && tvPlayer.contains("retryResumeSameSource()")
        )

        if failures > 0 { exit(1) }
    }
}
