import Combine
import SwiftUI

/// The player holds the menu only while the bottom drawer is open. In
/// particular, the transport clock never triggers catalogue requests.
struct PlayerBrowserView: View {
    typealias Cell = PlayerBrowsePolicy.Cell
    typealias Row = PlayerBrowsePolicy.Row
    let snapshot: PlayerBrowseMenu
    @Binding var menu: PlayerBrowseMenu?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    let activate: (UUID, Cell) -> Void
    let close: () -> Void
    var onBack: (() -> Void)?
    var paused = false
    var validMini: () -> Bool = { false }
    @ObservedObject private var catalog = CatalogPreferences.shared
    @ReducedMotion private var reduceMotion
    @GlassDeviceTier private var glassTier
    #if !os(tvOS)
    @FocusState private var keyboard: Cell?
    @AccessibilityFocusState private var assistive: Cell?
    #endif

    static func transition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        #if os(tvOS)
        let travel: CGFloat = 104
        #else
        let travel: CGFloat = 60
        #endif
        return .asymmetric(insertion: .offset(y: travel).combined(with: .opacity),
                           removal: .offset(y: travel * 0.65).combined(with: .opacity))
    }

    static func animation(opening: Bool, reduceMotion: Bool) -> Animation? {
        let motion = PlayerBrowsePolicy.Appearance(reduceMotion: reduceMotion)
        guard !reduceMotion else { return nil }
        // Keep the panel responsive while its lazy rails are mounting. The host still supplies
        // the same eased slide; a shorter transaction avoids animating every card placeholder.
        return opening ? .timingCurve(0.18, 0.82, 0.22, 1, duration: min(motion.enter, 0.32))
                       : .timingCurve(0.4, 0, 0.65, 1, duration: min(motion.exit, 0.20))
    }

    private var appearance: PlayerBrowsePolicy.Appearance {
        .init(reduceMotion: reduceMotion, opaque: glassTier == .solid)
    }

    private struct ScoreRequest: Equatable {
        let id: UUID
        let season: Int?
    }

    #if os(tvOS)
    private var recommendationMenuPresented: Binding<Bool> {
        Binding(get: { menu?.id == snapshot.id && menu?.recommendationMenuTarget != nil },
                set: { visible in
                    if !visible, menu?.id == snapshot.id { menu?.recommendationMenuTarget = nil }
                })
    }
    #endif

    var body: some View {
        GeometryReader { frame in
            ZStack(alignment: .bottom) {
                Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                    #if !os(tvOS)
                    .onTapGesture(perform: close)
                    #endif
                if snapshot.mini != nil {
                    let layout = MiniPlayerLayout(size: frame.size, remote: snapshot.remote)
                    MiniPlayerControls(snapshot: snapshot, paused: paused, frame: layout.controls,
                                       valid: validMini, activate: activate)
                    drawer(snapshot, width: layout.browser.width)
                        // The host animates the panel itself. Do not pass that transaction down
                        // into every lazy card/artwork task during insertion or removal.
                        .transaction { $0.animation = nil }
                        .frame(width: layout.browser.width, height: layout.browser.height)
                        .background(PlayerBrowseGlass(appearance: appearance, tier: glassTier, remote: snapshot.remote))
                        .clipped()
                        .position(x: layout.browser.midX, y: layout.browser.midY)
                } else {
                    drawer(snapshot, width: frame.size.width)
                        .transaction { $0.animation = nil }
                        .frame(maxWidth: .infinity, maxHeight: min(frame.size.height, max(286, frame.size.height * 0.72)))
                        .background {
                            PlayerBrowseGlass(appearance: appearance, tier: glassTier, remote: snapshot.remote)
                                .ignoresSafeArea(edges: [.horizontal, .bottom])
                        }
                }
            }
            .frame(width: frame.size.width, height: frame.size.height)
        }
        .foregroundStyle(.white)
        .sheet(item: Binding(get: { menu?.shuffleRequest }, set: { value in
            if menu?.id == snapshot.id { menu?.shuffleRequest = value }
        })) { request in
            PlayerShuffleSheet(request: request, menu: $menu, activate: activate)
        }
        .onReceive(CoreBridge.shared.$nativePlaylistChangeRevision.dropFirst()) { revision in
            // This also fires for unrelated preference edits. Only a saved row owns a revision.
            if menu?.id == snapshot.id, let proof = menu?.savedOrderProof,
               proof.authority.revision != revision { close() }
        }
        .onReceive(SavedPlaylistStore.shared.objectWillChange.receive(on: DispatchQueue.main)) { _ in
            if menu?.id == snapshot.id, menu?.savedOrderProof?.isCurrent == false { close() }
        }
        .onReceive(ProfileStore.shared.$activeID.removeDuplicates().dropFirst()) { _ in
            if menu?.id == snapshot.id { close() }
        }
        .onReceive(NotificationCenter.default.publisher(for: StremioAccount.credentialBoundaryDidChange)) { _ in
            if menu?.id == snapshot.id { close() }
        }
        .recommendationNotice(Binding(
            get: { menu?.id == snapshot.id ? menu?.recommendationNotice : nil },
            set: { value in if menu?.id == snapshot.id { menu?.recommendationNotice = value } }
        ))
        .onValueChange(of: feedback.revision) { _ in
            guard menu?.id == snapshot.id else { return }
            menu?.refreshRecommendations()
            menu?.refreshHome()
        }
        .onReceive(HomeCatalogueStore.shared.$revision.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if menu?.id == snapshot.id { menu?.refreshHome() }
        }
        .onReceive(CoreBridge.shared.$boardRows.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if menu?.id == snapshot.id { menu?.refreshHome() }
        }
        .onValueChange(of: catalog.homeCatalogueRegion) { _ in
            if menu?.id == snapshot.id { menu?.refreshHome() }
        }
        .onValueChange(of: catalog.hidden) { _ in
            if menu?.id == snapshot.id { menu?.refreshHome() }
        }
        .onReceive(HomeRailPreferences.shared.$hidden.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if menu?.id == snapshot.id { menu?.refreshHome() }
        }
        .task(id: snapshot.id) { await loadTitles(snapshot) }
        .task(id: snapshot.id) { await loadPosters(snapshot) }
        .task(id: ScoreRequest(id: snapshot.id, season: snapshot.policy.activeSeason)) { await loadScores(snapshot) }
        #if !os(tvOS)
        .onValueChange(of: snapshot.id) { _ in alignInputFocus(relatedOnly: false) }
        .onValueChange(of: snapshot.policy.navigationRevision) { _ in alignInputFocus(relatedOnly: false) }
        .onValueChange(of: snapshot.recommendationRevision) { _ in alignInputFocus(relatedOnly: true) }
        .onValueChange(of: keyboard) { focus($0, in: snapshot) }
        .onValueChange(of: assistive) { focus($0, in: snapshot) }
        .accessibilityAction(.escape) {
            guard menu?.id == snapshot.id else { return }
            (onBack ?? close)()
        }
        #else
        .confirmationDialog(Text(verbatim: snapshot.recommendationMenuTarget.map(snapshot.label) ?? ""),
                            isPresented: recommendationMenuPresented, titleVisibility: .visible,
                            presenting: snapshot.recommendationMenuTarget) { target in
            Button("Not interested") { hideAction(target, snapshot)?() }
            Button("Cancel", role: .cancel) {}
        }
        #endif
    }

    private func drawer(_ snapshot: PlayerBrowseMenu, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            #if !os(tvOS)
            HStack {
                if let onBack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.backward").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                }
                if snapshot.policy.canNavigate {
                    if width > 650 {
                        Text(verbatim: snapshot.meta.name.addonDisplayText).font(.headline).lineLimit(1)
                        Spacer()
                    }
                    episodeFinder(snapshot)
                        .frame(maxWidth: 540)
                } else {
                    Text(verbatim: snapshot.meta.name.addonDisplayText).font(.headline).lineLimit(1)
                    Spacer()
                }
                Button(action: close) {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close browsing")
            }
            .padding(.horizontal, 18)
            .vortxGlassInk()
            #endif
            ScrollViewReader { vertical in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: snapshot.remote ? 24 : 14) {
                        if !snapshot.policy.episodes.isEmpty {
                            rail(.episodes, "Episodes", snapshot.policy.episodes.count, snapshot, viewport: width)
                        } else if snapshot.policy.navigation.filtered {
                            Text("No matching episodes").vortxGlassInk().padding(.horizontal, inset(snapshot)).id(Row.episodes)
                        }
                        #if os(tvOS)
                        if snapshot.navigatorCount > 0 {
                            rail(.navigator, String(localized: "Find an episode"), snapshot.navigatorCount, snapshot, viewport: width)
                        }
                        #endif
                        if snapshot.policy.seasons.count > 1 {
                            rail(.seasons, "Seasons", snapshot.policy.seasons.count, snapshot, viewport: width)
                        }
                        if !snapshot.home.isEmpty {
                            rail(.home, String(localized: "From your catalogs"), snapshot.home.count, snapshot, viewport: width)
                        }
                        if !snapshot.collection.isEmpty {
                            rail(.collection, snapshot.collectionTitle, snapshot.collection.count, snapshot, viewport: width)
                        }
                        if snapshot.allowsTitles {
                            if snapshot.similar.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("More like this").font(.headline).vortxGlassInk()
                                    if snapshot.loading { ProgressView().tint(.white) }
                                    else { Text("No recommendations available").vortxGlassInk() }
                                }
                                .padding(.horizontal, inset(snapshot))
                            } else {
                                rail(.related, "More like this", snapshot.similar.count, snapshot, viewport: width)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, snapshot.remote ? 30 : 8)
                }
                #if os(iOS)
                .simultaneousGesture(DragGesture(minimumDistance: 14).onChanged { drag in
                    guard abs(drag.translation.height) > abs(drag.translation.width),
                          menu?.policy.clearsPreview(onDragIn: nil, focusedInput: keyboardIsActive) == true else { return }
                    focus(nil, in: snapshot)
                })
                #endif
                .onAppear {
                    if snapshot.remote, let focus = snapshot.policy.focus, focus.row != .episodes {
                        vertical.scrollTo(focus.row, anchor: .top)
                    }
                }
                .onValueChange(of: ScrollTarget(value: snapshot.policy.focus?.row,
                                                revision: snapshot.policy.navigationRevision)) { old, next in
                    // A season jump changes focus and the episode anchor together. Dispatch
                    // only one scroll per axis, and leave already-visible rows in place.
                    let jump = old.revision != next.revision && next.value != .navigator
                    let row = jump ? Row.episodes : next.value
                    guard let row, jump || snapshot.remote || keyboardIsActive else { return }
                    withAnimation(scrollAnimation) {
                        vertical.scrollTo(row, anchor: jump ? .top : nil)
                    }
                }
                #if !os(tvOS)
                .onValueChange(of: snapshot.policy.seasonJump) { _ in
                    if let index = snapshot.policy.episodeStart {
                        let target = Cell(row: .episodes, index: index)
                        if keyboard != nil { keyboard = target }
                        if assistive != nil { assistive = target }
                    }
                }
                #endif
            }
        }
    }

    #if !os(tvOS)
    // Cell indices can shift on metadata refresh or hide/undo. Only move an
    // input that already had focus, so a scroll never exposes a hidden episode.
    private func alignInputFocus(relatedOnly: Bool) {
        if let keyboard, !relatedOnly || keyboard.row == .related { self.keyboard = snapshot.policy.focus }
        if let assistive, !relatedOnly || assistive.row == .related { self.assistive = snapshot.policy.focus }
    }

    private func episodeFinder(_ snapshot: PlayerBrowseMenu) -> some View {
        EpisodeNavigationControls(navigation: snapshot.policy.navigation, sections: snapshot.policy.sections,
                                  showSort: true, canRank: snapshot.policy.canRank,
                                  begin: { focus(nil, in: snapshot) }) { next in
            guard menu?.id == snapshot.id, menu?.isCurrent == true,
                  menu?.policy.seasonJump == snapshot.policy.seasonJump,
                  menu?.policy.activeSeason == snapshot.policy.activeSeason else { return }
            keyboard = nil
            assistive = nil
            menu?.policy.navigateEpisodes(next, focusEpisode: false)
        }
    }
    #endif

    private var keyboardIsActive: Bool {
        #if os(tvOS)
        true
        #else
        keyboard != nil || assistive != nil
        #endif
    }

    private struct ScrollTarget<Value: Equatable>: Equatable {
        let value: Value
        let revision: Int
        var first: Int?
    }

    private var scrollAnimation: Animation? {
        reduceMotion ? nil : .timingCurve(0.22, 0.74, 0.24, 1, duration: appearance.scroll)
    }

    private func inset(_ snapshot: PlayerBrowseMenu) -> CGFloat { snapshot.remote ? 66 : 18 }

    private func rail(_ row: Row, _ heading: String, _ count: Int, _ snapshot: PlayerBrowseMenu,
                      viewport: CGFloat) -> some View {
        let active = snapshot.policy.focus.flatMap { $0.row == row ? $0 : nil }
        let width = catalog.posterWidth
        let layout = PlayerBrowsePolicy.Layout(
            row: row, landscapeCards: catalog.landscapeCards, remote: snapshot.remote, viewport: viewport,
            posterWidth: snapshot.remote ? width.tvWidth : (viewport >= 960 ? width.regularWidth : width.compactWidth),
            customRadius: catalog.posterRadius == .rounded ? nil : catalog.posterRadius.radius)
        let look = appearance
        let first = row == .episodes ? snapshot.policy.episodeStart : (row == .collection ? snapshot.movieStart : nil)
        let trailing = layout.trailingInset(alignFirst: first != nil)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: heading).font(.headline).vortxGlassInk().accessibilityAddTraits(.isHeader)
                #if !os(tvOS)
                if row == .episodes, snapshot.allowsShuffle, snapshot.policy.canNavigate {
                    Spacer()
                    Button {
                        guard menu?.id == snapshot.id,
                              menu?.policy.navigationRevision == snapshot.policy.navigationRevision else { return }
                        menu?.beginShuffle()
                    } label: {
                        Label("Random episode", systemImage: "shuffle").font(.subheadline.bold()).frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .vortxGlassInk()
                    .accessibilityIdentifier("player.episode.shuffle")
                }
                #endif
            }
            .padding(.horizontal, layout.leading)
            ScrollViewReader { horizontal in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 0) {
                        ForEach(0..<count, id: \.self) { index in
                            let cell = Cell(row: row, index: index)
                            // Scroll to the full lifted bounds, including the two end cards.
                            card(cell, snapshot, layout, look)
                                .padding(.horizontal, layout.gutter)
                                .id(cell)
                        }
                    }
                    .padding(.top, layout.headroom)
                    .padding(.bottom, 6)
                    .padding(.trailing, trailing)
                }
                .clipped()
                .padding(.leading, layout.leading - layout.gutter)
                #if !os(tvOS)
                .simultaneousGesture(DragGesture(minimumDistance: 14).onChanged { _ in
                    if menu?.policy.clearsPreview(onDragIn: row, focusedInput: keyboardIsActive) == true {
                        focus(nil, in: snapshot)
                    }
                })
                #endif
                .onAppear {
                    if let index = first { horizontal.scrollTo(Cell(row: row, index: index), anchor: .leading) }
                    else if snapshot.remote, let active { horizontal.scrollTo(active) }
                }
                .onValueChange(of: ScrollTarget(value: active, revision: snapshot.policy.navigationRevision,
                                                first: first)) { old, next in
                    let jump = row == .episodes && (old.revision != next.revision ||
                        (next.value == nil && old.first != next.first))
                    let target = jump ? first.map { Cell(row: row, index: $0) } : next.value
                    guard let target, jump || snapshot.remote || keyboardIsActive else { return }
                    withAnimation(scrollAnimation) {
                        horizontal.scrollTo(target, anchor: jump ? .leading : nil)
                    }
                }
            }
        }
        .id(row)
    }

    @ViewBuilder private func card(_ cell: Cell, _ snapshot: PlayerBrowseMenu,
                                   _ layout: PlayerBrowsePolicy.Layout,
                                   _ appearance: PlayerBrowsePolicy.Appearance) -> some View {
        let tile = PlayerBrowseTile(snapshot: snapshot, cell: cell, layout: layout, appearance: appearance)
        #if os(tvOS)
        if cell.row == .navigator {
            let selected = snapshot.policy.focus == cell
            Text(verbatim: snapshot.label(cell))
                .font(.callout.weight(.semibold)).lineLimit(1)
                .foregroundStyle(selected ? Color.black : Color.white)
                .padding(.horizontal, 24)
                .frame(minWidth: 144, maxWidth: 590, minHeight: 66)
                .background(selected ? Color.white : Color.white.opacity(0.12), in: Capsule())
                .vortxGlassInk(!selected)
                .scaleEffect(selected && !reduceMotion ? 1.035 : 1)
                .animation(appearance.focusAnimation, value: selected)
                .accessibilityHidden(true)
        } else {
            tile.accessibilityHidden(true) // The player's single remote catcher supplies the accessible buttons.
        }
        #else
        Button {
            guard menu?.policy.navigationRevision == snapshot.policy.navigationRevision,
                  cell.row != .related || menu?.recommendationRevision == snapshot.recommendationRevision else { return }
            activate(snapshot.id, cell)
        } label: { tile.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .focused($keyboard, equals: cell)
            .accessibilityFocused($assistive, equals: cell)
            .accessibilityLabel(Text(verbatim: snapshot.spoken(cell)))
            .accessibilityHint(Text(cell.row == .episodes && snapshot.policy.concealed(cell.index)
                ? "Reveal preview" : cell.row == .seasons ? "Show season" : cell.row == .episodes ? "Play episode" : "Open details"))
            .recommendationMenu(hideAction(cell, snapshot))
            .onHover { inside in
                if inside { focus(cell, in: snapshot) }
                else if menu?.policy.focus == cell { focus(nil, in: snapshot) }
            }
            .onDisappear {
                if menu?.policy.focus == cell { focus(nil, in: snapshot) }
            }
        #endif
    }

    private func hideAction(_ cell: Cell, _ snapshot: PlayerBrowseMenu) -> (() -> Void)? {
        guard cell.row == .related, snapshot.recommendationViewer != nil else { return nil }
        return {
            guard menu?.id == snapshot.id, menu?.recommendationRevision == snapshot.recommendationRevision else { return }
            menu?.hideRecommendation(cell.index)
        }
    }

    private func focus(_ cell: Cell?, in snapshot: PlayerBrowseMenu) {
        guard menu?.id == snapshot.id, menu?.policy.navigationRevision == snapshot.policy.navigationRevision,
              cell?.row != .related || menu?.recommendationRevision == snapshot.recommendationRevision,
              menu?.policy.focus != cell else { return }
        menu?.policy.focus(cell)
    }

    private func active(_ id: UUID) -> Bool {
        !Task.isCancelled && menu?.id == id && menu?.isCurrent == true
    }

    private func loadPosters(_ snapshot: PlayerBrowseMenu) async {
        guard snapshot.policy.seasons.count > 1, let key = snapshot.catalogID, active(snapshot.id) else { return }
        let posters = await TMDBClient.seasonPosters(metaID: key)
        guard active(snapshot.id) else { return }
        menu?.posters = posters
    }

    private func loadScores(_ snapshot: PlayerBrowseMenu) async {
        guard let season = snapshot.policy.activeSeason, let key = snapshot.catalogID,
              snapshot.ratings[season] == nil, active(snapshot.id) else { return }
        // Rapid horizontal movement across season boundaries only needs the final season.
        try? await Task.sleep(nanoseconds: 160_000_000)
        guard active(snapshot.id), menu?.policy.activeSeason == season else { return }
        let scores = await TMDBClient.seasonEpisodeScores(metaID: key, season: season)
        guard active(snapshot.id), menu?.policy.activeSeason == season else { return }
        menu?.policy.installRatings(scores.compactMapValues(\.headline), season: season)
    }

    private func loadTitles(_ snapshot: PlayerBrowseMenu) async {
        guard snapshot.loading, snapshot.allowsTitles, let key = snapshot.catalogID, active(snapshot.id) else { return }
        let type = snapshot.meta.type
        let id = snapshot.id
        let current: @MainActor @Sendable () -> Bool = { active(id) }
        let local = type == "movie" ? FilmWatchOrders.bundled : nil
        let guide = local?.match(type: type, ids: [key, snapshot.meta.libraryId])
        let imdb: String?
        if let guide { imdb = guide.current.imdb }
        else if key.hasPrefix("tt") { imdb = key }
        else { imdb = await TMDBClient.imdbID(forCatalogID: key, type: type, recommendation: current) }
        guard active(id) else { return }
        menu?.imdb = imdb
        async let similar = Self.related(type: type, key: imdb ?? key, meta: snapshot.catalog)
        async let recommendations = Self.recommended(type: type, imdb: imdb, current: current)
        if type == "movie", snapshot.collection.isEmpty {
            // Resolve one first row before recommendations appear. A late collection must never
            // replace a focused row or move its remote selection.
            var collection: TMDBClient.CollectionChronology?
            if guide == nil, let imdb {
                collection = await TMDBClient.movieCollectionChronology(imdbID: imdb, type: type)
                guard active(id) else { return }
            }
            let tmdb = guide.map { "tmdb:\($0.current.tmdb)" } ?? collection.map { "tmdb:\($0.currentTMDBID)" }
            let aliases = [snapshot.meta.libraryId, key, imdb, tmdb].compactMap { $0 }
            let saved = await PlayerSavedOrder.load(matching: aliases)
            guard active(id) else { return }
            menu?.installCollection(collection, saved: saved, guide: guide)
        }
        let items = await recommendations + similar
        guard active(id) else { return }
        menu?.installSimilar(items)
    }

    private static func related(type: String, key: String, meta: CoreMetaItem?) async -> [MetaPreview] {
        guard let meta, !meta.genres.isEmpty, !Task.isCancelled else { return [] }
        return await AddonClient.similar(type: type, excludingId: key, genres: meta.genres, title: meta.name)
    }

    private static func recommended(type: String, imdb: String?,
                                    current: @escaping @MainActor @Sendable () -> Bool) async -> [MetaPreview] {
        guard let imdb, current() else { return [] }
        return await AddonClient.tmdbSimilar(type: type, imdbID: imdb, current: current)
    }
}

