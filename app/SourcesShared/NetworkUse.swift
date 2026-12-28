/// This device's optional network work only. Never use this to rank or start a stream.
struct NetworkUse: Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case usual, metered, always

        init(stored: String?) {
            self = stored.flatMap(Self.init(rawValue:)) ?? .usual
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

    var saving: Bool {
        mode == .always || (mode == .metered && cost != .unmetered)
    }
}
