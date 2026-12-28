// Focused executable contract for Apple source-row player choices, the iOS/macOS source drill-in,
// and the long-episode Scroll to Top affordance.
//
// Run:
//   mkdir -p app/build && swiftc -parse-as-library -warnings-as-errors \
//     app/SourcesShared/ReceiverURLPolicy.swift \
//     app/SourcesShared/SourcePlayerChoicePolicy.swift \
//     app/Sources/Player/PlayerEngineRouter.swift \
//     app/Tests/AppleSourcePlayerChoiceContractTests.swift \
//     -o app/build/apple-source-player-choice-contract-tests && \
//   app/build/apple-source-player-choice-contract-tests

import Foundation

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

private func source(_ relativePath: String, root: URL) -> String {
    (try? String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
}

private func section(_ source: String, from start: String, to end: String) -> String {
    guard let lower = source.range(of: start),
          let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else { return "" }
    return String(source[lower.lowerBound..<upper.lowerBound])
}

private func ordered(_ needles: [String], in source: String) -> Bool {
    var lower = source.startIndex
    for needle in needles {
        guard let match = source.range(of: needle, range: lower..<source.endIndex) else { return false }
        lower = match.upperBound
    }
    return true
}

/// Both menu choices must reach the current add-on-aware dispatch, with the legacy engine callback
/// retained as a compatibility fallback. Inspect the actual bridge instead of a retired direct call.
private func iosSourceChoicesWired(menu: String, dispatch: String) -> Bool {
    menu.contains("playSourceRow(stream, url, origin: origin, preference: .mpv)")
        && menu.contains("playSourceRow(stream, url, origin: origin, preference: .avfoundation)")
        && menu.contains("canHonorAVPlayerChoice")
        && dispatch.contains("playWithAddon(stream, url, origin, preference)")
        && dispatch.contains("playWithEngine(stream, url, preference)")
}

/// The movie hero may update its ephemeral source-ranking state, but must never write an audio preference
/// or any persistence store from a Menu action. Kept as a source contract because the production view is
/// SwiftUI-only and this executable suite deliberately does not link the app target.
private func hasOnlySessionAudioMenuWrites(_ menu: String) -> Bool {
    let actions = section(menu, from: "Menu {", to: "} label:")
    guard actions.contains("sourceList.sessionAudioLanguages = nil"),
          actions.contains("sourceList.sessionAudioLanguages = [lang.id]") else { return false }
    return ![
        "TrackPreferences.$audioLanguages",
        "TrackPreferences.audioLanguages",
        "UserDefaults",
        ".save(",
        ".set("
    ].contains(where: actions.contains)
}

/// Small executable mirror of the tvOS watchdog ownership boundary. The production assertion below proves the
/// first-frame callback calls the real helper; this model makes the normal source/episode replacement sequence
/// fail if a future edit leaves the watchdog holding the retired item's generation.
private struct TVAVStallWatchdogGenerationModel {
    var activeToken: Int
    var currentItemGeneration: UInt64
    var observedItemGeneration: UInt64?

    mutating func firstFrame(loadToken: Int) {
        guard loadToken == activeToken else { return }
        observedItemGeneration = currentItemGeneration
    }

    var canRecoverProvenSurfaceStall: Bool {
        observedItemGeneration == currentItemGeneration
    }
}

/// Mirror of the token-and-item-owned deadline armed only after the engine has accepted a fresh AVPlayer item.
/// It makes the post-replacement blank-surface branch independently executable without linking the app target.
private struct TVAVPostReplacementFirstFrameDeadlineModel {
    struct Owner: Equatable {
        let loadToken: Int
        let itemGeneration: UInt64
    }

    var owner: Owner?
    var activeToken: Int
    var currentItemGeneration: UInt64
    var hasFirstFrame = false
    var paused = false
    var deadlineArmed = false

    mutating func arm(owner: Owner) {
        self.owner = owner
        deadlineArmed = true
    }

    mutating func pause() {
        paused = true
        deadlineArmed = false
    }

    mutating func resume(loadToken: Int) {
        paused = false
        guard !hasFirstFrame,
              let owner,
              owner.loadToken == loadToken,
              owner.loadToken == activeToken,
              owner.itemGeneration == currentItemGeneration else { return }
        deadlineArmed = true
    }

    mutating func acceptFirstFrame(loadToken: Int) {
        guard owner?.loadToken == loadToken,
              currentItemGeneration == owner?.itemGeneration else { return }
        hasFirstFrame = true
        deadlineArmed = false
        owner = nil
    }

    func expiryCanTakeTerminalPath() -> Bool {
        guard let owner else { return false }
        return deadlineArmed
            && !hasFirstFrame
            && !paused
            && owner.loadToken == activeToken
            && owner.itemGeneration == currentItemGeneration
    }
}

@main
private enum AppleSourcePlayerChoiceContractTests {
    @MainActor
    static func main() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let tvDetail = source("app/SourcesTV/DetailView.swift", root: root)
        let iosDetail = source("app/SourcesiOS/iOSDetailView.swift", root: root)
        let player = source("app/Sources/PlayerScreen.swift", root: root)
        let tvPlayer = source("app/SourcesTV/TVPlayerView.swift", root: root)
        check("production sources are readable", !tvDetail.isEmpty && !iosDetail.isEmpty && !player.isEmpty && !tvPlayer.isEmpty)

        resetFlags()
        let mp4 = URL(string: "https://cdn.example.test/movie.mp4")!
        let mkv = URL(string: "https://cdn.example.test/movie.mkv")!
        let avi = URL(string: "https://cdn.example.test/movie.avi")!
        let loopback = URL(string: "http://127.0.0.1:11470/torrent/0")!
        check("AVPlayer choice accepts a native remote container",
              PlayerEngineRouter.canHonorAVPlayerChoice(
                for: mp4, isTorrent: false, isDolbyVision: false,
                dvDisplayCapable: true, plainRemuxDelivery: true))
        check("AVPlayer choice accepts Matroska only through the enabled remux lane",
              PlayerEngineRouter.canHonorAVPlayerChoice(
                for: mkv, isTorrent: false, isDolbyVision: false,
                dvDisplayCapable: true, plainRemuxDelivery: true))
        check("AVPlayer choice rejects a torrent/loopback route",
              !PlayerEngineRouter.canHonorAVPlayerChoice(
                for: loopback, isTorrent: true, isDolbyVision: false,
                dvDisplayCapable: true, plainRemuxDelivery: true))
        check("AVPlayer choice rejects an unsupported container",
              !PlayerEngineRouter.canHonorAVPlayerChoice(
                for: avi, isTorrent: false, isDolbyVision: false,
                dvDisplayCapable: true, plainRemuxDelivery: true))

        check("external handoff accepts a self-contained direct URL",
              SourcePlayerChoicePolicy.canHandOffExternally(
                url: mp4, isTorrent: false, isUsenet: false, requestHeaders: nil))
        check("external handoff rejects request-header sources",
              !SourcePlayerChoicePolicy.canHandOffExternally(
                url: mp4, isTorrent: false, isUsenet: false, requestHeaders: ["Referer": "redacted"]))
        check("external handoff rejects torrent and usenet descriptors",
              !SourcePlayerChoicePolicy.canHandOffExternally(
                url: mp4, isTorrent: true, isUsenet: false, requestHeaders: nil)
                && !SourcePlayerChoicePolicy.canHandOffExternally(
                    url: mp4, isTorrent: false, isUsenet: true, requestHeaders: nil))
        check("external handoff rejects loopback",
              !SourcePlayerChoicePolicy.canHandOffExternally(
                url: loopback, isTorrent: false, isUsenet: false, requestHeaders: nil))

        let tvPicker = section(tvDetail, from: ".confirmationDialog(\"Pick a player\"", to: "// Keep the disclosure")
        let sharedPicker = section(iosDetail, from: "private var launchPlayerMenu", to: "Label(launchPlayerLabel")
        for (name, picker) in [("Apple TV", tvPicker), ("iPhone, iPad and Mac", sharedPicker)] {
            check("\(name) offers Aether in the launch picker when the engine is available",
                  picker.contains("#if VORTX_AETHER_ENGINE\n")
                    && picker.contains("if PlayerEngineRouter.aetherEngineAvailable {")
                    && picker.contains("Button(\"AetherEngine\")")
                    && picker.contains("launchEnginePreference = .aether")
                    && picker.contains("#endif") && !picker.contains("UserDefaults"))
        }
        check("Apple TV revokes pending random play before changing engines",
              tvPicker.contains("randomPlayIntent?.revoke(); launchEnginePreference = .aether"))
        let tvMenu = section(tvDetail, from: "private func sourcePlayerMenu", to: "private func pinMenu")
        check("tvOS source menu offers one-launch VortX and eligible AVPlayer routes",
              tvMenu.contains("enginePreference: .mpv")
                && tvMenu.contains("enginePreference: .avfoundation")
                && tvMenu.contains("canHonorAVPlayerChoice"))
        check("tvOS external choices use the shared handoff safety gate",
              tvMenu.contains("SourcePlayerChoicePolicy.canHandOffExternally")
                && tvMenu.contains("ExternalPlayers.detected()"))
        check("tvOS source menu never persists a default",
              !tvMenu.contains("UserDefaults") && !tvMenu.contains("overrideKey"))

        let iosMenu = section(iosDetail, from: "private func sourcePlayerMenu", to: "private func pinMenu")
        let iosDispatch = section(iosDetail, from: "private func playSourceRow", to: "@ViewBuilder private func sourcePlayerMenu")
        check("iOS/macOS source menu offers one-launch VortX and eligible AVPlayer routes",
              iosSourceChoicesWired(menu: iosMenu, dispatch: iosDispatch))
        for needle in ["preference: .mpv", "preference: .avfoundation", "canHonorAVPlayerChoice"] {
            check("iOS menu contract rejects removal of \(needle)",
                  !iosSourceChoicesWired(menu: iosMenu.replacingOccurrences(of: needle, with: "REMOVED"),
                                        dispatch: iosDispatch))
        }
        for needle in ["playWithAddon(stream, url, origin, preference)", "playWithEngine(stream, url, preference)"] {
            check("iOS dispatch contract rejects removal of \(needle)",
                  !iosSourceChoicesWired(menu: iosMenu,
                                        dispatch: iosDispatch.replacingOccurrences(of: needle, with: "REMOVED")))
        }
        check("iOS/macOS external choices reuse installed and eligibility APIs",
              iosMenu.contains("ExternalPlayer.canRouteExternally")
                && iosMenu.contains("externalPlayerTargets"))
        for (name, menu, button, launch) in [
            ("iOS/macOS", iosMenu, "ForEach(externalPlayerTargets)", "ExternalPlayer.open("),
            ("tvOS", tvMenu, "ForEach(players)", "ExternalPlayers.open(")
        ] {
            check("\(name) binds viewer and server before selection and rechecks through dispatch",
                  ordered(["SourcePlayerChoicePolicy.canHandOffExternally(",
                           "let viewer = InfuseReturnCoordinator.captureViewer()",
                           "let eligible = SourcePlayerChoicePolicy.captureHandoff(",
                           "StremioServer.movieSelectionID", "StremioServer.isCustom",
                           "!PlaybackSettings.torrentsDisabled", "viewer()", button,
                           "let current = sourceHandoff.activate(eligible",
                           launch, "isCurrent: current", "guard !launched, current()"], in: menu))
        }
        check("delayed handoffs still require the exact movie, episode or live source",
              iosMenu.contains("liveHandoffIsCurrent(stream, origin)") &&
              iosMenu.contains("SourceOrigin.current(for: stream, clicked: origin, groups: libraryModel.groups)") &&
              iosDetail.contains("liveHandoffIsCurrent: { stream, origin in") &&
              tvMenu.contains("targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration)") &&
              tvMenu.contains("admittedSourceOrigin(for: stream, clicked: origin)") &&
              tvMenu.contains("liveChoiceIsCurrent(stream, origin: origin)"))
        let iosList = section(iosDetail, from: "struct iOSSourceList: View", to: "extension iOSSourceList:")
        let tvList = section(tvDetail, from: "struct CoreStreamList: View", to: "private func pinMenu")
        for (name, list) in [("iOS/macOS", iosList), ("tvOS", tvList)] {
            check("\(name) invalidates an external choice even if the row survives disappearance",
                  list.contains("@State private var sourceHandoff = SourcePlayerChoicePolicy.Handoff()") &&
                  list.contains("sourceHandoff.appear()") &&
                  ordered([".onDisappear {", "sourceHandoff.disappear()"], in: list))
        }
        check("movie and live menus bind the detail visit and refuse local presentation",
              iosDetail.components(separatedBy: "handoffRouteIsCurrent: detailHandoffIsCurrent,").count == 3 &&
              ordered(["private func detailHandoffIsCurrent", "route.generation == quickWatchRouteGeneration",
                       "presentation == nil", "initialContinueWatchingIntent?.isCurrent() != false"], in: iosDetail))
        check("episode menus bind the rendered episode and its generation",
              ordered(["progressStreamID: shownVideo.id", "handoffRoute: .init(generation: quickWatchRouteGeneration",
                       "episodeGeneration: episodeTargetGeneration", "handoffRouteIsCurrent: { [shownVideo] route in",
                       "route.episodeGeneration", "route.generation == quickWatchRouteGeneration", "presentation == nil",
                       "episodeTargetIsCurrent(shownVideo, generation: generation)"], in: iosDetail))
        check("the selected menu rechecks its route even if equatable source rows are unchanged",
              iosDetail.contains("lhs.handoffRoute == rhs.handoffRoute") &&
              ordered(["ForEach(externalPlayerTargets)", "let route = handoffRoute", "sourceHandoff.activate(eligible",
                       "handoffRouteIsCurrent(route)", "ExternalPlayer.open("], in: iosMenu))
        check("local source picks and tvOS playback supersede pending external choices",
              ordered(["sourceHandoff.retire()", "playWithAddon(stream, url, origin, preference)"], in: iosDispatch) &&
              ordered([".onChange(of: core.playerActive", "if active {", "sourceHandoff.retire()",
                       "private func play(", "sourceHandoff.retire()", "private func playBest(",
                       "sourceHandoff.retire()"], in: tvList))
        check("unresolved row, engine and quality picks retire Infuse before queuing the local resolver",
              ordered(["sourceHandoff.retire()", "guard let url else {", "playUnresolvedSource?(stream, origin, preference)",
                       "return", "playWithAddon(stream, url, origin, preference)"], in: iosDispatch) &&
              iosList.contains("playSourceRow(option.stream, nil, origin: SourceOrigin(id: option.groupID, addon: option.addon))") &&
              iosList.contains("Button { playSourceRow(stream, nil, origin: origin) }") &&
              iosList.contains("playSourceRow(stream, nil, origin: origin, preference: .mpv)") &&
              iosList.contains("playSourceRow(stream, nil, origin: origin, preference: .avfoundation)"))
        let pinHelp = source("app/SourcesShared/SourceQuickFilterControls.swift", root: root)
        check("a repin notice requires a matching visible group with a non-archive row offering the menu",
              ordered(["pinStore.repinAction(pinContext)", "item.group.id == base", "item.rows.contains",
                       "$0.stream.archive == nil", "hasSourceMenu($0.stream)"], in: pinHelp))
        check("inert iOS/macOS rows cannot promise a pin menu",
              iosList.contains("groups: visibleGroups, hasSourceMenu:") &&
              iosList.contains("stream.playableURL(isEpisode: isEpisode) != nil || canResolveWithoutURL(stream)"))
        check("tvOS uses the same menu eligibility for the notice and the row",
              tvList.contains("groups: visible, hasSourceMenu: hasSourceMenu") &&
              tvList.contains("else if hasSourceMenu(stream) {") &&
              ordered(["private func hasSourceMenu", "playableURL(for: stream) != nil",
                       "canResolveNatively(stream)", "stream.isTorrent || stream.isUsenet"], in: tvList))
        check("iOS/macOS source menu never persists a default",
              !iosMenu.contains("UserDefaults") && !iosMenu.contains("defaultPlayerID"))

        check("iOS/macOS detail exposes a visible session-only player picker",
              iosDetail.contains("private var launchPlayerMenu")
                && iosDetail.contains("launchEnginePreference = .mpv")
                && iosDetail.contains("launchEnginePreference = .avfoundation")
                && iosDetail.contains("launchPlayerMenu"))
        check("one-launch engine input reaches both PlayerScreen presenters",
              iosDetail.components(separatedBy: "initialEnginePreference: launch.enginePreference").count >= 3
                && player.contains("var initialEnginePreference: PlayerEngineRouter.Override? = nil")
                && player.contains("override: initialEnginePreference ?? PlayerEngineRouter.currentOverride"))

        let playerSources = section(player, from: "private func sourceRows()", to: "private func sourceLabel")
        check("iOS/macOS in-player Sources orders Quality then Audio then matching sources",
              ordered([
                "Row(id: \"sources.quality\", label: \"Quality\", detail: \"›\"",
                "Row(id: \"sources.audio\", label: \"Audio\", detail: \"›\"",
                "Row(label: \"Sources\", isHeader: true)",
                "TrackPreferences.$audioLanguagesOverride.withValue(sessionAudioLanguages)",
                "pickSource(stream, origin: SourceOrigin(id: group.id, addon: group.addon))"
              ], in: playerSources))
        check("Mac and iOS use the provider window, with audio only on explicit request",
              playerSources.contains("StreamRanking.manualSourceOrder(")
                && playerSources.contains("language: sessionAudioLanguages?.first")
                && playerSources.contains("SourceQuickFilterPolicy.playerWindow(")
                && !playerSources.contains("StreamRanking.score(")
                && !playerSources.contains(".prefix(perAddon)"))
        check("the Apple desktop and phone player keep the Sources control and sheet eligibility in sync",
              iosDetail.components(separatedBy: "sourceCache: debridCache").count == 3
              && player.contains("sourceCache?.confirmedCacheSnapshot.hashes ?? []")
              && player.contains("let accepts = StreamRanking.manualFilter(debridCachedHashes: hashes)")
              && tvPlayer.contains("proof.owner.displayCurrent?() == true")
              && tvPlayer.contains("proof.revision == DebridKeys.shared.revision")
              && tvPlayer.contains("proof.hashes.intersection(proof.tags.keys)")
              && player.contains("&& accepts(stream) && !StreamRanking.isNonVideo(stream)")
              && player.contains("PlayerSourceAvailability.hasAlternates(currentSourceGroups, playable: canPickSource)")
              && playerSources.contains("let accepts = canPickSource")
              && playerSources.contains("group.streams.filter(accepts)"))
        check("iOS/macOS source Audio drill-in is wired",
              player.contains("sourceAudio, episodes")
                && player.contains("case .sourceAudio:")
                && player.contains("return audioLanguageFilterRows()"))
        let pick = section(player, from: "private func pickSource(", to: "private func sourceRows()")
        check("quality and source switches retain the current-position switch path",
              ordered([
                "accessibilityHint: \"Switches at the current playback position\"",
                "pickSource(opt.stream, origin: nil)",
                "case .sources:",
                "return sourceRows()"
              ], in: player)
                && playerSources.contains("pickSource(stream, origin: SourceOrigin(")
                && ordered([
                  "if let url = playableURL(for: stream)",
                  "switchStream(to: stream, url: url, userInitiated: true, explicitPick: true"
                ], in: pick))

        let tvSourceRows = section(tvPlayer, from: "private func sourceRows()", to: "private func sourceLabel")
        let tvAudioRows = section(tvPlayer, from: "private func audioLanguageFilterRows()", to: "private func playerSettingsRows()")
        let tvRemoteHandling = section(tvPlayer, from: "private func handlePress(_ type: UIPress.PressType)", to: "private var canEditSkip")
        check("tvOS source Audio returns to visibly re-ranked Sources without auto-switching",
              tvSourceRows.contains("TrackPreferences.$audioLanguagesOverride.withValue(sessionAudioLanguages)")
                && tvAudioRows.components(separatedBy:
                    "openPanel(.sources, preferredAccessibilityID: \"sources.audio\")").count == 3
                && !tvAudioRows.contains("resolveAndSwitchStream"))
        check("tvOS source Audio Back restores the stable Audio parent",
              tvRemoteHandling.contains("case .menu:\n                stepBackPanel()")
                && tvSourceRows.contains("accessibilityID: \"sources.audio\", label: \"Audio\"")
                && tvPlayer.contains("invokingPanelRow = rows[optionRow].accessibilityID")
                && tvPlayer.contains("openPanel(previous.page, preferredAccessibilityID: previous.row)")
                && tvPlayer.contains("$0.accessibilityID == identity && !$0.isHeader && $0.isEnabled"))
        check("tvOS episode advance preserves the outgoing surface until a replacement is issued",
              section(tvPlayer, from: "private var firstFrameCoverMetadata:", to: "private var firstFrameCoverMedia:")
                .contains("pendingAdvance?.issued == true")
                && tvPlayer.contains("firstFrameCoverLayer")
                && !tvPlayer.contains("if pendingAdvance != nil {\n                Color.black.ignoresSafeArea()"))
        check("tvOS transport warm caller gates before claiming warmed identity",
              ordered([
                "private func warmNextIfReady()",
                "NextEpisodePreloadPolicy.isTransportWarmEligible(",
                "guard var held = preloaded, held.selection.speculativeURL == held.url else { return }",
                "guard let confirmsForbidden = held.warmRefusalRetry.takeDueRetry(now: now) else { return }",
                "guard preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else {",
                "guard preloadPolicy.isReady(for: target) else { return }",
                "warmedID = pre.episodeID"
              ], in: tvPlayer))
        let tvStall = section(tvPlayer, from: "private func recoverFromStall", to: "private func reloadAtPlayhead")
        check("tvOS AVPlayer stall caller is generation-fenced and never falls through to legacy reload",
              tvPlayer.contains("@State private var avStallWatchdogItemGeneration: UInt64?")
                && tvStall.contains("recoverFreshItemForProvenSurfaceStall(")
                && tvStall.contains("expectedItemGeneration: expectedItemGeneration")
                && tvStall.contains("case .retain(let reason):")
                && tvStall.contains("case .replaceFreshItem:")
                && ordered([
                    "case .terminal(let proof):",
                    "return",
                    "}\n        }\n        guard stallRecoveries < 3"
                ], in: tvStall))
        let tvFirstFrame = section(tvPlayer, from: "case MPVProperty.timePos:", to: "// Seek-in-flight guard")
        check("tvOS normal AV source or episode first frame rearms the watchdog under the active load-token fence",
              tvPlayer.contains("private func rearmAVStallWatchdogItemGenerationIfOwned(by loadToken: PlayerLoadToken)")
                && tvFirstFrame.contains("hasStartedPlaying = true\n                    rearmAVStallWatchdogItemGenerationIfOwned(by: event.loadToken)")
                && tvPlayer.contains("activeToken: avPlayer.activeLoadToken"))
        var generationModel = TVAVStallWatchdogGenerationModel(
            activeToken: 10,
            currentItemGeneration: 41,
            observedItemGeneration: 41)
        // Normal accepted source/episode replacement keeps the outer view alive but advances both ownership
        // values. The first frame for the NEW active token must make the subsequent proven freeze recoverable.
        generationModel.activeToken = 11
        generationModel.currentItemGeneration = 42
        generationModel.firstFrame(loadToken: 11)
        check("tvOS normal AV source or episode change re-arms a later proven surface-stall recovery",
              generationModel.canRecoverProvenSurfaceStall)
        generationModel.activeToken = 12
        generationModel.currentItemGeneration = 43
        generationModel.firstFrame(loadToken: 11)
        check("tvOS stale retired-item first frame cannot rearm the newer AV watchdog generation",
              !generationModel.canRecoverProvenSurfaceStall)
        let tvReplacementDeadline = section(
            tvPlayer,
            from: "private func armAVPostReplacementFirstFrameDeadline",
            to: "/// Arm the bounded terminal (EOF) fallback"
        )
        check("tvOS proven AV replacement arms and accepted replacement first frame cancels an exact-owner deadline",
              tvStall.contains("armAVPostReplacementFirstFrameDeadline(")
                && tvFirstFrame.contains("cancelAVPostReplacementFirstFrameDeadlineIfOwned(by: event.loadToken)")
                && tvReplacementDeadline.contains("PlayerLoadProvenanceState.accepts(")
                && tvReplacementDeadline.contains("avPlayer.currentItemGeneration == owner.itemGeneration")
                && tvReplacementDeadline.contains("hopToNextSource(reason: \"AVPlayer replacement produced no frame\")"))
        let tvPause = section(tvPlayer, from: "case MPVProperty.pause:", to: "case MPVProperty.timePos:")
        check("tvOS replacement first-frame deadline suspends on pause and re-arms only on the exact resumed AV item",
              tvPause.contains("suspendAVPostReplacementFirstFrameDeadlineIfOwned(by: loadToken)")
                && tvPause.contains("resumeAVPostReplacementFirstFrameDeadlineIfOwned(by: loadToken)")
                && tvReplacementDeadline.contains("private func suspendAVPostReplacementFirstFrameDeadlineIfOwned")
                && tvReplacementDeadline.contains("private func resumeAVPostReplacementFirstFrameDeadlineIfOwned")
                && tvReplacementDeadline.contains("avPlayer.currentItemGeneration == owner.itemGeneration"))
        var replacementDeadline = TVAVPostReplacementFirstFrameDeadlineModel(
            owner: nil,
            activeToken: 11,
            currentItemGeneration: 42
        )
        replacementDeadline.arm(owner: .init(loadToken: 11, itemGeneration: 42))
        check("tvOS replacement with no first frame reaches the bounded terminal/source-hop path",
              replacementDeadline.expiryCanTakeTerminalPath())
        replacementDeadline.pause()
        check("tvOS pause before replacement deadline expiry cannot hop sources",
              !replacementDeadline.expiryCanTakeTerminalPath())
        replacementDeadline.resume(loadToken: 11)
        check("tvOS resume without a replacement first frame restores the bounded terminal/source-hop path",
              replacementDeadline.expiryCanTakeTerminalPath())
        replacementDeadline.pause()
        replacementDeadline.activeToken = 12
        replacementDeadline.currentItemGeneration = 43
        replacementDeadline.resume(loadToken: 11)
        check("tvOS stale replacement deadline after resume cannot terminal a newer item",
              !replacementDeadline.expiryCanTakeTerminalPath())
        let tvTrickplay = section(tvPlayer, from: "private func currentLocalTrickplayCaptureDecision", to: "/// The one place a trickplay frame")
        check("tvOS trickplay declares AVPlayer video-output versus libmpv inline backend",
              tvTrickplay.contains("player is AVPlayerEngineController")
                && tvTrickplay.contains(".avPlayerVideoOutput")
                && tvTrickplay.contains(".libmpvInlineDrawable"))

        let movieHeroActions = section(iosDetail,
            from: "private func watchNow(scrollToSources: @escaping () -> Void) -> AnyView",
            to: "/// Two-level Quality picker")
        let movieAudioMenu = section(iosDetail, from: "@ViewBuilder private var movieAudioLanguageMenu", to: "private var launchPlayerLabel")
        let sourceControlBar = section(iosDetail, from: "@ViewBuilder private var controlBar", to: "/// The visible quality dropdown")
        let inPlayerSources = section(player, from: "private func sourceRows()", to: "private func sourceLabel")
        check("movie hero exposes session Audio between Quality and Player before Sources",
              ordered([
                "return AnyView(",
                "qualityMenu(groups)",
                "movieAudioLanguageMenu",
                "launchPlayerMenu",
                "Button { scrollToSources() }"
              ], in: movieHeroActions))
        check("movie hero audio writes only the source-list session filter",
              movieAudioMenu.contains("sourceList.sessionAudioLanguages")
                && movieAudioMenu.contains("TrackPreferences.commonLanguages")
                && hasOnlySessionAudioMenuWrites(movieAudioMenu))
        check("movie hero Audio exposes stable control name and dynamic session value",
              movieAudioMenu.contains(".accessibilityLabel(\"Audio\")")
                && movieAudioMenu.contains(".accessibilityValue(selectedLabel ?? \"Auto\")"))
        let preferenceMutation = movieAudioMenu.replacingOccurrences(
            of: "sourceList.sessionAudioLanguages = [lang.id]",
            with: "sourceList.sessionAudioLanguages = [lang.id]; TrackPreferences.$audioLanguages.withValue([lang.id])"
        )
        let defaultsMutation = movieAudioMenu.replacingOccurrences(
            of: "sourceList.sessionAudioLanguages = nil",
            with: "sourceList.sessionAudioLanguages = nil; UserDefaults.standard.set([lang.id], forKey: \"audio\")"
        )
        let saveMutation = movieAudioMenu.replacingOccurrences(
            of: "sourceList.sessionAudioLanguages = [lang.id]",
            with: "sourceList.sessionAudioLanguages = [lang.id]; profile.save(audioLanguages: [lang.id])"
        )
        check("movie hero audio persistence guard rejects preference, defaults, and save mutations",
              !hasOnlySessionAudioMenuWrites(preferenceMutation)
                && !hasOnlySessionAudioMenuWrites(defaultsMutation)
                && !hasOnlySessionAudioMenuWrites(saveMutation))
        check("movie source list stays free of duplicate primary controls",
              iosDetail.contains("showsPrimaryControls: false"))
        check("episode/live source control bars and in-player source audio remain available",
              iosDetail.contains("private var liveSourceSection")
                && iosDetail.components(separatedBy: "sessionAudioLanguages: sourceList.sessionAudioLanguages").count >= 3
                && sourceControlBar.contains("audioLanguageMenu")
                && inPlayerSources.contains("Row(id: \"sources.audio\", label: \"Audio\", detail: \"›\""))

        check("long episode lists publish a stable top anchor",
              iosDetail.contains("private static let episodesTopAnchor")
                && iosDetail.contains(".id(Self.episodesTopAnchor)")
                && iosDetail.contains("EpisodeTopOffsetPreferenceKey"))
        check("floating Scroll to Top is conditional and accessible",
              iosDetail.contains("hasLongEpisodeList && showEpisodeScrollToTop")
                && iosDetail.contains("proxy.scrollTo(Self.episodesTopAnchor, anchor: .top)")
                && iosDetail.contains(".accessibilityLabel(\"Scroll to top\")")
                && iosDetail.contains("episodeScrollThreshold"))

        if failures > 0 {
            print("\n\(failures) contract check(s) failed")
            exit(1)
        }
        print("\nAll Apple source/player/scroll contract checks passed")
    }

    private static func resetFlags() {
        UserDefaults.standard.removeObject(forKey: PlayerEngineRouter.plainRemuxKey)
        UserDefaults.standard.removeObject(forKey: PlayerEngineRouter.dvRemuxKey)
        UserDefaults.standard.removeObject(forKey: PlayerEngineRouter.overrideKey)
        UserDefaults.standard.removeObject(forKey: PlayerEngineRouter.avPlayerDefaultKey)
        RemoteConfig.snapshot = ResolvedConfig()
    }
}
