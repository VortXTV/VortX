// Live TV memory: per-profile favourites and recents, the previous channel, typed channel numbers and
// programme reminders. Android LiveTVPreferencesTest.kt and the web liveGuide.test.mjs check the same cases.
// Run: scripts/test-live-tv-preferences.sh

import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@MainActor private var failures = 0
@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

@MainActor
private final class MemoryStorage: LiveTVStorage {
    var values: [String: Data] = [:]
    func data(forKey key: String) -> Data? { values[key] }
    func setData(_ data: Data?, forKey key: String) { values[key] = data }
}

@main
@MainActor
enum LiveTVPreferencesTests {
    static func main() {
        library()
        numbers()
        reminders()
        store()
        playback()
        if failures > 0 { print("\n\(failures) check(s) failed"); exit(1) }
        print("\nAll Live TV memory checks passed")
    }

    static func channel(_ id: String, _ name: String, type: String = "tv") -> LiveGuideChannel {
        LiveGuideChannel(id: id, type: type, name: name, logo: nil, addonBase: "https://a.example/manifest.json")
    }

    static func library() {
        let stations = LiveGuidePolicy.channels(from: [
            ("https://a.example/privateA/manifest.json", [("1", "tv", "One", nil)]),
            ("https://b.example/privateB/manifest.json", [("1", "tv", "Two", nil)])])
        check("each provider gets an opaque station identity",
              Set(stations.map(\.key)).count == 2 && stations.allSatisfy { $0.key.hasPrefix("station.") && $0.key.count == 72 })
        check("an ambiguous old favourite opens neither provider",
              LiveTVLibraryPolicy.channels(for: ["tv|1"], in: stations).isEmpty)
        check("a station follows its provider across reordering and cannot follow its replacement",
              LiveTVLibraryPolicy.channels(for: stations.map(\.key), in: stations.reversed()) == stations &&
              LiveTVLibraryPolicy.channels(for: [stations[1].key], in: [stations[0]]).isEmpty)
        let restored = LiveGuidePolicy.channels(from: [
            ("https://b.example/privateB/manifest.json", [("1", "tv", "Two", nil)])])
        let prefs = LiveTVPreferences(storage: MemoryStorage(), profileID: "A", now: Date(timeIntervalSince1970: 1_800_000_000))
        prefs.toggleFavourite("tv|1")
        prefs.toggleFavourite(stations[1].key)
        check("the old and new favourites resolve once when the other provider leaves",
              LiveTVLibraryPolicy.channels(for: prefs.favourites, in: restored) == restored)
        prefs.toggleFavourite(restored[0].key, legacy: restored[0].legacyKey)
        check("one removal clears both aliases for the restored station", prefs.favourites.isEmpty)
        check("numbers remain separate across providers", LiveChannelNumbers.numbers(for: stations)[stations[1].key] == 2)
        check("a bare station ID is ambiguous", LiveGuidePolicy.channelSteps(
            in: stations, type: "tv", id: "1", includingSingle: true) == nil)
        check("the selected provider can still restart its station", LiveGuidePolicy.channelSteps(
            in: stations, type: "tv", id: "1", stationKey: stations[1].stationKey, includingSingle: true)?.current == stations[1])

        var favourites = LiveTVLibraryPolicy.toggled("tv|1", in: [])
        favourites = LiveTVLibraryPolicy.toggled("tv|2", in: favourites)
        check("favourites keep the order they were added", favourites == ["tv|1", "tv|2"])
        check("toggling a favourite again removes it", LiveTVLibraryPolicy.toggled("tv|1", in: favourites) == ["tv|2"])
        let full = (0..<LiveTVLibraryPolicy.favouriteLimit).map { "tv|\($0)" }
        let overflow = LiveTVLibraryPolicy.toggled("tv|new", in: full)
        check("favourites stay bounded and keep the newest",
              overflow.count == LiveTVLibraryPolicy.favouriteLimit && overflow.last == "tv|new" && overflow.first == "tv|1")

        var recents: [String] = []
        for index in 1...12 { recents = LiveTVLibraryPolicy.opened("tv|\(index)", recents: recents) }
        check("recents keep the last ten, newest first", recents.count == 10 && recents.first == "tv|12" && recents.last == "tv|3")
        recents = LiveTVLibraryPolicy.opened("tv|5", recents: recents)
        check("opening a recent channel moves it to the front without a duplicate",
              recents.first == "tv|5" && recents.filter { $0 == "tv|5" }.count == 1 && recents.count == 10)
        check("the previous channel is the one opened before the latest", LiveTVLibraryPolicy.previous(in: recents) == "tv|12")
        check("there is no previous channel until two were opened",
              LiveTVLibraryPolicy.previous(in: ["tv|1"]) == nil && LiveTVLibraryPolicy.previous(in: []) == nil)
        var flip = ["tv|a", "tv|b"]
        flip = LiveTVLibraryPolicy.opened(LiveTVLibraryPolicy.previous(in: flip)!, recents: flip)
        check("previous channel flips between the last two", flip == ["tv|b", "tv|a"] && LiveTVLibraryPolicy.previous(in: flip) == "tv|a")

        let channels = [channel("1", "One"), channel("2", "Two"), channel("3", "Three")]
        check("saved keys resolve to channels in the saved order, skipping ones no longer listed",
              LiveTVLibraryPolicy.channels(for: ["tv|3", "tv|gone", "tv|1"], in: channels).map(\.name) == ["Three", "One"])
    }

