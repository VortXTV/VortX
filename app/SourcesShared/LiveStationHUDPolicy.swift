import Foundation

/// No engine track ID or title survives a session. Store delay in signed tenths of a second.
struct LiveStationSettings: Codable, Equatable {
    var language: String?
    var delay: Int?
    var size: String?

    enum Change { case language(String), delay(Double), size(String), forget }

    static func audioLanguage(_ raw: String) -> String? {
        let tag = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        guard tag.utf8.count <= 9,
              tag.range(of: #"^[a-z]{2,3}(-[a-z]{2}|-[0-9]{3})?\z"#, options: .regularExpression) != nil else { return nil }
        let fields = tag.split(separator: "-")
        let language = AudioLanguagePolicy.canonical(String(fields[0]))
        guard !["und", "mul", "zxx", "mis"].contains(language),
              languages.contains(language) else { return nil }
        return ([language] + fields.dropFirst().map(String.init)).joined(separator: "-")
    }

    private static let languages = Set(Locale.LanguageCode.isoLanguageCodes.map { $0.identifier.lowercased() })

    var valid: Bool {
        (language == nil || language == Self.audioLanguage(language ?? "")) &&
            (delay.map { (-600...600).contains($0) } ?? true) &&
            (size.map { ["original", "fill", "stretch"].contains($0) } ?? true)
    }

    mutating func update(_ change: Change) {
        switch change {
        case .language(let tag): language = Self.audioLanguage(tag)
        case .delay(let seconds):
            guard seconds.isFinite, (-60...60).contains(seconds) else { delay = nil; return }
            // A neutral station overrides a saved delay for the current speaker.
            delay = Int((seconds * 10).rounded())
        case .size(let mode): size = mode
        case .forget: self = .init()
        }
    }
}

/// The guide key distinguishes providers. The presentation digest also retires choices
/// when a playlist recycles an ID. Legacy, provider-free history cannot prove a match.
struct LiveStationBook: Codable {
    private struct Entry: Codable {
        let key: String
        let listing: String
        var settings: LiveStationSettings
    }

    private var entries: [Entry] = []
    private static let limit = 128

    var valid: Bool {
        func digest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        return entries.count <= Self.limit && Set(entries.map(\.key)).count == entries.count &&
            entries.allSatisfy { $0.key.hasPrefix("station.") && digest(String($0.key.dropFirst(8))) &&
                digest($0.listing) && $0.settings.valid }
    }

    func settings(for channel: LiveGuideChannel) -> LiveStationSettings? {
        guard channel.isLinearStation, let entry = entries.first(where: { $0.key == channel.key }),
              entry.listing == channel.presentationID else { return nil }
        return entry.settings
    }

    mutating func confirm(_ channel: LiveGuideChannel, recent: [String]) {
        let settings = settings(for: channel) ?? .init()
        entries.removeAll { $0.key == channel.key || ($0.settings == .init() && !recent.contains($0.key)) }
        entries.insert(.init(key: channel.key, listing: channel.presentationID, settings: settings), at: 0)
        if entries.count > Self.limit { entries.removeLast() }
    }

    mutating func save(_ settings: LiveStationSettings, channel: LiveGuideChannel) -> Bool {
        guard settings.valid, self.settings(for: channel) != nil,
              let index = entries.firstIndex(where: { $0.key == channel.key }) else { return false }
        entries[index].settings = settings
        return true
    }

    func recent(_ keys: [String], excluding current: LiveGuideChannel,
                visible: [String: LiveGuideChannel]) -> [LiveGuideChannel] {
        history(keys, visible: visible, current: true).filter { $0.key != current.key }
    }

    func history(_ keys: [String], visible: [String: LiveGuideChannel], current: Bool) -> [LiveGuideChannel] {
        guard current else { return [] }
        var seen: Set<String> = []
        return keys.prefix(LiveTVLibraryPolicy.recentLimit).compactMap { key in
            guard seen.insert(key).inserted, let station = visible[key], key == station.key,
                  settings(for: station) != nil else { return nil }
            return station
        }
    }
}

extension LiveTVPreferences {
    func stationBook(stamp: String, binding expected: UUID, current: () -> Bool) -> LiveStationBook? {
        guard remembersStations else { return nil }
        return withStationData(stamp: stamp, binding: expected, current: current) { storage, key in
            guard let data = storage.data(forKey: key), data.count <= 65536,
                  let book = try? JSONDecoder().decode(LiveStationBook.self, from: data),
                  book.valid else { return LiveStationBook() }
            return book
        }
    }

