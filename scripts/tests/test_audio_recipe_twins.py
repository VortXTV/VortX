"""Audio recipe twins: the Normal, Dialogue and Night presets of the VortX Player are one table
(scripts/tests/fixtures/audio-recipes-v1.json), and every copy of a recipe is pinned to it. Source and fixture
checks only; no compiler, player, device or network.

- The table agrees with its own written rules (ids, native numbers, graph shape, no volume, mixing or delay).
- The copies agree with the table: the Swift preset enum, the Kotlin preset enum (its JNI numbers), the Android
  mpv seam (audio_preset.cpp) and the seam's host harness, which keeps its own expected bytes on purpose.
- The checks are shown to catch drift: a one character change in any copy is reported.
- The note on a preset row names the player the source is playing on, with the names the Player Engine menus
  use, and never calls a player "the Dolby Vision player".
- The Swift and Kotlin tests read the table, the Apple runner hands it to the Swift test, and the Apple runner
  runs this check.
- No em or en dashes in any of these files.
"""
from pathlib import Path
import json
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
RECIPES = ROOT / "scripts/tests/fixtures/audio-recipes-v1.json"
SWIFT = ROOT / "app/SourcesShared/PlayerSessionAudioPreset.swift"
SWIFT_TEST = ROOT / "app/Tests/PlayerSessionAudioPresetTests.swift"
SWIFT_RUNNER = ROOT / "scripts/test-player-session-audio-presets.sh"
KOTLIN = ROOT / "android/app/src/main/kotlin/com/vortx/android/player/SessionAudioPreset.kt"
KOTLIN_TEST = ROOT / "android/app/src/test/kotlin/com/vortx/android/player/SessionAudioPresetRecipeTest.kt"
SEAM = ROOT / "android/mpv-seam/src/main/cpp/audio_preset.cpp"
SEAM_HARNESS = ROOT / "android/mpv-seam/src/test/cpp/audio_preset_transaction_test.cpp"
ANDROID_STRINGS = ROOT / "android/app/src/main/res/values/strings.xml"
ANDROID_LAUNCH = ROOT / "android/app/src/main/kotlin/com/vortx/android/player/PlayerLaunchPolicy.kt"
ANDROID_SCREEN = ROOT / "android/app/src/main/kotlin/com/vortx/android/player/PlayerScreen.kt"
APPLE_PHONE_PLAYER = ROOT / "app/Sources/PlayerScreen.swift"
APPLE_TV_PLAYER = ROOT / "app/SourcesTV/TVPlayerView.swift"
NEW_OR_CHANGED = [RECIPES, Path(__file__).resolve(), SWIFT, SWIFT_TEST, SWIFT_RUNNER, KOTLIN_TEST]

IDS = ["normal", "dialogue", "night"]


def read(path):
    return path.read_text(encoding="utf-8")


def recipes():
    return json.loads(read(RECIPES))


def entry(table, graph):
    return f'{table["filterName"]}=[{graph}]'


def command_argument(table, graph):
    return f'@{table["filterLabel"]}:{entry(table, graph)}'


def graph_filters(graph):
    return [part.split("=", 1)[0] for part in graph.split(",")]


# ---- readers: each copy, in its own spelling ----

def block(text, start_pattern):
    """The text from a declaration's opening brace to its matching closing brace."""
    match = re.search(start_pattern, text)
    if not match:
        return None
    start = text.index("{", match.start())
    depth = 0
    for index in range(start, len(text)):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def swift_cases(body):
    """Swift switch arms of the form `case .name: "text"` or `case .name: nil`."""
    if body is None:
        return {}
    arms = {}
    for name, value in re.findall(r'case \.(\w+):\s*(nil|"(?:[^"\\]|\\.)*")', body):
        arms[name] = None if value == "nil" else value[1:-1]
    return arms


def swift_copy(text):
    enum = re.search(r"enum PlayerSessionAudioPreset: String, CaseIterable, Sendable \{\s*case ([\w, ]+)\n", text)
    label = re.search(r'static let filterLabel = "([^"]*)"', text)
    return {
        "ids": [name.strip() for name in enum.group(1).split(",")] if enum else None,
        "labels": swift_cases(block(text, r"\bvar label: String \{")),
        "graphs": swift_cases(block(text, r"\bvar graph: String\? \{")),
        "filterLabel": label.group(1) if label else None,
        "players": swift_cases(block(text, r"\bvar playerName: String \{")),
    }


