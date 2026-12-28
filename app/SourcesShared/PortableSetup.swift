import Foundation

/// A plain text setup file is also short enough to enter with a TV remote.
/// VX1 uses ordered, optional two-character choices. No keys or free text come from storage.
struct PortableSetup: Sendable {
    enum Screen { case compact, desktop, tv }
    enum Group: String, CaseIterable, Sendable {
        case gradient = "G", font = "F", sizing = "C", simple = "S", navigation = "N", margin = "M"

        var maximum: Int {
            switch self {
            case .gradient: 2
            case .font, .navigation: 3
            default: 1
            }
        }

        func supports(_ value: Int, on screen: Screen) -> Bool {
            switch self {
            case .font: value != 3 // Sans serif is a distinct Android choice.
            case .navigation: screen == .compact && value <= 1
            case .margin: screen == .tv
            default: true
            }
        }
    }

    static let limit = 32
    private(set) var choices: [Group: Int] = [:]

    init(_ options: SimpleViewOptions, screen: Screen) {
        choices[.gradient] = switch options.gradient { case .off: 0; case .dusk: 1; case .ocean: 2 }
        choices[.font] = switch options.typeface { case .standard: 0; case .serif: 1; case .rounded: 2 }
        choices[.sizing] = options.comfortable ? 1 : 0
        choices[.simple] = options.simple ? 1 : 0
        if screen == .compact { choices[.navigation] = options.compactTop ? 1 : 0 }
        if screen == .tv { choices[.margin] = options.safeMargins ? 1 : 0 }
    }

    init?(code: String) {
        guard code.utf8.count <= Self.limit, code.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let text = code.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n")).uppercased()
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.first == "VX1", parts.count > 1 else { return nil }
        for part in parts.dropFirst() {
            guard part.count == 2, let group = Group(rawValue: String(part.prefix(1))),
                  let value = Int(part.suffix(1)), (0...group.maximum).contains(value) else { return nil }
            choices[group] = value
        }
        // Repeated or reordered fields are ambiguous. Require a single canonical representation.
        guard self.code(Set(Group.allCases)) == text else { return nil }
    }

    func code(_ selected: Set<Group>) -> String? {
        let tokens = Group.allCases.compactMap { group in
            selected.contains(group) ? choices[group].map { group.rawValue + String($0) } : nil
        }
        return tokens.isEmpty ? nil : "VX1-" + tokens.joined(separator: "-")
    }

    func skipped(on screen: Screen) -> Set<Group> {
        Set(choices.compactMap { group, value in group.supports(value, on: screen) ? nil : group })
    }

    func applying(_ selected: Set<Group>, to original: SimpleViewOptions, screen: Screen) -> SimpleViewOptions {
        var next = original
        for (group, value) in choices where selected.contains(group) && group.supports(value, on: screen) {
            switch group {
            case .gradient: next.gradient = [.off, .dusk, .ocean][value]
            case .font: next.typeface = [.standard, .serif, .rounded][value]
            case .sizing: next.comfortable = value == 1
            case .simple: next.simple = value == 1
            case .navigation: next.compactTop = value == 1
            case .margin: next.safeMargins = value == 1
            }
        }
        return next
    }
}
