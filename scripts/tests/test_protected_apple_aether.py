"""Protected Apple Aether pins: per-ref package maps, exact graph pins, fail-closed release refs.

0.5.8 Beta 1 and Beta 2 candidate.1 retain the AetherEngine 7.53.0 graph.
Beta 2 candidates .2 to .6 and Beta 3 retain their 7.82.0 graph.
Betas 4 and 5 and their packaging checks select 7.85.0.

Synthetic SwiftPM locks and checkouts only; no xcodebuild, network or GitHub context.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


VERIFIER = load("protected_apple_aether", "scripts/verify-protected-apple-aether.py")
CHECKER = load("ci_direct_beta", "scripts/verify-ci-direct-beta.py")
SOURCE = "a" * 40
# Frozen: 0.5.8 Beta 1 is built from this ref on the AetherEngine 7.53.0 graph; its map entry never changes.
CANDIDATE = "refs/tags/v0.5.8-beta.1-candidate.3"
BETA2 = "refs/tags/v0.5.8-beta.2-candidate.6"
BETA2_782 = ("refs/tags/v0.5.8-beta.2-candidate.2",
               "refs/tags/v0.5.8-beta.2-candidate.3", "refs/tags/v0.5.8-beta.2-candidate.4",
               "refs/tags/v0.5.8-beta.2-candidate.5", BETA2)
BETA3 = "refs/tags/v0.5.8-beta.3"
BETA3_RECOVERY = BETA3 + "-candidate.1"
BETA4 = "refs/tags/v0.5.8-beta.4"
BETA5 = "refs/tags/v0.5.8-beta.5"
REFS_782 = (*BETA2_782, BETA3, BETA3_RECOVERY)
# Earlier candidates retain their own maps even when the hosted checker moves to a new build.
BETA1_PRIOR = ("refs/tags/v0.5.8-beta.1-candidate.1", "refs/tags/v0.5.8-beta.1-candidate.2")
BETA2_PRIOR = "refs/tags/v0.5.8-beta.2-candidate.1"
PRIOR = (*BETA1_PRIOR, BETA2_PRIOR)
# Unreviewed refs that must fail closed in every gate.
UNREVIEWED = ("refs/tags/v0.5.8-beta.1-candidate.4", "refs/tags/v0.5.8-beta.2-candidate.7",
              "refs/tags/v0.5.8-beta.2", "refs/tags/v0.5.8-beta.3-candidate.2",
              "refs/tags/v0.5.8-beta.03", "refs/tags/v0.5.8-beta.30", BETA4 + "-candidate.1",
              BETA5 + "-candidate.1", "refs/tags/v0.5.8-beta.6")
HISTORICAL = ("refs/tags/v0.5.6-beta.12-candidate.3", "refs/tags/v0.5.6-beta.13-candidate.1",
              "refs/tags/v0.5.6-beta.14-candidate.2", "refs/tags/v0.5.6-beta.15-candidate.6",
              "refs/tags/v0.5.7")
PROTECTED_REFS = (*HISTORICAL, *PRIOR, CANDIDATE, *REFS_782, BETA4, BETA5)
UPSTREAM = "https://github.com/superuser404notfound/"
# The two pins the published refs, 0.5.6 Beta 12 through 0.5.7, check in the release build.
REVIEWED_PINS = {
    "aetherengine": ("AetherEngine", UPSTREAM + "AetherEngine", "7.53.0", "4a82484b256deb70a2ae80d6923707d1fe54c6e7"),
    "libdovi": ("LibDovi", UPSTREAM + "LibDovi", "2.1.0", "0d7cce1d6836a30d13a3a2326e50a153af53f014"),
}
# Every package the AetherEngine 7.53.0 graph resolves under Xcode 26.6 (v0.5.7 run 43995790455: AetherEngine
# 7.53.0, FFmpegBuild 3.11.1, LibDovi 2.1.0 and SMBClient 0.3.1, plus GoogleCast and GTMSessionFetcher, which
# the app pins itself). The 0.5.8 Beta 1 candidate's release build holds all four to these commits.
GRAPH_PINS = {
    **REVIEWED_PINS,
    "ffmpegbuild": ("FFmpegBuild", UPSTREAM + "FFmpegBuild", "3.11.1", "6b5d084664234649c258248d16111dbac64684be"),
    "smbclient": ("SMBClient", "https://github.com/kishikawakatsumi/SMBClient", "0.3.1",
                  "e636c2b2458930770932a36d311ec9d478575b90"),
}
# The next AetherEngine and LibDovi tags: a resolve that floats onto either must not pass for a 7.53.0 ref.
# NEXT_LIBDOVI is also the LibDovi of the 7.82.0 graph below.
NEXT_ENGINE = ("AetherEngine", UPSTREAM + "AetherEngine", "7.53.1", "0839aeee18dd0818c5c307a3c5ecba8ea3161b22")
NEXT_LIBDOVI = ("LibDovi", UPSTREAM + "LibDovi", "2.2.0", "caff700968700467c089a3f38c8b4180620518b5")
# FFmpegBuild 3.12.0 is the next minor upstream; 3.11.2 and SMBClient 0.3.2 stand in for a patch tag published
# inside the upToNextMinor ranges AetherEngine 7.53.0 declares.
NEXT_FFMPEGBUILD = ("FFmpegBuild", UPSTREAM + "FFmpegBuild", "3.12.0", "4eba12172680a357542368e36afce1b42d4c47bf")
PATCH_FFMPEGBUILD = ("FFmpegBuild", UPSTREAM + "FFmpegBuild", "3.11.2", "d" * 40)
PATCH_SMBCLIENT = ("SMBClient", "https://github.com/kishikawakatsumi/SMBClient", "0.3.2", "d" * 40)
# LibTrueHD 3.1.0, the newest tag in the range AetherEngine 7.53.0 declares (annotated tag e53b9c79, peeled commit
# below). The 0.5.8 Beta 1 candidate reviews LibTrueHD absent, so even this pin must fail there.
LIBTRUEHD_3_1_0 = ("LibTrueHD", UPSTREAM + "LibTrueHD", "3.1.0", "73bee84d7ac7b8619db570e36490b92761fe91a6")
UNRELATED_PIN = {"identity": "google-cast-ios-sdk", "kind": "remoteSourceControl",
                 "location": "https://github.com/googlecast/google-cast-ios-sdk",
                 "state": {"revision": "c" * 40, "version": "4.8.6"}}
# Synthetic trait-gated pin for the generic "absent or exact" rule, only inside the tests.
FIXTURE_REF = "refs/tags/v0.0.0-candidate.1"
FIXTURE_TRUEHD = ("LibTrueHD", UPSTREAM + "LibTrueHD", "9.9.9", "7" * 40)
# Frozen at the exact versions carried by the protected Beta 2 and Beta 3 receipts.
PINS_782 = {
    "aetherengine": ("AetherEngine", UPSTREAM + "AetherEngine", "7.82.0", "422784f7f1309129537f307decddb29acb093062"),
    "ffmpegbuild": ("FFmpegBuild", UPSTREAM + "FFmpegBuild", "4.1.3", "ed3acf56523c8f8559994484ca5207faee103b0c"),
    "libdovi": ("LibDovi", UPSTREAM + "LibDovi", "2.2.0", "caff700968700467c089a3f38c8b4180620518b5"),
    "libtruehd": ("LibTrueHD", UPSTREAM + "LibTrueHD", "3.2.1", "75d2090039f09a52ac7bcc81e78fb2dafb1371af"),
    "smbclient": ("SMBClient", "https://github.com/kishikawakatsumi/SMBClient", "0.3.1",
                  "e636c2b2458930770932a36d311ec9d478575b90"),
}
# LibTrueHD is reached only through AetherEngine's TrueHDObjectAudio trait, which is off. Xcode 26.6 does not
# resolve it (v0.5.7 run 43995790455 lists AetherEngine, FFmpegBuild, LibDovi, SMBClient, GoogleCast and
# GTMSessionFetcher in all seven resolves); another toolchain may. Either way the other four stay mandatory.
LINKED_782 = {key: row for key, row in PINS_782.items() if key != "libtruehd"}
# Independent expected pins for the development project and packaging lane only.
SELECTED_PINS = {
    **PINS_782,
    "aetherengine": ("AetherEngine", UPSTREAM + "AetherEngine", "7.85.0", "7e0235fae75e58f2ba6c9ff0fa9aefaca74a5c66"),
    "ffmpegbuild": ("FFmpegBuild", UPSTREAM + "FFmpegBuild", "4.2.2", "1d079deaf86e1bc54e223951a77920bcb266db05"),
}
SELECTED_LINKED = {key: row for key, row in SELECTED_PINS.items() if key != "libtruehd"}
# The two pins the 7.81.0 graph held that 7.82.0 replaces. A lock still carrying either is stale.
STALE_ENGINE = ("AetherEngine", UPSTREAM + "AetherEngine", "7.81.0", "f41a67614f567acdbed0516e3b4c3023bb4488e8")
STALE_FFMPEGBUILD = ("FFmpegBuild", UPSTREAM + "FFmpegBuild", "4.1.0", "bcb6972b3182b550b1880e37e4c89e75b807a5e0")
STALE_GRAPH = [STALE_ENGINE, STALE_FFMPEGBUILD, *(row for key, row in PINS_782.items()
                                                  if key not in ("aetherengine", "ffmpegbuild"))]
# Not published upstream: a later engine patch, and an FFmpegBuild patch inside the upToNextMinor 4.1.0 range that
# AetherEngine 7.82.0 declares. A fresh resolve could float onto either after this review.
UNRELEASED_ENGINE = ("AetherEngine", UPSTREAM + "AetherEngine", "7.82.1", "d" * 40)
UNRELEASED_FFMPEGBUILD = ("FFmpegBuild", UPSTREAM + "FFmpegBuild", "4.1.4", "d" * 40)
# The git blob of FFmpegBuild's LICENSES/README.md at the pinned tag, which the app bundles byte for byte as
# app/Resources/licenses/aether-engine/FFmpegBuild-README.md. 4.1.3 adds the note on the three aarch64 FFmpeg
# files that upstream relicensed to LGPL-2.1-or-later after n9.1, which 4.1.0 still shipped under a GPL header.
FFMPEGBUILD_LICENCE_README = {
    "4.1.3": "ae3b2dc6fbc258d4b34602499015146df557bbf7",
    "4.2.2": "ae3b2dc6fbc258d4b34602499015146df557bbf7",
}
# The release documentation at the repository root is a different file.
FFMPEGBUILD_ROOT_README = {
    "4.1.3": "04e4c275bc7c238731301481716b1b503b5424d5",
    "4.2.2": "78b1353e1a173db77b1403f608334be2694df8aa",
}
# A second synthetic ref must still fail closed outside the fixtures.
NEXT_FIXTURE_REF = "refs/tags/v0.0.0-candidate.2"
# The resolve step runs for every dispatch except a historical recovery cut, which predates AetherEngine.
RESOLVE_CONDITION = "github.event_name == 'workflow_dispatch' && inputs.recovery_source_commit == ''"


def environment(ref, release_tag=""):
    return {"BUILD_SOURCE_SHA": SOURCE, "GITHUB_SHA": SOURCE, "GITHUB_REF": ref, "GITHUB_RUN_ID": "5",
            "GITHUB_RUN_ATTEMPT": "1", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REPOSITORY": "VortXTV/VortX", "RELEASE_TAG": release_tag}


def pin(name, location, version, revision):
    return {"identity": name.lower(), "kind": "remoteSourceControl", "location": location + ".git",
            "state": {"revision": revision, "version": version}}


def receipt_packages(pins):
    """The receipt rows a map's exact pins produce; a package reviewed absent has no row."""
    return {key: {"version": version, "revision": revision, "location": location}
            for key, (_, location, version, revision) in pins.items() if revision is not None}


