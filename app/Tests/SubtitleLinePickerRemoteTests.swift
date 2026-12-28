// "Match a line I heard" on Apple TV (design S3): the Siri Remote and VoiceOver in the line picker, and the search
// typed on the system keyboard. The first groups drive the real SubtitleLinePickerRemote over the real picker
// (app/SourcesShared/SubtitleTimingTools.swift); the last is a source contract of the Apple TV player, which has no
// unit-test bundle, with hostile in-memory mutants.
//
// Run by scripts/test-subtitle-timing-surface.sh. No app build, simulator, device, engine or network.

import Foundation

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ condition: Bool, _ name: String) {
    checks += 1
    if condition { return }
    failures += 1
    print("FAIL  \(name)")
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (group)")
}

private typealias Remote = SubtitleLinePickerRemote
private typealias C = SubtitleTimingContract

@MainActor private func comparingOneLine() {
    var silent = SubtitleLinePicker(tool: SubtitleLineTool(opened: .paused, positionMs: 250))
    silent.listArrived(SubtitleLineList(subtitleKey: "a", handSeconds: 0, words: [" \t "]))
    _ = silent.compare(0)
    check(silent.comparison == nil, "an empty line cannot offer a timing comparison")
    var picker = Fixture.listed()
    _ = picker.compare(3)
    guard let preview = picker.comparison else { check(false, "comparison opened"); return }
    check(!Remote.canSearch(picker) && Remote.searchHint(picker) == nil,
          "a comparison does not open the search keyboard")
    let buttons = Remote.elements(picker).filter { $0.role == .button }
    check(buttons.count == 2 && buttons.first?.selected == true,
          "VoiceOver offers Cancel first, then Apply")
    check(Remote.elements(picker).contains { $0.label == preview.text } &&
          Remote.elements(picker).contains { $0.label == preview.currentText } &&
          Remote.elements(picker).contains { $0.label == preview.adjustedText },
          "VoiceOver reads the same line and both timestamps")
    guard let first = buttons.first, let last = buttons.last else { return }
    check(Remote.focusedElement(picker) == first.id && Remote.action(for: .select, in: picker) ==
          .finishComparison(preview.id, false), "a repeated select cannot silently change timing")
    check(Remote.action(for: .right, in: picker) == .focusComparison(preview.id, true) &&
          Remote.focus(last.id, in: picker) == .focusComparison(preview.id, true), "right and VoiceOver reach Apply")
    picker.focusComparison(preview.id, apply: true)
    check(Remote.action(for: .select, in: picker) == .finishComparison(preview.id, true) &&
          Remote.activate(last.id, in: picker) == .finishComparison(preview.id, true), "both controls apply the same choice")
    check(Remote.action(for: .back, in: picker) == .finishComparison(preview.id, false), "Back always keeps current timing")
    picker.cancelComparison(preview.id)
    _ = picker.compare(3)
    check(Remote.activate(last.id, in: picker) == .none, "a stale VoiceOver action is inert after reopening")
}

private enum Fixture {
    static let words = ["Where are you going?", "Don\u{2019}t go to the caf\u{E9}.", "Fine.", "Go on then.", "Stay here.",
                        "I said go!", "Quiet now."]
    static let list = SubtitleLineList(subtitleKey: "addon:a", handSeconds: 0, words: words)

    /// Paused at the fifth line, so the viewer's own line is 4 and every line is shown.
    static func listed() -> SubtitleLinePicker {
        var picker = SubtitleLinePicker(tool: SubtitleLineTool(opened: .paused, positionMs: 40_250))
        picker.listArrived(list)
        return picker
    }

    static func waiting() -> SubtitleLinePicker {
        var picker = SubtitleLinePicker(tool: SubtitleLineTool(opened: .playing, positionMs: 40_250))
        picker.listArrived(list)
        return picker
    }

    static func loading() -> SubtitleLinePicker {
        SubtitleLinePicker(tool: SubtitleLineTool(opened: .paused, positionMs: 40_250))
    }

    static func searching(_ words: String) -> SubtitleLinePicker {
        var picker = listed()
        picker.search(words)
        return picker
    }
}

private extension SubtitleLineList {
    init(subtitleKey: String, handSeconds: Double, words: [String]) {
        self.init(subtitleKey: subtitleKey, cues: words.enumerated().map { index, text in
            SubtitleTimedCue(startMs: Int64(index) * 10_000, endMs: Int64(index) * 10_000 + 2000, text: text)
        }, handSeconds: handSeconds)
    }
}

// MARK: - The Siri Remote

