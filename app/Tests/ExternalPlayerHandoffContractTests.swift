// Focused source contract for the Apple external-player handoff.
//
// Run without an Xcode build (scripts/test-infuse-return.sh runs this):
//   swiftc -parse-as-library -warnings-as-errors \
//     app/SourcesShared/InfuseReturn.swift app/SourcesShared/InfuseDeepLink.swift app/Sources/ExternalPlayer.swift \
//     app/SourcesShared/ReceiverURLPolicy.swift app/SourcesShared/SourcePlayerChoicePolicy.swift \
//     app/SourcesShared/SourceIndexContract.swift app/SourcesShared/VidHubHandoff.swift \
//     app/SourcesTV/ExternalPlayers.swift app/Tests/ExternalPlayerHandoffContractTests.swift \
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

// Only the caller can supply a direct source, a mounted viewer and a successful
// anonymous preflight. No accounts, media servers, DNS or URL handlers are used.
struct CoreStream: Sendable {
    let url: String
    var direct = true
}
enum WatchPartyCatalog {
    static func directMedia(_ source: CoreStream, episode: Bool) -> URL? {
        source.direct ? URL(string: source.url) : nil
    }
}
@MainActor enum ProfileStore {
    struct Profile { var isKids = false }
    struct Picker { var pinChallenge: Profile? }
    struct Store {
        var active: Profile? = Profile()
        var needsPicker = false
        var picker = Picker()
        func pickerPresentation() -> Picker { picker }
    }
    static var shared = Store()
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}
@MainActor enum CoreBridge {
    struct Target { static func capture(core: Store) -> Self { .init() } }
    struct Store {
        func nativeResumeSeconds(for meta: PlaybackMeta, target: Target) async -> Double { 52 }
    }
    static let shared = Store()
}
@MainActor enum PinnedHTTPClient {
    struct Limits {
        var timeout: TimeInterval = 20
        var retryAfterSend = true
    }
    struct Request { let url: URL; let method: String }
    struct Response {
        var statusCode = 200
        var headers = ["content-type": "video/mp4"]
    }
    static var reply = Response()
    static var duringRequest: (() -> Void)?
    static var requests: [Request] = []
    static func execute(_ request: Request, limits: Limits) async throws -> Response {
        requests.append(request)
        await Task.yield()
        duringRequest?()
        return reply
    }
}

// No custom streaming server is selected in these fixtures.
enum StremioServer {
    static let isCustom = false
    static let base = "http://127.0.0.1:11470"
}

// The macOS runner has no UIKit. Capture the real TV adapter's dispatch without launching an app.
@MainActor
final class UIApplication {
    static let shared = UIApplication()
    var installed: Set<String> = []
    var rejectsOpen = false
    var opened: [URL] = []
    func canOpenURL(_ url: URL) -> Bool { installed.contains(url.scheme ?? "") }
    func open(_ url: URL, options: [String: Any], completionHandler: (Bool) -> Void) {
        opened.append(url)
        completionHandler(!rejectsOpen && canOpenURL(url))
    }
    func open(_ url: URL) async -> Bool { opened.append(url); return canOpenURL(url) }
}

