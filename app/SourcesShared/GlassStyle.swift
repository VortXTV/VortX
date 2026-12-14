import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Player-wide presentation tokens. Keep the large video scrim separate from the small control
/// faces: thinning the backplate must not also thin the glyph's immediate contrast protection.
enum VortXPlayerChromePolicy {
    enum Platform: Equatable { case touch, desktop, television }

    static func requiresContrast(reduceTransparency: Bool, highContrast: Bool,
                                 glassEnabled: Bool) -> Bool {
        reduceTransparency || highContrast || !glassEnabled
    }

    static func topScrimAlpha(for platform: Platform) -> Double {
        switch platform {
        case .touch: return 0.55
        case .desktop: return 0.45
        case .television: return 0
        }
    }

    static func bottomScrimAlpha(for platform: Platform, requiresContrast: Bool) -> Double {
        switch platform {
        case .touch: return requiresContrast ? 0.75 : 0.38
        case .desktop: return requiresContrast ? 0.38 : 0.24
        case .television: return requiresContrast ? 0.90 : 0
        }
    }

    static func backplateFillAlpha(requiresContrast: Bool) -> Double {
        requiresContrast ? 0.28 : 0.16
    }

    static func backplateMaterialOpacity(requiresContrast: Bool) -> Double {
        requiresContrast ? 1 : 0.42
    }

    /// Only the existing Crimson profile changes its player treatment. A lower neutral veil lets its
    /// deeper tint read as red; the combined paint is slightly thinner than the previous face.
    static func controlTintAlpha(active: Bool, crimson: Bool) -> Double {
        crimson ? (active ? 0.68 : 0.52) : (active ? 0.62 : 0.46)
    }

    static func controlVeilAlpha(crimson: Bool) -> Double { crimson ? 0.48 : 0.58 }
}

/// The actual large video backplate, shared by touch, desktop and TV control routes. This adds no
/// material/blur work: only the existing black gradient changes, with its old fallback alphas retained.
struct VortXPlayerBackdrop: View {
    let platform: VortXPlayerChromePolicy.Platform
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(VisualEffects.glassKey) private var glassChoice = VisualEffects.auto

    private var requiresContrast: Bool {
        VortXPlayerChromePolicy.requiresContrast(
            reduceTransparency: reduceTransparency, highContrast: contrast == .increased,
            glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: platform != .television && VisualEffects.reducedForAuto))
    }

    private var colors: [Color] {
        let bottom = Color.black.opacity(VortXPlayerChromePolicy.bottomScrimAlpha(
            for: platform, requiresContrast: requiresContrast))
        if platform == .television { return [.clear, bottom] }
        return [.black.opacity(VortXPlayerChromePolicy.topScrimAlpha(for: platform)), .clear, bottom]
    }

    var body: some View {
        // Auto Reduced avoids material work. It does not require a dark video overlay.
        if platform != .television || requiresContrast {
            LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Desktop's additional rounded bottom container. Geometry, edge light and shadow remain owned by
/// the existing layout; accessibility and Effects-off keep a fully opaque face.
private struct VortXPlayerBottomBackplateModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(VisualEffects.glassKey) private var glassChoice = VisualEffects.auto

    func body(content: Content) -> some View {
        let requiresContrast = VortXPlayerChromePolicy.requiresContrast(
            reduceTransparency: reduceTransparency, highContrast: contrast == .increased,
            glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: VisualEffects.reducedForAuto))
        content.modifier(VortXGlassModifier(
            shape: RoundedRectangle(cornerRadius: 22, style: .continuous),
            fillAlpha: VortXPlayerChromePolicy.backplateFillAlpha(requiresContrast: requiresContrast),
            highlightTop: 0.14, shadow: .bar,
            forceOpaque: requiresContrast,
            materialOpacity: VortXPlayerChromePolicy.backplateMaterialOpacity(requiresContrast: requiresContrast),
            role: .panel,
            tone: .scrim))
    }
}

extension View {
    func vortxPlayerBottomBackplate() -> some View { modifier(VortXPlayerBottomBackplateModifier()) }
    func vortxPlayerTimeLabelProtection() -> some View { modifier(VortXPlayerTimeLabelProtectionModifier()) }
}

/// Keep normal video clear between the digits. Only the contrast fallback has a backplate.
private struct VortXPlayerTimeLabelProtectionModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(VisualEffects.glassKey) private var glassChoice = VisualEffects.auto

    func body(content: Content) -> some View {
        let requiresContrast = VortXPlayerChromePolicy.requiresContrast(
            reduceTransparency: reduceTransparency, highContrast: contrast == .increased,
            glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: false))
        if requiresContrast {
            content.background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.black)
                    .padding(.horizontal, -6).padding(.vertical, -2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            content
                .shadow(color: .black.opacity(0.95), radius: 1)
                .shadow(color: .black.opacity(0.80), radius: 2, y: 1)
        }
    }
}

/// VortX "liquid glass": the warm-dark translucent material that is now VortX's ELEVATION LANGUAGE
/// across the app's chrome. It began as the floating nav bar / pill material from the approved redesign
/// mockups; it now also backs chips, rows, primary actions, panels, fields, toasts, on-poster badges,
/// settings cards, edge strips, and the native top / bottom bars, so every raised surface reads as one
/// system rather than a run of unrelated fills.
///
/// Every surface renders at one of four tiers chosen by ONE gate (`VortXGlassGate`, observed through
/// `GlassDeviceTier` in Theme.swift): Liquid applies Apple's system glass to the content on OS 26 capable
/// hardware and adds nothing of ours on top; Frost is the custom material (a translucent warm-dark fill
/// over a blur, a 1px top-highlight border, a soft drop shadow) below OS 26 and on hardware that should
/// not run the system glass; Tint is that fill without any blur for constrained devices with Glass On;
/// Solid is an opaque face and a 1px rim with no blur, group or shadow, for Effects Off, Reduce
/// Transparency and Increase Contrast (an opaque accent face for the prominent variant).
///
/// Still deliberately NOT for scrolling content, poster art, backdrops, cast headshots, provider logo
/// plates, episode thumbnails, or opaque status / meaning surfaces (LIVE / CACHED / health dots, QR and
/// one-time-secret plates, diagnostic monospace logs): those keep their solid fills so their legibility
/// and meaning contracts hold. Every preset below reads the ONE tier gate and declares its role, which
/// caps its tier, so the upgrade and the fallbacks are identical everywhere. These presets are
/// the shared foundation: the shared button / row styles in Theme.swift and ChipButtonStyle.swift build
/// on them, so the app's chip / row / disc / primary-action call sites all flip from here.
///
/// See docs/DESIGN-SYSTEM.md ("Radius / elevation / motion") and the redesign mockups for the visual target.
enum VortXGlass {

    // MARK: Tokens (single source of truth, shared by the SwiftUI material and the tvOS UIKit tab bar)

    /// What a glass surface is compositing AGAINST, which decides which way its fill has to move it.
    ///
    /// This distinction is the whole point. A translucent fill does not have an appearance of its own, it has
    /// a DIRECTION: it drags whatever is behind it toward its own tone. So one tone cannot serve two opposite
    /// jobs, and the app has exactly two:
    ///
    /// * `.lift`: the surface sits on VortX's OWN dark chrome (chips, cards, rows, bars, fields, toasts).
    ///   Nothing is behind it but a flat dark fill, so the glass has no light to bend and no bright backdrop
    ///   to hold back. Its only job is to read as a RAISED plane, which means it must end up BRIGHTER than
    ///   the chrome. That takes a mid-tone veil.
    /// * `.scrim`: the surface floats over BRIGHT, arbitrary media (poster art, moving video). Here the
    ///   glass must hold that media back so a white glyph or label stays legible, which means it must end up
    ///   DARKER than the backdrop. That takes a dark wash.
    ///
    /// The old code had ONE near-black fill and used it for both. That value is CORRECT for `.scrim` and is
    /// preserved unchanged below, so no player / on-art chrome moves. Applied to `.lift` it was a category
    /// error rather than a bad number: composited at 50% over `canvas` it landed the surface 0.9/255 from the
    /// background (1.008:1), while the 1px highlight landed 33/255 away, so the EDGE was ~37x more visible
    /// than the SURFACE. That is precisely "a bright border with nothing inside": the fill was not weak, it
    /// was pointed the wrong way. Measured on a real Apple TV screen, the glass keyword fields
    /// rendered 18/255 on a 33/255 card, i.e. a DENT, not a raised plane.
    enum Tone {
        /// Over VortX's own dark chrome: must read as a raised plane, so it LIFTS. Accent-hued.
        case lift
        /// Over bright media (poster art / video): must protect legibility, so it DARKENS. Fixed warm.
        case scrim
    }

    /// The fixed warm near-black SCRIM (mockups: `rgba(20,17,16,~.5)`). Fixed sRGB, NOT the user-themeable
    /// `canvas`: a scrim sits over arbitrary poster art and video, never over the chrome, so it must stay a
    /// stable VortX identity that does not swing with the accent or the OLED switch. This is the ORIGINAL
    /// glass constant, kept byte-identical, now scoped to the one role it was always right for.
    static let scrimRGB = (r: 0.078, g: 0.067, b: 0.063)   // ≈ #141110

