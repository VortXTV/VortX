#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/tracker-cut.XXXXXX)
trap 'rm -rf "$out"' EXIT
# Cover the real chip, resolver, presentation and measured-duration admission chain.
python3 - <<'PYTHON'
from pathlib import Path

tv = Path("app/SourcesTV/DetailView.swift").read_text()
touch = Path("app/SourcesiOS/iOSDetailView.swift").read_text()
assert "AcceptedTrackerResume.offer(for: meta" in tv
assert "AcceptedTrackerResume.offer(for: moviePlaybackMeta" in touch
assert tv.count("startAtSeconds: admittedStart.seconds, trackerResume: trackerResume") == 3
assert tv.count("startAtSeconds: serverStart ?? admittedStart.seconds, trackerResume: trackerResume") == 1
server = tv[tv.index("var serverStart: Double?"):tv.index("startAtSeconds: serverStart ??")]
assert "if stream.mediaServerPlaybackURL != nil, !fromStart, trackerResume == nil," in server
assert server.count("serverStart =") == 1
assert "serverStart = await ServerEditionPlayback.shared.offset(stream, meta: meta)" in server
assert "guard !Task.isCancelled, editionIsCurrent()" in server
assert server.index("partyLaunchIsCurrent") < server.index("guard serverStart != nil else") < server.index("sourcePlaybackMessage = ServerEditionPlayback.retryMessage")
assert touch.count("retryServerSelection: retryServerSelection") == 2
assert "lhs.retryServerSelection == rhs.retryServerSelection" in touch
assert ".onValueChange(of: retryServerSelection)" in touch
assert touch.count("resume: admittedResume.seconds ?? 0, meta: pm, trackerResume: resumeSuggestion") == 3
assert "trackerResume: req.trackerResume" in Path("app/SourcesTV/RootTabView.swift").read_text()
assert "trackerResume: launch.trackerResume" in touch
for page in [tv, touch]:
    assert "trackerPlaybackTask?.cancel()" in page and "trackerPlaybackTask = nil" in page
routes = tv[tv.index("private func playBestResolving("):tv.index("private var launchPlayerLabel:")]
assert routes.count("let engineVideoID = bindEngine(") == 4
# Reading the launch origin is synchronous. Nothing may suspend or mutate
# between the tracker admission check and the engine bind.
before_bind = []
for part in routes.split("let engineVideoID = bindEngine(")[:-1]:
    guard, origin = part.rstrip().splitlines()[-2:]
    assert origin.strip() in {
        "let launchOrigin = admittedSourceOrigin(for: resumeSource, clicked: nil, in: groups)",
        "let launchOrigin = admittedSourceOrigin(for: win.stream, clicked: nil, in: groups)",
        "let launchOrigin = admittedSourceOrigin(for: stream, clicked: sourceOrigin)",
    }
    before_bind.append(guard.strip())
assert before_bind == [
    "guard trackerChoiceIsCurrent(trackerResume) else { return }",
    "guard trackerChoiceIsCurrent(trackerResume) else { return }",
    "guard partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }",
    "guard partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }",
]
movie = touch[touch.index("private func playMovie("):touch.index("private func playTrailerStream(", touch.index("private func playMovie("))]
for route in movie.split("core.loadEnginePlayer(for:")[:-1]:
    assert "trackerChoiceIsCurrent()" in route.rsplit("await ", 1)[-1]
assert movie.count("core.loadEnginePlayer(for:") == 3
for path in ["app/SourcesTV/TVPlayerView.swift", "app/Sources/PlayerScreen.swift"]:
    source = Path(path).read_text()
    assert "trackerAttempt.bind(loadToken" in source and source.count("trackerAttempt.cancel()") >= 2
    chain = source[source.index("private func publishAssetSanityStartEffectsIfNeeded("):]
    assert chain.index("assetSanityAttempt.isAccepted(owner: loadToken)") < chain.index(
        "let historyDuration = automaticHistoryDuration(owner: loadToken)") < chain.index(
        "applyTrackerResume(owner: loadToken, duration: historyDuration)")
    if "PlayerScreen.swift" in path:
        assert "trackerResume?.isCurrent(for: curMeta) != false" in source
print("PASS both chip-to-player paths and all source admission branches")
PYTHON
shadow=app/SourcesShared/TraktPlaybackShadow.swift
{
    cat <<'SWIFT'
import Foundation
@MainActor final class TraktPlaybackShadow {
    static let shared = TraktPlaybackShadow()
    final class Storage {
        var progressByID = [String: Double]()
        var stateSessionID: TraktSessionID?
        func withLock<T>(_ body: (Storage) -> T?) -> T? { body(self) }
    }
    let storage = Storage()
    init() { storage.stateSessionID = TraktAuth.storedSessionID }
SWIFT
    sed -n '/private static let minimumSuggestionSeconds:/p; /private static let maximumSuggestionFraction:/p; /private static let staleLocalThresholdSeconds:/p; /^    func suggestion(/,/^    }$/p; /^    private static func episodeKey(/,/^    }$/p' "$shadow"
    echo '}'
} > "$out/Lookup.swift"
# Compile each real player dispatch against the same instrumented player.
for view in TVSurface TouchSurface; do
    source=app/SourcesTV/TVPlayerView.swift
    if [[ "$view" == TouchSurface ]]; then source=app/Sources/PlayerScreen.swift; fi
    {
        echo 'import Foundation'
        echo "@MainActor final class $view: PlayerFixture {"
        sed -n '/^    private var trackerLaunchOffset:/,/^    }$/p; /^    private func applyTrackerResume(/,/^    }$/p' "$source"
        echo '    func dispatch() {'
        echo '        initialOrigin = trackerLaunchOffset'
        echo '        applyTrackerResume(owner: 1, duration: 7200)'
        echo '        applyTrackerResume(owner: 1, duration: 9000)'
        echo '    }'
        echo '}'
    } > "$out/$view.swift"
done
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
  app/SourcesShared/ExternalSyncSessionPolicy.swift app/SourcesShared/TraktScrobbleProgressPolicy.swift \
  "$out/Lookup.swift" "$out/TVSurface.swift" "$out/TouchSurface.swift" app/SourcesShared/AcceptedTrackerResume.swift app/Tests/AcceptedTrackerResumeTests.swift -o "$out/test"
"$out/test"
