"""Subtitle timing twins (design section 7, tasks A5 and A7): the two Apple player surfaces wire the timing
coordinator the same way. Source checks only; no compiler, simulator or network.

- The same coordinator calls appear in PlayerScreen.swift and TVPlayerView.swift.
- Neither surface assigns a subtitle delay of its own or calls setSubDelay outside the coordinator's effect
  handler (`subtitleTimingPort`), and the community seed flag is gone.
- Neither contains the removed "Auto-align" rows.
- Both renderers draw status rows as status rows: not capitalised, up to two lines, never focusable.
- Both host the two hand tools (design S3): the line picker inside the Timing page of the options panel or
  sheet, as a lazy list with a search box over it on iPhone, iPad and Mac (on Apple TV the search is only
  shown, and nothing in the picker takes focus); the ear bar over the picture, outside every panel and sheet,
  with no dimming layer, and on Apple TV as one control the remote's press handler drives.
- A viewer's own file (design S6): iPhone, iPad and Mac add it from the last row of the subtitle list or by a
  drop (iPhone and iPad take only a file named like a subtitle file and keep a bounded private copy of it, Mac
  takes the file's own address) and mount it as kind `.file` with no community gate; Apple TV has no file
  picker and receives a single local file after confirmation on the TV.
- "Automatic subtitle timing" (design S1 and 5.9, task A10): both players hand the coordinator the stored
  setting (`TrackPreferences.autoSubtitleTiming`) and the remote `subtitleSync` gate; the iPhone, iPad and Mac
  settings and the Apple TV settings (VortX and VortX Lite share that file) offer it right after "Prefer add-on
  subtitles", with the contract's default, name and description and no copy of their own.
- The quiet candidate check (design S4, task A8): both players hand the coordinator the check and every add-on and
  community pick its language and candidates, the port hands over the kept reference, the add-on and community
  rows show only the coordinator's "Fits this video" mark, and the candidate files are only read: never mounted,
  selected or posted, with community files behind sign-in and consent.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "app/Sources/PlayerScreen.swift"
TV = ROOT / "app/SourcesTV/TVPlayerView.swift"
COORDINATOR = ROOT / "app/SourcesShared/SubtitleTimingCoordinator.swift"
VIEWS = ROOT / "app/SourcesShared/SubtitleTimingViews.swift"
IOS_SETTINGS = ROOT / "app/SourcesiOS/iOSSettingsView.swift"
TV_SETTINGS = ROOT / "app/SourcesTV/SettingsView.swift"
TRACK_PREFERENCES = ROOT / "app/Sources/Player/TrackPreferences.swift"
SETTING_STORAGE = ("@AppStorage(TrackPreferences.Key.autoSubtitleTiming) private var autoSubtitleTiming = "
                   "SubtitleTimingContract.AUTO_TIMING_DEFAULT")
SETTING_SECTION = "private var audioSubtitleSection: some View {"
COORDINATOR_MADE = ("@StateObject private var subtitleTiming = SubtitleTimingCoordinator(\n"
                    "        settingOn: SubtitleTimingGates.settingOn, communityGate: SubtitleTimingGates.communityOpen,\n"
                    "        candidates: SubtitleCandidateCheck(diagnose: SubtitleTimingGates.diagnose))")
CANDIDATES_GLUE = "    static func candidates(failedKey: String, language: String, addon: [AddonSubtitle],"

# Calls every surface must make: binding the player, the load boundary, every mount, the player's events, the
# community seed, the steps, the end of a subtitle, the Timing page and its rows, the background flush, and the
# end of playback (which writes the hand timing and removes the load's subtitle files).
REQUIRED_CALLS = {
    "bind", "didLoad", "didMount", "didReceive", "communityShiftArrived", "nudge", "subtitleEnded", "page",
    "perform", "flush", "endPlayback",
}
HANDLER = "private func subtitleTimingPort("
# The remote moves the line picker's focus and types its search into the picker, so the line in focus is kept;
# touch and pointer pick a line directly and keep their search in the view.
TV_REMOTE_ONLY = {"moveLineFocus", "searchLines", "focusComparison"}
# Own-file notices (design S6): tvOS has no file picker, so only iPhone, iPad and Mac show them.
IOS_ONLY = {"viewerFileNotice"}
IOS_LIST = ('            var rs: [Row] = [Row(id: "subtitles.settings", label: String(localized: "Subtitle Settings")',
            "        case .subtitleLanguage(let code, _):")
TV_LIST = ('            var rows = [OptionRow(label: String(localized: "Subtitle Settings")',
           "        case .subtitleLanguage:\n")
OWN_FILE_TARGETS = "struct ViewerSubtitleFileTargets: ViewModifier {"
LINE_PICKER = "struct SubtitleLinePickerView: View {"
LINE_SEARCH = "@ViewBuilder private var searchControl: some View {"
DROP = "struct ViewerSubtitleDrop: Transferable {"
EAR_BAR = "struct SubtitleEarTimingBar: View {"
TV_PANEL = "private var optionsPanel: some View {"
IOS_SHEET = "private func selectionSheet(_ p: Panel) -> some View {"
TV_BODY = "    var body: some View {\n        playerSceneWithSessionObservers"
IOS_PLAYER_CONTENT = "    private var playerContent: some View {\n        playerSceneWithWatchPartyOwnership"
DIMMING = ["Color.black", ".black.opacity", "scrim", "ignoresSafeArea", "maxHeight: .infinity", "dimm"]


def read(path):
    return path.read_text(encoding="utf-8")


def declaration(text, marker):
    """The declaration starting at `marker`, through its balanced closing brace."""
    start = text.find(marker)
    if start < 0 or text.find(marker, start + len(marker)) >= 0:
        raise AssertionError(f"missing or repeated declaration: {marker}")
    depth = 0
    for index in range(text.index("{", start), len(text)):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    raise AssertionError(f"unclosed declaration: {marker}")


def coordinator_calls(text):
    # `timing` is the coordinator captured on its own for the player's Sendable event sink.
    return set(re.findall(r"\b(?:subtitleTiming|timing)\.(\w+)\(", text))


def without(text, section):
    return text.replace(section, "", 1)


def between(text, markers):
    start = text.find(markers[0])
    if start < 0 or text.find(markers[0], start + 1) >= 0:
        raise AssertionError(f"missing or repeated marker: {markers[0]}")
    end = text.find(markers[1], start)
    if end < 0:
        raise AssertionError(f"missing marker: {markers[1]}")
    return text[start:end]


class SubtitleTimingTwinsTest(unittest.TestCase):
    def assertTrue_in(self, needle, text, message=None):
        self.assertTrue(needle in text, message or f"missing: {needle}")

    def assertFalse_in(self, needle, text, message=None):
        self.assertFalse(needle in text, message or f"present: {needle}")

    def setUp(self):
        self.ios = read(IOS)
        self.tv = read(TV)

    def test_coordinator_exists_with_the_named_interface(self):
        source = read(COORDINATOR)
        self.assertTrue_in("@MainActor\nfinal class SubtitleTimingCoordinator: ObservableObject", source)
        for member in [
            "@Published private(set) var status: String",
            "@Published private(set) var notice: SubtitleTimingNotice?",
            "func didMount(", "func didReceive(_ event: PlayerSubtitleTimingEvent)",
            "func communityShiftArrived(ms: Int)", "func nudge(_ delta: Double)", "func useAutomatic()",
            "func useOriginal()", "func subtitleEnded()",
        ]:
            self.assertTrue_in(member, source, member)

    def test_both_surfaces_make_the_same_coordinator_calls(self):
        def outside_share_notice(text):
            # Both players report unreadable share captions. Keep the file picker iOS-only.
            share = declaration(text, "    private func selectShareCaption(")
            notice = "subtitleTiming.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE)"
            self.assertEqual(share.count(notice), 1)
            return coordinator_calls(text.replace(share, without(share, notice), 1))

        ios, tv = outside_share_notice(self.ios), outside_share_notice(self.tv)
        self.assertTrue(REQUIRED_CALLS <= ios, f"PlayerScreen.swift lacks {sorted(REQUIRED_CALLS - ios)}")
        self.assertTrue(REQUIRED_CALLS <= tv, f"TVPlayerView.swift lacks {sorted(REQUIRED_CALLS - tv)}")
        self.assertEqual(ios - IOS_ONLY, tv - TV_REMOTE_ONLY, "the two surfaces call the coordinator differently")
        self.assertTrue(TV_REMOTE_ONLY <= tv, f"TVPlayerView.swift lacks {sorted(TV_REMOTE_ONLY - tv)}")
        self.assertTrue(IOS_ONLY <= ios, f"PlayerScreen.swift lacks {sorted(IOS_ONLY - ios)}")
        self.assertFalse(IOS_ONLY & tv, "Apple TV shows no own-file notice")
        for text in (self.ios, self.tv):
            self.assertTrue_in("@StateObject private var subtitleTiming = SubtitleTimingCoordinator(", text)

    def test_only_the_effect_handler_writes_the_subtitle_delay(self):
        for name, text in (("PlayerScreen.swift", self.ios), ("TVPlayerView.swift", self.tv)):
            handler = declaration(text, HANDLER)
            self.assertTrue_in("setSubDelay(", handler, f"{name}: the effect handler writes the delay")
            rest = without(text, handler)
            self.assertFalse_in("setSubDelay(", rest, f"{name}: setSubDelay outside the effect handler")
            self.assertIsNone(re.search(r"\bsubDelay\s*(=|\+=|-=)", text), f"{name}: assigns subDelay")
            self.assertFalse_in("var subDelay", text, f"{name}: keeps its own subtitle delay state")
            self.assertFalse_in("pooledSeededOffset", text, f"{name}: keeps the community seed flag")
            self.assertFalse_in("SubtitleOffsetMemory.save", text, f"{name}: writes the read-only older store")

    def test_auto_align_rows_are_gone(self):
        for name, text in (("PlayerScreen.swift", self.ios), ("TVPlayerView.swift", self.tv)):
            self.assertFalse_in("Auto-align", text, name)
            self.assertFalse_in("Match timing to embedded subtitles", text, name)
            self.assertFalse_in("func alignAddonSubtitle", text, name)

    def test_the_subtitle_sync_strings_are_replaced(self):
        for name, text in (("PlayerScreen.swift", self.ios), ("TVPlayerView.swift", self.tv)):
            self.assertFalse_in("Sync unavailable · external subtitles only", text, name)
            # The old subtitle Reset row stepped back by the whole delay; the audio delay keeps its own Reset row.
            self.assertFalse_in("adjustSubDelay(-", text, f"{name}: the old subtitle Reset row")
            self.assertTrue_in("SubtitleTimingContract.H_TIMING.text", text, f"{name}: the subtitle header reads Timing")
        # Each player uses the audio control's title. A setter-only engine can report only the request.
        for surface, row in ((self.ios, "Row"), (self.tv, "OptionRow")):
            control = declaration(surface, "if let edit = PlayerAudioDelayControl(")
            self.assertTrue_in(f"append({row}(label: edit.title, isHeader: true))", control)
        title = declaration(read(ROOT / "app/Sources/Player/PlayerAudioDelayControl.swift"), "var title: String {")
        self.assertTrue_in('if original is AetherEngineController { return String(localized: "Requested audio delay") }', title)
        self.assertTrue_in('return String(localized: "Sync")', title)

    def test_tv_renderer_draws_status_rows_without_capitals_or_focus(self):
        row = declaration(self.tv, "private struct OptionRow: Identifiable {")
        self.assertTrue_in("var isStatus: Bool = false", row)
        panel = declaration(self.tv, "private var optionsPanel: some View {")
        status = panel.find("if row.isStatus {")
        header = panel.find("} else if row.isHeader {")
        self.assertGreaterEqual(status, 0, "the TV renderer has a status row branch")
        self.assertGreater(header, status, "the status branch is drawn before the header branch")
        branch = panel[status:header]
        self.assertFalse_in("uppercased()", branch)
        self.assertTrue_in(".lineLimit(panelKind == .skipPreferences ? nil : 2)", branch)
        factory = declaration(self.tv, "private func timingStatusRow(")
        self.assertTrue_in("isHeader: true", factory, "a status row is skipped by focus like a header")
        self.assertTrue_in("isStatus: true", factory)
        self.assertTrue_in("!rows[$0].isHeader && rows[$0].isEnabled", self.tv, "focus skips header rows")

    def test_ios_renderer_draws_status_rows_without_capitals(self):
        row = declaration(self.ios, "private struct Row: Identifiable {")
        self.assertTrue_in("var isStatus: Bool = false", row)
        renderer = declaration(self.ios, "@ViewBuilder private func panelRow(_ row: Row) -> some View {")
        status = renderer.find("if row.isStatus {")
        header = renderer.find("} else if row.isHeader {")
        self.assertGreaterEqual(status, 0, "the iOS renderer has a status row branch")
        self.assertGreater(header, status)
        branch = renderer[status:header]
        self.assertFalse_in("uppercased()", branch)
        self.assertTrue_in(".lineLimit(panel == .skipPreferences ? nil : 2)", branch)

    def test_notice_view_is_outside_any_alert(self):
        for name, text in (("PlayerScreen.swift", self.ios), ("TVPlayerView.swift", self.tv)):
            self.assertTrue_in("SubtitleTimingNoticeView(notice: subtitleTiming.notice)", text, name)
            for alert in re.finditer(r"\.alert\(", text):
                window = text[alert.start():alert.start() + 600]
                self.assertFalse_in("subtitleTiming.notice", window, f"{name}: the timing notice is inside an alert")

    def test_manual_community_picks_take_the_automatic_path(self):
        for name, text in (("PlayerScreen.swift", self.ios), ("TVPlayerView.swift", self.tv)):
            pooled = declaration(text, "    private func selectPooledSubtitle(")
            self.assertTrue_in("selectAutomaticPooledSubtitle(", pooled, name)
            self.assertFalse_in("addExternalSubtitle(", pooled, f"{name}: a manual community pick skips correction")


    def test_both_surfaces_host_both_hand_tools(self):
        for name, text in (("PlayerScreen.swift", self.ios), ("TVPlayerView.swift", self.tv)):
            self.assertEqual(text.count("SubtitleLinePickerView("), 1, f"{name}: hosts the line picker once")
            self.assertEqual(text.count("SubtitleEarTimingBar("), 1, f"{name}: hosts the ear bar once")
            for call in ["openLineTool(", "openEarTool(", "compareLine(", "finishComparison(",
                         "earPress(", "earAnswer(", "closeTool(",
                         "playbackPaused(", "playbackResumed(", "playbackSeeked(", "revealLines("]:
                self.assertTrue_in(f"subtitleTiming.{call}", text, f"{name}: {call}")
            self.assertFalse_in("subtitleTiming.pickLine(", text, f"{name}: a line cannot bypass the comparison")
            self.assertTrue_in("subtitleTiming.compareLine($0, from: picker.presentation)", text)
            self.assertTrue_in("onResolve: finishTimingComparison", text)
            finish = declaration(text, "    private func finishTimingComparison(")
            self.assertTrue_in("apply && acceptsPlayerCommand(withPanel: true)", finish)
            self.assertTrue_in("playbackMutationTarget.stillOwnsCurrentContext(core: core)", finish)
            self.assertTrue_in("!leftPlayback" if text == self.tv else "!castOwnsPlayback", finish)
            self.assertTrue_in("subtitleTiming.finishComparison(id, apply: allowed)", finish)
        self.assertTrue_in("openEarTool(form: .remote, paused: isPaused)", self.tv)
        self.assertFalse_in("openEarTool(form: .touch", self.tv)
        self.assertTrue_in("openEarTool(form: .touch, paused: isPaused)", self.ios)
        self.assertFalse_in("openEarTool(form: .remote", self.ios)

    def test_the_line_picker_is_a_lazy_list_inside_the_timing_page(self):
        views = read(VIEWS)
        picker = declaration(views, LINE_PICKER)
        lazy = picker.find("LazyVStack(")
        self.assertGreaterEqual(lazy, 0, "the line list is lazy")
        self.assertGreater(picker.find("ForEach(listing.lines", lazy), lazy, "the lines are built inside the lazy stack")
        self.assertFalse_in("ForEach(list.cues", picker, "never every line at once")
        self.assertTrue_in("picker.listing(query:", picker, "the lines listed are the shared search's")
        # The exact data flow on iPhone, iPad and Mac: the box's words list the lines, and the lines drawn are those.
        search = declaration(picker, "private var search: String {")
        touch_words = search[search.find("#else"):search.find("#endif")]
        self.assertEqual(touch_words.split(), ["#else", "query"], "touch and pointer search with the box's words")
        listing = declaration(picker, "private var listing: SubtitleLineListing {")
        self.assertTrue_in("let listing = picker.listing(query: search)", listing, "the box's words pick the lines")
        lines = declaration(picker, "private func lines(_ list: SubtitleLineList) -> some View {")
        self.assertTrue_in("let listing = listing", lines, "the list draws that listing")
        self.assertTrue_in("ForEach(listing.lines, id: \\.self)", lines)
        self.assertTrue_in("focused: index == listing.focus", lines, "the marked line is the listing's")
        self.assertTrue_in("SubtitleLinePickerView(", declaration(self.tv, TV_PANEL), "TV: inside the options panel")
        self.assertTrue_in("SubtitleLinePickerView(", declaration(self.ios, IOS_SHEET), "iOS: inside the sheet")

    def test_the_line_picker_searches_its_lines(self):
        picker = declaration(read(VIEWS), LINE_PICKER)
        search = declaration(picker, LINE_SEARCH)
        start = search.find("#if os(tvOS)")
        middle = search.find("#else", start)
        end = search.rfind("#endif")  # the touch form holds an #if of its own
        self.assertGreaterEqual(start, 0, "the search has an Apple TV form")
        self.assertGreater(middle, start)
        self.assertGreater(end, middle)
        tv, touch = search[start:middle], search[middle:end]
        for focusable in ["TextField(", "Button(", ".focusable(", ".focused(", "FocusState"]:
            self.assertFalse_in(focusable, tv, f"the Apple TV search uses {focusable}")
        self.assertTrue_in("picker.query", tv, "Apple TV shows the search a remote typed")
        self.assertTrue_in("TextField(SubtitleTimingContract.T_LINE_SEARCH.text, text: $query)", touch)
        self.assertTrue_in(".accessibilityLabel(SubtitleTimingContract.T_LINE_SEARCH.text)", touch)
        self.assertTrue_in(".accessibilityLabel(SubtitleTimingContract.T_LINE_SEARCH_CLEAR.text)", touch)
        self.assertTrue_in(".autocorrectionDisabled()", touch, "names and made-up words are never corrected")
        state = picker.find("@State private var query")
        self.assertGreaterEqual(state, 0, "touch and pointer keep their search in the view")
        self.assertGreater(state, picker.rfind("#if !os(tvOS)", 0, state), "no search state on Apple TV")
        self.assertTrue_in("SubtitleTimingContract.T_LINE_NO_MATCH.text", picker, "a search with no match says so")
        self.assertTrue_in(".isSelected", picker, "VoiceOver hears which line is in focus")
        self.assertTrue_in("if !searching { revealPast(", picker, "no lines are added under a search")
        for name, text in (("PlayerScreen.swift", self.ios), ("TVPlayerView.swift", self.tv)):
            self.assertFalse_in("T_LINE_SEARCH", text, f"{name}: the picker's words stay in the picker")

    def test_player_content_is_present_with_or_without_party_chat(self):
        # Both the timing overlay and the file picker belong to the video, independent of the chat pane.
        player = between(self.ios, ("struct PlayerScreen: View {", IOS_PLAYER_CONTENT))
        body = declaration(player, "    var body: some View {")
        layer = declaration(self.ios, "private struct PlayerLayer<Content: View>: View {")
        self.assertEqual(declaration(layer, "var body: some View {"), "var body: some View { render() }")
        layout = declaration(body, "layout {")
        before, after = body.split(layout)
        # Only local values may precede the layout. Gating the whole layout on chat hides the player too.
        before = re.sub(r"//[^\n]*", "", before)
        self.assertRegex(before, r"^\s*var body: some View \{\s+GeometryReader \{ viewport in\s+"
                                 r"(?:let \w+ = [^{}\n]+\s+)+$")
        self.assertEqual(after.split(), ["}", "}"])
        self.assertRegex(layout, r"^layout \{\s+PlayerLayer \{ playerContent \}")
        self.assertEqual(layout.count("PlayerLayer { playerContent }"), 1)
        self.assertRegex(layout, r"if let ticket \{\s+partyChatPane\(ticket\)")

    def test_the_ear_bar_is_over_the_picture_outside_every_panel(self):
        for name, text, panel, body in (("PlayerScreen.swift", self.ios, IOS_SHEET, IOS_PLAYER_CONTENT),
                                        ("TVPlayerView.swift", self.tv, TV_PANEL, TV_BODY)):
            self.assertFalse_in("SubtitleEarTimingBar(", declaration(text, panel), f"{name}: the bar is in a panel")
            host = declaration(text, body)
            bar = host.find("SubtitleEarTimingBar(")
            self.assertGreaterEqual(bar, 0, f"{name}: the bar is an overlay of the player body")
            overlay = host.rfind(".overlay(alignment: .top)", 0, bar)
            self.assertGreaterEqual(overlay, 0, f"{name}: the bar is aligned to the top of the picture")
            self.assertRegex(host[overlay:bar], r"VStack\([^\n]+\) \{\s+if let ear = subtitleTiming\.earTool \{\s+$")
            for layer in DIMMING:
                self.assertFalse_in(layer, host[overlay:bar + 400], f"{name}: the bar's host dims the picture")

    def test_the_ear_bar_has_no_dimming_layer(self):
        bar = declaration(read(VIEWS), EAR_BAR)
        for layer in DIMMING:
            self.assertFalse_in(layer, bar, f"the ear bar declares {layer}")

    def test_on_apple_tv_the_ear_bar_is_one_control_and_takes_no_focus(self):
        bar = declaration(read(VIEWS), EAR_BAR)
        start = bar.find("#if os(tvOS)")
        end = bar.find("#else", start)
        self.assertGreaterEqual(start, 0, "the bar has an Apple TV form")
        self.assertGreater(end, start)
        tv = bar[start:end]
        self.assertEqual(tv.count("tool.markLabel.text"), 1, "one Mark control follows both presses")
        self.assertTrue_in("tool.prompt.text", bar)
        self.assertTrue_in("T_EAR_PLAY", tv)
        self.assertTrue_in("T_EAR_SOUND", tv)
        self.assertTrue_in("T_EAR_SUBTITLE", tv)
        for focusable in ["Button(", ".focusable(", ".focused(", "FocusState"]:
            self.assertFalse_in(focusable, tv, f"Apple TV bar uses {focusable}")
        self.assertFalse_in("T_EAR_HEAR", tv, "no touch buttons on Apple TV")
        handler = declaration(self.tv, "private func handlePress(_ type: UIPress.PressType) {")
        self.assertTrue_in("subtitleTiming.earTool", handler, "the remote's presses reach the ear bar")
        self.assertTrue_in("subtitleTiming.linePicker", self.tv)

    def test_ear_bar_separates_play_from_marking_and_back(self):
        handler = declaration(self.tv, "private func handleEarBarPress(")
        self.assertTrue_in("viewerPlay(shareWithParty: true)", handler)
        self.assertTrue_in("subtitleTiming.closeTool(.ear)", handler)
        self.assertTrue_in("returnFromDialog(.ear)", handler)
        self.assertTrue_in("subtitleTiming.earAnswer(ear.focusedAnswer)", handler)
        self.assertTrue_in("subtitleTiming.earPress(.mark, positionMs: subtitleTimingPositionMs)", handler)
        items = declaration(self.tv, "private var remoteAccessibilityItems:")
        self.assertTrue_in("ear.remoteControls", items)
        self.assertTrue_in("ear.prompt.text", items)
        activate = declaration(self.tv, "private func remoteAccessibilityActivate(")
        self.assertTrue_in("handleEarBarPress(.select)", activate)
        bar = declaration(read(VIEWS), EAR_BAR)
        self.assertTrue_in("ViewThatFits(in: .horizontal)", bar)
        self.assertTrue_in(".disabled(marked)", bar)
        self.assertTrue_in(".keyboardShortcut(.defaultAction)", bar)
        self.assertTrue_in("onPlay()", bar)
        self.assertTrue_in("onClose: backFromEarTool", self.ios)
        play = declaration(self.ios, "private func playForEarTool(")
        self.assertTrue_in("isPaused", play)
        self.assertTrue_in("viewerPlay()", play)
        self.assertFalse_in("viewerToggle", play)

    def test_ear_marks_use_the_player_and_own_the_skip_window(self):
        for player, marker in [(self.tv, "private func handleEarBarPress("), (self.ios, "private func markForEarTool(")]:
            mark = declaration(player, marker)
            self.assertRegex(mark, r"subtitleTiming\.earPress\(\S+, positionMs: subtitleTimingPositionMs\)")
            skip = declaration(player, "private func updateCurrentSkip(at time: Double)")
            countdown = skip.split("let promptAvailable =", 1)[1].split("let decision =", 1)[0]
            self.assertTrue_in("subtitleTiming.earTool == nil", countdown)
        self.assertTrue_in("subtitleTiming.earTool == nil", declaration(self.tv, "private var skipPillSegment:"))
        manual = self.ios.split("if hasStartedPlaying, let seg = currentSkip,", 1)[1].split("skipPill(seg)", 1)[0]
        self.assertTrue_in("subtitleTiming.earTool == nil", manual)

    def test_ear_bar_leaves_paused_playback_reachable_and_yields_to_panels(self):
        handler = declaration(self.tv, "private func handleEarBarPress(")
        self.assertTrue_in("case .playPause: toggle()", handler)
        answer = handler.split("subtitleTiming.earAnswer(ear.focusedAnswer)", 1)[1].split("} else", 1)[0]
        self.assertTrue_in("isPaused", answer)
        self.assertTrue_in("showControls()", answer)
        for player in [self.ios, self.tv]:
            failure = declaration(player, "private func presentTerminalLoadFailure()")
            self.assertTrue_in("subtitleTiming.closeTool(.ear)", failure.split("publish:", 1)[1])
            opening = declaration(player, "private func openPanel(")
            self.assertTrue_in("subtitleTiming.closeTool(.ear)", opening)
            # The player browser presents an episode panel directly instead of calling openPanel.
            self.assertTrue_in("if listsSources, subtitleTiming.earTool != nil { subtitleTiming.closeTool(.ear) }", player)
        end = declaration(self.tv, "private func presentUnavailableEpisodeInventory()")
        self.assertTrue_in("openPanel(.episodes)", end)

    def test_own_files_are_added_on_ios_and_mac(self):
        rows = between(self.ios, IOS_LIST)
        add = rows.find("Row(label: SubtitleTimingContract.R_ADD_FILE.text)")
        self.assertGreaterEqual(add, 0, "the subtitle list offers R_ADD_FILE")
        self.assertGreater(add, rows.find('String(localized: "Second subtitle")'), "the row is the list's last")
        self.assertEqual(rows.count("rs.append(", add), 0, "nothing is appended after the row")
        self.assertTrue_in(".modifier(viewerSubtitleFileTargets)", declaration(self.ios, IOS_PLAYER_CONTENT),
                           "the picker and the Mac drop sit on the video")
        self.assertTrue_in("ViewerSubtitleFileTargets(", declaration(self.ios, "private var viewerSubtitleFileTargets:"))
        opener = declaration(self.ios, "    private func openViewerSubtitleFile(")
        self.assertTrue_in("ViewerSubtitleFile.open(", opener, "the file is read off the main thread")
        self.assertTrue_in("subtitleTiming.viewerFileNotice(failure.notice)", opener, "a refusal says why")
        self.assertTrue_in("loadLifetime.isCurrent", opener, "the file lasts only as long as its title")
        mount = declaration(self.ios, "    private func mountViewerSubtitleFile(")
        self.assertTrue_in("subtitleTiming.didMount(subtitleKey: file.subtitleKey, kind: .file", mount)
        self.assertTrue_in("mountTimedLocalSubtitle(file.source", mount, "the player is handed the plain SRT source")
        self.assertTrue_in("subtitleTiming.viewerFileNotice(SubtitleTimingContract.N_FILE_ADDED)", mount)
        for gate in ["MoatConsent", "SubtitlePoolClient.upload", "SubtitlePoolClient.download", "contributionPermit",
                     "PublicationFence", "captureSubOffset", "postOffset", "addExternalSubtitle("]:
            self.assertFalse_in(gate, mount, f"an own file never reaches the community: {gate}")
        views = read(VIEWS)
        targets = declaration(views, OWN_FILE_TARGETS)
        self.assertGreater(views.rfind("#if os(iOS) || os(macOS)", 0, views.find(OWN_FILE_TARGETS)),
                           views.rfind("#endif", 0, views.find(OWN_FILE_TARGETS)), "no picker on Apple TV")
        self.assertTrue_in(".fileImporter(isPresented: $isPicking", targets)
        touch = targets.find("#if os(iOS)")
        mac = targets.find("#elseif os(macOS)", touch)
        end = targets.find("#endif", mac)
        self.assertGreaterEqual(touch, 0, "iPhone and iPad take a drop")
        self.assertGreater(mac, touch, "Mac takes a drop")
        self.assertGreater(end, mac)
        self.assertTrue_in(".dropDestination(for: ViewerSubtitleDrop.self)", targets[touch:mac])
        self.assertTrue_in("onFile(drop.url)", targets[touch:mac], "a drop that cannot be kept says why")
        self.assertTrue_in(".dropDestination(for: URL.self)", targets[mac:end])
        self.assertTrue_in("url.isFileURL", targets[mac:end], "a dropped web address is never fetched")
        drop = declaration(views, DROP)
        self.assertGreater(views.find(DROP), views.rfind("#if os(iOS)", 0, views.find(DROP)), "the drop is iOS only")
        # A drop arrives as data whatever was dragged (a link, a picture and selected text conform to .data), so
        # the drop itself is refused unless it is named like a subtitle file: no copy, no notice.
        self.assertTrue_in("FileRepresentation(importedContentType: .data)", drop, "a drop is read as data")
        refuse = drop.find("guard ViewerSubtitleFile.takesDrop(named: received.file.lastPathComponent) else {")
        keep = drop.find("ViewerSubtitleFile.keepDropped(")
        self.assertGreaterEqual(refuse, 0, "only a subtitle file is taken from a drop, never a link, picture or text")
        self.assertGreater(keep, refuse, "the name is checked before anything is copied")
        self.assertTrue_in("throw ", drop[refuse:keep], "anything else is refused, so the drop takes nothing")
        for fetch in ["URLSession", "Data(contentsOf", "URL.self"]:
            self.assertFalse_in(fetch, drop, f"a drop never fetches: {fetch}")

    def test_apple_tv_accepts_only_a_confirmed_local_file(self):
        rows = between(self.tv, TV_LIST)
        self.assertTrue_in("rows += subtitleTransferEntry", rows)
        self.assertTrue_in('accessibilityID: "subtitles.import"', self.tv)
        self.assertTrue_in("case .subtitleImport: cancelSubtitleTransfer()", self.tv)
        self.assertTrue_in("TVSubtitleTransferCode(", self.tv)
        panel = declaration(self.tv, "    private var subtitleTransferRows:")
        self.assertTrue_in("case .idle, .unavailable, .unreadable, .closed:", panel,
                           "a cancelled transfer on backgrounding must offer a fresh code")
        self.assertTrue_in('accessibilityID: "subtitles.import.retry"', panel)
        self.assertTrue_in("subtitleTransfer.phase", declaration(self.tv, "    private var remoteAccessibilityAnnouncement:"))
        start = declaration(self.tv, "    private func startSubtitleTransfer(")
        for guard in ["captureSubtitleContributionLoad", "captureNativePlaybackReadCapability",
                      "applicationEpochIsCurrent", "subtitlePresentationEpoch", "subtitleAlignmentRevision",
                      "panelKind == .subtitleImport", "showOptions", "scope == subtitleTransferScope"]:
            self.assertTrue_in(guard, start)
        scope = declaration(self.tv, "    private var subtitleTransferScope:")
        for guard in ["activeIsKids", "pictureInPictureViewerUnlocked", "stillOwnsCurrentContext",
                      "playbackSessionID", "sourceSwitchGeneration", "episodeSwitchGeneration",
                      "subtitleTimingGeneration", "isAccepted(owner:", "pendingAdvance", "watchPartyScenePhase"]:
            self.assertTrue_in(guard, scope)
        mount = declaration(self.tv, "    private func mountTransferredSubtitle(")
        for present in ["kind: .file", "eligible: false", "mountTimedLocalSubtitle(file.source",
                        "file.source.permitsUse()", "userPickedSubtitle = true", "pendingSubtitleReapply = nil"]:
            self.assertTrue_in(present, mount)
        for absent in ["SubtitlePoolClient.", "postOffset", "addExternalSubtitle(", "URLSession", "DiagnosticsLog"]:
            self.assertFalse_in(absent, mount)
        self.assertTrue_in("transferredSubtitle", declaration(self.tv, "    private func captureSubOffset("))
        revoke = declaration(self.tv, "    private func invalidateSubtitleAlignmentPresentation(")
        self.assertTrue_in("transferredSubtitle?.presentation == original.id", revoke)
        self.assertTrue_in("retireTransferredSubtitle()", revoke)
        self.assertTrue_in("kind: .file", declaration(self.tv, "    private func selectPrimarySubtitleTrack("))
        for absent in ["fileImporter", "dropDestination"]:
            self.assertFalse_in(absent, self.tv, f"Apple TV has no native document picker: {absent}")


class AutomaticSubtitleTimingSettingTest(unittest.TestCase):
    """The one new setting (task A10): stored beside its track siblings, read by both players, offered by both
    settings screens in the same place with the contract's words."""

    def has(self, needle, text, message=None):
        self.assertTrue(needle in text, message or f"missing: {needle}")

    def lacks(self, needle, text, message=None):
        self.assertFalse(needle in text, message or f"present: {needle}")

    def test_track_preferences_store_the_setting_with_its_default(self):
        source = declaration(read(TRACK_PREFERENCES), "struct TrackPreferences: Equatable {")
        keys = declaration(source, "    enum Key {")
        self.has("static let preferAddonSubtitles", keys)
        self.has("static let autoSubtitleTiming = SubtitleTimingContract.SETTING_NATIVE_KEY", keys,
                 "the key is the contract key, beside its track siblings")
        self.has("static var autoSubtitleTiming: Bool {", source)
        reader = declaration(source, "    static func autoSubtitleTiming(in defaults: UserDefaults) -> Bool {")
        self.has("defaults.object(forKey: Key.autoSubtitleTiming) as? Bool", reader,
                 "only a stored switch counts; anything else reads the default")
        self.has("?? SubtitleTimingContract.AUTO_TIMING_DEFAULT", reader, "the default is the contract's")

    def test_both_players_hand_the_coordinator_the_setting_and_the_gate(self):
        for name, text in (("PlayerScreen.swift", read(IOS)), ("TVPlayerView.swift", read(TV))):
            self.has(COORDINATOR_MADE, text, f"{name}: the coordinator reads the setting and the remote gate")
            self.lacks("TrackPreferences.autoSubtitleTiming", text,
                       f"{name}: the setting is read only through the coordinator")
        gates = declaration(read(VIEWS), "enum SubtitleTimingGates {")
        reader = declaration(gates, "    static func settingOn() -> Bool {")
        self.has("TrackPreferences.autoSubtitleTiming", reader)
        community = declaration(gates, "    static func communityOpen() -> Bool {")
        self.has('isFeatureOn("subtitleSync"', community, "the community shift keeps the remote gate")
        self.lacks("TrackPreferences", community,
                   "the setting is combined with the gate by the machine, never folded into the gate")

    def test_both_settings_screens_offer_it_after_prefer_addon_subtitles(self):
        for name, path in (("iOSSettingsView.swift", IOS_SETTINGS), ("SettingsView.swift", TV_SETTINGS)):
            text = read(path)
            self.assertEqual(text.count(SETTING_STORAGE), 1, f"{name}: stores the setting once with the default")
            section = declaration(text, SETTING_SECTION)
            self.assertEqual(section.count("$autoSubtitleTiming"), 1, f"{name}: one toggle")
            prefer = section.find("$preferAddonSubtitles")
            toggle = section.find("$autoSubtitleTiming")
            self.assertGreater(prefer, 0, f"{name}: Prefer add-on subtitles is in the section")
            self.assertGreater(toggle, prefer, f"{name}: the toggle follows Prefer add-on subtitles")
            after = section[section.rfind("\n", 0, toggle):]
            self.has("SubtitleTimingContract.S_NAME.text", after[:400], f"{name}: the contract name")
            self.has("SubtitleTimingContract.S_DESCRIPTION.text", after[:900], f"{name}: the contract description")
            for own in ["Automatic subtitle timing", "Lines up add-on", "always kept"]:
                self.lacks(own, text, f"{name}: writes its own copy: {own}")
            self.lacks("S_WEB_EXTRA", text, f"{name}: the web-only line stays on the web")


