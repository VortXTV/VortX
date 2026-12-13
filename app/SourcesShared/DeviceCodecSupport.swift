import CryptoKit
import Foundation

/// The fields a command or item type must carry and may carry, besides `type`.
struct CodecFields: Equatable, Sendable {
    let required: [String]
    let optional: [String]

    init(_ required: [String], optional: [String] = []) {
        self.required = required
        self.optional = optional
    }
}

/// One canonical JSON value: the only shapes either codec carries.
enum CanonicalValue: Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case string(String)
    case array([CanonicalValue])
    case object(CanonicalObject)

    var string: String? { if case .string(let value) = self { return value } else { return nil } }
    var integer: Int64? { if case .integer(let value) = self { return value } else { return nil } }
    var bool: Bool? { if case .bool(let value) = self { return value } else { return nil } }
    var array: [CanonicalValue]? { if case .array(let value) = self { return value } else { return nil } }
    var object: CanonicalObject? { if case .object(let value) = self { return value } else { return nil } }
    var isNull: Bool { if case .null = self { return true } else { return false } }
}

/// A JSON object whose keys are matched by their exact UTF-8 bytes. Swift's own String equality treats canonically
/// equivalent text as equal (the Kelvin sign matches "K"), which no other twin does, so wire keys never use it.
struct CanonicalObject: Sendable {
    struct Member: Sendable {
        let key: String
        let value: CanonicalValue
    }

    let members: [Member]

    init(members: [Member]) {
        self.members = members
    }

    init(_ pairs: [(String, CanonicalValue)]) {
        members = pairs.map { Member(key: $0.0, value: $0.1) }
    }

    var keys: [String] { members.map(\.key) }

    subscript(key: String) -> CanonicalValue? {
        members.first { DeviceCodecSupport.same($0.key, key) }?.value
    }

    func has(_ key: String) -> Bool { members.contains { DeviceCodecSupport.same($0.key, key) } }
}

/// Shared building blocks for the device link command codec (`DeviceLinkWire`) and the send-to-TV envelope
/// (`SendToTVEnvelope`): the Apple twin of DeviceCodecSupport.kt and deviceCodec.ts. One canonical JSON form that
/// every twin writes and accepts byte for byte (sorted keys, no spaces, safe integers only, strict UTF-8), strict
/// unpadded base64url, a constant time comparison, HKDF-SHA256 and AES-256-GCM over CryptoKit.
///
/// Dark: nothing in the app calls this yet. The relays that would carry these frames do not exist.
enum DeviceCodecSupport {
    static let maxSafeInteger: Int64 = 9_007_199_254_740_991

    /// The deepest nesting any codec needs: a payload object, its item list, one item object.
    static let canonicalMaxDepth = 3

    // The Unicode space separators, the line and paragraph separators and the byte order mark. Every twin uses this
    // one set, because each platform's own trim differs (only JavaScript drops U+FEFF). Controls are refused first.
    private static let blankCodePoints: Set<UInt32> = Set<UInt32>([0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF])
        .union(UInt32(0x2000)...UInt32(0x200A))

    // MARK: Text rules

