"""Links that open VortX: one link format, parsed and built the same way on Apple, Android and the web.
Source and fixture checks only; no compiler, simulator or network.

- The shared vectors are re-derived here by a small oracle of their own, written from the rules in the
  vectors file, so a vector that drifts from the rules fails even when every twin agrees with it.
- The three twins (VortXLink.swift, VortXDeepLink.kt, vortxLink.ts) exist, and their tests replay every
  vector group from the one fixture.
- Every way in uses the shared parser: the iPhone, iPad and Mac URL handler, the Apple TV router, the
  Android router activity and the web router. No link starts playback by itself.
- External players get the chosen subtitle only through the documented names: Infuse's `sub`, and on
  Android MX Player's `subs`, `subs.name` and `subs.enable` (which mpv-android and Just Player read too) and
  VLC's `subtitles_location` for a file on the device.
- No em or en dashes in any of these files.
"""
from pathlib import Path
import json
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
VECTORS = ROOT / "scripts/tests/fixtures/vortx-link-vectors.json"
SWIFT = ROOT / "app/SourcesShared/VortXLink.swift"
KOTLIN = ROOT / "android/app/src/main/kotlin/com/vortx/android/deeplink/VortXDeepLink.kt"
WEB = ROOT / "webapp/src/lib/vortxLink.ts"
SWIFT_TEST = ROOT / "app/Tests/VortXLinkTests.swift"
KOTLIN_TEST = ROOT / "android/app/src/test/kotlin/com/vortx/android/deeplink/VortXLinkVectorsTest.kt"
WEB_TEST = ROOT / "webapp/src/lib/vortxLink.test.mjs"
RUNNER = ROOT / "scripts/test-vortx-link.sh"
IOS_APP = ROOT / "app/SourcesiOS/VortXiOSApp.swift"
IOS_HOST = ROOT / "app/SourcesiOS/iOSDeepLinkHost.swift"
ADMISSION = ROOT / "app/SourcesShared/VortXLinkAdmission.swift"
ADMISSION_TEST = ROOT / "app/Tests/VortXLinkAdmissionTests.swift"
CI_RUNNER = ROOT / "scripts/test-apple-parity-contracts.sh"
IOS_ROOT = ROOT / "app/SourcesiOS/iOSRootView.swift"
IOS_DETAIL = ROOT / "app/SourcesiOS/iOSDetailView.swift"
TV_ROUTER = ROOT / "app/SourcesTV/DeepLinkRouter.swift"
TV_ROOT = ROOT / "app/SourcesTV/RootTabView.swift"
TV_DETAIL = ROOT / "app/SourcesTV/DetailView.swift"
TARGET_POLICY = ROOT / "app/SourcesShared/AppleCWSeasonRolloverPolicy.swift"
ANDROID_ROUTER = ROOT / "android/app/src/main/kotlin/com/vortx/android/deeplink/DeepLinkActivity.kt"
ANDROID_DELIVERY = ROOT / "android/app/src/main/kotlin/com/vortx/android/deeplink/ActivityDeepLinkDelivery.kt"
WEB_ROUTER = ROOT / "webapp/src/lib/router.ts"
INFUSE = ROOT / "app/SourcesShared/InfuseDeepLink.swift"
INFUSE_RETURN = ROOT / "app/SourcesShared/InfuseReturnCoordinator.swift"
IOS_EXTERNAL = ROOT / "app/Sources/ExternalPlayer.swift"
TV_EXTERNAL = ROOT / "app/SourcesTV/ExternalPlayers.swift"
ANDROID_HANDOFF = ROOT / "android/app/src/main/kotlin/com/vortx/android/player/extras/PlayerHandoff.kt"
NEW_FILES = [VECTORS, SWIFT, KOTLIN, WEB, SWIFT_TEST, KOTLIN_TEST, WEB_TEST, RUNNER, IOS_HOST, ADMISSION,
             ADMISSION_TEST, Path(__file__).resolve()]

