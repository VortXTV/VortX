import Foundation

// MARK: - TorBox usenet wait rows

/// What a source row shows and says while a viewer waits for an uncached NZB on TorBox: a headline, one detail line
/// in plain words (stage, percent, time left), a sentence for VoiceOver, and the actions that make sense now. The
/// words are the shared copy in scripts/tests/fixtures/torbox-wait-row-vectors.json, which the Android twin replays
/// too, so every app shows and says the same thing. A new stage is announced once; a new percent or time is not.
enum TorBoxUsenetWaitPresentation {
    enum Phase: String, Sendable, Equatable {
        case starting, queued, downloading, finishing, ready, stillPreparing, stopped, failed
    }

    /// How the row is coloured: working, a ready offer, a calm note, or a problem.
    enum Tone: String, Sendable, Equatable {
        case working, ready, info, problem
    }

    enum Action: String, CaseIterable, Identifiable, Sendable, Equatable {
        /// Back for this row: stop waiting here. TorBox keeps the job.
        case stopWaiting
        case playNow
        /// Hide a final word.
        case dismiss

        var id: String { rawValue }
        var label: String { TorBoxUsenetWaitPresentation.word("action.\(rawValue)") }
        var hint: String { TorBoxUsenetWaitPresentation.word("hint.\(rawValue)") }
    }

    struct Row: Equatable, Sendable {
        let phase: Phase
        let tone: Tone
        let headline: String
        /// Stage, percent and time left while waiting; the final word's explanation afterwards.
        let detail: String?
        /// The whole row as one sentence for VoiceOver, with "percent" spelled out.
        let spoken: String
        let percent: Int?
        /// The progress bar, only when TorBox reports a download percent.
        let fraction: Double?
        let actions: [Action]

        var announcement: String { TorBoxUsenetWaitPresentation.announcement(for: phase) }
        var isWaiting: Bool { actions.contains(.stopWaiting) }
    }

    /// The viewer copy, word for word the shared vectors' `copy`. `{n}` is a whole number.
    static let copy: [String: String] = [
        "headline.starting": "Getting this NZB ready",
        "headline.preparing": "Preparing in TorBox",
        "headline.ready": "Ready to play",
        "headline.stillPreparing": "Still preparing in TorBox",
        "headline.stopped": "Stopped waiting",
        "headline.failed": "TorBox could not prepare this NZB",
        "stage.queued": "Queued",
        "stage.downloading": "Downloading",
        "stage.finishing": "Checking and unpacking",
        "percent.visual": "{n}%",
        "percent.spoken": "{n} percent",
        "eta.lessThanMinute": "less than a minute left",
        "eta.minutes.one": "about {n} minute left",
        "eta.minutes.other": "about {n} minutes left",
        "eta.anHour": "about an hour left",
        "eta.hours": "about {n} hours left",
        "detail.ready": "TorBox has finished preparing this NZB.",
        "detail.stillPreparing": "It carries on in your account, so select this source again later to play it.",
        "detail.stopped": "TorBox keeps any download it started, so selecting this source again picks it up.",
        "detail.failed": "Try another source.",
        "announce.starting": "Getting this NZB ready.",
        "announce.queued": "TorBox has queued this NZB.",
        "announce.downloading": "TorBox is downloading this NZB.",
        "announce.finishing": "TorBox is checking and unpacking this NZB.",
        "announce.ready": "Ready to play. Choose Play now on this source.",
        "announce.stillPreparing": "TorBox is still preparing this NZB. It carries on in your account.",
        "announce.stopped": "Stopped waiting.",
        "announce.failed": "TorBox could not prepare this NZB.",
        "action.stopWaiting": "Stop waiting",
        "action.playNow": "Play now",
        "action.dismiss": "Dismiss",
        "hint.stopWaiting": "Stops waiting here. TorBox carries on in your account.",
        "hint.playNow": "Plays this source.",
        "hint.dismiss": "Hides this note.",
    ]

