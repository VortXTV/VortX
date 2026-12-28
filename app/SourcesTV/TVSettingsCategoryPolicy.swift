import Foundation

/// Navigation only: category changes never write a preference or create another SettingsView.
enum TVSettingsCategory: String, CaseIterable, Identifiable, Hashable {
    case account, playback, downloads, sources, audioSubtitles, appearance, advanced, backupAbout

    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: return String(localized: "Profiles & Account")
        case .playback: return String(localized: "Playback")
        case .downloads: return String(localized: "Downloads & Alerts")
        case .sources: return String(localized: "Sources & Server")
        case .audioSubtitles: return String(localized: "Audio & Subtitles")
        case .appearance: return String(localized: "Appearance & Navigation")
        case .advanced: return String(localized: "Advanced & Diagnostics")
        case .backupAbout: return String(localized: "Backup & About")
        }
    }

    var summary: String {
        switch self {
        case .account: return String(localized: "Profiles, sign-in, integrations and Stremio sync")
        case .playback: return String(localized: "Player, video, skipping and autoplay")
        case .downloads: return String(localized: "Download storage and new-episode alerts")
        case .sources: return String(localized: "Source filters, community and streaming server")
        case .audioSubtitles: return String(localized: "Track languages and subtitle style")
        case .appearance: return String(localized: "Theme, Home, display and visible tabs")
        case .advanced: return String(localized: "Custom VortX Player options, logging and diagnostic export")
        case .backupAbout: return String(localized: "Backup, restore, version and updates")
        }
    }

    var systemImage: String {
        switch self {
        case .account: return "person.2"
        case .playback: return "play.rectangle"
        case .downloads: return "tray.and.arrow.down"
        case .sources: return "server.rack"
        case .audioSubtitles: return "captions.bubble"
        case .appearance: return "paintbrush"
        case .advanced: return "slider.horizontal.3"
        case .backupAbout: return "externaldrive"
        }
    }

    /// An ordered partition: every real section belongs to exactly one category.
    var sections: [SettingsSearchSection] {
        switch self {
        case .account: return [.profiles, .account, .stremioMirror]
        case .playback: return [.playback]
        case .downloads: return [.downloads, .notifications]
        case .sources: return [.streams, .community, .server]
        case .audioSubtitles: return [.audioSubtitle, .subtitle]
        case .appearance: return [.tabBar, .appearance]
        case .advanced: return [.advanced]
        case .backupAbout: return [.backup, .about]
        }
    }
}

/// The existing Apple TV Settings inventory and search terms, shared by navigation and global search.
/// Keywords remain lowercased; matching preserves the existing case-insensitive substring behavior.
enum SettingsSearchSection: CaseIterable, Hashable {
    case profiles, account, stremioMirror, playback, downloads, notifications, streams, community,
         server, tabBar, appearance, audioSubtitle, subtitle, advanced, backup, about

