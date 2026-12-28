import SwiftUI

/// tvOS Collections hub + the category browse screen it opens.
///
/// `TVCollectionsHub` is the compact band placed high on Home (and Discover): three horizontal rows of
/// TILES (Discover gradient cards, Streaming-service logo tiles, Genre tiles). Each tile is a focusable
/// `NavigationLink` into `TVCategoryBrowse`, which renders SUB-CATALOG pills over an infinite-scroll grid
/// (the `DiscoverView` idiom). Cards in the grid are ordinary `PosterCard`s, so they route to `DetailView`
/// and play through the engine like every other card. The hub only appears with a TMDB key set.

// MARK: - Hub

struct TVCollectionsHub: View {
    @ObservedObject var model: CollectionsHubModel
    /// Observed so hiding a category / whole section in Settings re-lays out the hub live.
    @ObservedObject private var prefs = CatalogPreferences.shared

    private var visibleDiscover: [DiscoverList] {
        guard !prefs.isCategoryHidden(HubCategoryKey.discoverSection) else { return [] }
        return model.discover.filter { !prefs.isCategoryHidden(HubCategoryKey.discover($0)) }
    }
    private var visibleGenres: [GenreSpec] {
        guard !prefs.isCategoryHidden(HubCategoryKey.genresSection) else { return [] }
        return model.genres.filter { !prefs.isCategoryHidden(HubCategoryKey.genre($0)) }
    }
    private var visibleDecades: [DecadeSpec] {
        guard !prefs.isCategoryHidden(HubCategoryKey.decadesSection) else { return [] }
        return model.decades.filter { !prefs.isCategoryHidden(HubCategoryKey.decade($0)) }
    }
    private var showStreaming: Bool { !prefs.isCategoryHidden(HubCategoryKey.streamingSection) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            if !visibleDiscover.isEmpty {
                section(title: "Discover", eyebrow: "Browse") {
                    ForEach(visibleDiscover, id: \.self) { list in
                        NavigationLink { TVCategoryBrowse(target: .discover(list)) } label: { DiscoverCardTile(list: list, backdrop: model.discoverBackdrops[list]) }
                            .buttonStyle(CardFocusStyle())
                    }
                }
            }
            if showStreaming, !model.providers.isEmpty {
                section(title: String(localized: "Streaming Services"), eyebrow: String(localized: "Browse by service")) {
                    ForEach(model.providers) { p in
                        NavigationLink { TVCategoryBrowse(target: .service(id: p.providerID, name: p.name)) } label: { TVServiceTile(provider: p) }
                            .buttonStyle(CardFocusStyle())
                    }
                }
            }
            if !visibleGenres.isEmpty {
                section(title: String(localized: "Browse by Genre"), eyebrow: String(localized: "Browse by genre")) {
                    ForEach(visibleGenres, id: \.self) { g in
                        NavigationLink { TVCategoryBrowse(target: .genre(g)) } label: { TVGenreTile(genre: g, backdrop: model.genreBackdrops[g.title]) }
                            .buttonStyle(CardFocusStyle())
                    }
                }
            }
            if !visibleDecades.isEmpty {
                section(title: "Browse by Decade", eyebrow: "Browse by decade") {
                    ForEach(visibleDecades, id: \.self) { d in
                        NavigationLink { TVCategoryBrowse(target: .decade(d)) } label: { TVDecadeTile(decade: d, cover: model.decadeCovers[d.title]) }
                            .buttonStyle(CardFocusStyle())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func section<Content: View>(title: String, eyebrow: String, @ViewBuilder _ tiles: () -> Content) -> some View {
        // A hub row is a plain stacked VStack, IDENTICAL in shape to the ordinary Home catalog rows
        // (CoreCatalogRowView / TopPicksRow): a RailHeader over a horizontal ScrollView, greedy full width.
        //
        // FOCUS-JUMP ROOT CAUSE (fixed here): each hub row used to carry its own `.focusSection()`. Stacking
        // several sibling focus sections vertically makes tvOS move focus by REGION heuristics, not tile-to-
        // tile nearest-neighbour: a D-pad DOWN from a row-1 tile then jumped straight to a row-3 tile,
        // skipping row 2 (Streaming Services), and you had to press UP from row 3 to reach row 2. The
        // ordinary Home rows never do this precisely because they are NOT focus sections - plain geometric
        // nearest-overlap steps row1 -> row2 -> row3 in order. Dropping the per-row focus section restores
        // that same correct top-to-bottom traversal for the hub. (Mirrors the iOSRootView PosterRail note,
        // where a per-rail focusSection was likewise removed for consuming/mis-routing directional moves.)
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            // `title` / `eyebrow` arrive as raw English keys; resolve them through the catalog so the hub
            // row headers follow the app language (RailHeader renders plain String, which does not localize).
            RailHeader(eyebrow: String(localized: LocalizedStringResource(stringLiteral: eyebrow)),
                       title: String(localized: LocalizedStringResource(stringLiteral: title)))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    tiles()
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Tiles

private let kHubCardWidth: CGFloat = 360
private let kHubTileWidth: CGFloat = 240

/// A cinematic Discover card (Trending / Popular / Latest / Upcoming): gradient + glyph + title + subtitle.
struct DiscoverCardTile: View {
    let list: DiscoverList
    /// Representative movie backdrop (resolved + daily-cached by CollectionsHubModel). The gradient is the
    /// base fallback, so a missing/slow backdrop still reads as a finished tile.
    var backdrop: String? = nil
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: list.gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
            if backdrop != nil { RemoteCover(url: backdrop) }
            // Bottom-up scrim like TVGenreTile so the title/subtitle stay legible over real artwork.
            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.25), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            Image(systemName: list.symbol)
                .font(.system(size: 40, weight: .bold))
                .foregroundStyle(Theme.Palette.accent.opacity(list.accentOpacity))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(Theme.Space.lg)
            VStack(alignment: .leading, spacing: 4) {
                Text(LocalizedStringKey(list.title)).font(.system(size: 26, weight: .bold)).foregroundStyle(.white)
                Text(LocalizedStringKey(list.subtitle)).font(.system(size: 16, weight: .medium)).foregroundStyle(.white.opacity(0.85)).lineLimit(2)
            }
            .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
            .padding(Theme.Space.lg)
        }
        .frame(width: kHubCardWidth, height: kHubCardWidth * 0.52)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// H1/H14 curated brand-color map for the major streaming services, so a service tile reads as a clean,
/// first-party brand card (the provider mark on the brand's flat color) rather than a zoomed-crop of the
/// TMDB logo (the rejected fill-crop) or a tiny icon in a grey box. Keyed by TMDB `providerID` first (stable)
/// with a name-substring fallback for regional duplicates. Anything unmapped falls back to a neutral obsidian
/// surface, so the tile still reads cleanly. Colors are the brands' recognizable flat backgrounds.
/// NOTE: the identical map + tile treatment should live in SourcesShared so iOS/Mac (H1) share it; that
/// refactor is a separate change. This tvOS-local copy keeps H14 self-contained + compiling.
enum ProviderBrand {
    /// The flat brand background for a provider, or nil when it isn't one of the curated majors.
    static func color(for provider: TMDBClient.ProviderTile) -> Color? {
        if let byID = byProviderID[provider.providerID] { return byID }
        let n = provider.name.lowercased()
        for (needle, color) in bySubstring where n.contains(needle) { return color }
        return nil
    }

    // TMDB watch-provider ids for the well-known majors.
    private static let byProviderID: [Int: Color] = [
        8: netflix,      // Netflix
        337: disney,     // Disney Plus
        2: appleBlack, 350: appleBlack,   // Apple TV + Apple TV Plus (both map to Apple black; H1 dedupe keeps one)
        9: prime, 10: prime, 119: prime,  // Amazon / Prime Video variants
        15: hulu,        // Hulu
        1899: hboMax, 384: hboMax, 1825: hboMax,   // Max / HBO Max
        531: paramount,  // Paramount Plus
        386: peacock,    // Peacock
    ]

    private static let bySubstring: [(String, Color)] = [
        ("netflix", netflix), ("disney", disney), ("apple", appleBlack),
        ("prime", prime), ("amazon", prime), ("hulu", hulu),
        ("hbo", hboMax), ("max", hboMax), ("paramount", paramount), ("peacock", peacock),
    ]

    // Recognizable flat brand backgrounds (sRGB).
    private static let netflix   = Color(red: 0.08, green: 0.08, blue: 0.09)   // near-black
    private static let disney    = Color(red: 0.04, green: 0.09, blue: 0.30)   // deep navy
    private static let appleBlack = Color(red: 0.07, green: 0.07, blue: 0.08)
    private static let prime     = Color(red: 0.00, green: 0.66, blue: 0.86)   // Prime blue
    private static let hulu      = Color(red: 0.11, green: 0.13, blue: 0.16)
    private static let hboMax    = Color(red: 0.09, green: 0.05, blue: 0.24)   // Max deep purple/navy
    private static let paramount = Color(red: 0.00, green: 0.40, blue: 0.98)
    private static let peacock   = Color(red: 0.10, green: 0.10, blue: 0.12)
}

/// A streaming-service tile (H14 / H1): a CLEAN dedicated brand card. The provider mark is rendered at a
/// modest size (`.fit`, never cropped) CENTERED on the brand's flat color (curated map for the majors, a
/// neutral obsidian surface otherwise), so it reads like a first-party app tile rather than a zoomed-crop
/// (rejected) or a tiny icon in a grey box. No bundled brand assets: the mark is the TMDB logo, the color
/// is what makes it a branded card. Matches the intended one-shared-treatment iOS/Mac design.
struct TVServiceTile: View {
    let provider: TMDBClient.ProviderTile
    var body: some View {
        ZStack {
            if let style = ProviderBrandLogo.brandStyle(for: provider.providerID),
               let slug = ProviderBrandLogo.bundledLogoName(for: provider.providerID),
               let bundled = BundledLogo.rawImage(named: slug) {
                // Full-bleed brand tile (the Apple TV look): the brand's OWN color fills the whole pill edge to
                // edge (a top->bottom gradient; top == bottom reads as a flat solid), with the bundled logo
                // centered on top - tinted white on dark/saturated fills, natural color on light fills (Netflix
                // red on white). No inset plate, no letters.
                LinearGradient(colors: [style.top, style.bottom], startPoint: .top, endPoint: .bottom)
                bundled
                    .renderingMode(style.tintWhite ? .template : .original)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(.white)
                    .frame(width: kHubCardWidth * 0.62, height: kHubCardWidth * 0.52 * 0.62)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let slug = ProviderBrandLogo.bundledLogoName(for: provider.providerID),
                      let bundled = BundledLogo.image(named: slug) {
                // No curated brand style but we still bundle the mark: keep the plated look on the flat brand
                // color so a long-tail bundled mark (Plex, YouTube, SonyLIV, Zee5) is never a blank box.
                (ProviderBrand.color(for: provider) ?? Theme.Palette.surface2)
                bundled
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: kHubCardWidth * 0.82, height: kHubCardWidth * 0.52 * 0.72)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if provider.logoURL != nil {
                (ProviderBrand.color(for: provider) ?? Theme.Palette.surface2)
                // Fallback for the long tail we don't bundle: the TMDB mark, filling the tile too, .fit so a
                // wordmark logo is never cropped. `brandName` gives RemoteLogo the provider FULL NAME to show
                // while loading / on failure, so a long-tail tile is never an empty box and never a bare letter.
                RemoteLogo(url: provider.logoURL, brandName: provider.name)
                    .frame(width: kHubCardWidth * 0.86, height: kHubCardWidth * 0.52 * 0.76)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // No brand style, no bundled mark, no logoURL: the flat brand color (neutral fallback) with the
                // provider FULL NAME, never a bare single letter.
                (ProviderBrand.color(for: provider) ?? Theme.Palette.surface2)
                Text(provider.name).font(.system(size: 24, weight: .bold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center).padding(Theme.Space.md)
            }
        }
        .frame(width: kHubCardWidth, height: kHubCardWidth * 0.52)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// A genre tile: real representative artwork (resolved async) under a legibility scrim, with the genre's
/// symbol + name. The tint gradient is the base and the fallback until/unless a backdrop resolves.
struct TVGenreTile: View {
    let genre: GenreSpec
    let backdrop: String?
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [genre.tint.opacity(0.9), genre.tint.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
            if backdrop != nil { RemoteCover(url: backdrop) }
            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.2), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: genre.symbol).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
                Text(LocalizedStringKey(genre.title)).font(.system(size: 20, weight: .bold)).foregroundStyle(.white).lineLimit(1)
            }
            .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
            .padding(Theme.Space.md)
        }
        .frame(width: kHubCardWidth, height: kHubCardWidth * 0.52)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// A browse-by-decade tile: the same ember-tinted card as TVGenreTile with a calendar glyph and the decade
/// label. A representative decade poster (resolved + daily-cached by CollectionsHubModel via the /cover edge)
/// paints behind the scrim when present; an empty/missing cover keeps the plain ember gradient.
struct TVDecadeTile: View {
    let decade: DecadeSpec
    /// Representative decade poster URL (CollectionsHubModel.decadeCovers). Nil = the gradient carries the tile.
    var cover: String? = nil
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [decade.tint.opacity(0.9), decade.tint.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
            // The cover is a PORTRAIT poster; an unbounded `.fill` child grows the ZStack to the poster's
            // filled height (360x540), the outer 360x187 frame then centers that oversized stack, and the
            // bottom-anchored decade label lands OUTSIDE the visible clip (the "image but no name" tile).
            // Bounding the image to the tile frame keeps the stack, scrim and label inside the card.
            if let cover, !cover.isEmpty {
                RemoteCover(url: cover)
                    .frame(width: kHubCardWidth, height: kHubCardWidth * 0.52)
                    .clipped()
            }
            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.2), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: decade.symbol).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
                Text(decade.title).font(.system(size: 20, weight: .bold)).foregroundStyle(.white).lineLimit(1)
            }
            .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
            .padding(Theme.Space.md)
        }
        .frame(width: kHubCardWidth, height: kHubCardWidth * 0.52)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// A small cached remote logo, `.fit`-scaled, composited onto the SAME warm near-white plate the bundled
/// majors use (#95): the bare TMDB mark drawn straight onto the dark brand tile read as "very dark", and a
/// cropped w300 raster read as "incomplete"; plating the decoded mark makes it legible and keeps it whole,
/// pixel-consistent with the iOS/Mac tiles. Uses the shared URLCache (returnCacheDataElseLoad); a cancel
/// (scrolled away) just retries on the next appear.
struct RemoteLogo: View {
    let url: String?
    /// The provider's FULL NAME, shown on the shared plate while the mark loads or on failure so a long-tail
    /// tile is never an empty box and NEVER a bare single letter (owner: show the provider full name, e.g.
    /// Hulu / Peacock, when there is no logo). Empty hides the fallback (parity with iOS iOSServiceTile).
    var brandName: String = ""
    @State private var plated: Image?
    // The rasterized plate is 300x190 (see BundledLogo.Plate), so the SwiftUI fallback plate fits that same
    // aspect inside the caller's frame and stays pixel-consistent with a decoded+plated mark.
    private let plateAspect: CGFloat = 300.0 / 190.0
    var body: some View {
        Group {
            if let plated {
                plated.resizable().aspectRatio(contentMode: .fit)
            } else if !brandName.isEmpty {
                // Same warm near-white plate + dark ink the iOS tile uses; the full name reads on the plate
                // (>= 4.5:1). Fit the plate aspect inside the frame so it lands where the decoded mark would.
                GeometryReader { geo in
                    let plateW = min(geo.size.width, geo.size.height * plateAspect)
                    let plateH = plateW / plateAspect
                    RoundedRectangle(cornerRadius: plateW * BundledLogo.plateCornerFraction, style: .continuous)
                        .fill(BundledLogo.plateFill)
                        .overlay(
                            Text(brandName)
                                .font(.system(size: plateH * 0.20, weight: .heavy))
                                .foregroundStyle(Color.black.opacity(0.62))
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.6)
                                .padding(.horizontal, plateW * 0.10)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: plateW * BundledLogo.plateCornerFraction, style: .continuous)
                                .stroke(.black.opacity(0.10), lineWidth: 1)
                        )
                        .frame(width: plateW, height: plateH)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            } else {
                Color.clear
            }
        }
        .task(id: url) { await load() }
    }
    private func load() async {
        // Shared poster loader (dedicated large URLCache, bounded concurrency, OFF-MAIN ImageIO decode) instead
        // of URLSession.shared + a main-thread UIImage(data:), which decoded a full-size mark on the main actor
        // per tile and thrashed the tiny 4MB shared cache. Composite the downsampled mark onto the shared plate
        // so the long tail matches the bundled majors: the plate is a rounded rect a touch wider than tall, so
        // the caller's `.fit` sees a mark already padded and centered.
        guard let img = await PosterImageLoader.load(url, maxPixel: 600) else { return }
        plated = BundledLogo.plated(img)
    }
}

/// A cached remote cover image, `.fill`-scaled (for genre tiles). The host frame + clipShape clip the
/// overflow. Same URLCache policy as `RemoteLogo`; a cancel just retries on the next appear.
struct RemoteCover: View {
    let url: String?
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().aspectRatio(contentMode: .fill) }
            else { Color.clear }
        }
        .task(id: url) { await load() }
    }
    private func load() async {
        // Shared poster loader (dedicated large URLCache, bounded concurrency, OFF-MAIN ImageIO decode) instead
        // of URLSession.shared + a main-thread UIImage(data:); genre covers are landscape art downsampled to a
        // sane on-card size.
        if let img = await PosterImageLoader.load(url, maxPixel: 900) { image = img }
    }
}

// A detail selection owns one return. Appending pages keeps its route, but a new selection,
// viewer, navigation grant or intentional tab reset retires it before either scroll or focus.
@MainActor struct TVPosterReturn<Route: Hashable> {
    private struct Selection {
        let id = UUID()
        let route: Route
        let key: [String]
        let access: TVArtworkAccess
        let tabTokens: [String: Int]
    }

