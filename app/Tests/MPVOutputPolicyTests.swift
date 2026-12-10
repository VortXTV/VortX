// Pure contract for libmpv output choices (audio driver order, renderer scaler options and the
// receipts that explain them) plus the production wiring that consumes them.
//
//   bash scripts/test-mpv-output-policy.sh
//
// The script slices the real `VideoUpscaling` preset table out of TrackPreferences.swift, compiles it
// with MPVOutputPolicy.swift and FramePresentationPolicy.swift, and passes the repository root so the
// wiring checks read the actual controller source. No libmpv, media, audio device or display is used.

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

private typealias Options = [(key: String, value: String)]

private func same(_ lhs: Options, _ rhs: Options) -> Bool {
    lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.key == $1.key && $0.value == $1.value }
}

private func value(_ key: String, in options: Options) -> String? {
    options.last(where: { $0.key == key })?.value
}

private func section(_ source: String, from start: String, to end: String) -> String? {
    guard let lower = source.range(of: start),
          let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else {
        return nil
    }
    return String(source[lower.lowerBound..<upper.lowerBound])
}

private struct Resolution {
    let width: Int
    let height: Int
    let ultraHD: Bool
}

// 0x0 is "not decoded yet" (setup time, audio-only). 3840x1600 is the common 2.40:1 UHD crop.
private let resolutions = [
    Resolution(width: 0, height: 0, ultraHD: false),
    Resolution(width: 1280, height: 720, ultraHD: false),
    Resolution(width: 1920, height: 1080, ultraHD: false),
    Resolution(width: 2560, height: 1440, ultraHD: false),
    Resolution(width: 3840, height: 1080, ultraHD: false),
    Resolution(width: 3840, height: 1600, ultraHD: true),
    Resolution(width: 3840, height: 2160, ultraHD: true),
    Resolution(width: 4096, height: 2160, ultraHD: true),
    Resolution(width: 2160, height: 3840, ultraHD: true),
]

@MainActor
private func videoScalingMatrix() {
    for platform in MPVOutputPolicy.Platform.allCases {
        for preset in VideoUpscaling.allCases {
            for resolution in resolutions {
                let name = "\(platform.rawValue) \(preset.rawValue) \(resolution.width)x\(resolution.height)"
                let options = MPVOutputPolicy.videoScalingOptions(
                    preset: preset, platform: platform,
                    videoWidth: resolution.width, videoHeight: resolution.height,
                    customOptionKeys: []
                )
                let relieved = platform == .macOS && preset == .highQuality && resolution.ultraHD
                if !relieved {
                    check("\(name) keeps the preset baseline", same(options, preset.mpvOptions))
                    continue
                }
                let expected = preset.mpvOptions.map { entry -> (key: String, value: String) in
                    switch entry.key {
                    case "cscale": return (entry.key, "lanczos")
                    case "deband-iterations": return (entry.key, "1")
                    default: return entry
                    }
                }
                check("\(name) uses separable lanczos chroma and one deband pass", same(options, expected))
                check("\(name) keeps the EWA luma upscaler",
                      value("scale", in: options) == "ewa_lanczossharp")
                check("\(name) keeps debanding on", value("deband", in: options) == "yes")
            }
        }
    }

    let highQuality = VideoUpscaling.highQuality.mpvOptions
    check("high quality baseline is the EWA chroma scaler the relief replaces",
          value("cscale", in: highQuality) == "ewa_lanczossharp")
    check("high quality baseline runs two deband passes",
          value("deband-iterations", in: highQuality) == "2")
    check("relief chroma scaler is not a polar (EWA) filter",
          !MPVOutputPolicy.ultraHDChromaScaler.hasPrefix("ewa_"))
    check("relief deband is lighter than the baseline",
          (Int(MPVOutputPolicy.ultraHDDebandIterations) ?? 99)
            < (Int(value("deband-iterations", in: highQuality) ?? "0") ?? 0))
}

