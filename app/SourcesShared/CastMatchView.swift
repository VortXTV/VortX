import SwiftUI

/// Match only current, enabled, visible, unfiltered catalogue pages. The same
/// publication receipt is required again after projection and at selection.
@MainActor struct CastMatchVisit {
    struct Key: Equatable {
        let owner: HomeCatalogueStore.Owner
        let registry, layout: UUID
        let history: HomeWatchRequest?
        let feedback: UInt64
        let region: String?
        let generations: [String: String]
    }
    let key: Key
    let rows: [CoreBoardRow]
    let mask: RecommendationFeedback.Mask

    private static var region: String? {
        CatalogPrefsStore.regionOverride() ?? Locale.autoupdatingCurrent.region?.identifier
    }

    func card(for hit: CastMatches.Hit) -> CoreMeta? {
        guard key.region == Self.region, hit.aliases.allSatisfy({ mask.allows(type: hit.type, id: $0) }) else { return nil }
        var selected: CoreMeta?
        var evidence = hit.evidence
        let cards = rows.filter { $0.type == hit.type }.flatMap { $0.items.filter { $0.type == hit.type } }
        let known = hit.type == "movie" ? [Array(hit.aliases)] : []
        let index = CatalogueAdmission.MovieAliases(cards, known: known)
        for card in cards {
            guard let aliases = index.aliases(for: card) else {
                if hit.aliases.contains(card.id) { return nil }
                continue
            }
            guard !aliases.isDisjoint(with: hit.aliases) else { continue }
            guard aliases.isSubset(of: hit.aliases),
                  let title = CatalogueAdmission.preview(card, region: key.region),
                  evidence.merge(title.evidence) else { return nil }
            if selected == nil, card.id.utf8.elementsEqual(hit.route.utf8), card.name == hit.title { selected = card }
        }
        return selected
    }

    func project(seed: CastMatches.Title, details: [CastMatches.Title]) async -> CastMatches? {
        guard !Task.isCancelled else { return nil }
        let playback = key.history == nil ? nil : CoreBridge.shared.nativePlaybackSnapshot()
        if key.history != nil, playback?["history"]?.array == nil || playback?["continueWatching"]?.array == nil {
            return nil
        }
        let options = key.history?.options, mask = self.mask, rows = self.rows, region = key.region
        return await withTaskGroup(of: CastMatches.self) { group in
            group.addTask(priority: .userInitiated) {
                var hidden = Set<String>()
                if let playback, let options {
                    let history = HomeWatchHistory.read(playback, options: options, now: UInt64(max(0, Date().timeIntervalSince1970)))
                    for item in history.releaseExclusions {
                        hidden.formUnion(CastMatches.aliases(type: item.type, id: item.id).map { item.type + ":" + $0 })
                    }
                }
                let previews = rows.flatMap { row in row.items.filter { $0.type == row.type } }
                return CastMatches(seed: seed, previews: previews, details: details, region: region) { type, id in
                    !hidden.contains(type + ":" + id) && mask.allows(type: type, id: id)
                }
            }
            return await group.next()
        }
    }

    static func capture(for viewer: RecommendationFeedback.Viewer) -> Self? {
        let store = HomeCatalogueStore.shared, core = CoreBridge.shared, feedback = RecommendationFeedback.shared
        guard viewer == feedback.viewer, let mask = feedback.mask, let owner = store.owner,
              !HomeRailPreferences.shared.isHidden(.addonCatalogs), let board = core.currentHomeReleaseBoard else { return nil }
        let layout = store.layout, hidden = CatalogPrefsStore.hidden()
        let presentation = HomeCataloguePresentation(board: core.boardRows, layout: layout,
                                                      hidden: hidden, demand: core.homeCatalogueDemand)
        let disabled = ProfileStore.activeDisabledAddons()
        var installed = Set<String>()
        for addon in core.addons where !disabled.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)) {
            for catalog in addon.manifest.catalogs where catalog.permitsHome && (catalog.type == "movie" || catalog.type == "series") {
                installed.insert(CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id))
            }
        }
        let rows = presentation.visibleRows(expanded: store.window.expanded).filter {
            installed.contains($0.id) && !hidden.contains($0.id) && board.admits($0)
        }
        var generations: [String: String] = [:]
        for row in rows { generations[row.id] = row.pageGeneration }
        let history = layout.watching.visibility == .hide ? store.watchRequest : nil
        let key = Key(owner: owner, registry: board.registry, layout: store.revision, history: history,
                      feedback: feedback.revision, region: region, generations: generations)
        return .init(key: key, rows: rows, mask: mask)
    }
}

