import SwiftUI

/// A retained Recent or Previous action must still belong to the same unrestricted
/// viewer, provider and listing. Do not turn old, unverified IDs into new station names.
@MainActor struct LiveStationHistory {
    static var currentViewer: RecommendationFeedback.Viewer? {
        guard VortXSyncManager.shared.isSignedIn, !WatchPartyLobby.shared.connected else { return nil }
        return RecommendationFeedback.shared.viewer
    }

    private static var refused: (catalogue: UUID, region: String, keys: Set<String>)?
    static func refusals(_ catalogue: UUID, region: String) -> Set<String> {
        if let refused, refused.catalogue == catalogue, refused.region == region { return refused.keys }
        // A denial on any rail applies before the visible directory merges duplicates.
        let keys = LiveViewerLease.refusedChannels(in: CoreBridge.shared.liveBoardRows, region: region, single: true)
        refused = (catalogue, region, keys)
        return keys
    }

    static func allows(_ station: LiveGuideChannel, access: LiveStationAccess, denied: Set<String>) -> Bool {
        !denied.contains(station.key) && access.accepts(station) && access.permitsAlternative(station) &&
            CoreBridge.shared.addons.contains { $0.transportUrl.utf8.elementsEqual(station.addonBase.utf8) &&
                $0.liveAllowance?.permitsSinglePlayback != false }
    }

    private let viewer = currentViewer
    private let access = LiveStationAccess()
    private let binding = LiveTVPreferences.shared.binding
    private let region = LiveViewerLease.region

    var keys: [String] {
        let live = LiveTVPreferences.shared
        guard let viewer, live.remembersStations, !live.recents.isEmpty,
              viewer == Self.currentViewer, region == LiveViewerLease.region,
              access.allowsAlternatives, let catalogue = access.catalogue,
              let book = live.stationBook(stamp: viewer.stamp, binding: binding, current: { Self.currentViewer == viewer })
        else { return [] }
        let denied = Self.refusals(catalogue.id, region: region)
        var visible: [String: LiveGuideChannel] = [:]
        for key in live.recents {
            guard let station = catalogue.visible.byKey[key]?.channel,
                  Self.allows(station, access: access, denied: denied) else { continue }
            visible[key] = station
        }
        return book.history(live.recents, visible: visible, current: access.isCurrent).map(\.key)
    }

    func permits(_ station: LiveGuideChannel, previous: Bool) -> Bool {
        (!previous || LiveTVPreferences.shared.previousKey == station.key) &&
            access.accepts(station) && keys.contains(station.key)
    }

    func action(_ open: @escaping (LiveStationBoard.Listing) -> Void,
                previous: Bool = false) -> (LiveStationBoard.Listing) -> Void {
        { item in if permits(item.channel, previous: previous) { open(item) } }
    }
}

/// One confirmed station and one player mount. Keep guide and source evidence in memory only.
@MainActor final class LiveStationSession: ObservableObject {
    let navigation: LiveChannelNavigation
    let load: PlayerLoadToken
    let source: Int
    let episode: Int
    private let engine: ObjectIdentifier
    private let viewer: RecommendationFeedback.Viewer
    private let access: LiveStationAccess
    private let binding: UUID
    private let catalogue: UUID
    private let authorization: LiveAlternativeAuthorization
    private let region: String
    private let denied: Set<String>
    @Published private(set) var settings = LiveStationSettings()
    @Published private(set) var recent: [LiveGuideChannel] = []
    private var restore = LiveStationRestore()
    @Published private var withdrawn = false
    var delayApplied = false

    var channel: LiveGuideChannel { navigation.steps.current }

    init?(navigation: LiveChannelNavigation?, player: AnyObject, load: PlayerLoadToken,
          source: Int, episode: Int, meta: PlaybackMeta?, stream: CoreStream?, initial: CoreStream?, url: URL?) {
        let access = LiveStationAccess()
        guard let navigation, let viewer = navigation.stationViewer, navigation.isCurrent,
              LiveTVPreferences.shared.ownsPlayback(navigation.visit), access.allowsAlternatives,
              let list = access.catalogue, let meta, let stream, stream == initial, let url,
              stream.url == url.absoluteString, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              !stream.isTorrent, !stream.isUsenet, stream.ytId == nil else { return nil }
        let station = navigation.steps.current
        guard station.isLinearStation, meta.type.utf8.elementsEqual(station.type.utf8),
              meta.libraryId.utf8.elementsEqual(station.id.utf8), meta.videoId.utf8.elementsEqual(station.id.utf8),
              LiveStationAiring.label(station.guideName) != nil else { return nil }
        self.navigation = navigation
        self.load = load
        self.source = source
        self.episode = episode
        engine = ObjectIdentifier(player)
        self.viewer = viewer
        self.access = access
        let live = LiveTVPreferences.shared
        binding = live.binding
        catalogue = list.id
        authorization = .init(revision: live.alternativeRevision, hidden: CatalogPrefsStore.hidden(),
                              disabled: ProfileStore.activeDisabledAddons())
        region = LiveViewerLease.region
        denied = LiveStationHistory.refusals(list.id, region: region)
        guard isCurrent else { return nil }
        if live.remembersStations { loadChoices() }
    }

