import Foundation

/// Live TV memory for the list and guide screens: favourite channels, the last ten channels opened, the previous
/// channel, typed channel numbers and programme reminders. Everything here is per profile and stays on this
/// device for now (the synced per-profile record comes later): the settings backup and the account sync skip its
/// keys (`SettingsBackup.deviceLocalKeyPrefixes`). The owner profile has the same id in every account, so the
/// memory is device playback memory and goes with the rest of that class at sign-out, when another account
/// adopts the device, at launch and when a profile is deleted (`DevicePlaybackMemory`). Android
/// `LiveTVPreferences.kt` and the web `liveGuide.ts` implement the same rules, keys and stored shapes.

extension LiveGuideChannel {
    var key: String { stationKey }
    func matches(_ saved: String) -> Bool { saved == key || saved == legacyKey }
}

enum LiveTVLibraryPolicy {
    /// How many recently played stations are remembered.
    static let recentLimit = 10
    /// A ceiling so a runaway list never bloats the defaults; far above any real favourites list.
    static let favouriteLimit = 500

    /// Adds `key` at the end, or removes it when it is already a favourite. Over the ceiling the oldest goes.
    static func toggled(_ key: String, in favourites: [String]) -> [String] {
        if favourites.contains(key) { return favourites.filter { $0 != key } }
        return Array((favourites + [key]).suffix(favouriteLimit))
    }

    /// `key` moved to the front of the recents, once, keeping the newest `recentLimit`.
    static func opened(_ key: String, recents: [String]) -> [String] {
        Array(([key] + recents.filter { $0 != key }).prefix(recentLimit))
    }

    /// The channel played before the latest one, which is what a previous-channel button flips back to.
    static func previous(in recents: [String]) -> String? {
        recents.count >= 2 ? recents[1] : nil
    }

    /// The channels for saved keys, in the saved order, skipping channels no longer listed by any add-on.
    static func channels(for keys: [String], in channels: [LiveGuideChannel]) -> [LiveGuideChannel] {
        var byKey: [String: LiveGuideChannel] = [:]
        var ambiguous = Set<String>()
        for channel in channels {
            byKey[channel.key] = channel
            if let legacy = channel.legacyKey {
                if let previous = byKey[legacy], previous.key != channel.key { ambiguous.insert(legacy) }
                byKey[legacy] = channel
            }
        }
        var seen = Set<String>()
        return keys.compactMap { key in
            guard !ambiguous.contains(key), let channel = byKey[key], seen.insert(channel.key).inserted else { return nil }
            return channel
        }
    }
}

/// Only the current lineup can tune a station. Reserve absent stations separately for later visits.
enum LiveChannelNumbers {
    struct Lineup {
        var byKey: [String: Int] = [:]
        var byNumber: [Int: LiveGuideChannel] = [:]
        var prefixes: Set<Int> = []
        var conflict = false
        fileprivate var reserved: [String: Int] = [:]

        /// Resolve conflicts against the complete provider inventory, then expose only
        /// visible targets. A hidden station cannot be previewed or shorten another code.
        func restricted(to visible: [LiveGuideChannel]) -> Lineup {
            var result = Lineup()
            result.conflict = conflict
            for channel in visible {
                guard let number = byKey[channel.key], byNumber[number]?.key == channel.key else { continue }
                result.byKey[channel.key] = number
                result.byNumber[number] = channel
                var prefix = number / 10
                while prefix > 0 { result.prefixes.insert(prefix); prefix /= 10 }
            }
            return result
        }
    }

    static func lineup(_ channels: [LiveGuideChannel], previous: [String: Int] = [:], favourites: [String] = [],
                       explicit: [String: Int] = [:]) -> Lineup {
        var unique = Set<String>()
        var rows: [LiveGuideChannel] = []
        var offered: [String: Int] = [:]
        var claims: [Int: String] = [:]
        var disputed = Set<Int>()
        for channel in channels {
            if unique.insert(channel.key).inserted { rows.append(channel) }
            guard !channel.addonBase.isEmpty else { continue }
            for n in channel.providerNumbers {
                if let prior = offered[channel.key], prior != n { disputed.insert(prior); disputed.insert(n) }
                if let prior = claims[n], prior != channel.key { disputed.insert(n) }
                claims[n] = channel.key
                offered[channel.key] = n
            }
        }
        var result = Lineup()
        result.conflict = !disputed.isEmpty
        var used = Set(claims.keys)
        for (n, key) in claims where !disputed.contains(n) { result.reserved[key] = n }
        if !explicit.isEmpty {
            // Hold a manual shortcut even while its station is absent. If a
            // provider later claims the same code, neither station may tune it.
            let requests = Dictionary(grouping: explicit.keys, by: { explicit[$0] })
            let eligible = Set(rows.lazy.filter { $0.isLinearStation && !$0.addonBase.isEmpty }.map(\.key))
            for (key, number) in explicit {
                guard (1...9999).contains(number) else { result.conflict = true; continue }
                used.insert(number)
                guard requests[number]?.count == 1, !disputed.contains(number),
                      claims[number] == nil || claims[number] == key else {
                    result.conflict = true
                    if let owner = claims[number], result.reserved[owner] == number { result.reserved[owner] = nil }
                    continue
                }
                if eligible.contains(key) { result.reserved[key] = number }
            }
        }
        func keep(_ key: String) {
            if let n = previous[key], result.reserved[key] == nil, used.insert(n).inserted {
                result.reserved[key] = n
            }
        }
        for row in rows { keep(row.key) }
        let spare = 9999 - used.count - (rows.count - result.reserved.count)
        let capacity = result.reserved.count + max(0, spare)
        for key in favourites + Array(previous.keys) where !unique.contains(key) {
            if result.reserved.count >= capacity { break }
            keep(key)
        }
        var cursor = 1
        for (i, row) in rows.enumerated() {
            let number: Int
            if let assigned = result.reserved[row.key] {
                number = assigned
            } else {
                while cursor <= 9999 && used.contains(cursor) { cursor += 1 }
                guard cursor <= 9999 else { continue }
                number = i < 9999 && !used.contains(i + 1) ? i + 1 : cursor
                used.insert(number)
                if !row.addonBase.isEmpty { result.reserved[row.key] = number }
            }
            result.byKey[row.key] = number
            result.byNumber[number] = row
            var prefix = number / 10
            while prefix > 0 { result.prefixes.insert(prefix); prefix /= 10 }
        }
        return result
    }

    static func numbers(for channels: [LiveGuideChannel]) -> [String: Int] { lineup(channels).byKey }
    static func channel(number: Int, in channels: [LiveGuideChannel]) -> LiveGuideChannel? { lineup(channels).byNumber[number] }
}

/// The digits typed so far for a channel number. A number is ready as soon as no longer number could still
/// match (with 25 channels, a 3 is ready at once, a 2 waits for 20 to 25), after four digits, or once the
/// typing pauses for `timeout`.
struct LiveChannelNumberEntry: Equatable, Sendable {
    static let timeout: TimeInterval = 1.5
    static let maxDigits = 4

    enum Step: Equatable, Sendable {
        case waiting
        case ready(Int)
    }

    private(set) var digits = ""
    private(set) var lastTyped: Date?

    var isActive: Bool { !digits.isEmpty }
    var number: Int? { Int(digits) }

