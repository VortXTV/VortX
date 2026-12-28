import Foundation
import CryptoKit

/// Cross-host, credential-free framing for the authenticated UUID-scoped profile overlay.
/// This is deliberately a binary value codec, not Foundation's JSON printer.
enum VortxProfileOverlayWitness {
    enum Failure: Error { case malformed }
    private static let maximumFrameBytes = 16_777_216
    private static let maximumNodes = 100_000
    // A cloud account can contain several profiles plus account-wide native history.
    private static let maximumAccountNodes = 250_000
    private static let maximumAccountNodesWithHistory = 1_000_000
    private enum Document { case standalone, account, retainedBaseline }
    private static let maximumDepth = 64
    private indirect enum Value { case null, bool(Bool), number(Double), string(String), array([Value]), object([(String, Value)]) }

    static func digest(json: Data) throws -> String {
        SHA256.hash(data: try framed(json: json)).map { String(format: "%02x", $0) }.joined()
    }

    /// Strictly decodes a raw JSON object for host ingress after the same duplicate-key, lexical
    /// number and resource checks used by witness framing. The returned Foundation shape is only
    /// for local projection; callers must retain the original bytes for raw-source provenance.
    /// A Unicode-equivalent Swift dictionary collision is refused rather than silently dropping a
    /// byte-distinct JSON key.
    static func decodeObject(json: Data) throws -> [String: Any] {
        try decodeObject(json: json, document: .standalone)
    }

    static func decodeAccountObject(json: Data) throws -> [String: Any] {
        try decodeObject(json: json, document: .account)
    }

    /// Only for prepared legacy material and the legacyImport.baseline detached at account bootstrap.
    static func decodeRetainedBaseline(json: Data) throws -> [String: Any] {
        try decodeObject(json: json, document: .retainedBaseline)
    }

    private static func decodeObject(json: Data, document: Document) throws -> [String: Any] {
        let ordinaryLimit = document == .account ? maximumAccountNodes : maximumNodes
        let ceiling = document == .standalone ? maximumNodes : maximumAccountNodesWithHistory
        var parser = try Parser(json, maximumNodes: ceiling)
        let value = try parser.value()
        try parser.finish()
        if parser.nodes > ordinaryLimit {
            let recognised = historyNodes(value, baselineOnly: document == .retainedBaseline)
            guard parser.nodes - recognised <= ordinaryLimit else { throw Failure.malformed }
        }
        if document == .account { try validateAccountOverlayBudgets(value) }
        // Parsing bounds raw input, while framing also accounts for type tags and length words.
        // Exercise the writer here as well so ingress cannot accept a document that the witness
        // codec would reject solely because its aggregate framed representation is too large.
        var writer = Writer()
        try writer.append(contentsOf: Array("vortx.profile-overlay/1".utf8) + [0])
        try writer.write(value)
        guard case .object(let pairs) = value, let object = try materialize(value) as? [String: Any], object.count == pairs.count else {
            throw Failure.malformed
        }
        return object
    }

    private static func member(_ key: String, of value: Value?) -> Value? {
        guard case .object(let pairs)? = value else { return nil }
        return pairs.first { $0.0 == key }?.1
    }

