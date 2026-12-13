import Foundation

/// Background style of a theme: the accent tinted near black the apps use today, or true black for OLED screens.
enum ThemeFileChrome: String, CaseIterable, Sendable {
    case tinted, oled
}

/// How much shadow and lift raised surfaces get.
enum ThemeFileDepth: String, CaseIterable, Sendable {
    case flat, standard, deep
}

struct ThemeFileColors: Equatable, Sendable {
    var accent: String
    var accentBright: String
    /// The ink on the accent, always worked out by VortX.
    var onAccent: String
    var canvas: String
    var surface1: String
    var surface2: String
    var surface3: String
    var hairline: String
    var focusRing: String
    var playerAccent: String
}

/// A theme after reading: every value in range, every colour `#RRGGBB`, the contrast floors met.
struct ThemeFileTheme: Equatable, Sendable {
    var name: String
    var author: String?
    var chrome: ThemeFileChrome
    var colors: ThemeFileColors
    var textScale: Double
    var cornerScale: Double
    var depth: ThemeFileDepth
    /// Custom web styles, already cleaned. Only the web, the desktop app and the LG and Samsung builds apply them.
    var webCss: String?
}

/// Something VortX changed or left out while reading a theme. `field` names the setting when the note is about one.
struct ThemeFileNote: Equatable, Hashable, Sendable {
    let code: String
    let field: String?
}

enum ThemeFileRefusal: String, CaseIterable, Sendable {
    case tooLarge, unreadable, newerVersion, noAccent
}

enum ThemeFileResult: Equatable, Sendable {
    case accepted(ThemeFileTheme, notes: [ThemeFileNote])
    case refused(ThemeFileRefusal)
}

struct ThemeFileRange: Equatable, Sendable {
    let min: Double
    let max: Double
    let defaultValue: Double
}

/// Version 1 theme files: read one, keep it within the ranges and size caps, make sure text and controls stay easy to
/// read (the contrast floors, fixed automatically with a note), clean its custom web styles, and write it back out in
/// one canonical form. Groundwork only: nothing here applies a theme yet.
///
/// The Android (ThemeFile.kt) and web (themeFile.ts) twins follow these rules step for step, and all three replay
/// scripts/fixtures/theme-file-v1.json (run bash scripts/test-theme-file.sh), so a theme reads, corrects and writes
/// out the same way on every device.
///
/// A theme can set the accent, its glow, the four surfaces and the dividers, the focus ring, the player accent, true
/// black or tinted backgrounds, text size, corner rounding, depth and (web surfaces only) custom web styles. It can't
/// set text colours, the warning and status colours, fonts, imagery, the X mark or layout.
enum ThemeFile {
    static let format = "vortx-theme"
    static let version = 1

    static let maxFileBytes = 65536
    static let maxDepth = 16
    static let maxNameLength = 40
    static let maxAuthorLength = 40
    static let maxWebCssBytes = 16384

    /// The same range as the Text size setting (`ThemeManager.textScaleRange`).
    static let textScaleRange = ThemeFileRange(min: 0.80, max: 1.40, defaultValue: 1.0)
    static let cornerScaleRange = ThemeFileRange(min: 0.50, max: 1.50, defaultValue: 1.0)
    static let defaultChrome = ThemeFileChrome.tinted
    static let defaultDepth = ThemeFileDepth.standard

    /// VortX's own colours a theme is checked against: the text tiers (`Theme.Palette`), the two inks for the accent,
    /// and the player glass.
    static let inks: [String: String] = [
        "textPrimary": "#F6F1E9", "textSecondary": "#BCB1A1", "textTertiary": "#9E9485",
        "inkDark": "#1A1A1C", "inkLight": "#F7F7F5", "playerScrim": "#141110",
    ]
    /// WCAG floors: 4.5 to 1 for text, 3 to 1 for controls (focus, progress, accents).
    static let textContrastFloor = 4.5
    static let uiContrastFloor = 3.0
    /// The faintest text each surface carries.
    static let surfaceTextFloors: [(surface: String, ink: String)] = [
        ("canvas", "textTertiary"), ("surface1", "textTertiary"), ("surface2", "textSecondary"), ("surface3", "textSecondary"),
    ]
    static let oledLadder = ["#000000", "#0E0E0F", "#181819", "#242426", "#323234"]
    static let tintedBrightness = [0.085, 0.130, 0.175, 0.225, 0.260]
    static let accentBrightMixSteps = 15

