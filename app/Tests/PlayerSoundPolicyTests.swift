import Foundation

// Standalone executable. Use a Gregorian calendar with explicit zones and synthetic audio receipts.
@main
private enum PlayerSoundPolicyTests {
    private static func check(_ condition: @autoclosure () throws -> Bool, _ label: String) {
        guard (try? condition()) == true else { print("FAIL  \(label)"); exit(1) }
        print("PASS  \(label)")
    }

    static func main() throws {
        typealias Rules = PlayerSoundPreferences
        var rules = Rules()
        check(!rules.enabled && rules.start == 1320 && rules.end == 420 && rules.ceiling == 100, "opt-in and unity defaults")
        check(!rules.includes(minute: 0), "fresh profiles do not process audio")
        rules.enabled = true
        check(!rules.includes(minute: 1319) && rules.includes(minute: 1320), "inclusive start")
        check(rules.includes(minute: 1439) && rules.includes(minute: 0), "overnight span")
        check(rules.includes(minute: 419) && !rules.includes(minute: 420), "exclusive end")
        check(!rules.includes(minute: -1) && !rules.includes(minute: 1440), "out of range minute rejected")
        rules.start = 540
        rules.end = 555
        check(!rules.includes(minute: 539) && rules.includes(minute: 540) && !rules.includes(minute: 555), "daytime span")
        rules.end = 540
        check((0..<1440).allSatisfy { !rules.includes(minute: $0) }, "equal times never run all day")
        rules.start = 60
        rules.end = 120
        var london = Calendar(identifier: .gregorian)
        london.timeZone = TimeZone(identifier: "Europe/London")!
        let formatter = ISO8601DateFormatter()
        let before = formatter.date(from: "2026-10-25T00:45:00Z")!
        let after = formatter.date(from: "2026-10-25T01:45:00Z")!
        check(rules.includes(date: before, calendar: london) && rules.includes(date: after, calendar: london),
              "both instances of a repeated local hour follow the same schedule")
        london.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        check(!rules.includes(date: after, calendar: london), "resume after a time-zone change uses the current clock")
        rules.ceiling = 35
        check(rules.volume(100) == 35 && rules.volume(23.6) == 23.6 && rules.volume(-5) == 0, "ceiling preserves quiet levels")
        check(rules.volume(.nan) == 0 && rules.volume(.infinity) == 0, "invalid volume is silent")
        check(rules.volume(120) == 35, "ordinary slider and unmute cannot boost")
        check(rules.codecs == "ac3,dts,eac3,truehd,dts-hd", "unchanged compatible passthrough order")
        rules.decode = [.dts, .eac3]
        check(rules.codecs == "ac3,truehd", "DTS and its HD core are excluded together")
        rules.decode = Set(PlayerSoundCodec.allCases)
        check(rules.codecs.isEmpty, "decode every codec leaves an empty bitstream request")
        check(Rules.read(try JSONEncoder().encode(rules)) == rules, "local choices round-trip")
        rules.ceiling = 999
        check(Rules.read(try JSONEncoder().encode(rules)) == Rules(), "reject corrupt gain")
        rules.ceiling = 50
        rules.start = 1440
        check(Rules.read(try JSONEncoder().encode(rules)) == Rules() && Rules.read(Data([1])) == Rules(),
              "reject invalid schedules and unreadable data")

        typealias Route = PlayerSoundRoute
        func route(_ format: String?, _ ao: String? = "sound", channels: Int = 2, rate: Int = 48000) -> Route {
            Route(driver: ao, format: format, channels: channels, sampleRate: rate)
        }
        check(route("floatp") == .decoded && route("s16") == .decoded, "sampled PCM means decoded output")
        check(route("spdif-eac3") == .bitstream && route("spdif-dts-hd") == .bitstream, "only recognized bitstream formats")
        check(route("spdif-unknown") == .unknown && route("float", "null") == .unknown && route("float", nil) == .unknown,
              "no guessed receiver or decoded output")
        check(route("float", channels: 0) == .unknown && route("float", rate: 0) == .unknown,
              "no claims without an opened audio path")

        var written: [String] = []
        var node: String? = "ac3"
        func request(_ desired: String, fail: Bool = false, mismatch: Bool = false) -> Bool {
            PlayerSoundRequest.change(to: desired, read: { node }, write: { value in
                written.append(value)
                if fail { return false }
                node = mismatch && value == desired ? "unexpected" : value
                return true
            })
        }
        check(request("ac3") && written.isEmpty, "no repeated output reconfiguration")
        check(!request("dts", fail: true) && node == "ac3", "native rejection does not change a choice")
        check(!request("dts", mismatch: true) && node == "ac3", "a mismatched readback restores the actual prior request")
        check(request("") && node == "", "an unsupported route can disarm bitstream")
        node = nil
        let count = written.count
        check(!request("eac3") && written.count == count, "unknown request state fails closed")
        check(PlayerSoundRequest.custom(["audio-spdif-append"]) && PlayerSoundRequest.custom(["audio-exclusive"]) &&
              !PlayerSoundRequest.custom(["vf", "video-sync"]), "custom or exclusive routing takes priority")

        var state = PlayerNightSchedule()
        var selected: PlayerSessionAudioPreset? = .normal
        var commands: [PlayerSessionAudioPreset] = []
        func tick(_ title: String, active: Bool = true, ready: Bool = true, accept: Bool = true) {
            state.reconcile(session: title, active: active, available: ready, selected: selected) { preset in
                commands.append(preset)
                if accept { selected = preset }
                return accept
            }
        }
        tick("first", ready: false)
        check(commands.isEmpty, "withhold processing until decoded output is verified")
        tick("first"); tick("first")
        check(commands == [.night] && state.ownsNight, "one native command, no stacking")
        tick("first", ready: false)
        check(commands == [.night, .normal] && !state.ownsNight, "route change removes only scheduled processing")
        tick("first"); tick("first", active: false)
        check(commands.suffix(2) == [.night, .normal], "resume and scheduled end")
        selected = .night
        state.override(session: "first")
        tick("first", active: false)
        check(selected == .night && !state.ownsNight, "manual Night survives the scheduled end")
        selected = .normal
        state.override(session: "first")
        tick("first")
        check(selected == .normal, "manual Normal wins even during an overnight window")
        state.resume()
        tick("first")
        check(selected == .night, "explicit resume follows the local schedule")
        state.override(session: "first")
        selected = .dialogue
        tick("first"); tick("first", ready: false)
        check(selected == .dialogue, "manual Dialogue survives route and clock changes")
        tick("second")
        check(selected == .night, "a new committed title releases the prior override")
        tick("second", active: false, accept: false)
        check(state.ownsNight && selected == .night, "failed removal cannot claim Normal")
        tick("second", active: false)
        tick("third", accept: false)
        check(!state.ownsNight && selected == .normal, "failed admission does not own a filter")
        selected = nil
        let beforeUnknown = commands.count
        tick("third")
        check(commands.count == beforeUnknown, "unknown native state requires manual recovery")
    }
}