    /// Repeated title projections can dominate the document. Count only known scalar columns at
    /// their exact paths. Extensions, nested values, unrecognised rows and profile overlays still
    /// consume the ordinary budget. These are allocation limits, never import or owner authority.
    private static func historyNodes(_ root: Value, baselineOnly: Bool) -> Int {
        func validID(_ string: String) -> Bool {
            string.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
                && string.rangeOfCharacter(from: .controlCharacters) == nil
        }
        func text(_ key: String, _ value: Value) -> String? {
            guard case .string(let string)? = member(key, of: value), validID(string) else { return nil }
            return string
        }
        func pairs(_ value: Value?) -> [(String, Value)] {
            guard case .object(let pairs)? = value else { return [] }
            return pairs
        }
        func profiles(_ value: Value?) -> [Value] {
            pairs(value).compactMap { UUID(uuidString: $0.0) == nil ? nil : $0.1 }
        }
        let strings: Set<String> = ["id", "metaId", "videoId", "type", "name", "kind", "poster", "lastWatched", "v"]
        let flags: Set<String> = ["removed", "temp", "watched", "currentVideoWatched"]
        func columns(_ row: Value, _ keys: Set<String>) -> Int {
            var nodes = 0
            for (key, value) in pairs(row) where keys.contains(key) {
                switch value {
                case .null: break
                case .string where strings.contains(key) || key == "watched": break
                case .bool where flags.contains(key): break
                case .number where !strings.contains(key) && !flags.contains(key): break
                default: continue
                }
                nodes += 2 // one key and one value
            }
            return nodes
        }
        let library: Set<String> = ["id", "type", "name", "kind", "poster", "lastWatched", "t", "d", "v",
                                    "removed", "temp", "watched", "timesWatched", "currentVideoWatched"]
        let events: Set<String> = ["metaId", "videoId", "type", "name", "poster", "positionMs", "durationMs",
                                   "lastPlayedAtMs", "timesWatched", "watched", "markedAtMs", "resetAtMs", "removedAtMs", "updatedAt"]
        let clocks: Set<String> = ["removed_at", "resume_at", "times_watched", "resume_ms", "watched_at", "reset_at"]
        let stamps: Set<String> = ["addedAt", "valueAt", "removedAt"]
        func mediaType(_ row: Value) -> String? {
            guard let type = text("type", row), type == "movie" || type == "series" else { return nil }
            return type
        }
        func title(_ row: Value) -> Int {
            guard text("id", row) != nil, mediaType(row) != nil else { return 0 }
            return 1 + columns(row, library)
        }
        func event(_ row: Value, contextKey: String? = nil) -> Int {
            guard let type = mediaType(row), let metaID = text("metaId", row) else { return 0 }
            // Both baseline and native movie rows can omit the video ID. A present
            // value must always be valid, and native contexts also have an exact key.
            let unit: String
            if type == "movie", member("videoId", of: row) == nil { unit = metaID }
            else if let videoID = text("videoId", row) { unit = videoID }
            else { return 0 }
            if let contextKey, !contextKey.utf8.elementsEqual(unit.utf8) { return 0 }
            return 1 + columns(row, events)
        }
        func rows(_ value: Value?, _ count: (Value) -> Int) -> Int {
            guard case .array(let values)? = value else { return 0 }
            return values.reduce(0) { $0 + count($1) }
        }
        let native = baselineOnly ? nil : member("nativeSync", of: root)
        let baseline = baselineOnly ? root : member("baseline", of: member("legacyImport", of: native))
        var count = 0
        if !baselineOnly {
            let vx = member("vortx", of: root)
            count += rows(member("library", of: root), title) + rows(member("library", of: vx), title)
            for (_, row) in pairs(member("ownerWatched", of: vx)) {
                guard text("t", row) != nil, text("v", row) != nil, text("a", row) != nil,
                      case .bool? = member("w", of: row), case .number(let at)? = member("u", of: row), at > 0 else { continue }
                count += 11 // row and the five checked fields
            }
        }
        for bucket in profiles(member("libraries", of: native)) {
            var matched = Set<String>()
            for (key, record) in pairs(member("records", of: bucket)) {
                guard let row = member("value", of: record), let id = text("id", row), let type = mediaType(row),
                      key == type + ":" + id else { continue }
                count += 1 + columns(row, library) + columns(record, stamps)
                matched.insert(key)
            }
            if case .array(let ids)? = member("ids", of: member("order", of: bucket)) {
                for case .string(let id) in ids where matched.remove(id) != nil { count += 1 }
            }
        }
        for bucket in profiles(member("watches", of: native)) {
            for (key, row) in pairs(member("contexts", of: bucket)) {
                count += event(row, contextKey: key)
            }
            for (key, row) in pairs(member("log", of: bucket)) where validID(key) {
                guard case .number? = member("resume_ms", of: row) else { continue }
                count += columns(row, clocks)
            }
        }
        for bucket in profiles(member("libraries", of: baseline)) { count += rows(member("items", of: bucket), title) }
        for bucket in profiles(member("watches", of: baseline)) { count += rows(bucket) { event($0) } }
        return count
    }

