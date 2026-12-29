"""Player time label twins: the time beside the progress bar (Total, Time left, Ends at), the clock and the
hold speed are one shared contract. Source and fixture checks only; no compiler, simulator or network.

- The shared vectors are re-derived here from their written conventions by a small oracle of their own, so a
  vector that drifts from the rules fails even when every twin agrees with it.
- The three twins (Swift, Kotlin, TypeScript) define the same helpers, carry the same keys, defaults and copy,
  and their tests replay every vector group from the one fixture.
- The keys stay on the device: the web keeps its three fields out of every account sync list, Android keeps the
  keys out of its sync allowlist, and once an Apple setting writes a key, SettingsBackup.deviceLocalKeys lists it
  (an unknown synced key would leave "Some changes still need to sync." on screen for good).
- The web chrome and the desktop overlay use the shared helpers rather than formatting time of their own.
- No em or en dashes in any of these files.
"""
from pathlib import Path
import json
import math
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
VECTORS = ROOT / "scripts/tests/fixtures/player-time-label-vectors.json"
SWIFT = ROOT / "app/SourcesShared/PlayerTimeLabel.swift"
KOTLIN = ROOT / "android/app/src/main/kotlin/com/vortx/android/player/PlayerTimeLabel.kt"
WEB = ROOT / "webapp/src/lib/playerTimeLabel.ts"
SWIFT_TEST = ROOT / "app/Tests/PlayerTimeLabelTests.swift"
KOTLIN_TEST = ROOT / "android/app/src/test/kotlin/com/vortx/android/player/PlayerTimeLabelTest.kt"
WEB_TEST = ROOT / "webapp/src/lib/playerTimeLabel.test.mjs"
RUNNER = ROOT / "scripts/test-player-time-label.sh"
WEB_CONTROLS = ROOT / "webapp/src/lib/playerControls.ts"
WEB_OVERLAY = ROOT / "webapp/src/lib/nativePlayer.ts"
WEB_SETTINGS = ROOT / "webapp/src/lib/settings.ts"
WEB_SETTINGS_VIEW = ROOT / "webapp/src/views/settings.ts"
WEB_SYNC_FILES = [ROOT / "webapp/src/lib" / name for name in ("account.ts", "syncSettings.ts", "nativeHostEdits.ts")]
APPLE_BACKUP = ROOT / "app/SourcesShared/SettingsBackup.swift"
ANDROID_BACKUP = ROOT / "android/app/src/main/kotlin/com/vortx/android/backup/SettingsBackup.kt"
NEW_FILES = [VECTORS, SWIFT, KOTLIN, WEB, SWIFT_TEST, KOTLIN_TEST, WEB_TEST, RUNNER, Path(__file__).resolve(),
             ROOT / "webapp/src/lib/playerControls.keys.test.mjs", ROOT / "webapp/src/lib/tvnav.back.test.mjs",
             ROOT / "webapp/src/lib/nativePlayer.time.test.mjs", ROOT / "webapp/src/lib/settings.player-time.test.mjs",
             ROOT / "webapp/src/lib/domText.ts"]

# Every helper the contract names, in each twin's spelling of a function declaration.
HELPERS = [
    "parseTimeLabelMode", "nextTimeLabelMode", "parseShowClock", "parseHoldSpeed", "formatMediaTime",
    "spokenDuration", "remainingSeconds", "endsAtMs", "creditsStart", "creditsAtMs", "displayMinute",
    "clockMinute", "formatClock", "timeLabel", "clockLabel", "holdPill",
]
DECLARATION = {SWIFT: r"\bfunc {name}\(", KOTLIN: r"\bfun {name}\(", WEB: r"\bexport function {name}\("}
GROUPS = ["parseMode", "nextMode", "parseShowClock", "parseHoldSpeed", "holdPill", "formatMediaTime",
          "spokenDuration", "remainingSeconds", "formatClock", "endsAtMs", "creditsStart", "label", "clock",
          "clockStyle"]


def read(path):
    return path.read_text(encoding="utf-8")


def vectors():
    return json.loads(read(VECTORS))


# ---- the oracle: the conventions, written out once more ----

MODES = ["total", "remaining", "endsAt"]


