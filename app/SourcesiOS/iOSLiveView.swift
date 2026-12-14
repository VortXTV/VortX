import SwiftUI

/// Live TV: the engine's tv / channel / events catalogs (`CoreBridge.liveBoardRows`) rendered as
/// rows of square CHANNEL TILES, distinct from the 2:3 poster rails the rest of the app uses. Channel
/// art is a logo on a neutral card, not box-art, so a dedicated `ChannelTile` (not a forked poster
/// card) carries the right shape. Tapping a channel pushes the standard `iOSDetailView`, which now has
/// a Live branch (backdrop + name + source list + LIVE badge, no VOD chrome) and plays through the
/// player's live-tuned path. The TV guide (`iOSLiveGuideView`) shows the same channels against time.
///
/// Above the add-on rows sit the profile's own: Favourites (in the order they were added) and Recent channels
/// (the last ten opened), with a chip that flips back to the previous channel. A reminder that falls due shows
/// as a banner at the top. Touch and hold a channel (right click on a Mac) to add or remove the favourite.
///
/// Empty state: when no installed add-on exposes a live catalog there are no live rows, so the screen
/// nudges the user to the Add-ons tab rather than showing a blank surface.
struct iOSLiveView: View {
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @ObservedObject private var live = LiveTVPreferences.shared
    @State private var path: [FeaturedHeroItem] = []

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                Color.clear.frame(height: 0).scrollToTopAnchor()   // re-tap Live tab -> scroll here
                if core.liveBoardRows.isEmpty {
                    emptyState
                } else {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                        LiveReminderBanner(canWatch: { channelsByKey[$0] != nil }, onWatch: watch)
                            .padding(.horizontal, Theme.Space.md)
                        chips
                        let byKey = channelsByKey
                        let favourites = live.favourites.compactMap { byKey[$0] }
                        if !favourites.isEmpty {
                            ChannelRail(title: String(localized: "Favourites"), items: favourites, onTap: handleTap)
                        }
                        let recents = live.recents.compactMap { byKey[$0] }
                        if !recents.isEmpty {
                            ChannelRail(title: String(localized: "Recent channels"), items: recents, onTap: handleTap)
                        }
                        ForEach(core.liveBoardRows) { row in
                            if !row.items.isEmpty {
                                ChannelRail(title: row.title, items: row.items, onTap: handleTap)
                            }
                        }
                    }
                    .padding(.vertical, Theme.Space.md)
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
            .navigationDestination(for: FeaturedHeroItem.self) { item in
                LiveChannelPage(id: item.id, type: item.type, title: item.name,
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
    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                NavigationLink {
                    iOSLiveGuideView(channels: LiveGuideChannel.channels(from: core.liveBoardRows), onOpen: openChannel)
                } label: {
                    Label("TV guide", systemImage: "calendar")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                if let key = live.previousKey, let previous = channelsByKey[key] {
                    Button { handleTap(previous) } label: {
                        Label { Text("Previous: \(previous.name)") } icon: { Image(systemName: "arrow.uturn.backward") }
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .accessibilityLabel(Text("Previous channel, \(previous.name)"))
                }
            }
            .padding(.horizontal, Theme.Space.md)
        }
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

    /// Open the channel's detail page (which engages the Live branch via its `type`). Unlike the
    /// poster surfaces there is no featured hero to pin to, so a tap always pushes detail. The channel
    /// joins the profile's recent channels.
    private func handleTap(_ meta: CoreMeta) {
        live.recordOpened(LiveChannelKey.make(type: meta.type, id: meta.id))
        path.append(FeaturedHeroItem.from(meta: meta))
    }

    private func watch(_ reminder: LiveReminder) {
        let channels = channelsByKey
        guard let meta = live.watchReminder(reminder, resolve: { channels[$0] }) else { return }
        handleTap(meta)
    }

    /// A guide programme opens its channel's live page, found in the same live rows the guide was built from.
    private func openChannel(_ channel: LiveGuideChannel) {
        guard let meta = core.liveBoardRows.lazy.flatMap(\.items).first(where: { $0.id == channel.id && $0.type == channel.type }) else { return }
        handleTap(meta)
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

/// One Live row: a titled, horizontally-scrolling band of square `ChannelTile`s. The twin of
/// `PosterRail` for live content, same header + spacing language, but square tiles instead of
/// 2:3 poster cards.
private struct ChannelRail: View {
    let title: String
    let items: [CoreMeta]
    let onTap: (CoreMeta) -> Void
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(title).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                .padding(.horizontal, Theme.Space.md)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Theme.Space.sm) {
                    ForEach(items) { item in
                        Button { onTap(item) } label: { ChannelTile(meta: item) }
                            .buttonStyle(.plain)
                            .liveChannelMenu(key: LiveChannelKey.make(type: item.type, id: item.id), name: item.name)
                    }
                }
                .padding(.horizontal, Theme.Space.md)
            }
        }
    }
}

/// A square (1:1) channel tile: the channel's logo (preferred) or poster, fit on a neutral surface
/// card so logos with transparency / odd aspect ratios read cleanly, channels rarely have box-art,
/// so a `fit` on a surface beats a `fill` crop. A square shape (`posterShape == "square"`) fits the
/// logo on the card; any other live item without square art falls back to the same logo-on-surface
/// tile so the row stays uniform. The channel name sits below, like a poster card.
private struct ChannelTile: View {
    let meta: CoreMeta
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live

    private let side: CGFloat = 132

    /// Logo first (the channel mark), else poster; both are channel-identifying art.
    private var artURL: URL? { URL(string: meta.logo ?? meta.poster ?? "") }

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
            Text(meta.name)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1).frame(width: side, alignment: .leading)
        }
    }
}