    static func numbers() {
        let channels = (1...25).map { channel("\($0)", "Channel \($0)") }
        let numbers = LiveChannelNumbers.numbers(for: channels)
        check("channel numbers are list positions from one", numbers[channels[0].key] == 1 && numbers[channels[24].key] == 25)
        check("a number finds its channel and out of range finds none",
              LiveChannelNumbers.channel(number: 7, in: channels)?.name == "Channel 7"
                  && LiveChannelNumbers.channel(number: 0, in: channels) == nil
                  && LiveChannelNumbers.channel(number: 26, in: channels) == nil)

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var entry = LiveChannelNumberEntry()
        check("a 2 waits because 20 to 25 could follow", entry.type(2, now: start, channelCount: 25) == .waiting && entry.digits == "2")
        check("a second digit that rules out a longer number is ready at once",
              entry.type(1, now: start.addingTimeInterval(0.4), channelCount: 25) == .ready(21))
        check("taking the number clears the buffer", entry.take() == 21 && entry.digits.isEmpty && !entry.isActive)

        check("a 3 is ready at once when no channel 30 or above exists",
              entry.type(3, now: start, channelCount: 25) == .ready(3))
        entry.clear()
        check("with exactly 20 channels a 2 waits, because 20 is still a channel",
              entry.type(2, now: start, channelCount: 20) == .waiting && entry.digits == "2")
        check("and the 0 that makes 20 is ready at once", entry.type(0, now: start, channelCount: 20) == .ready(20))
        entry.clear()
        check("with exactly 20 channels a 3 is ready at once", entry.type(3, now: start, channelCount: 20) == .ready(3))
        entry.clear()
        _ = entry.type(1, now: start, channelCount: 250)
        check("the buffer is due once the pause passes", !entry.isDue(now: start.addingTimeInterval(1.0))
                  && entry.isDue(now: start.addingTimeInterval(LiveChannelNumberEntry.timeout)))
        _ = entry.type(4, now: start.addingTimeInterval(1), channelCount: 250)
        check("each digit restarts the pause", !entry.isDue(now: start.addingTimeInterval(1 + LiveChannelNumberEntry.timeout - 0.1)))
        entry.deleteLast()
        check("delete removes the last digit", entry.digits == "1" && entry.number == 1)
        entry.deleteLast()
        check("deleting the only digit empties the buffer", !entry.isActive && entry.number == nil && entry.take() == nil)

        _ = entry.type(0, now: start, channelCount: 25)
        check("a leading zero waits for the real number", entry.digits == "0")
        check("and the next digit reads past it", entry.type(5, now: start, channelCount: 25) == .ready(5))
        entry.clear()
        var long = LiveChannelNumberEntry()
        var steps: [LiveChannelNumberEntry.Step] = []
        for digit in [1, 0, 0, 0] { steps.append(long.type(digit, now: start, channelCount: 99_999)) }
        check("four digits are always ready", steps.last == .ready(1000) && long.digits == "1000")
        check("a fifth digit typed before the number is taken starts over rather than growing past four",
              long.type(1, now: start, channelCount: 99_999) == .waiting && long.digits == "1" && long.number == 1)
    }

