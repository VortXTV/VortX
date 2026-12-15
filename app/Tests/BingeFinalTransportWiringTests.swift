// Source-region contract for the binge final transport on iOS, macOS and Apple TV.
//
//   bash scripts/test-binge-final-transport.sh
//
// The preparer, PlayerScreen, TVPlayerView and the libmpv controller cannot be compiled on their own, so the
// wiring is pinned as text: every next-episode warm is built by the one shared identity helper and captures
// the final URL it was redirected to; the advance hands that URL to libmpv only, behind the remote switch;
// the add-on link stays the identity and the one fallback; and the load line says kind=final.

import Foundation

@main
struct BingeFinalTransportWiringTests {
    static func main() {
        var passed = 0
        var failed: [String] = []
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
                print("PASS  \(message)")
            } else {
                failed.append(message)
                print("FAIL  \(message)")
            }
        }

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) -> String {
            (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        func region(_ text: String, from start: String, to end: String) -> String {
            guard let lower = text.range(of: start),
                  let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else { return "" }
            return String(text[lower.lowerBound..<upper.lowerBound])
        }
        func precedes(_ text: String, _ first: String, _ second: String) -> Bool {
            guard let a = text.range(of: first), let b = text.range(of: second) else { return false }
            return a.lowerBound < b.lowerBound
        }
        func occurrences(_ text: String, _ needle: String) -> Int {
            text.components(separatedBy: needle).count - 1
        }

        let preparer = source("app/SourcesiOS/iOSNextEpisodePreparer.swift")
        let player = source("app/Sources/PlayerScreen.swift")
        let tv = source("app/SourcesTV/TVPlayerView.swift")
        let controller = source("app/Sources/Player/MPVMetalViewController.swift")
        expect(!preparer.isEmpty && !player.isEmpty && !tv.isEmpty && !controller.isEmpty,
               "every wired source file is readable")
        let killSwitch = "RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,"

        // iOS and macOS preparer: one identity for every warm, the receipt captured, the near-credits read small.
        expect(occurrences(preparer, "PlayerMediaRequestIdentity.warmRequest(") >= 2
                   && !preparer.contains("URLRequest(url: url)"),
               "the preparer builds its prepare and rewarm requests with the shared identity helper only")
        expect(occurrences(preparer, "BoundedRangeWarmup.probe(") >= 2
                   && occurrences(preparer, "capturedTransport(") >= 3,
               "both warms keep their receipt and capture the final URL from it")
        expect(preparer.contains("PreparedTransportPolicy.capture(")
                   && preparer.contains("videoSize: stream.behaviorHints?.videoSize"),
               "the capture checks the add-on's size hint")
        let rewarm = region(preparer, from: "func rewarm(_ retained: PlayerEpisodeStream,",
                            to: "private func prepare(")
        expect(rewarm.contains("request.nearCredits") && rewarm.contains("selection.speculativeURL == retained.url")
                   && rewarm.contains("PreparedTransportPolicy.nearCreditsRefreshBytes"),
               "the near-credits refresh of an HTTP link reads 1 MiB, not the 8 MiB head")
        expect(occurrences(preparer, "transport: transport") >= 2,
               "the prepared and the refreshed value both carry their capture")

        // PlayerScreen: the value carries its capture, the refresh is scheduled, the advance adopts it.
        expect(player.contains("var transport: PreparedTransport? = nil"),
               "PlayerEpisodeStream carries the captured transport, in memory only")
        let warmNext = region(player, from: "private func warmNextIfNeeded()", to: "private func takePreparedEpisode(")
        expect(warmNext.contains("retainedRefreshesTransport:")
                   && warmNext.contains("PreparedTransportPolicy.refreshesNearCredits(")
                   && warmNext.contains(killSwitch),
               "a retained headerless HTTP link earns the near-credits refresh while the switch is on")
        let advance = region(player, from: "let retainedPreparedEpisode = takePreparedEpisode(for: videoId)",
                             to: "admissionCommandIssued = issued")
        expect(advance.contains("PreparedTransportPolicy.adoptedURL(")
                   && advance.contains("es.transport, episodeID: es.meta.videoId, sourceURL: es.url")
                   && advance.contains(killSwitch)
                   && advance.contains("finalTransport: finalTransport"),
               "the advance adopts the capture for exactly the consumed episode and link, behind the switch")
        let load = region(player, from: "private func loadIntoPlayer(_ u: URL, headers h: [String: String]?, live: Bool,",
                          to: "private func resumeMediaIdentity(_ metadata: PlaybackMeta?)")
        expect(load.contains("finalTransport: URL? = nil")
                   && load.contains("let mpv = coordinator.player as? MPVMetalViewController")
                   && load.contains("mpv.configureFinalTransport(addonURL: u)"),
               "only the libmpv lane opens the final URL, and the controller learns the add-on link behind it")
        expect(precedes(load, "if coordinator.player is AVPlayerEngineController {", "mpv.configureFinalTransport("),
               "the AVPlayer lane keeps the add-on link")
        expect(load.contains("finalTransportFallback.arm(owner: issuedToken)")
                   && load.contains("finalTransportFallback.clear()"),
               "the load that opened the final URL arms its one fallback; any other load clears it")
        expect(load.contains("BingeHandoff.recorder.bind(owner: issuedToken, transport: opensFinalTransport ? .final : .addon)"),
               "the handoff summary says transport=final or transport=addon")
        let switchRegion = region(player, from: "private func switchStream(to stream: CoreStream, url newURL: URL,",
                                  to: "private func ")
        expect(switchRegion.contains("finalTransport: URL? = nil") && switchRegion.contains("curURL = newURL")
                   && !switchRegion.contains("curURL = finalTransport"),
               "the add-on link stays the current URL, so progress, history and recovery use it")
        let endFileError = region(player, from: "case MPVProperty.endFileError:", to: "case MPVProperty.endFileEof:")
        expect(endFileError.contains(
            "finalTransportFallback.takeFallback(failedOwner: loadToken, hasStartedPlaying: hasStartedPlaying)")
                   && precedes(endFileError, "finalTransportFallback.takeFallback(",
                               "srcProbe(\"endFileError -> handleLoadFailure")
                   && region(endFileError, from: "finalTransportFallback.takeFallback(", to: "return")
                       .contains("retryLoad(resetAutoRetries: false)"),
               "a final URL that fails to open reopens the add-on link once, before the ordinary ladder")

        // The libmpv controller: the issued line says kind=final, and its own reopen uses the add-on link.
        expect(controller.contains("func configureFinalTransport(addonURL: URL)"),
               "the controller takes a one-shot final transport hint")
        expect(controller.contains("kind: PlayerLoadTransportKind.classify(playURL, resolvedFinal: finalTransportOrigin != nil)"),
               "the loadfile issued line says kind=final for that load")
        expect(controller.contains("url: finalTransportOrigin ?? url, headers: headers"),
               "the seek-EOF reopen of a final URL load reopens the add-on link")

        // Apple TV: the same helper for every warm, the capture, the refresh and the adoption.
        expect(tv.contains("var transport: PreparedTransport?"), "the tvOS prepared value carries its capture")
        expect(occurrences(tv, "PlayerMediaRequestIdentity.warmRequest(") >= 3 && !tv.contains("URLRequest(url: pre.url)"),
               "the tvOS warm, keep warm and refresh share the identity helper")
        let tvWarm = region(tv, from: "private func warmNextIfReady() {", to: "private func keepPreparedTorrentWarmIfDue() {")
        expect(tvWarm.contains("BoundedRangeWarmup.probe(") && tvWarm.contains("recordPreparedTransport("),
               "the tvOS warm keeps its receipt and captures the final URL")
        expect(tv.contains("PreparedTransportPolicy.capture(") && tv.contains("private func refreshPreparedTransportIfDue()")
                   && tv.contains("PreparedTransportPolicy.nearCreditsRefreshDue("),
               "tvOS refreshes a retained HTTP link near the credits")
        expect(precedes(tv, "keepPreparedTorrentWarmIfDue()\n", "refreshPreparedTransportIfDue()\n"),
               "the refresh runs on the same tick as the torrent keep warm")
        let tvAdvance = region(tv, from: "DiagnosticsLog.log(\"binge\", \"auto-next PRELOAD:",
                               to: "let preparedTorrentAdopted = consumePreparedEpisode(pre)")
        expect(tvAdvance.contains("PreparedTransportPolicy.adoptedURL(") && tvAdvance.contains(killSwitch)
                   && tvAdvance.contains("finalTransport: finalTransport"),
               "the tvOS advance adopts the capture behind the switch")
        let tvLoad = region(tv, from: "private func loadIntoPlayer(_ url: URL, headers: [String: String]?, live: Bool,",
                            to: "let issuedToken = candidateToken == player.activeLoadToken ? candidateToken : nil")
        expect(tvLoad.contains("finalTransport: URL? = nil") && tvLoad.contains("mpv.configureFinalTransport(addonURL: url)")
                   && tvLoad.contains("route = \"libmpv-final\""),
               "the tvOS libmpv direct lane opens the final URL")
        expect(tv.contains("finalTransportFallback.arm(owner: issuedToken)")
                   && tv.contains("finalTransportFallback.takeFallback(failedOwner: loadToken, hasStartedPlaying: hasStartedPlaying)"),
               "tvOS arms and takes the same one fallback")

        if failed.isEmpty {
            print("ALL PASS (\(passed) checks)")
        } else {
            print("\(failed.count) FAILED of \(passed + failed.count)")
            exit(1)
        }
    }
}
