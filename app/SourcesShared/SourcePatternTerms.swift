import Foundation

/// Only canonical literal terms travel. A missing value is an empty list. An invalid or
/// newer format must never be mistaken for a deletion by an older editor.
struct SourcePatternTerms: Equatable, Sendable {
    static let field = "sources.avoid.v1"
    static let empty = Self(terms: [])
    let terms: [String]
    private init(terms: [String]) { self.terms = terms }

    enum Failure: Error { case invalid, changed }
    var text: String { terms.joined(separator: "\n") }
    var wire: String? { terms.isEmpty ? nil : "v1\n" + text }

    static func parse(_ input: String) throws -> Self {
        guard (1...2048).contains(input.utf16.count) else { throw Failure.invalid }
        var terms = [String]()
        let spaces = CharacterSet(charactersIn: " ")
        for line in input.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            // The shared record must also compare byte-for-byte on UTF-16 clients.
            let term = line.trimmingCharacters(in: spaces).lowercased().precomposedStringWithCanonicalMapping
            if term.isEmpty { continue }
            var hasLetterOrDigit = false
            guard term.utf16.count <= 48 else { throw Failure.invalid }
            for character in term.unicodeScalars {
                guard character.value <= 0xffff else { throw Failure.invalid }
                switch character.properties.generalCategory {
                case .lowercaseLetter, .uppercaseLetter, .modifierLetter, .titlecaseLetter, .otherLetter, .decimalNumber:
                    hasLetterOrDigit = true
                default:
                    guard " ._+-".unicodeScalars.contains(character) else { throw Failure.invalid }
                }
            }
            guard hasLetterOrDigit else { throw Failure.invalid }
            if !terms.contains(term) { terms.append(term) }
            guard terms.count <= 32 else { throw Failure.invalid }
        }
        guard !terms.isEmpty else { throw Failure.invalid }
        return Self(terms: terms)
    }

    static func decode(_ raw: String?) throws -> Self {
        guard let raw else { return .empty }
        guard raw.hasPrefix("v1\n"), raw.utf16.count <= 2051 else { throw Failure.invalid }
        let result = try parse(String(raw.dropFirst(3)))
        guard result.wire?.utf8.elementsEqual(raw.utf8) == true else { throw Failure.invalid }
        return result
    }

    /// Missing is editable. An incompatible local value must survive without masking shared terms.
    static func localExceptions(_ raw: Any?) -> Self? {
        guard let raw else { return .empty }
        guard let string = raw as? String else { return nil }
        return try? decode(string)
    }

    func toggling(_ term: String) throws -> Self {
        if terms.contains(term) { return Self(terms: terms.filter { $0 != term }) }
        let candidate = try Self.parse(term)
        guard candidate.terms == [term], terms.count < 32 else { throw Failure.invalid }
        return Self(terms: terms + candidate.terms)
    }

    func active(except local: Self, enabled: Bool, kids: Bool = false) -> [String] {
        guard enabled else { return [] }
        return kids ? terms : terms.filter { !local.terms.contains($0) }
    }
}
