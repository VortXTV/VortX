"""Protected Apple Aether pins: per-ref package maps, exact graph pins, fail-closed release refs.

Synthetic SwiftPM locks and checkouts only; no xcodebuild, network or GitHub context.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import subprocess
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
CANDIDATE = "refs/tags/v0.5.8-beta.1-candidate.1"
HISTORICAL = ("refs/tags/v0.5.6-beta.12-candidate.3", "refs/tags/v0.5.6-beta.13-candidate.1",
              "refs/tags/v0.5.6-beta.14-candidate.2", "refs/tags/v0.5.6-beta.15-candidate.6",
              "refs/tags/v0.5.7")
# The two pins every protected ref, the next candidate included, checks in the release build.
REVIEWED_PINS = {
    "aetherengine": ("AetherEngine", "https://github.com/superuser404notfound/AetherEngine", "7.53.0",
                     "4a82484b256deb70a2ae80d6923707d1fe54c6e7"),
    "libdovi": ("LibDovi", "https://github.com/superuser404notfound/LibDovi", "2.1.0",
                "0d7cce1d6836a30d13a3a2326e50a153af53f014"),
}
# Every package the AetherEngine 7.53.0 graph resolves under Xcode 26.6 (v0.5.7 run 43995790455: AetherEngine
# 7.53.0, FFmpegBuild 3.11.1, LibDovi 2.1.0 and SMBClient 0.3.1, plus GoogleCast and GTMSessionFetcher, which
# the app pins itself). The packaging lane holds all four Aether packages to these commits.
GRAPH_PINS = {
    **REVIEWED_PINS,
    "ffmpegbuild": ("FFmpegBuild", "https://github.com/superuser404notfound/FFmpegBuild", "3.11.1",
                    "6b5d084664234649c258248d16111dbac64684be"),
    "smbclient": ("SMBClient", "https://github.com/kishikawakatsumi/SMBClient", "0.3.1",
                  "e636c2b2458930770932a36d311ec9d478575b90"),
}
# The next AetherEngine and LibDovi tags: a resolve that floats onto either must not pass for a 7.53.0 ref.
NEXT_ENGINE = ("AetherEngine", "https://github.com/superuser404notfound/AetherEngine", "7.53.1",
               "0839aeee18dd0818c5c307a3c5ecba8ea3161b22")
NEXT_LIBDOVI = ("LibDovi", "https://github.com/superuser404notfound/LibDovi", "2.2.0",
                "caff700968700467c089a3f38c8b4180620518b5")
UNRELATED_PIN = {"identity": "google-cast-ios-sdk", "kind": "remoteSourceControl",
                 "location": "https://github.com/googlecast/google-cast-ios-sdk",
                 "state": {"revision": "c" * 40, "version": "4.8.6"}}
# Synthetic trait-gated package for the generic "absent or exact" rule. No reviewed map lists one today;
# this exists only inside the tests, under a ref no release can carry.
FIXTURE_REF = "refs/tags/v0.0.0-candidate.1"
FIXTURE_TRUEHD = ("LibTrueHD", "https://github.com/superuser404notfound/LibTrueHD", "9.9.9", "7" * 40)


def environment(ref, release_tag=""):
    return {"BUILD_SOURCE_SHA": SOURCE, "GITHUB_SHA": SOURCE, "GITHUB_REF": ref, "GITHUB_RUN_ID": "5",
            "GITHUB_RUN_ATTEMPT": "1", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REPOSITORY": "VortXTV/VortX", "RELEASE_TAG": release_tag}


def pin(name, location, version, revision):
    return {"identity": name.lower(), "kind": "remoteSourceControl", "location": location + ".git",
            "state": {"revision": revision, "version": version}}


def receipt_packages(pins):
    return {key: {"version": version, "revision": revision, "location": location}
            for key, (_, location, version, revision) in pins.items()}


def step_block(workflow, name):
    match = re.search(r"^      - name: " + re.escape(name) + r"\n(.*?)(?=^      - (?:name|uses):|\Z)",
                      workflow, re.M | re.S)
    if match is None:
        raise AssertionError("missing workflow step: " + name)
    return match.group(1)


class ResolutionCase(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()

    def resolve(self, ref, pins, heads=None, dirty=(), checkouts=None):
        """`checkouts` names the checkout directories on disk; by default one per pin. Each call starts empty."""
        self.packages = Path(tempfile.mkdtemp(dir=self.root)) / "packages"
        (self.packages / "checkouts").mkdir(parents=True)
        for name in (checkouts if checkouts is not None else [row[0] for row in pins]):
            (self.packages / "checkouts" / name).mkdir(parents=True, exist_ok=True)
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

    def test_next_candidate_resolves_the_reviewed_7_53_0_pins(self):
        receipt = self.resolve(CANDIDATE, list(GRAPH_PINS.values()))
        self.assertEqual(receipt["ref"], CANDIDATE)
        self.assertEqual(receipt["packages"], receipt_packages(REVIEWED_PINS))
        # The exact shape the hosted checker admits for 0.5.8 beta 1: no trait-gated record at all.
        self.assertEqual(set(receipt), self.RECEIPT_KEYS)
        (admitted, trait_gated), = CHECKER.aether_resolutions("v0.5.8-beta.1")
        self.assertEqual((receipt["packages"], trait_gated), (admitted, None))

    def test_the_reviewed_pins_stay_mandatory(self):
        for key, row in REVIEWED_PINS.items():
            name = row[0]
            others = [value for other, value in GRAPH_PINS.items() if other != key]
            with self.subTest(package=name, case="missing"), \
                    self.assertRaisesRegex(ValueError, f"missing or ambiguous SwiftPM pin for {name}"):
                self.resolve(CANDIDATE, others)
            with self.subTest(package=name, case="two pins"), \
                    self.assertRaisesRegex(ValueError, f"missing or ambiguous SwiftPM pin for {name}"):
                self.resolve(CANDIDATE, list(GRAPH_PINS.values()) + [row])
            with self.subTest(package=name, case="pinned without a checkout"), \
                    self.assertRaisesRegex(ValueError, f"{name} is pinned but has no checkout"):
                self.resolve(CANDIDATE, list(GRAPH_PINS.values()),
                             checkouts=[value[0] for other, value in GRAPH_PINS.items() if other != key])

    def test_wrong_location_or_revision_fails(self):
        for key, (name, location, version, revision) in REVIEWED_PINS.items():
            others = [value for other, value in GRAPH_PINS.items() if other != key]
            for label, changed in (("another owner", (name, f"https://github.com/someone-else/{name}", version, revision)),
                                   ("another revision", (name, location, version, "e" * 40)),
                                   ("another version", (name, location, "9.9.9", revision))):
                with self.subTest(package=name, case=label), self.assertRaisesRegex(ValueError, name):
                    self.resolve(CANDIDATE, others + [changed])
            with self.subTest(package=name, case="checkout off its pin"), self.assertRaisesRegex(ValueError, name):
                self.resolve(CANDIDATE, list(GRAPH_PINS.values()), heads={name: "f" * 40})
            with self.subTest(package=name, case="dirty checkout"), self.assertRaisesRegex(ValueError, name):
                self.resolve(CANDIDATE, list(GRAPH_PINS.values()), dirty={name})

    def test_a_resolve_that_floats_to_the_next_engine_or_libdovi_fails(self):
        for key, changed in (("aetherengine", NEXT_ENGINE), ("libdovi", NEXT_LIBDOVI)):
            pins = [value for other, value in GRAPH_PINS.items() if other != key] + [changed]
            for ref in (CANDIDATE, *HISTORICAL):
                with self.subTest(package=changed[0], ref=ref), self.assertRaisesRegex(ValueError, changed[0]):
                    self.resolve(ref, pins)

    def test_published_refs_keep_their_original_evidence_meaning(self):
        for ref in HISTORICAL:
            with self.subTest(ref=ref):
                receipt = self.resolve(ref, list(REVIEWED_PINS.values()))
                # The hosted checker compares these receipts byte-for-byte with its frozen map.
                self.assertEqual(receipt["packages"], CHECKER.BETA12_AETHER_PACKAGES)
                self.assertEqual(set(receipt), self.RECEIPT_KEYS)

    def test_unlisted_ref_cannot_produce_evidence(self):
        for ref in ("refs/tags/v0.5.8-beta.1-candidate.2", "refs/tags/v0.5.8-beta.2-candidate.1",
                    "refs/tags/v0.5.8-beta.1", "refs/tags/v0.5.8", "refs/heads/main", FIXTURE_REF):
            with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "exact candidate"):
                self.resolve(ref, list(GRAPH_PINS.values()))


class TraitGatedPackages(ResolutionCase):
    """The generic "absent or exact" rule, exercised on a map built here; no reviewed map lists such a package."""

    def setUp(self):
        super().setUp()
        self.fixture = {**VERIFIER.AETHER_7_53, "libtruehd": FIXTURE_TRUEHD}
        patcher = mock.patch.dict(VERIFIER.PACKAGES_BY_REF, {FIXTURE_REF: self.fixture})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_no_reviewed_map_lists_a_trait_gated_package(self):
        self.assertEqual(VERIFIER.TRAIT_GATED, {"libtruehd": "TrueHDObjectAudio"})
        for ref, packages in VERIFIER.PACKAGES_BY_REF.items():
            if ref != FIXTURE_REF:
                with self.subTest(ref=ref):
                    self.assertFalse(set(packages) & set(VERIFIER.TRAIT_GATED))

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
            "arm64/TrueHDObjectAudioDecoder.o",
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
        for ref in (*HISTORICAL, CANDIDATE):
            with self.subTest(ref=ref):
                self.assertEqual(self.mode(ref, "v0.5.7" if ref == "refs/tags/v0.5.7" else ""), "protected")

    def test_unlisted_release_or_beta_tag_fails_closed(self):
        for ref, release_tag in (("refs/tags/v0.5.8-beta.2-candidate.1", ""), ("refs/tags/v0.5.8-beta.1-candidate.2", ""),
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
                                   'cat "$2/test-head"\n')):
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

    def test_the_7_53_0_graph_passes_and_says_libtruehd_is_absent(self):
        result = self.run_step(list(GRAPH_PINS.values()))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("LibTrueHD: not resolved", result.stdout)

    def test_any_libtruehd_pin_or_checkout_fails(self):
        graph = list(GRAPH_PINS.values())
        cases = {
            "a pin": dict(pins=graph + [FIXTURE_TRUEHD]),
            "a checkout without a pin": dict(pins=graph, checkouts=[row[0] for row in graph] + ["LibTrueHD"]),
            "two pins": dict(pins=graph + [FIXTURE_TRUEHD, FIXTURE_TRUEHD]),
        }
        for label, case in cases.items():
            with self.subTest(case=label):
                result = self.run_step(**case)
                self.assertNotEqual(result.returncode, 0, label)
                self.assertIn("LibTrueHD", result.stdout + result.stderr)

    def test_every_linked_package_stays_mandatory_and_exact(self):
        for key, (name, location, version, revision) in GRAPH_PINS.items():
            others = [row for other, row in GRAPH_PINS.items() if other != key]
            for label, case in (("missing pin", dict(pins=others, checkouts=[row[0] for row in GRAPH_PINS.values()])),
                                ("another revision", dict(pins=others + [(name, location, version, "e" * 40)],
                                                          heads={name: "e" * 40})),
                                ("checkout off its pin", dict(pins=list(GRAPH_PINS.values()), heads={name: "e" * 40})),
                                ("another owner", dict(pins=others + [(name, "https://github.com/x/" + name, version,
                                                                       revision)])),
                                ("an extra pin", dict(pins=list(GRAPH_PINS.values()) + [GRAPH_PINS[key]]))):
                with self.subTest(package=name, case=label):
                    self.assertNotEqual(self.run_step(**case).returncode, 0)

    def test_a_resolve_that_floats_to_the_next_engine_or_libdovi_fails(self):
        for key, changed in (("aetherengine", NEXT_ENGINE), ("libdovi", NEXT_LIBDOVI)):
            pins = [row for other, row in GRAPH_PINS.items() if other != key] + [changed]
            with self.subTest(package=changed[0]):
                self.assertNotEqual(self.run_step(pins).returncode, 0)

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
        self.assertEqual(VERIFIER.CURRENT_PACKAGES, REVIEWED_PINS)
        self.assertIs(VERIFIER.CURRENT_PACKAGES, VERIFIER.AETHER_7_53)
        self.assertIs(VERIFIER.PACKAGES_BY_REF[CANDIDATE], VERIFIER.CURRENT_PACKAGES)

    def test_every_protected_ref_reaches_only_the_7_53_0_map(self):
        self.assertEqual(set(VERIFIER.PACKAGES_BY_REF), {*HISTORICAL, CANDIDATE})
        for ref, packages in VERIFIER.PACKAGES_BY_REF.items():
            with self.subTest(ref=ref):
                self.assertIs(packages, VERIFIER.AETHER_7_53)
        # No other engine map is defined anywhere in the verifier, so none can be wired to a ref later by accident.
        maps = [name for name, value in vars(VERIFIER).items()
                if isinstance(value, dict) and "aetherengine" in value]
        self.assertEqual(maps, ["AETHER_7_53", "CURRENT_PACKAGES"])

    def test_packaging_lane_asserts_every_graph_revision(self):
        workflow = (ROOT / ".github/workflows/release-packaging-validation.yml").read_text()
        block = step_block(workflow, "Resolve Aether packages into this job's owned directory")
        asserted = dict(re.findall(r'checkouts/(\w+)" rev-parse HEAD\)" = ([0-9a-f]{40})', block))
        self.assertEqual(asserted, {name: revision for name, _, _, revision in GRAPH_PINS.values()})
        bound = re.findall(r'\["(\w+)", "(https://[^"]+)", "([0-9a-f]{40})"\]', block)
        self.assertEqual(sorted(bound), sorted((key, location, revision)
                                               for key, (_, location, _, revision) in GRAPH_PINS.items()))
        # The release build's reviewed pins are a part of the graph the packaging lane binds.
        self.assertEqual({key: GRAPH_PINS[key] for key in VERIFIER.CURRENT_PACKAGES}, VERIFIER.CURRENT_PACKAGES)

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
        for ref in ("refs/tags/v0.5.7", CANDIDATE):
            with self.subTest(ref=ref):
                self.assertEqual(
                    hashlib.sha256(json.dumps(CHECKER.BETA12_AETHER_PACKAGES, sort_keys=True).encode()).hexdigest(),
                    hashlib.sha256(json.dumps(receipt_packages(VERIFIER.PACKAGES_BY_REF[ref]),
                                              sort_keys=True).encode()).hexdigest())


if __name__ == "__main__":
    unittest.main()
