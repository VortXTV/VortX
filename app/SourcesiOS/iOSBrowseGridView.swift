import SwiftUI

/// iOS / Mac Collections hub + the category browse screen it opens (the touch/Mac twin of the tvOS
/// `TVCollectionsHub` / `TVCategoryBrowse`). The hub is a band of TILES placed high on Home (and Discover):
/// Discover gradient cards, Streaming-service logo tiles, and Genre tiles. Each tile is a value-based
/// `NavigationLink` that pushes `iOSCategoryBrowse`, which renders SUB-CATALOG pills over the shared
/// paginated `PosterGrid`. Grid cards push `iOSDetailView` through the screen's `NavigationPath`, so they
/// play through the engine like every other card. The hub only appears with a TMDB key set.

// MARK: - Hub

struct iOSCollectionsHub: View {
    @ObservedObject var model: CollectionsHubModel
    /// Observed so hiding a category / whole section in Settings re-lays out the hub live.
    @ObservedObject private var prefs = CatalogPreferences.shared
    #if os(iOS)
    /// Drives the 2-up phone tile sizing (#19); regular (iPad) and macOS keep the wider rail tiles.
    @Environment(\.horizontalSizeClass) private var hSizeClass
    #endif
    /// Measured viewport width the tile size derives from (0 until the first layout pass lands).
    @State private var containerWidth: CGFloat = 0

    /// Category tiles sized to the viewport (#19): exactly 2 per row on a compact iPhone (the owner's
    /// "2 per row, not 3"), ~4 per row on iPad/Mac. Falls back to the legacy fixed width pre-measure.
    private var tileWidth: CGFloat {
        #if os(iOS)
        let compact = hSizeClass == .compact
        #else
        let compact = false
        #endif
        return iOSPillMetrics.hubTileWidth(container: containerWidth, compact: compact)
    }

    /// The Discover cards the user has NOT hidden (whole section off => empty).
    private var visibleDiscover: [DiscoverList] {
        guard !prefs.isCategoryHidden(HubCategoryKey.discoverSection) else { return [] }
        return model.discover.filter { !prefs.isCategoryHidden(HubCategoryKey.discover($0)) }
    }
    /// The genre tiles the user has NOT hidden (whole section off => empty).
    private var visibleGenres: [GenreSpec] {
        guard !prefs.isCategoryHidden(HubCategoryKey.genresSection) else { return [] }
        return model.genres.filter { !prefs.isCategoryHidden(HubCategoryKey.genre($0)) }
    }
    private var visibleDecades: [DecadeSpec] {
        guard !prefs.isCategoryHidden(HubCategoryKey.decadesSection) else { return [] }
        return model.decades.filter { !prefs.isCategoryHidden(HubCategoryKey.decade($0)) }
    }
    /// Whether the streaming-services section is shown (a single section switch, not per-service).
    private var showStreaming: Bool { !prefs.isCategoryHidden(HubCategoryKey.streamingSection) }
    /// The streaming tiles with TMDB's split brand entries collapsed to one per brand (H1: the owner saw
    /// TWO Apple TV+ tiles - id 2 "Apple TV" store and id 350 "Apple TV+" are separate TMDB entries; also
    /// Prime / Max / Discovery+ alias pairs). View-layer dedup so the shared model stays untouched.
    private var streamingProviders: [TMDBClient.ProviderTile] { ProviderBrandMap.dedupeProviders(model.providers) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            // Downloads is reachable ONLY via the Downloads pill inside the Library tab (owner's final
            // directive). No Downloads tile on Home/Discover, no inline mount at the top of Library.
            if !visibleDiscover.isEmpty {
                hubSection(title: "Discover") {
                    ForEach(visibleDiscover, id: \.self) { list in
                        NavigationLink(value: HubTarget.discover(list)) { iOSDiscoverCard(list: list, backdrop: model.discoverBackdrops[list], width: tileWidth) }.buttonStyle(.plain)
                    }
                }
            }
            if showStreaming, !streamingProviders.isEmpty {
                hubSection(title: "Streaming Services") {
                    ForEach(streamingProviders) { p in
                        NavigationLink(value: HubTarget.service(id: p.providerID, name: p.name)) { iOSServiceTile(provider: p, width: tileWidth) }.buttonStyle(.plain)
                    }
                }
            }
            if !visibleGenres.isEmpty {
                hubSection(title: "Browse by Genre") {
                    ForEach(visibleGenres, id: \.self) { g in
                        NavigationLink(value: HubTarget.genre(g)) { iOSGenreTile(genre: g, backdrop: model.genreBackdrops[g.title], width: tileWidth) }.buttonStyle(.plain)
                    }
                }
            }
            if !visibleDecades.isEmpty {
                hubSection(title: "Browse by Decade") {
                    ForEach(visibleDecades, id: \.self) { d in
                        NavigationLink(value: HubTarget.decade(d)) { iOSDecadeTile(decade: d, cover: model.decadeCovers[d.title], width: tileWidth) }.buttonStyle(.plain)
                    }
                }
            }
        }
        // Measure the hub's laid-out width (== the scroll viewport width; the hub is a full-width
        // column child) so the tile size can target an exact per-row count instead of a fixed 224.
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { containerWidth = geo.size.width }
                    .onValueChange(of: geo.size.width) { containerWidth = $0 }
            }
        }
    }

    @ViewBuilder private func hubSection<C: View>(title: String, @ViewBuilder _ tiles: () -> C) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            // The caller passes a raw English key ("Discover", "Streaming Services", "Browse by Genre");
            // localize it here so the section header follows the app language.
            Text(LocalizedStringKey(title)).sectionTitleStyle().padding(.horizontal, Theme.Space.md)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.sm) { tiles() }
                    .padding(.horizontal, Theme.Space.md)
            }
        }
    }
}

