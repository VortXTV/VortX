import SwiftUI
import Combine

/// One local choice owns the asynchronous launch through the final player hand-off.
/// A newer room, route, hint, list generation or manual pick invalidates that grant.
@MainActor
struct WatchPartySourceLaunch {
    let automatic: Bool
    let current: @MainActor () -> Bool
    var isCurrent: Bool { !Task.isCancelled && current() }
}

@MainActor
final class WatchPartyGuestIntent {
    private var declinedTitle: String?
    private var selectedTitle: String?
    private var page: (@MainActor () -> Bool)?
    private var active: UUID?
    private(set) var route: UUID?

    func suspend() {
        active = nil
        route = nil
        page = nil
    }

    func select(_ title: String?) -> Bool {
        suspend()
        // Briefly returning to browse during a source switch preserves this viewer's override.
        selectedTitle = title
        if let title, title != declinedTitle { declinedTitle = nil }
        return title != nil && title == declinedTitle
    }

    func reset() {
        suspend()
        selectedTitle = nil
        declinedTitle = nil
    }

    func decline(_ title: String) {
        suspend()
        declinedTitle = title
    }

    func open(_ title: String, current: @escaping @MainActor () -> Bool) {
        guard title == selectedTitle, title != declinedTitle else { return }
        active = nil
        route = UUID()
        page = current
    }

    func allows(_ id: UUID) -> Bool { route == id && page?() == true }

    func begin(_ title: String, automatic route: UUID?, current: @escaping @MainActor () -> Bool) -> WatchPartySourceLaunch? {
        guard title == selectedTitle, title != declinedTitle, current() else { return nil }
        let page = self.page
        if let route, !allows(route) { return nil }
        self.route = nil // a grant from one Open title tap can start only once
        self.page = nil
        let id = UUID()
        active = id
        return .init(automatic: route != nil, current: { [weak self] in
            self?.active == id && (route == nil || page?() == true) && current()
        })
    }
}

/// Only the page actually presented for the viewer's Open title action may count down.
/// Existing or hidden detail screens for the identical video have no such grant.
enum WatchPartyPage: Equatable {
    case apple(UUID)
    case tv(Date)
}

private struct WatchPartyPageKey: EnvironmentKey {
    static let defaultValue: WatchPartyPage? = nil
}

extension EnvironmentValues {
    var watchPartyPage: WatchPartyPage? {
        get { self[WatchPartyPageKey.self] }
        set { self[WatchPartyPageKey.self] = newValue }
    }
}

/// Only an accepted load may control playback. Source and episode epochs distinguish
/// A → B → A even when a player reuses a controller and the title string is unchanged.
struct WatchPartyPlayerLoad: Equatable {
    let target: PlaybackMutationTarget
    let load: PlayerLoadToken
    let session: String
    let video: String
    let source: Int
    let episode: Int
    let native: Bool
}

/// Mounted once by the app shell. The proved room survives sheets and player replacements.
/// A different signed-in viewer, a new profile epoch or a withdrawn PIN grant always retires it.
@MainActor
final class WatchPartyLobby: ObservableObject {
    static let shared = WatchPartyLobby()

    @Published private(set) var eligible = false
    @Published private(set) var connected = false
    @Published private(set) var model: WatchPartyPanelModel?
    @Published private(set) var chatTicket: UUID?
    @Published private(set) var chatExpanded = true
    private var viewer: VortXWatchPartyAuthSnapshot?
    private var connection: AnyCancellable?
    private var phase: ScenePhase = .inactive
    var foreground: Bool { phase == .active }
    let sources = WatchPartySources()
    private var revokePage: (() -> Void)?
    private var lastPartyPage: WatchPartyPage?

    /// Ordinary Best source preferences must never race a guest countdown on this page.
    /// Keep the identity even after an override so a remount cannot restart autoplay.
    func isPartyPage(_ page: WatchPartyPage?) -> Bool { page != nil && page == lastPartyPage }

    func openTitle(_ expected: WatchPartyPanelModel.RoomState) -> Bool {
        guard phase == .active, let model, !model.isHost, model.canUseRoom,
              expected == model.roomState, let card = expected.selection,
              let target = WatchPartyCatalog.target(card, token: expected.mediaID),
              let text = target.link.appURLString(scheme: TopShelfSnapshot.urlScheme),
              let url = URL(string: text) else { return false }
        #if os(tvOS)
        let router = DeepLinkRouter.shared
        router.handle(url, applyInfuseImmediately: false)
        guard let parked = router.detailTarget, parked.id == card.id, parked.type == card.type else { return false }
        lastPartyPage = .tv(parked.parkedAt)
        sources.arm(expected.mediaID, on: .tv(parked.parkedAt)) { router.detailTarget == parked }
        revokePage = { if router.detailTarget == parked { router.detailTarget = nil } }
        #else
        let inbox = VortXLinkInbox.shared
        guard inbox.receive(url), let parked = inbox.parked, parked.link == target.link else { return false }
        lastPartyPage = .apple(parked.id)
        sources.arm(expected.mediaID, on: .apple(parked.id)) { inbox.parked == parked }
        revokePage = { inbox.revokeParty(parked) }
        #endif
        return true
    }