    private struct FilterChange {
        let filter: [String]
        let access: TVArtworkAccess
        let tabTokens: [String: Int]
        var down = false
        var waitingForResults = false
    }

    private var change: FilterChange?
    private var selection: Selection?
    private var awaitingLayout = false
    var hasSelection: Bool { selection != nil || change != nil }

    mutating func changedFilter(_ filter: [String]) {
        cancel()
        guard let access = TVArtworkAccess() else { return }
        change = FilterChange(filter: filter, access: access, tabTokens: TabScrollToTop.shared.tokens)
    }

    /// Let native focus traverse the controls. Only redirect its first entry into the
    /// posters, or remember an unsuccessful Down while the new page is still loading.
    mutating func remoteMove(down: Bool, failed: Bool) {
        guard down, change != nil else { cancel(); return }
        change?.down = true
        change?.waitingForResults = failed
    }

    func wantsFirst(cardFocused: Bool) -> Bool {
        guard let change, change.down else { return false }
        return cardFocused || change.waitingForResults
    }

    mutating func beginFirst(_ route: Route, key: [String], filter: [String],
                             _ visible: (Route) -> Bool) -> [String]? {
        guard let change, change.down else { return nil }
        // The old grid can accept Down just before it disappears. Keep that intent
        // while the spinner replaces its card and focus temporarily returns to nil.
        guard change.filter == filter else {
            self.change?.waitingForResults = true
            return nil
        }
        self.change = nil
        selection = Selection(route: route, key: key, access: change.access, tabTokens: change.tabTokens)
        return begin(visible)
    }

