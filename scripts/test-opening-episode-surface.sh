#!/usr/bin/env bash
# The opening episode must follow a switch from AVPlayer to libmpv on every Apple player.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${OPENING_EPISODE_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out="$(mktemp -d "$root/opening-episode.XXXXXX")"
trap 'rm -rf "$out"' EXIT
python3 -I - "$out/OpeningEpisodeSurface.swift" <<'PYTHON'
import re, sys

def cut(text, start, end):
    at = text.index(start)
    return text[at:text.index(end, at) + len(end)]

def optional(text, start, end):
    return cut(text, start, end) if start in text else ""

out = ["import Foundation"]
for name, path in (("TVSurface", "app/SourcesTV/TVPlayerView.swift"),
                   ("PhoneSurface", "app/Sources/PlayerScreen.swift")):
    source = open(path, encoding="utf-8").read()
    handler = source[source.index("private func handleProperty("):]
    block = cut(handler, "        if let loadToken, let transfer = engineSurfaceTransfer,", "engineSurfaceTransfer = nil\n        }\n")
    demote = cut(source, "private func demoteAVPlayerToMPV(", "private func awaitReplacementMPVMount(")
    after = demote[demote.index("await awaitReplacementMPVMount("):]
    moved = re.findall(r"^ +moveOpeningEpisode\(.*\)$", after, re.M)
    # Only PlayerScreen parks whether the file can seek.
    seekable = "var deferredSeekable: Bool?" in source
    hop = cut(source, "if let pending = pendingAdvance, pending.issued, !hasStartedPlaying,", "return false }")
    assert "let token = pending.loadToken, coordinator.player?.activeLoadToken == token" in hop, name
    # A switch of player loads the file once more only while nobody reported on it, and the chosen speed always follows.
    again = source.split("let openingToken = pendingAdvance?.loadToken\n")[1:]
    assert len(again) == 2, name
    for part in again:
        first, rest = part.split(".milliseconds(400))", 1)[1].split(".milliseconds(700))", 1)
        assert first.index("guard !loadFailed, pendingAdvance?.loadToken == openingToken else { return }") < first.index("guard "
            + first.split("guard ")[2]), name
        speed = rest.split("else { return }", 1)[0]
        assert "reissueMediaGeneration == resumeRetryGeneration" in speed and "reissuePendingVideoID" not in speed, name
    # A wait for the second player that was given up ends without a message.
    wait = cut(source, "private func awaitReplacementMPVMount(", chr(10) + "    }" + chr(10))
    silent = wait[wait.rindex("guard !Task.isCancelled"):]
    assert silent.index("avToMPVHandoff == nil") < silent.index("else { return nil }") < silent.index("avToMPVHandoffBlocked = true"), name
    out.append(f"""
@MainActor final class {name}: OpeningEpisodeSurface {{
    struct Pending {{
        var issued = false, terminal = false
        var loadToken: PlayerLoadToken?
        var deferredDuration: Double?
        var deferredTrackList = false
        {"var deferredSeekable: Bool?" if seekable else ""}
    }}
    struct Player {{ var activeLoadToken: PlayerLoadToken?; func pause() {{}} }}
    struct Coordinator {{ var player: Player? }}
    struct Choice {{ var audioLanguage: String? = "en" }}
    final class Hold {{
        var load: PlayerLoadToken?
        func begin(_ player: Player?, loadToken: PlayerLoadToken) {{ if player?.activeLoadToken == loadToken {{ load = loadToken }} }}
    }}
    enum BingeHandoff {{ struct Recorder {{ func bind(owner: PlayerLoadToken) {{}} }}; static let recorder = Recorder() }}
    var coordinator = Coordinator(), pendingAdvance: Pending?
    var supersededAdvance: (pending: Pending, Void)?
    var committedLoadToken: PlayerLoadToken?, demotedEngineLoadToken: PlayerLoadToken?
    var engineSurfaceTransfer: AppleEngineSurfaceTransfer<PlayerLoadToken, SurfaceContext>?
    var incomingEpisodeChoice: Choice? = Choice(), incomingAudioHold = Hold()
    var generation = 1, switchingEpisode = false, isAVPlayerActive = false, currentPickWasExplicit = false
    var recoveryPauseOwner: PlayerLoadToken?, recoveryPauseTarget = 0.0, recoveryPauseIntent = false
    var resumeSeconds: Double?, avSurfaceResumeOrigin: Double?, currentTime = 0.0
    init() {{}}
    func bindIncomingTransportIntent(to token: PlayerLoadToken) {{}}
    func enginePauseForSurface(engine: DeferredResumeSeekReconciliationPolicy.Engine) -> Bool {{ false }}
    func resumeSurfaceContext(engine: DeferredResumeSeekReconciliationPolicy.Engine) -> SurfaceContext {{ .init(episode: generation) }}

    var active: PlayerLoadToken? {{ get {{ coordinator.player?.activeLoadToken }} set {{ coordinator.player = .init(activeLoadToken: newValue) }} }}
    var owner: PlayerLoadToken? {{ pendingAdvance?.loadToken }}
    var keepsOldFacts: Bool {{ pendingAdvance?.deferredDuration != nil || pendingAdvance?.deferredTrackList == true{" || pendingAdvance?.deferredSeekable != nil" if seekable else ""} }}
    var heldSound: PlayerLoadToken? {{ incomingAudioHold.load }}
    func issue(_ token: PlayerLoadToken, outgoing: PlayerLoadToken) {{
        committedLoadToken = outgoing
        pendingAdvance = .init(issued: true, loadToken: token, deferredDuration: 1, deferredTrackList: true{", deferredSeekable: true" if seekable else ""})
    }}
    func supersede(with token: PlayerLoadToken?, issued: Bool) {{ pendingAdvance = .init(issued: issued, loadToken: token) }}
    func demote(from old: PlayerLoadToken) {{
        pendingAdvance?.terminal = true
        demotedEngineLoadToken = old
        engineSurfaceTransfer = .init(retiringOwner: old, context: resumeSurfaceContext(engine: .libmpv))
    }}
    func receive(_ token: PlayerLoadToken) {{
        let loadToken: PlayerLoadToken? = token
{block}    }}
    func mounted(_ token: PlayerLoadToken) {{
        let mpvToken = token
        _ = mpvToken
{chr(10).join(moved)}
    }}
    func route(_ token: PlayerLoadToken) -> EpisodePlaybackIdentity.TerminalEventRoute {{ terminalRoute(for: token) }}
    func canCommit(_ token: PlayerLoadToken) -> Bool {{
        pendingAdvance?.terminal == false && PlayerLoadProvenanceState.canCommit(
            callbackToken: token, activeToken: coordinator.player?.activeLoadToken, pendingToken: pendingAdvance?.loadToken)
    }}
    func canHop() -> Bool {{ pendingAdvance?.loadToken != nil && coordinator.player?.activeLoadToken == pendingAdvance?.loadToken }}
{cut(source, "    private func terminalRoute(for loadToken:", chr(10) + "    }" + chr(10))}
{optional(source, "    private func moveOpeningEpisode(", chr(10) + "    }" + chr(10))}
}}""")
open(sys.argv[1], "w", encoding="utf-8").write("\n".join(out) + "\n")
PYTHON
# The players' ownership rules, cut from the shared model file.
{
    echo 'import Foundation'
    models=app/SourcesShared/CoreModels.swift
    sed -n '/^struct PlayerLoadToken/,/^}$/p' "$models"
    echo 'enum PlayerLoadProvenanceState {'
    sed -n '/^    static func accepts(callbackToken: /,/^    }$/p; /^    static func canCommit(callbackToken: /,/^    }$/p' "$models"
    echo '}'
    echo 'enum EpisodePlaybackIdentity {'
    sed -n '/^    enum TerminalEventRoute/,/^    }$/p; /^    static func terminalEventRoute(/,/^    }$/p' "$models"
    echo '}'
    sed -n '/^struct AppleEngineSurfaceTransfer</,/^}$/p' app/Sources/Player/ApplePlaybackRecoveryPolicy.swift
} >"$out/Ownership.swift"
xcrun swiftc -parse-as-library -module-cache-path "$root/opening-episode-cache" \
    app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift \
    "$out/Ownership.swift" "$out/OpeningEpisodeSurface.swift" app/Tests/OpeningEpisodeSurfaceTests.swift -o "$out/check"
"$out/check"
