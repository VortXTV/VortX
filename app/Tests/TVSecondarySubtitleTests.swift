import Foundation

@MainActor final class RecordingPlayer {
    var activeLoadToken: Int? = 1
    var supportsSecondarySubtitles = true
    var primarySubtitleID = 2
    var secondarySubtitleID = -1
    var alignedExternalSubtitle: Int?
    var ids: [Int] = []
    var live: [MPVTrack] = []
    func audioAndSubtitleTracks() -> (audio: [MPVTrack], subtitles: [MPVTrack]) { ([], live) }
    func setSecondarySubtitleTrack(_ id: Int) { ids.append(id); secondarySubtitleID = id }
}

struct TestOwner: Equatable {
    var id = 1
    func stillOwnsCurrentContext(core: Int) -> Bool { id == core }
}

@MainActor struct SubtitleFixture {
    struct OptionRow {
        let accessibilityID: String
        let label: String
        var detail: String = ""
        var isSelected = false
        var action: () -> Void
    }
    enum PanelKind { case secondarySubtitles }
    @MainActor final class State {
        var player: RecordingPlayer? = RecordingPlayer()
        var playbackSessionID = "current"
        var core = 1
        var owner = TestOwner()
        var switching = false, left = false, failed = false, uncommitted = false
        var loading: String?
        var alignment: Int?
        var reapply: Int?
        var panel: PanelKind?
        var cancelled = 0, refreshed = 0, held = 0
        var tracks: [MPVTrack] = []
    }
    let coordinator = State()
    var playbackMutationTarget: TestOwner { coordinator.owner }
    var playbackSessionID: String { coordinator.playbackSessionID }
    var core: Int { coordinator.core }
    var switchingEpisode: Bool { coordinator.switching }
    var leftPlayback: Bool { coordinator.left }
    var loadFailed: Bool { coordinator.failed }
    var hasUncommittedIssuedMedia: Bool { coordinator.uncommitted }
    var subtitleLoadingURL: String? { coordinator.loading }
    var subtitleAlignmentPresentation: Int? { coordinator.alignment }
    var pendingSubtitleReapply: Int? { coordinator.reapply }
    var subtitleTracks: [MPVTrack] { coordinator.tracks }
    func openPanel(_ panel: PanelKind) { coordinator.panel = panel }
    func invalidateSubtitleAlignmentPresentation() { coordinator.cancelled += 1 }
    func refreshTracksSoon() { coordinator.refreshed += 1 }
    func suppressRapidBufferingRecovery(reason: String) { coordinator.held += 1 }
    func langName(_ code: String) -> String { code }
}