// MARK: - Tiles

/// Search the real collection/category inventory; keep its existing browse target, not a fake movie id.
/// A person picked from Search, pushed by value onto the Search stack (the Person page).
struct PersonRoute: Hashable {
    let id: Int
    let name: String
    let profileURL: String?
}

/// "People" in Search: actors and crew whose name matches the query, as round headshots like the detail
/// page's cast row. Tapping one opens their Person page (photo, bio, full filmography).
struct CinemaPeopleResults: View {
    let query: String
    let onOpen: (PersonRoute) -> Void
    @State private var people: [TMDBClient.PersonResult] = []
    @State private var personHint: TitleSearchPersonHint?

    var body: some View {
        Group {
            if !people.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("People").sectionTitleStyle().padding(.horizontal, Theme.Space.md)
                    if let hint = personHint, let match = hint.current(for: query) {
                        Button {
                            guard let person = hint.current(for: query), person.id == match.id else { return }
                            onOpen(PersonRoute(id: person.id, name: person.name, profileURL: person.profileURL))
                        } label: { Text("Did you mean \(match.name)?").frame(minHeight: 32) }
                        .buttonStyle(ChipButtonStyle())
                        .accessibilityHint("Opens their filmography")
                        .padding(.horizontal, Theme.Space.md)
                    }
                    ScrollView(.horizontal, showsIndicators: true) {
                        LazyHStack(alignment: .top, spacing: Theme.Space.md) {
                            ForEach(people) { person in
                                Button {
                                    onOpen(PersonRoute(id: person.id, name: person.name, profileURL: person.profileURL))
                                } label: { tile(person) }
                                .buttonStyle(.plain)
                                .accessibilityHint("Opens their filmography")
                            }
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        // Debounced with the typing: a fresh query cancels the previous lookup before it lands.
        .task(id: query.trimmingCharacters(in: .whitespacesAndNewlines)) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            personHint = nil
            guard trimmed.count >= 2 else { people = []; return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            var hint = TitleSearchPersonHint(query: trimmed)
            let found = await TMDBClient.searchPeople(query: trimmed)
            guard !Task.isCancelled else { return }
            people = found
            hint.accept(found)
            personHint = hint
        }
    }

    private func tile(_ person: TMDBClient.PersonResult) -> some View {
        VStack(spacing: Theme.Space.xs) {
            AsyncImage(url: URL(string: person.profileURL ?? "")) { phase in
                switch phase {
                case .success(let image): image.resizable().aspectRatio(contentMode: .fill)
                default:
                    ZStack {
                        Theme.Palette.surface2
                        Text(person.name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined())
                            .font(Theme.Typography.cardTitle.weight(.semibold))
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
            }
            .frame(width: 92, height: 92)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Theme.Palette.textPrimary.opacity(0.08), lineWidth: 1))
            Text(person.name)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let department = person.department {
                Text(department)
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
            }
        }
        .frame(width: 92)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct CinemaSearchCollections: View {
    let query: String
    let onOpen: (HubTarget) -> Void
    @ObservedObject private var model = CollectionsHubModel.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @Environment(\.cinemaCardViewportWidth) private var viewportWidth
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    private var matches: [HubTarget] {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2,
              CollectionsHubModel.isAvailable else { return [] }
        var targets: [HubTarget] = []
        if !prefs.isCategoryHidden(HubCategoryKey.discoverSection) {
            targets += model.discover.filter { !prefs.isCategoryHidden(HubCategoryKey.discover($0)) }.map(HubTarget.discover)
        }
        if !prefs.isCategoryHidden(HubCategoryKey.streamingSection) {
            targets += ProviderBrandMap.dedupeProviders(model.providers).map { .service(id: $0.providerID, name: $0.name) }
        }
        if !prefs.isCategoryHidden(HubCategoryKey.genresSection) {
            targets += model.genres.filter { !prefs.isCategoryHidden(HubCategoryKey.genre($0)) }.map(HubTarget.genre)
        }
        if !prefs.isCategoryHidden(HubCategoryKey.decadesSection) {
            targets += model.decades.filter { !prefs.isCategoryHidden(HubCategoryKey.decade($0)) }.map(HubTarget.decade)
        }
        return targets.filter { $0.title.localizedStandardContains(query.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var body: some View {
        #if os(iOS)
        let compact = sizeClass == .compact
        #else
        let compact = false
        #endif
        let width = iOSPillMetrics.hubTileWidth(container: viewportWidth, compact: compact)
        let matches = self.matches
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Collections").sectionTitleStyle().padding(.horizontal, Theme.Space.md)
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: Theme.Space.sm) {
                        ForEach(matches, id: \.self) { target in
                            Button { onOpen(target) } label: { tile(target, width: width) }
                                .buttonStyle(.plain)
                                .accessibilityHint("Opens this collection")
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.xs)
                }
            }
        }
    }

    @ViewBuilder private func tile(_ target: HubTarget, width: CGFloat) -> some View {
        switch target {
        case .discover(let list):
            iOSDiscoverCard(list: list, backdrop: model.discoverBackdrops[list], width: width)
        case .service(let id, _):
            if let provider = model.providers.first(where: { $0.providerID == id }) { iOSServiceTile(provider: provider, width: width) }
        case .genre(let genre):
            iOSGenreTile(genre: genre, backdrop: model.genreBackdrops[genre.title], width: width)
        case .decade(let decade):
            iOSDecadeTile(decade: decade, cover: model.decadeCovers[decade.title], width: width)
        }
    }
}

// One pill WIDTH everywhere (the owner's "every pill should be the same size"): the streaming + genre +
// Discover hub tiles AND the movie/show/Continue-Watching poster cards all derive their column width from
// this single value, so no tile is wider or narrower than another. Lives on a shared enum so PosterCardiOS
// (in iOSRootView) can reference the exact same number.
enum iOSPillMetrics {
    /// The shared tile/pill column width used across the hub tiles and the poster cards.
    static let cardWidth: CGFloat = 224
    /// Poster-grid card width on a COMPACT iPhone only (#104): the default now shows ~2 across (matching the
    /// Streaming Services / Discover category tiles) instead of the old smaller 3-across. iPad/Mac stay at 224.
    static let gridPosterWidthCompact: CGFloat = 168

    /// The poster-card / grid-track width for the user's Poster Style preset, size-class aware. The grid and
    /// the cards both call this so they stay in lockstep and the adaptive column count recomputes from the
    /// chosen width. `.balanced` returns the shipping values (224 regular / 116 compact), so the default is
    /// unchanged. Hub/pill tiles keep the fixed `cardWidth`; only the movie/show poster cards follow the preset.
    static func gridPosterWidth(preset: PosterWidthPreset, compact: Bool,
                                container: CGFloat = 0, landscape: Bool = false) -> CGFloat {
        if preset == .balanced, landscape, container > 0 {
            return hubTileWidth(container: container, compact: compact)
        }
        return compact ? preset.compactWidth : preset.regularWidth
    }

    /// Hub category tile width, derived from the measured viewport so the rail shows an exact per-row
    /// count (#19): 2 tiles per row on a compact iPhone, ~4 per row on iPad/Mac (clamped so a narrow Mac
    /// window never shrinks tiles below the legacy 224 and a huge one never balloons them). Falls back to
    /// the fixed `cardWidth` before the first width measurement lands.
    static func hubTileWidth(container: CGFloat, compact: Bool) -> CGFloat {
        guard container > 0 else { return cardWidth }
        return CinemaRailLayout.titleWidth(viewport: container, compact: compact,
                                           inset: Theme.Space.md, spacing: Theme.Space.sm)
    }
}

/// A catalog-tile image backed by the shared `PosterImageLoader` (dedicated large URLCache, bounded
/// concurrency, OFF-MAIN ImageIO decode) rather than `AsyncImage` + `URLSession.shared`, which decoded
/// full-size art on the main actor per tile and thrashed the tiny shared cache. Paints instantly from the
/// decoded-memory cache on a warm scroll; a scroll-away cancel retries on the next appear, so a transient
/// miss never latches a blank tile. Mirrors `AsyncImage`'s success/placeholder shape so a caller keeps its
/// own placeholder (a gradient base, or the service-tile name fallback).
private struct iOSTileImage<Placeholder: View>: View {
    @Environment(\.browseRendering) private var rendering
    let url: String?
    var maxPixel: CGFloat = 900
    var contentMode: ContentMode = .fill
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var image: VXPosterImage?

    private var synchronousCache: VXPosterImage? {
        guard let raw = url, let u = URL(string: raw) else { return nil }
        let maxPixel = min(self.maxPixel, CGFloat(rendering.posterPixels))
        return PosterImageLoader.cached(u, maxPixel: maxPixel)
    }

    var body: some View {
        Group {
            if let image = image ?? synchronousCache {
                imageView(image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: [url ?? "", String(rendering.posterPixels)]) { await load() }
    }

    private func imageView(_ img: VXPosterImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: img)
        #else
        Image(nsImage: img)
        #endif
    }

    private func load() async {
        image = nil   // clear so a recycled tile with a changed URL never shows stale art; warm cells repaint from synchronousCache
        if let cached = synchronousCache { image = cached; return }
        guard await rendering.readyForArtwork() else { return }
        let maxPixel = min(self.maxPixel, CGFloat(rendering.posterPixels))
        if let img = await PosterImageLoader.load(url, maxPixel: maxPixel), !Task.isCancelled { image = img }
    }
}

struct iOSDiscoverCard: View {
    let list: DiscoverList
    /// Representative movie backdrop for this card (resolved + daily-cached by CollectionsHubModel). The
    /// gradient is the base fallback, so a missing/slow backdrop still reads as a finished tile.
    var backdrop: String? = nil
    /// Viewport-derived tile width (#19); defaults to the legacy fixed width for callers that don't size.
    var width: CGFloat = iOSPillMetrics.cardWidth
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: list.gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
            if let backdrop {
                iOSTileImage(url: backdrop, maxPixel: 900, contentMode: .fill) { Color.clear }
            }
            // Bottom-up scrim like iOSGenreTile so the title/subtitle stay legible over real artwork.
            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.25), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            Image(systemName: list.symbol)
                .font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.Palette.accent.opacity(list.accentOpacity))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(Theme.Space.md)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(list.title)).font(Theme.Typography.cardTitle).foregroundStyle(.white)
                Text(LocalizedStringKey(list.subtitle)).font(Theme.Typography.eyebrow).foregroundStyle(.white.opacity(0.85)).lineLimit(2)
            }
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            .padding(Theme.Space.md)
        }
        .frame(width: width, height: width * 0.5)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

struct iOSServiceTile: View {
    let provider: TMDBClient.ProviderTile
    /// Viewport-derived tile width (#19); defaults to the legacy fixed width for callers that don't size.
    var width: CGFloat = iOSPillMetrics.cardWidth

    private var tileHeight: CGFloat { width * 0.5 }
    /// The provider mark FILLS the tile (owner: "logo should fill the pill, not sit as a tiny mark on a plate").
    /// The plated art is already inset inside its own art, so the mark frame spans most of the tile with only a
    /// small breathing margin; .fit keeps a wordmark or a square icon whole and centered on the brand color.
    private var markWidth: CGFloat { width * 0.82 }
    private var markHeight: CGFloat { tileHeight * 0.72 }
    /// The warm near-white plate behind a REMOTE (unbundled) mark (#95). It now FILLS the tile too; corner +
    /// inset are derived from the same fractions the rasterized bundled/remote plate uses so both stay
    /// pixel-consistent. Kept a touch under the full tile so the brand color still frames the plate.
    private var plateWidth: CGFloat { width * 0.86 }
    private var plateHeight: CGFloat { tileHeight * 0.76 }
    private var plateCorner: CGFloat { plateWidth * BundledLogo.plateCornerFraction }
    private var plateInset: CGFloat { plateWidth * BundledLogo.plateInsetFraction }

    var body: some View {
        // Full-bleed brand tile (the Apple TV look the owner asked for): the brand's OWN color fills the whole
        // pill edge to edge, with the bundled logo centered on top - Netflix full white + red wordmark, Disney+
        // full blue + white logo, Apple TV+ full black + white logo, Hulu full black + green logo. No inset
        // white plate, no letters. The flat color lives in ProviderBrandLogo.brandStyle; the logo image is our
        // bundled first-party mark (SwiftUI-tinted white on dark fills, natural color on light fills).
        ZStack {
            if let style = ProviderBrandMap.brandStyle(for: provider.providerID),
               let slug = ProviderBrandMap.bundledLogoName(for: provider.providerID),
               let bundled = BundledLogo.rawImage(named: slug) {
                // The brand fill covers the ENTIRE tile (a top->bottom gradient; top == bottom reads as a flat
                // solid), so the tile itself is the brand-colored pill.
                LinearGradient(colors: [style.top, style.bottom], startPoint: .top, endPoint: .bottom)
                // The bundled mark centered on top, tinted white on dark/saturated fills (a clean single-color
                // wordmark) or kept its natural color on light fills (Netflix red on white). .fit keeps a
                // wordmark or a square icon whole and large, filling ~62% of the tile width.
                bundled
                    .renderingMode(style.tintWhite ? .template : .original)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(.white)
                    .frame(maxWidth: width * 0.62, maxHeight: tileHeight * 0.62)
            } else if let slug = ProviderBrandMap.bundledLogoName(for: provider.providerID),
                      let bundled = BundledLogo.image(named: slug) {
                // No curated brand style but we still bundle the mark: keep the plated look on the flat brand
                // color so the tile is never a blank box (long-tail bundled marks: Plex, YouTube, SonyLIV, Zee5).
                ProviderBrandMap.brandColor(for: provider.providerID)
                LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.28)],
                               startPoint: .top, endPoint: .bottom)
                bundled
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: markWidth, maxHeight: markHeight)
            } else if let logo = provider.logoURL, let url = URL(string: logo) {
                // The flat brand color + sheen frames the remote plate below for the unbundled long tail.
                ProviderBrandMap.brandColor(for: provider.providerID)
                LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.28)],
                               startPoint: .top, endPoint: .bottom)
                // Fallback for the long tail we don't bundle: the TMDB mark, on the SAME warm near-white plate
                // the bundled majors use (#95: the bare mark drawn straight onto the dark brand tile read as
                // "very dark"; a cropped w300 raster read as "incomplete"). The mark is aspect-fit and centered
                // inside the plate, never cropped; the light plate makes even a dark square app-icon legible.
                // The provider FULL NAME stays as the load/failure fallback so the tile is never a blank box.
                RoundedRectangle(cornerRadius: plateCorner, style: .continuous)
                    .fill(BundledLogo.plateFill)
                    .frame(width: plateWidth, height: plateHeight)
                    .overlay(
                        iOSTileImage(url: url.absoluteString, maxPixel: 300, contentMode: .fit) {
                            // While the logo streams in (or on failure), show the provider FULL NAME so the tile
                            // is never a blank box and NEVER a bare single letter (owner: "show the provider full
                            // name, e.g. Hulu / Peacock, when there is no logo"). Dark ink on the warm near-white
                            // plate (>= 4.5:1); wraps to 2 lines so a longer name stays legible.
                            Text(provider.name)
                                .font(.system(size: markHeight * 0.24, weight: .heavy))
                                .foregroundStyle(Color.black.opacity(0.62))
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.6)
                        }
                        .padding(plateInset)
                    )
                    // Hairline edge so even a light mark keeps a visible plate boundary (matches the raster plate).
                    .overlay(
                        RoundedRectangle(cornerRadius: plateCorner, style: .continuous)
                            .stroke(.black.opacity(0.10), lineWidth: 1)
                    )
            } else {
                // No brand style, no bundled mark, no logoURL: the flat brand color (neutral fallback) with the
                // provider FULL NAME, never a bare single letter.
                ProviderBrandMap.brandColor(for: provider.providerID)
                Text(provider.name)
                    .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center).lineLimit(2).padding(10)
            }
        }
        .frame(width: width, height: tileHeight)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        // A hairline lifts the tile off the canvas the way a real brand card sits on a shelf.
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .stroke(.white.opacity(0.10), lineWidth: 1)
        )
        .accessibilityElement()
        .accessibilityLabel(provider.name)
    }
}