@MainActor
private func customOptionsDisableRelief() {
    let baseline = VideoUpscaling.highQuality.mpvOptions
    func options(_ keys: [String]) -> Options {
        MPVOutputPolicy.videoScalingOptions(
            preset: .highQuality, platform: .macOS,
            videoWidth: 3840, videoHeight: 2160, customOptionKeys: keys
        )
    }
    for key in ["cscale", " CSCALE ", "cscale-blur", "scale", "dscale", "profile", "vo",
                "glsl-shaders", "libplacebo-opts", "deband", "deband-iterations", "deband_threshold"] {
        check("custom \(key.trimmingCharacters(in: .whitespaces)) keeps the user's renderer untouched",
              same(options([key]), baseline))
    }
    for key in ["hwdec", "volume", "sub-font-size", "audio-delay"] {
        check("unrelated custom \(key) keeps the 4K relief",
              value("cscale", in: options([key])) == MPVOutputPolicy.ultraHDChromaScaler)
    }
}

@MainActor
private func runtimeChanges() {
    let baseline = VideoUpscaling.highQuality.mpvOptions
    let relieved = MPVOutputPolicy.videoScalingOptions(
        preset: .highQuality, platform: .macOS, videoWidth: 3840, videoHeight: 2160, customOptionKeys: []
    )
    let toUHD = MPVOutputPolicy.scalingOptionChanges(applied: baseline, target: relieved)
    check("entering UHD changes only cscale and deband-iterations, in preset order",
          same(toUHD, [("cscale", "lanczos"), ("deband-iterations", "1")]))
    let backToHD = MPVOutputPolicy.scalingOptionChanges(applied: relieved, target: baseline)
    check("leaving UHD restores the preset values",
          same(backToHD, [("cscale", "ewa_lanczossharp"), ("deband-iterations", "2")]))
    check("an unchanged target issues no property writes",
          MPVOutputPolicy.scalingOptionChanges(applied: relieved, target: relieved).isEmpty)
    check("standard preset has nothing to change at any resolution",
          MPVOutputPolicy.scalingOptionChanges(
            applied: [],
            target: MPVOutputPolicy.videoScalingOptions(
                preset: .standard, platform: .macOS, videoWidth: 3840, videoHeight: 2160, customOptionKeys: []
            )
          ).isEmpty)
    check("a target key missing from the applied record is written",
          same(MPVOutputPolicy.scalingOptionChanges(applied: [("scale", "x")], target: [("cscale", "y")]),
               [("cscale", "y")]))
}

