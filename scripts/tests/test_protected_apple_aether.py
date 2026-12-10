"""Protected Apple Aether pins: per-ref package maps, exact transitive pins, fail-closed release refs.

Synthetic SwiftPM locks and checkouts only; no xcodebuild, network or GitHub context.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import tempfile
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
CANDIDATE = "refs/tags/v0.5.8-beta.1-candidate.1"
HISTORICAL = ("refs/tags/v0.5.6-beta.12-candidate.3", "refs/tags/v0.5.6-beta.13-candidate.1",
              "refs/tags/v0.5.6-beta.14-candidate.2", "refs/tags/v0.5.6-beta.15-candidate.6",
              "refs/tags/v0.5.7")
CURRENT_PINS = {
    "aetherengine": ("AetherEngine", "https://github.com/superuser404notfound/AetherEngine", "7.81.0",
                     "f41a67614f567acdbed0516e3b4c3023bb4488e8"),
    "ffmpegbuild": ("FFmpegBuild", "https://github.com/superuser404notfound/FFmpegBuild", "4.1.0",
                    "bcb6972b3182b550b1880e37e4c89e75b807a5e0"),
    "libdovi": ("LibDovi", "https://github.com/superuser404notfound/LibDovi", "2.2.0",
                "caff700968700467c089a3f38c8b4180620518b5"),
    "libtruehd": ("LibTrueHD", "https://github.com/superuser404notfound/LibTrueHD", "3.2.1",
                  "75d2090039f09a52ac7bcc81e78fb2dafb1371af"),
    "smbclient": ("SMBClient", "https://github.com/kishikawakatsumi/SMBClient", "0.3.1",
                  "e636c2b2458930770932a36d311ec9d478575b90"),
}
UNRELATED_PIN = {"identity": "google-cast-ios-sdk", "kind": "remoteSourceControl",
                 "location": "https://github.com/googlecast/google-cast-ios-sdk",
                 "state": {"revision": "c" * 40, "version": "4.8.6"}}


def environment(ref, release_tag=""):
    return {"BUILD_SOURCE_SHA": SOURCE, "GITHUB_SHA": SOURCE, "GITHUB_REF": ref, "GITHUB_RUN_ID": "5",
            "GITHUB_RUN_ATTEMPT": "1", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REPOSITORY": "VortXTV/VortX", "RELEASE_TAG": release_tag}


def pin(name, location, version, revision):
    return {"identity": name.lower(), "kind": "remoteSourceControl", "location": location + ".git",
            "state": {"revision": revision, "version": version}}


def step_block(workflow, name):
    match = re.search(r"^      - name: " + re.escape(name) + r"\n(.*?)(?=^      - (?:name|uses):|\Z)",
                      workflow, re.M | re.S)
    if match is None:
        raise AssertionError("missing workflow step: " + name)
    return match.group(1)


class ProtectedResolution(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.packages = self.root / "packages"
        self.heads = {}

    def resolve(self, ref, pins, heads=None, dirty=()):
        for name, *_ in pins:
            (self.packages / "checkouts" / name).mkdir(parents=True, exist_ok=True)
        lock = self.root / "Package.resolved"
        lock.write_text(json.dumps({"version": 3, "pins": [pin(*row) for row in pins] + [UNRELATED_PIN]}))
        heads = heads or {}

        def run(*args):
            args = [str(arg) for arg in args]
            if args[:2] == ["git", "rev-parse"]:
                return SOURCE
            checkout = Path(args[2]).name
            if args[3:] == ["rev-parse", "HEAD"]:
                return heads.get(checkout, next(row[3] for row in pins if row[0] == checkout))
            if args[3] == "status":
                return " M dirty" if checkout in dirty else ""
            raise AssertionError(args)

        arguments = mock.Mock(packages=self.packages, lock=lock)
        with mock.patch.dict(os.environ, environment(ref), clear=True), mock.patch.object(VERIFIER, "run", run):
            return VERIFIER.resolution(arguments)

    def test_next_candidate_pins_every_resolved_aether_package_exactly(self):
        receipt = self.resolve(CANDIDATE, list(CURRENT_PINS.values()))
        self.assertEqual(receipt["ref"], CANDIDATE)
        self.assertEqual(receipt["packages"], {
            key: {"version": version, "revision": revision, "location": location}
            for key, (_, location, version, revision) in CURRENT_PINS.items()})

    def test_ffmpegbuild_pin_other_than_4_1_0_bcb6972b_is_rejected(self):
        name, location, version, revision = CURRENT_PINS["ffmpegbuild"]
        for changed in ((name, location, "4.1.1", revision), (name, location, "4.0.1", "801347951e2703a158cca2b53caf1539af259bd8"),
                        (name, location, version, "8147253d4de32ad7adbd4c4e3085890acdeb032f"),
                        (name, "https://github.com/someone-else/FFmpegBuild", version, revision)):
            pins = [row for key, row in CURRENT_PINS.items() if key != "ffmpegbuild"] + [changed]
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, "FFmpegBuild"):
                self.resolve(CANDIDATE, pins)
        with self.assertRaisesRegex(ValueError, "FFmpegBuild"):
            self.resolve(CANDIDATE, list(CURRENT_PINS.values()), heads={"FFmpegBuild": "f" * 40})
        with self.assertRaisesRegex(ValueError, "FFmpegBuild"):
            self.resolve(CANDIDATE, list(CURRENT_PINS.values()), dirty={"FFmpegBuild"})
        with self.assertRaisesRegex(ValueError, "missing or ambiguous SwiftPM pin for FFmpegBuild"):
            self.resolve(CANDIDATE, [row for key, row in CURRENT_PINS.items() if key != "ffmpegbuild"])

    def test_transitive_smbclient_and_libtruehd_cannot_float_or_change_owner(self):
        for key, changed in (
                ("smbclient", ("SMBClient", "https://github.com/kishikawakatsumi/SMBClient", "0.3.2", "d" * 40)),
                ("smbclient", ("SMBClient", "https://github.com/superuser404notfound/SMBClient", "0.3.1",
                               CURRENT_PINS["smbclient"][3])),
                # The annotated tag object, not the commit SwiftPM checks out.
                ("libtruehd", ("LibTrueHD", "https://github.com/superuser404notfound/LibTrueHD", "3.2.1",
                               "06d8aa1c937eff9002feb901db36630c5ed8d542")),
                ("libtruehd", ("LibTrueHD", "https://github.com/superuser404notfound/LibTrueHD", "3.2.2", "e" * 40))):
            pins = [row for other, row in CURRENT_PINS.items() if other != key] + [changed]
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, changed[0]):
                self.resolve(CANDIDATE, pins)

    def test_published_refs_keep_their_original_evidence_meaning(self):
        historical = [("AetherEngine", "https://github.com/superuser404notfound/AetherEngine", "7.53.0",
                       "4a82484b256deb70a2ae80d6923707d1fe54c6e7"),
                      ("LibDovi", "https://github.com/superuser404notfound/LibDovi", "2.1.0",
                       "0d7cce1d6836a30d13a3a2326e50a153af53f014")]
        for ref in HISTORICAL:
            with self.subTest(ref=ref):
                receipt = self.resolve(ref, historical)
                # The hosted checker compares these receipts byte-for-byte with its frozen map.
                self.assertEqual(receipt["packages"], CHECKER.BETA12_AETHER_PACKAGES)
                with self.assertRaisesRegex(ValueError, "AetherEngine"):
                    self.resolve(ref, list(CURRENT_PINS.values()))

    def test_unlisted_candidate_cannot_produce_evidence(self):
        for ref in ("refs/tags/v0.5.8-beta.1-candidate.2", "refs/tags/v0.5.8-beta.1", "refs/tags/v0.5.8",
                    "refs/heads/main"):
            with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "exact candidate"):
                self.resolve(ref, list(CURRENT_PINS.values()))


class FailClosedReleaseRefs(unittest.TestCase):
    def mode(self, ref, release_tag=""):
        with mock.patch.dict(os.environ, environment(ref, release_tag), clear=True):
            return VERIFIER.release_build_mode()

    def test_every_listed_ref_is_protected(self):
        for ref in (*HISTORICAL, CANDIDATE):
            with self.subTest(ref=ref):
                self.assertEqual(self.mode(ref, "v0.5.7" if ref == "refs/tags/v0.5.7" else ""), "protected")

    def test_unlisted_release_or_beta_tag_fails_closed(self):
        for ref, release_tag in (("refs/tags/v0.5.8-beta.1-candidate.2", ""), ("refs/tags/v0.5.8-beta.1", ""),
                                 ("refs/tags/v0.5.8", "v0.5.8"), ("refs/tags/v0.5.6-beta.16-candidate.1", ""),
                                 ("refs/tags/v1.0.0", ""), ("refs/heads/main", "v0.5.8"),
                                 ("refs/heads/release/0.5.8", "v0.5.8-beta.1")):
            with self.subTest(ref=ref, release_tag=release_tag):
                with self.assertRaisesRegex(ValueError, "no reviewed Aether package map"):
                    self.mode(ref, release_tag)

    def test_branch_test_builds_and_operational_tags_stay_unprotected(self):
        for ref in ("refs/heads/main", "refs/heads/chore-aetherengine-781-20261211",
                    "refs/tags/v0.5.7-ops-attach-20261117", "refs/tags/v0.5.5-publication.1"):
            with self.subTest(ref=ref):
                self.assertEqual(self.mode(ref), "unprotected")


class SourceTreeContracts(unittest.TestCase):
    def test_project_pin_matches_the_current_reviewed_map(self):
        project = (ROOT / "app/project.yml").read_text()
        match = re.search(r"^  AetherEngine:\n    url: (\S+)\n    exactVersion: \"([^\"]+)\"$", project, re.M)
        self.assertIsNotNone(match)
        _, location, version, _ = VERIFIER.CURRENT_PACKAGES["aetherengine"]
        self.assertEqual((match.group(1), match.group(2)), (location, version))
        self.assertEqual(VERIFIER.CURRENT_PACKAGES, CURRENT_PINS)
        self.assertIs(VERIFIER.PACKAGES_BY_REF[CANDIDATE], VERIFIER.CURRENT_PACKAGES)

    def test_packaging_lane_asserts_every_current_revision(self):
        workflow = (ROOT / ".github/workflows/release-packaging-validation.yml").read_text()
        block = step_block(workflow, "Resolve Aether packages into this job's owned directory")
        asserted = dict(re.findall(r'checkouts/(\w+)" rev-parse HEAD\)" = ([0-9a-f]{40})', block))
        self.assertEqual(asserted, {name: revision for name, _, _, revision in CURRENT_PINS.values()})

    def test_release_workflow_resolves_protected_packages_for_every_release_ref(self):
        workflow = (ROOT / ".github/workflows/release-tvos.yml").read_text()
        block = step_block(workflow, "Resolve pinned Apple Aether release packages")
        condition = block.split("\n        run:", 1)[0]
        # No ref list in the condition: a tag missing from the verifier map must stop the build, not skip it.
        self.assertNotIn("refs/tags/", condition)
        self.assertIn("release_build_mode", block)
        self.assertIn("RELEASE_TAG: ${{ inputs.release_tag }}", block)
        self.assertLess(block.index("release_build_mode"), block.index("xcodebuild -resolvePackageDependencies"))

    def test_checker_keeps_its_frozen_beta_map(self):
        self.assertEqual(CHECKER.BETA12_AETHER_PACKAGES, {
            "aetherengine": {"version": "7.53.0", "revision": "4a82484b256deb70a2ae80d6923707d1fe54c6e7",
                             "location": "https://github.com/superuser404notfound/AetherEngine"},
            "libdovi": {"version": "2.1.0", "revision": "0d7cce1d6836a30d13a3a2326e50a153af53f014",
                        "location": "https://github.com/superuser404notfound/LibDovi"}})
        self.assertEqual(hashlib.sha256(json.dumps(CHECKER.BETA12_AETHER_PACKAGES, sort_keys=True).encode()).hexdigest(),
                         hashlib.sha256(json.dumps({key: {"version": version, "revision": revision, "location": location}
                                                    for key, (_, location, version, revision)
                                                    in VERIFIER.PACKAGES_BY_REF["refs/tags/v0.5.7"].items()},
                                                   sort_keys=True).encode()).hexdigest())


if __name__ == "__main__":
    unittest.main()
