import AppKit
import Foundation
import SwiftUI

// Parity contract between the shared glass tokens (docs/design/glass-tokens.json) and the Apple glass
// constants in GlassStyle.swift and Theme.swift. Compiled with the production sources by
// scripts/test-glass-tokens.sh. It fails when a constant drifts from the shared file.

@main
@MainActor
enum GlassTokensParityTests {
    private static var failures: [String] = []

    static func main() {
        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath)
        guard let data = try? Data(contentsOf: root.appendingPathComponent("docs/design/glass-tokens.json")),
              let tokens = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            print("FAIL: docs/design/glass-tokens.json is unreadable")
            exit(1)
        }
        let apple = object(object(tokens, "platform"), "apple")
        sharedAlphas(tokens, apple)
        colours(tokens, apple)
        rimAndSheen(tokens, apple)
        shadows(tokens, apple)
        radii(tokens)
        liquidTints(tokens, apple)
        legibility(tokens, apple)
        roleCaps(tokens, apple)
        if failures.isEmpty {
            print("ok: Apple glass constants match docs/design/glass-tokens.json")
        } else {
            failures.forEach { print("FAIL: \($0)") }
            exit(1)
        }
    }

    private static func sharedAlphas(_ tokens: [String: Any], _ apple: [String: Any]) {
        let alpha = object(tokens, "alpha")
        let shared: [(String, Double)] = [
            ("bar", VortXGlass.barFillAlpha), ("pill", VortXGlass.pillFillAlpha), ("card", VortXGlass.cardFillAlpha),
            ("rowFocus", VortXGlass.rowFocusFillAlpha), ("panel", VortXGlass.panelFillAlpha),
            ("badge", VortXGlass.badgeFillAlpha), ("field", VortXGlass.fieldFillAlpha),
            ("navigation", VortXGlass.navigationTint), ("source", VortXGlass.sourceTint),
            ("playerControl", VortXGlass.playerControlTint), ("playerPanel", VortXGlass.playerPanelShade),
            ("episodeShade", VortXGlass.episodeShade),
            ("seekRemaining", VortXGlass.seekRemaining), ("seekBuffered", VortXGlass.seekBuffered),
            ("seekSegment", VortXGlass.seekSegment), ("primary", VortXGlass.prominentTintAlpha),
            ("chipSelected", VortXGlass.chipSelectedAlpha), ("partyChat", VortXGlass.partyChatTint),
            ("partyChatControl", VortXGlass.partyChatControlTint),
        ]
        expectKeys(alpha, shared.map(\.0), "shared alpha")
        shared.forEach { equal(number(alpha, $0.0), $0.1, "alpha.\($0.0)") }
        let own = object(apple, "alpha")
        let platform: [(String, Double)] = [
            ("disc", VortXGlass.discFillAlpha), ("prominentTint", VortXGlass.prominentTintAlpha),
            ("cinemaTint", VortXGlass.cinemaTintAlpha), ("active", VortXGlass.activeTintAlpha),
        ]
        expectKeys(own, platform.map(\.0), "Apple alpha")
        platform.forEach { equal(number(own, $0.0), $0.1, "platform.apple.alpha.\($0.0)") }
    }

    private static func colours(_ tokens: [String: Any], _ apple: [String: Any]) {
        let color = object(tokens, "color")
        let scrim = VortXGlass.scrimRGB
        sameHex(string(color, "scrim"), [scrim.r, scrim.g, scrim.b], "color.scrim")
        sameHex(string(color, "inkPrimary"), rgb(Theme.Palette.textPrimary), "color.inkPrimary")
        sameHex(string(apple, "inkSecondary"), rgb(Theme.Palette.textSecondary), "platform.apple.inkSecondary")
        sameHex(string(color, "rimContrast"), rgb(VortXGlass.rimContrast), "color.rimContrast")
        equal(number(color, "rimContrastAlpha"), VortXGlass.rimContrastAlpha, "color.rimContrastAlpha")
        let bottom = list(color, "rimBottom")
        let actual = VortXGlass.rimBottomRGB
        zip(bottom, [actual.r, actual.g, actual.b]).enumerated().forEach { equal($0.element.0, $0.element.1, "color.rimBottom[\($0.offset)]") }
    }

    private static func rimAndSheen(_ tokens: [String: Any], _ apple: [String: Any]) {
        let rim = object(tokens, "rim")
        equal(number(rim, "defaultTop"), VortXGlass.rimDefaultTop, "rim.defaultTop")
        equal(number(rim, "bottomFactor"), VortXGlass.rimBottomFactor, "rim.bottomFactor")
        equal(number(rim, "width"), Double(VortXGlass.rimWidth), "rim.width")
        equal(number(apple, "sheenTop"), VortXGlass.sheenTopAlpha, "platform.apple.sheenTop")
        equal(number(apple, "rimTopScale"), VortXGlass.rimTopScale, "platform.apple.rimTopScale")
        equal(number(apple, "rimTopMax"), VortXGlass.rimTopMax, "platform.apple.rimTopMax")
        equal(number(apple, "rimMidFactor"), VortXGlass.rimMidFactor, "platform.apple.rimMidFactor")
    }

    private static func shadows(_ tokens: [String: Any], _ apple: [String: Any]) {
        let alpha = object(tokens, "shadowAlpha")
        let geometry = object(apple, "shadow")
        let presets: [(String, VortXGlass.Shadow)] = [
            ("bar", .bar), ("pill", .pill), ("disc", .disc), ("card", .card), ("panel", .panel), ("toast", .toast),
        ]
        expectKeys(alpha, presets.map(\.0), "shadowAlpha")
        expectKeys(geometry, presets.map(\.0), "Apple shadow geometry")
        for (name, shadow) in presets {
            equal(number(alpha, name), Double(NSColor(shadow.color).alphaComponent), "shadowAlpha.\(name)", tolerance: 0.002)
            let shape = object(geometry, name)
            equal(number(shape, "radius"), Double(shadow.radius), "platform.apple.shadow.\(name).radius")
            equal(number(shape, "y"), Double(shadow.y), "platform.apple.shadow.\(name).y")
        }
    }

    private static func radii(_ tokens: [String: Any]) {
        let radius = object(tokens, "radius")
        equal(number(radius, "card"), Double(Theme.Radius.card), "radius.card")
        equal(number(radius, "chip"), Double(Theme.Radius.chip), "radius.chip")
        equal(number(radius, "control"), Double(Theme.Radius.control), "radius.control")
    }

    private static func liquidTints(_ tokens: [String: Any], _ apple: [String: Any]) {
        let tint = object(object(tokens, "legibility"), "liquidTint")
        equal(number(tint, "glyph"), VortXGlass.liquidTintGlyph, "legibility.liquidTint.glyph")
        equal(number(tint, "primary"), VortXGlass.liquidTintPrimary, "legibility.liquidTint.primary")
        // The shared secondary tint (0.70) is for #D4CFC1. Apple still draws #BCB1A1, so its own value sits
        // under platform.apple and must be at least the shared one.
        equal(number(apple, "liquidTintSecondary"), VortXGlass.liquidTintSecondary, "platform.apple.liquidTintSecondary")
        check(VortXGlass.liquidTintSecondary >= (number(tint, "secondary") ?? 1), "Apple's secondary tint is not below the shared one")
    }

    /// Derive the required local ink protection separately from the fixed face tint.
    private static func legibility(_ tokens: [String: Any], _ apple: [String: Any]) {
        let legibility = object(tokens, "legibility")
        let color = object(tokens, "color")
        let web = object(object(tokens, "platform"), "web")
        let minimum = number(legibility, "minimumRatio") ?? 4.5
        guard let scrim = hex(string(color, "scrim")), let backdrop = hex(string(legibility, "worstBackdrop")),
              let primary = hex(string(color, "inkPrimary")), let appleSecondary = hex(string(apple, "inkSecondary")),
              let webSecondary = hex(string(web, "inkSecondary")) else {
            return check(false, "legibility colours are missing from the tokens file")
        }
        let white = [1.0, 1.0, 1.0]
        func ratio(_ alpha: Double, _ ink: [Double]) -> Double {
            contrast(ink, zip(scrim, backdrop).map { alpha * $0 + (1 - alpha) * $1 })
        }
        func floor(_ ink: [Double]) -> Double {
            var alpha = 0.0
            while ratio(alpha, ink) < minimum && alpha < 1 { alpha += 0.0005 }
            return alpha
        }
        let floors = object(legibility, "floor")
        for (name, ink) in [("white", white), ("inkPrimary", primary), ("inkSecondaryWeb", webSecondary),
                            ("inkSecondaryApple", appleSecondary)] {
            equal(number(floors, name), floor(ink), "legibility.floor.\(name) is the measured threshold", tolerance: 0.002)
        }
        let liquid = object(legibility, "liquidTint")
        let liquidCases: [(String, Double?, [Double])] = [
            ("liquidTint.glyph", number(liquid, "glyph"), white),
            ("liquidTint.primary", number(liquid, "primary"), primary),
            ("liquidTint.secondary", number(liquid, "secondary"), webSecondary),
            ("platform.apple.liquidTintSecondary", number(apple, "liquidTintSecondary"), appleSecondary),
        ]
        let tint = object(legibility, "tintAlpha")
        equal(number(tint, "glyph"), VortXGlass.tintAlphaGlyph, "legibility.tintAlpha.glyph")
        equal(number(tint, "label"), VortXGlass.tintAlphaLabel, "legibility.tintAlpha.label")
        equal(number(tint, "bar"), VortXGlass.tintAlphaBar, "legibility.tintAlpha.bar")
        equal(number(apple, "tintAlphaText"), VortXGlass.tintAlphaText, "platform.apple.tintAlphaText")
        check(VortXGlass.tintAlphaText >= (number(tint, "text") ?? 1), "Apple's T1 text alpha is not below the shared one")
        let cases: [(String, Double?, [Double])] = liquidCases + [
            ("tintAlpha.glyph", number(tint, "glyph"), white),
            ("tintAlpha.label", number(tint, "label"), primary),
            ("tintAlpha.text", number(tint, "text"), webSecondary),
            ("tintAlpha.bar", number(tint, "bar"), webSecondary),
            ("platform.apple.tintAlphaText", number(apple, "tintAlphaText"), appleSecondary),
        ]
        equal(VortXGlass.normalTint, 0.10, "VortX keeps a single 10% tint")
        for (name, alpha, ink) in cases {
            equal(alpha, 0.10, "\(name) keeps the same face across all roles")
            check(ratio(VortXGlass.inkShadowAlpha, ink) >= minimum,
                  "\(name) local ink shadow must provide enough coverage")
        }
    }

    private static func roleCaps(_ tokens: [String: Any], _ apple: [String: Any]) {
        let caps = object(tokens, "roleCaps")
        expectKeys(caps, VortXGlassRole.allCases.map(\.rawValue), "roleCaps")
        for role in VortXGlassRole.allCases {
            check(string(caps, role.rawValue) == VortXGlassGate.roleCap(role).tokenName,
                  "roleCaps.\(role.rawValue) is \(VortXGlassGate.roleCap(role).tokenName) in code")
        }
        let tiers = (tokens["tiers"] as? [String]) ?? []
        check(tiers == VortXGlassTier.allCases.map(\.tokenName), "tiers list matches VortXGlassTier order")

        // Roles identify over-media surfaces even when their tint is identical.
        let tones = object(tokens, "roleTone").filter { $0.key != "about" }
        expectKeys(tones, VortXGlassRole.allCases.map(\.rawValue), "roleTone")
        for role in VortXGlassRole.allCases {
            let tone = string(tones, role.rawValue)
            check(tone == VortXGlassGate.toneToken(role), "roleTone.\(role.rawValue) is \(VortXGlassGate.toneToken(role)) in code")
            check((tone != "lift") == VortXGlassGate.overMedia(role), "roleTone.\(role.rawValue) agrees with overMedia in code")
            if string(caps, role.rawValue) == "liquid" {
                equal(VortXGlass.liquidTintAlpha(1, ink: VortXGlassGate.defaultInk(role)), 0.10,
                      "\(role.rawValue) cannot increase the tint")
            }
        }
        let unassigned = object(apple, "unassignedRole")
        check(string(unassigned, "cap") == VortXGlassGate.roleCap(nil).tokenName, "platform.apple.unassignedRole.cap matches the gate")
        check(string(unassigned, "tone") == VortXGlassGate.toneToken(nil), "platform.apple.unassignedRole.tone matches the gate")
    }

    // MARK: Helpers

    private static func check(_ condition: Bool, _ message: String) {
        if !condition { failures.append(message) }
    }

    private static func equal(_ expected: Double?, _ actual: Double, _ name: String, tolerance: Double = 0.0005) {
        guard let expected else { return check(false, "\(name) is missing from the tokens file") }
        check(abs(expected - actual) <= tolerance, "\(name): tokens \(expected), code \(actual)")
    }

    private static func sameHex(_ hex: String?, _ components: [Double], _ name: String) {
        guard let hex, hex.count == 7, let value = Int(hex.dropFirst(), radix: 16) else {
            return check(false, "\(name) is not a #RRGGBB value")
        }
        let expected = [(value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF]
        let actual = components.map { Int(($0 * 255).rounded()) }
        check(expected == actual, "\(name): tokens \(hex), code \(actual)")
    }

    private static func hex(_ value: String?) -> [Double]? {
        guard let value, value.count == 7, let packed = Int(value.dropFirst(), radix: 16) else { return nil }
        return [(packed >> 16) & 0xFF, (packed >> 8) & 0xFF, packed & 0xFF].map { Double($0) / 255 }
    }

    private static func contrast(_ a: [Double], _ b: [Double]) -> Double {
        func luminance(_ c: [Double]) -> Double {
            let l = c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private static func rgb(_ color: Color) -> [Double] {
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return [] }
        return [Double(srgb.redComponent), Double(srgb.greenComponent), Double(srgb.blueComponent)]
    }

    private static func expectKeys(_ section: [String: Any], _ names: [String], _ label: String) {
        check(Set(section.keys) == Set(names), "\(label) keys \(section.keys.sorted()) differ from code \(names.sorted())")
    }

    private static func object(_ parent: [String: Any], _ key: String) -> [String: Any] {
        guard let value = parent[key] as? [String: Any] else {
            check(false, "tokens section \(key) is missing")
            return [:]
        }
        return value
    }

    private static func number(_ parent: [String: Any], _ key: String) -> Double? { (parent[key] as? NSNumber)?.doubleValue }
    private static func string(_ parent: [String: Any], _ key: String) -> String? { parent[key] as? String }
    private static func list(_ parent: [String: Any], _ key: String) -> [Double?] {
        ((parent[key] as? [Any]) ?? []).map { ($0 as? NSNumber)?.doubleValue }
    }
}
