import SwiftUI

/// Native tvOS Live TV, driven by the **stremio-core** engine (`CoreBridge.liveBoardRows`): the engine's
/// tv / channel / events catalogs rendered as focus-driven rows of square CHANNEL TILES, distinct from
/// the 2:3 poster rails the rest of the app uses. Channel art is a logo on a neutral surface card, not
/// box-art, so a dedicated `ChannelTile` (not a forked `PosterCard`) carries the right shape. Focusing a
/// tile feeds the same `BrowseHeroBackdrop` / `FocusedItemModel` that Home and Discover use; selecting one
/// pushes the standard `DetailView`, which has a Live branch (backdrop + name + LIVE badge + source list,
/// no VOD chrome) and plays through the player's live-tuned path. The TV guide (`TVLiveGuideView`) shows the
/// same channels against time, from the schedules their add-ons publish.
///
/// Above the add-on rows sit the profile's own: Favourites (in the viewer’s chosen order) and Recent channels
/// (the last ten played), with a chip that flips back to the previous channel. A reminder that falls due shows
/// as a banner at the top. Hold Select on a channel to add or remove the favourite.
///
/// Empty state: when no installed add-on exposes a live catalog there are no live rows, so the screen
/// nudges the user to the Add-ons tab rather than showing a blank surface.
struct LiveView: View {
    @VisibleCore private var core   // observed only while this tab is on screen (EngineObservation.swift)
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager   // VortX-primary front door: a VortX sign-in unlocks the tabs even with no Stremio account connected
    @StateObject private var focusOwner = FocusedItemOwner()   // owned, not observed: focus re-renders only the hero
    @ObservedObject private var historyViewer = RecommendationFeedback.shared
    @ObservedObject private var historyParty = WatchPartyLobby.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @State private var opened: LiveStationChoice?   // the Previous chip and a reminder's Watch open their channel
    private var focusModel: FocusedItemModel { focusOwner.model }

