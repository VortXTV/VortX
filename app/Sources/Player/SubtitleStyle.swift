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
        var secondaryMPV: String { self == .top ? "100" : "0" }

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

    enum Backdrop: String, Codable, CaseIterable {
        case black, navy, charcoal, plum
        var hex: String {
            switch self {
            case .black: "#000000"
            case .navy: "#10213D"
            case .charcoal: "#30343B"
            case .plum: "#412844"
            }
        }
    }
    enum Shadow: String, Codable { case soft, deep, off }

    static func isPortrait(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > size.width
    }

    struct Adjustments: Codable, Equatable {
        var position = Position.bottom
        var bold = false
        var edge = Edge.automatic
        var opacity = Opacity.full
        var fill = Fill.automatic
        // An older saved position applies to both orientations until the first independent edit.
        var portrait: Position?
        var backdrop: Backdrop?
        var shadow: Shadow?
        var fontID: UUID?

        func position(in size: CGSize) -> Position {
            SubtitleStyle.isPortrait(size) ? portrait ?? position : position
        }

        func placing(_ value: Position, portrait vertical: Bool) -> Self {
            var next = self
            next.portrait = vertical ? value : portrait ?? position
            if !vertical { next.position = value }
            return next
        }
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

        var supported: Bool {
            fonts.contains { $0.id == font } && sizes.contains { $0.id == size } &&
                colors.contains { $0.id == color } && backgrounds.contains { $0.id == background } &&
                brightnessLevels.contains { $0.id == brightness } && sizeScaleRange.contains(scale)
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
        var boxRGB: String { (adjustments.backdrop ?? .black).hex }
        var drawsShadow: Bool {
            boxAlpha == 0 && (adjustments.shadow.map { $0 != .off } ?? (edgeWidth > 0))
        }
        var deepShadow: Bool {
            adjustments.shadow.map { $0 == .deep } ?? (font == "classic" || adjustments.edge == .strong)
        }
        var edgeWidth: Int {
            switch background == "outline" ? adjustments.edge : .automatic {
            case .automatic: return font == "classic" ? 3 : 2
            case .strong: return 5
            case .off: return 0
            }
        }
    }

    struct Preset: Codable, Equatable, Identifiable {
        let id: UUID
        var name: String
        var look: Look

        static let limit = 12
        static func normalized(_ raw: String) -> String? {
            guard raw.utf8.count <= 256,
                  !raw.unicodeScalars.contains(where: {
                      $0.properties.isBidiControl || $0.properties.generalCategory == .control ||
                      CharacterSet.newlines.contains($0)
                  }) else { return nil }
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.count <= 40, name.unicodeScalars.contains(where: {
                !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint
            }) else { return nil }
            return name
        }
    }

    /// Device-local and account-qualified. Optional additions keep old quick slots readable.
    struct Local: Codable, Equatable {
        var adjustments = Adjustments()
        var first: Look?
        var second: Look?
        var named: [Preset]?
        var positionLocked: Bool?
        var sizeLocked: Bool?
        var importedFont: UUID?
        var privateStamp: String?

        mutating func clearFont() {
            importedFont = nil
            adjustments.fontID = nil
            first?.adjustments.fontID = nil
            second?.adjustments.fontID = nil
            named = named?.map { preset in
                var next = preset
                next.look.adjustments.fontID = nil
                return next
            }
        }

        mutating func clearPrivateLibrary() {
            named = nil
            privateStamp = nil
            clearFont()
        }

        var presets: [Preset] { named ?? [] }
        func availableName(_ raw: String, excluding id: UUID? = nil) -> String? {
            guard let name = Preset.normalized(raw), !presets.contains(where: {
                $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) else { return nil }
            return name
        }

        static let prefix = "stremiox.profile.subtitleLooks.v1."
        static func read(_ viewer: String?, defaults: UserDefaults = .standard) -> Self {
            guard let viewer, let data = defaults.data(forKey: prefix + viewer),
                  data.count <= 64 * 1024,
                  var record = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            let entries = record.presets
            if entries.count > Preset.limit || Set(entries.map(\.id)).count != entries.count ||
                !entries.allSatisfy({
                    $0.look.supported && ($0.look.adjustments.fontID == nil || $0.look.adjustments.fontID == record.importedFont) &&
                        record.availableName($0.name, excluding: $0.id) == $0.name
                }) {
                record.named = nil
            }
            return record
        }
        @discardableResult
        func store(_ viewer: String, defaults: UserDefaults = .standard) -> Bool {
            guard let data = try? JSONEncoder().encode(self), data.count <= 64 * 1024 else { return false }
            let key = Self.prefix + viewer
            defaults.set(data, forKey: key)
            return defaults.data(forKey: key) == data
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
    /// Keep the 55px base and use each track's own scale so bitmap captions also respond to size.
    /// For primary ASS the renderer distinguishes dialogue from positioned signs. Secondary text
    /// keeps the player's opposite-edge layout for reading two languages together.
    static var mpvOptions: [(String, String)] { mpvOptions(for: .read(Adjustments())) }

    static func mpvOptions(for look: Look, viewport: CGSize = CGSize(width: 0, height: 0)) -> [(String, String)] {
        let scale = String(format: "%.3f", (Double(look.baseSize) / 55.0) * safeScale(look.scale))
        let position = look.adjustments.position(in: viewport)
        func hex(_ rgb: String, alpha: Double) -> String {
            String(format: "#%02X", Int((255 * alpha).rounded())) + rgb.dropFirst()
        }
        let color = look.textAlpha == 1 ? look.rgb : hex(look.rgb, alpha: look.textAlpha)
        var opts: [(String, String)] = [
            ("sub-font", mpvFontName(for: look.font)),
            ("sub-font-size", "55"),
            ("sub-ass-override", "scale"),
            ("sub-scale-signs", "no"),
            ("sub-scale", scale),
            ("secondary-sub-scale", scale),
            ("sub-color", color),
            ("sub-bold", look.adjustments.bold ? "yes" : "no"),
            ("sub-pos", position.mpv),
            ("secondary-sub-pos", position.secondaryMPV),
            ("sub-border-color", "#000000"),
            ("sub-border-size", String(look.edgeWidth)),
        ]
        for (key, value) in mpvBackgroundOptions(background: look.background, font: look.font) {
            if key == "sub-back-color", look.boxAlpha > 0 {
                opts.append((key, hex(look.boxRGB, alpha: look.boxAlpha)))
            } else if key == "sub-back-color", let shadow = look.adjustments.shadow {
                opts.append((key, shadow == .off ? "#00000000" : shadow == .deep ? "#CC000000" : "#80000000"))
            } else if key == "sub-shadow-offset", look.boxAlpha == 0 {
                opts.append((key, !look.drawsShadow ? "0" : look.adjustments.shadow == .deep ? "4"
                             : look.adjustments.shadow == .soft ? "2" : value))
            } else {
                opts.append((key, value))
            }
        }
        return opts
    }
}

extension SubtitleStyle.Local {
    /// A damaged or newer library must not invalidate the original adjustments or either quick slot.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        adjustments = try values.decode(SubtitleStyle.Adjustments.self, forKey: .adjustments)
        first = try? values.decode(SubtitleStyle.Look.self, forKey: .first)
        second = try? values.decode(SubtitleStyle.Look.self, forKey: .second)
        named = try? values.decode([SubtitleStyle.Preset].self, forKey: .named)
        positionLocked = try? values.decode(Bool.self, forKey: .positionLocked)
        sizeLocked = try? values.decode(Bool.self, forKey: .sizeLocked)
        importedFont = try? values.decode(UUID.self, forKey: .importedFont)
        privateStamp = try? values.decode(String.self, forKey: .privateStamp)
    }
}