    static func row(_ status: TorBoxUsenetWaitBoard.Status) -> Row {
        switch status {
        case .waiting(nil):
            let headline = word("headline.starting")
            return Row(phase: .starting, tone: .working, headline: headline, detail: nil, spoken: headline + ".",
                       percent: nil, fraction: nil, actions: [.stopWaiting])
        case .waiting(let progress?):
            return progress.stage == .failed ? final(.failed) : waiting(progress)
        case .ready: return final(.ready)
        case .stillPreparing: return final(.stillPreparing)
        case .stopped: return final(.stopped)
        case .failed: return final(.failed)
        }
    }

    static func phase(_ status: TorBoxUsenetWaitBoard.Status) -> Phase {
        switch status {
        case .waiting(nil): return .starting
        case .waiting(let progress?): return phase(progress.stage)
        case .ready: return .ready
        case .stillPreparing: return .stillPreparing
        case .stopped: return .stopped
        case .failed: return .failed
        }
    }

    /// What VoiceOver says when a row moves from `from` to `to`: only a new stage or a final word, never a new percent
    /// or time, and nothing when a row goes away.
    static func announcement(from: TorBoxUsenetWaitBoard.Status?, to: TorBoxUsenetWaitBoard.Status?) -> String? {
        guard let to else { return nil }
        let next = phase(to)
        if let from, phase(from) == next { return nil }
        return announcement(for: next)
    }

    static func announcement(for phase: Phase) -> String { word("announce.\(phase.rawValue)") }

    /// The release a row's wait belongs to: the NZB's own hash when the source carried one, else the md5 of its first
    /// link. Nil for a row with no NZB link, which never waits.
    static func key(usenetURLs: [String], knownHash: String?) -> String? {
        guard let first = usenetURLs.first, !first.isEmpty else { return nil }
        let hash = knownHash.flatMap { $0.isEmpty ? nil : $0 }
        return TorBoxUsenetWait.key(nzbURL: first, knownHash: hash)
    }

    /// True when a failed explicit play's message is one its waiting row already says (stopped, or still preparing
    /// at the limit), so the screen shows the row instead of an error. A play that never waited has no row.
    static func rowCarries(_ message: String, waited: Bool) -> Bool {
        waited && [TorBoxUsenetWait.stoppedMessage, TorBoxUsenetWait.stoppedBeforeJobMessage,
                   TorBoxUsenetWait.stillPreparingMessage].contains(message)
    }

    // MARK: Words

    static func word(_ id: String) -> String { copy[id] ?? "" }

    static func fill(_ id: String, _ number: Int) -> String {
        word(id).replacingOccurrences(of: "{n}", with: String(number))
    }

    /// Rounded to the nearest minute, half up. Ninety minutes and more reads in hours.
    static func timeLeft(_ seconds: Int) -> String {
        if seconds < 60 { return word("eta.lessThanMinute") }
        let minutes = (seconds + 30) / 60
        if minutes < 60 { return fill(minutes == 1 ? "eta.minutes.one" : "eta.minutes.other", minutes) }
        if minutes < 90 { return word("eta.anHour") }
        return fill("eta.hours", (minutes + 30) / 60)
    }

    private static func phase(_ stage: TorBoxUsenetProgress.Stage) -> Phase {
        switch stage {
        case .queued: return .queued
        case .downloading: return .downloading
        // A ready look can land just before the ready word: it still reads as finishing until then.
        case .finishing, .ready: return .finishing
        case .failed: return .failed
        }
    }

    private static func waiting(_ progress: TorBoxUsenetProgress) -> Row {
        let phase = phase(progress.stage)
        let stage = word("stage.\(phase.rawValue)")
        // Finishing reports the finished download as 100 percent, which is no help while TorBox unpacks.
        let percent = phase == .finishing ? nil : progress.percent
        let time = progress.secondsRemaining.map(timeLeft)
        let shown = [stage, percent.map { fill("percent.visual", $0) }, time].compactMap { $0 }
        let said = [stage, percent.map { fill("percent.spoken", $0) }, time].compactMap { $0 }
        let headline = word("headline.preparing")
        return Row(phase: phase, tone: .working, headline: headline, detail: shown.joined(separator: ", "),
                   spoken: headline + ". " + said.joined(separator: ", ") + ".", percent: percent,
                   fraction: percent == nil ? nil : progress.fraction, actions: [.stopWaiting])
    }

