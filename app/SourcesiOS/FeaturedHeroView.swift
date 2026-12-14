import SwiftUI
import QuartzCore   // CALayer / CABasicAnimation for the detached, render-server Ken Burns pan (#178)
#if canImport(UIKit)
import UIKit   // UIScreen / UIDevice for the screen-proportional hero band height
#elseif canImport(AppKit)
import AppKit  // NSApplication / NSScreen for the window-proportional macOS hero band height
#endif

/// A tint belongs to the exact displayed title/artwork, not whichever async sample finishes last.
struct FeaturedHeroTintKey: Equatable {
    let id: String?
    let type: String?
    let artwork: String?
}

struct FeaturedHeroTintSnapshot<Tint> {
    let key: FeaturedHeroTintKey
    let tint: Tint?

    static func accepting(_ tint: Tint?, for requested: FeaturedHeroTintKey,
                          current: FeaturedHeroTintKey, isCancelled: Bool) -> Self? {
        guard !isCancelled, requested == current else { return nil }
        return Self(key: requested, tint: tint)
    }

    func value(for current: FeaturedHeroTintKey) -> Tint? { key == current ? tint : nil }
}

/// The ambient featured hero shown at the top of Home, Library, and Discover, the touch/Mac twin of
/// the tvOS browse hero. It mirrors the `iOSDetailView` hero's visual language: a full-bleed
/// `meta.background` STILL backdrop with the same dual-gradient scrim, a logo-or-serif-title, the
/// ★rating · year · runtime · genres meta row, a 3-line synopsis, and a Play + Trailer action row.
///
/// This hero is an AMBIENT BILLBOARD, decoupled from the catalog grid: the model rotates it through a
/// random pool of top items as a still backdrop, and rotation quiets while the user interacts. It does
/// NOT auto-select / focus / ring any poster, and tapping a poster opens that title via normal
/// navigation rather than "featuring" it here (issue #53). When the featured item has a trailer whose
/// `playableURL` resolves and motion is allowed, a muted, looping clip plays as the hero backdrop (#44)
/// through the native libmpv player over the embedded server's `/yt` route (`InHeroTrailerView`), the
/// SAME path tvOS uses, no YouTube web embed (which YouTube's July-2025 Referer enforcement broke). The
/// still backdrop underneath is the permanent fallback, so a missing / slow / blocked clip never occludes
/// the art. The Play button opens the title's detail and the Trailer chip plays the trailer in-app in a
/// full-screen native player cover. The cross-fade, rotation, and the hero clip honour
/// `accessibilityReduceMotion` (the view swaps instantly and the clip is skipped when set).
struct FeaturedHeroView: View {
    @ObservedObject var model: FeaturedHeroModel
    /// Open the featured title's detail page (hero Play button).
    let onOpen: (FeaturedHeroItem) -> Void
    /// An optional ember uppercase kicker rendered above the title, the redesign mockup's "Featured" hero
    /// eyebrow. Only Home passes it; Library / Discover / Browse leave it nil so their heroes are unchanged.
    var eyebrow: String? = nil
    /// Home alone continues the existing cached art tint into its upper canvas. Other heroes
    /// leave this nil; no image loading or analysis is added by the surrounding page.
    var onTintChange: (@MainActor (FeaturedHeroTintSnapshot<Color>) -> Void)? = nil
    /// Height added to the shared band. Mac Home passes the space it reclaims above its Customize row so the
    /// billboard runs down to just above it; every other hero leaves it 0.
    var extraHeight: CGFloat = 0

