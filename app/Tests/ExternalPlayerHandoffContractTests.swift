// Focused source contract for the Apple external-player handoff.
//
// Run without an Xcode build (scripts/test-infuse-return.sh runs this):
//   swiftc -parse-as-library -warnings-as-errors \
//     app/SourcesShared/InfuseReturn.swift app/SourcesShared/InfuseDeepLink.swift app/Sources/ExternalPlayer.swift \
//     app/Tests/ExternalPlayerHandoffContractTests.swift \
//     -o /tmp/external-player-handoff-contract-tests && \
//   /tmp/external-player-handoff-contract-tests

import Foundation

// The production app supplies this model from SourcesShared/StremioAccount.swift. Keep this narrow
// standalone harness dependency-free while exercising the production filename helper against its real API.
struct PlaybackMeta: Hashable {
    let libraryId: String
    let videoId: String
    let type: String
    let name: String
    let poster: String?
    let season: Int?
    let episode: Int?
}

// The production routing gate reads the selected streaming server and the shared hand-off policy; this harness
// only checks the links, so both stand in with the narrowest shape ExternalPlayer.swift calls.
enum StremioServer {
    static let isCustom = false
    static let base = "http://127.0.0.1:11470"
}

enum SourcePlayerChoicePolicy {
    static func canHandOffExternally(url: URL?, isTorrent: Bool, isUsenet: Bool, requestHeaders: [String: String]?,
                                     selectedServerURL: URL? = nil) -> Bool {
        !isTorrent && !isUsenet && url != nil
    }
}

