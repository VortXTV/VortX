import Combine
import SwiftUI

/// The player holds the menu only while the bottom drawer is open. In
/// particular, the transport clock never triggers catalogue requests.
struct PlayerBrowserView: View {
    typealias Cell = PlayerBrowsePolicy.Cell
    typealias Row = PlayerBrowsePolicy.Row
    @Binding var menu: PlayerBrowseMenu?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    let activate: (UUID, Cell) -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if !os(tvOS)
    @FocusState private var keyboard: Cell?
    @AccessibilityFocusState private var assistive: Cell?
    #endif

    var body: some View {
        if let snapshot = menu {
            GeometryReader { frame in
                ZStack(alignment: .bottom) {
                    Color.black.opacity(0.22).ignoresSafeArea()
                        #if !os(tvOS)
                        .onTapGesture(perform: close)
                        #endif
                    drawer(snapshot, width: frame.size.width)
                        .frame(maxWidth: .infinity, maxHeight: min(frame.size.height, max(286, frame.size.height * 0.72)))
                        .background(
                            LinearGradient(colors: [.black.opacity(0.8), .black.opacity(0.97)],
                                           startPoint: .top, endPoint: .bottom).ignoresSafeArea(edges: [.horizontal, .bottom])
                        )
                }
                .frame(width: frame.size.width, height: frame.size.height)
            }
            .foregroundStyle(.white)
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
            }
            .task(id: snapshot.id) { await loadTitles(snapshot) }
            .task(id: snapshot.id) { await loadPosters(snapshot) }
            .task(id: snapshot.policy.activeSeason) { await loadScores(snapshot) }
            #if !os(tvOS)
            .onValueChange(of: keyboard) { focus($0, in: snapshot) }
            .onValueChange(of: assistive) { focus($0, in: snapshot) }
            .accessibilityAction(.escape, close)
            #endif
        }
    }

    private func drawer(_ snapshot: PlayerBrowseMenu, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            #if !os(tvOS)
            HStack {
                if snapshot.policy.canNavigate {
                    if width > 650 {
                        Text(verbatim: snapshot.meta.name).font(.headline).lineLimit(1)
                        Spacer()
                    }
                    episodeFinder(snapshot)
                        .frame(maxWidth: 540)
                } else {
                    Text(verbatim: snapshot.meta.name).font(.headline).lineLimit(1)
                    Spacer()
                }
                Button(action: close) {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close browsing")
            }
            .padding(.horizontal, 18)
            #endif
            ScrollViewReader { vertical in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: snapshot.remote ? 28 : 20) {
                        if !snapshot.policy.episodes.isEmpty {
                            rail(.episodes, "Episodes", snapshot.policy.episodes.count, snapshot, viewport: width)
                        } else if snapshot.policy.navigation.filtered {
                            Text("No matching episodes").padding(.horizontal, inset(snapshot)).id(Row.episodes)
                        }
                        #if os(tvOS)
                        if snapshot.navigatorCount > 0 {
                            rail(.navigator, String(localized: "Find an episode"), snapshot.navigatorCount, snapshot)
                        }
                        #endif
                        if snapshot.policy.seasons.count > 1 {
                            rail(.seasons, "Seasons", snapshot.policy.seasons.count, snapshot)
                        }
                        if !snapshot.collection.isEmpty {
                            rail(.collection, snapshot.collectionTitle, snapshot.collection.count, snapshot)
                        }
                        if snapshot.allowsTitles {
                            if snapshot.similar.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("More like this").font(.headline)
                                    if snapshot.loading { ProgressView().tint(.white) }
                                    else { Text("No recommendations available").foregroundStyle(.white.opacity(0.8)) }
                                }
                                .padding(.horizontal, inset(snapshot))
                            } else {
                                rail(.related, "More like this", snapshot.similar.count, snapshot)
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
                        vertical.scrollTo(focus.row == .feedback ? Row.related : focus.row, anchor: .top)
                    }
                }
                .onValueChange(of: snapshot.policy.focus?.row) { row in
                    guard let row, snapshot.remote || row == .episodes && keyboardIsActive else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        vertical.scrollTo(row == .feedback ? Row.related : row, anchor: row == .navigator ? .bottom : .top)
                    }
                }
                .onValueChange(of: snapshot.policy.navigationRevision) { _ in
                    vertical.scrollTo(Row.episodes, anchor: .top)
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
    private func episodeFinder(_ snapshot: PlayerBrowseMenu) -> some View {
        EpisodeNavigationControls(navigation: snapshot.policy.navigation, sections: snapshot.policy.sections,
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

    private func inset(_ snapshot: PlayerBrowseMenu) -> CGFloat { snapshot.remote ? 66 : 18 }

    private func rail(_ row: Row, _ heading: String, _ count: Int, _ snapshot: PlayerBrowseMenu,
                      viewport: CGFloat = 0) -> some View {
        let active = snapshot.policy.focus.flatMap { cell -> Cell? in
            if cell.row == .feedback, row == .related { return .init(row: row, index: cell.index) }
            return cell.row == row ? cell : nil
        }
        let first = row == .episodes ? snapshot.policy.episodeStart : (row == .collection ? snapshot.movieStart : nil)
        // Allow Next to lead the row even when it's the last episode.
        let trailing = max(inset(snapshot), viewport - inset(snapshot) - PlayerBrowseTile.episodeWidth(remote: snapshot.remote))
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: heading).font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, inset(snapshot))
            ScrollViewReader { horizontal in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: snapshot.remote ? 22 : 14) {
                        ForEach(0..<count, id: \.self) { index in
                            let cell = Cell(row: row, index: index)
                            card(cell, snapshot).id(cell)
                        }
                    }
                    .padding(.vertical, 5)
                    .padding(.trailing, trailing)
                }
                .clipped()
                .padding(.leading, inset(snapshot))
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
                .onValueChange(of: active) { position in
                    guard let position, snapshot.remote || keyboardIsActive else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        horizontal.scrollTo(position)
                    }
                }
                .onValueChange(of: snapshot.policy.navigationRevision) { _ in
                    guard row == .episodes, let first else { return }
                    horizontal.scrollTo(Cell(row: .episodes, index: first), anchor: .leading)
                }
            }
        }
        .id(row)
    }

    @ViewBuilder private func card(_ cell: Cell, _ snapshot: PlayerBrowseMenu) -> some View {
        let tile = PlayerBrowseTile(snapshot: snapshot, cell: cell)
        #if os(tvOS)
        if cell.row == .navigator {
            let selected = snapshot.policy.focus == cell
            Text(verbatim: snapshot.label(cell))
                .font(.callout.weight(.semibold)).lineLimit(1)
                .foregroundStyle(selected ? Color.black : Color.white)
                .padding(.horizontal, 24)
                .frame(minWidth: 144, maxWidth: 590, minHeight: 66)
                .background(selected ? Color.white : Color.white.opacity(0.16), in: Capsule())
                .accessibilityHidden(true)
        } else if cell.row == .related {
            let selected = snapshot.policy.focus == Cell(row: .feedback, index: cell.index)
            VStack(alignment: .leading, spacing: 8) {
                tile
                Text("Not interested")
                    .font(.caption.weight(.semibold))
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(selected ? Color.black : Color.white)
                    .frame(width: 162).frame(minHeight: 60)
                    .background(selected ? Color.white : Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
            }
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
        guard cell.row == .related else { return nil }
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
        menu?.ratings[season] = scores.compactMapValues(\.headline)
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

private struct PlayerBrowseTile: View {
    static func episodeWidth(remote: Bool) -> CGFloat { remote ? 308 : 178 }

    let snapshot: PlayerBrowseMenu
    let cell: PlayerBrowsePolicy.Cell

    var body: some View {
        let isEpisode = cell.row == .episodes
        let wide = snapshot.remote
        let width: CGFloat = isEpisode ? Self.episodeWidth(remote: wide) : (wide ? 162 : 108)
        let height = isEpisode ? width * 9 / 16 : width * 1.5
        let selected = snapshot.policy.focus == cell
        let hidden = isEpisode && snapshot.policy.concealed(cell.index)
        let episode = isEpisode ? snapshot.policy.episodes[cell.index] : nil
        let active = episode?.id == snapshot.policy.current ||
            (cell.row == .collection && snapshot.title(cell)?.id == snapshot.currentMovieID)
        let season = cell.row == .seasons ? snapshot.policy.seasons[cell.index] : nil
        let art = hidden ? nil : episode?.thumbnail ?? season.flatMap { snapshot.posters[$0] } ?? snapshot.title(cell)?.poster
        let fallback = isEpisode || season != nil || active ? snapshot.meta.poster : nil
        let shape = RoundedRectangle(cornerRadius: wide ? 12 : 8, style: .continuous)
        return VStack(alignment: .leading, spacing: wide ? 8 : 5) {
            ZStack {
                Color.white.opacity(0.10)
                PlayerBrowseArtwork(urls: ArtworkFallbackPolicy.candidates([art, fallback]))
                    .frame(width: width, height: height).clipped()
                    .blur(radius: hidden ? 14 : 0, opaque: true)
                if hidden {
                    Color.black.opacity(0.48)
                    Image(systemName: "eye.slash").font(.body)
                }
                if let score = snapshot.score(cell) {
                    Label(score, systemImage: "star.fill").font(.caption.bold())
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(Color.black.opacity(0.85), in: Capsule())
                        .padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if snapshot.filmWatched(cell) {
                    Image(systemName: "checkmark.circle.fill").font(.caption)
                        .padding(7).background(Color.black.opacity(0.8), in: Circle())
                        .padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if active {
                    Image(systemName: "play.fill").font(.caption)
                        .padding(7).background(Color.black.opacity(0.8), in: Circle())
                        .padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(width: width, height: height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? Color.white : .clear, lineWidth: wide ? 4 : 2))
            .accessibilityHidden(true)
            Text(verbatim: snapshot.label(cell))
                .font(wide ? .body.bold() : .subheadline.bold())
                .lineLimit(isEpisode || season != nil ? 1 : 2, reservesSpace: wide && cell.row == .related)
                .foregroundStyle(active || season != nil && season == snapshot.policy.activeSeason ? Theme.Palette.accent : .white)
            if isEpisode {
                // LazyHStack measures the first card. Empty Text would collapse
                // the caption slot and clip the focused preview on later cards.
                let caption = snapshot.caption(cell)
                Text(verbatim: caption.isEmpty ? "\u{00a0}" : caption)
                    .font(wide ? .caption : .footnote)
                    .lineLimit(2, reservesSpace: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(width: width, alignment: .leading)
        .multilineTextAlignment(.leading)
    }
}

private struct PlayerBrowseArtwork: View {
    let urls: [String]
    @State private var loaded: (urls: [String], image: VXPosterImage)?

    var body: some View {
        Group {
            if let loaded, loaded.urls == urls {
                #if canImport(UIKit)
                Image(uiImage: loaded.image).resizable().scaledToFill()
                #else
                Image(nsImage: loaded.image).resizable().scaledToFill()
                #endif
            } else {
                Image(systemName: "film").foregroundStyle(.white.opacity(0.6))
            }
        }
        .task(id: urls) {
            let result = await ArtworkFallbackPolicy.firstAvailable(urls) {
                await PosterImageLoader.load($0, maxPixel: 620)
            }
            guard !Task.isCancelled else { return }
            loaded = result.map { (urls, $0) }
        }
    }
}
