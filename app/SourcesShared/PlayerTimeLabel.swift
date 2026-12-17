import Foundation

/// The player time label, the clock and the hold speed pill: pure helpers with no view, player or saved data.
/// Twins: webapp/src/lib/playerTimeLabel.ts and android/.../player/PlayerTimeLabel.kt. All three replay
/// scripts/tests/fixtures/player-time-label-vectors.json, and scripts/tests/test_player_time_label_twins.py
/// checks that they keep the same keys, defaults and copy.
///
/// The label beside the progress bar cycles Total, Time left and Ends at. Ends at is the wall clock time the
/// title finishes at the current playback rate, so it keeps moving while the player is paused. When the title
/// has a known credits segment ahead, Ends at also says when the credits start.
///
/// Named `PlayerTimeLabelCore` because the iPhone and Mac player already has a private `PlayerTimeLabel` view.
enum PlayerTimeLabelCore {
    enum Mode: String, CaseIterable, Sendable {
        case total, remaining, endsAt
    }

    /// The device-local keys, the same name on every platform. Never synced: the account's playback parser
    /// does not know them, so they belong in `SettingsBackup.deviceLocalKeys` once a setting writes them.
    enum Keys {
        static let timeLabelMode = "vortx.player.timeLabelMode"
        static let showClock = "vortx.player.showClock"
        static let holdSpeed = "vortx.player.holdSpeed"
    }

    static let defaultMode: Mode = .total
    static let defaultShowClock = false
    static let defaultHoldSpeed = 2.0
    static let holdSpeedChoices: [Double] = [1.5, 2.0, 2.5, 3.0]

    /// How close a stored speed must be to a choice to count as that choice.
    private static let holdSpeedTolerance = 0.001

    /// The viewer copy, keyed as in the shared vectors file. `{d}` is a spoken duration, `{t}` a clock time
    /// and `{s}` a speed.
    static let copy: [String: String] = [
        "MODE_TOTAL": "Total",
        "MODE_REMAINING": "Time left",
        "MODE_ENDS_AT": "Ends at",
        "TOTAL_A11Y": "Total time {d}",
        "REMAINING_A11Y": "Time left {d}",
        "ENDS": "Ends {t}",
        "ENDS_A11Y": "Ends at {t}",
        "CREDITS": "Credits {t}",
        "CREDITS_A11Y": "Credits start at {t}",
        "CLOCK_A11Y": "Current time {t}",
        "LABEL_HINT": "Switches between total time, time left and the time it ends",
        "HOLD_PILL": "{s}x",
        "HOLD_PILL_A11Y": "Playing at {s} times speed",
        "SETTING_TIME_LABEL": "Time label",
        "SETTING_TIME_LABEL_DESCRIPTION": "What the time beside the progress bar shows. Select the time in the player to switch.",
        "SETTING_CLOCK": "Show clock",
        "SETTING_CLOCK_DESCRIPTION": "Shows the time of day in the player controls.",
        "SETTING_HOLD_SPEED": "Hold to speed up",
        "SETTING_HOLD_SPEED_DESCRIPTION": "Press and hold the picture to play faster. Let go to return to your speed.",
    ]

    /// How the device writes a time of day: 12 or 24 hours, and the locale's day period symbols and their side.
    struct ClockStyle: Equatable, Sendable {
        var uses24Hour: Bool
        var am: String
        var pm: String
        var periodBefore: Bool
    }

    struct LocalClockTime: Equatable, Sendable {
        let hour: Int
        let minute: Int
    }

    /// A known segment; only `credits` matters here (`SkipSegment.Kind.credits.rawValue`).
    struct Segment: Equatable, Sendable {
        let kind: String
        let start: Double
    }

    struct Input: Sendable {
        var mode: Mode
        var positionSeconds: Double?
        var durationSeconds: Double?
        var rate: Double?
        var nowMs: Int64
        var segments: [Segment] = []
    }

    struct LabelText: Equatable, Sendable {
        let text: String
        let accessibility: String
        let credits: String?
        let creditsAccessibility: String?
    }

    struct SpokenText: Equatable, Sendable {
        let text: String
        let accessibility: String
    }

    // MARK: - Stored values

    static func parseTimeLabelMode(_ raw: String?) -> Mode {
        raw.flatMap(Mode.init(rawValue:)) ?? defaultMode
    }

