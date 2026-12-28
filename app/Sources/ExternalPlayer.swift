#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Hands a captured Stremio stream off to a third-party player (Infuse, VLC) via its documented
/// URL scheme, for users who prefer an external player to the built-in libmpv one. Works on iOS
/// (UIApplication) and macOS (NSWorkspace); tvOS does not compile this file and uses its own curated
/// handoff in SourcesTV/ExternalPlayers.swift.
enum ExternalPlayer {
    static let localOnly = "This source needs the built-in player. Choose a shareable source to use another app."
    static let launchFailure = "The other player could not open. Check that it is installed. Playback stays in VortX."

    /// Exact identity for one external handoff request. A completion from another URL, playback
    /// session, episode generation, or engine load is stale and must not mutate the current player.
    struct HandoffIdentity<LoadToken: Hashable & Sendable>: Equatable, Sendable {
        let url: URL
        let sessionID: String
        let episodeGeneration: Int
        let loadToken: LoadToken

        func matches(
            url: URL,
            sessionID: String,
            episodeGeneration: Int,
            loadToken: LoadToken?
        ) -> Bool {
            guard let loadToken else { return false }
            return self.url == url
                && self.sessionID == sessionID
                && self.episodeGeneration == episodeGeneration
                && self.loadToken == loadToken
        }
    }

    /// A supported external player and how to deep-link a stream into it.
    struct Target: Identifiable, Sendable {
        let id: String                      // stable key (also used if we ever persist a default)
        let name: String                    // display name in the chooser
        let icon: String                    // SF Symbol for the chooser row
        fileprivate let probe: URL          // scheme URL used for `canOpenURL`
        fileprivate let make: (@Sendable (URL, PlaybackMeta?) -> URL?)? // nil for a mandatory async preflight
        var isVidHub: Bool { id == VidHubHandoff.id }
        var acceptsPublicSubtitles: Bool { id == "infuse" || isVidHub }

        /// Is the app installed? On iOS the scheme must be listed in `LSApplicationQueriesSchemes`;
        /// on macOS NSWorkspace resolves a handler for the scheme.
        @MainActor var isInstalled: Bool {
            #if canImport(UIKit)
            UIApplication.shared.canOpenURL(probe)
            #elseif canImport(AppKit)
            NSWorkspace.shared.urlForApplication(toOpen: probe) != nil
            #else
            false
            #endif
        }

        func deepLink(for stream: URL, metadata: PlaybackMeta? = nil) -> URL? { make?(stream, metadata) }
    }

    /// Every supported target (installed or not). Order = chooser order. Built per-platform: the
    /// x-callback players below are iOS apps; macOS-native players are appended on Mac builds, where
    /// those iOS-only schemes don't resolve and so filter themselves out of the installed list.
    @MainActor static let all: [Target] = {
        var targets: [Target] = [
        Target(id: "infuse", name: "Infuse", icon: "play.rectangle.on.rectangle.fill",
               probe: URL(string: "infuse://")!,
               make: { stream, metadata in
                   InfuseDeepLink.playURL(stream: stream, metadata: metadata)
               }),
        Target(id: VidHubHandoff.id, name: VidHubHandoff.name, icon: "play.tv",
               probe: URL(string: "\(VidHubHandoff.scheme)://")!, make: nil),
        Target(id: "vlc", name: "VLC", icon: "play.tv.fill",
               probe: URL(string: "vlc-x-callback://")!,
               make: { stream, _ in
                   encoded(stream).flatMap { URL(string: "vlc-x-callback://x-callback-url/stream?url=\($0)") }
               }),
        Target(id: "outplayer", name: "Outplayer", icon: "play.circle.fill",
               probe: URL(string: "outplayer://")!,
               make: { stream, _ in
                   encoded(stream).flatMap { URL(string: "outplayer://play?url=\($0)") }
               }),
        Target(id: "senplayer", name: "Sen Player", icon: "play.rectangle.fill",
               probe: URL(string: "senplayer://")!,
               make: { stream, _ in
                   encoded(stream).flatMap { URL(string: "senplayer://x-callback-url/play?url=\($0)") }
               }),
        Target(id: "nplayer", name: "nPlayer", icon: "play.square.fill",
               probe: URL(string: "nplayer-stremiox://")!,
               make: { stream, _ in
                   encoded(stream).flatMap { URL(string: "nplayer-stremiox://weblink?action=addotgo&url=\($0)") }
               }),
        Target(id: "mxplayer", name: "MX Player", icon: "play.fill",
               probe: URL(string: "mxplayer://")!,
               make: { stream, _ in
                   encoded(stream).flatMap { URL(string: "mxplayer://\($0)") }
               }),
        ]
        #if canImport(AppKit)
        // macOS-native players. IINA is the popular mpv-based Mac player; Infuse (above) also ships a
        // Mac app answering the same infuse:// x-callback scheme, so it appears here too when installed.
        targets.append(
            Target(id: "iina", name: "IINA", icon: "play.rectangle.on.rectangle.fill",
                   probe: URL(string: "iina://")!,
                   make: { stream, _ in
                       encoded(stream).flatMap { URL(string: "iina://weblink?url=\($0)") }
                   }))
        #endif
        return targets
    }()