// Production InfuseReturnCoordinator registers the handoff with CoreBridge/ProfileStore; this harness
// only needs the link it returns.
@MainActor
enum InfuseReturnCoordinator {
    static func captureViewer() -> @MainActor @Sendable () -> Bool { { true } }
    static func launchURL(stream: URL, meta: PlaybackMeta?, startSeconds: Double?, durationSeconds: Double?,
                          subtitle: ExternalSubtitle? = nil) async -> InfuseLaunch? {
        InfuseDeepLink.playURL(stream: stream, metadata: meta, startSeconds: startSeconds, subtitle: subtitle)
            .map { InfuseLaunch(url: $0, registration: nil) }
    }
    static func abandon(_ launch: InfuseLaunch) {}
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

private func source(at path: String, root: URL) -> String {
    let url = root.appendingPathComponent(path)
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

private func section(in source: String, from start: String, to end: String) -> String {
    guard let lower = source.range(of: start),
          let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else {
        return ""
    }
    return String(source[lower.lowerBound..<upper.lowerBound])
}

private func ordered(_ needles: [String], in source: String) -> Bool {
    var lower = source.startIndex
    for needle in needles {
        guard let range = source.range(of: needle, range: lower..<source.endIndex) else {
            return false
        }
        lower = range.upperBound
    }
    return true
}

private func tvDefaultRouteKeepsTrailersNative(_ source: String) -> Bool {
    let route = section(
        in: source,
        from: "private func maybeRouteToDefaultExternalPlayer()",
        to: "/// A concise one-line label for a source"
    )
    return ordered([
        "let player = ExternalPlayers.defaultPlayer(),",
        "!isTrailer,",
        "!isTorrentPlayback",
        "ExternalPlayers.open(u, in: player, metadata: curMeta, startSeconds: resumeSeconds,"
    ], in: route)
}

@MainActor
private final class DelayedExternalLaunch {
    private var completion: ((Bool) -> Void)?

    func open(completion: @escaping (Bool) -> Void) {
        self.completion = completion
    }

    func finish(_ launched: Bool) {
        completion?(launched)
    }
}

@MainActor
private final class PlaybackState {
    var url: URL
    var sessionID: String
    var episodeGeneration: Int
    var loadToken: UUID?

    init(url: URL, sessionID: String, episodeGeneration: Int, loadToken: UUID?) {
        self.url = url
        self.sessionID = sessionID
        self.episodeGeneration = episodeGeneration
        self.loadToken = loadToken
    }
}

@main
private enum ExternalPlayerHandoffContractTests {
    @MainActor
    static func main() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let externalPlayer = source(at: "app/Sources/ExternalPlayer.swift", root: root)
        let playerScreen = source(at: "app/Sources/PlayerScreen.swift", root: root)
        let tvPlayerView = source(at: "app/SourcesTV/TVPlayerView.swift", root: root)
        let tvExternalPlayers = source(at: "app/SourcesTV/ExternalPlayers.swift", root: root)
        let tvDetail = source(at: "app/SourcesTV/DetailView.swift", root: root)
        let iosDetail = source(at: "app/SourcesiOS/iOSDetailView.swift", root: root)
        check("production sources are readable",
              !externalPlayer.isEmpty && !playerScreen.isEmpty && !tvPlayerView.isEmpty
                  && !tvExternalPlayers.isEmpty && !tvDetail.isEmpty && !iosDetail.isEmpty)

        check("iOS open uses the platform completion handler",
              externalPlayer.contains("UIApplication.shared.open(link, options: [:])")
                  && externalPlayer.contains("finish(launched)"))
        check("macOS open uses the platform completion handler",
              externalPlayer.contains("NSWorkspace.shared.open(link, configuration: NSWorkspace.OpenConfiguration())")
                  && externalPlayer.contains("finish(error == nil)"))
        check("launch rejection is reported as failure",
              externalPlayer.contains("finish(false)"))
        check("macOS completion reports NSError failure",
              externalPlayer.contains("finish(error == nil)"))
        check("legacy synchronous iOS open is absent",
              !externalPlayer.contains("UIApplication.shared.open(link)"))
        check("legacy synchronous macOS open is absent",
              !externalPlayer.contains("NSWorkspace.shared.open(link)"))

        let defaultRoute = section(
            in: playerScreen,
            from: "// Auto-route to the user's chosen default external player",
            to: "curURL = url; curHeaders = headers; curIsTorrent = recordIsTorrent"
        )
        check("default route receives an async completion",
              defaultRoute.contains("ExternalPlayer.routeToDefaultIfSet")
                  && defaultRoute.contains("launched in"))
        check("default route fences the exact handoff target",
              defaultRoute.contains("ExternalPlayer.HandoffIdentity")
                  && defaultRoute.contains("loadToken: externalHandoffLoadToken")
                  && defaultRoute.contains("episodeGeneration: episodeSwitchGeneration"))
        check("default route checks the fence before acting",
              defaultRoute.contains("externalHandoff.matches(")
                  && defaultRoute.contains("url: curURL ?? url")
                  && defaultRoute.contains("loadToken: coordinator.player?.activeLoadToken"))
        check("default route closes only after confirmed launch",
              ordered(["if launched", "onClose()"], in: defaultRoute))
        check("default route keeps local playback on failed launch",
              defaultRoute.contains("showEngineNotice(ExternalPlayer.launchFailure)"))

        check("tvOS default route keeps trailers in the built-in player",
              tvDefaultRouteKeepsTrailersNative(tvPlayerView))
        let trailerFenceRemoved = tvPlayerView.replacingOccurrences(of: "!isTrailer,", with: "")
        check("tvOS default route rejects a missing trailer fence",
              !tvDefaultRouteKeepsTrailersNative(trailerFenceRemoved))

        let explicitChooser = section(
            in: playerScreen,
            from: ".confirmationDialog(\"Play in another app\"",
            to: ".alert(\"Stream unavailable\""
        )
        check("explicit chooser still probes before handoff",
              ordered(["probeAlive", "ExternalPlayer.open"], in: explicitChooser))
        check("local restrictions, unreachable URLs and rejected launches have separate guidance",
              ordered(["SourcePlayerChoicePolicy.canHandOffExternally(", "showEngineNotice(ExternalPlayer.localOnly)",
                       "guard probeSucceeded else { externalLinkDead = true", "else if !launched",
                       "showEngineNotice(ExternalPlayer.launchFailure)"], in: explicitChooser) &&
              explicitChooser.components(separatedBy: "externalLinkDead = true").count == 2 &&
              ExternalPlayer.localOnly != ExternalPlayer.launchFailure)
        check("explicit chooser still pauses only after a confirmed handoff",
              ordered(["if launched, !isPaused", "viewerPause()", "else if !launched"],
                      in: explicitChooser))
        let viewerPause = section(in: playerScreen, from: "private func viewerPause() {",
                                  to: "private func viewerPlay() {")
        check("confirmed handoff pause records intent and pauses the mounted engine",
              viewerPause.contains("recoveryPauseIntent = true")
                  && viewerPause.contains("playbackDeadlineClock.setPaused(true")
                  && viewerPause.contains("coordinator.player?.pause()"))
        check("explicit chooser captures a non-nil production handoff identity",
              explicitChooser.contains("ExternalPlayer.HandoffIdentity")
                  && explicitChooser.contains("guard let externalHandoffLoadToken"))
        check("explicit chooser revalidates before and after probing",
              ordered(["let current:", "sourceGeneration == sourceSwitchGeneration",
                       "viewer.stillOwnsCurrentContext(core: core)", "externalHandoff.matches(",
                       "url: curURL ?? url", "sessionID: playbackSessionID", "episodeGeneration: episodeSwitchGeneration",
                       "loadToken: coordinator.player?.activeLoadToken", "guard current()", "await ExternalPlayer.probeAlive",
                       "guard current()", "ExternalPlayer.open", "isCurrent: current"], in: explicitChooser))
        check("explicit completion revalidates before pausing or alerting",
              ordered(["ExternalPlayer.open", "launched in", "guard current()", "if launched"], in: explicitChooser))
        check("Infuse binds the viewer before scheduling and checks it at dispatch and completion",
              ordered(["let viewer = InfuseReturnCoordinator.captureViewer()", "Task { @MainActor in",
                       "guard viewer(), isCurrent()", "await InfuseReturnCoordinator.launchURL(",
                       "if viewer(), isCurrent() { completion(false) }", "guard viewer(), isCurrent()",
                       "InfuseReturnCoordinator.abandon(prepared)", "launch(prepared.url)",
                       "if !launched { InfuseReturnCoordinator.abandon(prepared) }",
                       "guard viewer(), isCurrent()", "completion(launched)"], in: externalPlayer))

        check("iOS and macOS player handoffs forward the current media identity",
              playerScreen.contains("routeToDefaultIfSet(url, isTorrent: recordIsTorrent, metadata: curMeta, startSeconds: resumeSeconds,")
                  && playerScreen.contains("ExternalPlayer.open(target, stream: externalHandoff.url, metadata: curMeta, startSeconds: currentTime,"))
        check("tvOS player handoffs forward the current media identity",
              tvPlayerView.components(separatedBy: "ExternalPlayers.open(").count == 3
                  && tvPlayerView.contains("ExternalPlayers.open(url, in: player, metadata: curMeta, startSeconds: currentTime,")
                  && tvPlayerView.contains("ExternalPlayers.open(u, in: player, metadata: curMeta, startSeconds: resumeSeconds,"))
        check("detail handoffs forward movie, episode, and live identities",
              tvDetail.contains("ExternalPlayers.open(url, in: player, metadata: meta, durationSeconds: traktDurationSeconds)")
                  && iosDetail.contains("playbackMeta: moviePlaybackMeta")
                  && iosDetail.contains("playbackMeta: livePlaybackMeta")
                  && iosDetail.contains("metadata: playbackMeta"))
        check("both Apple target catalogs use the shared Infuse metadata link",
              externalPlayer.contains("InfuseDeepLink.playURL(stream: stream, metadata: metadata)")
                  && tvExternalPlayers.contains("InfuseDeepLink.playURL(stream: stream, metadata: metadata)"))
        check("Infuse launches on every Apple platform register the return callback",
              externalPlayer.contains("await InfuseReturnCoordinator.launchURL(")
                  && tvExternalPlayers.contains("await InfuseReturnCoordinator.launchURL("))

        check("both in-player menus explain the caption limitation before opening Infuse",
              playerScreen.contains("InfuseDeepLink.captionNotice(")
                  && tvPlayerView.contains("InfuseDeepLink.captionNotice("))
        let tvChooser = section(in: tvPlayerView, from: "let players = ExternalPlayers.menu()", to: "// Decoder toggle")
        let picker = source(at: "app/SourcesShared/InfuseCaptionPicker.swift", root: root)
        for (name, chooser, view) in [("iOS", explicitChooser, playerScreen), ("TV", tvChooser, tvPlayerView)] {
            check("\(name) ordinary launches send no subtitles and only one explicit Infuse action can opt in",
                  chooser.contains("open(nil)") && chooser.components(separatedBy: "open(caption)").count == 2
                    && ordered(["selectedInfuseCaption?.id == caption?.id", "caption?.release(consent: true, current:",
                                "guard caption == nil || released != nil", "subtitle: released, isCurrent:",
                                "open(nil)", "== \"infuse\"", "if let caption = selectedInfuseCaption",
                                "Send video and selected public subtitles to Infuse", "open(caption)"], in: chooser)
                    && chooser.components(separatedBy: "subtitle:").count == 2
                    && !chooser.contains("ExternalSubtitle("))
            let active = section(in: view, from: "private var infuseCaptionScope:", to: "private func permitsSubtitlePublication(")
            check("\(name) checks the current source, owner, load and exact mounted selection",
                  ordered(["downloadedPlayback == nil", "curDebridRef == nil",
                           "curSourceStream?.mediaServerPlaybackURL == nil", "curHeaders?.isEmpty",
                           "assetSanityAttempt.isAccepted(owner: load)", "playbackMutationTarget.stillOwnsCurrentContext",
                           "!ProfileStore.shared.needsPicker", "pickerPresentation().pinChallenge == nil",
                           "binding.profileID == profile.id", "ReceiverURLPolicy.permits(stream)", "source: sourceSwitchGeneration",
                           "episode: episodeSwitchGeneration", "caption.scope == infuseCaptionScope",
                           "caption.presentation == subtitlePresentationEpoch", "caption.selected(in: player)"], in: active)
                    && active.contains("InfuseCaptionPicker.request(")
                    && !active.contains("addonSubs.") && !active.contains("pooledSubs."))
            let reselect = section(in: view, from: "private func selectPrimarySubtitleTrack(", to: "private func selectPrimaryPooledSubtitle(")
            check("\(name) reselected public files stay local and never seed series or community timing",
                  ordered(["infusePreviewTracks.file(id, on: player)", "kind: .file", "eligible: false",
                           "player.setSubtitleTrack(id)", "return", "rememberSeriesSubtitle("], in: reselect)
                    && view.contains("guard !infusePreviewTracks.selected(in: coordinator.player) else { return }")
                    && view.contains("if infusePreviewTracks.selected(in: coordinator.player) { return .off }")
                    && active.contains("infusePreviewTracks.remember(selected, on: player)"))
            check("\(name) public selection is user-entered and has a real sheet",
                  chooser.contains("previewInfuseCaption()")
                    && view.contains(".sheet(item: $infuseCaptionRequest) { InfuseCaptionPicker(request: $0).vortxDialogSurface() }"))
        }
        check("the load index remembers older local tracks and checks reusable engine identities",
              ordered(["struct InfusePreviewTracks", "files[choice.track]", "let file = files[track]",
                       "lifetime.token == player.activeLoadToken", "av.externalLocalSubtitleID == file.marker",
                       "engine.isDownloadSubtitle(track: track, file: file.marker)"], in: picker))
        check("Cast separates preview identities from native tracks and retires pending sends",
              playerScreen.contains("!infusePreviewTracks.selected(in: player)")
                && !playerScreen.contains("infuseCaption?.scope.load != player.activeLoadToken")
                && playerScreen.contains("guard !googleCast.state.connecting, !googleCast.state.owned")
                && playerScreen.contains("externalRouteGeneration = route\n        googleCast.cast(")
                && playerScreen.contains("caption.scope == publicCaptionScope")
                && playerScreen.contains("caption.matchesSelection(in: player)")
                && explicitChooser.contains("externalRouteGeneration == route")
                && tvChooser.contains("externalRouteGeneration == route"))
        check("default and detail launches cannot acquire the selected public file",
              !defaultRoute.contains("selectedInfuseCaption") && !iosDetail.contains("selectedInfuseCaption")
                && !tvDetail.contains("selectedInfuseCaption"))
        check("public preview mounts bounded anonymous bytes as a viewer file without logging or saving addresses",
              ordered(["PublicCaptionProof.address(address)", "InfuseSelectedCaption.read(url)",
                       "ViewerSubtitleFile.load(data", "request.select(proof, file)"], in: picker)
                && picker.contains("PinnedHTTPClient.execute(.init(url: url), limits: limits)")
                && picker.contains("timing.didMount(subtitleKey: file.subtitleKey, kind: .file")
                && !picker.contains("DiagnosticsLog") && !picker.contains("UserDefaults") && !picker.contains("URLSession"))
        check("only the very same selected track can release a fresh byte-matched address",
              ordered(["player.subtitleAlignmentRevision == revision", "player.secondarySubtitleID < 0",
                       "player.activeLoadToken == scope.load", "player.primarySubtitleID == track",
                       "av.externalLocalSubtitleID == marker", "engine.currentExternalSubtitle?.url == marker.absoluteString",
                       "guard consent, current()", "await Self.read(proof.url)", "current: current()"], in: picker))
        for adapter in [externalPlayer, tvExternalPlayers] {
            check("expired approvals abandon the registered return before platform dispatch",
                  ordered(["await InfuseReturnCoordinator.launchURL(", "guard viewer(), isCurrent()",
                           "guard subtitle?.isFresh(", "InfuseReturnCoordinator.abandon(prepared)",
                           "completion(false)", "prepared.url"], in: adapter))
        }
        check("TV keeps local playback until the current external launch succeeds",
              ordered(["ExternalPlayers.open(", "guard current()", "guard launched", "viewerPause()"], in: tvChooser)
                  && !tvChooser.contains("coordinator.player?.pause()"))
        check("TV checks the original viewer before registration, dispatch and completion",
              ordered(["let viewer = InfuseReturnCoordinator.captureViewer()", "Task { @MainActor in",
                       "guard viewer(), isCurrent()", "await InfuseReturnCoordinator.launchURL(",
                       "if viewer(), isCurrent() { completion(false) }", "guard viewer(), isCurrent()",
                       "InfuseReturnCoordinator.abandon(prepared)", "await UIApplication.shared.open(prepared.url)",
                       "if !launched { InfuseReturnCoordinator.abandon(prepared) }",
                       "guard viewer(), isCurrent()", "completion(launched)"], in: tvExternalPlayers))
        let coordinator = source(at: "app/SourcesShared/InfuseReturnCoordinator.swift", root: root)
        let viewerGuard = section(in: coordinator, from: "static func captureViewer()", to: "static func launchURL(")
        check("the pre-task fence binds the account epoch and optional profile even without metadata",
              ordered(["CredentialScopeRegistry.shared.ownerMark()", "ProfileStore.shared.activeID",
                       "LegacyWatchOwnership.captureApplicationEpoch()", "return {", "isSameOwner(owner)",
                       "ProfileStore.shared.activeID == profile", "LegacyWatchOwnership.applicationEpochIsCurrent(epoch)"],
                      in: viewerGuard))
        check("resume cannot hand media to a replacement viewer, even after a profile round trip",
              ordered(["let owner = CredentialScopeRegistry.shared.ownerMark()", "LegacyWatchOwnership.captureApplicationEpoch()",
                       "await CoreBridge.shared.nativeResumeSeconds", "guard CredentialScopeRegistry.shared.isSameOwner(owner)",
                       "ProfileStore.shared.activeID == profile", "LegacyWatchOwnership.applicationEpochIsCurrent(epoch)",
                       "else { return nil }", "let success = InfuseReturnPolicy.callbackURL", "save(InfuseReturnPolicy.pruned("],
                      in: coordinator))
        check("only an exact pending registration is removed on launch failure",
              ordered(["static func abandon(", "InfuseReturnPolicy.removingFailed(", "save(remaining)"], in: coordinator))

        let manager = source(at: "app/SourcesiOS/GoogleCastManager.swift", root: root)
        let controls = source(at: "app/SourcesiOS/GoogleCastControls.swift", root: root)
        let media = section(in: manager, from: "private func loadExplicitItem(", to: "func togglePause()")
        let commands = section(in: manager, from: "func useSelectedCaption(", to: "private func clearCaptionRequest")
        let receiver = section(in: manager, from: "private func observeStatus(", to: "private func finish(resumeLocal:")
        let prompt = String(controls.split(separator: "private func prompt(").last ?? "")
        check("Cast approval keeps the accessible player shield, glass targets and localized choices",
              controls.contains("VortXModalShield()") && prompt.contains(".vortxGlass(in:") &&
              prompt.contains(".vortxGlassControl(in:") && prompt.contains(".buttonStyle(.plain)") &&
              prompt.contains("LocalizedStringKey") && !prompt.contains(".buttonStyle(.bordered)"))
        check("Cast sends just one explicitly approved fresh public WebVTT and supports video only",
              controls.contains("manager.confirmLoad(approval, sharing: true)") &&
              controls.contains("manager.confirmLoad(approval, sharing: false)") &&
              ordered(["guard sharing else { loadExplicitItem(approval, subtitle: nil)", "preview.release(consent: true",
                       "self.permitsLoad(approval, sharing: true)", "forCast: true", "self.state.approval == approval",
                       "self.loadExplicitItem(approval, subtitle: subtitle)"], in: manager) &&
              ordered(["permitsLoad(approval", "if let subtitle", "subtitle.url == preview.proof.url", "subtitle.isFresh(",
                       "GCKMediaTrack(", "contentType: \"text/vtt\"", "media.mediaTracks = [track]",
                       "options.activeTrackIDs =", "options.autoplay = !transport.paused",
                       "guard permitsLoad(approval", "client.loadMedia("], in: media) &&
              manager.components(separatedBy: "client.loadMedia(").count == 2 &&
              manager.contains("track.contentIdentifier == sharedAddress"))
        check("choosing a matching native track still requires an explicit action",
              controls.contains("manager.useSelectedCaption(") &&
              manager.components(separatedBy: "setActiveTrackIDs(").count == 2 &&
              ordered(["owner == item.owner", "currentCommandClient()", "let current = item.currentCaption()",
                       "GoogleCastCaptionPolicy.permits(", "current: current", "client.setActiveTrackIDs("], in: commands))
        check("Cast checks the current media and receiver before pausing or reporting progress",
              ordered(["item.isCurrent()", "session === GCKCastContext.sharedInstance()", "session.remoteMediaClient === client",
                       "item.owner.uuidString", "GoogleCastStartPolicy.canTransfer(", "item.takeOver()", "item.progress("], in: receiver))
        check("private subtitle sources and secondary tracks cannot become Cast candidates",
              ordered(["selectedAetherExternalSubtitle == nil", "player.alignedExternalSubtitle == nil",
                       "player.secondarySubtitleID < 0", "addedSubURLs.isEmpty", "addedPooledIDs.isEmpty",
                       "player.subtitleAlignmentRevision", "return .primary("], in: playerScreen))
        check("published Cast caption status and late session errors check the current owner",
              receiver.contains("captionAction(item, status: status, current: item.currentCaption())") &&
              ordered(["didEnd session:", "session === boundSession", "guard item?.isCurrent() == true",
                       "finish(resumeLocal: true"], in: manager))
        check("a caption request failure leaves video playback alone",
              manager.contains("if captionRequest === request { clearCaptionRequest(failed: true); return }"))

        infuseMetadataChecks()

        hostileDelayedCompletionChecks()

        if failures > 0 {
            print("\n\(failures) contract check(s) failed")
            exit(1)
        }
        print("\nAll external-player handoff contract checks passed")
    }

    @MainActor
    private static func hostileDelayedCompletionChecks() {
        let oldURL = URL(string: "https://cdn.example.test/old.mkv")!
        let replacementURL = URL(string: "https://cdn.example.test/replacement.mkv")!
        let oldToken = UUID()
        let replacementToken = UUID()
        let state = PlaybackState(
            url: oldURL, sessionID: "session-old", episodeGeneration: 3, loadToken: oldToken
        )
        let identity = ExternalPlayer.HandoffIdentity(
            url: oldURL, sessionID: "session-old", episodeGeneration: 3, loadToken: oldToken
        )
        let delayed = DelayedExternalLaunch()
        var pauseCount = 0
        var errorCount = 0
        delayed.open { launched in
            guard identity.matches(
                url: state.url,
                sessionID: state.sessionID,
                episodeGeneration: state.episodeGeneration,
                loadToken: state.loadToken
            ) else { return }
            if launched { pauseCount += 1 } else { errorCount += 1 }
        }

        state.url = replacementURL
        state.sessionID = "session-replacement"
        state.episodeGeneration = 4
        state.loadToken = replacementToken
        delayed.finish(true)
        check("hostile delayed success cannot pause replacement playback",
              pauseCount == 0 && errorCount == 0)
        delayed.finish(false)
        check("hostile delayed failure cannot alert replacement playback",
              pauseCount == 0 && errorCount == 0)

        state.url = oldURL
        state.sessionID = "session-old"
        state.episodeGeneration = 3
        state.loadToken = oldToken
        delayed.finish(true)
        check("matching delayed success preserves chooser pause semantics", pauseCount == 1)
        delayed.finish(false)
        check("matching delayed failure preserves chooser fallback semantics", errorCount == 1)
    }

    @MainActor
    private static func infuseMetadataChecks() {
        let stream = URL(string: "https://cdn.example.test/media/The%20Last%20of%20Us.mkv?token=a%26b")!
        let meta = PlaybackMeta(
            libraryId: "tt3581920", videoId: "tt3581920:1:2", type: "series",
            name: "The Last of Us", poster: nil, season: 1, episode: 2
        )
        guard let infuse = ExternalPlayer.all.first(where: { $0.id == "infuse" }),
              let link = infuse.deepLink(for: stream, metadata: meta),
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        else {
            check("Infuse target builds a documented play link", false)
            return
        }
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        check("Infuse link keeps the exact resolved stream URL", query["url"] == stream.absoluteString)
        check("Infuse link carries episode and IMDb filename metadata",
              query["filename"] == "The Last of Us S01E02 {imdb-tt3581920}.mkv")

        let unsafe = PlaybackMeta(
            libraryId: "tmdb:42", videoId: "42", type: "movie",
            name: "A/B:C*D?E\"F<G>H|I", poster: nil, season: nil, episode: nil
        )
        let extensionless = URL(string: "https://cdn.example.test/stream?id=42")!
        check("Infuse filename removes illegal filename characters and falls back safely",
              InfuseDeepLink.filename(for: extensionless, metadata: unsafe)
                  == "A B C D E F G H I {tmdb-42}.mkv")

        let typedTMDB = PlaybackMeta(
            libraryId: "tmdb:tv:94997", videoId: "94997:1:1", type: "series",
            name: "House of the Dragon", poster: nil, season: 1, episode: 1
        )
        check("Infuse filename normalizes typed TMDB ids for exact metadata matching",
              InfuseDeepLink.filename(for: extensionless, metadata: typedTMDB)
                  == "House of the Dragon S01E01 {tmdb-94997}.mkv")

        guard let vlc = ExternalPlayer.all.first(where: { $0.id == "vlc" }) else {
            check("VLC target exists", false)
            return
        }
        let legacyEncoded = stream.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        let expectedVLC = legacyEncoded.flatMap { URL(string: "vlc-x-callback://x-callback-url/stream?url=\($0)") }
        check("non-Infuse player links stay byte-compatible with metadata present",
              vlc.deepLink(for: stream, metadata: meta) == expectedVLC
                  && vlc.deepLink(for: stream) == expectedVLC)
    }
}