/// Up and Down move through the lines, Select picks the line in focus (or pauses while the picker waits for a
/// pause), play and pause is the tool's own pause, Left types a search once lines are listed, and Back clears a
/// search before it closes the picker, so the viewer is never thrown out of a search they typed.
@MainActor private func theRemoteMovesPicksSearchesAndGoesBack() {
    let listed = Fixture.listed()
    check(listed.focus == 4 && listed.query.isEmpty, "fixture: the viewer's line is in focus with no search")
    check(Remote.action(for: .up, in: listed) == .moveFocus(-1), "Up moves to the line before")
    check(Remote.action(for: .down, in: listed) == .moveFocus(1), "Down moves to the line after")
    check(Remote.action(for: .select, in: listed) == .pick(4), "Select picks the line in focus")
    check(Remote.action(for: .playPause, in: listed) == .playPause, "play and pause is the tool's own pause")
    check(Remote.action(for: .left, in: listed) == .openSearch(""), "Left opens a search on the keyboard")
    check(Remote.action(for: .right, in: listed) == .none, "Right does nothing")
    check(Remote.action(for: .back, in: listed) == .close, "Back with no search closes the picker")

    let searching = Fixture.searching("go")
    check(searching.focus == 3, "fixture: the search focuses the match nearest the viewer's line")
    check(Remote.action(for: .select, in: searching) == .pick(3), "Select picks the match in focus")
    check(Remote.action(for: .left, in: searching) == .openSearch("go"),
          "Left opens the keyboard on the words already typed")
    check(Remote.action(for: .back, in: searching) == .clearSearch, "Back first clears the search")

    let unmatched = Fixture.searching("nobody")
    check(Remote.action(for: .select, in: unmatched) == .none, "Select with nothing listed picks nothing")
    check(Remote.action(for: .back, in: unmatched) == .clearSearch, "Back clears a search that matches nothing")
    let blank = Fixture.searching("  ?! ")
    check(Remote.action(for: .back, in: blank) == .clearSearch, "Back clears even words that do not search")

    let waiting = Fixture.waiting()
    check(waiting.waitsForPause, "fixture: the picker waits for a pause")
    check(Remote.action(for: .select, in: waiting) == .playPause, "Select pauses while the picker waits")
    check(Remote.action(for: .playPause, in: waiting) == .playPause, "play and pause pauses while it waits")
    check(Remote.action(for: .left, in: waiting) == .none, "no search before the lines are listed")
    check(Remote.action(for: .back, in: waiting) == .close, "Back closes a waiting picker")
    check(Remote.action(for: .left, in: Fixture.loading()) == .none, "no search while the lines are read")
    check(!Remote.canSearch(waiting) && !Remote.canSearch(Fixture.loading()) && Remote.canSearch(listed)
          && Remote.canSearch(unmatched), "a search can be typed exactly while lines are listed")
}

/// The keyboard's prompt and the hint under the lines are the shared contract's words.
@MainActor private func theSearchSpeaksTheContractsWords() {
    check(Remote.searchPrompt == C.T_LINE_SEARCH.text, "the keyboard asks with the contract's search words")
    check(Remote.searchHint(Fixture.listed()) == C.T_LINE_SEARCH.text, "the hint shows while lines are listed")
    check(Remote.searchHint(Fixture.waiting()) == nil && Remote.searchHint(Fixture.loading()) == nil,
          "no hint before there is anything to search")
}

// MARK: - VoiceOver

