import Foundation

// Executable contract for the player time label (Total, Time left, Ends at), the clock and the hold speed
// pill: the Apple twin of webapp/src/lib/playerTimeLabel.ts and the Android PlayerTimeLabel.kt. Every case
// comes from the shared vectors file named by the first argument, so the three apps cannot drift.
// Pure Foundation: no player, view, saved data or network. Run by scripts/test-player-time-label.sh.

private typealias Core = PlayerTimeLabelCore

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name)")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

// MARK: - Fixture shapes

/// A raw stored value of any JSON type, so the parse vectors can hand each twin exactly what was saved.
private enum RawValue: Decodable {
    case string(String), number(Double), bool(Bool), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else { self = .string(try container.decode(String.self)) }
    }

    var string: String? { if case .string(let value) = self { return value } else { return nil } }
    var number: Double? { if case .number(let value) = self { return value } else { return nil } }
    var bool: Bool? { if case .bool(let value) = self { return value } else { return nil } }
}

private struct KeySpec: Decodable { let native: String; let web: String }
private struct ModeKey: Decodable { let native: String; let web: String; let `default`: String; let values: [String] }
private struct ClockKey: Decodable { let native: String; let web: String; let `default`: Bool }
private struct SpeedKey: Decodable { let native: String; let web: String; let `default`: Double; let choices: [Double] }
private struct Keys: Decodable { let timeLabelMode: ModeKey; let showClock: ClockKey; let holdSpeed: SpeedKey }

private struct ClockFixture: Decodable {
    let uses24Hour: Bool; let am: String; let pm: String; let periodBefore: Bool
    var style: Core.ClockStyle { Core.ClockStyle(uses24Hour: uses24Hour, am: am, pm: pm, periodBefore: periodBefore) }
}
private struct SegmentFixture: Decodable { let kind: String; let start: Double; let end: Double }

private struct ParseModeVector: Decodable { let id: String; let raw: RawValue; let mode: String }
private struct NextModeVector: Decodable { let mode: String; let next: String }
private struct ParseClockVector: Decodable { let id: String; let raw: RawValue; let showClock: Bool }
private struct ParseSpeedVector: Decodable { let id: String; let raw: RawValue; let holdSpeed: Double }
private struct PillVector: Decodable { let speed: Double; let text: String; let accessibility: String }
private struct MediaTimeVector: Decodable { let id: String; let seconds: Double?; let text: String }
private struct RemainingVector: Decodable { let id: String; let positionSeconds: Double?; let durationSeconds: Double?; let remainingSeconds: Int64? }
private struct EndsVector: Decodable {
    let id: String; let nowMs: Int64; let positionSeconds: Double?; let durationSeconds: Double?; let rate: Double?; let endsAtMs: Int64?
}
private struct CreditsVector: Decodable {
    let id: String; let segments: [SegmentFixture]; let positionSeconds: Double?; let durationSeconds: Double?; let creditsStart: Double?
}
private struct FormatClockVector: Decodable { let id: String; let hour: Int; let minute: Int; let clock: ClockFixture; let text: String }
private struct LabelFixture: Decodable { let text: String; let accessibility: String; let credits: String?; let creditsAccessibility: String? }
private struct LabelVector: Decodable {
    let id: String; let mode: String; let positionSeconds: Double?; let durationSeconds: Double?; let rate: Double?
    let nowMs: Int64; let utcOffsetMinutes: Int64; let clock: ClockFixture; let segments: [SegmentFixture]; let label: LabelFixture?
}
private struct ClockVector: Decodable {
    let id: String; let nowMs: Int64; let utcOffsetMinutes: Int64; let clock: ClockFixture; let text: String; let accessibility: String
}
/// Locale data: periodBefore is null where it is not compared (a 24 hour locale shows no period).
private struct ClockStyleVector: Decodable { let id: String; let locale: String; let uses24Hour: Bool; let periodBefore: Bool? }

private struct VectorsFile: Decodable {
    let schema: String
    let version: Int
    let keys: Keys
    let copy: [String: String]
    let parseMode: [ParseModeVector]
    let nextMode: [NextModeVector]
    let parseShowClock: [ParseClockVector]
    let parseHoldSpeed: [ParseSpeedVector]
    let holdPill: [PillVector]
    let formatMediaTime: [MediaTimeVector]
    let spokenDuration: [MediaTimeVector]
    let remainingSeconds: [RemainingVector]
    let endsAtMs: [EndsVector]
    let creditsStart: [CreditsVector]
    let formatClock: [FormatClockVector]
    let label: [LabelVector]
    let clock: [ClockVector]
    let clockStyle: [ClockStyleVector]
}