    func handlesBack(scrolled: Bool, detailOpen: Bool, focused: [String]?,
                     firstRow: some Sequence<[String]>) -> Bool {
        guard scrolled, !detailOpen, let focused else { return false }
        return !firstRow.contains(focused)
    }

    mutating func select(_ route: Route, key: [String]) {
        cancel()
        guard let access = TVArtworkAccess() else { return }
        selection = Selection(route: route, key: key, access: access, tabTokens: TabScrollToTop.shared.tokens)
    }

    private func current(_ choice: Selection, _ visible: (Route) -> Bool) -> Bool {
        choice.access.isCurrent && choice.tabTokens == TabScrollToTop.shared.tokens && visible(choice.route)
    }

    mutating func validate(_ visible: (Route) -> Bool) {
        if let choice = selection, !current(choice, visible) { cancel() }
    }

    mutating func begin(_ visible: (Route) -> Bool) -> [String]? {
        guard !awaitingLayout, let choice = selection else { return nil }
        guard current(choice, visible) else { cancel(); return nil }
        awaitingLayout = true
        return choice.key
    }

    func ticket(for key: [String]) -> UUID? {
        awaitingLayout && selection?.key == key ? selection?.id : nil
    }

    mutating func finish(_ ticket: UUID, key: [String], _ visible: (Route) -> Bool) -> Bool {
        guard let choice = selection, self.ticket(for: key) == ticket else { return false }
        defer { cancel() }
        return current(choice, visible)
    }

