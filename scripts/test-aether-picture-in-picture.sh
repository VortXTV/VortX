#!/usr/bin/env bash
# Real AVKit typecheck on both Apple platforms and deterministic callback replay.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir="$(mktemp -d app/build/aether-pip.XXXXXX)"
player=app/Sources/Player
engine="$player/AVPlayerEngine.swift"
sed -n '/^enum AVPlayerPictureInPictureCommand:/,/^\/\/ MARK: - Stall telemetry episode/p' "$engine" > "$dir/State.swift"
xcrun swiftc -warnings-as-errors "$dir/State.swift" app/Tests/AVPlayerPiPContractTests.swift -o "$dir/direct"
"$dir/direct"
python3 - "$dir" <<'PY'
import pathlib, sys
out = pathlib.Path(sys.argv[1])
av = pathlib.Path("app/Sources/Player/AVPlayerEngine.swift").read_text()
host = pathlib.Path("app/Sources/PlayerScreen.swift").read_text()
kit = pathlib.Path("app/SourcesAetherKit/VortXAetherPlayer.swift").read_text()
adapter = pathlib.Path("app/Sources/Player/AetherEngine/AetherEngineController.swift").read_text()
bridge = pathlib.Path("app/SourcesAetherKit/VortXAetherBridgePlayer.swift").read_text()
def block(text, start, end):
    return text[text.index(start):text.index(end, text.index(start))]
def require(name, condition):
    assert condition, name
    print("PASS", name)
require("both iPhone controls observe the mounted Aether controller", host.count("AVPlayerPictureInPictureButton(controller: aether.pictureInPicture)") == 2)
require("party chat observes Aether transitions", "aether.pictureInPicture.$state" in host)
require("every app mount retirement also retires PiP", adapter.count("pictureInPicture.invalidate()") >= 3)
require("bridge callbacks are bound to the physical load", "generation == self.loadGeneration" in block(bridge, "player.onPictureInPicture =", "#endif"))
require("Kit observes source changes, first frames and physical retirement",
        "engine.$softwarePiPSource" in kit and kit.count("retirePictureInPicture()") >= 4
        and "schedulePictureInPicture()" in block(kit, "engine.$hasFirstFrameReadyForDisplay", ".store(in:"))
mailbox = block(av, "final class AVPlayerPiPDelegateBridge:", "// A main-actor owner")
(out/"Mailbox.swift").write_text("import Foundation\nimport os\n#if os(iOS) || os(tvOS)\nimport AVKit\n#endif\n"+
                                 mailbox.replace("os(tvOS)", "os(tvOS) || TV_PIP_FIXTURE"))
