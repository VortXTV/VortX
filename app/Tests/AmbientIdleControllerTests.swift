// Ambient screen rules: the Apple twin replayed against scripts/fixtures/ambient-idle-v1.json (the Android
// AmbientIdleControllerTest replays the same file). Run: scripts/test-ambient-idle.sh

import Foundation

@MainActor private var failures = 0
@MainActor private var passes = 0
@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { passes += 1 } else { failures += 1; print("FAIL  \(name)") }
}

typealias JSON = [String: Any]

private func object(_ value: Any?) -> JSON { value as? JSON ?? [:] }
private func list(_ value: Any?) -> [Any] { value as? [Any] ?? [] }
private func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
private func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }
private func string(_ value: Any?) -> String? { value as? String }
private func bool(_ value: Any?) -> Bool? { (value as? NSNumber)?.boolValue }

@main
@MainActor
enum AmbientIdleControllerTests {
    static func main() {
        let path = CommandLine.arguments.dropFirst().first ?? "scripts/fixtures/ambient-idle-v1.json"
        guard let data = FileManager.default.contents(atPath: path),
              let fixture = (try? JSONSerialization.jsonObject(with: data)) as? JSON else {
            print("FAIL  the fixture \(path) could not be read")
            exit(1)
        }
        checkSettings(fixture)
        checkStoredReads(object(object(fixture["settings"])["delayMinutes"]))
        checkDelayReads(list(fixture["delayReads"]))
        checkPhases(list(fixture["phases"]))
        checkDimming(list(fixture["dimming"]))
        checkSlides(list(fixture["slides"]))
        checkDrift(object(fixture["drift"]))
        checkPresses(list(fixture["presses"]))
        checkFeeds(list(fixture["feeds"]))
        checkRecommendations()
        checkBrowseCountdown()
        print("ambient screen rules: \(passes) checks passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    static func checkBrowseCountdown() {
        var button = BrowseAmbientPress()
        check("the initial waking action is consumed", button.change(held: true, showing: true))
        check("repeats or drags cannot activate Home", button.change(held: true, showing: false))
        check("release belongs to the same wake", button.change(held: false, showing: false))
        check("the next fresh press passes", !button.change(held: true, showing: false))
        check("ordinary repeat and release pass", !button.change(held: true, showing: false)
              && !button.change(held: false, showing: false))
        check("a new wake can be cancelled", button.change(held: true, showing: true))
        button = BrowseAmbientPress()
        check("cancellation cannot eat a fresh press", !button.change(held: true, showing: false))
        var clock = BrowseAmbientCountdown()
        let anchor = Date(timeIntervalSinceReferenceDate: 50_000)
        func tick(_ second: Int, ready: Bool = true, delay: Int = 2) -> Date? {
            clock.update(now: anchor.addingTimeInterval(Double(second)), ready: ready, delayMinutes: delay)
        }
        for second in 0..<120 { _ = tick(second) }
        check("no early Home takeover", tick(119) == nil)
        check("Home displays at the configured delay", tick(120) == anchor.addingTimeInterval(120))
        check("the displayed clock keeps one origin", tick(121) == tick(122))
        clock.reset()
        check("input wakes without starting playback", tick(123) == nil)
        for second in 124...242 { _ = tick(second) }
        check("input earns a full fresh delay", tick(243) != nil)
        check("covered, editing or held input closes immediately", tick(244, ready: false) == nil)
        for second in 245...500 { _ = tick(second, ready: false) }
        check("no idle accrues behind a blocker", tick(501) == nil)
        for second in 502...620 { _ = tick(second) }
        check("eligible Home re-arms", tick(621) != nil)
        check("a suspended window cannot catch up into Ambient", tick(800) == nil)
        for second in 801...920 { _ = tick(second) }
        check("a backwards clock restarts the wait", tick(300) == nil)
        for second in 301...420 { _ = tick(second) }
        check("changing delay restarts the wait", tick(421, delay: 5) == nil)
        for second in 422...720 { _ = tick(second, delay: 5) }
        check("five minutes after changing the delay", tick(721, delay: 5) != nil)
        for second in 722..<4320 { _ = tick(second, delay: 5) }
        check("still visible just before handback", tick(4320, delay: 5) != nil)
        check("handback after one hour", tick(4321, delay: 5) == nil && tick(4322, delay: 5) == nil)
    }

    static func checkSettings(_ fixture: JSON) {
        let settings = object(fixture["settings"])
        let enabled = object(settings["enabled"])
        let delay = object(settings["delayMinutes"])
        let generic = object(settings["genericArt"])
        check("the on switch key is shared", AmbientIdle.enabledKey == string(enabled["key"]))
        check("ambient is off until the viewer turns it on", AmbientIdle.enabledDefault == bool(enabled["default"]))
        check("the delay key is shared", AmbientIdle.delayKey == string(delay["key"]))
        check("the delay default is shared", AmbientIdle.delayDefaultMinutes == int(delay["default"]))
        check("the delay choices are shared", AmbientIdle.delayChoices == list(delay["choices"]).compactMap(int))
        check("the generic art key is shared", AmbientIdle.genericArtKey == string(generic["key"]))
        check("personal art is the default", AmbientIdle.genericArtDefault == bool(generic["default"]))
        let remote = object(fixture["remote"])
        check("the remote switch is the shared feature", AmbientIdle.remoteFeature == string(remote["feature"]))
        check("the remote switch allows ambient by default", AmbientIdle.remoteDefault == bool(remote["default"]))
        check("the maximum time is shared", AmbientIdle.maximumMinutes == int(fixture["maximumMinutes"]))
        check("each slide stays the shared time", AmbientIdle.slideSeconds == int(fixture["slideSeconds"]))
    }

    static func checkStoredReads(_ delay: JSON) {
        let defaults = UserDefaults(suiteName: "ambient-idle-\(UUID().uuidString)")!
        check("a device that never chose is off", AmbientIdle.isEnabled(defaults) == false)
        check("a device that never chose uses personal art", AmbientIdle.usesGenericArt(defaults) == false)
        check("a device that never chose waits the default", AmbientIdle.delayMinutes(defaults) == int(delay["default"]))
        defaults.set(true, forKey: AmbientIdle.enabledKey)
        defaults.set(true, forKey: AmbientIdle.genericArtKey)
        defaults.set(15, forKey: AmbientIdle.delayKey)
        check("a stored on switch is read back", AmbientIdle.isEnabled(defaults))
        check("a stored generic art choice is read back", AmbientIdle.usesGenericArt(defaults))
        check("a stored delay is read back", AmbientIdle.delayMinutes(defaults) == 15)
        defaults.set("yes", forKey: AmbientIdle.enabledKey)
        check("a stored value that is not a switch reads as off", AmbientIdle.isEnabled(defaults) == false)
        defaults.set("soon", forKey: AmbientIdle.delayKey)
        check("a stored delay that is not a number reads as the default",
              AmbientIdle.delayMinutes(defaults) == int(delay["default"]))
    }

    static func checkDelayReads(_ cases: [Any]) {
        for case let entry as JSON in cases {
            let stored = int(entry["stored"])
            check("a stored delay of \(stored.map(String.init) ?? "nothing") reads as \(int(entry["minutes"]) ?? -1)",
                  AmbientIdle.delayMinutes(stored: stored) == int(entry["minutes"]))
        }
    }

    static func checkPhases(_ cases: [Any]) {
        for case let entry as JSON in cases {
            let name = string(entry["name"]) ?? "phase"
            let phase = AmbientIdle.phase(enabled: bool(entry["enabled"]) ?? false,
                                          remoteAllowed: bool(entry["remote"]) ?? false,
                                          blocked: bool(entry["blocked"]) ?? true,
                                          idleSeconds: double(entry["idleSeconds"]),
                                          delayMinutes: int(entry["delayMinutes"]) ?? 0)
            check(name, phase.rawValue == string(entry["phase"]))
            check("\(name): holds the system idle", phase.holdsSystemIdle == bool(entry["holdsSystemIdle"]))
        }
    }

    static func checkDimming(_ cases: [Any]) {
        for case let entry as JSON in cases {
            let seconds = double(entry["shownSeconds"])
            check("dimming after \(seconds) seconds",
                  abs(AmbientIdle.dimLevel(shownSeconds: seconds) - double(entry["level"])) < 0.0001)
        }
    }

    static func checkSlides(_ cases: [Any]) {
        for case let entry as JSON in cases {
            let seconds = double(entry["shownSeconds"])
            let count = int(entry["count"]) ?? -1
            check("slide after \(seconds) seconds of \(count)",
                  AmbientIdle.slideIndex(shownSeconds: seconds, count: count) == int(entry["index"]))
        }
    }

    static func checkDrift(_ drift: JSON) {
        let tolerance = double(drift["tolerance"])
        for case let entry as JSON in list(drift["cases"]) {
            let seconds = double(entry["shownSeconds"])
            let reduce = bool(entry["reduceMotion"]) ?? false
            let offset = AmbientIdle.drift(shownSeconds: seconds, reduceMotion: reduce)
            check("drift after \(seconds) seconds\(reduce ? " with Reduce Motion" : "")",
                  abs(offset.x - double(entry["x"])) < tolerance && abs(offset.y - double(entry["y"])) < tolerance)
        }
    }

    static func checkPresses(_ cases: [Any]) {
        for case let entry as JSON in cases {
            guard let phase = string(entry["phase"]).flatMap(AmbientIdle.Phase.init(rawValue:)),
                  let press = string(entry["press"]).flatMap(AmbientIdle.Press.init(rawValue:)) else {
                check("the press case \(entry) names a known phase and press", false)
                continue
            }
            let outcome = AmbientIdle.pressOutcome(phase: phase, press: press,
                                                   resumable: bool(entry["resumable"]) ?? false)
            check("\(press.rawValue) while \(phase.rawValue)", outcome.rawValue == string(entry["outcome"]))
        }
    }

    static func candidates(_ value: Any?) -> [AmbientFeed.Candidate] {
        list(value).compactMap { item in
            guard let entry = item as? JSON, let id = string(entry["id"]), let type = string(entry["type"]) else { return nil }
            return AmbientFeed.Candidate(id: id, type: type, title: string(entry["title"]) ?? "",
                                         poster: nil, videoID: string(entry["videoID"]),
                                         resumeSeconds: entry["resumeSeconds"].map(double))
        }
    }

    static func checkRecommendations() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func pick(_ id: String, year: String = "2025", poster: String = "https://art.example/poster.jpg",
                  background: String? = nil) -> TopShelfPlan.RecommendationCandidate {
            .init(id: id, type: "movie", title: id, poster: poster, background: background,
                  summary: nil, genre: nil, releaseInfo: year)
        }
        let items = [pick("tt1000001", background: "http://art.example/insecure.jpg"), pick("tt1000002"),
                     pick("tt1000003", year: "2030"), pick("tt1000004", poster: "http://art.example/http.jpg"),
                     pick("tt1000005", background: "https://art.example/wide.jpg")]
        func picks(hidden: Bool = false, owner: String = "active", age: TimeInterval = 0) -> [AmbientFeed.Candidate] {
            let copy = TopShelfPlan.RetainedRecommendations(profileID: owner, savedAt: now.addingTimeInterval(-age),
                                                             forYou: items, catalogs: [])
            return AmbientFeed.recommendations(retained: copy, profileID: "active", hidden: hidden,
                                               watchedIDs: ["tt1000002"], now: now)
        }
        let selected = picks()
        check("only unwatched, released picks with secure art survive", selected.map(\.id) == ["tt1000001", "tt1000005"])
        check("a non-secure background falls back to the secure poster", selected.first?.poster == "https://art.example/poster.jpg")
        check("a secure background survives", selected.last?.poster == "https://art.example/wide.jpg")
        check("a hidden Home rail has no ambient picks", picks(hidden: true).isEmpty)
        check("another profile's picks stay private", picks(owner: "other").isEmpty)
        check("an old recommendation copy expires after a refresh interval", picks(age: 86_401).isEmpty)
        check("a future recommendation copy is ignored", picks(age: -1).isEmpty)
    }

    static func checkFeeds(_ cases: [Any]) {
        for case let entry as JSON in cases {
            let name = string(entry["name"]) ?? "feed"
            let slides = AmbientFeed.build(continueWatching: candidates(entry["continueWatching"]),
                                           airingToday: candidates(entry["airingToday"]),
                                           watchlist: candidates(entry["watchlist"]),
                                           forYou: candidates(entry["forYou"]),
                                           isKids: bool(entry["isKids"]) ?? true,
                                           genericArt: bool(entry["genericArt"]) ?? true)
            let expected = list(entry["slides"]).compactMap { $0 as? JSON }
            check("\(name): \(expected.count) slides", slides.count == expected.count)
            for (slide, want) in zip(slides, expected) {
                let same = slide.kind.rawValue == string(want["kind"]) && slide.type == string(want["type"])
                    && slide.id == string(want["id"]) && slide.resumable == bool(want["resumable"])
                    && slide.videoID == string(want["videoID"])
                    && slide.resumeSeconds == want["resumeSeconds"].map(double)
                check("\(name): \(slide.kind.rawValue) \(slide.type) \(slide.id)", same)
            }
        }
    }
}
