import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@MainActor
private final class Storage: LiveTVStorage {
    var values = [String: Data]()
    var beforeRead: (() -> Void)?
    func data(forKey key: String) -> Data? {
        beforeRead?()
        return values[key]
    }
    func setData(_ data: Data?, forKey key: String) { values[key] = data }
}

@main @MainActor
enum LiveStationHUDTests {
    private static var count = 0
    private static func check(_ label: String, _ condition: @autoclosure () -> Bool) {
        guard condition() else { print("FAIL  \(label)"); exit(1) }
        print("PASS  \(label)")
        count += 1
    }

    static func main() {
        let storage = Storage()
        let viewer = UUID()
        let stamp = Data(repeating: 3, count: 32).base64EncodedString()
        let other = Data(repeating: 4, count: 32).base64EncodedString()
        let prefs = LiveTVPreferences(storage: storage, profileID: viewer.uuidString)
        let station = LiveGuideChannel(id: "opaque-station", type: "tv", name: "Local News", logo: nil,
                                       addonBase: "https://a.example/hidden-token/manifest.json")
        let second = LiveGuideChannel(id: station.id, type: station.type, name: "Evening",
                                      logo: nil, addonBase: "https://b.example/manifest.json")
        let reused = station.presenting(name: "New Station", logo: nil)
        let pending = prefs.beginPlayback(station)
        check("pending stations have no active player session", !prefs.ownsPlayback(pending))
        prefs.confirmPlayback(pending, type: station.type, libraryID: station.id, videoID: station.id)
        check("a first frame claims the player session", prefs.ownsPlayback(pending))
        _ = prefs.beginPlayback(second)
        check("a new request immediately retires the earlier player", !prefs.ownsPlayback(pending))
        check("locator-shaped guide labels stay out of visible and spoken controls",
              LiveStationAiring.label("https://a.example/private") == nil &&
              LiveStationAiring.label("Sports token=example") == nil &&
              LiveStationAiring.label("Local News") == "Local News")
        var neutral = LiveStationSettings()
        neutral.update(.delay(0))
        check("a station with a deliberate zero overrides a speaker delay", neutral.delay == 0)
        neutral.update(.forget)
        check("forgetting a station releases its own delay", neutral.delay == nil)
        let original = LiveStationSettings(language: "es-mx", delay: -3, size: "fill")
        let binding = prefs.binding
        func read(_ channel: LiveGuideChannel) -> LiveStationSettings? {
            prefs.stationBook(stamp: stamp, binding: binding, current: { true })?.settings(for: channel)
        }
        func play(_ channel: LiveGuideChannel) {
            prefs.confirmPlayback(prefs.beginPlayback(channel), type: channel.type, libraryID: channel.id, videoID: channel.id)
            _ = prefs.noteStation(channel, stamp: stamp, binding: binding, current: { true })
        }
        check("no memory before first output", read(station) == nil)
        check("an unconfirmed listing cannot save a choice",
              !prefs.saveStation(original, channel: station, stamp: stamp, binding: binding, current: { true }))
        play(station)
        check("confirmed exact station persists explicit language, signed delay and fit",
              prefs.saveStation(original, channel: station, stamp: stamp, binding: binding, current: { true }) &&
              read(station) == original)
        check("recycled identity and neighbour provider cannot inherit a selection", read(reused) == nil && read(second) == nil)
        check("account replacement and malformed owner are isolated",
              prefs.stationBook(stamp: other, binding: binding, current: { true })?.settings(for: station) == nil &&
              prefs.stationBook(stamp: "private", binding: binding, current: { true }) == nil)
        check("no raw names, provider URLs, station IDs, track labels or playlist data in storage",
              storage.values.allSatisfy { key, bytes in
                  let text = key + String(decoding: bytes, as: UTF8.self)
                  return ["opaque-station", "Local News", "https:", "hidden-token", "manifest.json"].allSatisfy { !text.contains($0) }
              })
        let book = prefs.stationBook(stamp: stamp, binding: binding, current: { true })!
        let visible = [station.key: station, second.key: second]
        check("recent list requires confirmed, exact, distinct, still visible station",
              book.recent([second.key, station.key, "tv|opaque-station", station.key], excluding: second, visible: visible) == [station] &&
              book.recent([station.key], excluding: second, visible: [station.key: reused]).isEmpty &&
              book.recent([station.key], excluding: station, visible: visible).isEmpty &&
              book.recent([station.key], excluding: second, visible: [:]).isEmpty)
        check("active history rails reject stale viewers, replaced listings and unproved legacy keys",
              book.history([station.key, second.key, "tv|opaque-station"], visible: visible, current: true) == [station] &&
              book.history([station.key], visible: visible, current: false).isEmpty &&
              book.history([station.key], visible: [station.key: reused], current: true).isEmpty)
        check("untrusted size, delay, or language cannot enter memory",
              [LiveStationSettings(size: "custom"), .init(delay: Int.max), .init(language: "https://a.example"),
               .init(language: "und"), .init(language: "english")].allSatisfy {
                  !prefs.saveStation($0, channel: station, stamp: stamp, binding: binding, current: { true })
              } && read(station) == original)
        play(second)
        check("confirmed channel hop preserves both providers separately", read(station) == original && read(second) == .init())
        check("clearing without switching off leaves history enabled but empty",
              prefs.clearStationHistory(stamp: stamp, binding: binding, current: { true }) &&
              prefs.remembersStations && prefs.recents.isEmpty && read(station) == nil)
        play(station)
        check("only a new tune can repopulate cleared history", prefs.recents == [station.key] &&
              prefs.saveStation(original, channel: station, stamp: stamp, binding: binding, current: { true }))
        play(reused)
        check("replacement permanently retires earlier choices for that station key", read(station) == nil && read(reused) == .init())
        check("stale actions cannot remove remembered channels",
              !prefs.setStationHistory(false, stamp: stamp, binding: binding, current: { false }) && !prefs.recents.isEmpty)
        check("turning off history clears preferences and confirmed recents",
              prefs.setStationHistory(false, stamp: stamp, binding: binding, current: { true }) &&
              !prefs.remembersStations && prefs.recents.isEmpty && read(reused) == nil)
        play(station)
        check("first frames do not repopulate disabled history", prefs.recents.isEmpty && read(station) == nil)
        let again = LiveTVPreferences(storage: storage, profileID: viewer.uuidString)
        check("privacy choice survives restart", !again.remembersStations)
        check("re-enabling starts empty", prefs.setStationHistory(true, stamp: stamp, binding: binding, current: { true }) &&
              prefs.remembersStations && read(station) == nil && prefs.recents.isEmpty)
        play(station)
        var current = true
        storage.beforeRead = { current = false }
        check("owner revoked mid-read cannot publish a preference",
              prefs.stationBook(stamp: stamp, binding: binding, current: { current }) == nil)
        storage.beforeRead = nil
        prefs.bind(profileID: UUID().uuidString)
        prefs.bind(profileID: viewer.uuidString)
        check("return to the same profile does not revive an open action", read(station) == nil)

        let start = Date(timeIntervalSince1970: 1_850_000_000)
        let first = LiveGuideProgramme(id: "first", title: "Bulletin", start: start,
                                        end: start.addingTimeInterval(600), overview: nil)
        let next = LiveGuideProgramme(id: "second", title: "Weather", start: first.end,
                                       end: first.end.addingTimeInterval(600), overview: nil)
        let schedule = LiveProgrammeSchedule(base: station.addonBase, rows: [first, next])
        let onAir = LiveStationAiring(station, schedule: schedule, now: start)
        check("only matching provider, unique boundaries and currently aired shows",
              onAir.current == first && onAir.next == next &&
              LiveStationAiring(second, schedule: schedule, now: start).current == nil &&
              LiveStationAiring(station, schedule: .init(base: station.addonBase, rows: [first, first, next]), now: start).current == nil &&
              LiveStationAiring(station, schedule: nil, now: start).current == nil)
        check("a retained programme action expires at the next start",
              onAir != LiveStationAiring(station, schedule: schedule, now: first.end))
        var otherNow = first, otherNext = next
        otherNow.attribution = .station(second.key)
        otherNext.attribution = .station(second.key)
        check("a different station attribution cannot supply this station's current or following show",
              LiveStationAiring(station, schedule: .init(base: station.addonBase, rows: [otherNow, otherNext]), now: start).current == nil)
        otherNow.attribution = .local
        otherNow.occurrence = .init(stationKey: second.key, event: "first")
        check("a mismatched occurrence is not rescued by provider identity",
              LiveStationAiring(station, schedule: .init(base: station.addonBase, rows: [otherNow, next]), now: start).current == nil)
        var estimated = first
        estimated.estimatedEnd = true
        check("an estimated end or a provider opt-out cannot imply now",
              LiveStationAiring(station, schedule: .init(base: station.addonBase, rows: [estimated, next]), now: start).current == nil)
        check("no stale or cross-provider switch before teardown",
              !LiveStationAiring.switchChannel(current: { false }, leave: { fatalError() }, select: { fatalError() }))
        var owns = true, leaves = 0, selections = 0
        let changed = LiveStationAiring.switchChannel(current: { owns }, leave: { leaves += 1; owns = false }, select: { selections += 1 })
        check("loss of access during teardown cannot continue to the source chooser", !changed && leaves == 1 && selections == 0)
        let selected = LiveStationAiring.switchChannel(current: { true }, leave: { leaves += 1 }, select: { selections += 1 })
        check("a valid switch leaves exactly once and opens the normal chooser exactly once", selected && leaves == 2 && selections == 1)

        let unavailable = MPVTrack(id: 1, type: "audio", title: "", lang: "es-MX", selected: false, unavailableReason: "unavailable")
        let regional = MPVTrack(id: 9, type: "audio", title: "", lang: "spa_MX", selected: false)
        let nearby = MPVTrack(id: 3, type: "audio", title: "", lang: "es-ES", selected: true)
        check("language persistence uses only safe canonical language tags",
              LiveStationSettings.audioLanguage("spa_MX") == "es-mx" &&
              LiveStationSettings.audioLanguage("eng") == "en" &&
              LiveStationSettings.audioLanguage("und") == nil && LiveStationSettings.audioLanguage("english") == nil &&
              LiveStationSettings.audioLanguage("en-private-credential") == nil)
        var restore = LiveStationRestore()
        check("late audio can arrive independently of subtitles and excludes unselectable tracks",
              restore.audio(original, tracks: [unavailable], manual: false) == nil &&
              restore.audio(original, tracks: [unavailable, nearby, regional], manual: false) == 9)
        check("a track-list echo cannot reissue a command", restore.audio(original, tracks: [regional], manual: false) == nil)
        var superseded = LiveStationRestore()
        let selectedTrack = MPVTrack(id: 5, type: "audio", title: "", lang: "spa_MX", selected: true)
        check("an in-flight automatic command is corrected after its selection echo",
              superseded.audio(original, tracks: [selectedTrack], manual: false, pending: "fr") == nil &&
              superseded.audio(original, tracks: [regional], manual: false, pending: "fr") == 9)
        var uncertain = LiveStationRestore()
        let noTrack = MPVTrack(id: -1, type: "audio", title: "", lang: "es-MX", selected: false)
        check("negative and duplicate engine track IDs cannot spend the saved selection",
              uncertain.audio(original, tracks: [noTrack], manual: false) == nil &&
              uncertain.audio(original, tracks: [regional, regional], manual: false) == nil &&
              uncertain.audio(original, tracks: [regional], manual: false) == 9)
        var manual = LiveStationRestore()
        check("manual selection stays ahead of every delayed recovery callback",
              manual.audio(original, tracks: [regional], manual: true) == nil &&
              manual.audio(original, tracks: [regional], manual: false) == nil)
        print("Live station HUD passed \(count) checks")
    }
}