    mutating func type(_ digit: Int, now: Date, channelCount: Int, prefixes: Set<Int>? = nil) -> Step {
        guard (0...9).contains(digit) else { return .waiting }
        if digits.count >= Self.maxDigits { digits = "" }
        digits.append(String(digit))
        lastTyped = now
        guard let number else { return .waiting }
        let finished = prefixes.map { number != 0 && !$0.contains(number) } ?? (number * 10 > channelCount)
        if digits.count >= Self.maxDigits || finished { return .ready(number) }
        return .waiting
    }

    mutating func deleteLast() {
        guard !digits.isEmpty else { return }
        digits.removeLast()
        if digits.isEmpty { lastTyped = nil }
    }

    mutating func clear() {
        digits = ""
        lastTyped = nil
    }

    /// The typed number, clearing the buffer.
    mutating func take() -> Int? {
        defer { clear() }
        return number
    }

    func isDue(now: Date) -> Bool {
        guard isActive, let lastTyped else { return false }
        return now.timeIntervalSince(lastTyped) >= Self.timeout
    }
}

/// New reminders may carry an opaque event on a provider-scoped station. Older rows stay time-only.
struct LiveReminder: Codable, Equatable, Identifiable, Sendable {
    let channelKey: String
    let channelName: String
    let title: String
    let start: Date
    let end: Date

    let event: String?

    var id: String { event.map { "\(channelKey)@\($0)" } ?? slot }
    var slot: String { LiveReminderPolicy.id(channelKey: channelKey, start: start) }

    private enum CodingKeys: String, CodingKey {
        case channelKey = "channel", channelName, title, start, end, event
    }

