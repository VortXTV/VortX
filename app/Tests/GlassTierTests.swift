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

    /// Renders a real bar preset over a black and a white backdrop. Effects Off must give an opaque face
    /// (the same pixel over both) and no shadow (the band under the shape stays exactly the backdrop).
    private static func renderProbe(expectSolid: Bool) {
        func render(_ backdrop: Color) -> NSBitmapImageRep? {
            let view = ZStack {
                backdrop
                Color.clear.frame(width: 120, height: 48)
                    .vortxGlassPanel(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .frame(width: 240, height: 160)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            guard let image = renderer.cgImage else { return nil }
            return NSBitmapImageRep(cgImage: image)
        }
        guard let dark = render(.black), let bright = render(.white) else { return check(false, "render failed") }
        func sample(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
            guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return [] }
            return [colour.redComponent, colour.greenComponent, colour.blueComponent].map { Int(($0 * 255).rounded()) }
        }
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

    private static func check(_ condition: Bool, _ message: String) {
        if !condition { failures.append(message) }
    }
}
