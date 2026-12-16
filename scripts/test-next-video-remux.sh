#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/next-remux.XXXXXX)
trap 'rm -rf "$work"' EXIT
python3 - "$work/Controller.swift" <<'PY'
from pathlib import Path
import sys
engine = Path("app/Sources/Player/AVPlayerEngine.swift").read_text()
start = engine.index("    var canMountBufferedVideo:")
stop = engine.index("    private var configuredPreparedRemux:", start)
fixture = Path("app/Tests/NextVideoRemuxTests.swift").read_text()
fixture = fixture.replace("    /* ROUTING */", engine[start:stop])
fallback = Path("app/SourcesShared/PreparedTransportPolicy.swift").read_text()
fixture += "\n" + fallback[fallback.index("struct PreparedTransportFallback<"):]
retries = set()
load = engine[engine.index("    func loadFile("):engine.index("    private func cancelColdLocalRemuxPreparation()")]
assert load.index("nextVideoRemuxInput = nil") < load.index("guard admitNativeLoad")
assert load.index("if let adopted = adoptedPrepared") < load.index("buffered?.take(")
assert load.index("beginExternalEngineMount(") < load.index("buffered?.take(")
assert "input: bufferedInput ?? url" in engine
assert "bufferedInput: bufferedInput" in load
assert "url: url, headers: headers" in load
assert "mountedNextVideo = buffered" in load
teardown = engine[engine.index("    private func teardownRemux()"):].split("\n    }", 1)[0]
assert "mountedNextVideo?.retire()" in teardown
assert "mountedNextVideo?.retire()" in engine[engine.index("    isolated deinit"):]

for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"]:
    shell = Path(path).read_text()
    assert "nextVideo.openingInput(matching: finalTransport)" in shell
    assert "nextVideoRemuxInput = bufferedInput" in shell
    assert "bufferedInput?.takeForAether(active: isAetherEngineActive" in shell
    assert "|| (isAetherEngineActive && held.preparedRemux == nil)" in shell
    timeout = shell[shell.index("private func handleStartTimeout("):]
    assert timeout.index("if retryBufferedInputIfNeeded(owner: coordinator.player?.activeLoadToken)") < timeout.index('demoteAetherToMPV(reason: "start timeout")')
    manual = "performPlayerEngineSwitch" if "TVPlayerView" in path else "switchPlayerEngine"
    for method in [f"private func {manual}(", "private func demoteAetherToMPV("]:
        swap = shell[shell.index(method):].split("\n    }", 1)[0]
        stopped = swap[swap.index("coordinator.player?.stop()"):swap.index("engineSurfaceURLOverride = curURL")]
        assert "nextVideo.didLoad(nil)" in stopped, f"{path}: {method} leaked the old file"
        assert "finalTransportFallback.clear()" in stopped, f"{path}: {method} leaked retry authority"
    for failure in ["Episode ended before its first frame", "Source ended before the episode started"]:
        prefix = shell[:shell.index('handleLoadFailure("' + failure + '")')]
        pending = prefix[prefix.rindex("case .handlePending:"):]
        assert "retryBufferedInputIfNeeded(owner: loadToken)" in pending, f"{path}: no retry before {failure}"
        assert pending.index("retryBufferedInputIfNeeded(") < pending.index("pendingAdvance?.terminal = true")
    if "TVPlayerView" in path:
        assert 'route = "aether-buffered"' in shell and 'route = isAetherEngineActive ? "aether"' in shell
        assert "|| (isAetherEngineActive && pre.preparedRemux == nil)" in shell
    else:
        assert "|| (isAetherEngineActive && es.preparedRemux == nil)" in shell
        branch = shell[shell.index("if let aether = coordinator.player as? AetherEngineController, !aetherEngineFailed {"):]
        assert branch.index("retryBufferedInputIfNeeded(owner: loadToken)") < branch.index("demoteAetherToMPV(")
    assert shell.index("bufferedInput?.adopted == true") < shell.index("nextVideo.didLoad(")
    assert "acceptsBufferedVideo(held.url, stream: held.stream)" in shell
    assert "held.preparedRemux == nil" in shell
    assert "finalTransportFallback.arm(owner: issuedToken)" in shell
    assert shell.count("retryBufferedInputIfNeeded(owner: watchedLoadToken)") == 3
    failed = shell[shell.index("if let terminal = last {"):shell.index("switch AppleRemuxRecoveryPolicy.terminalDecision(")]
    assert "terminal.failed, ownerCurrent, retryBufferedInputIfNeeded" in failed
    retry = shell[shell.index("private func retryBufferedInputIfNeeded("):].split("\n    }", 1)[0]
    assert "player.activeLoadToken == owner" in retry
    assert "finalTransportFallback.takeFallback(failedOwner: owner, hasStartedPlaying: hasStartedPlaying)" in retry
    retries.add(retry + "\n    }")
assert len(retries) == 1
Path(sys.argv[1]).write_text(fixture.replace("/* RETRY */", retries.pop()))
print("Both Apple hosts connect the buffered opening to the local remuxer")
PY
xcrun swiftc -swift-version 6 -parse-as-library "$work/Controller.swift" -o "$work/check"
"$work/check"
