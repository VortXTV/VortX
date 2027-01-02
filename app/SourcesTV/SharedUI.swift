import SwiftUI
import UIKit

/// Shared, system-aligned building blocks: the poster artwork, the focusable poster card used by every
/// rail and grid, and the empty / not-signed-in state. See Theme.swift for the tokens these use.

/// Standard poster width across the app. Posters are 2:3, so height is `width * 1.5`.
let kPosterWidth: CGFloat = 200

/// Standard LANDSCAPE catalog-card width on tvOS (16:9, so height = width * 9 / 16 ~= 219pt, shorter than
/// the 300pt poster height, so each rail reads as a cinematic stripe while shrinking vertically).
let kLandscapeCardWidth: CGFloat = 390

/// The ONE source of truth for multi-column grid cell widths on tvOS, shared by `TVCategoryBrowse`
/// (BrowseGridView) and `CoreCatalogWallSection` (HomeView poster wall, #105) so the ratio can never
/// drift between the two grids.
///
/// #104: the owner wants more per row (was 3 landscape / 6 poster). Fit 4 landscape cards into the SAME
/// footprint 3 used (width * 3/4) so there is zero safe-area clipping risk on the TV, and 7 posters in
/// the footprint 6 used. The CARDS must render at exactly these cell widths too (pass both values into
/// `PosterCard` at every grid call site): the 145 regression shrank only the GridItem cells while the
/// cards stayed full-size, so 4 tiles overlapped.
enum TVGridMetrics {
    static let landscapeCellWidth: CGFloat = kLandscapeCardWidth * 3.0 / 4.0
    static let posterCellWidth: CGFloat = kPosterWidth * 6.0 / 7.0
    /// Columns per row at those widths (4 landscape / 7 portrait), kept beside the widths because the
    /// pair (cell width, count) is what guarantees the zero-clipping footprint.
    static let landscapeColumns = 4
    static let posterColumns = 7
}

/// Poster artwork with a warm placeholder and the system card radius. Not focusable on its own;
/// `PosterCard` wraps it in the focusable button.
///
/// Loads via `.task` + a memory/disk cache rather than `AsyncImage`. `AsyncImage` keeps no cache and
/// cancels in-flight requests during the appear transition without retrying, which left the
/// first (above-the-fold) rails blank on device; a `.task`-driven load re-runs on the next appear and
/// hits the cache instantly.
struct PosterArt: View {
    @Environment(\.browseRendering) private var rendering
    private struct Request: Equatable {
        let poster: String?
        let pixels: Int
    }
    let poster: String?
    var width: CGFloat = kPosterWidth
    /// Poster corner radius, defaulting to the system card radius. `PosterCard` passes the user's
    /// `posterRadius` preset so the Poster Style corner-radius control is honored on tvOS (#105).
    var radius: CGFloat = Theme.Radius.card
    @State private var image: UIImage?
    @State private var failed = false
    init(_ poster: String?, width: CGFloat = kPosterWidth, radius: CGFloat = Theme.Radius.card) {
        self.poster = poster; self.width = width; self.radius = radius
    }

    /// Paint instantly (no task hop, no blank frame) when the decoded image is already in memory, mirroring the
    /// iOS `CachedPosterImage`. The `.task` still runs to load a cold poster; on a warm one it returns at once.
    private var synchronousCache: UIImage? {
        guard let raw = poster, let u = URL(string: raw) else { return nil }
        return PosterImageLoader.cached(u, maxPixel: CGFloat(rendering.posterPixels))
    }

