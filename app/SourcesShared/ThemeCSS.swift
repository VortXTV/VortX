import Foundation

/// The custom web styles cleaner for version 1 theme files (the `webCss` block). Apple devices never apply web styles,
/// but they read, check and pass on theme files, so they clean the styles exactly as the web does and every device
/// writes the same theme back out. The rules are an allowlist (see webapp/src/lib/themeCss.ts for the full reasoning,
/// and android ThemeCss.kt for the third twin):
///
/// - Comments, and every removed piece, become one space, so two halves can never join into a new word.
/// - Text inside quotes is kept, with `<` written as the CSS escape `\3c ` (same meaning).
/// - Backslash escapes outside quotes are removed.
/// - Only the @ rules in `allowedAtRules` stay; any other @ rule (with @import first among them) goes whole.
/// - Only the functions in `allowedFunctions` stay; any other goes with its brackets. `url()` stays only for a built
///   in image (a data:image link of a type in `allowedDataImages`), with `<` percent encoded.
/// - Control characters and a `<` outside quotes are removed.
///
/// The steps work on UTF-16 units, like the web and Android twins, so all three agree character for character.
enum ThemeCSS {
    static let allowedAtRules = ["media", "supports", "keyframes", "-webkit-keyframes", "container", "layer"]

    static let allowedFunctions = [
        "rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch", "color", "color-mix", "light-dark",
        "calc", "min", "max", "clamp", "round", "mod", "rem", "abs", "sign", "sin", "cos", "tan", "asin", "acos", "atan",
        "atan2", "pow", "sqrt", "hypot", "log", "exp",
        "var", "env",
        "linear-gradient", "radial-gradient", "conic-gradient", "repeating-linear-gradient", "repeating-radial-gradient",
        "repeating-conic-gradient",
        "translate", "translatex", "translatey", "translatez", "translate3d", "rotate", "rotatex", "rotatey", "rotatez",
        "rotate3d", "scale", "scalex", "scaley", "scalez", "scale3d", "skew", "skewx", "skewy", "matrix", "matrix3d",
        "perspective",
        "cubic-bezier", "steps", "linear",
        "blur", "brightness", "contrast", "drop-shadow", "grayscale", "hue-rotate", "invert", "opacity", "saturate", "sepia",
        "minmax", "repeat", "fit-content", "counter", "counters",
        "inset", "circle", "ellipse", "polygon",
        "not", "is", "where", "has", "nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type", "lang", "dir",
        "selector",
    ]

    static let allowedDataImages = ["png", "jpeg", "gif", "webp", "avif", "svg+xml"]

    /// The web styles notes, in the order a theme lists them (each at most once).
    static let noteOrder = ["webCssImport", "webCssLinks", "webCssRules", "webCssFunctions", "webCssEscapes", "webCssCharacters"]

    private static let atRuleSet = Set(allowedAtRules)
    private static let functionSet = Set(allowedFunctions)
    private static let dataPrefixes: [[UInt16]] = allowedDataImages.flatMap {
        [Array("data:image/\($0);".utf16), Array("data:image/\($0),".utf16)]
    }

    /// Clean one theme's custom web styles. The result can be longer than the input, so the caller checks the 16 KB size
    /// cap on both.
    static func sanitize(_ input: String) -> (css: String, notes: [String]) {
        var flags = Set<String>()
        var cleaner = Cleaner(units: normalise(input, flags: &flags))
        let css = cleaner.run()
        flags.formUnion(cleaner.flags)
        return (css, noteOrder.filter { flags.contains($0) })
    }

    /// Line endings become \n (as CSS itself reads them) and control characters other than tab and \n go.
    private static func normalise(_ input: String, flags: inout Set<String>) -> [UInt16] {
        let units = Array(input.utf16)
        var out: [UInt16] = []
        out.reserveCapacity(units.count)
        var i = 0
        while i < units.count {
            let c = units[i]
            if c == 0x0D {
                out.append(0x0A)
                if i + 1 < units.count, units[i + 1] == 0x0A { i += 1 }
            } else if c == 0x0C {
                out.append(0x0A)
            } else if (c < 0x20 && c != 0x09 && c != 0x0A) || c == 0x7F {
                flags.insert("webCssCharacters")
            } else {
                out.append(c)
            }
            i += 1
        }
        return out
    }