    @ObservedObject private var l10n = LocalizedMetadataStore.shared   // localized hero title/logo override
    @ObservedObject private var playbackGate = FullscreenPlaybackGate.shared
    @EnvironmentObject private var theme: ThemeManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cinemaNavigationArtworkInset) private var navigationArtworkInset
    @Environment(\.ambientShowing) private var ambientShowing
    /// The "Auto-play trailers" setting, honored by the other three hero clip call sites (tvOS home + both
    /// detail pages). The home billboard clip gates on it too so turning trailers off in Settings actually
    /// stops this ambient clip, not just reduced-motion.
    @AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true

    /// The trailer presented full-screen IN-APP by the Trailer chip via the keyless WKWebView IFrame cover
    /// (`TrailerEmbedCover`) - the iOS/Mac FALLBACK path only, used when the native `/yt` resolver is
    /// unavailable (Lite build / no embedded server) but a YouTube id exists. Drives a cover.
    @State private var trailerEmbed: TrailerEmbedLaunch?
    /// The trailer presented full-screen IN-APP via the NATIVE libmpv/AVPlayer player - the PRIMARY full-trailer
    /// path (owner FINAL architecture): the server's `/yt/{id}` resolver URL, else the 10s `/clip` mp4 as a last
    /// resort. Native so nothing in the hero can show a YouTube error card or hand off to a browser (#103).
    @State private var trailerPlay: TrailerNativeLaunch?
    /// Transient "trailer is preparing" notice for the rare both-paths-out case (cold /clip AND no
    /// YouTube id): a small auto-dismissing capsule over the hero, never the full source-error screen.
    @State private var trailerNotice = false
    @State private var trailerNoticeTask: Task<Void, Never>?
    private struct AmbientTrailerRequest: Equatable {
        let heroID: String
        let trailerURL: URL
    }

    /// yt-direct: the ambient hero clip's attempted device-direct resolve, keyed by title and trailer URL.
    /// `url == nil` = attempted, no direct stream (mount the
    /// /yt worker URL). The clip waits for the attempt so it never remounts mid-loop on a late resolve.
    @State private var heroClipDirect: (request: AmbientTrailerRequest, url: URL?)?
    /// Dynamic dominant-color backdrop: the featured art's average color (PosterImageLoader.averageColor),
    /// painted as the band's BASE layer in place of flat canvas, so the load-in / fallback state and the
    /// atmosphere behind the art already carry the title's palette. nil (no art / not computed yet) keeps
    /// today's fixed canvas + gradients exactly, so this is purely additive ambience.
    @State private var heroTint: FeaturedHeroTintSnapshot<Color>?
    #if os(macOS)
    @State private var trackpadSwipe = HeroTrackpadSwipe()
    #endif

    private var heroTintKey: FeaturedHeroTintKey {
        .init(id: model.hero?.id, type: model.hero?.type,
              artwork: model.hero?.backdrop ?? model.hero?.poster)
    }
    private var currentHeroTint: Color? { heroTint?.value(for: heroTintKey) }

    /// Hero band height. iPhone: the billboard must command MORE THAN HALF the screen (owner ask), so the
    /// band is a fraction of the device screen height; 0.58 lands 55-60% visible even with the notch /
    /// home-indicator safe areas inside the bounds. The content row is bottom-anchored, so the extra
    /// height shows more backdrop above it. iPad's much taller canvas gets a gentler fraction with a cap
    /// so the hero stays a billboard, not a full page. macOS: taller than the old 460 but a FIXED cap, so
    /// a huge window never becomes all hero.
    static var heroHeight: CGFloat {
        #if os(macOS)
        // The Home billboard is a BILLBOARD, not the whole page: it takes ~64% of the window so Continue
        // Watching / the collections rails peek below it without scrolling (owner + design pass; the prior
        // 0.92 band ate the whole window and pushed the rails off-screen). Size off the HOSTING window's
        // content height, with a 560 floor so a short window still reads as a real billboard and a 900 cap so
        // an enormous display never lets the hero dominate. The band bleeds UNDER the floated top chrome via
        // `.ignoresSafeArea(.container, edges: .top)` (below): the search strip + nav pill float as glass over
        // the art with no bare canvas strip above, and the dual scrim keeps that chrome legible over the art.
        // Prefer `mainWindow`: a macOS sheet (the Who's-watching picker and other covers present as sheets on
        // Mac, ProfilesView.swift) becomes KEY while up but never MAIN, so keying off keyWindow made the ~7s
        // hero rotation recompute the band from the ~600pt sheet and snap the whole browse column to the 520
        // floor and back. mainWindow is the app window under the sheet, so it stays stable. Fall back to
        // keyWindow, then the first visible NON-sheet window, then the main screen's visible height (menu-bar
        // excluded) before any window resolves (launch / splash).
        let windowHeight = NSApplication.shared.mainWindow?.contentLayoutRect.height
            ?? NSApplication.shared.keyWindow?.contentLayoutRect.height
            ?? NSApplication.shared.windows.first(where: { $0.isVisible && !$0.isSheet })?.contentLayoutRect.height
            ?? NSScreen.main?.visibleFrame.height
            ?? 900
        return min(900, max(560, windowHeight * 0.64))
        #else
        // Size off the app WINDOW, not the physical screen: in iPad Split View / Slide Over the window is
        // shorter/narrower than UIScreen.main, so keying the band off the whole screen would let the
        // billboard eat a disproportionate share of a narrow multitasking window. Fall back to the full
        // screen when no foreground window scene is resolvable (which is also the full-screen iPhone case,
        // where window == screen, so that path is unchanged).
        let windowScene = UIApplication.shared.connectedScenes
            .first { $0.activationState == .foregroundActive } as? UIWindowScene
            ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        let screenHeight = windowScene?.keyWindow?.bounds.height
            ?? UIScreen.main.bounds.height
        if UIDevice.current.userInterfaceIdiom == .pad {
            return min(screenHeight * 0.45, 560)
        }
        // iPhone: a bit bigger than the prior 0.58 (owner H19b) - the band commands ~62% of the screen.
        // The band bleeds under the top safe area (H19a), so this fraction includes the status-bar region
        // rather than sitting below it, which is what removed the black gap above the hero.
        return screenHeight * 0.62
        #endif
    }

    private var heroHeight: CGFloat { Self.heroHeight + extraHeight }

    var body: some View {
        confinedHero
            .cinemaHeroCard()
            .padding(.horizontal, CinemaHeroCardGeometry.inset)
            .padding(.top, Theme.Space.xs)
    }

    private var confinedHero: some View {
        ZStack(alignment: .bottomLeading) {
            // The still backdrop image is the base art layer and the permanent fallback: the muted clip
            // (#44) only paints OVER it when a trailer id resolves, so a missing / slow / blocked embed
            // never leaves the band black; the artwork always shows through. Reduce-motion skips the
            // clip entirely.
            // The gate line rides the always-present backdrop: on the clip itself it never ran when the gate was
            // closed, since an empty view starts no task. Keyed on the gate state too, so it logs once when the
            // decision changes (a player opening or closing) rather than once per featured title.
            backdrop
                .task(id: heroTrailerGateKey) { logHeroTrailerGate() }
            if !ambientShowing { heroClip }
            if let hero = model.hero {
                content(hero)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.bottom, Theme.Space.lg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Key the overlay on the id so the text block cross-fades together with the art.
                    .id("hero-overlay-\(hero.id)")
                    .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .simultaneousGesture(heroSwipe)
        #if os(macOS)
        .overlay(alignment: .bottomTrailing) { pagingArrows }
        // Two-finger trackpad swipes page the hero while the pointer is over it.
        .onHover { hovering in trackpadSwipe.setActive(hovering) { model.step(by: $0) } }
        .onDisappear { trackpadSwipe.setActive(false, onSwipe: nil) }
        #endif
        // Mac branding now lives ONLY in the persistent top bar (iOSRootView.macTopBar); the old
        // hero-corner wordmark rendered a SECOND logo on every primary screen (owner report).
        // The rare "no trailer available right now" notice (both trailer paths out). A small capsule,
        // auto-dismissed by `showTrailerNotice`, so the Trailer chip never opens the source-error screen.
        .overlay(alignment: .bottom) {
            if trailerNotice {
                Text("Trailer is preparing, try again shortly")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    // glass-Browse: a non-interactive notice, so it flips to the shared toast glass
                    // preset in place of the flat black capsule.
                    .vortxGlassToast(in: Capsule())
                    .padding(.bottom, Theme.Space.md)
                    .transition(reduceMotion ? .identity : .opacity)
                    .allowsHitTesting(false)
            }
        }
        // The LazyVStack host has no horizontal padding (each rail insets itself), so the band is
        // already edge-to-edge, a fixed-height ambient scroll-header.
        // Animate the swap on the hero id; the model already wraps content changes in the matching
        // cross-fade, but keying the container guarantees art + overlay move as one.
        .animation(reduceMotion ? nil : .easeOut(duration: FeaturedHeroModel.heroCrossfade),
                   value: model.hero?.id)
        // Dynamic dominant-color backdrop: recompute the band's base tint per featured title, off-main and
        // cached (PosterImageLoader.averageColor). Cross-fades with the art; nil keeps the canvas fallback.
        .task(id: heroTintKey) {
            let requested = heroTintKey
            await MainActor.run { publishHeroTint(nil, for: requested) }
            let tint = await PosterImageLoader.averageColor(requested.artwork)
            await MainActor.run { publishHeroTint(tint, for: requested) }
        }
        // FALLBACK cover (iOS/Mac, no server): the keyless WKWebView IFrame, used only when the native /yt
        // resolver is unavailable (Lite build) but a YouTube id exists. Fills the window on macOS too.
        .platformFullScreenPlayerCover(item: $trailerEmbed) { launch in
            TrailerEmbedCover(youTubeID: launch.youTubeID, title: launch.title, onClose: { trailerEmbed = nil })
                .ignoresSafeArea()
        }
        // PRIMARY cover: the FULL trailer via the native /yt resolver (else the 10s /clip mp4) in libmpv/AVPlayer,
        // so the hero can never show a YouTube error card. This is the owner FINAL full-trailer path.
        .platformFullScreenPlayerCover(item: $trailerPlay) { launch in
            PlayerScreen(url: launch.url, title: launch.title, headers: nil, resumeSeconds: 0,
                         recordMeta: nil, isTrailer: true, audioSidecarURL: launch.audioSidecarURL,
                         onClose: { trailerPlay = nil })
                .id(launch.id)
                .ignoresSafeArea()
        }
    }

    @MainActor
    private func publishHeroTint(_ tint: Color?, for requested: FeaturedHeroTintKey) {
        guard let snapshot = FeaturedHeroTintSnapshot.accepting(tint, for: requested,
            current: heroTintKey, isCancelled: Task.isCancelled) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: FeaturedHeroModel.heroCrossfade)) {
            heroTint = snapshot
            onTintChange?(snapshot)
        }
    }

    /// The muted, looping, chromeless in-hero clip (#44), now played through libmpv via `InHeroTrailerView`
    /// (the embedded server's `/yt` route), mirroring tvOS. Mounted over the backdrop ONLY when motion is
    /// allowed and the featured item's trailer resolves a PLAYABLE url (nil on the Lite build, so it
    /// no-ops to the still backdrop there). Keyed on the URL so it reloads per item and tears down the
    /// moment the hero rotates to another title; the still backdrop underneath is the fallback when no
    /// clip plays. Decorative; the title / meta read first for VoiceOver.
    @ViewBuilder private var heroClip: some View {
        // Also gated by the RemoteConfig fleet kill-switch `features.trailers` (baked default true, so an
        // absent/null remote is identical to shipping): a remote `false` force-disables ambient hero trailers
        // fleet-wide; the user's "Auto-play trailers" setting still governs.
        if heroTrailerBlockReason == nil, let hero = model.hero, let clip = hero.ambientTrailerURL {
            let request = AmbientTrailerRequest(heroID: hero.id, trailerURL: clip)
            // Owner directive: the muted ambient in-hero trailer now plays the SAME full `/yt/{id}` trailer as
            // the Trailer button (`ambientTrailerURL` -> the native resolver), just muted + looping, instead of
            // the retired R2 `/clip` snippet or the flaky YouTube IFrame (the 151/152/153 embedder family). The
            // whole trailer loops (window nil). A miss never reveals, leaving the still backdrop + Ken Burns.
            // The explicit Trailer button still plays YouTube on demand.
            // yt-direct: try the DEVICE-DIRECT stream first (resolved on the user's own IP; the clip is
            // muted, so a video-only adaptive pick needs no audio sidecar). The clip mounts only after the
            // attempt lands so a late resolve never remounts it; a miss mounts the /yt worker URL.
            // The clear base keeps this container non-empty before the attempt lands: SwiftUI never starts a
            // `.task` on an empty view, so with only the conditional clip inside, the attempt never ran and no
            // Home clip ever mounted (0.5.4 Mac log: no Home trailer lines at all).
            ZStack {
                Color.clear
                if let attempt = heroClipDirect, attempt.request == request {
                    InHeroTrailerView(url: attempt.url ?? clip, height: heroHeight, window: nil)
                        .id("hero-clip-\(hero.id)")    // reload the clip for each new featured item / rotation
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .allowsHitTesting(false)
            .task(id: request) { await resolveHeroClipDirect(request, youTubeID: hero.trailerYouTubeID) }
        }
    }

    /// Gate the whole preview, including the direct resolver and the decoder's reachability probe.
    private var heroTrailerBlockReason: String? {
        if playbackGate.playerActive { return "playback_active" }
        if !autoplayTrailers { return "autoplay_off" }
        if !RemoteConfig.snapshot.isFeatureOn("trailers", default: true) { return "remote_off" }
        return reduceMotion ? "reduce_motion" : nil
    }

    /// The hero title plus its gate decision: the eligibility line is written once per change of either.
    private var heroTrailerGateKey: String {
        "\(model.hero?.id ?? "")|\(heroTrailerBlockReason ?? "allowed")"
    }

    /// Log trailer eligibility without claiming that a decoder started. No title identity is logged.
    private func logHeroTrailerGate() {
        guard let hero = model.hero else { return }
        let reason = heroTrailerBlockReason ?? (hero.ambientTrailerURL == nil ? "no_trailer" : nil)
        DiagnosticsLog.log("trailer", "hero surface=home result=" + (reason.map { "skip reason=\($0)" } ?? "eligible"))
    }

    private func heroTrailerRequestIsCurrent(_ request: AmbientTrailerRequest) -> Bool {
        !Task.isCancelled && !ambientShowing && heroTrailerBlockReason == nil
            && model.hero?.id == request.heroID && model.hero?.ambientTrailerURL == request.trailerURL
    }

    /// yt-direct: one attempt per featured trailer at resolving the ambient clip on the user's own IP.
    /// Fail-soft: any miss records `url = nil`, which mounts the existing /yt worker URL unchanged.
    private func resolveHeroClipDirect(_ request: AmbientTrailerRequest, youTubeID: String?) async {
        guard heroTrailerRequestIsCurrent(request), heroClipDirect?.request != request else { return }
        if let yt = youTubeID, !yt.isEmpty {
            let resolved = await YouTubeDirectResolver.resolve(videoID: yt, maxHeight: 1080)
            guard heroTrailerRequestIsCurrent(request) else { return }
            NSLog("[yt-direct] hero ambient: %@",
                  resolved.map { $0.isMuxed ? "direct-muxed" : "direct-pair" } ?? "fallback-worker")
            heroClipDirect = (request, resolved?.videoURL)
        } else {
            heroClipDirect = (request, nil)
        }
    }

    // MARK: Backdrop (full-bleed still art + dual scrim, lifted from iOSDetailView.backdrop)

    private var backdrop: some View {
        // GeometryReader pins BOTH art layers to the EXACT band size so `scaledToFill` always covers the
        // whole band at any window width. The cache-only poster fallback and the layer host both receive
        // this exact frame, so the wide macOS band never falls back to a natural image width with a bare
        // scrim beside it.
        GeometryReader { geo in
            ZStack {
                // Dynamic dominant-color base: the featured art's average color under everything, so the
                // band already carries the title's palette while the art streams in (and whenever a layer
                // above misses). nil = today's flat canvas, the graceful fallback. STATIC on purpose: a
                // solid tint has no visible pan, so leaving it off the render path is pixel-identical.
                (currentHeroTint ?? Theme.Palette.canvas)
                // Poster fallback layer: a slow or failed backdrop request must never leave a flat black
                // band (the iPhone "no backdrop" report). The poster is the catalog art the screen already
                // loaded, so it's almost always available; the layer host paints the band-filling art over
                // it on success. STATIC here (the pan lives on the layer below), and once the layer paints
                // its band-filling art this poster is fully occluded, so it matches the old Ken Burns exactly.
                posterFallback
                // The ambient Ken Burns pan now runs as a DETACHED CALayer `CABasicAnimation` on the render
                // server (KenBurnsLayerHost), off the main thread, in place of a SwiftUI `.repeatForever`
                // transform. On macOS `NSHostingView` SwiftUI could not promote that transform to a GPU
                // `CAAnimation`, so every display frame drove a whole-window relayout that re-rasterized the
                // sibling hero TEXT via Core Text (~55% of a core on idle Home, #178). Painting the backdrop
                // on its own layer and animating THAT keeps the exact motion at ~0% main-thread cost. The
                // host loads the 16:9 backdrop (poster fallback) through the shared PosterImageLoader.
                // The pan also rests while a fullscreen player covers the screen (macOS keeps this shell mounted
                // at opacity 0 under the player); reconcile re-adds it on the host's own epoch when it closes.
                KenBurnsLayerHost(backdrop: model.hero?.backdrop, poster: model.hero?.poster,
                                  reduceMotion: reduceMotion || playbackGate.playerActive,
                                  usesAcceptedImageFallback: navigationArtworkInset > 0)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .clipped()
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        // Cross-fade the artwork itself on id change so a new featured title dissolves in.
        .id(model.hero?.id ?? "")
        .transition(reduceMotion ? .identity : .opacity)
        .overlay(
            // Smooth multi-stop vertical fade to canvas so the rails / grid below read cleanly and the band
            // dissolves into the page with no hard seam (matches the detail hero's cinematic fade).
            LinearGradient(stops: [
                .init(color: .clear, location: 0.0),
                .init(color: Theme.Palette.canvas.opacity(0.15), location: 0.45),
                .init(color: Theme.Palette.canvas.opacity(0.55), location: 0.72),
                .init(color: Theme.Palette.canvas.opacity(0.88), location: 0.90),
                .init(color: Theme.Palette.canvas, location: 1.0),
            ], startPoint: .top, endPoint: .bottom)
        )
        .overlay(
            // Leading fade, the editorial touch the detail hero uses for the title column.
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.5), .clear],
                           startPoint: .leading, endPoint: .center)
        )
        .overlay(
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.45), .clear],
                           startPoint: .top, endPoint: .center)
        )
        .mask(CinemaHeroDissolve())
        // Purely decorative art + scrims; hide from VoiceOver so the title/meta read first.
        .accessibilityHidden(true)
    }

    /// The warm poster painted behind the backdrop so the band is never flat black while the bounded
    /// backdrop request is in flight. This is deliberately CACHE-ONLY: KenBurnsLoader owns the one
    /// progressive network/decode path, so a cold cache shows the dominant-color base instead of starting
    /// a second full-size unbounded request for the same poster. Falls to canvas only when there is no
    /// decoded poster at all (rare; the catalog/CW seed almost always carries one).
    private static let posterFallbackMaxPixel = CGFloat(HeroArtworkQualityPolicy.mobileLongEdge)

    @ViewBuilder private var posterFallback: some View {
        if let image = cachedPosterImage {
            cachedPosterImageView(image)
        } else {
            // Dominant-color tint while the owned progressive loader fetches/decodes the art (falls to
            // canvas with no tint). This path never starts a second request.
            (currentHeroTint ?? Theme.Palette.canvas)
                .accessibilityHidden(true)
        }
    }

    /// Read only the decoded cache so a poster already loaded by a rail or prior hero paints immediately.
    /// The fallback also accepts the loader's standard card budget because Home posters commonly arrive from
    /// a 900 px tile before the hero mounts; neither branch can fetch or decode.
    private var cachedPosterImage: VXPosterImage? {
        guard let poster = model.hero?.poster, let url = URL(string: poster) else { return nil }
        return PosterImageLoader.cached(url, maxPixel: Self.posterFallbackMaxPixel)
            ?? PosterImageLoader.cached(url)
    }

    @ViewBuilder
    private func cachedPosterImageView(_ image: VXPosterImage) -> some View {
        Group {
            #if canImport(UIKit)
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
            #elseif canImport(AppKit)
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
            #endif
        }
        // Match the GeometryReader's band bounds so a warm poster fills wide macOS bands too.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    // MARK: Overlay (logo-or-title · meta row · synopsis · actions)

    private func content(_ hero: FeaturedHeroItem) -> some View {
        // S5: title, meta, synopsis, actions, dots. The action row no longer splits the text block; the
        // buttons sit below the copy, matching the detail hero (iOSDetailView heroBelow / heroContent).
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            // The ember uppercase kicker above the title (redesign mockup). Ember-tinted (the hero kicker is
            // the accent, unlike the dim tertiary shelf eyebrows), with a soft shadow so it reads over art.
            if let eyebrow {
                Text(eyebrow)
                    .eyebrowStyle(Theme.Palette.accent)
                    .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
                    .accessibilityHidden(true)   // decorative kicker; the title/meta carry the VoiceOver content
            }
            titleOrLogo(hero)
            metaRow(hero)
            if let overview = hero.description, !overview.isEmpty {
                Text(overview)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(2)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: Theme.Space.readableColumn, alignment: .leading)
            }
            actionRow(hero)
            pagerDots
        }
    }

    /// Pager dots reflecting which of the rotating pool items is showing, the ambient-billboard cue the
    /// reference design uses. Hidden for a single-item pool (nothing to page). The active dot is the ember
    /// accent; the rest are a dim capsule. Decorative, so hidden from VoiceOver.
    @ViewBuilder private var pagerDots: some View {
        if model.pageCount > 1 {
            HStack(spacing: 6) {
                ForEach(0..<model.pageCount, id: \.self) { i in
                    // Each dot jumps straight to its title; the vertical padding gives the 6pt capsule a
                    // usable hit target without changing how the row looks.
                    Button { model.select(page: i) } label: {
                        Capsule()
                            .fill(i == model.page ? Theme.Palette.accent : Theme.Palette.textPrimary.opacity(0.28))
                            .frame(width: i == model.page ? 18 : 6, height: 6)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .animation(reduceMotion ? nil : Theme.Motion.state, value: model.page)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Featured title \(i + 1) of \(model.pageCount)")
                    .accessibilityAddTraits(i == model.page ? .isSelected : [])
                }
            }
        }
    }

    /// Touch (and Mac click-drag) paging: a horizontal flick pages the billboard, a vertical one is left to
    /// the page's scroll view. Simultaneous, so it never steals the vertical scroll that starts on the hero.
    private var heroSwipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                let dx = value.translation.width
                let flick = value.predictedEndTranslation.width
                guard abs(dx) > abs(value.translation.height) * 1.4,
                      abs(dx) > Self.swipeDistance || abs(flick) > Self.swipeDistance * 2 else { return }
                model.step(by: dx < 0 ? 1 : -1)
            }
    }

    private static let swipeDistance: CGFloat = 56

    #if os(macOS)
    /// Previous / next for a pointer, bottom-trailing over the art (the content block is leading-aligned,
    /// so the pair never covers the title or the actions).
    @ViewBuilder private var pagingArrows: some View {
        if model.pageCount > 1 {
            HStack(spacing: Theme.Space.sm) {
                CircleIconButton(systemName: "chevron.left", diameter: Theme.Control.circleChrome) {
                    model.step(by: -1)
                }
                .accessibilityLabel("Previous featured title")
                CircleIconButton(systemName: "chevron.right", diameter: Theme.Control.circleChrome) {
                    model.step(by: 1)
                }
                .accessibilityLabel("Next featured title")
            }
            .padding(.trailing, Theme.Space.md)
            .padding(.bottom, Theme.Space.lg)
        }
    }
    #endif

    /// The add-on logo when enrichment surfaced one (the editorial signature), else the serif hero
    /// type, mirrors `iOSDetailView.titleOrLogo`.
    @ViewBuilder private func titleOrLogo(_ hero: FeaturedHeroItem) -> some View {
        // fanart.tv clearlogo first (when enabled), else the ERDB-aware add-on/metahub logo, else serif text.
        // The shared component is used by tvOS + the detail pages too, so the logo behaves identically everywhere.
        // Prefer the imdb id (behaviorHints.defaultVideoId) when enrichment surfaced one: a TMDB/Kitsu catalog
        // title's `id` is tmdb:/kitsu: which fanart.tv/ERDB can't map, so the logo only resolves off the imdb
        // id (mirrors iOSDetailView's `meta.behaviorHints?.defaultVideoId ?? meta.id`).
        // Prefer a pooled LOCALIZED logo (user-language clearlogo) over the add-on/metahub logo when one exists.
        ResolvedTitleLogo(id: hero.defaultVideoId ?? hero.id, type: hero.type,
                          fallbackLogo: l10n.logo(for: hero.id) ?? hero.logo,
                          maxWidth: 320, maxHeight: 110, accessibilityName: l10n.title(for: hero.id) ?? hero.name) {
            heroTitle(hero)
        }
    }

    private func heroTitle(_ hero: FeaturedHeroItem) -> some View {
        Text(l10n.title(for: hero.id) ?? hero.name)
            .font(Theme.Typography.hero).tracking(-1)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(2).minimumScaleFactor(0.6)
            .fixedSize(horizontal: false, vertical: true)
            .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
    }

    /// ★ imdb · year · runtime, then genres as bordered meta chips (the redesign mockup's editorial chip
    /// row). Only HONEST data is shown: the mockup's "4K Dolby Vision" / "Atmos" chips are deliberately NOT
    /// fabricated here, because a Home hero item carries no stream-format metadata (that is a per-source
    /// fact resolved at play time), and VortX never claims a format it has not verified. The genre chips
    /// give the same editorial chip treatment from real catalog data. Two chips keep the row inside the
    /// band on a narrow iPhone; the shared `MetaBadge` primitive matches the detail page's badges.
    private func metaRow(_ hero: FeaturedHeroItem) -> some View {
        HStack(spacing: Theme.Space.sm) {
            if let imdb = hero.imdbRating {
                HStack(spacing: 5) {
                    Image(systemName: "star.fill").foregroundStyle(Theme.Palette.accent)
                    Text(imdb).foregroundStyle(Theme.Palette.textSecondary)
                }
                .font(Theme.Typography.label)
            }
            if let r = hero.releaseInfo {
                Text(r).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            if let rt = hero.runtime {
                Text(rt).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            ForEach(Array(hero.genres.prefix(2)), id: \.self) { genre in
                MetaBadge(text: genre)
            }
        }
        // Combine the rating/year/runtime/genre tokens into one VoiceOver phrase.
        .accessibilityElement(children: .combine)
    }

    /// Play (opens detail) + a Trailer chip shown only when a playable trailer resolves.
    private func actionRow(_ hero: FeaturedHeroItem) -> some View {
        HStack(spacing: Theme.Space.sm) {
            // A rounded "View Details" pill: tapping the hero opens the title's detail page (where Play
            // lives), so the label states what the tap does. Ember fill, big radius (the reference pill).
            Button { onOpen(hero) } label: {
                // The tap opens the detail page (where Play lives), not playback, so the glyph is an
                // info/detail cue rather than a play triangle: a filled play icon here reads as "start
                // playback" and contradicts both the label and the outcome (and VoiceOver reads "View
                // Details" while the visual said play).
                ViewThatFits(in: .horizontal) {
                    Label("View Details", systemImage: "info.circle.fill").fixedSize()
                    Text("Details").fixedSize()
                    Image(systemName: "info.circle.fill")
                }
                    .accessibilityLabel("View Details")
                    .font(Theme.Typography.label.weight(.semibold))
                    .foregroundStyle(Theme.Palette.onAccent)
                    .padding(.horizontal, Theme.Space.lg)
                    .padding(.vertical, Theme.Space.sm + 2)
                    // macOS: the primary hero CTA rides the shared PROMINENT ember-glass preset (translucent +
                    // Liquid-Glass on OS 26) instead of a raw solid accent fill, matching the detail hero's
                    // Watch CTA. Keeps the ember tint (default) and the onAccent label for AA contrast; the
                    // resting glow shadow is preserved. iOS/iPad keep the solid accent pill unchanged.
                    #if os(macOS)
                    .vortxGlassProminent(in: RoundedRectangle(cornerRadius: Theme.Radius.hero, style: .continuous))
                    .shadow(color: Theme.Palette.accent.opacity(0.35), radius: 18, y: 8)
                    #else
                    .background(Theme.Palette.accent,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.hero, style: .continuous))
                    .shadow(color: Theme.Palette.accent.opacity(0.35), radius: 18, y: 8)
                    #endif
            }
            .buttonStyle(.plain)

            trailerButton(hero)
            Spacer(minLength: 0)
        }
        .padding(.top, Theme.Space.xs)
    }

    /// The Trailer chip, shown only when the enriched hero carries a trailer whose `playableURL`
    /// resolves (so the Lite build, with no proxy, auto-hides it the same way the detail page does).
    /// Tapping it opens an explicit full-screen IN-APP player cover; it never autoplays inline.
    @ViewBuilder private func trailerButton(_ hero: FeaturedHeroItem) -> some View {
        let yt = hero.trailerYouTubeID
        if hero.clipURL != nil || (yt.map { !$0.isEmpty } ?? false) {
            Button {
                let name = hero.name, clip = hero.clipURL, ytID = yt
                let heroItem = hero, heroID = hero.id, heroType = hero.type
                Task { @MainActor in
                    // A6 (owner FINAL architecture): the Trailer BUTTON plays the FULL trailer ON DEMAND through
                    // the app's own server route (server.js `/yt/:id`, InnerTube -> a direct stream) NATIVELY in
                    // libmpv/AVPlayer - the SAME path our YouTube URL playback uses. The /clip mp4 is ONLY the 10s
                    // ambient billboard loop, so it is the last-resort fallback here, never the primary.
                    // D11 language pick: if the viewer prefers a non-English language and TMDB has a trailer in it,
                    // use that localized id. Only a genuine preferred-language hit (matchedPreferred) overrides,
                    // and only non-English prefs, so an English-default viewer keeps the default id. Fail-soft.
                    var chosenYT = (ytID?.isEmpty == false) ? ytID : nil
                    let prefs = TMDBClient.preferredTrailerLanguages.filter { $0 != "en" }
                    if !prefs.isEmpty {
                        let pick = await TMDBClient.preferredTrailerPick(metaID: heroID, type: heroType, preferredLanguages: prefs)
                        if pick.matchedPreferred, let localized = pick.key, !localized.isEmpty { chosenYT = localized }
                    }
                    let lang = TMDBClient.trailerLanguageBaseCode
                    // 0) DEVICE-DIRECT FIRST (yt-direct): resolve the YouTube stream on the user's own IP
                    //    (InnerTube from the app; a residential IP gets adaptive 1080p+, which plays in
                    //    libmpv with the separate audio stream as an --audio-file sidecar). Fail-soft: a
                    //    miss falls through to the /yt worker exactly as before.
                    if let ytID2 = chosenYT,
                       let resolved = await YouTubeDirectResolver.resolve(videoID: ytID2, maxHeight: 1080) {
                        NSLog("[yt-direct] hero trailer button: %@ h=%d", resolved.isMuxed ? "direct-muxed" : "direct-pair", resolved.height)
                        trailerPlay = TrailerNativeLaunch(url: resolved.videoURL, title: "\(name) Trailer",
                                                          audioSidecarURL: resolved.audioURL)
                    }
                    // 1) The FULL trailer via the native /yt resolver, played in the libmpv player cover.
                    else if let ytID2 = chosenYT, let native = heroItem.nativeTrailerURL(youTubeID: ytID2, languageCode: lang) {
                        NSLog("[yt-direct] hero trailer button: fallback-worker")
                        trailerPlay = TrailerNativeLaunch(url: native, title: "\(name) Trailer")
                    } else if let ytID2 = chosenYT {
                        // 2) FALLBACK (iOS/Mac only, no server / Lite): the FULL YouTube trailer via the keyless
                        //    IFrame embed cover.
                        trailerEmbed = TrailerEmbedLaunch(youTubeID: ytID2, title: "\(name) Trailer")
                    } else if let clip, await TrailerClipProbe.isReady(clip) {
                        // 3) LAST RESORT: no YouTube id at all - play the 10s /clip mp4 in libmpv, but ONLY if it
                        //    is actually warmed in R2 (a cold clip returns 404 clip_warming and libmpv would
                        //    dead-end). The probe miss queues the worker's background extract for a later tap.
                        trailerPlay = TrailerNativeLaunch(url: clip, title: "\(name) Trailer")
                    } else {
                        // 4) Nothing playable yet: a small transient notice, never the full source-error screen.
                        showTrailerNotice()
                    }
                }
            } label: {
                // The secondary hero action rides VortX's warm liquid-glass material as a floating glass
                // capsule (redesign mockup), next to the ember-filled primary. Appearance only: the tap
                // still opens the in-app trailer through the exact same resolve path as before.
                Label("Trailer", systemImage: "movieclapper")
                    .font(Theme.Typography.label.weight(.semibold))
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    #if os(macOS)
                    .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.pillFillAlpha, shadow: .pill, tone: .scrim, role: .chrome)
                    #else
                    .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.pillFillAlpha, shadow: .pill)
                    #endif
            }
            .buttonStyle(.plain)
        }
    }

    /// Surface the "no trailer right now" case as a small self-dismissing notice over the hero band
    /// instead of the full source-error screen. The probe miss already queued the worker's background
    /// extract, so a later tap usually plays.
    private func showTrailerNotice() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { trailerNotice = true }
        // The capsule is visual-only (allowsHitTesting false, no focus); speak it so a VoiceOver user who
        // tapped Trailer gets the same feedback instead of the tap appearing to do nothing.
        #if canImport(UIKit)
        UIAccessibility.post(notification: .announcement, argument: "Trailer is preparing, try again shortly")
        #endif
        trailerNoticeTask?.cancel()
        trailerNoticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { trailerNotice = false }
        }
    }
}