    static let optionalColorKeys = ["accentBright", "canvas", "surface1", "surface2", "surface3", "hairline", "focusRing", "playerAccent"]
    static let fixedColorKeys = ["textPrimary", "textSecondary", "textTertiary", "danger", "ok", "warn"]
    static let topLevelKeys = ["format", "version", "name", "author", "chrome", "colors", "textScale", "cornerScale", "depth", "webCss"]
    private static let surfaceKeys = ["canvas", "surface1", "surface2", "surface3", "hairline"]

    // MARK: Reading

    /// Read a theme file's bytes, refusing ones that aren't UTF-8. Never throws. Use this for files: Foundation's own
    /// decoding quietly drops a leading byte order mark, so only the reader takes off exactly one, as on web and Android.
    static func validate(data: Data) -> ThemeFileResult {
        guard data.count <= maxFileBytes else { return .refused(.tooLarge) }
        // Decoding swaps anything that isn't UTF-8 for U+FFFD, so the bytes only come back the same when they were valid.
        let text = String(decoding: data, as: UTF8.self)
        guard text.utf8.elementsEqual(data) else { return .refused(.unreadable) }
        return validate(text)
    }

    /// Read a theme file's text. Never throws: a file VortX can't use comes back refused with the reason.
    static func validate(_ text: String) -> ThemeFileResult {
        guard text.utf8.count <= maxFileBytes else { return .refused(.tooLarge) }
        guard case .object(let root)? = ThemeFileJSON.read(text, maxDepth: maxDepth) else { return .refused(.unreadable) }
        guard root["format"] == .string(format) else { return .refused(.unreadable) }
        guard case .number(let version)? = root["version"], version.rounded(.down) == version, version >= 1 else {
            return .refused(.unreadable)
        }
        guard version <= Double(Self.version) else { return .refused(.newerVersion) }
        guard case .object(let colors)? = root["colors"], case .string(let accentText)? = colors["accent"],
              let accent = ThemeFileColor.parse(accentText) else { return .refused(.noAccent) }

        var notes = Notes()
        let name = readName(root, &notes)
        let author = readAuthor(root, &notes)
        let chrome = readChoice(root, "chrome", fallback: defaultChrome, &notes)
        var unused = false, fixed = false
        for key in colors.keys where key != "accent" && key != "onAccent" && !optionalColorKeys.contains(key) {
            if fixedColorKeys.contains(key) { fixed = true } else { unused = true }
        }
        if fixed { notes.add("fixedColors") }
        let palette = readColors(colors, accent: accent, chrome: chrome, &notes)
        let textScale = readRange(root, "textScale", textScaleRange, &notes)
        let cornerScale = readRange(root, "cornerScale", cornerScaleRange, &notes)
        let depth = readChoice(root, "depth", fallback: defaultDepth, &notes)
        let webCss = readWebCss(root, &notes)
        if root.keys.contains(where: { !topLevelKeys.contains($0) }) { unused = true }
        if unused { notes.add("notUsed") }

        let theme = ThemeFileTheme(name: name, author: author, chrome: chrome, colors: palette, textScale: textScale,
                                   cornerScale: cornerScale, depth: depth, webCss: webCss)
        return .accepted(theme, notes: notes.list)
    }

    private struct Notes {
        private(set) var list: [ThemeFileNote] = []
        mutating func add(_ code: String, _ field: String? = nil) {
            let note = ThemeFileNote(code: code, field: field)
            if !list.contains(note) { list.append(note) }
        }
    }

