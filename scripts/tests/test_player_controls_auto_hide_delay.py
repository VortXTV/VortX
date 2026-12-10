"""One wait for the player control bar on every device.

Source contract: the bar leaves 3 seconds after the last input on Apple TV, on
iPhone, iPad and Mac, and on Android phones and TVs. Each client names that wait
once and arms its deadline from the name, so the clients cannot drift apart.
This reads source text; it is not rendered UI evidence.
"""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
TV = ROOT / "app/SourcesTV/TVPlayerView.swift"
APPLE = ROOT / "app/Sources/PlayerScreen.swift"
ANDROID = ROOT / "android/app/src/main/kotlin/com/vortx/android/player/PlayerScreen.kt"
WAIT_SECONDS = 3.0

SWIFT_DELAY = re.compile(r"^    private static let controlsAutoHideSeconds: TimeInterval = (\d+(?:\.\d+)?)$", re.M)
TV_ARM = """    private func scheduleHide() {
        hideDeadline = Date().addingTimeInterval(Self.controlsAutoHideSeconds)
    }
"""
TV_SCRUB_SETTLE = re.compile(
    r"scrubCommit = Task \{ @MainActor in\s*try\? await Task\.sleep\(for: \.milliseconds\((\d+)\)\)")
APPLE_ARMS = [
    "        controlsHideClock.deadline = ProcessInfo.processInfo.systemUptime + Self.controlsAutoHideSeconds\n",
    "        controlsHideClock.deadline = now + Self.controlsAutoHideSeconds\n",
]
ANDROID_DELAY = re.compile(r"^private const val (TV_CONTROLS_AUTO_HIDE_MS|CONTROLS_AUTO_HIDE_MS) = ([0-9_]+)L$", re.M)
ANDROID_PICK = "    val controlsAutoHideMs = if (isTvPlayer) TV_CONTROLS_AUTO_HIDE_MS else CONTROLS_AUTO_HIDE_MS\n"
ANDROID_WAIT = "        delay(controlsAutoHideMs)\n        controlsVisible = false\n"


def swift_delay(source, client):
    delays = SWIFT_DELAY.findall(source)
    if len(delays) != 1:
        raise ValueError("%s: expected one named control bar wait" % client)
    if float(delays[0]) != WAIT_SECONDS:
        raise ValueError("%s: the control bar must leave %s seconds after the last input" % (client, WAIT_SECONDS))


def tv_contract(source):
    swift_delay(source, "Apple TV")
    if source.count(TV_ARM) != 1:
        raise ValueError("Apple TV: scheduleHide must arm the deadline from the named wait")
    if len(re.findall(r"hideDeadline = Date\(\)", source)) != 1:
        raise ValueError("Apple TV: only scheduleHide may arm the deadline")
    settle = TV_SCRUB_SETTLE.findall(source)
    if len(settle) != 1:
        raise ValueError("Apple TV: expected one scrub settle delay")
    # A scrub commits on its own before the bar can leave, so the bar never hides over a pending seek.
    if int(settle[0]) >= WAIT_SECONDS * 1000:
        raise ValueError("Apple TV: a scrub must settle before the bar can leave")


def apple_contract(source):
    swift_delay(source, "iPhone, iPad and Mac")
    if source.count(APPLE_ARMS[0]) != 2 or source.count(APPLE_ARMS[1]) != 1:
        raise ValueError("iPhone, iPad and Mac: every deadline must be armed from the named wait")
    if len(re.findall(r"controlsHideClock\.deadline = ", source)) != 3:
        raise ValueError("iPhone, iPad and Mac: a deadline is armed outside the three known owners")


def android_contract(source):
    delays = dict(ANDROID_DELAY.findall(source))
    if sorted(delays) != ["CONTROLS_AUTO_HIDE_MS", "TV_CONTROLS_AUTO_HIDE_MS"]:
        raise ValueError("Android: expected the phone and TV waits")
    for name, value in delays.items():
        if int(value.replace("_", "")) != WAIT_SECONDS * 1000:
            raise ValueError("Android: %s must be %s seconds" % (name, WAIT_SECONDS))
    if source.count(ANDROID_PICK) != 1 or source.count(ANDROID_WAIT) != 1:
        raise ValueError("Android: the auto-hide must wait on the named value")


class ControlBarWaitContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tv = TV.read_text()
        cls.apple = APPLE.read_text()
        cls.android = ANDROID.read_text()

    def changed(self, source, before, after):
        mutant = source.replace(before, after, 1)
        self.assertTrue(mutant != source, "the mutation must change the source")
        return mutant

    def test_every_client_waits_three_seconds(self):
        tv_contract(self.tv)
        apple_contract(self.apple)
        android_contract(self.android)

    def test_rejects_a_longer_wait_on_apple_tv(self):
        for value in ("8", "5", "3.5"):
            with self.assertRaises(ValueError):
                tv_contract(self.changed(self.tv, "controlsAutoHideSeconds: TimeInterval = 3\n",
                                         "controlsAutoHideSeconds: TimeInterval = %s\n" % value))

    def test_rejects_a_literal_deadline_on_apple_tv(self):
        with self.assertRaises(ValueError):
            tv_contract(self.changed(self.tv, "addingTimeInterval(Self.controlsAutoHideSeconds)",
                                     "addingTimeInterval(8)"))

    def test_rejects_a_second_place_that_arms_the_apple_tv_deadline(self):
        with self.assertRaises(ValueError):
            tv_contract(self.changed(
                self.tv, "    private func flashControls() {",
                "    private func flashControls() {\n        hideDeadline = Date().addingTimeInterval(30)"))

    def test_rejects_a_scrub_that_outlives_the_apple_tv_bar(self):
        mutant, count = TV_SCRUB_SETTLE.subn(
            lambda match: match.group(0).replace("milliseconds(%s)" % match.group(1), "milliseconds(6000)"),
            self.tv)
        self.assertEqual(count, 1)
        with self.assertRaises(ValueError):
            tv_contract(mutant)

    def test_rejects_the_old_four_second_wait_on_iphone_ipad_and_mac(self):
        with self.assertRaises(ValueError):
            apple_contract(self.changed(self.apple, "controlsAutoHideSeconds: TimeInterval = 3\n",
                                        "controlsAutoHideSeconds: TimeInterval = 4\n"))

    def test_rejects_a_literal_deadline_on_iphone_ipad_and_mac(self):
        for arm in APPLE_ARMS:
            with self.assertRaises(ValueError):
                apple_contract(self.changed(self.apple, arm, arm.replace("Self.controlsAutoHideSeconds", "4")))

    def test_rejects_the_old_android_phone_wait(self):
        with self.assertRaises(ValueError):
            android_contract(self.changed(self.android, "private const val CONTROLS_AUTO_HIDE_MS = 3_000L",
                                          "private const val CONTROLS_AUTO_HIDE_MS = 3_500L"))

    def test_rejects_a_longer_android_tv_wait(self):
        with self.assertRaises(ValueError):
            android_contract(self.changed(self.android, "private const val TV_CONTROLS_AUTO_HIDE_MS = 3_000L",
                                          "private const val TV_CONTROLS_AUTO_HIDE_MS = 5_000L"))

    def test_rejects_an_android_wait_that_ignores_the_named_value(self):
        with self.assertRaises(ValueError):
            android_contract(self.changed(self.android, "        delay(controlsAutoHideMs)\n",
                                          "        delay(5_000L)\n"))


if __name__ == "__main__":
    unittest.main()