    private func allowed(_ station: LiveGuideChannel) -> Bool {
        LiveStationHistory.allows(station, access: access, denied: denied)
    }

    var isCurrent: Bool {
        let live = LiveTVPreferences.shared
        return navigation.isCurrent && live.binding == binding && live.ownsPlayback(navigation.visit) &&
            LiveStationHistory.currentViewer == viewer && LiveViewerLease.region == region &&
            authorization.allows(access, backup: true) && access.catalogue?.id == catalogue && allowed(channel)
    }

    func matches(player: AnyObject?, load: PlayerLoadToken?, source: Int, episode: Int) -> Bool {
        guard let player else { return false }
        return self.load == load && self.source == source && self.episode == episode && engine == ObjectIdentifier(player)
    }

    private func loadChoices() {
        let live = LiveTVPreferences.shared
        guard let saved = live.noteStation(channel, stamp: viewer.stamp, binding: binding, current: { isCurrent }),
              let book = live.stationBook(stamp: viewer.stamp, binding: binding, current: { isCurrent }),
              let board = access.catalogue?.visible else { return }
        settings = saved
        var visible: [String: LiveGuideChannel] = [:]
        for key in live.recents {
            guard let station = board.byKey[key]?.channel, station.key == key,
                  LiveStationAiring.label(station.guideName) != nil, allowed(station) else { continue }
            visible[key] = station
        }
        recent = book.recent(live.recents, excluding: channel, visible: visible)
    }

    /// The guide owns visibility. This reads only the schedule supplied by the selected station at launch.
    func airing(at now: Date) -> LiveStationAiring {
        let schedule = !withdrawn && isCurrent && access.allowsSchedule(channel) ? navigation.schedule : nil
        return LiveStationAiring(channel, schedule: schedule, now: now)
    }

    func open(_ station: LiveGuideChannel, shown: LiveStationAiring, leave: () -> Void) -> Bool {
        let live = LiveTVPreferences.shared
        guard isCurrent else { return false }
        if shown.current != nil, navigation.schedule?.stillListed(on: channel) != true {
            withdrawn = true
            return false
        }
        return LiveStationAiring.switchChannel(current: {
            guard isCurrent, live.remembersStations, recent.contains(station), allowed(station),
                  live.recents.contains(station.key), airing(at: Date()) == shown,
                  let book = live.stationBook(stamp: viewer.stamp, binding: binding, current: { isCurrent })
            else { return false }
            return book.settings(for: station) != nil
        }, leave: leave) {
            navigation.selection.wrappedValue = LiveStationRoute(channel: station, primary: nil, authorization: authorization)
        }
    }

    var canRestore: Bool { isCurrent && LiveTVPreferences.shared.remembersStations }

    func audioChoice(tracks: [MPVTrack], manual: Bool, pending: String?) -> Int? {
        guard canRestore else { return nil }
        return restore.audio(settings, tracks: tracks, manual: manual, pending: pending)
    }

    @discardableResult
    func remember(_ change: LiveStationSettings.Change) -> Bool {
        let live = LiveTVPreferences.shared
        guard isCurrent, live.remembersStations else { return false }
        var next = settings
        next.update(change)
        guard live.saveStation(next, channel: channel, stamp: viewer.stamp, binding: binding, current: { isCurrent }) else { return false }
        settings = next
        if case .delay = change { delayApplied = true }
        return true
    }

    func setHistory(_ remember: Bool?) -> Bool {
        let live = LiveTVPreferences.shared
        guard isCurrent else { return false }
        let changed = remember.map {
            live.setStationHistory($0, stamp: viewer.stamp, binding: binding, current: { isCurrent })
        } ?? live.clearStationHistory(stamp: viewer.stamp, binding: binding, current: { isCurrent })
        guard changed, isCurrent else { return false }
        settings = .init()
        recent = []
        return true
    }
}

/// Only the presented panel observes the live guide clock. Focus changes never issue a guide or source request.
struct LiveStationHUD: View {
    @ObservedObject var station: LiveStationSession
    let current: () -> Bool
    let choose: (LiveGuideChannel, LiveStationAiring) -> Void
    let audio: (() -> Void)?
    let sync: (() -> Void)?
    let aspect: () -> Void
    let close: () -> Void
    let playPause: () -> Void
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @Environment(\.scenePhase) private var phase
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @FocusState private var focus: String?
    @State private var confirmClear = false
    @State private var failed = false

