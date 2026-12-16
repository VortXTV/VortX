#!/usr/bin/env bash
# Run the Apple TV menu closures and direct-layer guards without launching the app.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir="$(mktemp -d app/build/tv-pip.XXXXXX)"
python3 - "$dir" <<'PY'
from pathlib import Path
import plistlib, sys
out = Path(sys.argv[1])
tv = Path("app/SourcesTV/TVPlayerView.swift").read_text()
av = Path("app/Sources/Player/AVPlayerEngine.swift").read_text()
adapter = Path("app/Sources/Player/AetherEngine/AetherEngineController.swift").read_text()
plist = plistlib.loads(Path("app/ResourcesTV/Info-tvOS.plist").read_bytes())
checks = [
    ("shared TV background mode is audio only", plist.get("UIBackgroundModes") == ["audio"]),
    ("settings presents the native action", "if let row = pictureInPictureRow()" in tv),
    ("profile and account changes retire PiP", tv.count("retirePictureInPictureForViewerChange()") >= 4),
    ("same-account credentials, native sessions and picker admissions are observed",
        "VortXSyncManager.credentialScopeDidChangeNote" in tv and "CoreBridge.xperienceContextChangedNote" in tv
        and tv.count("reconcilePictureInPictureViewer()") >= 4),
    ("Aether admission uses the physical input", "TVPictureInPictureInput.supports(input)" in adapter and
        "wire(generation: generation, input: url)" in adapter and "guard supportsPictureInPicture" in adapter),
    ("reused AVPlayer layers reconcile before item observation", "reconcileTVPictureInPicture()" in
        av[av.index("private func observe(_ item: AVPlayerItem"):av.index("observations.append(item.observe(\\.status")]),
]
for name, ok in checks:
    print("PASS" if ok else "FAIL", name)
if not all(ok for _, ok in checks):
    sys.exit(1)
def block(source, start, end):
    offset = source.index(start)
    return source[offset:source.index(end, offset)]
state = block(av, "enum AVPlayerPictureInPictureCommand:", "// MARK: - Stall telemetry episode")
inputs = block(av, "enum TVPictureInPictureInput {", "extension AVPictureInPictureController")
mount = block(av, "    private var supportsTVPictureInPicture:", "\n    #endif")
menu = block(tv, "    private struct PictureInPictureRequest:", "    private func playerSettingsRows()")
classifier = block(tv, "    private func streamingServerTorrentHash(of", "\n    }") + "\n    }"
admission = block(tv, "        let issuedToken = candidateToken == player.activeLoadToken", "\n        DiagnosticsLog")
fixture = Path("app/Tests/TVPictureInPictureTests.swift").read_text()
(out/"Replay.swift").write_text(state + inputs + fixture.replace("    // Direct controller methods", mount)
                               .replace("    // Current streaming server classifier", classifier)
                               .replace("        // Accepted load boundary", admission)
                               .replace("    // Player Settings methods", menu))
PY
flags=(-swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library)
xcrun swiftc "${flags[@]}" -D VORTX_AETHER_ENGINE "$dir/Replay.swift" -o "$dir/replay"
"$dir/replay"
xcrun --sdk appletvos swiftc -sdk "$(xcrun --sdk appletvos --show-sdk-path)" -target arm64-apple-tvos18.0 \
  -typecheck "${flags[@]}" -D VORTX_AETHER_ENGINE "$dir/Replay.swift"
echo "PASS tvOS SDK typecheck of remote controls and native AVPlayer ownership"
