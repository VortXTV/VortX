import SwiftUI

#if !os(tvOS)
/// An explicit trailer never writes viewing progress. Keep the exact selected
/// video in the interactive player when a direct track has a refused end.
struct ManualTrailerLaunch: Identifiable {
    enum Source: Equatable {
        case player(URL, audio: URL?)
        case embed(String)
    }
    let id = UUID()
    let title: String
    let source: Source
    // A complete official cut can fall back to the host. If the host refuses
    // embedding, an incomplete direct pair is offered only as a preview.
    var fallback: Source?
    // An official clip from another provider may be a different edit of this trailer.
    var canResumeInEmbed = false

    func embedStart(after seconds: Double) -> Int? {
        guard case .embed? = fallback, seconds.isFinite, seconds >= 0 else { return nil }
        if seconds < 1 { return 0 }
        guard canResumeInEmbed else { return nil }
        return Int(exactly: seconds.rounded(.down))
    }

    @MainActor static var canPresent: Bool {
        guard !FullscreenPlaybackGate.shared.playerActive else { return false }
        #if os(macOS)
        return MacPlayerHost.shared.content == nil
        #else
        return true
        #endif
    }

    @MainActor static func checked(title: String, url: URL, audio: URL?, videoID: String?,
                                   sameVideo: Bool, current: @MainActor () -> Bool) async -> Self? {
        guard current() else { return nil }
        if let videoID, await YouTubeDirectResolver.stopsEarly(url) {
            guard current() else { return nil }
            return Self(title: title, source: .embed(videoID), fallback: .player(url, audio: audio))
        }
        guard current() else { return nil }
        return Self(title: title, source: .player(url, audio: audio), fallback: videoID.map(Source.embed),
                    canResumeInEmbed: sameVideo)
    }

    @MainActor @ViewBuilder func player(onClose: @escaping () -> Void) -> some View {
        ManualTrailerPlayer(launch: self, onClose: onClose).id(id)
    }
}

/// Keep the cover in place through one change of player. A refused embed
/// never automatically starts the same short rendition from the beginning.
private struct ManualTrailerPlayer: View {
    let launch: ManualTrailerLaunch
    let onClose: () -> Void
    @State private var fallbackStart: Int?

    var body: some View {
        let switched = fallbackStart != nil
        let source = switched ? (launch.fallback ?? launch.source) : launch.source
        let canSwitch = !switched && launch.fallback != nil
        switch source {
        case let .player(url, audio):
            PlayerScreen(url: url, title: launch.title, headers: nil, resumeSeconds: 0,
                         recordMeta: nil, isTrailer: true, audioSidecarURL: audio,
                         onTrailerFailure: canSwitch ? { seconds in
                             guard fallbackStart == nil, let start = launch.embedStart(after: seconds) else { return false }
                             fallbackStart = start
                             return true
                         } : nil, onClose: onClose)
        case let .embed(videoID):
            TrailerEmbedCover(youTubeID: videoID, title: launch.title, startSeconds: fallbackStart ?? 0,
                              onClose: onClose, onPreview: canSwitch ? { fallbackStart = 0 } : nil)
        }
    }
}
#endif

/// One pending gesture per shell, even when two different posters are pressed.
@MainActor final class PosterTrailerSession: ObservableObject {
    @Published private(set) var pending: UUID?
    @Published var unavailable = false
    #if os(tvOS)
    weak var presenter: PlayerPresenter?
    #else
    @Published var launch: ManualTrailerLaunch?

    func player(_ playback: ManualTrailerLaunch) -> some View {
        playback.player { [weak self] in self?.close(playback) }
            .id(playback.id).ignoresSafeArea()
            #if os(macOS)
            .onDisappear { [weak self] in self?.close(playback) }
            #endif
    }

    func close(_ playback: ManualTrailerLaunch) {
        guard launch?.id == playback.id else { return }
        #if os(macOS)
        MacPlayerHost.shared.dismiss(owner: playback.id)
        #endif
        launch = nil
    }
    #endif
    private var work: Task<Void, Never>?

    static func permitted(_ profiles: ProfileStore) -> Bool {
        !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil
            && profiles.active?.isKids == false && !ProfileStore.activeIsKids()
            && RemoteConfig.snapshot.isFeatureOn("trailers", default: true)
    }

    /// Only consult installed, enabled metadata providers that serve this exact title.
    /// Configuration stays on its original endpoint. No stream requests or detail loads.
    static func sources(_ title: PosterTrailer) -> [URL] {
        metadataSources(type: title.type, id: title.id)
    }