    var body: some View {
        Group {
            if let image = image ?? synchronousCache {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else if failed {
                Theme.Palette.surface2.overlay(
                    Image(systemName: "film").font(.system(size: 40)).foregroundStyle(Theme.Palette.textTertiary)
                )
            } else {
                Theme.Palette.surface2.overlay(ProgressView().tint(Theme.Palette.textTertiary))
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .task(id: Request(poster: poster, pixels: rendering.posterPixels)) { await load() }
    }

    private func load() async {
        // A recycled cell may still carry the previous title's art in `image`/`failed` (both @State outlive the
        // poster change), so clear them first: a changed URL that fails then shows the placeholder instead of the
        // stale image, and a warm poster repaints instantly from the synchronous cache in `body`. The look comes before
        // the clear, because after the caches were emptied this card can be the only one still holding its picture.
        image = synchronousCache
        failed = false
        guard let raw = poster, !raw.isEmpty else { failed = true; return }   // no poster → film placeholder
        // Shared loader: dedicated large URLCache, bounded concurrency, OFF-MAIN ImageIO decode. Same fix as
        // iOS/Mac (posters were re-fetching through a tiny shared cache and decoding on the main thread).
        if let cached = synchronousCache { image = cached; return }
        guard await rendering.readyForArtwork() else { return }
        if let img = await PosterImageLoader.load(raw, maxPixel: CGFloat(rendering.posterPixels)), !Task.isCancelled {
            image = img
            return
        }
        if Task.isCancelled { return }   // scroll-away: leave `failed` false so the recycled cell reloads
        // One quick retry before latching the film placeholder, mirroring the iOS `CachedPosterImage`, so a
        // transient network blip on a card that stays on screen (not scrolled away) does not leave it
        // permanently blank. Still bounded (a single retry) so a genuinely dead URL settles fast.
        try? await Task.sleep(nanoseconds: 400_000_000)
        if Task.isCancelled { return }
        if let img = await PosterImageLoader.load(raw, maxPixel: CGFloat(rendering.posterPixels)), !Task.isCancelled {
            image = img
        } else if !Task.isCancelled {
            failed = true   // a real failure shows the film placeholder; a scroll-away cancel retries next appear
        }
    }
}

/// Privacy-preserving poster for account-private remote rows. It may reuse an image already decoded by
/// a local surface, but never starts a request or writes the shared artwork caches from a private row.
struct WarmPosterArt: View {
    @Environment(\.browseRendering) private var rendering
    let poster: String?
    var width: CGFloat = kPosterWidth
    var radius: CGFloat = Theme.Radius.card

    private var image: UIImage? {
        guard let poster, let url = URL(string: poster) else { return nil }
        return PosterImageLoader.cached(url, maxPixel: CGFloat(rendering.posterPixels))
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Theme.Palette.surface2.overlay(
                    Image(systemName: "film")
                        .font(.system(size: 40))
                        .foregroundStyle(Theme.Palette.textTertiary)
                )
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Which long-press (context) menu a `PosterCard` shows. `.continueWatching` offers a dismiss; `.catalog`
/// offers add-to-library plus mark watched / unwatched; `.library` swaps add for remove-from-library;
/// `.none` omits engine mutations. An eligible title can still play its trailer.
enum PosterMenu { case none, continueWatching, catalog, library }

// MARK: - Focused hero (the browse pages' living backdrop)

/// Owns a page's `FocusedItemModel` without making the page observe it. Focus moves then re-render only
/// the hero backdrop, which observes the model itself, instead of re-evaluating every rail and card on the
/// page each time focus settles: on an Apple TV HD that full-page pass is what made the remote lag.
@MainActor final class FocusedItemOwner: ObservableObject {
    let model = FocusedItemModel()
}

/// What the browse pages show behind the rails for the title under focus.
struct FocusedHero: Codable, Equatable, Hashable, Identifiable {
    let id: String
    let type: String
    let title: String
    let backdrop: String?     // background art, falling back to the poster
    let metaLine: String      // prebuilt "2026 · ★ 7.6 · Movie" style line
    let overview: String?
    var genreLine: String?    // "Drama · Fantasy · Adventure" (optional so older caches decode)
    var logo: String?         // clearlogo URL (add-on meta.logo or metahub); optional so older caches decode
    var allowsUltraHD: Bool?  // optional so older cached heroes decode conservatively
}

/// The standard Stremio background art for an IMDB-identified title: real 16:9 backdrop art at
/// screen resolution, instead of a portrait poster stretched across the TV. The Top Shelf writer asks the
/// same address for a title's wide art, so the hero and the shelf name one image.
func metahubBackground(for id: String) -> String? {
    guard id.hasPrefix("tt") else { return nil }
    return "https://images.metahub.space/background/big/\(id)/img"
}

/// The standard Stremio clearlogo (transparent PNG) for an IMDB-identified title, mirroring the iOS hero
/// seed. Only `tt` ids have metahub art; other id schemes fall back to the add-on `meta.logo` via enrichment.
private func metahubLogo(for id: String) -> String? {
    guard id.hasPrefix("tt") else { return nil }
    return "https://images.metahub.space/logo/medium/\(id)/img"
}

extension CoreMeta {
    var focusedHero: FocusedHero { stationHero(title: name) }

    func stationHero(title: String) -> FocusedHero {
        var parts: [String] = []
        if let releaseInfo, !releaseInfo.isEmpty { parts.append(releaseInfo) }
        if let imdbRating, !imdbRating.isEmpty { parts.append("★ \(imdbRating)") }
        parts.append(type.capitalized)
        let genreLine = (genres?.isEmpty == false) ? genres!.prefix(3).joined(separator: " · ") : nil
        return FocusedHero(id: id, type: type, title: title,
                           backdrop: background ?? metahubBackground(for: id) ?? poster,
                           metaLine: parts.joined(separator: "  ·  "), overview: description,
                           genreLine: genreLine, logo: logo ?? metahubLogo(for: id),
                           allowsUltraHD: background != nil || metahubBackground(for: id) != nil)
    }
}

extension CoreCWItem {
    /// Library entries carry no backdrop or synopsis; real backdrop art comes from metahub and the
    /// synopsis/rating arrive via the model's Cinemeta enrichment a beat later.
    var focusedHero: FocusedHero {
        let pct = Int((progress * 100).rounded())
        let line = pct > 0 ? "\(type.capitalized)  ·  \(pct)% watched" : type.capitalized
        return FocusedHero(id: id, type: type, title: name,
                           backdrop: metahubBackground(for: id) ?? poster,
                           metaLine: line, overview: nil, genreLine: nil, logo: metahubLogo(for: id),
                           allowsUltraHD: metahubBackground(for: id) != nil)
    }
}

/// A focus belongs to the viewer who selected it. Native navigation also tracks the account,
/// profile and add-on registry generations, including a switch away and back to the same ID.
@MainActor struct TVArtworkAccess {
    let id = UUID()
    private let profile: UserProfile
    private let inheritedVisibility: Visibility?
    private let target: CoreBridge.NativeAcceptedNavigationTarget
    private let stationRevision = LiveStationPrivacy.shared.revision

    private struct Visibility: Equatable {
        let id: UUID?
        let disabled: [String]?
        let override: [String]?

        init(_ profile: UserProfile?) {
            id = profile?.id
            disabled = profile?.disabledAddons
            override = profile?.addonPreferences?.disabledAddonURLsOverride
        }
    }

    init?() {
        let profiles = ProfileStore.shared
        guard !profiles.needsPicker, let profile = profiles.active, profiles.activeID == profile.id,
              let target = CoreBridge.shared.captureNativeAcceptedNavigationTarget() else { return nil }
        self.profile = profile
        inheritedVisibility = profiles.activeInheritsAddonVisibility
            ? Visibility(profiles.profiles.first(where: \.isOwner)) : nil
        self.target = target
    }

    func matches(_ roster: [UserProfile]) -> Bool {
        guard let current = roster.first(where: { $0.id == profile.id }),
              Visibility(current) == Visibility(profile) else { return false }
        if let inheritedVisibility, inheritedVisibility != Visibility(roster.first(where: \.isOwner)) { return false }
        return current.isKids == profile.isKids && current.pin == profile.pin
            && current.isOwner == profile.isOwner && current.usesOwnAccount == profile.usesOwnAccount
            && current.familyEdit == profile.familyEdit
    }

    var isCurrent: Bool {
        let profiles = ProfileStore.shared
        return stationRevision == LiveStationPrivacy.shared.revision && !profiles.needsPicker && profiles.activeID == profile.id && matches(profiles.profiles)
            && CoreBridge.shared.nativeAcceptedNavigationTargetIsCurrent(target)
    }
}

/// Per-page model for the focused hero. Focus changes are debounced so flicking along a rail
/// settles before the backdrop crossfades, and the rails themselves never rebuild (no `.id`),
/// so tvOS focus is never dropped. Heroes without a synopsis (library entries) are enriched from
/// Cinemeta in the background, once per title per session.
@MainActor final class FocusedItemModel: ObservableObject {
    @Published private(set) var hero: FocusedHero? {
        willSet {
            // A late synopsis or a progress tick must not cancel and restart both image loads.
            if hero?.id != newValue?.id || hero?.type != newValue?.type || hero?.backdrop != newValue?.backdrop
                || hero?.logo != newValue?.logo || hero?.allowsUltraHD != newValue?.allowsUltraHD {
                artworkID = UUID()
            }
        }
        didSet { if oldValue?.id != hero?.id || oldValue?.type != hero?.type { onHeroIDChange?(hero) } }
    }
    private(set) var artworkAccess: TVArtworkAccess?
    private(set) var artworkID = UUID()
    /// Called when focus settles on a different title (or leaves the rails), for work that follows the
    /// hero without the page itself observing this model.
    var onHeroIDChange: ((FocusedHero?) -> Void)?
    /// The text block shows only while focus is in the page's TOP row; deeper rows keep just the
    /// backdrop art, so the details can never collide with content that scrolled up.
    @Published private(set) var detailsVisible = true
    private var pending: DispatchWorkItem?
    private var pendingHero: FocusedHero?
    private var pendingDetails = true
    // One ordered provider chain per admitted page, grant and exact title. A warm subscriber
    // may keep the request alive after focus moves, but can never publish to the current card.
    private struct EnrichmentKey: Hashable {
        let grant: UUID
        let id: String
        let type: String
        let providers: [URL]
    }
    private struct Enrichment {
        let ticket: UUID
        let task: Task<Void, Never>
        var warm: Bool
        var focus: UUID?
    }
    private var enrichments: [EnrichmentKey: Enrichment] = [:]
    private var focusedEnrichment: EnrichmentKey?
    private var pendingEnrichment: Task<Void, Never>? {
        focusedEnrichment.flatMap { enrichments[$0]?.task }
    }

    private func detachFocus(unless next: EnrichmentKey? = nil) {
        guard let key = focusedEnrichment, key != next else { return }
        if enrichments[key]?.warm == true {
            enrichments[key]?.focus = nil
        } else {
            pendingEnrichment?.cancel()
            enrichments[key] = nil
        }
        focusedEnrichment = nil
    }
    // The previous disk format has no grant. Never adopt its artwork or text on a cold start.
    private static var enrichmentAccess: TVArtworkAccess?
    private static var enrichmentCache: [String: FocusedHero] = [:]
    private static var metaProviders: [MetaProvider]?
    /// Recency order (least-recently-used first) across pages for one admitted viewer.
    private static var enrichmentOrder: [String] = []
    private static let enrichmentCap = 400

    func permitsArtwork(_ id: UUID) -> Bool {
        hero != nil && id == artworkID && artworkAccess?.isCurrent == true
    }

    private var artworkSuspended = false

    func resumeArtwork() {
        guard artworkSuspended else { return }
        artworkSuspended = false
        guard let hero, let access = artworkAccess, access.isCurrent else { return }
        // A warm read may have finished offscreen or still be in flight.
        let restored = Self.resolve(hero, access: access)
        if hero != restored { self.hero = restored }
        enrichIfNeeded(restored)
    }

    /// Keep the selected card for Back, but retire callbacks from the previous presentation.
    func suspendArtwork() {
        artworkSuspended = true
        cancelPending()
        detachFocus()
        guard hero != nil else { return }
        objectWillChange.send()
        artworkID = UUID()
    }

    // A selected server card can gain or lose its poster without another focus movement.
    private var serverSelection: String?
    /// The page picked the displayed title itself. Any card, public or private, takes that over.
    private(set) var showsSeed = false
    /// Home moved on to the displayed title by itself. Any card takes that over.
    @Published private(set) var showsReel = false

    /// The title on the page while no card holds it: Home's own first pick, or the one Home moved on to.
    var unheldHero: FocusedHero? { showsReel || showsSeed ? hero : nil }

    private func retireReel() {
        if showsReel { showsReel = false }
    }

    /// A title no card holds. The text block stays as the focused row left it.
    func present(_ hero: FocusedHero) {
        guard let access = accessForFocus() else { return }
        cancelPending()
        serverSelection = nil
        showsSeed = false
        if !showsReel { showsReel = true }
        let settled = Self.resolve(hero, access: access)
        if self.hero != settled { self.hero = settled }
        enrichIfNeeded(settled)
    }

    func focusServer(_ key: String, hero: FocusedHero?) {
        if let hero { focus(hero) } else { resetFocus() }
        serverSelection = key
    }

    func refreshServer(_ key: String, hero: FocusedHero?) {
        guard serverSelection == key else { return }
        focusServer(key, hero: hero)
    }

    func retireServer(_ key: String) {
        if serverSelection == key { resetFocus() }
    }

    func resetFocus() {
        artworkSuspended = false
        serverSelection = nil
        showsSeed = false
        retireReel()
        cancelPending()
        for request in enrichments.values { request.task.cancel() }
        enrichments.removeAll()
        focusedEnrichment = nil
        artworkAccess = nil
        if hero != nil { hero = nil }
    }

    private func accessForFocus() -> TVArtworkAccess? {
        if let artworkAccess, artworkAccess.isCurrent { return artworkAccess }
        resetFocus()
        artworkAccess = TVArtworkAccess()
        return artworkAccess
    }

    private func cancelPending() {
        pending?.cancel()
        pending = nil
        pendingHero = nil
    }

    func focus(_ hero: FocusedHero, showsDetails: Bool = true) {
        serverSelection = nil
        showsSeed = false
        retireReel()
        guard let access = accessForFocus() else { return }
        if pendingHero == hero {
            pendingDetails = showsDetails
            return
        }
        // A -> B -> A must retire B even when A is already displayed. For a different
        // title, leave cache lookup and text formatting off the remote's movement path.
        cancelPending()
        if self.hero?.id == hero.id, self.hero?.type == hero.type, Self.resolve(hero, access: access) == self.hero {
            if detailsVisible != showsDetails { detailsVisible = showsDetails }
            return
        }
        pendingHero = hero
        pendingDetails = showsDetails
        pending = MainQueueTimer.start(after: .milliseconds(90)) { [weak self] in
            guard let self, self.artworkAccess?.id == access.id else { return }
            self.pendingHero = nil
            self.pending = nil
            guard access.isCurrent else { return }
            let settled = Self.resolve(hero, access: access)
            if self.hero != settled { self.hero = settled }
            if self.detailsVisible != self.pendingDetails { self.detailsVisible = self.pendingDetails }
            self.enrichIfNeeded(settled)
        }
    }

    /// First render: show something immediately instead of an empty canvas.
    func seedIfEmpty(_ hero: FocusedHero?) {
        guard serverSelection == nil else { return }
        guard let access = accessForFocus(), self.hero == nil, let hero else { return }
        showsSeed = true
        self.hero = Self.resolve(hero, access: access)
        detailsVisible = true
        enrichIfNeeded(self.hero ?? hero)
    }

    /// The cached (detail-page-grade) hero when we have one, keeping the live progress tail
    /// ("62% watched") from the incoming library hero.
    private static func resolve(_ hero: FocusedHero, access: TVArtworkAccess) -> FocusedHero {
        guard prepareCache(access), let cached = enrichmentCache[hero.id], cached.type == hero.type else { return hero }
        touchEnrichment(hero.id)
        let watchedTail = hero.metaLine.components(separatedBy: "  ·  ").first { $0.hasSuffix("% watched") }
        let stable = cached.metaLine.components(separatedBy: "  ·  ").filter { !$0.hasSuffix("% watched") }
            .joined(separator: "  ·  ")
        let rated = RatingPresentationPolicy.mergingIMDbLine(stable, freshLine: hero.metaLine)
        let line = watchedTail.map { "\(rated)  ·  \($0)" } ?? rated
        return FocusedHero(id: hero.id, type: hero.type, title: hero.title,
                           backdrop: cached.backdrop ?? hero.backdrop,
                           metaLine: line, overview: cached.overview ?? hero.overview,
                           genreLine: cached.genreLine ?? hero.genreLine,
                           logo: cached.logo ?? hero.logo,
                           allowsUltraHD: cached.allowsUltraHD ?? hero.allowsUltraHD)
    }

    /// Share newly resolved details only for the grant that opened the page.
    static func noteMeta(access: TVArtworkAccess, id: String, type: String, title: String, backdrop: String?, allowsUltraHD: Bool,
                         releaseInfo: String?, imdbRating: String?, runtime: String?,
                         overview: String?, genres: [String]?) {
        guard prepareCache(access) else { return }
        var parts: [String] = []
        if let releaseInfo, !releaseInfo.isEmpty { parts.append(releaseInfo) }
        if let imdbRating, RatingPresentationPolicy.imdb(imdbRating) != nil { parts.append("★ \(imdbRating)") }
        else if let cached = enrichmentCache[id], cached.type == type,
                let token = RatingPresentationPolicy.imdbToken(in: cached.metaLine) { parts.append(token) }
        if let runtime, !runtime.isEmpty { parts.append(runtime) }
        parts.append(type.capitalized)
        let genreLine = (genres?.isEmpty == false) ? genres!.prefix(3).joined(separator: " · ") : nil
        let hero = FocusedHero(id: id, type: type, title: title, backdrop: backdrop,
                               metaLine: parts.joined(separator: "  ·  "), overview: overview,
                               genreLine: genreLine, logo: metahubLogo(for: id), allowsUltraHD: allowsUltraHD)
        guard enrichmentCache[id] != hero else { return }
        storeEnrichment(id, hero)
    }

    /// The cached hero of `id`, from the cache this model already keeps, with no request and no change to its
    /// recency order. Nil for a title never focused or opened. The Top Shelf writer reads text and a backdrop here.
    static func cachedHero(for id: String) -> FocusedHero? {
        guard enrichmentAccess?.isCurrent == true else { return nil }
        return enrichmentCache[id]
    }

    private static func prepareCache(_ access: TVArtworkAccess) -> Bool {
        guard access.isCurrent else { return false }
        if enrichmentAccess?.isCurrent != true {
            enrichmentAccess = access
            enrichmentCache.removeAll()
            enrichmentOrder.removeAll()
            metaProviders = nil
        }
        return true
    }

    /// Insert or refresh a hero and mark it most-recently-used.
    private static func storeEnrichment(_ id: String, _ hero: FocusedHero) {
        if let cached = enrichmentCache[id], cached.type == hero.type,
           RatingPresentationPolicy.imdbToken(in: hero.metaLine) == nil {
            enrichmentCache[id] = FocusedHero(
                id: hero.id, type: hero.type, title: hero.title, backdrop: hero.backdrop,
                metaLine: RatingPresentationPolicy.mergingIMDbLine(hero.metaLine, freshLine: cached.metaLine),
                overview: hero.overview, genreLine: hero.genreLine, logo: hero.logo,
                allowsUltraHD: hero.allowsUltraHD)
        } else {
            enrichmentCache[id] = hero
        }
        touchEnrichment(id)
        enforceEnrichmentCap()
    }

    /// Move an id to most-recently-used on a cache hit so an actively focused title survives eviction.
    private static func touchEnrichment(_ id: String) {
        if let i = enrichmentOrder.firstIndex(of: id) { enrichmentOrder.remove(at: i) }
        enrichmentOrder.append(id)
    }

    /// Drop the least-recently-used entries until the map is back within the cap.
    private static func enforceEnrichmentCap() {
        while enrichmentOrder.count > enrichmentCap {
            let evict = enrichmentOrder.removeFirst()
            enrichmentCache.removeValue(forKey: evict)
        }
    }

    /// Pre-fetch details for rail items (Continue Watching especially) so the hero is already rich
    /// the moment a card takes focus.
    func warm(_ heroes: [FocusedHero]) {
        for hero in heroes.prefix(15) { enrichIfNeeded(hero, apply: false) }
    }

    /// Fill in synopsis / rating / year / genres (and better art) for heroes that came from sparse
    /// library data. Only visible providers serving this title are eligible.
    private func enrichIfNeeded(_ hero: FocusedHero, apply: Bool = true) {
        guard hero.overview == nil, let access = artworkAccess, Self.prepareCache(access),
              Self.enrichmentCache[hero.id]?.type != hero.type else {
            if apply { detachFocus() }
            return
        }
        let candidates = Self.metaURLs(for: hero, access: access)
        let key = EnrichmentKey(grant: access.id, id: hero.id, type: hero.type, providers: candidates)
        if apply { detachFocus(unless: key) }
        guard !candidates.isEmpty else { return }
        if apply { focusedEnrichment = key }
        if enrichments[key] != nil {
            if apply { enrichments[key]?.focus = artworkID }
            else { enrichments[key]?.warm = true }
            return
        }
        let ticket = UUID()
        let task = Task { [weak self] in
            defer {
                if self?.enrichments[key]?.ticket == ticket {
                    self?.enrichments[key] = nil
                    if self?.focusedEnrichment == key { self?.focusedEnrichment = nil }
                }
            }
            for url in candidates {
                guard !Task.isCancelled, self?.artworkAccess?.id == access.id, access.isCurrent else { return }
                var request = URLRequest(url: url)
                request.timeoutInterval = 6
                request.cachePolicy = .reloadIgnoringLocalCacheData
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
                      await LiveStationPrivacy.permitsArtwork(data, id: hero.id, type: hero.type, endpoint: url),
                      access.isCurrent, !Task.isCancelled,
                      let decoded = try? JSONDecoder().decode(AddonMetaResponse.self, from: data),
                      let meta = decoded.meta,
                      meta.id == nil || meta.id == hero.id,
                      meta.type == nil || meta.type == hero.type,
                      meta.description != nil || meta.background != nil else { continue }
                var parts: [String] = []
                if let year = meta.releaseInfo, !year.isEmpty { parts.append(year) }
                if let rating = meta.imdbRating, RatingPresentationPolicy.imdb(rating) != nil { parts.append("★ \(rating)") }
                else if let token = RatingPresentationPolicy.imdbToken(in: hero.metaLine) { parts.append(token) }
                if let runtime = meta.runtime, !runtime.isEmpty { parts.append(runtime) }
                // Keep the type, but drop any progress tail: it is stale by the next read, and
                // resolve() re-attaches the live one.
                let stableTail = hero.metaLine.components(separatedBy: "  ·  ")
                    .filter { !$0.hasSuffix("% watched") && !$0.hasPrefix("★ ") }.joined(separator: "  ·  ")
                if !stableTail.isEmpty { parts.append(stableTail) }
                let genreLine = (meta.genres?.isEmpty == false)
                    ? meta.genres!.prefix(3).joined(separator: " · ") : nil
                let enriched = FocusedHero(id: hero.id, type: hero.type, title: hero.title,
                                           backdrop: meta.background ?? hero.backdrop,
                                           metaLine: parts.joined(separator: "  ·  "),
                                           overview: meta.description, genreLine: genreLine,
                                           logo: meta.logo ?? hero.logo,
                                           allowsUltraHD: meta.background != nil || hero.allowsUltraHD == true)
                guard !Task.isCancelled, let self, self.artworkAccess?.id == access.id, Self.prepareCache(access),
                      let request = self.enrichments[key], request.ticket == ticket else { return }
                let focused = request.focus.map(self.permitsArtwork) == true
                guard request.warm || focused else { return }
                // Detail may already have supplied a newer accepted value while the warm read was running.
                if Self.enrichmentCache[hero.id]?.type != hero.type { Self.storeEnrichment(hero.id, enriched) }
                guard focused, let current = self.hero, current.id == hero.id, current.type == hero.type else { return }
                self.hero = Self.resolve(current, access: access)
                return
            }
        }
        enrichments[key] = Enrichment(ticket: ticket, task: task, warm: !apply, focus: apply ? artworkID : nil)
    }

    private struct MetaProvider: Decodable {
        // A display manifest tolerates malformed restrictions. For a request, skip that provider
        // instead of turning an unreadable restriction into permission to send any title.
        struct Row: Decodable {
            let provider: MetaProvider?
            init(from decoder: Decoder) throws { provider = try? MetaProvider(from: decoder) }
        }
        struct Resource: Decodable {
            let name: String
            let types: [String]?
            let idPrefixes: [String]?
            enum CodingKeys: String, CodingKey { case name, types, idPrefixes }
            init(from decoder: Decoder) throws {
                if let short = try? decoder.singleValueContainer().decode(String.self) {
                    name = short; types = nil; idPrefixes = nil; return
                }
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                name = try fields.decode(String.self, forKey: .name)
                types = try fields.decodeIfPresent([String].self, forKey: .types)
                idPrefixes = try fields.decodeIfPresent([String].self, forKey: .idPrefixes)
            }
        }
        struct Manifest: Decodable {
            let resources: [Resource]?
            let types: [String]?
            let idPrefixes: [String]?
        }
        let transportUrl: String
        let manifest: Manifest

        func supports(_ hero: FocusedHero) -> Bool {
            manifest.resources?.contains { resource in
                let types = resource.types?.isEmpty == false ? resource.types! : manifest.types ?? []
                let prefixes = resource.idPrefixes ?? manifest.idPrefixes ?? []
                return resource.name == "meta" && (types.isEmpty || types.contains(hero.type))
                    && (prefixes.isEmpty || prefixes.contains(where: hero.id.hasPrefix))
            } == true
        }
    }

    private static func metaURLs(for hero: FocusedHero, access: TVArtworkAccess) -> [URL] {
        guard prepareCache(access) else { return [] }
        // The published UI array can lag a same-count replacement. Read the acknowledged
        // inventory once per grant, including the registry generation checked by isCurrent.
        if metaProviders == nil,
           let snapshot = CoreBridge.shared.captureNativeEpisodeSourceRegistry(),
           let rows = try? JSONDecoder().decode([MetaProvider.Row].self, from: snapshot.data),
           snapshot.isCurrent(), access.isCurrent {
            metaProviders = rows.compactMap(\.provider).filter { !ProfileStore.shared.isAddonDisabledForActive(base: $0.transportUrl) }
        }
        guard access.isCurrent else { return [] }
        let membership = LiveStationPrivacy.membership
        return (metaProviders ?? []).compactMap { provider in
            guard provider.supports(hero), !membership.withholds(hero.id, from: provider.transportUrl) else { return nil }
            let url = provider.transportUrl
            let base = url.hasSuffix("manifest.json") ? String(url.dropLast("manifest.json".count)) : url
            return URL(string: "\(base)meta/\(hero.type)/\(hero.id).json")
        }
    }
}

/// The Stremio add-on protocol's meta response, the fields the hero uses. Same shape for
/// Cinemeta and every catalog add-on.
private struct AddonMetaResponse: Decodable {
    struct Meta: Decodable {
        let id: String?
        let type: String?
        let description: String?
        let imdbRating: String?
        let releaseInfo: String?
        let background: String?
        let runtime: String?
        let genres: [String]?
        let logo: String?

        enum CodingKeys: String, CodingKey {
            case id, type, description, imdbRating, releaseInfo, background, runtime, genres, logo
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            // Sparse providers can omit identity. An explicit null or malformed claim is invalid.
            id = values.contains(.id) ? try values.decode(String.self, forKey: .id) : nil
            type = values.contains(.type) ? try values.decode(String.self, forKey: .type) : nil
            description = try values.decodeIfPresent(String.self, forKey: .description)
            imdbRating = try values.decodeIfPresent(String.self, forKey: .imdbRating)
            releaseInfo = try values.decodeIfPresent(String.self, forKey: .releaseInfo)
            background = try values.decodeIfPresent(String.self, forKey: .background)
            runtime = try values.decodeIfPresent(String.self, forKey: .runtime)
            genres = try values.decodeIfPresent([String].self, forKey: .genres)
            logo = try values.decodeIfPresent(String.self, forKey: .logo)
        }
    }
    let meta: Meta?
}

/// Invisible focus probe placed inside a focusable button's label: `isFocused` from the
/// environment reflects the button's focus (the documented tvOS pattern), and the callback
/// fires on gain only.
struct FocusReporter: View {
    @Environment(\.isFocused) private var isFocused
    let onFocus: () -> Void
    var lookup: (() -> UUID?)? = nil
    @Environment(\.sourceFocusVisible) private var visible
    @Environment(\.homeTrailerFocus) private var trailerFocus
    var trailerTitle: TrailerFocus.Title? = nil
    @State private var trailerTicket: UUID?
    @State private var trailerViewer: PlaybackMutationTarget?
    @State private var ticket: UUID?
    var body: some View {
        Color.clear
            .onChange(of: isFocused) {
                if isFocused {
                    // Poster focus, including focus restored by Back, is reconciled
                    // together with its trailer ticket below.
                    if trailerTitle == nil || trailerFocus == nil { onFocus() }
                    if visible { ticket = lookup?() }
                } else { leave() }
            }
            .onChange(of: visible) { if !visible { leave() } }
            .onChange(of: isFocused && visible ? trailerTitle : nil, initial: true) { _, title in
                if let title, let trailerFocus {
                    onFocus()
                    trailerViewer = PlaybackMutationTarget.capture(core: .shared)
                    trailerTicket = trailerFocus.enter(title)
                } else {
                    trailerFocus?.leave(trailerTicket)
                    trailerTicket = nil
                    trailerViewer = nil
                }
            }
            .background {
                // A catalogue refresh can revoke the old artwork without moving tvOS focus.
                // Only the currently focused card can reassert itself after that reset.
                if isFocused, visible, let title = trailerTitle, let token = trailerTicket, let viewer = trailerViewer {
                    Color.clear
                        .onReceive(LiveStationPrivacy.shared.$revision.dropFirst().receive(on: DispatchQueue.main)) { _ in
                            restoreFocus(title, token, viewer)
                        }
                        .onReceive(CoreBridge.shared.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in
                            restoreFocus(title, token, viewer)
                        }
                }
            }
            .onDisappear(perform: leave)
    }

    private func restoreFocus(_ title: TrailerFocus.Title, _ token: UUID, _ viewer: PlaybackMutationTarget) {
        guard isFocused, visible, trailerTitle == title, trailerFocus?.owns(token, title: title) == true,
              !ProfileStore.shared.needsPicker, viewer.stillOwnsCurrentContext(core: .shared) else { return }
        onFocus()
    }

    private func leave() {
        trailerViewer = nil
        trailerFocus?.leave(trailerTicket)
        trailerTicket = nil
        SourceFocus.shared.leave(ticket)
        ticket = nil
    }
}

/// Holds the Home seat for a card that must not preview. It reports no title and starts no lookup.
private struct WithheldTrailerSeat: View {
    @Environment(\.isFocused) private var isFocused
    let seat: TrailerFocus
    @State private var ticket: UUID?

    var body: some View {
        Color.clear
            .onChange(of: isFocused, initial: true) { _, focused in
                if focused { ticket = seat.enter(nil) } else { leave() }
            }
            .onDisappear(perform: leave)
    }

    private func leave() {
        seat.leave(ticket)
        ticket = nil
    }
}

extension View {
    /// Cages a browse page's scrolling content in a bottom strip. The focus engine centers focused
    /// rows inside THIS viewport, so they are geometrically incapable of riding up over the hero;
    /// rows leaving the strip fade out at its top edge instead of clipping hard.
    func heroBottomStrip(height: CGFloat = 470) -> some View {
        mask(VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                .frame(height: 50)
            Color.black
        })
        .frame(height: height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

/// The browse pages' background layer: the focused title's artwork at full bleed with a detail
/// block (title, meta line, synopsis) on the upper-left band. Content scrolls over it.
struct BrowseHeroBackdrop<TrailerLayer: View>: View {
    @ObservedObject var model: FocusedItemModel
    var detailsTop: CGFloat = 90   // Home: just under the tab bar; grid pages: below their chips
    /// When set, the block's BOTTOM is pinned this far above the container's bottom edge instead of
    /// using `detailsTop`. The rails strip anchors to the same edge, so the two can never collide
    /// even as the tab bar shows or hides and shifts the top safe area.
    var detailsBottom: CGFloat? = nil
    /// The ambient muted trailer clip, layered BETWEEN the still backdrop and the details block so the
    /// logo / title / meta / synopsis stay legible OVER the clip (identical to how they read over the
    /// still art). Home passes its focus-settled `TVInHeroTrailerView` here; grid pages pass nothing
    /// (the default `EmptyView`), so their still-art heroes are unchanged. Previously the clip was an
    /// `.overlay` on this view, which painted it ABOVE the details and blanked the hero of all its text
    /// while the clip played.
    var trailer: () -> TrailerLayer
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var profiles: ProfileStore
    @Environment(\.engineObservationActive) private var routeVisible
    @Environment(\.ambientShowing) private var ambientShowing
    @Environment(\.scenePhase) private var scenePhase
    @ReducedMotion private var reduceMotion
    @Environment(\.browseRendering) private var rendering
    @Environment(\.browseDecorations) private var decorations
    /// Settings > Effects and performance: animated, still or no focus art.
    @AppStorage(VisualEffects.backdropKey) private var backdropChoice = VisualEffects.auto
    private var backdropMode: VisualEffects.Backdrop {
        VisualEffects.backdrop(stored: backdropChoice, reduced: PerformanceMode.reduced)
    }
    /// The focused title's clean TMDB clearlogo (textless PNG), resolved by id like the landscape cards.
    /// nil until it resolves (or when TMDB has none / no key) - the title then falls back to styled text.
    @State private var heroLogo: (id: UUID, image: UIImage)?

    init(
        model: FocusedItemModel,
        detailsTop: CGFloat = 90,
        detailsBottom: CGFloat? = nil,
        @ViewBuilder trailer: @escaping () -> TrailerLayer = { EmptyView() }
    ) {
        self.model = model
        self.detailsTop = detailsTop
        self.detailsBottom = detailsBottom
        self.trailer = trailer
    }

    var body: some View {
        let visible = routeVisible && !ambientShowing && scenePhase == .active
        let focus = model.artworkID
        let visibleID = visible && model.permitsArtwork(focus) ? focus : nil
        let animated = backdropMode == .animated && !reduceMotion && decorations
        ZStack(alignment: .topLeading) {
            Theme.Palette.canvas.viewerBackground().ignoresSafeArea()
            if let hero = model.hero, let access = model.artworkAccess, visibleID != nil {
                if backdropMode != .off {
                    FullBleedBackdrop(url: hero.backdrop, allowsUltraHD: hero.allowsUltraHD ?? false,
                                      focus: .init(grant: access.id, id: focus), animatesFocus: animated,
                                      isCurrent: { model.permitsArtwork(focus) })
                        .id(access.id)
                        .transition(.identity)
                }
                // The muted trailer clip sits OVER the still backdrop but UNDER the details, so a
                // resolved clip becomes the moving background while the logo / meta / synopsis stay on
                // top (the fallback still art keeps the same z-order, so the hero never blanks).
                trailer()
                if model.detailsVisible {
                    positioned(detailsBlock(hero)
                        .trailerChrome()
                        .frame(maxWidth: 860, alignment: .leading)
                        .padding(.leading, Theme.Space.screenEdge))
                        .id("details-\(hero.id)")
                        .transition(.opacity)
                }
            }
        }
        .animation(animated && visibleID != nil ? .easeOut(duration: 0.35) : nil, value: model.hero?.id)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: model.detailsVisible)
        // Resolve the focused title's clearlogo by id (TMDB, same source as the landscape cards) so the
        // hero shows the logo in place of the serif title text, matching the iOS/Mac hero. Re-runs per hero.
        .task(id: rendering.lightweight ? nil : visibleID) { await loadHeroLogo(visibleID) }
        .onDisappear { model.suspendArtwork(); heroLogo = nil }
        .onAppear { if visible { model.resumeArtwork() } }
        .onChange(of: visible) {
            if visible { model.resumeArtwork() }
            else { model.suspendArtwork(); heroLogo = nil }
        }
        .onReceive(profiles.$activeID) { id in
            if id != profiles.activeID { model.resetFocus() }
        }
        .onReceive(profiles.$profiles) { roster in
            if let access = model.artworkAccess, !access.matches(roster) {
                model.resetFocus()
            }
        }
        .onChange(of: profiles.needsPicker) { if profiles.needsPicker { model.resetFocus() } }
        .onReceive(CoreBridge.shared.$addons) { _ in retireInvalidFocus() }
        .onReceive(LiveStationPrivacy.shared.$revision.dropFirst()) { _ in model.resetFocus() }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .receive(on: DispatchQueue.main)) { _ in retireInvalidFocus() }
        // No ignoresSafeArea here: the image layer handles its own full-bleed, and keeping this
        // container inside the safe area lets the tab bar reclaim focus when you press up at the top.
    }

    private func retireInvalidFocus() {
        if let access = model.artworkAccess, !access.isCurrent { model.resetFocus() }
    }

    @ViewBuilder private func positioned<Content: View>(_ content: Content) -> some View {
        if let detailsBottom {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.bottom, detailsBottom)
        } else {
            content.padding(.top, detailsTop)
        }
    }

    /// Editorial rhythm: a tight title-meta pairing, then air before the synopsis, so the block
    /// reads as one composed unit instead of evenly stacked lines.
    private func detailsBlock(_ hero: FocusedHero) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let heroLogo, heroLogo.id == model.artworkID {
                // The clearlogo IS the title in image form; expose the name to VoiceOver, not the art.
                Image(uiImage: heroLogo.image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 540, maxHeight: 180, alignment: .leading)
                    .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
                    .accessibilityLabel(hero.title.addonDisplayText)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Text(verbatim: hero.title.addonDisplayText).accessibilityAddTraits(.isHeader)
                    .font(Theme.Typography.screenTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(2).minimumScaleFactor(0.7)
                    .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
            }
            Text(verbatim: hero.metaLine.addonDisplayText)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.top, 14)
            if let genres = hero.genreLine {
                Text(verbatim: genres.addonDisplayText)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .padding(.top, 6)
            }
            if let overview = hero.overview, !overview.isEmpty {
                Text(verbatim: overview.addonDisplayParagraph)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(3).lineSpacing(5)
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.top, 18)
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
    }

    /// Resolve + load the focused hero's clearlogo. Resets immediately on every hero change so the title
    /// text shows at once, then swaps to the logo when it resolves (nil = TMDB has none / no key = text stays).
    private func loadHeroLogo(_ focus: UUID?) async {
        guard !Task.isCancelled else { return }
        heroLogo = nil
        guard !rendering.lightweight, let focus, model.permitsArtwork(focus), let hero = model.hero else { return }
        // fanart.tv clearlogo first (when enabled), else the ERDB-aware add-on/metahub logo. Both fail-soft.
        let resolved = await Fanart.logo(id: hero.id, type: hero.type)
            ?? PosterArtwork.logo(id: hero.id, fallback: hero.logo ?? metahubLogo(for: hero.id))
        guard !Task.isCancelled, model.permitsArtwork(focus), let access = model.artworkAccess, let lg = resolved,
              let img = await PosterImageLoader.load(lg, maxPixel: 1280, grant: access.id),
              !Task.isCancelled, model.permitsArtwork(focus) else { return }
        heroLogo = (focus, img)
    }
}

/// Cinematic LANDSCAPE artwork for a catalog card: a 16:9 cell filled with the title's CLEAN TMDB backdrop
/// (textless, no rating overlay), resolved by id via `LandscapeBackdropCache`. With no TMDB backdrop (no key
/// set, or none on TMDB) it does NOT crop a 2:3 poster into an ugly slab: it fills with a heavily blurred +
/// darkened copy of the poster and lays the poster fit/centered on top, so the 16:9 frame always looks
/// intentional. The add-on `meta.background` is deliberately NOT used (it is frequently a 2:3 poster URL, the
/// source of the cropped art that got the first landscape attempt reverted). Same cached loader as `PosterArt`.
struct LandscapeArt: View {
    @Environment(\.browseRendering) private var rendering
    @Environment(\.browseDecorations) private var decorations
    let id: String?
    let type: String
    let title: String
    let poster: String?
    var width: CGFloat = kLandscapeCardWidth
    /// Poster corner radius, defaulting to the system card radius. `PosterCard` passes the user's
    /// `posterRadius` preset so the Poster Style corner-radius control is honored on tvOS (#105).
    var radius: CGFloat = Theme.Radius.card
    private struct Request: Equatable {
        let id: String?
        let type: String
        let posters: [String]
        let pixels: Int
    }

    private var request: Request {
        .init(id: id, type: type, posters: PosterArtwork.landscapePosters(id: id, originals: [poster]).urls,
              pixels: rendering.landscapePixels)
    }

    @State private var image: UIImage?
    @State private var logo: UIImage?
    @State private var usedBackdrop = false
    @State private var failed = false
    /// What `image` belongs to. A card that comes back keeps its picture while it looks again.
    @State private var shown: Request?

    private var height: CGFloat { (width * 9 / 16).rounded() }

    var body: some View {
        Theme.Palette.surface2
            .overlay {
                if let image {
                    if usedBackdrop {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        LandscapePosterFallback(image: Image(uiImage: image), background: Theme.Palette.surface2,
                                                blurRadius: decorations && VisualEffects.glassEnabled ? 26 : nil)
                    }
                } else if failed {
                    Image(systemName: "film").font(.system(size: 40)).foregroundStyle(Theme.Palette.textTertiary)
                } else {
                    ProgressView().tint(Theme.Palette.textTertiary)
                }
            }
            .overlay { if usedBackdrop { titleLayer } }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(alignment: .topLeading) { ratingBadge }
            .task(id: request) { await load(request) }
    }

    /// IMDb cards draw ratings over either a backdrop or a plain poster.
    @ViewBuilder private var ratingBadge: some View {
        if let id, id.hasPrefix("tt") {
            CardRatingBadge(id: id, type: type, active: PosterArtwork.bakesRatings,
                            textSize: 15, reservedTrailing: 48)
                .padding(Theme.Space.sm)
        }
    }

    /// The title ON the cinematic backdrop: the title's clean TMDB clearlogo when one resolves, else the
    /// title as styled text, both over a bottom scrim so they read on any backdrop.
    @ViewBuilder private var titleLayer: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
            if let logo {
                Image(uiImage: logo).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: width * 0.6, maxHeight: height * 0.42, alignment: .bottomLeading)
                    .padding(Theme.Space.md)
            } else {
                Text(verbatim: title.addonDisplayText)
                    .font(.system(size: 22, weight: .bold)).lineLimit(2)
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 4, y: 1)
                    .padding(Theme.Space.md)
            }
        }
    }

    private func load(_ request: Request) async {
        if shown != request { image = nil; logo = nil; usedBackdrop = false; shown = request }
        failed = false
        guard await rendering.readyForArtwork() else { return }
        // Clean TMDB textless 16:9 backdrop (cached by id). Only a real backdrop fills the cell.
        if let id = request.id, let bd = await LandscapeBackdropCache.backdrop(id: id, type: request.type),
           !Task.isCancelled, let img = await fetch(bd) {
            guard !Task.isCancelled else { return }
            image = img; usedBackdrop = true
            // Title overlay: prefer the clearlogo (PNG); titleLayer falls back to text when nil.
            if !rendering.lightweight, let lg = await LandscapeBackdropCache.logo(id: id, type: request.type),
               !Task.isCancelled {
                let loadedLogo = await fetch(lg)
                guard !Task.isCancelled else { return }
                logo = loadedLogo ?? logo
            }
            return
        }
        if usedBackdrop { return }
        let loaded = await ArtworkFallbackPolicy.firstAvailable(request.posters) { await fetch($0) }
        guard !Task.isCancelled else { return }
        image = loaded ?? image
        failed = image == nil
    }

    private func fetch(_ raw: String?) async -> UIImage? {
        guard let raw, !raw.isEmpty else { return nil }
        // Shared loader: dedicated large URLCache, bounded concurrency, off-main ImageIO decode, retry. 16:9
        // backdrops are wider than portrait posters, so allow a larger downsample ceiling to keep the art crisp.
        // Returns nil (without latching a failure) on a scroll-away cancel so the card retries on the next appear.
        return await PosterImageLoader.load(raw, maxPixel: CGFloat(rendering.landscapePixels))
    }
}