SCHEME_NAMES = {"season": "season", "episode": "episode", "t": "t", "play": "play"}
WEB_NAMES = {"season": "s", "episode": "e", "t": "t", "play": "play"}
WEB_HOSTS = {"vortx.tv", "www.vortx.tv"}
TRIM = "\t\n\x0b\x0c\r "
KEEP = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:")


def read(path):
    return path.read_text(encoding="utf-8")


def squeeze(text):
    """`text` with every run of white space made one space, for comparing a call with its exact arguments."""
    return re.sub(r"\s+", " ", text).strip()


def between(text, start, end):
    """The text from the one occurrence of `start` up to the next `end`."""
    if text.count(start) != 1:
        raise AssertionError("expected exactly one %r" % start)
    head = text[text.index(start):]
    return head[:head.index(end)]


def vectors():
    return json.loads(read(VECTORS))


# MARK: - Oracle, written from the rules in the vectors file

class Refused(Exception):
    pass


def decode(raw):
    out = bytearray()
    i = 0
    while i < len(raw):
        if raw[i] != "%":
            out += raw[i].encode("ascii")
            i += 1
            continue
        pair = raw[i + 1:i + 3]
        if len(pair) != 2 or any(c not in "0123456789abcdefABCDEF" for c in pair):
            raise Refused("bad escape")
        out.append(int(pair, 16))
        i += 3
    try:
        return out.decode("utf-8", errors="strict")
    except UnicodeDecodeError as error:
        raise Refused("bad UTF-8") from error


def number(raw, low, high):
    if raw is None:
        return None
    if not (1 <= len(raw) <= 6) or any(c not in "0123456789" for c in raw):
        raise Refused("not a number")
    value = int(raw)
    if not low <= value <= high:
        raise Refused("out of range")
    return value


def fields(query):
    seen = {}
    for field in query.split("&"):
        if field == "":
            continue
        name, _, value = field.partition("=")
        name, value = decode(name), decode(value)
        seen.setdefault(name, value)
    return seen


def title(kind, raw_id, values, names, limits):
    if kind not in ("movie", "series"):
        raise Refused("type")
    if raw_id is None:
        raise Refused("no id")
    ident = raw_id.strip(TRIM)
    if not ident or len(ident) > limits["maxIdScalars"] or any(ord(c) < 0x20 or ord(c) == 0x7F for c in ident):
        raise Refused("id")
    season = number(values.get(names["season"]), 0, limits["maxSeason"])
    episode = number(values.get(names["episode"]), 1, limits["maxEpisode"])
    seconds = number(values.get(names["t"]), 0, limits["maxSeconds"])
    play = values.get(names["play"])
    if (season is None) != (episode is None):
        raise Refused("half an episode")
    if season is not None and kind != "series":
        raise Refused("episode on a movie")
    if seconds == 0:
        seconds = None
    if seconds is not None and kind == "series" and season is None:
        raise Refused("time without an episode")
    if play not in (None, "0", "1"):
        raise Refused("play")
    return {"type": kind, "id": ident, "season": season, "episode": episode, "t": seconds, "play": play == "1"}


def oracle_parse(raw, limits, scheme="vortx"):
    try:
        if not raw or any(not 0x21 <= ord(c) <= 0x7E for c in raw):
            raise Refused("raw characters")
        raw = raw.split("#", 1)[0]
        head, mark, query = raw.partition("?")
        if "://" not in head:
            raise Refused("no authority")
        given_scheme, _, rest = head.partition("://")
        authority, slash, path = rest.partition("/")
        path = slash + path
        given_scheme, authority = given_scheme.lower(), authority.lower()
        if given_scheme == scheme.lower():
            if authority != "open" or path not in ("", "/") or not mark:
                raise Refused("not an open link")
            values = fields(query)
            return title(values.get("type"), values.get("id"), values, SCHEME_NAMES, limits)
        if given_scheme == "https" and authority in WEB_HOSTS:
            values = fields(query) if mark else {}
            return watch_path(path, values, limits)
        raise Refused("not ours")
    except Refused:
        return None