    /// The glass fill at a given alpha, for the given backdrop role. `.lift` (the default, and every surface
    /// that sits on the app's own chrome) resolves to the themeable `glassVeil` so the surface rises one step
    /// up the SAME ladder as `surface1` / `surface2` / `surface3` and stays hue-coherent across all 9 accents
    /// and both chrome modes. `.scrim` resolves to the fixed warm near-black above.
    @MainActor static func fill(_ alpha: Double, tone: Tone = .lift) -> Color {
        switch tone {
        case .lift:
            return Theme.Palette.glassVeil.opacity(alpha)
        case .scrim:
            return Color(.sRGB, red: scrimRGB.r, green: scrimRGB.g, blue: scrimRGB.b, opacity: alpha)
        }
    }

    /// Default fill alphas per surface, matching the mockups (bar ~.55, pill/field ~.5).
    static let barFillAlpha = 0.55
    static let pillFillAlpha = 0.50
    /// Inline scroll-column cards / rows: the same warm fill a touch lighter than a floating pill, since
    /// these sit ON the canvas rather than floating high over content.
    static let cardFillAlpha = 0.50
    /// Ambient accent wash for profile-themed settings and Library surfaces. Below the selected-chip tint so
    /// these surfaces never read as solid accent controls or focus glows.
    static let cinemaTintAlpha = 0.10
    /// The focused / selected state of a glass row: a small alpha lift over `cardFillAlpha` so the row
    /// brightens under focus the way the old opaque surface1 -> surface2 step did, with the ember ring
    /// carrying the rest of the focus signal on top.
    static let rowFocusFillAlpha = 0.64
    /// Large modal / side-panel glass: HIGH alpha so text stays legible even when the panel floats over
    /// bright, moving video (a hero backdrop or the player), where a thin fill would wash out.
    static let panelFillAlpha = 0.74
    /// On-poster badges (quality tag, add-on chip laid over artwork): higher alpha than a pill so the
    /// badge holds its own against saturated poster art underneath.
    static let badgeFillAlpha = 0.72
    /// Text-entry field glass: tuned higher than a pill so typed text keeps contrast over the blur.
    static let fieldFillAlpha = 0.62
    /// Player transport / top-bar discs (play-pause, seek, top-row icon buttons) that float over BRIGHT,
    /// moving video: heavier than a bar or pill so the white glyph reads crisp against a hot backdrop. A
    /// touch above `fieldFillAlpha` since a disc sits over live video, not just a blur. Discs use the
    /// `vortxGlassDisc` path (`hugsTightly`), so the blur is ALWAYS a shape-clipped material, NEVER Apple's
    /// `glassEffect`: on a tight ~44pt circle glassEffect's un-clipped ambient bloom draws a dark rounded
    /// halo larger than the disc, so a clipped material keeps the disc a tight puck.
    static let discFillAlpha = 0.66
    /// The accent tint alpha for the PROMINENT (primary-action) glass overlay fill. Raised from the earlier
    /// 0.66 (which read washed out over neutral glass) to a vibrant ember that still leaves a faint frost
    /// rim, staying shy of a flat opaque slab. It is the Frost and Tint fill; the Liquid tier tints the
    /// system glass itself with the accent and stacks no fill. The onAccent label still clears AA over the
    /// fill. The Solid tier uses a full 1.0 opaque accent, so the accessibility path stays a solid,
    /// maximally legible ember CTA.
    static let prominentTintAlpha = 0.90
    /// The selected-chip ember tint alpha. Set a touch above the old direct `accent.opacity(0.18)` chip
    /// fill because the tint now sits OVER the 50% warm glass fill (which slightly mutes it), so the
    /// selected-unfocused chip reads at least as strongly as before.
    static let chipSelectedAlpha = 0.20
    /// The active / selected overlay alpha (mockups: `rgba(245,158,11,.16)`).
    static let activeTintAlpha = 0.16

    /// What a glass surface carries, which sets how dark its scrim has to be over the brightest backdrop.
    enum Ink: CaseIterable, Sendable {
        /// Icons and glyphs only (white).
        case glyph
        /// Primary ink (`textPrimary`, #F6F1E9): labels and titles.
        case primary
        /// Secondary ink (`textSecondary`, #BCB1A1 on Apple): captions, inactive tab labels, panel body text.
        case secondary
    }

    /// Tint alphas for the system glass (OS 26 Liquid tier). The system glass blurs and lightens what is
    /// behind it, so the scrim tint has to carry the whole legibility job (r2 C10): these are the smallest
    /// scrim alphas that keep each ink at 4.5:1 over a pure white backdrop. The shared secondary tint in
    /// docs/design/glass-tokens.json (0.70) assumes the brighter #D4CFC1; Apple still draws #BCB1A1, which
    /// needs 0.782, so Apple's value sits under platform.apple until it adopts the brighter ink. The parity
    /// test keeps these in step with the file and recomputes every floor.
    static let liquidTintGlyph = 0.58
    static let liquidTintPrimary = 0.61
    static let liquidTintSecondary = 0.782

    static func liquidTintFloor(_ ink: Ink) -> Double {
        switch ink {
        case .glyph: return liquidTintGlyph
        case .primary: return liquidTintPrimary
        case .secondary: return liquidTintSecondary
        }
    }

    /// The scrim alpha for the system glass. Only roles that can float over poster art or video reach
    /// Liquid, so the tint is always the scrim, never a lift, and never below the floor for the ink the
    /// surface carries whatever alpha the role declares.
    static func liquidTintAlpha(_ fillAlpha: Double, ink: Ink) -> Double {
        max(fillAlpha, liquidTintFloor(ink))
    }

    /// The profile control on Liquid: neutral scrim at the secondary-ink floor (the compact tab bar's
    /// inactive labels are secondary ink), with the accent only as the selection wash inside the glass. An
    /// active control carries primary ink, which clears 4.5:1 over that wash under every accent.
    static let controlLiquidTintAlpha = liquidTintSecondary
    static let controlSelectedWashAlpha = chipSelectedAlpha

    /// Tint (T1) alphas (r2 4.3). Constrained devices draw the fill with no blur beneath it, so the scrim
    /// alone carries legibility over the brightest frame. The shared text value in glass-tokens.json (0.74)
    /// assumes #D4CFC1; Apple's #BCB1A1 needs 0.83 for the same ~5.2:1 margin, so Apple's value sits under
    /// platform.apple until it adopts the brighter ink.
    static let tintAlphaGlyph = 0.62
    static let tintAlphaLabel = 0.66
    static let tintAlphaText = 0.83
    static let tintAlphaBar = 0.76

    static func tintAlphaFloor(_ ink: Ink) -> Double {
        switch ink {
        case .glyph: return tintAlphaGlyph
        case .primary: return tintAlphaLabel
        case .secondary: return tintAlphaText
        }
    }

    /// The fill a surface draws on the Tint tier. A role that can float over media takes the scrim, never
    /// below the T1 alpha for its ink (and the bar alpha for a bar), whatever tone and alpha the caller
    /// declared. A surface on VortX's own canvas (fields, content) keeps its declared tone and alpha.
    static func tintFill(_ fillAlpha: Double, tone: Tone, role: VortXGlassRole?, ink: Ink? = nil)
        -> (alpha: Double, tone: Tone) {
        guard VortXGlassGate.overMedia(role) else { return (fillAlpha, tone) }
        let floor = tintAlphaFloor(ink ?? VortXGlassGate.defaultInk(role))
        return (max(fillAlpha, floor, VortXGlassGate.isBar(role) ? tintAlphaBar : 0), .scrim)
    }

    /// The profile control on Tint: the same neutral scrim rule as Liquid, at the T1 text alpha, with the
    /// accent only as the selection wash.
    static let controlTintAlpha = tintAlphaText

    /// Rim tokens (shared with docs/design/glass-tokens.json).
    static let rimDefaultTop = 0.14
    static let rimTopScale = 1.9
    static let rimTopMax = 0.42
    static let rimMidFactor = 0.30
    static let rimBottomFactor = 0.42
    static let rimBottomRGB = (r: 0.949, g: 0.925, b: 0.886)
    static let rimWidth: CGFloat = 1
    /// The Solid tier rim under Increase Contrast: a flat warm-grey edge (#BCB1A1) instead of the lit
    /// gradient, so the surface outline holds at a fixed, readable contrast.
    static let rimContrast = Color(.sRGB, red: 0.737, green: 0.694, blue: 0.631, opacity: 1)
    static let rimContrastAlpha = 0.70
    static let sheenTopAlpha = 0.09

