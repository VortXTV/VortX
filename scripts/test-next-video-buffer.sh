#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/next-video.XXXXXX)
trap 'rm -rf "$work"' EXIT
cat > "$work/Dependencies.swift" <<'SWIFT'
import Foundation
struct CoreStream {
    let isCommunityJavaScriptProvider = false
    let requestHeaders: [String: String]? = nil
    let vortxProvider: String? = nil
    let communityPlaybackGrant: UUID? = nil
}
enum DiagnosticsLog { static func log(_ category: String, _ text: String) {} }
enum DebridPublicURLPolicy { static func permits(_ url: URL) -> Bool { false } }
SWIFT
# Exercise the real socket timers against our own loopback listener. Restrict
# the test seam to this executable and this address.
cat app/SourcesShared/JSProviders/PinnedHTTPClient.swift > "$work/Transport.swift"
cat >> "$work/Transport.swift" <<'SWIFT'

extension PinnedHTTPClient {
    static func delayedSingleSend(_ local: URL, delayBudget: TimeInterval) async throws {
        var limits = Limits()
        limits.retryAfterSend = false
        let peer = Endpoint(address: "127.0.0.1", port: UInt16(local.port!), usesTLS: false,
                            tlsServerName: "localhost", hostHeader: "127.0.0.1:\(local.port!)")
        let request = "GET \(local.path) HTTP/1.1\r\nHost: \(peer.hostHeader)\r\nConnection: close\r\n\r\n"
        try await stream(peers: Array(repeating: peer, count: 8), bytes: Data(request.utf8), method: "GET",
                         deadline: ProcessInfo.processInfo.systemUptime + delayBudget, limits: limits,
                         onHead: { guard $0.statusCode == 200 else { throw Failure.invalidURL } }, onBody: { _ in })
    }
}
SWIFT
sources=("$work/Dependencies.swift" "$work/Transport.swift"
         app/SourcesShared/{NextEpisodePreparationWork,PreparedEpisodeRetentionPolicy,NextVideoBuffer}.swift
         app/Sources/Player/{StreamRequestHeaderPolicy,PlayerMediaRequestIdentity}.swift
         app/SourcesShared/JSProviders/{JSProviderURLPolicy,CommunityStreamGateway}.swift)
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    "${sources[@]}" app/Tests/NextVideoBufferTests.swift -o "$work/check"
"$work/check"

for player in app/Sources/PlayerScreen.swift app/SourcesTV/TVPlayerView.swift; do
    for action in 'updateNextVideo(position: position, accepted: accepted)' 'updateNextVideo(position: currentTime, accepted: true)' 'nextVideo.update(' 'nextVideo.take(' 'nextVideo.open(' \
                  'nextVideo.didLoad(' 'nextVideo.invalidate()' 'nextVideo.stop()'; do
        grep -Fq "$action" "$player" || { echo "FAIL missing $action in $player"; exit 1; }
    done
done
echo "Next video handoff present in both Apple player shells"

controller=app/Sources/Player/MPVMetalViewController.swift
if grep -F 'let redactedURL =' "$controller" | grep -Fq 'playURL.path'; then
    echo "FAIL player log includes access path"; exit 1
fi
grep -Fq 'isLocalPlaybackURL(finalTransportOrigin ?? playURL)' "$controller" || {
    echo "FAIL buffered file is using torrent read-ahead"; exit 1;
}
! grep -Fq 'CommunityStreamGateway.shared.invalidate()' app/SourcesShared/JSProviders/JSProviderSource.swift || {
    echo "FAIL unrelated provider change invalidates every local route"; exit 1;
}