    static func nextTimeLabelMode(_ mode: Mode) -> Mode {
        let all = Mode.allCases
        guard let at = all.firstIndex(of: mode) else { return defaultMode }
        return all[(at + 1) % all.count]
    }

    static func parseShowClock(_ raw: Bool?) -> Bool {
        raw ?? defaultShowClock
    }

    static func parseHoldSpeed(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite else { return defaultHoldSpeed }
        return holdSpeedChoices.first { abs(raw - $0) <= holdSpeedTolerance } ?? defaultHoldSpeed
    }

    // MARK: - Media time

    private static func wholeSeconds(_ seconds: Double?) -> Int64 {
        guard let seconds, seconds.isFinite, seconds > 0 else { return 0 }
        return Int64(seconds.rounded(.down))
    }

    private static func knownDuration(_ duration: Double?) -> Double? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    private static func effectiveRate(_ rate: Double?) -> Double {
        guard let rate, rate.isFinite, rate > 0 else { return 1 }
        return rate
    }

    private static func effectivePosition(_ position: Double?, _ duration: Double?) -> Double {
        let at = max(0, position.flatMap { $0.isFinite ? $0 : nil } ?? 0)
        guard let duration = knownDuration(duration) else { return at }
        return min(at, duration)
    }

    private static func twoDigits(_ value: Int64) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    /// m:ss below an hour, h:mm:ss from an hour.
    static func formatMediaTime(_ seconds: Double?) -> String {
        let s = wholeSeconds(seconds)
        let h = s / 3600, m = (s / 60) % 60, x = s % 60
        return h > 0 ? "\(h):\(twoDigits(m)):\(twoDigits(x))" : "\(m):\(twoDigits(x))"
    }

    /// The reference vectors always use English. Production uses the language of the launched app,
    /// including a per-app override, without translating a title, provider name or formatted value.
    struct Words: Sendable {
        static let english = Words(language: "en")
        static let device = Words(language: Bundle.main.preferredLocalizations.first ?? "en", bundle: .main)
        private let russian: Bool
        private let bundle: Bundle?

        init(language: String, bundle: Bundle? = nil) {
            russian = language.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased() == "ru"
            self.bundle = bundle
        }

        /// Localized catalogue entries take priority. Supply the missing Russian player captions
        /// alongside the existing English defaults until the full app catalogue includes them.
        private static let ru = [
            "MODE_TOTAL": "Всего", "MODE_REMAINING": "Осталось", "MODE_ENDS_AT": "Окончание",
            "TOTAL_A11Y": "Всего {d}", "REMAINING_A11Y": "Осталось {d}",
            "ENDS": "Конец в {t}", "ENDS_A11Y": "Закончится в {t}",
            "CREDITS": "Титры в {t}", "CREDITS_A11Y": "Титры начнутся в {t}", "CLOCK_A11Y": "Сейчас {t}",
            "LABEL_HINT": "Переключает между длительностью, оставшимся временем и временем окончания",
            "HOLD_PILL": "{s}×", "HOLD_PILL_A11Y": "Скорость воспроизведения {s}",
            "SETTING_TIME_LABEL": "Показ времени",
            "SETTING_TIME_LABEL_DESCRIPTION": "Что показывать рядом со шкалой воспроизведения. Нажмите на время в плеере, чтобы изменить режим.",
            "SETTING_CLOCK": "Показывать часы", "SETTING_CLOCK_DESCRIPTION": "Показывать текущее время в плеере.",
            "SETTING_HOLD_SPEED": "Ускорять при удержании",
            "SETTING_HOLD_SPEED_DESCRIPTION": "Нажмите и удерживайте видео для ускорения. Отпустите, чтобы вернуться к обычной скорости.",
            "Play": "Воспроизвести", "Pause": "Пауза", "Resume playback": "Продолжить воспроизведение",
            "Pause playback": "Приостановить воспроизведение", "Playback position": "Позиция воспроизведения",
            "Swipe up or down to seek": "Смахните вверх или вниз для перемотки",
            "Swipe up or down to seek ten seconds": "Смахните вверх или вниз для перемотки на десять секунд",
            "Restart": "С начала", "Restart from beginning": "Начать сначала", "Close player": "Закрыть плеер",
            "Player settings": "Настройки плеера", "Toggle fullscreen": "Переключить полноэкранный режим",
            "Previous episode": "Предыдущая серия", "Next episode": "Следующая серия", "Episodes": "Серии",
            "Speed": "Скорость", "Playback speed": "Скорость воспроизведения", "Chapters": "Главы",
            "Aspect": "Формат", "Aspect ratio": "Соотношение сторон", "Quality": "Качество",
            "Audio": "Звук", "Audio tracks": "Аудиодорожки", "Volume": "Громкость",
            "Mute": "Выключить звук", "Unmute": "Включить звук", "Watch Party": "Совместный просмотр",
            "Show party chat": "Открыть чат просмотра", "Hide party chat": "Скрыть чат просмотра",
            "Show chat": "Открыть чат", "Hide chat": "Скрыть чат", "Edit skip segment": "Изменить отрезок для пропуска",
            "More player options": "Дополнительные настройки плеера", "Close options": "Закрыть настройки",
            "More playback controls": "Другие элементы управления", "Playback controls": "Управление воспроизведением",
            "Scroll for more playback controls": "Прокрутите, чтобы увидеть другие элементы управления",
            "Unlock player controls": "Разблокировать управление", "Lock player controls": "Заблокировать управление",
            "Show player controls": "Показать управление", "Sleep timer": "Таймер сна",
            "Sleep · End": "До конца серии", "Grab frame": "Сохранить кадр",
            "Aspect ratio · Fit / Fill / Stretch": "Формат · Вписать / Заполнить / Растянуть", "Play in another app": "Открыть в другом приложении",
            "Starting Picture in Picture": "Запуск режима «Картинка в картинке»",
            "Stopping Picture in Picture": "Остановка режима «Картинка в картинке»",
            "Exit Picture in Picture": "Выйти из режима «Картинка в картинке»",
            "Enter Picture in Picture": "Включить режим «Картинка в картинке»",
            "Grab": "Снимок", "Sleep": "Таймер сна", "Reconnecting playback": "Восстанавливаем подключение",
            "Source failed. Trying another source": "Источник недоступен. Пробуем другой"
        ]

