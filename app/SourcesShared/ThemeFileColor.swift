import Foundation

/// One sRGB colour in whole 0 to 255 channels, the only form a theme file's colours take.
struct ThemeFileRGB: Equatable, Hashable, Sendable {
    let r: Int
    let g: Int
    let b: Int
}

/// The colour maths behind the theme file contrast floors. Integers in and integers out, with the rounding spelt out,
/// so every device lands on the same hex digits: the Android (ThemeFile.kt) and web (themeFile.ts) twins do the same
/// sums in the same order, and the shared fixture holds vectors for each step.
enum ThemeFileColor {
    /// `#RGB` or `#RRGGBB` in any case; anything else (names, alpha, spaces) is nil.
    static func parse(_ value: String) -> ThemeFileRGB? {
        let scalars = Array(value.unicodeScalars)
        guard scalars.first == "#", scalars.count == 4 || scalars.count == 7 else { return nil }
        var digits: [Int] = []
        for scalar in scalars.dropFirst() {
            guard scalar.isASCII, let digit = Int(String(scalar), radix: 16) else { return nil }
            digits.append(digit)
        }
        if digits.count == 3 { return ThemeFileRGB(r: digits[0] * 17, g: digits[1] * 17, b: digits[2] * 17) }
        return ThemeFileRGB(r: digits[0] * 16 + digits[1], g: digits[2] * 16 + digits[3], b: digits[4] * 16 + digits[5])
    }

    /// `#RRGGBB` in upper case.
    static func hex(_ c: ThemeFileRGB) -> String {
        String(format: "#%02X%02X%02X", c.r, c.g, c.b)
    }

    private static func linear(_ channel: Int) -> Double {
        let s = Double(channel) / 255
        return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
    }

    private static func luminance(_ c: ThemeFileRGB) -> Double {
        0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    /// The WCAG 2 contrast ratio, 1 to 21.
    static func contrast(_ a: ThemeFileRGB, _ b: ThemeFileRGB) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// `steps` fiftieths of the way to white (or black), rounded half up in whole numbers.
    static func mix(_ c: ThemeFileRGB, towardWhite: Bool, steps: Int) -> ThemeFileRGB {
        func channel(_ v: Int) -> Int {
            towardWhite ? v + ((255 - v) * steps + 25) / 50 : v - (v * steps + 25) / 50
        }
        return ThemeFileRGB(r: channel(c.r), g: channel(c.g), b: channel(c.b))
    }

    /// The first colour from `c` itself toward white (or black), in fiftieths, that passes; white (or black) at worst.
    static func adjust(_ c: ThemeFileRGB, towardWhite: Bool, until passes: (ThemeFileRGB) -> Bool) -> ThemeFileRGB {
        for steps in 0...50 {
            let candidate = mix(c, towardWhite: towardWhite, steps: steps)
            if passes(candidate) { return candidate }
        }
        return mix(c, towardWhite: towardWhite, steps: 50)
    }

    /// A dark surface at `brightness` (0 to 1) carrying the accent's hue at half its saturation, capped at 0.34: the
    /// generator behind the tinted chrome (`ThemeManager.tintedDark`), in plain maths so every device agrees.
    static func tintedDark(_ accent: ThemeFileRGB, brightness: Double) -> ThemeFileRGB {
        let r = accent.r, g = accent.g, b = accent.b
        let maxChannel = max(r, g, b)
        let delta = maxChannel - min(r, g, b)
        let saturation = maxChannel == 0 ? 0 : Double(delta) / Double(maxChannel)
        var hue = 0.0
        if delta != 0 {
            if maxChannel == r {
                hue = Double(g - b) / Double(delta)
                if hue < 0 { hue += 6 }
            } else if maxChannel == g {
                hue = Double(b - r) / Double(delta) + 2
            } else {
                hue = Double(r - g) / Double(delta) + 4
            }
        }
        let chroma = brightness * min(saturation * 0.5, 0.34)
        let x = chroma * (1 - abs(hue - 2 * (hue / 2).rounded(.down) - 1))
        let m = brightness - chroma
        let sextants: [(Double, Double, Double)] = [
            (chroma, x, 0), (x, chroma, 0), (0, chroma, x), (0, x, chroma), (x, 0, chroma), (chroma, 0, x),
        ]
        let (r1, g1, b1) = sextants[Int(hue.rounded(.down))]
        func to255(_ v: Double) -> Int { Int(((v + m) * 255 + 0.5).rounded(.down)) }
        return ThemeFileRGB(r: to255(r1), g: to255(g1), b: to255(b1))
    }
}