def step_block(workflow, name):
    match = re.search(r"^      - name: " + re.escape(name) + r"\n(.*?)(?=^      - (?:name|uses):|\Z)",
                      workflow, re.M | re.S)
    if match is None:
        raise AssertionError("missing workflow step: " + name)
    return match.group(1)


class NativeNormalizer(unittest.TestCase):
    def test_imports_only_the_checked_bytes_and_rejects_a_modified_verifier(self):
        original = ROOT / "scripts/verify-native-apple-package.py"
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(
                os.environ, {"NATIVE_PACKAGE_VERIFIER_DIR": directory}):
            staged = Path(directory) / original.name
            staged.write_bytes(original.read_bytes())
            read = VERIFIER.read_bounded

            def swap_after_read(path):
                data = read(path)
                path.write_text("raise RuntimeError('unverified bytes imported')")
                return data

            with mock.patch.object(VERIFIER, "read_bounded", side_effect=swap_after_read):
                normalize = VERIFIER.native_normalizer()
            self.assertEqual(normalize.__name__, "unsigned_hash")
            self.assertEqual(normalize.__module__, "vortx_native_package_verifier")
            with self.assertRaisesRegex(ValueError, "differs from the candidate source"):
                VERIFIER.native_normalizer()


class ResolutionCase(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()

    def resolve(self, ref, pins, heads=None, dirty=(), checkouts=None, links=()):
        """`checkouts` names the checkout directories on disk; by default one per pin. `links` names dangling
        symlinks planted among them. Each call starts empty."""
        self.packages = Path(tempfile.mkdtemp(dir=self.root)) / "packages"
        (self.packages / "checkouts").mkdir(parents=True)
        for name in (checkouts if checkouts is not None else [row[0] for row in pins]):
            (self.packages / "checkouts" / name).mkdir(parents=True, exist_ok=True)
        for name in links:
            (self.packages / "checkouts" / name).symlink_to(self.packages / "missing")
        lock = self.packages.parent / "Package.resolved"
        lock.write_text(json.dumps({"version": 3, "pins": [pin(*row) for row in pins] + [UNRELATED_PIN]}))
        heads = heads or {}

        def run(*args):
            args = [str(arg) for arg in args]
            if args[:2] == ["git", "rev-parse"]:
                return SOURCE
            checkout = Path(args[2]).name
            if args[3:] == ["rev-parse", "HEAD"]:
                if checkout in heads:
                    return heads[checkout]
                return next(row[3] for row in pins if row[0] == checkout)
            if args[3] == "status":
                return " M dirty" if checkout in dirty else ""
            raise AssertionError(args)

        arguments = mock.Mock(packages=self.packages, lock=lock)
        with mock.patch.dict(os.environ, environment(ref), clear=True), mock.patch.object(VERIFIER, "run", run):
            return VERIFIER.resolution(arguments)


class ProtectedResolution(ResolutionCase):
    RECEIPT_KEYS = {"schemaVersion", "sourceCommit", "workflowCommit", "ref", "runId", "attempt",
                    "packageResolvedSha256", "packages"}
    GRAPH = list(GRAPH_PINS.values())

    def without(self, key):
        return [row for other, row in GRAPH_PINS.items() if other != key]

    def test_next_candidate_pins_the_whole_7_53_0_graph_and_records_libtruehd_absent(self):
        receipt = self.resolve(CANDIDATE, self.GRAPH)
        self.assertEqual(receipt["ref"], CANDIDATE)
        self.assertEqual(receipt["packages"], receipt_packages(GRAPH_PINS))
        self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": "absent"})
        self.assertEqual(set(receipt), self.RECEIPT_KEYS | {"traitGatedPackages"})
        # The exact shape the hosted checker admits for 0.5.8 beta 1, and the only one.
        (admitted, trait_gated), = CHECKER.aether_resolutions("v0.5.8-beta.1")
        self.assertEqual((receipt["packages"], receipt["traitGatedPackages"]), (admitted, trait_gated))

    def test_beta_2_and_previous_candidates_bind_the_reviewed_graph_with_their_own_identities(self):
        self.assertEqual("refs/tags/" + CHECKER.build_tag("v0.5.8-beta.2"), BETA2)
        for ref in BETA2_782:
            with self.subTest(ref=ref):
                receipt = self.resolve(ref, list(LINKED_782.values()))
                self.assertEqual(receipt["ref"], ref)
                self.assertEqual(receipt["packages"], receipt_packages(LINKED_782))
                self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": "absent"})
                self.assertEqual(CHECKER.aether_resolutions("v0.5.8-beta.2"),
                                 ((receipt["packages"], receipt["traitGatedPackages"]),))
                with self.assertRaisesRegex(ValueError, "LibTrueHD"):
                    self.resolve(ref, [*LINKED_782.values(), LIBTRUEHD_3_1_0])
                with self.assertRaisesRegex(ValueError, "AetherEngine"):
                    self.resolve(ref, self.GRAPH)

    def test_every_graph_pin_stays_mandatory(self):
        for key, row in GRAPH_PINS.items():
            name = row[0]
            with self.subTest(package=name, case="missing"), \
                    self.assertRaisesRegex(ValueError, f"missing or ambiguous SwiftPM pin for {name}"):
                self.resolve(CANDIDATE, self.without(key))
            with self.subTest(package=name, case="two pins"), \
                    self.assertRaisesRegex(ValueError, f"missing or ambiguous SwiftPM pin for {name}"):
                self.resolve(CANDIDATE, self.GRAPH + [row])
            with self.subTest(package=name, case="pinned without a checkout"), \
                    self.assertRaisesRegex(ValueError, f"{name} is pinned but has no checkout"):
                self.resolve(CANDIDATE, self.GRAPH, checkouts=[value[0] for value in self.without(key)])

    def test_wrong_location_version_or_revision_and_moved_or_dirty_checkouts_fail(self):
        for key, (name, location, version, revision) in GRAPH_PINS.items():
            for label, changed in (("another owner", (name, f"https://github.com/someone-else/{name}", version, revision)),
                                   ("another revision", (name, location, version, "e" * 40)),
                                   ("another version", (name, location, "9.9.9", revision))):
                with self.subTest(package=name, case=label), self.assertRaisesRegex(ValueError, name):
                    self.resolve(CANDIDATE, self.without(key) + [changed])
            with self.subTest(package=name, case="checkout off its pin"), self.assertRaisesRegex(ValueError, name):
                self.resolve(CANDIDATE, self.GRAPH, heads={name: "f" * 40})
            with self.subTest(package=name, case="dirty checkout"), self.assertRaisesRegex(ValueError, name):
                self.resolve(CANDIDATE, self.GRAPH, dirty={name})

    def test_ffmpegbuild_and_smbclient_cannot_float_or_change_owner(self):
        # Both are upToNextMinor ranges upstream and Package.resolved is not tracked, so only these checks stop a
        # fresh resolve from linking an unreviewed FFmpeg into the app.
        for key, changed in (("ffmpegbuild", PATCH_FFMPEGBUILD), ("ffmpegbuild", NEXT_FFMPEGBUILD),
                             ("ffmpegbuild", ("FFmpegBuild", "https://github.com/someone-else/FFmpegBuild", "3.11.1",
                                              GRAPH_PINS["ffmpegbuild"][3])),
                             ("smbclient", PATCH_SMBCLIENT),
                             ("smbclient", ("SMBClient", UPSTREAM + "SMBClient", "0.3.1", GRAPH_PINS["smbclient"][3]))):
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, changed[0]):
                self.resolve(CANDIDATE, self.without(key) + [changed])

    def test_a_resolve_that_floats_to_the_next_engine_or_libdovi_fails(self):
        for key, changed in (("aetherengine", NEXT_ENGINE), ("libdovi", NEXT_LIBDOVI)):
            for ref in (CANDIDATE, *PRIOR, *HISTORICAL):
                with self.subTest(package=changed[0], ref=ref), self.assertRaisesRegex(ValueError, changed[0]):
                    self.resolve(ref, self.without(key) + [changed])

    def test_the_7_82_0_graph_cannot_pass_for_a_7_53_0_ref(self):
        for ref in (CANDIDATE, *PRIOR, *HISTORICAL):
            for label, pins in (("with LibTrueHD", list(PINS_782.values())),
                                ("without LibTrueHD", list(LINKED_782.values()))):
                with self.subTest(ref=ref, lock=label), self.assertRaisesRegex(ValueError, "AetherEngine"):
                    self.resolve(ref, pins)

    def test_next_candidate_rejects_any_libtruehd_pin_or_checkout(self):
        name = "LibTrueHD"
        for label, row in (("the newest 3.1.0 commit", LIBTRUEHD_3_1_0),
                           ("the annotated tag object", (*LIBTRUEHD_3_1_0[:3], "e53b9c792cf59c541c86e374c00be2ef65e14aee")),
                           ("another owner", (name, "https://github.com/someone-else/LibTrueHD", *LIBTRUEHD_3_1_0[2:])),
                           ("an unreviewed revision", FIXTURE_TRUEHD)):
            with self.subTest(case=label), self.assertRaisesRegex(ValueError, "LibTrueHD is pinned but reviewed absent"):
                self.resolve(CANDIDATE, self.GRAPH + [row])
        with self.assertRaisesRegex(ValueError, "LibTrueHD is pinned but reviewed absent"):
            self.resolve(CANDIDATE, self.GRAPH + [LIBTRUEHD_3_1_0, LIBTRUEHD_3_1_0])
        with self.assertRaisesRegex(ValueError, "LibTrueHD has a checkout but no SwiftPM pin"):
            self.resolve(CANDIDATE, self.GRAPH, checkouts=[row[0] for row in self.GRAPH] + [name])
        # A dangling link where the checkout would be is not absent either.
        with self.assertRaisesRegex(ValueError, "LibTrueHD has a checkout but no SwiftPM pin"):
            self.resolve(CANDIDATE, self.GRAPH, links=[name])

    def test_published_refs_keep_their_original_evidence_meaning(self):
        for ref in HISTORICAL:
            for label, pins in (("two pins", list(REVIEWED_PINS.values())), ("whole graph", self.GRAPH)):
                with self.subTest(ref=ref, lock=label):
                    receipt = self.resolve(ref, pins)
                    # The hosted checker compares these receipts byte-for-byte with its frozen map.
                    self.assertEqual(receipt["packages"], CHECKER.BETA12_AETHER_PACKAGES)
                    self.assertEqual(set(receipt), self.RECEIPT_KEYS)

    def test_earlier_candidates_keep_their_original_evidence_meaning(self):
        self.assertEqual("refs/tags/" + CHECKER.build_tag("v0.5.8-beta.1"), CANDIDATE)
        self.assertEqual("refs/tags/" + CHECKER.build_tag("v0.5.8-beta.2"), BETA2)
        self.assertNotIn("refs/tags/" + CHECKER.build_tag("v0.5.8-beta.2"), PRIOR)
        for previous in PRIOR:
            with self.subTest(ref=previous):
                receipt = self.resolve(previous, self.GRAPH)
                self.assertEqual(receipt["ref"], previous)
                self.assertEqual(receipt["packages"], receipt_packages(GRAPH_PINS))
                self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": "absent"})
                with self.assertRaisesRegex(ValueError, "LibTrueHD is pinned but reviewed absent"):
                    self.resolve(previous, self.GRAPH + [LIBTRUEHD_3_1_0])

    def test_unlisted_ref_cannot_produce_evidence(self):
        for ref in (*UNREVIEWED, "refs/tags/v0.5.8-beta.1-candidate.20", "refs/tags/v0.5.8-beta.1-candidate.2-rc",
                    "refs/tags/v0.5.8-beta.1", "refs/tags/v0.5.8", "refs/heads/main", FIXTURE_REF, NEXT_FIXTURE_REF):
            for label, pins in (("7.53.0 graph", self.GRAPH), ("7.82.0 graph", list(PINS_782.values())),
                                ("selected graph", list(SELECTED_PINS.values()))):
                with self.subTest(ref=ref, lock=label), self.assertRaisesRegex(ValueError, "exact candidate"):
                    self.resolve(ref, pins)


