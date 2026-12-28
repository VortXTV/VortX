import Foundation

/// Only optional actions belong here. Transport, dismiss, settings and hardware input never depend on this list.
enum PlayerBarAction: String, Hashable, Sendable {
    case watchParty, partyChat, subs, audio, playback, sources, episodes, quality, chapters, aspect, grab, sleep, skipEdit

    var title: String {
        switch self {
        case .watchParty: String(localized: "Watch Party")
        case .partyChat: String(localized: "Party chat")
        case .subs: String(localized: "Subtitles")
        case .audio: String(localized: "Audio tracks")
        case .playback: String(localized: "Playback speed")
        case .sources: String(localized: "Sources")
        case .episodes: String(localized: "Episodes")
        case .quality: String(localized: "Quality")
        case .chapters: String(localized: "Chapters")
        case .aspect: String(localized: "Aspect ratio")
        case .grab: String(localized: "Grab frame")
        case .sleep: String(localized: "Sleep timer")
        case .skipEdit: String(localized: "Edit skip segment")
        }
    }

    var icon: String {
        switch self {
        case .watchParty: "person.2.fill"
        case .partyChat: "bubble.left.and.bubble.right"
        case .subs: "captions.bubble"
        case .audio: "waveform"
        case .playback: "speedometer"
        case .sources: "rectangle.stack"
        case .episodes: "list.bullet"
        case .quality: "4k.tv"
        case .chapters: "list.bullet.below.rectangle"
        case .aspect: "aspectratio"
        case .grab: "camera.viewfinder"
        case .sleep: "moon.zzz"
        case .skipEdit: "checkmark.bubble"
        }
    }
}

/// Versioned, device-local AppStorage value. Persist stable IDs, never a title, stream or account.
struct PlayerActionLayout: RawRepresentable, Equatable, Sendable {
    static let key = "vortx.player.actionLayout"
    typealias Action = PlayerBarAction

    enum Platform: Sendable {
        case touch, desktop, television

        static var current: Self {
            #if os(tvOS)
            .television
            #elseif os(iOS)
            .touch
            #else
            .desktop
            #endif
        }

        var stock: (toolbar: [Action], more: [Action]) {
            switch self {
            case .touch:
                ([.watchParty, .partyChat, .subs, .audio, .playback, .sources, .episodes, .quality, .chapters],
                 [.aspect, .sleep, .grab])
            case .desktop:
                ([.watchParty, .partyChat, .playback, .subs, .audio, .aspect, .quality, .sources, .episodes,
                  .chapters, .grab, .sleep], [])
            case .television:
                ([.watchParty, .aspect, .playback, .sources, .quality, .audio, .subs, .partyChat, .skipEdit,
                  .episodes, .chapters], [.sleep])
            }
        }
    }

    enum Edit { case earlier, later, toggle }

    let platform: Platform
    private(set) var toolbar: [Action]
    private(set) var more: [Action]

    init(rawValue: String) {
        self.init(platform: .current, rawValue: rawValue)
    }

    init(platform: Platform = .current, rawValue: String = "") {
        self.platform = platform
        let stock = platform.stock
        (toolbar, more) = stock
        guard !rawValue.isEmpty, rawValue.utf8.count <= 1024 else { return }
        let parts = rawValue.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v1" else { return }
        // First occurrence wins. A newly introduced action joins its stock section at the end.
        var remaining = Set(stock.toolbar + stock.more)
        func consume(_ part: Substring) -> [Action] {
            part.split(separator: ",").compactMap { name in
                guard let action = Action(rawValue: String(name)), remaining.remove(action) != nil else { return nil }
                return action
            }
        }
        toolbar = consume(parts[1])
        more = consume(parts[2])
        toolbar += stock.toolbar.filter(remaining.contains)
        more += stock.more.filter(remaining.contains)
    }

    var rawValue: String {
        let stock = platform.stock
        if toolbar == stock.toolbar && more == stock.more { return "" }
        return "v1;" + toolbar.map(\.rawValue).joined(separator: ",") + ";" + more.map(\.rawValue).joined(separator: ",")
    }

    mutating func reset() { self = Self(platform: platform) }

    func canEdit(_ action: Action, _ change: Edit) -> Bool {
        let group = toolbar.contains(action) ? toolbar : more
        guard let index = group.firstIndex(of: action) else { return false }
        switch change {
        case .earlier: return index > 0
        case .later: return index + 1 < group.count
        case .toggle: return true
        }
    }

    mutating func edit(_ action: Action, _ change: Edit) {
        guard canEdit(action, change) else { return }
        let onBar = toolbar.contains(action)
        var group = onBar ? toolbar : more
        guard let index = group.firstIndex(of: action) else { return }
        switch change {
        case .earlier: group.swapAt(index, index - 1)
        case .later: group.swapAt(index, index + 1)
        case .toggle:
            group.remove(at: index)
            if onBar { more.append(action) } else { toolbar.append(action) }
        }
        if onBar { toolbar = group } else { more = group }
    }
}