    static func normalizedQuery(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func matchingSections(for query: String) -> [Self] {
        let normalized = normalizedQuery(query)
        guard !normalized.isEmpty else { return allCases }
        return allCases.filter { section in
            section.title.lowercased().contains(normalized) ||
                section.keywords.contains { $0.contains(normalized) }
        }
    }

    var title: String {
        switch self {
        case .profiles: return "Profiles"
        case .account: return "Account"
        case .stremioMirror: return "Stremio mirror"
        case .playback: return "Playback"
        case .downloads: return "Downloads"
        case .notifications: return "Notifications"
        case .streams: return "Streams"
        case .community: return "Community"
        case .server: return "Streaming Server"
        case .tabBar: return "Tab Bar"
        case .appearance: return "Appearance"
        case .audioSubtitle: return "Audio & Subtitles"
        case .subtitle: return "Subtitle Style"
        case .advanced: return "Advanced (mpv options)"
        case .backup: return "Backup & Restore"
        case .about: return "About"
        }
    }

    var keywords: [String] {
        switch self {
        case .profiles: return ["profile", "avatar", "pin", "switch profile", "add profile"]
        case .account: return ["vortx account", "sync", "sign in", "integrations", "stremio", "trakt", "simkl",
                               "service health", "connection", "tracker", "quota", "add-on status",
                               "import", "metadata", "tmdb", "mdblist", "fanart", "debrid", "real-debrid",
                               "poster artwork", "erdb", "ratings", "iptv", "live tv", "playlist",
                               "media server", "plex", "jellyfin", "emby", "api key",
                               "xperience", "nuvio", "collections.json", "import collections"]
        case .stremioMirror: return ["mirror", "two-way sync", "add-ons", "library", "continue watching"]
        case .playback: return ["direct links only", "audio output", "video upscaling", "streaming cache",
                                "up next", "autoplay next episode", "show episode title", "show episode description",
                                "show episode artwork", "show countdown", "compact up next",
                                "filler", "recap", "filler and recap episodes",
                                "hide filler on series pages", "skip filler during autoplay",
                                "hide recaps on series pages", "skip recaps during autoplay",
                                "device playback check", "recommendations", "format test", "undo", "hardware decoder",
                                "customize player controls", "customise player controls", "player controls", "toolbar",
                                "keyboard shortcuts", "short press", "long press", "key bindings", "remote", "siri remote",
                                "more controls", "reorder controls", "player engine", "dolby vision", "mkv", "skip step", "auto-skip", "intro",
                                "skip intro button timing", "intro timing", "intro prompt", "intro offset", "intro delay",
                                "credits", "skip timestamps", "skip database", "seek bar", "community scrub previews",
                                "save data", "network usage", "metered", "mobile", "trickplay", "autoplay trailers", "trailer sound", "which trailer", "teasers only",
                                "trailer language", "default volume",
                                "auto-add watched", "play in", "external player", "still watching", "idle"]
        case .downloads: return ["downloads", "auto-delete", "delete watched", "offline", "storage", "reclaim space"]
        case .notifications: return ["new episode alerts", "episode", "notification", "reminder", "quiet hours", "daily limit"]
        case .streams: return ["look up sources on focus", "quality preset", "smart source selection", "add-on ranking", "source type",
                               "safety filter", "regex", "max quality", "minimum quality", "max file size",
                               "compact source rows", "show source explanations", "remember filters", "pinned sources", "resolution"]
        case .community: return ["contribute", "anonymized data", "singularity", "privacy"]
        case .server: return ["server", "configure server", "restart", "embedded", "node",
                              "external engine", "use a mac", "mac as engine", "engine host",
                              "seek anywhere", "pair a mac"]
        case .tabBar: return ["tab", "discover tab", "live tv tab", "library tab", "search tab"]
        case .appearance: return ["simple view and layout", "simple mode", "typeface", "interface font",
                                  "comfortable sizing", "background gradient", "extra tv edge space",
                                  "watch party", "party chat", "invitations", "accent", "background", "oled", "app language", "language",
                                  "cinematic catalog cards", "hide poster labels", "poster style",
                                  "collections on home", "collections on discover", "refresh collections",
                                  "streaming services", "discover & region", "budget & box office", "spoiler",
                                  "blur", "dolby vision", "hdr", "match frame rate", "frame rate", "judder",
                                  "24p", "refresh rate", "text size", "performance",
                                  "top shelf", "topshelf", "top-shelf", "tv home screen", "home screen", "continue watching",
                                  "top shelf extension", "app groups", "signing", "sideload",
                                  // INS-260722-02: the re-homed Home rows editor ("Customize Home"),
                                  // so search reaches it under Appearance.
                                  "customize home", "home rows", "top picks", "collections", "order", "hide"]
        case .audioSubtitle: return ["audio language", "fallback audio", "subtitle language", "fallback subtitle",
                                     "subtitles", "forced", "match audio to subtitle", "SDH", "CC", "captions"]
        case .subtitle: return ["font", "size", "fine size", "color", "background", "subtitle style"]
        case .advanced: return ["mpv", "custom options", "diagnostic logging", "diagnostic log", "export log"]
        case .backup: return ["backup", "restore", "export library", "import library"]
        case .about: return ["version", "player", "what's new", "update notices", "stable only", "include betas",
                             "review update", "release notes", "libmpv", "mpvkit", "watch stats", "history calendar", "watch history", "viewing history"]
        }
    }
}

/// A search result only navigates. Recheck the viewer and capability when the remote opens it.
struct TVSettingsSearch {
    enum Action: CaseIterable, Hashable {
        case topShelf, addServer, watchParty, subtitleTiming, subtitleStyle