private struct PosterSourcePressStyle: ButtonStyle {
    let type: String
    let id: String
    let videoID: String?

    func makeBody(configuration: Configuration) -> some View {
        CardFocusStyle().makeBody(configuration: configuration)
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { SourceFocus.shared.adopt(type: type, id: id, videoID: videoID) }
            }
    }
}

/// The focusable poster + title used in every rail and grid. Navigates to the detail page; crafted
/// focus (scale + ember glow + lift) comes from `CardFocusStyle`. Optional progress stripe for
/// in-progress titles.
struct PosterCard: View {
    @Environment(\.movieWatchCounts) private var movieCounts
    @Environment(\.homeTrailerFocus) private var trailerFocus
    let title: String
    let poster: String?
    let type: String
    let id: String
    var progress: Double? = nil
    /// The saved resume position in seconds, shown as a small "1:03" timecode badge on the poster
    /// (alongside the progress stripe) so Continue Watching cards say where playback resumes. Nil on
    /// every non-CW card, so their tiles are unchanged.
    var resumeSeconds: Double? = nil
    /// Watched state (docs/DESIGN-SYSTEM.md section 3, "Poster card": dim plus a check badge; 55% opacity is our value for "dim").
    /// Mirrors the DetailView episode-thumbnail treatment. Data-bearing callers pass it: the
    /// Library grid (its own per-profile helper) and, since #111, the Home catalog rails and
    /// category grids (via the shared per-profile `WatchedIndex` set). The default keeps every
    /// other card pixel-identical.
    var isWatched: Bool = false
    var dimHomeArtwork = false
    /// Explicit PORTRAIT card width, for callers that lay cards into FIXED grid cells (TVCategoryBrowse's
    /// 4-across grid) and need the card to EXACTLY fill its cell. nil = the self-sizing rails/surfaces, which
    /// honor the user's Poster Style width preset (#105). A fixed-cell caller MUST pass its cell width or the
    /// preset (134-286pt) overflows the fixed cell and cards overlap their neighbours (#28/#104).
    var width: CGFloat? = nil
    /// Explicit LANDSCAPE card width, for callers that lay cards into FIXED grid cells (TVCategoryBrowse's
    /// 4-across grid). Landscape mode ignores `width` (all rails share one cinematic width), so without
    /// this a fixed-cell grid rendered full-size landscape cards inside narrower cells and neighbouring
    /// tiles overlapped (#28). Nil = the rail-standard kLandscapeCardWidth.
    var landscapeWidth: CGFloat? = nil
    var homeCatalogueShape = HomeCatalogueLayout.RowStyle.Shape.profile
    var menu: PosterMenu = .none
    /// Account-private remote rows may reuse only already-warm local art. They must not enrich, resolve,
    /// fetch, or persist artwork based on private playback history.
    var privateArtwork = false
    var serverTitleOnly = false
    var focusedVideoID: String? = nil
    var onNotInterested: (() -> Void)? = nil
    var onFocus: (() -> Void)? = nil   // browse pages report focus to drive the hero backdrop
    var directPlay: (() -> Void)? = nil   // Continue Watching: resume the same link straight into the player
    var onDetails: (() -> Void)? = nil    // Continue Watching: open the full detail page from the long-press menu
    var watching: CWDisplayDecoration? = nil
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @ObservedObject private var apiKeys = ApiKeys.shared
    @ObservedObject private var l10n = LocalizedMetadataStore.shared   // localized title/poster override

