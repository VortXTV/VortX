import Foundation

/// Only the unmodified keys already understood by the player. A keyboard K, Space and the
/// remote's Play/Pause are three independent inputs even though their stock action is the same.
enum PlayerShortcutKey: String, CaseIterable, Sendable {
    case remotePlayPause, remoteLeft, remoteRight
    case space = " ", k, j, l, left, right, up, down, m, c, a, t, i, v, f
    case slower = "[", faster = "]", p, n, s

    var remote: Bool { self == .remotePlayPause || self == .remoteLeft || self == .remoteRight }
    var character: String? { rawValue.count == 1 ? rawValue : nil }

    init?(character: String) {
        guard character.count == 1 else { return nil }
        self.init(rawValue: character.lowercased())
    }

    var stock: PlayerKeyboardAction? {
        switch self {
        case .remotePlayPause: .playPause
        case .remoteLeft, .left: .seekBackward
        case .remoteRight, .right: .seekForward
        case .up: .volumeUp
        case .down: .volumeDown
        default: PlayerKeyboardAction(character: rawValue)
        }
    }
}

struct PlayerShortcutLayout: Equatable, Sendable {
    enum Device: CaseIterable, Sendable {
        case phone, legacyPhone, mac, tv

        static var current: Self {
            #if os(tvOS)
            .tv
            #elseif os(macOS)
            .mac
            #else
            if #available(iOS 17, *) { .phone } else { .legacyPhone }
            #endif
        }

        var actions: [PlayerKeyboardAction] {
            PlayerKeyboardAction.allCases.filter {
                switch $0 {
                case .back: false
                case .fullScreen: self == .mac
                case .volumeUp, .volumeDown, .mute: self != .tv
                default: true
                }
            }
        }

        var keys: [PlayerShortcutKey] {
            let supported = actions
            return PlayerShortcutKey.allCases.filter { key in
                if key.remote { return self == .tv }
                if self == .tv && key.character == nil { return false }
                return key.stock.map(supported.contains) == true
            }
        }
    }

    struct Pair: Codable, Equatable, Sendable {
        var short: PlayerKeyboardAction?
        var long: PlayerKeyboardAction?
        var conflict: Bool { short != nil && short == long }
    }

    let device: Device
    private(set) var overrides: [PlayerShortcutKey: Pair] = [:]

    init(device: Device = .current) { self.device = device }

    func pair(_ key: PlayerShortcutKey) -> Pair {
        overrides[key] ?? Pair(short: device == .legacyPhone ? nil : key.stock, long: nil)
    }

    var conflicts: [PlayerShortcutKey] { device.keys.filter { overrides[$0]?.conflict == true } }

    mutating func set(_ key: PlayerShortcutKey, long: Bool, action: PlayerKeyboardAction?) {
        guard device.keys.contains(key), action.map(device.actions.contains) != false else { return }
        var value = pair(key)
        if long { value.long = action } else { value.short = action }
        reset(key)
        if value != pair(key) { overrides[key] = value }
    }

    mutating func reset(_ key: PlayerShortcutKey) { overrides.removeValue(forKey: key) }

    fileprivate var data: Data? {
        guard !overrides.isEmpty, conflicts.isEmpty else { return nil }
        let values = Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.rawValue, $0.value) })
        return try? JSONEncoder().encode(values)
    }

    fileprivate init(device: Device, data: Data?) {
        self.init(device: device)
        guard let data, data.count <= 8192,
              let values = try? JSONDecoder().decode([String: Pair].self, from: data) else { return }
        var decoded = Self(device: device)
        let keys = Set(device.keys)
        let actions = Set(device.actions)
        for (name, value) in values {
            guard let key = PlayerShortcutKey(rawValue: name), keys.contains(key), !value.conflict,
                  value.short.map(actions.contains) != false, value.long.map(actions.contains) != false
            else { return }
            if value != pair(key) { decoded.overrides[key] = value }
        }
        self = decoded
    }
}

/// Only the account-scoped device key is stable. An open editor or pending hold also has to own
/// this exact visit, even after switching away and back to the same profile.
struct PlayerShortcutVisit: Hashable, Sendable {
    let key: String
    let owner: UInt64
    let selection: UUID
    static let prefix = "vortx.local.playerShortcuts.v1."
    var storageKey: String { Self.prefix + key }

    static func remove(viewerKey: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + viewerKey)
    }

    func load(device: PlayerShortcutLayout.Device = .current, defaults: UserDefaults = .standard) -> PlayerShortcutLayout {
        .init(device: device, data: defaults.data(forKey: storageKey))
    }

    @MainActor
    func save(_ draft: PlayerShortcutLayout, replacing saved: PlayerShortcutLayout, current: Self?,
              defaults: UserDefaults = .standard) -> Bool {
        guard current == self, draft.device == saved.device, draft.conflicts.isEmpty,
              load(device: draft.device, defaults: defaults) == saved else { return false }
        if draft.overrides.isEmpty {
            Self.remove(viewerKey: key, defaults: defaults)
        } else if let data = draft.data {
            defaults.set(data, forKey: storageKey)
        } else { return false }
        return load(device: draft.device, defaults: defaults) == draft
    }
}

struct PlayerShortcutBinding {
    let pair: PlayerShortcutLayout.Pair
    let perform: @MainActor (PlayerKeyboardAction, Bool) -> Void
}

/// A hold owns one physical down/up sequence. Only a dual binding delays a tap to key-up.
/// The timer and the release race through the same ticket on the main actor.
@MainActor
final class PlayerShortcutInput<ID: Hashable> {
    private struct Held {
        let ticket = UUID()
        let binding: PlayerShortcutBinding
        let start: TimeInterval
        var lastAction: TimeInterval
        var timer: Task<Void, Never>?
        var fired = false
    }

    private let now: () -> TimeInterval
    private var held: [ID: Held] = [:]
    private static var holdSeconds: TimeInterval { 0.5 }

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    func ticket(for id: ID) -> UUID? { held[id]?.ticket }

    func press(_ id: ID, repeating: Bool, binding: @autoclosure () -> PlayerShortcutBinding?) -> Bool {
        let time = now()
        if let active = held[id] {
            if repeating, active.binding.pair.long == nil, let action = active.binding.pair.short,
               action.repeats, time - active.lastAction >= 0.1 {
                held[id]?.lastAction = time
                active.binding.perform(action, true)
            }
            return true
        }
        guard let binding = binding() else { return false }
        guard !repeating else { return true }
        let item = Held(binding: binding, start: time, lastAction: time)
        held[id] = item
        if binding.pair.long != nil {
            let ticket = item.ticket
            held[id]?.timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.holdSeconds))
                guard !Task.isCancelled else { return }
                self?.fire(id, ticket: ticket)
            }
        } else if let action = binding.pair.short {
            binding.perform(action, false)
        }
        return true
    }

    func fire(_ id: ID, ticket: UUID) {
        guard let item = held[id], item.ticket == ticket, !item.fired,
              now() - item.start >= Self.holdSeconds, let action = item.binding.pair.long else { return }
        held[id]?.fired = true
        item.binding.perform(action, false)
    }

    @discardableResult
    func end(_ id: ID, cancelled: Bool = false) -> Bool {
        guard let item = held.removeValue(forKey: id) else { return false }
        item.timer?.cancel()
        guard !cancelled, !item.fired, let long = item.binding.pair.long else { return true }
        if let action = now() - item.start >= Self.holdSeconds ? long : item.binding.pair.short {
            item.binding.perform(action, false)
        }
        return true
    }

    func cancelAll() {
        for item in held.values { item.timer?.cancel() }
        held.removeAll()
    }
}
