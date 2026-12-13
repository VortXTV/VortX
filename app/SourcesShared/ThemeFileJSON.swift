import Foundation

/// A small, strict JSON reader for theme files. `JSONSerialization` reads `true` as the number 1 and lets a file name
/// the same field twice, while other readers refuse that or keep the other copy, so a shared theme could look
/// different on two devices. This reader follows RFC 8259 exactly, keeps booleans and numbers apart, refuses
/// duplicate field names and anything nested deeper than the theme limit, and turns a lone surrogate escape into
/// U+FFFD. The Android (ThemeFileJson.kt) and web (themeJson.ts) twins follow the same rules.
enum ThemeFileJSON {
    indirect enum Value: Equatable, Sendable {
        case null
        case bool(Bool)
        case number(Double)
        case string(String)
        case array([Value])
        case object(Object)
    }

    /// A JSON object that keeps its fields in file order. Field names are matched on their exact UTF-16 code units, as
    /// on web and Android: Swift strings compare by how they look, so é written as one character and as e plus an accent
    /// would otherwise count as the same field and the file would be refused here alone.
    struct Object: Equatable, Sendable {
        private(set) var keys: [String] = []
        private var values: [[UInt16]: Value] = [:]

        subscript(key: String) -> Value? { values[Array(key.utf16)] }
        func has(_ key: String) -> Bool { values[Array(key.utf16)] != nil }

        /// False when the key is already there, spelt exactly the same (a duplicate field).
        fileprivate mutating func insert(_ key: String, _ value: Value) -> Bool {
            let spelling = Array(key.utf16)
            guard values[spelling] == nil else { return false }
            keys.append(key)
            values[spelling] = value
            return true
        }
    }

    /// The file's value, or nil when it isn't strict JSON within `maxDepth` levels. A leading byte order mark is skipped.
    static func read(_ text: String, maxDepth: Int) -> Value? {
        var units = Array(text.utf16)
        if units.first == 0xFEFF { units.removeFirst() }
        var reader = Reader(units: units, maxDepth: maxDepth)
        return reader.readDocument()
    }

    /// \" \\ \/ \b \f \n \r \t as UTF-16 units.
    private static let simpleEscapes: [UInt16: UInt16] = [0x22: 0x22, 0x5C: 0x5C, 0x2F: 0x2F, 0x62: 0x08, 0x66: 0x0C,
                                                          0x6E: 0x0A, 0x72: 0x0D, 0x74: 0x09]

    private struct Reader {
        let units: [UInt16]
        let maxDepth: Int
        var p = 0

        init(units: [UInt16], maxDepth: Int) {
            self.units = units
            self.maxDepth = maxDepth
        }

        private func at(_ i: Int) -> UInt16? { i < units.count ? units[i] : nil }

        mutating func readDocument() -> Value? {
            guard let value = value(depth: 0) else { return nil }
            space()
            return p == units.count ? value : nil
        }

        private mutating func space() {
            while let c = at(p), c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D { p += 1 }
        }

        private mutating func literal(_ word: String) -> Bool {
            let w = Array(word.utf16)
            guard p + w.count <= units.count, Array(units[p..<(p + w.count)]) == w else { return false }
            p += w.count
            return true
        }

        private mutating func value(depth: Int) -> Value? {
            space()
            guard let c = at(p) else { return nil }
            switch c {
            case 0x7B: return object(depth: depth + 1)
            case 0x5B: return array(depth: depth + 1)
            case 0x22: return string().map(Value.string)
            default:
                if literal("true") { return .bool(true) }
                if literal("false") { return .bool(false) }
                if literal("null") { return .null }
                return number()
            }
        }

        private func isDigit(_ i: Int) -> Bool { at(i).map { $0 >= 0x30 && $0 <= 0x39 } ?? false }

        /// -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
        private mutating func number() -> Value? {
            let start = p
            if at(p) == 0x2D { p += 1 }
            guard isDigit(p) else { return nil }
            if at(p) == 0x30 { p += 1 } else { while isDigit(p) { p += 1 } }
            if at(p) == 0x2E, isDigit(p + 1) {
                p += 1
                while isDigit(p) { p += 1 }
            }
            if at(p) == 0x65 || at(p) == 0x45 {
                var q = p + 1
                if at(q) == 0x2B || at(q) == 0x2D { q += 1 }
                if isDigit(q) {
                    p = q
                    while isDigit(p) { p += 1 }
                }
            }
            let lexeme = String(decoding: units[start..<p], as: UTF16.self)
            return Double(lexeme).map(Value.number)
        }

        private mutating func object(depth: Int) -> Value? {
            guard depth <= maxDepth else { return nil }
            p += 1
            var object = Object()
            space()
            if at(p) == 0x7D { p += 1; return .object(object) }
            while true {
                space()
                guard at(p) == 0x22, let key = string() else { return nil }
                space()
                guard at(p) == 0x3A else { return nil }
                p += 1
                guard let item = value(depth: depth), object.insert(key, item) else { return nil }
                space()
                let next = at(p)
                p += 1
                if next == 0x7D { return .object(object) }
                guard next == 0x2C else { return nil }
            }
        }

        private mutating func array(depth: Int) -> Value? {
            guard depth <= maxDepth else { return nil }
            p += 1
            var items: [Value] = []
            space()
            if at(p) == 0x5D { p += 1; return .array(items) }
            while true {
                guard let item = value(depth: depth) else { return nil }
                items.append(item)
                space()
                let next = at(p)
                p += 1
                if next == 0x5D { return .array(items) }
                guard next == 0x2C else { return nil }
            }
        }

        private func hex4(_ i: Int) -> UInt16? {
            guard i + 4 <= units.count else { return nil }
            var value: UInt16 = 0
            for unit in units[i..<(i + 4)] {
                let digit: UInt16
                switch unit {
                case 0x30...0x39: digit = unit - 0x30
                case 0x41...0x46: digit = unit - 0x41 + 10
                case 0x61...0x66: digit = unit - 0x61 + 10
                default: return nil
                }
                value = value * 16 + digit
            }
            return value
        }

        private mutating func string() -> String? {
            p += 1
            var out: [UInt16] = []
            while true {
                guard let c = at(p) else { return nil }
                if c == 0x22 { p += 1; return String(decoding: out, as: UTF16.self) }
                if c < 0x20 { return nil }
                if c != 0x5C { out.append(c); p += 1; continue }
                guard let e = at(p + 1) else { return nil }
                if let mapped = ThemeFileJSON.simpleEscapes[e] { out.append(mapped); p += 2; continue }
                guard e == 0x75, let unit = hex4(p + 2) else { return nil }
                p += 6
                if (0xD800...0xDBFF).contains(unit), at(p) == 0x5C, at(p + 1) == 0x75, let low = hex4(p + 2),
                   (0xDC00...0xDFFF).contains(low) {
                    out.append(contentsOf: [unit, low])
                    p += 6
                    continue
                }
                out.append((0xD800...0xDFFF).contains(unit) ? 0xFFFD : unit)
            }
        }
    }
}
