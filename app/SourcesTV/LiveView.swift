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
/// Above the add-on rows sit the profile's own: Favourites (in the order they were added) and Recent channels
/// (the last ten opened), with a chip that flips back to the previous channel. A reminder that falls due shows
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
    @ObservedObject private var live = LiveTVPreferences.shared
    @State private var opened: LiveGuideChannel?   // the Previous chip and a reminder's Watch open their channel
    private var focusModel: FocusedItemModel { focusOwner.model }

    var body: some View {
        NavigationStack {
            ZStack {
                // The living backdrop: whichever channel is focused fills the screen with its art and
                // details, exactly like Home/Discover. Pure presentation, never focusable.
                BrowseHeroBackdrop(model: focusModel, detailsBottom: 520)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                        if !core.liveBoardRows.isEmpty {
                            LiveReminderBanner(canWatch: { channelsByKey[$0] != nil }, onWatch: watch)
                                .padding(.horizontal, Theme.Space.screenEdge)
                            chips
                            ForEach(memoryRows) { row in
                                CoreChannelRowView(row: row, focusModel: focusModel)
                            }
                            ForEach(core.liveBoardRows) { row in
                                CoreChannelRowView(row: row, focusModel: focusModel)
                            }
                        } else if account.isSignedIn || vortxSync.isSignedIn {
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
            .navigationDestination(item: $opened) { channel in DetailView(type: channel.type, id: channel.id) }
        }
        .liveTVProfileBinding()
        // Widen the Home board so live catalogs (ordered after an add-on's movie/series catalogs, hence
        // outside the default window) hydrate here; re-run when add-ons finish loading async.
        .onAppear { core.ensureLiveCatalogsLoaded(); configureMetaSources(); seed() }
        .onChange(of: core.liveBoardRows.first?.id) { seed() }
        .onChange(of: core.addons.count) { core.ensureLiveCatalogsLoaded(); configureMetaSources() }
    }

    /// The schedule view (every channel down the side, programmes across time) and the previous channel.
    private var chips: some View {
        HStack(spacing: Theme.Space.sm) {
            NavigationLink { TVLiveGuideView(channels: LiveGuideChannel.channels(from: core.liveBoardRows)) } label: {
                Label("TV guide", systemImage: "calendar")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            // A button that pushes the channel by value: the recents change as it opens, and a link built from the
            // previous channel would follow them to the other one.
            if let key = live.previousKey, let previous = channelsByKey[key] {
                Button { open(previous) } label: {
                    Label { Text("Previous: \(previous.name)") } icon: { Image(systemName: "arrow.uturn.backward") }
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .accessibilityLabel(Text("Previous channel, \(previous.name)"))
            }
        }
        .padding(.horizontal, Theme.Space.screenEdge)
    }

    /// Every live channel by its key, first listing wins (the guide's rule).
    private var channelsByKey: [String: CoreMeta] {
        var result: [String: CoreMeta] = [:]
        for item in core.liveBoardRows.lazy.flatMap(\.items) {
            let key = LiveChannelKey.make(type: item.type, id: item.id)
            if result[key] == nil { result[key] = item }
        }
        return result
    }

    /// The profile's Favourites and Recent channels rows, from the channels the add-ons list right now.
    private var memoryRows: [CoreBoardRow] {
        let byKey = channelsByKey
        let favourites = live.favourites.compactMap { byKey[$0] }
        let recents = live.recents.compactMap { byKey[$0] }
        var rows: [CoreBoardRow] = []
        if !favourites.isEmpty {
            rows.append(CoreBoardRow(id: LiveTVPreferences.favouritesKey, title: String(localized: "Favourites"),
                                     type: "tv", items: favourites, engineIndex: -1))
        }
        if !recents.isEmpty {
            rows.append(CoreBoardRow(id: LiveTVPreferences.recentsKey, title: String(localized: "Recent channels"),
                                     type: "tv", items: recents, engineIndex: -1))
        }
        return rows
    }

    private func watch(_ reminder: LiveReminder) {
        let channels = channelsByKey
        guard let meta = live.watchReminder(reminder, resolve: { channels[$0] }) else { return }
        open(meta)
    }

    /// Files the channel in the recent channels, then pushes its live page through `opened`, a value that does not
    /// change when the recents do.
    private func open(_ meta: CoreMeta) {
        live.recordOpened(LiveChannelKey.make(type: meta.type, id: meta.id))
        opened = LiveGuideChannel(id: meta.id, type: meta.type, name: meta.name, logo: meta.logo ?? meta.poster, addonBase: "")
    }

    /// The hero enrichment asks the user's own meta add-ons, so every channel id scheme resolves.
    private func configureMetaSources() {
        FocusedItemModel.configureMetaSources(
            transportUrls: core.addons.filter(\.providesMeta).map(\.transportUrl))
    }

    /// First render shows the first channel's art, so the hero is never an empty canvas.
    private func seed() {
        focusModel.seedIfEmpty(core.liveBoardRows.first?.items.first?.focusedHero)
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
    let row: CoreBoardRow
    var focusModel: FocusedItemModel? = nil
    @EnvironmentObject private var theme: ThemeManager

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(title: row.title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(row.items) { item in
                        ChannelTile(meta: item,
                                    onFocus: focusModel.map { model in
                                        { model.focus(item.focusedHero) }
                                    })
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
/// Opening it files the channel in the profile's recent channels; holding Select adds or removes the favourite.
struct ChannelTile: View {
    let meta: CoreMeta
    var onFocus: (() -> Void)? = nil

    private let side: CGFloat = kPosterWidth   // square, matching the poster column width

    /// Logo first (the channel mark), else poster; both are channel-identifying art.
    private var artURL: URL? { URL(string: meta.logo ?? meta.poster ?? "") }
    private var key: String { LiveChannelKey.make(type: meta.type, id: meta.id) }

    var body: some View {
        NavigationLink {
            DetailView(type: meta.type, id: meta.id)
                .onAppear { LiveTVPreferences.shared.recordOpened(key) }
        } label: { tileLabel }
            .buttonStyle(CardFocusStyle())
            .liveChannelMenu(key: key, name: meta.name)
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
            Text(meta.name)
                .font(.system(size: 18, weight: .medium))
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: side, alignment: .leading)
        }
        .background { if let onFocus { FocusReporter(onFocus: onFocus) } }
    }
}