        private func translated(_ english: String, key: String) -> String {
            let fallback = russian ? Self.ru[key] ?? english : english
            return bundle?.localizedString(forKey: english, value: fallback, table: nil) ?? fallback
        }

        func control(_ label: StaticString) -> String {
            translated(label.description, key: label.description)
        }

        func text(_ key: String) -> String {
            guard let english = copy[key] else { return key }
            return translated(english, key: key)
        }

        fileprivate func fill(_ key: String, _ placeholder: String, _ value: String) -> String {
            let token = "{\(placeholder)}"
            let template = text(key)
            let safe = template.contains(token) ? template : copy[key] ?? ""
            return safe.replacingOccurrences(of: token, with: value)
        }

        fileprivate func unit(_ count: Int64, _ word: String, seeking: Bool = false) -> String {
            guard russian else { return "\(count) \(word)\(count == 1 ? "" : "s")" }
            let forms: (String, String, String)
            switch word {
            case "hour": forms = ("час", "часа", "часов")
            case "minute": forms = ("минута", "минуты", "минут")
            default: forms = (seeking ? "секунду" : "секунда", "секунды", "секунд")
            }
            let last = count % 10
            let form = (11...14).contains(count % 100) ? forms.2
                : last == 1 ? forms.0 : (2...4).contains(last) ? forms.1 : forms.2
            return "\(count) \(form)"
        }

        func seek(_ delta: Double) -> String {
            let step = abs(delta)
            let count = step.isFinite && (1...3600).contains(step) ? Int64(step.rounded()) : 10
            let direction = russian ? (delta < 0 ? "Назад на" : "Вперёд на")
                                    : (delta < 0 ? "Skip back" : "Skip forward")
            return direction + " " + unit(count, "second", seeking: true)
        }

        func sleep(minutes: Int) -> String {
            russian ? "Таймер сна · \(minutes) мин" : "Sleep · \(minutes)m"
        }

        func loading(season: Int, episode: Int) -> String {
            russian ? "Загрузка. Сезон \(season), серия \(episode)" : "Loading season \(season), episode \(episode)"
        }

        func position(_ current: String, of total: String) -> String {
            russian ? "\(current) из \(total)" : "\(current) of \(total)"
        }

        fileprivate func speed(_ raw: String) -> String {
            russian ? raw.replacingOccurrences(of: ".", with: ",") : raw
        }
    }

