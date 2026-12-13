import Foundation

// Replays the shared TorBox wait row vectors (scripts/tests/fixtures/torbox-wait-row-vectors.json) against the Apple
// presentation, then checks the ticket a detail screen holds for one explicit NZB play. The Android twin replays the
// same file, so every app shows and says the same words. No app, network, account or saved data.
@main @MainActor enum TorBoxUsenetWaitPresentationTests {
    static var failures = 0
    static var passes = 0

    static func check(_ condition: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
        if condition { passes += 1; print("PASS \(label)") } else {
            failures += 1
            let extra = detail()
            print("FAIL \(label)\(extra.isEmpty ? "" : ": \(extra)")")
        }
    }

    static func main() async {
        let path = CommandLine.arguments.dropFirst().first ?? "scripts/tests/fixtures/torbox-wait-row-vectors.json"
        guard let data = FileManager.default.contents(atPath: path),
              let vectors = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            print("FAIL the vectors file could not be read at \(path)"); exit(1)
        }
        check(vectors["schema"] as? String == "vortx.torbox-wait-row.vectors", "the vectors file is the one this twin reads")
        copy(vectors)
        rows(vectors)
        announcements(vectors)
        news(vectors)
        keys(vectors)
        actionWords()
        tickets()
        ownProviderPlayback()
        pendingPlayback()
        rowCarriesMessage()
        desk()
        print("RESULT \(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - Shared vectors

    static func copy(_ vectors: [String: Any]) {
        let shared = vectors["copy"] as? [String: String] ?? [:]
        let ours = TorBoxUsenetWaitPresentation.copy
        let differing = shared.keys.filter { id in ours[id].map { $0 != shared[id] } ?? false }.sorted()
        check(shared == ours, "the viewer copy matches the shared file word for word",
              "missing \(Set(shared.keys).subtracting(ours.keys).sorted()) extra \(Set(ours.keys).subtracting(shared.keys).sorted()) differing \(differing)")
        let all = shared.values.joined(separator: " ")
        check(!all.contains("\u{2014}") && !all.contains("\u{2013}"), "the copy has no em or en dashes")
    }

    static func rows(_ vectors: [String: Any]) {
        for vector in vectors["rows"] as? [[String: Any]] ?? [] {
            let id = vector["id"] as? String ?? "?"
            guard let status = status(vector["status"]), let expect = vector["expect"] as? [String: Any] else {
                check(false, "row \(id) parses"); continue
            }
            let row = TorBoxUsenetWaitPresentation.row(status)
            check(row.phase.rawValue == expect["phase"] as? String, "row \(id): phase", "\(row.phase)")
            check(row.tone.rawValue == expect["tone"] as? String, "row \(id): tone", "\(row.tone)")
            check(row.headline == expect["headline"] as? String, "row \(id): headline", row.headline)
            check(row.detail == expect["detail"] as? String, "row \(id): detail", row.detail ?? "nil")
            check(row.spoken == expect["spoken"] as? String, "row \(id): spoken", row.spoken)
            check(row.percent == expect["percent"] as? Int, "row \(id): percent", "\(String(describing: row.percent))")
            check(row.actions.map(\.rawValue) == expect["actions"] as? [String], "row \(id): actions", "\(row.actions)")
            if let percent = row.percent {
                check(row.fraction.map { Int(($0 * 100).rounded(.down)) } == percent, "row \(id): the bar matches the percent")
            }
        }
    }

    static func announcements(_ vectors: [String: Any]) {
        for vector in vectors["announcements"] as? [[String: Any]] ?? [] {
            let id = vector["id"] as? String ?? "?"
            let said = TorBoxUsenetWaitPresentation.announcement(from: status(vector["from"]), to: status(vector["to"]))
            check(said == vector["expect"] as? String, "announcement \(id)", said ?? "nil")
        }
    }

    static func news(_ vectors: [String: Any]) {
        for vector in vectors["news"] as? [[String: Any]] ?? [] {
            let id = vector["id"] as? String ?? "?"
            var said: [String: TorBoxUsenetWaitPresentation.Phase]?
            for (index, step) in (vector["steps"] as? [[String: Any]] ?? []).enumerated() {
                let raw = step["statuses"] as? [String: Any] ?? [:]
                let statuses = raw.compactMapValues { status($0) }
                check(statuses.count == raw.count, "news \(id), step \(index + 1) parses")
                let news = TorBoxUsenetWaitPresentation.news(said: said, statuses: statuses,
                                                             starting: Set(step["starting"] as? [String] ?? []))
                said = news.said
                check(news.lines == step["expect"] as? [String], "news \(id), step \(index + 1)", "\(news.lines)")
            }
        }
    }

    static func keys(_ vectors: [String: Any]) {
        for vector in vectors["keys"] as? [[String: Any]] ?? [] {
            let id = vector["id"] as? String ?? "?"
            let key = TorBoxUsenetWaitPresentation.key(usenetURLs: vector["urls"] as? [String] ?? [],
                                                       knownHash: vector["knownHash"] as? String)
            check(key == vector["expect"] as? String, "key \(id)", key ?? "nil")
        }
    }

    static func status(_ raw: Any?) -> TorBoxUsenetWaitBoard.Status? {
        guard let raw = raw as? [String: Any], let kind = raw["kind"] as? String else { return nil }
        let progress = (raw["stage"] as? String).flatMap(TorBoxUsenetProgress.Stage.init(rawValue:)).map {
            TorBoxUsenetProgress(stage: $0, fraction: (raw["fraction"] as? NSNumber)?.doubleValue,
                                 secondsRemaining: (raw["seconds"] as? NSNumber)?.intValue)
        }
        switch kind {
        case "waiting": return .waiting(progress)
        case "ready": return .ready
        case "stillPreparing": return .stillPreparing(progress)
        case "stopped": return .stopped
        case "failed": return .failed
        default: return nil
        }
    }

    // MARK: - Actions

    static func actionWords() {
        let copy = TorBoxUsenetWaitPresentation.copy
        for action in TorBoxUsenetWaitPresentation.Action.allCases {
            check(action.label == copy["action.\(action.rawValue)"], "\(action) is labelled from the shared copy")
            check(action.hint == copy["hint.\(action.rawValue)"], "\(action) is hinted from the shared copy")
        }
    }

    // MARK: - Ticket

    static func tickets() {
        let owner = "owner-a"
        let key = "fixture-release"

        let none = TorBoxUsenetWaitTicket.begin(key: key, owner: owner, torBoxConfigured: false, board: TorBoxUsenetWaitBoard())
        check(none == nil, "without TorBox an explicit play gets no wait, so nothing can reach TorBox through one")
        check(TorBoxUsenetWaitTicket.begin(key: nil, owner: owner, torBoxConfigured: true, board: TorBoxUsenetWaitBoard()) == nil,
              "a row with no NZB link gets no wait")

        let board = TorBoxUsenetWaitBoard()
        guard let ticket = TorBoxUsenetWaitTicket.begin(key: key, owner: owner, torBoxConfigured: true, board: board) else {
            check(false, "an explicit NZB play with TorBox begins a wait"); return
        }
        check(board.status(key, owner: owner) == .waiting(nil), "the row shows the wait at once")
        check(!ticket.stoppedByViewer, "a running wait was not stopped by the viewer")
        ticket.leavePage()
        check(board.status(key, owner: owner) == .stopped, "leaving the page stops the wait and says so on the row")
        check(ticket.wait.token.isStopped, "leaving the page stops the looks")
        check(ticket.stoppedByViewer, "the screen knows the viewer stopped it, so it shows no error")
        ticket.leavePage()
        check(board.status(key, owner: owner) == .stopped, "leaving twice changes nothing")

        let readyBoard = TorBoxUsenetWaitBoard()
        guard let ready = TorBoxUsenetWaitTicket.begin(key: key, owner: owner, torBoxConfigured: true, board: readyBoard) else {
            check(false, "a second wait begins"); return
        }
        readyBoard.apply(.ready, key: key, token: ready.wait.token, sequence: 1)
        check(readyBoard.status(key, owner: owner) == .ready, "ready offers to play now")
        ready.leavePage()
        check(readyBoard.status(key, owner: owner) == .ready, "leaving the page keeps the ready offer")
        ready.played()
        check(readyBoard.status(key, owner: owner) == nil, "playing clears the row")

        let replaced = TorBoxUsenetWaitBoard()
        guard let older = TorBoxUsenetWaitTicket.begin(key: key, owner: owner, torBoxConfigured: true, board: replaced),
              let newer = TorBoxUsenetWaitTicket.begin(key: key, owner: owner, torBoxConfigured: true, board: replaced) else {
            check(false, "two waits for one release begin"); return
        }
        older.played()
        check(replaced.status(key, owner: owner) == .waiting(nil), "an older play never clears the newer wait for the same release")
        older.leavePage()
        check(replaced.status(key, owner: owner) == .waiting(nil) && !newer.wait.token.isStopped,
              "an older page leaving never stops the newer wait")
        check(!older.stoppedByViewer, "a replaced wait was not stopped by the viewer")
        newer.leavePage()
        check(newer.stoppedByViewer, "the newer wait stops on its own page leaving")

        let accounts = TorBoxUsenetWaitBoard()
        _ = TorBoxUsenetWaitTicket.begin(key: "one", owner: owner, torBoxConfigured: true, board: accounts)
        _ = TorBoxUsenetWaitTicket.begin(key: "two", owner: owner, torBoxConfigured: true, board: accounts)
        check(accounts.statuses(owner: owner) == ["one": .waiting(nil), "two": .waiting(nil)],
              "the announcer sees every row of the account")
        check(accounts.statuses(owner: "owner-b").isEmpty, "another account sees none of them")
        pages(owner: owner)
    }

    static func pages(owner: String) {
        let board = TorBoxUsenetWaitBoard()
        var first = TorBoxUsenetWaitPage()
        var second = TorBoxUsenetWaitPage()
        check(first.begin(key: "a", owner: owner, torBoxConfigured: false, board: board) == nil && first.tickets.isEmpty,
              "a page without TorBox begins no wait")
        let a = first.begin(key: "a", owner: owner, torBoxConfigured: true, board: board)
        _ = first.begin(key: "b", owner: owner, torBoxConfigured: true, board: board)
        _ = second.begin(key: "c", owner: owner, torBoxConfigured: true, board: board)
        check(first.isWaiting(key: "a") && !second.isWaiting(key: "a") && !first.isWaiting(key: nil),
              "a page knows which of its rows are still resolving")
        first.finished(a)
        check(first.tickets.keys.sorted() == ["b"], "a resolve that returned leaves the page's list")
        check(!first.isWaiting(key: "a"), "a row whose resolve returned can be played again")
        board.apply(.ready, key: "a", token: a!.wait.token, sequence: 1)
        first.leave()
        check(board.status("a", owner: owner) == .ready, "leaving keeps a ready offer")
        check(board.status("b", owner: owner) == .stopped, "leaving stops the page's running wait")
        check(board.status("c", owner: owner) == .waiting(nil), "leaving never stops another page's wait")
        check(first.tickets.isEmpty, "a page that left holds nothing")
        let older = second.begin(key: "c", owner: owner, torBoxConfigured: true, board: board)
        let newer = second.begin(key: "c", owner: owner, torBoxConfigured: true, board: board)
        second.finished(older)
        check(second.tickets["c"]?.isSame(as: newer) == true, "an older resolve returning keeps the newer wait")
    }

    static func ownProviderPlayback() {
        let board = TorBoxUsenetWaitBoard()
        let owner = "owner-a"
        let key = "fixture-release"
        let wait = board.begin(key, owner: owner)
        board.apply(.ended, key: key, token: wait.token, sequence: 1)
        check(!wait.token.isStopped && !board.holds(key, token: wait.token),
              "ending a wait without a TorBox verdict removes its row without cancelling the resolver's answer")

        var page = TorBoxUsenetWaitPage(announcements: TorBoxUsenetWaitAnnouncements())
        for endedFirst in [true, false] {
            let ticket = page.begin(key: key, owner: owner, torBoxConfigured: true, board: board)!
            let token = ticket.wait.token
            if endedFirst { board.apply(.ended, key: key, token: token, sequence: 1) }
            var plays = 0
            var releases = 0
            if page.permitsPlayback(ticket, owner: owner) {
                ticket.played()
                plays += 1
            } else {
                releases += 1
            }
            page.finished(ticket)
            if !endedFirst { board.apply(.ended, key: key, token: token, sequence: 1) }
            check(plays == 1 && releases == 0 && !token.isStopped && !board.holds(key, token: token),
                  "a successful own-provider answer transfers once with no release, endedFirst=\(endedFirst)")
        }
    }

    /// The resolver succeeded, then the screen suspended for resume lookup. Interleave Stop, Back, an account
    /// change or a new tap before the screen can use the answer, including after the final row update.
    static func pendingPlayback() {
        let owner = "owner-a"
        let key = "fixture-release"
        enum Change: CaseIterable { case stop, back, clear, otherOwner, replace, replaceOnAnotherPage }
        for update in [TorBoxUsenetWait.Update.ended, .ready] {
            for change in Change.allCases {
                let board = TorBoxUsenetWaitBoard()
                let desk = TorBoxUsenetWaitAnnouncements()
                var page = TorBoxUsenetWaitPage(announcements: desk)
                var other = TorBoxUsenetWaitPage(announcements: desk)
                let ticket = page.begin(key: key, owner: owner, torBoxConfigured: true, board: board)!
                let token = ticket.wait.token
                board.apply(update, key: key, token: token, sequence: 1)
                check(page.permitsPlayback(ticket, owner: owner), "the original ticket can start after \(update)")
                var currentOwner = owner
                var newer: TorBoxUsenetWaitTicket?
                switch change {
                case .stop: board.stop(key, owner: owner)
                case .back: page.leave()
                case .clear: board.clearAll()
                case .otherOwner: currentOwner = "owner-b"
                case .replace: newer = page.begin(key: key, owner: owner, torBoxConfigured: true, board: board)
                case .replaceOnAnotherPage: newer = other.begin(key: key, owner: owner, torBoxConfigured: true, board: board)
                }
                var plays = 0
                var releases = 0
                if page.permitsPlayback(ticket, owner: currentOwner) {
                    ticket.played()
                    plays += 1
                } else {
                    releases += 1
                }
                page.finished(ticket)
                check(plays == 0 && releases == 1, "\(change) after \(update) rejects and releases the answer once")
                if let newer {
                    check(board.holds(key, token: newer.wait.token) && !newer.wait.token.isStopped &&
                          board.status(key, owner: owner) == .waiting(nil), "a late return never clears a newer wait")
                } else if update == .ready && change == .back {
                    check(board.status(key, owner: owner) == .ready, "Back during resume lookup keeps the ready offer")
                } else if update == .ended {
                    check(!board.holds(key, token: token), "a settled play leaves no invisible wait")
                }
                page.leave()
                other.leave()
                check(desk.startingKeys.isEmpty, "VoiceOver holds no abandoned plays")
            }
        }
    }

    // MARK: - The announcement desk

    /// Every page watching this device's waits shares one desk: a pushed episode page and the series page under it
    /// say each stage once between them, and Ready waits for the tapped play that waited to return.
    static func desk() {
        let owner = "owner-a"
        let ready = TorBoxUsenetWaitPresentation.announcement(for: .ready)
        let board = TorBoxUsenetWaitBoard()
        let desk = TorBoxUsenetWaitAnnouncements()
        var page = TorBoxUsenetWaitPage(announcements: desk)
        desk.attach(board.statuses(owner: owner))
        desk.attach(board.statuses(owner: owner))
        guard let played = page.begin(key: "r", owner: owner, torBoxConfigured: true, board: board) else {
            check(false, "a tapped NZB play with TorBox begins a wait"); return
        }
        check(desk.startingKeys == ["r"], "a tapped play that waits is starting until it returns")
        let first = desk.news(board.statuses(owner: owner))
        let second = desk.news(board.statuses(owner: owner))
        check(first == "Getting this NZB ready." && second == nil, "two pages watching say each stage once",
              "\(String(describing: first)) then \(String(describing: second))")
        board.apply(.ready, key: "r", token: played.wait.token, sequence: 1)
        check(desk.news(board.statuses(owner: owner)) == nil, "ready is held while the play that waited starts")
        played.played()
        page.finished(played)
        check(desk.startingKeys.isEmpty, "a play that returned is no longer starting")
        check(desk.news(board.statuses(owner: owner)) == nil, "a play that started clears the row without a word")

        guard let kept = page.begin(key: "r", owner: owner, torBoxConfigured: true, board: board) else {
            check(false, "a second wait begins"); return
        }
        _ = desk.news(board.statuses(owner: owner))
        board.apply(.ready, key: "r", token: kept.wait.token, sequence: 1)
        check(desk.news(board.statuses(owner: owner)) == nil, "the second ready is held too")
        page.finished(kept)
        check(desk.news(board.statuses(owner: owner)) == ready, "an offer that outlives its play is said")
        check(desk.news(board.statuses(owner: owner)) == nil, "and said once")

        var other = TorBoxUsenetWaitPage(announcements: desk)
        _ = other.begin(key: "x", owner: owner, torBoxConfigured: true, board: board)
        _ = other.begin(key: "x", owner: owner, torBoxConfigured: true, board: board)
        check(desk.starting.count == 1, "a newer tap on the same release settles the older play")
        other.leave()
        check(desk.startingKeys.isEmpty, "leaving a page settles every play it began")

        let quiet = TorBoxUsenetWaitBoard()
        let opening = TorBoxUsenetWaitAnnouncements()
        TorBoxUsenetWaitTicket.begin(key: "q", owner: owner, torBoxConfigured: true, board: quiet)?.leavePage()
        opening.attach(quiet.statuses(owner: owner))
        check(opening.news(quiet.statuses(owner: owner)) == nil, "the first page to open says nothing already showing")
        _ = TorBoxUsenetWaitTicket.begin(key: "q2", owner: owner, torBoxConfigured: true, board: quiet)
        opening.attach(quiet.statuses(owner: owner))
        check(opening.news(quiet.statuses(owner: owner)) == "Getting this NZB ready.",
              "a second page opening never swallows a stage the first page has not said yet")
        opening.detach()
        opening.detach()
        opening.attach(quiet.statuses(owner: owner))
        check(opening.news(quiet.statuses(owner: owner)) == nil, "a page opening after every page left starts afresh")
    }

    // MARK: - The message a failed play would show

    static func rowCarriesMessage() {
        check(TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWait.stoppedMessage, waited: true),
              "a viewer who stopped waiting sees the row, not an error")
        check(TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWait.stoppedBeforeJobMessage, waited: true),
              "stopping before TorBox held a job shows the row, not an error")
        check(TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWait.stillPreparingMessage, waited: true),
              "the wait limit shows on the row, not as an error")
        check(!TorBoxUsenetWaitPresentation.rowCarries("This NZB source could not be started.", waited: true),
              "a real failure still shows its message")
        check(!TorBoxUsenetWaitPresentation.rowCarries(TorBoxUsenetWait.stillPreparingMessage, waited: false),
              "a play that never waited has no row, so it shows its message")
    }
}