    /// Only the targets actually installed on this device, what the chooser should offer.
    @MainActor static var installed: [Target] { all.filter(\.isInstalled) }

    /// Open `stream` in `target` and report the platform's actual asynchronous launch result. The
    /// completion is delivered on the main queue so callers can safely keep or dismiss the built-in
    /// player from it. Infuse starts at `startSeconds` (the saved resume point when nil) and reports its
    /// stopping point back; `durationSeconds` is the runtime that position is saved against. VidHub accepts a
    /// starting position and an explicitly shared public subtitle, without a return link.
    @MainActor static func open(
        _ target: Target,
        stream: URL,
        metadata: PlaybackMeta? = nil,
        startSeconds: Double? = nil,
        durationSeconds: Double? = nil,
        source: CoreStream? = nil,
        subtitle: ExternalSubtitle? = nil,
        isCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let finish: @Sendable (Bool) -> Void = { launched in
            DispatchQueue.main.async { completion(launched) }
        }
        guard isCurrent(), target.isInstalled else {
            finish(false)
            return
        }
        if target.isVidHub {
            VidHubHandoff.open(stream, source: source, metadata: metadata, startSeconds: startSeconds,
                               subtitle: subtitle, isCurrent: isCurrent, installed: { target.isInstalled },
                               launch: { launch($0, finish: $1) }, completion: completion)
            return
        }
        if target.id == infuseID {
            let viewer = InfuseReturnCoordinator.captureViewer()
            Task { @MainActor in
                guard viewer(), isCurrent() else { return }
                guard let prepared = await InfuseReturnCoordinator.launchURL(
                    stream: stream, meta: metadata, startSeconds: startSeconds, durationSeconds: durationSeconds,
                    subtitle: subtitle) else {
                    if viewer(), isCurrent() { completion(false) }
                    return
                }
                guard viewer(), isCurrent() else {
                    InfuseReturnCoordinator.abandon(prepared)
                    return
                }
                guard subtitle?.isFresh(at: Date().timeIntervalSinceReferenceDate) != false else {
                    InfuseReturnCoordinator.abandon(prepared)
                    completion(false)
                    return
                }
                launch(prepared.url) { launched in
                    DispatchQueue.main.async {
                        if !launched { InfuseReturnCoordinator.abandon(prepared) }
                        guard viewer(), isCurrent() else { return }
                        completion(launched)
                    }
                }
            }
            return
        }
        guard let link = target.deepLink(for: stream, metadata: metadata) else {
            finish(false)
            return
        }
        launch(link, finish: finish)
    }