def kotlin_natives(text):
    enum = re.search(r"enum class SessionAudioPreset\(val nativeValue: Int\) \{\s*([^;]*);", text)
    if not enum:
        return None
    return {name.lower(): int(value) for name, value in re.findall(r"([A-Z]+)\((\d+)\)", enum.group(1))}


def c_strings(text):
    """constexpr char NAME[] = "..." "...";  with adjacent literals joined, as the C++ compiler joins them."""
    strings = {}
    for name, literals in re.findall(r'constexpr char (\w+)\[\] =\s*((?:"(?:[^"\\]|\\.)*"\s*)+);', text):
        strings[name] = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', literals))
    return strings


def c_preset_enum(text):
    enum = re.search(r"enum Preset : int \{([^}]*)\}", text)
    if not enum:
        return None
    return {name.lower(): int(value) for name, value in re.findall(r"(\w+) = (\d+)", enum.group(1))}


def android_strings(text):
    return dict(re.findall(r'<string name="([\w.]+)">([^<]*)</string>', text))


# ---- the comparison every check and every drift case goes through ----

def drift(table, swift, kotlin, seam, harness):
    """Every disagreement between the table and the copies, as readable lines. Empty means in step."""
    problems = []
    presets = table["presets"]
    ids = [p["id"] for p in presets]
    by_id = {p["id"]: p for p in presets}
    graphs = {p["id"]: p["graph"] for p in presets}

    s = swift_copy(swift)
    if s["ids"] != ids:
        problems.append(f"Swift cases {s['ids']} are not {ids}")
    for pid in ids:
        if s["labels"].get(pid) != by_id[pid]["label"]:
            problems.append(f"Swift label for {pid} is {s['labels'].get(pid)!r}")
        if s["graphs"].get(pid, "missing") != graphs[pid]:
            problems.append(f"Swift graph for {pid} is {s['graphs'].get(pid, 'missing')!r}")
    if s["filterLabel"] != "@" + table["filterLabel"]:
        problems.append(f"Swift filterLabel is {s['filterLabel']!r}")

    natives = kotlin_natives(kotlin)
    if natives is None or list(natives) != ids or any(natives[pid] != by_id[pid]["native"] for pid in ids):
        problems.append(f"Kotlin native numbers are {natives}")

    seam_enum = c_preset_enum(seam)
    if seam_enum is None or list(seam_enum) != ids or any(seam_enum[pid] != by_id[pid]["native"] for pid in ids):
        problems.append(f"seam preset numbers are {seam_enum}")
    seam_strings = c_strings(seam)
    expected = {
        "LABEL": table["filterLabel"],
        "COMMAND_LABEL": "@" + table["filterLabel"],
        "DIALOGUE_GRAPH": graphs["dialogue"],
        "NIGHT_GRAPH": graphs["night"],
        "DIALOGUE_FILTER": command_argument(table, graphs["dialogue"]),
        "NIGHT_FILTER": command_argument(table, graphs["night"]),
    }
    for name, value in expected.items():
        if seam_strings.get(name) != value:
            problems.append(f"seam {name} is {seam_strings.get(name)!r}")

    harness_strings = c_strings(harness)
    for name, value in expected.items():
        twin = "k" + "".join(part.capitalize() for part in name.split("_"))
        if harness_strings.get(twin) != value:
            problems.append(f"harness {twin} is {harness_strings.get(twin)!r}")
    return problems


def copies():
    return read(SWIFT), read(KOTLIN), read(SEAM), read(SEAM_HARNESS)