    static func metadataSources(type: String, id: String) -> [URL] {
        guard ["movie", "series"].contains(type), !id.isEmpty, !id.contains("/") else { return [] }
        let disabled = ProfileStore.activeDisabledAddons()
        let membership = LiveStationPrivacy.membership
        var seen = Set<URL>()
        return CoreBridge.shared.addons.compactMap { addon in
            let manifest = addon.manifest
            guard !membership.withholds(id, from: addon.transportUrl),
                  manifest.types?.contains(type) != false,
                  manifest.resources?.contains(where: { resource in
                      guard resource.name == "meta", !resource.invalidTypes,
                            resource.types?.contains(type) != false else { return false }
                      guard let prefixes = resource.idPrefixes ?? manifest.idPrefixes else { return true }
                      return prefixes.contains { !$0.isEmpty && id.hasPrefix($0) }
                  }) == true,
                  !disabled.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)),
                  !disabled.contains(ProfileAddonPreferencesPolicy.identity(addon.baseUrl)),
                  addon.transportUrl.hasSuffix("/manifest.json"),
                  let base = URL(string: addon.transportUrl), base.scheme == "https", base.host != nil,
                  base.user == nil, base.password == nil, base.fragment == nil, base.query == nil else { return nil }
            let endpoint = base.deletingLastPathComponent().appendingPathComponent("meta")
                .appendingPathComponent(type).appendingPathComponent(id + ".json")
            return seen.insert(endpoint).inserted ? endpoint : nil
        }
    }

    func cancel(card: UUID? = nil) {
        guard card == nil || pending == card else { return }
        work?.cancel()
        work = nil
        if pending != nil { pending = nil }
        if unavailable { unavailable = false }
    }

    func play(_ title: PosterTrailer, card: UUID, viewer: PlaybackMutationTarget,
              stillVisible: @escaping @MainActor () -> Bool) {
        #if os(tvOS)
        guard let presenter, presenter.request == nil else { return }
        let generation = presenter.requestGeneration
        #endif
        let stationRevision = LiveStationPrivacy.shared.revision
        let revision = FullscreenPlaybackGate.shared.presentationRevision
        let permitted: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled, stillVisible(), stationRevision == LiveStationPrivacy.shared.revision,
                  viewer.stillOwnsCurrentContext(core: .shared), Self.permitted(.shared),
                  revision == FullscreenPlaybackGate.shared.presentationRevision,
                  !FullscreenPlaybackGate.shared.playerActive else { return false }
            #if os(tvOS)
            return self.presenter?.requestGeneration == generation && self.presenter?.request == nil
            #elseif os(macOS)
            return self.launch == nil && MacPlayerHost.shared.content == nil
            #else
            return self.launch == nil
            #endif
        }
        guard permitted() else { return }
        cancel()
        pending = card
        let endpoints = Self.sources(title)
        VXProbe.log("trailer", "poster lookup providers=\(endpoints.count)")
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            permitted() && self?.pending == card && Self.sources(title) == endpoints
        }
        work = Task { @MainActor [weak self] in
            let playback = await title.resolve(sources: endpoints, current: current)
            #if os(tvOS)
            let opening = await TrailerOpening.choose(playback?.url, youTubeID: playback?.youTubeID, current: current)
            if opening != .abandoned { playback?.report(opening: opening.rawValue) }
            let selection = playback
            #else
            var selection: ManualTrailerLaunch?
            if let playback {
                selection = await ManualTrailerLaunch.checked(title: playback.title, url: playback.url,
                                                              audio: playback.audio, videoID: playback.youTubeID,
                                                              sameVideo: playback.lookup != nil, current: current)
                if current(), let selection {
                    if case .embed = selection.source {
                        playback.report(opening: "embed")
                    } else {
                        playback.report(opening: "whole")
                    }
                }
            }
            #endif
            guard let self, !Task.isCancelled, self.pending == card else { return }
            defer { self.work = nil; self.pending = nil }
            guard current() else { return }
            guard let playback = selection else {
                VXProbe.log("trailer", "poster lookup unavailable")
                self.unavailable = true
                return
            }
            VXProbe.log("trailer", "poster playback requested")
            #if os(tvOS)
            guard opening.plays else { return }
            let stopsEarly = opening == .firstMinute
            presenter.request = PlaybackRequest(url: playback.url, title: playback.title, isTrailer: true,
                                                trailerYouTubeID: stopsEarly ? nil : playback.youTubeID,
                                                trailerStopsEarly: stopsEarly, audioSidecarURL: playback.audio)
            #else
            self.launch = playback
            #if os(macOS)
            // Admit and install on the same main-actor turn. A delayed bridge callback
            // must never replace another window's movie after the vacancy check.
            MacPlayerHost.shared.present(AnyView(self.player(playback)), owner: playback.id)
            #endif
            #endif
        }
    }
}

private enum PosterTrailerSessionKey: EnvironmentKey {
    static let defaultValue: PosterTrailerSession? = nil
}

private enum PosterTrailerDisabledKey: EnvironmentKey {
    static let defaultValue = false
}

private enum PosterTrailerPermitKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Bool = { true }
}

private extension EnvironmentValues {
    var posterTrailerDisabled: Bool {
        get { self[PosterTrailerDisabledKey.self] }
        set { self[PosterTrailerDisabledKey.self] = newValue }
    }

    var posterTrailerPermit: @MainActor () -> Bool {
        get { self[PosterTrailerPermitKey.self] }
        set { self[PosterTrailerPermitKey.self] = newValue }
    }