/// The vectors' fixed UTC offset clock: minutes past midnight, wrapped mathematically.
private func atOffset(_ offset: Int64) -> @Sendable (Int64) -> Core.LocalClockTime {
    { ms in
        let minutes = Int64((Double(ms) / 60_000).rounded(.down)) + offset
        let minuteOfDay = ((minutes % 1440) + 1440) % 1440
        return Core.LocalClockTime(hour: Int(minuteOfDay / 60), minute: Int(minuteOfDay % 60))
    }
}

private func segments(_ fixtures: [SegmentFixture]) -> [Core.Segment] {
    fixtures.map { Core.Segment(kind: $0.kind, start: $0.start) }
}

@main enum PlayerTimeLabelTests {
    @MainActor static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count > 1 else {
            print("usage: PlayerTimeLabelTests <player-time-label-vectors.json>")
            exit(2)
        }
        let file = try JSONDecoder().decode(VectorsFile.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))

        group("the vectors file is the one this twin reads") {
            check("schema", file.schema == "vortx.player-time-label.vectors")
            check("version", file.version == 1)
        }

        group("keys, defaults and choices match the shared file") {
            check("mode key", Core.Keys.timeLabelMode == file.keys.timeLabelMode.native)
            check("clock key", Core.Keys.showClock == file.keys.showClock.native)
            check("speed key", Core.Keys.holdSpeed == file.keys.holdSpeed.native)
            check("modes", Core.Mode.allCases.map(\.rawValue) == file.keys.timeLabelMode.values)
            check("default mode", Core.defaultMode.rawValue == file.keys.timeLabelMode.default)
            check("default clock", Core.defaultShowClock == file.keys.showClock.default)
            check("default speed", Core.defaultHoldSpeed == file.keys.holdSpeed.default)
            check("speed choices", Core.holdSpeedChoices == file.keys.holdSpeed.choices)
        }

        group("the viewer copy matches the shared file word for word") {
            check("copy", Core.copy == file.copy)
        }

        group("stored values: a known mode, a real boolean and a listed speed are kept, anything else is the default") {
            for v in file.parseMode { check(v.id, Core.parseTimeLabelMode(v.raw.string).rawValue == v.mode) }
            for v in file.nextMode {
                check("next \(v.mode)", Core.Mode(rawValue: v.mode).map { Core.nextTimeLabelMode($0).rawValue } == v.next)
            }
            for v in file.parseShowClock { check(v.id, Core.parseShowClock(v.raw.bool) == v.showClock) }
            for v in file.parseHoldSpeed { check(v.id, Core.parseHoldSpeed(v.raw.number) == v.holdSpeed) }
            check("NaN speed", Core.parseHoldSpeed(.nan) == Core.defaultHoldSpeed)
            check("infinite speed", Core.parseHoldSpeed(.infinity) == Core.defaultHoldSpeed)
        }

        group("media time and its spoken form") {
            for v in file.formatMediaTime { check(v.id, Core.formatMediaTime(v.seconds) == v.text) }
            for v in file.spokenDuration { check(v.id, Core.spokenDuration(v.seconds) == v.text) }
            check("NaN time", Core.formatMediaTime(.nan) == "0:00")
            check("infinite time", Core.formatMediaTime(.infinity) == "0:00")
        }

        group("time left adds up with the position to the total shown") {
            for v in file.remainingSeconds {
                check(v.id, Core.remainingSeconds(position: v.positionSeconds, duration: v.durationSeconds) == v.remainingSeconds)
            }
            check("live", Core.remainingSeconds(position: 10, duration: .infinity) == nil)
        }

        group("ends at follows the playback rate and moves with the clock, paused or not") {
            for v in file.endsAtMs {
                check(v.id, Core.endsAtMs(nowMs: v.nowMs, position: v.positionSeconds, duration: v.durationSeconds, rate: v.rate) == v.endsAtMs)
            }
        }

        group("the next credits start after the position, within the title") {
            for v in file.creditsStart {
                check(v.id, Core.creditsStart(segments(v.segments), position: v.positionSeconds, duration: v.durationSeconds) == v.creditsStart)
            }
        }

        group("the clock shows 12 or 24 hours with the locale's own am and pm, before or after the time") {
            for v in file.formatClock { check(v.id, Core.formatClock(hour: v.hour, minute: v.minute, style: v.clock.style) == v.text) }
        }

        group("the label for each mode, with the credits time in Ends at") {
            for v in file.label {
                guard let mode = Core.Mode(rawValue: v.mode) else { check("\(v.id) mode", false); continue }
                let input = Core.Input(mode: mode, positionSeconds: v.positionSeconds, durationSeconds: v.durationSeconds,
                                       rate: v.rate, nowMs: v.nowMs, segments: segments(v.segments))
                let got = Core.timeLabel(input, style: v.clock.style, localTime: atOffset(v.utcOffsetMinutes))
                let want = v.label.map {
                    Core.LabelText(text: $0.text, accessibility: $0.accessibility, credits: $0.credits,
                                   creditsAccessibility: $0.creditsAccessibility)
                }
                check(v.id, got == want)
            }
        }

        group("the current time clock and the hold speed pill") {
            for v in file.clock {
                let got = Core.clockLabel(nowMs: v.nowMs, style: v.clock.style, localTime: atOffset(v.utcOffsetMinutes))
                check(v.id, got == Core.SpokenText(text: v.text, accessibility: v.accessibility))
            }
            for v in file.holdPill {
                check("pill \(v.speed)", Core.holdPill(v.speed) == Core.SpokenText(text: v.text, accessibility: v.accessibility))
            }
        }

        group("the device clock style comes from the locale, the same as the other apps read it") {
            for v in file.clockStyle {
                let style = Core.clockStyle(locale: Locale(identifier: v.locale))
                check("\(v.id) \(v.locale) hours", style.uses24Hour == v.uses24Hour)
                if let before = v.periodBefore { check("\(v.id) \(v.locale) period side", style.periodBefore == before) }
                if !v.uses24Hour { check("\(v.id) \(v.locale) distinct symbols", !style.am.isEmpty && style.am != style.pm) }
            }
            // The hour letter decides: h or K is a 12 hour clock, H or k a 24 hour one; a, b or B is the period, and
            // quoted text is literal.
            let patterns: [(pattern: String, uses24Hour: Bool, periodBefore: Bool)] = [
                ("h:mm a", false, false), ("a h:mm", false, true), ("Bh:mm", false, true), ("B h:mm", false, true),
                ("h:mm B", false, false), ("bh:mm", false, true), ("K:mm a", false, false), ("HH:mm", true, false),
                ("H:mm", true, false), ("kk:mm", true, false), ("HH 'h' mm", true, false), ("'kl'. h:mm a", false, false),
                ("'a' h:mm", false, false), ("'o''clock' a h:mm", false, true), ("mm", true, false),
            ]
            for p in patterns {
                let style = Core.clockStyle(pattern: p.pattern, am: "AM", pm: "PM")
                check("\(p.pattern) hours", style.uses24Hour == p.uses24Hour)
                check("\(p.pattern) period side", style.periodBefore == p.periodBefore)
            }
            let american = Core.clockStyle(locale: Locale(identifier: "en_US"))
            check("en_US 12 hour", !american.uses24Hour)
            check("en_US symbols", american.am == "AM" && american.pm == "PM")
            check("en_US period after", !american.periodBefore)
            check("en_GB 24 hour", Core.clockStyle(locale: Locale(identifier: "en_GB")).uses24Hour)
            let korean = Core.clockStyle(locale: Locale(identifier: "ko_KR"))
            check("ko_KR 12 hour", !korean.uses24Hour)
            check("ko_KR period before", korean.periodBefore)
            check("ko_KR distinct symbols", korean.am != korean.pm)
        }

        group("the device local time reads the device calendar") {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 5 * 3600 + 1800) ?? .current
            // 2026-12-13 21:07:30 UTC is 02:37 the next morning at UTC+5:30.
            let local = Core.deviceLocalTime(1_797_196_050_000, calendar: calendar)
            check("offset calendar", local == Core.LocalClockTime(hour: 2, minute: 37))
        }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