/// The preview has no playback privilege. Even a delayed Play must still match this drawer,
/// viewer, inventory, exact ticket and the player's current episode and source generations.
private struct PlayerShuffleSheet: View {
    let request: PlayerBrowseMenu.ShuffleRequest
    @Binding var menu: PlayerBrowseMenu?
    let activate: (UUID, PlayerBrowsePolicy.Cell) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var session = RandomPickPolicy.Session()
    @State private var admission: EpisodeShuffleAdmission?
    @State private var unavailable = false

    private var current: PlayerBrowseMenu? {
        guard let menu, menu.id == request.drawer, menu.shuffleRequest?.id == request.id, menu.isCurrent,
              menu.policy.navigationRevision == request.revision, menu.policy.activeSeason == request.season,
              menu.allowsShuffle else { return nil }
        return menu
    }

    private func draw(_ option: RandomPickPolicy.Shuffle, replacing ticket: RandomPickPolicy.Ticket? = nil) {
        guard session.ticket == ticket else { return }
        guard let current, let catalog = current.catalog,
              let scope = EpisodeShuffleAdmission(choice: option, meta: catalog, core: .shared, profiles: .shared,
                                                  inPlayer: true) else { unavailable = true; return }
        let now = Date()
        let eligible = scope.candidates(core: .shared, profiles: .shared).filter {
            current.policy.canShuffle(id: $0.id, season: $0.season, number: $0.episode, now: now)
        }
        var generator = SystemRandomNumberGenerator()
        admission = scope
        unavailable = session.selectEpisode(eligible, type: catalog.type, options: option, currentID: current.policy.current,
            profileID: ProfileStore.shared.activeID, scope: request.id.uuidString, using: &generator) == nil
    }

