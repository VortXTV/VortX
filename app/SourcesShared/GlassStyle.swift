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

    static func topScrimAlpha(for platform: Platform, requiresContrast: Bool = false) -> Double {
        guard requiresContrast else { return 0 }
        switch platform {
        case .touch: return 0.55
        case .desktop: return 0.45
        case .television: return 0
        }
    }

    static func bottomScrimAlpha(for platform: Platform, requiresContrast: Bool) -> Double {
        guard requiresContrast else { return 0 }
        switch platform {
        case .touch: return 0.75
        case .desktop: return 0.38
        case .television: return 0.90
        }
    }

    static func backplateFillAlpha(requiresContrast: Bool) -> Double {
        requiresContrast ? 1 : VortXGlass.normalTint
    }

    static func backplateMaterialOpacity(requiresContrast: Bool) -> Double {
        requiresContrast ? 1 : VortXGlass.frostOpacity
    }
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
            glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: false))
    }

    private var colors: [Color] {
        let bottom = Color.black.opacity(VortXPlayerChromePolicy.bottomScrimAlpha(
            for: platform, requiresContrast: requiresContrast))
        if platform == .television { return [.clear, bottom] }
        return [.black.opacity(VortXPlayerChromePolicy.topScrimAlpha(for: platform, requiresContrast: requiresContrast)), .clear, bottom]
    }

    var body: some View {
        // Auto Reduced avoids material work. It does not require a dark video overlay.
        if requiresContrast {
            LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Only the explicit contrast fallback groups the timeline and controls on a solid panel.
/// Transparent playback keeps independent button faces and the original layout insets.
private struct VortXPlayerBottomBackplateModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(VisualEffects.glassKey) private var glassChoice = VisualEffects.auto

    func body(content: Content) -> some View {
        let requiresContrast = VortXPlayerChromePolicy.requiresContrast(
            reduceTransparency: reduceTransparency, highContrast: contrast == .increased,
            glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: false))
        if requiresContrast {
            content.modifier(VortXGlassModifier(
                shape: RoundedRectangle(cornerRadius: 22, style: .continuous),
                fillAlpha: VortXPlayerChromePolicy.backplateFillAlpha(requiresContrast: requiresContrast),
                highlightTop: 0.14, shadow: .bar,
                forceOpaque: requiresContrast,
                materialOpacity: VortXPlayerChromePolicy.backplateMaterialOpacity(requiresContrast: requiresContrast),
                role: .panel,
                tone: .scrim))
        } else {
            content
        }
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

/// One layer of the current profile’s accent. Party chat needs extra contrast for reading.
enum VortXGlass {
    static let normalTint = 0.10
    static let dialogItemTint = 0.50
    static let navigationTint = 0.24
    static let sourceTint = 0.24
    static let playerControlTint = 0.22
    static let playerPanelShade = 0.60
    static let episodeShade = 0.64
    static let seekRemaining = 0.52
    static let seekBuffered = 0.78
    static let seekSegment = 0.90
    static let partyChatTint = 0.65
    static let partyChatControlTint = 0.80
    // The field or button sits on the chat panel, even when chat is inside the room.
    static let nestedPartyControlTint = (partyChatControlTint - partyChatTint) / (1 - partyChatTint)
    // A room panel already supplies normalTint. Composite to 65% in total.
    static let nestedPartyChatTint = (partyChatTint - normalTint) / (1 - normalTint)
    static let inkShadowAlpha = 0.98
    static let frostOpacity = 0.12
    static let scrimRGB = (r: 0.0, g: 0.0, b: 0.0)

    // Semantic aliases let a call site describe its role without selecting a darker fill.
    enum Tone { case lift, scrim }
    enum Ink: CaseIterable, Sendable { case glyph, primary, secondary }
    static let barFillAlpha = normalTint
    static let pillFillAlpha = normalTint
    static let cardFillAlpha = normalTint
    static let cinemaTintAlpha = normalTint
    static let rowFocusFillAlpha = normalTint
    static let panelFillAlpha = normalTint
    static let badgeFillAlpha = normalTint
    static let fieldFillAlpha = normalTint
    static let discFillAlpha = normalTint
    static let prominentTintAlpha = 0.94
    static let chipSelectedAlpha = 0.84
    static let activeTintAlpha = chipSelectedAlpha
    static let liquidTintGlyph = normalTint
    static let liquidTintPrimary = normalTint
    static let liquidTintSecondary = normalTint
    static let controlLiquidTintAlpha = normalTint
    static let tintAlphaGlyph = normalTint
    static let tintAlphaLabel = normalTint
    static let tintAlphaText = normalTint
    static let tintAlphaBar = normalTint
    static let controlTintAlpha = normalTint

    @MainActor static func fill(_ alpha: Double = normalTint, tone: Tone = .lift) -> Color {
        Theme.Palette.accent.opacity(min(normalTint, max(0, alpha)))
    }

    static func liquidTintAlpha(_ fillAlpha: Double, ink: Ink) -> Double { normalTint }

    static func tintFill(_ fillAlpha: Double, tone: Tone, role: VortXGlassRole?, ink: Ink? = nil)
        -> (alpha: Double, tone: Tone) {
        (normalTint, .scrim)
    }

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
    static let sheenTopAlpha = 0.0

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

    @MainActor static func selectedFace(_ tint: Color) -> Color {
        guard tint == Theme.Palette.accent else { return activeTint(tint) }
        // Imported themes validate their ink against the base colour only. The highlight
        // can be an unrelated colour and must never sit beneath that text.
        return ThemeManager.shared.imported == nil ? activeTint(Theme.Palette.accentBright) : tint
    }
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

    /// Put the material behind the content so the tint cannot wash out labels.
    /// Only iOS needs the interactive variant. Pointer tracking is costly on a playing Mac.
    @MainActor @ViewBuilder
    static func liquidGlass<Content: View, S: Shape>(_ content: Content, in shape: S,
                                                    interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, tvOS 26.0, macOS 26.0, *) {
            content.background {
                #if os(iOS)
                let material: Glass = interactive ? .clear.interactive() : .clear
                #else
                let material: Glass = .clear
                #endif
                shape.fill(.clear)
                    .glassEffect(material, in: shape)
                    .overlay { shape.fill(tint ?? fill()) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            content.background { shape.fill(tint ?? fill()) }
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
            appearance.configureWithTransparentBackground()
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
        guard VisualEffects.glass(stored: glassChoice, reduced: false),
              !reduceTransparency, !increaseContrast else { return .solid }
        if reducedForAuto && glassChoice != "on" { return .tint }
        switch hardware {
        case .constrained: return .tint
        case .frostOnly: return .frost
        case .intelMac: return liquidOS && glassChoice == "on" ? .liquid : .frost
        case .liquidCapable: return liquidOS ? .liquid : .frost
        }
    }

    /// Keep repeated surfaces cheap in a scrolling grid.
    static func roleCap(_ role: VortXGlassRole?) -> VortXGlassTier {
        switch role {
        case .chrome?, .primaryAction?, .panel?, .toast?, .field?: return .liquid
        case .content?, .badge?, .strip?, nil: return .frost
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
private struct GlassAncestorKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DialogSurfaceKey: EnvironmentKey {
    static let defaultValue = false
}

private struct PartyChatSurfaceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var onDialogSurface: Bool {
        get { self[DialogSurfaceKey.self] }
        set { self[DialogSurfaceKey.self] = newValue }
    }

    fileprivate var onPartyChatSurface: Bool {
        get { self[PartyChatSurfaceKey.self] }
        set { self[PartyChatSurfaceKey.self] = newValue }
    }

    // Only one layer samples and tints a backdrop. A control inside a panel keeps its own edge.
    var hasGlassAncestor: Bool {
        get { self[GlassAncestorKey.self] }
        set { self[GlassAncestorKey.self] = newValue }
    }
}

// Clip the translated shadow at the original panel boundary so its upper edge
// cannot show through the translucent face as a second, dark inner rim.
private struct PanelShadowBounds<Panel: Shape>: Shape {
    let panel: Panel
    let outset: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addPath(panel.path(in: rect.insetBy(dx: outset, dy: outset)))
        return path
    }
}

private struct VortXGlassModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.onDialogSurface) private var inDialog
    @Environment(\.onPartyChatSurface) private var onPartyChat
    @Environment(\.hasGlassAncestor) private var nested
    let shape: S
    let fillAlpha: Double
    let highlightTop: Double
    let shadow: VortXGlass.Shadow
    var accentTint: Color? = nil
    var accentTintAlpha: Double = 0
    var hugsTightly: Bool = false
    var forceOpaque: Bool = false
    var materialOpacity: Double = 1
    var opaqueTVFill: Color? = nil
    var role: VortXGlassRole? = nil
    var tone: VortXGlass.Tone = .lift
    var ink: VortXGlass.Ink? = nil
    var interactive: Bool = false
    var cap: VortXGlassTier = .liquid
    var partyChat: Bool = false
    @ObservedObject private var theme = ThemeManager.shared
    var faceTint: Color? = nil
    var selectedFace = false
    var tvArtwork = false
    private var surfaceTint: Color? {
        if partyChat { return Theme.Palette.accent.opacity(VortXGlass.partyChatTint) }
        if let faceTint { return faceTint }
        guard inDialog, !onPartyChat, role == .chrome || role == .field || role == .content else { return nil }
        return Theme.Palette.accent.opacity(VortXGlass.dialogItemTint)
    }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @GlassDeviceTier private var deviceTier

    private var tier: VortXGlassTier {
        let device = _deviceTier.tier(reduceTransparency: reduceTransparency || forceOpaque)
        #if os(tvOS)
        // No per-row backdrop sampling while focus scrolls through a large TV list.
        if opaqueTVFill != nil || role == .badge || role == .content { return min(device, .tint) }
        #endif
        return min(cap, VortXGlassGate.effective(device: device, role: role, hugsTightly: hugsTightly))
    }

    func body(content: Content) -> some View {
        let resolved = tier
        return content.environment(\.hasGlassAncestor, resolved != .solid).background {
            if resolved == .solid {
                ZStack {
                    if selectedFace, let faceTint {
                        shape.fill(Theme.Palette.surface1).overlay { shape.fill(faceTint) }
                    } else {
                        shape.fill(VortXGlass.solidFace(opaqueTVFill))
                    }
                    SolidRim(shape: shape, top: highlightTop)
                }
            } else {
                face(resolved)
                    .background {
                        if (!nested || role == .chrome || role == .primaryAction) && shadow.radius > 0 {
                            // A soft shadow from the perimeter leaves the video clear at the centre.
                            let lift = shape.strokeBorder(shadow.color, lineWidth: min(3, shadow.radius * 0.25))
                                .blur(radius: min(10, shadow.radius * 0.5))
                                .offset(x: shadow.x * 0.5, y: shadow.y * 0.5)
                            if role == .panel {
                                let outset = shadow.radius + max(abs(shadow.x), abs(shadow.y)) * 0.5
                                lift.padding(outset)
                                    .clipShape(PanelShadowBounds(panel: shape, outset: outset),
                                               style: FillStyle(eoFill: true))
                                    .padding(-outset)
                            } else {
                                lift
                            }
                        }
                    }
                    .overlay { shape.strokeBorder(VortXGlass.highlight(highlightTop), lineWidth: VortXGlass.rimWidth) }
                    .overlay {
                        if let accentTint, accentTintAlpha > 0 {
                            shape.strokeBorder(accentTint.opacity(accentTintAlpha), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private func face(_ tier: VortXGlassTier) -> some View {
        // Idle TV chips use the artwork face outside dialogs. On a solid editor
        // canvas they need the same single tint as touch and Mac controls.
        let dialogChip = inDialog && role == .chrome && !onPartyChat && !partyChat
        if tvArtwork && !dialogChip {
            // Even nested rows can cross a white poster. Shade the ink area before adding
            // the profile wash. No material or backdrop sample is needed while scrolling.
            shape.fill(LinearGradient(colors: [.black.opacity(0.80), .black.opacity(0.87)],
                                      startPoint: .top, endPoint: .bottom))
                .overlay { shape.fill(Theme.Palette.accent.opacity(VortXGlass.normalTint)) }
        } else if nested {
            if partyChat {
                shape.fill(Theme.Palette.accent.opacity(VortXGlass.nestedPartyChatTint))
            } else if onPartyChat && role == .chrome {
                shape.fill(Theme.Palette.accent.opacity(VortXGlass.nestedPartyControlTint))
            } else if let surfaceTint {
                // A field in a card must not accumulate two half-strength tints.
                if inDialog && !onPartyChat && faceTint == nil {
                    shape.fill(Theme.Palette.canvas).overlay { shape.fill(surfaceTint) }
                } else {
                    shape.fill(surfaceTint)
                }
            } else {
                Color.clear
            }
        } else {
            material(tier)
        }
    }

    @ViewBuilder private func material(_ tier: VortXGlassTier) -> some View {
        switch tier {
        case .liquid:
            VortXGlass.liquidGlass(Color.clear, in: shape, interactive: interactive, tint: surfaceTint)
        case .frost:
            shape.fill(.ultraThinMaterial).opacity(min(materialOpacity, VortXGlass.frostOpacity))
                .overlay { shape.fill(surfaceTint ?? VortXGlass.fill(min(fillAlpha, VortXGlass.normalTint), tone: tone)) }
        case .tint:
            let face = VortXGlass.tintFill(fillAlpha, tone: tone, role: role, ink: ink)
            shape.fill(surfaceTint ?? VortXGlass.fill(face.alpha, tone: face.tone))
        case .solid:
            EmptyView()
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

/// The action uses its profile colour in every tier, with a solid fill for accessibility.
private struct VortXGlassProminentModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color
    @GlassDeviceTier private var deviceTier

    @ViewBuilder func body(content: Content) -> some View {
        let imported = ThemeManager.shared.imported != nil
        if deviceTier == .solid || imported {
            content.background {
                shape.fill(imported ? Theme.Palette.accent : tint).overlay { SolidRim(shape: shape, top: 0.18) }
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                    .allowsHitTesting(false)
            }
        } else {
            content
                .modifier(VortXGlassModifier(shape: shape, fillAlpha: VortXGlass.prominentTintAlpha,
                                             highlightTop: 0.18, shadow: .disc, role: .primaryAction,
                                             interactive: true, faceTint: tint.opacity(VortXGlass.prominentTintAlpha)))
                .overlay { shape.strokeBorder(tint, lineWidth: 1.5).allowsHitTesting(false) }
        }
    }
}

// MARK: - The edge-flush strip

/// A full-width, edge-flush strip (banner / edge bar): the warm frost with a TOP-only 1px highlight (no
/// side / bottom border) and a minimal shadow directed inward from the docked `edge`, so the strip reads
/// as flush chrome rather than a floating card. Capped at Frost.
private struct VortXGlassStripModifier: ViewModifier {
    @ObservedObject private var theme = ThemeManager.shared
    let edge: Edge
    let fillAlpha: Double
    @Environment(\.hasGlassAncestor) private var nested
    @GlassDeviceTier private var deviceTier

    @ViewBuilder func body(content: Content) -> some View {
        if nested && deviceTier != .solid {
            content.overlay(alignment: .top) { topLine }
        } else {
            switch min(deviceTier, VortXGlassGate.roleCap(.strip)) {
            case .liquid, .frost: content.environment(\.hasGlassAncestor, true).background { frostLayer }
            case .tint: content.environment(\.hasGlassAncestor, true).background { tintLayer }
            case .solid: content.background { solidLayer }
            }
        }
    }

    private var frostLayer: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).opacity(VortXGlass.frostOpacity)
            Rectangle().fill(VortXGlass.fill(min(fillAlpha, VortXGlass.normalTint)))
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

/// Preserve outside-tap handling without laying a dark rectangle over the whole screen.
struct VortXModalShield: View {
    @GlassDeviceTier private var tier
    var body: some View {
        (tier == .solid ? Color.black.opacity(0.75) : Color.clear).contentShape(Rectangle())
    }
}

/// Standalone pages and modal forms use the profile canvas. A nested panel
/// can instead rely on its existing glass ancestor.
struct VortXPageCanvas: View {
    @Environment(\.hasGlassAncestor) private var onGlass
    var body: some View {
        if !onGlass { Theme.Palette.canvas.ignoresSafeArea() }
    }
}

/// tvOS supplies a light focus plate even for plain text fields. Keep the
/// prompt and the value together when moving focus with the remote.
struct VortXDialogField: View {
    let title: LocalizedStringKey
    @Binding var text: String
    var secure = false
    #if os(tvOS)
    @FocusState private var focused: Bool
    #endif

    private var ink: Color {
        #if os(tvOS)
        focused ? .black : .white
        #else
        .white
        #endif
    }

    var body: some View {
        let prompt = Text(title).foregroundColor(ink)
        Group {
            if secure {
                SecureField(title, text: $text, prompt: prompt)
            } else {
                TextField(title, text: $text, prompt: prompt)
            }
        }
        .textFieldStyle(.plain)
        .foregroundStyle(ink)
        #if os(tvOS)
        .focused($focused)
        #endif
    }
}

/// A sheet owns its background. Keep the current profile's canvas through the
/// safe areas even on systems without presentationBackground, and tint controls locally.
private struct VortXDialogSurface: ViewModifier {
    @ObservedObject private var theme = ThemeManager.shared
    func body(content: Content) -> some View {
        let pane = content
            .environment(\.hasGlassAncestor, false)
            .environment(\.onDialogSurface, true)
            .foregroundStyle(Theme.Palette.textPrimary)
            #if !os(tvOS)
            .scrollContentBackground(.hidden)
            #endif
            .background(Theme.Palette.canvas.ignoresSafeArea())
        if #available(iOS 16.4, macOS 13.3, tvOS 16.4, *) {
            pane.presentationBackground(Theme.Palette.canvas)
        } else {
            pane
        }
    }
}

extension View {
    func vortxDialogSurface() -> some View { modifier(VortXDialogSurface()) }
}

private struct VortXGlassControlModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var cap: VortXGlassTier = .liquid
    let active: Bool
    let shadow: VortXGlass.Shadow
    var idleTint: Double? = nil
    @ObservedObject private var theme = ThemeManager.shared
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        let selection = tint ?? Theme.Palette.accent
        return content.vortxGlassInk(!active)
            .modifier(VortXGlassModifier(shape: shape, fillAlpha: active ? VortXGlass.chipSelectedAlpha : VortXGlass.controlLiquidTintAlpha,
                                         highlightTop: 0.18, shadow: shadow, role: .chrome,
                                         interactive: enabled, cap: cap,
                                         faceTint: active ? VortXGlass.selectedFace(selection)
                                                          : idleTint.map { Theme.Palette.accent.opacity($0) },
                                         selectedFace: active))
            .overlay {
                if active {
                    shape.strokeBorder(tint ?? Theme.Palette.accent, lineWidth: 2)
                        .clipShape(shape)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
    }
}

extension View {
    /// Protect the ink locally over bright footage without an opaque label plate.
    func vortxGlassInk(_ enabled: Bool = true) -> some View {
        shadow(color: .black.opacity(enabled ? VortXGlass.inkShadowAlpha : 0), radius: 1)
            .shadow(color: .black.opacity(enabled ? 0.70 : 0), radius: 2, y: 1)
    }

    /// Extra protection only in the bounds of floating controls that cross bright artwork.
    func vortxNavigationGlass<S: InsettableShape>(in shape: S, shadow: VortXGlass.Shadow = .bar) -> some View {
        background { shape.fill(Color.black.opacity(0.38)).allowsHitTesting(false) }
            .modifier(VortXGlassModifier(shape: shape, fillAlpha: VortXGlass.navigationTint,
                                         highlightTop: 0.18, shadow: shadow, role: .chrome,
                                         faceTint: Theme.Palette.accent.opacity(VortXGlass.navigationTint)))
    }

    /// Match standalone toolbar actions to the main navigation capsule over the same artwork.
    func vortxNavigationDisc() -> some View {
        foregroundStyle(.white)
            .vortxGlassInk()
            .vortxNavigationGlass(in: Circle(), shadow: .disc)
            .contentShape(Circle())
    }

    /// Keep recovery instructions readable even when playback stops on a white frame.
    func vortxPlaybackFailurePanel(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            shape.fill(Color.black.opacity(0.86))
                .overlay { shape.fill(Theme.Palette.accent.opacity(VortXGlass.normalTint)) }
                .allowsHitTesting(false)
        }
        .vortxGlassPanel(in: shape)
    }

    /// Give the countdown and title their own frosted face over bright credit sequences.
    func vortxUpNextPanel(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background { shape.fill(Color.black.opacity(0.54)).allowsHitTesting(false) }
            .modifier(VortXGlassModifier(shape: shape, fillAlpha: VortXGlass.navigationTint,
                                         highlightTop: 0.18, shadow: .card, role: .panel,
                                         faceTint: Theme.Palette.accent.opacity(VortXGlass.navigationTint)))
    }

    /// Source lists can include hundreds of rows. Keep the frosted edge and profile colour
    /// without scheduling an interactive material or a drop shadow for every result.
    @ViewBuilder func vortxSourceGlass<S: InsettableShape>(in shape: S, selected: Bool = false,
                                                           shadow: VortXGlass.Shadow = .flat, forceOpaque: Bool = false) -> some View {
        #if os(tvOS)
        vortxTVArtwork(in: shape, shadow: shadow, forceOpaque: forceOpaque, selected: selected).contentShape(shape)
        #else
        modifier(VortXGlassModifier(shape: shape, fillAlpha: VortXGlass.sourceTint,
                                    highlightTop: 0.18, shadow: shadow, hugsTightly: true,
                                    forceOpaque: forceOpaque, role: .content,
                                    faceTint: selected ? VortXGlass.selectedFace(Theme.Palette.accent)
                                                       : Theme.Palette.accent.opacity(VortXGlass.sourceTint),
                                    selectedFace: selected))
            .contentShape(shape)
        #endif
    }

    func vortxGlassControl<S: InsettableShape>(in shape: S, active: Bool = false,
                                              shadow: VortXGlass.Shadow = .disc, idleTint: Double? = nil) -> some View {
        modifier(VortXGlassControlModifier(shape: shape, active: active, shadow: shadow, idleTint: idleTint))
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
    /// Inline rows, compact controls and Cinema cards share the same clear face.
    /// A stronger requested face uses the existing material layer, keeping one colour pass.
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
            tone: tone,
            faceTint: fillAlpha > VortXGlass.normalTint ? tint.opacity(fillAlpha) : nil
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
        // Opacity is deliberately identical across roles and must never identify a badge.
        modifier(VortXGlassModifier(shape: shape, fillAlpha: fillAlpha, highlightTop: highlight,
                                    shadow: shadow, materialOpacity: materialOpacity,
                                    role: role, tone: tone))
    }

    /// Selection stays visible independently of hover and keyboard focus.
    @ViewBuilder func vortxGlassActive<S: InsettableShape>(
        _ active: Bool,
        tint: Color = Theme.Palette.accent,
        in shape: S
    ) -> some View {
        background {
            if active {
                shape.fill(VortXGlass.selectedFace(tint))
                    .shadow(color: .black.opacity(0.32), radius: 4, y: 2)
                    .allowsHitTesting(false)
            }
        }
            .overlay { if active { shape.strokeBorder(tint, lineWidth: 1.5).allowsHitTesting(false) } }
    }

    /// Keep the selected fill. Unselected controls and source rows share a dark, tinted face.
    func vortxTVArtwork<S: InsettableShape>(in shape: S, focused: Bool = false,
                                           shadow: VortXGlass.Shadow = .flat, forceOpaque: Bool = false,
                                           role: VortXGlassRole = .content, selected: Bool = false) -> some View {
        modifier(VortXGlassModifier(shape: shape, fillAlpha: VortXGlass.sourceTint,
                                    highlightTop: focused ? 0.22 : 0.18, shadow: shadow,
                                    forceOpaque: forceOpaque,
                                    opaqueTVFill: focused ? Theme.Palette.surface2 : Theme.Palette.surface1,
                                    role: role, cap: .tint,
                                    faceTint: selected ? VortXGlass.selectedFace(Theme.Palette.accent) : nil,
                                    selectedFace: selected, tvArtwork: !selected))
    }

    @ViewBuilder func vortxTVChip(selected: Bool, tint: Color) -> some View {
        let shape = Capsule(style: .continuous)
        if selected {
            modifier(VortXGlassControlModifier(shape: shape, tint: tint, cap: .tint,
                                              active: true, shadow: .disc))
        } else {
            vortxTVArtwork(in: shape, shadow: .disc, role: .chrome).contentShape(shape)
        }
    }

    #if os(tvOS)
    func vortxSourceCaption() -> some View {
        foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, Theme.Space.sm)
            .padding(.vertical, Theme.Space.xs)
            .vortxTVArtwork(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
    #endif

    #if os(iOS)
    /// The menu host supplies interaction. Stay within the chip edge on Liquid Glass systems.
    func vortxMenuChip(selected: Bool, tint: Color) -> some View {
        modifier(VortXGlassControlModifier(shape: Capsule(style: .continuous), tint: tint, cap: .frost,
                                          active: selected, shadow: .disc))
    }
    #endif

    /// Reuse the same face as the source menus. Keep custom selection colors and draw one rim.
    func vortxGlassChip(selected: Bool, tint: Color = Theme.Palette.accent) -> some View {
        #if os(tvOS)
        vortxTVChip(selected: selected, tint: tint)
        #else
        modifier(VortXGlassControlModifier(shape: Capsule(style: .continuous), tint: tint,
                                          active: selected, shadow: .disc))
        #endif
    }

    /// A list-row / stream-row glass fill that renders BELOW the caller's ember focus / selection ring and
    /// scale (RowFocusStyle applies those on top). `focused` lifts the fill alpha so the row brightens on
    /// focus the way the old surface1 -> surface2 step did. Uses a `flat` (near-zero) shadow because
    /// RowFocusStyle owns the focus lift shadow, so the two never fight.
    @ViewBuilder func vortxGlassRow(focused: Bool, source: Bool = false) -> some View {
        #if os(tvOS)
        if source {
            vortxTVArtwork(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
                           focused: focused, role: .content)
        } else {
            standardGlassRow(focused: focused, source: false)
        }
        #else
        standardGlassRow(focused: focused, source: source)
        #endif
    }

    private func standardGlassRow(focused: Bool, source: Bool) -> some View {
        modifier(VortXGlassModifier(
            shape: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
            fillAlpha: focused ? VortXGlass.rowFocusFillAlpha : VortXGlass.cardFillAlpha,
            highlightTop: 0.14,
            shadow: .flat,
            opaqueTVFill: focused ? Theme.Palette.surface2 : Theme.Palette.surface1,
            role: .content,
            faceTint: source ? Theme.Palette.accent.opacity(VortXGlass.sourceTint) : nil
        ))
    }

    /// Small icon controls use the same face as menu buttons.
    func vortxGlassDisc<S: InsettableShape>(in shape: S = Circle()) -> some View {
        modifier(VortXGlassControlModifier(shape: shape, active: false, shadow: .disc))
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

    /// A separate face keeps the same neutral shade across bright frames and profile accents.
    func vortxPlayerPanel<S: InsettableShape>(in shape: S, dockedTo edge: Edge? = nil) -> some View {
        modifier(VortXGlassModifier(shape: shape, fillAlpha: VortXGlass.playerPanelShade, highlightTop: 0.14,
                                    shadow: edge.map { VortXGlass.Shadow.panelDocked($0) } ?? .panel,
                                    role: .panel, tone: .scrim,
                                    faceTint: Color.black.opacity(VortXGlass.playerPanelShade)))
    }

    /// General panels outside playback keep the normal profile tint.
    func vortxGlassPanel<S: InsettableShape>(in shape: S, dockedTo edge: Edge? = nil) -> some View {
        vortxGlass(in: shape, fillAlpha: VortXGlass.panelFillAlpha,
                   shadow: edge.map { VortXGlass.Shadow.panelDocked($0) } ?? .panel,
                   tone: .scrim, role: .panel)
    }

    @ViewBuilder func vortxPartyChatPanel(active: Bool = true) -> some View {
        if active {
            self.environment(\.onPartyChatSurface, true)
                .modifier(VortXGlassModifier(shape: RoundedRectangle(cornerRadius: 24, style: .continuous),
                                             fillAlpha: VortXGlass.panelFillAlpha, highlightTop: 0.14,
                                             shadow: .panel, role: .panel, tone: .scrim, partyChat: true))
        } else {
            self
        }
    }

    /// A full-width, edge-flush strip (banner / edge bar): top-highlight only, minimal inward shadow.
    func vortxGlassStrip(edge: Edge) -> some View {
        modifier(VortXGlassStripModifier(edge: edge, fillAlpha: VortXGlass.barFillAlpha))
    }

    /// A filled action with the same hit region as its visible face.
    func vortxGlassProminent<S: InsettableShape>(in shape: S, tint: Color = Theme.Palette.accent) -> some View {
        modifier(VortXGlassProminentModifier(shape: shape, tint: tint))
            .contentShape(shape)
    }

    /// The settings-card composite: profile-tinted card glass with the settings padding + radius defaults, so a
    /// settings surface is one modifier instead of a hand-rolled fill + padding each time. See `SettingsCard`
    /// for the container view.
    func vortxSettingsCard() -> some View {
        modifier(VortXGlassModifier(
            shape: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
            fillAlpha: VortXGlass.cardFillAlpha,
            highlightTop: 0.14,
            shadow: .card,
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
