#!/usr/bin/env bash
# A link that dies goes on: fresh link, the same link, a copy, and only then the message. Real functions of both players.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/dead-link.XXXXXX)
trap 'rm -rf "$out"' EXIT
refresh=app/SourcesShared/AppleDirectSourceRefresh.swift
for host in TV Touch; do
    source=app/SourcesTV/TVPlayerView.swift
    if [[ "$host" == Touch ]]; then source=app/Sources/PlayerScreen.swift; fi
    {
        echo 'import Foundation'
        echo "let HOST = \"$host\""
        echo 'struct AppleDirectSourceRefresh: Sendable {'
        echo '    let answer: @MainActor @Sendable () async -> Replacement?'
        sed -n '/^    static let playedLongEnough/p; /^    struct Budget {/,/^    }$/p; /^    struct Search {/,/^    }$/p; /^    static func denied(/,/^    }$/p; /^    static func transportFailure(/,/^    }$/p' "$refresh"
        echo '}'
        sed -n '/^enum SeekEOFRecoveryContinuationPolicy {/,/^}$/p' app/Sources/Player/CacheShedPolicy.swift
        sed -n '/^enum DeferredResumeUserSeekPolicy {/,/^}$/p' app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift
        sed -n '/^enum InitialResumeUserIntentPolicy {/,/^}$/p' app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift
        echo 'enum DeferredResumeFloorPolicy {'
        sed -n '/^    static func armedFloor(/,/^    }$/p' app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift
        echo '}'
        echo 'extension EpisodicAssetSanityPolicy {'
        sed -n '/^    enum Recovery: Equatable {/,/^    }$/p; /^    static func recovery($/,/^    }$/p' app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift
        echo '}'
        echo 'final class Player: PlayerBase {'
        sed -n '/^    private func leaveDeadLink(/,/^    }$/p; /^    private func refreshMountedSource(/,/^    }$/p
                /^    private func handleMidPlayFailure(/,/^    }$/p; /^    private func handleLoadFailure(/,/^    }$/p
                /^    private func beginEpisodeSearchClock(/,/^    }$/p
                /^    private var copyGroups: /,/^    }$/p
                /^    private func scheduleReconnect(/,/^    }$/p; /^    private func awaitCopy(/,/^    }$/p
                /^    private var pickNeverPlayed: /p; /^    private var isReplacingDeadLink: /,/^    }$/p
                /^    private func noteWatchedFile(/,/^    }$/p; /^    private func resumeDeadLinkSearch(/,/^    }$/p
                /^    private func reopenSlowPick(/,/^    }$/p; /^    private func keepMountedEpisode(/,/^    }$/p
                /^    private func handleRejectedEpisodicAsset(/,/^    }$/p
                /^    private func handleExhaustedSeekEOFRecovery(/,/^    }$/p
                /^    private func recoverFromUnsettledResume(/,/^    }$/p' "$source"
        echo '    func caps() -> (height: Int?, lines: Int?) {'
        sed -n '/^        let first = currentPickWasExplicit/,/^        let lines = first/p' "$source"
        echo '        return (watched, lines)'
        echo '    }'
        if [[ "$host" == TV ]]; then
            sed -n '/^    private func holdIssuedSeek(/,/^    }$/p; /^    private func maybeResume(/,/^    }$/p' "$source" | sed 's/private //'
            sed -n '/^    private var awaitingAccountResume:/,/^    }$/p; /^    private func bindInitialResume(/,/^    }$/p' "$source" | sed 's/private //'
            echo '    func answer(_ resumeSeconds: Double, lookup: UUID) {'
            echo '        let session = playbackSessionID, m = curMeta, viewer = playbackMutationTarget'
            echo '        defer { if initialResumeLookup?.id == lookup { initialResumeLookup = nil } }'
            sed -n '/^                        guard !leftPlayback, !Task.isCancelled, initialResumeLookup?.id == lookup/,/^                        maybeRouteToDefaultExternalPlayer()$/p' "$source"
            echo '    }'
            # A later failure on another link or episode gets its own wait for returning add-ons.
        sed -n '/^    private func resetRuntimeForIssuedSourceSwitch(/,/^    }$/p' "$source" | grep -F 'awaitedFreshSources = false' >/dev/null
        grep -B 1 '^        pendingAdvance = PendingEpisodeAdvance(' "$source" | grep -F 'awaitedFreshSources = false' >/dev/null
        # The bar, the restart and a watch party note their jump only there.
            [[ $(grep -cE '^ +inFlightSeekTarget = (0|scrubTarget)( |$)' "$source") == 0 && $(grep -c 'holdIssuedSeek(at: ' "$source") == 4 ]]
        else
            echo '    func holdIssuedSeek(at target: Double) {}'
            echo '    func maybeResume() {}'
            sed -n '/^    private func seekAfterFirstFrame(/,/^    }$/p' "$source"
            echo '    func bindInitialResume(to url: URL, live: Bool, continuing: Bool) {}'
            echo '    func answer(_ resumeSeconds: Double, lookup: UUID) {}'
            # An episode that resolves to the running one keeps the timer of a link that is still opening.
            grep -qF 'if isOpening { startLoadTimeout() } else { resumeDeadLinkSearch() }' "$source"
        fi
        # Exercise the seek branch until it submits a target to the newly opened file.
        sed -n '/^    private func cancelPending.*ResumeForUserSeek(/,/^    }$/p' "$source" |
            sed '/if trackerResume != nil/d; /repeatedBuffering.reset()/d'
        echo '    func jump(_ intent: DeferredResumeUserSeekPolicy.Intent) -> Bool {'
        sed -n '/^        \/\/ Nothing can be sought while another link is looked for/,/^    }$/p' "$source" |
            sed 's/launch: resumeSeconds)/launch: resumeSeconds ?? 0)/'
        # The engine says nothing about the position of a file that it has stopped for good.
        sed -n '/^    private nonisolated func emit(/,/^    }$/p' app/Sources/Player/MPVMetalViewController.swift |
            grep -qF 'if name == MPVProperty.timePos, self.seekEOFTerminalPark.owner == capturedToken { return }'
        # A moment of playing time, as far as it decides whether the file counts as running again.
        echo '    func tick() {'
        echo '        if let mpv = coordinator.player as? MPVMetalViewController, mpv.parked != nil, mpv.parked == mpv.activeLoadToken { return }'
        sed -n '/^                \/\/ It was stopped for the search/,/^                noteWatchedFile()$/p' "$source"
        echo '        if !hasStartedPlaying {'
        echo '            guard let owner = coordinator.player?.activeLoadToken else { return }'
        echo '            let event = (loadToken: owner, seconds: currentTime)'
        sed -n '/^                    hasStartedPlaying = true$/,/^                    if isReplacingDeadLink, pendingLibmpvResumeSeek != nil/p' "$source"
        echo '            firstFrame()'
        echo '            let d = event.seconds'
        sed -n '/^                    if let t = pendingLibmpvResumeSeek {$/,/^                    }$/p' "$source"
        echo '        }'
        echo '    }'
        # The reload itself belongs to the engine. Its refusal of a one-use address is part of this ladder.
        echo '    func retryLoad(resetAutoRetries: Bool = true, replayingEpisode: Bool = false) {'
        sed -n '/^    private func retryLoad(/,/^    }$/p' "$source" |
            sed -n '/^        let mountedRef = /,/^        if mountedRef?.nativeUsenetLease?.isClosed == true {/p' | sed '$d'
        echo '        reload()'
        echo '    }'
        echo '    override func fail(_ reason: String) {'
        echo '        let isAVPlayerActive = false, isAetherEngineActive = false, loadToken = coordinator.player?.activeLoadToken, data: Any? = reason'
        sed -n '/^            if let reason = data as? String, loadToken == coordinator.player?.activeLoadToken,$/,/{ return }$/p' "$source"
        echo '        if hasStartedPlaying { handleMidPlayFailure(reason, loadToken: loadToken) } else { handleLoadFailure(reason) }'
        echo '    }'
        # From the question on. Before it only the slow start of a torrent or a remux is told apart.
        echo '    override func timeout() { handleStartTimeout() }'
        echo '    override func noteLeft(_ left: CoreStream?) {'
        sed -n '/^        if watchedFile == nil, let left {/p' "$source"
        echo '    }'
        echo '    private func handleStartTimeout() {'
        sed -n '/^        if refreshMountedSource("start timeout")/,/^    }$/p' "$source"
        echo '}'
    } | sed 's/^    private func /    func /; s/^    private var /    var /' > "$out/$host.swift"
    xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path "$out/cache" \
        "$out/$host.swift" app/Sources/Player/PlayerAudioDelayControl.swift app/Tests/DeadLinkLadderTests.swift -o "$out/$host"
    "$out/$host"
done
