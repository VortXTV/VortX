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
private func earlySourceSize() {
    let known = MPVOutputPolicy.earlySourceSize(demuxWidth: 3840, demuxHeight: 2160)
    check("a container size hint is usable ahead of the first decoded frame",
          known?.width == 3840 && known?.height == 2160)
    for (width, height) in [(0, 0), (3840, 0), (0, 2160), (-1, 2160), (3840, -2160)] {
        check("an unknown container size \(width)x\(height) leaves the decision to the decoded size",
              MPVOutputPolicy.earlySourceSize(demuxWidth: width, demuxHeight: height) == nil)
    }
}

@MainActor
private func customAudioOutput() {
    func receipt(_ current: String?, custom: String?) -> String? {
        MPVOutputPolicy.audioOutputFallbackReceipt(platform: .macOS, currentAO: current, customAO: custom)
    }
    let chosen = receipt("avfoundation", custom: "avfoundation")
    check("a custom ao option that picked the open output is not called a CoreAudio failure",
          chosen != nil && chosen?.contains("did not open") == false && chosen?.contains("fallback") == false)
    check("the receipt names the custom option and the output it picked",
          chosen?.contains("custom ao option") == true && chosen?.contains("avfoundation") == true)
    check("a custom list that ends on CoreAudio is silent, like the default",
          receipt("coreaudio", custom: "avfoundation,coreaudio") == nil
            && receipt("coreaudio_exclusive", custom: "avfoundation,coreaudio") == nil)
    check("a custom list that asks for CoreAudio first keeps the CoreAudio fallback line",
          receipt("avfoundation", custom: "coreaudio,avfoundation")
            == receipt("avfoundation", custom: nil))
    check("an empty custom value is mpv's own probe order, CoreAudio first",
          receipt("avfoundation", custom: "") == receipt("avfoundation", custom: nil)
            && receipt("avfoundation", custom: " , ") == receipt("avfoundation", custom: nil))
    let later = receipt("avfoundation", custom: "pcm, avfoundation")
    check("a later custom entry names the custom first choice that did not open, not CoreAudio",
          later?.contains("pcm did not open") == true && later?.contains("using avfoundation") == true
            && later?.contains("coreaudio") == false)
    let hostile = receipt("avfoundation", custom: "x\ny https://h/?token=secret,avfoundation")
    check("a custom value that is not a driver name is never repeated",
          hostile == "audio output fallback: custom ao option: its first output did not open, using avfoundation"
            && receipt("avfoundation", custom: "mydriver,avfoundation") == hostile)
    check("custom receipts have no em dash",
          [chosen, later, hostile].allSatisfy { $0?.contains("\u{2014}") == false })
    check("no open output is still not a receipt under a custom option",
          receipt(nil, custom: "avfoundation") == nil)
    check("tvOS stays silent under a custom option",
          MPVOutputPolicy.audioOutputFallbackReceipt(platform: .tvOS, currentAO: "avfoundation",
                                                     customAO: "avfoundation") == nil)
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
private func deinterlacing() {
    check("deinterlacing waits for a frame that is marked interlaced",
          MPVOutputPolicy.deinterlaceMode(customOptionKeys: []) == "auto")
    check("unrelated custom options keep the deinterlace default",
          MPVOutputPolicy.deinterlaceMode(customOptionKeys: ["cscale", "af", "vfoo", "vd-lavc-dr"]) == "auto")
    // Applied after the default, so mpv ends on the viewer's value whichever it is.
    check("a custom deinterlace option wins by order, not by removing the default",
          MPVOutputPolicy.deinterlaceMode(customOptionKeys: ["deinterlace"]) == "auto")
    for key in ["vf", "vf-add", "vf-append", "vf_pre", " VF "] {
        check("a custom \(key) chain is not fed deinterlaced pictures",
              MPVOutputPolicy.deinterlaceMode(customOptionKeys: ["af", key]) == nil)
    }
}

/// The drops of one playback, `start` being the moment the generation began. Returns the seconds after
/// `start` at which the drops were reported as sustained.
private func reports(
    dropsAt times: [Double],
    restartsAt restarts: [Double] = [],
    switchingDuring switching: Range<Double>? = nil
) -> [Double] {
    let start = 1_000.0
    let accumulator = FramePresentationDiagnosticsAccumulator()
    accumulator.begin(generation: 1, now: start, frameDropRaw: 0, decoderDropRaw: 0)
    var pending = restarts.sorted()
    return times.sorted().filter { time in
        while let next = pending.first, next <= time {
            accumulator.restartSustainedDrops(now: start + next)
            pending.removeFirst()
        }
        return accumulator.recordSustainedDrop(
            now: start + time, displaySettled: switching.map { !$0.contains(time) } ?? true)
    }
}

private func every(_ step: Double, from: Double, to: Double) -> [Double] {
    Array(stride(from: from, to: to, by: step))
}

@MainActor
private func sustainedDrops() {
    check("a renderer that drops every second is reported once, in the sixth second",
          reports(dropsAt: every(0.5, from: 10, to: 120)) == [15])
    check("a drop every other second is reported after ten seconds",
          reports(dropsAt: every(2, from: 10, to: 120)) == [20])
    check("57 drops over 51 minutes are never reported",
          reports(dropsAt: every(51 * 60 / 57, from: 10, to: 51 * 60)).isEmpty)
    check("ten drops a minute stay below the limit",
          reports(dropsAt: every(6, from: 10, to: 3_600)).isEmpty)
    check("a stall of four seconds is one run, however many frames it cost",
          reports(dropsAt: every(0.02, from: 60.1, to: 64.1)).isEmpty)
    check("a stall every minute never adds up",
          reports(dropsAt: (1...60).flatMap { every(0.1, from: Double($0) * 60, to: Double($0) * 60 + 3) }).isEmpty)
    check("drops while playback starts do not count",
          reports(dropsAt: every(0.1, from: 0, to: 4.9)).isEmpty
            && reports(dropsAt: every(1, from: 0, to: 20)) == [10])
    check("a seek or a refill clears what was counted and waits for playback to settle",
          reports(dropsAt: every(1, from: 10, to: 15) + every(1, from: 16, to: 40), restartsAt: [15.5]) == [26])
    check("seeking again and again never reaches the limit",
          reports(dropsAt: every(0.25, from: 10, to: 300), restartsAt: every(8, from: 10, to: 300)).isEmpty)
    check("drops during a display mode switch belong to the switch",
          reports(dropsAt: every(0.25, from: 10, to: 20), switchingDuring: 10..<20).isEmpty
            && reports(dropsAt: every(1, from: 10, to: 40), switchingDuring: 14..<17) == [26])

    let accumulator = FramePresentationDiagnosticsAccumulator()
    check("no drop is reported before a generation begins",
          !accumulator.recordSustainedDrop(now: 2_000, displaySettled: true))
    accumulator.begin(generation: 1, now: 1_000, frameDropRaw: 0, decoderDropRaw: 0)
    let first = (0..<10).map { accumulator.recordSustainedDrop(now: 1_010 + Double($0), displaySettled: true) }
    accumulator.begin(generation: 2, now: 1_100, frameDropRaw: 0, decoderDropRaw: 0)
    let second = (0..<10).map { accumulator.recordSustainedDrop(now: 1_110 + Double($0), displaySettled: true) }
    check("every file is measured on its own", first == second && first.filter { $0 }.count == 1)
    check("a clock without a value is ignored",
          !accumulator.recordSustainedDrop(now: .nan, displaySettled: true))

    func wantsCheaperChroma(drops: Bool, width: Int = 3_840) -> Bool {
        TVOSFramePresentationPolicy.shouldUseBilinearChroma(.init(
            fullPlayer: true, standardQuality: true, videoWidth: width, videoHeight: 2_160,
            gamma: "pq", dolbyVision: false, signalPeak: 1, customOptionKeys: [], sustainedDrops: drops))
    }
    check("a 4K HDR film keeps the default chroma scaler", !wantsCheaperChroma(drops: false))
    check("a 4K HDR film that keeps dropping frames gets the cheaper one", wantsCheaperChroma(drops: true))
    check("drops alone never change the scaler of a smaller picture",
          !wantsCheaperChroma(drops: true, width: 1_920))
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

    let beforeCustomOptions = section(
        controller, from: "    func setupMpv()",
        to: "        // Power-user rendering/audio options retain their existing precedence.")
    check("the deinterlace default is set once, ahead of the viewer's own options",
          beforeCustomOptions?.contains("MPVOutputPolicy.deinterlaceMode(customOptionKeys: customOptionKeys)") == true
            && beforeCustomOptions?.contains("mpv_set_option_string(mpv, \"deinterlace\", deinterlace)") == true
            && controller.components(separatedBy: "\"deinterlace\"").count == 2)
    let ramp = section(controller, from: "private nonisolated func scheduleDiskCacheReadaheadRampStep(",
                       to: "let floor = max(1, self.cacheReadaheadRampStartSecs)")
    check("pictures dropped by the doubled rate do not hold the buffer back",
          ramp?.contains("self.diagnosticFlag(\"deinterlace-active\", handle: handle) ?? false") == true
            && ramp?.contains("let dropDelta = deinterlacing ? 0 : dropCount") == true)

    let dropEvent = section(controller, from: "case MPVProperty.frameDropCount:\n",
                            to: "case MPVProperty.decoderFrameDropCount:")
    check("only output drops outside a display switch are measured",
          dropEvent?.contains("if sample.delta > 0, self.framePresentationDiagnostics.recordSustainedDrop(") == true
            && dropEvent?.contains("displaySettled: HDRDisplayMode.isSwitchSettled") == true
            && controller.components(separatedBy: "recordSustainedDrop(").count == 2)
    check("seeks and refills restart the measurement",
          controller.contains(
            "if nativeSeekEvent { self.framePresentationDiagnostics.restartSustainedDrops(now: nativeSeekNow) }")
            && section(controller, from: "case MPVProperty.pausedForCache:\n", to: "case MPVProperty.duration:")?
                .contains("self.framePresentationDiagnostics.restartSustainedDrops(") == true)
    let sustained = section(controller, from: "private func framePresentationDropsBecameSustained(", to: "\n    }\n")
    check("a report from an earlier file is refused",
          sustained?.contains("guard framePresentationStartedGeneration == generation") == true
            && sustained?.contains("callbackToken: loadToken") == true)
    let freshLoad = section(controller, from: "private func beginFramePresentationLoad() {", to: "\n    }\n")
    check("each load counts its own drops, and a device that proved too slow is not asked again",
          freshLoad?.contains("framePresentationDropsSustained = false") == true
            && controller.components(separatedBy: "framePresentationDropsSustained = false").count == 3
            && controller.components(separatedBy: "framePresentationDropsSustained = true").count == 2
            && controller.contains("sustainedDrops: framePresentationDropsSustained || Self.deviceNeedsCheaperChroma")
            && controller.components(separatedBy: "Self.deviceNeedsCheaperChroma = true").count == 2
            && !controller.contains("deviceNeedsCheaperChroma = false\n        "))
    check("the television is asked for the rate that deinterlacing really shows",
          controller.contains("fps: getDouble(\"container-fps\") * (getFlag(\"deinterlace-active\") ? 2 : 1)"))

    let reconfig = section(controller, from: "case MPV_EVENT_VIDEO_RECONFIG:", to: "case MPV_EVENT_END_FILE:")
    check("macOS re-evaluates scaling on every video reconfiguration",
          reconfig?.contains("#if os(macOS)\n                        self.updateVideoScalingForCurrentSource()") == true)

    let runtime = section(controller,
                          from: "private func updateVideoScalingForCurrentSource()",
                          to: "\n    }\n")
    check("the reconfiguration fallback reads the decoded size",
          runtime?.contains("getInt(\"video-params/w\")") == true
            && runtime?.contains("getInt(\"video-params/h\")") == true
            && runtime?.contains("applyVideoScaling(") == true
            && runtime?.contains("containerHint: false") == true)
    let apply = section(controller,
                        from: "private func applyVideoScaling(width: Int, height: Int, containerHint: Bool)",
                        to: "\n    }\n")
    check("one write path diffs against the applied record",
          apply?.contains("MPVOutputPolicy.scalingOptionChanges(") == true
            && apply?.contains("mpv_set_property_string(handle, change.key, change.value)") == true)

    let fileLoaded = section(controller, from: "case MPV_EVENT_FILE_LOADED:", to: "case MPV_EVENT_VIDEO_RECONFIG:")
    let early = fileLoaded.flatMap {
        section($0, from: "#if os(macOS)\n                    // The container", to: "#endif")
    }
    check("macOS reads the selected video track's container size when the file loads",
          early?.contains("self.getInt(\"current-tracks/video/demux-w\", handle: handle)") == true
            && early?.contains("self.getInt(\"current-tracks/video/demux-h\", handle: handle)") == true
            && early?.contains("MPVOutputPolicy.earlySourceSize(") == true)
    check("the early relief is applied on the main actor for the load that reported it",
          early?.contains("DispatchQueue.main.async { [weak self] in") == true
            && early?.contains("callbackToken: loadedToken, activeToken: self.activeLoadToken") == true
            && early?.contains("self.applyVideoScaling(width: hint.width, height: hint.height, containerHint: true)") == true)
    check("the early relief never reads the decoded size, which is not known yet",
          early?.contains("video-params") == false)

    let logMessage = section(controller, from: "case MPV_EVENT_LOG_MESSAGE:", to: "case MPV_EVENT_COMMAND_REPLY:")
    check("AO error messages become bounded always-on receipts",
          logMessage?.contains("MPVOutputPolicy.audioOutputErrorReceipt(") == true
            && logMessage?.contains("self.audioOutputReceipts.count < 8") == true
            && logMessage?.contains("DiagnosticsLog.log(\"player\", receipt)") == true)

    // The receipt dedupe is per load, not per controller: a binge reopens the audio output for every
    // episode, and a CoreAudio failure that repeats on the next episode must show up again.
    let load = section(controller,
                       from: "    private func loadFile(\n        _ url: URL,",
                       to: "commandReturningNode(\"loadfile\"")
    check("every accepted load clears the AO receipt dedupe with the other per-file receipts",
          load?.contains("loggedHardwareDecoderNegotiation = false\n        audioOutputReceipts = []") == true
            && load.map { text in
                guard let headers = text.range(of: "setString(\"referrer\", referrer)"),
                      let reset = text.range(of: "audioOutputReceipts = []") else { return false }
                return headers.upperBound <= reset.lowerBound
            } == true)

    let negotiated = section(controller,
                             from: "private nonisolated func pollNegotiatedAudio(",
                             to: "private nonisolated func checkError(")
    check("negotiated-audio poll reports an AO fallback on the always-on log",
          negotiated?.contains("MPVOutputPolicy.audioOutputFallbackReceipt(") == true
            && negotiated?.contains("platform: .current, currentAO: ao, customAO: self.appliedCustomAudioOutput") == true
            && negotiated?.contains("DiagnosticsLog.log(\"player\", fallback)") == true)

    let customOptions = section(controller,
                                from: "        // Power-user rendering/audio options retain their existing precedence.",
                                to: "        guard applyRequiredTLSPolicy() else { return }")
    check("setup forgets an earlier custom ao before it reads the options again",
          customOptions?.contains("appliedCustomAudioOutput = nil\n        for (key, value) in PlaybackSettings.parsedCustomMpvOptions {") == true)
    check("setup records a custom ao option only when mpv accepted it",
          customOptions.flatMap { section($0, from: "} else {", to: "\n        }\n") }?
            .contains("if key == \"ao\" { appliedCustomAudioOutput = value }") == true
            && customOptions?.components(separatedBy: "appliedCustomAudioOutput = value").count == 2)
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
        earlySourceSize()
        audioOutput()
        customAudioOutput()
        deinterlacing()
        sustainedDrops()
        productionWiring(root: root)
        if failures > 0 {
            print("\(failures) FAILED")
            exit(1)
        }
        print("ALL PASSED")
    }
}