    static func reminders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func reminder(_ key: String, start minutes: Double, length: Double = 60, title: String = "Show") -> LiveReminder {
            LiveReminder(channelKey: key, channelName: "One", title: title,
                         start: now.addingTimeInterval(minutes * 60), end: now.addingTimeInterval((minutes + length) * 60))
        }
        let soon = reminder("tv|1", start: 30, title: "Soon")
        let later = reminder("tv|2", start: 90, title: "Later")
        var list = LiveReminderPolicy.toggled(later, in: [], now: now)
        list = LiveReminderPolicy.toggled(soon, in: list, now: now)
        check("reminders sort by start time", list.map(\.title) == ["Soon", "Later"])
        check("toggling the same programme again cancels it",
              LiveReminderPolicy.toggled(reminder("tv|1", start: 30, title: "Renamed"), in: list, now: now).map(\.title) == ["Later"])
        check("a reminder is one channel at one start time",
              soon.id == "tv|1@1800001800" && soon.id != reminder("tv|1", start: 31).id)

        let programme = LiveGuideProgramme(id: "p", title: "P", start: now.addingTimeInterval(60), end: now.addingTimeInterval(3600), overview: nil)
        check("only programmes that have not started can be reminded",
              LiveReminderPolicy.canRemind(programme, now: now) && !LiveReminderPolicy.canRemind(programme, now: now.addingTimeInterval(60)))

        let lead = LiveReminderPolicy.leadTime
        check("a reminder is not due before its lead time", LiveReminderPolicy.due(list, now: now.addingTimeInterval(30 * 60 - lead - 1)).isEmpty)
        check("it is due from the lead time until the programme ends",
              LiveReminderPolicy.due(list, now: now.addingTimeInterval(30 * 60 - lead)).map(\.title) == ["Soon"]
                  && LiveReminderPolicy.due(list, now: now.addingTimeInterval(87 * 60)).map(\.title) == ["Soon"]
                  && LiveReminderPolicy.due(list, now: now.addingTimeInterval(90 * 60)).map(\.title) == ["Later"])
        check("two due at once show soonest first",
              LiveReminderPolicy.due(list, now: now.addingTimeInterval(90 * 60 - lead)).map(\.title) == ["Soon", "Later"])
        check("the next wake is the soonest lead time still ahead",
              LiveReminderPolicy.nextWake(list, now: now) == now.addingTimeInterval(30 * 60 - lead)
                  && LiveReminderPolicy.nextWake(list, now: now.addingTimeInterval(30 * 60)) == now.addingTimeInterval(90 * 60 - lead))
        check("finished programmes are dropped", LiveReminderPolicy.pruned(list, now: now.addingTimeInterval(91 * 60)).map(\.title) == ["Later"])

        var many: [LiveReminder] = []
        for index in 0..<(LiveReminderPolicy.limit + 5) {
            many = LiveReminderPolicy.toggled(reminder("tv|\(index)", start: Double(10 + index)), in: many, now: now)
        }
        check("reminders stay bounded, keeping the soonest",
              many.count == LiveReminderPolicy.limit && many.first?.channelKey == "tv|0")