struct iOSGenreTile: View {
    let genre: GenreSpec
    let backdrop: String?
    /// Viewport-derived tile width (#19); defaults to the legacy fixed width for callers that don't size.
    var width: CGFloat = iOSPillMetrics.cardWidth
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [genre.tint.opacity(0.9), genre.tint.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
            if let backdrop {
                iOSTileImage(url: backdrop, maxPixel: 900, contentMode: .fill) { Color.clear }
            }
            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.2), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            HStack(spacing: 6) {
                Image(systemName: genre.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Text(LocalizedStringKey(genre.title)).font(Theme.Typography.label).foregroundStyle(.white).lineLimit(1)
            }
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            .padding(10)
        }
        .frame(width: width, height: width * 0.5)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// A browse-by-decade tile: the same ember-tinted card as iOSGenreTile with a calendar glyph and the decade
/// label. A representative decade poster (resolved + daily-cached by CollectionsHubModel via the /cover edge)
/// paints behind the scrim when present; an empty/missing cover keeps the plain ember gradient (nothing to decode).
struct iOSDecadeTile: View {
    let decade: DecadeSpec
    /// Representative decade poster URL (CollectionsHubModel.decadeCovers). Nil = the gradient carries the tile.
    var cover: String? = nil
    var width: CGFloat = iOSPillMetrics.cardWidth
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [decade.tint.opacity(0.9), decade.tint.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
            // The cover is a PORTRAIT poster; an unbounded `.fill` child grows the ZStack to the poster's
            // filled height (width x 1.5width), the outer width x 0.5width frame then centers that oversized
            // stack, and the bottom-anchored decade label lands OUTSIDE the visible clip (the "image but no
            // name" tile). Bounding the image to the tile frame keeps the stack, scrim and label inside.
            if let cover, !cover.isEmpty {
                iOSTileImage(url: cover, maxPixel: 900, contentMode: .fill) { Color.clear }
                    .frame(width: width, height: width * 0.5)
                    .clipped()
            }
            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.2), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            HStack(spacing: 6) {
                Image(systemName: decade.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Text(decade.title).font(Theme.Typography.label).foregroundStyle(.white).lineLimit(1)
            }
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            .padding(10)
        }
        .frame(width: width, height: width * 0.5)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

// MARK: - Category browse (sub-catalog pills + grid)

struct iOSCategoryBrowse: View {
    let target: HubTarget
    @Binding var path: NavigationPath