class RecipeOracle(unittest.TestCase):
    """The table agrees with its own written rules."""

    def setUp(self):
        self.t = recipes()

    def test_header(self):
        self.assertEqual(self.t["schema"], "vortx.audio-recipes")
        self.assertEqual(self.t["version"], 1)
        self.assertEqual(self.t["filterName"], "lavfi")
        self.assertRegex(self.t["filterLabel"], r"^[a-z][a-z-]*$", "an mpv filter label: no @, colon or spaces")

    def test_presets_in_menu_order_with_their_jni_numbers(self):
        presets = self.t["presets"]
        self.assertEqual([p["id"] for p in presets], IDS)
        self.assertEqual([p["native"] for p in presets], list(range(len(IDS))))
        self.assertEqual([p["label"] for p in presets], [pid.capitalize() for pid in IDS])
        for p in presets:
            self.assertEqual(sorted(p), ["graph", "id", "label", "native"], p["id"])

    def test_normal_adds_nothing_and_the_others_are_plain_graphs(self):
        presets = {p["id"]: p for p in self.t["presets"]}
        self.assertIsNone(presets["normal"]["graph"], "Normal never adds a filter")
        for pid in ("dialogue", "night"):
            graph = presets[pid]["graph"]
            self.assertIsInstance(graph, str, pid)
            # Inside lavfi=[...] mpv needs no quoting: no brackets, quotes, separators or spaces of its own.
            self.assertRegex(graph, r"^[a-z]+=[a-z0-9=:.,]+$", pid)
            for name in graph_filters(graph):
                self.assertRegex(name, r"^[a-z]+$", pid)
                self.assertNotIn(name, self.t["forbiddenGraphFilters"], f"{pid} uses {name}")

    def test_todays_exact_recipes(self):
        # No audible change tonight: the table holds the recipes the players ship today, byte for byte.
        presets = {p["id"]: p for p in self.t["presets"]}
        self.assertEqual(command_argument(self.t, presets["dialogue"]["graph"]),
                         "@vortx-session-audio-preset:lavfi=[equalizer=f=1800:t=q:w=1:g=3,alimiter=limit=0.95:level=0]")
        self.assertEqual(command_argument(self.t, presets["night"]["graph"]),
                         "@vortx-session-audio-preset:lavfi=[acompressor=threshold=0.125:ratio=4:attack=20:release=250:makeup=1]")

    def test_players(self):
        players = self.t["players"]
        self.assertEqual(players["apple"]["vortxPlayer"], players["presets"])
        self.assertEqual(players["android"]["vortxPlayer"], players["presets"])
        self.assertEqual(sorted(players["apple"]), ["aetherEngine", "avPlayer", "vortxPlayer"])
        self.assertEqual(sorted(players["android"]), ["media3", "vortxPlayer"])


class Twins(unittest.TestCase):
    """Every copy of a recipe is the table's recipe."""

    def test_every_copy_matches_the_table(self):
        self.assertEqual(drift(recipes(), *copies()), [])

    def test_every_copy_is_read(self):
        # A reader that finds nothing must not pass by comparing nothing with nothing.
        swift, kotlin, seam, harness = copies()
        s = swift_copy(swift)
        self.assertEqual(len(s["labels"]), 3)
        self.assertEqual(len(s["graphs"]), 3)
        self.assertEqual(len(kotlin_natives(kotlin)), 3)
        self.assertEqual(len(c_preset_enum(seam)), 3)
        self.assertGreaterEqual(len(c_strings(seam)), 6)
        self.assertGreaterEqual(len(c_strings(harness)), 6)

    def test_swift_builds_the_filter_from_the_graph(self):
        # One graph literal per preset in Swift; the af entry is derived, so there is no second copy to drift.
        swift = read(SWIFT)
        filter_body = block(swift, r"\bvar filter: String\? \{")
        self.assertIsNotNone(filter_body)
        self.assertNotIn("equalizer", filter_body)
        self.assertNotIn("acompressor", filter_body)
        self.assertIn('"lavfi=[\\(', filter_body)
        for pid in ("dialogue", "night"):
            graph = next(p["graph"] for p in recipes()["presets"] if p["id"] == pid)
            self.assertEqual(swift.count(graph), 1, f"Swift spells the {pid} graph once")

    def test_android_menu_labels_match_the_table(self):
        strings = android_strings(read(ANDROID_STRINGS))
        for p in recipes()["presets"]:
            self.assertEqual(strings.get(f"player_audio_preset_{p['id']}"), p["label"], p["id"])