    private func play(_ ticket: RandomPickPolicy.Ticket) {
        guard session.ticket == ticket else { return }
        guard let current, let admission, let catalog = current.catalog,
              let video = admission.candidates(core: .shared, profiles: .shared).first(where: {
                  $0.id == ticket.record.identity.id
              }), session.accepts(ticket, profileID: ProfileStore.shared.activeID, scope: request.id.uuidString,
                                  ownerIsCurrent: current.isCurrent,
                                  currentRecord: RandomPickPolicy.episodeRecord(video, type: catalog.type)),
              let cell = menu?.policy.confirmShuffle(id: video.id, season: video.season, number: video.episode,
                                                     now: Date()) else {
            session.clear()
            unavailable = true
            return
        }
        session.clear()
        menu?.shuffleRequest = nil
        activate(request.drawer, cell)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Label("Random episode", systemImage: "shuffle").font(Theme.Typography.screenTitle)
                if let ticket = session.ticket, let option = admission?.choice {
                    Text(verbatim: ticket.record.subtitle).font(Theme.Typography.screenTitle)
                    Text(verbatim: option.label).foregroundStyle(Theme.Palette.textSecondary)
                    Button { draw(option, replacing: ticket) } label: {
                        Label("Pick again", systemImage: "shuffle")
                    }
                    .buttonStyle(ChipButtonStyle())
                    Button { play(ticket) } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                    .buttonStyle(PrimaryActionStyle())
                    Button("Change options") { session.clear(); admission = nil }.buttonStyle(ChipButtonStyle())
                } else {
                    let options = EpisodeShuffleButton.choices(season: request.season)
                    ForEach(options.indices, id: \.self) { index in
                        let option = options[index]
                        Button(option.label) { draw(option) }.buttonStyle(ChipButtonStyle())
                    }
                    Text("Skip the current episode, specials, upcoming and hidden episodes. Avoid repeats also skips watched episodes.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                Text("Play may update your watch history. For private playback, open a direct source’s menu from the series page.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Button("Cancel", role: .cancel) { dismiss() }.buttonStyle(ChipButtonStyle())
            }
            .padding(Theme.Space.lg)
            .frame(maxWidth: 640, alignment: .leading)
        }
        .vortxDialogSurface()
        .episodeShuffleNotice($unavailable)
    }
}

