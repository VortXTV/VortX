// Source-region contract for the iOS and macOS next-episode refresh.
//
//   bash scripts/test-prepared-episode-retention.sh
//
// PlayerScreen.swift and the iOS preparer cannot be compiled on their own, so the wiring that keeps a
// refresh on the retained source is pinned here as text. A refresh (the 75 percent window or the thirty
// minute expiry) re-warms the value the viewer will advance into; it never re-runs add-on fetch or ranking,
// and a refreshed value that names a different source is never admitted over the retained one.

import Foundation

@main
struct PreparedEpisodeRefreshWiringTests {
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
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        func source(_ path: String) -> String {
            (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        /// The text from `start` up to (not including) the first `end` after it, or "" when either is missing.
        func region(_ text: String, from start: String, to end: String) -> String {
            guard let lower = text.range(of: start),
                  let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else { return "" }
            return String(text[lower.lowerBound..<upper.lowerBound])
        }
        func precedes(_ text: String, _ first: String, _ second: String) -> Bool {
            guard let a = text.range(of: first), let b = text.range(of: second) else { return false }
            return a.lowerBound < b.lowerBound
        }

        let player = source("app/Sources/PlayerScreen.swift")
        let preparer = source("app/SourcesiOS/iOSNextEpisodePreparer.swift")
        let detail = source("app/SourcesiOS/iOSDetailView.swift")
        let rootView = source("app/SourcesiOS/iOSRootView.swift")
        let tv = source("app/SourcesTV/TVPlayerView.swift")
        expect(!player.isEmpty && !preparer.isEmpty && !detail.isEmpty && !rootView.isEmpty && !tv.isEmpty,
               "every wired source file is readable")

        // PlayerScreen: the refresh branch calls the same-source rewarm closure, never the full warm.
        expect(
            player.contains(
                "var rewarmNextEpisode: ((PlayerEpisodeStream, NextEpisodePreparationRequest) async -> PreparedEpisodeRewarm)? = nil"
            ),
            "PlayerScreen exposes a same-source rewarm closure next to warmNextEpisode"
        )
        let warmNext = region(player, from: "private func warmNextIfNeeded()", to: "private func takePreparedEpisode(")
        expect(!warmNext.isEmpty, "the warmNextIfNeeded region is present")
        let refreshBranch = region(warmNext, from: "if attempt.refreshesReadyValue {", to: "} else {")
        expect(
            refreshBranch.contains("await rewarm(retained, request)") && !refreshBranch.contains("await warm("),
            "a refresh re-warms the retained value and never re-runs the full preparation"
        )
        expect(
            warmNext.contains("let retained = attempt.refreshesReadyValue ? preparedEpisode : nil")
                && warmNext.contains("let rewarm = rewarmNextEpisode"),
            "the refresh captures the retained value it re-warms"
        )
        expect(
            precedes(warmNext, "admitsRefreshReplacement(", "nextEpisodeAttemptPolicy.complete("),
            "the replacement guard runs before the attempt completes"
        )
        expect(
            warmNext.contains("succeeded: accepted && admitted"),
            "a refreshed value naming another source completes as kept previous"
        )
        expect(
            warmNext.contains("next prepare refresh rejected reason=identity"),
            "a rejected refresh is logged with its reason"
        )
        // Only a link the server says is gone (404, 410, or a 403 its second probe repeats) drops the value.
        // A busy server (408, 425, 429, 5xx) keeps it and the policy warms it once more after a backoff.
        let refusal = region(warmNext, from: "nextEpisodeAttemptPolicy.rewarmRefused(",
                             to: "guard accepted, completion == .ready, let result else {")
        expect(
            !warmNext.contains("provesDeadLink(")
                && warmNext.contains("nextEpisodeAttemptPolicy.rewarmRefused(attempt, statusCode: status")
                && precedes(refusal, "case .deadLink:", "nextEpisodeAttemptPolicy.retainedValueDied()")
                && precedes(refusal, "nextEpisodeAttemptPolicy.retainedValueDied()",
                            "invalidatePreparedEpisode(reason: \"rewarm dead link")
                && refusal.contains("resetAttemptPolicy: false"),
            "only a dead-link status on the rewarm drops the value and the advance resolves cold"
        )
        expect(
            precedes(refusal, "case .retryScheduled", "rewarm transient status=")
                && precedes(refusal, "case .kept", "rewarm kept status="),
            "a busy server keeps the value, retries once and says so in the log"
        )
        expect(
            precedes(warmNext, "guard accepted, completion == .ready, let result else {", "preparedEpisode = result")
                && precedes(warmNext, "preparedEpisode = result", "persistPreparedPick(result"),
            "only a completed ready value replaces the retained value and the Up next pick"
        )

        // A retained raw torrent is re-warmed once near the credits: the policy is told what the retained value
        // is, and the keep warm runs through the same rewarm branch.
        expect(
            player.contains("var isRawTorrent: Bool")
                && warmNext.contains(
                    "retainedIsRawTorrent: preparedEpisode?.meta.videoId == nextID && preparedEpisode?.isRawTorrent == true"
                ),
            "the attempt policy knows when the retained value is a raw torrent"
        )

        // The preparer's rewarm reuses only the transport tail of prepare.
        let rewarm = region(preparer, from: "func rewarm(", to: "private func prepare(")
        expect(!rewarm.isEmpty, "the preparer declares rewarm before prepare")
        expect(
            !rewarm.isEmpty && !rewarm.contains("warmFetchEpisodeSourceGroups")
                && !rewarm.contains("rankedCandidates")
                && !rewarm.contains("awaitAuxiliarySettlement") && !rewarm.contains("providers(seriesID"),
            "rewarm never fetches add-ons or ranks candidates"
        )
        expect(
            rewarm.contains("iOSResolveRankedEpisodeCandidate([retained.stream]"),
            "a debrid value re-resolves its own stream as the only candidate"
        )
        expect(
            rewarm.contains("prepareWarmTorrentEngine(retained.stream, request: request)"),
            "a raw torrent value re-creates its own engine under the refresh lease"
        )
        expect(
            rewarm.contains("BoundedRangeWarmup.fetch(") && rewarm.contains("rangeNotHonored(let statusCode)"),
            "the bounded range warm reports a refused status to the player"
        )

        expect(
            rewarm.contains("rawTorrent, request.nearCredits")
                && precedes(rewarm, "rangeNotHonored(let statusCode)", "PreparedTorrentAdmissionPolicy.keepWarmTailRange(")
                && rewarm.contains("BoundedRangeWarmup.fetch(tailRequest, range: tail)")
                && rewarm.contains("next prepare keep warm"),
            "the near-credits rewarm of a raw torrent reads a bounded tail after the head, and logs both reads"
        )

        // A raw torrent whose prepared head warm is slow or short is not kept: prepare fails into the normal
        // retries and its deferred cleanup retires the engine once.
        let prepare = region(preparer, from: "private func prepare(", to: "private struct AuxiliarySnapshot")
        expect(!prepare.isEmpty, "the preparer's prepare region is present")
        expect(
            precedes(prepare, "let warmStarted = ProcessInfo.processInfo.systemUptime", "BoundedRangeWarmup.probe(snapshot")
                && prepare.contains("let warmElapsed = ProcessInfo.processInfo.systemUptime - warmStarted"),
            "prepare times the bounded head warm"
        )
        expect(
            prepare.contains("PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: rawTorrent")
                && precedes(prepare, "PreparedTorrentAdmissionPolicy.admitsWarm(", "retainLease = true")
                && prepare.contains("next prepare torrent warm refused"),
            "prepare refuses a slow or short raw torrent warm before it retains the engine, and logs it"
        )

        // Both iOS and macOS lanes wire the rewarm.
        expect(
            detail.contains("rewarmNextEpisode: launch.downloadedPlayback == nil")
                && detail.contains("nextEpisodePreparer.rewarm("),
            "the detail lane wires rewarm next to warmNextEpisode"
        )
        expect(
            rootView.contains("rewarmNextEpisode: item.rewarmNextEpisode")
                && rootView.contains("rewarmNextEpisode: rewarmNextEpisode")
                && rootView.contains("preparer.rewarm("),
            "the Continue Watching lane wires rewarm next to warmNextEpisode"
        )

        // tvOS lock: the transport warm reads the URL of the pick it already holds and never re-resolves.
        let tvWarm = region(tv, from: "private func warmNextIfReady()",
                            to: "/// Prepare the raw-torrent engine under an owned")
        expect(
            tvWarm.contains("let url = pre.url") && !tvWarm.contains("resolvePreloadedEpisode")
                && !tvWarm.contains("rankedCandidates("),
            "the tvOS transport warm re-warms the held pick and never re-resolves"
        )
        // tvOS applies the same rate gate to its 32 MiB head: a slow or short raw torrent is discarded, and the
        // credits attempt may prepare again.
        expect(
            precedes(tvWarm, "let warmStarted = ProcessInfo.processInfo.systemUptime", "BoundedRangeWarmup.probe(")
                && tvWarm.contains("PreparedTorrentAdmissionPolicy.admitsWarm(")
                && tvWarm.contains("requestedBytes: Self.nextEpisodeLibmpvWarmPrefixBytes")
                && precedes(tvWarm, "PreparedTorrentAdmissionPolicy.admitsWarm(", "let retained = await MainActor.run"),
            "the tvOS transport warm times its head and gates a raw torrent before keeping it"
        )
        expect(
            tvWarm.contains("discardPreparedEpisode(pre, reason: \"slow raw torrent warm\")")
                && tvWarm.contains("preload torrent warm refused"),
            "tvOS discards a slow or short raw torrent and logs it"
        )
        // tvOS applies the same dead-link rule to its transport warm: a busy server keeps the pick and warms it
        // once more after a backoff; only 404, 410 or a confirmed 403 discards it.
        expect(
            !tvWarm.contains("provesDeadLink(")
                && tvWarm.contains("warmRefusalRetry.refused(statusCode: status")
                && precedes(tvWarm, "case .deadLink", "discardPreparedEpisode(pre, reason: \"dead prepared link\")")
                && precedes(tvWarm, "case .retryScheduled", "warm transient status=")
                && tv.contains("warmRefusalRetry.takeDueRetry(now:"),
            "the tvOS transport warm drops only a dead link and retries a busy server once"
        )

        // tvOS keeps its prepared raw torrent warm once inside the last 100 s: the head again and a bounded tail
        // of the pick it already holds, never a new selection.
        let tick = region(tv, from: "// Wake the provider (ranged read of the preloaded source)",
                          to: "case MPVProperty.seekable:")
        expect(
            precedes(tick, "warmNextIfReady()", "keepPreparedTorrentWarmIfDue()"),
            "the tvOS tick keeps a prepared raw torrent warm after its transport warm"
        )
        expect(
            tvWarm.contains("preloaded?.torrentWarmed = true"),
            "tvOS marks a raw torrent whose head warm was admitted"
        )
        let tvKeepWarm = region(tv, from: "private func keepPreparedTorrentWarmIfDue()",
                                to: "/// Prepare the raw-torrent engine under an owned")
        expect(
            tvKeepWarm.contains("PreparedTorrentAdmissionPolicy.keepsWarmNow(")
                && tvKeepWarm.contains("preloaded?.torrentKeptWarm = true")
                && tvKeepWarm.contains("PlayerMediaRequestIdentity.warmRequest(")
                && tvKeepWarm.contains("url: pre.url, headers: pre.stream.requestHeaders, range: 0...(headBytes - 1)")
                && tvKeepWarm.contains("PreparedTorrentAdmissionPolicy.keepWarmTailRange(")
                && tvKeepWarm.contains("range: tail")
                && tvKeepWarm.contains("preload keep warm"),
            "the tvOS keep warm reads the head and a bounded tail of the held pick once, and logs both reads"
        )
        expect(
            !tvKeepWarm.isEmpty && !tvKeepWarm.contains("resolvePreloadedEpisode")
                && !tvKeepWarm.contains("rankedCandidates("),
            "the tvOS keep warm never re-resolves"
        )

        expect(
            precedes(warmNext, "retainedOwner.isCurrent", "await rewarm(retained, request)")
                && warmNext.contains("preparedEpisodeChoice == choice")
                && warmNext.contains("sourceOwner = retainedOwner"),
            "a refresh cannot renew a retired provider or stamp old headers with a new source owner"
        )
        expect(
            warmNext.contains("if case .rejectedTorrent? = rewarmOutcome")
                && warmNext.contains("raw torrent rewarm refused")
                && rewarm.contains(".rejectedTorrent"),
            "a raw torrent warm that no longer qualifies cannot refresh the ready value"
        )
        expect(
            player.contains("es.preparedAlternatives") && prepare.contains("StreamRanking.episodeAlternatives(")
                && rewarm.contains("retained.preparedAlternatives")
                && tv.contains("pre.alternatives") && tv.contains("StreamRanking.episodeAlternatives("),
            "both prepared players have bounded alternatives before first-frame validation"
        )
        let tvPlay = region(tv, from: "private func play(episode", to: "/// FIRST-FRAME COMMIT")
        expect(
            precedes(tvPlay, "pre.torrentWarmed", "suspendNextEpisodePreparationForAdmission(")
                && tvPlay.contains("preloadTorrentLease?.canStartRangeWarmup == true")
                && tvWarm.contains("failed raw torrent warm") && tvKeepWarm.contains("raw torrent keep warm refused"),
            "a tvOS raw pick needs an admitted warm and a live lease even when the viewer advances early"
        )
        expect(
            precedes(tvWarm, "preloadedSourceOwner?.isCurrent == true", "let url = pre.url")
                && precedes(tvKeepWarm, "pre.choice == continuityChoice", "PlayerMediaRequestIdentity.warmRequest("),
            "the tvOS warm and keep-warm both verify retained source ownership before I/O"
        )
        expect(
            tvPlay.contains("choice?.keepsInstantSource == true, candidate.isTorrent, ref == nil { continue }")
                && tv.contains("if keepInstantSource, candidate.isTorrent, ref == nil { continue }"),
            "a failed debrid resolution cannot route the tvOS preload or cold advance through raw P2P"
        )
        for source in [player, tv] {
            let fallback = region(source, from: "private func nextUntriedStream()", to: "private func hopToNextSource(")
            expect(
                fallback.contains("StreamRanking.automaticEpisodeGroups(")
                    && fallback.contains("allowDebridResolution: false")
                    && fallback.contains("!languageRejectedStreams.contains(s.id)"),
                "synchronous automatic recovery keeps the class, quality and language constraints"
            )
            expect(
                fallback.contains("strictEpisode: true") && fallback.contains("sticky: choice.source")
                    && !fallback.contains("automaticEpisodeGroups(\n                currentSourceGroups, sticky:"),
                "mid-play failover ranks like the binge: the watched add-on and release first, then any qualifying source"
            )
        }

        if failed.isEmpty {
            print("ALL PASS (\(passed) checks)")
        } else {
            print("FAILED \(failed.count) of \(passed + failed.count) checks")
            exit(1)
        }
    }
}