class Frozen782Resolution(ResolutionCase):
    """Exercise the 7.82.0 graph through its protected build refs."""

    def test_beta_3_keeps_each_reviewed_pin_and_its_own_receipt(self):
        for pins, policy in ((LINKED_782, "absent"), (PINS_782, "pinned")):
            with self.subTest(libtruehd=policy):
                receipt = self.resolve(BETA3, list(pins.values()))
                self.assertEqual(receipt["ref"], BETA3)
                self.assertEqual(receipt["packages"], receipt_packages(pins))
                self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": policy})
        for key, (name, location, version, _) in PINS_782.items():
            others = [row for other, row in PINS_782.items() if other != key]
            with self.subTest(package=name), self.assertRaisesRegex(ValueError, name):
                self.resolve(BETA3, [*others, (name, location, version, "0" * 40)])
        with self.assertRaisesRegex(ValueError, "AetherEngine"):
            self.resolve(BETA3, list(GRAPH_PINS.values()))

    def test_beta4_and_beta5_require_exact_785_and_consistent_optional_receipt(self):
        for ref in (BETA4, BETA5):
            tag = ref.removeprefix("refs/tags/")
            for pinned in (False, True):
                pins = {k: pin for k, pin in SELECTED_PINS.items() if pinned or k != "libtruehd"}
                row = self.resolve(ref, list(pins.values()))
                self.assertEqual(row["packages"], receipt_packages(pins))
                self.assertIn((row["packages"], row["traitGatedPackages"]), CHECKER.aether_resolutions(tag))
            with self.assertRaises(ValueError):
                self.resolve(ref, list(PINS_782.values()))
            with mock.patch.dict(os.environ, RELEASE_TAG=tag):
                self.assertEqual(VERIFIER.checked_release_tag(ref), tag)
        for ref, tag in ((BETA4, "v0.5.8-beta.3"), (BETA2, "v0.5.8-beta.4"),
                         (BETA5, "v0.5.8-beta.4"), (BETA4, "v0.5.8-beta.5"),
                         (BETA5, "v0.5.8-beta.6"), (BETA2, "v0.5.8-beta.5")):
            with mock.patch.dict(os.environ, RELEASE_TAG=tag), self.assertRaises(ValueError):
                VERIFIER.checked_release_tag(ref)

    def test_selected_packages_cannot_replace_either_pin_on_any_782_ref(self):
        for ref in REFS_782:
            for key in ("aetherengine", "ffmpegbuild"):
                rows = {**LINKED_782, key: SELECTED_PINS[key]}
                with self.subTest(ref=ref, key=key), self.assertRaisesRegex(ValueError, rows[key][0]):
                    self.resolve(ref, list(rows.values()))

    def test_every_resolved_package_is_pinned_exactly_and_libtruehd_is_recorded_pinned(self):
        receipt = self.resolve(BETA2, list(PINS_782.values()))
        self.assertEqual(receipt["ref"], BETA2)
        self.assertEqual(receipt["packages"], receipt_packages(PINS_782))
        self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": "pinned"})

    def test_trait_gated_libtruehd_may_be_absent_like_the_xcode_26_6_resolve(self):
        # No libtruehd pin and no LibTrueHD checkout: the receipt says so.
        receipt = self.resolve(BETA2, list(LINKED_782.values()))
        self.assertEqual(receipt["packages"], receipt_packages(LINKED_782))
        self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": "absent"})

    def test_absent_libtruehd_pin_with_a_checkout_or_link_on_disk_is_rejected(self):
        # A checkout nobody pinned is not "absent": something resolved it outside the lock.
        with self.assertRaisesRegex(ValueError, "LibTrueHD has a checkout but no SwiftPM pin"):
            self.resolve(BETA2, list(LINKED_782.values()),
                         checkouts=[row[0] for row in LINKED_782.values()] + ["LibTrueHD"])
        with self.assertRaisesRegex(ValueError, "LibTrueHD has a checkout but no SwiftPM pin"):
            self.resolve(BETA2, list(LINKED_782.values()), links=["LibTrueHD"])

    def test_present_libtruehd_must_be_the_exact_clean_reviewed_pin(self):
        rows = list(PINS_782.values())
        name, location, version, revision = PINS_782["libtruehd"]
        for label, case in (("checkout off its pin", dict(pins=rows, heads={name: "f" * 40})),
                            ("dirty checkout", dict(pins=rows, dirty={name})),
                            ("pinned without a checkout", dict(pins=rows, checkouts=[row[0] for row in LINKED_782.values()])),
                            ("two pins", dict(pins=rows + [PINS_782["libtruehd"]])),
                            # The annotated tag object, not the commit SwiftPM checks out.
                            ("the annotated tag object", dict(pins=list(LINKED_782.values()) +
                                                              [(name, location, version, "06d8aa1c937eff9002feb901db36630c5ed8d542")])),
                            ("a later tag", dict(pins=list(LINKED_782.values()) + [(name, location, "3.2.2", "e" * 40)])),
                            ("another owner", dict(pins=list(LINKED_782.values()) +
                                                   [(name, "https://github.com/someone-else/LibTrueHD", version, revision)])),
                            ("the 3.1.0 commit 7.53.0 would resolve", dict(pins=list(LINKED_782.values()) + [LIBTRUEHD_3_1_0]))):
            with self.subTest(case=label), self.assertRaisesRegex(ValueError, "LibTrueHD"):
                self.resolve(BETA2, **case)

    def test_the_four_linked_packages_stay_mandatory_and_exact(self):
        for key, (name, location, version, revision) in LINKED_782.items():
            others = [row for other, row in PINS_782.items() if other != key]
            with self.subTest(package=name, case="missing"), \
                    self.assertRaisesRegex(ValueError, f"missing or ambiguous SwiftPM pin for {name}"):
                self.resolve(BETA2, others)
            with self.subTest(package=name, case="two pins"), \
                    self.assertRaisesRegex(ValueError, f"missing or ambiguous SwiftPM pin for {name}"):
                self.resolve(BETA2, list(PINS_782.values()) + [PINS_782[key]])
            for label, changed in (("another owner", (name, f"https://github.com/someone-else/{name}", version, revision)),
                                   ("another revision", (name, location, version, "e" * 40)),
                                   ("another version", (name, location, "9.9.9", revision))):
                with self.subTest(package=name, case=label), self.assertRaisesRegex(ValueError, name):
                    self.resolve(BETA2, others + [changed])
            with self.subTest(package=name, case="checkout off its pin"), self.assertRaisesRegex(ValueError, name):
                self.resolve(BETA2, list(PINS_782.values()), heads={name: "f" * 40})
            with self.subTest(package=name, case="dirty checkout"), self.assertRaisesRegex(ValueError, name):
                self.resolve(BETA2, list(PINS_782.values()), dirty={name})

    def test_ffmpegbuild_and_smbclient_cannot_float_fall_back_or_change_owner(self):
        name, location, version, revision = PINS_782["ffmpegbuild"]
        for key, changed in (("ffmpegbuild", (name, location, "4.1.4", revision)),
                             ("ffmpegbuild", UNRELEASED_FFMPEGBUILD),
                             ("ffmpegbuild", STALE_FFMPEGBUILD),
                             ("ffmpegbuild", (name, location, version, STALE_FFMPEGBUILD[3])),
                             ("ffmpegbuild", (name, location, "4.0.1", "801347951e2703a158cca2b53caf1539af259bd8")),
                             ("ffmpegbuild", (name, location, version, "8147253d4de32ad7adbd4c4e3085890acdeb032f")),
                             ("ffmpegbuild", GRAPH_PINS["ffmpegbuild"]),
                             ("ffmpegbuild", (name, "https://github.com/someone-else/FFmpegBuild", version, revision)),
                             ("smbclient", PATCH_SMBCLIENT),
                             ("smbclient", ("SMBClient", UPSTREAM + "SMBClient", "0.3.1", PINS_782["smbclient"][3]))):
            pins = [row for other, row in PINS_782.items() if other != key] + [changed]
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, changed[0]):
                self.resolve(BETA2, pins)

    def test_an_older_graph_or_an_unreleased_engine_cannot_pass_for_the_782_map(self):
        for key, changed in (("aetherengine", GRAPH_PINS["aetherengine"]), ("libdovi", GRAPH_PINS["libdovi"]),
                             ("aetherengine", NEXT_ENGINE), ("aetherengine", STALE_ENGINE),
                             ("aetherengine", (*STALE_ENGINE[:3], PINS_782["aetherengine"][3])),
                             ("aetherengine", UNRELEASED_ENGINE)):
            pins = [row for other, row in PINS_782.items() if other != key] + [changed]
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, changed[0]):
                self.resolve(BETA2, pins)
        for label, pins in (("7.53.0 graph", list(GRAPH_PINS.values())), ("7.81.0 graph", STALE_GRAPH)):
            with self.subTest(lock=label), self.assertRaisesRegex(ValueError, "AetherEngine"):
                self.resolve(BETA2, pins)