    private func writeStationBook(_ book: LiveStationBook, stamp: String, binding expected: UUID,
                                  current: () -> Bool) -> Bool {
        guard remembersStations, book.valid, let data = try? JSONEncoder().encode(book), data.count <= 65536 else { return false }
        return withStationData(stamp: stamp, binding: expected, current: current) { storage, key in
            storage.setData(data, forKey: key)
            return storage.data(forKey: key) == data
        } == true
    }

    func noteStation(_ station: LiveGuideChannel, stamp: String, binding expected: UUID,
                     current: () -> Bool) -> LiveStationSettings? {
        guard station.isLinearStation, recents.first == station.key,
              var book = stationBook(stamp: stamp, binding: expected, current: current) else { return nil }
        book.confirm(station, recent: recents)
        guard writeStationBook(book, stamp: stamp, binding: expected, current: current) else { return nil }
        return book.settings(for: station)
    }

    func saveStation(_ settings: LiveStationSettings, channel: LiveGuideChannel, stamp: String,
                     binding expected: UUID, current: () -> Bool) -> Bool {
        guard recents.first == channel.key, var book = stationBook(stamp: stamp, binding: expected, current: current),
              book.save(settings, channel: channel) else { return false }
        return writeStationBook(book, stamp: stamp, binding: expected, current: current)
    }
}

struct LiveStationAiring: Equatable {
    let current: LiveGuideProgramme?
    let next: LiveGuideProgramme?

    init(_ channel: LiveGuideChannel, schedule: LiveProgrammeSchedule?, now: Date) {
        guard let schedule, channel.addonBase.utf8.elementsEqual(schedule.base.utf8),
              let show = LiveGuidePolicy.restartProgramme(in: schedule.rows, channelID: channel.id, at: now),
              !show.estimatedEnd, show.attribution == .local || show.attribution == .station(channel.key),
              show.occurrence?.stationKey == nil || show.occurrence?.stationKey == channel.key
        else { current = nil; next = nil; return }
        current = show
        let following = LiveGuidePolicy.nowAndNext(schedule.rows, at: now).next
        next = following?.start == show.end && following?.attribution == show.attribution &&
            (following?.occurrence == nil || following?.occurrence?.stationKey == channel.key) ? following : nil
    }

    static func label(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= 512,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              value.range(of: #"(?i)://|www\.|(?:auth(?:orization)?|token|api[_-]?key|password|secret)\s*[:=]|bearer\s+"#,
                          options: .regularExpression) == nil else { return nil }
        return value
    }

    static func switchChannel(current: () -> Bool, leave: () -> Void, select: () -> Void) -> Bool {
        guard current() else { return false }
        leave()
        guard current() else { return false }
        select()
        return true
    }
}

struct LiveStationRestore {
    private var manualChoice = false
    private var handledID: Int?

    static func candidate(_ settings: LiveStationSettings, tracks: [MPVTrack]) -> MPVTrack? {
        guard let language = settings.language else { return nil }
        let candidates = tracks.filter { row in
            guard row.type == "audio", row.id >= 0, row.isSelectable, let tag = LiveStationSettings.audioLanguage(row.lang) else { return false }
            return tag == language || tag.hasPrefix(language + "-")
        }
        guard let track = candidates.first(where: { $0.selected }) ?? candidates.first,
              tracks.filter({ $0.id == track.id }).count == 1 else { return nil }
        return track
    }

    mutating func audio(_ settings: LiveStationSettings, tracks: [MPVTrack], manual: Bool, pending: String? = nil) -> Int? {
        if manual { manualChoice = true }
        guard !manualChoice else { return nil }
        guard let track = Self.candidate(settings, tracks: tracks) else { handledID = nil; return nil }
        guard handledID != track.id else { return nil }
        // Engines ignore a command selecting the currently visible row. A queued global
        // preference can still move it, so leave our choice armed for that readback.
        if track.selected, let pending,
           LiveStationSettings.audioLanguage(pending) != LiveStationSettings.audioLanguage(track.lang) { return nil }
        handledID = track.id
        return track.selected ? nil : track.id
    }
}