    var body: some View {
        NavigationStack {
            ZStack {
                // The living backdrop: whichever channel is focused fills the screen with its art and
                // details, exactly like Home/Discover. Pure presentation, never focusable.
                BrowseHeroBackdrop(model: focusModel, detailsBottom: 520)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                        if !core.liveBoardRows.isEmpty, let board = LiveStationAccess().catalogue?.visible {
                            LiveReminderBanner(canWatch: { board.byKey[$0] != nil }, onWatch: watch)
                                .padding(.horizontal, Theme.Space.screenEdge)
                            ScrollView(.horizontal, showsIndicators: false) {
                                chips(board).padding(.vertical, Theme.Space.sm)
                            }
                            if board.channels.isEmpty {
                                Text(LiveStationPrivacy.restrictsListings || LiveStationPrivacy.settingsLocked
                                    ? String(localized: "No channels are available. Main can review channel locks and playlist settings.")
                                    : String(localized: "All channels are hidden. Use Manage channels to show them again."))
                                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                                    .padding(.horizontal, Theme.Space.screenEdge)
                            }
                            let history = LiveStationHistory()
                            ForEach(memoryRows(board, history: history)) { row in
                                CoreChannelRowView(row: row, focusModel: focusModel,
                                    onOpen: row.id == LiveTVPreferences.recentsKey ? history.action(open) : open)
                            }
                            ForEach(board.rows) { row in
                                CoreChannelRowView(row: row, focusModel: focusModel, onOpen: open)
                            }
                        } else if !core.liveBoardRows.isEmpty {
                            LiveStationRepairButton()
                            Text("The channel list has changed. Open Live TV to choose a channel.")
                                .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                                .padding(.horizontal, Theme.Space.screenEdge)
                        } else if account.isSignedIn || vortxSync.isSignedIn {
                            if LiveStationPrivacy.current?.restrictsListings == true { LiveStationLockButton() }
                            LiveOnDemandLink().padding(.horizontal, Theme.Space.screenEdge)
                            emptyState
                        } else {
                            CoreEmptyState.signedOut
                        }
                    }
                    .padding(.top, Theme.Space.sm)
                    .padding(.bottom, Theme.Space.xl)
                }
                .heroBottomStrip()
            }
            .overlay(alignment: .topLeading) {
                Text("Live TV").screenTitleStyle()
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.top, 44)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .ignoresSafeArea()   // absolute top-left, clear of the hero title below
            }
            .background(Theme.Palette.canvas.ignoresSafeArea())
            .background(TVTabStackAnchor(tab: 6))
            .navigationDestination(item: $opened) { choice in LiveChannelPage(choice: choice) }
        }
        .liveTVProfileBinding()
        // Widen the Home board so live catalogs (ordered after an add-on's movie/series catalogs, hence
        // outside the default window) hydrate here; re-run when add-ons finish loading async.
        .onAppear { core.ensureLiveCatalogsLoaded(); seed() }
        .onChange(of: LiveStationAccess().catalogue?.id) { focusModel.resetFocus(); seed() }
        .onChange(of: core.addons.count) { core.ensureLiveCatalogsLoaded() }
    }

    /// The schedule view (every channel down the side, programmes across time) and the previous channel.
    private func chips(_ board: LiveStationBoard) -> some View {
        HStack(spacing: Theme.Space.sm) {
            NavigationLink { TVLiveGuideView(channels: board.channels) } label: {
                Label("TV guide", systemImage: "calendar")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .disabled(board.channels.isEmpty)
            LiveMultiviewButton()
            LiveOnDemandLink()
            LiveChannelManagementButton()
            LiveStationTransferButton()
            #if !CINEMA_UI_SMOKE_RENDERER
            LiveRecordingsButton()
            #endif
            // Keep the selected value stable when playback reorders the rail.
            let history = LiveStationHistory()
            if let key = live.previousKey, history.keys.contains(key), let previous = board.byKey[key] {
                let open = history.action(self.open, previous: true)
                Button { open(previous) } label: {
                    Label { Text("Previous: \(previous.channel.guideName)") } icon: { Image(systemName: "arrow.uturn.backward") }
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .accessibilityLabel(Text("Previous channel, \(previous.channel.guideName)"))
            }
        }
        .padding(.horizontal, Theme.Space.screenEdge)
    }

    private var channelsByKey: [String: LiveStationBoard.Listing] {
        LiveStationAccess().catalogue?.visible.byKey ?? [:]
    }

    private func memoryRows(_ board: LiveStationBoard, history: LiveStationHistory) -> [LiveStationBoard.Rail] {
        let favourites = board.favourites(live.favourites)
        let recents = board.saved(history.keys)
        var rows: [LiveStationBoard.Rail] = []
        if !favourites.isEmpty {
            rows.append(.init(id: LiveTVPreferences.favouritesKey, title: String(localized: "Favourites"), items: favourites))
        }
        if !recents.isEmpty {
            rows.append(.init(id: LiveTVPreferences.recentsKey, title: String(localized: "Recent channels"), items: recents))
        }
        return rows
    }

    private func watch(_ reminder: LiveReminder) {
        let channels = channelsByKey
        guard let meta = live.watchReminder(reminder, resolve: { channels[$0] }) else { return }
        open(meta)
    }

    /// Push a stable channel value so playback can reorder the rail without changing the page.
    private var open: (LiveStationBoard.Listing) -> Void {
        let access = LiveStationAccess()
        return { item in
            guard access.accepts(item.channel) else { return }
            opened = LiveStationChoice(channel: item.channel, access: access)
        }
    }

    /// First render shows the first channel's art, so the hero is never an empty canvas.
    private func seed() {
        let item = LiveStationAccess().catalogue?.visible.rows.first?.items.first
        if let item, !item.channel.isEventListing, !LiveAgendaCaption.protected(item.meta.name), !LiveAgendaCaption.protected(item.name) {
            focusModel.seedIfEmpty(item.meta.stationHero(title: item.channel.tileName))
        }
    }

    /// When no installed add-on exposes a live catalog, point the user at Add-ons rather than a blank page.
    private var emptyState: some View {
        CoreEmptyState(
            systemImage: "dot.radiowaves.left.and.right",
            title: "No Live TV add-ons installed",
            message: "Install an add-on that provides live TV, channels, or events in the Add-ons tab and its channels will show up here."
        )
        .frame(minHeight: 470)
    }
}

/// One Live row from the engine board: a titled, horizontally-scrolling band of square `ChannelTile`s.
/// The Live twin of `CoreCatalogRowView`, same header + spacing language, but square channel tiles
/// instead of 2:3 poster cards, and it feeds the focus model just like the poster rails do.
struct CoreChannelRowView: View {
    let row: LiveStationBoard.Rail
    var focusModel: FocusedItemModel? = nil
    let onOpen: (LiveStationBoard.Listing) -> Void
    var onReachEnd: (() -> Void)?
    @EnvironmentObject private var theme: ThemeManager

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(title: LiveAgendaCaption.safe(row.title))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    let access = LiveStationAccess()
                    ForEach(row.items) { item in
                        ChannelTile(meta: item.meta, channel: item.channel, onOpen: { onOpen(item) },
                                    onFocus: focusModel.map { model in
                                        {
                                            guard access.accepts(item.channel) else { return }
                                            if item.channel.isEventListing || LiveAgendaCaption.protected(item.meta.name) || LiveAgendaCaption.protected(item.name) {
                                                model.resetFocus()
                                            } else { model.focus(item.meta.stationHero(title: item.channel.tileName)) }
                                        }
                                    })
                            .onAppear { if item.id == row.items.last?.id { onReachEnd?() } }
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A focusable square (1:1) channel tile: the channel's logo (preferred) or poster, fit on a neutral
/// surface card so logos with transparency / odd aspect ratios read cleanly, channels rarely have
/// box-art, so a `fit` on a surface beats a `fill` crop. Navigates to the standard `DetailView`, which
/// engages the Live branch via the channel's `type`; crafted focus (scale + ember glow + lift) comes from
/// `CardFocusStyle`, the same component the poster cards use, so the row matches the rest of the app.
/// Holding Select adds or removes the favourite.
struct ChannelTile: View {
    let meta: CoreMeta
    let channel: LiveGuideChannel
    let onOpen: () -> Void
    var onFocus: (() -> Void)? = nil

    private let side: CGFloat = kPosterWidth   // square, matching the poster column width

    /// Logo first (the channel mark), else poster; both are channel-identifying art.
    private var artURL: URL? {
        guard !channel.isEventListing, !LiveAgendaCaption.protected(meta.name) else { return nil }
        return URL(string: meta.logo ?? meta.poster ?? "")
    }

    var body: some View {
        Button(action: onOpen) { tileLabel }
            .buttonStyle(CardFocusStyle())
            .liveChannelMenu(channel)
    }

    private var tileLabel: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            ZStack {
                Theme.Palette.surface1
                AsyncImage(url: artURL) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().aspectRatio(contentMode: .fit)
                            .padding(Theme.Space.md)
                    default:
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 48, weight: .semibold))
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
                .font(.system(size: 18, weight: .medium))
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: side, alignment: .leading)
        }
        .background { if let onFocus { FocusReporter(onFocus: onFocus) } }
    }
}