    /// The 1px edge treatment: a bright top highlight (`inset 0 1px 0 rgba(255,255,255,~.12)`) fading into
    /// a faint warm hairline border (`1px solid rgba(242,236,226,~.14)`) toward the bottom. One gradient
    /// stroke reads as both, so a single `strokeBorder` gives the mockups' lit top edge.
    static func highlight(_ top: Double = rimDefaultTop) -> LinearGradient {
        // Liquid Glass rim (2026-10-15 redesign): a brightly lit top edge that fades through the sides
        // into the warm hairline, so every surface reads as lit glass rather than a dark plate.
        let lit = min(rimTopMax, top * rimTopScale)
        return LinearGradient(
            colors: [
                Color.white.opacity(lit),
                Color.white.opacity(lit * rimMidFactor),
                Color(.sRGB, red: rimBottomRGB.r, green: rimBottomRGB.g, blue: rimBottomRGB.b,
                      opacity: top * rimBottomFactor)
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    /// The specular sheen across the top of a glass surface.
    static var sheen: LinearGradient {
        LinearGradient(colors: [Color.white.opacity(sheenTopAlpha), Color.white.opacity(0)],
                       startPoint: .top, endPoint: .center)
    }

    /// The ember active / selected fill for a nav item (mockups: `rgba(245,158,11,.16)`). The accent
    /// shorthand for `activeTint`; uses the themeable accent so a chosen accent flows through, exactly
    /// like the rest of the selection language.
    @MainActor static var activeFill: Color { activeTint(Theme.Palette.accent) }

    /// The active / selected overlay fill at a caller-chosen tint. Defaults to the accent (the `activeFill`
    /// shorthand); a warn / amber or destructive tint can be passed so one active-state path serves every
    /// meaning without hardcoding the accent.
    static func activeTint(_ tint: Color) -> Color { tint.opacity(activeTintAlpha) }
    @MainActor static func activeTint() -> Color { activeTint(Theme.Palette.accent) }

    // MARK: Shadow presets (soft drop shadow under a raised element)

    struct Shadow {
        var color: Color
        var radius: CGFloat
        var y: CGFloat
        /// Horizontal offset, so an edge-docked panel / strip can throw its shadow inward, away from the
        /// screen edge it hugs. Defaults to 0 so every existing preset is unchanged.
        var x: CGFloat = 0
        static let bar = Shadow(color: .black.opacity(0.50), radius: 22, y: 14)   // floating tab bar / nav pill
        static let pill = Shadow(color: .black.opacity(0.45), radius: 16, y: 8)   // smaller floating pill / field
        // Tight, close shadow: a 12pt blur on a ~44pt disc smears a dark halo/ring around the button, so
        // this stays small and close so round transport / top-bar discs read grounded, not haloed.
        static let disc = Shadow(color: .black.opacity(0.26), radius: 6, y: 3)   // round icon button
        /// Inline scroll-column card / row: a lighter shadow than a floating pill, since these sit on the
        /// canvas rather than hovering high above it.
        static let card = Shadow(color: .black.opacity(0.28), radius: 10, y: 5)
        /// Large modal / side panel floating over content: a deep, wide shadow that grounds the panel.
        static let panel = Shadow(color: .black.opacity(0.55), radius: 30, y: 18)
        /// Compact non-interactive notice (toast): a soft mid shadow so the notice floats but does not
        /// shout.
        static let toast = Shadow(color: .black.opacity(0.40), radius: 18, y: 10)
        /// Full-width edge-flush strip (banner / edge bar): minimal, so the strip reads as flush chrome
        /// rather than a floating card. Direction is set by `vortxGlassStrip(edge:)`.
        static let strip = Shadow(color: .black.opacity(0.30), radius: 12, y: 4)
        /// Near-zero shadow for surfaces that must NOT float or that already get their lift elsewhere:
        /// chips, focus rows (RowFocusStyle owns the lift), and list rows clipped by row insets.
        static let flat = Shadow(color: .clear, radius: 0, y: 0)

        /// A `panel` shadow thrown inward from the edge a docked panel hugs, so an edge-docked player /
        /// side panel casts toward the content, not off the screen.
        static func panelDocked(_ edge: Edge) -> Shadow {
            switch edge {
            case .leading:  return Shadow(color: .black.opacity(0.55), radius: 30, y: 0, x: 16)
            case .trailing: return Shadow(color: .black.opacity(0.55), radius: 30, y: 0, x: -16)
            case .top:      return Shadow(color: .black.opacity(0.55), radius: 30, y: 16, x: 0)
            case .bottom:   return Shadow(color: .black.opacity(0.55), radius: 30, y: -16, x: 0)
            }
        }
    }

    // MARK: The system glass (Liquid tier only)

    /// The Liquid tier: Apple's system glass applied to the CONTENT itself, so the system owns the blur,
    /// the lensing, the rim and the shadow, and the content keeps its own vibrancy. VortX adds nothing on
    /// top: no fill, sheen, stroke, compositing group or shadow, which would double what the glass draws.
    /// The appearance is forced dark on every host so the glass never turns light under a light system
    /// appearance. macOS and tvOS keep the non-interactive variant: pointer tracking ran a per-frame
    /// main-thread interaction update per control on macOS, and tvOS is driven by the remote.
    @MainActor @ViewBuilder
    static func liquidGlass<Content: View, S: Shape>(_ content: Content, in shape: S, glassTint: Color,
                                                     interactive: Bool = false) -> some View {
        if #available(iOS 26.0, tvOS 26.0, macOS 26.0, *) {
            #if os(macOS)
            content.glassEffect(.regular.tint(glassTint), in: shape)
                .environment(\.colorScheme, .dark)
            #else
            if interactive {
                #if os(tvOS)
                content.glassEffect(.regular.tint(glassTint), in: shape)
                    .environment(\.colorScheme, .dark)
                #else
                content.glassEffect(.regular.tint(glassTint).interactive(), in: shape)
                    .environment(\.colorScheme, .dark)
                #endif
            } else {
                content.glassEffect(.regular.tint(glassTint), in: shape)
                    .environment(\.colorScheme, .dark)
            }
            #endif
        } else {
            // Unreachable: the gate only selects the Liquid tier on OS 26.
            content
        }
    }

    /// The opaque face of the Solid tier: tvOS keeps a surface's own opaque fill where it has one, every
    /// other surface uses `surface1`. No blur, material or system glass is created.
    @MainActor static func solidFace(_ opaqueTVFill: Color?) -> Color {
        #if os(tvOS)
        return opaqueTVFill ?? Theme.Palette.surface1
        #else
        return Theme.Palette.surface1
        #endif
    }

    #if canImport(UIKit)
    /// The glass fill as a `UIColor`, so the tvOS native `UITabBarAppearance` (which cannot host a SwiftUI
    /// material) can tint its system-blurred background with the SAME warm fill the SwiftUI material uses.
    @MainActor static func fillUIColor(_ alpha: Double) -> UIColor { UIColor(fill(alpha)) }
    #endif

    #if os(tvOS)
    // MARK: The tvOS floating tab bar's glass

    /// The tvOS tab bar's VortX glass background, as a resizable `UIImage` for `UITabBarAppearance`.
    ///
    /// This is the answer to the old "the tvOS tab bar cannot host a SwiftUI material" note: true, it
    /// cannot, but `UIBarAppearance` composites `backgroundEffect` (the system blur) -> `backgroundImage`,
    /// so DRAWING the VortX treatment and handing it over as the background image puts the real design
    /// language on the native bar. The blur underneath is kept, so content scrolling behind the bar is
    /// still sampled; this image supplies the two parts the system blur has no concept of: the VortX glass
    /// veil and its 1px lit top edge (`highlight()`'s white-at-.14 top stop, the same value the SwiftUI
    /// `strokeBorder` uses). The image is a 1pt-wide column stretched across the bar, so the fill stays flat
    /// and only the top cap is preserved, which keeps the highlight exactly 1pt at the top edge no matter
    /// how wide or tall the bar is laid out.
    ///
    /// The bar is `.lift`, not `.scrim`, and that is the whole reason it was invisible. It floats over the
    /// app's OWN dark chrome, so its job is to read as a RAISED plane, not to hold media back. It used to be
    /// painted with the fixed near-black scrim (via `backgroundColor = fillUIColor(barFillAlpha)`), which
    /// dragged the bar TOWARD the canvas it was already sitting on. Measured on Apple TV 4K (tvOS 26.5)
    /// before the fix: bar rgb(21,18,17) against canvas rgb(22,18,14), a contrast ratio of 1.002:1 and a
    /// luminance delta of -0.21, i.e. the app's highest chrome rendered a hair DARKER than its background,
    /// while an inline settings card behind it read at 1.102:1. The only reason the bar had any outline was
    /// the system's own 1px edge (rgb(28,24,20), luminance +6.0): an edge ~30x more visible than the surface
    /// it encloses is exactly the reported "barely there", and it was a direction error, not a weak number.
    @MainActor static func tabBarBackgroundImage() -> UIImage {
        let highlightTop = 0.14
        let size = CGSize(width: 1, height: 4)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor(fill(barFillAlpha, tone: .lift)).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIColor(white: 1, alpha: highlightTop).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 1))
        }
        // Preserve the top 2pt (the highlight plus a pixel of fill under it) and stretch the single middle
        // row; the fill is flat, so stretching it is lossless.
        return image.resizableImage(withCapInsets: UIEdgeInsets(top: 2, left: 0, bottom: 1, right: 0),
                                    resizingMode: .stretch)
    }

    /// Stand the tvOS system text-field chrome DOWN so VortX's own field surface is the one that renders.
    ///
    /// On tvOS a SwiftUI `TextField` is backed by a `UITextField` that paints an OPAQUE near-white
    /// (~#EAE9E9) card of its own, and `.textFieldStyle(.plain)` does NOT remove it (unlike iOS / macOS,
    /// where `.plain` really is background-free). That system card drew straight OVER whatever VortX put
    /// behind the field, so a warm `surface1` (LoginView) or a `vortxGlassField` (ServerConfigView,
    /// StremioImportView, AddonStoreView) was painted and then completely hidden, and the field read as a
    /// full-width white slab in otherwise warm-dark chrome. It also broke legibility, not just looks:
    /// `textPrimary` (#F6F1E9) typed onto that near-white card lands at ~1.08:1, far under the 4.5:1 AA
    /// floor, so typed text was effectively invisible.
    ///
    /// Clearing the appearance proxy is the same tactic `applyTabBarAccent` already uses for the tab bar's
    /// system-white focused pill: neutralize the tvOS default, then let the VortX surface show. Every VortX
    /// field background is preserved exactly as authored, so this reveals the design system rather than
    /// changing it.
    @MainActor
    static func applyTextFieldAppearance() {
        UITextField.appearance().backgroundColor = .clear
        UITextField.appearance().borderStyle = .none
    }
    #endif

    #if os(iOS)
    /// A `UIToolbarAppearance` built from the SAME warm glass fill as the tvOS tab bar (RootTabView), so
    /// the iOS top nav bar / toolbar reads as VortX glass and matches the bottom tab bar. Under Reduce
    /// Transparency it stands down to an opaque warm `surface1` surface for legibility. Re-skin only: the
    /// caller keeps its bar's items, tint, and behavior; this only supplies the background material.
    @MainActor
    static func toolbarAppearance(glassEnabled: Bool? = nil) -> UIToolbarAppearance {
        let appearance = UIToolbarAppearance()
        let useGlass = glassEnabled ?? (!UIAccessibility.isReduceTransparencyEnabled && VisualEffects.glassEnabled)
        if !useGlass {
            appearance.configureWithOpaqueBackground()
            appearance.backgroundColor = UIColor(Theme.Palette.surface1)
        } else {
            appearance.configureWithDefaultBackground()
            appearance.backgroundColor = fillUIColor(barFillAlpha)
        }
        return appearance
    }

    /// The same material/color recipe as the toolbar, preserving the existing navigation shadow rule.
    /// `glassEnabled` is resolved by the observed eligibility owner, not a second stored preference.
    @MainActor
    static func navigationBarAppearance(glassEnabled: Bool) -> UINavigationBarAppearance {
        let toolbar = toolbarAppearance(glassEnabled: glassEnabled)
        let appearance = UINavigationBarAppearance()
        appearance.backgroundEffect = toolbar.backgroundEffect
        appearance.backgroundColor = toolbar.backgroundColor
        appearance.shadowColor = .clear
        return appearance
    }
    #endif
}