class SelectedGraphResolution(ResolutionCase):
    def test_selected_receipts_require_both_new_pins_without_a_release_ref(self):
        self.assertNotIn(FIXTURE_REF, VERIFIER.PACKAGES_BY_REF)
        with mock.patch.dict(VERIFIER.PACKAGES_BY_REF, {FIXTURE_REF: VERIFIER.CURRENT_PACKAGES}):
            for pins, policy in ((SELECTED_LINKED, "absent"), (SELECTED_PINS, "pinned")):
                with self.subTest(libtruehd=policy):
                    receipt = self.resolve(FIXTURE_REF, list(pins.values()))
                    self.assertEqual(receipt["packages"], receipt_packages(pins))
                    self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": policy})
            for key in ("aetherengine", "ffmpegbuild"):
                name, location, version, revision = SELECTED_PINS[key]
                for changed in (PINS_782[key], (name, location, PINS_782[key][2], revision),
                                (name, location, version, PINS_782[key][3])):
                    with self.subTest(row=changed), self.assertRaisesRegex(ValueError, name):
                        self.resolve(FIXTURE_REF, list({**SELECTED_LINKED, key: changed}.values()))
        self.assertNotIn(FIXTURE_REF, VERIFIER.PACKAGES_BY_REF)


class TraitGatedPackages(ResolutionCase):
    """The generic "absent or exact" rule, exercised on a map built here."""

    def setUp(self):
        super().setUp()
        self.fixture = {**VERIFIER.AETHER_7_53, "libtruehd": FIXTURE_TRUEHD}
        patcher = mock.patch.dict(VERIFIER.PACKAGES_BY_REF, {FIXTURE_REF: self.fixture})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_release_ref_maps_require_the_reviewed_trait_gated_policy(self):
        self.assertEqual(VERIFIER.TRAIT_GATED, {"libtruehd": "TrueHDObjectAudio"})
        # Both graphs hold LibTrueHD at its reviewed 3.2.1 commit whenever present.
        self.assertEqual(VERIFIER.CURRENT_PACKAGES["libtruehd"], SELECTED_PINS["libtruehd"])
        self.assertEqual(VERIFIER.AETHER_7_82["libtruehd"], PINS_782["libtruehd"])
        for ref, packages in VERIFIER.PACKAGES_BY_REF.items():
            if ref == FIXTURE_REF:
                continue
            for key, (name, location, version, revision) in packages.items():
                with self.subTest(ref=ref, package=name):
                    if key in VERIFIER.TRAIT_GATED:
                        if ref in (*REFS_782, BETA4, BETA5, VERIFIER.TRIAL_REF):
                            self.assertEqual((name, location, version, revision), PINS_782[key])
                        else:
                            self.assertEqual((version, revision), (None, None))
                    else:
                        self.assertRegex(version, r"^[0-9]+\.[0-9]+\.[0-9]+$")
                        self.assertRegex(revision, r"^[0-9a-f]{40}$")
        self.assertEqual(VERIFIER.PACKAGES_BY_REF[CANDIDATE]["libtruehd"],
                         ("LibTrueHD", UPSTREAM + "LibTrueHD", None, None))

    def test_absent_trait_gated_package_is_recorded_absent(self):
        receipt = self.resolve(FIXTURE_REF, list(GRAPH_PINS.values()))
        self.assertEqual(receipt["packages"], receipt_packages(REVIEWED_PINS))
        self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": "absent"})

    def test_exact_trait_gated_pin_is_recorded_pinned(self):
        receipt = self.resolve(FIXTURE_REF, list(GRAPH_PINS.values()) + [FIXTURE_TRUEHD])
        self.assertEqual(receipt["packages"], receipt_packages(self.fixture))
        self.assertEqual(receipt["traitGatedPackages"], {"libtruehd": "pinned"})

    def test_absent_pin_with_a_checkout_on_disk_is_rejected(self):
        # A checkout nobody pinned is not "absent": something resolved it outside the lock.
        with self.assertRaisesRegex(ValueError, "LibTrueHD has a checkout but no SwiftPM pin"):
            self.resolve(FIXTURE_REF, list(GRAPH_PINS.values()),
                         checkouts=[row[0] for row in GRAPH_PINS.values()] + ["LibTrueHD"])

    def test_present_trait_gated_pin_must_be_the_exact_clean_pin(self):
        rows = list(GRAPH_PINS.values()) + [FIXTURE_TRUEHD]
        name, location, version, revision = FIXTURE_TRUEHD
        for label, case in (("checkout off its pin", dict(pins=rows, heads={name: "f" * 40})),
                            ("dirty checkout", dict(pins=rows, dirty={name})),
                            ("pinned without a checkout", dict(pins=rows, checkouts=[row[0] for row in GRAPH_PINS.values()])),
                            ("another revision", dict(pins=list(GRAPH_PINS.values()) + [(name, location, version, "e" * 40)])),
                            ("another owner", dict(pins=list(GRAPH_PINS.values()) +
                                                   [(name, "https://github.com/someone-else/LibTrueHD", version, revision)])),
                            ("two pins", dict(pins=rows + [FIXTURE_TRUEHD]))):
            with self.subTest(case=label), self.assertRaisesRegex(ValueError, "LibTrueHD"):
                self.resolve(FIXTURE_REF, **case)

    def test_a_linked_package_without_a_reviewed_pin_fails_closed(self):
        # Only a trait-gated package may be listed without a version and commit.
        name, location, _, _ = GRAPH_PINS["ffmpegbuild"]
        with mock.patch.dict(VERIFIER.PACKAGES_BY_REF,
                             {FIXTURE_REF: {**VERIFIER.AETHER_7_53, "ffmpegbuild": (name, location, None, None)}}):
            for pins in (list(GRAPH_PINS.values()), list(REVIEWED_PINS.values())):
                with self.subTest(pins=len(pins)), self.assertRaisesRegex(ValueError, "FFmpegBuild has no reviewed pin"):
                    self.resolve(FIXTURE_REF, pins)


