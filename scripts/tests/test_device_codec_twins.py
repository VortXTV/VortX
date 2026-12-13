"""Device link and send-to-TV codec twins: one sealed command codec and one send-to-TV envelope, written three times
(Swift, Kotlin, TypeScript) and held together by two shared vector files. Source and fixture checks only; no
compiler, simulator, relay or network.

- The pure Python oracle (device_codec_oracle.py) first proves itself against published known answers, then the
  vectors are rebuilt from the written rules (device_codec_rules.py), so a hand edit or a drifting rule fails here
  even when every twin agrees with it.
- The three twins carry the same constants, refusal reasons, command types and payload item types, and their tests
  replay every vector group from the shared files.
- Dark tonight: nothing in the apps calls a codec, so no screen, setting or relay can reach them yet.
- No em or en dashes, no secrets printed, and the fixed test keys live only in the fixtures.

Run `python3 scripts/tests/test_device_codec_twins.py --write` to rewrite the fixtures after a rule change.
"""
from pathlib import Path
import json
import re
import subprocess
import sys
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# The helpers sit beside this file, where no ignore rule covers a __pycache__ folder, so none is written.
sys.dont_write_bytecode = True

import device_codec_oracle as o  # noqa: E402
import device_codec_rules as r  # noqa: E402
import device_codec_vectors as v  # noqa: E402

ROOT = HERE.parents[1]
DL_VECTORS = ROOT / "scripts/tests/fixtures/device-link-vectors.json"
ST_VECTORS = ROOT / "scripts/tests/fixtures/send-to-tv-vectors.json"
ANDROID = ROOT / "android/app/src/main/kotlin/com/vortx/android"
ANDROID_TEST = ROOT / "android/app/src/test/kotlin/com/vortx/android"
SOURCES = {
    "swift": [ROOT / "app/SourcesShared/DeviceCodecSupport.swift", ROOT / "app/SourcesShared/DeviceLinkWire.swift",
              ROOT / "app/SourcesShared/SendToTVEnvelope.swift"],
    "kotlin": [ANDROID / "remote/DeviceCodecSupport.kt", ANDROID / "remote/DeviceLinkWire.kt",
               ANDROID / "pairing/SendToTvEnvelope.kt"],
    "web": [ROOT / "webapp/src/lib/deviceCodec.ts", ROOT / "webapp/src/lib/deviceLink.ts",
            ROOT / "webapp/src/lib/sendToTv.ts"],
}
TESTS = {
    "swift": [ROOT / "app/Tests/DeviceLinkWireTests.swift", ROOT / "app/Tests/SendToTVEnvelopeTests.swift"],
    "kotlin": [ANDROID_TEST / "remote/DeviceLinkWireTest.kt", ANDROID_TEST / "pairing/SendToTvEnvelopeTest.kt"],
    "web": [ROOT / "webapp/src/lib/deviceLink.test.mjs", ROOT / "webapp/src/lib/sendToTv.test.mjs"],
}
RUNNER = ROOT / "scripts/test-device-codecs.sh"
HELPERS = [HERE / "device_codec_oracle.py", HERE / "device_codec_rules.py", HERE / "device_codec_vectors.py",
           Path(__file__).resolve()]
ALL_FILES = [DL_VECTORS, ST_VECTORS, RUNNER] + HELPERS + [p for group in (SOURCES, TESTS) for ps in group.values() for p in ps]


def read(path):
    return path.read_text(encoding="utf-8")