    private static func final(_ phase: Phase) -> Row {
        let headline = word("headline.\(phase.rawValue)")
        let detail = word("detail.\(phase.rawValue)")
        let tone: Tone
        let actions: [Action]
        switch phase {
        case .ready: tone = .ready; actions = [.playNow, .dismiss]
        case .failed: tone = .problem; actions = [.dismiss]
        default: tone = .info; actions = [.dismiss]
        }
        return Row(phase: phase, tone: tone, headline: headline, detail: detail, spoken: headline + ". " + detail,
                   percent: nil, fraction: nil, actions: actions)
    }
}

// MARK: - One explicit play's wait

/// The wait a detail screen holds for one explicit NZB play. It begins only when the account has TorBox, so a wait can
/// never send anything to TorBox on its own: the resolver still needs the viewer's explicit play to create a job.
/// Every call checks the board still holds this wait, so an older play never clears or stops a newer wait for the
/// same release.
@MainActor struct TorBoxUsenetWaitTicket {
    let key: String
    let owner: String
    let wait: TorBoxUsenetWait
    let board: TorBoxUsenetWaitBoard

    static func begin(key: String?, owner: String, torBoxConfigured: Bool,
                      board: TorBoxUsenetWaitBoard = .shared) -> TorBoxUsenetWaitTicket? {
        guard torBoxConfigured, let key else { return nil }
        return TorBoxUsenetWaitTicket(key: key, owner: owner, wait: board.begin(key, owner: owner), board: board)
    }

    /// The viewer stopped this wait (Stop waiting, or leaving the page): the row already says so, so the screen
    /// shows no error.
    var stoppedByViewer: Bool {
        board.holds(key, token: wait.token) && board.status(key, owner: owner) == .stopped
    }

    /// Back, or any other way off the page: stop waiting. TorBox keeps the job, and a ready offer stays.
    func leavePage() {
        guard board.holds(key, token: wait.token) else { return }
        board.stop(key, owner: owner)
    }

    /// The play started: the row goes back to a plain source row.
    func played() {
        guard board.holds(key, token: wait.token) else { return }
        board.clear(key, owner: owner)
    }

    func isSame(as other: TorBoxUsenetWaitTicket?) -> Bool { other?.wait.token === wait.token }
}

/// The TorBox waits one detail page began, so leaving that page stops exactly those and no other page's.
@MainActor struct TorBoxUsenetWaitPage {
    private(set) var tickets: [String: TorBoxUsenetWaitTicket] = [:]

    init() {}

    /// An explicit NZB play: begins its wait when the account has TorBox, else returns nil and the play keeps the
    /// short bounded check.
    mutating func begin(key: String?, owner: String, torBoxConfigured: Bool,
                        board: TorBoxUsenetWaitBoard = .shared) -> TorBoxUsenetWaitTicket? {
        guard let ticket = TorBoxUsenetWaitTicket.begin(key: key, owner: owner, torBoxConfigured: torBoxConfigured,
                                                        board: board) else { return nil }
        tickets[ticket.key] = ticket
        return ticket
    }

    /// True while this page's play for the release is still resolving: the row shows the wait, so a second tap on
    /// it adds nothing.
    func isWaiting(key: String?) -> Bool {
        key.map { tickets[$0] != nil } ?? false
    }

    /// The play's resolve returned: this page no longer needs to stop it. A final word stays on the row.
    mutating func finished(_ ticket: TorBoxUsenetWaitTicket?) {
        guard let ticket, ticket.isSame(as: tickets[ticket.key]) else { return }
        tickets[ticket.key] = nil
    }

    /// Back, or any other way off the page: stop every wait this page began. TorBox keeps the jobs.
    mutating func leave() {
        tickets.values.forEach { $0.leavePage() }
        tickets = [:]
    }
}
