import Foundation

/// Pure libmpv output choices: the audio-output driver order, the renderer scaler options for the
/// current source, and the always-on receipts that explain an audio-output fallback. No mpv handle,
/// device, display or UserDefaults access, so every platform x preset x resolution case is testable
/// (scripts/test-mpv-output-policy.sh).
enum MPVOutputPolicy {
    enum Platform: String, CaseIterable, Sendable {
        case iOS, tvOS, macOS

        static var current: Platform {
            #if os(macOS)
            return .macOS
            #elseif os(tvOS)
            return .tvOS
            #else
            return .iOS
            #endif
        }
    }

    // MARK: Audio output

    /// The `ao` list installed before `mpv_initialize`, or nil to keep the platform's existing choice
    /// (tvOS has its own route-aware avfoundation/audiounit logic; iOS keeps mpv's audiounit default).
    ///
    /// macOS names CoreAudio first and AVFoundation as the only, explicit fallback. In the pinned mpv
    /// the AVFoundation AO's feed block returns without enqueueing or backing off when mpv has no
    /// samples ready, and AVFoundation re-invokes it at once while the renderer still wants data, so a
    /// session that lands on it can keep a core busy (a field CPU report showed 96% over 93 s inside
    /// that feed loop). It therefore must never be picked silently: the list has no trailing comma
    /// (no autoprobe tail), and `audioOutputFallbackReceipt` reports whenever it is the open output.
    static func audioOutputDrivers(platform: Platform) -> String? {
        platform == .macOS ? "coreaudio,avfoundation" : nil
    }

    /// CoreAudio proper, or its exclusive variant that mpv itself redirects to for a passthrough
    /// (spdif) stream. Neither is a fallback.
    static func isCoreAudioOutput(_ name: String) -> Bool {
        name == "coreaudio" || name == "coreaudio_exclusive"
    }

    /// One always-on line when the open macOS audio output is not CoreAudio, naming what mpv fell back
    /// to. nil when CoreAudio is open, when no output has opened yet (a file without audio), or on a
    /// platform whose configured primary output is not CoreAudio.
    static func audioOutputFallbackReceipt(platform: Platform, currentAO: String?) -> String? {
        guard platform == .macOS, let currentAO else { return nil }
        let name = safeToken(currentAO)
        guard !name.isEmpty, !isCoreAudioOutput(name) else { return nil }
        let cost = name == "avfoundation" ? " (this output can keep a CPU core busy while playing)" : ""
        return "audio output fallback: coreaudio did not open, using \(name)\(cost); "
            + "see the preceding audio output error line for the CoreAudio reason"
    }

    /// Release builds mute mpv's log (`all=no`). macOS additionally admits audio-output errors so a
    /// CoreAudio init failure reaches the always-on diagnostics log instead of vanishing.
    static func releaseMessageLevel(platform: Platform, decoderProbe: Bool) -> String {
        let base = decoderProbe ? "all=no,vd=debug,ffmpeg/video=debug" : "all=no"
        return platform == .macOS ? base + ",ao=error" : base
    }

    /// Maximum characters of mpv message text kept in one audio-output receipt.
    static let audioOutputReceiptTextLimit = 160

    /// An always-on receipt for an mpv audio-output error or fatal message, or nil for anything else.
    /// AO messages carry driver names and CoreAudio status codes, not URLs, but the text is still
    /// reduced to bounded printable ASCII and withheld outright if it looks like it carries a URL.
    static func audioOutputErrorReceipt(prefix: String, level: String, message: String) -> String? {
        guard prefix == "ao" || prefix.hasPrefix("ao/"),
              level == "error" || level == "fatal" else { return nil }
        let module = safeToken(prefix)
        guard message.utf8.count <= 4_096, !message.contains("://"), !message.contains("@") else {
            return "audio output error \(module): (message withheld)"
        }
        let printable = String(String.UnicodeScalarView(message.unicodeScalars.map {
            $0.value >= 0x20 && $0.value < 0x7F ? $0 : " "
        }))
        let collapsed = printable.split(separator: " ").joined(separator: " ")
        let text = String(collapsed.prefix(audioOutputReceiptTextLimit))
        return text.isEmpty ? nil : "audio output error \(module): \(text)"
    }

    private static func safeToken(_ value: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_/-")
        return String(value.lowercased().prefix(40).filter { allowed.contains($0) })
    }

    // MARK: Video scaling

    /// Chroma scaler for High Quality on a UHD source on macOS. ewa_lanczossharp is a polar (2D)
    /// filter evaluated per output pixel at the full luma size (8.3 MP for 2160p); lanczos is the
    /// separable filter Standard already uses for chroma, so it is a proven path at a fraction of the
    /// taps. At UHD the chroma plane is already 1920x1080 and is usually downscaled again to the
    /// display, so the EWA chroma gain is not visible there.
    static let ultraHDChromaScaler = "lanczos"
    /// One deband pass instead of High Quality's two. UHD sources are high bitrate (often 10-bit)
    /// and band far less, and the deband pass also runs over the full 8.3 MP frame.
    static let ultraHDDebandIterations = "1"

    /// The scaler/deband options for `preset` given the decoded source size (0x0 when unknown, as at
    /// setup). Only macOS High Quality on a UHD source differs from the preset table: chroma and
    /// deband get cheaper, the EWA luma upscaler stays. A power-user option that touches the renderer,
    /// a scaler or deband leaves the preset untouched so the user's choice keeps winning.
    static func videoScalingOptions(
        preset: VideoUpscaling,
        platform: Platform,
        videoWidth: Int,
        videoHeight: Int,
        customOptionKeys: [String]
    ) -> [(key: String, value: String)] {
        let baseline = preset.mpvOptions
        guard platform == .macOS, preset == .highQuality,
              TVOSFramePresentationPolicy.isUltraHighDefinition(width: videoWidth, height: videoHeight),
              !overridesScalingOrDeband(customOptionKeys) else {
            return baseline
        }
        return baseline.map { entry in
            switch entry.key {
            case "cscale": return (entry.key, ultraHDChromaScaler)
            case "deband-iterations": return (entry.key, ultraHDDebandIterations)
            default: return entry
            }
        }
    }

    static func overridesScalingOrDeband(_ keys: [String]) -> Bool {
        TVOSFramePresentationPolicy.hasCustomRendererOrScaler(keys) || keys.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: "_", with: "-").hasPrefix("deband")
        }
    }

    /// The live property writes that move mpv from the `applied` options to `target`, in target
    /// order. A key whose value already matches is skipped, so re-evaluating on every video
    /// reconfiguration costs nothing once settled.
    static func scalingOptionChanges(
        applied: [(key: String, value: String)],
        target: [(key: String, value: String)]
    ) -> [(key: String, value: String)] {
        target.filter { entry in
            applied.last(where: { $0.key == entry.key })?.value != entry.value
        }
    }
}