        // The first phrase is the control name. A matching title outranks an alias.
        var phrases: [String] {
            switch self {
            case .topShelf: return ["Top Shelf", "topshelf", "TV Home screen", "Top Shelf extension",
                                    "app group", "app groups", "signing", "sideload"]
            case .addServer: return ["Add Server", "add a server", "media server", "Plex", "Jellyfin", "Emby"]
            case .watchParty: return ["Watch Party", "party chat", "invitations"]
            case .subtitleTiming: return ["Automatic subtitle timing", "subtitle delay", "subtitles delay",
                                          "caption delay", "subtitle sync", "subtitle offset"]
            case .subtitleStyle: return ["Subtitle Style", "subtitle font", "caption size", "subtitle colour"]
            }
        }
    }

    struct Destination: Hashable {
        let action: Action
        let profileID: UUID
        let accountGeneration: UInt64
        let vortxGeneration: UInt64
    }

    private let profileID: UUID
    private let accountGeneration: UInt64
    private let vortxGeneration: UInt64
    private let canAddServer: () -> Bool
    private let shipsTopShelf: Bool

    init?(profileID: UUID?, accountGeneration: UInt64, vortxGeneration: UInt64, unlocked: Bool, isKids: Bool,
          canAddServer: @autoclosure @escaping () -> Bool, shipsTopShelf: Bool) {
        guard let profileID, unlocked, !isKids else { return nil }
        self.profileID = profileID
        self.accountGeneration = accountGeneration
        self.vortxGeneration = vortxGeneration
        self.canAddServer = canAddServer
        self.shipsTopShelf = shipsTopShelf
    }

    func admits(_ destination: Destination) -> Bool {
        guard destination.profileID == profileID, destination.accountGeneration == accountGeneration,
              destination.vortxGeneration == vortxGeneration else { return false }
        switch destination.action {
        case .topShelf: return shipsTopShelf
        case .addServer: return canAddServer()
        case .watchParty, .subtitleTiming, .subtitleStyle: return true
        }
    }

    func matches(_ query: String) -> [Destination] {
        guard query.utf8.count <= 256 else { return [] }
        let key = Self.fold(query)
        guard !key.isEmpty else { return [] }
        var ranked: [(destination: Destination, score: Int)] = []
        for action in Action.allCases {
            let destination = Destination(action: action, profileID: profileID, accountGeneration: accountGeneration,
                                          vortxGeneration: vortxGeneration)
            let scores = action.phrases.enumerated().compactMap { index, phrase -> Int? in
                let term = Self.fold(phrase)
                if term == key { return index == 0 ? 0 : 1 }
                if term.hasPrefix(key) { return index == 0 ? 2 : 3 }
                if term.contains(key) { return 4 }
                return key.count >= 5 && Self.oneEdit(key, term) ? 5 : nil
            }
            // The server permission check can initialise an account store. Only request it for a hit.
            if let score = scores.min(), admits(destination) { ranked.append((destination, score)) }
        }
        return ranked.sorted { $0.score < $1.score }.map(\.destination)
    }

    private static func fold(_ input: String) -> String {
        input.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    /// Only a single insertion, deletion, substitution or adjacent swap across a complete phrase.
    private static func oneEdit(_ key: String, _ term: String) -> Bool {
        let a = Array(key), b = Array(term)
        guard abs(a.count - b.count) <= 1 else { return false }
        let i = zip(a, b).prefix(while: { $0 == $1 }).count
        if a.count < b.count { return a[i...] == b[(i + 1)...] }
        if a.count > b.count { return a[(i + 1)...] == b[i...] }
        guard i < a.count else { return true }
        if a[(i + 1)...] == b[(i + 1)...] { return true }
        return i + 1 < a.count && a[i] == b[i + 1] && a[i + 1] == b[i] && a[(i + 2)...] == b[(i + 2)...]
    }
}