    /// The title to show: the pooled localized title in the user's language when available, else the caller's.
    private var displayTitle: String { privateArtwork ? title : (l10n.title(for: id) ?? title) }
    /// The poster to show: the pooled localized (language-matched) poster when available, else the caller's.
    private var displayPoster: String? { privateArtwork ? poster : (l10n.poster(for: id) ?? poster) }

    /// Cinematic 16:9 landscape pill vs legacy 2:3 portrait poster, per the Appearance setting. Gated on
    /// a TMDB key: without one every backdrop falls back to the blurred-poster composite, so keyless
    /// users keep the clean portrait grid until they add a key (Settings > API keys).
    private var landscape: Bool {
        watching?.options.art != .poster && (!privateArtwork || serverTitleOnly)
            && homeCatalogueShape.landscape(default: catalogPrefs.landscapeCards && apiKeys.hasTMDB)
    }
    /// Only a public card that drives the backdrop may preview.
    private var trailerTitle: TrailerFocus.Title? {
        privateArtwork || serverTitleOnly || onFocus == nil ? nil : .init(id: id, type: type)
    }
    private var hidesLabels: Bool { watching?.hidesLabels(catalogPrefs.hidePosterLabels) ?? catalogPrefs.hidePosterLabels }
    /// A rendered catalog card retains the minimum engine preview needed for a menu action after the
    /// backing board/discover/search page has been unloaded. CoreBridge still prefers its resident raw
    /// engine preview and accepts this only after canonical id/type validation.
    @State private var pendingLibraryRemoval: TrackerLibrarySelection?
    private var catalogPreview: LibraryWatchedMutationPolicy.MetaPreview {
        .init(id: id, type: type, name: title, poster: poster)
    }
    /// Landscape cards use one cinematic width (or the caller's explicit grid-cell width); portrait cards
    /// honor an EXPLICIT caller width (a fixed grid cell) when given, else the user's Poster Style width
    /// preset (#105). Self-sizing rails/surfaces pass nothing (`width == nil`), so the preset drives their
    /// portrait size everywhere; only a fixed-cell grid passes its cell width so the card fills the cell.
    private var cardWidth: CGFloat {
        landscape ? (landscapeWidth ?? kLandscapeCardWidth) : (width ?? catalogPrefs.posterWidth.tvWidth)
    }