class DriftIsCaught(unittest.TestCase):
    """A one character change in any copy is reported."""

    def setUp(self):
        self.t = recipes()
        self.swift, self.kotlin, self.seam, self.harness = copies()

    def mutated(self, text, old, new):
        self.assertEqual(text.count(old), 1, f"the drift case needs exactly one {old!r}")
        return text.replace(old, new)

    def test_a_changed_swift_graph(self):
        swift = self.mutated(self.swift, "g=3,alimiter", "g=4,alimiter")
        self.assertTrue(any("Swift graph for dialogue" in p for p in drift(self.t, swift, self.kotlin, self.seam, self.harness)))

    def test_a_changed_swift_label(self):
        swift = self.mutated(self.swift, 'case .night: "Night"', 'case .night: "Late night"')
        self.assertTrue(any("Swift label for night" in p for p in drift(self.t, swift, self.kotlin, self.seam, self.harness)))

    def test_a_reordered_kotlin_enum(self):
        kotlin = self.mutated(self.kotlin, "DIALOGUE(1), NIGHT(2)", "DIALOGUE(2), NIGHT(1)")
        self.assertTrue(any("Kotlin" in p for p in drift(self.t, self.swift, kotlin, self.seam, self.harness)))

    def test_a_changed_seam_graph_split_across_lines(self):
        seam = self.mutated(self.seam, '"attack=20:release=250:makeup=1]"', '"attack=20:release=250:makeup=2]"')
        problems = drift(self.t, self.swift, self.kotlin, seam, self.harness)
        self.assertEqual(problems, ["seam NIGHT_FILTER is '@vortx-session-audio-preset:lavfi=[acompressor="
                                    "threshold=0.125:ratio=4:attack=20:release=250:makeup=2]'"])

    def test_a_changed_seam_number(self):
        seam = self.mutated(self.seam, "NIGHT = 2", "NIGHT = 3")
        self.assertTrue(any("seam preset numbers" in p for p in drift(self.t, self.swift, self.kotlin, seam, self.harness)))

    def test_a_changed_harness_expectation(self):
        harness = self.mutated(self.harness, '"equalizer=f=1800:t=q:w=1:g=3,alimiter=limit=0.95:level=0";',
                               '"equalizer=f=1800:t=q:w=1:g=3,alimiter=limit=0.9:level=0";')
        self.assertTrue(any("harness kDialogueGraph" in p for p in drift(self.t, self.swift, self.kotlin, self.seam, harness)))

    def test_a_changed_table(self):
        table = json.loads(json.dumps(self.t))
        table["presets"][2]["graph"] = table["presets"][2]["graph"].replace("ratio=4", "ratio=6")
        problems = drift(table, self.swift, self.kotlin, self.seam, self.harness)
        for copy in ("Swift graph for night", "seam NIGHT_GRAPH", "seam NIGHT_FILTER", "harness kNightGraph", "harness kNightFilter"):
            self.assertTrue(any(copy in p for p in problems), copy)


