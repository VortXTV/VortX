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
        expect(
            warmNext.contains("PreparedEpisodeRewarmPolicy.provesDeadLink(")
                && precedes(warmNext, "nextEpisodeAttemptPolicy.retainedValueDied()",
                            "invalidatePreparedEpisode(reason: \"rewarm dead link")
                && warmNext.contains("resetAttemptPolicy: false"),
            "a definite HTTP error on the rewarm drops the value and the advance resolves cold"
        )
        expect(
            precedes(warmNext, "guard accepted, completion == .ready, let result else {", "preparedEpisode = result")
                && precedes(warmNext, "preparedEpisode = result", "persistPreparedPick(result"),
            "only a completed ready value replaces the retained value and the Up next pick"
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

        // A raw torrent whose prepared head warm is slow or short is not kept: prepare fails into the normal
        // retries and its deferred cleanup retires the engine once.
        let prepare = region(preparer, from: "private func prepare(", to: "private struct AuxiliarySnapshot")
        expect(!prepare.isEmpty, "the preparer's prepare region is present")
        expect(
            precedes(prepare, "let warmStarted = ProcessInfo.processInfo.systemUptime", "BoundedRangeWarmup.fetch(snapshot")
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
            precedes(tvWarm, "let warmStarted = ProcessInfo.processInfo.systemUptime", "BoundedRangeWarmup.fetch(")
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

        if failed.isEmpty {
            print("ALL PASS (\(passed) checks)")
        } else {
            print("FAILED \(failed.count) of \(passed + failed.count) checks")
            exit(1)
        }
    }
}