    /// Exact byte equality, for every comparison of text that came off the wire.
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// C0 and C1 control characters, which no codec field accepts.
    static func hasControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value <= 0x1F || (0x7F...0x9F).contains($0.value) }
    }

    /// True when every character is a space of some kind, so a name would show as nothing.
    static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { blankCodePoints.contains($0.value) }
    }

    /// Every character is printable ASCII from `low` (0x21 leaves out the space) to 0x7E.
    static func isPrintableASCII(_ text: String, low: UInt32 = 0x21) -> Bool {
        text.unicodeScalars.allSatisfy { (low...0x7E).contains($0.value) }
    }

    /// Text of `minimum` to `maximum` UTF-8 bytes with no control characters.
    static func isBoundedText(_ value: CanonicalValue?, minimum: Int, maximum: Int) -> Bool {
        guard let text = value?.string, !hasControl(text) else { return false }
        return (minimum...maximum).contains(text.utf8.count)
    }

    static func inRange(_ value: CanonicalValue?, _ range: ClosedRange<Int64>) -> Bool {
        guard let number = value?.integer else { return false }
        return range.contains(number)
    }

    // MARK: Comparisons

    /// Equal lengths are compared without an early exit, so the time taken never depends on where bytes differ.
    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(a, b) { difference |= left ^ right }
        return difference == 0
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool { constantTimeEquals(Data(a.utf8), Data(b.utf8)) }

    // MARK: Base64url, unpadded and canonical

    static func base64URL(_ data: Data) -> String {
        var text = data.base64EncodedString()
        text = text.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        while text.hasSuffix("=") { text.removeLast() }
        return text
    }

    /// Nil for padding, the standard alphabet, stray low bits or any other non-canonical spelling.
    static func data(base64URL text: String) -> Data? {
        let allowed = text.utf8.allSatisfy { byte in
            (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x2D || byte == 0x5F
        }
        guard allowed, text.utf8.count % 4 != 1 else { return nil }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        guard let decoded = Data(base64Encoded: standard), same(base64URL(decoded), text) else { return nil }
        return decoded
    }

    // MARK: Canonical JSON

    static func bytesPrecede(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

    /// The one byte form every twin writes. Nil when a number is unsafe or the nesting is too deep.
    static func canonicalEncode(_ value: CanonicalValue) -> Data? {
        var out: [UInt8] = []
        guard encode(value, depth: 0, into: &out) else { return nil }
        return Data(out)
    }

    private static func encode(_ value: CanonicalValue, depth: Int, into out: inout [UInt8]) -> Bool {
        switch value {
        case .null:
            out += Array("null".utf8)
        case .bool(let flag):
            out += Array((flag ? "true" : "false").utf8)
        case .integer(let number):
            guard (-maxSafeInteger...maxSafeInteger).contains(number) else { return false }
            out += Array(String(number).utf8)
        case .string(let text):
            appendString(text, into: &out)
        case .array(let elements):
            guard depth + 1 <= canonicalMaxDepth else { return false }
            out.append(0x5B)
            for (index, element) in elements.enumerated() {
                if index > 0 { out.append(0x2C) }
                guard encode(element, depth: depth + 1, into: &out) else { return false }
            }
            out.append(0x5D)
        case .object(let object):
            guard depth + 1 <= canonicalMaxDepth else { return false }
            out.append(0x7B)
            let sorted = object.members.sorted { bytesPrecede($0.key, $1.key) }
            for (index, member) in sorted.enumerated() {
                if index > 0 { out.append(0x2C) }
                appendString(member.key, into: &out)
                out.append(0x3A)
                guard encode(member.value, depth: depth + 1, into: &out) else { return false }
            }
            out.append(0x7D)
        }
        return true
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let shortEscapeOut: [UInt32: UInt8] = [0x22: 0x22, 0x5C: 0x5C, 0x08: 0x62, 0x0C: 0x66, 0x0A: 0x6E, 0x0D: 0x72, 0x09: 0x74]

    /// Escapes exactly as JSON.stringify does: short forms for seven characters, u00xx for other controls.
    private static func appendString(_ text: String, into out: inout [UInt8]) {
        out.append(0x22)
        for scalar in text.unicodeScalars {
            if let short = shortEscapeOut[scalar.value] {
                out += [0x5C, short]
            } else if scalar.value < 0x20 {
                out += [0x5C, 0x75, 0x30, 0x30, hexDigits[Int(scalar.value >> 4)], hexDigits[Int(scalar.value & 0xF)]]
            } else if scalar.value < 0x80 {
                out.append(UInt8(scalar.value))
            } else {
                UTF8.encode(scalar) { out.append($0) }
            }
        }
        out.append(0x22)
    }

    /// The object when `data` is exactly its own canonical form (strict UTF-8 included), else nil.
    static func canonicalParseObject(_ data: Data) -> CanonicalObject? {
        var parser = CanonicalParser(bytes: Array(data))
        return parser.parse()?.object
    }

    /// Decodes UTF-8 only when it is well formed: no overlong forms, encoded surrogates or values past U+10FFFF.
    static func strictUTF8(_ bytes: [UInt8]) -> String? {
        func continuation(_ index: Int, _ range: ClosedRange<UInt8> = 0x80...0xBF) -> Bool {
            index < bytes.count && range.contains(bytes[index])
        }
        var i = 0
        while i < bytes.count {
            let lead = bytes[i]
            let length: Int
            switch lead {
            case 0x00...0x7F: length = 1
            case 0xC2...0xDF: guard continuation(i + 1) else { return nil }; length = 2
            case 0xE0: guard continuation(i + 1, 0xA0...0xBF), continuation(i + 2) else { return nil }; length = 3
            case 0xE1...0xEC, 0xEE...0xEF: guard continuation(i + 1), continuation(i + 2) else { return nil }; length = 3
            case 0xED: guard continuation(i + 1, 0x80...0x9F), continuation(i + 2) else { return nil }; length = 3
            case 0xF0: guard continuation(i + 1, 0x90...0xBF), continuation(i + 2), continuation(i + 3) else { return nil }; length = 4
            case 0xF1...0xF3: guard continuation(i + 1), continuation(i + 2), continuation(i + 3) else { return nil }; length = 4
            case 0xF4: guard continuation(i + 1, 0x80...0x8F), continuation(i + 2), continuation(i + 3) else { return nil }; length = 4
            default: return nil
            }
            i += length
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Crypto

    static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var out = Data(capacity: count)
        for _ in 0..<count { out.append(UInt8.random(in: UInt8.min...UInt8.max, using: &generator)) }
        return out
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    /// HKDF-SHA256 (RFC 5869), extract then expand, to `length` bytes.
    static func hkdfSHA256(ikm: Data, salt: Data, info: Data, length: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: info, outputByteCount: length)
        return key.withUnsafeBytes { Data($0) }
    }

    /// AES-256-GCM: ciphertext followed by the 16 byte tag. Nil only for a wrong sized key or nonce.
    static func aesGCMSeal(key: Data, nonce: Data, plaintext: Data, aad: Data) -> Data? {
        guard key.count == 32, let gcmNonce = try? AES.GCM.Nonce(data: nonce),
              let sealed = try? AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: gcmNonce, authenticating: aad)
        else { return nil }
        return sealed.ciphertext + sealed.tag
    }

    /// Nil on any failure: wrong key, changed bytes or a different binding.
    static func aesGCMOpen(key: Data, nonce: Data, sealed: Data, aad: Data) -> Data? {
        guard key.count == 32, sealed.count >= 16, let gcmNonce = try? AES.GCM.Nonce(data: nonce) else { return nil }
        let split = sealed.count - 16
        guard let box = try? AES.GCM.SealedBox(nonce: gcmNonce, ciphertext: sealed.prefix(split), tag: sealed.suffix(16)) else {
            return nil
        }
        return try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }
}

/// Reads exactly the canonical form and nothing else.
private struct CanonicalParser {
    let bytes: [UInt8]
    var position = 0

    private static let shortEscapeIn: [UInt8: UInt8] = [0x22: 0x22, 0x5C: 0x5C, 0x62: 0x08, 0x66: 0x0C, 0x6E: 0x0A, 0x72: 0x0D, 0x74: 0x09]
    private static let shortEscaped: Set<UInt8> = [0x08, 0x09, 0x0A, 0x0C, 0x0D]
    private static let lowerHex: [UInt8] = Array("0123456789abcdef".utf8)

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func parse() -> CanonicalValue? {
        guard let value = value(depth: 0), position == bytes.count else { return nil }
        return value
    }

    private func at(_ index: Int) -> UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func literal(_ word: String, _ value: CanonicalValue) -> CanonicalValue? {
        let expected = Array(word.utf8)
        guard position + expected.count <= bytes.count, Array(bytes[position..<position + expected.count]) == expected else { return nil }
        position += expected.count
        return value
    }

    private mutating func value(depth: Int) -> CanonicalValue? {
        guard let byte = at(position) else { return nil }
        switch byte {
        case 0x7B: return object(depth: depth + 1)
        case 0x5B: return array(depth: depth + 1)
        case 0x22: return string().map(CanonicalValue.string)
        case 0x74: return literal("true", .bool(true))
        case 0x66: return literal("false", .bool(false))
        case 0x6E: return literal("null", .null)
        case 0x2D, 0x30...0x39: return integer().map(CanonicalValue.integer)
        default: return nil
        }
    }

    private mutating func object(depth: Int) -> CanonicalValue? {
        guard depth <= DeviceCodecSupport.canonicalMaxDepth else { return nil }
        position += 1
        var members: [CanonicalObject.Member] = []
        if at(position) == 0x7D {
            position += 1
            return .object(CanonicalObject(members: members))
        }
        var previous: ArraySlice<UInt8>?
        while true {
            let start = position
            guard let key = string() else { return nil }
            let keyBytes = bytes[start..<position]
            if let previous, !previous.lexicographicallyPrecedes(keyBytes) { return nil }
            previous = keyBytes
            guard at(position) == 0x3A else { return nil }
            position += 1
            guard let member = value(depth: depth) else { return nil }
            members.append(CanonicalObject.Member(key: key, value: member))
            let next = at(position)
            position += 1
            if next == 0x7D { return .object(CanonicalObject(members: members)) }
            guard next == 0x2C else { return nil }
        }
    }

    private mutating func array(depth: Int) -> CanonicalValue? {
        guard depth <= DeviceCodecSupport.canonicalMaxDepth else { return nil }
        position += 1
        var elements: [CanonicalValue] = []
        if at(position) == 0x5D {
            position += 1
            return .array(elements)
        }
        while true {
            guard let element = value(depth: depth) else { return nil }
            elements.append(element)
            let next = at(position)
            position += 1
            if next == 0x5D { return .array(elements) }
            guard next == 0x2C else { return nil }
        }
    }

    private mutating func string() -> String? {
        guard at(position) == 0x22 else { return nil }
        position += 1
        var collected: [UInt8] = []
        while true {
            guard let byte = at(position) else { return nil }
            position += 1
            if byte == 0x22 { return DeviceCodecSupport.strictUTF8(collected) }
            if byte < 0x20 { return nil }
            if byte != 0x5C {
                collected.append(byte)
                continue
            }
            guard let escape = at(position) else { return nil }
            position += 1
            if let short = Self.shortEscapeIn[escape] {
                collected.append(short)
                continue
            }
            guard escape == 0x75, position + 4 <= bytes.count else { return nil }
            let digits = Array(bytes[position..<position + 4])
            position += 4
            guard digits[0] == 0x30, digits[1] == 0x30,
                  let high = Self.lowerHex.firstIndex(of: digits[2]), let low = Self.lowerHex.firstIndex(of: digits[3]) else { return nil }
            let unit = UInt8(high * 16 + low)
            guard unit < 0x20, !Self.shortEscaped.contains(unit) else { return nil }
            collected.append(unit)
        }
    }

    private mutating func integer() -> Int64? {
        let start = position
        if at(position) == 0x2D { position += 1 }
        let first = position
        while let byte = at(position), (0x30...0x39).contains(byte) { position += 1 }
        let digits = position - first
        guard digits > 0, digits <= 16 else { return nil }
        if bytes[first] == 0x30, digits > 1 || first > start { return nil }
        guard let text = String(bytes: bytes[start..<position], encoding: .ascii), let number = Int64(text),
              (-DeviceCodecSupport.maxSafeInteger...DeviceCodecSupport.maxSafeInteger).contains(number) else { return nil }
        return number
    }
}
