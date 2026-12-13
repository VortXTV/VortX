"""Source badges contract (test/fixtures/source-badges-v1.json): the badge catalogue, glyph geometry, row
classification, colour and settings vectors that the Apple, Android and web lanes replay. Fixture checks only; no
compiler, simulator or network.

- Every badge has a glyph: at least one part, every shape and text style it names exists, every text run has a
  weight and tracking, and a short form exists exactly when a short label does.
- Every shape path parses with the shared path grammar, read here by a small reference parser of its own, and the
  grammar's parse vectors hold for that parser.
- The row vectors cover every case in test/fixtures/source-row-facts-v1.json on the platforms that case names, and
  re-deriving them here from that fixture's expected facts with the device rules gives the same lists.
- The colour vectors match the written safer rule, re-derived here by a small oracle: status bands round the warning
  reds, the torrent and usenet amber and the cached green, a band round the VortX colour, categories spread evenly
  over what is left, one OKLCH lightness and the highest common chroma per surface family. Every text colour clears
  4.5:1 on its plate, and no automatic category sits inside a status band or the VortX colour band.
- The VortX colours the fixture lists match Apple ThemeManager, Android VortXAccent.kt and the web ACCENTS.
- The settings parse vectors and the chooser cases match the written rules.
- No em or en dashes in the fixture, its page or this file.
"""
from pathlib import Path
import json
import math
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "test/fixtures/source-badges-v1.json"
PAGE = ROOT / "test/fixtures/source-badges-v1.md"
ROW_FACTS = ROOT / "test/fixtures/source-row-facts-v1.json"
APPLE_THEME = ROOT / "app/SourcesShared/ThemeManager.swift"
ANDROID_ACCENTS = ROOT / "android/app/src/main/kotlin/com/vortx/android/ui/theme/VortXAccent.kt"
WEB_SETTINGS = ROOT / "webapp/src/lib/settings.ts"

CATEGORIES = ["quality", "range", "audio", "sourceType", "codec", "size", "seeders", "languages", "cached",
              "warning", "direct"]
TINTABLE = ["quality", "range", "audio", "sourceType", "codec", "direct", "size", "seeders", "languages"]
SLOT_CATEGORIES = ["range", "audio", "sourceType", "codec", "size", "seeders", "languages"]
DEVICES = ["appleTv", "appleTvCompact", "iPhone", "iPhoneCompactLabels", "mac", "androidPhone", "androidTv", "web"]
APP_SURFACES = ["appleTvRest", "appleTvFocused", "glassRest", "glassHover", "androidPhone", "androidTvRest",
                "androidTvFocused"]
WEB_SURFACES = ["webRest", "webHover"]
CREAM, OBSIDIAN = "#F6F1E9", "#0F0D0A"


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


# ------------------------------------------------------------------ colour oracle
def rgb(hex_):
    h = hex_.lstrip("#")
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))


def to_hex(c):
    return "#" + "".join(f"{max(0, min(255, round(v * 255))):02X}" for v in c)


def lin(v):
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def gam(v):
    return 12.92 * v if v <= 0.0031308 else 1.055 * v ** (1 / 2.4) - 0.055


def luminance(hex_):
    r, g, b = (lin(v) for v in rgb(hex_))
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast(a, b):
    la, lb = luminance(a), luminance(b)
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)


def mix(top, alpha, bottom):
    t, b = rgb(top), rgb(bottom)
    return to_hex(tuple(t[i] * alpha + b[i] * (1 - alpha) for i in range(3)))


def oklch(hex_):
    r, g, b = (lin(v) for v in rgb(hex_))
    l_ = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
    m_ = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
    s_ = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b
    l_, m_, s_ = (math.copysign(abs(v) ** (1 / 3), v) for v in (l_, m_, s_))
    L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
    A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
    B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
    return L, math.hypot(A, B), math.degrees(math.atan2(B, A)) % 360


def oklch_linear(L, C, H):
    a, b = C * math.cos(math.radians(H)), C * math.sin(math.radians(H))
    l_ = (L + 0.3963377774 * a + 0.2158037573 * b) ** 3
    m_ = (L - 0.1055613458 * a - 0.0638541728 * b) ** 3
    s_ = (L - 0.0894841775 * a - 1.2914855480 * b) ** 3
    return (4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_,
            -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_,
            -0.0041960863 * l_ - 0.7034186147 * m_ + 1.7076147010 * s_)


def in_gamut(rgb_linear, tolerance):
    return all(-tolerance <= v <= 1 + tolerance for v in rgb_linear)


def oklch_hex(L, C, H, step, tolerance):
    c = C
    while c > 0 and not in_gamut(oklch_linear(L, c, H), tolerance):
        c -= step
    return to_hex(tuple(gam(min(max(v, 0), 1)) for v in oklch_linear(L, max(c, 0), H)))


def hue_gap(a, b):
    d = abs(a - b) % 360
    return min(d, 360 - d)