/// Reuse public credit responses already delivered to this viewer's detail screens.
/// No URLs, artwork, library data, persistent history or background lookups.
@MainActor enum CastMatchCredits {
    private static var owner: RecommendationFeedback.Viewer?
    private static var titles: [CastMatches.Title] = []

    static func remember(_ result: TMDBClient.CreditsResult, type: String, imdb: String,
                         for viewer: RecommendationFeedback.Viewer?) {
        guard let viewer, viewer == RecommendationFeedback.shared.viewer, !Task.isCancelled,
              HomeProjection.identity(type: type, id: imdb) != nil, result.tmdbID > 0 else { return }
        let ids = [imdb, "tmdb:\(result.tmdbID)"]
        if type == "movie", let films = FilmWatchOrders.bundled {
            for id in ids {
                if let film = films.match(type: type, ids: [id])?.current,
                   film.imdb != imdb || film.tmdb != result.tmdbID { return }
            }
        }
        if owner != viewer { owner = viewer; titles = [] }
        titles.removeAll { $0.type == type && $0.ids.contains(where: ids.contains) }
        let cast = result.cast.prefix(128).compactMap { member in
            CoreMetaItem.Credit.text(member.name).map { CastMatches.Credit($0, member.id) }
        }
        titles.insert(.init(type: type, ids: ids, cast: cast), at: 0)
        if titles.count > 32 { titles.removeLast() }
    }

    static func read(for viewer: RecommendationFeedback.Viewer) -> [CastMatches.Title] {
        owner == viewer && viewer == RecommendationFeedback.shared.viewer ? titles : []
    }
}

struct CastMatchRoute {
    let viewer: RecommendationFeedback.Viewer
    let access: RandomPickUIAccess
    let seed: CastMatches.Title

    @MainActor static func capture(viewer: RecommendationFeedback.Viewer, id: String,
                                   requestID: String, type: String) -> Self? {
        let core = CoreBridge.shared, feedback = RecommendationFeedback.shared
        guard feedback.viewer == viewer, let mask = feedback.mask,
              let access = RandomPickUIAccess.capture(profiles: .shared, core: core),
              core.currentMetaLoadTarget?.metaID == requestID,
              let details = core.metaDetails, details.selected?.liveProvider == nil,
              details.selectedMetaID == requestID, details.selected?.metaPath.resource == "meta",
              details.selected?.metaPath.type == type,
              type == "movie" || type == "series" else { return nil }
        let meta = details.meta
        guard meta == nil || (meta?.id == requestID && meta?.type == type),
              meta?.behaviorHints?.hasScheduledVideos != true else { return nil }
        let original = CastMatches.aliases(type: type, id: id)
        let request = CastMatches.aliases(type: type, id: requestID)
        guard !original.isEmpty, !request.isEmpty else { return nil }
        var ids = original.union(request)
        if let video = meta?.behaviorHints?.defaultVideoId, HomeProjection.identity(type: type, id: video) != nil {
            ids.formUnion(CastMatches.aliases(type: type, id: video))
        }
        let local = CastMatchCredits.read(for: viewer).filter { $0.type == type && !ids.isDisjoint(with: $0.ids) }
        guard local.count <= 1 else { return nil }
        if let cached = local.first { ids.formUnion(cached.ids.flatMap { CastMatches.aliases(type: type, id: $0) }) }
        let cast = (local.first?.cast ?? []) + (meta?.cast ?? []).map { CastMatches.Credit($0) }
        guard ids.filter({ $0.hasPrefix("tt") }).count <= 1,
              Set(ids.filter { $0.hasPrefix("tmdb:") }.compactMap { $0.split(separator: ":").last }).count <= 1,
              !cast.isEmpty, ids.allSatisfy({ mask.allows(type: type, id: $0) }),
              feedback.viewer == viewer else { return nil }
        return .init(viewer: viewer, access: access,
                     seed: .init(type: type, ids: Array(ids), cast: cast, genres: meta?.genres ?? []))
    }