    func scene(_ phase: ScenePhase) {
        self.phase = phase
        model?.setChatForeground(phase == .active)
        if phase != .active {
            model?.stopPhonePairing()
            sources.suspend()
        }
        if phase == .background { retire() }
        refresh()
        if phase == .active { sources.update(model) }
    }

    private func authentication() -> VortXWatchPartyAuthSnapshot? {
        guard phase != .background, WatchPartyPanelModel.eligibleViewer,
              ProfileStore.shared.pickerPresentation().pinChallenge == nil,
              let current = VortXSyncManager.shared.captureWatchPartyAuth(),
              VortXSyncManager.shared.isCurrentWatchPartyAuth(current),
              current.profileID == ProfileStore.shared.activeID else { return nil }
        return current
    }

    func refresh() {
        let auth = authentication()
        if viewer != auth || model?.profileIsCurrent == false { retire() }
        let visible = auth != nil && (foreground || eligible)
        if eligible != visible { eligible = visible }
    }

    // Visibility belongs to this chat grant, independent of mute and of the player.
    // Only a grant change (never an incoming line) can reopen a hidden sidebar.
    private func setChatTicket(_ ticket: UUID?) {
        guard ticket != chatTicket else { return }
        chatTicket = ticket
        chatExpanded = true
    }

    private var activeChatTicket: UUID? {
        guard let chatTicket, foreground, eligible, connected, WatchPartyPreference.enabled,
              let model, model.canUseRoom, model.preview == nil, !model.isPairingChatPhone,
              let chat = model.visibleChat, chat.mode == .on, chat.ticket == chatTicket else { return nil }
        return chatTicket
    }

    func playerChatTicket(for owner: UUID, model: WatchPartyPanelModel?) -> UUID? {
        guard let model, model === self.model, model.owns(owner) else { return nil }
        return activeChatTicket
    }

    func toggleChat(_ ticket: UUID) {
        guard ticket == activeChatTicket else { return }
        chatExpanded.toggle()
    }

    func retire() {
        setChatTicket(nil)
        let previous = model
        guard previous != nil else { return }
        connection = nil
        viewer = nil
        model = nil
        connected = false
        sources.reset()
        revokePage?(); revokePage = nil
        previous?.cancelAndDisconnect()
    }

    /// One source of truth for Home, details, iPhone, iPad, Mac and Apple TV playback.
    func open() -> WatchPartyPanelModel? {
        refresh()
        guard foreground, eligible, let auth = authentication() else { return nil }
        if let model { return model }
        let fence = WatchPartyOperationFence()
        let allowed = WatchPartyPanelModel.inviteAdmission()
        #if os(tvOS)
        let writable = false
        #else
        let writable = true
        #endif
        let room = WatchPartyPanelModel(chatWritable: writable,
            currentAuth: { [weak self] in
                guard let self, self.viewer == auth, self.authentication() == auth else { return nil }
                return auth
            },
            inviteAllowed: allowed, ownerGeneration: { fence.current }, ownerWillReconnect: { fence.advance() })
        viewer = auth
        model = room
        room.onEvent = { DiagnosticsLog.log("watchparty", $0.rawValue) }
        room.onChatTicket = { [weak self, weak room] ticket in
            guard let self, let room, self.model === room else { return }
            self.setChatTicket(ticket)
        }
        room.setChatForeground(phase == .active)
        connection = room.$connected.removeDuplicates().sink { [weak self, weak room] value in
            guard let self, let room, self.model === room else { return }
            self.connected = value
            if !value {
                self.setChatTicket(nil)
                self.sources.reset()
                self.revokePage?()
                self.revokePage = nil
            }
        }
        room.onRoomState = { [weak self, weak room] _ in
            guard let self, let room, self.model === room, self.phase == .active else { return }
            self.sources.update(room)
        }
        return room
    }
}

/// This choice belongs to this installation. It never bypasses build, server or profile policy.
enum WatchPartyPreference {
    static let key = "vortx.watchParty.enabled"
    static let changed = Notification.Name("vortx.watchParty.preferenceChanged")
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    @MainActor static func set(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
        if !enabled {
            _ = WatchPartyPendingInvite.shared.take(for: nil)
            WatchPartyLobby.shared.retire()
        }
        WatchPartyLobby.shared.refresh()
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

struct WatchPartySettingsToggle: View {
    @AppStorage(WatchPartyPreference.key) private var enabled = true

    var body: some View {
        Toggle("Watch Party", isOn: Binding(get: { enabled }, set: { WatchPartyPreference.set($0) }))
        Text("Turning this off leaves the party on this device, hides its controls and stops invitations from opening.")
            #if os(tvOS)
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #else
            .font(.caption).foregroundStyle(.secondary)
            #endif
    }
}

struct WatchPartyLifetime: ViewModifier {
    @Environment(\.scenePhase) private var phase
    private let lobby = WatchPartyLobby.shared

    func body(content: Content) -> some View {
        content
            .onAppear { lobby.scene(phase) }
            .onValueChange(of: phase) { lobby.scene($0) }
            .onReceive(ProfileStore.shared.$activeID.removeDuplicates().dropFirst()) { _ in lobby.retire() }
            .onReceive(ProfileStore.shared.$activeID.receive(on: DispatchQueue.main)) { _ in lobby.refresh() }
            .onReceive(ProfileStore.shared.$profiles.dropFirst().receive(on: DispatchQueue.main)) { _ in lobby.refresh() }
            .onReceive(ProfileStore.shared.$pickedThisLaunch.dropFirst().receive(on: DispatchQueue.main)) { _ in lobby.refresh() }
            .onReceive(VortXSyncManager.shared.$account.map { $0?.id }.removeDuplicates().receive(on: DispatchQueue.main)) { _ in lobby.refresh() }
            .onReceive(VortXSyncManager.shared.$isSignedIn.removeDuplicates().receive(on: DispatchQueue.main)) { _ in lobby.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: RemoteConfig.didInstall)) { _ in lobby.refresh() }
    }
}

/// Public catalog data only. A peer cannot supply a URL, add-on, query, artwork host, or player metadata.
enum WatchPartyCatalog {
    typealias Selection = WatchPartyWire.Selection