    mutating func focusMoved(from previous: [String]?, to key: [String]?) {
        // On Back tvOS can seat an initial default poster before it lays out our card.
        // Directional input also sends a focus heading, even on this first assignment.
        guard awaitingLayout, previous != nil, key != selection?.key else { return }
        cancel()
    }

    mutating func cancel() {
        change = nil
        selection = nil
        awaitingLayout = false
    }
}

extension View {
    /// Attach the probe only to the requested card. A lazy grid can create the card before
    /// it reaches the viewport, so a single run-loop turn cannot prove it can receive focus.
    func whenPosterVisible(_ ticket: UUID?, focus: @escaping (UUID) -> Void) -> some View {
        overlay {
            if let ticket {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onGeometryChange(for: Bool.self) { geometry in
                        guard let viewport = geometry.bounds(of: .scrollView(axis: .vertical)) else { return false }
                        return CGRect(origin: .zero, size: geometry.size).intersects(viewport)
                    } action: { visible in
                        if visible { focus(ticket) }
                    }
                    .id(ticket)
            }
        }
    }

    /// Observe a directional move without taking ownership of native remote navigation.
    func onPosterRemoteMove(_ move: @escaping (_ down: Bool, _ failed: Bool) -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIFocusSystem.movementDidFailNotification))) { note in
            let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext
            let failed = note.name == UIFocusSystem.movementDidFailNotification
            if failed || context?.focusHeading.isEmpty == false {
                move(context?.focusHeading.contains(.down) == true, failed)
            }
        }
    }
}