def write_fixtures():
    for path, value in ((DL_VECTORS, v.device_link_fixture()), (ST_VECTORS, v.send_to_tv_fixture())):
        path.write_text(json.dumps(value, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
        print("wrote", path.relative_to(ROOT))


class OracleKnownAnswers(unittest.TestCase):
    """The oracle is only worth something if it matches the published answers."""

    def test_aes_256_fips_197(self):
        key = bytes(range(32))
        self.assertEqual(o.aes256_block(key, bytes.fromhex("00112233445566778899aabbccddeeff")).hex(),
                         "8ea2b7ca516745bfeafc49904b496089")

    def test_aes_gcm_nist_cases_13_and_14(self):
        self.assertEqual(o.aes_gcm_seal(bytes(32), bytes(12), b"", b"").hex(), "530f8afbc74536b9a963b4f1c4cb738b")
        self.assertEqual(o.aes_gcm_seal(bytes(32), bytes(12), bytes(16), b"").hex(),
                         "cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919")
        sealed = o.aes_gcm_seal(bytes(32), bytes(12), b"abc", b"aad")
        self.assertEqual(o.aes_gcm_open(bytes(32), bytes(12), sealed, b"aad"), b"abc")
        self.assertIsNone(o.aes_gcm_open(bytes(32), bytes(12), sealed, b"aaD"))

    def test_hkdf_rfc_5869_case_1(self):
        okm = o.hkdf_sha256(b"\x0b" * 22, bytes(range(13)), bytes(range(0xF0, 0xFA)), 42)
        self.assertEqual(okm.hex(), "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")

    def test_x25519_rfc_7748(self):
        alice = bytes.fromhex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        bob = bytes.fromhex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
        self.assertEqual(o.x25519_public(alice).hex(), "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
        self.assertEqual(o.x25519(alice, o.x25519_public(bob)).hex(),
                         "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")

    def test_ed25519_rfc_8032_test_1(self):
        seed = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
        public = o.ed25519_public(seed)
        self.assertEqual(public.hex(), "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
        signature = o.ed25519_sign(seed, b"")
        self.assertEqual(signature.hex(), "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821"
                                          "590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")
        self.assertTrue(o.ed25519_verify(public, b"", signature))
        self.assertFalse(o.ed25519_verify(public, b"x", signature))

    def test_strict_base64url(self):
        self.assertEqual(o.unb64url("AQI"), b"\x01\x02")
        for text in ("AQI=", "AQJ", "A", "AQ+", "AQ/"):
            self.assertIsNone(o.unb64url(text), text)


class FixturesAreRebuiltFromTheRules(unittest.TestCase):
    def test_device_link_fixture_matches_the_builder(self):
        self.assertEqual(json.loads(read(DL_VECTORS)), json.loads(json.dumps(v.device_link_fixture())),
                         "device-link-vectors.json drifted; run this file with --write after a rule change")

    def test_send_to_tv_fixture_matches_the_builder(self):
        self.assertEqual(json.loads(read(ST_VECTORS)), json.loads(json.dumps(v.send_to_tv_fixture())),
                         "send-to-tv-vectors.json drifted; run this file with --write after a rule change")

    def test_every_refusal_reason_is_exercised(self):
        dl = json.loads(read(DL_VECTORS))
        seen = {vec["outcome"] for vec in dl["open"]} | {s["outcome"] for sc in dl["replay"] for s in sc["steps"]}
        self.assertEqual(seen - {"opened"}, set(r.DL_REASONS) - {"tooLarge"}, "tooLarge is built by each twin's test")
        st = json.loads(read(ST_VECTORS))
        self.assertEqual({vec["outcome"] for vec in st["open"]} - {"opened"}, set(r.ST_REASONS) - {"tooLarge"})

    def test_both_sides_derive_the_same_matching_code(self):
        st = json.loads(read(ST_VECTORS))
        tv, sender = (o.unb64url(st["keys"][n]["privateKey"]) for n in ("tv", "sender"))
        tv_public, sender_public = o.x25519_public(tv), o.x25519_public(sender)
        from_tv = r.st_keys(o.x25519(tv, sender_public), tv_public, sender_public)[1]
        from_phone = r.st_keys(o.x25519(sender, tv_public), tv_public, sender_public)[1]
        self.assertEqual(from_tv, from_phone)
        self.assertEqual(from_tv, st["matchCodes"][0]["matchCode"])
        self.assertRegex(from_tv, r"^[0-9]{6}$")


def declared(text, names):
    return [name for name in names if not re.search(r"\b" + re.escape(name) + r"\b", text)]


class TwinsCarryTheSameContract(unittest.TestCase):
    def setUp(self):
        missing = [str(p.relative_to(ROOT)) for p in ALL_FILES if not p.is_file()]
        self.assertEqual(missing, [], "every twin, test, runner and fixture exists")

    def test_domain_strings_and_limits_appear_in_every_twin(self):
        strings = [r.DL[k] for k in ("keySalt", "keyInfo", "domain")] + [r.ST[k] for k in ("salt", "info", "matchInfo", "aad")]
        numbers = [r.DL[k] for k in ("maxCommandBytes", "maxWireBytes", "freshnessWindowMs", "nonceMemory", "senderMemory",
                                     "maxSourceKeyBytes", "maxKeyboardBytes")] + \
                  [r.ST[k] for k in ("maxPayloadBytes", "maxEnvelopeBytes", "maxSubtitleBytes", "maxAddons")]
        for twin, paths in SOURCES.items():
            text = "\n".join(read(p) for p in paths)
            for value in strings:
                self.assertIn(value, text, twin)
            self.assertIn("vortx/device-link/device/v1", text, twin)
            for number in numbers:
                pattern = "_?".join(re.escape(d) for d in str(number))
                self.assertRegex(text, r"(?<![0-9_])" + pattern + r"(?![0-9_])", "%s %d" % (twin, number))

    def test_reasons_command_types_items_and_services_are_spelled_alike(self):
        names = r.DL_REASONS + r.ST_REASONS + list(r.DL_COMMANDS) + list(r.ST_ITEMS) + r.ST["apiKeyServices"] + \
            r.DL["audioPresets"] + [f for req, opt in r.DL_COMMANDS.values() for f in req + opt] + \
            [f for req, opt in r.ST_ITEMS.values() for f in req + opt]
        for twin, paths in SOURCES.items():
            text = "\n".join(read(p) for p in paths)
            self.assertEqual(declared(text, sorted(set(names))), [], twin)

    def test_every_twin_test_replays_every_vector_group(self):
        groups = {"device-link-vectors.json": ["nextSequence", "commands", "seal", "open", "replay", "guard", "registry",
                                               "identities", "commandKey", "constants", "reasons", "commandTypes"],
                  "send-to-tv-vectors.json": ["keys", "matchCodes", "payloads", "seal", "open", "constants", "reasons",
                                              "itemTypes"]}
        for twin, paths in TESTS.items():
            text = "\n".join(read(p) for p in paths)
            for fixture, names in groups.items():
                self.assertIn(fixture, text, twin)
                for name in names:
                    self.assertRegex(text, r"[\"'.]" + name + r"\b", "%s replays %s.%s" % (twin, fixture, name))
            self.assertRegex(text, r"(?i)toolarge", twin + " builds the oversize cases from the constants")

    def test_the_runner_checks_both_tv_builds_and_every_apple_sdk(self):
        text = read(RUNNER)
        for needle in ("appletvos", "VORTX_NO_EMBEDDED_SERVER", "iphoneos", "macosx", "DeviceLinkWireTests.swift",
                       "SendToTVEnvelopeTests.swift", "device-link-vectors.json", "send-to-tv-vectors.json"):
            self.assertIn(needle, text)

    def test_dark_nothing_in_the_apps_calls_a_codec_yet(self):
        names = ["DeviceLinkWire", "SendToTVEnvelope", "SendToTvEnvelope", "DeviceCodecSupport", "deviceLink", "sendToTv",
                 "deviceCodec"]
        own = {p.resolve() for p in ALL_FILES}
        hits = subprocess.run(["git", "grep", "-l", "-E", "|".join(names), "--", "app", "android", "webapp/src"],
                              cwd=ROOT, capture_output=True, text=True).stdout.split()
        strays = [h for h in hits if (ROOT / h).resolve() not in own]
        self.assertEqual(strays, [], "the codecs stay unwired until the relays and flags exist")

    def test_swift_closures_are_typed_for_older_xcode(self):
        for path in SOURCES["swift"] + TESTS["swift"]:
            text = read(path)
            self.assertNotIn("? nil : {", text, path.name)
            self.assertNotIn("?? {", text, path.name)

    def test_secrets_stay_out_of_logs_and_messages(self):
        for twin, paths in SOURCES.items():
            for path in paths:
                text = read(path)
                self.assertNotRegex(text, r"\bprint\(|\bNSLog\(|\bLog\.[dviwe]\(|console\.(log|warn|error|info)\(|println\(",
                                    path.name)
        swift = "\n".join(read(p) for p in SOURCES["swift"])
        self.assertIn("CustomReflectable", swift, "Swift redacts credential-bearing values from dump and mirrors")
        kotlin = "\n".join(read(p) for p in SOURCES["kotlin"])
        self.assertIn("override fun toString", kotlin, "Kotlin redacts credential-bearing values")
        for twin in SOURCES:
            text = "\n".join(read(p) for p in SOURCES[twin])
            self.assertRegex(text, r"(?i)constantTimeEquals", twin)

    def test_fixed_test_keys_exist_only_in_the_fixtures(self):
        secrets = []
        for path in (DL_VECTORS, ST_VECTORS):
            value = json.loads(read(path))
            if "identities" in value:
                secrets += [i["seed"] for i in value["identities"].values()] + [value["vaultKey"], value["commandKey"]]
            if "keys" in value:
                secrets += [k["privateKey"] for k in value["keys"].values()]
        for twin, paths in SOURCES.items():
            text = "\n".join(read(p) for p in paths)
            for secret in secrets:
                self.assertNotIn(secret, text, twin)

    def test_no_em_or_en_dashes(self):
        for path in ALL_FILES:
            text = read(path)
            self.assertNotIn(chr(0x2014), text, path.name)
            self.assertNotIn(chr(0x2013), text, path.name)


if __name__ == "__main__":
    if "--write" in sys.argv:
        write_fixtures()
        sys.exit(0)
    unittest.main()