    @MainActor static func target(_ card: Selection, token: String) -> (link: VortXLink, videoID: String)? {
        guard card.valid, VortXLink.titleShareURL(type: card.type, id: card.id) != nil else { return nil }
        let episode: VortXLink.Episode?
        let video: String
        if card.type == "series" {
            guard (0...VortXLink.maxSeason).contains(card.season), (1...VortXLink.maxEpisode).contains(card.episode) else { return nil }
            episode = .init(season: card.season, episode: card.episode)
            video = "\(card.id):\(card.season):\(card.episode)"
        } else {
            guard card.type == "movie", card.season == 0, card.episode == 0 else { return nil }
            episode = nil
            video = card.id
        }
        guard WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: video) == token else { return nil }
        return (.init(type: card.type, id: card.id, episode: episode), video)
    }

    static func poster(_ input: String?) -> String {
        guard let input, input.utf8.count <= 512 else { return "" }
        if Selection.posterPath(input) { return input }
        guard let parts = URLComponents(string: input), parts.scheme == "https", parts.host == "image.tmdb.org",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.hasPrefix("/t/p/"), let last = parts.percentEncodedPath.split(separator: "/").last
        else { return "" }
        let path = "/" + last
        return Selection.posterPath(path) ? path : ""
    }

    static func artwork(_ card: Selection) -> URL? {
        if Selection.posterPath(card.poster) {
            return URL(string: "https://image.tmdb.org/t/p/w342" + card.poster)
        }
        guard card.id.range(of: #"\Att[0-9]{5,12}\z"#, options: .regularExpression) != nil else { return nil }
        return URL(string: ListImport.metahubPoster(card.id))
    }

    @MainActor static func card(_ meta: PlaybackMeta, overview: String?, artwork: String? = nil, stream: CoreStream? = nil) -> Selection? {
        guard VortXLink.titleShareURL(type: meta.type, id: meta.libraryId) != nil,
              let token = WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: meta.videoId) else { return nil }
        let safeTitle = Selection.publicTitle(meta.name) ?? ""
        let title = safeTitle.isEmpty ? (meta.type == "series" ? "Series" : "Movie") : safeTitle
        var card = Selection(type: meta.type, id: meta.libraryId, title: title,
            overview: Selection.literal(overview ?? "", limit: 1_400) ?? "", poster: poster(artwork ?? meta.poster),
            season: meta.season ?? 0, episode: meta.episode ?? 0)
        guard target(card, token: token) != nil else { return nil }
        if let stream { card.match = match(stream, token: token, episode: meta.type == "series") }
        return card
    }

    /// Only a direct, already playable file is eligible for a countdown. No resolver,
    /// personal server, signed request, plugin, torrent or manifest can start this way.
    static func directMedia(_ stream: CoreStream, episode: Bool) -> URL? {
        guard !stream.isTorrent, !stream.isUsenet, stream.infoHash == nil, stream.vortxProvider == nil,
              stream.mediaServerPlaybackURL == nil, stream.mediaServerSelectionID == nil,
              stream.mediaServerLinkedFile != true, stream.externalUrl == nil, stream.ytId == nil,
              stream.behaviorHints?.notWebReady != true, stream.behaviorHints?.proxyHeaders == nil,
              stream.sources == nil, stream.servers == nil, stream.nzbUrls == nil, stream.nzbUrl == nil,
              let raw = stream.url, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host, SourceIndexContract.isPublicPooledHost(host),
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              ["mp4", "m4v", "mov", "mkv", "webm"].contains(url.pathExtension.lowercased()),
              stream.playableURL(isEpisode: episode) == url else { return nil }
        return url
    }