    private static func validateAccountOverlayBudgets(_ root: Value) throws {
        func nodeCount(_ value: Value) -> Int {
            switch value {
            case .object(let pairs): return pairs.reduce(1) { $0 + 1 + nodeCount($1.1) }
            case .array(let values): return values.reduce(1) { $0 + nodeCount($1) }
            default: return 1
            }
        }
        var counts: [UUID: Int] = [:]
        func add(_ carrier: Value?, containerNodes: Int) throws {
            guard case .object(let pairs)? = carrier else { return }
            for (key, value) in pairs {
                guard let id = UUID(uuidString: key) else { continue }
                let count = counts[id, default: 1] + containerNodes + nodeCount(value)
                guard count <= maximumNodes else { throw Failure.malformed }
                counts[id] = count
            }
        }
        // Count the synthetic overlay root once, and the key/object nodes on each path.
        try add(member("byProfile", of: member("vortx", of: root)), containerNodes: 5)
        try add(member("byProfile", of: member("removed", of: member("webProgress", of: root))), containerNodes: 7)
    }

    /// Internal so the focused conformance harness can independently check framing boundaries.
    static func framed(json: Data) throws -> Data {
        var parser = try Parser(json)
        let value = try parser.value()
        try parser.finish()
        var writer = Writer()
        try writer.append(contentsOf: Array("vortx.profile-overlay/1".utf8) + [0])
        try writer.write(value)
        return Data(writer.bytes)
    }