class ShippingKitComponents(unittest.TestCase):
    @mock.patch.dict(VERIFIER.PACKAGES_BY_REF, {FIXTURE_REF: dict(VERIFIER.AETHER_7_85)})
    def test_image_and_live_symbols_are_required_for_each_implementation(self):
        required = (b"FelCurveLookahead", b"DolbyVisionStillConverter", b"DTSXObjectAudioDecoder",
                    b"DoviFelComposer", b"DualLayerVideoDecoder")
        forbidden = (b"TrueHDObjectAudioDecoder", b"_truehd_atmos_decoder_new")
        image = b"\0".join((*required, b"DualLayerDolbyVision", b"TrueHDObjectAudio"))
        def link(markers):
            live = "".join("0x1000 0x8 [  3] " + marker.decode() + "\n" for marker in markers)
            return ("# Object files:\n[  2] /obj/TrueHDObjectAudioDecoder.o\n# Symbols:\n" + live +
                    "# Dead Stripped Symbols:\n0x1000 0x8 [  2] TrueHDObjectAudioDecoder\n")
        with tempfile.TemporaryDirectory() as directory:
            kit = Path(directory) / "VortXAetherKit"
            kit.write_bytes(image)
            VERIFIER.verify_shipping_kit(FIXTURE_REF, kit, link(required))
            for marker in forbidden:
                with self.subTest(symbol=marker), self.assertRaisesRegex(ValueError, "unapproved TrueHD"):
                    VERIFIER.verify_shipping_kit(FIXTURE_REF, kit, link((*required, marker)))
            for marker in required:
                with self.subTest(symbol=marker), self.assertRaisesRegex(ValueError, "missing release Aether"):
                    VERIFIER.verify_shipping_kit(FIXTURE_REF, kit, link([m for m in required if m != marker]))
            for marker in forbidden:
                kit.write_bytes(image + b"\0" + marker)
                with self.subTest(binary=marker), self.assertRaisesRegex(ValueError, "unapproved TrueHD"):
                    VERIFIER.verify_shipping_kit(FIXTURE_REF, kit)
            for marker in required:
                kit.write_bytes(image.replace(marker, b""))
                with self.subTest(missing=marker), self.assertRaisesRegex(ValueError, "missing release Aether"):
                    VERIFIER.verify_shipping_kit(FIXTURE_REF, kit)
            VERIFIER.verify_shipping_kit(BETA4, kit)
            VERIFIER.verify_shipping_kit(BETA3, kit)
            for ref, graph in VERIFIER.PACKAGES_BY_REF.items():
                if ref != BETA4 and graph == VERIFIER.AETHER_7_85:
                    with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "missing release Aether"):
                        VERIFIER.verify_shipping_kit(ref, kit)


class TraitGatedTrueHDNeverLinks(unittest.TestCase):
    """Whatever the lock says, the LibTrueHD decoder must never reach the Aether kit's link."""

    def inspect(self, objects):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        derived = Path(temporary.name).resolve()
        build = derived / "Build/Intermediates.noindex/VortXAetherKit.build/Release-appletvos/VortXAetherKit.build"
        build.mkdir(parents=True)
        lines = ["# Path: /d/Build/Products/Release-appletvos/VortXAetherKit.framework/VortXAetherKit",
                 "# Arch: arm64", "# Object files:", "[  0] linker synthesized"]
        lines += [f"[{index:3d}] {path}" for index, path in enumerate(objects, 1)]
        lines += ["# Sections:", "# Symbols:", "# Dead Stripped Symbols:"]
        (build / "VortXAetherKit-LinkMap-normal-arm64.txt").write_text("\n".join(lines) + "\n")
        return VERIFIER.inspect_link_map(mock.Mock(derived=derived))

    def test_engine_sources_named_for_truehd_are_not_the_decoder(self):
        # AetherEngine 7.53.0 compiles TrueHDObjectAudioDecoder.swift (empty without the trait) and
        # TrueHDMajorSync.swift whatever the trait; only the package's archive is the decoder.
        _, _, text = self.inspect([
            "/d/Build/Intermediates.noindex/AetherEngine.build/Release-appletvos/AetherEngine.build/Objects-normal/"
            + "arm64/TrueHDObjectAudioDecoder.o",
            "/d/Build/Products/Release-appletvos/libdovi.a(dovi-1.o)"])
        self.assertIn("TrueHDObjectAudioDecoder.o", text)

    def test_a_linked_libtruehd_archive_is_rejected(self):
        for path in ("/d/Build/Products/Release-appletvos/libtruehd_atmos.a(truehd_atmos-0.o)",
                     "/p/checkouts/LibTrueHD/TrueHD.xcframework/tvos-arm64/libtruehd_atmos.a(capi.o)"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "LibTrueHD"):
                self.inspect(["/d/Build/Products/Release-appletvos/libdovi.a(dovi-1.o)", path])


class FailClosedReleaseRefs(unittest.TestCase):
    def mode(self, ref, release_tag=""):
        with mock.patch.dict(os.environ, environment(ref, release_tag), clear=True):
            return VERIFIER.release_build_mode()

    def test_every_listed_ref_is_protected(self):
        for ref in PROTECTED_REFS:
            with self.subTest(ref=ref):
                self.assertEqual(self.mode(ref, "v0.5.7" if ref == "refs/tags/v0.5.7" else ""), "protected")

    def test_beta_3_input_must_match_the_dispatch_ref_when_supplied(self):
        tag = "v0.5.8-beta.3"
        self.assertEqual(self.mode(BETA3, tag), "protected")
        for ref, supplied in ((BETA3_RECOVERY, tag), (BETA3_RECOVERY, tag + "-candidate.1"),
                              (BETA2, tag + "-candidate.1"), (BETA3_RECOVERY, "v0.5.8-beta.2"),
                              (BETA3, tag + "-candidate.1"), (BETA3, "v0.5.8-beta.2"),
                              (BETA2, tag), ("refs/heads/" + tag, tag), (BETA3 + "-rc", tag)):
            with self.subTest(ref=ref, supplied=supplied), \
                    mock.patch.dict(os.environ, environment(ref, supplied), clear=True), \
                    mock.patch.object(VERIFIER, "run", return_value=SOURCE):
                with self.assertRaises(ValueError):
                    VERIFIER.release_build_mode()
                with self.assertRaises(ValueError):
                    VERIFIER.identity()

    def test_beta_3_evidence_still_requires_exact_workflow_and_checkout(self):
        env = environment(BETA3, "v0.5.8-beta.3")
        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(VERIFIER, "run", return_value=SOURCE):
            self.assertEqual(VERIFIER.identity()["ref"], BETA3)
        for key, value in (("GITHUB_EVENT_NAME", "push"), ("GITHUB_REPOSITORY", "other/VortX"),
                           ("GITHUB_SHA", "b" * 40), ("BUILD_SOURCE_SHA", "b" * 40),
                           ("GITHUB_RUN_ID", "0"), ("GITHUB_RUN_ATTEMPT", "1.0")):
            with self.subTest(key=key), mock.patch.dict(os.environ, {**env, key: value}, clear=True), \
                    mock.patch.object(VERIFIER, "run", return_value=SOURCE), \
                    self.assertRaisesRegex(ValueError, "exact candidate"):
                VERIFIER.identity()
        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(VERIFIER, "run", return_value="b" * 40), \
                self.assertRaisesRegex(ValueError, "exact candidate"):
            VERIFIER.identity()

    def test_unlisted_release_or_beta_tag_fails_closed(self):
        for ref, release_tag in (*((ref, "") for ref in UNREVIEWED), ("refs/tags/v0.5.8-beta.1-candidate.20", ""),
                                 (NEXT_FIXTURE_REF, ""),
                                 ("refs/tags/v0.5.8-beta.1", ""), ("refs/tags/v0.5.8", "v0.5.8"),
                                 ("refs/tags/v0.5.6-beta.16-candidate.1", ""), ("refs/tags/v1.0.0", ""),
                                 ("refs/heads/main", "v0.5.8"), ("refs/heads/release/0.5.8", "v0.5.8-beta.1")):
            with self.subTest(ref=ref, release_tag=release_tag):
                with self.assertRaisesRegex(ValueError, "no reviewed Aether package map"):
                    self.mode(ref, release_tag)

    def test_branch_test_builds_and_operational_tags_stay_unprotected(self):
        for ref in ("refs/heads/main", "refs/heads/some-branch",
                    "refs/tags/v0.5.7-ops-attach-20261117", "refs/tags/v0.5.5-publication.1"):
            with self.subTest(ref=ref):
                self.assertEqual(self.mode(ref), "unprotected")


class MetalFXBundleTests(unittest.TestCase):
    """Run the real release scan on synthetic files, including failures after one valid binary."""

    @classmethod
    def setUpClass(cls):
        workflow = (ROOT / ".github/workflows/release-tvos.yml").read_text()
        step = step_block(workflow, "Verify tvOS device artifact metadata (fail closed)")
        shell = textwrap.dedent(step.split("        run: |\n", 1)[1].split("\n      #", 1)[0])
        start = shell.index("assert_metalfx_weak_only()")
        end = shell.index("\nassert_tvos_build_version ", start)
        cls.scan = shell[start:end].replace("/usr/bin/file", "classify").replace("/usr/bin/awk", "parse")
        if not shell.startswith("set -euo pipefail\n"):
            raise AssertionError("the bundle scan requires strict shell errors")

    def scan_bundle(self, scenario):
        fixtures = r"""
        find() {
            [ "$2 $3" = "-type f" ] && [ "$4" = -print0 ] || return 3
            printf 'first\0'
            if [ "$scenario" = find ]; then return 2; fi
            if [ "$scenario" = truncated ]; then printf 'second'; return; fi
            printf 'second file\nwith spaces\0'
        }
        classify() {
            [ "$1" = -bE ] || return 3
            if [ "$scenario" = zero ]; then echo "ASCII text"; return; fi
            if [ "$2" != first ]; then
                case "$scenario" in
                    file) echo "cannot read"; return 2 ;;
                    empty-file) return 0 ;;
                    resource) echo "ASCII text"; return ;;
                esac
            fi
            echo "Mach-O 64-bit executable arm64"
        }
        otool() {
            [ "$1" = -l ] || return 3
            if [ "$2" != first ] && [ "$scenario" = empty-otool ]; then return 0; fi
            echo 'Load command 0'
            echo '      cmd LC_LOAD_WEAK_DYLIB'
            if [ "$scenario" = unrelated ]; then echo '     name /usr/lib/libSystem.B.dylib (offset 24)'; return; fi
            echo '     name /System/Library/Frameworks/MetalFX.framework/MetalFX (offset 24)'
            [ "$2" != first ] || return 0
            case "$scenario" in
                otool) return 2 ;;
                mixed|unknown|missing)
                    echo 'Load command 1'
                    [ "$scenario" != mixed ] || echo '      cmd LC_LOAD_DYLIB'
                    [ "$scenario" != unknown ] || echo '      cmd LC_REEXPORT_DYLIB'
                    echo '     name @rpath/MetalFX.framework/MetalFX (offset 24)' ;;
            esac
        }
        parse() {
            if [ "$scenario" = awk ] && [ "$file" != first ]; then echo LC_LOAD_WEAK_DYLIB; return 2; fi
            /usr/bin/awk "$@"
        }
        grep() {
            if [ "$scenario" = grep ] && [ "$file" != first ]; then return 2; fi
            command grep "$@"
        }
        """
        script = "set -euo pipefail\n" + fixtures + self.scan + '\nassert_metalfx_weak_only "fixture" .'
        with tempfile.TemporaryDirectory() as folder:
            return subprocess.run(["bash", "-c", script], cwd=folder, capture_output=True, text=True,
                                  env={"PATH": "/usr/bin:/bin", "scenario": scenario}, timeout=10)

    def test_weak_and_absent_loads_pass(self):
        for case, counts in (("weak", "2 of 2"), ("unrelated", "0 of 2"), ("resource", "1 of 1")):
            with self.subTest(case=case):
                result = self.scan_bundle(case)
                self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
                self.assertIn(counts + " Mach-O files", result.stdout)

    def test_strong_unknown_malformed_and_incomplete_scans_fail(self):
        for case in ("mixed", "unknown", "missing", "zero", "find", "truncated", "file", "empty-file", "otool",
                     "empty-otool", "awk", "grep"):
            with self.subTest(case=case):
                result = self.scan_bundle(case)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("::error::", result.stdout + result.stderr)