#if os(iOS)
/// One shell-owned bridge refreshes current native bars as well as future bars' appearance proxy.
/// It does not replace navigation stacks, routes, selection, profile state or player overlays.
@MainActor
private struct VortXNativeNavigationAppearanceModifier: ViewModifier {
    @EnvironmentObject private var theme: ThemeManager
    @GlassEligibility private var glassEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.background {
            VortXNavigationBarAppearanceBridge(
                glassEnabled: glassEnabled && contrast != .increased,
                accentID: theme.accentID, oled: theme.oled)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

@MainActor
private struct VortXNavigationBarAppearanceBridge: UIViewControllerRepresentable {
    let glassEnabled: Bool
    // Values, not objectWillChange/willSet callbacks: resolve colors after the published values settle.
    let accentID: String
    let oled: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.refresh(with: VortXGlass.navigationBarAppearance(glassEnabled: glassEnabled))
    }

    final class Controller: UIViewController {
        private var appearance: UINavigationBarAppearance?

        private final class AttachmentView: UIView {
            var onAttach: (() -> Void)?
            override func didMoveToWindow() {
                super.didMoveToWindow()
                if window != nil { onAttach?() }
            }
        }

        override func loadView() {
            let attachment = AttachmentView(frame: .zero)
            attachment.onAttach = { [weak self] in self?.applyCurrentAppearance() }
            view = attachment
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyCurrentAppearance()
        }

        func refresh(with appearance: UINavigationBarAppearance) {
            self.appearance = appearance
            applyCurrentAppearance()
        }

        private func applyCurrentAppearance() {
            guard let appearance else { return }
            Self.apply(appearance, to: UINavigationBar.appearance())
            // A make/update pass can precede attachment; didMoveToWindow/viewDidAppear apply the saved recipe.
            guard let root = viewIfLoaded?.window?.rootViewController else { return }
            Self.retint(under: root, with: appearance)
        }

        static func apply(_ appearance: UINavigationBarAppearance, to bar: UINavigationBar) {
            bar.standardAppearance = appearance
            bar.scrollEdgeAppearance = appearance
            bar.compactAppearance = appearance
            bar.compactScrollEdgeAppearance = appearance
        }

        static func retint(under controller: UIViewController?, with appearance: UINavigationBarAppearance) {
            var visited = Set<ObjectIdentifier>()
            retint(under: controller, with: appearance, visited: &visited)
        }

        private static func retint(under controller: UIViewController?,
                                   with appearance: UINavigationBarAppearance,
                                   visited: inout Set<ObjectIdentifier>) {
            guard let controller, visited.insert(ObjectIdentifier(controller)).inserted else { return }
            if let navigation = controller as? UINavigationController {
                apply(appearance, to: navigation.navigationBar)
                navigation.navigationBar.setNeedsLayout()
            }
            controller.children.forEach { retint(under: $0, with: appearance, visited: &visited) }
            retint(under: controller.presentedViewController, with: appearance, visited: &visited)
        }
    }
}
#endif

extension View {
    /// Apply once to the stable shell: every tab's NavigationStack and presented native bars share it.
    @MainActor @ViewBuilder
    func vortxNativeNavigationAppearance() -> some View {
        #if os(iOS)
        modifier(VortXNativeNavigationAppearanceModifier())
        #else
        self
        #endif
    }
}

// MARK: - The glass tier gate

/// How a VortX glass surface renders, cheapest first. Names match docs/design/glass-tokens.json.
///
/// * `solid`: an opaque face and a 1px rim. No blur, material, system glass, compositing group or shadow.
///   Effects Off, Reduce Transparency, Increase Contrast and reduced Auto all land here.
/// * `tint`: a translucent fill, sheen and rim without any blur, for constrained devices with Glass On.
/// * `frost`: today's material look (material, warm fill, sheen, rim, shadow), below OS 26 and on
///   hardware that should not run the system glass.
/// * `liquid`: Apple's system glass applied to the content, with nothing of ours stacked on it.
enum VortXGlassTier: Int, Comparable, CaseIterable, Sendable {
    case solid = 0, tint, frost, liquid

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var tokenName: String {
        switch self {
        case .solid: return "solid"
        case .tint: return "tint"
        case .frost: return "frost"
        case .liquid: return "liquid"
        }
    }
}

/// What a surface is for, which caps how far up the tier ladder it may go.
enum VortXGlassRole: String, CaseIterable, Sendable {
    /// Floating chrome over content: bars, pills, floating buttons.
    case chrome
    /// The primary action (Play / Resume).
    case primaryAction
    /// Large panels and sheets; text-heavy, so they keep the material and its fixed legibility.
    case panel
    case toast
    case field
    /// Scrolling content surfaces: cards, rows, settings cards.
    case content
    /// On-art badges.
    case badge
    /// Edge-flush strips.
    case strip
}

/// The device classes the gate tells apart.
enum VortXGlassHardware: Sendable, Equatable {
    /// Apple TV HD, any device under the memory floor, or Performance set to reduced.
    case constrained
    /// Apple TV 4K (1st generation) and any Apple TV the gate does not recognise.
    case frostOnly
    /// Intel Macs: the system glass only with an explicit Glass On.
    case intelMac
    /// Apple TV 4K (2nd generation) and later, iPhone, iPad and Apple silicon Macs.
    case liquidCapable
}

/// The one tier gate every VortX glass modifier reads. Pure functions; the observed inputs come from
/// `GlassDeviceTier` in Theme.swift.
enum VortXGlassGate {
    static func deviceTier(glassChoice: String?, reducedForAuto: Bool, reduceTransparency: Bool,
                           increaseContrast: Bool, hardware: VortXGlassHardware, liquidOS: Bool) -> VortXGlassTier {
        guard VisualEffects.glass(stored: glassChoice, reduced: reducedForAuto),
              !reduceTransparency, !increaseContrast else { return .solid }
        switch hardware {
        case .constrained: return .tint
        case .frostOnly: return .frost
        case .intelMac: return liquidOS && glassChoice == "on" ? .liquid : .frost
        case .liquidCapable: return liquidOS ? .liquid : .frost
        }
    }