    init(channelKey: String, channelName: String, title: String, start: Date, end: Date, event: String? = nil) {
        self.event = event
        self.channelKey = channelKey
        self.channelName = channelName
        self.title = title
        self.start = start
        self.end = end
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        channelKey = try container.decode(String.self, forKey: .channelKey)
        channelName = try container.decode(String.self, forKey: .channelName)
        title = try container.decode(String.self, forKey: .title)
        start = Date(timeIntervalSince1970: try container.decode(Double.self, forKey: .start))
        end = Date(timeIntervalSince1970: try container.decode(Double.self, forKey: .end))
        event = try container.decodeIfPresent(String.self, forKey: .event)
        if let event {
            func digest(_ value: String) -> Bool {
                value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            guard channelKey.hasPrefix("station."), digest(String(channelKey.dropFirst(8))), digest(event) else {
                throw DecodingError.dataCorruptedError(forKey: .event, in: container, debugDescription: "Invalid guide occurrence")
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(channelKey, forKey: .channelKey)
        try container.encode(channelName, forKey: .channelName)
        try container.encode(title, forKey: .title)
        try container.encode(Int64(start.timeIntervalSince1970.rounded()), forKey: .start)
        try container.encode(Int64(end.timeIntervalSince1970.rounded()), forKey: .end)
        try container.encodeIfPresent(event, forKey: .event)
    }
}

/// In-app reminders for programmes in the guide: a banner on the Live screens shortly before the programme
/// starts. No system notification and no permission prompt.
enum LiveReminderPolicy {
    /// The banner shows this long before the programme starts and stays until it ends or is dismissed.
    static let leadTime: TimeInterval = 120
    static let limit = 50

    static func id(channelKey: String, start: Date) -> String {
        "\(channelKey)@\(Int64(start.timeIntervalSince1970.rounded()))"
    }

    /// Keep a user's reminder dormant during a schedule opt-out. An old alias may refer to
    /// more than one provider, so hide it while any possible owner has declined its schedule.
    static func allowed(key: String, disabled: Set<String>, stations: @autoclosure () -> [LiveGuideChannel]) -> Bool {
        guard !disabled.isEmpty else { return true }
        if key.hasPrefix("station.") { return !disabled.contains(key) }
        return !stations().contains { disabled.contains($0.key) && "\($0.type)|\($0.id)" == key }
    }

    static func canRemind(_ programme: LiveGuideProgramme, now: Date) -> Bool {
        programme.attribution != .displayOnly && programme.start > now
    }

    enum Slot { case free, set, ambiguous }

    /// A slot can still be cancelled after a provider gains or loses event IDs. Never
    /// cancel a different event in that slot, or schedule the same event twice.
    static func slot(_ candidate: LiveReminder, in list: [LiveReminder]) -> Slot {
        var found = false
        for saved in list where saved.channelKey == candidate.channelKey {
            if saved.slot != candidate.slot {
                if let event = candidate.event, event == saved.event { return .ambiguous }
                continue
            }
            if found || (candidate.event != nil && saved.event != nil && candidate.event != saved.event) {
                return .ambiguous
            }
            found = true
        }
        return found ? .set : .free
    }

    static func reminder(for channel: LiveGuideChannel, programme: LiveGuideProgramme,
                         in list: [LiveReminder]) -> LiveReminder? {
        guard programme.attribution == .local || programme.attribution == .station(channel.key) else { return nil }
        if let occurrence = programme.occurrence, occurrence.stationKey != channel.key { return nil }
        let sameTime = list.filter {
            channel.matches($0.channelKey) && $0.start.timeIntervalSince1970.rounded() == programme.start.timeIntervalSince1970.rounded()
        }
        guard sameTime.count <= 1 else { return nil }
        let key = sameTime.first?.channelKey ?? channel.key
        let candidate = LiveReminder(channelKey: key, channelName: channel.name, title: programme.title,
                                     start: programme.start, end: programme.end,
                                     event: key == channel.key ? programme.occurrence?.event : nil)
        return slot(candidate, in: list) == .ambiguous ? nil : candidate
    }

    /// Only a fresh, attributable, one-to-one match can change the saved time. A title
    /// check rejects providers that recycle slot IDs. A missing event is not a cancellation.
    static func reconciled(_ list: [LiveReminder], channel: LiveGuideChannel,
                           programmes: [LiveGuideProgramme], now: Date) -> [LiveReminder] {
        guard list.contains(where: { $0.channelKey == channel.key && $0.event != nil }) else { return list }
        var events: [String: [LiveGuideProgramme]] = [:], slots: [TimeInterval: Int] = [:]
        for row in programmes {
            slots[row.start.timeIntervalSince1970.rounded(), default: 0] += 1
            if let occurrence = row.occurrence, occurrence.stationKey == channel.key {
                events[occurrence.event, default: []].append(row)
            }
        }
        let updated = list.compactMap { saved -> LiveReminder? in
            guard saved.channelKey == channel.key, let event = saved.event else { return saved }
            // Match cold-load pruning before a provider can reuse yesterday's event ID.
            guard saved.end > now else { return nil }
            guard list.filter({ $0.id == saved.id }).count == 1,
                  let matches = events[event], matches.count == 1, let row = matches.first,
                  row.end > row.start, row.title == saved.title,
                  slots[row.start.timeIntervalSince1970.rounded()] == 1,
                  !list.contains(where: { other in
                      other.id != saved.id && channel.matches(other.channelKey)
                          && other.start.timeIntervalSince1970.rounded() == row.start.timeIntervalSince1970.rounded()
                  }) else { return saved }
            if row.end <= now { return nil }
            return LiveReminder(channelKey: saved.channelKey, channelName: saved.channelName, title: saved.title,
                                start: row.start, end: row.end, event: event)
        }
        return updated == list ? list : updated.sorted { $0.start < $1.start }
    }

    /// Adds the reminder, or cancels it when that programme already has one. Finished programmes are dropped and
    /// the soonest `limit` are kept.
    static func toggled(_ reminder: LiveReminder, in list: [LiveReminder], now: Date) -> [LiveReminder] {
        let current = pruned(list, now: now)
        switch slot(reminder, in: current) {
        case .set: return current.filter { $0.slot != reminder.slot }
        case .ambiguous: return current
        case .free: return Array((current + [reminder]).sorted { $0.start < $1.start }.prefix(limit))
        }
    }

    static func pruned(_ list: [LiveReminder], now: Date) -> [LiveReminder] {
        list.filter { $0.end > now }
    }

    /// Reminders whose banner should show now, soonest first.
    static func due(_ list: [LiveReminder], now: Date) -> [LiveReminder] {
        list.filter { $0.start.addingTimeInterval(-leadTime) <= now && now < $0.end }.sorted { $0.start < $1.start }
    }

    /// When the next banner falls due, so a screen can wait for it instead of polling.
    static func nextWake(_ list: [LiveReminder], now: Date) -> Date? {
        list.map { $0.start.addingTimeInterval(-leadTime) }.filter { $0 > now }.min()
    }

    static func encode(_ list: [LiveReminder]) -> Data? { try? LiveTVJSON.encoder().encode(list) }

    static func decode(_ data: Data?) -> [LiveReminder] {
        struct Row: Decodable {
            let value: LiveReminder?
            init(from decoder: Decoder) { value = try? LiveReminder(from: decoder) }
        }
        guard let data, let list = try? JSONDecoder().decode([Row].self, from: data) else { return [] }
        return list.compactMap(\.value)
    }
}

/// The stored JSON matches Android and the web byte for byte: no escaped slashes in channel ids.
enum LiveTVJSON {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }
}

/// One viewer and one exact configured manifest. Store opaque identities and the
/// viewer's own display choices. A partial board load never proves deletion.
struct LiveChannelLayout: Codable, Equatable {
    struct Scope {
        let binding: UUID
        let viewer: UUID
        fileprivate let partition: String?
        fileprivate let playlist: String

        init(binding: UUID, viewer: UUID, owner: String, playlist: String) {
            self.binding = binding
            self.viewer = viewer
            self.playlist = playlist
            partition = owner.isEmpty || !LiveChannelLayout.digest(playlist) ? nil
                : LiveGuideChannel.digest(owner + "." + playlist)
        }
    }

    enum Order: String, Codable, CaseIterable {
        case playlist, ascending, descending
    }

    var groupOrder = Order.playlist { didSet { groupMoves = [:] } }
    var channelOrder = Order.playlist { didSet { channelMoves = [:] } }
    private var groupMoves: [String: Int] = [:]
    private var channelMoves: [String: Int] = [:]
    private var sequence = 0

    func hasMoves(groups: Bool) -> Bool { groups ? !groupMoves.isEmpty : !channelMoves.isEmpty }

    /// Only moved identities need a rank. Preserve source order for equal ranks and names.
    mutating func moveFirst(_ key: String, groups: Bool) {
        guard sequence < Int.max else { return }
        sequence += 1
        if groups { groupMoves[key] = sequence } else { channelMoves[key] = sequence }
    }

    func arranged<T: Identifiable>(_ items: [T], groups: Bool, by name: (T) -> String) -> [T] where T.ID == String {
        let order = groups ? groupOrder : channelOrder
        let moves = groups ? groupMoves : channelMoves
        guard !moves.isEmpty || order != .playlist else { return items }
        return items.sorted { lhs, rhs in
            if !moves.isEmpty {
                let a = moves[lhs.id, default: 0], b = moves[rhs.id, default: 0]
                if a != b { return a > b }
            }
            guard order != .playlist else { return false }
            let direction: ComparisonResult = order == .ascending ? .orderedAscending : .orderedDescending
            return name(lhs).localizedStandardCompare(name(rhs)) == direction
        }
    }

    // Optional keys preserve existing layouts and keep an untouched playlist empty.
    private var names: [String: String]?
    private var numbers: [String: Int]?
    var prefix: String?
    var explicit: [String: Int] { numbers ?? [:] }
    func alias(_ key: String) -> String? { names?[key] }

    /// Preserve the viewer's hide policy if a PIN or Kids transition revokes access to their personal text.
    var withoutPersonalLabels: Self {
        var result = self
        result.names = nil
        result.numbers = nil
        result.prefix = nil
        return result
    }

    private static let unsafeLabel = try! NSRegularExpression(
        pattern: #"(?i)://|www\.|[/\\@?=%]|manifest\.json|[a-z0-9_-]{32,}|(?:auth(?:orization)?|access|session|cookie|token|password|pwd|passcode|signature|secret|api[_-]?key|key|credentials?|magnet)\s*:|bearer\s+|^(?:tv|channels?|iptv|live|linear|events?|sports?)\|"#)

    static func label(_ input: String) -> String? {
        guard input.utf8.count <= 320, input.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = value.precomposedStringWithCompatibilityMapping
        guard (1...80).contains(value.count), plain.rangeOfCharacter(from: .controlCharacters) == nil,
              unsafeLabel.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)) == nil else { return nil }
        return value
    }

    static func folded(_ input: String) -> String {
        input.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_GB"))
    }

    func title(_ key: String, original: String) -> String {
        if let alias = names?[key] { return alias }
        guard key.hasPrefix("station."), let prefix,
              let match = original.range(of: prefix, options: [.anchored, .caseInsensitive, .literal]) else { return original }
        let stripped = original[match.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? original : stripped
    }

    mutating func setName(_ name: String?, for key: String) {
        if let name {
            if names == nil { names = [:] }
            names?[key] = name
        } else {
            names?[key] = nil
            if names?.isEmpty == true { names = nil }
        }
    }

    mutating func setNumber(_ number: Int?, for key: String) {
        if let number {
            if numbers == nil { numbers = [:] }
            numbers?[key] = number
        } else {
            numbers?[key] = nil
            if numbers?.isEmpty == true { numbers = nil }
        }
    }

    mutating func setHidden(_ hidden: Bool, keys: Set<String>, groups: Bool) {
        if groups {
            if hidden { hiddenGroups.formUnion(keys) }
            else { knownGroups?.formUnion(keys); hiddenGroups.subtract(keys) }
        } else if hidden { hiddenChannels.formUnion(keys) }
        else { hiddenChannels.subtract(keys) }
    }

    private var hiddenGroups = Set<String>()
    private var hiddenChannels = Set<String>()
    private var knownGroups: Set<String>?

    var hideNew: Bool { knownGroups != nil }
    var filtersVisibility: Bool { hideNew || !hiddenGroups.isEmpty || !hiddenChannels.isEmpty }
    func hidesGroup(_ key: String) -> Bool { hiddenGroups.contains(key) || knownGroups?.contains(key) == false }
    func hidesChannel(_ key: String) -> Bool { hiddenChannels.contains(key) }

    mutating func setHideNew(_ enabled: Bool, current: Set<String>) {
        guard enabled != hideNew else { return }
        if let knownGroups { hiddenGroups.formUnion(current.subtracting(knownGroups)) }
        knownGroups = enabled ? current : nil
    }

    mutating func toggleGroup(_ key: String) {
        if hidesGroup(key) {
            knownGroups?.insert(key)
            hiddenGroups.remove(key)
        } else {
            hiddenGroups.insert(key)
        }
    }

    mutating func toggleChannel(_ key: String) {
        if !hiddenChannels.insert(key).inserted { hiddenChannels.remove(key) }
    }

    static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    fileprivate var valid: Bool {
        func rail(_ key: String) -> Bool { key.hasPrefix("rail.") && Self.digest(String(key.dropFirst(5))) }
        func station(_ key: String) -> Bool { key.hasPrefix("station.") && Self.digest(String(key.dropFirst(8))) }
        func rank(_ value: Int) -> Bool { value > 0 && value <= sequence }
        if let names {
            guard names.count <= 9999, names.allSatisfy({ (rail($0.key) || station($0.key)) && Self.label($0.value) == $0.value }) else { return false }
        }
        if let prefix, Self.label(prefix) != prefix { return false }
        guard explicit.count <= 9999, Set(explicit.values).count == explicit.count,
              explicit.allSatisfy({ station($0.key) && (1...9999).contains($0.value) }) else { return false }
        return hiddenGroups.allSatisfy(rail) && knownGroups?.allSatisfy(rail) != false &&
            hiddenChannels.allSatisfy(station) && sequence >= 0 && sequence < Int.max &&
            groupMoves.keys.allSatisfy(rail) && groupMoves.values.allSatisfy(rank) &&
            channelMoves.keys.allSatisfy(station) && channelMoves.values.allSatisfy(rank)
    }
}

/// Explicitly chosen station groups can span visible playlists. A linked group
/// follows one exact provider rail. Neither stores the provider label or address.
struct LiveStationGroups: Codable, Equatable {
    static let partition = LiveGuideChannel.digest("viewer-station-groups-v1")
    static let memberLimit = 5_000
    static let groupLimit = 64

    struct Group: Identifiable, Codable, Equatable {
        var id = "custom." + LiveGuideChannel.digest(UUID().uuidString)
        var name: String
        var following: String?
        var members: [String] = []

        var valid: Bool {
            guard id.hasPrefix("custom."), LiveChannelLayout.digest(String(id.dropFirst(7))),
                  LiveChannelLayout.label(name) == name else { return false }
            if let following { return members.isEmpty && LiveStationGroups.rail(following) }
            return (1...LiveStationGroups.memberLimit).contains(members.count) &&
                LiveStationGroups.stations(members)
        }
    }

    var items: [Group] = []
    var favouriteOrder: [String] = []
    var home: String?

    private static func rail(_ key: String) -> Bool {
        key.hasPrefix("rail.") && LiveChannelLayout.digest(String(key.dropFirst(5)))
    }

    private static func stations(_ keys: [String]) -> Bool {
        Set(keys).count == keys.count && keys.allSatisfy {
            $0.hasPrefix("station.") && LiveChannelLayout.digest(String($0.dropFirst(8)))
        }
    }

    var valid: Bool {
        guard items.count <= Self.groupLimit, items.allSatisfy(\.valid),
              Set(items.map(\.id)).count == items.count,
              Set(items.map { LiveChannelLayout.folded($0.name) }).count == items.count,
              favouriteOrder.count <= LiveTVLibraryPolicy.favouriteLimit, Self.stations(favouriteOrder) else { return false }
        guard let home else { return true }
        return Self.rail(home) || items.contains { $0.id == home }
    }

    /// Reorder just the visible members. Temporarily missing stations keep their slots.
    static func replacingVisible(_ original: [String], visible: Set<String>, with chosen: [String]) -> [String] {
        var next = chosen.makeIterator()
        var result = original.compactMap { visible.contains($0) ? next.next() : $0 }
        result.append(contentsOf: next)
        return result
    }
}

/// Where the Live TV memory is kept. The device store is the app's own defaults, beside the rest of this device's
/// playback memory, where the account boundary purges it; settings sync and the backup leave its keys out.
@MainActor
protocol LiveTVStorage: AnyObject {
    func data(forKey key: String) -> Data?
    func containsValue(forKey key: String) -> Bool
    func setData(_ data: Data?, forKey key: String)
}

extension LiveTVStorage {
    func containsValue(forKey key: String) -> Bool { data(forKey: key) != nil }
}

@MainActor
final class LiveTVDeviceStorage: LiveTVStorage {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func data(forKey key: String) -> Data? { defaults.data(forKey: key) }
    func containsValue(forKey key: String) -> Bool { defaults.object(forKey: key) != nil }

    func setData(_ data: Data?, forKey key: String) {
        if let data { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

/// The active profile's Live TV memory, published for the Live screens.
@MainActor
final class LiveTVPreferences: ObservableObject {
    static let shared = LiveTVPreferences(storage: LiveTVDeviceStorage())

    static let favouritesKey = "vortx.live.favorites"
    static let recentsKey = "vortx.live.recents"
    static let remindersKey = "vortx.live.reminders"
    static let numbersKey = "vortx.live.numbers"
    static let layoutKey = "vortx.live.layout"
    /// Each list is saved under `<key>.<profile id>`; the account boundary forgets every profile's by these.
    static let profileKeyPrefixes = [favouritesKey, recentsKey, remindersKey, numbersKey, layoutKey].map { $0 + "." }

    @Published private(set) var layoutRevision = UUID()
    @Published private(set) var protectionRevision = UUID()
    @Published private(set) var alternativeRevision = UUID()
    @Published private(set) var agendaRevision = UUID()
    @Published private(set) var guideRevision = UUID()

    private func layoutKey(_ scope: LiveChannelLayout.Scope) -> String? {
        guard scope.binding == binding, scope.viewer.uuidString == profileID, let partition = scope.partition else { return nil }
        return key(Self.layoutKey) + "." + partition
    }

    func layout(for scope: LiveChannelLayout.Scope, current: () -> Bool) -> LiveChannelLayout? {
        guard let slot = layoutKey(scope), current() else { return nil }
        let data = storage.data(forKey: slot)
        guard current(), scope.binding == binding else { return nil }
        guard let data else {
            guard !storage.containsValue(forKey: slot), current(), scope.binding == binding else { return nil }
            return LiveChannelLayout()
        }
        // Never expose hidden stations if their layout is damaged.
        guard data.count <= 900_000,
              let saved = try? JSONDecoder().decode(LiveChannelLayout.self, from: data),
              saved.valid else { return nil }
        return saved
    }

    /// Compare the version the viewer edited before writing, including after a sheet or dialog.
    func save(_ next: LiveChannelLayout, replacing prior: LiveChannelLayout, for scope: LiveChannelLayout.Scope,
              current: () -> Bool) -> Bool {
        guard let slot = layoutKey(scope), next.valid,
              layout(for: scope, current: current) == prior else { return false }
        if next == prior { return true }
        let bytes: Data?
        if next == LiveChannelLayout() {
            bytes = nil
        } else {
            guard let encoded = try? LiveTVJSON.encoder().encode(next), encoded.count <= 900_000 else { return false }
            bytes = encoded
        }
        guard current(), scope.binding == binding else { return false }
        storage.setData(bytes, forKey: slot)
        guard current(), scope.binding == binding, storage.data(forKey: slot) == bytes,
              current(), scope.binding == binding else { return false }
        layoutRevision = UUID()
        return current() && scope.binding == binding
    }

    private func groupSlot(_ scope: LiveChannelLayout.Scope) -> String? {
        guard scope.playlist == LiveStationGroups.partition, let key = layoutKey(scope) else { return nil }
        return key + ".groups"
    }

    func groups(for scope: LiveChannelLayout.Scope, current: () -> Bool) -> LiveStationGroups? {
        guard let slot = groupSlot(scope), current() else { return nil }
        let data = storage.data(forKey: slot)
        guard current(), scope.binding == binding else { return nil }
        guard let data else {
            guard !storage.containsValue(forKey: slot), current(), scope.binding == binding else { return nil }
            return .init()
        }
        guard data.count <= 700_000, let saved = try? JSONDecoder().decode(LiveStationGroups.self, from: data),
              saved.valid else { return nil }
        return saved
    }

    func saveGroups(_ next: LiveStationGroups, replacing prior: LiveStationGroups,
                    scope: LiveChannelLayout.Scope, current: () -> Bool) -> Bool {
        guard let slot = groupSlot(scope), next.valid, groups(for: scope, current: current) == prior else { return false }
        if next == prior { return true }
        guard let bytes = try? LiveTVJSON.encoder().encode(next), bytes.count <= 700_000,
              current(), scope.binding == binding else { return false }
        storage.setData(next == LiveStationGroups() ? nil : bytes, forKey: slot)
        guard groups(for: scope, current: current) == next else { return false }
        layoutRevision = UUID()
        return true
    }

    /// Store only hashes of exact associations in this account and viewer's local slot.
    func onDemandSeparations(scope: LiveChannelLayout.Scope, current: () -> Bool) -> Set<String>? {
        guard let key = layoutKey(scope), current() else { return nil }
        let slot = key + ".onDemand"
        guard let data = storage.data(forKey: slot) else {
            guard !storage.containsValue(forKey: slot), current(), scope.binding == binding else { return nil }
            return []
        }
        guard data.count <= 65_536, let values = try? JSONDecoder().decode([String].self, from: data),
              values.count <= 500, values.allSatisfy(LiveChannelLayout.digest), Set(values).count == values.count,
              current(), scope.binding == binding else { return nil }
        return Set(values)
    }

    func changeOnDemandSeparations(_ values: Set<String>, replacing previous: Set<String>,
                                   scope: LiveChannelLayout.Scope, current: () -> Bool) -> Bool {
        guard let key = layoutKey(scope), values.count <= 500, values.allSatisfy(LiveChannelLayout.digest),
              onDemandSeparations(scope: scope, current: current) == previous,
              let data = try? LiveTVJSON.encoder().encode(values.sorted()),
              current(), scope.binding == binding else { return false }
        storage.setData(values.isEmpty ? nil : data, forKey: key + ".onDemand")
        return onDemandSeparations(scope: scope, current: current) == values
    }

    /// A merge can only append to the two lists the viewer reviewed. Read back both
    /// values before publishing. Undo a refused second write only while we own the first.
    func mergeStationTransfer(_ next: [String], groups additions: LiveStationGroups,
                              previous: [String], previousGroups: LiveStationGroups,
                              scope: LiveChannelLayout.Scope, current: () -> Bool) -> Bool {
        guard let slot = groupSlot(scope), current(), favourites == previous,
              next.starts(with: previous), next.count <= LiveTVLibraryPolicy.favouriteLimit,
              Set(next).count == next.count, additions.valid, additions.items.starts(with: previousGroups.items),
              additions.home == previousGroups.home, additions.favouriteOrder == previousGroups.favouriteOrder,
              next != previous || additions != previousGroups,
              groups(for: scope, current: current) == previousGroups,
              let groupData = try? LiveTVJSON.encoder().encode(additions), groupData.count <= 700_000,
              let favouriteData = try? LiveTVJSON.encoder().encode(next) else { return false }
        let favouriteSlot = key(Self.favouritesKey)
        let old = storage.data(forKey: favouriteSlot)
        let saved = old.flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        guard saved == previous || (previous.isEmpty && !storage.containsValue(forKey: favouriteSlot)),
              current(), scope.binding == binding, favourites == previous else { return false }
        if next != previous {
            storage.setData(favouriteData, forKey: favouriteSlot)
            guard storage.data(forKey: favouriteSlot) == favouriteData else { return false }
        }
        func owns() -> Bool { current() && scope.binding == binding && favourites == previous }
        if additions != previousGroups, owns(), groups(for: scope, current: owns) == previousGroups {
            storage.setData(groupData, forKey: slot)
        }
        guard owns(), groups(for: scope, current: owns) == additions,
              storage.data(forKey: favouriteSlot) == (next == previous ? old : favouriteData), owns() else {
            if next != previous, owns(), storage.data(forKey: favouriteSlot) == favouriteData {
                storage.setData(old, forKey: favouriteSlot)
            }
            return false
        }
        if next != previous { favourites = next }
        if additions != previousGroups, scope.binding == binding { layoutRevision = UUID() }
        return scope.binding == binding
    }

    private func repairSlot(_ scope: LiveChannelLayout.Scope) -> String? {
        scope.playlist == LiveStationGroups.partition ? groupSlot(scope) : layoutKey(scope)
    }

    /// Absent records are healthy defaults. A revoked read never authorises a reset.
    func needsRepair(_ scope: LiveChannelLayout.Scope, current: () -> Bool) -> Bool {
        guard let slot = repairSlot(scope), current(), storage.containsValue(forKey: slot) else { return false }
        let damaged = scope.playlist == LiveStationGroups.partition
            ? groups(for: scope, current: current) == nil : layout(for: scope, current: current) == nil
        return damaged && current() && scope.binding == binding
    }

    /// Called only from the destructive confirmation. Recheck the exact slot so a
    /// repaired record or a profile change while the dialog was open wins.
    func repair(_ scope: LiveChannelLayout.Scope, current: () -> Bool) -> Bool {
        guard let slot = repairSlot(scope), needsRepair(scope, current: current) else { return false }
        storage.setData(nil, forKey: slot)
        guard !storage.containsValue(forKey: slot), current(), scope.binding == binding else { return false }
        layoutRevision = UUID()
        return true
    }

    /// A separate suffix keeps layout resets independent while retaining the same account
    /// and profile purge, and the same device-only exclusion from settings backup.
    private func alternativeSlot(_ channel: LiveGuideChannel, _ scope: LiveChannelLayout.Scope) -> String? {
        guard channel.isLinearStation, !channel.addonBase.isEmpty,
              scope.playlist == LiveGuideChannel.digest(channel.addonBase),
              let slot = layoutKey(scope) else { return nil }
        return slot + ".alternatives." + channel.key
    }

    private func validAlternatives(_ keys: [String], primary: LiveGuideChannel) -> Bool {
        !keys.contains(primary.key) && Set(keys).count == keys.count &&
            keys.allSatisfy { $0.hasPrefix("station.") && LiveChannelLayout.digest(String($0.dropFirst(8))) }
    }

    /// Only an absent record permits ordinary unbound discovery. A damaged record
    /// keeps its provider restriction until the viewer explicitly replaces or clears it.
    enum AlternativeRecord: Equatable {
        case absent, damaged, linked([String])

        var keys: [String] {
            if case .linked(let keys) = self { return keys }
            return []
        }
    }

    func alternatives(for channel: LiveGuideChannel, scope: LiveChannelLayout.Scope,
                      current: () -> Bool) -> AlternativeRecord? {
        guard let slot = alternativeSlot(channel, scope), current() else { return nil }
        let data = storage.data(forKey: slot)
        guard current(), scope.binding == binding else { return nil }
        guard let data else {
            let exists = storage.containsValue(forKey: slot)
            guard current(), scope.binding == binding else { return nil }
            return exists ? .damaged : .absent
        }
        guard data.count <= 900_000,
              let keys = try? JSONDecoder().decode([String].self, from: data), !keys.isEmpty,
              validAlternatives(keys, primary: channel) else { return .damaged }
        return .linked(keys)
    }

    func saveAlternatives(_ keys: [String], replacing prior: AlternativeRecord, for channel: LiveGuideChannel,
                          scope: LiveChannelLayout.Scope, current: () -> Bool) -> Bool {
        guard let slot = alternativeSlot(channel, scope), validAlternatives(keys, primary: channel),
              alternatives(for: channel, scope: scope, current: current) == prior else { return false }
        let replacement: AlternativeRecord = keys.isEmpty ? .absent : .linked(keys)
        if replacement == prior { return true }
        guard let data = try? LiveTVJSON.encoder().encode(keys), data.count <= 900_000,
              current(), scope.binding == binding else { return false }
        storage.setData(keys.isEmpty ? nil : data, forKey: slot)
        guard alternatives(for: channel, scope: scope, current: current) == replacement else { return false }
        alternativeRevision = UUID()
        return true
    }

    struct Visit {
        fileprivate let id = UUID()
        fileprivate let channel: LiveGuideChannel
    }

    private var assignments: [String: Int]?

    func numbering(for channels: [LiveGuideChannel], binding expected: UUID,
                   explicit: [String: Int] = [:]) -> LiveChannelNumbers.Lineup {
        guard expected == binding else { return .init() }
        let slot = key(Self.numbersKey)
        if assignments == nil {
            if let data = storage.data(forKey: slot), data.count <= 900_000,
               let saved = try? JSONDecoder().decode([String: Int].self, from: data), saved.count <= 9999 {
                assignments = saved.filter { key, n in
                    (1...9999).contains(n) && key.utf8.count == 72 && key.hasPrefix("station.") &&
                        key.utf8.dropFirst(8).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                }
            } else { assignments = [:] }
        }
        let result = LiveChannelNumbers.lineup(channels, previous: assignments ?? [:], favourites: favourites)
        if result.reserved != assignments, let data = try? LiveTVJSON.encoder().encode(result.reserved) {
            assignments = result.reserved
            storage.setData(data, forKey: slot)
        }
        // Explicit choices are a presentation overlay. Never feed them back into
        // automatic reservations, so clearing a choice restores the old shortcut.
        guard expected == binding else { return .init() }
        return explicit.isEmpty ? result : LiveChannelNumbers.lineup(channels, previous: result.reserved,
                                                                      favourites: favourites, explicit: explicit)
    }

    // A hard schedule refusal belongs to this viewer and add-on registry only. No provider data is stored.
    private var declinedRegistry: UUID?
    @Published private var declined: Set<String> = []

    func declinedSchedules(registry: UUID?) -> Set<String> {
        registry == declinedRegistry ? declined : []
    }

    func declineSchedule(_ channel: LiveGuideChannel, binding expected: UUID, registry: UUID) {
        guard binding == expected else { return }
        let keys = declinedSchedules(registry: registry)
        declinedRegistry = registry
        declined = keys.union([channel.key])
    }

    private var pendingVisit: UUID?
    private var confirmedVisit: UUID?

    func ownsPlayback(_ visit: Visit) -> Bool { confirmedVisit == visit.id }

    private(set) var binding = UUID()
    @Published private(set) var profileID: String
    @Published private(set) var favourites: [String] = []
    @Published private(set) var recents: [String] = []
    @Published private(set) var remembersStations = true
    @Published private(set) var reminders: [LiveReminder] = []

    private let storage: LiveTVStorage

    init(storage: LiveTVStorage, profileID: String = "default", now: Date = Date()) {
        self.storage = storage
        self.profileID = profileID
        load(now: now)
    }

    /// Switches to `profileID`'s memory. Cheap when it is already the active one.
    func bind(profileID: String, now: Date = Date()) {
        guard profileID != self.profileID else { return }
        self.profileID = profileID
        load(now: now)
    }

    /// Reads the active profile's memory again. The account boundary calls this after it forgets the memory, so
    /// nothing it removed is shown, or written back by the next change, from what this store still held.
    func reload(now: Date = Date()) {
        load(now: now)
    }

    var previousKey: String? { LiveTVLibraryPolicy.previous(in: recents) }

    func isFavourite(_ key: String) -> Bool { favourites.contains(key) }

    func toggleFavourite(_ key: String, legacy: String? = nil) {
        if let legacy, favourites.contains(legacy) {
            favourites.removeAll { $0 == key || $0 == legacy }
        } else {
            favourites = LiveTVLibraryPolicy.toggled(key, in: favourites)
        }
        saveStrings(favourites, under: Self.favouritesKey)
    }

    func favouriteKey(for channel: LiveGuideChannel) -> String {
        if let old = channel.legacyKey, favourites.contains(old) { return old }
        return channel.key
    }

    /// Only the latest player launch may publish its first output. Playback retries share this visit.
    func beginPlayback(_ channel: LiveGuideChannel) -> Visit {
        let visit = Visit(channel: channel)
        confirmedVisit = nil
        pendingVisit = visit.id
        return visit
    }

    func confirmPlayback(_ visit: Visit, type: String, libraryID: String, videoID: String) {
        let station = visit.channel
        guard pendingVisit == visit.id, station.isLinearStation, station.type == type,
              station.id == libraryID, libraryID == videoID else { return }
        pendingVisit = nil
        confirmedVisit = visit.id
        recordOpened(station.key, replacing: station.legacyKey)
    }

    func recordOpened(_ key: String, replacing legacy: String? = nil) {
        guard remembersStations else { return }
        let updated = LiveTVLibraryPolicy.opened(key, recents: recents.filter { $0 != legacy })
        guard updated != recents else { return }
        recents = updated
        saveStrings(recents, under: Self.recentsKey)
    }

    private var stationHistoryKey: String { key(Self.layoutKey) + ".stationHistoryOff" }

    /// Use the existing device-local profile purge. A re-bound account with the same
    /// profile ID also needs the acknowledged viewer stamp to read a station choice.
    func withStationData<T>(stamp: String, binding expected: UUID, current: () -> Bool,
                            _ operation: (LiveTVStorage, String) -> T?) -> T? {
        guard UUID(uuidString: profileID) != nil, stamp.utf8.count == 44, Data(base64Encoded: stamp)?.count == 32,
              binding == expected, current() else { return nil }
        let value = operation(storage, key(Self.layoutKey) + ".stationPlayback." + stamp)
        return binding == expected && current() ? value : nil
    }

    func clearStationHistory(stamp: String, binding expected: UUID, current: () -> Bool) -> Bool {
        withStationData(stamp: stamp, binding: expected, current: current) { store, slot in
            let recent = key(Self.recentsKey)
            store.setData(nil, forKey: slot)
            store.setData(nil, forKey: recent)
            guard binding == expected, current(), !store.containsValue(forKey: slot),
                  !store.containsValue(forKey: recent) else { return false }
            pendingVisit = nil
            recents = []
            return true
        } == true
    }

    func setStationHistory(_ remember: Bool, stamp: String, binding expected: UUID, current: () -> Bool) -> Bool {
        guard remembersStations != remember, binding == expected, current() else { return false }
        let policy = stationHistoryKey
        guard clearStationHistory(stamp: stamp, binding: expected, current: current) else { return false }
        storage.setData(remember ? nil : Data([1]), forKey: policy)
        guard binding == expected, current(), storage.containsValue(forKey: policy) == !remember else { return false }
        remembersStations = remember
        return true
    }

    func hasReminder(channelKey: String, start: Date) -> Bool {
        let id = LiveReminderPolicy.id(channelKey: channelKey, start: start)
        return reminders.contains { $0.slot == id }
    }

    func reconcile(_ channel: LiveGuideChannel, programmes: [LiveGuideProgramme], binding: UUID, now: Date) {
        guard binding == self.binding else { return }
        let updated = LiveReminderPolicy.reconciled(reminders, channel: channel, programmes: programmes, now: now)
        guard updated != reminders else { return }
        reminders = updated
        saveReminders()
    }

    func toggleReminder(_ reminder: LiveReminder, now: Date = Date()) {
        reminders = LiveReminderPolicy.toggled(reminder, in: reminders, now: now)
        saveReminders()
    }

    func dismissReminder(_ reminder: LiveReminder) {
        guard reminders.contains(reminder) else { return }
        reminders.removeAll { $0 == reminder }
        saveReminders()
    }

    func dueReminders(now: Date = Date()) -> [LiveReminder] { LiveReminderPolicy.due(reminders, now: now) }

    /// Watch on a reminder's banner: the reminder's channel, found by `resolve` among the channels listed right
    /// now. Only a channel that is found uses the reminder up; one that is not (its catalog is still loading, or
    /// its add-on was removed) opens nothing and keeps the reminder.
    func watchReminder<Channel>(_ reminder: LiveReminder, resolve: (String) -> Channel?) -> Channel? {
        guard reminders.contains(reminder), let channel = resolve(reminder.channelKey) else { return nil }
        dismissReminder(reminder)
        return channel
    }

    private func key(_ base: String) -> String { "\(base).\(profileID)" }

    private func load(now: Date) {
        assignments = nil
        confirmedVisit = nil
        pendingVisit = nil
        binding = UUID()
        layoutRevision = UUID()
        declinedRegistry = nil
        declined = []
        favourites = strings(under: Self.favouritesKey)
        remembersStations = !storage.containsValue(forKey: stationHistoryKey)
        recents = remembersStations ? Array(strings(under: Self.recentsKey).prefix(LiveTVLibraryPolicy.recentLimit)) : []
        let stored = LiveReminderPolicy.decode(storage.data(forKey: key(Self.remindersKey)))
        reminders = LiveReminderPolicy.pruned(stored, now: now)
        if reminders.count != stored.count { saveReminders() }
    }

    private func strings(under base: String) -> [String] {
        guard let data = storage.data(forKey: key(base)),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return list
    }

    private func saveStrings(_ list: [String], under base: String) {
        let data = list.isEmpty ? nil : (try? LiveTVJSON.encoder().encode(list))
        storage.setData(data, forKey: key(base))
    }

    private func saveReminders() {
        storage.setData(reminders.isEmpty ? nil : LiveReminderPolicy.encode(reminders), forKey: key(Self.remindersKey))
    }
}

/// Only opaque guide labels and station identities are retained on this device.
/// The shared partition allows one viewer to follow the same team across providers.
struct LiveAgendaPreferences: Codable, Equatable, Sendable {
    static let partition = LiveGuideChannel.digest("sports-agenda-v1")
    private(set) var followed: Set<String> = []
    private(set) var corrections: [String: String] = [:]
    private var order: [String] = []

    mutating func toggle(_ key: String) {
        if !followed.insert(key).inserted { followed.remove(key) }
    }

    mutating func correct(_ event: String, channel: String?) {
        order.removeAll { $0 == event }
        corrections[event] = channel
        if channel != nil { order.append(event) }
        if order.count > 500 { corrections[order.removeFirst()] = nil }
    }

    func channel(for event: String, visible: [String: LiveGuideChannel]) -> LiveGuideChannel? {
        guard let key = corrections[event], let target = visible[key], target.key == key,
              target.isLinearStation else { return nil }
        return target
    }

    fileprivate var valid: Bool {
        followed.count <= 500 && followed.allSatisfy(LiveChannelLayout.digest) &&
            order.count == corrections.count && order.count <= 500 && Set(order) == Set(corrections.keys) &&
            order.allSatisfy(LiveChannelLayout.digest) && corrections.values.allSatisfy {
                $0.hasPrefix("station.") && LiveChannelLayout.digest(String($0.dropFirst(8)))
            }
    }
}

extension LiveTVPreferences {
    private func agendaSlot(_ scope: LiveChannelLayout.Scope) -> String? {
        guard scope.playlist == LiveAgendaPreferences.partition, let slot = layoutKey(scope) else { return nil }
        return slot + ".agenda"
    }

    func agenda(for scope: LiveChannelLayout.Scope, current: () -> Bool) -> LiveAgendaPreferences? {
        guard let slot = agendaSlot(scope), current() else { return nil }
        let data = storage.data(forKey: slot)
        guard current(), scope.binding == binding else { return nil }
        guard let data else {
            guard !storage.containsValue(forKey: slot), current(), scope.binding == binding else { return nil }
            return .init()
        }
        guard data.count <= 200_000, let saved = try? JSONDecoder().decode(LiveAgendaPreferences.self, from: data),
              saved.valid else { return nil }
        return saved
    }

    func saveAgenda(_ next: LiveAgendaPreferences, replacing prior: LiveAgendaPreferences,
                    scope: LiveChannelLayout.Scope, current: () -> Bool) -> Bool {
        guard let slot = agendaSlot(scope), next.valid, agenda(for: scope, current: current) == prior,
              let data = try? LiveTVJSON.encoder().encode(next), data.count <= 200_000,
              current(), scope.binding == binding else { return false }
        storage.setData(next == LiveAgendaPreferences() ? nil : data, forKey: slot)
        guard agenda(for: scope, current: current) == next else { return false }
        agendaRevision = UUID()
        return true
    }
}

/// Device playback memory owns the sign-out, adoption, launch and profile-deletion
/// boundaries. A command-line fixture never resolves an installed application's store.
enum LiveRecordingStorage {
    static let retention: TimeInterval = 7 * 86_400

    static var root: URL? {
        #if os(tvOS)
        let location = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let location = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        guard Bundle.main.bundleURL.pathExtension == "app", let identifier = Bundle.main.bundleIdentifier,
              identifier.range(of: #"^[a-zA-Z0-9.-]+\z"#, options: .regularExpression) != nil,
              let base = FileManager.default.urls(for: location, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent(identifier + ".live-recordings", isDirectory: true)
    }

    static func retire(profileID: UUID? = nil, root: URL? = root) {
        guard let root, directory(root) else { return }
        let retiring = profileID.map { root.appendingPathComponent($0.uuidString, isDirectory: true) } ?? root
        try? FileManager.default.removeItem(at: retiring)
    }

    private static func directory(_ url: URL) -> Bool {
        guard let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return info.isDirectory == true && info.isSymbolicLink != true
    }

    private static func children(_ url: URL) -> [URL] {
        guard directory(url) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys:
            [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey])) ?? []
    }

    /// A fresh binding for the same profile must never recover its predecessor's files.
    static func retireReplacedBindings(in profile: URL, retaining stamp: String) {
        for slot in children(profile) where slot.lastPathComponent != stamp &&
            slot.lastPathComponent.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil {
            try? FileManager.default.removeItem(at: slot)
        }
    }

    /// Only an acknowledged account roster can establish removal. Leave retained sessions intact.
    static func reconcile(retaining profiles: Set<UUID>, root: URL? = root) {
        guard let root else { return }
        for folder in children(root) {
            guard let id = UUID(uuidString: folder.lastPathComponent), !profiles.contains(id), directory(folder) else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Runs before any player can open at launch. Interrupted buffers and expired media
    /// from inactive profiles cannot wait for those viewers to return to Recordings.
    static func reconcile(root: URL? = root, now: Date = Date()) {
        guard let root else { return }
        for profile in children(root) where UUID(uuidString: profile.lastPathComponent) != nil {
            for slot in children(profile) where slot.lastPathComponent.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil {
                for item in children(slot) {
                    if item.lastPathComponent == "buffer" { try? FileManager.default.removeItem(at: item) }
                    let capture = item.deletingPathExtension()
                    guard UUID(uuidString: capture.lastPathComponent) != nil else { continue }
                    if item.pathExtension == "breaks", !FileManager.default.fileExists(atPath: capture.appendingPathExtension("ts").path) {
                        try? FileManager.default.removeItem(at: item)
                    }
                    guard item.pathExtension == "ts", let date = try? item.resourceValues(forKeys: [.creationDateKey]).creationDate,
                          now.timeIntervalSince(date) >= retention else { continue }
                    try? FileManager.default.removeItem(at: item)
                    try? FileManager.default.removeItem(at: capture.appendingPathExtension("breaks"))
                }
            }
        }
    }
}

extension LiveTVPreferences {
    struct GuideScope {
        let layout: LiveChannelLayout.Scope
        let stamp: String
    }

    /// The acknowledged stamp already includes the account namespace, profile and
    /// binding transaction. Use it in the normal Live slot so remote roster changes
    /// can remove only a replaced viewer’s guide, without removing playlist settings.
    private func guideKey(_ scope: GuideScope) -> String? {
        guard layoutKey(scope.layout) != nil, Data(base64Encoded: scope.stamp)?.count == 32 else { return nil }
        return key(Self.layoutKey) + "." + scope.stamp + ".guide"
    }

    /// Zero bytes represent an absent guide record. A malformed value must never look absent.
    func guideRecord(for scope: GuideScope, current: () -> Bool) -> Data? {
        guard let slot = guideKey(scope), current() else { return nil }
        let data = storage.data(forKey: slot)
        guard data.map({ (1...800_000).contains($0.count) }) ?? !storage.containsValue(forKey: slot),
              current(), scope.layout.binding == binding else { return nil }
        return data ?? Data()
    }

    func replaceGuideRecord(_ next: Data, replacing prior: Data, scope: GuideScope,
                            current: () -> Bool) -> Bool {
        guard next.count <= 800_000, let slot = guideKey(scope),
              guideRecord(for: scope, current: current) == prior, current(), scope.layout.binding == binding else { return false }
        storage.setData(next.isEmpty ? nil : next, forKey: slot)
        guard guideRecord(for: scope, current: current) == next else { return false }
        guideRevision = UUID()
        return true
    }
}

/// A device policy for one signed-in account. A group also withholds its stations on
/// other rails, including the members seen at the time of the edit. Neither resetting a
/// viewer's layout nor changing profiles removes these restrictions.
struct LiveStationProtection: Codable, Equatable {
    struct Playlist: Codable, Equatable {
        var groups: [String: Set<String>] = [:]
        var channels: Set<String> = []
        var empty: Bool { groups.isEmpty && channels.isEmpty }
    }

    var settingsLocked = false
    var playlists: [String: Playlist] = [:]
    var restrictsListings: Bool { !playlists.isEmpty }

    /// Keep an opaque, PIN-protected way to clear rules for an unloaded or removed source.
    func editorSources(available: [String]) -> [String] {
        var seen = Set<String>()
        return (available + playlists.keys.sorted()).filter { seen.insert($0).inserted }
    }

    fileprivate var valid: Bool {
        func station(_ key: String) -> Bool {
            key.hasPrefix("station.") && LiveChannelLayout.digest(String(key.dropFirst(8)))
        }
        return playlists.allSatisfy { key, value in
            LiveChannelLayout.digest(key) && !value.empty && value.channels.allSatisfy(station) &&
                value.groups.allSatisfy { group, keys in
                    group.hasPrefix("rail.") && LiveChannelLayout.digest(String(group.dropFirst(5))) &&
                        !keys.isEmpty && keys.allSatisfy(station)
                }
        }
    }
}

extension LiveTVPreferences {
    /// The device-only prefix is excluded from settings import, backup and sync. An
    /// unavailable or damaged record cannot be interpreted as permission to show Live.
    func protection(owner: String) -> LiveStationProtection? {
        guard LiveChannelLayout.digest(owner) else { return nil }
        let slot = "vortx.live.protection.v1." + owner
        guard let bytes = storage.data(forKey: slot) else {
            return storage.containsValue(forKey: slot) ? nil : .init()
        }
        guard bytes.count <= 900_000,
              let value = try? JSONDecoder().decode(LiveStationProtection.self, from: bytes),
              value.valid else { return nil }
        return value
    }

    func saveProtection(_ next: LiveStationProtection, replacing previous: LiveStationProtection?,
                        owner: String, current: () -> Bool) -> Bool {
        let slot = "vortx.live.protection.v1." + owner
        let revision = protectionRevision
        guard LiveChannelLayout.digest(owner), current(), next.valid,
              let bytes = try? LiveTVJSON.encoder().encode(next), bytes.count <= 900_000 else { return false }
        let prior = storage.data(forKey: slot)
        let hadValue = storage.containsValue(forKey: slot)
        guard protection(owner: owner) == previous, current(), revision == protectionRevision else { return false }
        guard next != previous else { return true }
        let attempted = next == LiveStationProtection() ? nil : bytes
        storage.setData(attempted, forKey: slot)
        let confirmed = protection(owner: owner) == next && current() && revision == protectionRevision
        // A synchronous observer may retire the grant during storage. Roll back only
        // our attempted value, preserving newer edits and even damaged original bytes.
        if !confirmed, revision == protectionRevision, storage.data(forKey: slot) == attempted,
           storage.containsValue(forKey: slot) == (attempted != nil) {
            storage.setData(prior ?? (hadValue ? Data() : nil), forKey: slot)
        }
        pendingVisit = nil
        protectionRevision = UUID()
        layoutRevision = UUID()
        return confirmed
    }
}

/// One shared retry budget per owner, independent of the number of sheets or windows.
struct LivePINAttempts {
    private var failures = 0
    private(set) var retryAt: TimeInterval = 0

    mutating func verify(at now: TimeInterval, matches: () -> Bool) -> Bool {
        guard now.isFinite, now >= retryAt else { return false }
        if matches() {
            failures = 0
            return true
        }
        failures += 1
        if failures == 3 {
            retryAt = now + 30
            failures = 0
        }
        return false
    }
}

/// One presentation only. A successful check is never a viewing entitlement. Closing
/// the page or leaving the foreground invalidates every retained copy of this request.
@MainActor final class LivePINSession {
    enum Route: Equatable { case playlist(String), settings }
    struct Context: Equatable {
        var owner: String
        var viewer: UUID
        var registry: UUID
        var lifetime: UUID
        var revision: UUID
        var route: Route
    }

    private let context: Context
    private let opened: TimeInterval
    private var approved: TimeInterval?
    private var revoked = false

    init(context: Context, now: TimeInterval) {
        self.context = context
        opened = now
    }

    func revoke() { revoked = true }

    func verify(_ current: Context?, now: TimeInterval, matches: () -> Bool) -> Bool {
        guard !revoked, approved == nil, current == context, now >= opened, now < opened + 120,
              matches(), !revoked else { return false }
        approved = now
        return true
    }

    func permits(_ current: Context?, now: TimeInterval) -> Bool {
        guard !revoked, current == context, let approved else { return false }
        return now >= approved && now < approved + 120
    }
}