    var body: some View {
        cardLink.posterTitleMenu(type: type, id: id, title: displayTitle,
                                 restricted: privateArtwork || serverTitleOnly,
                                 hasItems: menu != .none, onNotInterested: onNotInterested) {
            menuItems
        }
        .trackerLibraryConfirmation($pendingLibraryRemoval, id: id, type: type) { routes in
            guard routes == librarySelection(removing: true) else { return }
            TrackerLibrarySelection.$intent.withValue(routes) {
                CoreBridge.shared.removeFromLibraryFromMenu(catalogPreview)
            }
        }
    }

    private func librarySelection(removing: Bool) -> TrackerLibrarySelection {
        let watchedOnly = removing && CoreBridge.shared.library?.catalog.first { $0.id == id }?.previouslyWatched == true
        return .capture(id: id, type: type, removing: removing,
                        localOnly: watchedOnly || privateArtwork || serverTitleOnly)
    }

    @ViewBuilder private var cardLink: some View {
        if let directPlay {
            Button {
                if !privateArtwork { SourceFocus.shared.adopt(type: type, id: id, videoID: focusedVideoID) }
                directPlay()
            } label: { cardLabel }
                .buttonStyle(CardFocusStyle())
        } else if let onDetails {
            Button {
                if !privateArtwork { SourceFocus.shared.adopt(type: type, id: id, videoID: focusedVideoID) }
                onDetails()
            } label: { cardLabel }
                .buttonStyle(CardFocusStyle())
        } else {
            NavigationLink { DetailView(type: type, id: id) } label: { cardLabel }
                .buttonStyle(PosterSourcePressStyle(type: type, id: id, videoID: focusedVideoID))
        }
    }