/// VoiceOver reads the picker itself, never the Timing page behind it: the question, then (while waiting) the
/// prompt and Pause, or (once listed) the search control, a no-match line, and every listed line with the one in
/// focus selected.
@MainActor private func voiceOverReadsThePickerAndItsSearch() {
    let waiting = Remote.elements(Fixture.waiting())
    check(waiting.map(\.id) == ["line.title", "line.prompt", "line.pause"], "waiting: the question, prompt and Pause")
    check(waiting.first?.label == C.T_LINE_TITLE.text && waiting.first?.role == .heading, "the question is a heading")
    check(waiting[1].label == C.T_LINE_PROMPT.text && waiting[1].role == .text, "the prompt is read only")
    check(waiting[2].label == C.T_LINE_PAUSE.text && waiting[2].role == .button && waiting[2].selected,
          "Pause is the control in focus")
    check(Remote.focusedElement(Fixture.waiting()) == "line.pause", "VoiceOver starts on Pause")

    let loading = Remote.elements(Fixture.loading())
    check(loading.map(\.id) == ["line.title"], "while the lines are read, only the question")

    let listed = Remote.elements(Fixture.listed())
    check(listed.map(\.id) == ["line.title", "line.search"] + (0..<7).map { "line.\($0)" },
          "listed: the question, the search control and every listed line")
    check(listed[1].label == C.T_LINE_SEARCH.text && listed[1].role == .search && listed[1].value == nil,
          "the search control is named by the contract and empty")
    check(listed[2].label == Fixture.words[0] && listed[2].role == .line, "a line is read by its words")
    check(listed.filter(\.selected).map(\.id) == ["line.4"], "only the line in focus is selected")
    check(Remote.focusedElement(Fixture.listed()) == "line.4", "VoiceOver follows the line in focus")

    let searching = Remote.elements(Fixture.searching("go"))
    check(searching.map(\.id) == ["line.title", "line.search", "line.0", "line.1", "line.3", "line.5"],
          "a search lists only its matches")
    check(searching[1].value == "go", "the search control says the words typed")
    check(searching.filter(\.selected).map(\.id) == ["line.3"], "the match in focus is selected")

    let unmatched = Remote.elements(Fixture.searching("nobody"))
    check(unmatched.map(\.id) == ["line.title", "line.search", "line.none"], "no match: the control and a notice")
    check(unmatched[2].label == C.T_LINE_NO_MATCH.text && unmatched[2].role == .text, "the notice is read only")
    check(Remote.focusedElement(Fixture.searching("nobody")) == "line.search",
          "with nothing listed VoiceOver rests on the search control")
}

/// VoiceOver acts through the same actions: activating Pause pauses, the search control opens the keyboard, a
/// line is picked; moving VoiceOver onto a line moves the remote's focus there, through the matches only.
@MainActor private func voiceOverActsThroughTheSameActions() {
    let listed = Fixture.listed()
    check(Remote.activate("line.search", in: listed) == .openSearch(""), "the search control opens the keyboard")
    check(Remote.activate("line.2", in: listed) == .pick(2), "a line is picked")
    check(Remote.activate("line.99", in: listed) == .none, "a line that is not listed is not picked")
    check(Remote.activate("line.title", in: listed) == .none && Remote.activate("line.pause", in: listed) == .none,
          "the heading, and Pause once listed, do nothing")
    check(Remote.activate("line.pause", in: Fixture.waiting()) == .playPause, "Pause pauses while waiting")
    check(Remote.activate("line.search", in: Fixture.waiting()) == .none, "no search while waiting")
    check(Remote.activate("option.timing.line", in: listed) == .none, "a Timing page row behind the picker does nothing")

    check(Remote.focus("line.6", in: listed) == .moveFocus(2), "VoiceOver on a later line moves the focus to it")
    check(Remote.focus("line.1", in: listed) == .moveFocus(-3), "and on an earlier one")
    check(Remote.focus("line.4", in: listed) == .none, "VoiceOver on the line in focus changes nothing")
    let searching = Fixture.searching("go")
    check(Remote.focus("line.5", in: searching) == .moveFocus(1), "under a search the step counts matches only")
    check(Remote.focus("line.0", in: searching) == .moveFocus(-2), "back through the matches")
    check(Remote.focus("line.4", in: searching) == .none, "a line the search hides is never focused")
    check(Remote.focus("line.search", in: searching) == .none, "the search control moves nothing")

    // The step lands where VoiceOver is, through the real picker.
    var moved = searching
    if case .moveFocus(let step) = Remote.focus("line.0", in: moved) { moved.moveFocus(step) }
    check(moved.focus == 0, "the real picker lands on the line VoiceOver reached")
    var plain = listed
    if case .moveFocus(let step) = Remote.focus("line.1", in: plain) { plain.moveFocus(step) }
    check(plain.focus == 1, "and without a search too")
}

// MARK: - Source contract: the Apple TV player