    /// The highest tier a role may reach. A surface that has not named its role (nil) stops at Frost: the
    /// un-roled `vortxGlass` call sites include player overlays, content cards and panels, which keep the
    /// material look until waves A3, A5 and A8 give each one a role. Only a surface that names `.chrome` or
    /// `.primaryAction` (and the control, prominent and GlassChrome presets) reaches the system glass.
    static func roleCap(_ role: VortXGlassRole?) -> VortXGlassTier {
        switch role {
        case .chrome?, .primaryAction?: return .liquid
        case .panel?, .toast?, .field?, .content?, .badge?, .strip?, nil: return .frost
        }
    }

    /// Whether a role can float over poster art or video. Those roles take the scrim tone at Tint and
    /// Liquid whatever tone the caller declared, so a lift never carries text over media; only fields and
    /// content, which sit on VortX's own canvas, keep a lift. An un-roled surface counts as over media
    /// because the un-roled call sites include the player overlays.
    static func overMedia(_ role: VortXGlassRole?) -> Bool {
        switch role {
        case .field?, .content?: return false
        case .chrome?, .primaryAction?, .panel?, .toast?, .badge?, .strip?, nil: return true
        }
    }

    /// Bars and edge strips: the un-roled default (`barFillAlpha`), chrome and the strip. They take the T1
    /// bar alpha as well as their ink's.
    static func isBar(_ role: VortXGlassRole?) -> Bool {
        role == nil || role == .chrome || role == .strip
    }

    /// The role's tone as docs/design/glass-tokens.json names it (roleTone).
    static func toneToken(_ role: VortXGlassRole?) -> String {
        if role == .primaryAction { return "accent" }
        return overMedia(role) ? "scrim" : "lift"
    }

    /// The ink a role carries when the call site does not say. Unknown content is held to the strictest
    /// floor: un-roled surfaces, chrome (the compact tab bar's inactive labels), panels and the offline
    /// strip carry secondary ink; toasts and badges carry primary labels.
    static func defaultInk(_ role: VortXGlassRole?) -> VortXGlass.Ink {
        switch role {
        case .toast?, .badge?, .field?, .primaryAction?: return .primary
        case .chrome?, .panel?, .strip?, .content?, nil: return .secondary
        }
    }

    /// Tight surfaces (discs, chips, contained rows) never take the system glass: its ambient bloom is not
    /// clipped to the shape and draws a halo larger than a small control.
    static func effective(device: VortXGlassTier, role: VortXGlassRole?, hugsTightly: Bool) -> VortXGlassTier {
        min(device, roleCap(role), hugsTightly ? .frost : .liquid)
    }

    /// Whether VortX draws a shadow or glow of its own around a surface at this tier (r2 L6). Frost and Tint
    /// use our shadow tokens. On Liquid the system glass draws the only shadow (no double shadows, r2 2.4),
    /// and Solid (Effects Off, Reduce Transparency, Increase Contrast) draws none. The button styles that
    /// wrap a preset ask this before they add their own glow.
    static func ownsShadow(_ tier: VortXGlassTier) -> Bool {
        switch tier {
        case .frost, .tint: return true
        case .solid, .liquid: return false
        }
    }

    /// Apple TV class from its model identifier (`AppleTV<major>,<minor>`).
    static func hardware(tvModelIdentifier: String?, constrained: Bool) -> VortXGlassHardware {
        if constrained { return .constrained }
        guard let model = tvModelIdentifier, model.hasPrefix("AppleTV"),
              let major = Int(model.dropFirst("AppleTV".count).prefix { $0.isNumber }) else { return .frostOnly }
        if major >= 11 { return .liquidCapable }
        if major <= 5 { return .constrained }
        return .frostOnly
    }

    static var liquidOS: Bool {
        if #available(iOS 26.0, tvOS 26.0, macOS 26.0, *) { return true }
        return false
    }

    /// This device's class. Performance set to reduced is read live, the model once.
    static var currentHardware: VortXGlassHardware {
        #if os(tvOS)
        return PerformanceMode.reduced ? .constrained : tvModelHardware
        #elseif os(macOS) && arch(x86_64)
        return .intelMac
        #else
        return .liquidCapable
        #endif
    }

    #if os(tvOS)
    private static let tvModelHardware: VortXGlassHardware = hardware(
        tvModelIdentifier: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machineIdentifier(),
        constrained: PerformanceMode.isConstrainedDevice)

    private static func machineIdentifier() -> String? {
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    #endif
}

// MARK: - Settings and Library inline surfaces

/// One owner for inline row rhythm: the transparent gutter is reserved in the row's layout insets as
/// well as its background. This works with macOS Form too, without relying on iOS-only listRowSpacing.
/// The inner control padding remains 14pt on both layouts; the wider column earns a larger card gap.
enum VortXInlineGlassPolicy {
    static func rowGutter(wide: Bool) -> CGFloat { wide ? 8 : 6 }
    static func rowRadius(wide: Bool) -> CGFloat { wide ? 24 : 18 }
    static func rowInsets(wide: Bool) -> EdgeInsets {
        let vertical = 14 + rowGutter(wide: wide)
        let horizontal: CGFloat = wide ? 20 : 18
        return EdgeInsets(top: vertical, leading: horizontal, bottom: vertical, trailing: horizontal)
    }
    static func tintAlpha(reduceTransparency: Bool, highContrast: Bool) -> Double {
        if highContrast { return 0 }
        return reduceTransparency ? 0.02 : 0.06
    }
    static func canvasAlpha(reduceTransparency: Bool, highContrast: Bool) -> Double {
        if highContrast { return 0 }
        return reduceTransparency ? 0.015 : 0.04
    }
}

/// Static, bounded atmosphere from the already cached profile accent. No image, blur, animation or
/// observation of its own; Settings and the Library doorway stack are its only consumers.
struct VortXProfileGlassCanvas: View {
    let tint: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    /// Effects Off (and reduced Auto) drop the decorative atmosphere: a plain canvas, no gradient.
    @AppStorage(VisualEffects.glassKey) private var glassChoice = VisualEffects.auto

    var body: some View {
        if VisualEffects.glass(stored: glassChoice, reduced: VisualEffects.reducedForAuto) {
            VortXProfileGlassCanvasSurface(tint: tint, reduceTransparency: reduceTransparency,
                                          highContrast: contrast == .increased)
        } else {
            Theme.Palette.canvas.accessibilityHidden(true)
        }
    }
}

/// Pure surface inputs keep accessibility policy testable without changing system preferences.
struct VortXProfileGlassCanvasSurface: View {
    let tint: Color
    let reduceTransparency: Bool
    let highContrast: Bool

