"""Source-order contract, not rendered UI or physical remote-latency evidence."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
PLAYER = ROOT / "app/SourcesTV/TVPlayerView.swift"
START = "    private func handlePress(_ type: UIPress.PressType) {"
END = '    /// True for an IMDb tt####### title'
FAST = """            if type == .upArrow {
                showControls()
                return
            }
"""


def contract(source):
    if source.count(START) != 1 or source.count(END) != 1:
        raise ValueError("Remote handler anchors changed")
    body = source.split(START, 1)[1].split(END, 1)[0]
    # These are fixed source anchors, not a general Swift parser. Comments are
    # ignored only inside this source-contract boundary, never executed as code.
    code = re.sub(r"//[^\n]*", "", body)
    hidden = "        if controlsHidden {"
    if code.count(hidden) != 1:
        raise ValueError("Expected one hidden-controls input branch")
    before, after = code.split(hidden, 1)
    guards = ["if stillWatching {", "if showStreamQR {", "if refinding {",
              "if loadFailed {", "if showOptions {"]
    indices = [before.index(guard) for guard in guards]
    if indices != sorted(indices):
        raise ValueError("Original modal/failure/panel ordering changed")
    if "if type == .upArrow {" in before:
        raise ValueError("Up may not bypass original input owners")
    immediate = re.match(r"\s*if type == \.upArrow\s*\{\s*showControls\(\)\s*return\s*\}", after)
    if immediate is None:
        raise ValueError("Hidden Up must reveal and return before prompt getters")
    remainder = after[immediate.end():]
    if "if let displayed = visibleEpisodeEnd {" not in remainder or "case .play: playDisplayedNextEpisode()" not in remainder:
        raise ValueError("Original Up Next prompt input owner missing")
    if "if let seg = skipPillSegment, autoSkipRemaining(for: seg) != nil {" not in remainder:
        raise ValueError("Original skip prompt input owner missing")
    if "case .upArrow: vertical(-1)" not in remainder:
        raise ValueError("Visible Up navigation missing")


class HiddenUpRevealContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = PLAYER.read_text()
        if cls.source.count(FAST) != 1:
            raise ValueError("Expected exact single fast path in actual source")

    def test_actual_hidden_up_precedes_prompt_episode_inventory(self):
        contract(self.source)

    def test_rejects_original_expensive_fallthrough(self):
        with self.assertRaises(ValueError):
            contract(self.source.replace(FAST, "", 1))

    def test_rejects_moving_fast_path_after_up_next_lookup(self):
        mutant = self.source.replace(FAST, "", 1).replace(
            "            if let displayed = visibleEpisodeEnd {",
            "            if let displayed = visibleEpisodeEnd {\n" + FAST, 1)
        self.assertEqual(mutant.count(FAST), 1)
        with self.assertRaises(ValueError):
            contract(mutant)

    def test_rejects_consuming_down_instead_of_up(self):
        with self.assertRaises(ValueError):
            contract(self.source.replace(FAST, FAST.replace(".upArrow", ".downArrow"), 1))

    def test_rejects_reveal_without_return(self):
        with self.assertRaises(ValueError):
            contract(self.source.replace(FAST, FAST.replace("                return\n", ""), 1))

    def test_rejects_fast_path_before_original_input_owners(self):
        mutant = self.source.replace(FAST, "", 1).replace(START, START + "\n" + FAST, 1)
        with self.assertRaises(ValueError):
            contract(mutant)


VISIBLE_MENU = "            if scrubbing { cancelScrub() } else { withAnimation { showInfo = false } }\n"
HIDDEN_MENU = "                else { saveProgress(at: currentTime); leavePlayback() }\n"
# The bar stays while paused or while VoiceOver runs (PlayerBarAutoHide); when it does hide, it is still this
# one statement that only clears showInfo.
AUTO_HIDE = """                if PlayerBarAutoHide.hides(shown: showInfo, optionsOpen: showOptions, loadFailed: loadFailed,
                                           deadlinePassed: Date() >= hideDeadline, paused: isPaused,
                                           voiceOverRunning: PlayerAssistiveTechnology.voiceOverRunning) {
                    withAnimation { showInfo = false }
                }
"""


def menu_contract(source):
    if source.count(START) != 1 or source.count(END) != 1:
        raise ValueError("Remote handler anchors changed")
    body = source.split(START, 1)[1].split(END, 1)[0]
    code = re.sub(r"//[^\n]*", "", body)
    hidden = "        if controlsHidden {"
    if code.count(hidden) != 1:
        raise ValueError("Expected one hidden-controls input branch")
    hidden_branch, visible = code.split(hidden, 1)[1].rsplit("        switch type {", 1)
    if HIDDEN_MENU not in hidden_branch:
        raise ValueError("Menu with the bar hidden must save progress and leave playback")
    menu = re.match(r"\s*case \.menu:\s*\n(.*\n)\s*case \.playPause: toggle\(\)", visible)
    if menu is None or menu.group(1) != VISIBLE_MENU:
        raise ValueError("Menu with the bar shown must cancel a scrub, else hide the bar")
    if "leavePlayback()" in visible:
        raise ValueError("The shown bar may not leave playback on its first Menu press")
    # The dismissal is the auto-hide loop's own statement, so both leave the same state behind.
    if source.count(AUTO_HIDE) != 1:
        raise ValueError("Auto-hide no longer hides the bar through showInfo alone")


class VisibleMenuDismissContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = PLAYER.read_text()
        if cls.source.count(VISIBLE_MENU) != 1 or cls.source.count(HIDDEN_MENU) != 1:
            raise ValueError("Expected exact single Menu handlers in actual source")

    def test_actual_menu_hides_the_shown_bar_then_leaves_when_hidden(self):
        menu_contract(self.source)

    def test_rejects_leaving_playback_from_the_shown_bar(self):
        mutant = self.source.replace(
            VISIBLE_MENU,
            "            if scrubbing { cancelScrub() } else { saveProgress(at: currentTime); leavePlayback() }\n", 1)
        with self.assertRaises(ValueError):
            menu_contract(mutant)

    def test_rejects_hiding_the_bar_before_cancelling_a_scrub(self):
        mutant = self.source.replace(VISIBLE_MENU, "            withAnimation { showInfo = false }\n", 1)
        with self.assertRaises(ValueError):
            menu_contract(mutant)

    def test_rejects_a_hidden_menu_that_no_longer_leaves(self):
        mutant = self.source.replace(HIDDEN_MENU, "                else { showControls() }\n", 1)
        with self.assertRaises(ValueError):
            menu_contract(mutant)

    def test_rejects_an_auto_hide_that_resets_more_than_the_bar(self):
        mutant = self.source.replace(
            AUTO_HIDE, AUTO_HIDE.replace("showInfo = false }", "showInfo = false; selected = .play }"), 1)
        with self.assertRaises(ValueError):
            menu_contract(mutant)


if __name__ == "__main__":
    unittest.main()