    @MainActor var current: Bool {
        let feedback = RecommendationFeedback.shared
        guard feedback.viewer == viewer, let mask = feedback.mask,
              seed.ids.allSatisfy({ mask.allows(type: seed.type, id: $0) }) else { return false }
        return access.isNavigationCurrent(profiles: .shared, core: .shared)
    }
}

struct CastMatchButton: View {
    let id, requestID, type: String
    @Binding var route: CastMatchRoute?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var unavailable = false

    var body: some View {
        if let viewer = feedback.viewer, type == "movie" || type == "series" {
            Button {
                route = CastMatchRoute.capture(viewer: viewer, id: id, requestID: requestID, type: type)
                unavailable = route == nil
            } label: {
                Label("More with this cast", systemImage: "person.2")
                    .frame(minHeight: 32)
            }
            .buttonStyle(ChipButtonStyle())
            .accessibilityHint("Find other titles with one or two of these performers.")
            .alert("Cast matches are unavailable for this title.", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}

extension View {
    /// Attach outside the lazy cast rail. Navigating to a result replaces the
    /// shared metadata slot and can temporarily remove the source title's rail.
    @MainActor func castMatchDestination(_ route: Binding<CastMatchRoute?>) -> some View {
        navigationDestination(isPresented: Binding(get: { route.wrappedValue != nil }, set: {
            if !$0 { route.wrappedValue = nil }
        })) {
            if let current = route.wrappedValue { CastMatchView(route: current) }
        }
    }
}

private struct CastMatchView: View {
    let route: CastMatchRoute
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var rails = HomeRailPreferences.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @State private var appeared = false
    @State private var publication = UUID()
    @State private var snapshot: (key: CastMatchVisit.Key, publication: UUID, matches: CastMatches?)?
    @State private var selected = Set<String>()
    @State private var destination: (route: HomeSurpriseRoute, aliases: Set<String>)?
    @State private var returnID: String?
    @FocusState private var focus: String?

    private var visit: CastMatchVisit? {
        guard appeared, phase == .active, route.current else { return nil }
        return CastMatchVisit.capture(for: route.viewer)
    }

    var body: some View {
        let current = visit
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    Text("More with this cast").screenTitleStyle().accessibilityAddTraits(.isHeader)
                    if let current {
                        if let snapshot, snapshot.key == current.key, snapshot.publication == publication {
                            if let matches = snapshot.matches {
                                results(matches, key: current.key)
                            } else {
                                Text("Couldn’t check which titles are hidden. Return to Home and try again.")
                            }
                        } else {
                            ProgressView().accessibilityLabel("Finding shared cast")
                        }
                    } else {
                        Text("No catalogues are available here. Return to Home and try again.")
                    }
                    #if os(tvOS)
                    Button("Back") { dismiss() }.buttonStyle(ChipButtonStyle())
                    #endif
                }
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .frame(maxWidth: Theme.Space.contentColumn, alignment: .leading)
                .padding(.horizontal, Theme.Space.screenInset)
                .padding(.vertical, Theme.Space.xl)
                .frame(maxWidth: .infinity)
            }
            .task(id: snapshot?.publication) {
                guard let returnID, let matches = snapshot?.matches else { return }
                self.returnID = nil
                guard matches.visible(selected).contains(where: { $0.id == returnID }) else { return }
                proxy.scrollTo(returnID, anchor: .center)
                await Task.yield()
                if !Task.isCancelled { focus = returnID }
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance(reservingSpace: true)
        #elseif os(iOS)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { appeared = true }
        .onDisappear { appeared = false; snapshot = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in publication = UUID() }
        .onReceive(CoreBridge.shared.$boardRows.dropFirst().receive(on: DispatchQueue.main)) { _ in publication = UUID() }
        .onReceive(CoreBridge.shared.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in publication = UUID() }
        .task(id: Request(key: current?.key, publication: publication)) {
            guard let current else { snapshot = nil; return }
            let version = publication
            snapshot = nil
            let details = CastMatchCredits.read(for: route.viewer)
            let matches = await current.project(seed: route.seed, details: details)
            guard !Task.isCancelled, version == publication, current.key == visit?.key else { return }
            selected.formIntersection(matches?.hits.flatMap(\.names) ?? [])
            snapshot = (current.key, version, matches)
        }
        .navigationDestination(isPresented: Binding(get: { destination != nil }, set: {
            if !$0 { destination = nil }
        })) {
            if let destination, route.current, let mask = feedback.mask,
               destination.aliases.allSatisfy({ mask.allows(type: destination.route.item.type, id: $0) }) {
                HomeSurpriseDestination(route: destination.route)
            }
        }
    }

    private struct Request: Equatable {
        let key: CastMatchVisit.Key?
        let publication: UUID
    }

    @ViewBuilder private func results(_ matches: CastMatches, key: CastMatchVisit.Key) -> some View {
        if matches.hits.isEmpty {
            Text("No shared cast found. Open other titles from Home to load more credits, then try again.")
                .fixedSize(horizontal: false, vertical: true)
        } else {
            var seen = Set<String>()
            let names = matches.hits.flatMap(\.names).filter { seen.insert($0).inserted }
            if names.count > 1 { filters(names) }
            let hits = matches.visible(selected)
            if hits.isEmpty {
                Text("No titles feature both performers. Choose another pair or clear the filters.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                    ForEach(hits) { hit in
                        result(hit, key: key).id(hit.id)
                    }
                }
                #if os(tvOS)
                .focusSection()
                #endif
            }
        }
    }

    private func filters(_ names: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Choose up to two performers").font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xs) {
                    Button("All") { selected.removeAll() }
                        .buttonStyle(ChipButtonStyle(selected: selected.isEmpty))
                        .accessibilityAddTraits(selected.isEmpty ? .isSelected : [])
                    ForEach(names, id: \.self) { name in
                        let chosen = selected.contains(name)
                        Button {
                            if chosen { selected.remove(name) }
                            else if selected.count < 2 { selected.insert(name) }
                        } label: {
                            HStack {
                                if chosen { Image(systemName: "checkmark").accessibilityHidden(true) }
                                Text(verbatim: name)
                            }
                        }
                        .buttonStyle(ChipButtonStyle(selected: chosen))
                        .disabled(!chosen && selected.count == 2)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
                .padding(.vertical, Theme.Space.xs)
                .padding(.horizontal, Theme.Space.xs)
            }
            #if os(tvOS)
            .focusSection()
            #endif
        }
    }

