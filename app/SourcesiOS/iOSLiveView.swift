import SwiftUI

/// Live TV: the engine's tv / channel / events catalogs (`CoreBridge.liveBoardRows`) rendered as
/// rows of square CHANNEL TILES, distinct from the 2:3 poster rails the rest of the app uses. Channel
/// art is a logo on a neutral card, not box-art, so a dedicated `ChannelTile` (not a forked poster
/// card) carries the right shape. Tapping a channel pushes the standard `iOSDetailView`, which now has
/// a Live branch (backdrop + name + source list + LIVE badge, no VOD chrome) and plays through the
/// player's live-tuned path. The TV guide (`iOSLiveGuideView`) shows the same channels against time.
///
/// Above the add-on rows sit the profile's own: Favourites (in the viewer’s chosen order) and Recent channels
/// (the last ten played), with a chip that flips back to the previous channel. A reminder that falls due shows
/// as a banner at the top. Touch and hold a channel (right click on a Mac) to add or remove the favourite.
///
/// Empty state: when no installed add-on exposes a live catalog there are no live rows, so the screen
/// nudges the user to the Add-ons tab rather than showing a blank surface.
struct iOSLiveView: View {
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @ObservedObject private var historyViewer = RecommendationFeedback.shared
    @ObservedObject private var historyParty = WatchPartyLobby.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    private struct Destination: Hashable {
        let item: FeaturedHeroItem
        let choice: LiveStationChoice
    }
    @State private var path: [Destination] = []

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                Color.clear.frame(height: 0).scrollToTopAnchor()   // re-tap Live tab -> scroll here
                if core.liveBoardRows.isEmpty {
                    if LiveStationPrivacy.current?.restrictsListings == true { LiveStationLockButton() }
                    LiveOnDemandLink()
                    emptyState
                } else if let board = LiveStationAccess().catalogue?.visible {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                        LiveReminderBanner(canWatch: { board.byKey[$0] != nil }, onWatch: watch)
                            .padding(.horizontal, Theme.Space.md)
                        chips(board)
                        if board.channels.isEmpty {
                            Text(LiveStationPrivacy.restrictsListings || LiveStationPrivacy.settingsLocked
                                    ? String(localized: "No channels are available. Main can review channel locks and playlist settings.")
                                    : String(localized: "All channels are hidden. Use Manage channels to show them again."))
                                .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                                .padding(.horizontal, Theme.Space.md)
                        }
                        let favourites = board.favourites(live.favourites)
                        if !favourites.isEmpty {
                            ChannelRail(title: String(localized: "Favourites"), items: favourites, onTap: handleTap)
                        }
                        let history = LiveStationHistory()
                        let recents = board.saved(history.keys)
                        if !recents.isEmpty {
                            ChannelRail(title: String(localized: "Recent channels"), items: recents, onTap: history.action(handleTap))
                        }
                        ForEach(board.rows) { row in
                            if !row.items.isEmpty {
                                ChannelRail(title: row.title, items: row.items, onTap: handleTap)
                            }
                        }
                    }
                    .padding(.vertical, Theme.Space.md)
                } else {
                    LiveStationRepairButton()
                    Text("The channel list has changed. Open Live TV to choose a channel.")
                        .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                        .padding(.horizontal, Theme.Space.md)
                }
            }
            // Re-tapping the active Live tab scrolls back to the top anchor, like every other tab.
            .scrollToTopOnBump(TabScrollKeys.live)
            .background(Theme.Palette.canvas.ignoresSafeArea())
            // navigationTitle bridges into the single shared window toolbar on macOS where every mounted
            // tab stamps its own title, crashing NSToolbar on duplicate inserts. So it is iOS-only.
            // glass-Browse: routed through the shared `stremioWordmarkTitle` helper (wordmark + the
            // VortXGlass top-bar tint) like every other tab, so Live matches the tab bar instead of
            // falling back to a bare, unglassed system nav bar.
            #if os(iOS)
            .stremioWordmarkTitle("Live TV", showsPhoneParty: path.isEmpty)
            #endif
            .navigationDestination(for: Destination.self) { destination in
                let item = destination.item
                LiveChannelPage(choice: destination.choice, title: item.name,
                                backdrop: item.backdrop, logo: item.logo)
            }
            // Live catalogs are usually ordered after an add-on's movie/series catalogs, so they fall
            // outside the Home board's default window. Widen the board so they hydrate here; re-run when
            // add-ons finish loading (their manifests arrive async, after the first appear).
            .onAppear { core.ensureLiveCatalogsLoaded() }
            .onValueChange(of: core.addons.count) { _ in core.ensureLiveCatalogsLoaded() }
        }
        // Re-tapping the active Live tab pops any pushed channel/event detail back to root (#125): the
        // shell bumps TabScrollKeys.live like every tab, but nothing here observed it, so a pushed live
        // detail (whose nav bar is hidden) left the tab with no way back short of relaunching the app.
        .popToRootOnBump(TabScrollKeys.live, path: $path)
        .liveTVProfileBinding()
    }

    /// The schedule view (every channel down the side, programmes across time) and the previous channel.
    private func chips(_ board: LiveStationBoard) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                NavigationLink {
                    iOSLiveGuideView(channels: board.channels, onOpen: openChannel)
                } label: {
                    Label("TV guide", systemImage: "calendar")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .disabled(board.channels.isEmpty)
                #if !CINEMA_UI_SMOKE_RENDERER
                LiveMultiviewButton()
                #endif
                LiveOnDemandLink()
                LiveChannelManagementButton()
                LiveStationTransferButton()
                #if !CINEMA_UI_SMOKE_RENDERER
                LiveRecordingsButton()
                #endif
                let history = LiveStationHistory()
                if let key = live.previousKey, history.keys.contains(key), let previous = board.byKey[key] {
                    let handleTap = history.action(self.handleTap, previous: true)
                    Button { handleTap(previous) } label: {
                        Label { Text("Previous: \(previous.channel.guideName)") } icon: { Image(systemName: "arrow.uturn.backward") }
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .accessibilityLabel(Text("Previous channel, \(previous.channel.guideName)"))
                }
            }
            .padding(.horizontal, Theme.Space.md)
        }
    }

    private var channelsByKey: [String: LiveStationBoard.Listing] {
        LiveStationAccess().catalogue?.visible.byKey ?? [:]
    }

    /// Open the channel's detail page (which engages the Live branch via its `type`). Unlike the
    /// poster surfaces there is no featured hero to pin to, so a tap always pushes detail.
    private var handleTap: (LiveStationBoard.Listing) -> Void {
        let access = LiveStationAccess()
        return { item in
            guard access.accepts(item.channel) else { return }
            path.append(Destination(item: .from(meta: item.meta),
                choice: LiveStationChoice(channel: item.channel, access: access)))
        }
    }

    private func watch(_ reminder: LiveReminder) {
        let channels = channelsByKey
        guard let meta = live.watchReminder(reminder, resolve: { channels[$0] }) else { return }
        handleTap(meta)
    }

    /// A guide programme opens its channel's live page, found in the same live rows the guide was built from.
    private func openChannel(_ channel: LiveGuideChannel) {
        guard let item = channelsByKey[channel.key], item.channel == channel else { return }
        handleTap(item)
    }

    // Route through the shared compat empty state for one consistent layout (#44). No CTA: switching
    // to the Add-ons tab is owned by the root shell, so this stays a nudge rather than a button.
    private var emptyState: some View {
        ContentUnavailableViewCompat(title: "No Live TV add-ons installed",
            systemImage: "dot.radiowaves.left.and.right",
            message: "Install an add-on that provides live TV, channels, or events in the Add-ons tab and its channels will show up here.")
            .frame(minHeight: 420)
    }
}