// MARK: - Ken Burns pan on a detached CALayer (off-main render-server animation, #178)

/// The ambient hero backdrop's slow pan + zoom (Ken Burns), re-homed from a SwiftUI `.repeatForever`
/// transform onto a DETACHED `CABasicAnimation` the render server runs on the compositor, off the main
/// thread. The old SwiftUI form was
/// `.scaleEffect(active ? 1.08 : 1.0, anchor: .center).offset(x: active ? 12 : -12, y: active ? 8 : -8)`
/// eased `.easeInOut(duration: 18).repeatForever(autoreverses: true)`. On macOS `NSHostingView`, SwiftUI
/// could not promote that repeating transform to a GPU `CAAnimation`, so every display frame drove a
/// whole-window `layoutSubtreeIfNeeded` + `renderDisplayList` that re-rasterized the SIBLING hero text
/// through Core Text (~55% of a core on an idle Home, #178). Expressed as a single layer animation the
/// motion is byte-for-byte the same while the main thread does nothing per frame. Reduce Motion adds no
/// animation (static art), exactly as before.
enum KenBurnsPan {
    static let scaleFrom: CGFloat = 1.0
    static let scaleTo: CGFloat = 1.08
    static let offsetX: CGFloat = 12
    static let offsetY: CGFloat = 8
    static let duration: CFTimeInterval = 18
    static let animationKey = "vortxKenBurns"

