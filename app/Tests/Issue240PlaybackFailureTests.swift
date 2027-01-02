import Foundation

// Compile the production router and terminal policy, not copies of their decisions.
final class ResolvedConfig {
    var features: [String: Bool] = [:]
    func isFeatureOn(_ key: String, default fallback: Bool) -> Bool { features[key] ?? fallback }
}
enum RemoteConfig {
    nonisolated(unsafe) static var snapshot = ResolvedConfig()
}
enum DVDisplaySupport {
    @MainActor static var isCapable = true
}

@main
enum Issue240PlaybackFailureTests {
    static func main() throws {
        var failures = 0
        func check(_ label: String, _ condition: Bool) {
            print("\(condition ? "PASS" : "FAIL") \(label)")
            if !condition { failures += 1 }
        }
        func section(_ source: String, from start: String, to end: String) -> String {
            guard let lower = source.range(of: start),
                  let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else {
                return ""
            }
            return String(source[lower.lowerBound..<upper.lowerBound])
        }
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8)
        }

        let key = PlayerEngineRouter.dvRemuxKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let mkv = URL(string: "https://stream.example.invalid/movie.DV.mkv")!
        for storedOff: Any in [false, 0, "0"] {
            UserDefaults.standard.set(storedOff, forKey: key)
            for remote in [nil, false, true] as [Bool?] {
                RemoteConfig.snapshot.features = remote.map { ["dvRemux": $0] } ?? [:]
                let resolution = PlayerEngineRouter.dvRemuxResolution(dvDisplayCapable: true)
                check("explicit Off (\(storedOff)) wins over remote \(String(describing: remote)) and DV display",
                      !resolution.enabled && resolution.source == .user)
                for preference in PlayerEngineRouter.Override.allCases {
                    check("Off survives engine preference \(preference.rawValue)",
                          PlayerEngineRouter.engine(for: mkv, isTorrent: false, isDolbyVision: true,
                                                    override: preference, dvDisplayCapable: true) == .mpv)
                    check("Off diagnostic retains user provenance",
                          PlayerEngineRouter.dvRemuxRouteDescription(dvDisplayCapable: true,
                                                                    override: preference) == "dvRemux=off(user)")
                }
            }
        }
        UserDefaults.standard.removeObject(forKey: key)
        RemoteConfig.snapshot.features = [:]
        check("absent preference retains display default, not an invented Off",
              PlayerEngineRouter.dvRemuxResolution(dvDisplayCapable: true).source == .displayDefault
                && PlayerEngineRouter.dvRemuxEnabled(dvDisplayCapable: true))

        let player = try source("Sources/PlayerScreen.swift")
        let tv = try source("SourcesTV/TVPlayerView.swift")
        let suite = "source-retry-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let retryKey = "vortx.player.badSourceAutoRetry"
        check("retry defaults to on without writing the preference",
              BadSourceAutoRetrySetting.key == retryKey && BadSourceAutoRetrySetting.defaultEnabled
                && BadSourceAutoRetrySetting.isEnabled(in: defaults) && defaults.object(forKey: retryKey) == nil)
        for enabled in [false, true, false] {
            defaults.set(enabled, forKey: retryKey)
            check("retry sees the current stored choice \(enabled), including changes during recovery",
                  BadSourceAutoRetrySetting.isEnabled(in: defaults) == enabled)
        }
        defaults.removeObject(forKey: retryKey)
        check("clearing the stored choice restores automatic retry", BadSourceAutoRetrySetting.isEnabled(in: defaults))
        let touchSettings = try source("SourcesiOS/iOSSettingsView.swift")
        let tvSettings = try source("SourcesTV/SettingsView.swift")
        for settings in [touchSettings, tvSettings] {
            check("both playback settings bind the same default-on preference",
                  settings.contains("@AppStorage(BadSourceAutoRetrySetting.key) private var badSourceAutoRetry = BadSourceAutoRetrySetting.defaultEnabled")
                    && settings.contains("Automatically retry failed sources"))
        }
        check("the touch and Mac toggle and both TV builds write the shared choice",
              touchSettings.contains("isOn: $badSourceAutoRetry")
                && tvSettings.contains("badSourceAutoRetry = ($0 == \"1\")"))
        check("searching for retry or failed sources shows Playback",
              section(touchSettings, from: "case .playback: return [", to: "case .downloads:")
                .contains("automatically retry failed sources"))
        for (name, surface) in [("touch/Mac", player), ("TV", tv)] {
            func method(_ name: String) -> String {
                section(surface, from: "private func " + name + "(", to: "\n    }")
            }
            let failed = method("handleLoadFailure")
            let reconnect = name == "TV" ? failed : method("scheduleReconnect")
            let timed = section(reconnect, from: "Task.sleep(for: .seconds(", to: "retryLoad(resetAutoRetries: false)")
            let exhausted = section(failed, from: "guard autoRetryCount < maxAutoRetries, BadSourceAutoRetrySetting.isEnabled() else {",
                                    to: "autoRetryCount += 1")
            check("\(name) opting out skips backoff but still offers same-file renewal and manual recovery",
                  exhausted.contains("recoverCurrentNativeDebridLink(") && exhausted.contains("presentTerminalLoadFailure()")
                    && timed.contains("BadSourceAutoRetrySetting.isEnabled()") && timed.contains("handleLoadFailure(")
                    && method("handleStartTimeout").contains("if reopenSlowPick() { return }")
                    && method("reopenSlowPick").contains("bufferGraceUsed < maxBufferGraceExtensions, BadSourceAutoRetrySetting.isEnabled() else { return false }"))
            let waiting = method("awaitCopy")
            let wait = section(waiting, from: "guard downloadedPlayback == nil", to: "awaitedFreshSources = true")
            check("\(name) a disabled retry cannot wait for late alternatives or spend a source hop",
                  exhausted.contains("if awaitCopy() { return }")
                    && wait.contains("BadSourceAutoRetrySetting.isEnabled() else { return false }")
                    && waiting.contains("guard BadSourceAutoRetrySetting.isEnabled(), sourceHops < maxSourceHops else { break }")
                    && method("nextUntriedStream").contains("guard BadSourceAutoRetrySetting.isEnabled() else { return nil }")
                    && section(method("hopToNextSource"), from: "ProviderHealth.noteFailure(", to: "guard switchStream(")
                        .contains("nextUntriedStream()"))
            check("\(name) a spent hop budget goes straight to the terminal overlay",
                  wait.contains("sourceHops < maxSourceHops") && wait.contains("downloadedPlayback == nil"))
            check("\(name) waiting on a row does not keep recording the same provider failure",
                  waiting.contains("hopToNextSource(reason: \"fresh sources after wait\", recordFailure: false)")
                    && waiting.contains("hopToNextSource(reason: \"closest copy\", recordFailure: false, closest: copy)")
                    && method("hopToNextSource").contains("if recordFailure, let dying = currentStream"))
            let audio = method("admitIncomingEpisodeAudio")
            check("\(name) a rejected track still blocks commitment with automatic retry off",
                  audio.contains("let automaticRetry = BadSourceAutoRetrySetting.isEnabled()")
                    && audio.contains("let retry = automaticRetry && BingeAudioContinuityPolicy.shouldRetry(")
                    && audio.contains("pendingAdvance?.terminal = true") && audio.contains("if retry,")
                    && audio.contains("uncommittedIdentityBlocked = true") && audio.contains("presentTerminalLoadFailure()"))
            let manual = method("retryPlaybackByUser")
            let advance = name == "TV" ? method("play") : method("goToEpisode")
            check("\(name) manual retry and normal episode changes remain independent of auto-retry",
                  manual.contains("origin: .retry") && manual.contains("retryLoad()")
                    && !manual.contains("BadSourceAutoRetrySetting") && advance.contains("WatchedRelease.isSuccessor(")
                    && !advance.contains("BadSourceAutoRetrySetting"))
            let transport = section(surface, from: "if finalTransportFallback.takeFallback(", to: "retryLoad(resetAutoRetries: false)")
            check("\(name) the original transport may reopen after an expired final link",
                  !transport.isEmpty && !transport.contains("BadSourceAutoRetrySetting"))
        }
        check("TV empty-source recovery honours Off and Re-find can still show the choices",
              tv.contains("guard BadSourceAutoRetrySetting.isEnabled(), let owner = currentEmptySourceRecoveryOwner")
                && tv.contains("hasHopBudget: BadSourceAutoRetrySetting.isEnabled() && sourceHops < maxSourceHops")
                && tv.contains("if hasManualAlternative(in: groups) { openPanel(.sources) }"))
        let avFailure = section(player, from: "if recoverCurrentNativeDebridLink(reason: \"AVPlayer failure\")",
                                to: "demoteAVPlayerToMPV(silent: !hasStartedPlaying)")
        let zeroPacket = section(avFailure, from: "if !hasStartedPlaying, RemuxFirstPacketFailure.isTerminalZeroPacket(avFailureMessage) {",
                                 to: "if hopToNextSource(reason: \"remux terminal zero-packet source\")")
        let optedOut = section(zeroPacket, from: "guard BadSourceAutoRetrySetting.isEnabled() else {", to: "\n                    }")
        check("a proven empty stream stops before an engine retry when Off, after allowing same-file renewal",
              optedOut.contains("presentTerminalLoadFailure()\n                        return")
                && !optedOut.contains("demoteAVPlayerToMPV("))
        check("ordinary AV failures retain the decoder fallback",
              avFailure.contains("if hopToNextSource(reason: \"remux terminal zero-packet source\") { return }\n                }")
                && avFailure.components(separatedBy: "BadSourceAutoRetrySetting").count == 2)
        let terminal = section(player, from: "private func presentTerminalLoadFailure()", to: "/// Fail (or hop)")
        for task in ["autoRetryTask", "loadTimeout", "recoveryDeadline"] {
            check("terminal presentation cancels \(task) before publication",
                  section(terminal, from: "private func presentTerminalLoadFailure()", to: "publish:")
                    .contains("\(task)?.cancel()"))
        }
        let property = section(player, from: "private func handleProperty(", to: "if let loadToken, loadToken == recoveryPauseOwner")
        check("terminal overlay fences late playback callbacks", property.contains("guard !loadFailed else { return }"))
        let changed = section(player, from: "guard resultIsCurrent else {", to: "let healthyPending")
        check("a retired lookup at the end exits to a new choice only while it owns the episode",
              changed.contains("autoAdvance && resolutionBudget.origin == .automatic")
              && changed.contains("!Task.isCancelled && pendingAdvance == nil")
              && changed.contains("currentEpisodeResolutionOwner == resolutionOwner && !episodeResolutionAdmitted")
              && changed.contains("failedEpisodeResolutionID = videoId")
              && changed.contains("presentTerminalLoadFailure()") && changed.contains("showExhaustedEpisodeSources()"))
        let nilEpisode = section(player, from: "guard let es = resolved, resolutionBudget.canAdmit(", to: "guard EpisodePlaybackIdentity.canIssueEpisodeSwitch(")
        check("failed next-episode resolution cannot silently dismiss playback",
              !nilEpisode.isEmpty && !nilEpisode.contains("onClose()") && nilEpisode.contains("presentTerminalLoadFailure()"))
        check("failed episode retains its retry target", nilEpisode.contains("failedEpisodeResolutionID = videoId"))
        let episodeAdmission = section(player, from: "private func goToEpisode(", to: "let retainedPreparedEpisode = takePreparedEpisode(for: videoId)")
        check("resolver target survives a failed Retry until the player command is accepted",
              episodeAdmission.contains("failedEpisodeResolutionID = videoId")
                && !episodeAdmission.contains("failedEpisodeResolutionID = nil"))
        let duplicateEpisode = section(player, from: "guard EpisodePlaybackIdentity.canIssueEpisodeSwitch(",
                                       to: "episodeResolveGeneration = nil\n            // PUBLISH-AT-FIRST-FRAME")
        check("duplicate outgoing URL remains a terminal resolution error with the retained target",
              duplicateEpisode.contains("if es.meta.videoId != curMeta?.videoId {")
                && section(duplicateEpisode, from: "if es.meta.videoId != curMeta?.videoId {", to: "} else {")
                    .contains("presentTerminalLoadFailure()"))
        let rejectedCommand = section(player, from: "guard let issuedToken else {", to: "pendingAdvance?.loadToken = issuedToken")
        check("rejected command does not drop the retained resolver target",
              rejectedCommand.contains("presentTerminalLoadFailure()")
                && !rejectedCommand.contains("failedEpisodeResolutionID = nil"))
        let refusedReplacement = section(rejectedCommand, from: "if restoreSupersededAdvance() { return false }",
                                           to: "presentTerminalLoadFailure()")
        check("refusing a replacement before the incoming episode's first frame restores its retry target",
              refusedReplacement.contains("failedEpisodeResolutionID = priorPending.meta.videoId"))
        let selection = section(player, from: "private func switchStream(to stream:", to: "srcProbeLoadStart = Date()")
        check("a refused or identical manual choice leaves the failed clock parked",
              !section(selection, from: "let edition =", to: "guard newURL != curURL").contains("setPaused(false")
              && section(selection, from: "} else if issuedToken == nil {", to: "playbackDeadlineClock.setPaused(false")
                    .contains("return false"))
        let retry = section(player, from: "private func retryPlaybackByUser()", to: "private func viewerToggle()")
        func retriesFailedEpisodeFirst(_ body: String) -> Bool {
            let beforeReload = section(body, from: "private func retryPlaybackByUser()", to: "retryLoad()")
            let branch = section(beforeReload, from: "if let target = failedEpisodeResolutionID {",
                                 to: "localNNTPStallRecovery = .init()")
            let denied = section(branch, from: "if !goToEpisode(target, origin: .retry) {", to: "}")
            return denied.contains("presentTerminalLoadFailure()")
                && branch.contains("}\n            return\n        }")
                && !beforeReload.contains("failedEpisodeResolutionID = nil")
        }
        check("manual retry resolves the failed episode before reloading any old URL",
              retriesFailedEpisodeFirst(retry))
        check("the retry guard rejects a lost target, automatic origin, fallthrough or premature reload",
              !retriesFailedEpisodeFirst(retry.replacingOccurrences(of: "goToEpisode(target,", with: "goToEpisode(other,"))
                && !retriesFailedEpisodeFirst(retry.replacingOccurrences(of: "origin: .retry", with: "origin: .automatic"))
                && !retriesFailedEpisodeFirst(retry.replacingOccurrences(of: "return", with: ""))
                && !retriesFailedEpisodeFirst(retry.replacingOccurrences(of: "if let target =", with: "retryLoad()\n        if let target =")))
        let deadline = section(player, from: "private func armEpisodeResolutionDeadline(", to: "private func admitEpisodeResolutionIfCurrent(")
        check("resolver timeout preserves its exact target", deadline.contains("failedEpisodeResolutionID = owner.videoID"))
        let replacement = section(player, from: "private func resetRuntimeForIssuedSourceSwitch(",
                                  to: "private func resetRuntimeForIssuedEpisode()")
        check("accepted replacement reopens callbacks and clears resolver failure",
              replacement.contains("loadFailed = false") && replacement.contains("failedEpisodeResolutionID = nil"))
        let overlay = section(player, from: "private var loadErrorOverlay:", to: "private var loadErrorHint:")
        check("resolver failures cannot offer the outgoing episode's source list",
              overlay.contains("if failedEpisodeResolutionID == nil, hasAlternateSources"))
        let recovery = try source("SourcesShared/FailedEpisodeSources.swift")
        let phone = try source("SourcesiOS/PlatformModifiers.swift")
        let tvRoot = try source("SourcesTV/RootTabView.swift")
        let appleDetail = try source("SourcesiOS/iOSDetailView.swift")
        let tvDetail = try source("SourcesTV/DetailView.swift")
        check("the source destination uses a ready exact provider response and never auto-plays",
              recovery.contains("details.appleCWLaunchEpisodes(for: request.target.titleID)")
              && recovery.contains("request.target.index(in: rows)")
              && recovery.components(separatedBy: "autoPlayOnAppear: false").count == 3
              && recovery.components(separatedBy: "suppressPreferenceAutoPlay: true").count == 3)
        check("only a current, unissued successor can open its source picker after all releases fail",
              [player, tv].allSatisfy { source in
                  let next = section(source, from: "private func showExhaustedEpisodeSources()", to: "private func showFailedEpisodeSources(")
                  return next.contains("watchPartyScenePhase == .active, allowsWholeEpisodeChoices")
                      && next.contains("pendingAdvance == nil, let request = failedEpisodeSources")
                      && next.contains("request.target.video.id == failedEpisodeResolution")
                      && next.contains("request.target.video.id != curMeta?.videoId")
                      && next.contains("showFailedEpisodeSources(request)")
                      && source.components(separatedBy: "showExhaustedEpisodeSources()").count >= 4
              })
        check("retry and ordinary Back stay independent of the exact player exit",
              [player, tv].allSatisfy {
                  $0.contains("failedEpisodeSources?.id == request.id")
                      && $0.contains("request.admits(episode: episodeSwitchGeneration, source: sourceSwitchGeneration)")
                      && $0.contains("chooseEpisodeSources?(request) == true")
              } && phone.contains("item?.id == launch.id") && phone.contains("item == nil, !gate.playerActive")
              && tvRoot.contains("presenter.request?.id == req.id, episodeSources == nil, request.canPresent"))
        check("manual recovery honors the re-find switch and the profile, registry and queue boundaries",
              appleDetail.contains("if refindEnabled {\n                    refindEpisodeSources()")
              && tvDetail.contains("if refindEnabled {\n                    refindSources()")
              && tv.contains("hasAlternates: hasManualAlternative(in: sourcePanelGroups)")
              && recovery.contains("owner.isCurrent && viewer.stillOwnsCurrentContext")
              && recovery.contains("queue.route == nil && queue.editorID == nil"))
        check("failure actions can stack or scroll on a small screen",
              overlay.contains("ViewThatFits(in: .horizontal)") && overlay.contains("VStack(spacing: 12) { loadErrorActions }")
              && overlay.contains("ViewThatFits(in: .vertical)") && overlay.contains("ScrollView { content }"))
        let sourcePicker = section(player, from: "var isSourcePicker: Bool", to: "var dismissesAfterPick: Bool")
        let presentation = section(player, from: "if loadFailed && (failedEpisodeResolutionID", to: "if stillWatchingPrompt")
        check("only recovery controls can replace an ordinary source failure",
              sourcePicker.contains("self == .sources || self == .quality || self == .sourceAudio")
              && presentation.contains("failedEpisodeResolutionID != nil || panel?.isSourcePicker != true")
              && presentation.contains("loadErrorOverlay") && presentation.contains("else if let panel")
              && presentation.contains("selectionSheet(panel)"))
        let dismiss = section(player, from: "var dismissesAfterPick: Bool", to: "private struct Row:")
        let pick = section(player, from: "private func pickSource(", to: "private func playableURL(")
        let open = section(player, from: "private func openPanel(_ p:", to: "private func close()")
        let close = section(player, from: "private func close()", to: "private func leavePlayback()")
        let switching = section(player, from: "private func switchStream(", to: "let resume = edition == .restart")
        let sourceChange = section(switching, from: "directAVNoFrameRecovery = nil", to: "let oldHash = currentTorrentHash")
        check("source and quality wait for the chosen file before dismissing",
              dismiss.contains("case .subtitles") && !dismiss.contains(".sources") && !dismiss.contains(".quality")
              && pick.contains("await movieFiles.resolve") && pick.contains("switchStream(to: selected")
              && sourceChange.contains("if userInitiated { close() }"))
        check("leaving or replacing the picker still cancels a pending file choice",
              open.contains("if panel?.isSourcePicker == true, panel != p { movieFiles.cancel() }")
              && close.contains("movieFiles.cancel()") && close.contains("panel = nil"))

        let mpv = try source("Sources/Player/MPVMetalViewController.swift")
        let errorEvent = section(mpv, from: "let msg = String(cString: mpv_error_string(ef.error))",
                                 to: "} else if ef.reason == MPV_END_FILE_REASON_EOF")
        check("MPV error stays separate from successful EOF", errorEvent.contains("self.emit(MPVProperty.endFileError")
              && !errorEvent.contains("endFileEof") && !errorEvent.contains("handleEndFileEOF"))
        check("MPV error receipt includes the numeric code", errorEvent.contains("code=\\(ef.error)"))
        let hint = section(player, from: "private var loadErrorHint:", to: "// MARK: - Controls")
        check("error UI does not diagnose an outage or uncached download without evidence",
              !hint.contains("uncached") && !hint.contains("offline"))

        if failures != 0 { print("\(failures) FAILURE(S)"); exit(1) }
        print("ALL PASS")
    }
}