class HonestPlayerNote(unittest.TestCase):
    """A preset row on another player says which player the source is on, by the menu's own name for it."""

    def setUp(self):
        self.t = recipes()
        self.swift = read(SWIFT)

    def test_no_player_is_called_the_dolby_vision_player(self):
        self.assertNotIn("Dolby Vision player", self.swift)

    def test_swift_lane_names_are_the_table_names(self):
        enum = re.search(r"enum PlayerSessionAudioLane: String, CaseIterable, Sendable \{\s*case ([\w, ]+)\n", self.swift)
        self.assertIsNotNone(enum, "Swift has one lane type")
        self.assertEqual(sorted(name.strip() for name in enum.group(1).split(",")), sorted(self.t["players"]["apple"]))
        self.assertEqual(swift_copy(self.swift)["players"], self.t["players"]["apple"])

    def test_the_note_names_the_lane_and_the_presets_player(self):
        note = block(self.swift, r"\bstatic func unavailableNote\(on lane: PlayerSessionAudioLane\?\) -> String \{")
        self.assertIsNotNone(note)
        self.assertIn("lane.playerName", note)
        other = re.search(r'static let otherPlayerNote = "([^"]*)"', self.swift)
        self.assertIsNotNone(other)
        self.assertIn(self.t["players"]["presets"], other.group(1))
        self.assertRegex(self.swift, r"static let avPlayerUnavailable = otherPlayerNote\b",
                         "the menus' current name for the note carries the honest text until they pass their lane")

    def test_apple_menus_pass_the_player_the_source_is_on(self):
        lane = ("PlayerSessionAudioPresetState.unavailableNote(on: isAetherEngineActive ? .aetherEngine : "
                "(isAVPlayerActive ? .avPlayer : .vortxPlayer))")
        for path, rows in ((APPLE_PHONE_PLAYER, r"private var audioPresetRows: \[Row\] \{"),
                           (APPLE_TV_PLAYER, r"private var audioPresetRows: \[OptionRow\] \{")):
            menu = block(read(path), rows)
            self.assertIsNotNone(menu, f"{path.name} has its preset rows")
            self.assertTrue(lane in menu, f"{path.name} names AVPlayer, AetherEngine or a VortX Player that is not ready")
            self.assertFalse("avPlayerUnavailable" in menu, f"{path.name} no longer shows the note that names no player")

    def test_apple_menus_never_call_a_player_the_dolby_vision_player(self):
        for path in (APPLE_PHONE_PLAYER, APPLE_TV_PLAYER):
            source = read(path)
            self.assertFalse("Dolby Vision player" in source, f"{path.name} calls AVPlayer by its menu name")
            self.assertTrue("\"Audio sync isn't available on AVPlayer\"" in source,
                            f"{path.name} says audio sync is missing on AVPlayer")

    def test_apple_menus_use_the_same_player_names(self):
        apple = self.t["players"]["apple"]
        phone, tv = read(APPLE_PHONE_PLAYER), read(APPLE_TV_PLAYER)
        for name in apple.values():
            self.assertIn(f'label: "{name}"', phone, f"the iPhone, iPad and Mac Player Engine menu shows {name}")
            self.assertRegex(tv, rf'label: "{re.escape(name)}(  · |")', f"the Apple TV Player Engine menu shows {name}")

    def test_android_note_names_media3_as_its_menu_does(self):
        android = self.t["players"]["android"]
        note = android_strings(read(ANDROID_STRINGS))["player_audio_preset_media3_unavailable"]
        self.assertIn(f"the {android['media3']} player", note)
        launch = read(ANDROID_LAUNCH)
        for name in android.values():
            self.assertIn(f'label = "{name}"', launch)
        self.assertIn(f'"{android["media3"]}" else "{android["vortxPlayer"]}"', read(ANDROID_SCREEN))


class TestsReadTheTable(unittest.TestCase):
    def test_swift_test_and_runner(self):
        test = read(SWIFT_TEST)
        self.assertIn("audio-recipes-v1.json", test)
        for field in ("let filterName: String", "let filterLabel: String", "let presets: [Recipe]",
                      "let forbiddenGraphFilters: [String]", "let players: Players"):
            self.assertIn(field, test)
        runner = read(SWIFT_RUNNER)
        self.assertIn("scripts/tests/fixtures/audio-recipes-v1.json", runner)
        self.assertRegex(runner, r'"\$preset_receipt/checks" "\$preset_recipes"')
        for target in ("arm64-apple-tvos18.0", "arm64-apple-ios16.0", "arm64-apple-macos14.0", "VORTX_NO_EMBEDDED_SERVER"):
            self.assertIn(target, runner)
        # CI reaches this runner through scripts/test-apple-playback-recovery.sh, so running this check there puts
        # the Android seam, its harness, the Kotlin numbers and both menus' names under every Apple contracts run.
        self.assertIn('python3 -B "$preset_root/scripts/tests/test_audio_recipe_twins.py"', runner)

    def test_kotlin_test(self):
        test = read(KOTLIN_TEST)
        self.assertIn('sharedFixture("audio-recipes-v1.json")', test)
        for anchor in ("SessionAudioPreset.entries", "mpv-seam/src/main/cpp/audio_preset.cpp", "player_audio_preset_"):
            self.assertIn(anchor, test)


class Writing(unittest.TestCase):
    # Built from code points so this file holds neither character itself.
    DASHES = {"em": chr(0x2014), "en": chr(0x2013)}

    def test_no_em_or_en_dashes(self):
        for path in NEW_OR_CHANGED:
            text = read(path)
            for name, dash in self.DASHES.items():
                self.assertNotIn(dash, text, f"{path.name} has an {name} dash")


if __name__ == "__main__":
    unittest.main()