    /// A scale about the centre (anchorPoint .5,.5) plus an UN-scaled translate, matching SwiftUI's
    /// `.scaleEffect(anchor: .center)` then `.offset(...)` (the offset is applied after, not multiplied by,
    /// the scale, so it is written straight into m41/m42). Direction: a default UIView backing layer is
    /// y-DOWN (top-left) like SwiftUI, but a default (non-flipped) AppKit backing layer is y-UP
    /// (bottom-left), so macOS negates the vertical component to keep the pan drifting the same way as the
    /// old SwiftUI motion. Horizontal is x-right on both, and there is no geometry flip anywhere, so the
    /// CGImage contents stay upright on both platforms.
    static func transform(scale s: CGFloat, offsetX x: CGFloat, offsetY y: CGFloat) -> CATransform3D {
        var t = CATransform3DMakeScale(s, s, 1)
        t.m41 = x
        #if canImport(UIKit)
        t.m42 = y
        #else
        t.m42 = -y
        #endif
        return t
    }

    /// The neutral end of the pan and the Reduce-Motion resting pose, matching the old `active == false`
    /// state (scale 1.0, offset (-12, -8)).
    static var restingTransform: CATransform3D {
        transform(scale: scaleFrom, offsetX: -offsetX, offsetY: -offsetY)
    }
    /// The far end of the pan, matching the old `active == true` state (scale 1.08, offset (12, 8)).
    static var activeTransform: CATransform3D {
        transform(scale: scaleTo, offsetX: offsetX, offsetY: offsetY)
    }

