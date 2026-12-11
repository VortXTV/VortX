"""Subtitle timing twins (design section 7, task A5): the two Apple player surfaces wire the timing coordinator
the same way. Source checks only; no compiler, simulator or network.

- The same coordinator calls appear in PlayerScreen.swift and TVPlayerView.swift.
- Neither surface assigns a subtitle delay of its own or calls setSubDelay outside the coordinator's effect
  handler (`subtitleTimingPort`), and the community seed flag is gone.
- Neither contains the removed "Auto-align" rows.
- Both renderers draw status rows as status rows: not capitalised, up to two lines, never focusable.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "app/Sources/PlayerScreen.swift"
TV = ROOT / "app/SourcesTV/TVPlayerView.swift"
COORDINATOR = ROOT / "app/SourcesShared/SubtitleTimingCoordinator.swift"

# Calls every surface must make: binding the player, the load boundary, every mount, the player's events, the
# community seed, the steps, the end of a subtitle, the Timing page and its rows, and the teardown flush.
REQUIRED_CALLS = {
    "bind", "didLoad", "didMount", "didReceive", "communityShiftArrived", "nudge", "subtitleEnded", "page",
    "perform", "flush",
}
HANDLER = "private func subtitleTimingPort("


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
        ios, tv = coordinator_calls(self.ios), coordinator_calls(self.tv)
        self.assertTrue(REQUIRED_CALLS <= ios, f"PlayerScreen.swift lacks {sorted(REQUIRED_CALLS - ios)}")
        self.assertTrue(REQUIRED_CALLS <= tv, f"TVPlayerView.swift lacks {sorted(REQUIRED_CALLS - tv)}")
        self.assertEqual(ios, tv, "the two surfaces call the coordinator differently")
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
        # The audio delay keeps its own Sync header on both surfaces.
        self.assertTrue_in('Row(label: String(localized: "Sync"), isHeader: true)', self.ios)
        self.assertTrue_in('OptionRow(label: String(localized: "Sync"), isHeader: true)', self.tv)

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
        self.assertTrue_in(".lineLimit(2)", branch)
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
        self.assertTrue_in(".lineLimit(2)", branch)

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


if __name__ == "__main__":
    unittest.main()