    /// A duration a screen reader can say: hours and minutes, or minutes and seconds, or seconds.
    static func spokenDuration(_ seconds: Double?, words: Words = .english) -> String {
        let s = wholeSeconds(seconds)
        let h = s / 3600, m = (s / 60) % 60, x = s % 60
        if h > 0 { return words.unit(h, "hour") + (m > 0 ? " " + words.unit(m, "minute") : "") }
        if m > 0 { return words.unit(m, "minute") + (x > 0 ? " " + words.unit(x, "second") : "") }
        return words.unit(x, "second")
    }

    /// Whole seconds left: floor(duration) - floor(position), so position plus time left is the total shown.
    static func remainingSeconds(position: Double?, duration: Double?) -> Int64? {
        guard let duration = knownDuration(duration) else { return nil }
        let left = Int64(duration.rounded(.down)) - Int64(effectivePosition(position, duration).rounded(.down))
        return max(0, left)
    }

    private static func wallMs(nowMs: Int64, mediaSeconds: Double, rate: Double?) -> Int64 {
        nowMs + Int64((mediaSeconds * 1000 / effectiveRate(rate) + 0.5).rounded(.down))
    }

    /// The epoch millisecond the title ends at the current rate.
    static func endsAtMs(nowMs: Int64, position: Double?, duration: Double?, rate: Double?) -> Int64? {
        guard let duration = knownDuration(duration) else { return nil }
        return wallMs(nowMs: nowMs, mediaSeconds: duration - effectivePosition(position, duration), rate: rate)
    }

    /// The earliest credits start after the position and before the end, or nil.
    static func creditsStart(_ segments: [Segment], position: Double?, duration: Double?) -> Double? {
        let at = effectivePosition(position, duration)
        let end = knownDuration(duration)
        return segments
            .filter { segment in
                segment.kind == "credits" && segment.start.isFinite && segment.start > at && segment.start < (end ?? .infinity)
            }
            .map(\.start)
            .min()
    }

    /// The epoch millisecond the credits start at the current rate.
    static func creditsAtMs(nowMs: Int64, position: Double?, duration: Double?, rate: Double?, start: Double) -> Int64 {
        wallMs(nowMs: nowMs, mediaSeconds: start - effectivePosition(position, duration), rate: rate)
    }