// Production InfuseReturnCoordinator registers the handoff with CoreBridge/ProfileStore; this harness
// only needs the link it returns.
@MainActor
enum InfuseReturnCoordinator {
    static var duringPreparation: (@MainActor () -> Void)?
    static var abandoned = 0
    static func captureViewer() -> @MainActor @Sendable () -> Bool { { true } }
    static func launchURL(stream: URL, meta: PlaybackMeta?, startSeconds: Double?, durationSeconds: Double?,
                          subtitle: ExternalSubtitle? = nil) async -> InfuseLaunch? {
        if let duringPreparation {
            await Task.yield()
            duringPreparation()
        }
        return InfuseDeepLink.playURL(stream: stream, metadata: meta, startSeconds: startSeconds, subtitle: subtitle)
            .map { InfuseLaunch(url: $0, registration: nil) }
    }
    static func abandon(_ launch: InfuseLaunch) { abandoned += 1 }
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
    static func main() async {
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
        check("a one-off engine selection overrides every iOS or Mac external default",
              ordered(["initialEnginePreference == nil", "externalHandoffLoadToken",
                       "ExternalPlayer.routeToDefaultIfSet("], in: defaultRoute))
        check("tvOS automatic handoff waits for the initial position and matching load only once",
              ordered(["pendingDefaultRoute = externalRouteGeneration", "resumeSeconds = 0; maybeResume()",
                       "initialResumeLookup = (lookup, 0, route, nil)", "let resumeSeconds = await account.resumeOffset",
                       "initialResumeLookup?.id == lookup, awaitingAccountResume", "!loadFailed, !isCurrentLiveStream",
                       "session == playbackSessionID",
                       "curURL == initialResumeLookup?.route, curMeta == m", "viewer.stillOwnsCurrentContext",
                       "let step = initialResumeLookup?.step ?? 0", "let stopped = initialResumeLookup?.interruptedAt ?? 0",
                       "let requested = origin + step",
                       "let target = requested.isFinite ? max(0, requested) : 0", "self.resumeSeconds = target",
                       "maybeRouteToDefaultExternalPlayer()",
                       "maybeRouteToDefaultExternalPlayer()", "if pendingDefaultRoute != nil",
                       "guard let pendingDefaultRoute, let resumeSeconds", "self.pendingDefaultRoute = nil",
                       "pendingDefaultRoute == externalRouteGeneration", "sourceSwitchGeneration == 0",
                       "episodeSwitchGeneration == 0", "if player.isVidHub", "guard load != nil",
                       "self.pendingDefaultRoute = pendingDefaultRoute", "startSeconds: resumeSeconds,"], in: tvPlayerView))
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
              tvDetail.contains("ExternalPlayers.open(url, in: player, metadata: meta, durationSeconds: traktDurationSeconds,")
                  && iosDetail.contains("playbackMeta: moviePlaybackMeta")
                  && iosDetail.contains("playbackMeta: livePlaybackMeta")
                  && iosDetail.contains("metadata: playbackMeta"))
        check("both Apple target catalogs use the shared Infuse metadata link",
              externalPlayer.contains("InfuseDeepLink.playURL(stream: stream, metadata: metadata)")
                  && tvExternalPlayers.contains("InfuseDeepLink.playURL(stream: stream, metadata: metadata)"))
        check("Infuse launches on every Apple platform register the return callback",
              externalPlayer.contains("await InfuseReturnCoordinator.launchURL(")
                  && tvExternalPlayers.contains("await InfuseReturnCoordinator.launchURL("))