class MacSigningFailsClosed(unittest.TestCase):
    """Runs the macOS signing step's own shell with codesign replaced by a recorder.

    The step trusts the resolve step's mode. If that step were ever skipped or reported unprotected for a ref
    the verifier protects, the step asks release_build_mode itself and stops instead of signing ad hoc.
    """

    STEP = "Final-sign macOS before native app acceptance"
    RECOVERY_SOURCE = "844782d29a93ae51991bfadc639d50bc3619d40b"
    MAC_APP = "app/build/ci-mac/Build/Products/Release/VortX.app"
    AD_HOC = [f"--force --deep --sign - {MAC_APP}", f"--verify --deep --strict {MAC_APP}"]

    @classmethod
    def setUpClass(cls):
        workflow = (ROOT / ".github/workflows/release-tvos.yml").read_text()
        cls.environment_block, body = step_block(workflow, cls.STEP).split("        run: |\n", 1)
        cls.script = textwrap.dedent(body)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.tools = self.root / "tools"
        self.tools.mkdir()
        self.calls = self.root / "codesign-calls"
        for name, text in (("codesign", f'printf "%s\\n" "$*" >> "{self.calls}"\n'),
                           ("python3", f'exec "{sys.executable}" "$@"\n')):
            tool = self.tools / name
            tool.write_text("#!/bin/bash\n" + text)
            tool.chmod(tool.stat().st_mode | stat.S_IXUSR)

    def sign(self, ref, mode, release_tag="", recovery_source="", verifier=True):
        """`verifier=False` stands in for a recovered historical checkout, which has no Aether verifier."""
        workspace = Path(tempfile.mkdtemp(dir=self.root))
        if verifier:
            (workspace / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/verify-protected-apple-aether.py", workspace / "scripts")
        environment = {"PATH": f"{self.tools}:/usr/bin:/bin", "HOME": str(self.root),
                       "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": ref, "AETHER_RELEASE_MODE": mode,
                       "RELEASE_TAG": release_tag, "RECOVERY_SOURCE": recovery_source}
        result = subprocess.run(["bash", "-c", self.script], cwd=workspace, env=environment,
                                capture_output=True, text=True, timeout=60)
        signed = self.calls.read_text().splitlines() if self.calls.exists() else []
        self.calls.unlink(missing_ok=True)
        return result, signed

    def test_the_step_receives_what_its_recheck_needs(self):
        for line in ("AETHER_RELEASE_MODE: ${{ steps.aether_release.outputs.mode }}",
                     "RELEASE_TAG: ${{ inputs.release_tag }}",
                     "RECOVERY_SOURCE: ${{ inputs.recovery_source_commit }}"):
            with self.subTest(line=line):
                self.assertIn(f"\n          {line}\n", self.environment_block)

    def test_a_protected_ref_without_the_protected_resolve_mode_never_signs(self):
        for ref in PROTECTED_REFS:
            for mode in ("", "unprotected"):
                with self.subTest(ref=ref, mode=mode):
                    result, signed = self.sign(ref, mode)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn(f"::error::protected Apple Aether release {ref} reached macOS signing without "
                                  "the resolve step's protected mode", result.stdout)
                    self.assertEqual(signed, [])

    def test_an_unlisted_release_ref_stops_before_signing(self):
        for ref, release_tag in (*((ref, "") for ref in UNREVIEWED), (NEXT_FIXTURE_REF, ""),
                                 ("refs/heads/main", "v0.5.8")):
            with self.subTest(ref=ref, release_tag=release_tag):
                result, signed = self.sign(ref, "", release_tag)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("no reviewed Aether package map", result.stderr)
                self.assertEqual(signed, [])

    def test_branch_builds_and_recovery_cuts_still_sign_ad_hoc(self):
        for ref, mode in (("refs/heads/main", "unprotected"), ("refs/heads/main", ""),
                          ("refs/tags/v0.5.7-ops-attach-20261117", "unprotected")):
            with self.subTest(ref=ref, mode=mode):
                result, signed = self.sign(ref, mode)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(signed, self.AD_HOC)
        # A recovery cut skips the resolve step by design and its checkout predates the verifier.
        result, signed = self.sign("refs/heads/main", "", "v0.5.0-beta.1", self.RECOVERY_SOURCE, verifier=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(signed, self.AD_HOC)


class PackagingLaneResolve(unittest.TestCase):
    """Runs the packaging lane's own resolve step with xcodebuild and git replaced by local stand-ins."""

    STEP = "Resolve Aether packages into this job's owned directory"
    LOCK = "app/VortX.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

    @classmethod
    def setUpClass(cls):
        workflow = (ROOT / ".github/workflows/release-packaging-validation.yml").read_text()
        body = step_block(workflow, cls.STEP).split("        run: |\n", 1)[1]
        cls.script = textwrap.dedent(body)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.tools = self.root / "tools"
        self.tools.mkdir()
        # The stand-ins live apart from the synthetic data they read.
        for name, text in (("xcodebuild", "exit 0\n"),
                           ("git", '[ "$1" = -C ] && [ "$3 $4" = "rev-parse HEAD" ] || exit 97\n'
                                   + 'cat "$2/test-head"\n')):
            tool = self.tools / name
            tool.write_text("#!/bin/bash\n" + text)
            tool.chmod(tool.stat().st_mode | stat.S_IXUSR)

    def run_step(self, pins, heads=None, checkouts=None):
        case = Path(tempfile.mkdtemp(dir=self.root))
        workspace = case / "workspace"
        runner = case / "runner"
        (workspace / self.LOCK).parent.mkdir(parents=True)
        (workspace / self.LOCK).write_text(json.dumps({"version": 3, "pins": [pin(*row) for row in pins] + [UNRELATED_PIN]}))
        heads = {**{row[0]: row[3] for row in pins}, **(heads or {})}
        for name in (checkouts if checkouts is not None else [row[0] for row in pins]):
            checkout = runner / "aether-packages/checkouts" / name
            checkout.mkdir(parents=True, exist_ok=True)
            (checkout / "test-head").write_text(heads.get(name, "0" * 40) + "\n")
        environment = {"PATH": f"{self.tools}:/usr/bin:/bin", "RUNNER_TEMP": str(runner), "HOME": str(self.root)}
        return subprocess.run(["bash", "-c", self.script], cwd=workspace, env=environment,
                              capture_output=True, text=True, timeout=60)

    def test_resolve_without_libtruehd_passes_and_says_so(self):
        result = self.run_step(list(SELECTED_LINKED.values()))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("LibTrueHD: not resolved", result.stdout)

    def test_resolve_with_the_exact_libtruehd_pin_passes_and_says_so(self):
        result = self.run_step(list(SELECTED_PINS.values()))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("LibTrueHD: resolved at the reviewed 3.2.1 commit", result.stdout)

    def test_wrong_or_stray_libtruehd_fails(self):
        name, location, version, revision = SELECTED_PINS["libtruehd"]
        mandatory = list(SELECTED_LINKED.values())
        cases = {
            "another revision": dict(pins=mandatory + [(name, location, version, "e" * 40)]),
            "another owner": dict(pins=mandatory + [(name, "https://github.com/someone-else/LibTrueHD", version, revision)]),
            "the 3.1.0 commit 7.53.0 would resolve": dict(pins=mandatory + [LIBTRUEHD_3_1_0]),
            "checkout off its pin": dict(pins=list(SELECTED_PINS.values()), heads={name: "f" * 40}),
            "checkout without a pin": dict(pins=mandatory, checkouts=[row[0] for row in mandatory] + [name]),
            "two pins": dict(pins=list(SELECTED_PINS.values()) + [SELECTED_PINS["libtruehd"]]),
        }
        for label, case in cases.items():
            with self.subTest(case=label):
                result = self.run_step(**case)
                self.assertNotEqual(result.returncode, 0, label)
                self.assertIn("LibTrueHD", result.stdout + result.stderr)
                # A named annotation, not just a failed test command.
                self.assertRegex(result.stdout, r"(?m)^::error::[^\n]*LibTrueHD")

    def test_a_linked_package_off_its_reviewed_commit_is_named(self):
        # A newer patch tag upstream moves the free resolve's pin and checkout together. The step must say which
        # package left which reviewed commit, as it does for LibTrueHD, not stop on a bare test command.
        for key, (name, location, version, revision) in SELECTED_LINKED.items():
            others = [row for other, row in SELECTED_PINS.items() if other != key]
            for label, case in (("a newer commit", dict(pins=others + [(name, location, version, "d" * 40)])),
                                ("checkout off its pin", dict(pins=list(SELECTED_PINS.values()), heads={name: "e" * 40})),
                                ("no checkout", dict(pins=list(SELECTED_PINS.values()),
                                                     checkouts=[row[0] for row in others]))):
                with self.subTest(package=name, case=label):
                    result = self.run_step(**case)
                    self.assertNotEqual(result.returncode, 0, label)
                    self.assertRegex(result.stdout,
                                     rf"(?m)^::error::{name} [^\n]*{re.escape(version)} commit {revision}$")

    def test_every_linked_package_stays_mandatory_and_exact(self):
        for key, (name, location, version, revision) in SELECTED_LINKED.items():
            others = [row for other, row in SELECTED_PINS.items() if other != key]
            for label, case in (("missing pin", dict(pins=others, checkouts=[row[0] for row in SELECTED_PINS.values()])),
                                ("another revision", dict(pins=others + [(name, location, version, "e" * 40)],
                                                          heads={name: "e" * 40})),
                                ("checkout off its pin", dict(pins=list(SELECTED_PINS.values()), heads={name: "e" * 40})),
                                ("another owner", dict(pins=others + [(name, "https://github.com/x/" + name, version,
                                                                       revision)])),
                                ("an extra pin", dict(pins=list(SELECTED_PINS.values()) + [SELECTED_PINS[key]]))):
                with self.subTest(package=name, case=label):
                    self.assertNotEqual(self.run_step(**case).returncode, 0)

    def test_a_resolve_that_floats_or_falls_back_to_an_older_graph_fails(self):
        for key, changed in (("aetherengine", UNRELEASED_ENGINE), ("ffmpegbuild", UNRELEASED_FFMPEGBUILD),
                             ("smbclient", PATCH_SMBCLIENT), ("aetherengine", STALE_ENGINE),
                             ("ffmpegbuild", STALE_FFMPEGBUILD),
                             *((key, row) for key, row in GRAPH_PINS.items() if row != SELECTED_PINS[key])):
            pins = [row for other, row in SELECTED_PINS.items() if other != key] + [changed]
            with self.subTest(changed=changed):
                # The checkout follows its pin, so only the reviewed commits in the step can stop it.
                self.assertNotEqual(self.run_step(pins).returncode, 0)
        for label, pins in (("7.53.0 graph", list(GRAPH_PINS.values())), ("7.81.0 graph", STALE_GRAPH)):
            with self.subTest(lock=label):
                self.assertNotEqual(self.run_step(pins).returncode, 0)

    def test_selected_checkout_rejects_previous_and_mixed_graphs_and_wrong_versions(self):
        for key, (name, location, version, revision) in SELECTED_PINS.items():
            with self.subTest(key=key, wrong_version=True):
                changed = (name, location, "9.9.9", revision)
                self.assertNotEqual(self.run_step(list({**SELECTED_PINS, key: changed}.values())).returncode, 0)
        for keys in (("aetherengine",), ("ffmpegbuild",), ("aetherengine", "ffmpegbuild")):
            rows = {**SELECTED_LINKED, **{key: PINS_782[key] for key in keys}}
            with self.subTest(previous=keys):
                result = self.run_step(list(rows.values()))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(PINS_782[keys[0]][0], result.stdout)

    def test_build_step_rejects_a_linked_libtruehd(self):
        workflow = (ROOT / ".github/workflows/release-packaging-validation.yml").read_text()
        block = step_block(workflow, "Build and verify tvOS, iOS, and macOS shells")
        self.assertRegex(block, r"grep -Eq '[^']*libtruehd_atmos\\\.a[^']*' \"\$link_map\"")
        self.assertRegex(block, r"grep -Eq '[^']*_truehd_atmos_[^']*' <<< \"\$aether_undefined\"")


class SourceTreeContracts(unittest.TestCase):
    def test_project_pin_matches_the_current_reviewed_map(self):
        project = (ROOT / "app/project.yml").read_text()
        match = re.search(r"^  AetherEngine:\n    url: (\S+)\n    exactVersion: \"([^\"]+)\"$", project, re.M)
        self.assertIsNotNone(match)
        _, location, version, _ = VERIFIER.CURRENT_PACKAGES["aetherengine"]
        self.assertEqual((match.group(1), match.group(2)), (location, version))
        self.assertEqual(VERIFIER.CURRENT_PACKAGES, SELECTED_PINS)
        self.assertIs(VERIFIER.CURRENT_PACKAGES, VERIFIER.AETHER_7_85)
        self.assertEqual(VERIFIER.AETHER_7_82, PINS_782)
        self.assertEqual([ref for ref, pins in VERIFIER.PACKAGES_BY_REF.items() if pins == SELECTED_PINS], [BETA4, BETA5, VERIFIER.TRIAL_REF])
        for ref, packages in VERIFIER.PACKAGES_BY_REF.items():
            with self.subTest(ref=ref):
                self.assertEqual(packages is VERIFIER.AETHER_7_82, ref in REFS_782)
                self.assertEqual(packages == VERIFIER.AETHER_7_82, ref in REFS_782)

    def test_clean_resolution_constrains_required_packages_without_linking_them(self):
        project = (ROOT / "app/project.yml").read_text()
        for key in ("ffmpegbuild", "libdovi", "smbclient"):
            name, location, version, _ = VERIFIER.CURRENT_PACKAGES[key]
            with self.subTest(package=name):
                requirements = re.findall(
                    rf'^  {name}:\n    url: (\S+)\n    exactVersion: "([^"]+)"$', project, re.M
                )
                self.assertEqual(requirements, [(location, version)])
                self.assertNotRegex(project, rf"(?m)^\s*(?:- )?package:\s*{name}\b")
        self.assertNotRegex(project, r"(?m)^  LibTrueHD:")

    def test_bundled_licence_notes_follow_the_current_map(self):
        notes = (ROOT / "app/Resources/licenses/aether-engine/README.txt").read_text()
        for key in ("aetherengine", "ffmpegbuild", "libdovi", "smbclient"):
            name, location, version, _ = SELECTED_PINS[key]
            with self.subTest(package=name):
                self.assertRegex(notes, rf"(?m)^{name} {re.escape(version)}[ ,]")
                if key != "smbclient":
                    self.assertIn(f"{location} (tag {version})", notes)
        notices = (ROOT / "THIRD-PARTY-NOTICES.md").read_text()
        self.assertIn(f"It is pinned to {SELECTED_PINS['aetherengine'][2]} and linked only into its own framework", notices)
        copy = (ROOT / "app/Resources/licenses/aether-engine/FFmpegBuild-README.md").read_bytes()
        self.assertEqual(hashlib.sha1(b"blob %d\0" % len(copy) + copy).hexdigest(),
                         FFMPEGBUILD_LICENCE_README[SELECTED_PINS["ffmpegbuild"][2]])

    def test_packaging_checks_both_ffmpegbuild_readmes_and_bundles_only_the_licence_notice(self):
        workflow = (ROOT / ".github/workflows/release-packaging-validation.yml").read_text()
        block = step_block(workflow, "Verify FFmpegBuild release and licence notes")
        version = SELECTED_PINS["ffmpegbuild"][2]
        previous = PINS_782["ffmpegbuild"][2]
        self.assertNotEqual(FFMPEGBUILD_ROOT_README[version], FFMPEGBUILD_ROOT_README[previous])
        self.assertEqual(FFMPEGBUILD_LICENCE_README[version], FFMPEGBUILD_LICENCE_README[previous])
        self.assertIn('package="$RUNNER_TEMP/aether-packages/checkouts/FFmpegBuild"', block)
        self.assertIn(f'git -C "$package" hash-object --no-filters -- README.md)" = {FFMPEGBUILD_ROOT_README[version]}', block)
        self.assertIn(f'git -C "$package" hash-object --no-filters -- LICENSES/README.md)" = {FFMPEGBUILD_LICENCE_README[version]}', block)
        self.assertIn('cmp "$package/LICENSES/README.md" app/Resources/licenses/aether-engine/FFmpegBuild-README.md', block)

    def test_every_protected_ref_keeps_its_reviewed_map(self):
        self.assertEqual(set(VERIFIER.PACKAGES_BY_REF), set(PROTECTED_REFS) | {VERIFIER.TRIAL_REF})
        for ref in HISTORICAL:
            with self.subTest(ref=ref):
                self.assertIs(VERIFIER.PACKAGES_BY_REF[ref], VERIFIER.AETHER_7_53)
        for ref in (*PRIOR, CANDIDATE):
            with self.subTest(ref=ref):
                self.assertIs(VERIFIER.PACKAGES_BY_REF[ref], VERIFIER.AETHER_7_53_GRAPH)
        # 0.5.8 Beta 1 keeps its frozen graph byte for byte: four exact pins and LibTrueHD reviewed absent only.
        self.assertEqual(VERIFIER.AETHER_7_53_GRAPH, {**GRAPH_PINS, "libtruehd": ("LibTrueHD", UPSTREAM + "LibTrueHD", None, None)})
        # The graph map keeps the published refs' two pins byte for byte.
        self.assertEqual({key: VERIFIER.AETHER_7_53_GRAPH[key] for key in VERIFIER.AETHER_7_53}, VERIFIER.AETHER_7_53)
        self.assertEqual(VERIFIER.AETHER_7_53, REVIEWED_PINS)
        # No other engine map is defined anywhere in the verifier, so none can be wired to a ref later by accident.
        maps = [name for name, value in vars(VERIFIER).items()
                if isinstance(value, dict) and "aetherengine" in value]
        self.assertEqual(maps, ["AETHER_7_53", "AETHER_7_53_GRAPH", "AETHER_7_82", "AETHER_7_85", "CURRENT_PACKAGES"])

    def test_packaging_lane_binds_the_current_graph(self):
        workflow = (ROOT / ".github/workflows/release-packaging-validation.yml").read_text()
        block = step_block(workflow, "Resolve Aether packages into this job's owned directory")
        self.assertEqual({key for key in VERIFIER.CURRENT_PACKAGES if key in VERIFIER.TRAIT_GATED}, {"libtruehd"})
        asserted = dict(re.findall(r'checkouts/(\w+)" rev-parse HEAD\)" = ([0-9a-f]{40})', block))
        self.assertEqual(asserted, {name: revision for name, _, _, revision in VERIFIER.CURRENT_PACKAGES.values()})
        linked = {key: row for key, row in VERIFIER.CURRENT_PACKAGES.items() if key not in VERIFIER.TRAIT_GATED}
        bound = re.findall(r'\["(\w+)", "(https://[^"]+)", "([^"]+)", "([0-9a-f]{40})"\]', block)
        self.assertEqual(sorted(bound), sorted((key, location, version, revision)
                                               for key, (_, location, version, revision) in linked.items()))
        # The trait-gated LibTrueHD is "absent or exact" there too.
        _, location, _, revision = VERIFIER.CURRENT_PACKAGES["libtruehd"]
        self.assertIn(f'. == [] or . == [["{location}", "{revision}"]]', block)

    def test_release_workflow_resolves_protected_packages_for_every_release_ref(self):
        workflow = (ROOT / ".github/workflows/release-tvos.yml").read_text()
        block = step_block(workflow, "Resolve pinned Apple Aether release packages")
        condition = block.split("\n        run:", 1)[0]
        # No ref list in the condition: a tag missing from the verifier map must stop the build, not skip it.
        self.assertNotIn("refs/tags/", condition)
        self.assertIn("release_build_mode", block)
        self.assertIn("RELEASE_TAG: ${{ inputs.release_tag }}", block)
        self.assertLess(block.index("release_build_mode"), block.index("xcodebuild -resolvePackageDependencies"))

    def test_protected_aether_steps_follow_the_resolve_mode_not_a_ref_list(self):
        workflow = (ROOT / ".github/workflows/release-tvos.yml").read_text()
        resolve = step_block(workflow, "Resolve pinned Apple Aether release packages")
        # Exactly this condition: any narrower one would skip the resolve for a protected ref.
        self.assertTrue(resolve.startswith(f"        id: aether_release\n        if: {RESOLVE_CONDITION}\n"),
                        resolve[:200])
        self.assertEqual(resolve.count('echo "mode=unprotected" >> "$GITHUB_OUTPUT"'), 1)
        self.assertEqual(resolve.count('echo "mode=protected" >> "$GITHUB_OUTPUT"'), 1)
        # Protected is reported only after the exact pins resolved and verified.
        self.assertLess(resolve.index('--output "$EVIDENCE/aether-resolved.json"'), resolve.index("mode=protected"))
        for name, roles in (
            ("Verify packaged Apple Aether linkage",
             "(matrix.apple_job == 'build-tvos' || matrix.apple_job == 'ios-device' || matrix.apple_job == 'macos-device')"),
            ("Upload protected Apple Aether release evidence", "matrix.apple_job == 'build-tvos'"),
        ):
            with self.subTest(step=name):
                block = step_block(workflow, name)
                condition = ("\n        if: github.event_name == 'workflow_dispatch' && "
                             f"steps.aether_release.outputs.mode == 'protected' && {roles}\n")
                self.assertTrue(("\n" + block).startswith(condition), block[:200])
                self.assertNotIn("refs/tags/", block)
        signing = step_block(workflow, "Final-sign macOS before native app acceptance")
        self.assertIn("\n          AETHER_RELEASE_MODE: ${{ steps.aether_release.outputs.mode }}\n", signing)
        self.assertIn('if [ "${GITHUB_EVENT_NAME:-}" = workflow_dispatch ] && [ "${AETHER_RELEASE_MODE:-}" = protected ]; then',
                      signing)
        self.assertNotIn("refs/tags/", signing)
        # Same refs as the lists these steps used to carry: recovery dispatches run only from main, so every
        # PACKAGES_BY_REF tag reaches the resolve step, and the map holds exactly the reviewed refs.
        self.assertIn('[ "$GITHUB_REF" = refs/heads/main ]', step_block(workflow, "Validate immutable Beta 1 source recovery"))
        self.assertEqual(set(VERIFIER.PACKAGES_BY_REF), set(PROTECTED_REFS) | {VERIFIER.TRIAL_REF})

    def test_only_the_full_rehearsal_protects_the_integration_branch(self):
        self.assertEqual(VERIFIER.TRIAL_REF, "refs/heads/beta-native-engine-integration-20261008")
        with mock.patch.dict(os.environ, {"GITHUB_REF": VERIFIER.TRIAL_REF, "RELEASE_TAG": "",
                                         "VORTX_APPLE_SPLIT": "false"}):
            self.assertEqual(VERIFIER.release_build_mode(), "unprotected")
            os.environ["VORTX_APPLE_SPLIT"] = "true"
            self.assertEqual(VERIFIER.release_build_mode(), "protected")
            os.environ["RELEASE_TAG"] = "v0.5.7"
            with self.assertRaises(ValueError):
                VERIFIER.release_build_mode()

    def test_every_ref_a_protected_step_lists_is_a_reviewed_package_map_ref(self):
        # The non-Aether protected steps keep their own ref lists. A ref added to one of them and forgotten in
        # PACKAGES_BY_REF would only surface when that release build fails closed at the resolve step.
        workflow = (ROOT / ".github/workflows/release-tvos.yml").read_text()
        build = re.search(r"^  build-tvos:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", workflow, re.M | re.S).group(1)
        reviewed = set(VERIFIER.PACKAGES_BY_REF)
        literal = re.compile(r"github\.ref == '(refs/[^']+)'")
        steps = {match.group(1): match.group(2) for match in
                 re.finditer(r"^      - name: ([^\n]+)\n(.*?)(?=^      - |\Z)", build, re.M | re.S)}
        listed = {}
        for name, block in steps.items():
            condition = re.search(r"^        if: (.+)$", block, re.M)
            refs = literal.findall(condition.group(1)) if condition else []
            if refs:
                listed[name] = refs
        for name in ("Verify protected stable 0.5.7 dispatch", "Verify protected Apple legacy archive recovery",
                     "Verify protected Apple update checking and presentation",
                     "Verify protected Apple trailer seek containment", "Verify protected Apple short playback history"):
            with self.subTest(step=name):
                self.assertIn(name, listed, "expected an if: list of protected refs")
        # Every literal ref in any build step condition, not only the steps named above.
        for name, refs in listed.items():
            for ref in refs:
                with self.subTest(step=name, ref=ref):
                    self.assertIn(ref, reviewed, f"{name} lists {ref}, which has no PACKAGES_BY_REF entry")
        # Each per-beta identity step pins one or more exact candidate refs (0.5.8 Beta 1 admits its three
        # candidates), and every one of them is also a map key.
        identities = {name: block for name, block in steps.items()
                      if re.fullmatch(r"Verify protected .+ dispatch", name)}
        self.assertEqual(len(identities), 6, sorted(identities))
        for name, block in identities.items():
            exact = re.findall(r'test "\$GITHUB_REF" = (refs/[^\s&|;}]+)', block)
            with self.subTest(step=name):
                self.assertGreaterEqual(len(exact), 1, exact)
                self.assertEqual(len(exact), len(set(exact)), exact)
                for ref in exact:
                    self.assertIn(ref, reviewed, f"{name} pins {ref}, which has no PACKAGES_BY_REF entry")
        self.assertEqual(re.findall(r'test "\$GITHUB_REF" = (refs/[^\s&|;}]+)',
                                    identities["Verify protected Beta 1 artifact-only dispatch"]), [*BETA1_PRIOR, CANDIDATE])
        self.assertEqual(re.findall(r'test "\$GITHUB_REF" = (refs/[^\s&|;}]+)',
                                    identities["Verify protected Beta 2 artifact-only dispatch"]), [BETA2_PRIOR, *BETA2_782])

    def test_checker_receipts_match_the_verifier_maps(self):
        self.assertEqual(CHECKER.BETA12_AETHER_PACKAGES, {
            "aetherengine": {"version": "7.53.0", "revision": "4a82484b256deb70a2ae80d6923707d1fe54c6e7",
                             "location": "https://github.com/superuser404notfound/AetherEngine"},
            "libdovi": {"version": "2.1.0", "revision": "0d7cce1d6836a30d13a3a2326e50a153af53f014",
                        "location": "https://github.com/superuser404notfound/LibDovi"}})

        def digest(value):
            return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()

        for ref in HISTORICAL:
            with self.subTest(ref=ref):
                self.assertEqual(digest(CHECKER.BETA12_AETHER_PACKAGES),
                                 digest(receipt_packages(VERIFIER.PACKAGES_BY_REF[ref])))
        for ref in BETA2_782:
            with self.subTest(ref=ref):
                self.assertEqual(digest(CHECKER.BETA058_2_AETHER_PACKAGES),
                                 digest(receipt_packages(LINKED_782)))
                self.assertIs(VERIFIER.PACKAGES_BY_REF[ref], VERIFIER.AETHER_7_82)
        self.assertEqual(CHECKER.BETA12_AETHER_BINARIES, {"VortXAetherKit", *VERIFIER.FRAMEWORKS})
        for ref in (*PRIOR, CANDIDATE):
            with self.subTest(ref=ref):
                self.assertEqual(digest(CHECKER.BETA058_AETHER_PACKAGES), digest(receipt_packages(VERIFIER.PACKAGES_BY_REF[ref])))
                self.assertEqual(CHECKER.BETA058_AETHER_TRAIT_GATED,
                                 {key: "absent" for key, row in VERIFIER.PACKAGES_BY_REF[ref].items() if row[3] is None})


if __name__ == "__main__":
    unittest.main()