    static func match(_ stream: CoreStream, token: String, episode: Bool) -> String? {
        guard stream.vortxProvider == nil, stream.mediaServerPlaybackURL == nil, stream.mediaServerSelectionID == nil,
              stream.mediaServerLinkedFile != true, !stream.isUsenet, stream.externalUrl == nil, stream.ytId == nil,
              stream.servers == nil, stream.nzbUrls == nil, stream.nzbUrl == nil else { return nil }
        if stream.isTorrent {
            guard !PlaybackSettings.directLinksOnly, !PlaybackSettings.torrentsDisabled,
                  stream.fileIdx != nil, stream.playableURL(isEpisode: episode) != nil else { return nil }
        } else {
            guard let raw = stream.url, let url = URLComponents(string: raw), url.scheme?.lowercased() == "https",
                  let host = url.host, SourceIndexContract.isPublicPooledHost(host),
                  url.user == nil, url.password == nil,
                  stream.playableURL(isEpisode: episode) != nil else { return nil }
        }
        return WatchPartySourceMatch.token(titleToken: token,
            videoHash: stream.behaviorHints?.videoHash, videoSize: stream.behaviorHints?.videoSize,
            infoHash: stream.infoHash, fileIdx: stream.fileIdx, filename: stream.behaviorHints?.filename)
    }
}

/// Guests search only their own enabled, public add-on registry. Never run a provider script,
/// call a resolver, buy a transfer, or occupy the shared detail slot just because a host chose a film.
@MainActor
final class WatchPartySources: ObservableObject {
    enum Phase: Equatable { case idle, searching, ready, matched, manual }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var revision = UUID()
    private(set) var token: String?
    private(set) var hint: String?
    private var lookup: Task<Void, Never>?
    private var lookupID = UUID()
    let intent = WatchPartyGuestIntent()
    private var openedPage: WatchPartyPage?
    private var counts: [String: Int]?
    private var lastSearch: TimeInterval?
    private var registryCurrent: (@MainActor () -> Bool)?

    func suspend() {
        intent.suspend()
        openedPage = nil
        lookupID = UUID()
        lookup?.cancel()
        lookup = nil
        counts = nil
        registryCurrent = nil
        if phase != .manual { phase = .idle }
        revision = UUID()
    }

    func reset() {
        intent.reset()
        clearLookup()
    }

    private func clearLookup() {
        suspend()
        token = nil
        hint = nil
        phase = .idle
    }

    func arm(_ title: String, on page: WatchPartyPage, current: @escaping @MainActor () -> Bool) {
        guard token == title, phase != .manual, phase != .idle else { return }
        openedPage = page
        intent.open(title, current: current)
        revision = UUID()
    }

    func manualPick(videoID: String?) {
        guard let token, let videoID, WatchPartyWire.playbackToken(videoID) == token else { return }
        chooseAnother()
    }

    func chooseAnother() {
        guard let token else { return }
        intent.decline(token)
        suspend()
        phase = .manual
    }

    func update(_ room: WatchPartyPanelModel?) {
        guard let room, room.canUseRoom, !room.isHost, let state = room.roomState,
              let card = state.selection, let target = WatchPartyCatalog.target(card, token: state.mediaID) else {
            if token != nil { clearLookup() }
            return
        }
        if state.mediaID != token {
            clearLookup()
            token = state.mediaID
            if intent.select(state.mediaID) { phase = .manual }
        }
        guard phase != .manual else { return }
        if hint != card.match {
            if hint != nil { intent.suspend() }
            hint = card.match
            revision = UUID()
        }
        if let counts, registryCurrent?() == true {
            phase = hint.flatMap { counts[$0] } == 1 ? .matched : .ready
            return
        }
        guard lookup == nil else { return }
        let disabled = ProfileStore.activeDisabledAddons()
        guard let registry = CoreBridge.shared.captureNativeEpisodeSourceRegistry(),
              let inventory = try? JSONDecoder().decode(EpisodeSourceInventory.self, from: registry.data) else {
            phase = .ready
            return
        }
        let providers = inventory.providers(seriesID: nil, videoID: target.videoID, mediaType: card.type)
            .filter { !disabled.contains(ProfileAddonPreferencesPolicy.identity($0.source.base)) && $0.streamID == target.videoID }
        let id = UUID()
        lookupID = id
        registryCurrent = { registry.isCurrent() && disabled == ProfileStore.activeDisabledAddons() }
        phase = .searching
        let delay = max(0, (lastSearch ?? -10) + 2 - ProcessInfo.processInfo.systemUptime)
        lookup = Task { @MainActor [weak self, weak room] in
            defer {
                if let self, self.lookupID == id {
                    self.lookup = nil
                    if self.phase == .searching { self.phase = .ready }
                }
            }
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, self?.lookupID == id, self?.registryCurrent?() == true,
                  room?.canUseRoom == true, room?.roomState?.mediaID == state.mediaID else { return }
            self?.lastSearch = ProcessInfo.processInfo.systemUptime
            let result = await Self.search(providers, type: card.type, video: target.videoID,
                                           token: state.mediaID, current: { [weak self, weak room] in
                self?.lookupID == id && self?.registryCurrent?() == true && room?.canUseRoom == true &&
                    room?.roomState?.mediaID == state.mediaID
            })
            guard !Task.isCancelled, let self, self.lookupID == id, self.token == state.mediaID,
                  self.registryCurrent?() == true, room?.canUseRoom == true else { return }
            self.counts = result
            self.phase = self.hint.flatMap { result[$0] } == 1 ? .matched : .ready
        }
    }