private extension MetaPreview {
    var posterKey: [String] { [type, id] }
}

// MARK: - Category browse (sub-catalog pills + grid)

struct TVCategoryBrowse: View {
    let target: HubTarget

    @StateObject private var focusOwner = FocusedItemOwner()   // owned, not observed: focus re-renders only the hero
    private var focusModel: FocusedItemModel { focusOwner.model }
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @ObservedObject private var apiKeys = ApiKeys.shared
    // Watched check + dim on catalog covers (#111): one shared per-profile id set, O(1) per card.
    @ObservedObject private var watchedIndex = WatchedIndex.shared

    @State private var selectedID: String = ""
    @State private var items: [MetaPreview] = []
    @State private var seen = Set<[String]>()
    private struct Destination: Hashable {
        let hub: HubTarget
        let source: String
        let region: String
        let revision: UUID
        let type: String
        let id: String
    }
    @State private var revision = UUID()
    @State private var detail: Destination?
    @State private var posterReturn = TVPosterReturn<Destination>()
    @FocusState private var focusedTitle: [String]?
    @FocusState private var focusedPill: String?
    @State private var scrolled = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.engineObservationActive) private var engineActive
    @State private var page = 1
    @State private var done = false
    /// Why the provider returned no items, including a later page that can be retried.
    @State private var emptyCause: CatalogRowResolution.CatalogEmptyCause?
    @State private var loadTask: Task<Void, Never>?
    /// Retiring a load invalidates the page result even if the provider returns after cancellation.
    @State private var loadGeneration = 0
    @State private var isVisible = false
    @State private var resumePageOnAppear = false

    private var subs: [SubCatalog] { CollectionsCatalog.subCatalogs(for: target, region: TMDBClient.deviceRegion) }

    /// Cell widths and counts come from `TVGridMetrics` (SharedUI.swift), the single source shared with
    /// the Home poster wall (#105); see its doc comment for the #104 footprint math and the 145
    /// cell-vs-card overlap regression.
    private var columns: [GridItem] {
        catalogPrefs.landscapeCards && apiKeys.hasTMDB
            ? Array(repeating: GridItem(.fixed(TVGridMetrics.landscapeCellWidth), spacing: Theme.Space.lg), count: TVGridMetrics.landscapeColumns)
            : Array(repeating: GridItem(.fixed(TVGridMetrics.posterCellWidth), spacing: Theme.Space.lg), count: TVGridMetrics.posterColumns)
    }

    var body: some View {
        ZStack {
            BrowseHeroBackdrop(model: focusModel, detailsBottom: 520)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Text(LocalizedStringKey(target.title)).screenTitleStyle().padding(.horizontal, Theme.Space.screenEdge)
                            .scrollToTopAnchor()
                        pills
                        grid
                        if !items.isEmpty && done && canRetryPage {
                            emptyState
                        }
                    }
                    .padding(.top, Theme.Space.sm)
                    .padding(.bottom, Theme.Space.xl)
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 1
                } action: { _, moved in scrolled = moved }
                .onExitCommand(perform: topAction(proxy))
                .onChange(of: firstRequestedPoster) { _, key in
                    guard let key, let item = items.first, key == item.posterKey else { return }
                    let target = destination(for: item)
                    if let first = posterReturn.beginFirst(target, key: key, filter: [selectedID], visibleReturn) {
                        proxy.scrollTo(first, anchor: .center)
                    }
                }
                .task(id: detail) {
                    guard detail == nil, engineActive, scenePhase == .active,
                          let key = posterReturn.begin(visibleReturn) else { return }
                    proxy.scrollTo(key, anchor: .center)
                }
            }
            .heroBottomStrip()
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .navigationDestination(item: $detail) { destination in
            DetailView(type: destination.type, id: destination.id)
        }
        .onPosterRemoteMove { down, failed in
            if isVisible, detail == nil, posterReturn.hasSelection {
                posterReturn.remoteMove(down: down, failed: failed)
            }
        }
        .onChange(of: focusedTitle) { previous, current in
            if posterReturn.hasSelection { posterReturn.focusMoved(from: previous, to: current) }
        }
        .onChange(of: engineActive && scenePhase == .active) { _, active in
            if !active && detail == nil { posterReturn.cancel() }
        }
        .onAppear {
            isVisible = true
            if selectedID.isEmpty {
                if let first = subs.first { select(first.id, userInitiated: false) }
            } else if items.isEmpty || resumePageOnAppear {
                resumePageOnAppear = false
                loadNext()
            }
        }
        .onDisappear {
            guard isVisible else { return }
            isVisible = false
            if detail == nil { posterReturn.cancel() }
            resumePageOnAppear = loadTask != nil
            cancelLoad()
        }
    }

    private var firstRequestedPoster: [String]? {
        guard isVisible, detail == nil, engineActive, scenePhase == .active,
              posterReturn.wantsFirst(cardFocused: focusedTitle != nil) else { return nil }
        return items.first?.posterKey
    }

    private func topAction(_ proxy: ScrollViewProxy) -> (() -> Void)? {
        guard isVisible, engineActive, scenePhase == .active,
              posterReturn.handlesBack(scrolled: scrolled, detailOpen: detail != nil, focused: focusedTitle,
                                       firstRow: items.prefix(columns.count).lazy.map(\.posterKey)) else { return nil }
        return {
            posterReturn.cancel()
            proxy.scrollTo(ScrollToTopAnchor.id, anchor: .top)
            focusedPill = selectedID
        }
    }

    private var pills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                ForEach(subs) { sub in
                    Button { select(sub.id) } label: { Text(LocalizedStringKey(sub.title)).lineLimit(1) }
                        .buttonStyle(ChipButtonStyle(selected: sub.id == selectedID))
                        .focused($focusedPill, equals: sub.id)
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.xs)
        }
    }

    @ViewBuilder private var grid: some View {
        if items.isEmpty {
            if done {
                emptyState
            } else {
                BigSpinner().padding(Theme.Space.xxl).frame(maxWidth: .infinity)
            }
        } else {
            LazyVGrid(columns: columns, spacing: Theme.Space.xl) {
                ForEach(items, id: \.posterKey) { item in
                    let destination = destination(for: item)
                    PosterCard(title: item.name, poster: item.poster, type: item.type, id: item.id,
                               isWatched: watchedIndex.ids.contains(item.id),
                               width: TVGridMetrics.posterCellWidth, landscapeWidth: TVGridMetrics.landscapeCellWidth,
                               menu: .catalog,
                               onFocus: { focusModel.focus(hero(for: item)) },
                               onDetails: {
                                   guard isVisible, detail == nil, visibleReturn(destination) else { return }
                                   posterReturn.select(destination, key: item.posterKey)
                                   detail = destination
                               })
                        .id(item.posterKey)
                        .focused($focusedTitle, equals: item.posterKey)
                        .whenPosterVisible(posterReturn.ticket(for: item.posterKey)) { ticket in
                            guard detail == nil, engineActive, scenePhase == .active,
                                  posterReturn.finish(ticket, key: item.posterKey, visibleReturn) else { return }
                            focusedTitle = item.posterKey
                        }
                        .onAppear { if item.posterKey == items.last?.posterKey { loadNext() } }
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge)
            .padding(.top, Theme.Space.sm)
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Space.sm) {
            Text(LocalizedStringKey(CatalogRowResolution.emptyGridMessage(cause: emptyCause ?? .region, isServiceTarget: target.isService)))
                .font(Theme.Typography.label)
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.Palette.textSecondary)
            if canRetryPage {
                Button("Try Again", action: retryPage)
                    .buttonStyle(ChipButtonStyle(selected: false))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Space.xxl)
    }

    private func destination(for item: MetaPreview) -> Destination {
        Destination(hub: target, source: selectedID, region: TMDBClient.deviceRegion,
                    revision: revision, type: item.type, id: item.id)
    }

    private func visibleReturn(_ destination: Destination) -> Bool {
        target == destination.hub && selectedID == destination.source && revision == destination.revision
            && TMDBClient.deviceRegion == destination.region
            && items.lazy.filter { $0.type == destination.type && $0.id == destination.id }.prefix(2).count == 1
    }

    private func select(_ id: String, userInitiated: Bool = true) {
        posterReturn.cancel()
        guard id != selectedID || (items.isEmpty && loadTask == nil) else { return }
        focusModel.resetFocus()
        cancelLoad()
        revision = UUID()
        selectedID = id
        if userInitiated { posterReturn.changedFilter([id]) }
        items = []; seen = []; page = 1; done = false; emptyCause = nil
        loadNext()
    }

    private func cancelLoad() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
    }

    private var canRetryPage: Bool {
        emptyCause == .network || emptyCause == .rateLimited || emptyCause == .parseFailure
    }

    private func retryPage() {
        posterReturn.cancel()
        guard isVisible, done, canRetryPage else { return }
        done = false
        emptyCause = nil
        loadNext()
    }

    private func loadNext() {
        guard isVisible, loadTask == nil, !done, let sub = subs.first(where: { $0.id == selectedID }) else { return }
        let generation = loadGeneration
        let requestedPage = page
        loadTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let next = await sub.load(requestedPage)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            loadTask = nil
            if next.items.isEmpty { emptyCause = next.cause; done = true; return }
            page += 1
            let fresh = next.items.filter { seen.insert($0.posterKey).inserted }
            items.append(contentsOf: fresh)
            if focusModel.hero == nil, let first = items.first { focusModel.seedIfEmpty(hero(for: first)) }
        }
    }

    private func hero(for item: MetaPreview) -> FocusedHero {
        FocusedHero(id: item.id, type: item.type, title: item.name,
                    backdrop: item.poster, metaLine: item.type.capitalized, overview: nil, genreLine: nil)
    }
}