button = block(host, "private struct AVPlayerPictureInPictureButton", "\n    #endif")
protocol = block(host, "@MainActor private protocol PlayerPictureInPictureControlling", "extension AVPlayerEngineController:")
# Typecheck the actual label path without the unrelated preference readers.
# The synthetic controller deliberately replaces UserDefaults with a disposable store.
chrome = pathlib.Path("app/Sources/Player/PlayerTimeChrome.swift").read_text()
control = block(chrome, "    static func control(_ label:", "\n    static func seek(")
(out/"Button.swift").write_text("import SwiftUI\n"+protocol+"""
private enum PlayerTimeChrome {
    private typealias Core = PlayerTimeLabelCore
""" + control + """
}
extension AetherPictureInPicture: PlayerPictureInPictureControlling {}
extension View { func playerControlSurface(in: Circle) -> some View { self } }
"""+button+"\n")
kitMethods = block(kit, "    var onPictureInPicture:", "\n    #endif\n\n    // MARK: Loading")
(out/"Source.swift").write_text("""
import Combine
import Foundation
#if os(iOS) || os(tvOS)
import AVKit
@MainActor final class SoftwarePiPSource {
    func makePictureInPictureController() -> AVPictureInPictureController? { nil }
}
#endif
@MainActor final class FixtureEngine {
    enum Route { case none, audio, loopback, remoteBypass, software }
    enum State { case playing, paused, seeking, loading, idle, error, ended }
    @Published var softwarePiPSource: SoftwarePiPSource?
    @Published var videoRoute: Route = .none
    @Published var currentAVPlayer: AVPlayer?
    @Published var currentAVPlayerItem: AVPlayerItem?
    enum Conversion { case profile7ToProfile81 }
    @Published var sourceDVProfile: Int?
    @Published var dolbyVisionConversion: Conversion?
    var nativePlayerLayer: AVPlayerLayer?
    var state = State.playing
    var hasFirstFrameReadyForDisplay = true
    var pictureInPictureActive = false
}
@MainActor final class FixtureKit {
    var isStopping = false
    var observationGeneration = 0
    let engine = FixtureEngine()
    var subscriptions = Set<AnyCancellable>()
""" + kitMethods + """
    func install() {
""" + block(kit, "        engine.$videoRoute.combineLatest", "\n        engine.$state").rsplit("#endif", 1)[0] + """
    }
    func refresh() { schedulePictureInPicture() }
    func stop() { observationGeneration += 1; retirePictureInPicture() }
}
""")
fixtures = pathlib.Path("app/Tests/AetherLoadCallbackIsolationTests.swift").read_text().split("@main @MainActor")[0]
fixtures = fixtures.replace("import AppKit", "import UIKit\nimport AVKit\nimport Combine").replace("NSView", "UIView")
(out/"IOSFixtures.swift").write_text(fixtures.replace("    let view = UIView()", """
    var observationGeneration = 0
    var isStopping = false
    let engine = FixtureEngine()
    let view = UIView()
""" + kitMethods) + """
enum PlaybackSettings { static let keepPlayingInBackground = false }
@MainActor func pictureDriver(_ engine: AetherEngineController) -> AetherPictureInPicture {
    engine.pictureInPicture
}
""")
driver = pathlib.Path("app/Sources/Player/AetherEngine/AetherPictureInPicture.swift").read_text()
(out/"Driver.swift").write_text(driver.replace("os(iOS)", "!TV_PIP_FIXTURE").replace("os(tvOS)", "TV_PIP_FIXTURE").replace("import AVKit", "import Foundation"))
source = (out/"Source.swift").read_text().replace("#if os(iOS) || os(tvOS)", "#if !os(macOS)")
(out/"HostSource.swift").write_text(source.replace("os(tvOS)", "TV_PIP_FIXTURE").replace("os(iOS)", "!TV_PIP_FIXTURE"))
PY
flags=(-swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library -D VORTX_AETHER_ENGINE)
shared=("$dir/State.swift" "$dir/Mailbox.swift" "$dir/Source.swift")
sources=("$player/TVDisplayPlaybackHold.swift" "$player/AetherEngine/AetherPictureInPicture.swift" app/SourcesAetherBridge/VortXAetherBridging.swift
         "$dir/IOSFixtures.swift" "$player/AetherEngine/AetherEngineController.swift"
         "$player/PlaybackMetadataFacts.swift" "$player/PlaybackInfo.swift" "$player/AetherEngine/AetherPlaybackTrace.swift"
         app/Tests/AetherSubtitleControllerFixtures.swift app/SourcesAetherKit/VortXAetherBridgePlayer.swift)
for sdk in iphoneos appletvos; do
  if [[ "$sdk" == iphoneos ]]; then target=ios16.0; extras=("$dir/Button.swift" app/SourcesShared/PlayerTimeLabel.swift)
  else target=tvos18.0; extras=(-D TV_PIP_FIXTURE); fi
  xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "arm64-apple-$target" \
    -typecheck "${flags[@]}" "${shared[@]}" "${sources[@]}" "${extras[@]}"
  echo "PASS $sdk AVKit mailbox, source binding and runtime protocol"
  if [[ "$sdk" == iphoneos ]]; then extras=(-D IOS_PIP_FIXTURE); fi
  xcrun swiftc "${flags[@]}" "${extras[@]}" "$dir/State.swift" "$dir/Mailbox.swift" "$dir/HostSource.swift" \
    "$dir/Driver.swift" app/Tests/AetherPictureInPictureTests.swift -o "$dir/replay"
  "$dir/replay"
done