    var posterTrailerSession: PosterTrailerSession? {
        get { self[PosterTrailerSessionKey.self] }
        set { self[PosterTrailerSessionKey.self] = newValue }
    }
}

/// Keep the cover outside lazy rails so recycling a cell cannot dismiss a playing trailer.
struct PosterTrailerHost: ViewModifier {
    let enabled: Bool
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var profiles: ProfileStore
    @StateObject private var session = PosterTrailerSession()
    #if os(tvOS)
    @EnvironmentObject private var presenter: PlayerPresenter
    #endif

    func body(content: Content) -> some View {
        let available = enabled && scenePhase == .active && PosterTrailerSession.permitted(profiles)
        content
            // A lookup the viewer asked for must not compete with a preview starting underneath it.
            .trailerAutoplayCovered(session.pending != nil)
            .environment(\.posterTrailerSession, available ? session : nil)
            .overlay(alignment: .bottom) {
                if session.pending != nil {
                    ProgressView("Loading trailer…")
                        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .padding().allowsHitTesting(false)
                }
            }
            .alert("Trailer unavailable", isPresented: $session.unavailable) { Button("OK") {} }
            .onValueChange(of: available) { _ in session.cancel() }
            .onValueChange(of: profiles.activeID) { _ in session.cancel() }
            .onReceive(FullscreenPlaybackGate.shared.$activePlayers) { if $0 > 0 { session.cancel() } }
            .onDisappear { session.cancel() }
            #if os(tvOS)
            .onAppear { session.presenter = presenter }
            .onValueChange(of: presenter.request?.id) { _ in session.cancel() }
            #elseif os(macOS)
            .onDisappear { if let launch = session.launch { session.close(launch) } }
            #else
            .platformFullScreenPlayerCover(item: $session.launch) { session.player($0) }
            #endif
    }
}

private struct PosterTitleMenu<Items: View>: ViewModifier {
    let title: PosterTrailer?
    let hasItems: Bool
    let onNotInterested: (() -> Void)?
    let items: () -> Items
    @Environment(\.posterTrailerSession) private var session
    @Environment(\.posterTrailerPermit) private var permit
    @Environment(\.posterTrailerDisabled) private var covered
    @Environment(\.engineObservationActive) private var visible
    @Environment(\.ambientShowing) private var ambient
    @Environment(\.isEnabled) private var enabled
    @State private var card = UUID()

    private var active: Bool { visible && !ambient && enabled && !covered && session != nil }

    /// Capture the rendered viewer and card. A delayed menu callback must never
    /// reopen the same title on behalf of a newer profile or recycled cell.
    private var playAction: (() -> Void)? {
        guard active, let session, let title else { return nil }
        let viewer = PlaybackMutationTarget.capture(core: .shared)
        let rendered = card
        return {
            session.play(title, card: rendered, viewer: viewer, stillVisible: { card == rendered && permit() })
        }
    }

    func body(content: Content) -> some View {
        // Keep the button and focus identity stable when a player covers the shell.
        let play = playAction
        content
            .contextMenu {
                if let play {
                    Button(action: play) { Label("Play Trailer", systemImage: "movieclapper") }
                    if hasItems || onNotInterested != nil { Divider() }
                }
                otherActions
            }
            .accessibilityActions {
                if let play { Button("Play Trailer", action: play) }
                if let onNotInterested { Button("Not interested", action: onNotInterested) }
            }
            .onValueChange(of: title) { _ in retire() }
            .onValueChange(of: active) { _ in retire() }
            .onDisappear { retire() }
    }

    @ViewBuilder private var otherActions: some View {
        if let onNotInterested {
            Button(action: onNotInterested) { Label("Not interested", systemImage: "hand.thumbsdown") }
            if hasItems { Divider() }
        }
        items()
    }

    private func retire() {
        session?.cancel(card: card)
        card = UUID()
    }
}

extension View {
    @MainActor func posterTitleMenu<Items: View>(
        type: String, id: String, title: String, restricted: Bool = false, hasItems: Bool = false,
        onNotInterested: (() -> Void)? = nil, @ViewBuilder items: @escaping () -> Items
    ) -> some View {
        modifier(PosterTitleMenu(title: restricted ? nil : PosterTrailer(type: type, id: id, title: title),
                                 hasItems: hasItems, onNotInterested: onNotInterested, items: items))
    }

    @MainActor func posterTitleMenu(type: String, id: String, title: String) -> some View {
        posterTitleMenu(type: type, id: id, title: title) { EmptyView() }
    }

    func posterTrailerWhile(_ permitted: @escaping @MainActor () -> Bool) -> some View {
        transformEnvironment(\.posterTrailerPermit) { incoming in
            let inherited = incoming
            incoming = { inherited() && permitted() }
        }
    }

    func disablePosterTrailers(_ disabled: Bool = true) -> some View {
        transformEnvironment(\.posterTrailerDisabled) { $0 = $0 || disabled }
    }
}