private func source(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

private func containsInOrder(_ value: String, _ needles: [String]) -> Bool {
    var cursor = value.startIndex
    for needle in needles {
        guard let range = value.range(of: needle, range: cursor..<value.endIndex) else { return false }
        cursor = range.upperBound
    }
    return true
}

/// From `marker` to the next declaration at the same indentation (`next`), or the end.
private func section(_ value: String, _ marker: String, next: String = "\n    private ") -> String {
    guard let start = value.range(of: marker) else { return "" }
    let end = value.range(of: next, range: start.upperBound..<value.endIndex)?.lowerBound ?? value.endIndex
    return String(value[start.lowerBound..<end])
}

/// The remote's presses in the picker go through the policy; its search reaches the coordinator only while a
/// picker is open; Back is never wired straight to closing.
private func pressContract(_ tv: String) -> Bool {
    let handler = section(tv, "private func handleLinePickerPress(")
    let perform = section(tv, "private func performLinePickerAction(")
    let typed = section(tv, "private func lineSearchTyped(")
    let ended = section(tv, "private func lineSearchEnded(")
    return containsInOrder(handler, ["guard let picker = timingLinePicker",
                                     "performLinePickerAction(SubtitleLinePickerRemote.action(for: press, in: picker))"])
        && !handler.contains("closeTool(") && !handler.contains("case .menu")
        && containsInOrder(perform, ["case .moveFocus(let step): subtitleTiming.moveLineFocus(step)",
                                     "case .playPause: toggleForLineTool()",
                                     "case .pick(let index): pickTimingLine(index)",
                                     "lineSearchEntry = RemoteCatcher.TextEntry(",
                                     "prompt: SubtitleLinePickerRemote.searchPrompt",
                                     "case .clearSearch: subtitleTiming.searchLines(\"\")",
                                     "case .close:", "lineSearchEntry = nil", "subtitleTiming.closeTool(.line)"])
        && containsInOrder(typed, ["guard timingLinePicker != nil else { return }", "subtitleTiming.searchLines(words)"])
        && containsInOrder(ended, ["if lineSearchEntry?.id == id { lineSearchEntry = nil }"])
        && tv.contains("textEntry: timingLinePicker == nil ? nil : lineSearchEntry,")
        && tv.contains("onTextEntryChange: { lineSearchTyped($0) },")
        && tv.contains("onTextEntryEnd: { lineSearchEnded($0) }")
}

/// The catcher opens the system keyboard from a text field of its own, lets focus leave only while that keyboard
/// is up (and does not pull it back meanwhile), stops a held arrow from repeating into the keyboard it opened,
/// reports every entry's end once (even one that never opened), and takes the keyboard down with it.
private func keyboardContract(_ tv: String) -> Bool {
    let lock = section(tv, "override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {",
                       next: "\n        }\n")
    let update = section(tv, "func updateTextEntry(_ entry: RemoteCatcher.TextEntry?) {", next: "\n        }\n")
    let begin = section(tv, "private func beginTextEntry(_ entry: RemoteCatcher.TextEntry) {", next: "\n        }\n")
    let finish = section(tv, "private func finishTextEntry(", next: "\n        }\n")
    let retire = section(tv, "fileprivate func retireCallbacks() {", next: "\n        }\n")
    let field = section(tv, "private func makeTextEntryField() -> UITextField {", next: "\n        }\n")
    let regrab = section(tv, "override func didUpdateFocus(in context: UIFocusUpdateContext,", next: "\n        }\n")
    return lock.contains("!yieldsFocusToTextEntry, context.nextFocusedItem !== view")
        && containsInOrder(update, ["guard entry?.id != textEntryID else { return }", "closeTextEntry()",
                                    "textEntryID = entry?.id", "textEntryOpen = true", "cancelShortcuts()",
                                    "stopRepeat()", "DispatchQueue.main.async"])
        && regrab.contains("!yieldsFocusToTextEntry, (context.nextFocusedItem as? UIView) !== view")
        && regrab.contains("!self.yieldsFocusToTextEntry, !self.view.isFocused")
        && containsInOrder(begin, ["guard textEntryOpen, textEntryID == entry.id",
                                   "yieldsFocusToTextEntry = true", "becomeFirstResponder()",
                                   "finishTextEntry(entry.id, words: nil)"])
        && containsInOrder(finish, ["guard textEntryOpen", "textEntryOpen = false", "yieldsFocusToTextEntry = false",
                                    "let change = onTextEntryChange", "let end = onTextEntryEnd",
                                    "DispatchQueue.main.async", "end?(id)", "setNeedsFocusUpdate()"])
        && containsInOrder(retire, ["closeTextEntry()", "onTextEntryChange = nil", "onTextEntryEnd = nil"])
        && containsInOrder(field, [".autocorrectionType = .no", ".autocapitalizationType = .none",
                                   ".spellCheckingType = .no", "for: .editingChanged", "for: .editingDidEnd"])
        && tv.contains("vc.updateTextEntry(textEntry)")
}

/// VoiceOver reads the picker through the policy whenever it is open, ahead of the Timing page rows behind it.
private func voiceOverContract(_ tv: String) -> Bool {
    let items = section(tv, "private var remoteAccessibilityItems: [RemoteCatcher.AccessibilityItem] {")
    let focused = section(tv, "private var remoteAccessibilityFocusedID: String? {")
    let focus = section(tv, "private func remoteAccessibilityFocus(_ identity: String) {")
    let activate = section(tv, "private func remoteAccessibilityActivate(_ identity: String) {")
    let picker = "if showOptions, let picker = timingLinePicker {"
    return containsInOrder(items, [picker, "SubtitleLinePickerRemote.elements(picker)", "if showOptions {"])
        && containsInOrder(focused, [picker, "SubtitleLinePickerRemote.focusedElement(picker)", "if showOptions,"])
        && containsInOrder(focus, ["guard remoteAccessibilityItems.contains", picker,
                                   "performLinePickerAction(SubtitleLinePickerRemote.focus(identity, in: picker))",
                                   "identity.hasPrefix(\"option.\")"])
        && containsInOrder(activate, ["guard remoteAccessibilityItems.contains", picker,
                                      "performLinePickerAction(SubtitleLinePickerRemote.activate(identity, in: picker))",
                                      "identity.hasPrefix(\"option.\")"])
        && tv.contains("case .search: traits = .searchField")
}

/// The hint under the lines shows the remote's way into the search, hidden from VoiceOver (which has the control).
private func hintContract(_ tv: String) -> Bool {
    let panel = section(tv, "private var optionsPanel: some View {")
    let hint = section(tv, "private func lineSearchHint(")
    return containsInOrder(panel, ["let hint = SubtitleLinePickerRemote.searchHint(picker)", "SubtitleLinePickerView(",
                                   "if let hint {", "lineSearchHint(hint)"])
        && containsInOrder(hint, ["Image(systemName: \"chevron.left\")", ".accessibilityHidden(true)"])
}

private func tvContract(_ tv: String) -> Bool {
    pressContract(tv) && keyboardContract(tv) && voiceOverContract(tv) && hintContract(tv)
}

@MainActor private func requireRejected(_ name: String, _ original: String, _ old: String, _ new: String) {
    let changed = original.replacingOccurrences(of: old, with: new)
    check(changed != original, "\(name) mutant changed the source")
    check(!tvContract(changed), "\(name) mutant rejected")
}

@MainActor private func theAppleTVPlayerWiresTheSearch() {
    let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let tv = source(app.appendingPathComponent("SourcesTV/TVPlayerView.swift"))
    check(pressContract(tv), "the remote's presses go through the policy and its search reaches the coordinator")
    check(keyboardContract(tv), "the catcher opens the system keyboard and yields focus only while it is up")
    check(voiceOverContract(tv), "VoiceOver reads and acts on the picker, not the page behind it")
    check(hintContract(tv), "the hint shows the way into the search")

    requireRejected("focus-lock-never-yields", tv,
                    "!yieldsFocusToTextEntry, context.nextFocusedItem !== view", "context.nextFocusedItem !== view")
    requireRejected("back-closes-a-search", tv,
                    "SubtitleLinePickerRemote.action(for:", "SubtitleLinePickerRemote.action(ignoringBackFor:")
    requireRejected("words-for-a-closed-picker", tv,
                    "guard timingLinePicker != nil else { return }\n", "")
    requireRejected("entry-end-lost-with-catcher", tv,
                    "let end = onTextEntryEnd", "let end = Optional<(UUID) -> Void>.none")
    requireRejected("voiceover-reads-the-page-behind", tv,
                    "SubtitleLinePickerRemote.elements(picker)", "[]")
    requireRejected("keyboard-corrects-words", tv, ".autocorrectionType = .no", ".autocorrectionType = .yes")
    requireRejected("held-left-repeats-into-the-keyboard", tv,
                    "textEntryOpen = true\n            cancelShortcuts()\n            stopRepeat()\n",
                    "textEntryOpen = true\n            cancelShortcuts()\n")
    requireRejected("focus-pulled-back-from-the-keyboard", tv,
                    "!self.yieldsFocusToTextEntry, !self.view.isFocused", "!self.view.isFocused")
}

@main
enum SubtitleLinePickerRemoteTests {
    @MainActor static func main() {
        group("the remote moves, picks, searches and goes back", theRemoteMovesPicksSearchesAndGoesBack)
        group("comparison controls", comparingOneLine)
        group("the search speaks the contract's words", theSearchSpeaksTheContractsWords)
        group("VoiceOver reads the picker and its search", voiceOverReadsThePickerAndItsSearch)
        group("VoiceOver acts through the same actions", voiceOverActsThroughTheSameActions)
        group("the Apple TV player wires the search", theAppleTVPlayerWiresTheSearch)
        print("line picker remote: \(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