def usable_arcs(blocked):
    """Usable (start, end) arcs in increasing hue from 0: the wheel minus the closed blocked intervals."""
    cuts = []
    for lo, hi in blocked:
        lo, hi = lo % 360, hi % 360
        cuts += [(lo, hi)] if lo <= hi else [(lo, 360.0), (0.0, hi)]
    cuts.sort()
    merged = []
    for lo, hi in cuts:
        if merged and lo <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], hi))
        else:
            merged.append((lo, hi))
    arcs, at = [], 0.0
    for lo, hi in merged:
        if lo > at:
            arcs.append((at, lo))
        at = max(at, hi)
    if at < 360:
        arcs.append((at, 360.0))
    return arcs


def hue_at(t, arcs):
    total = sum(e - s for s, e in arcs)
    t %= total
    for s, e in arcs:
        if t <= e - s:
            return (s + t) % 360
        t -= e - s
    return arcs[0][0]


def pick_ink(plate, preferred, fallbacks, minimum):
    for ink in [preferred] + fallbacks:
        if contrast(ink, plate) >= minimum:
            return ink
    raise AssertionError(f"no ink clears {minimum} on {plate}")


class Oracle:
    """The safer automatic rule and the custom tint rule, from the constants the fixture writes down."""

    def __init__(self, rule):
        self.rule = rule
        self.step, self.tol = rule["gamut"]["chromaStep"], rule["gamut"]["linearTolerance"]
        self.status_hues = [oklch(s["hex"])[2] for s in rule["statusColours"]]

    def accent_hue(self, accent):
        _, c, h = oklch(accent)
        return 0.0 if c < self.rule["neutralChroma"] else h

    def arcs(self, accent):
        band, gap = self.rule["statusBand"], self.rule["vortxColourBand"]
        h0 = self.accent_hue(accent)
        return usable_arcs([(h - band, h + band) for h in self.status_hues] + [(h0 - gap, h0 + gap)])

    def hues(self, accent):
        arcs = self.arcs(accent)
        total = sum(e - s for s, e in arcs)
        cats = self.rule["slotCategories"]
        n, step = len(cats), self.rule["slotStep"]
        t0 = self.accent_hue(accent) / 360 * total
        return {cat: hue_at(t0 + ((step * i) % n + 0.5) * total / n, arcs) for i, cat in enumerate(cats)}

    def look(self, hue, chroma, family, accent=None):
        fam, ink, edge = self.rule["families"][family], self.rule["ink"], self.rule["edge"]
        plate_c = min(fam["plateC"], chroma)
        plate = oklch_hex(fam["plateL"], plate_c, hue, self.step, self.tol)
        if accent is not None:
            # Quantisation can move a nominally safe hue across a band boundary.
            arcs = self.arcs(accent)
            for i in range(721):
                if any(lo < oklch(plate)[2] < hi for lo, hi in arcs):
                    break
                delta = (1 + i // 2) * self.rule["gamut"]["hueStep"] * (1 if i % 2 == 0 else -1)
                plate = oklch_hex(fam["plateL"], plate_c, hue + delta, self.step, self.tol)
            else:
                raise AssertionError(f"no safe plate for {hue} on {accent}")
        preferred = oklch_hex(ink["L"], min(ink["C"], plate_c), hue, self.step, self.tol)
        text = pick_ink(plate, preferred, ink["fallbacks"], ink["minimumRatio"])
        border = oklch_hex(edge["L"], min(edge["C"], chroma), hue, self.step, self.tol)
        return dict(plate=plate, ink=text, edge=border)

    def automatic(self, accent, family):
        fam = self.rule["families"][family]
        hues = self.hues(accent)
        out = {cat: self.look(h, self.rule["edge"]["C"], family, accent) for cat, h in hues.items()}
        out["direct"] = dict(out["sourceType"])
        out["quality"] = dict(self.rule["quality"]["automatic"])
        return out

    def custom(self, accent, category, family, custom):
        _, c, h = oklch(custom)
        c = 0.0 if c < self.rule["neutralChroma"] else c
        if category == "quality":
            q = self.rule["quality"]["custom"]
            plate = oklch_hex(q["L"], min(q["C"], c), h, self.step, self.tol)
            ink = pick_ink(plate, q["ink"], q["fallbacks"], self.rule["ink"]["minimumRatio"])
            look = dict(plate=plate, ink=ink, edge=plate)
        else:
            look = self.look(h, c, family)
        note = None
        if c >= self.rule["customNoteChroma"]:
            if any(hue_gap(h, s) <= self.rule["statusBand"] for s in self.status_hues):
                note = "status"
            elif hue_gap(h, self.accent_hue(accent)) <= self.rule["vortxColourBand"]:
                note = "vortxColour"
        return look, note


def tinted_dark(accent, brightness):
    import colorsys
    h, s, _ = colorsys.rgb_to_hsv(*rgb(accent))
    return to_hex(colorsys.hsv_to_rgb(h, min(s * 0.5, 0.34), brightness))


def app_surfaces(accent, chrome, s):
    if chrome == "oled":
        canvas, s1, s2, s3, veil = s["oled"]["canvas"], s["oled"]["s1"], s["oled"]["s2"], s["oled"]["s3"], s["oled"]["veil"]
    else:
        b = s["tintedBrightness"]
        canvas, s1, s2, s3, veil = (tinted_dark(accent, b[k]) for k in ("canvas", "s1", "s2", "s3", "veil"))
    glass = s["glass"]
    rest = mix("#FFFFFF", glass["highlight"], mix(accent, glass["accentWash"], mix(veil, glass["rest"], canvas)))
    hover = mix("#FFFFFF", glass["highlight"], mix(accent, glass["accentWash"], mix(veil, glass["hover"], canvas)))
    phone = s["androidPhone"]
    return {"appleTvRest": s1, "appleTvFocused": s2, "glassRest": rest, "glassHover": hover,
            "androidPhone": mix("#FFFFFF", phone["highlight"], mix(phone["scrim"], phone["scrimAlpha"], canvas)),
            "androidTvRest": s1, "androidTvFocused": s3}


# ------------------------------------------------------------------ path grammar oracle
ARITY = {"M": 2, "L": 2, "H": 1, "V": 1, "C": 6, "Q": 4, "Z": 0}
NUMBER = re.compile(r"-?(0|[1-9][0-9]*)(\.[0-9]+)?")


def parse_path(d):
    if not d or d != d.strip() or "  " in d:
        raise ValueError("spacing")
    tokens, out, i = d.split(" "), [], 0
    while i < len(tokens):
        cmd = tokens[i]
        if cmd not in ARITY:
            raise ValueError(f"command {cmd!r}")
        args = tokens[i + 1:i + 1 + ARITY[cmd]]
        if len(args) != ARITY[cmd] or not all(NUMBER.fullmatch(a) for a in args):
            raise ValueError(f"arguments of {cmd}")
        nums = [float(a) for a in args]
        out.append([cmd] + [int(n) if n == int(n) else n for n in nums])
        i += 1 + ARITY[cmd]
    if out[0][0] != "M":
        raise ValueError("must start with M")
    return out


# ------------------------------------------------------------------ row oracle
JUNK = {"CAM": "warning.cam", "TELESYNC": "warning.telesync", "TELECINE": "warning.telecine",
        "SCREENER": "warning.screener", "WORKPRINT": "warning.workprint", "R5": "warning.r5",
        "UPSCALED": "warning.upscaled"}
RANGES = {"DV": "range.dv", "HDR10+": "range.hdr10plus", "HDR10": "range.hdr10", "HDR": "range.hdr",
          "HLG": "range.hlg"}
AUDIO = {"ATMOS": "audio.atmos", "TRUEHD": "audio.truehd", "DD+": "audio.ddplus", "DD": "audio.dd",
         "DTS-HD MA": "audio.dtshdma", "DTS-HD": "audio.dtshd", "DTS:X": "audio.dtsx", "DTS": "audio.dts",
         "AAC": "audio.aac"}
FACTS = {"Remux": "source.remux", "BluRay": "source.bluray", "WEB": "source.web", "HEVC": "codec.hevc",
         "AV1": "codec.av1", "H.264": "codec.h264", "Direct": "direct"}
SIZE = re.compile(r"(\d+(?:\.\d+)?)\s*(GB|MB)")
SEEDERS = re.compile(r"(\d{1,3}(?:,\d{3})*) (seeders?)")
LANGUAGES = re.compile(r"[A-Z]{2}(?: [A-Z]{2})*")


def quality_badge(text):
    if text in ("4K", "1440p", "1080p", "720p", "576p", "540p", "480p"):
        return "quality." + text.lower()
    return "quality.other"


def pill_badge(text):
    if text in RANGES:
        return RANGES[text]
    if text in JUNK:
        return JUNK[text]
    fmt = text[:-4] if text[-4:] in (" 7.1", " 5.1") else text
    return AUDIO.get(fmt)


def fact_badge(text):
    if text in FACTS:
        return FACTS[text]
    if SIZE.fullmatch(text):
        return "size"
    if SEEDERS.fullmatch(text):
        return "seeders"
    if LANGUAGES.fullmatch(text):
        return "languages"
    return None


def element(badge_id, source):
    return {"badge": badge_id, "from": source} if badge_id else {"keep": source}


def is_torrent(stream):
    return bool(stream.get("infoHash")) and not stream.get("url") and not stream.get("nzbUrl")


def expected_rows(case):
    e, stream = case["expect"], case["stream"]
    quality = [element(quality_badge(e["qualityPill"]), e["qualityPill"])] if e["qualityPill"] else []
    addon, torrent = [{"capsule": "addon"}], [{"capsule": "torrent"}] if is_torrent(stream) else []
    cached = [element("cached.cached", "showsCached")] if e["showsCached"] else []
    pills = [element(pill_badge(p), p) for p in e["trailingPills"]]
    facts = [element(fact_badge(f), f) for f in e["facts"]]
    line = quality + addon + torrent + cached + pills
    ios = quality + torrent + cached + pills if quality and case["addon"] == e["qualityPill"] else line
    size = [x for x in facts if x.get("badge") == "size"]
    seeds = [x for x in facts if x.get("badge") == "seeders"]
    tail = [x for x in facts if x.get("badge") not in ("size", "seeders")]
    out = {
        "appleTv": {"badges": line, "facts": facts},
        "appleTvCompact": {"badges": addon + torrent + cached, "facts": []},
        "iPhone": {"badges": ios, "facts": []},
        "iPhoneCompactLabels": {"badges": ios, "facts": facts},
        "mac": {"badges": ios, "facts": facts},
        "androidPhone": {"badges": line, "facts": facts},
        "androidTv": {"meta": quality + [{"text": "addon"}] + size + seeds,
                      "badges": ([element("cached.instant", "showsCached")] if e["showsCached"] else []) + pills + tail},
        "web": {"badges": line, "facts": facts},
    }
    if "web" not in case["platforms"]:
        del out["web"]
    return out


# ------------------------------------------------------------------ settings oracle
def parse_style(stored, values, default):
    return stored if isinstance(stored, str) and stored in values else default


def parse_seen(stored):
    return stored is True


def parse_tints(stored, tintable):
    try:
        raw = json.loads(stored) if isinstance(stored, str) else None
    except ValueError:
        raw = None
    if not isinstance(raw, dict):
        return {}
    return {k: v.upper() for k, v in sorted(raw.items())
            if k in tintable and isinstance(v, str) and re.fullmatch(r"#[0-9A-Fa-f]{6}", v)}


def chooser_shows(given):
    return (given["trigger"] == "sourceListRowsShown" and given["rowCount"] > 0 and not given["chooserSeen"]
            and not given["kidsProfile"] and not given["pinPromptVisible"] and not given["profilePickerVisible"]
            and not given["playbackActive"])


def chooser_after(given, action):
    style, seen = given["badgeStyle"], given["chooserSeen"]
    if action in ("plain", "tinted"):
        return action, True
    if action in ("keep", "back"):
        return "classic", True
    if action.startswith("settings:"):
        return action.split(":", 1)[1], True
    if action == "appClosedWhileShowing":
        return style, seen
    raise AssertionError(action)


class SourceBadgesContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.f = load(FIXTURE)
        cls.rows = load(ROW_FACTS)
        cls.badges = {b["id"]: b for b in cls.f["badges"]}
        cls.oracle = Oracle(cls.f["colour"]["rule"])

    def close_hex(self, got, want, where):
        self.assertTrue(re.fullmatch(r"#[0-9A-F]{6}", got), f"{where}: {got} is not #RRGGBB upper case")
        tol = self.f["conventions"]["comparison"]["hexChannelTolerance"]
        diff = max(abs(a - b) for a, b in zip(rgb(got), rgb(want))) * 255
        self.assertLessEqual(round(diff), tol, f"{where}: {got} != {want}")

    # ---------------------------------------------------------------- catalogue and glyphs
    def test_schema_and_categories(self):
        self.assertEqual(self.f["schemaVersion"], 1)
        self.assertEqual([c["id"] for c in self.f["categories"]], CATEGORIES)
        tintable = [c["id"] for c in self.f["categories"] if c["tintable"]]
        self.assertEqual(sorted(tintable), sorted(TINTABLE))
        self.assertEqual(self.f["colour"]["rule"]["slotCategories"], SLOT_CATEGORIES)
        used = {b["category"] for b in self.f["badges"]}
        self.assertEqual(used, set(CATEGORIES), "every category has at least one badge")

    def test_every_badge_has_a_glyph(self):
        shapes, runs = self.f["shapes"], self.f["runStyles"]
        self.assertEqual(len(self.badges), len(self.f["badges"]), "badge ids are unique")
        for b in self.f["badges"]:
            for field in ("id", "category", "label", "spoken"):
                self.assertTrue(isinstance(b[field], str) and b[field].strip(), f"{b['id']} {field}")
            self.assertIn(b["category"], CATEGORIES)
            self.assertTrue(b["id"].split(".")[0] in ("quality", "range", "audio", "source", "codec", "size",
                                                    "seeders", "languages", "cached", "warning", "direct"))
            self.assertEqual(b["shortLabel"] is None, b["shortGlyph"] is None, f"{b['id']} short form")
            self.assertIsInstance(b["glyph"], dict, b["id"])
            for glyph in (b["glyph"], b["shortGlyph"]):
                if glyph is None:
                    continue
                self.assertTrue(glyph["parts"], f"{b['id']} has an empty glyph")
                for part in self.walk(glyph["parts"]):
                    if "shape" in part:
                        self.assertIn(part["shape"], shapes, f"{b['id']} shape")
                    elif "run" in part:
                        self.assertIn(part["run"], runs, f"{b['id']} run style")
                        self.assertTrue(part["text"], f"{b['id']} run text")
                    else:
                        self.fail(f"{b['id']}: unknown part {part}")
        for name, style in runs.items():
            for key in ("weight", "size", "tracking", "italic", "leading", "trailing", "rise"):
                self.assertIn(key, style, f"run style {name}")
            self.assertIn(style["weight"], range(100, 1000, 100))
        used_shapes = {p["shape"] for b in self.f["badges"] for g in filter(None, (b["glyph"], b["shortGlyph"]))
                       for p in self.walk(g["parts"]) if "shape" in p}
        self.assertEqual(used_shapes, set(shapes), "every shape is used by a badge")

    def walk(self, parts):
        for part in parts:
            if "group" in part:
                yield from self.walk(part["group"])
            else:
                yield part

    def test_shapes_parse_and_stay_in_their_box(self):
        for name, shape in self.f["shapes"].items():
            w, h = shape["viewBox"]
            self.assertIn(shape["size"], self.f["layout"]["shapeSizes"])
            self.assertTrue(shape["paths"], name)
            for p in shape["paths"]:
                self.assertIn(p["paint"], ("fill", "stroke"), name)
                if p["paint"] == "stroke":
                    self.assertGreater(p["strokeWidth"], 0)
                    self.assertIn(p["lineCap"], ("butt", "round"))
                    self.assertIn(p["lineJoin"], ("miter", "round"))
                segments = parse_path(p["d"])
                self.assertNotIn("A", {s[0] for s in segments})
                margin = p.get("strokeWidth", 0)
                xs = [v for s in segments for v in (s[1::2] if s[0] not in "HV" else ([s[1]] if s[0] == "H" else []))]
                ys = [v for s in segments for v in (s[2::2] if s[0] not in "HV" else ([s[1]] if s[0] == "V" else []))]
                self.assertTrue(all(-margin <= x <= w + margin for x in xs), f"{name} x outside the box")
                self.assertTrue(all(-margin <= y <= h + margin for y in ys), f"{name} y outside the box")

    def test_path_grammar_vectors(self):
        g = self.f["pathGrammar"]
        self.assertEqual(g["arity"], ARITY)
        self.assertGreaterEqual(len(g["parseVectors"]), 8)
        for v in g["parseVectors"]:
            if "error" in v:
                with self.assertRaises(ValueError, msg=v["d"]):
                    parse_path(v["d"])
            else:
                self.assertEqual(parse_path(v["d"]), v["segments"], v["d"])
        commands = {s[0] for v in g["parseVectors"] if "segments" in v for s in v["segments"]}
        self.assertEqual(commands, set(ARITY), "the valid vectors use every command")

    # ---------------------------------------------------------------- rows
    def test_resolve_vectors(self):
        lookup = self.f["lookup"]
        names = self.f["conventions"]["languageNames"]
        self.assertEqual(set(self.badges), {v["badge"] for v in self.f["resolveVectors"] if "badge" in v})
        self.assertEqual(lookup["pills"], {**JUNK, **RANGES, **AUDIO})
        self.assertEqual(lookup["facts"], FACTS)
        self.assertEqual(lookup["qualityFallback"], "quality.other")
        self.assertEqual(lookup["factPatterns"]["languages"], LANGUAGES.pattern)
        for v in self.f["resolveVectors"]:
            if v["kind"] == "pill":
                want = pill_badge(v["from"])
            elif v["kind"] == "fact":
                want = fact_badge(v["from"])
            elif v["kind"] == "quality":
                want = quality_badge(v["from"])
                self.assertEqual(lookup["quality"].get(v["from"], lookup["qualityFallback"]), want)
            else:
                self.assertEqual(v["kind"], "cached")
                want = {"showsCached": "cached.cached", "showsCached on Android TV": "cached.instant"}[v["from"]]
            self.assertEqual(v.get("badge"), want, v["from"])
            if want is None:
                self.assertEqual(v["keep"], lookup["unknown"][v["kind"]], v["from"])
                continue
            b = self.badges[want]
            self.assertEqual(v["category"], b["category"])
            label, spoken, short = b["label"], b["spoken"], b["shortLabel"]
            if want == "size":
                n, unit = SIZE.fullmatch(v["from"]).groups()
                label, spoken = f"{n} {unit}", f"{n} {'gigabytes' if unit == 'GB' else 'megabytes'}"
            elif want in ("seeders", "quality.other"):
                label = spoken = v["from"]
            elif want == "languages":
                words = [names.get(c.lower(), c) for c in v["from"].split(" ")]
                label = v["from"]
                spoken = "Audio in " + (words[0] if len(words) == 1 else ", ".join(words[:-1]) + " and " + words[-1])
            elif v["kind"] == "pill" and v["from"][-4:] in (" 7.1", " 5.1") and b["category"] == "audio":
                channels = v["from"][-3:]
                label, spoken = f"{label} {channels}", f"{spoken} {channels}"
                short = f"{short} {channels}" if short else None
            self.assertEqual((v["label"], v["spoken"], v.get("shortLabel")), (label, spoken, short), v["from"])

    def test_row_vectors_cover_and_match_the_row_facts_fixture(self):
        vectors = {v["case"]: v for v in self.f["rows"]["vectors"]}
        self.assertEqual(len(vectors), len(self.f["rows"]["vectors"]))
        self.assertEqual(list(vectors), [c["id"] for c in self.rows["cases"]])
        self.assertEqual(self.f["rows"]["devices"], DEVICES)
        for case in self.rows["cases"]:
            v = vectors[case["id"]]
            self.assertEqual(v["platforms"], case["platforms"])
            self.assertEqual(v["devices"], expected_rows(case), case["id"])
            for lines in v["devices"].values():
                for el in (x for line in lines.values() for x in line):
                    if "badge" in el:
                        self.assertIn(el["badge"], self.badges, case["id"])
                    self.assertNotIn("keep", el, f"{case['id']}: every piece of today's facts has a badge")

    def test_extra_rows_preserve_unknown_labels_and_skip_duplicate_quality(self):
        cases = self.f["rows"]["extraCases"]
        self.assertEqual({case["id"] for case in cases},
                         {"extra-addon-named-like-quality", "extra-unknown-pieces-keep-todays-look"})
        for case in cases:
            self.assertEqual(case["devices"], expected_rows(case), case["id"])
        self.assertIsNone(fact_badge("MKV"))

    # ---------------------------------------------------------------- colour
    def test_accents_match_the_three_code_lists(self):
        listed = self.f["colour"]["accents"]
        web = re.findall(r'\{ id: "(\w+)", label: "([^"]+)", base: "(#[0-9a-f]{6})", bright: "(#[0-9a-f]{6})"',
                         WEB_SETTINGS.read_text())
        android = re.findall(r'VortXAccent\("(\w+)", "([^"]+)", Color\(0xFF([0-9A-F]{6})\), Color\(0xFF([0-9A-F]{6})\)\)',
                             ANDROID_ACCENTS.read_text())
        apple = re.findall(r'AccentOption\(id: "(\w+)",\s+label: "([^"]+)",\s+base: themeRGB\(([^)]+)\), '
                           r'bright: themeRGB\(([^)]+)\)\)', APPLE_THEME.read_text())
        self.assertEqual(len(web), 9)
        self.assertEqual(len(android), 9)
        self.assertEqual(len(apple), 9)

        def floats(t):
            return to_hex(tuple(float(x) for x in t.split(",")))
        code = {
            "web": [(i, lab, b.upper(), br.upper()) for i, lab, b, br in web],
            "android": [(i, lab, "#" + b, "#" + br) for i, lab, b, br in android],
            "apple": [(i, lab, floats(b), floats(br)) for i, lab, b, br in apple],
        }
        self.assertEqual(code["web"], code["android"])
        self.assertEqual(code["web"], code["apple"])
        self.assertEqual([(a["id"], a["label"], a["base"], a["bright"]) for a in listed], code["web"])

    def test_rule_constants(self):
        rule = self.f["colour"]["rule"]
        self.assertEqual((rule["statusBand"], rule["vortxColourBand"]), (25, 20))
        self.assertEqual(rule["ink"]["minimumRatio"], 4.5)
        self.assertEqual(rule["neutralChroma"], 0.000001)
        self.assertEqual([s["hex"] for s in rule["statusColours"]],
                         ["#F07A85", "#DE4856", "#E0533D", "#F2A83B", "#4CC473", "#7AD48D"])
        for s in rule["statusColours"]:
            self.assertAlmostEqual(s["hue"], oklch(s["hex"])[2], places=2, msg=s["name"])
        # 0 degrees lies inside a status band, so ordering the arcs from 0 never splits one.
        self.assertTrue(any(hue_gap(0, h) <= rule["statusBand"] for h in self.oracle.status_hues))
        # The family chroma reaches every usable hue in sRGB without clipping.
        arcs = usable_arcs([(h - rule["statusBand"], h + rule["statusBand"]) for h in self.oracle.status_hues])
        for fam in rule["families"].values():
            for s, e in arcs:
                h = s
                while h <= e:
                    self.assertTrue(in_gamut(oklch_linear(fam["plateL"], fam["plateC"], h), self.oracle.tol),
                                    f"{fam['plateL']} {fam['plateC']} at {h}")
                    h += 0.5

    def test_plain_and_fixed_looks_clear_contrast(self):
        c = self.f["colour"]
        plain = c["plain"]
        self.assertGreaterEqual(contrast(plain["ink"], plain["plate"]), 4.5)
        self.assertGreaterEqual(contrast(plain["quality"]["ink"], plain["quality"]["plate"]), 4.5)
        self.close_hex(plain["edgeSolid"], mix(plain["edge"]["hex"], plain["edge"]["alpha"], plain["plate"]), "edge")
        warn = c["fixed"]["warning"]
        self.assertGreaterEqual(contrast(warn["ink"], warn["plate"]), 4.5)
        for s in c["rule"]["statusColours"][:2]:
            self.assertLessEqual(hue_gap(oklch(warn["stripe"])[2], s["hue"]), c["rule"]["statusBand"])

    def test_automatic_vectors_follow_the_safer_rule(self):
        rule = self.f["colour"]["rule"]
        vectors = self.f["colour"]["automaticVectors"]
        ids = [v["accentId"] for v in vectors if v["accentId"]]
        self.assertEqual(ids, [a["id"] for a in self.f["colour"]["accents"]])
        self.assertEqual([v["accent"] for v in vectors],
                         [a["base"] for a in self.f["colour"]["accents"]] + self.f["colour"]["extraAccents"])
        for v in vectors:
            where = v["accentId"] or v["accent"]
            self.assertAlmostEqual(v["accentHue"], self.oracle.accent_hue(v["accent"]), delta=0.05, msg=where)
            arcs = self.oracle.arcs(v["accent"])
            self.assertEqual(len(v["arcs"]), len(arcs), where)
            for got, want in zip(v["arcs"], arcs):
                self.assertAlmostEqual(got[0], want[0], delta=0.05, msg=where)
                self.assertAlmostEqual(got[1], want[1], delta=0.05, msg=where)
            hues = self.oracle.hues(v["accent"])
            self.assertEqual(sorted(v["hues"]), sorted(SLOT_CATEGORIES))
            for cat, h in hues.items():
                self.assertAlmostEqual(v["hues"][cat], h, delta=0.05, msg=f"{where} {cat}")
                for s in self.oracle.status_hues:
                    self.assertGreater(hue_gap(h, s), rule["statusBand"], f"{where} {cat} inside a status band")
                self.assertGreater(hue_gap(h, v["accentHue"]), rule["vortxColourBand"], f"{where} {cat} near the VortX colour")
            for family in rule["families"]:
                want = self.oracle.automatic(v["accent"], family)
                self.assertEqual(sorted(v[family]), sorted(TINTABLE), where)
                for cat, look in v[family].items():
                    for key in ("plate", "ink", "edge"):
                        self.close_hex(look[key], want[cat][key], f"{where} {family} {cat} {key}")
                    ratio = contrast(look["ink"], look["plate"])
                    self.assertGreaterEqual(ratio, 4.5, f"{where} {family} {cat}")
                    self.assertAlmostEqual(look["ratio"], ratio, delta=0.01)

    def test_rounded_automatic_plates_clear_the_reserved_bands(self):
        rule = self.f["colour"]["rule"]
        for v in self.f["colour"]["automaticVectors"]:
            for family in rule["families"]:
                for cat in SLOT_CATEGORIES + ["direct"]:
                    look = v[family][cat]
                    h = oklch(look["plate"])[2]
                    where = f"{v['accent']} {family} {cat} {look['plate']}"
                    for status in self.oracle.status_hues:
                        self.assertGreater(hue_gap(h, status), rule["statusBand"], where)
                    self.assertGreater(hue_gap(h, v["accentHue"]), rule["vortxColourBand"], where)

    def test_cached_vectors_clear_contrast_on_every_surface(self):
        c = self.f["colour"]
        defs, fixed = c["surfaces"], c["fixed"]
        accents = [(a["id"], a["base"]) for a in c["accents"]] + [(None, a) for a in c["extraAccents"]]
        seen = set()
        for v in c["cachedVectors"]:
            seen.add((v["accentId"] or v["accent"], v["chrome"]))
            self.assertIn((v["accentId"], v["accent"]), accents)
            if v["chrome"] in ("tinted", "oled"):
                want = app_surfaces(v["accent"], v["chrome"], defs)
            else:
                want = {k: defs["web"][v["chrome"]][k] for k in WEB_SURFACES}
            self.assertEqual(sorted(v["surfaces"]), sorted(want), v["chrome"])
            for name, look in v["surfaces"].items():
                where = f"{v['accentId'] or v['accent']} {v['chrome']} {name}"
                self.close_hex(look["surface"], want[name], where)
                alpha = fixed["cachedFillAlpha"]
                while alpha >= 0:
                    plate = mix(v["accent"], alpha, look["surface"])
                    ink = next((x for x in fixed["cachedInks"] if contrast(x, plate) >= 4.5), None)
                    if ink:
                        break
                    alpha -= fixed["cachedFillStep"]
                self.assertAlmostEqual(look["fillAlpha"], alpha, msg=where)
                self.close_hex(look["plate"], plate, where)
                self.assertEqual(look["ink"], ink, where)
                if v["accentId"]:
                    self.assertEqual((ink, alpha), (CREAM, 0.22), where)
                self.assertEqual(look["edge"], v["accent"])
                ratio = contrast(look["ink"], look["plate"])
                self.assertGreaterEqual(ratio, 4.5, where)
                self.assertAlmostEqual(look["ratio"], ratio, delta=0.01)
        for key, accent in accents:
            for chrome in ("tinted", "oled", "warm", "webOled"):
                self.assertIn((key or accent, chrome), seen)

    def test_custom_tint_vectors(self):
        vectors = self.f["colour"]["customVectors"]
        notes = {v.get("note") for v in vectors}
        self.assertTrue({None, "status", "vortxColour"} <= notes)
        ignored = {v["category"] for v in vectors if v["ignored"]}
        self.assertTrue({"cached", "warning"} <= ignored)
        for v in vectors:
            where = f"{v['category']} {v['custom']} {v['family']}"
            if v["category"] in ("cached", "warning") or not re.fullmatch(r"#[0-9A-Fa-f]{6}", v["custom"]):
                self.assertTrue(v["ignored"], where)
                continue
            self.assertFalse(v["ignored"], where)
            look, note = self.oracle.custom(v["accent"], v["category"], v["family"], v["custom"].upper())
            for key in ("plate", "ink", "edge"):
                self.close_hex(v[key], look[key], f"{where} {key}")
            self.assertEqual(v.get("note"), note, where)
            ratio = contrast(v["ink"], v["plate"])
            self.assertGreaterEqual(ratio, 4.5, where)
            self.assertAlmostEqual(v["ratio"], ratio, delta=0.01)
            if oklch(v["custom"])[1] >= self.f["colour"]["rule"]["customNoteChroma"]:
                self.assertLessEqual(hue_gap(oklch(v["plate"])[2], oklch(v["custom"])[2]), 2.5, where)
        for s in self.f["colour"]["swatches"]:
            self.assertTrue(re.fullmatch(r"#[0-9A-F]{6}", s["hex"]) and s["name"].strip())
        self.assertEqual(len({s["hex"] for s in self.f["colour"]["swatches"]}), len(self.f["colour"]["swatches"]))
        self.assertTrue(20 <= len(self.f["colour"]["swatches"]) <= 28)

    # ---------------------------------------------------------------- settings
    def test_settings_keys_and_parse_vectors(self):
        s = self.f["settings"]
        keys = {k["key"]: k for k in s["keys"]}
        self.assertEqual(list(keys), ["vortx.streams.badgeStyle", "vortx.streams.badgeStyleChooserSeen",
                                      "vortx.streams.badgeTints"])
        style = keys["vortx.streams.badgeStyle"]
        self.assertEqual((style["values"], style["default"]), (["classic", "plain", "tinted"], "classic"))
        self.assertIs(keys["vortx.streams.badgeStyleChooserSeen"]["default"], False)
        self.assertEqual(keys["vortx.streams.badgeTints"]["default"], "{}")
        for k in s["keys"]:
            self.assertTrue(k["backup"], k["key"])
            self.assertEqual(k["scope"], "profile")
            self.assertEqual(k["accountSync"], "likeAccent")
        p = s["parseVectors"]
        for v in p["badgeStyle"]:
            self.assertEqual(parse_style(v["stored"], style["values"], "classic"), v["value"], v)
        for v in p["badgeStyleChooserSeen"]:
            self.assertEqual(parse_seen(v["stored"]), v["value"], v)
        for v in p["badgeTints"]:
            self.assertEqual(parse_tints(v["stored"], TINTABLE), v["value"], v)
            if "canonical" in v:
                self.assertEqual(json.dumps(v["value"], separators=(",", ":"), sort_keys=True), v["canonical"])

    def test_profile_cases(self):
        defaults = {k["key"].split(".")[-1]: k["default"] for k in self.f["settings"]["keys"]}
        cases = self.f["settings"]["profileCases"]
        self.assertGreaterEqual(len(cases), 4)
        for case in cases:
            g, action = case["given"], case["action"]
            profiles = dict(g["profiles"])
            key = action.get("switchTo", g["active"])
            if "delete" in action:
                del profiles[action["delete"]]
            if "set" in action:
                profiles[key] = {**defaults, **profiles.get(key, {}), **action["set"]}
            self.assertEqual(case["expect"], {"flat": profiles.get(key, defaults), "profiles": profiles}, case["name"])

    def test_chooser_cases(self):
        cases = self.f["settings"]["chooser"]["cases"]
        self.assertGreaterEqual(len(cases), 12)
        for case in cases:
            g = case["given"]
            if "action" in case:
                style, seen = chooser_after(g, case["action"])
                self.assertEqual((case["expect"]["badgeStyle"], case["expect"]["chooserSeen"]), (style, seen),
                                 case["name"])
            else:
                self.assertEqual(case["expect"]["show"], chooser_shows(g), case["name"])
        names = " ".join(c["name"] for c in cases).lower()
        for word in ("kids", "pin", "profile picker", "playback", "back"):
            self.assertIn(word, names)

    # ---------------------------------------------------------------- prose
    def test_page_and_no_dashes(self):
        page = PAGE.read_text(encoding="utf-8")
        for key in ("vortx.streams.badgeStyle", "vortx.streams.badgeStyleChooserSeen", "vortx.streams.badgeTints",
                    "source-badges-v1.json", "test_source_badges_contract.py"):
            self.assertIn(key, page)
        for path in (FIXTURE, PAGE, Path(__file__)):
            text = path.read_text(encoding="utf-8")
            for dash in (chr(0x2014), chr(0x2013)):
                self.assertNotIn(dash, text, f"{path.name} has an em or en dash")


if __name__ == "__main__":
    unittest.main()