#if os(macOS)
enum LiveStationKeyboard: PreferenceKey {
    static let pinned = "\u{1F}live.home"
    static func provider(_ row: String) -> String { "\u{1F}live." + LiveGuideChannel.digest(row) }
    static let defaultValue: [String: [String]] = [:]

    static func reduce(value: inout [String: [String]], nextValue: () -> [String: [String]]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}
#endif

/// One Live row: a titled, horizontally-scrolling band of square `ChannelTile`s. The twin of
/// `PosterRail` for live content, same header + spacing language, but square tiles instead of
/// 2:3 poster cards.
struct ChannelRail: View {
    let title: String
    let items: [LiveStationBoard.Listing]
    let onTap: (LiveStationBoard.Listing) -> Void
    var onReachEnd: (() -> Void)?
    #if os(macOS)
    var keyboardRail: String?
    @Environment(\.homeReleaseFocus) private var keyboardFocus
    #endif
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(verbatim: LiveAgendaCaption.safe(title)).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                .padding(.horizontal, Theme.Space.md)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: Theme.Space.sm) {
                        ForEach(items) { item in
                            tile(item, proxy: proxy)
                                .id(item.id)
                                .onAppear { if item.id == items.last?.id { onReachEnd?() } }
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                }
            }
        }
        #if os(macOS)
        .preference(key: LiveStationKeyboard.self,
                    value: keyboardRail.map { [$0: items.map(\.id)] } ?? [:])
        #endif
    }

    @ViewBuilder private func tile(_ item: LiveStationBoard.Listing, proxy: ScrollViewProxy) -> some View {
        let action = Button { onTap(item) } label: { ChannelTile(meta: item.meta, channel: item.channel) }
            .buttonStyle(.plain)
            .liveChannelMenu(item.channel)
        #if os(macOS)
        if let keyboardRail, let keyboardFocus {
            let target = MacBrowseFocus.card(rail: keyboardRail, item: item.id)
            let active = keyboardFocus.wrappedValue == target
            action.focusable().focused(keyboardFocus, equals: target)
                .accessibilityAddTraits(active ? .isSelected : [])
                .onValueChange(of: active) { if $0 { proxy.scrollTo(item.id, anchor: .center) } }
        } else { action }
        #else
        action
        #endif
    }
}

/// A square (1:1) channel tile: the channel's logo (preferred) or poster, fit on a neutral surface
/// card so logos with transparency / odd aspect ratios read cleanly, channels rarely have box-art,
/// so a `fit` on a surface beats a `fill` crop. A square shape (`posterShape == "square"`) fits the
/// logo on the card; any other live item without square art falls back to the same logo-on-surface
/// tile so the row stays uniform. The channel name sits below, like a poster card.
private struct ChannelTile: View {
    let meta: CoreMeta
    let channel: LiveGuideChannel
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live

    private let side: CGFloat = 132

    /// Logo first (the channel mark), else poster; both are channel-identifying art.
    private var artURL: URL? {
        guard !channel.isEventListing, !LiveAgendaCaption.protected(meta.name) else { return nil }
        return URL(string: meta.logo ?? meta.poster ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Theme.Palette.surface1
                AsyncImage(url: artURL) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().aspectRatio(contentMode: .fit)
                            .padding(Theme.Space.sm)
                    default:
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Theme.Palette.hairline, lineWidth: 0.5)
            )
            Text(verbatim: channel.tileName)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1).frame(width: side, alignment: .leading)
        }
    }
}