    /// Control characters become spaces, runs of spaces become one, and spaces at the ends go.
    private static func cleanText(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isSpace = v < 0x20 || (v >= 0x7F && v <= 0x9F) || v == 0x20
            if isSpace {
                if !lastWasSpace { out.append(" ") }
            } else {
                out.append(scalar)
            }
            lastWasSpace = isSpace
        }
        if out.last == " " { out.removeLast() }
        return String(out)
    }

    /// The first `limit` code points, with any space left at the end trimmed.
    private static func shorten(_ text: String, limit: Int) -> (text: String, shortened: Bool) {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > limit else { return (text, false) }
        var kept = String.UnicodeScalarView(scalars.prefix(limit))
        while kept.last == " " { kept.removeLast() }
        return (String(kept), true)
    }

    private static func readName(_ root: ThemeFileJSON.Object, _ notes: inout Notes) -> String {
        var name = ""
        if case .string(let raw)? = root["name"] { name = cleanText(raw) }
        guard !name.isEmpty else {
            notes.add("nameMissing")
            return ThemeFileCopy.untitledName
        }
        let short = shorten(name, limit: maxNameLength)
        if short.shortened { notes.add("nameShortened") }
        return short.text
    }

    private static func readAuthor(_ root: ThemeFileJSON.Object, _ notes: inout Notes) -> String? {
        guard let raw = root["author"] else { return nil }
        guard case .string(let text) = raw else {
            notes.add("invalidValue", "author")
            return nil
        }
        let author = cleanText(text)
        guard !author.isEmpty else { return nil }
        let short = shorten(author, limit: maxAuthorLength)
        if short.shortened { notes.add("authorShortened") }
        return short.text
    }

    private static func readChoice<T: RawRepresentable<String>>(_ root: ThemeFileJSON.Object, _ key: String, fallback: T,
                                                               _ notes: inout Notes) -> T {
        guard let raw = root[key] else { return fallback }
        if case .string(let text) = raw, let choice = T(rawValue: text) { return choice }
        notes.add("invalidValue", key)
        return fallback
    }

    private static func readRange(_ root: ThemeFileJSON.Object, _ key: String, _ range: ThemeFileRange,
                                  _ notes: inout Notes) -> Double {
        guard let raw = root[key] else { return range.defaultValue }
        guard case .number(let value) = raw else {
            notes.add("invalidValue", key)
            return range.defaultValue
        }
        let clamped = Swift.min(Swift.max(value, range.min), range.max)
        if clamped != value { notes.add("rangeAdjusted", key) }
        return (clamped * 100 + 0.5).rounded(.down) / 100
    }

    private static func ink(_ key: String) -> ThemeFileRGB {
        ThemeFileColor.parse(inks[key] ?? "") ?? ThemeFileRGB(r: 0, g: 0, b: 0)
    }

    private static func readColors(_ colors: ThemeFileJSON.Object, accent accent0: ThemeFileRGB, chrome: ThemeFileChrome,
                                   _ notes: inout Notes) -> ThemeFileColors {
        var given: [String: ThemeFileRGB] = [:]
        for key in optionalColorKeys {
            guard let raw = colors[key] else { continue }
            if case .string(let text) = raw, let color = ThemeFileColor.parse(text) {
                given[key] = color
            } else {
                notes.add("invalidValue", key)
            }
        }

        var surfaces: [String: ThemeFileRGB] = [:]
        for (index, key) in surfaceKeys.enumerated() {
            surfaces[key] = given[key] ?? (chrome == .oled
                ? ThemeFileColor.parse(oledLadder[index]) ?? ThemeFileRGB(r: 0, g: 0, b: 0)
                : ThemeFileColor.tintedDark(accent0, brightness: tintedBrightness[index]))
        }
        let black = ThemeFileRGB(r: 0, g: 0, b: 0)
        if chrome == .oled, surfaces["canvas"] != black {
            surfaces["canvas"] = black
            notes.add("oledCanvas")
        }
        for floor in surfaceTextFloors {
            let text = ink(floor.ink)
            let surface = surfaces[floor.surface] ?? black
            if ThemeFileColor.contrast(text, surface) < textContrastFloor {
                surfaces[floor.surface] = ThemeFileColor.adjust(surface, towardWhite: false) {
                    ThemeFileColor.contrast(text, $0) >= textContrastFloor
                }
                notes.add("contrastDarkened", floor.surface)
            }
        }
        let canvas = surfaces["canvas"] ?? black
        let surface1 = surfaces["surface1"] ?? black

        var accent = accent0
        if ThemeFileColor.contrast(accent, canvas) < uiContrastFloor {
            accent = ThemeFileColor.adjust(accent, towardWhite: true) { ThemeFileColor.contrast($0, canvas) >= uiContrastFloor }
            notes.add("contrastLightened", "accent")
        }
        let dark = ink("inkDark"), light = ink("inkLight")
        if Swift.max(ThemeFileColor.contrast(dark, accent), ThemeFileColor.contrast(light, accent)) < textContrastFloor {
            accent = ThemeFileColor.adjust(accent, towardWhite: true) { ThemeFileColor.contrast(dark, $0) >= textContrastFloor }
            notes.add("contrastLightened", "accent")
        }
        let onAccent = ThemeFileColor.contrast(dark, accent) >= ThemeFileColor.contrast(light, accent) ? dark : light

        var accentBright = given["accentBright"] ?? ThemeFileColor.mix(accent, towardWhite: true, steps: accentBrightMixSteps)
        if ThemeFileColor.contrast(accentBright, canvas) < uiContrastFloor {
            accentBright = ThemeFileColor.adjust(accentBright, towardWhite: true) {
                ThemeFileColor.contrast($0, canvas) >= uiContrastFloor
            }
            notes.add("contrastLightened", "accentBright")
        }
        let ringPasses: (ThemeFileRGB) -> Bool = {
            ThemeFileColor.contrast($0, canvas) >= uiContrastFloor && ThemeFileColor.contrast($0, surface1) >= uiContrastFloor
        }
        var focusRing = given["focusRing"] ?? accentBright
        if !ringPasses(focusRing) {
            focusRing = ThemeFileColor.adjust(focusRing, towardWhite: true, until: ringPasses)
            notes.add("contrastLightened", "focusRing")
        }
        let scrim = ink("playerScrim")
        var playerAccent = given["playerAccent"] ?? accent
        if ThemeFileColor.contrast(playerAccent, scrim) < uiContrastFloor {
            playerAccent = ThemeFileColor.adjust(playerAccent, towardWhite: true) {
                ThemeFileColor.contrast($0, scrim) >= uiContrastFloor
            }
            notes.add("contrastLightened", "playerAccent")
        }
        func hex(_ key: String) -> String { ThemeFileColor.hex(surfaces[key] ?? black) }
        return ThemeFileColors(
            accent: ThemeFileColor.hex(accent), accentBright: ThemeFileColor.hex(accentBright),
            onAccent: ThemeFileColor.hex(onAccent), canvas: hex("canvas"), surface1: hex("surface1"),
            surface2: hex("surface2"), surface3: hex("surface3"), hairline: hex("hairline"),
            focusRing: ThemeFileColor.hex(focusRing), playerAccent: ThemeFileColor.hex(playerAccent))
    }

    private static func readWebCss(_ root: ThemeFileJSON.Object, _ notes: inout Notes) -> String? {
        guard let raw = root["webCss"] else { return nil }
        guard case .string(let text) = raw else {
            notes.add("invalidValue", "webCss")
            return nil
        }
        guard text.utf8.count <= maxWebCssBytes else {
            notes.add("webCssTooLarge")
            return nil
        }
        // Cleaning can make the styles longer (a < in quotes becomes \3c, one in a built in image %3C, and open quotes
        // get closed), so the cap applies to what is kept too. That keeps every theme VortX writes out well under 64 KB.
        let cleaned = ThemeCSS.sanitize(text)
        guard cleaned.css.utf8.count <= maxWebCssBytes else {
            notes.add("webCssTooLarge")
            return nil
        }
        cleaned.notes.forEach { notes.add($0) }
        return cleaned.css.isEmpty ? nil : cleaned.css
    }

    // MARK: Writing

    private static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    /// The one canonical way to write a theme: fixed field order, no spaces, numbers to two places.
    static func encode(_ theme: ThemeFileTheme) -> String {
        let c = theme.colors
        var out = "{\"format\":\(jsonString(format)),\"version\":\(version),\"name\":\(jsonString(theme.name))"
        if let author = theme.author { out += ",\"author\":\(jsonString(author))" }
        out += ",\"chrome\":\(jsonString(theme.chrome.rawValue)),\"colors\":{"
        let pairs: [(String, String)] = [
            ("accent", c.accent), ("accentBright", c.accentBright), ("onAccent", c.onAccent), ("canvas", c.canvas),
            ("surface1", c.surface1), ("surface2", c.surface2), ("surface3", c.surface3), ("hairline", c.hairline),
            ("focusRing", c.focusRing), ("playerAccent", c.playerAccent),
        ]
        out += pairs.map { "\(jsonString($0.0)):\(jsonString($0.1))" }.joined(separator: ",")
        out += "},\"textScale\":\(String(format: "%.2f", theme.textScale)),\"cornerScale\":\(String(format: "%.2f", theme.cornerScale))"
        out += ",\"depth\":\(jsonString(theme.depth.rawValue))"
        if let css = theme.webCss { out += ",\"webCss\":\(jsonString(css))" }
        return out + "}"
    }
}