// MARK: - Streaming services picker (Settings)

/// Settings screen to CHOOSE and reorder the streaming-service tiles on Home and Discover. tvOS has no drag
/// gesture, so "Your services" rows carry Up / Down / Remove; "All services" is a LazyVStack of every service
/// TMDB knows, each with Add. With nothing chosen the hub shows every service in the region (AUTO), exactly as
/// before. Rows load through RemoteLogo (PosterImageLoader: dedicated cache, bounded concurrency, off-main
/// decode); both lists are LazyVStacks so neither ever instantiates all of its rows at once.
struct TVReorderServicesView: View {
    @ObservedObject private var model = CollectionsHubModel.shared
    @State private var allServices: [TMDBClient.ProviderTile] = []

    private var selectedIDs: Set<Int> { Set(model.providers.map(\.providerID)) }
    private var addable: [TMDBClient.ProviderTile] { allServices.filter { !selectedIDs.contains($0.providerID) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Streaming Services").screenTitleStyle().padding(.horizontal, Theme.Space.screenEdge)
                Text("Choose and reorder the services on Home and Discover. With none chosen, every service in your region shows.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.screenEdge).padding(.bottom, Theme.Space.sm)

                sectionHeader("Your services")
                // LazyVStack (matching "All services" below) so a user with dozens of pinned services does not
                // instantiate every row at once. Row identity (stable \.element.id), order, and the Up/Down/Remove
                // controls are unchanged; interactive adjacent swaps act only on on-screen rows, so focus is
                // preserved exactly as with the eager stack, the same pattern the shipped All-services list uses.
                LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                    ForEach(Array(model.providers.enumerated()), id: \.element.id) { index, provider in
                        yourServiceRow(index: index, provider: provider)
                    }
                }

                sectionHeader("All services")
                LazyVStack(alignment: .leading, spacing: Theme.Space.xs) {
                    ForEach(addable) { provider in allServiceRow(provider) }
                }
            }
            .padding(.vertical, Theme.Space.lg)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear { model.load() }
        .task { allServices = await model.allServices() }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.system(size: 24, weight: .bold)).foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, Theme.Space.screenEdge).padding(.top, Theme.Space.sm)
    }

    private func yourServiceRow(index: Int, provider: TMDBClient.ProviderTile) -> some View {
        HStack(spacing: Theme.Space.md) {
            Text("\(index + 1)").font(.system(size: 18, weight: .bold))
                .foregroundStyle(Theme.Palette.textTertiary).frame(width: 44)
            if provider.logoURL != nil { RemoteLogo(url: provider.logoURL).frame(width: 70, height: 40) }
            Text(provider.name).font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.Palette.textPrimary)
            Spacer()
            Button { move(index, by: -1) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(ChipButtonStyle(selected: false)).disabled(index == 0)
            Button { move(index, by: 1) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(ChipButtonStyle(selected: false)).disabled(index == model.providers.count - 1)
            Button { model.removeService(provider.providerID) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(ChipButtonStyle(selected: false))
        }
        .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.sm)
    }

    private func allServiceRow(_ provider: TMDBClient.ProviderTile) -> some View {
        HStack(spacing: Theme.Space.md) {
            if provider.logoURL != nil { RemoteLogo(url: provider.logoURL).frame(width: 70, height: 40) }
            Text(provider.name).font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.Palette.textPrimary)
            Spacer()
            Button { model.addService(provider.providerID) } label: { Image(systemName: "plus.circle.fill") }
                .buttonStyle(ChipButtonStyle(selected: false))
        }
        .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.sm)
    }

    private func move(_ index: Int, by delta: Int) {
        let target = index + delta
        guard target >= 0, target < model.providers.count else { return }
        var ids = model.providers.map(\.providerID)
        ids.swapAt(index, target)
        model.reorder(to: ids)
    }
}