    static func makeAnimation(epoch: CFTimeInterval = 0) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: restingTransform)
        anim.toValue = NSValue(caTransform3D: activeTransform)
        anim.duration = duration
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = false
        anim.fillMode = .both
        anim.beginTime = epoch
        return anim
    }

    /// Install the resting transform + (unless Reduce Motion) the pan ONCE, from make…View, so the animation
    /// is submitted a single time per host and never re-created per SwiftUI frame.
    static func configure(_ layer: CALayer, reduceMotion: Bool, epoch: CFTimeInterval = 0) {
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.transform = restingTransform
        if !reduceMotion { layer.add(makeAnimation(epoch: epoch), forKey: animationKey) }
    }

    /// Reconcile only a Reduce-Motion toggle (rare): add or remove the pan without touching contents, so a
    /// routine SwiftUI update never restarts the animation.
    static func reconcile(_ layer: CALayer, reduceMotion: Bool, epoch: CFTimeInterval = 0) {
        let running = layer.animation(forKey: animationKey) != nil
        if reduceMotion, running {
            layer.removeAnimation(forKey: animationKey)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.transform = restingTransform
            CATransaction.commit()
        } else if !reduceMotion, !running {
            layer.transform = restingTransform
            layer.add(makeAnimation(epoch: epoch), forKey: animationKey)
        }
    }
}

