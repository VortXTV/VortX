import Foundation

/// User-tunable subtitle appearance, persisted in UserDefaults and applied to libmpv. Shared by the
/// iOS and tvOS players; configured from BOTH Settings screens (iOS Settings exposes the full style
/// section too: font, size, scale, colour, background, brightness) and from the in-player panels.
///
/// mpv colour note: colours are `#AARRGGBB` (alpha first). Opaque text/border colours use the plain
/// 6-digit `#RRGGBB` form to avoid alpha-order ambiguity; the subtitle background and shadow use the
/// 8-digit form, where the alpha byte is the whole point.
enum SubtitleStyle {
    /// UserDefaults keys, also bound by `@AppStorage` in the settings UI.
    enum Key {
        static let font = "stremiox.sub.font"
        static let size = "stremiox.sub.size"
        static let sizeScale = "stremiox.sub.sizeScale"
        static let color = "stremiox.sub.color"
        static let background = "stremiox.sub.background"
        static let brightness = "stremiox.sub.brightness"
    }

    static let defaultFont = "modern"
    static let defaultSize = "m"
    static let defaultColor = "white"
    static let defaultBackground = "outline"
    /// 100% = full brightness, the no-op default: an existing viewer's subtitles are unchanged.
    static let defaultBrightness = "100"

    /// A fine +/- multiplier on top of the named size (Settings and the in-player stepper),
    /// so a viewer can nudge subtitles bigger or smaller without jumping a whole size step.
    static let sizeScaleRange: ClosedRange<Double> = 0.60...1.80
    static let sizeScaleStep: Double = 0.10

    /// Choices surfaced in Settings. The `id` is what's persisted.
    ///
    /// "Modern" is the streaming-service look: a clean grotesque sans with a thin outline and a
    /// soft drop shadow. Helvetica Neue resolves through libass's CoreText provider (built into
    /// iOS/tvOS, no bundled file), and non-Latin glyphs still reach the bundled Noto fallback via
    /// `sub-fonts-dir` + `subs-fallback`. "Classic" keeps the heavier all-Noto look.
    static let fonts: [(id: String, label: String)] = [
        ("modern", "Modern"),
        ("classic", "Classic"),
    ]
    static let sizes: [(id: String, label: String, fontSize: Int)] = [
        ("s", "Small", 40), ("m", "Medium", 55), ("l", "Large", 72), ("xl", "Extra Large", 92),
    ]
    static let colors: [(id: String, label: String, hex: String)] = [
        ("white", "White", "#FFFFFF"), ("yellow", "Yellow", "#FFFF00"), ("soft", "Soft", "#F2F2F2"),
        // A genuinely OLED-friendly soft grey (~70% white). On HDR/Dolby Vision an all-white subtitle is
        // driven near peak nits and blooms on an OLED panel; a grey base sits far below peak while staying
        // clearly legible against the picture (#155).
        ("grey", "Grey", "#B3B3B3"),
    ]
    static let backgrounds: [(id: String, label: String)] = [
        ("outline", "Outline only"), ("shaded", "Shaded"), ("box", "Solid box"),
    ]

    /// Subtitle brightness: a multiplier on the chosen colour's luminance, so ANY preset (white, yellow,
    /// soft, grey) can be dimmed for OLED HDR/DV viewing without picking a different hue (#155). Discrete
    /// levels mirror the Colour row on every surface (a menu Picker on iOS, a choiceRow on tvOS, option rows
    /// in-player). The `id` is what's persisted; `factor` scales each RGB channel. 100% is the default no-op.
    static let brightnessLevels: [(id: String, label: String, factor: Double)] = [
        ("100", "100%", 1.0), ("80", "80%", 0.80), ("60", "60%", 0.60), ("40", "40%", 0.40),
    ]

    enum Position: String, Codable, CaseIterable {
        case bottom, raised, top
        var mpv: String { self == .top ? "0" : self == .raised ? "65" : "100" }

        /// Use the picture rather than the host height when moving a cue above the lower third.
        func inset(height: CGFloat, letterbox: CGFloat, normal: CGFloat) -> CGFloat {
            let bar = min(max(0, letterbox), height / 2)
            let picture = max(0, height - 2 * bar)
            let edge = min(normal, picture * 0.18)
            return bar + (self == .raised ? max(edge, picture * 0.35) : edge)
        }
    }

    enum Edge: String, Codable, CaseIterable { case automatic, strong, off }
    enum Opacity: Int, Codable, CaseIterable { case full = 100, medium = 80, low = 60 }
    enum Fill: Int, Codable, CaseIterable { case automatic = 0, light = 25, half = 50, dark = 75, solid = 100 }

    struct Adjustments: Codable, Equatable {
        var position = Position.bottom
        var bold = false
        var edge = Edge.automatic
        var opacity = Opacity.full
        var fill = Fill.automatic
    }