    @State private var selectedID: String = ""
    @State private var items: [RailItem] = []
    @State private var seen = Set<String>()
    @State private var page = 1
    @State private var done = false
    /// Why the provider returned no items, including a later page that can be retried.
    @State private var emptyCause: CatalogRowResolution.CatalogEmptyCause?
    @State private var loadTask: Task<Void, Never>?
    /// Retiring a load invalidates the page result even if the provider returns after cancellation.
    @State private var loadGeneration = 0
    @State private var isVisible = false
    @State private var resumePageOnAppear = false
    /// Push debounce: a sticky Bool reset in onAppear died when pop-back did not re-fire onAppear in
    /// the 7-tab opacity-ZStack architecture, eating every tap after the first (owner report). Time-based
    /// so it can never wedge shut.
    @State private var lastPush = Date.distantPast
    /// In-flight guard for the async tmdb:->tt resolve so a slow (>0.6s) resolve cannot be pushed twice.
    @State private var resolving = false
    /// The async tmdb:->tt resolve task, held so onDisappear can cancel it: a slow resolve otherwise appends
    /// to the NavigationPath after the user has already left, force-pushing a detail page behind them.
    @State private var resolveTask: Task<Void, Never>?

    /// The persistent cinematic hero at the top of the browse screen - the same ambient billboard Home /
    /// Discover use, seeded from the selected pill's top items. tvOS's TVCategoryBrowse already has a hero
    /// (BrowseHeroBackdrop); this brings the iOS/Mac twin to parity.
    @StateObject private var hero = FeaturedHeroModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var subs: [SubCatalog] { CollectionsCatalog.subCatalogs(for: target, region: TMDBClient.deviceRegion) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                if hero.hero != nil {
                    FeaturedHeroView(model: hero, onOpen: openHero)
                }
                pills
                if items.isEmpty {
                    if done {
                        emptyState
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(Theme.Space.xxl)
                    }
                } else {
                    PosterGrid(items: items, onTap: open, onWatch: watch, menu: .catalog,
                               showWatchedBadges: true, onReachEnd: loadNext)
                    if done && canRetryPage {
                        emptyState
                    }
                }
            }
            .padding(.bottom, Theme.Space.md)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        // navigationTitle on a pushed view bridges into the shared window NSToolbar on macOS and crashes
        // (_insertNewItemWithItemIdentifier). iOS-only; on macOS the title shows in-content.
        #if os(iOS)
        .navigationTitle(Text(LocalizedStringKey(target.title)))
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .macBackAffordance()   // macOS in-content Back + Esc / Cmd-[ (no toolbar back exists)
        .onAppear {
            isVisible = true
            if selectedID.isEmpty {
                if let first = subs.first { select(first.id) }
            } else if items.isEmpty || resumePageOnAppear {
                resumePageOnAppear = false
                loadNext()
            }
        }
        // Stop the hero's rotation/wake tasks and cancel the resolve so a popped browse leaves nothing looping
        // in the background and never pushes a detail page after the user has left.
        .onDisappear {
            guard isVisible else { return }
            isVisible = false
            resumePageOnAppear = loadTask != nil
            cancelLoad()
            resolveTask?.cancel()
            resolveTask = nil
            resolving = false
            hero.stop()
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

    private var pills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                ForEach(subs) { sub in
                    Button { select(sub.id) } label: { Text(LocalizedStringKey(sub.title)).lineLimit(1) }
                        .buttonStyle(ChipButtonStyle(selected: sub.id == selectedID))
                }
            }
            .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.xs)
        }
    }

    private func open(_ item: RailItem) {
        guard Date().timeIntervalSince(lastPush) > 0.6 else { return }   // rapid double-tap guard only
        lastPush = Date()
        pushResolvingHubID(FeaturedHeroItem.from(rail: item))
    }

    /// A quick-view Watch must remain distinct from a Details tap even when this paginated screen had
    /// to resolve a TMDB catalog identifier first. The detail owner consumes `autoPlay` only after its
    /// existing authoritative metadata/source gates settle.
    private func watch(_ item: RailItem) {
        guard Date().timeIntervalSince(lastPush) > 0.6 else { return }
        lastPush = Date()
        pushResolvingHubID(FeaturedHeroItem.from(rail: item), autoPlay: true)
    }

    /// Hero Play button - same double-push guard as a poster tap, but the hero already hands us a FeaturedHeroItem.
    private func openHero(_ item: FeaturedHeroItem) {
        guard Date().timeIntervalSince(lastPush) > 0.6 else { return }
        lastPush = Date()
        pushResolvingHubID(item)
    }

    /// Hub catalogs (Discover/Trending/genres/streaming tiles) deliver `tmdb:` ids, which Cinemeta meta,
    /// stream add-ons and the ratings service cannot key on - so on iOS/Mac the detail hero art, ratings and
    /// the Play button all stayed dark for hub items (tvOS already works because its stream path never gated on
    /// meta). Resolve tmdb:->tt BEFORE pushing so the pushed item carries a tt id. A non-tmdb id pushes
    /// immediately; the resolve is fail-soft (push the unresolved item so detail still opens with seed art +
    /// the de-gated Play button). external_ids is edge-cached, so a warm title resolves in a few ms.
    private func pushResolvingHubID(_ item: FeaturedHeroItem, autoPlay: Bool = false) {
        func append(_ resolved: FeaturedHeroItem) {
            if autoPlay {
                path.append(CinemaDetailTarget(item: resolved, autoPlay: true))
            } else {
                path.append(resolved)
            }
        }
        guard item.id.hasPrefix("tmdb:") else { append(item); return }
        // The 0.6s lastPush window can reopen before a cold-cache external_ids resolve returns (>0.6s),
        // letting a second tap push the same detail twice. Gate the async path on a dedicated in-flight flag.
        guard !resolving else { return }
        resolving = true
        resolveTask = Task { @MainActor in
            let tt = await TMDBClient.imdbID(forCatalogID: item.id, type: item.type)
            // The user may have popped this screen during a cold-cache resolve; don't append a detail page
            // behind them (onDisappear cancels this task).
            guard !Task.isCancelled else { return }
            resolving = false
            resolveTask = nil
            append(tt.map { item.withResolvedIMDbID($0) } ?? item)
        }
    }

    private func select(_ id: String) {
        guard id != selectedID || (items.isEmpty && loadTask == nil) else { return }
        cancelLoad()
        selectedID = id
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
            let fresh = next.items.filter { seen.insert($0.id).inserted }
                .map { RailItem(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster, progress: 0) }
            items.append(contentsOf: fresh)
            if requestedPage == 1 {
                hero.seed(Array(items.prefix(6)).map(FeaturedHeroItem.from(rail:)), reduceMotion: reduceMotion)
            }
        }
    }
}