// MARK: - Testable Ken Burns artwork loader

/// Owns the mutable representable lifecycle on the main actor while the artwork fetch/decode runs detached
/// from that actor. It prefers the 16:9 backdrop and falls back to the poster (the same order the old
/// poster-behind-backdrop stack showed). A host torn down mid-load (the per-title rotation) cancels cleanly.
@MainActor
final class KenBurnsLoader {
    private var task: Task<Void, Never>?
    private var requestID = ""
    private weak var targetLayer: CALayer?
    private var onArtwork: ((CGImage) -> Void)?

    func load(backdrop: String?, poster: String?, maxPixel: Int, into layer: CALayer,
              onArtwork: ((CGImage) -> Void)? = nil) {
        self.onArtwork = onArtwork
        let backdropURL = HeroArtworkQualityPolicy.preferredURL(backdrop, maxPixel: maxPixel)
        let requestID = "\(backdropURL ?? poster ?? "")#\(maxPixel)"
        guard self.requestID != requestID else { return }
        self.requestID = requestID
        targetLayer = layer
        task?.cancel()
        // A MainActor coordinator must not inherit its actor for the ImageIO work. The detached task only
        // returns the decoded CGImage; all mutable request/layer state is checked and painted on MainActor.
        task = Task.detached { [weak self] in
            let cg = await Self.bestArt(backdrop: backdropURL, poster: poster, maxPixel: maxPixel)
            guard let cg, !Task.isCancelled else { return }
            let width = cg.width, height = cg.height
            let painted = await self?.paint(cg, requestID: requestID) ?? false
            // Note that the art actually reached the layer, so a low-CPU reading is a real hero and not a
            // blank band. Logged OFF the main thread, after the contents hop returns: logging on the render
            // path would re-add the very main-thread cost #178 removes. Dimensions only, no URLs or PII.
            if painted { Self.recordProof(width: width, height: height) }
        }
    }

