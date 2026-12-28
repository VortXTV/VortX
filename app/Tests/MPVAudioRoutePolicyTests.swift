// MPVAudioRoutePolicyTests: standalone contract for the tvOS audio-route policy.
//
//   xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
//     app/Sources/Player/AudioOutputMode.swift \
//     app/Tests/MPVAudioRoutePolicyTests.swift \
//     -o _build/mpv-audio-route-policy-tests \
//     && _build/mpv-audio-route-policy-tests

import Foundation

// AudioOutputMode.swift consults RemoteConfig only for the unrelated tvOS spdif experiment.
// This minimal standalone substitute keeps the production policy itself in the executable.
enum RemoteConfig {
    struct Snapshot: Sendable {
        func isFeatureOn(_ key: String, default fallback: Bool) -> Bool { fallback }
    }

    static let snapshot = Snapshot()
}

@main
@MainActor
private enum MPVAudioRoutePolicyTests {
    static var failures = 0

    static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if condition() {
            print("PASS: \(name)")
        } else {
            failures += 1
            print("FAIL: \(name)")
        }
    }

    static func section(_ source: String, from start: String, to end: String) -> String? {
        guard let startRange = source.range(of: start),
              let endRange = source.range(of: end, range: startRange.upperBound..<source.endIndex) else {
            return nil
        }
        return String(source[startRange.lowerBound..<endRange.lowerBound])
    }

    static func ordered(_ needles: [String], in source: String) -> Bool {
        var cursor = source.startIndex
        for needle in needles {
            guard let range = source.range(of: needle, range: cursor..<source.endIndex) else {
                return false
            }
            cursor = range.upperBound
        }
        return true
    }

    static func hasActualOutputTruth(_ source: String) -> Bool {
        guard let refresh = section(
            source,
            from: "private func refreshAudioSessionPolicy()",
            to: "/// mpv `audio-samplerate`"
        ) else {
            return false
        }
        return ordered(
            [
                "let maximumOutputChannels = session.maximumOutputNumberOfChannels",
                "let requestedOutputChannels = AudioRoutePolicy.preferredOutputChannels(",
                "try? session.setPreferredOutputNumberOfChannels(requestedOutputChannels)",
                "let actualOutputChannels = AudioRoutePolicy.resolvedOutputChannels(session.outputNumberOfChannels)",
                "outputChannels = actualOutputChannels",
            ],
            in: refresh
        ) && !refresh.contains("outputChannels = max(session.maximumOutputNumberOfChannels, 2)")
    }

    static func hasExplicitStereoSessionPredicate(_ source: String) -> Bool {
        source.contains("mode != .stereo")
            && source.contains("return 2")
    }

    static func hasRuntimeRefreshWiring(_ source: String) -> Bool {
        guard let reapply = section(
            source,
            from: "private func applyChannelPolicy(force: Bool = false)",
            to: "@objc private nonisolated func audioRouteChanged"
        ), let modeSwitch = section(
            source,
            from: "func setAudioOutputMode(_ mode: AudioOutputMode)",
            to: "var playbackInfoGeneration:"
        ), let routeChange = section(
            source,
            from: "@objc private nonisolated func audioRouteChanged(_ note: Notification)",
            to: "#endif   // canImport(UIKit): audio-session + lifecycle observers are iOS/tvOS only"
        ) else {
            return false
        }
        return ordered(
            [
                "refreshAudioSessionPolicy()",
                "setString(\"audio-channels\", next.0)",
            ],
            in: reapply
        ) && modeSwitch.contains("applyChannelPolicy(force: true)")
            && routeChange.contains("applyChannelPolicy()")
    }

    static func clearsStaleSampleRate(_ source: String) -> Bool {
        guard let reapply = section(
            source,
            from: "private func applyChannelPolicy(force: Bool = false)",
            to: "@objc private nonisolated func audioRouteChanged"
        ) else {
            return false
        }
        return ordered(
            [
                "let next = (channelPolicy, sampleRatePolicy ?? 0)",
                "setString(\"audio-channels\", next.0)",
                "setString(\"audio-samplerate\", String(next.1))",
            ],
            in: reapply
        ) && !reapply.contains("if next.1 > 0")
    }

    static func hasDiagnosticsReceipt(_ source: String) -> Bool {
        guard let refresh = section(
            source,
            from: "private func refreshAudioSessionPolicy()",
            to: "/// mpv `audio-samplerate`"
        ) else {
            return false
        }
        return refresh.contains("DiagnosticsLog.log(")
            && refresh.contains("\"player\",")
            && refresh.contains("audio route policy mode=")
            && refresh.contains(" port=")
            && refresh.contains(" max=")
            && refresh.contains(" actual=")
            && refresh.contains(" requested=")
            && refresh.contains(" resolved=")
            && !refresh.localizedCaseInsensitiveContains("url")
    }

    /// Source-wiring coverage only. Real audio output and route delivery need device acceptance.
    static func hasSilentPreviewIsolation(_ source: String) -> Bool {
        guard let setup = section(source, from: "func setupMpv()", to: "let initializationStatus = mpv_initialize(mpv)"),
              let refresh = section(source, from: "private func refreshAudioSessionPolicy()", to: "/// mpv `audio-samplerate`"),
              let reapply = section(source, from: "private func applyChannelPolicy(force: Bool = false)", to: "@objc private nonisolated func audioRouteChanged"),
              let route = section(source, from: "@objc private nonisolated func audioRouteChanged(_ note: Notification)", to: "#endif   // canImport(UIKit): audio-session + lifecycle observers are iOS/tvOS only"),
              let track = section(source, from: "func setAudioTrack(_ id: Int)", to: "func setSubtitleTrack(_ id: Int)") else { return false }
        return ordered(["for (key, value) in PlaybackSettings.parsedCustomMpvOptions",
                        "if startMuted {", "if previewAudio {", "previewSound.permitted", "restorePreviewSession(",
                        "if !previewAudio {", "let disabledAudio = mpv_set_option_string(mpv, \"aid\", \"no\")",
                        "guard disabledAudio >= 0 else {", "mpv = nil", "mpv_terminate_destroy(failedContext)"], in: setup)
            && ordered(["guard !startMuted else { return }", "AVAudioSession.sharedInstance()"], in: refresh)
            && ordered(["guard !startMuted, mpv != nil else { return }", "refreshAudioSessionPolicy()"], in: reapply)
            && ordered(["guard !startMuted else { return }", "DispatchQueue.main.async"], in: route)
            && ordered(["guard !startMuted else { return }", "TrackSelector.shouldApplyAudioSelection", "setString(MPVProperty.aid"], in: track)
            && source.contains("if !startMuted || previewAudio, let sidecar {")
            && source.contains("if !ApplePlaybackLifecycle.shared.manages(self) {\n            pause()")
            && source.contains("guard muted || !startMuted || previewAudio else { return }")
            && source.contains("if !startMuted {\n            NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChanged)")
    }

    static func hasPreviewActivationRecovery(_ source: String) -> Bool {
        guard let setup = section(source, from: "func setupMpv()", to: "let initializationStatus = mpv_initialize(mpv)"),
              let restore = section(source, from: "private func restorePreviewSession(", to: "var trailerSoundEnabled: Bool")
        else { return false }
        return ordered(["if previewAudio {", "restorePreviewSession(", "if !previewAudio {", "playAudioSidecarURL = nil"], in: setup)
            && ordered(["UIApplication.shared.applicationState == .active", "!FullscreenPlaybackGate.shared.playerActive",
                        "#if os(tvOS)", ".playback", ".mixWithOthers", "#else", ".ambient",
                        "try session.setActive(true)", "routeRate(session.sampleRate)"], in: restore)
            && source.contains("previewSound.takeActivationRetry()")
            && source.contains("diagnosticString(\"current-ao\")")
            && source.contains("diagnosticInt(\"audio-out-params/samplerate\")")
    }

    static func main() throws {
        check("stale hardware mode stays editable without showing an unavailable option",
              AudioOutputMode.auto.settingsTag(selected: "unavailable") == "unavailable"
                && AudioOutputMode.stereo.settingsTag(selected: "unavailable") == "stereo"
                && AudioOutputMode.auto.settingsTag(selected: "stereo") == "auto")
        // The policy's request uses maximum capability, while the playback choice uses the
        // realized route. A capable HDMI route can legitimately advertise 8 but currently open 2.
        let autoSupportsMultichannel = AudioRoutePolicy.supportsMultichannelContent(
            mode: .auto,
            maximumOutputChannels: 8,
            routeIsStereoOnly: false,
            routeIsAirPods: false
        )
        check("max 8 / actual 2 Auto still resolves to a stereo downmix",
              autoSupportsMultichannel
                && AudioRoutePolicy.preferredOutputChannels(
                    mode: .auto,
                    maximumOutputChannels: 8,
                    routeIsStereoOnly: false,
                    routeIsAirPods: false
                ) == 8
                && AudioRoutePolicy.channelPolicy(
                    mode: .auto,
                    actualOutputChannels: 2,
                    routeIsStereoOnly: false,
                    routeIsAirPods: false
                ) == "stereo")

        check("max 8 / actual 6 Auto preserves safe multichannel",
              AudioRoutePolicy.channelPolicy(
                mode: .auto,
                actualOutputChannels: 6,
                routeIsStereoOnly: false,
                routeIsAirPods: false
              ) == "auto-safe")

        check("Stereo always disables multichannel content and requests 2 channels",
              !AudioRoutePolicy.supportsMultichannelContent(
                mode: .stereo,
                maximumOutputChannels: 8,
                routeIsStereoOnly: false,
                routeIsAirPods: true
              ) && AudioRoutePolicy.preferredOutputChannels(
                mode: .stereo,
                maximumOutputChannels: 8,
                routeIsStereoOnly: false,
                routeIsAirPods: true
              ) == 2
                && AudioRoutePolicy.channelPolicy(
                    mode: .stereo,
                    actualOutputChannels: 8,
                    routeIsStereoOnly: false,
                    routeIsAirPods: true
                ) == "stereo")

        check("stereo-only route stays at 2 channels",
              !AudioRoutePolicy.supportsMultichannelContent(
                mode: .auto,
                maximumOutputChannels: 8,
                routeIsStereoOnly: true,
                routeIsAirPods: false
              ) && AudioRoutePolicy.preferredOutputChannels(
                mode: .auto,
                maximumOutputChannels: 8,
                routeIsStereoOnly: true,
                routeIsAirPods: false
              ) == 2
                && AudioRoutePolicy.resolvedOutputChannels(0) == 2
                && AudioRoutePolicy.channelPolicy(
                    mode: .auto,
                    actualOutputChannels: 8,
                    routeIsStereoOnly: true,
                    routeIsAirPods: false
                ) == "stereo")

        check("capable requests are bounded to 8 channels",
              AudioRoutePolicy.preferredOutputChannels(
                mode: .auto,
                maximumOutputChannels: 12,
                routeIsStereoOnly: false,
                routeIsAirPods: false
              ) == 8)

        let testFile = URL(fileURLWithPath: #filePath)
        let app = testFile.deletingLastPathComponent().deletingLastPathComponent()
        let controllerURL = app.appendingPathComponent("Sources/Player/MPVMetalViewController.swift")
        let modeURL = app.appendingPathComponent("Sources/Player/AudioOutputMode.swift")
        let lifecycleURL = app.appendingPathComponent("SourcesShared/ApplePlaybackLifecycle.swift")
        let lifecycle = try String(contentsOf: lifecycleURL, encoding: .utf8)
        let controller = try String(contentsOf: controllerURL, encoding: .utf8)
        let modeSource = try String(contentsOf: modeURL, encoding: .utf8)

        check("initial setup refreshes the session before pre-init audio policy",
              ordered(
                [
                    "try session.setActive(true)",
                    "refreshAudioSessionPolicy()",
                    "mpv = mpv_create()",
                ],
                in: controller
              ))
        check("production policy uses the realized output channel count", hasActualOutputTruth(controller))
        check("Stereo has an explicit AVAudioSession predicate", hasExplicitStereoSessionPredicate(modeSource))
        check("route change and live mode refresh before mpv audio properties", hasRuntimeRefreshWiring(controller))
        check("nonzero to zero sample-rate transition clears the stale mpv property",
              clearsStaleSampleRate(controller))
        check("DiagnosticsLog receipt is bounded to route-policy facts", hasDiagnosticsReceipt(controller))
        check("silent previews disable audio after custom options and ignore audio routes", hasSilentPreviewIsolation(controller))
        check("opted-in previews keep sidecars during session recovery and require a real output", hasPreviewActivationRecovery(controller))
        check("an episode on a newly constructed engine does not claim audio twice",
              ordered(["replacedMediaForAudio = seekEOFReloadSource != nil", "seekEOFReloadSource = SeekEOFReloadSource("],
                      in: controller)
                && ordered(["func episode(", "mpv.replacedMediaForAudio", "policy.episode("], in: lifecycle))
        check("a retiring controller cannot reconfigure the new owner's audio route",
              ordered(["func audioRouteChanged(", "ApplePlaybackLifecycle.shared.manages(self)",
                       "self.applyChannelPolicy()"], in: controller))
        check("a preview cannot claim the owner's audio session through recovery",
              ordered(["func restorePlaybackAudio()", "guard !startMuted", "!requestedPauseIntent",
                       "replayAudioMuted == false", "try AVAudioSession.sharedInstance().setActive(true)"],
                      in: controller) && lifecycle.contains("guard !mpv.startMuted else { return nil }"))
        let enabledPreviewMutant = controller.replacingOccurrences(
            of: "let disabledAudio = mpv_set_option_string(mpv, \"aid\", \"no\")",
            with: "let disabledAudio = mpv_set_option_string(mpv, \"aid\", \"auto\")")
        check("hostile: audio-enabled preview fails isolation contract", !hasSilentPreviewIsolation(enabledPreviewMutant))
        let routePreviewMutant = controller.replacingOccurrences(
            of: "guard !startMuted, mpv != nil else { return }", with: "guard mpv != nil else { return }")
        check("hostile: muted preview route reapply fails isolation contract", !hasSilentPreviewIsolation(routePreviewMutant))

        let maximumAsActualMutant = controller.replacingOccurrences(
            of: "outputChannels = actualOutputChannels",
            with: "outputChannels = max(session.maximumOutputNumberOfChannels, 2)"
        )
        check("hostile: maximum-as-actual mutation fails", !hasActualOutputTruth(maximumAsActualMutant))

        let missingStereoMutant = modeSource.replacingOccurrences(of: "mode != .stereo", with: "true")
        check("hostile: missing Stereo predicate fails", !hasExplicitStereoSessionPredicate(missingStereoMutant))

        let missingLiveRefreshMutant = controller.replacingOccurrences(
            of: "applyChannelPolicy(force: true)",
            with: "setString(\"audio-channels\", channelPolicy)"
        )
        check("hostile: mode switch without refresh fails", !hasRuntimeRefreshWiring(missingLiveRefreshMutant))

        let staleSampleRateMutant = controller.replacingOccurrences(
            of: "setString(\"audio-samplerate\", String(next.1))",
            with: "if next.1 > 0 { setString(\"audio-samplerate\", String(next.1)) }"
        )
        check("hostile: conditional sample-rate write fails the clear contract",
              !clearsStaleSampleRate(staleSampleRateMutant))

        guard failures == 0 else {
            print("MPVAudioRoutePolicyTests: \(failures) FAILED")
            exit(1)
        }
        print("MPVAudioRoutePolicyTests: ALL PASS")
    }
}