@MainActor
private func audioOutput() {
    check("macOS pins CoreAudio first with an explicit AVFoundation fallback",
          MPVOutputPolicy.audioOutputDrivers(platform: .macOS) == "coreaudio,avfoundation")
    check("macOS list never ends in a comma (no silent autoprobe tail)",
          MPVOutputPolicy.audioOutputDrivers(platform: .macOS)?.hasSuffix(",") == false)
    check("tvOS keeps its own route-aware AO logic", MPVOutputPolicy.audioOutputDrivers(platform: .tvOS) == nil)
    check("iOS keeps mpv's audiounit default", MPVOutputPolicy.audioOutputDrivers(platform: .iOS) == nil)

    check("coreaudio is not a fallback",
          MPVOutputPolicy.audioOutputFallbackReceipt(platform: .macOS, currentAO: "coreaudio") == nil)
    check("coreaudio_exclusive (passthrough redirect) is not a fallback",
          MPVOutputPolicy.audioOutputFallbackReceipt(platform: .macOS, currentAO: "coreaudio_exclusive") == nil)
    check("no open AO yet is not reported as a fallback",
          MPVOutputPolicy.audioOutputFallbackReceipt(platform: .macOS, currentAO: nil) == nil)
    let fallback = MPVOutputPolicy.audioOutputFallbackReceipt(platform: .macOS, currentAO: "avfoundation")
    check("avfoundation on macOS produces a fallback receipt", fallback != nil)
    check("fallback receipt names the failed and the used output",
          fallback?.contains("coreaudio") == true && fallback?.contains("avfoundation") == true)
    check("fallback receipt has no em dash", fallback?.contains("\u{2014}") == false)
    check("null AO on macOS is reported as a fallback",
          MPVOutputPolicy.audioOutputFallbackReceipt(platform: .macOS, currentAO: "null")?.contains("null") == true)
    check("tvOS avfoundation is its configured primary, not a fallback",
          MPVOutputPolicy.audioOutputFallbackReceipt(platform: .tvOS, currentAO: "avfoundation") == nil)
    check("hostile AO names are reduced to a safe token",
          MPVOutputPolicy.audioOutputFallbackReceipt(platform: .macOS, currentAO: "x\ny https://h")?
            .contains("https://") == false)

    let error = MPVOutputPolicy.audioOutputErrorReceipt(
        prefix: "ao/coreaudio", level: "error",
        message: "unable to initialize audio unit (!dat/560227702)\n"
    )
    check("CoreAudio init errors become an always-on receipt",
          error == "audio output error ao/coreaudio: unable to initialize audio unit (!dat/560227702)")
    check("driver failure from the generic ao log is kept",
          MPVOutputPolicy.audioOutputErrorReceipt(
            prefix: "ao", level: "error", message: "Failed to initialize audio driver 'avfoundation'"
          )?.contains("Failed to initialize audio driver 'avfoundation'") == true)
    check("fatal AO messages are kept",
          MPVOutputPolicy.audioOutputErrorReceipt(
            prefix: "ao/avfoundation", level: "fatal", message: "failed to create audio renderer"
          ) != nil)
    check("AO warnings and verbose lines are not receipts",
          MPVOutputPolicy.audioOutputErrorReceipt(prefix: "ao/coreaudio", level: "warn", message: "x") == nil
            && MPVOutputPolicy.audioOutputErrorReceipt(prefix: "ao", level: "v", message: "Trying audio driver 'coreaudio'") == nil)
    check("non-AO modules are ignored",
          MPVOutputPolicy.audioOutputErrorReceipt(prefix: "vd", level: "error", message: "x") == nil
            && MPVOutputPolicy.audioOutputErrorReceipt(prefix: "aofake", level: "error", message: "x") == nil)
    let urlBearing = MPVOutputPolicy.audioOutputErrorReceipt(
        prefix: "ao", level: "error", message: "open https://user:secret@host/x failed"
    )
    check("URL-bearing AO text is withheld",
          urlBearing != nil && urlBearing?.contains("secret") == false && urlBearing?.contains("://") == false)
    let long = MPVOutputPolicy.audioOutputErrorReceipt(
        prefix: "ao/coreaudio", level: "error", message: String(repeating: "a", count: 4_000)
    )
    check("AO receipt text is bounded", (long?.count ?? 0) > 0 && (long?.count ?? 0) <= 220)
    check("AO receipt strips control characters",
          MPVOutputPolicy.audioOutputErrorReceipt(prefix: "ao", level: "error", message: "a\u{1B}[31mb\tc")?
            .unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F } == true)

    check("macOS release logging admits AO errors only",
          MPVOutputPolicy.releaseMessageLevel(platform: .macOS, decoderProbe: false) == "all=no,ao=error")
    check("macOS probe logging keeps decoder debug and adds AO errors",
          MPVOutputPolicy.releaseMessageLevel(platform: .macOS, decoderProbe: true)
            == "all=no,vd=debug,ffmpeg/video=debug,ao=error")
    check("tvOS and iOS release logging is unchanged",
          MPVOutputPolicy.releaseMessageLevel(platform: .tvOS, decoderProbe: false) == "all=no"
            && MPVOutputPolicy.releaseMessageLevel(platform: .iOS, decoderProbe: true)
                == "all=no,vd=debug,ffmpeg/video=debug")
}