    func cancel() { task?.cancel(); task = nil; onArtwork = nil }
    deinit { task?.cancel() }

    /// The only layer mutation point. CALayer never crosses the detached task boundary; this MainActor method
    /// rechecks cancellation and request identity immediately before painting the current title.
    private func paint(_ image: CGImage, requestID: String) -> Bool {
        // The representable coordinator is reused across SwiftUI updates. Recheck both cancellation and the
        // request identity on the main actor so an older title cannot land after a rotation.
        guard !Task.isCancelled, self.requestID == requestID, let layer = targetLayer else { return false }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.contents = image
        CATransaction.commit()
        onArtwork?(image)
        return true
    }

    /// Note one hero paint: the backdrop art reached the layer at these pixel dimensions. Off-main, log only.
    nonisolated private static func recordProof(width: Int, height: Int) {
        NSLog("[kenburns] contents set %dx%d", width, height)
    }

    nonisolated private static func bestArt(backdrop: String?, poster: String?, maxPixel: Int) async -> CGImage? {
        if let img = await PosterImageLoader.load(backdrop, maxPixel: CGFloat(maxPixel)),
           let cg = img.kenBurnsCGImage { return cg }
        if let img = await PosterImageLoader.load(
            poster,
            maxPixel: CGFloat(HeroArtworkQualityPolicy.mobileLongEdge)
        ),
           let cg = img.kenBurnsCGImage { return cg }
        return nil
    }
}

private extension VXPosterImage {
    /// The decoded `CGImage`, however the platform image type exposes it.
    var kenBurnsCGImage: CGImage? {
        #if canImport(UIKit)
        return cgImage
        #elseif canImport(AppKit)
        return cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }
}

// The layer-hosting view: a plain layer-backed view whose single sublayer carries the panning art. The
// sublayer is sized via bounds+position (NOT `.frame`, which is undefined while a non-identity transform is
// applied), and the host clips it to the band (the old outer `.clipped()`). `#if` splits ONLY the view-host
// type; the CALayer + animation code above is shared.
#if canImport(UIKit)
final class KenBurnsBackingView: UIView {
    let fallbackLayer = CALayer()
    let artLayer = CALayer()
    let animationEpoch = CACurrentMediaTime()
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false          // decorative art; the CTA/overlay sit in a sibling layer
        backgroundColor = .clear                   // let the static tint/poster show through until art loads
        clipsToBounds = true                       // clip the scaled/panned sublayer to the band (old .clipped())
        artLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.addSublayer(fallbackLayer)
        layer.addSublayer(artLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        artLayer.contentsScale = layer.contentsScale   // crisp on Retina (sublayers don't inherit scale)
        let height = bounds.height
        artLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        artLayer.position = CGPoint(x: bounds.midX, y: height / 2)
        fallbackLayer.contentsScale = artLayer.contentsScale
        fallbackLayer.bounds = artLayer.bounds
        fallbackLayer.position = artLayer.position
        fallbackLayer.contentsGravity = .resizeAspectFill
        CATransaction.commit()
    }
}

