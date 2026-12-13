import Foundation

/// Colours are calculated once per source list. All contrast and safety checks use
/// rounded sRGB, including the plate after gamut correction.
struct SourceBadgeColours: Sendable {
    struct Look: Equatable, Sendable {
        let plate, ink, edge: String
        var opacity: Double = 1
    }

    private static let plain = Look(plate: "#0E0C0A", ink: "#F6F1E9", edge: "#464340")
    private static let status = ["#F07A85", "#DE4856", "#E0533D", "#F2A83B", "#4CC473", "#7AD48D"].map { polar($0).hue }
    private var looks: [String: Look] = [:]
    private(set) var hues: [String: Double] = [:]
    private(set) var notes: [String: String] = [:]
    private let highlightedCached: Look

    func look(_ category: String, highlighted: Bool = false) -> Look {
        if highlighted && category == "cached" { return highlightedCached }
        return looks[category] ?? Self.plain
    }

    init(accent: String, glass: Bool, style: String, tints: [String: String], surface: String = "#181819",
         highlightedSurface: String? = nil) {
        highlightedCached = Self.cached(accent: accent, surface: highlightedSurface ?? surface)
        looks["quality"] = Look(plate: "#F6F1E9", ink: "#0E0C0A", edge: "#F6F1E9")
        looks["cached"] = Self.cached(accent: accent, surface: surface)
        looks["warning"] = Look(plate: "#3D0F15", ink: "#FFC9CD", edge: "#D9434F")
        guard style == "tinted" else { return }
        let base = Self.polar(accent).hue
        let bands = Self.status.map { ($0, 25.0) } + [(base, 20.0)]
        var arcs: [(Double, Double)] = [(0, 360)]
        for (centre, width) in bands {
            for h in [centre - 360, centre, centre + 360] {
                let start = h - width, end = h + width
                arcs = arcs.flatMap { lo, hi -> [(Double, Double)] in
                    if end <= lo || start >= hi { return [(lo, hi)] }
                    var parts: [(Double, Double)] = []
                    if lo < start { parts.append((lo, start)) }
                    if end < hi { parts.append((end, hi)) }
                    return parts
                }
            }
        }
        let total = arcs.reduce(0.0) { $0 + $1.1 - $1.0 }
        let slots = ["range", "audio", "sourceType", "codec", "size", "seeders", "languages"]
        for (i, key) in slots.enumerated() {
            let slot = Double((3 * i) % slots.count) + 0.5
            var offset = (base / 360 * total + slot * total / Double(slots.count)).truncatingRemainder(dividingBy: total)
            for (lo, hi) in arcs {
                if offset <= hi - lo {
                    hues[key] = lo + offset
                    looks[key] = Self.tinted(lo + offset, 0.11, glass, allowed: arcs)
                    break
                }
                offset -= hi - lo
            }
        }
        looks["direct"] = looks["sourceType"]
        for (category, hex) in tints where SourceBadgeChoice.categories.contains(category) && SourceBadgeChoice.valid(hex) {
            let (chroma, hue) = Self.polar(hex)
            if category == "quality" {
                let plate = Self.hex(0.90, min(0.07, chroma), hue)
                looks[category] = Look(plate: plate, ink: Self.ink("#0E0C0A", plate), edge: plate)
            } else {
                looks[category] = Self.tinted(hue, chroma, glass, allowed: [])
            }
            if chroma >= 0.02 {
                func near(_ h: Double, _ band: Double) -> Bool {
                    let gap = abs(hue - h)
                    return min(gap, 360 - gap) <= band
                }
                if Self.status.contains(where: { near($0, 25) }) { notes[category] = "status" }
                else if near(base, 20) { notes[category] = "vortxColour" }
            }
        }
    }

    private static func tinted(_ hue: Double, _ chroma: Double, _ glass: Bool, allowed: [(Double, Double)]) -> Look {
        let l = glass ? 0.25 : 0.36
        let c = min(glass ? 0.041 : 0.06, chroma)
        var plate = hex(l, c, hue)
        if !allowed.isEmpty {
            for n in 0..<720 {
                let rounded = polar(plate).hue
                if allowed.contains(where: { $0.0 < rounded && rounded < $0.1 }) { break }
                plate = hex(l, c, hue + Double(n / 2 + 1) * (n.isMultiple(of: 2) ? 0.5 : -0.5))
            }
        }
        let preferred = hex(0.94, min(0.035, c), hue)
        return Look(plate: plate, ink: ink(preferred, plate), edge: hex(0.68, min(0.11, chroma), hue))
    }