@MainActor
private func productionWiring(root: URL) {
    let controllerURL = root.appendingPathComponent("app/Sources/Player/MPVMetalViewController.swift")
    guard let controller = try? String(contentsOf: controllerURL, encoding: .utf8) else {
        check("read MPVMetalViewController.swift", false)
        return
    }

    let macAudio = section(controller,
                           from: "#elseif os(macOS)\n        // Desktop mpv's CoreAudio output",
                           to: "        #endif\n\n        // Video upscaling")
    check("macOS setup installs the explicit AO list before initialization",
          macAudio?.contains("MPVOutputPolicy.audioOutputDrivers(platform: .macOS)") == true
            && macAudio?.contains("mpv_set_option_string(mpv, \"ao\", drivers)") == true)

    let releaseLogging = section(controller,
                                 from: "        // FFmpeg's AV_LOG_VERBOSE maps to mpv DEBUG",
                                 to: "checkError(mpv_request_log_messages(mpv, \"terminal-default\"))")
    check("release msg-level comes from the policy",
          releaseLogging?.contains(
            "MPVOutputPolicy.releaseMessageLevel(platform: .current, decoderProbe: VXProbe.enabled)"
          ) == true)

    let upscaling = section(controller,
                            from: "let upscaling = PlaybackSettings.videoUpscaling",
                            to: "mpvLog.log(\"video upscaling preset")
    check("setup applies the policy baseline instead of the raw preset table",
          upscaling?.contains("MPVOutputPolicy.videoScalingOptions(") == true
            && upscaling?.contains("upscaling.mpvOptions") == false)
    check("setup records what it applied for later runtime diffs",
          upscaling?.contains("appliedVideoScalingOptions = ") == true
            && upscaling?.contains("appliedVideoUpscaling = upscaling") == true)

    let reconfig = section(controller, from: "case MPV_EVENT_VIDEO_RECONFIG:", to: "case MPV_EVENT_END_FILE:")
    check("macOS re-evaluates scaling on every video reconfiguration",
          reconfig?.contains("#if os(macOS)\n                        self.updateVideoScalingForCurrentSource()") == true)

    let runtime = section(controller,
                          from: "private func updateVideoScalingForCurrentSource()",
                          to: "\n    }\n")
    check("runtime scaling reads the decoded size and diffs against the applied record",
          runtime?.contains("getInt(\"video-params/w\")") == true
            && runtime?.contains("getInt(\"video-params/h\")") == true
            && runtime?.contains("MPVOutputPolicy.scalingOptionChanges(") == true
            && runtime?.contains("mpv_set_property_string(handle, change.key, change.value)") == true)

    let logMessage = section(controller, from: "case MPV_EVENT_LOG_MESSAGE:", to: "case MPV_EVENT_COMMAND_REPLY:")
    check("AO error messages become bounded always-on receipts",
          logMessage?.contains("MPVOutputPolicy.audioOutputErrorReceipt(") == true
            && logMessage?.contains("self.audioOutputReceipts.count < 8") == true
            && logMessage?.contains("DiagnosticsLog.log(\"player\", receipt)") == true)

    let negotiated = section(controller,
                             from: "private nonisolated func pollNegotiatedAudio(",
                             to: "private nonisolated func checkError(")
    check("negotiated-audio poll reports an AO fallback on the always-on log",
          negotiated?.contains("MPVOutputPolicy.audioOutputFallbackReceipt(platform: .current, currentAO: ao)") == true
            && negotiated?.contains("DiagnosticsLog.log(\"player\", fallback)") == true)
}

@main
private struct MPVOutputPolicyTests {
    @MainActor
    static func main() {
        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first
            ?? FileManager.default.currentDirectoryPath)
        videoScalingMatrix()
        customOptionsDisableRelief()
        runtimeChanges()
        audioOutput()
        productionWiring(root: root)
        if failures > 0 {
            print("\(failures) FAILED")
            exit(1)
        }
        print("ALL PASSED")
    }
}