// MARK: - Discover personalization (region + category on/off), tvOS

/// tvOS Settings screen for the Discover pack: a REGION picker (device region default, overridable) plus
/// per-category / per-section show-hide rows for the Discover cards, the Streaming-Services section, and each
/// genre tile. Binds to the shared `CatalogPreferences`, persists per-profile, and republishes so the live
/// hub re-lays out. Defaults reproduce today's behavior (device region, nothing hidden).
struct TVDiscoverSettingsView: View {
    @ObservedObject private var prefs = CatalogPreferences.shared

    /// (tag, label) region rows: "auto" = follow device region (nil override), then the common list.
    private var regionOptions: [(id: String, label: String)] {
        [("auto", String(localized: "Device region"))] + DiscoverRegions.common.map { ($0.code, $0.label) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Discover & Region").screenTitleStyle().padding(.horizontal, Theme.Space.screenEdge)

                choiceRow(String(localized: "Region"), regionOptions, selection: Binding(
                    get: { prefs.regionOverride ?? "auto" },
                    set: { prefs.regionOverride = ($0 == "auto") ? nil : $0 }))
                Text("Orders streaming services and scopes catalogs to this region. Device region follows your Apple TV setting.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.screenEdge)

                categoryRow(String(localized: "Discover cards"), key: HubCategoryKey.discoverSection)
                categoryRow(String(localized: "Streaming services"), key: HubCategoryKey.streamingSection)
                categoryRow(String(localized: "Genres"), key: HubCategoryKey.genresSection)
                categoryRow(String(localized: "Decades"), key: HubCategoryKey.decadesSection)
                Text("Hide a whole section from Home and Discover.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.screenEdge)

                if !prefs.isCategoryHidden(HubCategoryKey.discoverSection) {
                    Text("Discover Cards").font(Theme.Typography.sectionTitle)
                        .foregroundStyle(Theme.Palette.textPrimary).padding(.horizontal, Theme.Space.screenEdge).padding(.top, Theme.Space.md)
                    ForEach(DiscoverList.allCases, id: \.self) { list in
                        categoryRow(list.title, key: HubCategoryKey.discover(list))
                    }
                }

                if !prefs.isCategoryHidden(HubCategoryKey.genresSection) {
                    Text("Genres").font(Theme.Typography.sectionTitle)
                        .foregroundStyle(Theme.Palette.textPrimary).padding(.horizontal, Theme.Space.screenEdge).padding(.top, Theme.Space.md)
                    ForEach(CollectionsHubModel.genreList, id: \.self) { g in
                        categoryRow(g.title, key: HubCategoryKey.genre(g))
                    }
                }

                if !prefs.isCategoryHidden(HubCategoryKey.decadesSection) {
                    Text("Decades").font(Theme.Typography.sectionTitle)
                        .foregroundStyle(Theme.Palette.textPrimary).padding(.horizontal, Theme.Space.screenEdge).padding(.top, Theme.Space.md)
                    ForEach(CollectionsHubModel.decadeList, id: \.self) { d in
                        categoryRow(d.title, key: HubCategoryKey.decade(d))
                    }
                }
            }
            .padding(.vertical, Theme.Space.lg)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    /// A Show/Hide choice row for one hub category (stored set holds HIDDEN keys).
    private func categoryRow(_ label: String, key: String) -> some View {
        choiceRow(label, [("1", String(localized: "Show")), ("0", String(localized: "Hide"))], selection: Binding(
            get: { prefs.isCategoryHidden(key) ? "0" : "1" },
            set: { prefs.setCategoryHidden(key, $0 == "0") }))
    }

    /// A segmented choice row (mirrors SettingsView.choiceRow so this screen matches the settings look).
    private func choiceRow(_ label: String, _ options: [(id: String, label: String)], selection: Binding<String>) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.md) {
            Text(LocalizedStringKey(label)).font(.system(size: 22, weight: .medium))
                .foregroundStyle(Theme.Palette.textPrimary).frame(width: 320, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(options, id: \.id) { opt in
                        Button { selection.wrappedValue = opt.id } label: { Text(LocalizedStringKey(opt.label)) }
                            .buttonStyle(ChipButtonStyle(selected: selection.wrappedValue == opt.id))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.xs)
        .focusSection()
    }
}