    private var valid: Bool { phase == .active && !hidden && current() && station.isCurrent }

    var body: some View {
        GeometryReader { bounds in
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.3).ignoresSafeArea()
                    #if !os(tvOS)
                    .onTapGesture(perform: close)
                    #endif
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(valid ? station.channel.guideName : String(localized: "Live TV"))
                                    .font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                                Spacer()
                                Button(action: close) {
                                    Image(systemName: "xmark.circle.fill").font(.title2).frame(minWidth: 44, minHeight: 44)
                                }
                                .accessibilityLabel(String(localized: "Close channel controls"))
                                #if !os(tvOS)
                                .keyboardShortcut(.cancelAction)
                                #endif
                                .focused($focus, equals: "close")
                            }
                            if valid {
                                let airing = station.airing(at: clock.date)
                                LiveStationProgrammeSummary(station: station.channel, airing: airing)
                                if live.remembersStations, !station.recent.isEmpty {
                                    Text("Recent channels").font(.subheadline.weight(.semibold))
                                    stationStrip(airing)
                                }
                                actions
                                if failed {
                                    Text("The channel settings could not be saved.").font(.callout)
                                }
                            } else {
                                Text("The channel list has changed. Open Live TV to choose a channel.")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.vertical, 14)
                    }
                    .frame(maxWidth: 1080, maxHeight: min(bounds.size.height, panelHeight))
                    .background(Color.black.opacity(0.94), in: RoundedRectangle(cornerRadius: 22))
                    .padding(.horizontal, 12)
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityAddTraits(.isModal)
        .onAppear { focus = station.recent.first?.key ?? "close" }
        .onValueChange(of: valid) { if !$0 { close() } }
        #if os(tvOS)
        .onExitCommand(perform: close)
        .onPlayPauseCommand { if valid { playPause() } }
        #endif
        .confirmationDialog("Clear channel history?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear history and settings", role: .destructive) {
                guard valid else { return }
                failed = !station.setHistory(nil)
                focus = "close"
            }
            Button("Clear and turn off", role: .destructive) {
                guard valid else { return }
                failed = !station.setHistory(false)
                focus = "close"
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears recent channels and saved channel settings for this profile on this device.")
        }
    }

    private var panelHeight: CGFloat {
        #if os(tvOS)
        return 660
        #else
        return live.remembersStations && !station.recent.isEmpty ? 350 : 250
        #endif
    }

    private func stationStrip(_ airing: LiveStationAiring) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(station.recent, id: \.key) { channel in
                        Button {
                            guard valid else { return }
                            choose(channel, airing)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(channel.guideName).font(.body.weight(.semibold)).lineLimit(1)
                                Label("Choose source", systemImage: "play.circle").font(.caption)
                            }
                            .frame(minWidth: 128, maxWidth: 270, minHeight: 50, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(String(localized: "Choose live source for \(channel.guideName)"))
                        .focused($focus, equals: channel.key)
                        .id(channel.key)
                    }
                }
                .padding(8)
            }
            .onValueChange(of: focus) { key in if let key { proxy.scrollTo(key, anchor: .center) } }
            #if os(macOS)
            .onMoveCommand { direction in
                guard let index = station.recent.firstIndex(where: { $0.key == focus }),
                      direction == .left || direction == .right else { return }
                let target = index + (direction == .left ? -1 : 1)
                if station.recent.indices.contains(target) { focus = station.recent[target].key }
            }
            #endif
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if let audio { Button("Audio") { if valid { audio() } } }
                    if let sync { Button("Sync") { if valid { sync() } } }
                    Button("Aspect ratio") { if valid { aspect() } }
                    if station.settings != .init() && live.remembersStations {
                        Button("Forget channel settings") {
                            if valid { failed = !station.remember(.forget) }
                        }
                    }
                }
                .buttonStyle(.bordered)
                .padding(6)
            }
            Button {
                guard valid else { return }
                if live.remembersStations { confirmClear = true }
                else { failed = !station.setHistory(true) }
            } label: {
                Label(live.remembersStations ? String(localized: "Clear or turn off channel history")
                      : String(localized: "Remember channels and settings"),
                      systemImage: live.remembersStations ? "trash" : "clock.arrow.circlepath")
                    .font(.callout).frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
        }
    }
}

struct LiveStationProgrammeSummary: View {
    let station: LiveGuideChannel
    let airing: LiveStationAiring

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let show = airing.current, let title = LiveStationAiring.label(show.guideTitle(on: station, category: nil)) {
                Text(String(localized: "Now \(title)")).font(.body.weight(.medium))
            }
            if let following = airing.next, let title = LiveStationAiring.label(following.guideTitle(on: station, category: nil)) {
                let time = following.start.formatted(date: .omitted, time: .shortened)
                Text(String(localized: "Next at \(time)  \(title)")).font(.callout)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