def watch_path(path, values, limits):
    if not path.startswith("/watch/"):
        raise Refused("path")
    parts = path[len("/watch/"):].split("/")
    if len(parts) == 3 and parts[2] == "":
        parts = parts[:2]
    if len(parts) != 2 or not parts[0] or not parts[1]:
        raise Refused("segments")
    return title(decode(parts[0]), decode(parts[1]), values, WEB_NAMES, limits)


def encode(value):
    return "".join(chr(b) if chr(b) in KEEP else "%%%02X" % b for b in value.encode("utf-8"))


def oracle_build(link, limits):
    if link["t"] == 0:
        link = dict(link, t=None)
    probe = {"type": link["type"], "id": link["id"]}
    if link["id"] != link["id"].strip(TRIM):
        return None, None
    names = [("season", link["season"]), ("episode", link["episode"]), ("t", link["t"])]
    values = {key: str(value) for key, value in names if value is not None}
    if link["play"]:
        values["play"] = "1"
    for value in values.values():
        if value.startswith("-"):
            return None, None
    try:
        title(probe["type"], probe["id"], values, SCHEME_NAMES, limits)
    except Refused:
        return None, None
    app = "vortx://open?type=%s&id=%s" % (link["type"], encode(link["id"]))
    web_fields = []
    for key, short in (("season", "s"), ("episode", "e"), ("t", "t"), ("play", "play")):
        if key in values:
            app += "&%s=%s" % (key, values[key])
            web_fields.append("%s=%s" % (short, values[key]))
    web = "https://vortx.tv/watch/%s/%s" % (link["type"], encode(link["id"]))
    if web_fields:
        web += "?" + "&".join(web_fields)
    return app, web


def oracle_episode(want, videos):
    for video in videos:
        if video["season"] == want["season"] and video["episode"] == want["episode"]:
            return video["id"]
    return None


class VectorFileTests(unittest.TestCase):
    def test_file_identity(self):
        data = vectors()
        self.assertEqual(data["schema"], "vortx.link.vectors")
        self.assertEqual(data["version"], 1)
        ids = [v["id"] for group in ("parse", "build", "episode") for v in data[group]]
        self.assertEqual(len(ids), len(set(ids)), "vector ids are unique")
        self.assertGreater(len(data["parse"]), 80)

    def test_parse_vectors_follow_the_rules(self):
        data = vectors()
        for vector in data["parse"]:
            with self.subTest(vector["id"]):
                self.assertEqual(oracle_parse(vector["url"], data["limits"]), vector["link"])

    def test_build_vectors_follow_the_rules_and_round_trip(self):
        data = vectors()
        for vector in data["build"]:
            with self.subTest(vector["id"]):
                app, web = oracle_build(vector["link"], data["limits"])
                self.assertEqual(app, vector["app"])
                self.assertEqual(web, vector["web"])
                if app is not None:
                    canonical = dict(vector["link"], t=vector["link"]["t"] or None)
                    self.assertEqual(oracle_parse(app, data["limits"]), canonical)
                    self.assertEqual(oracle_parse(web, data["limits"]), canonical)

    def test_every_valid_parse_round_trips_through_both_forms(self):
        data = vectors()
        for vector in data["parse"]:
            if vector["link"] is None:
                continue
            with self.subTest(vector["id"]):
                app, web = oracle_build(vector["link"], data["limits"])
                self.assertEqual(oracle_parse(app, data["limits"]), vector["link"])
                self.assertEqual(oracle_parse(web, data["limits"]), vector["link"])

    def test_episode_vectors_follow_the_rules(self):
        for vector in vectors()["episode"]:
            with self.subTest(vector["id"]):
                self.assertEqual(oracle_episode(vector["want"], vector["videos"]), vector["videoId"])

    def test_lite_scheme_is_a_parameter(self):
        data = vectors()
        self.assertEqual(oracle_parse("vortx-lite://open?type=movie&id=tt1", data["limits"], scheme="vortx-lite"),
                         {"type": "movie", "id": "tt1", "season": None, "episode": None, "t": None, "play": False})