    private static let infuseID = "infuse"

    @MainActor private static func launch(_ link: URL, finish: @escaping @Sendable (Bool) -> Void) {
        #if canImport(UIKit)
        UIApplication.shared.open(link, options: [:]) { launched in
            finish(launched)
        }
        #elseif canImport(AppKit)
        NSWorkspace.shared.open(link, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            finish(error == nil)
        }
        #else
        finish(false)
        #endif
    }

    /// HEAD-probe a stream URL before handing it to an external app, so a dead debrid / CDN link is caught
    /// here (we stay in the built-in player) instead of dumping the user into the other app's own error.
    /// Any answer counts as alive (even 403 / 405, the host responded); only a transport failure or a
    /// 404 / 410 gone counts as dead. Loopback (torrent) URLs are always treated as alive.
    static func probeAlive(_ url: URL) async -> Bool {
        guard let host = url.host, host != "127.0.0.1", host != "localhost" else { return true }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode != 404 && http.statusCode != 410
    }

    /// Percent-encode a whole URL so it can be embedded as the `url=` value of an x-callback link.
    /// `.alphanumerics` is intentionally aggressive (encodes `:/?&=`) so the inner URL can't break
    /// out of the outer query.
    private static func encoded(_ url: URL) -> String? {
        url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
    }

    // MARK: - Default player (auto-route on Play)

    /// UserDefaults key for the chosen default player. Internal so Settings can bind a Picker to it
    /// via `@AppStorage` (empty string in that store == built-in / no default).
    static let defaultKey = "stremiox.player.defaultExternalID"

    /// The user's chosen DEFAULT player: a Target.id to auto-open every eligible stream in, or nil/empty for
    /// the built-in libmpv player (Settings' @AppStorage Picker writes "" for built-in; defaultTarget treats
    /// any id that matches no installed Target as built-in too). Set from Settings. Persisted across launches.
    static var defaultPlayerID: String? {
        get { UserDefaults.standard.string(forKey: defaultKey) }
        set {
            if let newValue { UserDefaults.standard.set(newValue, forKey: defaultKey) }
            else { UserDefaults.standard.removeObject(forKey: defaultKey) }
        }
    }

    /// The installed default target, if the user picked one and it is still installed; else nil (built-in).
    @MainActor static var defaultTarget: Target? {
        guard let id = defaultPlayerID else { return nil }
        return installed.first { $0.id == id }
    }

    /// Explicit handoffs accept a self-contained remote URL or a torrent file on the user's selected
    /// remote streaming server. Embedded loopback, link-local and metadata endpoints remain ineligible.
    /// Header-dependent sources are rejected by the source-menu/player caller before this routing gate.
    static func canRouteExternally(_ stream: URL, isTorrent: Bool) -> Bool {
        SourcePlayerChoicePolicy.canHandOffExternally(
            url: stream, isTorrent: isTorrent, isUsenet: false, requestHeaders: nil,
            selectedServerURL: StremioServer.isCustom ? URL(string: StremioServer.base) : nil
        )
    }

    /// If a default external player is set and `stream` is eligible, open it there and report the launch
    /// result. No completion is delivered when the stream is ineligible or no installed default is set.
    @MainActor static func routeToDefaultIfSet(
        _ stream: URL,
        isTorrent: Bool,
        metadata: PlaybackMeta? = nil,
        startSeconds: Double? = nil,
        durationSeconds: Double? = nil,
        source: CoreStream? = nil,
        isCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        guard !isTorrent, canRouteExternally(stream, isTorrent: isTorrent), let target = defaultTarget else { return }
        guard !target.isVidHub || VidHubHandoff.canOffer(stream, source: source) else { return }
        open(target, stream: stream, metadata: metadata, startSeconds: startSeconds,
             durationSeconds: durationSeconds, source: source, isCurrent: isCurrent, completion: completion)
    }
}