    private func result(_ hit: CastMatches.Hit, key: CastMatchVisit.Key) -> some View {
        let sorted = hit.names.filter(selected.contains) + hit.names.filter { !selected.contains($0) }
        let names = sorted.prefix(3).joined(separator: ", ")
        let genres = hit.genres.prefix(2).joined(separator: ", ")
        return Button {
            guard let current = visit, current.key == key, snapshot?.key == key, snapshot?.publication == publication,
                  snapshot?.matches?.visible(selected).contains(where: { $0.id == hit.id }) == true,
                  let card = current.card(for: hit),
                  let access = RandomPickUIAccess.capture(profiles: .shared, core: .shared),
                  route.current else { return }
            returnID = hit.id
            destination = (.init(item: HomeSurpriseItem(card), access: access), hit.aliases)
        } label: {
            HStack(spacing: Theme.Space.md) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    (hit.type == "movie" ? Text("Movie") : Text("Series"))
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    Text(verbatim: hit.title).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                    Text("With \(names)").font(Theme.Typography.body)
                    if !genres.isEmpty {
                        Text("Shared genres · \(genres)").font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward").accessibilityHidden(true)
            }
            .padding(Theme.Space.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowFocusStyle())
        .focused($focus, equals: hit.id)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens details")
    }
}
