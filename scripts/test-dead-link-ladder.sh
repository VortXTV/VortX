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
        echo 'final class Player: PlayerBase {'
        sed -n '/^    private func leaveDeadLink(/,/^    }$/p; /^    private func refreshMountedSource(/,/^    }$/p
                /^    private func handleMidPlayFailure(/,/^    }$/p; /^    private func handleLoadFailure(/,/^    }$/p
                /^    private func scheduleReconnect(/,/^    }$/p; /^    private func awaitCopy(/,/^    }$/p
                /^    private var pickNeverPlayed: /p; /^    private var isReplacingDeadLink: /,/^    }$/p
                /^    private func noteWatchedFile(/,/^    }$/p; /^    private func resumeDeadLinkSearch(/,/^    }$/p
                /^    private func handleExhaustedSeekEOFRecovery(/,/^    }$/p
                /^    private func recoverFromUnsettledResume(/,/^    }$/p' "$source"
        if [[ "$host" == Touch ]]; then echo '    func resumeDeadLinkSearch() {}'; fi
        # A moment of playing time, as far as it decides whether the file counts as running again.
        echo '    func tick() {'
        sed -n '/^                \/\/ It was stopped for the search/,/^                noteWatchedFile()$/p' "$source"
        echo '        if !hasStartedPlaying { firstFrame() }'
        echo '    }'
        # The reload itself belongs to the engine. Its refusal of a one-use address is part of this ladder.
        echo '    func retryLoad(resetAutoRetries: Bool) {'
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
        echo '    private func handleStartTimeout() {'
        sed -n '/^        if refreshMountedSource("start timeout")/,/^    }$/p' "$source"
        echo '}'
    } | sed 's/^    private func /    func /; s/^    private var /    var /' > "$out/$host.swift"
    xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path "$out/cache" \
        "$out/$host.swift" app/Tests/DeadLinkLadderTests.swift -o "$out/$host"
    "$out/$host"
done