    /// The original six preferences retain their existing keys and profile capture path.
    struct Look: Codable, Equatable {
        var font = defaultFont
        var size = defaultSize
        var scale = 1.0
        var color = defaultColor
        var brightness = defaultBrightness
        var background = defaultBackground
        var adjustments = Adjustments()

        static func read(_ adjustments: Adjustments, defaults: UserDefaults = .standard) -> Self {
            Self(font: defaults.string(forKey: Key.font) ?? defaultFont,
                 size: defaults.string(forKey: Key.size) ?? defaultSize,
                 scale: defaults.object(forKey: Key.sizeScale) as? Double ?? 1,
                 color: defaults.string(forKey: Key.color) ?? defaultColor,
                 brightness: defaults.string(forKey: Key.brightness) ?? defaultBrightness,
                 background: defaults.string(forKey: Key.background) ?? defaultBackground,
                 adjustments: adjustments)
        }

        func apply(to defaults: UserDefaults) {
            defaults.set(font, forKey: Key.font)
            defaults.set(size, forKey: Key.size)
            defaults.set(safeScale(scale), forKey: Key.sizeScale)
            defaults.set(color, forKey: Key.color)
            defaults.set(brightness, forKey: Key.brightness)
            defaults.set(background, forKey: Key.background)
        }

        var baseSize: Int { sizes.first { $0.id == size }?.fontSize ?? sizes[1].fontSize }
        var points: Int { Int((Double(baseSize) * safeScale(scale)).rounded()) }
        var rgb: String {
            let hex = colors.first { $0.id == color }?.hex ?? colors[0].hex
            let factor = brightnessLevels.first { $0.id == brightness }?.factor ?? 1
            return dimmedHex(hex, factor: factor)
        }
        var textAlpha: Double { Double(adjustments.opacity.rawValue) / 100 }
        var boxAlpha: Double {
            guard background == "shaded" || background == "box" else { return 0 }
            if adjustments.fill == .automatic { return background == "box" ? 1 : 0.5 }
            return Double(adjustments.fill.rawValue) / 100
        }
        var edgeWidth: Int {
            switch background == "outline" ? adjustments.edge : .automatic {
            case .automatic: return font == "classic" ? 3 : 2
            case .strong: return 5
            case .off: return 0
            }
        }
    }

    /// The extra controls and two saved looks live on this device under the account-qualified
    /// profile key. Older rosters have no record and keep their existing appearance.
    struct Local: Codable, Equatable {
        var adjustments = Adjustments()
        var first: Look?
        var second: Look?

        static let prefix = "stremiox.profile.subtitleLooks.v1."
        static func read(_ viewer: String?, defaults: UserDefaults = .standard) -> Self {
            guard let viewer, let data = defaults.data(forKey: prefix + viewer),
                  let record = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            return record
        }
        func store(_ viewer: String, defaults: UserDefaults = .standard) {
            guard let data = try? JSONEncoder().encode(self) else { return }
            defaults.set(data, forKey: Self.prefix + viewer)
        }
    }

    static func safeScale(_ raw: Double) -> Double {
        raw.isFinite ? min(max(raw, sizeScaleRange.lowerBound), sizeScaleRange.upperBound) : 1
    }

    private static func current(_ key: String, _ fallback: String) -> String {
        UserDefaults.standard.string(forKey: key) ?? fallback
    }

    static var fontId: String { current(Key.font, defaultFont) }

    /// The fine size multiplier (default 1.0), clamped to range.
    static var sizeScale: Double {
        let raw = UserDefaults.standard.object(forKey: Key.sizeScale) as? Double ?? 1.0
        return safeScale(raw)
    }

    /// The named base size times the fine multiplier, the value handed to mpv's sub-font-size.
    static var fontSize: Int {
        let base = (sizes.first { $0.id == current(Key.size, defaultSize) } ?? sizes[1]).fontSize
        return Int((Double(base) * sizeScale).rounded())
    }
    static var brightnessId: String { current(Key.brightness, defaultBrightness) }

    /// The luminance multiplier for the chosen brightness level (1.0 = full, the default). An unknown stored
    /// id falls back to the first level (100%), so a bad value can never darken subtitles unexpectedly.
    static var brightnessFactor: Double {
        (brightnessLevels.first { $0.id == brightnessId } ?? brightnessLevels[0]).factor
    }

    /// The current preset after the brightness multiplier, using the same conversion as the sample and renderers.
    static var colorHex: String { Look.read(Adjustments()).rgb }