// MARK: - Streaming services picker (Settings)

/// Settings screen to CHOOSE and reorder the streaming-service tiles on Home and Discover. "Your services"
/// drag-reorders (iOS edit mode / macOS native drag) and removes; "All services" is a searchable list to add
/// any service TMDB knows, even one outside the viewer's region. With nothing chosen the hub shows every
/// service in the region (AUTO), exactly as before. Rows load through PosterImageLoader (dedicated cache,
/// bounded concurrency, off-main decode), so this screen never re-introduces the AsyncImage main-thread decode.
struct iOSReorderServicesView: View {
    @ObservedObject private var model = CollectionsHubModel.shared
    @State private var allServices: [TMDBClient.ProviderTile] = []
    @State private var loadingAll = true
    @State private var search = ""

    private var selectedIDs: Set<Int> { Set(model.providers.map(\.providerID)) }
    private var addable: [TMDBClient.ProviderTile] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return allServices.filter { !selectedIDs.contains($0.providerID) && (q.isEmpty || $0.name.lowercased().contains(q)) }
    }

    var body: some View {
        List {
            Section {
                ForEach(model.providers) { provider in
                    serviceRow(provider)
                        .listRowBackground(Color.clear.vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control)))
                        .listRowSeparator(.hidden)
                }
                .onMove(perform: move)
                .onDelete(perform: remove)
            } header: {
                Text("Your services")
            } footer: {
                // Honest per platform: iOS forces edit mode (swipe + the leading minus); macOS List has no swipe,
                // so the row carries an explicit trailing minus button instead.
                #if os(macOS)
                Text("Drag to reorder, tap the minus to remove. With none chosen, every service in your region shows.")
                #else
                Text("Drag to reorder, swipe or tap the minus to remove. With none chosen, every service in your region shows.")
                #endif
            }

            Section {
                if addable.isEmpty {
                    Text(loadingAll ? "Loading services..." : "No more services to add.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .listRowBackground(Color.clear.vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control)))
                } else {
                    ForEach(addable) { provider in
                        HStack(spacing: Theme.Space.md) {
                            serviceLogo(provider)
                            Text(provider.name).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                            Spacer(minLength: 0)
                            Button { model.addService(provider.providerID) } label: {
                                Image(systemName: "plus.circle.fill").foregroundStyle(Theme.Palette.accent)
                            }
                            .buttonStyle(.borderless)   // stays tappable while the list is in edit mode
                        }
                        .listRowBackground(Color.clear.vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control)))
                        .listRowSeparator(.hidden)
                    }
                }
            } header: {
                Text("All services")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .searchable(text: $search, prompt: "Search services")
        // iOS-only: a macOS navigationTitle on this pushed list crashes the shared NSToolbar.
        #if os(iOS)
        .navigationTitle("Streaming services")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, .constant(.active))
        #endif
        .macBackAffordance()   // macOS in-content Back + Esc / Cmd-[ (no toolbar back exists)
        .onAppear { model.load() }
        .task { allServices = await model.allServices(); loadingAll = false }
    }

    @ViewBuilder private func serviceRow(_ provider: TMDBClient.ProviderTile) -> some View {
        HStack(spacing: Theme.Space.md) {
            serviceLogo(provider)
            Text(provider.name).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            Spacer(minLength: 0)
            // macOS List has no swipe-to-delete and edit mode is not forced here, so `.onDelete` gives no
            // affordance. Provide an explicit remove control (like the tvOS row) wired to the same removal path.
            // iOS keeps its native swipe / edit-mode minus and never shows this button.
            #if os(macOS)
            Button { model.removeService(provider.providerID) } label: {
                Image(systemName: "minus.circle.fill").foregroundStyle(Theme.Palette.accent)
            }
            .buttonStyle(.borderless)
            #endif
        }
    }

    /// The warm near-white plate (#95) so a dark provider mark is legible in the list, matching the plated
    /// Home/Discover tiles. The mark loads through PosterImageLoader, not AsyncImage.
    private func serviceLogo(_ provider: TMDBClient.ProviderTile) -> some View {
        ZStack {
            BundledLogo.plateFill
            if let logo = provider.logoURL {
                iOSTileImage(url: logo, maxPixel: 300, contentMode: .fit) { Color.clear }.padding(7)
            }
        }
        .frame(width: 52, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func move(from: IndexSet, to: Int) {
        var tiles = model.providers
        tiles.move(fromOffsets: from, toOffset: to)
        model.reorder(to: tiles.map(\.providerID))
    }

    private func remove(at offsets: IndexSet) {
        let ids = offsets.map { model.providers[$0].providerID }
        for id in ids { model.removeService(id) }
    }
}

// MARK: - Discover personalization (region + category on/off)

/// Settings screen (iOS / iPad / Mac) for the Discover pack: a REGION picker (device region by default,
/// overridable, orders + scopes hub content to a chosen country) plus per-category / per-section show/hide
/// toggles for the Discover cards, the Streaming-Services section, and each genre tile. Everything binds to
/// the shared `CatalogPreferences`, persists per-profile via UserDefaults, and republishes so the live hub
/// re-lays out immediately. Defaults reproduce today's behavior (device region, nothing hidden).
struct iOSDiscoverSettingsView: View {
    @ObservedObject private var prefs = CatalogPreferences.shared

    /// The region rows: a "Device region" default (nil override) plus a curated list of common regions.
    private var regionRows: [(code: String?, label: String)] {
        [(nil, String(localized: "Device region"))]
            + DiscoverRegions.common.map { ($0.code as String?, $0.label) }
    }

    var body: some View {
        Form {
            Section {
                Picker("Region", selection: Binding(
                    get: { prefs.regionOverride },
                    set: { prefs.regionOverride = $0 })) {
                    ForEach(regionRows, id: \.code) { row in
                        Text(row.label).tag(row.code)
                    }
                }
            } header: {
                Text("Region")
            } footer: {
                Text("Orders streaming services and scopes catalogs to this region. Device region follows your system setting.")
            }

            Section {
                categoryToggle("Discover cards", key: HubCategoryKey.discoverSection)
                categoryToggle("Streaming services", key: HubCategoryKey.streamingSection)
                categoryToggle("Genres", key: HubCategoryKey.genresSection)
                categoryToggle("Decades", key: HubCategoryKey.decadesSection)
            } header: {
                Text("Sections")
            } footer: {
                Text("Hide a whole section from Home and Discover.")
            }

            if !prefs.isCategoryHidden(HubCategoryKey.discoverSection) {
                Section("Discover cards") {
                    ForEach(DiscoverList.allCases, id: \.self) { list in
                        categoryToggle(list.title, key: HubCategoryKey.discover(list))
                    }
                }
            }

            if !prefs.isCategoryHidden(HubCategoryKey.genresSection) {
                Section("Genres") {
                    ForEach(CollectionsHubModel.genreList, id: \.self) { g in
                        categoryToggle(g.title, key: HubCategoryKey.genre(g))
                    }
                }
            }

            if !prefs.isCategoryHidden(HubCategoryKey.decadesSection) {
                Section("Decades") {
                    ForEach(CollectionsHubModel.decadeList, id: \.self) { d in
                        categoryToggle(d.title, key: HubCategoryKey.decade(d))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(iOS)
        .navigationTitle("Discover & Region")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .macBackAffordance()
    }

    /// One show/hide toggle for a hub category. The stored set holds HIDDEN keys, so the toggle is "shown" =
    /// the key is NOT in the set; flipping it off inserts the key.
    private func categoryToggle(_ title: String, key: String) -> some View {
        Toggle(LocalizedStringKey(title), isOn: Binding(
            get: { !prefs.isCategoryHidden(key) },
            set: { prefs.setCategoryHidden(key, !$0) }))
    }
}

// MARK: - Poster style (width / radius / landscape / labels) with a live preview

/// Settings screen that tunes how catalog poster cards look: WIDTH preset, corner RADIUS preset, a
/// portrait-vs-landscape art toggle, and a hide-labels toggle. A LIVE PREVIEW poster at the top redraws
/// as each control changes so the effect is visible before leaving the screen. Every control is two-way
/// bound to the shared `CatalogPreferences`, which persists to UserDefaults and republishes so the real
/// Home / Discover / Library grids re-lay out immediately. Defaults reproduce today's look, so nothing
/// changes unless the user opts in.
struct iOSPosterStyleView: View {
    @ObservedObject private var prefs = CatalogPreferences.shared

    var body: some View {
        Form {
            Section {
                PosterStylePreview()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } header: {
                Text("Preview")
            }

            Section {
                Picker("Width", selection: $prefs.posterWidth) {
                    ForEach(PosterWidthPreset.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
                }
                Picker("Corner radius", selection: $prefs.posterRadius) {
                    ForEach(PosterRadiusPreset.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
                }
            } header: {
                Text("Poster Cards")
            } footer: {
                Text("Width sets how large posters are and how many fit per row. Balanced and Rounded match the default look.")
            }

            Section {
                Toggle("Landscape (16:9) art", isOn: $prefs.landscapeCards)
                Toggle("Hide poster labels", isOn: $prefs.hidePosterLabels)
            } header: {
                Text("Layout")
            } footer: {
                Text("Landscape shows cinematic 16:9 backdrops instead of portrait posters where art is available. Hide labels for a cleaner, poster-only grid.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(iOS)
        .navigationTitle("Poster Style")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .macBackAffordance()   // macOS in-content Back + Esc / Cmd-[ (no toolbar back exists)
    }
}

/// The live sample poster shown at the top of `iOSPosterStyleView`. It mirrors the real `PosterCardiOS`
/// geometry (preset width, aspect from the landscape toggle, preset corner radius, optional label) using a
/// gradient placeholder so it needs no network / metadata. Reads the shared `CatalogPreferences`, so it
/// redraws the instant any control changes.
private struct PosterStylePreview: View {
    @ObservedObject private var prefs = CatalogPreferences.shared

    /// Preview at the REGULAR width so the sample is comfortably large on every device (the grid itself
    /// uses the size-class-aware width). Capped so the widest preset still fits the settings row.
    private var width: CGFloat { min(prefs.posterWidth.regularWidth, 220) }
    private var landscape: Bool { prefs.landscapeCards }
    private var height: CGFloat { landscape ? width * 9.0 / 16.0 : width * 3.0 / 2.0 }

    /// "Balanced · Rounded" (+ " · Landscape" when on), each piece localized. Built as a String so the
    /// width/radius preset names resolve through the catalog rather than being interpolated raw.
    private var previewCaption: String {
        let width = String(localized: LocalizedStringResource(stringLiteral: prefs.posterWidth.label))
        let radius = String(localized: LocalizedStringResource(stringLiteral: prefs.posterRadius.label))
        let base = "\(width) · \(radius)"
        return landscape ? "\(base) · \(String(localized: "Landscape"))" : base
    }

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottom) {
                    LinearGradient(colors: [Theme.Palette.accent.opacity(0.85), Theme.Palette.surface2],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(alignment: .center) {
                            Image(systemName: "film")
                                .font(.system(size: 34, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .frame(width: width, height: height)
                        .clipShape(RoundedRectangle(cornerRadius: prefs.posterRadius.radius, style: .continuous))
                    // A sample progress stripe, matching a Continue-Watching card, so the radius/width
                    // preview reads as a real poster rather than a bare rectangle.
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.black.opacity(0.4))
                            Rectangle().fill(Theme.Palette.accent).frame(width: geo.size.width * 0.4)
                        }
                    }
                    .frame(width: width, height: 4)
                }
                .frame(width: width, height: height)
                if !prefs.hidePosterLabels {
                    Text("Sample Title")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .lineLimit(1).frame(width: width, alignment: .leading)
                }
            }
            Text(previewCaption)
                .font(Theme.Typography.eyebrow)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
        .padding(.vertical, Theme.Space.md)
        .animation(.easeOut(duration: 0.2), value: prefs.posterWidth)
        .animation(.easeOut(duration: 0.2), value: prefs.posterRadius)
        .animation(.easeOut(duration: 0.2), value: prefs.landscapeCards)
        .animation(.easeOut(duration: 0.2), value: prefs.hidePosterLabels)
    }
}