private struct KenBurnsLayerHost: UIViewRepresentable {
    let backdrop: String?
    let poster: String?
    let reduceMotion: Bool
    var usesAcceptedImageFallback = false

    func makeCoordinator() -> KenBurnsLoader { KenBurnsLoader() }

    func makeUIView(context: Context) -> KenBurnsBackingView {
        let view = KenBurnsBackingView(frame: .zero)
        KenBurnsPan.configure(view.artLayer, reduceMotion: reduceMotion, epoch: view.animationEpoch)
        load(on: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: KenBurnsBackingView, context: Context) {
        KenBurnsPan.reconcile(view.artLayer, reduceMotion: reduceMotion, epoch: view.animationEpoch)
        load(on: view, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ view: KenBurnsBackingView, coordinator: KenBurnsLoader) {
        coordinator.cancel()
    }

    private func load(on view: KenBurnsBackingView, coordinator: KenBurnsLoader) {
        coordinator.load(backdrop: backdrop, poster: poster, maxPixel: heroMaxPixel(for: view), into: view.artLayer,
                         onArtwork: { [weak view] image in
            guard let view else { return }
            if usesAcceptedImageFallback { view.fallbackLayer.contents = image }
        })
    }

    private func heroMaxPixel(for view: UIView) -> Int {
        let bounds = view.window?.screen.nativeBounds ?? UIScreen.main.nativeBounds
        return HeroArtworkQualityPolicy.maxPixel(
            for: .mobile,
            displayLongEdge: Int(max(bounds.width, bounds.height))
        )
    }
}
#elseif canImport(AppKit)
final class KenBurnsBackingView: NSView {
    let fallbackLayer = CALayer()
    let artLayer = CALayer()
    let animationEpoch = CACurrentMediaTime()
    var screenChanged: (() -> Void)?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true               // clip the scaled/panned sublayer to the band (old .clipped())
        artLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer?.addSublayer(fallbackLayer)
        layer?.addSublayer(artLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        screenChanged?()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        screenChanged?()
    }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let host = layer { artLayer.contentsScale = host.contentsScale }   // crisp on Retina
        let height = bounds.height
        artLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        artLayer.position = CGPoint(x: bounds.midX, y: bounds.height - height / 2)
        fallbackLayer.contentsScale = artLayer.contentsScale
        fallbackLayer.bounds = artLayer.bounds
        fallbackLayer.position = artLayer.position
        fallbackLayer.contentsGravity = .resizeAspectFill
        CATransaction.commit()
    }
}

private struct KenBurnsLayerHost: NSViewRepresentable {
    let backdrop: String?
    let poster: String?
    let reduceMotion: Bool
    var usesAcceptedImageFallback = false

    func makeCoordinator() -> KenBurnsLoader { KenBurnsLoader() }

    func makeNSView(context: Context) -> KenBurnsBackingView {
        let view = KenBurnsBackingView(frame: .zero)
        KenBurnsPan.configure(view.artLayer, reduceMotion: reduceMotion, epoch: view.animationEpoch)
        load(on: view, coordinator: context.coordinator)
        installScreenChangeHandler(on: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: KenBurnsBackingView, context: Context) {
        KenBurnsPan.reconcile(view.artLayer, reduceMotion: reduceMotion, epoch: view.animationEpoch)
        load(on: view, coordinator: context.coordinator)
        installScreenChangeHandler(on: view, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ view: KenBurnsBackingView, coordinator: KenBurnsLoader) {
        coordinator.cancel()
    }

    private func load(on view: KenBurnsBackingView, coordinator: KenBurnsLoader) {
        coordinator.load(backdrop: backdrop, poster: poster, maxPixel: heroMaxPixel(for: view), into: view.artLayer,
                         onArtwork: { [weak view] image in
            guard let view else { return }
            if usesAcceptedImageFallback { view.fallbackLayer.contents = image }
        })
    }

    private func heroMaxPixel(for view: NSView) -> Int {
        guard let screen = view.window?.screen ?? NSScreen.main else {
            return HeroArtworkQualityPolicy.fullHDLongEdge
        }
        let longEdge = max(screen.frame.width, screen.frame.height) * screen.backingScaleFactor
        return HeroArtworkQualityPolicy.maxPixel(for: .macOS, displayLongEdge: Int(longEdge))
    }

    /// SwiftUI reuses the representable's coordinator while replacing its value. Refresh this closure on every
    /// update so a later screen move reloads the current hero rather than the artwork captured at first mount.
    private func installScreenChangeHandler(on view: KenBurnsBackingView, coordinator: KenBurnsLoader) {
        view.screenChanged = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            load(on: view, coordinator: coordinator)
        }
    }
}
#endif

/// Identifiable launch box for the hero Trailer chip's in-app IFrame cover (`platformFullScreenPlayerCover(item:)`).
private struct TrailerEmbedLaunch: Identifiable {
    let id = UUID()
    let youTubeID: String
    let title: String
}

/// Identifiable launch box for the hero Trailer chip's NATIVE libmpv player cover (#103, the /clip mp4 path).
private struct TrailerNativeLaunch: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    /// yt-direct adaptive pair: the separate audio stream mpv mounts alongside a video-only `url`.
    var audioSidecarURL: URL? = nil
}

#if os(macOS)
/// Two-finger trackpad swipes page the home hero. The scroll-wheel monitor exists only while the pointer is
/// over the band (installed on hover, removed on exit / disappear), and it never consumes the event, so
/// vertical scrolling of the page is untouched. A mouse wheel carries no gesture phase and is ignored.
@MainActor final class HeroTrackpadSwipe {
    private var monitor: Any?
    private var onSwipe: ((Int) -> Void)?
    private var travel: CGFloat = 0
    private var fired = false
    private static let threshold: CGFloat = 60

    func setActive(_ active: Bool, onSwipe: ((Int) -> Void)?) {
        self.onSwipe = onSwipe
        if active, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) }
                return event
            }
        } else if !active, let installed = monitor {
            NSEvent.removeMonitor(installed)
            monitor = nil
            travel = 0
            fired = false
        }
    }

    private func handle(_ event: NSEvent) {
        if event.phase == .began { travel = 0; fired = false }
        // Decide on the finger movement only: momentum after lift-off and phaseless mouse wheels never page.
        guard !event.phase.isEmpty, event.momentumPhase.isEmpty else { return }
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            // Normalise to the finger's direction whatever the natural-scrolling setting is.
            travel += event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        }
        if !fired, abs(travel) > Self.threshold {
            fired = true
            // Fingers moving left bring in the next title, like turning a page.
            onSwipe?(travel < 0 ? 1 : -1)
        }
        if event.phase == .ended || event.phase == .cancelled { travel = 0; fired = false }
    }
}
#endif
