#!/usr/bin/env bash
# libmpv output choices: macOS audio driver order, the High Quality UHD scaler relief, their always-on
# receipts, and the controller wiring that consumes them. Pure Swift plus source reads: no libmpv,
# media, audio device, display or network.
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"
mkdir -p app/build
out="$(mktemp -d app/build/mpv-output-policy.XXXXXX)"
echo "MPV output policy artifacts: $repo_root/$out"
# Slice the production preset table byte-for-byte so the matrix runs against the shipped values,
# not a copy. TrackPreferences.swift itself depends on app-only logging types.
awk '/^enum VideoUpscaling: String, CaseIterable \{$/ { copy = 1 }
     copy { print }
     copy && /^}$/ { exit }' app/Sources/Player/TrackPreferences.swift > "$out/VideoUpscaling.swift"
grep -q '^enum VideoUpscaling: String, CaseIterable {$' "$out/VideoUpscaling.swift"
grep -q '^}$' "$out/VideoUpscaling.swift"
nice -n 15 xcrun swiftc -j 2 -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$out/module-cache" \
  app/Sources/Player/MPVOutputPolicy.swift \
  app/Sources/Player/FramePresentationPolicy.swift \
  "$out/VideoUpscaling.swift" \
  app/Tests/MPVOutputPolicyTests.swift \
  -o "$out/checks"
nice -n 15 "$out/checks" "$repo_root"

# Runtime behavior of the real macOS controller bodies: the decoded-size fallback and the shared write
# path the early container hint also uses. The declarations are copied byte-for-byte; only the native
# setter, its error string, the logger and the decoded-size reads are stubbed.
awk '/^    private func updateVideoScalingForCurrentSource\(\) \{$/ { copy = 1; found++ }
     /^    private func applyVideoScaling\(width: Int, height: Int, containerHint: Bool\) \{$/ { copy = 1; found++ }
     copy { print }
     copy && /^    }$/ { copy = 0 }
     END { if (found != 2) exit 1 }' app/Sources/Player/MPVMetalViewController.swift > "$out/extracted-runtime.swift"
{
  cat <<'SWIFT'
import Foundation
import os

@MainActor enum NativeStub {
    static var writes: [(String, String)] = []
    static var rejectedKey: String?
}
@MainActor func mpv_set_property_string(_ handle: OpaquePointer, _ name: String, _ value: String) -> Int32 {
    if name == NativeStub.rejectedKey { return -7 }
    NativeStub.writes.append((name, value))
    return 0
}
func mpv_error_string(_ status: Int32) -> UnsafePointer<CChar> {
    UnsafeRawPointer(StaticString("fixture rejection").utf8Start).assumingMemoryBound(to: CChar.self)
}
@MainActor enum DiagnosticsLog {
    static var lines: [String] = []
    static func log(_ category: String, _ message: String) { lines.append("[\(category)] \(message)") }
}
@MainActor final class ScalingRuntimeFixture {
    var mpv: OpaquePointer? = OpaquePointer(bitPattern: 0x10)
    let mpvLog = Logger(subsystem: "fixture", category: "mpv-output")
    var appliedVideoUpscaling = VideoUpscaling.standard
    var appliedVideoScalingOptions: [(key: String, value: String)] = []
    var appliedCustomOptionKeys: [String] = []
    var width = 0
    var height = 0
    var decodedSizeReads = 0
    func getInt(_ name: String) -> Int {
        decodedSizeReads += 1
        switch name {
        case "video-params/w": return width
        case "video-params/h": return height
        default: preconditionFailure("unexpected read \(name)")
        }
    }
SWIFT
  sed -E 's/^    private func (updateVideoScalingForCurrentSource|applyVideoScaling)/    func \1/' "$out/extracted-runtime.swift"
  printf '}\n'
} > "$out/ScalingRuntimeFixture.swift"
nice -n 15 xcrun swiftc -j 2 -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$out/module-cache" \
  app/Sources/Player/MPVOutputPolicy.swift \
  app/Sources/Player/FramePresentationPolicy.swift \
  "$out/VideoUpscaling.swift" \
  "$out/ScalingRuntimeFixture.swift" \
  app/Tests/MPVOutputScalingRuntimeTests.swift \
  -o "$out/runtime-checks"
nice -n 15 "$out/runtime-checks"