    var body: some View {
        let alpha = VortXInlineGlassPolicy.canvasAlpha(
            reduceTransparency: reduceTransparency, highContrast: highContrast)
        Theme.Palette.canvas.overlay(alignment: .topLeading) {
            if alpha > 0 {
                RadialGradient(colors: [tint.opacity(alpha), .clear], center: .topLeading,
                               startRadius: 0, endRadius: 520)
                    .frame(maxWidth: .infinity, maxHeight: 520)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Form row background only: native row content and all bindings stay in the existing Section.
/// Contained material prevents the OS-26 ambient bloom from bridging neighbouring rounded rows.
struct VortXSettingsRowBackground: View {
    let wide: Bool
    let tint: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VortXSettingsRowSurface(wide: wide, tint: tint, reduceTransparency: reduceTransparency,
                               highContrast: contrast == .increased)
    }
}

struct VortXSettingsRowSurface: View {
    let wide: Bool
    let tint: Color
    let reduceTransparency: Bool
    let highContrast: Bool

    var body: some View {
        Color.clear.vortxGlassTintedSurface(
            in: RoundedRectangle(cornerRadius: VortXInlineGlassPolicy.rowRadius(wide: wide), style: .continuous),
            fillAlpha: VortXGlass.cardFillAlpha,
            tint: tint,
            tintAlpha: VortXInlineGlassPolicy.tintAlpha(
                reduceTransparency: reduceTransparency, highContrast: highContrast),
            shadow: .flat,
            contained: true,
            forceOpaque: reduceTransparency || highContrast)
        .padding(.vertical, VortXInlineGlassPolicy.rowGutter(wide: wide))
    }
}

// MARK: - The reusable SwiftUI material

/// Renders the VortX glass for one surface, at the tier the gate allows (see `VortXGlassTier`): the
/// system glass on the content (Liquid), today's material look (Frost), a blur-free translucent fill
/// (Tint), or an opaque face with a 1px rim (Solid: Effects Off, Reduce Transparency, Increase Contrast).
private struct VortXGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let fillAlpha: Double
    let highlightTop: Double
    let shadow: VortXGlass.Shadow
    /// An optional active / selected tint composited INSIDE this background subtree, ABOVE the warm fill
    /// (and the blur) but BELOW the content. Kept nil for plain glass; the chip passes its ember here so the
    /// selection cue reads on top of the glass instead of being buried beneath the frost + warm fill.
    var activeFill: Color? = nil
    /// An ambient profile-accent wash for a surface that should feel individually themed without reading as
    /// a selected control. Kept separate from `activeFill`: ambient surfaces stay quiet and never inherit
    /// the stronger selection semantics used by chips and focused navigation.
    var accentTint: Color? = nil
    var accentTintAlpha: Double = 0
    /// Tight small control (disc, chip, contained row): capped at Frost, so the blur is a shape-clipped
    /// material and never the system glass (which would draw an un-clipped halo). Default off.
    var hugsTightly: Bool = false
    /// Opt-in opaque presentation (Solid tier) for an inline surface's increased-contrast fallback and the
    /// player backplate's accessibility face.
    var forceOpaque: Bool = false
    /// Contained inline cards need less neutral material over OLED than floating chrome. Frost only.
    var materialOpacity: Double = 1
    /// tvOS ONLY: a fully OPAQUE warm fill for focusable / scrolling / on-art surfaces (rows, chips,
    /// badges). On Frost and Tint, tvOS renders this opaque fill in place of the translucent layers, so the
    /// Apple TV GPU does not composite a per-frame backdrop blur (the ~5fps focus-scroll regression) and
    /// the content behind reads at full vibrance. It is also the Solid face on tvOS. Inert elsewhere.
    var opaqueTVFill: Color? = nil
    /// What the surface is for, which caps its tier (see `VortXGlassGate.roleCap`). No role stops at Frost.
    var role: VortXGlassRole? = nil
    /// What this surface composites against, which decides whether its fill lifts or scrims (see
    /// `VortXGlass.Tone`). Defaults to `.lift` because the large majority of glass in the app sits on VortX's
    /// own dark chrome; the presets that float over bright media (disc / badge / panel) pass `.scrim`.
    var tone: VortXGlass.Tone = .lift
    /// What the surface carries, which sets its scrim floor where the tone is overridden (Liquid). Nil
    /// takes the role's default ink (`VortXGlassGate.defaultInk`).
    var ink: VortXGlass.Ink? = nil
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @GlassDeviceTier private var deviceTier

    private var resolvedInk: VortXGlass.Ink { ink ?? VortXGlassGate.defaultInk(role) }

    @ViewBuilder func body(content: Content) -> some View {
        let device = _deviceTier.tier(reduceTransparency: reduceTransparency || forceOpaque)
        switch VortXGlassGate.effective(device: device, role: role, hugsTightly: hugsTightly) {
        case .liquid: liquidLayer(content)
        case .frost: content.background { frostLayer }
        case .tint: content.background { tintLayer }
        case .solid: content.background { solidLayer }
        }
    }

    /// The tvOS opaque fill to use on Frost and Tint, or nil to keep the translucent layers.
    private var resolvedOpaqueTVFill: Color? {
        #if os(tvOS)
        return opaqueTVFill
        #else
        return nil
        #endif
    }

    /// Liquid: the system glass and nothing of ours on top. Only roles that can float over media reach it,
    /// so it is tinted with the scrim (never a lift), at no less than the floor for the surface's ink.
    private func liquidLayer(_ content: Content) -> some View {
        VortXGlass.liquidGlass(
            content.background { selectionFills },
            in: shape,
            glassTint: VortXGlass.fill(VortXGlass.liquidTintAlpha(fillAlpha, ink: resolvedInk), tone: .scrim))
    }

    /// Frost: the material look every OS before 26 has always had.
    private var frostLayer: some View {
        ZStack {
            if let resolvedOpaqueTVFill {
                shape.fill(resolvedOpaqueTVFill)
            } else {
                shape.fill(.ultraThinMaterial).opacity(materialOpacity)
                // The warm-dark VortX tint over the blur is what makes the frost read as VortX chrome.
                shape.fill(VortXGlass.fill(fillAlpha, tone: tone))
                shape.fill(VortXGlass.sheen)
            }
            selectionFills
        }
        .overlay { shape.strokeBorder(VortXGlass.highlight(highlightTop), lineWidth: VortXGlass.rimWidth) }
        // Flatten first so the soft drop shadow is cast by the whole glass silhouette, then float it.
        .compositingGroup()
        .shadow(color: shadow.color, radius: shadow.radius, x: shadow.x, y: shadow.y)
    }

    /// Tint: the fill and rim without any blur, compositing group or shadow. Only constrained devices with
    /// Glass On reach it, where a live blur and a shadow pass are the costliest layers. With no blur under
    /// it the fill alone carries legibility, so a role that can float over media takes the scrim at the T1
    /// alpha for its ink (`VortXGlass.tintFill`); a surface on VortX's own canvas keeps its own fill.
    private var tintLayer: some View {
        let face = VortXGlass.tintFill(fillAlpha, tone: tone, role: role, ink: resolvedInk)
        return ZStack {
            if let resolvedOpaqueTVFill {
                shape.fill(resolvedOpaqueTVFill)
            } else {
                shape.fill(VortXGlass.fill(face.alpha, tone: face.tone))
                shape.fill(VortXGlass.sheen)
            }
            selectionFills
            shape.strokeBorder(VortXGlass.highlight(highlightTop), lineWidth: VortXGlass.rimWidth)
        }
    }

    /// Solid: an opaque face, the selection fills and a 1px rim. Nothing translucent, nothing offscreen.
    private var solidLayer: some View {
        ZStack {
            shape.fill(VortXGlass.solidFace(opaqueTVFill))
            selectionFills
            SolidRim(shape: shape, top: highlightTop)
        }
    }

    /// The ambient profile wash, then the active / selected tint, above the face and below the content.
    /// Present on every tier so the selection cue survives Reduce Transparency too.
    @ViewBuilder private var selectionFills: some View {
        if let accentTint {
            shape.fill(accentTint.opacity(accentTintAlpha))
        }
        if let activeFill {
            shape.fill(activeFill)
        }
    }
}

/// The Solid tier's 1px rim: the lit gradient normally, a flat warm-grey edge under Increase Contrast.
private struct SolidRim<S: InsettableShape>: View {
    let shape: S
    let top: Double
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if contrast == .increased {
            shape.strokeBorder(VortXGlass.rimContrast.opacity(VortXGlass.rimContrastAlpha), lineWidth: VortXGlass.rimWidth)
        } else {
            shape.strokeBorder(VortXGlass.highlight(top), lineWidth: VortXGlass.rimWidth)
        }
    }
}

// MARK: - The prominent (primary-action) ember glass

/// The PROMINENT variant for a primary action (Play / Resume). Liquid: the system glass tinted with the
/// accent, the label straight on it. Frost: a heavier `.thinMaterial` under a vibrant ember fill, so the
/// button reads as tinted ember glass rather than a flat slab. Tint: the ember fill without the blur.
/// Solid (Reduce Transparency, Increase Contrast, Effects Off): an OPAQUE accent face with a rim, never
/// surface1, because a primary action must stay ember and fully legible.
private struct VortXGlassProminentModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color
    @GlassDeviceTier private var deviceTier

    @ViewBuilder func body(content: Content) -> some View {
        switch min(deviceTier, VortXGlassGate.roleCap(.primaryAction)) {
        #if os(macOS)
        // Mac can render the system material neutral against a dark window.
        // The onAccent label needs the actual accent underneath it.
        case .liquid: content.background { solidLayer }
        #else
        case .liquid: liquidLayer(content)
        #endif
        case .frost: content.background { frostLayer }
        case .tint: content.background { tintLayer }
        case .solid: content.background { solidLayer }
        }
    }

    private func liquidLayer(_ content: Content) -> some View {
        VortXGlass.liquidGlass(content, in: shape, glassTint: tint)
    }

    private var frostLayer: some View {
        ZStack {
            shape.fill(.thinMaterial)
            shape.fill(tint.opacity(VortXGlass.prominentTintAlpha))
        }
        // A slightly brighter top highlight than neutral glass, so the ember surface still reads lit.
        .overlay { shape.strokeBorder(VortXGlass.highlight(0.18), lineWidth: VortXGlass.rimWidth) }
        // The button style owns the drop shadow / glow, so this variant adds no shadow of its own.
        .compositingGroup()
    }

    private var tintLayer: some View {
        ZStack {
            shape.fill(tint.opacity(VortXGlass.prominentTintAlpha))
            shape.strokeBorder(VortXGlass.highlight(0.18), lineWidth: VortXGlass.rimWidth)
        }
    }

    private var solidLayer: some View {
        ZStack {
            shape.fill(tint)
            SolidRim(shape: shape, top: 0.18)
        }
    }
}

// MARK: - The edge-flush strip

/// A full-width, edge-flush strip (banner / edge bar): the warm frost with a TOP-only 1px highlight (no
/// side / bottom border) and a minimal shadow directed inward from the docked `edge`, so the strip reads
/// as flush chrome rather than a floating card. Capped at Frost.
private struct VortXGlassStripModifier: ViewModifier {
    let edge: Edge
    let fillAlpha: Double
    @GlassDeviceTier private var deviceTier

    @ViewBuilder func body(content: Content) -> some View {
        switch min(deviceTier, VortXGlassGate.roleCap(.strip)) {
        case .liquid, .frost: content.background { frostLayer }
        case .tint: content.background { tintLayer }
        case .solid: content.background { solidLayer }
        }
    }

    private var frostLayer: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Rectangle().fill(VortXGlass.fill(fillAlpha))
        }
        .overlay(alignment: .top) { topLine }
        .compositingGroup()
        .shadow(color: VortXGlass.Shadow.strip.color,
                radius: VortXGlass.Shadow.strip.radius,
                x: stripShadowOffset.x, y: stripShadowOffset.y)
    }