@main struct TVSecondarySubtitleTests {
    @MainActor static func main() throws {
        var checks = 0
        func check(_ value: Bool, _ reason: String) {
            guard value else { fatalError(reason) }
            checks += 1
        }
        func sub(_ id: Int, _ lang: String = "en", selected: Bool = false) -> MPVTrack {
            MPVTrack(id: id, type: "sub", title: "SDH", lang: lang, selected: selected)
        }
        let fixture = SubtitleFixture(), state = fixture.coordinator
        let player = state.player!
        func tracks(_ rows: [MPVTrack]) { state.tracks = rows; player.live = rows }
        func menu() -> [SubtitleFixture.OptionRow] { fixture.secondarySubtitleRows(forMenu: true) }
        func rows() -> [SubtitleFixture.OptionRow] { fixture.secondarySubtitleRows(forMenu: false) }
        let en = sub(1), fr = sub(2, "fr", selected: true)
        var forced = sub(3)
        forced.forced = true
        var unsupported = sub(4)
        unsupported.unavailableReason = "Unsupported"
        check(menu().isEmpty, "no tracks")
        tracks([fr, unsupported])
        check(menu().isEmpty, "one usable track")
        tracks([en, en, fr])
        check(menu().isEmpty, "a duplicate ID is ambiguous")
        tracks([en, fr, forced, unsupported])
        player.supportsSecondarySubtitles = false
        check(menu().isEmpty && rows().isEmpty, "single-track engine")
        check(fixture.primarySubtitleTrack == fr, "single-track engine uses selected")
        player.supportsSecondarySubtitles = true
        player.activeLoadToken = nil
        check(menu().isEmpty, "no live media")
        player.activeLoadToken = 1
        let privateFile = MPVTrack(id: 5, type: "sub", title: "https://example.invalid/?token=private",
                                   lang: "https://example.invalid/file", selected: false, isAddedSubtitle: true)
        tracks([fr, privateFile])
        check(!rows().last!.label.lowercased().contains("example.invalid"), "the second track hides file addresses")
        tracks([en, fr, forced, unsupported])
        check(menu().first?.accessibilityID == "subtitles.secondary", "menu has a stable identity")
        menu().first?.action()
        check(state.panel == .secondarySubtitles, "Select opens the second track list")
        let options = rows()
        check(options.count == 3 && options[0].isSelected, "Off plus two tracks, no primary or unavailable")
        check(Set(options.map(\.accessibilityID)).count == 3, "same-label tracks have distinct focus identities")
        check(options[1].label != options[2].label || options[1].detail != options[2].detail,
              "the viewer can distinguish duplicate names")
        options[2].action()
        check(player.ids == [3] && rows()[2].isSelected, "forced track is selectable")
        check(state.refreshed == 1 && state.cancelled == 1 && state.held == 1, "reconcile one change")
        rows()[2].action()
        check(player.ids == [3], "pressing the active track does not cause a demux seek")
        tracks([sub(1, selected: true), fr])
        player.secondarySubtitleID = 1
        check(fixture.primarySubtitleTrack == fr, "secondary comes first in mpv's list")
        player.primarySubtitleID = -1
        check(fixture.primarySubtitleTrack == nil, "primary Off stays Off")
        tracks([en])
        check(menu().count == 1 && rows().first?.isSelected == false, "keep Off if the list shrinks")
        rows().first?.action()
        check(player.ids == [3, -1] && menu().isEmpty, "Off clears only the second track")
        player.primarySubtitleID = 2
        tracks([en, fr])
        rows()[0].action()
        check(player.ids == [3, -1], "Off is idempotent")
        tracks([en, fr, forced])
        player.secondarySubtitleID = 3
        let staleChoice = rows()[1]
        let staleOff = rows()[0]
        let staleMenu = menu()[0]
        state.panel = nil
        func reject(_ name: String, _ change: () -> Void, _ reset: () -> Void) {
            change()
            staleChoice.action()
            check(player.ids.count == 2 && state.cancelled == 2 && state.held == 2, name)
            reset()
        }
        reject("became the primary", { player.primarySubtitleID = 1 }, { player.primarySubtitleID = 2 })
        reject("same ID, new language", { player.live = [sub(1, "es"), fr] }, { player.live = state.tracks })
        reject("stale track", { player.live = [fr] }, { player.live = state.tracks })
        reject("ambiguous ID", { player.live.append(en) }, { player.live = state.tracks })
        reject("became unavailable", { player.live[0].unavailableReason = "Gone" }, { player.live = state.tracks })
        reject("engine demoted", { player.supportsSecondarySubtitles = false }, { player.supportsSecondarySubtitles = true })
        reject("switched profile", { state.core = 2 }, { state.core = 1 })
        reject("new owner", { state.owner.id = 2; state.core = 2 }, { state.owner.id = 1; state.core = 1 })
        reject("new session", { state.playbackSessionID = "next" }, { state.playbackSessionID = "current" })
        reject("new load", { player.activeLoadToken = 2; staleOff.action(); staleMenu.action() },
               { player.activeLoadToken = 1 })
        check(state.panel == nil, "old menu cannot open for a new load")
        reject("in transition", { state.switching = true }, { state.switching = false })
        reject("uncommitted load", { state.uncommitted = true }, { state.uncommitted = false })
        reject("load failed", { state.failed = true }, { state.failed = false })
        reject("exit", { state.left = true }, { state.left = false })
        reject("do not retire a pending primary", {
            state.loading = "primary"
            staleOff.action()
        }, { state.loading = nil })
        reject("do not cancel primary alignment", {
            state.alignment = 3
            staleOff.action()
        }, { state.alignment = nil })
        reject("restoring the primary after an engine switch", {
            state.reapply = 4
            staleMenu.action()
        }, { state.reapply = nil })
        check(state.panel == nil && menu().count == 1, "available again after the primary is ready")
        state.reapply = 5
        check(menu().count == 1, "an unavailable restore target does not permanently hide the menu")
        state.reapply = nil
        reject("do not retire an aligned primary", {
            player.alignedExternalSubtitle = 1
            check(menu().isEmpty, "wait for primary retirement")
        }, { player.alignedExternalSubtitle = nil })
        let replacement = RecordingPlayer()
        replacement.live = player.live
        reject("new engine", { state.player = replacement }, { state.player = player })
        check(replacement.ids.isEmpty, "replacement engine is untouched")
        player.live.reverse()
        staleChoice.action()
        check(player.ids.last == 1 && player.ids.count == 3, "reordered rows retain their identity")
        let other = SubtitleFixture()
        let priorPlayer = { [weak player = other.coordinator.player] in player }
        other.coordinator.tracks = state.tracks
        let oldOptions = other.secondarySubtitleRows(forMenu: false)
        other.coordinator.player = nil
        check(priorPlayer() == nil && !oldOptions.isEmpty, "stale rows must not hold the previous decoder")
        for choice: SubtitleChoice? in [.off, .embedded(lang: "fr", title: "SDH"), nil] {
            let result = fixture.acceptedRetry(choice)
            check(result.0 == choice && result.1 == (choice != nil),
                  "an accepted retry must restore exactly the explicit primary choice")
        }
        let late = SubtitleChoice.embedded(lang: "fr", title: "SDH")
        check(fixture.acceptedRetry(nil, pending: late).0 == late,
              "another retry before the track arrives cannot turn the pending language into Off")
        let tv = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        for text in ["accessibilityID: \"subtitles.secondary\"", "invokingPanelRow = rows[optionRow].accessibilityID",
                     "openPanel(previous.page, preferredAccessibilityID: previous.row)",
                     "rows += secondarySubtitleRows(forMenu: true)", "return secondarySubtitleRows(forMenu: false)",
                     "if kind == .subtitles, preferredAccessibilityID == nil"] {
            check(tv.contains(text), text)
        }
        let capture = tv.components(separatedBy: "private func captureSubtitleChoice()").last?
            .components(separatedBy: "\n    }").first ?? ""
        check(capture.contains("let primary = primarySubtitleTrack") && capture.contains("guard let sel = primary else"),
              "recovery uses the primary track, never the secondary")
        let prefix = capture.components(separatedBy: "let primary = primarySubtitleTrack").first ?? ""
        check(prefix.contains("if transferredSubtitle?.selected(on: coordinator.player) == true { return .off }"),
              "recovery never rematches a private companion as embedded or external")
        for function in ["selectShareCaption", "selectPrimarySubtitleTrack", "selectPrimaryPooledSubtitle", "selectAddonSubtitle"] {
            let body = tv.components(separatedBy: "private func " + function + "(").last?
                .components(separatedBy: "\n    }").first ?? ""
            check(body.components(separatedBy: "userPickedSubtitle = true").last?
                .contains("pendingSubtitleReapply = nil") == true, "a new pick replaces retry intent in " + function)
        }
        print("PASS \(checks) Apple TV second subtitle checks")
    }
}
