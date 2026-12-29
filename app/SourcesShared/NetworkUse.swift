import Foundation

/// This device's explicit automatic-trailer preference. Network cost is informational for everything else.
struct NetworkUse: Equatable, Sendable {
    static let settingKey = "vortx.networkUse.v1"

    enum Mode: String, CaseIterable, Sendable {
        case usual, metered, always

        init(stored: String?) {
            self = stored.flatMap(Self.init(rawValue:)) ?? .usual
        }

        static func deviceChoice(in defaults: UserDefaults, domain: String?) -> Self {
            guard let domain else { return .usual }
            // Ignore registration and global defaults. Only a saved choice in this app counts.
            return Mode(stored: defaults.persistentDomain(forName: domain)?[NetworkUse.settingKey] as? String)
        }
    }

    enum Cost: Sendable {
        case unknown, offline, limited, metered, unmetered

        init(online: Bool, constrained: Bool, expensive: Bool, cellular: Bool) {
            if !online { self = .offline }
            else if constrained { self = .limited }
            else if expensive || cellular { self = .metered }
            else { self = .unmetered }
        }
    }

    var mode: Mode
    var cost: Cost = .unknown

    var pausesAutomaticTrailers: Bool {
        mode == .always || (mode == .metered && cost != .unmetered)
    }
}
