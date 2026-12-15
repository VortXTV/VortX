import AppKit
import Foundation
import SwiftUI

// The Apple glass tier gate: which tier each setting, accessibility state and device class gets, which
// tier each role may reach, and source contracts that the Solid and Liquid paths stay as cheap and as
// plain as the gate promises. Compiled with the production sources by scripts/test-glass-tier.sh.
// `--render off` renders a real preset with Effects Off; `--render on` is the control that proves the
// probe sees a shadow when one is drawn.

@main
@MainActor
enum GlassTierTests {
    private static var failures: [String] = []

    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let index = arguments.firstIndex(of: "--render"), index + 1 < arguments.count {
            renderProbe(expectSolid: arguments[index + 1] == "off")
        } else {
            let root = URL(fileURLWithPath: arguments.first ?? FileManager.default.currentDirectoryPath)
            deviceTiers()
            hardwareClasses()
            roleCaps()
            liquidTints()
            tintFills()
            ownedShadows()
            sourceContracts(root: root)
        }
        if failures.isEmpty {
            print("ok: glass tier gate \(arguments.contains("--render") ? "render probe" : "behaviour and source contracts")")
        } else {
            failures.forEach { print("FAIL: \($0)") }
            exit(1)
        }
    }

    // MARK: Behaviour

    private static func tier(glass choice: String = VisualEffects.auto, reduced: Bool = false, rt: Bool = false,
                             ic: Bool = false, _ hardware: VortXGlassHardware, liquidOS: Bool = true) -> VortXGlassTier {
        VortXGlassGate.deviceTier(glassChoice: choice, reducedForAuto: reduced, reduceTransparency: rt,
                                  increaseContrast: ic, hardware: hardware, liquidOS: liquidOS)
    }

    private static func deviceTiers() {
        let every: [VortXGlassHardware] = [.constrained, .frostOnly, .intelMac, .liquidCapable]
        for hardware in every {
            for liquidOS in [false, true] {
                check(tier(glass: "off", hardware, liquidOS: liquidOS) == .solid, "Effects Off is Solid on \(hardware)")
                check(tier(rt: true, hardware, liquidOS: liquidOS) == .solid, "Reduce Transparency is Solid on \(hardware)")
                check(tier(glass: "on", rt: true, hardware, liquidOS: liquidOS) == .solid, "Reduce Transparency beats Glass On on \(hardware)")
                check(tier(ic: true, hardware, liquidOS: liquidOS) == .solid, "Increase Contrast is Solid on \(hardware)")
                check(tier(glass: "on", ic: true, hardware, liquidOS: liquidOS) == .solid, "Increase Contrast beats Glass On on \(hardware)")
                check(tier(reduced: true, hardware, liquidOS: liquidOS) == .solid, "reduced Auto is Solid on \(hardware)")
            }
        }
        check(tier(.liquidCapable) == .liquid, "Auto on capable hardware with OS 26 is Liquid")
        check(tier(.liquidCapable, liquidOS: false) == .frost, "capable hardware below OS 26 keeps the material Frost")
        check(tier(glass: "on", .liquidCapable) == .liquid, "Glass On on capable hardware is Liquid")
        check(tier(.frostOnly) == .frost, "Apple TV 4K (1st generation) stays at Frost on OS 26")
        check(tier(glass: "on", .frostOnly) == .frost, "Glass On does not lift Apple TV 4K (1st generation) to Liquid")
        check(tier(glass: "on", .constrained) == .tint, "Glass On on a constrained device is Tint, never a live blur")
        check(tier(.constrained) == .tint, "Auto with Performance forced full on a constrained device is still Tint")
        check(tier(.intelMac) == .frost, "an Intel Mac on Auto stays at Frost")
        check(tier(glass: "on", .intelMac) == .liquid, "an Intel Mac reaches Liquid only with Glass On")
        check(tier(glass: "on", .intelMac, liquidOS: false) == .frost, "an Intel Mac below macOS 26 stays at Frost")
    }

    private static func hardwareClasses() {
        let cases: [(String?, Bool, VortXGlassHardware)] = [
            ("AppleTV5,3", false, .constrained), ("AppleTV6,2", false, .frostOnly),
            ("AppleTV11,1", false, .liquidCapable), ("AppleTV14,1", false, .liquidCapable),
            ("AppleTV14,1", true, .constrained), (nil, false, .frostOnly), ("", false, .frostOnly),
            ("iPhone17,1", false, .frostOnly), ("AppleTVX,1", false, .frostOnly),
        ]
        for (model, constrained, expected) in cases {
            let actual = VortXGlassGate.hardware(tvModelIdentifier: model, constrained: constrained)
            check(actual == expected, "model \(model ?? "nil") constrained \(constrained) is \(actual), expected \(expected)")
        }
        #if os(macOS) && arch(arm64)
        check(VortXGlassGate.currentHardware == .liquidCapable, "an Apple silicon Mac is liquid capable")
        #endif
    }

    private static func roleCaps() {
        check(VortXGlassGate.roleCap(.chrome) == .liquid && VortXGlassGate.roleCap(.primaryAction) == .liquid,
              "floating chrome and the primary action may reach Liquid")
        for role in [VortXGlassRole.panel, .toast, .field, .content, .badge, .strip] {
            check(VortXGlassGate.roleCap(role) == .frost, "\(role) is capped at Frost")
        }
        for device in VortXGlassTier.allCases {
            for role in VortXGlassRole.allCases {
                let tight = VortXGlassGate.effective(device: device, role: role, hugsTightly: true)
                check(tight <= .frost, "a tight surface never reaches Liquid (\(device), \(role))")
                let loose = VortXGlassGate.effective(device: device, role: role, hugsTightly: false)
                check(loose == min(device, VortXGlassGate.roleCap(role)), "effective tier is the minimum (\(device), \(role))")
            }
            // A surface that has not named its role (the call sites waves A3, A5 and A8 audit) stops at Frost.
            let unassigned = VortXGlassGate.effective(device: device, role: nil, hugsTightly: false)
            check(unassigned == min(device, .frost), "an un-roled surface stops at Frost (\(device) gave \(unassigned))")
        }
        check(VortXGlassGate.roleCap(nil) == .frost, "an un-roled surface is capped at Frost")
    }

    /// Liquid (r2 C10): the system glass is always tinted with the scrim, never below the floor for the ink
    /// the surface carries, whatever tone or alpha the caller declared. Checked as fill-alone contrast over a
    /// pure white backdrop with the real Apple colours.
    private static func liquidTints() {
        for ink in VortXGlass.Ink.allCases {
            for declared in [0.0, 0.28, 0.50, 0.55, 0.62] {
                let alpha = VortXGlass.liquidTintAlpha(declared, ink: ink)
                let ratio = contrast(ink: inkRGB(ink), over: composite([(scrimRGB, alpha)]))
                check(ratio >= 4.5, "Liquid \(ink) ink at declared \(declared) gets \(alpha), \(String(format: "%.2f", ratio)):1 over white")
            }
            check(VortXGlass.liquidTintAlpha(0.95, ink: ink) == 0.95, "a heavier role alpha is kept on Liquid (\(ink))")
        }
        check(VortXGlass.liquidTintAlpha(0, ink: .secondary) >= 0.7813,
              "Apple secondary ink (#BCB1A1) takes its own floor, not the 0.70 that #D4CFC1 needs")
        for role in [nil] + VortXGlassRole.allCases.map(Optional.some) {
            if VortXGlassGate.roleCap(role) == .liquid {
                check(VortXGlassGate.overMedia(role), "every role that reaches Liquid is treated as over media (\(String(describing: role)))")
            }
        }
        check(VortXGlassGate.defaultInk(nil) == .secondary && VortXGlassGate.defaultInk(.chrome) == .secondary,
              "a surface whose ink is unknown is held to the secondary-ink floor")

        // The profile control: neutral scrim at the secondary floor; an active control adds the selection wash
        // inside the glass and carries primary ink, which must still clear 4.5:1 under every accent.
        let control = VortXGlass.controlLiquidTintAlpha
        check(contrast(ink: inkRGB(.secondary), over: composite([(scrimRGB, control)])) >= 4.5,
              "a resting control's secondary ink clears 4.5:1 on Liquid")
        for accent in ThemeManager.accents {
            let wash = (rgb(accent.base), VortXGlass.controlSelectedWashAlpha)
            let ratio = contrast(ink: inkRGB(.primary), over: composite([(scrimRGB, control), wash]))
            check(ratio >= 4.5, "an active control's primary ink clears 4.5:1 under the \(accent.id) wash (\(String(format: "%.2f", ratio)):1)")
        }
    }

    /// Tint (T1, constrained devices with Glass On): no blur sits under the fill, so a surface that can float
    /// over media takes the scrim at no less than the r2 4.3 T1 alpha for its ink (glyph 0.62, label 0.66,
    /// text 0.74, bar 0.76) and clears 4.5:1 over white with Apple's real inks. Surfaces on VortX's own
    /// canvas keep the tone and alpha they declare.
    private static func tintFills() {
        let spec: [VortXGlass.Ink: Double] = [.glyph: 0.62, .primary: 0.66, .secondary: 0.74]
        for role in [nil] + VortXGlassRole.allCases.map(Optional.some) {
            let name = role.map(\.rawValue) ?? "un-roled"
            for ink in VortXGlass.Ink.allCases {
                for tone in [VortXGlass.Tone.lift, .scrim] {
                    for declared in [0.20, 0.50, 0.55, 0.62, 0.66] {
                        let face = VortXGlass.tintFill(declared, tone: tone, role: role, ink: ink)
                        guard VortXGlassGate.overMedia(role) else {
                            check(face.alpha == declared && face.tone == tone, "\(name) on VortX's canvas keeps its own Tint fill")
                            continue
                        }
                        let ratio = contrast(ink: inkRGB(ink), over: composite([(scrimRGB, face.alpha)]))
                        check(face.tone == .scrim, "\(name) takes the scrim on Tint (declared \(tone))")
                        check(face.alpha >= spec[ink] ?? 1, "\(name) \(ink) ink on Tint is at least the T1 alpha (got \(face.alpha))")
                        check(!VortXGlassGate.isBar(role) || face.alpha >= 0.76, "\(name) is a bar, so at least 0.76 on Tint")
                        check(ratio >= 4.5, "\(name) \(ink) ink on Tint clears 4.5:1 over white (\(String(format: "%.2f", ratio)):1)")
                    }
                }
            }
        }
        // The player overlays on Apple TV HD: un-roled vortxGlass at the bar alpha with the default lift tone.
        let overlay = VortXGlass.tintFill(VortXGlass.barFillAlpha, tone: .lift, role: nil)
        check(overlay.tone == .scrim && overlay.alpha >= 0.76, "an un-roled player overlay is a scrim of at least 0.76 on Tint")
        check(VortXGlass.tintAlphaFloor(.secondary) >= 0.8225,
              "Apple secondary ink (#BCB1A1) keeps the T1 text margin (5.24:1) the spec gives #D4CFC1 at 0.74")

        // The profile control on Tint: neutral scrim at the text alpha, accent only as the selection wash.
        let control = VortXGlass.controlTintAlpha
        check(contrast(ink: inkRGB(.secondary), over: composite([(scrimRGB, control)])) >= 4.5,
              "a resting control's secondary ink clears 4.5:1 on Tint")
        for accent in ThemeManager.accents {
            let ratio = contrast(ink: inkRGB(.primary),
                                 over: composite([(scrimRGB, control), (rgb(accent.base), VortXGlass.controlSelectedWashAlpha)]))
            check(ratio >= 4.5, "an active control's primary ink clears 4.5:1 on Tint under the \(accent.id) wash")
        }
    }

    /// r2 L6 and 2.4: VortX draws a shadow or glow of its own only on the tiers whose shadow layer is ours.
    /// Frost and Tint use our tokens; Liquid owns the shadow at the shared glass layer (no double shadows);
    /// Solid (Effects Off, Reduce Transparency, Increase Contrast) draws none.
    private static func ownedShadows() {
        check(!VortXGlassGate.ownsShadow(.solid), "Solid draws no shadow of ours")
        check(VortXGlassGate.ownsShadow(.tint), "Tint keeps our shadow tokens")
        check(VortXGlassGate.ownsShadow(.frost), "Frost keeps our shadow tokens")
        check(!VortXGlassGate.ownsShadow(.liquid), "Liquid owns the shadow at the shared glass layer")
    }

    // MARK: Contrast (WCAG, sRGB)

    private static let scrimRGB = [VortXGlass.scrimRGB.r, VortXGlass.scrimRGB.g, VortXGlass.scrimRGB.b]

    private static func rgb(_ color: Color) -> [Double] {
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return [1, 1, 1] }
        return [Double(srgb.redComponent), Double(srgb.greenComponent), Double(srgb.blueComponent)]
    }

    private static func inkRGB(_ ink: VortXGlass.Ink) -> [Double] {
        switch ink {
        case .glyph: return [1, 1, 1]
        case .primary: return rgb(Theme.Palette.textPrimary)
        case .secondary: return rgb(Theme.Palette.textSecondary)
        }
    }

    /// Layers (colour, alpha) composited in order over pure white.
    private static func composite(_ layers: [([Double], Double)]) -> [Double] {
        layers.reduce([1, 1, 1]) { below, layer in zip(layer.0, below).map { layer.1 * $0 + (1 - layer.1) * $1 } }
    }

    private static func contrast(ink: [Double], over backdrop: [Double]) -> Double {
        func luminance(_ c: [Double]) -> Double {
            let l = c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        let (a, b) = (luminance(ink), luminance(backdrop))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    // MARK: Source contracts

    private static func sourceContracts(root: URL) {
        guard let glass = try? String(contentsOf: root.appendingPathComponent("app/SourcesShared/GlassStyle.swift"), encoding: .utf8),
              let manager = try? String(contentsOf: root.appendingPathComponent("app/SourcesShared/ThemeManager.swift"), encoding: .utf8),
              let theme = try? String(contentsOf: root.appendingPathComponent("app/SourcesShared/Theme.swift"), encoding: .utf8) else {
            return check(false, "production glass sources are unreadable")
        }
        let source = glass + "\n" + theme
        let solid = bodies(of: "var solidLayer: some View", in: source)
        let tint = bodies(of: "var tintLayer: some View", in: source)
        let liquid = bodies(of: "func liquidLayer(", in: source)
        check(solid.count >= 5, "every glass modifier has a Solid layer (found \(solid.count))")
        check(liquid.count >= 4, "every Liquid-capable modifier has a Liquid layer (found \(liquid.count))")
        for body in solid {
            for banned in ["compositingGroup", ".shadow(", "Material", "material", "glassEffect", "liquidGlass", "sheen", "GlassEffectContainer"] {
                check(!body.contains(banned), "a Solid layer must not use \(banned)")
            }
        }
        for body in tint {
            for banned in ["compositingGroup", "Material", "material", "glassEffect", "liquidGlass"] {
                check(!body.contains(banned), "a Tint layer must not use \(banned)")
            }
            // r2 4.2/4.3: a Tint fill goes through the over-media rule (scrim at the T1 alpha), never the
            // caller's tone and role alpha as they stand.
            if body.contains("VortXGlass.fill(") {
                check(body.contains("VortXGlass.tintFill(")
                        || (body.contains("tone: .scrim") && body.range(of: "TintAlpha", options: .caseInsensitive) != nil),
                      "a Tint layer takes the scrim at the T1 alpha for over-media roles")
            }
        }
        for body in liquid {
            check(body.contains("VortXGlass.liquidGlass(") || body.contains(".glassEffect("), "a Liquid layer applies the system glass")
            for banned in ["strokeBorder", "compositingGroup", ".shadow(", "sheen", "highlight(", "shape.fill(VortXGlass.fill("] {
                check(!body.contains(banned), "a Liquid layer must not add our own \(banned)")
            }
            // r2 C10: the system glass over media carries the scrim at the ink floor. Only the primary action
            // tints it with the accent (its onAccent ink is measured against the accent itself).
            let accentPrimary = body.contains("glassTint: tint)")
            check(accentPrimary || (body.contains("tone: .scrim") && body.range(of: "liquidTint", options: .caseInsensitive) != nil),
                  "a Liquid layer tints the system glass with the scrim at the ink floor")
            check(!body.contains("tone: tone") && !body.contains("tone: .lift") && !body.contains(".glassEffect(.regular, in:"),
                  "a Liquid layer never takes a lift or untinted system glass")
        }
        let system = bodies(of: "static func liquidGlass<", in: glass)
        check(system.count == 1, "one shared system-glass helper")
        for body in system {
            check(body.components(separatedBy: ".shadow(").count == 2 && body.contains("#if os(macOS)"),
                  "Mac controls share a single surface shadow")
            check(body.contains(".environment(\\.colorScheme, .dark)"), "the system glass is always dark")
            check(body.contains("#available(iOS 26.0, tvOS 26.0, macOS 26.0, *)"), "the system glass is OS 26 only")
        }
        check(!glass.contains("static func blurLayer"), "the old always-glass blur layer is gone")
        let eligibility = bodies(of: "struct GlassEligibility: DynamicProperty", in: theme)
        check(eligibility.first?.contains("contrast != .increased") == true, "the native bars go opaque under Increase Contrast")
        let canvas = bodies(of: "struct VortXProfileGlassCanvas: View", in: glass)
        check(canvas.first?.contains("VisualEffects.glass(stored: glassChoice, reduced: VisualEffects.reducedForAuto)") == true,
              "Effects Off removes the profile atmosphere")
        check(!glass.contains("liquidFillScale"), "no VortX fill is stacked over the system glass")
        unassignedGlassStopsAtFrost(root: root, glass: glass)
        check(manager.contains("var focusRing: Color { imported?.focusRing ?? option.bright }"),
              "the focus ring uses the imported colour or the built-in bright accent")
        buttonStyleShadows(theme: theme, glass: glass)
    }

    /// The shared button styles that wrap a glass preset add their own glow. They read the preset's tier and
    /// create a shadow only through `glassOwnedShadow` with `ownsShadow` of that tier, so Effects Off, Reduce
    /// Transparency and Increase Contrast leave no shadow and Liquid keeps its shadow inside the shared glass helper.
    /// Where the primary action's focus glow is not drawn, its focus shows as the outline instead.
    private static func buttonStyleShadows(theme: String, glass: String) {
        let styles: [(name: String, marker: String, preset: String, tier: String)] = [
            ("PrimaryActionStyle", "private struct PrimaryActionContent: View", ".vortxGlassProminent(",
             "VortXGlassGate.effective(device: deviceTier, role: .primaryAction, hugsTightly: false)"),
            ("HeroPlayButtonStyle", "struct HeroPlayButtonStyle: ButtonStyle", ".vortxGlassProminent(",
             "VortXGlassGate.effective(device: deviceTier, role: .primaryAction, hugsTightly: false)"),
            ("RowFocusStyle", "private struct RowFocusContent: View", ".vortxGlassRow(",
             "VortXGlassGate.effective(device: deviceTier, role: .content, hugsTightly: false)"),
            ("CircleIconButtonStyle", "struct CircleIconButtonStyle: ButtonStyle", "",
             "VortXGlassGate.effective(device: deviceTier, role: nil, hugsTightly: true)"),
        ]
        for style in styles {
            guard let body = bodies(of: style.marker, in: theme).first else {
                check(false, "\(style.name) is readable"); continue
            }
            check(style.preset.isEmpty || body.contains(style.preset), "\(style.name) wraps its glass preset")
            check(!body.contains(".shadow("), "\(style.name) creates no shadow of its own outside glassOwnedShadow")
            check(body.contains("@GlassDeviceTier private var deviceTier") && body.contains(style.tier),
                  "\(style.name) reads its preset's tier")
            check(body.contains(".glassOwnedShadow(") && body.contains("VortXGlassGate.ownsShadow("),
                  "\(style.name) draws its glow only where VortX owns the shadow")
        }
        // The presets the styles mirror: the row is content and the disc is an un-roled tight surface.
        let row = bodies(of: "func vortxGlassRow(focused: Bool)", in: glass).first ?? ""
        check(row.contains("role: .content") && !row.contains("hugsTightly"), "vortxGlassRow is a content surface")
        let disc = bodies(of: "func vortxGlassDisc<", in: glass).first ?? ""
        check(disc.contains("hugsTightly: true") && !disc.contains("role:"), "vortxGlassDisc is an un-roled tight surface")
        let discLabel = bodies(of: "struct CircleIconDisc: View", in: theme).first ?? ""
        check(discLabel.contains(".vortxGlassDisc("), "CircleIconButtonStyle's label is the disc preset")

        let helper = bodies(of: "func glassOwnedShadow(", in: theme).first ?? ""
        check(helper.contains("if drawn") && helper.contains("shadow(color:"), "glassOwnedShadow creates the shadow only when drawn")
        let primary = bodies(of: "private struct PrimaryActionContent: View", in: theme).first ?? ""
        check(primary.contains("GlassFocusOutline(") && primary.contains("if !ownsShadow"),
              "the primary action shows its focus as the outline where its glow is not drawn")
        let outline = bodies(of: "struct GlassFocusOutline: View", in: theme).first ?? ""
        check(outline.contains(".strokeBorder(ThemeManager.shared.focusRing, lineWidth: width)")
              && outline.contains("let width: CGFloat = increaseContrast ? 3 : 2")
              && outline.contains("let reach = Self.gap + width") && outline.contains(".padding(-reach)"),
              "the focus ring stays outside the shape at 2pt, or 3pt under Increase Contrast")
    }

    /// Only a surface that names a Liquid-capable role reaches the system glass. `vortxGlass` and the shared
    /// modifier default to no role, which the gate caps at Frost, and every call site that does name a role
    /// names it as a literal case, so a reader (and this test) can see which ones reach Liquid.
    private static func unassignedGlassStopsAtFrost(root: URL, glass: String) {
        let preset = bodies(of: "func vortxGlass<S: InsettableShape>(", in: glass).first ?? ""
        let signature = glass.range(of: "func vortxGlass<S: InsettableShape>(").map {
            String(glass[$0.lowerBound...].prefix { $0 != "{" })
        } ?? ""
        check(signature.contains("role: VortXGlassRole? = nil"), "vortxGlass defaults to no role (capped at Frost)")
        check(!preset.isEmpty, "the vortxGlass preset is readable")
        let modifier = bodies(of: "private struct VortXGlassModifier<", in: glass).first ?? ""
        check(modifier.contains("var role: VortXGlassRole? = nil"), "the shared glass modifier defaults to no role")

        var calls = 0
        var liquid: [String] = []
        for file in appSources(root: root) {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else {
                check(false, "\(file.lastPathComponent) is unreadable")
                continue
            }
            for arguments in callArguments(of: ".vortxGlass(", in: source) {
                calls += 1
                guard let label = arguments.range(of: "role:") else { continue }
                let value = arguments[label.upperBound...].drop { $0 == " " }
                let name = String(value.prefix { $0 == "." || $0.isLetter })
                check(name.hasPrefix(".") && name.count > 1,
                      "\(file.lastPathComponent): a vortxGlass role is a literal case, not \(value.prefix(24))")
                if let role = VortXGlassRole(rawValue: String(name.dropFirst())), VortXGlassGate.roleCap(role) == .liquid {
                    liquid.append("\(file.lastPathComponent) \(name)")
                }
            }
        }
        check(calls >= 20, "the call-site scan sees the app's vortxGlass calls (found \(calls))")
        if !liquid.isEmpty { print("vortxGlass calls that may reach Liquid: \(liquid.joined(separator: ", "))") }
    }

    /// Every tracked app Swift source outside app/Tests and the git-ignored app/build.
    private static func appSources(root: URL) -> [URL] {
        let app = root.appendingPathComponent("app")
        guard let walker = FileManager.default.enumerator(at: app, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var files: [URL] = []
        for case let url as URL in walker {
            let relative = url.path.dropFirst(app.path.count + 1)
            if relative == "build" || relative == "Tests" { walker.skipDescendants(); continue }
            if url.pathExtension == "swift" { files.append(url) }
        }
        return files
    }

    /// The text between the parentheses of every call that starts with `marker` (which ends in "(").
    private static func callArguments(of marker: String, in source: String) -> [String] {
        var found: [String] = []
        var cursor = source.startIndex
        while let start = source.range(of: marker, range: cursor..<source.endIndex) {
            var depth = 1
            var index = start.upperBound
            while index < source.endIndex, depth > 0 {
                if source[index] == "(" { depth += 1 }
                if source[index] == ")" { depth -= 1 }
                index = source.index(after: index)
            }
            found.append(String(source[start.upperBound..<source.index(before: index)]))
            cursor = start.upperBound
        }
        return found
    }

    /// Every brace-delimited body that follows `marker`.
    private static func bodies(of marker: String, in source: String) -> [String] {
        var found: [String] = []
        var cursor = source.startIndex
        while let start = source.range(of: marker, range: cursor..<source.endIndex) {
            guard let open = source[start.upperBound...].firstIndex(of: "{") else { break }
            var depth = 0
            var index = open
            while index < source.endIndex {
                if source[index] == "{" { depth += 1 }
                if source[index] == "}" { depth -= 1; if depth == 0 { break } }
                index = source.index(after: index)
            }
            found.append(String(source[open..<min(source.index(after: index), source.endIndex)]))
            cursor = start.upperBound
        }
        return found
    }

    // MARK: Render probe

    private static func renderProbe(expectSolid: Bool) {
        panelProbe(expectSolid: expectSolid)
        heroPlayProbe(expectSolid: expectSolid)
    }

    private static func bitmap<V: View>(_ view: V) -> NSBitmapImageRep? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        guard let image = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image)
    }

    private static func sample(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
        guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return [] }
        return [colour.redComponent, colour.greenComponent, colour.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    /// Renders a real bar preset over a black and a white backdrop. Effects Off must give an opaque face
    /// (the same pixel over both) and no shadow (the band under the shape stays exactly the backdrop).
    private static func panelProbe(expectSolid: Bool) {
        func render(_ backdrop: Color) -> NSBitmapImageRep? {
            bitmap(ZStack {
                backdrop
                Color.clear.frame(width: 120, height: 48)
                    .vortxGlassPanel(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .frame(width: 240, height: 160))
        }
        guard let dark = render(.black), let bright = render(.white) else { return check(false, "render failed") }
        // The shape spans x 60...180, y 56...104. The band 10pt below it is where a drop shadow lands.
        let faceDark = sample(dark, 120, 80), faceBright = sample(bright, 120, 80)
        let belowBright = sample(bright, 120, 114)
        if expectSolid {
            check(faceDark == faceBright, "Effects Off face is opaque (\(faceDark) vs \(faceBright))")
            check(belowBright == [255, 255, 255], "Effects Off draws no shadow (\(belowBright) under the shape)")
        } else {
            check(belowBright != [255, 255, 255], "control: a glass panel does draw its shadow (\(belowBright))")
        }
    }

    /// HeroPlayButtonStyle wraps the prominent preset in its own resting accent glow. Effects Off (Solid)
    /// must leave no shadow under the button: the band under it stays exactly the white backdrop. On Frost
    /// and Tint the glow stays. The control proves the band does catch a glow of that size when one is
    /// drawn. ImageRenderer does not draw the system glass, so a glow around it would only be cast by the
    /// label and the band says nothing on Liquid; there `ownsShadow` and the source contract cover it.
    private static func heroPlayProbe(expectSolid: Bool) {
        let width: CGFloat = 120, margin: CGFloat = 60
        let button = Button(action: {}) { Text("Play") }
            .buttonStyle(HeroPlayButtonStyle())
            .frame(width: width)
            .environmentObject(ThemeManager.shared)
        guard let alone = bitmap(button), alone.pixelsHigh > 8 else { return check(false, "hero Play render failed") }
        let height = CGFloat(alone.pixelsHigh)
        func render<V: View>(_ content: V) -> NSBitmapImageRep? {
            bitmap(ZStack { Color.white; content }.frame(width: width + 2 * margin, height: height + 2 * margin))
        }
        // The button spans y margin...margin + height. The glow (radius 22, y 10) lands in the band below it.
        func band(_ bitmap: NSBitmapImageRep) -> [[Int]] {
            let bottom = Int(margin + height)
            return stride(from: bottom + 3, through: bottom + 24, by: 3).flatMap { y in
                [Int(margin) + 12, Int(margin + width / 2), Int(margin + width) - 12].map { sample(bitmap, $0, y) }
            }
        }
        let white = [255, 255, 255]
        guard let hero = render(button) else { return check(false, "hero Play render failed") }
        let heroBand = band(hero)
        let device = VortXGlassGate.deviceTier(
            glassChoice: UserDefaults.standard.string(forKey: VisualEffects.glassKey),
            reducedForAuto: VisualEffects.reducedForAuto, reduceTransparency: false, increaseContrast: false,
            hardware: VortXGlassGate.currentHardware, liquidOS: VortXGlassGate.liquidOS)
        let tier = VortXGlassGate.effective(device: device, role: .primaryAction, hugsTightly: false)
        if expectSolid {
            check(tier == .solid, "Effects Off puts the hero Play button on Solid (got \(tier))")
            check(heroBand.allSatisfy { $0 == white }, "Effects Off: the hero Play button draws no shadow (\(heroBand.filter { $0 != white }.prefix(3)))")
            return
        }
        let reference = render(Color.clear.frame(width: width, height: height)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.orange)
                .shadow(color: Color.orange.opacity(0.30), radius: 22, y: 10)))
        check(reference.map { band($0).contains { $0 != white } } == true,
              "control: the band under the hero Play button catches a radius 22 glow when one is drawn")
        if tier != .liquid {
            check(heroBand.contains { $0 != white }, "\(tier): the hero Play button keeps its glow")
        }
    }

    private static func check(_ condition: Bool, _ message: String) {
        if !condition { failures.append(message) }
    }
}
