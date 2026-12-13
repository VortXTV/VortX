import AppKit
import Foundation
import SwiftUI

// The ink drawn on an accent fill. The BEST and Instant pills sit on the bright accent and the Pinned
// pill on the base accent, so the ink has to read at 4.5:1 or better on both, for every accent.
// Compiled with the production ThemeManager.swift by scripts/test-accent-ink.sh.

@main
@MainActor
enum AccentInkTests {
    private static var failures: [String] = []

    static func main() {
        everyAccentReads()
        crimsonTakesTheDarkInk()
        brandInksStay()
        anAccentWithoutABrandInkTakesTheBetterInk()
        if failures.isEmpty {
            print("ok: every accent ink reads at 4.5:1 or better")
        } else {
            failures.forEach { print("FAIL: \($0)") }
            exit(1)
        }
    }

    private static func everyAccentReads() {
        for option in ThemeManager.accents {
            let ink = rgb(ThemeManager.onAccent(for: option))
            for (name, fill) in [("accent", option.base), ("bright accent", option.bright)] {
                let ratio = contrast(ink, rgb(fill))
                if ratio < 4.5 {
                    failures.append("\(option.label) ink on the \(name) reads \(String(format: "%.2f", ratio)):1")
                }
            }
        }
    }

    private static func crimsonTakesTheDarkInk() {
        guard let crimson = ThemeManager.accents.first(where: { $0.id == "crimson" }) else {
            failures.append("Crimson is missing from the accents")
            return
        }
        expect("Crimson ink", ThemeManager.onAccent(for: crimson), "#1A1A1C")
    }

    private static func brandInksStay() {
        for (id, want) in [("vortx", "#0F0D0A"), ("ember", "#1B110B")] {
            guard let option = ThemeManager.accents.first(where: { $0.id == id }) else {
                failures.append("\(id) is missing from the accents")
                continue
            }
            expect("\(option.label) ink", ThemeManager.onAccent(for: option), want)
        }
    }

    private static func anAccentWithoutABrandInkTakesTheBetterInk() {
        let dark = AccentOption(id: "custom", label: "Custom",
                                base: Color(.sRGB, red: 0.184, green: 0.290, blue: 0.541, opacity: 1),
                                bright: Color(.sRGB, red: 0.239, green: 0.365, blue: 0.659, opacity: 1))
        expect("A dark accent's ink", ThemeManager.onAccent(for: dark), "#F7F7F5")
        let light = AccentOption(id: "custom", label: "Custom",
                                 base: Color(.sRGB, red: 0.886, green: 0.310, blue: 0.357, opacity: 1),
                                 bright: Color(.sRGB, red: 0.984, green: 0.420, blue: 0.463, opacity: 1))
        expect("A mid accent's ink", ThemeManager.onAccent(for: light), "#1A1A1C")
    }

    private static func expect(_ name: String, _ color: Color, _ want: String) {
        let got = hex(rgb(color))
        if got != want { failures.append("\(name) is \(got), want \(want)") }
    }

    private static func rgb(_ color: Color) -> (Int, Int, Int) {
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return (0, 0, 0) }
        func channel(_ v: CGFloat) -> Int { Int((v * 255).rounded()) }
        return (channel(srgb.redComponent), channel(srgb.greenComponent), channel(srgb.blueComponent))
    }

    private static func hex(_ c: (Int, Int, Int)) -> String { String(format: "#%02X%02X%02X", c.0, c.1, c.2) }

    private static func contrast(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Double {
        func linear(_ v: Int) -> Double {
            let s = Double(v) / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        func luminance(_ c: (Int, Int, Int)) -> Double { 0.2126 * linear(c.0) + 0.7152 * linear(c.1) + 0.0722 * linear(c.2) }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}