def known(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def known_duration(duration):
    return known(duration) and duration > 0


def effective_position(position, duration):
    p = position if known(position) else 0.0
    return min(max(p, 0.0), duration)


def effective_rate(rate):
    return rate if known(rate) and rate > 0 else 1.0


def floor_seconds(seconds):
    return math.floor(seconds) if known(seconds) and seconds > 0 else 0


def format_media_time(seconds):
    s = floor_seconds(seconds)
    h, m, x = s // 3600, (s // 60) % 60, s % 60
    return f"{h}:{m:02d}:{x:02d}" if h else f"{m}:{x:02d}"


def plural(count, unit):
    return f"{count} {unit}" + ("" if count == 1 else "s")


def spoken_duration(seconds):
    s = floor_seconds(seconds)
    h, m, x = s // 3600, (s // 60) % 60, s % 60
    if h:
        return plural(h, "hour") + (" " + plural(m, "minute") if m else "")
    if m:
        return plural(m, "minute") + (" " + plural(x, "second") if x else "")
    return plural(x, "second")


def remaining_seconds(position, duration):
    if not known_duration(duration):
        return None
    return max(0, math.floor(duration) - math.floor(effective_position(position, duration)))


def ends_at_ms(now, position, duration, rate):
    if not known_duration(duration):
        return None
    left = duration - effective_position(position, duration)
    return now + math.floor(left * 1000 / effective_rate(rate) + 0.5)


def credits_start(segments, position, duration):
    end = duration if known_duration(duration) else math.inf
    at = effective_position(position, duration) if known_duration(duration) else (position if known(position) else 0.0)
    starts = [s["start"] for s in segments or [] if s["kind"] == "credits" and known(s["start"]) and at < s["start"] < end]
    return min(starts) if starts else None


def format_clock(hour, minute, clock):
    if clock["uses24Hour"]:
        return f"{hour:02d}:{minute:02d}"
    time = f"{hour % 12 or 12}:{minute:02d}"
    symbol = clock["am"] if hour < 12 else clock["pm"]
    if not symbol:
        return time
    return f"{symbol} {time}" if clock["periodBefore"] else f"{time} {symbol}"


def local_time(minute_ms, offset):
    t = minute_ms // 60000 + offset
    minute_of_day = t % 1440
    return minute_of_day // 60, minute_of_day % 60


def display_minute(ms):
    return (ms + 30000) // 60000 * 60000


def fill(template, key, value):
    return template.replace("{" + key + "}", value)


def label(v, copy):
    duration = v["durationSeconds"]
    if not known_duration(duration):
        return None
    clock_at = lambda ms: format_clock(*local_time(display_minute(ms), v["utcOffsetMinutes"]), v["clock"])
    if v["mode"] == "remaining":
        left = remaining_seconds(v["positionSeconds"], duration)
        return {"text": "-" + format_media_time(left), "accessibility": fill(copy["REMAINING_A11Y"], "d", spoken_duration(left)),
                "credits": None, "creditsAccessibility": None}
    if v["mode"] == "endsAt":
        end = clock_at(ends_at_ms(v["nowMs"], v["positionSeconds"], duration, v["rate"]))
        start = credits_start(v.get("segments"), v["positionSeconds"], duration)
        credits = None
        if start is not None:
            left = start - effective_position(v["positionSeconds"], duration)
            credits = clock_at(v["nowMs"] + math.floor(left * 1000 / effective_rate(v["rate"]) + 0.5))
        return {"text": fill(copy["ENDS"], "t", end), "accessibility": fill(copy["ENDS_A11Y"], "t", end),
                "credits": None if credits is None else fill(copy["CREDITS"], "t", credits),
                "creditsAccessibility": None if credits is None else fill(copy["CREDITS_A11Y"], "t", credits)}
    return {"text": format_media_time(duration), "accessibility": fill(copy["TOTAL_A11Y"], "d", spoken_duration(duration)),
            "credits": None, "creditsAccessibility": None}


def parse_hold_speed(raw, choices, default):
    if not known(raw):
        return default
    for choice in choices:
        if abs(raw - choice) <= 0.001:
            return float(choice)
    return default


def speed_text(speed):
    return f"{speed:g}"


class VectorOracle(unittest.TestCase):
    """The fixture agrees with its own written rules."""

    def setUp(self):
        self.v = vectors()

    def test_header_keys_and_owner_defaults(self):
        self.assertEqual(self.v["schema"], "vortx.player-time-label.vectors")
        keys = self.v["keys"]
        self.assertEqual(keys["timeLabelMode"], {"native": "vortx.player.timeLabelMode", "web": "timeLabelMode",
                                                 "default": "total", "values": MODES})
        self.assertEqual(keys["showClock"]["native"], "vortx.player.showClock")
        self.assertEqual(keys["showClock"]["default"], True, "the clock is on unless the viewer turns it off")
        self.assertEqual(keys["holdSpeed"]["native"], "vortx.player.holdSpeed")
        self.assertEqual(keys["holdSpeed"]["default"], 2.0)
        self.assertEqual(keys["holdSpeed"]["choices"], [1.5, 2.0, 2.5, 3.0])
        self.assertEqual(sorted(GROUPS), sorted(k for k, value in self.v.items() if isinstance(value, list)))

    def test_parsers(self):
        for case in self.v["parseMode"]:
            expected = case["raw"] if isinstance(case["raw"], str) and case["raw"] in MODES else "total"
            self.assertEqual(case["mode"], expected, case["id"])
        for case in self.v["nextMode"]:
            self.assertEqual(case["next"], MODES[(MODES.index(case["mode"]) + 1) % 3])
        for case in self.v["parseShowClock"]:
            self.assertEqual(case["showClock"], case["raw"] is not False, case["id"])
        speed = self.v["keys"]["holdSpeed"]
        for case in self.v["parseHoldSpeed"]:
            self.assertEqual(case["holdSpeed"], parse_hold_speed(case["raw"], speed["choices"], speed["default"]), case["id"])
        for case in self.v["holdPill"]:
            s = speed_text(case["speed"])
            self.assertEqual(case["text"], fill(self.v["copy"]["HOLD_PILL"], "s", s))
            self.assertEqual(case["accessibility"], fill(self.v["copy"]["HOLD_PILL_A11Y"], "s", s))

    def test_media_times(self):
        for case in self.v["formatMediaTime"]:
            self.assertEqual(case["text"], format_media_time(case["seconds"]), case["id"])
        for case in self.v["spokenDuration"]:
            self.assertEqual(case["text"], spoken_duration(case["seconds"]), case["id"])
        for case in self.v["remainingSeconds"]:
            self.assertEqual(case["remainingSeconds"], remaining_seconds(case["positionSeconds"], case["durationSeconds"]), case["id"])

    def test_wall_clock_times(self):
        for case in self.v["endsAtMs"]:
            self.assertEqual(case["endsAtMs"], ends_at_ms(case["nowMs"], case["positionSeconds"], case["durationSeconds"], case["rate"]), case["id"])
        for case in self.v["creditsStart"]:
            self.assertEqual(case["creditsStart"], credits_start(case["segments"], case["positionSeconds"], case["durationSeconds"]), case["id"])
        for case in self.v["formatClock"]:
            self.assertEqual(case["text"], format_clock(case["hour"], case["minute"], case["clock"]), case["id"])
        for case in self.v["clock"]:
            text = format_clock(*local_time(case["nowMs"] // 60000 * 60000, case["utcOffsetMinutes"]), case["clock"])
            self.assertEqual(case["text"], text, case["id"])
            self.assertEqual(case["accessibility"], fill(self.v["copy"]["CLOCK_A11Y"], "t", text), case["id"])

    def test_clock_styles(self):
        # Locale data, so the oracle checks only the shape: a 24 hour locale shows no period, so it has no side. The
        # flexible day period locales stay in the group so no twin can read them as 24 hour again.
        cases = self.v["clockStyle"]
        for case in cases:
            self.assertIsInstance(case["locale"], str, case["id"])
            self.assertIsInstance(case["uses24Hour"], bool, case["id"])
            if case["uses24Hour"]:
                self.assertIsNone(case["periodBefore"], case["id"])
            else:
                self.assertIn(case["periodBefore"], (True, False, None), case["id"])
        twelve = {case["locale"] for case in cases if not case["uses24Hour"]}
        self.assertTrue({"zh-TW", "hi-IN", "ur-PK"} <= twelve, "the flexible day period locales are 12 hour")

    def test_labels(self):
        for case in self.v["label"]:
            self.assertEqual(case["label"], label(case, self.v["copy"]), case["id"])


class Twins(unittest.TestCase):
    """The three twins carry one contract, and their tests replay all of it."""

    def setUp(self):
        self.v = vectors()

    def test_every_twin_defines_every_helper(self):
        for path, pattern in DECLARATION.items():
            text = read(path)
            for name in HELPERS:
                self.assertRegex(text, pattern.format(name=name), f"{path.name} defines {name}")

    def test_keys_defaults_and_copy_match(self):
        keys = self.v["keys"]
        swift, kotlin, web = read(SWIFT), read(KOTLIN), read(WEB)
        for key in keys.values():
            for text, name in ((swift, "Swift"), (kotlin, "Kotlin"), (web, "TypeScript")):
                self.assertIn(f'"{key["native"]}"', text, f"{name} names {key['native']}")
            self.assertIn(f'"{key["web"]}"', web)
        self.assertRegex(swift, r"static let defaultMode: Mode = \.total")
        self.assertRegex(swift, r"static let defaultShowClock = true")
        self.assertRegex(swift, r"static let defaultHoldSpeed(: Double)? = 2(\.0)?\b")
        self.assertRegex(kotlin, r"DEFAULT_MODE\b.*= Mode\.TOTAL")
        self.assertRegex(kotlin, r"DEFAULT_SHOW_CLOCK\b.*= true")
        self.assertRegex(kotlin, r"DEFAULT_HOLD_SPEED\b.*= 2\.0")
        self.assertRegex(web, r'DEFAULT_TIME_LABEL_MODE: TimeLabelMode = "total"')
        self.assertRegex(web, r"DEFAULT_SHOW_CLOCK = true")
        self.assertRegex(web, r"DEFAULT_HOLD_SPEED = 2\b")
        for text, name in ((swift, "Swift"), (kotlin, "Kotlin"), (web, "TypeScript")):
            for key, value in self.v["copy"].items():
                self.assertRegex(text, rf'\b{key}\b"?\s*[:=to(]*\s*"{re.escape(value)}"', f"{name} carries {key} word for word")

    def test_every_twin_test_replays_every_group(self):
        for path in (SWIFT_TEST, KOTLIN_TEST, WEB_TEST):
            text = read(path)
            self.assertIn("player-time-label-vectors.json", text, f"{path.name} reads the shared fixture")
            for group in GROUPS:
                if path == SWIFT_TEST:
                    # The Swift test decodes the file into a struct: each group is a field, then a loop over it.
                    self.assertRegex(text, rf"\blet {group}: \[", f"{path.name} decodes {group}")
                    self.assertRegex(text, rf"\bin file\.{group} \{{", f"{path.name} replays {group}")
                elif path == WEB_TEST:
                    self.assertRegex(text, rf"\bof vectors\.{group}\)", f"{path.name} replays {group}")
                else:
                    self.assertRegex(text, rf'\beach\("{group}"\)', f"{path.name} replays {group}")

    def test_the_apple_runner_checks_every_apple_platform(self):
        runner = read(RUNNER)
        self.assertTrue(runner.startswith("#!/"), "the runner has a shebang")
        for target in ("arm64-apple-tvos18.0", "arm64-apple-ios16.0", "arm64-apple-macos14.0", "VORTX_NO_EMBEDDED_SERVER"):
            self.assertIn(target, runner)


class DeviceLocal(unittest.TestCase):
    """The keys never sync: they follow the screen and the remote in the viewer's hand."""

    FIELDS = ("timeLabelMode", "showClock", "holdSpeed")
    NATIVE = ("vortx.player.timeLabelMode", "vortx.player.showClock", "vortx.player.holdSpeed")

    def test_web_sync_files_never_name_the_fields(self):
        for path in WEB_SYNC_FILES:
            text = read(path)
            for field in self.FIELDS:
                self.assertNotIn(field, text, f"{path.name} names {field}")

    def test_android_sync_allowlist_leaves_the_keys_out(self):
        text = read(ANDROID_BACKUP)
        start = text.index("val SYNCABLE_SETTING_TYPES")
        allowlist = text[start:text.index("\n    )", start)]
        for key in self.NATIVE + ("PlayerTimeLabel.KEY_",):
            self.assertNotIn(key, allowlist)

    def test_an_apple_setting_that_writes_a_key_is_listed_as_device_local(self):
        writers = []
        for path in (ROOT / "app").rglob("*.swift"):
            if path in (SWIFT, SWIFT_TEST) or "/build/" in str(path):
                continue
            text = read(path)
            if "PlayerTimeLabelCore.Keys." in text or any(f'"{key}"' in text for key in self.NATIVE):
                writers.append(path)
        if not writers:
            return  # nothing stores the keys yet: the player and its settings rows come later
        backup = read(APPLE_BACKUP)
        start = backup.index("static let deviceLocalKeys: Set<String> = [")
        local = backup[start:backup.index("\n    ]", start)]
        for key, name in zip(self.NATIVE, ("timeLabelMode", "showClock", "holdSpeed")):
            self.assertTrue(f'"{key}"' in local or f"PlayerTimeLabelCore.Keys.{name}" in local,
                            f"{key} is written by {[p.name for p in writers]} but syncs")


class WebUsesTheHelpers(unittest.TestCase):
    def test_chrome_overlay_and_settings_import_the_shared_helpers(self):
        self.assertRegex(read(WEB_CONTROLS), r'from "\./playerTimeLabel"')
        self.assertRegex(read(WEB_OVERLAY), r'from "\./playerTimeLabel"')
        self.assertRegex(read(WEB_SETTINGS), r'from "\./playerTimeLabel"')
        self.assertRegex(read(WEB_SETTINGS_VIEW), r'from "\.\./lib/playerTimeLabel"')
        for path in (WEB_CONTROLS, WEB_OVERLAY):
            text = read(path)
            for name in ("timeLabel(", "clockLabel(", "clockStyleFor(", "deviceLocalTime"):
                self.assertIn(name, text, f"{path.name} uses {name}")


class Writing(unittest.TestCase):
    # Built from code points so this file holds neither character itself.
    DASHES = {"em": chr(0x2014), "en": chr(0x2013)}

    def test_no_em_or_en_dashes(self):
        for path in NEW_FILES:
            text = read(path)
            for name, dash in self.DASHES.items():
                self.assertNotIn(dash, text, f"{path.name} has an {name} dash")


if __name__ == "__main__":
    unittest.main()