    private static func materialize(_ value: Value) throws -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let value): return NSNumber(value: value)
        case .number(let value): return NSNumber(value: value)
        case .string(let value): return value
        case .array(let values): return try values.map(materialize)
        case .object(let pairs):
            var object: [String: Any] = [:]
            for (key, value) in pairs {
                // Foundation/Swift key equality applies Unicode canonical equivalence. The parser
                // intentionally permits byte-distinct keys, so an ingress dictionary must refuse
                // this lossy representation rather than overwrite one of them.
                guard object[key] == nil else { throw Failure.malformed }
                object[key] = try materialize(value)
            }
            return object
        }
    }

    private struct Writer {
        var bytes: [UInt8] = []

        mutating func reserve(_ count: Int) throws {
            guard count >= 0, bytes.count <= VortxProfileOverlayWitness.maximumFrameBytes - count else { throw Failure.malformed }
        }

        mutating func append(_ byte: UInt8) throws {
            try reserve(1)
            bytes.append(byte)
        }

        mutating func append(contentsOf raw: [UInt8]) throws {
            try reserve(raw.count)
            bytes += raw
        }

        mutating func count(_ value: Int) throws {
            guard value >= 0 && value <= Int(UInt32.max) else { throw Failure.malformed }
            let n = UInt32(value)
            try append(contentsOf: [
                UInt8(truncatingIfNeeded: n >> 24),
                UInt8(truncatingIfNeeded: n >> 16),
                UInt8(truncatingIfNeeded: n >> 8),
                UInt8(truncatingIfNeeded: n)
            ])
        }

        mutating func string(_ value: String) throws {
            let raw = Array(value.utf8)
            try append(115)
            try count(raw.count)
            try append(contentsOf: raw)
        }

        mutating func write(_ value: Value) throws {
            switch value {
            case .null:
                try append(110)
            case .bool(false):
                try append(102)
            case .bool(true):
                try append(116)
            case .number(var number):
                guard number.isFinite, abs(number) <= 9_007_199_254_740_991 else { throw Failure.malformed }
                if number == 0 { number = 0 } // Normalize negative zero.
                try append(100)
                let bits = number.bitPattern
                try append(contentsOf: (0..<8).reversed().map { UInt8(truncatingIfNeeded: bits >> UInt64($0 * 8)) })
            case .string(let string):
                try self.string(string)
            case .array(let values):
                try append(97)
                try count(values.count)
                for value in values { try write(value) }
            case .object(let pairs):
                try append(111)
                try count(pairs.count)
                for (key, value) in pairs.sorted(by: { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }) {
                    try string(key)
                    try write(value)
                }
            }
        }
    }

    private struct Parser {
        let raw: [UInt8]
        let maximumNodes: Int
        var index = 0
        var nodes = 0

        init(_ data: Data, maximumNodes: Int = VortxProfileOverlayWitness.maximumNodes) throws {
            // Bound before materializing Data as an Array. The encoder's own aggregate frame limit
            // is stricter than any useful input size and avoids an attacker-controlled bulk copy.
            guard data.count <= VortxProfileOverlayWitness.maximumFrameBytes else { throw Failure.malformed }
            raw = Array(data)
            self.maximumNodes = maximumNodes
        }

        mutating func finish() throws {
            skip()
            guard index == raw.count else { throw Failure.malformed }
        }

        mutating func skip() {
            while index < raw.count && [9, 10, 13, 32].contains(raw[index]) { index += 1 }
        }

        mutating func node() throws {
            nodes += 1
            guard nodes <= maximumNodes else { throw Failure.malformed }
        }

        mutating func value(_ depth: Int = 0) throws -> Value {
            guard depth <= VortxProfileOverlayWitness.maximumDepth else { throw Failure.malformed }
            try node()
            skip()
            guard index < raw.count else { throw Failure.malformed }
            switch raw[index] {
            case 110: try literal("null"); return .null
            case 116: try literal("true"); return .bool(true)
            case 102: try literal("false"); return .bool(false)
            case 34: return .string(try string())
            case 91: return .array(try array(depth + 1))
            case 123: return .object(try object(depth + 1))
            case 45, 48...57: return .number(try number())
            default: throw Failure.malformed
            }
        }

        mutating func literal(_ text: String) throws {
            let bytes = Array(text.utf8)
            guard raw.dropFirst(index).starts(with: bytes) else { throw Failure.malformed }
            index += bytes.count
        }

        mutating func string() throws -> String {
            let start = index
            index += 1
            var escaped = false, plainASCII = true
            while index < raw.count {
                let byte = raw[index]
                index += 1
                if escaped { escaped = false; continue }
                if byte == 92 { plainASCII = false; escaped = true; continue }
                if byte >= 128 { plainASCII = false }
                if byte == 34 {
                    // Most keys and identifiers need neither escape processing nor a Foundation
                    // JSON round trip. Control characters are checked in the same scan below.
                    if plainASCII { return String(decoding: raw[(start + 1)..<(index - 1)], as: UTF8.self) }
                    let literal = Data(raw[start..<index])
                    guard let value = try? JSONSerialization.jsonObject(with: Data([91]) + literal + Data([93])) as? [String],
                          let string = value.first,
                          !string.unicodeScalars.contains(where: { $0.value >= 0xD800 && $0.value <= 0xDFFF }) else {
                        throw Failure.malformed
                    }
                    return string
                }
                if byte < 0x20 { throw Failure.malformed }
            }
            throw Failure.malformed
        }

        mutating func array(_ depth: Int) throws -> [Value] {
            index += 1
            skip()
            if index < raw.count && raw[index] == 93 { index += 1; return [] }
            var values: [Value] = []
            while true {
                values.append(try value(depth))
                skip()
                guard index < raw.count else { throw Failure.malformed }
                if raw[index] == 93 { index += 1; return values }
                guard raw[index] == 44 else { throw Failure.malformed }
                index += 1
            }
        }

        mutating func object(_ depth: Int) throws -> [(String, Value)] {
            index += 1
            skip()
            if index < raw.count && raw[index] == 125 { index += 1; return [] }
            var values: [(String, Value)] = []
            var keys = Set<Data>()
            while true {
                skip()
                guard index < raw.count && raw[index] == 34 else { throw Failure.malformed }
                let key = try string()
                try node() // Keys are explicitly counted by the grammar, as are values.
                guard keys.insert(Data(key.utf8)).inserted else { throw Failure.malformed }
                skip()
                guard index < raw.count && raw[index] == 58 else { throw Failure.malformed }
                index += 1
                values.append((key, try value(depth)))
                skip()
                guard index < raw.count else { throw Failure.malformed }
                if raw[index] == 125 { index += 1; return values }
                guard raw[index] == 44 else { throw Failure.malformed }
                index += 1
            }
        }

        mutating func number() throws -> Double {
            let start = index
            if raw[index] == 45 { index += 1 }
            guard index < raw.count else { throw Failure.malformed }
            if raw[index] == 48 {
                index += 1
            } else {
                guard (49...57).contains(raw[index]) else { throw Failure.malformed }
                while index < raw.count && (48...57).contains(raw[index]) { index += 1 }
            }
            if index < raw.count && raw[index] == 46 {
                index += 1
                let digits = index
                while index < raw.count && (48...57).contains(raw[index]) { index += 1 }
                guard index > digits else { throw Failure.malformed }
            }
            if index < raw.count && (raw[index] == 69 || raw[index] == 101) {
                index += 1
                if index < raw.count && (raw[index] == 43 || raw[index] == 45) { index += 1 }
                let digits = index
                while index < raw.count && (48...57).contains(raw[index]) { index += 1 }
                guard index > digits else { throw Failure.malformed }
            }
            let token = raw[start..<index]
            guard Self.isWithinExactMagnitude(token) else { throw Failure.malformed }
            let spelling = String(decoding: token, as: UTF8.self)
            guard let value = Double(spelling), value.isFinite, abs(value) <= 9_007_199_254_740_991 else { throw Failure.malformed }
            return value
        }

        /// Compares the original decimal token against 2^53-1 without Decimal's precision or
        /// exponent range limits. Zero remains valid at every exponent; otherwise the comparison
        /// only needs the first sixteen integral digits and any remaining non-zero fraction.
        private static func isWithinExactMagnitude(_ token: ArraySlice<UInt8>) -> Bool {
            let bytes = Array(token)
            var cursor = bytes[0] == 45 ? 1 : 0
            var exponentStart = bytes.count
            var decimalStart: Int?
            while cursor < bytes.count {
                if bytes[cursor] == 101 || bytes[cursor] == 69 { exponentStart = cursor; break }
                if bytes[cursor] == 46 { decimalStart = cursor }
                cursor += 1
            }
            let significandEnd = exponentStart
            let fractionalDigits = decimalStart.map { significandEnd - $0 - 1 } ?? 0
            var firstDigits: [UInt8] = []
            var significantDigits = 0
            var sawNonZero = false
            var nonZeroAfterFirstSixteen = false
            var position = bytes[0] == 45 ? 1 : 0
            while position < significandEnd {
                let digit = bytes[position]
                position += 1
                if digit == 46 { continue }
                if !sawNonZero {
                    if digit == 48 { continue }
                    sawNonZero = true
                }
                significantDigits += 1
                if firstDigits.count < 16 { firstDigits.append(digit) }
                else if digit != 48 { nonZeroAfterFirstSixteen = true }
            }
            if !sawNonZero { return true }

            var exponent = 0
            if exponentStart < bytes.count {
                var exponentPosition = exponentStart + 1
                let negative = exponentPosition < bytes.count && bytes[exponentPosition] == 45
                if exponentPosition < bytes.count && (bytes[exponentPosition] == 45 || bytes[exponentPosition] == 43) { exponentPosition += 1 }
                let cap = 20_000_000
                while exponentPosition < bytes.count {
                    let digit = Int(bytes[exponentPosition] - 48)
                    exponent = min(cap, exponent * 10 + digit)
                    exponentPosition += 1
                }
                if negative { exponent = -exponent }
            }
            let integralDigits = significantDigits + exponent - fractionalDigits
            if integralDigits < 16 { return true }
            if integralDigits > 16 { return false }
            let maximum = Array("9007199254740991".utf8)
            while firstDigits.count < 16 { firstDigits.append(48) }
            if firstDigits.lexicographicallyPrecedes(maximum) { return true }
            if maximum.lexicographicallyPrecedes(firstDigits) { return false }
            return !nonZeroAfterFirstSixteen
        }
    }
}