    /// No blur under it: the offline strip floats over posters and carries secondary ink, so it takes the
    /// scrim at the T1 alpha rather than its Frost lift.
    private var tintLayer: some View {
        let face = VortXGlass.tintFill(fillAlpha, tone: .lift, role: .strip)
        return Rectangle().fill(VortXGlass.fill(face.alpha, tone: face.tone)).overlay(alignment: .top) { topLine }
    }

    private var solidLayer: some View {
        Rectangle().fill(Theme.Palette.surface1).overlay(alignment: .top) { topLine }
    }

    /// Top-highlight ONLY: a 1px lit line along the top edge, no full border, so the strip stays flush.
    private var topLine: some View {
        Rectangle()
            .fill(Color.white.opacity(0.12))
            .frame(height: VortXGlass.rimWidth)
    }

    // Push the shadow inward, away from the edge the strip hugs.
    private var stripShadowOffset: (x: CGFloat, y: CGFloat) {
        let d = VortXGlass.Shadow.strip.radius / 3
        switch edge {
        case .top:      return (0,  d)
        case .bottom:   return (0, -d)
        case .leading:  return (d,  0)
        case .trailing: return (-d, 0)
        }
    }
}

#if os(iOS) || os(macOS)
/// The sheet owns the entire surface. Do not stack a second material card on the native sheet.
private struct VortXDialogSurface: ViewModifier {
    @GlassDeviceTier private var tier

    @ViewBuilder private var surface: some View {
        switch tier {
        case .solid:
            Theme.Palette.canvas
        case .tint:
            VortXGlass.fill(VortXGlass.tintAlphaText, tone: .scrim)
        case .frost, .liquid:
            Rectangle().fill(.ultraThinMaterial)
                .overlay(VortXGlass.fill(0.36, tone: .scrim))
        }
    }

    func body(content: Content) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            #if os(iOS)
            switch tier {
            case .frost, .liquid:
                // UIKit samples the presenting scene only for a native sheet material.
                content
                    .background { VortXGlass.fill(0.36, tone: .scrim).ignoresSafeArea() }
                    .presentationBackground(.ultraThinMaterial)
            case .solid, .tint:
                content.presentationBackground { surface }
            }
            #else
            content.presentationBackground { surface }
            #endif
        } else {
            content.background { surface.ignoresSafeArea() }
        }
    }
}

extension View {
    func vortxDialogSurface() -> some View { modifier(VortXDialogSurface()) }
}
#endif

/// Shared chrome for navigation, buttons and chips. Dense TV chips cap at tint to avoid per-chip blur.
/// Liquid: scrim-tinted system glass with the accent as the selection wash (interactive on iPhone and
/// iPad). Frost: the profile wash over frosted material. Tint: the same neutral scrim and selection wash as
/// Liquid, without blur. Solid (Reduce Transparency, Increase Contrast, Effects Off, disabled): an opaque
/// face with the wash and the accent edge.
private struct VortXGlassControlModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var cap: VortXGlassTier = .liquid
    let active: Bool
    let shadow: VortXGlass.Shadow
    @ObservedObject private var theme = ThemeManager.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @GlassDeviceTier private var deviceTier

    @ViewBuilder func body(content: Content) -> some View {
        let opaque = reduceTransparency || contrast == .increased || !enabled
        switch min(_deviceTier.tier(reduceTransparency: opaque), VortXGlassGate.roleCap(.chrome), cap) {
        case .liquid: liquidLayer(content)
        case .frost: framed(content.background { frostLayer }, withShadow: true)
        case .tint: framed(content.background { tintLayer }, withShadow: false)
        case .solid: framed(content.background { solidLayer }, withShadow: false)
        }
    }

    private var accent: Color { tint ?? Theme.Palette.accent }

    /// Neutral scrim at the secondary-ink floor (the tab bar's inactive labels), with the accent only as the
    /// selection wash inside the glass, under the label. Navigation stays neutral at rest (r2 OWNER-04).
    private func liquidLayer(_ content: Content) -> some View {
        VortXGlass.liquidGlass(content.background { selectedWash },
                               in: shape,
                               glassTint: VortXGlass.fill(VortXGlass.controlLiquidTintAlpha, tone: .scrim),
                               interactive: true)
            .contentShape(shape)
    }

    @ViewBuilder private var selectedWash: some View {
        if active { shape.fill(accent.opacity(VortXGlass.controlSelectedWashAlpha)) }
    }

    private var frostLayer: some View {
        ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(accent.opacity(active ? 0.28 : 0.18))
        }
        .clipShape(shape)
    }

    /// No blur under it: the neutral scrim at the T1 text alpha (inactive tab labels are secondary ink),
    /// with the accent only as the selection wash, as on Liquid.
    private var tintLayer: some View {
        ZStack {
            shape.fill(VortXGlass.fill(VortXGlass.controlTintAlpha, tone: .scrim))
            selectedWash
        }
    }

    // The accessibility face keeps its opaque base; the wash does not compromise its text contrast.
    private var solidLayer: some View {
        ZStack {
            shape.fill(Theme.Palette.surface1)
            shape.fill(accent.opacity(enabled ? (active ? 0.22 : 0.12) : 0.04))
        }
    }

    @ViewBuilder
    private func framed<V: View>(_ view: V, withShadow: Bool) -> some View {
        let edged = view
            .overlay(shape.strokeBorder(accent.opacity(contrast == .increased ? 0.7 : active ? 0.5 : 0.3),
                                        lineWidth: VortXGlass.rimWidth))
            .clipShape(shape)
            .contentShape(shape)
        if withShadow {
            edged.shadow(color: shadow.color, radius: shadow.radius, x: shadow.x, y: shadow.y)
        } else {
            edged
        }
    }
}

