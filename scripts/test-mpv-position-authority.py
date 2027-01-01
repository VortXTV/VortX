#!/usr/bin/env python3
"""Exercise the real queued emit path with production position, provenance and seek policies."""
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
source = (root / "app/Sources/Player/MPVMetalViewController.swift").read_text()
models = (root / "app/SourcesShared/CoreModels.swift").read_text()
recovery = (root / "app/Sources/Player/CacheShedPolicy.swift").read_text()


def declaration(text, marker):
    start = text.index(marker)
    end = text.index("{", start) + 1
    depth = 1
    while depth:
        depth += (text[end] == "{") - (text[end] == "}")
        end += 1
    return text[start:end]


methods = [
    "private nonisolated func shouldEmitPosition(",
    "private nonisolated func acceptsCurrentSeekEvent(", "private nonisolated func acceptsSettledPosition(",
    "private nonisolated func acceptsCurrentPosition(", "private nonisolated func previewSeekStormHasFailed(",
    "private func deliversKeptOpenPosition(", "private nonisolated func emit(",
]
sample = source[source.index("case MPVProperty.timePos:"):source.index("case MPVProperty.pause:")]
assert sample.index("self.acceptsFreshOriginPosition(") < sample.index("self.shouldEmitPosition(") < sample.index("self.emit(")
assert "owner: originOwner, seconds: value, evidence: rawSeekEvidence," in sample
assert "let opening = ownsSharedProbeState && !startMuted && !startPaused && !loopPlayback && !live" in source
assert "!preservingSeekEOFRecovery && preparedTrailer == nil && sidecar == nil" in source
assert "loadStart == nil && (requestedOrigin == nil || requestedOrigin == 0)" in source
assert "initialPosition.begin(owner: opening ? issuedToken : nil)" in source
assert "initialPosition.begin(owner: nil)" in source
restart = source[source.index("case MPV_EVENT_PLAYBACK_RESTART:"):]
assert restart.index("state.initialPosition.take(") < restart.index("self.emit(MPVProperty.timePos,")
fixture = (root / "app/Tests/MPVPositionAuthorityControllerTests.swift").read_text()
fixture = fixture.replace("// EXTRACTED_MODELS", "\n".join(declaration(models, marker) for marker in [
    "struct PlayerLoadToken:", "struct PlayerTimePositionEvent:", "struct PlayerLoadProvenanceState:"
]))
fixture = fixture.replace("// EXTRACTED_RECOVERY", "\n".join(declaration(recovery, marker) for marker in [
    "struct SeekEOFRecoveryExhaustion:", "struct SeekEOFTerminalParkPolicy<", "struct SeekEOFRecoveryPolicy<"
]))
fixture = fixture.replace("// EXTRACTED_CONTROLLER_METHODS", "\n".join(declaration(source, marker) for marker in methods))
build = root / "app/build/mpv-position-authority"
build.mkdir(parents=True, exist_ok=True)
(build / "ControllerTests.swift").write_text(fixture)
subprocess.run([
    "swiftc", "-parse-as-library", "-warnings-as-errors",
    str(root / "app/Sources/Player/MPVProperty.swift"),
    str(root / "app/Sources/Player/MPVPreviewSeekStormPolicy.swift"),
    str(root / "app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift"),
    str(build / "ControllerTests.swift"), "-o", str(build / "controller-tests")
], check=True)
sys.exit(subprocess.run([str(build / "controller-tests")]).returncode)