private extension PlayerBrowsePolicy.Appearance {
    var focusAnimation: Animation? {
        reduceMotion ? nil : .spring(response: focus, dampingFraction: 0.88, blendDuration: 0.12)
    }
}

private struct PlayerBrowseTile: View {
    let snapshot: PlayerBrowseMenu
    let cell: PlayerBrowsePolicy.Cell
    let layout: PlayerBrowsePolicy.Layout
    let appearance: PlayerBrowsePolicy.Appearance

    var body: some View {
        let isEpisode = cell.row == .episodes
        let wide = snapshot.remote
        let width = layout.width
        let height = layout.height
        let selected = snapshot.policy.focus == cell
        let hidden = isEpisode && snapshot.policy.concealed(cell.index)
        let episode = isEpisode ? snapshot.policy.episodes[cell.index] : nil
        let active = episode?.id == snapshot.policy.current ||
            (cell.row == .collection && snapshot.title(cell)?.id == snapshot.currentMovieID)
        let season = cell.row == .seasons ? snapshot.policy.seasons[cell.index] : nil
        let title = snapshot.title(cell)
        let art = PlayerBrowsePolicy.Artwork(
            landscape: layout.landscape, still: snapshot.policy.still(for: cell),
            id: season != nil ? snapshot.catalogID : title?.id, type: title?.type ?? snapshot.meta.type,
            posters: [season.flatMap { snapshot.posters[$0] } ?? title?.poster,
                      isEpisode || season != nil || active ? snapshot.meta.poster : nil])
        let shape = RoundedRectangle(cornerRadius: layout.cornerRadius, style: .continuous)
        let lifted = selected && !appearance.reduceMotion
        let badgeInset: CGFloat = wide ? 14 : 9
        return VStack(alignment: .leading, spacing: wide ? 10 : 6) {
            ZStack {
                Theme.Palette.surface2
                // A concealed request contains only the series poster. Never fetch
                // an unwatched still just to blur it.
                if !hidden || (!appearance.opaque && snapshot.meta.poster != nil) {
                    PlayerBrowseArtwork(request: art, snapshot: snapshot, opaque: appearance.opaque, concealed: hidden,
                                        cachedOnly: cell.row == .collection && snapshot.savedOrderProof != nil,
                                        residentOnly: cell.row == .home)
                        .frame(width: width, height: height).clipped()
                        .blur(radius: hidden ? 14 : 0, opaque: true)
                        .opacity(hidden ? 0.5 : 1)
                }
                if hidden {
                    Image(systemName: "eye.slash").font(.body).vortxGlassInk()
                }
                if let score = snapshot.score(cell) {
                    HStack(spacing: wide ? 6 : 4) {
                        Image(systemName: "star.fill").imageScale(.small)
                        Text(verbatim: score).monospacedDigit()
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, wide ? 12 : 8).padding(.vertical, wide ? 6 : 4)
                    .background(Color.black.opacity(appearance.opaque ? 1 : 0.72), in: Capsule())
                    .padding(badgeInset).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if snapshot.filmWatched(cell) {
                    Image(systemName: "checkmark.circle.fill").font(.caption)
                        .padding(7).background(Color.black.opacity(0.8), in: Circle())
                        .padding(badgeInset).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if active {
                    Image(systemName: "play.fill").font(.caption)
                        .padding(7).background(Color.black.opacity(0.8), in: Circle())
                        .padding(badgeInset).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(width: width, height: height)
            .clipShape(shape)
            // A lost focus conceals the actual still immediately, even mid-animation.
            .transaction { $0.animation = nil }
            .overlay {
                shape.strokeBorder(.white.opacity(selected ? 1 : 0.16), lineWidth: selected ? (wide ? 4 : 2.5) : 1)
            }
            .background {
                // Shadow the simple shape, never a live stack of artwork, text and badges.
                if selected && !appearance.opaque {
                    shape.inset(by: 2).fill(Theme.Palette.playerGlassAccent)
                        .shadow(color: Theme.Palette.playerGlassAccent.opacity(0.76), radius: wide ? 10 : 6)
                        .shadow(color: .black.opacity(0.55), radius: wide ? 8 : 4, y: layout.lift)
                        .transition(.opacity)
                }
            }
            .scaleEffect(lifted ? layout.focusScale : 1)
            .offset(y: lifted ? -layout.lift : 0)
            .animation(appearance.focusAnimation, value: selected)
            .accessibilityHidden(true)
            Text(verbatim: snapshot.label(cell))
                .font(wide ? .body.weight(.semibold) : .subheadline.weight(.semibold))
                .lineLimit(isEpisode || season != nil ? 1 : 2, reservesSpace: true)
                .foregroundStyle(active || season != nil && season == snapshot.policy.activeSeason ? Theme.Palette.accentBright : .white)
                .vortxGlassInk()
            if isEpisode {
                // LazyHStack measures the first card. Empty Text would collapse
                // the caption slot and clip the focused preview on later cards.
                let caption = snapshot.caption(cell)
                Text(verbatim: caption.isEmpty ? "\u{00a0}" : caption)
                    .font(wide ? .caption : .footnote)
                    .lineLimit(2, reservesSpace: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.white.opacity(0.94))
                    .vortxGlassInk()
                    .transaction { $0.animation = nil }
            }
        }
        .frame(width: width, alignment: .leading)
        .multilineTextAlignment(.leading)
    }
}

/// One profile-tinted surface for the entire drawer. Never put a second scrim
/// over the picture or attach an individual backdrop filter to every card.
private struct PlayerBrowseGlass: View {
    let appearance: PlayerBrowsePolicy.Appearance
    let tier: VortXGlassTier
    let remote: Bool

    var body: some View {
        let radius: CGFloat = remote ? 40 : 25
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return ZStack {
            if tier == .liquid {
                VortXGlass.liquidGlass(Color.clear, in: shape, tint: .clear)
            } else if tier == .frost {
                shape.fill(.ultraThinMaterial)
            }
            shape.fill(Theme.Palette.canvas.opacity(tier == .liquid || tier == .frost ? 0.72 : 1))
            shape.fill(LinearGradient(colors: [Theme.Palette.playerGlassAccent.opacity(0.32), .clear],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
            shape.strokeBorder(.white.opacity(0.48), lineWidth: 1)
        }
        .compositingGroup()
        .opacity(appearance.tintOpacity)
        .padding(.bottom, -radius)
        .clipped()
        .allowsHitTesting(false)
    }
}

private struct PlayerBrowseArtwork: View {
    let request: PlayerBrowsePolicy.Artwork
    let snapshot: PlayerBrowseMenu
    let opaque: Bool
    let concealed: Bool
    let cachedOnly: Bool
    let residentOnly: Bool
    @State private var loaded: (request: PlayerBrowsePolicy.Artwork, image: VXPosterImage)?

    var body: some View {
        Group {
            if let loaded, loaded.request == request {
                #if canImport(UIKit)
                let image = Image(uiImage: loaded.image)
                #else
                let image = Image(nsImage: loaded.image)
                #endif
                // Concealed episode tiles already blur the safe series art once.
                if !concealed && request.landscape && loaded.image.size.width <= loaded.image.size.height {
                    LandscapePosterFallback(image: image, background: Theme.Palette.surface2,
                                            blurRadius: opaque || !VisualEffects.glassEnabled ? nil : 16)
                } else {
                    image.resizable().scaledToFill()
                }
            } else {
                Image(systemName: "film").foregroundStyle(.white.opacity(0.6))
            }
        }
        .task(id: request) {
            guard loaded?.request != request, snapshot.isCurrent else { return }
            let result = await request.load(backdrop: { id, type in
                guard snapshot.isCurrent else { return nil }
                if cachedOnly || residentOnly { return await LandscapeBackdropCache.shared.cachedBackdrop(id: id, type: type) }
                return await LandscapeBackdropCache.backdrop(id: id, type: type)
            }, image: { url -> VXPosterImage? in
                guard snapshot.isCurrent else { return nil }
                if residentOnly {
                    guard let address = URL(string: url) else { return nil }
                    return PosterImageLoader.cached(address) ?? PosterImageLoader.cached(address, maxPixel: 620)
                }
                return await PosterImageLoader.load(url, maxPixel: 620)
            })
            guard !Task.isCancelled, snapshot.isCurrent else { return }
            loaded = result.map { (request, $0) }
        }
    }
}