        let encoded = LiveReminderPolicy.encode([soon])
        let json = encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("reminders store start and end as whole seconds", json.contains("\"start\":1800001800") && json.contains("\"end\":1800005400"))
        check("stored reminders read back", LiveReminderPolicy.decode(encoded) == [soon])
        check("unreadable reminder data reads as none", LiveReminderPolicy.decode(Data("nope".utf8)).isEmpty && LiveReminderPolicy.decode(nil).isEmpty)
    }

    static func playback() {
        let storage = MemoryStorage()
        let prefs = LiveTVPreferences(storage: storage, profileID: "A")
        let a = channel("a", "News")
        let b = channel("b", "Sport")
        func confirm(_ visit: LiveTVPreferences.Visit, _ channel: LiveGuideChannel) {
            prefs.confirmPlayback(visit, type: channel.type, libraryID: channel.id, videoID: channel.id)
        }
        let cancelled = prefs.beginPlayback(a)
        check("choosing a source does not record a visit", prefs.recents.isEmpty && storage.values.isEmpty)
        let current = prefs.beginPlayback(b)
        confirm(cancelled, a)
        confirm(current, a)
        prefs.confirmPlayback(current, type: b.type, libraryID: b.id, videoID: "recording")
        prefs.confirmPlayback(current, type: "movie", libraryID: b.id, videoID: b.id)
        check("superseded, mismatched and on-demand callbacks are inert", prefs.recents.isEmpty)
        confirm(current, b)
        check("a confirmed station is restored from its opaque key",
              LiveTVPreferences(storage: storage, profileID: "A").recents == [b.stationKey])
        prefs.recordOpened("tv|a")
        confirm(prefs.beginPlayback(a), a)
        confirm(current, b)
        check("a legacy alias migrates and late frames leave previous stable",
              prefs.recents == [a.stationKey, b.stationKey] && prefs.previousKey == b.stationKey)
        confirm(prefs.beginPlayback(b), b)
        confirm(prefs.beginPlayback(b), b)
        let other = channel("a", "Cup", type: "sport")
        confirm(prefs.beginPlayback(other), other)
        check("repeat playback deduplicates and events stay out", prefs.recents == [b.stationKey, a.stationKey])
        let old = prefs.beginPlayback(a)
        prefs.bind(profileID: "B")
        confirm(old, a)
        check("a frame from another viewer cannot write", prefs.recents.isEmpty)
        prefs.bind(profileID: "A")
        confirm(old, a)
        let erased = prefs.beginPlayback(a)
        prefs.reload()
        confirm(erased, a)
        check("profile round trips and reload retire pending visits", prefs.previousKey == a.stationKey)
    }

    static func store() {
        let storage = MemoryStorage()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let prefs = LiveTVPreferences(storage: storage, profileID: "A", now: now)
        let original = prefs.binding
        prefs.bind(profileID: "B")
        prefs.bind(profileID: "A")
        check("a previous profile menu cannot regain authority", prefs.binding != original)
        let owner = prefs.binding
        prefs.reload(now: now)
        check("an account memory purge also retires menus", prefs.binding != owner)
        prefs.toggleFavourite("tv|1")
        prefs.recordOpened("tv|1")
        prefs.recordOpened("tv|2")
        check("the store answers favourites and the previous channel", prefs.isFavourite("tv|1") && prefs.previousKey == "tv|1")
        check("each list is saved under its own key for the profile",
              storage.values.keys.sorted() == ["vortx.live.favorites.A", "vortx.live.recents.A"])
        check("lists are saved as JSON string arrays",
              storage.values["vortx.live.recents.A"].flatMap { String(data: $0, encoding: .utf8) } == "[\"tv|2\",\"tv|1\"]")

        prefs.bind(profileID: "B", now: now)
        check("another profile starts empty", prefs.favourites.isEmpty && prefs.recents.isEmpty && prefs.previousKey == nil)
        prefs.recordOpened("tv|9")
        prefs.bind(profileID: "A", now: now)
        check("switching back restores the first profile's channels", prefs.recents == ["tv|2", "tv|1"] && prefs.isFavourite("tv|1"))

        let reminder = LiveReminder(channelKey: "tv|1", channelName: "One", title: "News",
                                    start: now.addingTimeInterval(600), end: now.addingTimeInterval(4200))
        prefs.toggleReminder(reminder, now: now)
        check("a reminder is kept for the profile", prefs.hasReminder(channelKey: "tv|1", start: reminder.start)
                  && storage.values["vortx.live.reminders.A"] != nil)
        check("it is due near its start", prefs.dueReminders(now: now.addingTimeInterval(600 - LiveReminderPolicy.leadTime)) == [reminder])
        prefs.dismissReminder(reminder)
        check("dismissing a reminder removes it", prefs.reminders.isEmpty && !prefs.hasReminder(channelKey: "tv|1", start: reminder.start))
        check("dismissing the last reminder removes its saved key", storage.values["vortx.live.reminders.A"] == nil)
        prefs.toggleFavourite("tv|1")
        check("taking out the last favourite removes its saved key",
              prefs.favourites.isEmpty && storage.values["vortx.live.favorites.A"] == nil)

        // Watch on a reminder banner: the channel is found first, and only a channel that opens uses the reminder up.
        prefs.toggleReminder(reminder, now: now)
        let unlisted: String? = prefs.watchReminder(reminder) { _ in nil }
        check("Watch on a channel that is not listed right now opens nothing and keeps the reminder",
              unlisted == nil && prefs.hasReminder(channelKey: "tv|1", start: reminder.start))
        let opened = prefs.watchReminder(reminder) { key in key == "tv|1" ? "One" : nil }
        check("Watch on a listed channel opens it and the reminder is done",
              opened == "One" && !prefs.hasReminder(channelKey: "tv|1", start: reminder.start)
                  && storage.values["vortx.live.reminders.A"] == nil)

        storage.values["vortx.live.reminders.A"] = LiveReminderPolicy.encode([reminder])
        let reopened = LiveTVPreferences(storage: storage, profileID: "A", now: now.addingTimeInterval(5000))
        check("a reminder for a finished programme is dropped on load", reopened.reminders.isEmpty)
        storage.values["vortx.live.favorites.A"] = Data("{broken".utf8)
        check("unreadable saved lists read as empty", LiveTVPreferences(storage: storage, profileID: "A", now: now).favourites.isEmpty)
    }
}