    /// Multiply each RGB channel of a `#RRGGBB` hex by `factor`, lowering luminance while preserving hue.
    /// `factor` is clamped to 0...1 (so a bad level can neither brighten past the preset nor go negative); at
    /// 1.0 the result equals the input colour. Malformed input (not exactly 6 hex digits) is returned
    /// unchanged so a caller never renders an empty colour. Pure and side-effect free for direct testing.
    static func dimmedHex(_ hex: String, factor: Double) -> String {
        let f = min(max(factor, 0.0), 1.0)
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return hex }
        let r = UInt32((Double((value >> 16) & 0xFF) * f).rounded())
        let g = UInt32((Double((value >> 8) & 0xFF) * f).rounded())
        let b = UInt32((Double(value & 0xFF) * f).rounded())
        return String(format: "#%02X%02X%02X", min(r, 255), min(g, 255), min(b, 255))
    }
    static var backgroundId: String { current(Key.background, defaultBackground) }

    /// The mpv face name for the chosen style. BOTH styles name a BUNDLED face on purpose:
    /// libass base-font selection is strictly name-based with no wildcard last resort, so a
    /// face that only exists through the CoreText provider (e.g. "Helvetica Neue") can fail
    /// per-device and silently render NO subtitles at all (seen in the field on 0.2.45, where
    /// Modern briefly named it). Bundled fonts load as libass memory fonts and cannot fail;
    /// CoreText then only serves per-glyph fallback, whose worst case is tofu, never absence.
    /// The Modern look comes from the thin-outline + shadow treatment, not the face.
    static func mpvFontName(for font: String) -> String {
        if font == "modern" { return "Noto Sans" }
        return cjkFontBundled ? "Noto Sans CJK KR" : "Noto Sans"
    }

    /// Whether the CJK Noto made it into this bundle. Every build ships it today (the trimmed
    /// face is ~6.5 MB compressed; without it CJK subtitles are tofu, since libass's CoreText
    /// fallback does not cover CJK here), but the fonts folder is an optional resource, so
    /// check rather than assume. Both layouts are probed: "fonts" folder and bundle root.
    static var cjkFontBundled: Bool {
        guard let res = Bundle.main.resourcePath else { return false }
        return FileManager.default.fileExists(atPath: res + "/fonts/NotoSansCJK.otf")
            || FileManager.default.fileExists(atPath: res + "/NotoSansCJK.otf")
    }

    /// mpv's back color is also its shadow color; color alone cannot enable a subtitle box.
    /// Always overwrite the border mode and margin/offset so live changes cannot retain the old style.
    static func mpvBackgroundOptions(background: String, font: String) -> [(String, String)] {
        switch background {
        case "shaded", "box":
            return [
                ("sub-border-style", "background-box"),
                ("sub-back-color", background == "box" ? "#FF000000" : "#80000000"),
                ("sub-shadow-offset", "2"), // background-box uses this as its padding, not a shadow.
            ]
        default:
            return [
                ("sub-border-style", "outline-and-shadow"),
                ("sub-back-color", font == "modern" ? "#80000000" : "#00000000"),
                ("sub-shadow-offset", font == "modern" ? "2" : "0"),
            ]
        }
    }

    /// mpv option/property name → value pairs realizing the current style. Applied both at player
    /// setup (as options, before init) and live (as properties). Every option that differs between
    /// font styles appears in both branches, so a live switch fully overwrites the previous one.
    ///
    /// Size is carried by `sub-scale`, NOT by varying `sub-font-size`: mpv ignores `sub-font-size` for
    /// BITMAP subtitle tracks (embedded PGS), so the old mapping made every size change a silent no-op
    /// on built-in subs. `sub-scale` multiplies the whole rendered subtitle (text and bitmap alike), so
    /// `sub-font-size` stays at the fixed 55px base and the named preset + fine multiplier fold into
    /// `sub-scale`; for text subs the effective size (base × scale) is byte-for-byte the same value the
    /// old mapping produced, so nothing about text rendering changes.
    static var mpvOptions: [(String, String)] { mpvOptions(for: .read(Adjustments())) }

    static func mpvOptions(for look: Look) -> [(String, String)] {
        let scale = (Double(look.baseSize) / 55.0) * safeScale(look.scale)
        let position = look.adjustments.position
        func hex(_ rgb: String, alpha: Double) -> String {
            String(format: "#%02X", Int((255 * alpha).rounded())) + rgb.dropFirst()
        }
        let color = look.textAlpha == 1 ? look.rgb : hex(look.rgb, alpha: look.textAlpha)
        var opts: [(String, String)] = [
            ("sub-font", mpvFontName(for: look.font)),
            ("sub-font-size", "55"),
            ("sub-scale", String(format: "%.3f", scale)),
            ("sub-color", color),
            ("sub-bold", look.adjustments.bold ? "yes" : "no"),
            ("sub-pos", position.mpv),
            ("secondary-sub-pos", position == .top ? "100" : "0"),
            ("sub-border-color", "#000000"),
            ("sub-border-size", String(look.edgeWidth)),
        ]
        for (key, value) in mpvBackgroundOptions(background: look.background, font: look.font) {
            if key == "sub-back-color", look.boxAlpha > 0 {
                opts.append((key, hex("#000000", alpha: look.boxAlpha)))
            } else if key == "sub-shadow-offset", look.boxAlpha == 0, look.edgeWidth == 0 {
                opts.append((key, "0"))
            } else {
                opts.append((key, value))
            }
        }
        return opts
    }
}