    private nonisolated static func search(_ providers: [EpisodeSourceProvider], type: String, video: String,
                                           token: String, current: @escaping @MainActor @Sendable () -> Bool) async -> [String: Int] {
        let groups = await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: video, wantedAddon: nil,
            deadline: ProcessInfo.processInfo.systemUptime + NextEpisodePreparationBudget.addonFetchBudget,
            fetch: { source, id, timeout in
                struct Envelope: Decodable { let streams: [CoreStream] }
                guard !Task.isCancelled, await current(), id == video,
                      let url = EpisodeSourceCollection.resourceURL(base: source.base, resource: "stream", id: id, mediaType: type),
                      url.scheme?.lowercased() == "https", let response = try? await AddonURLGuard.fetch(url,
                        context: .xperienceCatalog, access: .publicNetwork, timeout: timeout),
                      !Task.isCancelled, await current(),
                      let data = try? JSONDecoder().decode(Envelope.self, from: response.data) else { return .failed }
                return .answered(statusCode: 200, group: .init(id: source.base, addon: source.name, streams: data.streams))
            })
        var counts = [String: Int]()
        for group in groups {
            for stream in group.streams {
                guard !Task.isCancelled else { return [:] }
                if let match = WatchPartyCatalog.match(stream, token: token, episode: type == "series") {
                    counts[match, default: 0] += 1
                }
            }
        }
        return counts
    }

    func canCountDown(on page: WatchPartyPage?) -> Bool {
        page != nil && page == openedPage && phase == .matched && registryCurrent?() == true && !FullscreenPlaybackGate.shared.playerActive
    }

    func canSuggest(_ meta: PlaybackMeta) -> Bool {
        guard WatchPartyLobby.shared.foreground, phase != .manual, phase != .idle, let hint, let token,
              !FullscreenPlaybackGate.shared.playerActive,
              let room = WatchPartyLobby.shared.model, room.canUseRoom, !room.isHost,
              let state = room.roomState, state.mediaID == token, let card = state.selection,
              card.id == meta.libraryId, card.type == meta.type, card.match == hint,
              WatchPartyCatalog.target(card, token: token)?.videoID == meta.videoId else { return false }
        return true
    }
}

/// The shell keeps this affordance available while the viewer changes tabs. Detail buttons
/// announce a title only when explicitly tapped or when the viewer starts hosting from it.
struct WatchPartyEntry: View {
    var meta: PlaybackMeta? = nil
    var overview: String? = nil
    var artwork: String? = nil
    var onInteraction: () -> Void = {}
    #if os(tvOS) || os(iOS)
    var activation: UUID? = nil
    #endif
    @ObservedObject private var lobby = WatchPartyLobby.shared
    @ObservedObject private var pending = WatchPartyPendingInvite.shared
    private struct Panel: Identifiable {
        let id = UUID()
        let room: WatchPartyPanelModel
        let choice: (WatchPartyWire.Selection, String)?
    }

    @State private var panel: Panel?

    // A new entry may open an existing room without a second model publication.
    // Deliver the room with the presentation and handle swipe dismissal before dropping it.
    private var panelBinding: Binding<Panel?> {
        Binding(get: { panel }, set: { if $0 == nil { close() } })
    }

    private func open(announce: Bool) {
        guard panel == nil, let model = lobby.open() else { return }
        if announce { onInteraction() }
        var choice: (WatchPartyWire.Selection, String)?
        if announce, let meta, let card = WatchPartyCatalog.card(meta, overview: overview, artwork: artwork),
           let token = WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: meta.videoId) {
            choice = (card, token)
            if model.isHost { model.choose(card, mediaID: token) }
        }
        panel = Panel(room: model, choice: choice)
    }

    private func close() {
        guard let current = panel else { return }
        panel = nil
        current.room.closePanel()
    }

    private var entryButton: some View {
        Button { open(announce: true) } label: {
            let choose = meta != nil && lobby.connected && lobby.model?.isHost == true
            Label(choose ? "Choose for party" : "Watch Party", systemImage: "person.2.fill")
        }
        .buttonStyle(ChipButtonStyle(selected: lobby.connected, profileTinted: true, overArtwork: meta == nil))
        .accessibilityHint("Start or join a party, or return to your room")
    }

    var body: some View {
        Group {
            if lobby.eligible {
                #if os(tvOS) || os(iOS)
                if activation != nil {
                    // Home owns the visible action. Keep invite handling outside its scrolling content.
                    Color.clear.frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
                } else {
                    entryButton
                }
                #else
                entryButton
                #endif
            }
        }
        #if os(tvOS) || os(iOS)
        .onValueChange(of: activation) { value in
            if value != nil, lobby.eligible { open(announce: true) }
        }
        #endif
        .onValueChange(of: pending.revision) { _ in
            if meta == nil && pending.hasInvite { open(announce: false) }
        }
        .onAppear { if meta == nil && pending.hasInvite { open(announce: false) } }
        .onValueChange(of: lobby.eligible) { eligible in
            if eligible, meta == nil, pending.hasInvite { open(announce: false) }
        }
        .onValueChange(of: lobby.connected) { connected in
            guard connected, let panel, panel.room === lobby.model, panel.room.isHost,
                  let choice = panel.choice else { return }
            panel.room.choose(choice.0, mediaID: choice.1)
        }
        .onValueChange(of: lobby.model.map(ObjectIdentifier.init)) { _ in
            if let panel, panel.room !== lobby.model { close() }
        }
        #if os(tvOS)
        .fullScreenCover(item: panelBinding) { item in
            TVWatchPartyRoomPresentation(model: item.room, onClose: close)
        }
        #else
        .sheet(item: panelBinding) { item in
            ScrollView {
                WatchPartyRoomPanel(model: item.room, onClose: close)
            }
            #if os(macOS)
            .modifier(MacWatchPartySheet())
            #else
            .presentationDragIndicator(.visible)
            .vortxDialogSurface()
            #endif
        }
        #endif
    }
}