extension View {
    func vortxGlassControl<S: InsettableShape>(in shape: S, active: Bool = false,
                                              shadow: VortXGlass.Shadow = .flat) -> some View {
        modifier(VortXGlassControlModifier(shape: shape, active: active, shadow: shadow))
    }
    /// Cinema Glass's broad media and library surfaces. This stays separate from the compact row preset:
    /// cards are intentionally a little more raised and use the shared rounded Cinema radius, while still
    /// inheriting Reduce Transparency and Liquid Glass behavior from the base modifier.
    func vortxCinemaCard() -> some View {
        vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card + 4, style: .continuous),
                    fillAlpha: VortXGlass.cardFillAlpha,
                    shadow: .card,
                    role: .content)
    }

    /// A quiet profile-accent wash over the shared glass surface. This is intentionally distinct from
    /// `vortxGlassActive` / `activeFill`: Settings rows and Library doorway cards are ambient surfaces, not
    /// selected controls, so they get a restrained tint with the normal glass edge and no accent glow.
    /// The helper is shape-generic so list rows can keep their clipped, flat shadow while Cinema cards keep
    /// their raised card shadow. `contained` keeps inline glass within its silhouette and lowers only the
    /// neutral material contribution; the shared warm lift, profile wash and opaque fallback remain.
    func vortxGlassTintedSurface<S: InsettableShape>(
        in shape: S,
        fillAlpha: Double = VortXGlass.cardFillAlpha,
        tint: Color = Theme.Palette.accent,
        tintAlpha: Double = VortXGlass.cinemaTintAlpha,
        highlight: Double = 0.14,
        shadow: VortXGlass.Shadow = .flat,
        tone: VortXGlass.Tone = .lift,
        contained: Bool = false,
        forceOpaque: Bool = false
    ) -> some View {
        modifier(VortXGlassModifier(
            shape: shape,
            fillAlpha: fillAlpha,
            highlightTop: highlight,
            shadow: shadow,
            accentTint: tint,
            accentTintAlpha: tintAlpha,
            hugsTightly: contained,
            forceOpaque: forceOpaque,
            materialOpacity: contained ? 0.55 : 1,
            role: .content,
            tone: tone
        ))
    }

    /// Apply the VortX glass material in `shape` at the tier the gate allows for `role`. Without a role the
    /// surface stops at the material (Frost), so no call site reaches the system glass by default; a
    /// surface reaches it only by naming `role: .chrome` (or `.primaryAction`). Content, panels, fields and
    /// toasts stop at the material whatever the device. `fillAlpha` / `highlight` / `shadow` tune it per
    /// surface (defaults suit a floating bar or pill).
    func vortxGlass<S: InsettableShape>(
        in shape: S,
        fillAlpha: Double = VortXGlass.barFillAlpha,
        highlight: Double = 0.14,
        shadow: VortXGlass.Shadow = .bar,
        tone: VortXGlass.Tone = .lift,
        materialOpacity: Double = 1,
        role: VortXGlassRole? = nil
    ) -> some View {
        // On tvOS, on-art badges (the only `vortxGlass` callers at `badgeFillAlpha`) drop to a cheap OPAQUE
        // warm capsule: over poster art a live glass badge sampled + desaturated the artwork under it, and
        // on the scrolling focus surfaces it added another per-frame backdrop blur. Opaque warm #141110 =
        // full-vibrance art underneath, zero blur cost. `opaqueTVFill` is inert on iOS / macOS and off
        // tvOS, so every other `vortxGlass` surface (player pills / panels / toasts, the offline strip)
        // keeps its glass. The tvOS badge alpha (0.72) is distinct from the pill / field / panel alphas.
        //
        // This opaque capsule is pinned to `.scrim` REGARDLESS of the caller's `tone`, and that is deliberate:
        // at alpha 1.0 nothing composites, so the "a mid veil lifts darks and holds brights back" argument
        // does not apply, it would just be a flat mid-grey slab sitting on the artwork. A badge over poster
        // art needs to stay a dark plate so its white label keeps contrast, so it keeps the original #141110.
        let opaqueTVFill: Color? = (fillAlpha == VortXGlass.badgeFillAlpha)
            ? VortXGlass.fill(1.0, tone: .scrim) : nil
        return modifier(VortXGlassModifier(shape: shape, fillAlpha: fillAlpha, highlightTop: highlight,
                                           shadow: shadow,
                                           materialOpacity: VisualEffects.glassEnabled ? materialOpacity : 1,
                                           opaqueTVFill: opaqueTVFill,
                                           role: fillAlpha == VortXGlass.badgeFillAlpha ? .badge : role,
                                           tone: tone))
    }

    /// The ember active / selected overlay for a nav item / chip: fills `shape` with the soft `tint` (accent
    /// by default; pass a warn / amber or destructive tint) when `active`, nothing when not. One definition
    /// so every platform's selected tab / pill / chip reads identically.
    @ViewBuilder func vortxGlassActive<S: InsettableShape>(
        _ active: Bool,
        tint: Color = Theme.Palette.accent,
        in shape: S
    ) -> some View {
        background { if active { shape.fill(VortXGlass.activeTint(tint)) } }
    }

    /// Reuse the same face as the source menus. Keep custom selection colors and draw one rim.
    func vortxGlassChip(selected: Bool, tint: Color = Theme.Palette.accent) -> some View {
        #if os(tvOS)
        let cap = VortXGlassTier.tint
        #else
        let cap = VortXGlassTier.liquid
        #endif
        return modifier(VortXGlassControlModifier(shape: Capsule(style: .continuous), tint: tint,
                                                  cap: cap, active: selected, shadow: .flat))
    }

    /// A list-row / stream-row glass fill that renders BELOW the caller's ember focus / selection ring and
    /// scale (RowFocusStyle applies those on top). `focused` lifts the fill alpha so the row brightens on
    /// focus the way the old surface1 -> surface2 step did. Uses a `flat` (near-zero) shadow because
    /// RowFocusStyle owns the focus lift shadow, so the two never fight.
    func vortxGlassRow(focused: Bool) -> some View {
        modifier(VortXGlassModifier(
            shape: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
            fillAlpha: focused ? VortXGlass.rowFocusFillAlpha : VortXGlass.cardFillAlpha,
            highlightTop: 0.14,
            shadow: .flat,
            // tvOS: a single "All sources" list is dozens of focusable rows, so each row takes the cheap
            // OPAQUE warm fill (rest = surface1, focused = surface2, the old surface1 -> surface2 focus
            // step) instead of a live glass blur, which is what tanked the Apple TV GPU to ~5fps and
            // desaturated the backdrop it sampled. RowFocusStyle's accent ring / scale / lift ride on top
            // unchanged. Inert on iOS / macOS, so their glass rows are byte-identical.
            opaqueTVFill: focused ? Theme.Palette.surface2 : Theme.Palette.surface1,
            role: .content
        ))
    }

    /// The tight, small circular-control glass (player transport discs, hero back / overflow chevrons): the
    /// shared warm glass at `discFillAlpha`, but the blur is ALWAYS a shape-clipped material, NEVER Apple's
    /// `glassEffect`, on every OS. `glassEffect` draws an ambient shadow / lensing bloom that is not clipped
    /// to the shape, so on a ~44pt disc it paints a dark rounded halo larger than the disc and reads
    /// over-blurred; a material fill on the `Circle` clips cleanly, so the disc stays a tight puck with only
    /// the close `.disc` shadow. Warm fill at `discFillAlpha` so the white glyph holds over bright, moving
    /// video. Defaults to a `Circle`; pass another tight shape if a control is not circular.
    func vortxGlassDisc<S: InsettableShape>(in shape: S = Circle()) -> some View {
        modifier(VortXGlassModifier(
            shape: shape,
            fillAlpha: VortXGlass.discFillAlpha,
            highlightTop: 0.14,
            shadow: .disc,
            hugsTightly: true,
            // SCRIM: a transport / hero disc only ever floats over bright, moving video, and its whole job is
            // to keep the white glyph crisp against a hot backdrop. Lifting it would push it toward the video
            // it is supposed to hold back (worst case, over near-white video, a white glyph falls from ~6.1:1
            // to ~4.1:1). This is the role the original near-black fill was designed for, so it keeps it.
            tone: .scrim,
            ink: .glyph
        ))
    }

    /// A glass fill safe inside a SwiftUI `List` / `.listRowBackground`, where row insets clip a normal
    /// drop shadow: near-zero shadow, card-weight fill.
    func vortxGlassListRow<S: InsettableShape>(in shape: S) -> some View {
        vortxGlass(in: shape, fillAlpha: VortXGlass.cardFillAlpha, shadow: .flat, role: .content)
    }

    /// A text-entry field glass, tuned (`fieldFillAlpha`) so typed text keeps contrast over the blur.
    func vortxGlassField<S: InsettableShape>(in shape: S) -> some View {
        vortxGlass(in: shape, fillAlpha: VortXGlass.fieldFillAlpha, shadow: .pill, role: .field)
    }

    /// A compact, NON-interactive notice (toast) glass: legible fill + a soft toast shadow. It never opts
    /// into interactive glass, so it does not react to touch / pointer the way a control would.
    func vortxGlassToast<S: InsettableShape>(in shape: S) -> some View {
        vortxGlass(in: shape, fillAlpha: VortXGlass.fieldFillAlpha, shadow: .toast, role: .toast)
    }

    /// A high-alpha large modal / side-panel glass that stays legible over bright, moving video. Pass a
    /// docked `edge` to throw the shadow inward from that edge (edge-docked player / side panels); omit it
    /// for a centered modal.
    func vortxGlassPanel<S: InsettableShape>(in shape: S, dockedTo edge: Edge? = nil) -> some View {
        // SCRIM: this preset exists specifically for the panel that floats over a bright hero backdrop or the
        // player, which is why its alpha is the highest in the ladder. Its contract is "text stays legible
        // over moving video", so it must darken what is behind it, not lift it.
        vortxGlass(in: shape, fillAlpha: VortXGlass.panelFillAlpha,
                   shadow: edge.map { VortXGlass.Shadow.panelDocked($0) } ?? .panel,
                   tone: .scrim, role: .panel)
    }

    /// A full-width, edge-flush strip (banner / edge bar): top-highlight only, minimal inward shadow.
    func vortxGlassStrip(edge: Edge) -> some View {
        modifier(VortXGlassStripModifier(edge: edge, fillAlpha: VortXGlass.barFillAlpha))
    }

    /// The PROMINENT primary-action glass: ember-tinted glass that stays translucent and upgrades to real
    /// Liquid Glass on OS 26, while preserving the onAccent-vs-accent AA text contrast. Pass the live tint
    /// (accent at rest, accentBright on focus / hover) so the button's focus brighten flows through.
    func vortxGlassProminent<S: InsettableShape>(in shape: S, tint: Color = Theme.Palette.accent) -> some View {
        modifier(VortXGlassProminentModifier(shape: shape, tint: tint))
    }

    /// The settings-card composite: neutral card glass with the settings padding + radius defaults, so a
    /// settings surface is one modifier instead of a hand-rolled fill + padding each time. See `SettingsCard`
    /// for the container view.
    func vortxSettingsCard() -> some View {
        modifier(VortXGlassModifier(
            shape: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
            fillAlpha: VortXGlass.cardFillAlpha,
            highlightTop: 0.14,
            shadow: .card,
            // tvOS: a settings card sits on the app's OWN canvas, never over poster art or video, and that
            // is where this glass collapses. The warm glass tint (#141110, brightness ~.078) is DARKER than
            // `canvas` (tintedDark(.085)), so compositing it at `cardFillAlpha` over the canvas lands the
            // card back at roughly the canvas: measured 1.016:1 against the background on Apple TV, i.e. no
            // visible card at all, only its 1px highlight. The blur has nothing to bend either, because what
            // is behind is a flat dark fill rather than art. The pre-glass design raised these surfaces to
            // `surface1` (.130) for a clear step above `canvas` (.085), so take the same cheap OPAQUE path
            // `vortxGlassRow` already uses on tvOS: elevation is restored, a live per-frame backdrop blur is
            // dropped, and the ONE highlight + shadow still ride on top. Inert on iOS / macOS, where these
            // cards do float over art and the real glass stays byte-identical.
            opaqueTVFill: Theme.Palette.surface1,
            role: .content
        ))
    }
}

// MARK: - Settings card container

/// A settings surface: content on the shared card glass with the settings padding + radius defaults. One
/// container so every settings block reads identically instead of re-deriving padding + fill per screen.
struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(Theme.Space.md)
            .vortxSettingsCard()
    }
}