    // MARK: - Clock

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return (value % divisor != 0 && (value < 0) != (divisor < 0)) ? quotient - 1 : quotient
    }

    /// A wall clock result is shown at the nearest minute.
    static func displayMinute(_ epochMs: Int64) -> Int64 {
        floorDivide(epochMs + 30_000, 60_000) * 60_000
    }

    /// The current time shows the minute it is in.
    static func clockMinute(_ epochMs: Int64) -> Int64 {
        floorDivide(epochMs, 60_000) * 60_000
    }

    static func formatClock(hour: Int, minute: Int, style: ClockStyle) -> String {
        let mm = twoDigits(Int64(minute))
        if style.uses24Hour { return "\(twoDigits(Int64(hour))):\(mm)" }
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        let time = "\(twelve):\(mm)"
        let symbol = hour < 12 ? style.am : style.pm
        if symbol.isEmpty { return time }
        return style.periodBefore ? "\(symbol) \(time)" : "\(time) \(symbol)"
    }

    // MARK: - Labels

    /// The text beside the progress bar for a mode, or nil when the duration is unknown (a live stream).
    static func timeLabel(_ input: Input, style: ClockStyle,
                          localTime: (Int64) -> LocalClockTime, words: Words = .english) -> LabelText? {
        guard let duration = knownDuration(input.durationSeconds) else { return nil }
        func clock(at ms: Int64) -> String {
            let local = localTime(displayMinute(ms))
            return formatClock(hour: local.hour, minute: local.minute, style: style)
        }
        switch input.mode {
        case .total:
            return LabelText(text: formatMediaTime(duration),
                             accessibility: words.fill("TOTAL_A11Y", "d", spokenDuration(duration, words: words)),
                             credits: nil, creditsAccessibility: nil)
        case .remaining:
            let left = Double(remainingSeconds(position: input.positionSeconds, duration: duration) ?? 0)
            return LabelText(text: "-" + formatMediaTime(left),
                             accessibility: words.fill("REMAINING_A11Y", "d", spokenDuration(left, words: words)),
                             credits: nil, creditsAccessibility: nil)
        case .endsAt:
            let ends = endsAtMs(nowMs: input.nowMs, position: input.positionSeconds, duration: duration, rate: input.rate)
            let end = clock(at: ends ?? input.nowMs)
            let credits = creditsStart(input.segments, position: input.positionSeconds, duration: duration).map {
                clock(at: creditsAtMs(nowMs: input.nowMs, position: input.positionSeconds, duration: duration,
                                      rate: input.rate, start: $0))
            }
            return LabelText(text: words.fill("ENDS", "t", end), accessibility: words.fill("ENDS_A11Y", "t", end),
                             credits: credits.map { words.fill("CREDITS", "t", $0) },
                             creditsAccessibility: credits.map { words.fill("CREDITS_A11Y", "t", $0) })
        }
    }

    /// The current time of day for the clock in the player controls.
    static func clockLabel(nowMs: Int64, style: ClockStyle, localTime: (Int64) -> LocalClockTime, words: Words = .english) -> SpokenText {
        let local = localTime(clockMinute(nowMs))
        let text = formatClock(hour: local.hour, minute: local.minute, style: style)
        return SpokenText(text: text, accessibility: words.fill("CLOCK_A11Y", "t", text))
    }

    /// The speed without trailing zeros: 2 is "2", 1.5 is "1.5".
    private static func speedText(_ speed: Double) -> String {
        let rounded = (speed * 1_000_000).rounded() / 1_000_000
        if rounded == rounded.rounded(.down), abs(rounded) < 1e15 { return String(Int64(rounded)) }
        return String(rounded)
    }

    /// The pill shown while a hold plays faster.
    static func holdPill(_ speed: Double, words: Words = .english) -> SpokenText {
        let s = words.speed(speedText(speed))
        return SpokenText(text: words.fill("HOLD_PILL", "s", s), accessibility: words.fill("HOLD_PILL_A11Y", "s", s))
    }

    // MARK: - Device

    /// The clock style of a locale: 12 or 24 hours from its preferred hour template, and the side of the am or pm
    /// symbol from its 12 hour time with that symbol. The preferred template may carry a flexible day period
    /// instead (ur_PK "B h:mm" writes "9:40 PM"), and the clock shows the am or pm symbol, so it goes where the
    /// locale puts that one.
    static func clockStyle(locale: Locale = .autoupdatingCurrent) -> ClockStyle {
        let preferred = DateFormatter.dateFormat(fromTemplate: "jmm", options: 0, locale: locale) ?? "HH:mm"
        let twelveHour = DateFormatter.dateFormat(fromTemplate: "hmma", options: 0, locale: locale) ?? "h:mm a"
        let formatter = DateFormatter()
        formatter.locale = locale
        let am = formatter.amSymbol ?? "AM", pm = formatter.pmSymbol ?? "PM"
        let hours = clockStyle(pattern: preferred, am: am, pm: pm)
        let side = clockStyle(pattern: twelveHour, am: am, pm: pm)
        return ClockStyle(uses24Hour: hours.uses24Hour, am: am, pm: pm, periodBefore: !hours.uses24Hour && side.periodBefore)
    }

    /// The clock style a date pattern gives. The hour letter decides: h or K is a 12 hour clock, H or k a 24 hour
    /// one (no hour at all reads as 24 hour). The period is a, b or the flexible day period B, so zh_TW "Bh:mm"
    /// and hi_IN "B h:mm" are 12 hour clocks like the web and Android read them. Quoted text is literal, so the
    /// h in "HH 'h' mm" is not an hour.
    static func clockStyle(pattern: String, am: String, pm: String) -> ClockStyle {
        let fields = unquoted(pattern)
        let hourAt = fields.firstIndex { "hKHk".contains($0) }
        let periodAt = fields.firstIndex { "abB".contains($0) }
        let twelveHour = hourAt.map { "hK".contains(fields[$0]) } ?? false
        let periodFirst = periodAt.flatMap { period in hourAt.map { period < $0 } } ?? false
        return ClockStyle(uses24Hour: !twelveHour, am: am, pm: pm, periodBefore: twelveHour && periodFirst)
    }

    /// A date pattern's characters outside its quoted literal text, in order ('' is a quote, inside or out).
    private static func unquoted(_ pattern: String) -> [Character] {
        var characters: [Character] = []
        var quoted = false
        for character in pattern {
            if character == "'" {
                quoted.toggle()
            } else if !quoted {
                characters.append(character)
            }
        }
        return characters
    }

    /// The device calendar's local hour and minute.
    static func deviceLocalTime(_ epochMs: Int64, calendar: Calendar = .autoupdatingCurrent) -> LocalClockTime {
        let date = Date(timeIntervalSince1970: Double(epochMs) / 1000)
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return LocalClockTime(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
    }
}