#if !os(tvOS)
struct WatchPartyShellBar: View {
    @ObservedObject private var lobby = WatchPartyLobby.shared

    var body: some View {
        #if os(macOS)
        HStack(spacing: Theme.Space.sm) {
            WatchPartyEntry().fixedSize()
            if lobby.connected, let room = lobby.model {
                WatchPartyShellStatus(model: room)
                    .frame(maxWidth: 160, alignment: .leading)
            }
        }
        #elseif os(iOS)
        WatchPartyBrowseButton()
        #endif
    }
}
#endif

#if os(iOS)
private enum WatchPartyActivationKey: EnvironmentKey {
    static let defaultValue: Binding<UUID>? = nil
}

extension EnvironmentValues {
    var watchPartyActivation: Binding<UUID>? {
        get { self[WatchPartyActivationKey.self] }
        set { self[WatchPartyActivationKey.self] = newValue }
    }
}

struct WatchPartyBrowseButton: View {
    var iconOnly = false
    @Environment(\.watchPartyActivation) private var activation
    @ObservedObject private var lobby = WatchPartyLobby.shared

    var body: some View {
        if lobby.eligible, let activation {
            let button = Button { activation.wrappedValue = UUID() } label: {
                if iconOnly {
                    Image(systemName: "person.2.fill")
                        .frame(width: 44, height: 44)
                        .vortxNavigationDisc()
                        .overlay(alignment: .topTrailing) {
                            if lobby.connected {
                                Circle().fill(Theme.Palette.accent).frame(width: 7, height: 7).padding(5)
                            }
                        }
                } else {
                    ViewThatFits(in: .horizontal) {
                        Label("Watch Party", systemImage: "person.2.fill")
                            .font(.subheadline.weight(.semibold))
                            .fixedSize()
                        Image(systemName: "person.2.fill")
                    }
                    .frame(minHeight: 24)
                }
            }
            .accessibilityLabel("Watch Party")
            .accessibilityHint(lobby.connected ? "Return to your room" : "Start or join a party")
            if iconOnly {
                button.buttonStyle(.plain)
            } else {
                button.buttonStyle(ChipButtonStyle(selected: lobby.connected, profileTinted: true, overArtwork: true))
            }
        }
    }
}
#endif

#if os(iOS)
struct WatchPartyBrowseStatus: View {
    @ObservedObject private var lobby = WatchPartyLobby.shared

    var body: some View {
        if lobby.eligible, lobby.connected, let room = lobby.model {
            WatchPartyShellStatus(model: room)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.bottom, Theme.Space.xs)
        }
    }
}
#endif

struct WatchPartyShellStatus: View {
    @ObservedObject var model: WatchPartyPanelModel
    private var status: String {
        let activity: String
        switch model.roomState?.action {
        case "select": activity = model.isHost ? "Choose a source" : "Host is choosing a source"
        case "watching": activity = "Now watching"
        default: return model.isHost ? "Choose a film or episode" : "Host is choosing what to watch"
        }
        guard let title = model.roomState?.selection?.title, !title.isEmpty else { return activity }
        return "\(activity) · \(title)"
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: model.visibleChat?.mode == .on ? "bubble.left.and.bubble.right.fill" : "person.2.fill")
                .foregroundStyle(Theme.Palette.accent)
            Text(verbatim: status).font(.callout.weight(.medium)).lineLimit(2)
        }
        .privacySensitive()
    }
}

struct WatchPartySelectionCard: View {
    @ObservedObject var model: WatchPartyPanelModel
    let onClose: () -> Void
    var onOpenTitle: (() -> Void)?
    var onChooseSource: (() -> Void)?
    @ObservedObject private var sources = WatchPartyLobby.shared.sources

