import Foundation

/// "Match a line I heard" (design S3) on Apple TV: what a Siri Remote press or a VoiceOver gesture does in the line
/// picker. Up and Down move through the lines, Select picks the line in focus (or pauses while the picker waits
/// for a pause), play and pause is the tool's own pause, Left types a search on the system keyboard once lines are
/// listed, and Back clears a search before it closes the picker. VoiceOver reads the picker itself (never the
/// Timing page behind it) and acts through the same actions. Pure: the player turns each action into a coordinator
/// call, so the search and its kept selection stay the shared picker's (`SubtitleLinePicker.search`).
enum SubtitleLinePickerRemote {
    enum Press: Hashable, Sendable {
        case up, down, left, right, select, playPause, back
    }

    enum Action: Hashable, Sendable {
        case none
        case moveFocus(Int)
        /// The tool's own pause, or its resume.
        case playPause
        case pick(Int)
        case focusComparison(UUID, Bool)
        case finishComparison(UUID, Bool)
        /// The system keyboard over the player, holding the words already typed.
        case openSearch(String)
        case clearSearch
        case close
    }

    /// The keyboard's prompt: the search's own name.
    static var searchPrompt: String { SubtitleTimingContract.T_LINE_SEARCH.text }

    /// A search can be typed once the lines are listed: not while the picker waits for a pause or reads its lines.
    static func canSearch(_ picker: SubtitleLinePicker) -> Bool {
        !picker.waitsForPause && picker.list != nil && picker.comparison == nil
    }

    /// The hint under the lines for the remote's way into the search, while one can be typed.
    static func searchHint(_ picker: SubtitleLinePicker) -> String? {
        canSearch(picker) ? searchPrompt : nil
    }

    static func action(for press: Press, in picker: SubtitleLinePicker) -> Action {
        if let preview = picker.comparison {
            switch press {
            case .up, .left: return .focusComparison(preview.id, false)
            case .down, .right: return .focusComparison(preview.id, true)
            case .select: return .finishComparison(preview.id, preview.applyFocused)
            case .back: return .finishComparison(preview.id, false)
            case .playPause: return .playPause
            }
        }
        switch press {
        case .up: return .moveFocus(-1)
        case .down: return .moveFocus(1)
        case .playPause: return .playPause
        case .right: return .none
        case .left: return canSearch(picker) ? .openSearch(picker.query) : .none
        case .back: return picker.query.isEmpty ? .close : .clearSearch
        case .select:
            if picker.waitsForPause { return .playPause }
            return picker.focus.map(Action.pick) ?? .none
        }
    }

    // MARK: - VoiceOver

    struct Element: Hashable, Sendable {
        enum Role: Hashable, Sendable {
            case heading, text, button, search, line
        }

        let id: String
        let label: String
        var value: String?
        let role: Role
        var selected = false
    }

    private static let titleID = "line.title"
    private static let promptID = "line.prompt"
    private static let pauseID = "line.pause"
    private static let searchID = "line.search"
    private static let noMatchID = "line.none"
    private static let linePrefix = "line."

    private static func decisionID(_ preview: SubtitleLineComparison, _ apply: Bool) -> String {
        "line.compare." + preview.id.uuidString + (apply ? ".apply" : ".cancel")
    }

    /// The question; then the prompt and Pause while waiting for a pause; or, once listed, the search control, a
    /// notice when a search matches nothing, and every listed line with the one in focus selected.
    static func elements(_ picker: SubtitleLinePicker) -> [Element] {
        if let preview = picker.comparison {
            return [
                Element(id: titleID, label: SubtitleLineComparison.title, role: .heading),
                Element(id: "line.compare.text", label: preview.text, role: .text),
                Element(id: "line.compare.current", label: preview.currentText, role: .text),
                Element(id: "line.compare.adjusted", label: preview.adjustedText, role: .text),
                Element(id: decisionID(preview, false), label: SubtitleLineComparison.cancelTitle,
                        role: .button, selected: !preview.applyFocused),
                Element(id: decisionID(preview, true), label: SubtitleLineComparison.applyTitle,
                        role: .button, selected: preview.applyFocused),
            ]
        }
        typealias C = SubtitleTimingContract
        var elements = [Element(id: titleID, label: C.T_LINE_TITLE.text, role: .heading)]
        if picker.waitsForPause {
            elements.append(Element(id: promptID, label: C.T_LINE_PROMPT.text, role: .text))
            elements.append(Element(id: pauseID, label: C.T_LINE_PAUSE.text, role: .button, selected: true))
            return elements
        }
        guard let list = picker.list else { return elements }
        elements.append(Element(id: searchID, label: C.T_LINE_SEARCH.text,
                                value: picker.query.isEmpty ? nil : picker.query, role: .search))
        let listing = picker.listing
        if SubtitleLineSearch.searches(picker.query), listing.lines.isEmpty {
            elements.append(Element(id: noMatchID, label: C.T_LINE_NO_MATCH.text, role: .text))
        }
        for index in listing.lines where list.cues.indices.contains(index) {
            elements.append(Element(id: lineID(index), label: list.cues[index].text, role: .line,
                                    selected: index == picker.focus))
        }
        return elements
    }

    /// Where VoiceOver rests: Pause while waiting, else the line in focus, else the search control.
    static func focusedElement(_ picker: SubtitleLinePicker) -> String? {
        if let preview = picker.comparison { return decisionID(preview, preview.applyFocused) }
        if picker.waitsForPause { return pauseID }
        guard picker.list != nil else { return titleID }
        return picker.focus.map(lineID) ?? searchID
    }

    static func activate(_ id: String, in picker: SubtitleLinePicker) -> Action {
        if let preview = picker.comparison {
            for apply in [false, true] where id == decisionID(preview, apply) {
                return .finishComparison(preview.id, apply)
            }
            return .none
        }
        switch id {
        case pauseID: return picker.waitsForPause ? .playPause : .none
        case searchID: return canSearch(picker) ? .openSearch(picker.query) : .none
        default:
            guard canSearch(picker), let index = listedLine(id, in: picker) else { return .none }
            return .pick(index)
        }
    }

    /// VoiceOver reached a listed line: the remote's focus moves there by the steps `moveFocus` counts (listed
    /// lines under a search, every line otherwise).
    static func focus(_ id: String, in picker: SubtitleLinePicker) -> Action {
        if let preview = picker.comparison {
            for apply in [false, true] where id == decisionID(preview, apply) && apply != preview.applyFocused {
                return .focusComparison(preview.id, apply)
            }
            return .none
        }
        guard canSearch(picker), let target = listedLine(id, in: picker), let current = picker.focus else {
            return .none
        }
        let step: Int
        if SubtitleLineSearch.searches(picker.query) {
            let lines = picker.listing.lines
            guard let from = lines.firstIndex(of: current), let to = lines.firstIndex(of: target) else { return .none }
            step = to - from
        } else {
            step = target - current
        }
        return step == 0 ? .none : .moveFocus(step)
    }

    private static func lineID(_ index: Int) -> String { linePrefix + String(index) }

    private static func listedLine(_ id: String, in picker: SubtitleLinePicker) -> Int? {
        guard id.hasPrefix(linePrefix), let index = Int(id.dropFirst(linePrefix.count)),
              picker.listing.lines.contains(index) else { return nil }
        return index
    }
}