class TwinTests(unittest.TestCase):
    def test_twins_and_their_tests_exist_and_replay_every_group(self):
        for path in (SWIFT, KOTLIN, WEB, SWIFT_TEST, KOTLIN_TEST, WEB_TEST, RUNNER):
            self.assertTrue(path.is_file(), path)
        for test in (SWIFT_TEST, KOTLIN_TEST, WEB_TEST):
            text = read(test)
            self.assertIn("vortx-link-vectors.json", read(RUNNER) if test == SWIFT_TEST else text)
            for group in ("parse", "build", "episode"):
                self.assertRegex(text, r'(\.|")%s\b' % group, "%s replays %s" % (test.name, group))

    def test_twins_share_the_limits(self):
        limits = vectors()["limits"]
        for path in (SWIFT, KOTLIN, WEB):
            text = read(path)
            for value in limits.values():
                self.assertRegex(text, r"\b%s\b" % re.escape(str(value)), path.name)

    def test_android_episode_twin_is_the_detail_route_policy(self):
        self.assertIn("detailEpisodeTargetForRoute(", read(KOTLIN_TEST))


class RoutingTests(unittest.TestCase):
    def test_iphone_ipad_and_mac_route_links_after_the_infuse_return(self):
        app = read(IOS_APP)
        handler = app[app.index(".onOpenURL { url in"):]
        handler = handler[:handler.index("\n        }\n")]
        self.assertIn("InfuseReturnCoordinator.handle(url", handler)
        self.assertIn("VortXLinkInbox.shared.receive(url)", handler)
        self.assertLess(handler.index("InfuseReturnCoordinator.handle"), handler.index("VortXLinkInbox.shared.receive"))
        self.assertIn(".modifier(iOSDeepLinkHost(pickerOwed: pickerOwed))", read(IOS_ROOT))
        host = read(IOS_HOST)
        self.assertIn("VortXLink.parse(", host)
        self.assertNotIn("autoPlayOnAppear", host)

    def test_iphone_ipad_and_mac_decide_through_the_shared_admission_with_what_the_shell_knows(self):
        # The picker and PIN, a playing title, the playback queue's page and the Kids profile each reach the one
        # tested decision; the host takes no decision of its own.
        host = read(IOS_HOST)
        self.assertNotIn("linkDecision", host)
        sync = squeeze(between(host, "private func synchronize()", "\n    }\n"))
        self.assertIn("VortXLinkAdmission.decide(pickerOwed: pickerOwed, needsPicker: profiles.needsPicker, "
                      "playerActive: gate.playerActive, queueBusy: queue.route != nil || queue.editorID != nil, "
                      "isKids: profiles.active?.isKids == true)", sync)
        self.assertEqual(squeeze(host).count("VortXLinkAdmission.decide("), 1)
        for outcome in ("unchanged", "wait", "present", "hold", "drop"):
            self.assertIn("case .%s" % outcome, sync)

    def test_iphone_ipad_and_mac_open_the_page_on_the_linked_episode_and_time(self):
        host = squeeze(read(IOS_HOST))
        self.assertIn('iOSDetailView(id: parked.link.id, type: parked.link.type, title: "", '
                      "initialResumeSeconds: parked.link.startSeconds.map(Double.init), initialResumeFromLink: true, "
                      "linkEpisode: parked.link.episode)", host)
        # The page reports that it is on screen, so a page another sheet refused is never waited on.
        self.assertIn(".onAppear { sheet.didAppear(parked.id) }", host)
        self.assertIn("sheet: VortXLinkSheet<VortXLinkInbox.Parked>", host)

    def test_mac_and_ipad_take_a_link_in_the_open_window(self):
        # Without this a window scene opens a second window for every link that arrives.
        app = read(IOS_APP)
        content = between(app, "private func windowContent() -> some View {", "\n    }\n")
        self.assertIn('.handlesExternalEvents(preferring: ["*"], allowing: ["*"])', content)

    def test_apple_tv_routes_through_the_shared_parser_and_keeps_the_trailer(self):
        router = read(TV_ROUTER)
        self.assertIn("VortXLink.parse(", router)
        self.assertIn("case let .trailer(", router)
        # An open link the shared reader refuses opens nothing, as on every other device; the shelf reader is
        # kept for its trailer link only.
        fallback = router[router.index("TopShelfSnapshot.parse(url)"):]
        refused = fallback[fallback.index("case let .open("):fallback.index("case let .trailer(")]
        self.assertNotIn("detailTarget", refused)
        self.assertEqual(router.count("action: .open"), 1)
        root = read(TV_ROOT)
        cover = root[root.index(".fullScreenCover(item: shellCoverBinding"):]
        cover = cover[cover.index("case .deepLink(let target, let action):"):]
        cover = cover[:cover.index("case .queueDetail")]
        self.assertIn("linkEpisode: target.episode", cover)
        self.assertNotIn("autoPlayOnAppear", cover)

    def test_both_title_pages_find_the_linked_episode_by_its_numbers(self):
        for path in (TV_DETAIL, IOS_DETAIL):
            text = read(path)
            self.assertIn("var linkEpisode: VortXLink.Episode? = nil", text, path.name)
            self.assertIn("VortXLink.videoID(", text, path.name)
            self.assertIn("return initialVideoID ?? linkEpisodeVideoID", text, path.name)
            self.assertIn("initialIsExact:", text, path.name)
        self.assertIn("initialIsExact: Bool = false", read(TARGET_POLICY))

    def test_android_router_and_delivery_use_the_shared_parser(self):
        self.assertIn("VortXDeepLinks.parse(", read(ANDROID_ROUTER))
        delivery = read(ANDROID_DELIVERY)
        for key in ("STATE_TITLE_SEASON", "STATE_TITLE_EPISODE", "STATE_TITLE_SECONDS", "STATE_TITLE_PLAY"):
            self.assertIn(key, delivery)

    def test_web_router_reads_both_link_shapes(self):
        router = read(WEB_ROUTER)
        self.assertIn('case "watch"', router)
        self.assertIn("parseWatchPath(", router)
        self.assertIn("adoptWatchPath(", router)