    var body: some View {
        let state = model.roomState
        VStack(alignment: .leading, spacing: 12) {
            if !model.isHost {
                if state == nil || state?.action == "browse" {
                    Text("Host is choosing what to watch").font(PartyPanelStyle.heading)
                    Text("You can keep chatting while you wait.").foregroundStyle(PartyPanelStyle.secondary)
                } else {
                    Text(state?.action == "select" ? "Host is choosing a source" : "Now watching").font(PartyPanelStyle.heading)
                }
            }
            if let state, let card = state.selection {
                #if os(tvOS)
                HStack(alignment: .top, spacing: 36) {
                    media(card).frame(maxWidth: .infinity, alignment: .leading)
                    if !model.isHost {
                        VStack(alignment: .leading, spacing: 12) {
                            guestActions(card, state: state)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 432, alignment: .leading)
                    }
                }
                #else
                media(card)
                guestActions(card, state: state)
                #endif
            } else if !model.isHost, state?.action == "watching" {
                Text("Open the same film or episode on this device to follow along.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isHost {
                if state?.action == "select" {
                    Text("Your guests can see this title. Choose a source to start.")
                        .font(PartyPanelStyle.detail)
                    Button("Choose a different title") { model.browse(); onClose() }
                } else if !model.hasPlayer {
                    Text("Browse privately. Guests see a title only when you choose it for the party or play it.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Browse titles", action: onClose)
                } else {
                    Text("You control playback for everyone.")
                }
            }
        }
    }

    private func media(_ card: WatchPartyWire.Selection) -> some View {
        HStack(alignment: .top, spacing: 14) {
            AsyncImage(url: WatchPartyCatalog.artwork(card)) { result in
                if let image = result.image { image.resizable().scaledToFill() }
                else { Image(systemName: "film").frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            #if os(tvOS)
            .frame(width: 128, height: 192)
            #else
            .frame(width: 78, height: 117)
            #endif
            .background(Theme.Palette.textPrimary.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: card.title)
                    #if os(tvOS)
                    .font(Theme.Typography.sectionTitle).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    #else
                    .font(.headline).lineLimit(3)
                    #endif
                if card.type == "series", card.episode > 0 {
                    Text("Season \(card.season) · Episode \(card.episode)")
                        #if os(tvOS)
                        .font(Theme.Typography.cardTitle)
                        #else
                        .font(.subheadline)
                        #endif
                }
                if !card.overview.isEmpty {
                    Text(verbatim: card.overview)
                        .font(PartyPanelStyle.detail)
                        .foregroundStyle(PartyPanelStyle.secondary)
                        #if os(tvOS)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        #else
                        .lineLimit(3)
                        #endif
                }
            }
        }.privacySensitive()
    }

    @ViewBuilder
    private func guestActions(_ card: WatchPartyWire.Selection, state: WatchPartyPanelModel.RoomState) -> some View {
        if !model.isHost && !model.isFollowing && WatchPartyCatalog.target(card, token: state.mediaID) != nil {
            switch sources.phase {
            case .searching: ProgressView("Finding sources on this device…")
            case .matched: Text("A matching source is available on this device.")
            case .ready where card.match != nil: Text("No unique match yet. Choose a local source.")
            default: EmptyView()
            }
            if sources.phase != .manual {
                Text("Opening this title can start a matching direct source after a five-second countdown.")
                    .font(PartyPanelStyle.detail).foregroundStyle(PartyPanelStyle.secondary)
            }
            Button {
                guard WatchPartyLobby.shared.openTitle(state) else { return }
                onClose()
                onOpenTitle?()
            } label: { Label("Open title", systemImage: "play.rectangle") }
        }
        if !model.isHost && (model.isFollowing || sources.phase == .matched) {
            Button("Choose another source") {
                guard state == model.roomState, model.canUseRoom else { return }
                sources.chooseAnother()
                if model.isFollowing, let onChooseSource { onClose(); onChooseSource() }
                else if WatchPartyLobby.shared.openTitle(state) { onClose(); onOpenTitle?() }
            }
        }
    }
}

/// The proactive lookup is advisory. Only the local, settled detail list can offer a playable
/// source, and it checks the full source record and generation again on the viewer's tap.
struct WatchPartySourceChoice: View {
    let meta: PlaybackMeta
    @ObservedObject var list: SourceListModel
    let pin: ResolvedPin?
    let play: @MainActor (CoreStream, SourceOrigin, WatchPartySourceLaunch) async -> Void
    let chooseAnother: () -> Void
    @ObservedObject private var sources = WatchPartyLobby.shared.sources
    @State private var candidate: Choice?
    @State private var launchID: UUID?
    @State private var seconds: Int?
    @State private var viewport = WatchPartyChoiceVisibility()
    @Environment(\.isEnabled) private var enabled
    @Environment(\.watchPartyPage) private var page

    private struct Request: Equatable {
        let video: String
        let revision: UUID
        let receipt: SourceListModel.PlaybackReceipt
        let token: String
        let hint: String
    }
    private struct Choice {
        let request: Request
        let stream: CoreStream
        let origin: SourceOrigin
    }

    private var request: Request? {
        guard sources.canSuggest(meta), let token = sources.token, let hint = sources.hint,
              let receipt = list.playbackReceipt(pin: pin) else { return nil }
        return .init(video: meta.videoId, revision: sources.revision, receipt: receipt, token: token, hint: hint)
    }

    private func current(_ candidate: Choice) -> Bool {
        let expected = candidate.request
        return enabled && expected == request && list.playbackReceiptIsCurrent(expected.receipt, pin: pin)
            && SourceOrigin.current(for: candidate.stream, clicked: candidate.origin, groups: list.groups) == candidate.origin
            && WatchPartyCatalog.match(candidate.stream, token: expected.token, episode: meta.type == "series") == expected.hint
    }

    private func launch(_ choice: Choice, automatic route: UUID? = nil) async {
        guard launchID == nil, current(choice) else { return }
        let id = UUID()
        launchID = id
        seconds = nil
        defer { if launchID == id { launchID = nil } }
        guard let grant = sources.intent.begin(choice.request.token, automatic: route, current: {
            launchID == id && current(choice) && (route == nil || (sources.canCountDown(on: page) && viewport.isVisible))
        }), grant.isCurrent else { return }
        await play(choice.stream, choice.origin, grant)
    }

    private func countDown(_ choice: Choice) async {
        guard sources.canCountDown(on: page), let route = sources.intent.route, sources.intent.allows(route),
              let url = WatchPartyCatalog.directMedia(choice.stream, episode: meta.type == "series"),
              current(choice), await AddonURLGuard.validate(url, access: .publicNetwork) == nil else { return }
        for remaining in (0...5).reversed() {
            guard !Task.isCancelled, launchID == nil, current(choice), sources.canCountDown(on: page),
                  sources.intent.allows(route), viewport.isVisible else {
                if !Task.isCancelled { seconds = nil }
                return
            }
            if remaining == 0 { break }
            seconds = remaining
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
        seconds = nil
        await launch(choice, automatic: route)
    }

    var body: some View {
        let expected = request
        VStack(spacing: 0) {
            if let expected, let candidate, candidate.request == expected {
                VStack(alignment: .leading, spacing: 8) {
                    if let seconds {
                        Text("Playing the matching source in \(seconds) seconds…")
                            .font(.callout).monospacedDigit()
                            .accessibilityLabel("Playing in \(seconds) seconds")
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) { actions(candidate) }
                        VStack(alignment: .leading, spacing: 8) { actions(candidate) }
                    }
                }
                .background(WatchPartyChoiceProbe(witness: viewport).allowsHitTesting(false))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Watch Party source")
                .task(id: sources.canCountDown(on: page) ? expected : nil) { await countDown(candidate) }
                .onDisappear { launchID = nil; seconds = nil }
            } else if expected != nil {
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
        }
        .task(id: expected) {
            candidate = nil
            seconds = nil
            guard let expected else { return }
            let groups = list.groups
            let episode = meta.type == "series"
            let choice = await Self.unique(groups, token: expected.token, hint: expected.hint, episode: episode)
            guard !Task.isCancelled, expected == request, let choice else { return }
            candidate = .init(request: expected, stream: choice.0, origin: choice.1)
        }
    }

    @ViewBuilder private func actions(_ choice: Choice) -> some View {
        Button {
            Task { @MainActor in await launch(choice) }
        } label: {
            Label(launchID == nil ? "Play matching source" : "Preparing source…", systemImage: "person.2.fill")
                .lineLimit(2)
        }
        .buttonStyle(ChipButtonStyle(selected: true))
        .disabled(launchID != nil)
        Button("Choose another source") {
            guard choice.request == request else { return }
            launchID = nil
            seconds = nil
            sources.chooseAnother()
            chooseAnother()
        }
        .buttonStyle(ChipButtonStyle())
    }

    nonisolated static func unique(_ groups: [CoreStreamSourceGroup], token: String, hint: String,
                                   episode: Bool) async -> (CoreStream, SourceOrigin)? {
        var result: (CoreStream, SourceOrigin)?
        for group in groups {
            guard !Task.isCancelled else { return nil }
            let origin = SourceOrigin(id: group.id, addon: group.addon)
            guard origin.engineBase != nil else { continue }
            for stream in group.streams {
                guard !Task.isCancelled else { return nil }
                if WatchPartyCatalog.match(stream, token: token, episode: episode) == hint {
                    guard result == nil else { return nil }
                    result = (stream, origin)
                }
            }
        }
        return result
    }
}

/// Detail pages can stay mounted under another window, an inactive tab or a player.
/// A countdown is allowed only while its controls are actually in the visible viewport.
@MainActor
private final class WatchPartyChoiceVisibility {
    #if os(macOS)
    weak var view: NSView?
    var isVisible: Bool {
        guard let view, view.window?.isKeyWindow == true, !view.isHiddenOrHasHiddenAncestor,
              !view.bounds.isEmpty else { return false }
        return view.visibleRect.contains(view.bounds.insetBy(dx: 1, dy: 1))
    }
    #else
    weak var view: UIView?
    var isVisible: Bool {
        guard let view, let window = view.window, window.isKeyWindow, !view.bounds.isEmpty else { return false }
        let bounds = view.convert(view.bounds.insetBy(dx: 1, dy: 1), to: window)
        guard window.bounds.contains(bounds) else { return false }
        var ancestor: UIView? = view
        while let element = ancestor {
            if element.isHidden || element.alpha < 0.9 { return false }
            if element.clipsToBounds && !element.convert(element.bounds, to: window).contains(bounds) { return false }
            ancestor = element.superview
        }
        return true
    }
    #endif
}

#if os(macOS)
private struct WatchPartyChoiceProbe: NSViewRepresentable {
    let witness: WatchPartyChoiceVisibility
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { witness.view = view }
}
#else
private struct WatchPartyChoiceProbe: UIViewRepresentable {
    let witness: WatchPartyChoiceVisibility
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) { witness.view = view }
}
#endif