    private var cardLabel: some View {
        legacyCardLabel
    }

    private var legacyCardLabel: some View {
        let moviePlays = movieCounts.count(type: type, id: id, privateArtwork: privateArtwork || serverTitleOnly)
        return Group {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Group {
                    if serverTitleOnly || watching?.options.art == .title {
                        ServerTitleArt(title: displayTitle.addonDisplayText, type: type, accent: Theme.Palette.accent,
                                       showTitle: hidesLabels)
                            .frame(width: cardWidth, height: landscape ? (cardWidth * 9 / 16).rounded() : cardWidth * 1.5)
                            .clipShape(RoundedRectangle(cornerRadius: catalogPrefs.posterRadius.radius, style: .continuous))
                    } else if landscape {
                        LandscapeArt(id: id, type: type, title: displayTitle, poster: displayPoster ?? poster,
                                     width: cardWidth, radius: catalogPrefs.posterRadius.radius)
                    } else if privateArtwork, TraktArtworkPolicy.isFirstPartyArtwork(displayPoster) {
                        // Trakt's documented first-party CDN art is safe to fetch through the normal
                        // cache-backed loader. Keep the exact validated URL from the row: do not wrap it
                        // in PosterArtwork, which could enrich a private title through another service.
                        PosterArt(displayPoster, width: cardWidth, radius: catalogPrefs.posterRadius.radius)
                    } else if privateArtwork {
                        WarmPosterArt(poster: displayPoster, width: cardWidth, radius: catalogPrefs.posterRadius.radius)
                    } else {
                        PosterArt(PosterArtwork.poster(id: id, fallback: displayPoster), width: cardWidth, radius: catalogPrefs.posterRadius.radius)
                    }
                }
                    .overlay(alignment: .bottom) {
                        if !isWatched, let progress, progress > 0.01 {
                            ProgressStripe(value: progress).padding(Theme.Space.xs)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        CWStatusBadge(decoration: watching).padding(.top, landscape ? 44 : 0)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if watching?.showsTimecode != false, let resumeSeconds, let timecode = resumeTimecode(resumeSeconds) {
                            Text(timecode)
                                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                // glass-Browse: the on-poster badge alpha (never the poster image itself),
                                // so the resume timecode reads as VortX chrome instead of a flat black pill.
                                .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
                                .padding(Theme.Space.sm)
                                .accessibilityLabel("Resumes at \(timecode)")
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if isWatched, moviePlays == nil {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title2).foregroundStyle(Theme.Palette.accent)
                                .padding(8).shadow(radius: 3)
                                .accessibilityLabel("Watched")
                        }
                    }
                    .opacity(isWatched ? 0.55 : 1)
                    .opacity(dimHomeArtwork ? 0.62 : 1)
                    .overlay(alignment: .topTrailing) {
                        if let moviePlays { MovieWatchBadge(count: moviePlays) }
                    }
                if !hidesLabels {
                    Text(verbatim: displayTitle.addonDisplayText)
                        .font(.system(size: 18, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .frame(width: cardWidth, alignment: .leading)
                }
                if let episode = watching?.episodeLabel {
                    Text(verbatim: episode.addonDisplayText).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true).frame(width: cardWidth, alignment: .leading)
                }
            }
            // Read the card as one element so VoiceOver says the title and the resume
            // timecode together, not a stray "1:03" after the title.
            .accessibilityElement(children: .combine)
            .background {
                if trailerTitle == nil, let trailerFocus { WithheldTrailerSeat(seat: trailerFocus) }
                if let onFocus {
                    FocusReporter(onFocus: onFocus, lookup: {
                        guard !privateArtwork, !serverTitleOnly else { return nil }
                        return SourceFocus.shared.begin(.navigation, type: type, id: id, videoID: focusedVideoID)
                    }, trailerTitle: trailerTitle)
                    .id([type, id, focusedVideoID ?? ""])
                }
            }
            // Pin the focus/long-press interaction region to the card's RESTING rect. Without this,
            // tvOS builds the context-menu preview from the focused card's scaled-up, shadow-offset
            // frame (see CardFocusStyle), which bleeds into the next rail and makes a long-press snap
            // focus to the row below instead of holding the card in place.
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    /// Long-press actions, fired straight at the engine (`CoreBridge.shared`). Continue Watching and the
    /// catalogs both refresh on their own when the engine re-emits the affected fields.
    @ViewBuilder private var menuItems: some View {
        switch menu {
        case .none:
            EmptyView()
        case .continueWatching:
            if let onDetails {
                Button(action: onDetails) {
                    Label("Details", systemImage: "info.circle")
                }
            }
            Divider()
            Button(role: .destructive) {
                CoreBridge.shared.removeFromContinueWatching(id: id)
            } label: {
                Label("Remove from Continue Watching", systemImage: "minus.circle")
            }
        case .catalog:
            let routes = librarySelection(removing: false)
            Button {
                guard routes == librarySelection(removing: false), routes.current else { return }
                TrackerLibrarySelection.$intent.withValue(routes) {
                    CoreBridge.shared.addToLibraryFromMenu(catalogPreview)
                }
            } label: {
                Label(routes.menuLabel, systemImage: "plus.circle")
            }
            Button {
                CoreBridge.shared.setCatalogWatched(metaId: id, true, fallbackPreview: catalogPreview)
            } label: {
                Label("Mark as Watched", systemImage: "checkmark.circle")
            }
            Button {
                CoreBridge.shared.setCatalogWatched(metaId: id, false, fallbackPreview: catalogPreview)
            } label: {
                Label("Mark as Unwatched", systemImage: "circle")
            }
        case .library:
            Button {
                CoreBridge.shared.setLibraryItemWatched(id: id, true)
            } label: {
                Label("Mark as Watched", systemImage: "checkmark.circle")
            }
            Button {
                CoreBridge.shared.setLibraryItemWatched(id: id, false)
            } label: {
                Label("Mark as Unwatched", systemImage: "circle")
            }
            Divider()
            let routes = librarySelection(removing: true)
            Button(role: .destructive) {
                guard routes == librarySelection(removing: true), routes.current else { return }
                pendingLibraryRemoval = routes
            } label: {
                Label(routes.menuLabel, systemImage: "trash")
            }
        }
    }
}

/// A thin resume-progress bar that sits at the bottom of a poster.
struct ProgressStripe: View {
    let value: Double
    @EnvironmentObject private var theme: ThemeManager

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.black.opacity(0.55))
                Capsule().fill(Theme.Palette.accent).frame(width: max(6, geo.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 6)
    }
}

/// A centered empty / not-signed-in / error state: an icon, a title, and a short line.
/// Used instead of an endless spinner when there is genuinely nothing to show.
struct CoreEmptyState: View {
    let systemImage: String
    let title: String
    let message: String
    var showsSignInButton = false
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var theme: ThemeManager
    @State private var showingLogin = false

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            Image(systemName: systemImage)
                .font(.system(size: 60, weight: .regular))
                .foregroundStyle(Theme.Palette.accent)
            Text(title)
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(message)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .frame(maxWidth: 760)
            if showsSignInButton {
                Button {
                    showingLogin = true
                } label: {
                    Label("Sign In", systemImage: "person.crop.circle")
                }
                .buttonStyle(PrimaryActionStyle())
                .padding(.top, Theme.Space.sm)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Space.screenEdge)
        .fullScreenCover(isPresented: $showingLogin) {
            LoginView(account: account)
        }
    }

    /// The standard "you are not signed in" state, shown on the main tabs.
    static var signedOut: CoreEmptyState {
        CoreEmptyState(
            systemImage: "person.crop.circle.badge.questionmark",
            title: "Sign in to get started",
            message: "Sign in to load your library, catalogs, and add-ons. Sign in to VortX, or connect a Stremio account.",
            showsSignInButton: true
        )
    }
}

/// The standard large accent spinner. controlSize(.large) does not exist in
/// older tvOS SDKs (the CI runner's Xcode fails on it), so the size comes from
/// a scale instead, which renders the same everywhere.
struct BigSpinner: View {
    var body: some View {
        ProgressView().scaleEffect(1.5).tint(Theme.Palette.accent)
    }
}

/// Full localized language NAME for an ISO 639 code, so tvOS shows "English", "French", "Italian"
/// rather than bare codes ("en", "fr", "it") like iOS/Mac already do.
///
/// Handles the code shapes that reach us from mpv tracks and add-on tags:
///   - a 2-letter ISO 639-1 code ("en") resolves directly;
///   - a region/script-tagged code ("pt-BR", "zh-Hant") resolves on its base ("pt", "zh");
///   - a 3-letter ISO 639-2 code ("eng", "fre", "ita") is normalized to its 2-letter base via
///     `Locale(identifier:).language.languageCode` first (localizedString(forLanguageCode:) alone
///     returns nil for many 3-letter codes on tvOS, which is what left "ENG"/"FRE"/"ITA" showing).
///
/// Fallback chain never blanks: unknown / und -> "Unknown"; a code the locale database can't name
/// -> its uppercased self. Mirrors the intent of `LanguageIndexClient.displayLabel` but tolerant of
/// 3-letter and region-carrying inputs.
func fullLanguageName(_ code: String) -> String {
    let trimmed = code.trimmingCharacters(in: .whitespaces).lowercased()
    guard !trimmed.isEmpty, trimmed != "und", trimmed != "unknown" else { return "Unknown" }
    // Try the raw code as-is first (handles clean 2-letter codes), then fold a region/script-tagged
    // or 3-letter code down to its 2-letter base and try that.
    if let name = Locale.current.localizedString(forLanguageCode: trimmed) { return name.capitalized }
    let base = Locale(identifier: trimmed).language.languageCode?.identifier
        ?? trimmed.split(separator: "-").first.map(String.init)
        ?? trimmed
    if base != trimmed, let name = Locale.current.localizedString(forLanguageCode: base) {
        return name.capitalized
    }
    return trimmed.uppercased()
}
