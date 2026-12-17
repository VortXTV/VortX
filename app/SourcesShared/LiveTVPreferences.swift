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

/// Channel numbers are list positions in the guide's channel order until the IPTV service sends real numbers.
enum LiveChannelNumbers {
    static func numbers(for channels: [LiveGuideChannel]) -> [String: Int] {
        var result: [String: Int] = [:]
        for (index, channel) in channels.enumerated() where result[channel.key] == nil { result[channel.key] = index + 1 }
        return result
    }

    static func channel(number: Int, in channels: [LiveGuideChannel]) -> LiveGuideChannel? {
        channels.indices.contains(number - 1) ? channels[number - 1] : nil
    }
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

    mutating func type(_ digit: Int, now: Date, channelCount: Int) -> Step {
        guard (0...9).contains(digit) else { return .waiting }
        if digits.count >= Self.maxDigits { digits = "" }
        digits.append(String(digit))
        lastTyped = now
        guard let number else { return .waiting }
        if digits.count >= Self.maxDigits || number * 10 > channelCount { return .ready(number) }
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

/// A programme the viewer asked to be reminded about. One channel at one start time, so a reminder survives the
/// add-on renaming or renumbering its programmes.
struct LiveReminder: Codable, Equatable, Identifiable, Sendable {
    let channelKey: String
    let channelName: String
    let title: String
    let start: Date
    let end: Date

    var id: String { LiveReminderPolicy.id(channelKey: channelKey, start: start) }

    private enum CodingKeys: String, CodingKey {
        case channelKey = "channel", channelName, title, start, end
    }

    init(channelKey: String, channelName: String, title: String, start: Date, end: Date) {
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
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(channelKey, forKey: .channelKey)
        try container.encode(channelName, forKey: .channelName)
        try container.encode(title, forKey: .title)
        try container.encode(Int64(start.timeIntervalSince1970.rounded()), forKey: .start)
        try container.encode(Int64(end.timeIntervalSince1970.rounded()), forKey: .end)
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

    static func canRemind(_ programme: LiveGuideProgramme, now: Date) -> Bool { programme.start > now }

    /// Adds the reminder, or cancels it when that programme already has one. Finished programmes are dropped and
    /// the soonest `limit` are kept.
    static func toggled(_ reminder: LiveReminder, in list: [LiveReminder], now: Date) -> [LiveReminder] {
        let current = pruned(list, now: now)
        if current.contains(where: { $0.id == reminder.id }) { return current.filter { $0.id != reminder.id } }
        return Array((current + [reminder]).sorted { $0.start < $1.start }.prefix(limit))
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
        guard let data, let list = try? JSONDecoder().decode([LiveReminder].self, from: data) else { return [] }
        return list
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

/// Where the Live TV memory is kept. The device store is the app's own defaults, beside the rest of this device's
/// playback memory, where the account boundary purges it; settings sync and the backup leave its keys out.
@MainActor
protocol LiveTVStorage: AnyObject {
    func data(forKey key: String) -> Data?
    func setData(_ data: Data?, forKey key: String)
}

@MainActor
final class LiveTVDeviceStorage: LiveTVStorage {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func data(forKey key: String) -> Data? { defaults.data(forKey: key) }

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
    /// Each list is saved under `<key>.<profile id>`; the account boundary forgets every profile's by these.
    static let profileKeyPrefixes = [favouritesKey, recentsKey, remindersKey].map { $0 + "." }

    struct Visit {
        fileprivate let id = UUID()
        fileprivate let channel: LiveGuideChannel
    }

    private var pendingVisit: UUID?
    private(set) var binding = UUID()
    @Published private(set) var profileID: String
    @Published private(set) var favourites: [String] = []
    @Published private(set) var recents: [String] = []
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

    func reminderKey(for channel: LiveGuideChannel, start: Date) -> String {
        if let old = channel.legacyKey, hasReminder(channelKey: old, start: start) { return old }
        return channel.key
    }

    /// Only the latest player launch may publish its first output. Playback retries share this visit.
    func beginPlayback(_ channel: LiveGuideChannel) -> Visit {
        let visit = Visit(channel: channel)
        pendingVisit = visit.id
        return visit
    }

    func confirmPlayback(_ visit: Visit, type: String, libraryID: String, videoID: String) {
        let station = visit.channel
        guard pendingVisit == visit.id, station.isLinearStation, station.type == type,
              station.id == libraryID, libraryID == videoID else { return }
        pendingVisit = nil
        recordOpened(station.key, replacing: station.legacyKey)
    }

    func recordOpened(_ key: String, replacing legacy: String? = nil) {
        let updated = LiveTVLibraryPolicy.opened(key, recents: recents.filter { $0 != legacy })
        guard updated != recents else { return }
        recents = updated
        saveStrings(recents, under: Self.recentsKey)
    }

    func hasReminder(channelKey: String, start: Date) -> Bool {
        let id = LiveReminderPolicy.id(channelKey: channelKey, start: start)
        return reminders.contains { $0.id == id }
    }

    func toggleReminder(_ reminder: LiveReminder, now: Date = Date()) {
        reminders = LiveReminderPolicy.toggled(reminder, in: reminders, now: now)
        saveReminders()
    }

    func dismissReminder(_ reminder: LiveReminder) {
        reminders = reminders.filter { $0.id != reminder.id }
        saveReminders()
    }

    func dueReminders(now: Date = Date()) -> [LiveReminder] { LiveReminderPolicy.due(reminders, now: now) }

    /// Watch on a reminder's banner: the reminder's channel, found by `resolve` among the channels listed right
    /// now. Only a channel that is found uses the reminder up; one that is not (its catalog is still loading, or
    /// its add-on was removed) opens nothing and keeps the reminder.
    func watchReminder<Channel>(_ reminder: LiveReminder, resolve: (String) -> Channel?) -> Channel? {
        guard let channel = resolve(reminder.channelKey) else { return nil }
        dismissReminder(reminder)
        return channel
    }

    private func key(_ base: String) -> String { "\(base).\(profileID)" }

    private func load(now: Date) {
        pendingVisit = nil
        binding = UUID()
        favourites = strings(under: Self.favouritesKey)
        recents = Array(strings(under: Self.recentsKey).prefix(LiveTVLibraryPolicy.recentLimit))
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
