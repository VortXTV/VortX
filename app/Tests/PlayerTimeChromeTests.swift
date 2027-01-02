import Foundation

// Executable contract for how the Apple TV, iPhone, iPad and Mac players use the shared time label helpers:
// the stored mode, clock and hold speed, the once a second redraw, the rate aware label, press and hold for
// speed, the Apple TV bar that stays while paused or while VoiceOver runs, the Apple TV rows with the label as
// its own stop, and scroll to seek on a Mac. Pure Foundation: no player, view, device or network; the saved
// values live in a throwaway defaults suite. Run by scripts/test-player-time-chrome.sh.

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

private let style24 = Core.ClockStyle(uses24Hour: true, am: "am", pm: "pm", periodBefore: false)

/// UTC hours and minutes, so the expected clock times do not depend on the machine running the test.
private func utc(_ epochMs: Int64) -> Core.LocalClockTime {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return Core.deviceLocalTime(epochMs, calendar: calendar)
}

/// 2026-12-13 20:00:00 UTC.
private let eightPM: Int64 = 1_797_192_000_000

@main enum PlayerTimeChromeTests {
    @MainActor static func main() {
        let suite = "vortx.tests.player-time-chrome.\(ProcessInfo.processInfo.processIdentifier)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            print("FAIL  no defaults suite")
            exit(1)
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        group("fresh settings use Total, a visible clock and twice the speed") {
            check("mode", PlayerTimeChrome.storedMode(defaults) == .total)
            check("clock", PlayerTimeChrome.storedShowClock(defaults))
            check("speed", PlayerTimeChrome.storedHoldSpeed(defaults) == 2.0)
        }

        group("stored values read back, and anything unknown falls back to the default") {
            defaults.set("remaining", forKey: Core.Keys.timeLabelMode)
            check("remaining", PlayerTimeChrome.storedMode(defaults) == .remaining)
            defaults.set("sideways", forKey: Core.Keys.timeLabelMode)
            check("unknown mode", PlayerTimeChrome.storedMode(defaults) == .total)
            defaults.set(false, forKey: Core.Keys.showClock)
            check("saved clock off", !PlayerTimeChrome.storedShowClock(defaults))
            defaults.set(true, forKey: Core.Keys.showClock)
            check("clock on", PlayerTimeChrome.storedShowClock(defaults))
            defaults.set(3.0, forKey: Core.Keys.holdSpeed)
            check("three times", PlayerTimeChrome.storedHoldSpeed(defaults) == 3.0)
            defaults.set(1.7, forKey: Core.Keys.holdSpeed)
            check("not a choice", PlayerTimeChrome.storedHoldSpeed(defaults) == 2.0)
            defaults.removeObject(forKey: Core.Keys.timeLabelMode)
            defaults.removeObject(forKey: Core.Keys.showClock)
            defaults.removeObject(forKey: Core.Keys.holdSpeed)
        }

        group("selecting the label stores the next mode and wraps round") {
            check("total to time left", PlayerTimeChrome.cycleMode(defaults) == .remaining)
            check("stored", defaults.string(forKey: Core.Keys.timeLabelMode) == "remaining")
            check("time left to ends at", PlayerTimeChrome.cycleMode(defaults) == .endsAt)
            check("ends at to total", PlayerTimeChrome.cycleMode(defaults) == .total)
            check("stored total", defaults.string(forKey: Core.Keys.timeLabelMode) == "total")
            defaults.removeObject(forKey: Core.Keys.timeLabelMode)
        }

        group("the readout redraws every second only while it shows a time of day") {
            check("total", !PlayerTimeChrome.needsWallClockTick(mode: .total, showClock: false))
            check("time left", !PlayerTimeChrome.needsWallClockTick(mode: .remaining, showClock: false))
            check("ends at", PlayerTimeChrome.needsWallClockTick(mode: .endsAt, showClock: false))
            check("clock", PlayerTimeChrome.needsWallClockTick(mode: .total, showClock: true))
        }

        group("Ends at follows the playback rate and the shared helper") {
            let normal = PlayerTimeChrome.label(mode: .endsAt, position: 0, duration: 3600, rate: 1, segments: [],
                                                nowMs: eightPM, style: style24, localTime: utc)
            check("one hour at normal speed", normal?.text == "Ends 21:00")
            let fast = PlayerTimeChrome.label(mode: .endsAt, position: 0, duration: 3600, rate: 2, segments: [],
                                              nowMs: eightPM, style: style24, localTime: utc)
            check("half an hour at twice the speed", fast?.text == "Ends 20:30")
            check("spoken", fast?.accessibility == "Ends at 20:30")
            let credits = PlayerTimeChrome.label(mode: .endsAt, position: 600, duration: 3600, rate: 1,
                                                 segments: [Core.Segment(kind: "credits", start: 3300)],
                                                 nowMs: eightPM, style: style24, localTime: utc)
            check("credits time", credits?.credits == "Credits 20:45")
            let total = PlayerTimeChrome.label(mode: .total, position: 600, duration: 3600, rate: 1, segments: [],
                                               nowMs: eightPM, style: style24, localTime: utc)
            check("total", total?.text == "1:00:00")
            let left = PlayerTimeChrome.label(mode: .remaining, position: 600, duration: 3600, rate: 1, segments: [],
                                              nowMs: eightPM, style: style24, localTime: utc)
            check("time left", left?.text == "-50:00")
            check("live has no label", PlayerTimeChrome.label(mode: .total, position: 60, duration: 0, rate: 1,
                segments: [], nowMs: eightPM, style: style24, localTime: utc) == nil)
            check("whole milliseconds", PlayerTimeChrome.epochMs(Date(timeIntervalSince1970: 1.9996)) == 1999)
        }

        let playing = PlayerHoldSpeed.Conditions(playing: true, live: false, voiceOverRunning: false,
                                                 locked: false, menuOpen: false, scrubbing: false)

        group("press and hold plays at the hold speed and letting go returns to the speed before") {
            let hold = PlayerHoldSpeed.begin(playing, currentRate: 1, storedSpeed: 2.5)
            check("starts", hold != nil)
            check("hold rate", hold?.holdRate == 2.5)
            check("restore rate", hold?.restoreRate == 1)
            check("release restores", hold?.release(currentRate: 2.5) == 1)
            check("a speed chosen during the hold stays", hold?.release(currentRate: 1.25) == nil)
            check("pill", hold?.pill.text == "2.5x")
            check("pill spoken", hold?.pill.accessibility == "Playing at 2.5 times speed")
            check("from three quarters", PlayerHoldSpeed.begin(playing, currentRate: 0.75, storedSpeed: 2)?.restoreRate == 0.75)
            check("an unknown speed holds at twice", PlayerHoldSpeed.begin(playing, currentRate: 1, storedSpeed: nil)?.holdRate == 2)
            check("an odd stored speed holds at twice", PlayerHoldSpeed.begin(playing, currentRate: 1, storedSpeed: 9)?.holdRate == 2)
            check("an unusable rate restores normal speed", PlayerHoldSpeed.begin(playing, currentRate: .nan, storedSpeed: 2)?.restoreRate == 1)
        }

        group("no hold where it would surprise: paused, live, VoiceOver, locked, a menu, a scrub, already fast") {
            var paused = playing; paused.playing = false
            var live = playing; live.live = true
            var spoken = playing; spoken.voiceOverRunning = true
            var locked = playing; locked.locked = true
            var menu = playing; menu.menuOpen = true
            var scrub = playing; scrub.scrubbing = true
            check("paused", PlayerHoldSpeed.begin(paused, currentRate: 1, storedSpeed: 2) == nil)
            check("live", PlayerHoldSpeed.begin(live, currentRate: 1, storedSpeed: 2) == nil)
            check("VoiceOver", PlayerHoldSpeed.begin(spoken, currentRate: 1, storedSpeed: 2) == nil)
            check("locked", PlayerHoldSpeed.begin(locked, currentRate: 1, storedSpeed: 2) == nil)
            check("menu", PlayerHoldSpeed.begin(menu, currentRate: 1, storedSpeed: 2) == nil)
            check("scrubbing", PlayerHoldSpeed.begin(scrub, currentRate: 1, storedSpeed: 2) == nil)
            check("already at the hold speed", PlayerHoldSpeed.begin(playing, currentRate: 2, storedSpeed: 2) == nil)
            check("already faster", PlayerHoldSpeed.begin(playing, currentRate: 3, storedSpeed: 2) == nil)
            // The press is listened for only where a hold could start. The speed is left out on purpose: the hold
            // itself changes it, and a press that stopped being listened for mid hold would end at once.
            check("listens while playing", playing.allowsHold)
            for (name, blocked) in [("paused", paused), ("live", live), ("VoiceOver", spoken), ("locked", locked),
                                    ("menu", menu), ("scrubbing", scrub)] {
                check("does not listen: \(name)", !blocked.allowsHold)
            }
        }

        group("the Apple TV bar hides on its timer, but never while paused or while VoiceOver runs") {
            func hides(shown: Bool = true, options: Bool = false, failed: Bool = false, due: Bool = true,
                       paused: Bool = false, voiceOver: Bool = false) -> Bool {
                PlayerBarAutoHide.hides(shown: shown, optionsOpen: options, loadFailed: failed,
                                        deadlinePassed: due, paused: paused, voiceOverRunning: voiceOver)
            }
            check("playing and due", hides())
            check("not yet due", !hides(due: false))
            check("paused", !hides(paused: true))
            check("VoiceOver", !hides(voiceOver: true))
            check("a panel open", !hides(options: true))
            check("a failure on screen", !hides(failed: true))
            check("already hidden", !hides(shown: false))
        }

        group("Apple TV rows: the time label is its own stop between Close and the progress bar") {
            typealias Row = PlayerTVBarRow
            func move(_ row: Row, _ direction: Int, live: Bool = false, label: Bool = true) -> Row {
                PlayerTVBarRow.vertical(from: row, direction: direction, live: live, labelShown: label)
            }
            check("up from the bar reaches the label", move(.scrub, -1) == .timeLabel)
            check("up from the label reaches Close", move(.timeLabel, -1) == .close)
            check("down from Close reaches the label", move(.close, 1) == .timeLabel)
            check("down from the label returns to the bar", move(.timeLabel, 1) == .scrub)
            check("down from the bar reaches the buttons", move(.scrub, 1) == .buttons)
            check("up from the buttons returns to the bar", move(.buttons, -1) == .scrub)
            check("Close stays at the top", move(.close, -1) == .close)
            check("the buttons stay at the bottom", move(.buttons, 1) == .buttons)
            check("no label: the bar and Close meet", move(.scrub, -1, label: false) == .close)
            check("no label: Close down to the bar", move(.close, 1, label: false) == .scrub)
            check("live: Close and the buttons only", move(.close, 1, live: true) == .buttons)
            check("live: up from the buttons", move(.buttons, -1, live: true) == .close)
            check("a label left over on live goes to the buttons", move(.timeLabel, 1, live: true) == .buttons)
            check("left from the label returns to the bar", PlayerTVBarRow.leftOfTimeLabel == .scrub)
        }

        group("scroll to seek: up is forward, small movements add up, one step an event at most") {
            var wheel = PlayerWheelSeek()
            // AppKit reports a notched wheel in lines, not points: one slow notch is about 1 line, and its
            // acceleration can make a gentle notch a fraction of a line or a quick one several lines.
            check("a wheel notch up", wheel.step(scrollingDeltaY: 1, precise: false) == 1)
            check("a wheel notch down", wheel.step(scrollingDeltaY: -1, precise: false) == -1)
            check("a gentle notch still steps", wheel.step(scrollingDeltaY: 0.1, precise: false) == 1)
            check("a quick notch steps once", wheel.step(scrollingDeltaY: 3, precise: false) == 1)
            _ = wheel.step(scrollingDeltaY: 60, precise: true)
            check("a notch after some trackpad travel steps once", wheel.step(scrollingDeltaY: 1, precise: false) == 1)
            check("and leaves nothing over", wheel.pending == 0)
            check("trackpad 30", wheel.step(scrollingDeltaY: 30, precise: true) == 0)
            check("trackpad 60", wheel.step(scrollingDeltaY: 30, precise: true) == 0)
            check("trackpad 90", wheel.step(scrollingDeltaY: 30, precise: true) == 0)
            check("trackpad 120", wheel.step(scrollingDeltaY: 30, precise: true) == 1)
            check("starts again after a step", wheel.pending == 0)
            _ = wheel.step(scrollingDeltaY: 60, precise: true)
            check("turning round starts over", wheel.step(scrollingDeltaY: -60, precise: true) == 0)
            check("and counts the new way", wheel.step(scrollingDeltaY: -60, precise: true) == -1)
            check("a fling moves one step", wheel.step(scrollingDeltaY: 900, precise: true) == 1)
            check("sideways only is ignored", wheel.step(scrollingDeltaY: 0, precise: true) == 0)
            check("not a number is ignored", wheel.step(scrollingDeltaY: .nan, precise: true) == 0)
        }

        group("a Mac click is a tap, a still press holds, and letting go of a hold is not a tap") {
            var press = PlayerPressTracker()
            _ = press.down()
            check("a quick click is a tap", press.up() == .tap)

            let held = press.down()
            check("a still press is due to hold", press.holdDue(held))
            press.holdStarted()
            check("a hold is due once", !press.holdDue(held))
            press.dragged(distance: 50)
            check("moving during a hold keeps it", press.holding)
            check("letting go ends the hold", press.up() == .holdEnded)

            let wobble = press.down()
            press.dragged(distance: PlayerHoldSpeed.allowedMovement - 1)
            check("a small wobble may still hold", press.holdDue(wobble))
            check("a hold the player turned down is a click", press.up() == .tap)

            let moved = press.down()
            press.dragged(distance: PlayerHoldSpeed.allowedMovement + 1)
            check("a press that moved never holds", !press.holdDue(moved))
            check("and is not a click", press.up() == .nothing)

            let stale = press.down()
            _ = press.up()
            _ = press.down()
            check("an old press's timer does nothing", !press.holdDue(stale))
            check("no hold to cancel", !press.cancel())
            let cancelled = press.down()
            _ = press.holdDue(cancelled)
            press.holdStarted()
            check("cancelling a hold ends it", press.cancel())
            check("nothing left after a cancel", press.up() == .nothing && !press.holding)
        }

        group("device wording follows the app locale while leaving the clock and position untouched") {
            let ru = Core.Words(language: "ru-RU")
            let en = Core.Words(language: "en")
            let input = Core.Input(mode: .total, positionSeconds: 3600, durationSeconds: 3661, rate: 1,
                                   nowMs: 0, segments: [.init(kind: "credits", start: 3640)])
            func label(_ mode: Core.Mode) -> Core.LabelText? {
                var value = input
                value.mode = mode
                return Core.timeLabel(value, style: style24, localTime: utc, words: ru)
            }
            check("spoken total", label(.total)?.accessibility == "Всего 1 час 1 минута")
            check("visible total", label(.total)?.text == "1:01:01")
            check("spoken remaining", label(.remaining)?.accessibility == "Осталось 1 минута 1 секунда")
            check("spoken end", label(.endsAt)?.accessibility == "Закончится в 00:01")
            check("spoken credits", label(.endsAt)?.creditsAccessibility == "Титры начнутся в 00:01")
            check("clock", Core.clockLabel(nowMs: 0, style: style24, localTime: utc, words: ru).accessibility == "Сейчас 00:00")
            check("spoken speed", Core.holdPill(1.5, words: ru).accessibility == "Скорость воспроизведения 1,5")
            check("visible speed", Core.holdPill(1.5, words: ru).text == "1,5×")
            for (count, value) in [(0, "0 секунд"), (1, "1 секунда"), (2, "2 секунды"), (5, "5 секунд"),
                                   (11, "11 секунд"), (12, "12 секунд"), (21, "21 секунда"), (22, "22 секунды")] {
                check("Russian duration " + value, Core.spokenDuration(Double(count), words: ru) == value)
            }
            check("Russian player label", ru.control("Play") == "Воспроизвести")
            check("actual skip duration", en.seek(-30) == "Skip back 30 seconds")
            check("one second", en.seek(1) == "Skip forward 1 second")
            check("Russian back seek", ru.seek(-15) == "Назад на 15 секунд")
            check("Russian forward seek", ru.seek(21) == "Вперёд на 21 секунду")
            check("existing fallback", Core.Words(language: "zh-Hant").control("Pause") == "Pause")
            check("remaining minutes", ru.sleep(minutes: 14) == "Таймер сна · 14 мин")
            check("season and episode", ru.loading(season: 3, episode: 28) == "Загрузка. Сезон 3, серия 28")
            check("spoken playback position", ru.position("2:19", of: "20:23") == "2:19 из 20:23")
            check("Russian hint", ru.text("LABEL_HINT").contains("оставшимся временем"))
            check("fallback accepts no formatting from a title", ru.text("Title 100% %@") == "Title 100% %@")
        }

        group("player words come from the shared copy") {
            check("hint", PlayerTimeChrome.text("LABEL_HINT") == "Switches between total time, time left and the time it ends")
            check("unknown key reads as itself", PlayerTimeChrome.text("NOT_A_KEY") == "NOT_A_KEY")
            check("Total", PlayerTimeChrome.modeTitle(.total) == "Total")
            check("Time left", PlayerTimeChrome.modeTitle(.remaining) == "Time left")
            check("Ends at", PlayerTimeChrome.modeTitle(.endsAt) == "Ends at")
        }

        print("\(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
