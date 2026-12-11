// Behavior of the real macOS `updateVideoScalingForCurrentSource` and `applyVideoScaling` bodies,
// extracted byte-for-byte from MPVMetalViewController.swift by scripts/test-mpv-output-policy.sh into
// `ScalingRuntimeFixture`.
// Only the native setter, error string, logger and size reads are stubbed; no libmpv is linked.

import Foundation

@MainActor private var failures = 0

@MainActor
private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

@MainActor
private func record(_ fixture: ScalingRuntimeFixture, _ key: String) -> String? {
    fixture.appliedVideoScalingOptions.last(where: { $0.key == key })?.value
}

@MainActor
private func fixture(preset: VideoUpscaling, custom: [String] = []) -> ScalingRuntimeFixture {
    let baseline = MPVOutputPolicy.videoScalingOptions(
        preset: preset, platform: .macOS, videoWidth: 0, videoHeight: 0, customOptionKeys: custom
    )
    let fixture = ScalingRuntimeFixture()
    fixture.appliedVideoUpscaling = preset
    fixture.appliedVideoScalingOptions = baseline
    fixture.appliedCustomOptionKeys = custom
    NativeStub.writes = []
    NativeStub.rejectedKey = nil
    DiagnosticsLog.lines = []
    return fixture
}

@main
private struct MPVOutputScalingRuntimeTests {
    @MainActor
    static func main() {
        let hq = fixture(preset: .highQuality)
        hq.width = 3840; hq.height = 2160
        hq.updateVideoScalingForCurrentSource()
        check("UHD High Quality writes exactly cscale then deband-iterations",
              NativeStub.writes.map { "\($0.0)=\($0.1)" } == ["cscale=lanczos", "deband-iterations=1"])
        check("UHD record reflects the live values",
              record(hq, "cscale") == "lanczos" && record(hq, "deband-iterations") == "1"
                && record(hq, "scale") == "ewa_lanczossharp")
        check("UHD change leaves one perf receipt",
              DiagnosticsLog.lines.count == 1
                && DiagnosticsLog.lines.first?.contains("source=3840x2160 set cscale=lanczos deband-iterations=1") == true)

        NativeStub.writes = []; DiagnosticsLog.lines = []
        hq.updateVideoScalingForCurrentSource()
        check("a repeated reconfiguration at the same size writes nothing",
              NativeStub.writes.isEmpty && DiagnosticsLog.lines.isEmpty)

        hq.width = 1920; hq.height = 1080
        hq.updateVideoScalingForCurrentSource()
        check("the next 1080p file restores the preset values",
              NativeStub.writes.map { "\($0.0)=\($0.1)" } == ["cscale=ewa_lanczossharp", "deband-iterations=2"]
                && record(hq, "cscale") == "ewa_lanczossharp")

        let rejected = fixture(preset: .highQuality)
        rejected.width = 3840; rejected.height = 2160
        NativeStub.rejectedKey = "cscale"
        rejected.updateVideoScalingForCurrentSource()
        check("a rejected write keeps its previous record so the next pass retries it",
              record(rejected, "cscale") == "ewa_lanczossharp" && record(rejected, "deband-iterations") == "1")
        check("the receipt names only the accepted write",
              DiagnosticsLog.lines.first?.hasSuffix("set deband-iterations=1") == true)

        for preset in VideoUpscaling.allCases where preset != .highQuality {
            let other = fixture(preset: preset)
            other.width = 3840; other.height = 2160
            other.updateVideoScalingForCurrentSource()
            check("\(preset.rawValue) at UHD writes nothing", NativeStub.writes.isEmpty)
        }

        let custom = fixture(preset: .highQuality, custom: ["cscale"])
        custom.width = 3840; custom.height = 2160
        custom.updateVideoScalingForCurrentSource()
        check("a custom cscale keeps the user's renderer untouched", NativeStub.writes.isEmpty)

        let closed = fixture(preset: .highQuality)
        closed.mpv = nil
        closed.width = 3840; closed.height = 2160
        closed.updateVideoScalingForCurrentSource()
        check("no handle, no writes", NativeStub.writes.isEmpty)

        // The container size arrives with the file, ahead of the first decoded frame.
        let early = fixture(preset: .highQuality)
        early.applyVideoScaling(width: 3840, height: 2160, containerHint: true)
        check("a UHD container hint applies the relief before any frame is decoded",
              NativeStub.writes.map { "\($0.0)=\($0.1)" } == ["cscale=lanczos", "deband-iterations=1"]
                && early.decodedSizeReads == 0)
        check("the early receipt says the size came from the container",
              DiagnosticsLog.lines.count == 1
                && DiagnosticsLog.lines.first?.contains("source=3840x2160 container-hint set cscale=lanczos deband-iterations=1") == true)
        NativeStub.writes = []; DiagnosticsLog.lines = []
        early.width = 3840; early.height = 2160
        early.updateVideoScalingForCurrentSource()
        check("the reconfiguration that follows an early relief writes nothing",
              NativeStub.writes.isEmpty && DiagnosticsLog.lines.isEmpty && early.decodedSizeReads == 2)
        early.width = 1920; early.height = 1080
        early.updateVideoScalingForCurrentSource()
        check("a wrong container hint is corrected from the decoded size",
              NativeStub.writes.map { "\($0.0)=\($0.1)" } == ["cscale=ewa_lanczossharp", "deband-iterations=2"])
        NativeStub.writes = []; DiagnosticsLog.lines = []
        early.applyVideoScaling(width: 3840, height: 2160, containerHint: true)
        NativeStub.writes = []; DiagnosticsLog.lines = []
        early.applyVideoScaling(width: 1920, height: 1080, containerHint: true)
        check("the next 1080p file gets the preset back from its container hint",
              NativeStub.writes.map { "\($0.0)=\($0.1)" } == ["cscale=ewa_lanczossharp", "deband-iterations=2"])

        let fallbackOnly = fixture(preset: .highQuality)
        fallbackOnly.width = 3840; fallbackOnly.height = 2160
        fallbackOnly.updateVideoScalingForCurrentSource()
        check("without a container hint the reconfiguration still applies the relief",
              NativeStub.writes.map { "\($0.0)=\($0.1)" } == ["cscale=lanczos", "deband-iterations=1"]
                && DiagnosticsLog.lines.first?.contains("container-hint") == false)

        if failures > 0 {
            print("\(failures) FAILED")
            exit(1)
        }
        print("ALL PASSED")
    }
}