    private static func ink(_ preferred: String, _ plate: String) -> String {
        [preferred, "#F6F1E9", "#0F0D0A", "#FFFFFF"].first { contrast($0, plate) >= 4.5 } ?? "#000000"
    }

    static func mix(_ top: String, _ opacity: Double, _ bottom: String) -> String {
        hex(zip(rgb(top), rgb(bottom)).map { $0 * opacity + $1 * (1 - opacity) })
    }

    static func cached(accent: String, surface: String) -> Look {
        for step in (0...11).reversed() {
            let opacity = Double(step) / 50
            let plate = mix(accent, opacity, surface)
            for ink in ["#F6F1E9", "#FFFFFF", "#0F0D0A", "#000000"] where contrast(ink, plate) >= 4.5 {
                return Look(plate: plate, ink: ink, edge: accent, opacity: opacity)
            }
        }
        // One of black and white always clears 4.5 on an opaque sRGB plate.
        return plain
    }

    static func rgb(_ hex: String) -> [Double] {
        let bits = Int(hex.dropFirst(), radix: 16) ?? 0
        return [16, 8, 0].map { Double((bits >> $0) & 255) / 255 }
    }
    static func hex(_ components: [Double]) -> String {
        "#" + components.map { String(format: "%02X", Int((min(1, max(0, $0)) * 255).rounded(.toNearestOrEven))) }.joined()
    }
    private static func linear(_ hex: String) -> [Double] {
        rgb(hex).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
    }
    static func contrast(_ one: String, _ two: String) -> Double {
        func luminance(_ hex: String) -> Double {
            let c = linear(hex)
            return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
        }
        let a = luminance(one), b = luminance(two)
        return (max(a,b) + 0.05) / (min(a,b) + 0.05)
    }

    // Standard sRGB to OKLab matrices. Only chroma and hue vary with the input.
    private static func polar(_ hex: String) -> (chroma: Double, hue: Double) {
        let components = linear(hex)
        let r = components[0], g = components[1], b = components[2]
        let l = pow(0.4122214708*r + 0.5363325363*g + 0.0514459929*b, 1.0/3)
        let m = pow(0.2119034982*r + 0.6806995451*g + 0.1073969566*b, 1.0/3)
        let s = pow(0.0883024619*r + 0.2817188376*g + 0.6299787005*b, 1.0/3)
        let x = 1.9779984951*l - 2.4285922050*m + 0.4505937099*s
        let y = 0.0259040371*l + 0.7827717662*m - 0.8086757660*s
        let c = hypot(x, y), h = atan2(y, x) * 180 / .pi
        return c < 1e-6 ? (0, 0) : (c, h < 0 ? h + 360 : h)
    }

    private static func hex(_ l: Double, _ chroma: Double, _ hue: Double) -> String {
        let radians = hue * .pi / 180
        var c = chroma
        while true {
            let a = c * cos(radians), b = c * sin(radians)
            let x = pow(l + 0.3963377774*a + 0.2158037573*b, 3)
            let y = pow(l - 0.1055613458*a - 0.0638541728*b, 3)
            let z = pow(l - 0.0894841775*a - 1.2914855480*b, 3)
            let channels = [
                4.0767416621*x - 3.3077115913*y + 0.2309699292*z,
                -1.2684380046*x + 2.6097574011*y - 0.3413193965*z,
                -0.0041960863*x - 0.7034186147*y + 1.7076147010*z
            ]
            if c == 0 || channels.allSatisfy({ (-0.0001...1.0001).contains($0) }) {
                return hex(channels.map { $0 <= 0.0031308 ? $0 * 12.92 : 1.055 * pow($0, 1/2.4) - 0.055 })
            }
            c = max(0, c - 0.002)
        }
    }
}