    private static func isAsciiLetter(_ c: UInt16) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
    private static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }
    private static func isIdentStart(_ c: UInt16?) -> Bool {
        guard let c else { return false }
        return isAsciiLetter(c) || c == 0x5F || c == 0x2D || c >= 0x80
    }
    private static func isIdentChar(_ c: UInt16?) -> Bool { isIdentStart(c) || (c.map(isDigit) ?? false) }
    private static func isHex(_ c: UInt16?) -> Bool {
        guard let c else { return false }
        return isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66)
    }
    private static func isSpace(_ c: UInt16?) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A }

    /// ASCII only lower casing, so the answer never depends on the device's language.
    private static func asciiLower(_ units: ArraySlice<UInt16>) -> String {
        String(decoding: units.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }, as: UTF16.self)
    }

    private struct Cleaner {
        let s: [UInt16]
        var out: [UInt16] = []
        var flags = Set<String>()
        var i = 0

        init(units: [UInt16]) { s = units }

        private func at(_ j: Int) -> UInt16? { j >= 0 && j < s.count ? s[j] : nil }
        private mutating func emit(_ text: String) { out.append(contentsOf: text.utf16) }

        /// Past a quoted string that starts at `start`: its closing quote, a line end (left in place) or the end.
        private func skipString(_ start: Int) -> Int {
            let quote = s[start]
            var j = start + 1
            while j < s.count {
                let c = s[j]
                if c == quote { return j + 1 }
                if c == 0x0A { return j }
                j += c == 0x5C ? 2 : 1
            }
            return s.count
        }

        /// Past the bracket that closes one already open at `start`.
        private func skipBrackets(_ start: Int) -> Int {
            var depth = 1, j = start
            while j < s.count {
                let c = s[j]
                if c == 0x22 || c == 0x27 { j = skipString(j); continue }
                if c == 0x5C { j += 2; continue }
                if c == 0x28 { depth += 1 } else if c == 0x29 { depth -= 1; if depth == 0 { return j + 1 } }
                j += 1
            }
            return s.count
        }

        /// Past the brace that closes one already open at `start`.
        private func skipBlock(_ start: Int) -> Int {
            var depth = 1, j = start
            while j < s.count {
                let c = s[j]
                if c == 0x22 || c == 0x27 { j = skipString(j); continue }
                if c == 0x5C { j += 2; continue }
                if c == 0x7B { depth += 1 } else if c == 0x7D { depth -= 1; if depth == 0 { return j + 1 } }
                j += 1
            }
            return s.count
        }

        /// Past a removed @ rule: its `;` or its whole `{ }` block. A `}` that closes the outer block stays.
        private func skipAtRule(_ start: Int) -> Int {
            var depth = 0, j = start
            while j < s.count {
                let c = s[j]
                if c == 0x22 || c == 0x27 { j = skipString(j); continue }
                if c == 0x5C { j += 2; continue }
                if c == 0x28 {
                    depth += 1
                } else if c == 0x29 {
                    depth = max(0, depth - 1)
                } else if depth == 0 {
                    if c == 0x3B { return j + 1 }
                    if c == 0x7D { return j }
                    if c == 0x7B { return skipBlock(j + 1) }
                }
                j += 1
            }
            return s.count
        }

        private static func isBuiltInImage(_ link: ArraySlice<UInt16>) -> Bool {
            let lower = Array(link.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 })
            return ThemeCSS.dataPrefixes.contains { lower.starts(with: $0) }
        }

        /// `url(` with `start` just past the bracket: kept only for a built in image, otherwise removed with a note.
        private mutating func url(_ start: Int) -> Int {
            var k = start
            while ThemeCSS.isSpace(at(k)) { k += 1 }
            let quote = at(k)
            var link: ArraySlice<UInt16>?
            var end = -1
            if quote == 0x22 || quote == 0x27 {
                var e = k + 1
                while let c = at(e), c != quote, c != 0x0A, c != 0x5C { e += 1 }
                if at(e) == quote { link = s[(k + 1)..<e]; end = e + 1 }
            } else {
                var e = k
                while let c = at(e), ![0x20, 0x09, 0x0A, 0x29, 0x22, 0x27, 0x28, 0x5C].contains(c) { e += 1 }
                if e > k { link = s[k..<e]; end = e }
            }
            if let link {
                while ThemeCSS.isSpace(at(end)) { end += 1 }
                if at(end) == 0x29, Self.isBuiltInImage(link) {
                    let q: [UInt16] = (quote == 0x22 || quote == 0x27) ? [quote ?? 0x22] : []
                    emit("url(")
                    out.append(contentsOf: q)
                    for unit in link {
                        if unit == 0x3C { emit("%3C") } else { out.append(unit) }
                    }
                    out.append(contentsOf: q)
                    emit(")")
                    return end + 1
                }
            }
            flags.insert("webCssLinks")
            emit(" ")
            return skipBrackets(start)
        }

        /// A quoted string at `start`, kept as written but closed, with `<` written as `\3c `.
        private mutating func string(_ start: Int) -> Int {
            let quote = s[start]
            out.append(quote)
            var j = start + 1
            while j < s.count {
                let c = s[j]
                if c == quote { j += 1; break }
                if c == 0x0A { break }
                if c == 0x5C {
                    if j + 1 >= s.count { j += 1; break }
                    if s[j + 1] == 0x3C { emit("\\3c "); j += 2; continue }
                    out.append(contentsOf: s[j..<(j + 2)])
                    j += 2
                    continue
                }
                if c == 0x3C { emit("\\3c ") } else { out.append(c) }
                j += 1
            }
            out.append(quote)
            return j
        }

        /// A backslash escape outside quotes at `start`: removed whole (hex digits and one space, or one character).
        private mutating func escape(_ start: Int) -> Int {
            var j = start + 1
            if ThemeCSS.isHex(at(j)) {
                var e = j
                while e < s.count, e - j < 6, ThemeCSS.isHex(at(e)) { e += 1 }
                if ThemeCSS.isSpace(at(e)) { e += 1 }
                j = e
            } else if let c = at(j), c != 0x0A {
                let pair = (0xD800...0xDBFF).contains(c) && (at(j + 1).map { (0xDC00...0xDFFF).contains($0) } ?? false)
                j += pair ? 2 : 1
            }
            flags.insert("webCssEscapes")
            emit(" ")
            return j
        }

        private func identEnd(_ start: Int) -> Int {
            var e = start
            while ThemeCSS.isIdentChar(at(e)) { e += 1 }
            return e
        }

        mutating func run() -> String {
            while i < s.count {
                let c = s[i]
                if c == 0x2F, at(i + 1) == 0x2A {
                    var close = i + 2
                    while close + 1 < s.count, !(s[close] == 0x2A && s[close + 1] == 0x2F) { close += 1 }
                    i = close + 1 < s.count ? close + 2 : s.count
                    emit(" ")
                } else if c == 0x22 || c == 0x27 {
                    i = string(i)
                } else if c == 0x5C {
                    i = escape(i)
                } else if c == 0x3C {
                    flags.insert("webCssCharacters")
                    emit(" ")
                    i += 1
                } else if c == 0x40, ThemeCSS.isIdentStart(at(i + 1)) {
                    let end = identEnd(i + 1)
                    let lower = ThemeCSS.asciiLower(s[(i + 1)..<end])
                    if ThemeCSS.atRuleSet.contains(lower) {
                        out.append(contentsOf: s[i..<end])
                        i = end
                    } else {
                        flags.insert(lower == "import" ? "webCssImport" : "webCssRules")
                        emit(" ")
                        i = skipAtRule(end)
                    }
                } else if ThemeCSS.isIdentStart(c) {
                    let end = identEnd(i)
                    guard at(end) == 0x28 else {
                        out.append(contentsOf: s[i..<end])
                        i = end
                        continue
                    }
                    let lower = ThemeCSS.asciiLower(s[i..<end])
                    if lower == "url" {
                        i = url(end + 1)
                    } else if ThemeCSS.functionSet.contains(lower) {
                        out.append(contentsOf: s[i...end])
                        i = end + 1
                    } else {
                        flags.insert("webCssFunctions")
                        emit(" ")
                        i = skipBrackets(end + 1)
                    }
                } else {
                    out.append(c)
                    i += 1
                }
            }
            var lower = 0, upper = out.count
            while lower < upper, ThemeCSS.isSpace(out[lower]) { lower += 1 }
            while upper > lower, ThemeCSS.isSpace(out[upper - 1]) { upper -= 1 }
            return String(decoding: out[lower..<upper], as: UTF16.self)
        }
    }
}