        check("both in-player menus explain the caption limitation before opening another player",
              playerScreen.contains("InfuseDeepLink.captionNotice(")
                  && tvPlayerView.contains("Local, embedded and provider subtitles stay private."))
        let tvChooser = section(in: tvPlayerView, from: "let players = ExternalPlayers.menu()", to: "// Decoder toggle")
        check("VidHub uses the selected direct row and never the ordinary cookie-bearing probe",
              ordered(["externalRouteGeneration == route", "target.isVidHub ? true : await ExternalPlayer.probeAlive",
                       "source: vidHubSource", "subtitle: released, isCurrent: current"], in: explicitChooser) &&
              ordered(["initialSourceStream", "externalHandoff.matches(", "ExternalPlayer.routeToDefaultIfSet(",
                       "source: directSource", "isCurrent: current"], in: defaultRoute) &&
              tvChooser.contains("source: vidHubSource") && tvChooser.contains("VidHubHandoff.canOffer("))
        check("both Apple source menus gate VidHub and send the exact chosen row",
              [iosDetail, tvDetail].allSatisfy {
                  ordered(["VidHubHandoff.canOffer(url, source: stream)", "source: stream, isCurrent: current"], in: $0)
              })
        check("the shared settings screens explain VidHub's one-way transfer",
              ["app/SourcesiOS/iOSSettingsView.swift", "app/SourcesTV/SettingsView.swift"].allSatisfy {
                  source(at: $0, root: root).contains("VidHubHandoff.explanation")
              })
        let picker = source(at: "app/SourcesShared/InfuseCaptionPicker.swift", root: root)
        for (name, chooser, view) in [("iOS", explicitChooser, playerScreen), ("TV", tvChooser, tvPlayerView)] {
            let subtitleAction = name == "TV"
                ? ["player.acceptsPublicSubtitles", "let caption = selectedInfuseCaption",
                   "Send video and selected public subtitles to \\(player.name)", "open(caption)"]
                : ["target.acceptsPublicSubtitles", "if let caption = selectedInfuseCaption",
                   "Send video and selected public subtitles to \\(target.name)", "open(caption)"]
            check("\(name) ordinary launches send no subtitles and only a separate send action can opt in",
                  chooser.contains("open(nil)") && chooser.components(separatedBy: "open(caption)").count == 2
                    && ordered(["selectedInfuseCaption?.id == caption?.id", "caption?.release(consent: true, current:",
                                "guard caption == nil || released != nil", "subtitle: released, isCurrent:",
                                "open(nil)"] + subtitleAction, in: chooser)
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
        let route = section(in: manager, from: "private func keepCastRoute(", to: "private func tick(")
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
                       "options.activeTrackIDs =", "options.autoplay = false",
                       "guard permitsLoad(approval", "client.loadMedia("], in: media) &&
              manager.components(separatedBy: "client.loadMedia(").count == 2 &&
              manager.contains("track.contentIdentifier == sharedAddress"))
        check("choosing a matching native track still requires an explicit action",
              controls.contains("manager.useSelectedCaption(") &&
              manager.components(separatedBy: "setActiveTrackIDs(").count == 2 &&
              ordered(["owner == item.owner", "currentCommandClient()", "let current = item.currentCaption()",
                       "GoogleCastCaptionPolicy.permits(", "current: current", "client.setActiveTrackIDs("], in: commands))
        check("Cast retires stale owners and returns playback to an active AirPlay route",
              ordered(["GoogleCastPlaybackPolicy.routeAction(current: item.isCurrent()",
                       "airPlay: item.airPlayActive()", "owned: state.owned", "case .proceed: return true",
                       "case .retire: retire()", "case .handBack: finish(resumeLocal: true, stopReceiver: true",
                       "return false"], in: route))
        check("Cast checks the current media and receiver before pausing or reporting progress",
              ordered(["guard loadIssued, let item, keepCastRoute(item)", "session === GCKCastContext.sharedInstance()", "session.remoteMediaClient === client",
                       "item.owner.uuidString", "GoogleCastStartPolicy.canTransfer(", "item.takeOver()", "item.progress("], in: receiver))
        check("every video aligns the live transport against receiver evidence before takeover",
              ordered(["guard freshStatus", "GoogleCastStartPolicy.canTransfer(", "transferReady(", "item.takeOver()",
                       "policy.sample(owner: item.owner, position: status.streamPosition", "item.progress("], in: receiver) &&
              ordered(["let local = item.transport()", "policy.initialTransferStep(", "receiverPosition: status.streamPosition",
                       "isMediaCommandSupported(kGCKMediaCommandSeek)", "client.seek(with: options)"], in: manager) &&
              !manager.contains("approximateStreamPosition()") && manager.contains("client.requestStatus()"))
        check("stale acknowledgements and restricted receiver commands stay fenced",
              ordered(["func requestDidComplete(", "guard !policy.suspended", "loadRequestBinding == bindingGeneration",
                       "policy.acknowledgePause(", "transportRequestBinding == bindingGeneration",
                       "policy.acknowledgePause("], in: manager) &&
              manager.contains("isMediaCommandSupported(kGCKMediaCommandPause)") &&
              manager.contains("isMediaCommandSupported(kGCKMediaCommandEditTracks)") &&
              manager.contains("GCKErrorCode.deviceAuthorizationFailure") && manager.contains("GCKErrorCode.notAllowed") &&
              manager.contains("GCKErrorCode.timeout"))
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
        await vidHubChecks(root: root)
        await nativePlayerChecks(root: root, tvPlayer: tvPlayerView, detail: tvDetail)
        await delayedSourceHandoffChecks()

        hostileDelayedCompletionChecks()

        if failures > 0 {
            print("\n\(failures) contract check(s) failed")
            exit(1)
        }
        print("\nAll external-player handoff contract checks passed")
    }

    @MainActor
    private static func vidHubChecks(root: URL) async {
        for path in ["app/Resources/Info-iOS.plist", "app/ResourcesTV/Info-tvOS.plist"] {
            let plist = source(at: path, root: root)
            let schemes = section(in: plist, from: "<key>LSApplicationQueriesSchemes</key>", to: "</array>")
            check("VidHub has exactly one availability probe in \(path)",
                  schemes.components(separatedBy: "<string>open-vidhub</string>").count == 2)
        }
        let app = UIApplication.shared
        app.installed = ["open-vidhub"]
        defer { app.installed = [] }
        check("VidHub is an opt-in target on iPhone, iPad and Mac",
              ExternalPlayer.all.filter { $0.name == "VidHub" && $0.id == "vidhub" }.count == 1)
        check("VidHub is detected and offered once on Apple TV",
              ExternalPlayers.detected().first?.id == "VidHub" &&
              ExternalPlayers.menu().filter { $0.scheme == "open-vidhub" }.count == 1)
        guard let player = ExternalPlayers.detected().first(where: { $0.id == "VidHub" }),
              let target = ExternalPlayer.all.first(where: { $0.id == "vidhub" }) else { return }
        check("both VidHub targets permit only the explicit public subtitle action",
              player.acceptsPublicSubtitles && target.acceptsPublicSubtitles)
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        func setDefaults(_ values: [String: Any]) {
            defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        }
        defer { setDefaults(previous) }
        setDefaults([ExternalPlayers.defaultKey: "", ExternalPlayer.defaultKey: ""])
        check("VidHub is never selected by installation alone",
              ExternalPlayers.defaultPlayer() == nil && ExternalPlayer.defaultPlayerID == "")
        setDefaults([ExternalPlayers.defaultKey: player.id, ExternalPlayer.defaultKey: target.id])
        check("the existing player preferences remember VidHub by stable id",
              ExternalPlayers.defaultPlayer()?.scheme == "open-vidhub" && ExternalPlayer.defaultPlayerID == "vidhub")

        let media = URL(string: "https://cdn.example.org/video/Example%20Film+2025.mp4")!
        let meta = PlaybackMeta(libraryId: "tt42", videoId: "tt42", type: "movie",
                                name: "Local title", poster: nil, season: nil, episode: nil)
        func launch(_ url: URL, position: Double? = 12.75, subtitle: ExternalSubtitle? = nil,
                    direct: Bool = true) async -> Bool {
            await withCheckedContinuation { continuation in
                ExternalPlayers.open(url, in: player, metadata: meta, startSeconds: position,
                                     source: CoreStream(url: url.absoluteString, direct: direct), subtitle: subtitle,
                                     completion: { continuation.resume(returning: $0) })
            }
        }
        func lastLink() -> URLComponents? {
            app.opened.last.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        }
        let sent = await launch(media)
        let link = lastLink()
        let locator = URLQueryItem(name: "url", value: media.absoluteString)
        check("VidHub receives only the exact media URL and bounded position without metadata or callbacks",
              sent && link?.scheme == "open-vidhub" && link?.host == "x-callback-url" && link?.path == "/play" &&
              link?.queryItems == [locator, URLQueryItem(name: "position", value: "12.75")] &&
              link?.percentEncodedQuery?.contains("+") == false)
        check("the public preflight is a single anonymous HEAD for this URL",
              PinnedHTTPClient.requests.count == 1 && PinnedHTTPClient.requests.first?.url == media &&
              PinnedHTTPClient.requests.first?.method == "HEAD")
        for position in [Double.nan, .infinity, -.infinity, -1, 31_536_001] {
            let launched = await launch(media, position: position)
            check("invalid positions are omitted without changing the locator",
                  launched && lastLink()?.queryItems == [locator])
        }
        for (position, expected) in [(Double?.none, 52.0), (0.0, 0.0), (31_536_000.0, 31_536_000.0)] {
            let launched = await launch(media, position: position)
            check("VidHub preserves a saved position, explicit restart and the upper bound",
                  launched && lastLink()?.queryItems?.last?.name == "position" &&
                  lastLink()?.queryItems?.last?.value.flatMap(Double.init) == expected)
        }
        let subtitleURL = URL(string: "https://subs.example.org/en.srt")!
        func approved(_ now: TimeInterval) -> ExternalSubtitle? {
            let proof = PublicCaptionProof(url: subtitleURL, status: 200, headers: ["content-type": "text/srt"],
                data: Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8), received: now)
            guard let proof else { return nil }
            return proof.release(verified: proof, consent: true, current: true, now: now)
        }
        let now = Date().timeIntervalSinceReferenceDate
        guard let fresh = approved(now), let expired = approved(now - 60) else {
            check("approved subtitle fixtures", false)
            return
        }
        let caption = await launch(media, subtitle: fresh)
        check("an explicitly released public caption adds exactly one sub field",
              caption && lastLink()?.queryItems == [locator, URLQueryItem(name: "position", value: "12.75"),
                                                     URLQueryItem(name: "sub", value: subtitleURL.absoluteString)])
        app.rejectsOpen = true
        let denied = await launch(media)
        app.rejectsOpen = false
        check("a rejected system launch leaves playback in VortX", !denied)
        let count = app.opened.count
        let probes = PinnedHTTPClient.requests.count
        check("a source is required, and a different source cannot authorise the player URL",
              !VidHubHandoff.canOffer(media, source: nil) &&
              !VidHubHandoff.canOffer(media, source: CoreStream(url: "https://cdn.example.org/other.mp4")))
        for address in ["http://cdn.example.org/movie.mp4", "file:///movie.mp4", "magnet:?xt=urn",
                        "https://127.0.0.1/movie.mp4", "https://[::1]/movie.mp4", "https://127.1/movie.mp4",
                        "https://192.168.0.9/movie.mp4", "https://nas.local/movie.mp4", "https://box.ts.net/movie.mp4",
                        "https://cdn.example.org:8443/movie.mp4", "https://viewer:pass@cdn.example.org/movie.mp4",
                        "https://cdn.example.org/movie.mp4?sig=x", "https://cdn.example.org/movie.mp4#viewer",
                        "https://cdn.example.org/token/example/movie.mp4", "https://cdn.example.org/%2561pi_key/movie.mp4",
                        "https://cdn.example.org/0123456789abcdef0123456789abcdef/movie.mp4",
                        "https://cdn.example.org/a%2fb.mp4", "https://cdn.example.org/../movie.mp4",
                        "https://cdn.example.org/config/movie.mp4", "https://cdn.example.org/movie.txt"] {
            let launched = await launch(URL(string: address)!)
            check("VidHub keeps unshareable media local before any network probe",
                  !launched && app.opened.count == count && PinnedHTTPClient.requests.count == probes)
        }
        let indirect = await launch(media, direct: false)
        let stale = await launch(media, subtitle: expired)
        ProfileStore.shared.active?.isKids = true
        let kids = await launch(media)
        ProfileStore.shared.active?.isKids = false
        ProfileStore.shared.needsPicker = true
        let locked = await launch(media)
        ProfileStore.shared.needsPicker = false
        app.installed = []
        let missing = await launch(media)
        check("an unavailable VidHub cannot intercept Play or appear as a launchable choice",
              ExternalPlayers.defaultPlayer() == nil && !ExternalPlayers.menu().contains(where: { $0.isVidHub }))
        app.installed = ["open-vidhub"]
        check("protected rows, stale captions, locked or kids profiles and missing apps stay local",
              !indirect && !stale && !kids && !locked && !missing && app.opened.count == count &&
              PinnedHTTPClient.requests.count == probes)
        for raw in ["https://cdn.example.org/live/account/pass/1.mp4", "https://cdn.example.org/movie/person/pass/2.mkv",
                    "https://cdn.example.org/download/shortOpaque/File.mp4", "https://files.private/Movie.mp4"] {
            let personal = URL(string: raw)!
            check("private domains and account path components never become shareable",
                  !VidHubHandoff.canOffer(personal, source: CoreStream(url: raw)))
        }
        for reply in [PinnedHTTPClient.Response(statusCode: 302), .init(statusCode: 403),
                      .init(headers: ["content-type": "video/mp4", "cache-control": "private"]),
                      .init(headers: ["content-type": "video/mp4", "set-cookie": "cookie"]),
                      .init(headers: ["content-type": "text/html"])] {
            PinnedHTTPClient.reply = reply
            let launched = await launch(media)
            check("a redirect, denial, private response or non-video cannot launch VidHub",
                  !launched && app.opened.count == count)
        }
        PinnedHTTPClient.reply = .init()
        let state = PlaybackState(url: media, sessionID: "original", episodeGeneration: 0, loadToken: nil)
        PinnedHTTPClient.duringRequest = { state.episodeGeneration = 1 }
        ExternalPlayers.open(media, in: player, source: CoreStream(url: media.absoluteString),
                             isCurrent: { state.episodeGeneration == 0 }) { _ in state.sessionID = "stale" }
        for _ in 0..<1000 {
            if state.episodeGeneration != 0 { break }
            await Task.yield()
        }
        PinnedHTTPClient.duringRequest = nil
        check("a replaced source cannot receive a delayed VidHub launch or completion",
              state.episodeGeneration == 1 && state.sessionID == "original" && app.opened.count == count)
    }

    @MainActor
    private static func nativePlayerChecks(root: URL, tvPlayer: String, detail: String) async {
        let plist = source(at: "app/ResourcesTV/Info-tvOS.plist", root: root)
        let schemes = section(in: plist, from: "<key>LSApplicationQueriesSchemes</key>", to: "</array>")
        check("the shared tvOS plist allows the Native Player availability probe",
              schemes.components(separatedBy: "<string>nativeplayer</string>").count == 2)
        let route = section(in: tvPlayer, from: "private func maybeRouteToDefaultExternalPlayer()",
                            to: "/// A concise one-line label for a source")
        check("automatic handoff requires direct video and keeps playback local on rejection",
              ordered(["downloadedPlayback == nil", "initialEnginePreference == nil", "!isTrailer",
                       "!isTorrentPlayback", "audioSidecarURL == nil",
                       "SourcePlayerChoicePolicy.canHandOffExternally(", "isUsenet:", "requestHeaders: curHeaders",
                       "ExternalPlayers.open(", "guard launched else", "showEngineNote(", "viewerPause()"], in: route)
                && !route.contains("saveProgress(") && !route.contains("selectedInfuseCaption"))
        check("the one-off source choice reports a rejected launch without marking anything watched",
              ordered(["ExternalPlayers.detected()", "ExternalPlayers.open(", "guard !launched",
                       "sourcePlaybackMessage ="], in: detail))
        let app = UIApplication.shared
        app.installed = ["nativeplayer"]
        guard let player = ExternalPlayers.detected().first(where: { $0.id == "Native Player" }) else {
            check("Native Player is a detected tvOS player", false)
            return
        }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defer {
            defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain)
        }
        defaults.setVolatileDomain([ExternalPlayers.defaultKey: player.id], forName: UserDefaults.argumentDomain)
        check("installed Native Player sorts first without displacing Infuse",
              ExternalPlayers.menu().first?.id == player.id &&
              ExternalPlayers.menu().filter { $0.scheme == "infuse" }.count == 1)
        let stream = URL(string: "https://cdn.example.org/a%20b.mp4?q=a+b%2F&next=no#c")!
        let title = "Café + 100% & #1 = 好"
        let meta = PlaybackMeta(libraryId: "tt123", videoId: "tt123", type: "movie",
                                name: title, poster: nil, season: nil, episode: nil)
        func launch(_ url: URL, metadata: PlaybackMeta? = nil, subtitle: ExternalSubtitle? = nil) async -> Bool {
            await withCheckedContinuation { continuation in
                ExternalPlayers.open(url, in: player, metadata: metadata, startSeconds: 32,
                                     durationSeconds: 100, subtitle: subtitle, completion: { continuation.resume(returning: $0) })
            }
        }
        app.installed = []
        check("an unreliable probe keeps the selected default and exactly one manual option",
              ExternalPlayers.detected().isEmpty && ExternalPlayers.defaultPlayer()?.id == player.id &&
              ExternalPlayers.menu().filter { $0.id == player.id }.count == 1)
        let unavailable = await launch(stream)
        check("a missing player reports rejection, with no invented resume or callback fields",
              !unavailable && app.opened.last?.absoluteString ==
              "nativeplayer://play?url=https%3A%2F%2Fcdn.example.org%2Fa%2520b.mp4%3Fq%3Da%2Bb%252F%26next%3Dno%23c")
        app.installed = ["nativeplayer"]
        let success = await launch(stream, metadata: meta)
        let link = app.opened.last.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        check("video and Unicode title round trip without query injection or a stopping-point callback",
              success && link?.scheme == "nativeplayer" && link?.host == "play" && link?.fragment == nil &&
              link?.queryItems == [URLQueryItem(name: "url", value: stream.absoluteString),
                                   URLQueryItem(name: "name", value: title)] &&
              link?.percentEncodedQuery?.contains("+") == false)
        let caption = URL(string: "https://subs.example.org/en.vtt")!
        func approval(_ now: TimeInterval) -> ExternalSubtitle? {
            guard let proof = PublicCaptionProof(url: caption, status: 200, headers: ["content-type": "text/vtt"],
                data: Data("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nHello\n".utf8), received: now) else { return nil }
            return proof.release(verified: proof, consent: true, current: true, now: now)
        }
        let now = Date().timeIntervalSinceReferenceDate
        guard let fresh = approval(now), let expired = approval(now - 60) else {
            check("verified subtitle fixtures", false)
            return
        }
        let shared = await launch(stream, subtitle: fresh)
        let sent = app.opened.last.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        check("an explicit fresh subtitle adds exactly one escaped sub parameter",
              shared && sent?.queryItems == [URLQueryItem(name: "url", value: stream.absoluteString),
                                             URLQueryItem(name: "sub", value: caption.absoluteString)] &&
              sent?.percentEncodedQuery?.contains("sub=https%3A%2F%2Fsubs.example.org%2Fen.vtt") == true)
        let count = app.opened.count
        let stale = await launch(stream, subtitle: expired)
        check("an expired approval fails closed before platform dispatch", !stale && count == app.opened.count)
        for address in ["file:///movie.mp4", "http://127.0.0.2/a", "http://[::1]/a",
                        "https://viewer:pass@cdn.example.org/a", "magnet:?xt=urn"] {
            let result = await launch(URL(string: address)!)
            check("non-shareable media stays local", !result && count == app.opened.count)
        }
    }

    @MainActor
    private static func delayedSourceHandoffChecks() async {
        @MainActor final class Selection {
            var id = UUID()
            var server = URL(string: "http://192.168.1.20:11470/media")
            var current = true
            var presented = false
            var route = SourcePlayerChoicePolicy.HandoffRoute(generation: 1)
        }
        let selection = Selection()
        let handoff = SourcePlayerChoicePolicy.Handoff()
        handoff.appear()
        let server = selection.server!
        let torrent = server.appendingPathComponent(String(repeating: "a", count: 40) + "/3")
        let direct = URL(string: "http://192.168.1.42:8096/movie.mp4")!
        let app = UIApplication.shared
        let previous = app.installed
        app.installed = ["infuse"]
        defer {
            app.installed = previous
            InfuseReturnCoordinator.duringPreparation = nil
        }
        guard let player = ExternalPlayers.detected().first(where: { $0.scheme == "infuse" }) else {
            check("Infuse fixture is available", false)
            return
        }
        let current = SourcePlayerChoicePolicy.captureHandoff(
            url: torrent, isTorrent: true, selectedServer: { (selection.id, selection.server) },
            sourceIsCurrent: { selection.current })
        check("selected host and media path are eligible", current())
        selection.server = URL(string: "http://192.168.1.20:11470/other")
        check("a different media path is rejected before the tap", !current())
        selection.server = nil
        check("returning to embedded playback denies the pending tap",
              !ExternalPlayers.open(torrent, in: player, isCurrent: current))
        selection.server = server
        selection.id = UUID()
        check("a replacement at the original address cannot inherit a menu", !current())

        func launch(_ name: String, torrentSource: Bool = true, expectOpen: Bool = false,
                    prepare: @escaping @MainActor () -> Void) async {
            selection.current = true
            selection.server = server
            let url = torrentSource ? torrent : direct
            let eligible = SourcePlayerChoicePolicy.captureHandoff(
                url: url, isTorrent: torrentSource, selectedServer: { (selection.id, selection.server) },
                sourceIsCurrent: { selection.current })
            let route = selection.route
            guard let admitted = handoff.activate(eligible, route: {
                route == selection.route && !selection.presented
            }) else {
                check(name + " accepts a current tap", false)
                return
            }
            let opened = app.opened.count
            let abandoned = InfuseReturnCoordinator.abandoned
            InfuseReturnCoordinator.duringPreparation = prepare
            guard ExternalPlayers.open(url, in: player, isCurrent: admitted) else {
                check(name + " starts with a current choice", false)
                return
            }
            for _ in 0..<1000 {
                if app.opened.count != opened || InfuseReturnCoordinator.abandoned != abandoned { break }
                await Task.yield()
            }
            check(name, app.opened.count == opened + (expectOpen ? 1 : 0) &&
                  InfuseReturnCoordinator.abandoned == abandoned + (expectOpen ? 0 : 1))
        }
        await launch("a delayed launch cannot use a different host") {
            selection.server = URL(string: "http://192.168.1.21:11470/media")
        }
        await launch("a delayed launch cannot inherit a reselected server") { selection.id = UUID() }
        await launch("a retired source or viewer loses the pending launch") { selection.current = false }
        await launch("a mounted movie row cannot open over local playback", torrentSource: false) {
            selection.presented = true
        }
        selection.presented = false
        await launch("returning to an identical movie row cannot revive the old visit", torrentSource: false) {
            selection.route = .init(generation: 2)
        }
        selection.route = .init(generation: 2, episodeGeneration: 1)
        await launch("episode A to B to A retires the original choice") {
            selection.route = .init(generation: 2, episodeGeneration: 3)
        }
        await launch("a tvOS list that disappears and returns loses its pending tap") {
            handoff.disappear()
            check("hidden list rejects a tap", handoff.activate({ true }) == nil)
            handoff.appear()
        }
        await launch("a local tap wins even while its resolver is still waiting") {
            handoff.retire()
        }
        await launch("a second tap on the same row replaces the first") {
            let replacement = handoff.activate({ true })
            check("the replacement is current", replacement?() == true)
        }
        await launch("an ineligible tap cannot replace a real selection", expectOpen: true) {
            check("stale menu choice is denied", handoff.activate({ false }) == nil)
        }
        await launch("the current torrent still opens", expectOpen: true) {}
        await launch("a direct LAN file survives server changes", torrentSource: false, expectOpen: true) {
            selection.server = nil
            selection.id = UUID()
        }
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