class QuietCandidateCheckTest(unittest.TestCase):
    """Design S4 (task A8): the same wiring on both players, and nothing but marks and diagnostic lines."""

    def has(self, needle, text, message=None):
        self.assertTrue(needle in text, message or f"missing: {needle}")

    def lacks(self, needle, text, message=None):
        self.assertFalse(needle in text, message or f"present: {needle}")

    def test_restoring_forced_files_keeps_the_existing_listing_and_does_not_check_other_files(self):
        for path in (IOS, TV):
            pick = declaration(read(path), "private func selectAddonSubtitle(")
            self.has("let restoringForced = automatic && AutomaticCaptionChoice.isForced(", pick)
            self.has("if restoringForced || sub.streamSession != nil { subtitlePoolRequests.invalidateSelection() }", pick)
            self.has("guard !restoringForced, sub.streamSession == nil else { return [] }", pick)
            refresh = declaration(pick, "if !restoringForced && sub.streamSession == nil {")
            self.has("self.fetchPooledSubtitles()", refresh)
            self.lacks("fetchPooledSubtitles()", without(pick, refresh))

    def test_both_players_wire_the_check_the_same_way(self):
        for name, text in (("PlayerScreen.swift", read(IOS)), ("TVPlayerView.swift", read(TV))):
            self.has(COORDINATOR_MADE, text, f"{name}: the coordinator holds the check with the diagnostic sink")
            self.assertEqual(text.count("SubtitleTimingGates.candidates(failedKey: subtitleKey, language: sub.lang,"), 2,
                             f"{name}: the add-on and community picks each offer their candidates")
            for kind in (".addon", ".pool"):
                start = text.index(f"subtitleTiming.didMount(subtitleKey: subtitleKey, kind: {kind}")
                call = text[start:text.index(")\n", start)]
                self.has("language: sub.lang, candidates: candidates", call, f"{name}: the {kind} pick")
            port = declaration(text, HANDLER)
            self.has("player.retainedSubtitleReference", port, f"{name}: the port hands over the kept reference")
            self.has("retainedReference: retainedReference)", port)
            self.has("subtitleTiming.fitBadge(SubtitleTimingCoordinator.addonKey(url: sub.url))", text,
                     f"{name}: add-on rows show the mark")
            self.has("subtitleTiming.fitBadge(SubtitleTimingCoordinator.poolKey(id: String(sub.id)))", text,
                     f"{name}: community rows show the mark")
            self.has("of: subtitleTiming.fits)", text, f"{name}: the open list follows the marks")
            self.lacks("Fits this video", text, f"{name}: the mark's words come only from the contract")
            self.lacks("B_FITS", text, f"{name}: the mark is read only through the coordinator")

    def test_candidates_are_only_read(self):
        glue = declaration(read(VIEWS), CANDIDATES_GLUE)
        self.has("MoatConsent.contributeAndConsume", glue, "community files need consent")
        self.has("VortXSyncManager.shared.isSignedIn", glue, "community files need sign-in")
        self.has("AddonSubtitleFileClient.FreshnessPermit(for: sub, isCurrent: isCurrent)", glue)
        self.has("SubtitleCandidateFallback.order(", glue)
        for effect in ["didMount(", "mount", "select", "addExternalSubtitle(", "upload", "postOffset", "captureSubOffset",
                       "setSubDelay", "subtitleTiming."]:
            self.lacks(effect, glue.lower() if effect == "mount" else glue, f"a candidate is never {effect}")
        sink = declaration(read(VIEWS), "extension SubtitleTimingGates {")
        self.has('VXProbe.log("subs", diagnostic.line(redact: { VXProbeRedaction.identityToken($0) }))', sink,
                 "diagnostic lines go only to the local log, redacted")


if __name__ == "__main__":
    unittest.main()