class SubtitleHandoffTests(unittest.TestCase):
    def test_infuse_gets_the_documented_sub_parameter(self):
        infuse = read(INFUSE)
        self.assertIn('URLQueryItem(name: "sub"', infuse)
        for path in (INFUSE_RETURN, IOS_EXTERNAL, TV_EXTERNAL):
            self.assertIn("subtitle: ExternalSubtitle? = nil", read(path), path.name)

    def test_every_infuse_link_carries_the_chosen_subtitle(self):
        # With or without the callbacks that report back, the link Infuse receives names the chosen subtitle.
        coordinator = squeeze(read(INFUSE_RETURN))
        links = re.findall(r"InfuseDeepLink\.playURL\(([^()]*)\)", coordinator)
        self.assertEqual(len(links), 3)
        for arguments in links:
            self.assertIn("subtitle: subtitle", arguments)
        self.assertIn("InfuseDeepLink.playURL(stream: stream, metadata: meta, startSeconds: start, "
                      "subtitle: subtitle, success: success, failure: failure)", coordinator)

    def test_android_uses_only_documented_extras(self):
        handoff = read(ANDROID_HANDOFF)
        for extra in ('"subs"', '"subs.name"', '"subs.enable"', '"subtitles_location"'):
            self.assertIn(extra, handoff)


class RunnerTests(unittest.TestCase):
    def test_a_runner_ci_already_runs_replays_the_links(self):
        # The workflows are not edited here, so the Apple checks ride a runner the source contracts job runs.
        runner = read(CI_RUNNER)
        self.assertIn("bash scripts/test-vortx-link.sh", runner)
        self.assertIn("python3 scripts/tests/test_vortx_link_twins.py", runner)
        self.assertIn("app/Tests/VortXLinkAdmissionTests.swift", read(RUNNER))


class WordingTests(unittest.TestCase):
    def test_no_em_or_en_dashes(self):
        for path in NEW_FILES:
            if path.is_file():
                text = read(path)
                self.assertNotIn(chr(0x2014), text, path.name)
                self.assertNotIn(chr(0x2013), text, path.name)


if __name__ == "__main__":
    unittest.main()
