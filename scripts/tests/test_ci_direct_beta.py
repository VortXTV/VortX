"""Secretless contract fixtures for scripts/verify-ci-direct-beta.py.

Run by scripts/test-release-orchestration-contracts.sh in the source-contracts workflow.
"""
import copy
import hashlib
import importlib.util
import io
import json
import os
import re
import subprocess
from pathlib import Path
import tempfile
import textwrap
import unittest
from unittest import mock
import zipfile

SPEC = importlib.util.spec_from_file_location(
    "ci_direct_beta", Path(__file__).resolve().parents[1] / "verify-ci-direct-beta.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
ROOT = Path(__file__).resolve().parents[2]
# Frozen release trees these contracts read, by the exact commit each protected tag names. CI checks out
# shallow and tagless, so .github/workflows/source-contracts.yml fetches exactly these commits first.
FROZEN_SOURCES = {
    "v0.5.6-beta.11": "147390ef7af555c07e56d6095362518e4bc38b54",
    "v0.5.6-beta.15-candidate.6": "44c1fe53ed4012561f5326baba6e2d5951af18d4",
    "v0.5.8-beta.1-candidate.3": "b9a01645ee341035e2e0c798d60234ac924b6ccb",
    "v0.5.8-beta.2-candidate.4": "5c9ea91bef90d1d081b694aa777f54bc7543a5c1",
    "v0.5.8-beta.2-candidate.6": "1acd7d7ce35ffd63c5df44ba41a426c154330db9",
}


def frozen_file(test, tag, commit, path):
    """Read one file of a frozen release tree. A missing tree fails the contract; it never skips."""
    def git(*arguments):
        return subprocess.run(["git", "-C", str(ROOT), *arguments], capture_output=True, text=True)
    tagged = git("rev-parse", "--verify", "--quiet", f"refs/tags/{tag}^{{commit}}")
    if tagged.returncode == 0:
        test.assertEqual(tagged.stdout.strip(), commit, f"{tag} no longer names its frozen commit")
    if git("cat-file", "-e", commit + "^{commit}").returncode != 0:
        test.fail(f"frozen {tag} source {commit} is missing from this checkout; fetch it before running")
    shown = git("show", f"{commit}:{path}")
    test.assertEqual(shown.returncode, 0, shown.stderr)
    return shown.stdout


def check_public_transport(test, read, expected_url):
    with mock.patch.object(subprocess, "Popen") as start:
        process = start.return_value.__enter__.return_value
        for content, code, error in ((b"ABC", 0, None), (b"ABC", 1, "failed"), (b"ABCD", 0, "larger|exceeds"),
                                     (b"AB", 0, "differ"), (b"XYZ", 0, "differ")):
            process.stdout = io.BytesIO(content)
            process.wait.return_value = code
            if error:
                with test.assertRaisesRegex(ValueError, error):
                    read()
            else:
                read()
            command = start.call_args.args[0]
            test.assertEqual(command[:2], ["curl", "-q"])
            test.assertEqual(command[-2:], ["--", expected_url])
            test.assertEqual(set(start.call_args.kwargs["env"]), {"PATH"})
            test.assertNotIn("--header", command)
            test.assertIn("--fail", command)
            for option, value in (("--proto", "=https"), ("--proto-redir", "=https"), ("--max-filesize", "3")):
                test.assertEqual(command[command.index(option) + 1], value)


class HostedDirectBetaContract(unittest.TestCase):
    def test_anonymous_public_readback(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "sums.txt"
            tag = "v0.5.8-beta.2"
            proof = hashlib.sha256(b"ABC").hexdigest()

            def read():
                target.unlink(missing_ok=True)
                MODULE.public_download(tag, target.name, target, 3, proof)

            check_public_transport(self, read, f"https://github.com/VortXTV/VortX/releases/download/{tag}/sums.txt")
            with mock.patch.object(subprocess, "Popen") as start:
                with self.assertRaises(ValueError):
                    MODULE.public_download(tag, "sums?token=1", target, 3, proof)
                with self.assertRaises(FileExistsError):
                    MODULE.public_download(tag, target.name, target, 3, proof)
                start.assert_not_called()


    def test_engine_pin_is_exact_tag_bound_without_fallback(self):
        self.assertEqual(MODULE.ENGINE, "a3169f338f3f05da4ad3adb39a1e557c3ddcac33")
        self.assertEqual(MODULE.expected_engine("v0.5.6-beta.3"), "a3169f338f3f05da4ad3adb39a1e557c3ddcac33")
        self.assertEqual(MODULE.expected_engine("v0.5.6-beta.4"), "a3169f338f3f05da4ad3adb39a1e557c3ddcac33")
        self.assertEqual(MODULE.expected_engine("v0.5.6-beta.5"), "a3169f338f3f05da4ad3adb39a1e557c3ddcac33")
        self.assertEqual(MODULE.expected_engine("v0.5.6-beta.6"), "a3169f338f3f05da4ad3adb39a1e557c3ddcac33")
        self.assertEqual(MODULE.expected_engine("v0.5.6-beta.2"), "af29b22e4c45740a1f5b6cb415b81f8430f55b9f")
        self.assertEqual(MODULE.expected_engine("v0.5.6-beta.7"), "2ea2e0f27dd2e53b7b28228435ca35a70f92831f")
        for tag in ("v0.5.6-beta.1", "v0.5.6-beta.8", "v0.5.7-beta.1", "main", "", None):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                MODULE.expected_engine(tag)

    def test_tag_is_strict_positive_beta(self):
        self.assertEqual(MODULE.tag_version("v0.5.6-beta.1"), "0.5.6")
        for value in ("v0.5.6", "v0.5.6-beta.0", "v0.5.6-beta1", "main", "v0.5.6-beta.1/other"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                MODULE.tag_version(value)

    def test_original_dispatch_is_not_relabelled(self):
        pointer = {"runId": 5, "attempt": 1, "artifactId": 8}
        receipt = {"schemaVersion": 1, "event": "workflow_dispatch", "ref": "refs/tags/v0.5.6-beta.1",
                   "sourceCommit": "a" * 40, "workflowCommit": "a" * 40, "runId": 5, "attempt": 1,
                   "inputs": copy.deepcopy(MODULE.APPLE_INPUTS)}
        MODULE.validate_dispatch(receipt, pointer, "v0.5.6-beta.1", "a" * 40)
        for field, value in (("release_tag", "v0.5.6-beta.1"), ("publish_release", True),
                             ("native_only", 1), ("recovery_source_commit", "a" * 40),
                             ("resume_handoff", "{}"), ("apple_only", True),
                             ("mpvkit_artifacts_url", "https://example.invalid")):
            changed = copy.deepcopy(receipt)
            changed["inputs"][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                MODULE.validate_dispatch(changed, pointer, "v0.5.6-beta.1", "a" * 40)

    def test_marker_rejects_latest_and_other_distribution(self):
        release = {"id": 7, "tag_name": "v0.5.6-beta.1", "draft": True, "prerelease": True,
                   "body": MODULE.MARKER, "target_commitish": "a" * 40, "published_at": None}
        MODULE.release_identity(release, 7, "v0.5.6-beta.1", True, "a" * 40)
        for addition in (MODULE.MARKER, "vortx-channel: latest-beta", "vortx-distribution: direct-test",
                         "vortx-platforms: apple"):
            with self.subTest(addition=addition), self.assertRaises(ValueError):
                MODULE.release_identity({**release, "body": MODULE.MARKER + "\n" + addition}, 7,
                                        "v0.5.6-beta.1", True, "a" * 40)

    def test_prepared_digest_binding(self):
        line = "<!-- vortx-ci-provenance-sha256: " + "a" * 64 + " -->"
        self.assertEqual(MODULE.provenance_binding(line), "a" * 64)
        for body in ("", line + "\n" + line, line.replace(" -->", "-->")):
            with self.subTest(body=body), self.assertRaises(ValueError):
                MODULE.provenance_binding(body)

    def test_exact_matrix_includes_both_simulator_receipts(self):
        apple, matrix, android = MODULE.file_matrix("v0.5.6-beta.1", "0.5.6")
        self.assertEqual(len(apple), 4)
        self.assertEqual(len(matrix), 18)
        self.assertEqual(len(android), 3)
        self.assertIn("native-ios-simulator.json", matrix)
        self.assertIn("native-tvos-simulator.json", matrix)
        self.assertNotIn("VortX-iOS-v0.5.6-beta.1-ci.ipa", matrix)

    def test_upload_identity_and_attempt_window(self):
        artifact = {"id": 10, "name": "VortX-tvOS-ci", "digest": "sha256:" + "a" * 64,
                    "size_in_bytes": 42, "created_at": "2026-10-19T01:00:01Z"}
        step = {"started_at": "2026-10-19T01:00:00Z", "completed_at": "2026-10-19T01:00:02Z"}
        lines = [
            "2026-10-19T01:00:00.100Z SHA256 digest of uploaded artifact is " + "a" * 64,
            "2026-10-19T01:00:01.100Z Artifact VortX-tvOS-ci successfully finalized. Artifact ID 10",
            "2026-10-19T01:00:02.100Z Artifact VortX-tvOS-ci has been successfully uploaded! Final size is 42 bytes. Artifact ID is 10",
        ]
        MODULE.upload_proof(artifact, step, lines)
        for invalid in (lines[:-1], lines + [lines[0]], [line.replace("ID 10", "ID 11") for line in lines],
                        [line.replace("T01:00:", "T00:00:") for line in lines]):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                MODULE.upload_proof(artifact, step, invalid)

    def test_exact_checksum_names_and_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            payload = root / "package.ipa"
            payload.write_bytes(b"fixture")
            sums = root / "SHA256SUMS-ci.txt"
            line = hashlib.sha256(b"fixture").hexdigest() + "  out/package.ipa\n"
            sums.write_text(line)
            MODULE.checksums(sums, {payload.name: payload}, "out/")
            for invalid in (line + line, line.replace("out/", "../"), "0" * 64 + "  out/package.ipa\n"):
                sums.write_text(invalid)
                with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                    MODULE.checksums(sums, {payload.name: payload}, "out/")

    def test_archive_rejects_extra_file_before_extraction(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "artifact.zip"
            with zipfile.ZipFile(archive, "w") as stream:
                stream.writestr("wanted.json", "{}")
                stream.writestr("unexpected.json", "{}")
            metadata = {"size_in_bytes": archive.stat().st_size, "digest": "sha256:" + MODULE.digest(archive)}
            output = root / "extract"
            with self.assertRaises(ValueError):
                MODULE.extract_exact(archive, metadata, {"wanted.json"}, output)
            self.assertFalse(output.exists())

    def test_asset_identity_ignores_read_counters_not_content(self):
        asset = {"id": 1, "name": "file.ipa", "state": "uploaded", "size": 2,
                 "digest": "sha256:" + "a" * 64, "browser_download_url": "fixed", "download_count": 0}
        baseline = MODULE.release_assets({"assets": [asset]}, {"file.ipa"})
        self.assertEqual(baseline, MODULE.release_assets({"assets": [{**asset, "download_count": 5}]}, {"file.ipa"}))
        self.assertNotEqual(baseline, MODULE.release_assets({"assets": [{**asset, "id": 2}]}, {"file.ipa"}))
        with self.assertRaises(ValueError):
            MODULE.release_assets({"assets": [asset, asset]}, {"file.ipa"})


class FrozenSourceContract(unittest.TestCase):
    """CI fetches every frozen tree these contracts read before running them, and a missing tree fails."""

    def test_source_contracts_fetches_every_frozen_tree_before_running_these_contracts(self):
        workflow = (ROOT / ".github/workflows/source-contracts.yml").read_text()
        job = workflow.split("\n  apple-policies:\n", 1)[1].split("\n  web:\n", 1)[0]
        start = job.index("      - name: Fetch the frozen release trees the hosted checker contracts read\n")
        fetch = job[start:job.index("\n      - ", start + 1)]
        self.assertLess(start, job.index("/bin/bash scripts/test-release-orchestration-contracts.sh"))
        self.assertEqual(re.findall(r"^ +git fetch --no-tags --depth=1 origin ([0-9a-f]{40})$", fetch, re.M),
                         list(FROZEN_SOURCES.values()))
        self.assertNotIn("if:", fetch)
        # A stalled fetch fails this step in bounded time instead of using up the Apple policy job's limit.
        self.assertEqual(re.findall(r"^        timeout-minutes: (\d+)$", fetch, re.M), ["5"])
        self.assertEqual(NativeBeta058Contract.frozen_source, FROZEN_SOURCES[NativeBeta058Contract.candidate])
        for lane in ("apple", "android"):
            candidate = MODULE.build_tag(NativeBeta058Beta2Contract.tag, lane)
            self.assertEqual(FROZEN_SOURCES[candidate], MODULE.BUILD_306[lane]["sourceCommit"])
        runner = (ROOT / "scripts/test-release-orchestration-contracts.sh").read_text()
        for name in ("test_ci_direct_beta.py", "test_ci_direct_beta_preflight.py"):
            with self.subTest(name=name):
                self.assertEqual(runner.count(f'\npython3 -B "$REPO_ROOT/scripts/tests/{name}"\n'), 1)
        for name in ("test_ci_direct_beta.py", "test_ci_direct_beta_preflight.py", "ci-direct-beta-preflight-fixtures.json"):
            with self.subTest(path=name):
                self.assertEqual(workflow.count(f'      - "scripts/tests/{name}"\n'), 2)

    def test_shared_release_evidence_triggers_both_source_checks(self):
        workflow = (ROOT / ".github/workflows/source-contracts.yml").read_text()
        pull, push = workflow.split("\n  push:\n", 1)
        for paths in (pull.split("\n  pull_request:\n", 1)[1], push.split("\n  workflow_dispatch:\n", 1)[0]):
            self.assertEqual(paths.splitlines().count('      - "test/fixtures/source-release-evidence-v1.json"'), 1)

    def test_a_missing_frozen_tree_fails_rather_than_skips(self):
        with self.assertRaisesRegex(AssertionError, "is missing from this checkout"):
            frozen_file(self, "v0.0.0-beta.1-candidate.1", "0" * 40, "app/project.yml")


class NativeBeta7Contract(unittest.TestCase):
    tag = "v0.5.6-beta.7"
    source = "a" * 40  # Disposable immutable identity, not a proposed release source.
    native_targets = ("VortXiOSNative", "VortXMac", "VortXTV", "VortXTopShelf", "VortXTVLite")

    @classmethod
    def project(cls, targets=None, build="281"):
        return "name: VortX\ntargets:\n" + "".join(
            f'  {name}:\n    settings:\n      base:\n        MARKETING_VERSION: "0.5.6"\n'
            f'        CURRENT_PROJECT_VERSION: "{build}"\n' for name in (targets or cls.native_targets))

    @staticmethod
    def gradle(build="281"):
        return f'versionName = "0.5.6"\nversionCode = {build}\n'

    def job(self, lane, tag=None):
        required, skipped = MODULE.job_contract(lane, tag or self.tag)
        return {"name": MODULE.LANES[lane][1], "run_id": 5, "run_attempt": 1,
                "head_sha": self.source, "status": "completed", "conclusion": "success",
                "steps": ([{"name": name, "status": "completed", "conclusion": "success"}
                           for name in required] +
                          [{"name": name, "status": "completed", "conclusion": "skipped"}
                           for name in skipped])}

    def accept_job(self, lane, job, tag=None):
        return MODULE.successful_job([job], lane, 5, 1, self.source, tag or self.tag)

    def evidence(self, tag=None):
        tag = tag or self.tag
        values = [("release tag", tag), ("release tag commit", self.source), ("source commit", self.source),
                  ("native engine source commit", MODULE.expected_engine(tag)),
                  ("native engine Cargo features", "jni,server,resource-host"),
                  ("workflow run", "https://github.com/VortXTV/VortX/actions/runs/5"),
                  ("workflow run attempt", "1"), ("Android versionCode", "281"),
                  ("Android versionName", "0.5.6")]
        if tag != self.tag:
            values.append(("legacy Stremio source commit (not packaged)", MODULE.STREMIO))
        return [label + ": " + value for label, value in values]

    def test_current_native_project_no_longer_satisfies_the_immutable_beta7_contract(self):
        # Beta 7 shipped five Apple version pairs; the VortXAetherKit framework made the current project six.
        root = Path(__file__).resolve().parents[2]
        project = (root / "app/project.yml").read_text()
        gradle = (root / "android/app/build.gradle.kts").read_text()
        with self.assertRaises(ValueError):
            MODULE.source_versions(project, gradle, "0.5.6", NativeBeta7Contract.tag)

    def test_native_project_refuses_missing_extra_misnamed_or_disagreeing_target_pairs(self):
        project = self.project()
        self.assertEqual(MODULE.source_versions(project, self.gradle(), "0.5.6", self.tag), "281")
        invalid = [self.project(self.native_targets[:-1]),
                   self.project(self.native_targets + ("RemovedLegacyTarget",)),
                   project.replace("VortXTopShelf:", "UnknownTarget:"),
                   project.replace('CURRENT_PROJECT_VERSION: "281"', 'CURRENT_PROJECT_VERSION: "282"', 1),
                   project.replace('MARKETING_VERSION: "0.5.6"', 'MARKETING_VERSION: "0.5.7"', 1),
                   project.replace("\ntargets:\n", "\nunknown:\n")]
        for value in invalid:
            with self.subTest(project=value), self.assertRaises(ValueError):
                MODULE.source_versions(value, self.gradle(), "0.5.6", self.tag)
        for gradle in (self.gradle("282"), self.gradle() + self.gradle(), self.gradle().replace("0.5.6", "0.5.7")):
            with self.subTest(gradle=gradle), self.assertRaises(ValueError):
                MODULE.source_versions(project, gradle, "0.5.6", self.tag)
        with self.assertRaises(ValueError):
            MODULE.source_versions(project, self.gradle(), "0.5.6", "v0.5.6-beta.8")

    def test_historical_six_pair_and_job_contracts_remain_required(self):
        project = self.project(self.native_targets + ("HistoricalLegacyTarget",))
        for number in range(2, 7):
            tag = f"v0.5.6-beta.{number}"
            with self.subTest(tag=tag):
                self.assertEqual(MODULE.source_versions(project, self.gradle(), "0.5.6", tag), "281")
                with self.assertRaises(ValueError):
                    MODULE.source_versions(self.project(), self.gradle(), "0.5.6", tag)
                for lane in ("apple", "android"):
                    required, skipped = MODULE.job_contract(lane, tag)
                    self.assertEqual(required, MODULE.LANES[lane][3])
                    self.assertIn("Fetch stremiox-core (private, pinned)", required)
                    self.accept_job(lane, self.job(lane, tag), tag)
                    with self.assertRaises(ValueError):
                        self.accept_job(lane, self.job(lane), tag)

    def test_every_native_required_and_forbidden_step_matches_current_actual_workflow(self):
        root = Path(__file__).resolve().parents[2]
        for lane in ("apple", "android"):
            workflow, job = MODULE.LANES[lane][:2]
            text = (root / ".github/workflows" / workflow).read_text()
            section = text.split("  " + job + ":\n", 1)[1]
            section = re.split(r'\n  [A-Za-z0-9_-]+:\n', section, maxsplit=1)[0]
            names = re.findall(r'^      - name: (.+)$', section, re.M)
            required, skipped = MODULE.job_contract(lane, self.tag)
            for name in required + skipped:
                with self.subTest(lane=lane, name=name):
                    self.assertEqual(names.count(name), 1)
            self.assertNotIn("Fetch stremiox-core (private, pinned)", required)
        self.assertIn("Require real native sync revision and account tests before packaging",
                      MODULE.job_contract("android", self.tag)[0])
        self.assertIn("Reject removed legacy comparison builds", MODULE.job_contract("apple", self.tag)[1])

    def test_native_job_refuses_every_missing_duplicate_failed_or_skipped_required_step(self):
        for lane in ("apple", "android"):
            job = self.job(lane)
            self.accept_job(lane, job)
            required, _ = MODULE.job_contract(lane, self.tag)
            for name in required:
                for mode in ("missing", "duplicate", "failed", "skipped"):
                    changed = copy.deepcopy(job)
                    selected = next(step for step in changed["steps"] if step["name"] == name)
                    if mode == "missing":
                        changed["steps"].remove(selected)
                    elif mode == "duplicate":
                        changed["steps"].append(copy.deepcopy(selected))
                    else:
                        selected["conclusion"] = mode
                    with self.subTest(lane=lane, name=name, mode=mode), self.assertRaises(ValueError):
                        self.accept_job(lane, changed)

    def test_native_job_refuses_any_active_or_duplicate_forbidden_step_and_wrong_attempt_source(self):
        for lane in ("apple", "android"):
            job = self.job(lane)
            _, skipped = MODULE.job_contract(lane, self.tag)
            for name in skipped:
                for mode in ("active", "duplicate", "missing"):
                    changed = copy.deepcopy(job)
                    selected = next(step for step in changed["steps"] if step["name"] == name)
                    if mode == "active":
                        selected["conclusion"] = "success"
                    elif mode == "duplicate":
                        changed["steps"].append(copy.deepcopy(selected))
                    else:
                        changed["steps"].remove(selected)
                    with self.subTest(lane=lane, name=name, mode=mode), self.assertRaises(ValueError):
                        self.accept_job(lane, changed)
            for key, value in (("head_sha", "b" * 40), ("run_attempt", 2), ("run_id", 6),
                               ("status", "in_progress"), ("conclusion", "failure")):
                with self.subTest(lane=lane, key=key), self.assertRaises(ValueError):
                    self.accept_job(lane, {**job, key: value})

    def test_native_android_evidence_has_exact_current_pin_without_legacy_source(self):
        evidence = self.evidence()
        MODULE.validate_android_evidence(evidence, {"runId": 5, "attempt": 1}, self.tag,
                                         self.source, "0.5.6", "281")
        for line in evidence:
            for mode in ("missing", "duplicate", "wrong"):
                changed = list(evidence)
                if mode == "missing":
                    changed.remove(line)
                elif mode == "duplicate":
                    changed.append(line)
                else:
                    changed[changed.index(line)] = line + "-wrong"
                with self.subTest(line=line.split(": ", 1)[0], mode=mode), self.assertRaises(ValueError):
                    MODULE.validate_android_evidence(changed, {"runId": 5, "attempt": 1}, self.tag,
                                                     self.source, "0.5.6", "281")
        for legacy in ("legacy Stremio source commit (not packaged): " + MODULE.STREMIO,
                       "legacy Stremio source commit: removed"):
            with self.subTest(legacy=legacy), self.assertRaises(ValueError):
                MODULE.validate_android_evidence(evidence + [legacy], {"runId": 5, "attempt": 1},
                                                 self.tag, self.source, "0.5.6", "281")

    def test_historical_android_evidence_still_requires_exact_legacy_source(self):
        for number in range(2, 7):
            tag = f"v0.5.6-beta.{number}"
            evidence = self.evidence(tag)
            MODULE.validate_android_evidence(evidence, {"runId": 5, "attempt": 1}, tag,
                                             self.source, "0.5.6", "281")
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                MODULE.validate_android_evidence(evidence[:-1], {"runId": 5, "attempt": 1}, tag,
                                                 self.source, "0.5.6", "281")


    def test_authenticated_handoff_records_the_same_native_or_historical_steps_it_verified(self):
        for lane in ("apple", "android"):
            for tag in (self.tag, "v0.5.6-beta.6"):
                with self.subTest(lane=lane, tag=tag), tempfile.TemporaryDirectory() as temporary:
                    work = Path(temporary)
                    archive = work / "fixture.zip"
                    with zipfile.ZipFile(archive, "w") as stream:
                        stream.writestr("wanted.json", "{}")
                    data = archive.read_bytes()
                    digest = MODULE.digest(archive)
                    workflow, job_name, artifact_name = MODULE.LANES[lane][:3]
                    job = self.job(lane, tag)
                    job["id"] = 9
                    upload = next(step for step in job["steps"] if step["name"] == MODULE.LANES[lane][4])
                    upload.update(started_at="2026-10-26T01:00:00Z", completed_at="2026-10-26T01:00:02Z")
                    repository = {"id": 1, "full_name": MODULE.REPO}
                    run = {"id": 5, "run_attempt": 1, "event": "workflow_dispatch", "head_sha": self.source,
                           "head_branch": MODULE.build_tag(tag), "path": ".github/workflows/" + workflow, "workflow_id": 7,
                           "status": "completed", "conclusion": "success", "repository": repository,
                           "head_repository": repository}
                    artifact = {"id": 8, "name": artifact_name, "expired": False, "size_in_bytes": len(data),
                                "digest": "sha256:" + digest, "created_at": "2026-10-26T01:00:01Z",
                                "workflow_run": {"id": 5, "head_sha": self.source, "head_branch": MODULE.build_tag(tag),
                                                 "repository_id": 1, "head_repository_id": 1}}
                    metadata = {"actions/runs/5": run,
                                "actions/workflows/" + workflow: {"id": 7, "path": ".github/workflows/" + workflow},
                                "actions/runs/5/attempts/1/jobs?per_page=100&page=1": {"jobs": [job], "total_count": 1},
                                "actions/artifacts/8": artifact}
                    log = (f"2026-10-26T01:00:00.100Z SHA256 digest of uploaded artifact is {digest}\n"
                           f"2026-10-26T01:00:01.100Z Artifact {artifact_name} successfully finalized. Artifact ID 8\n"
                           f"2026-10-26T01:00:02.100Z Artifact {artifact_name} has been successfully uploaded! Final size is {len(data)} bytes. Artifact ID is 8\n").encode()
                    downloads = {"actions/jobs/9/logs": log, "actions/artifacts/8/zip": data}
                    def download(endpoint, destination, limit):
                        payload = downloads[endpoint]
                        self.assertLessEqual(len(payload), limit)
                        destination.write_bytes(payload)
                    # Only API transport is synthetic. Real job/step/upload/ZIP proof and extraction run.
                    with mock.patch.object(MODULE, "api", side_effect=metadata.__getitem__), \
                            mock.patch.object(MODULE, "api_download", side_effect=download):
                        output, public = MODULE.authenticate_build(lane, {"runId": 5, "attempt": 1, "artifactId": 8},
                                                                   tag, self.source, {"wanted.json"}, work)
                    self.assertEqual((output / "wanted.json").read_text(), "{}")
                    self.assertEqual(public["requiredSuccessfulSteps"], list(MODULE.job_contract(lane, tag)[0]))

    def test_android_inspection_returns_exact_tag_engine_after_original_evidence_checks(self):
        for tag in (self.tag, "v0.5.6-beta.6"):
            with self.subTest(tag=tag), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                _, _, names = MODULE.file_matrix(tag, "0.5.6")
                for name in names:
                    prefix = "base/" if name.endswith(".aab") else ""
                    with zipfile.ZipFile(directory / name, "w") as stream:
                        for abi in ("arm64-v8a", "armeabi-v7a", "x86_64"):
                            stream.writestr(f"{prefix}lib/{abi}/libvortx_ffi.so", b"fixture-not-native-code")
                sums = "".join(MODULE.digest(directory / name) + "  " + name + "\n" for name in sorted(names))
                (directory / "SHA256SUMS-android.txt").write_text(sums)
                (directory / "SIGNING_PROVENANCE.txt").write_text("\n".join(self.evidence(tag)) + "\n")
                bundletool = directory / "fixture.jar"
                bundletool.write_bytes(b"fixture-not-a-tool")
                # These fixtures cover the actual metadata return path, not signer/native validity.
                # Real signer/version tools are explicitly not executed; production gates stay unchanged.
                with mock.patch.object(MODULE, "BUNDLETOOL_SHA", MODULE.digest(bundletool)), \
                        mock.patch.object(MODULE.subprocess, "run") as package_tools:
                    records, evidence = MODULE.inspect_android(directory, {"runId": 5, "attempt": 1}, tag,
                                                               self.source, "0.5.6", "281", directory, bundletool)
                self.assertEqual(len(records), 3)
                self.assertEqual(evidence["engineSourceCommit"], MODULE.expected_engine(tag))
                self.assertEqual(package_tools.call_count, 2)
                self.assertEqual([call.args[0][1].split("/")[-1] for call in package_tools.call_args_list],
                                 ["verify-android-release-signing.sh", "verify-android-release-version.sh"])
                for call in package_tools.call_args_list:
                    self.assertIs(call.kwargs["check"], True)


class NativeBeta11Contract(NativeBeta7Contract):
    """Every beta 7 native check, rerun under beta 11's tag, six Apple pairs and candidate build tag."""
    tag = "v0.5.6-beta.11"
    build_tag = "v0.5.6-beta.11-candidate.1"
    native_targets = NativeBeta7Contract.native_targets + ("VortXAetherKit",)

    def evidence(self, tag=None):
        # The Android lane records the tag it was dispatched at, which for beta 11 is the candidate tag.
        tag = tag or self.tag
        lines = super().evidence(tag)
        if tag == self.tag:
            lines[0] = "release tag: " + self.build_tag
        return lines

    def test_current_native_project_no_longer_satisfies_the_immutable_beta7_contract(self):
        pass  # Covered once by NativeBeta7Contract.

    def test_historical_six_pair_and_job_contracts_remain_required(self):
        pass  # Covered once by NativeBeta7Contract with the five beta 7 targets.

    def test_frozen_native_project_uses_all_six_exact_versioned_targets(self):
        project = frozen_file(self, self.tag, FROZEN_SOURCES[self.tag], "app/project.yml")
        gradle = frozen_file(self, self.tag, FROZEN_SOURCES[self.tag], "android/app/build.gradle.kts")
        builds = re.findall(r'^\s*CURRENT_PROJECT_VERSION:\s*"?([0-9]+)"?\s*$', project, re.M)
        self.assertEqual(MODULE.source_versions(project, gradle, "0.5.6", self.tag), builds[0])
        self.assertEqual(len(builds), 6)

    def test_builds_bind_to_the_candidate_tag_and_the_beta7_engine(self):
        self.assertEqual(MODULE.build_tag(self.tag), self.build_tag)
        for tag in ("v0.5.6-beta.7", "v0.5.6-beta.6", "v0.5.6-beta.16"):
            self.assertEqual(MODULE.build_tag(tag), tag)
        self.assertEqual(MODULE.expected_engine(self.tag), MODULE.NATIVE_BETA7_ENGINE)
        for tag in ("v0.5.6-beta.8", "v0.5.6-beta.9", "v0.5.6-beta.10", "v0.5.6-beta.16", self.build_tag):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                MODULE.expected_engine(tag)
        for lane in ("apple", "android"):
            self.assertEqual(MODULE.job_contract(lane, self.tag), MODULE.job_contract(lane, NativeBeta7Contract.tag))

    def test_dispatch_receipt_must_name_the_candidate_tag(self):
        pointer = {"runId": 5, "attempt": 1}
        receipt = {"schemaVersion": 1, "event": "workflow_dispatch", "ref": "refs/tags/" + self.build_tag,
                   "sourceCommit": self.source, "workflowCommit": self.source, "runId": 5, "attempt": 1,
                   "inputs": MODULE.APPLE_INPUTS}
        MODULE.validate_dispatch(receipt, pointer, self.tag, self.source)
        with self.assertRaises(ValueError):
            MODULE.validate_dispatch({**receipt, "ref": "refs/tags/" + self.tag}, pointer, self.tag, self.source)

    def test_android_evidence_from_the_release_tag_itself_is_refused(self):
        evidence = self.evidence()
        evidence[0] = "release tag: " + self.tag
        with self.assertRaises(ValueError):
            MODULE.validate_android_evidence(evidence, {"runId": 5, "attempt": 1}, self.tag, self.source, "0.5.6", "281")


class NativeBeta12Contract(unittest.TestCase):
    tag = "v0.5.6-beta.12"
    candidate = "v0.5.6-beta.12-candidate.3"
    build = "283"
    preflight_mode = "beta12-candidate-preflight"
    rejected_candidates = ("1", "2")
    source = "a" * 40
    pointer = {"runId": 5, "attempt": 1, "artifactId": 8}

    def test_only_exact_protected_tag_candidate_and_build_are_admitted(self):
        self.assertEqual(MODULE.build_tag(self.tag), self.candidate)
        self.assertEqual(MODULE.expected_engine(self.tag), "2ea2e0f27dd2e53b7b28228435ca35a70f92831f")
        self.assertEqual(MODULE.source_versions(NativeBeta11Contract.project(build=self.build),
            NativeBeta11Contract.gradle(build=self.build), "0.5.6", self.tag), self.build)
        with self.assertRaisesRegex(ValueError, "exact cross-platform build"):
            MODULE.source_versions(NativeBeta11Contract.project(build="282"),
                NativeBeta11Contract.gradle(build="282"), "0.5.6", self.tag)
        for tag in (self.candidate, "v0.5.6-beta.16",
                    *(self.tag + "-candidate." + suffix for suffix in self.rejected_candidates)):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                MODULE.expected_engine(tag)

    def test_candidate_requires_all_native_gates_and_skips_android_draft_write(self):
        apple, _ = MODULE.job_contract("apple", self.tag)
        android, skipped = MODULE.job_contract("android", self.tag)
        for name in (MODULE.BETA12_LIVE_ABI, MODULE.BETA12_APPLE_GATE, MODULE.BETA12_APPLE_EVIDENCE,
                     MODULE.BETA12_AETHER_RESOLVE, MODULE.BETA12_AETHER_VERIFY, MODULE.BETA12_AETHER_EVIDENCE):
            self.assertIn(name, apple)
        self.assertIn(MODULE.BETA12_ANDROID_GATE, android)
        self.assertIn(MODULE.BETA12_ANDROID_EVIDENCE, android)
        self.assertIn(MODULE.ANDROID_DRAFT_STEP, skipped)
        self.assertNotIn(MODULE.ANDROID_DRAFT_STEP, android)
        historical, _ = MODULE.job_contract("android", NativeBeta11Contract.tag)
        self.assertIn(MODULE.ANDROID_DRAFT_STEP, historical)
        original = NativeBeta7Contract.job(self, "android", self.tag)
        MODULE.successful_job([original], "android", 5, 1, self.source, self.tag)
        draft = next(step for step in original["steps"] if step["name"] == MODULE.ANDROID_DRAFT_STEP)
        draft["conclusion"] = "success"
        with self.assertRaisesRegex(ValueError, "forbidden publication"):
            MODULE.successful_job([original], "android", 5, 1, self.source, self.tag)

    def test_preflight_ref_absence_and_receipt_are_distinct_from_a_release(self):
        with mock.patch.object(MODULE, "api", return_value=[{"ref": "refs/tags/" + self.candidate}]):
            MODULE.require_uncreated_protected_tag(self.tag)
        with mock.patch.object(MODULE, "api", return_value=[{"ref": "refs/tags/" + self.tag}]):
            with self.assertRaisesRegex(ValueError, "already exists"):
                MODULE.require_uncreated_protected_tag(self.tag)
        proof = {"tag": self.tag, "sourceCommit": self.source, "builds": {"apple": self.pointer}}
        self.assertEqual(MODULE.candidate_receipt(proof)["mode"], self.preflight_mode)
        self.assertEqual(MODULE.candidate_receipt(proof), MODULE.candidate_receipt({**proof, "releaseId": 17}))
        self.assertNotEqual(MODULE.candidate_receipt(proof), MODULE.candidate_receipt({**proof, "sourceCommit": "b" * 40}))

    def test_aether_sidecar_binds_every_original_native_receipt(self):
        identity = {"schemaVersion": 1, "sourceCommit": self.source, "workflowCommit": self.source,
                    "ref": "refs/tags/" + self.candidate, "runId": 5, "attempt": 1}
        lock = "1" * 64
        raw_resolution = MODULE.canonical({**identity, "packageResolvedSha256": lock, "packages": MODULE.BETA12_AETHER_PACKAGES})
        contents = {"aether-resolved.json": raw_resolution}
        with tempfile.TemporaryDirectory() as temporary:
            handoff = Path(temporary)
            for key, (platform, variant) in MODULE.BETA12_AETHER_APPS.items():
                prefix = "Contents/Frameworks/" if key == "macos" else "Frameworks/"
                binaries = {name: {"path": prefix + name + ".framework/" + name, "architectures": ["arm64"],
                                   "rawSha256": "2" * 64, "normalizedSha256": "3" * 64}
                            for name in MODULE.BETA12_AETHER_BINARIES}
                native = MODULE.canonical({"bundlePayload": {item["path"]: {"sha256": item["normalizedSha256"]}
                                                            for item in binaries.values()}})
                (handoff / f"native-{key}.json").write_bytes(native)
                contents[f"aether-{key}.json"] = MODULE.canonical({**identity, "key": key, "architecture": "arm64",
                    "resolutionReceiptSha256": hashlib.sha256(raw_resolution).hexdigest(), "packageResolvedSha256": lock,
                    "nativeAppReceiptSha256": hashlib.sha256(native).hexdigest(), "aetherLinkMapSha256": "4" * 64,
                    "provider": {"platform": platform, "variant": variant, "libraryIdentifier": "fixture-arm64",
                                 "upstreamSha256": "5" * 64, "processedSha256": "6" * 64, "arm64Sha256": "7" * 64},
                    "binaries": binaries})
            proof = MODULE.protected_aether_gate(contents, self.pointer, self.tag, self.source, handoff)
            self.assertEqual(set(proof["apps"]), set(MODULE.BETA12_AETHER_APPS))
            wrong_ref = MODULE.canonical({**json.loads(raw_resolution), "ref": "refs/tags/" + self.tag})
            with self.assertRaisesRegex(ValueError, "resolution source or pins"):
                MODULE.protected_aether_gate({**contents, "aether-resolved.json": wrong_ref},
                                             self.pointer, self.tag, self.source, handoff)
            changed = json.loads(contents["aether-tvos-lite.json"])
            changed["binaries"]["VortXAetherKit"]["normalizedSha256"] = "8" * 64
            with self.assertRaisesRegex(ValueError, "normalized bytes"):
                MODULE.protected_aether_gate({**contents, "aether-tvos-lite.json": MODULE.canonical(changed)},
                                             self.pointer, self.tag, self.source, handoff)


class NativeBeta13Contract(NativeBeta12Contract):
    tag = "v0.5.6-beta.13"
    candidate = "v0.5.6-beta.13-candidate.1"
    build = "285"
    preflight_mode = "beta13-candidate-preflight"
    rejected_candidates = ("2", "9")

    def test_beta13_artifact_only_guard_is_part_of_the_original_apple_job(self):
        required, _ = MODULE.job_contract("apple", self.tag)
        historical, _ = MODULE.job_contract("apple", NativeBeta12Contract.tag)
        guard = "Verify protected Beta 13 artifact-only dispatch"
        self.assertIn(guard, required)
        self.assertNotIn(guard, historical)
        original = NativeBeta7Contract.job(self, "apple", self.tag)
        MODULE.successful_job([original], "apple", 5, 1, self.source, self.tag)
        original["steps"] = [step for step in original["steps"] if step["name"] != guard]
        with self.assertRaisesRegex(ValueError, guard):
            MODULE.successful_job([original], "apple", 5, 1, self.source, self.tag)

    def test_beta13_requires_focused_android_backup_cas_step(self):
        guard = MODULE.BETA13_ANDROID_BACKUP_CAS
        historical, _ = MODULE.job_contract("android", NativeBeta12Contract.tag)
        self.assertNotIn(guard, historical)
        original = NativeBeta7Contract.job(self, "android", self.tag)
        MODULE.successful_job([original], "android", 5, 1, self.source, self.tag)
        original["steps"] = [step for step in original["steps"] if step["name"] != guard]
        with self.assertRaisesRegex(ValueError, guard):
            MODULE.successful_job([original], "android", 5, 1, self.source, self.tag)

    def test_dispatch_receipt_rejects_final_previous_and_unapproved_candidate_refs(self):
        receipt = {"schemaVersion": 1, "event": "workflow_dispatch", "ref": "refs/tags/" + self.candidate,
                   "sourceCommit": self.source, "workflowCommit": self.source, "runId": 5, "attempt": 1,
                   "inputs": MODULE.APPLE_INPUTS}
        MODULE.validate_dispatch(receipt, self.pointer, self.tag, self.source)
        for tag in (self.tag, NativeBeta12Contract.candidate, self.tag + "-candidate.2"):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                MODULE.validate_dispatch({**receipt, "ref": "refs/tags/" + tag}, self.pointer, self.tag, self.source)


class NativeBeta14Contract(NativeBeta12Contract):
    tag = "v0.5.6-beta.14"
    candidate = "v0.5.6-beta.14-candidate.2"
    build = "293"
    preflight_mode = "beta14-candidate-preflight"
    rejected_candidates = ("1", "9")

    def test_beta14_requires_both_the_artifact_only_guard_and_android_regression_gate(self):
        for lane, guard in (("apple", "Verify protected Beta 14 artifact-only dispatch"),
                            ("android", MODULE.BETA14_ANDROID_REGRESSIONS)):
            historical, _ = MODULE.job_contract(lane, NativeBeta13Contract.tag)
            self.assertNotIn(guard, historical)
            original = NativeBeta7Contract.job(self, lane, self.tag)
            MODULE.successful_job([original], lane, 5, 1, self.source, self.tag)
            original["steps"] = [step for step in original["steps"] if step["name"] != guard]
            with self.assertRaisesRegex(ValueError, guard):
                MODULE.successful_job([original], lane, 5, 1, self.source, self.tag)


    def test_aether_evidence_accepts_the_same_exact_candidates_as_packaging(self):
        release_script = Path(__file__).resolve().parents[1] / "verify-protected-apple-aether.py"
        spec = importlib.util.spec_from_file_location("protected_apple_aether", release_script)
        verifier = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(verifier)
        env = {
            "BUILD_SOURCE_SHA": self.source, "GITHUB_SHA": self.source,
            "GITHUB_REF": "refs/tags/" + MODULE.build_tag(self.tag),
            "GITHUB_RUN_ID": "5", "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REPOSITORY": "VortXTV/VortX",
        }
        for tag in (self.tag, MODULE.NATIVE_BETA15_TAG):
            candidate = MODULE.build_tag(tag)
            env["GITHUB_REF"] = "refs/tags/" + candidate
            with self.subTest(tag=tag), mock.patch.dict(os.environ, env, clear=True), \
                    mock.patch.object(verifier, "run", return_value=self.source):
                identity = verifier.identity()
                self.assertEqual(identity["ref"], "refs/tags/" + candidate)
                self.assertEqual(identity["sourceCommit"], self.source)
                for ref in (tag, tag + "-candidate.1", tag + "-candidate.5", tag + "-candidate.9"):
                    with mock.patch.dict(os.environ, {"GITHUB_REF": "refs/tags/" + ref}):
                        with self.assertRaisesRegex(ValueError, "exact candidate"):
                            verifier.identity()
                with mock.patch.dict(os.environ, {"GITHUB_SHA": "b" * 40}):
                    with self.assertRaisesRegex(ValueError, "exact candidate"):
                        verifier.identity()

    def test_regression_receipt_requires_every_suite_and_matching_total(self):
        beginning = "2026-11-15T00:00:00Z"
        ending = "2026-11-15T00:00:02Z"
        marker_time = "2026-11-15T00:00:01Z"
        step = {"started_at": beginning, "completed_at": ending}
        hashes = "d" * 64
        for tag, suites in ((self.tag, MODULE.BETA14_ANDROID_SUITES),
                            (MODULE.NATIVE_BETA15_TAG, MODULE.BETA15_ANDROID_SUITES)):
            rows = [f"{marker_time} Verified protected Android regression: {suite} (2 cases); XML SHA256 {hashes}"
                    for suite in suites]
            total = f"{marker_time} Verified protected Android account setup and release regressions: {2 * len(suites)} cases"
            with self.subTest(tag=tag), tempfile.TemporaryDirectory() as temporary:
                log = Path(temporary) / "android.log"
                log.write_text("\n".join([*rows, total]) + "\n")
                self.assertEqual(MODULE.android_regression_proof(log, step, tag)["suites"],
                                 {name: {"cases": 2, "xmlSha256": hashes} for name in suites})
                for modified in ([*rows[:-1], total], [*rows, rows[0], total],
                                 [*rows, total.replace(f": {2 * len(suites)} cases", ": 1 cases")]):
                    log.write_text("\n".join(modified) + "\n")
                    with self.assertRaisesRegex(ValueError, "log marker"):
                        MODULE.android_regression_proof(log, step, tag)


class NativeBeta15Contract(NativeBeta12Contract):
    tag = "v0.5.6-beta.15"
    candidate = "v0.5.6-beta.15-candidate.6"
    build = "301"
    preflight_mode = "beta15-candidate-preflight"

    def test_exact_frozen_project_build(self):
        project = frozen_file(self, self.candidate, FROZEN_SOURCES[self.candidate], "app/project.yml")
        gradle = frozen_file(self, self.candidate, FROZEN_SOURCES[self.candidate], "android/app/build.gradle.kts")
        self.assertEqual(MODULE.source_versions(project, gradle, "0.5.6", self.tag), self.build)

    def test_previous_beta15_candidate_cannot_supply_either_original_build(self):
        receipt = {"schemaVersion": 1, "event": "workflow_dispatch", "ref": "refs/tags/" + self.candidate,
                   "sourceCommit": self.source, "workflowCommit": self.source, "runId": 5, "attempt": 1,
                   "inputs": MODULE.APPLE_INPUTS}
        MODULE.validate_dispatch(receipt, self.pointer, self.tag, self.source)
        evidence = [f"{name}: {value}" for name, value in (
            ("release tag", self.candidate), ("release tag commit", self.source), ("source commit", self.source),
            ("native engine source commit", MODULE.expected_engine(self.tag)),
            ("native engine Cargo features", "jni,server,resource-host"),
            ("workflow run", "https://github.com/VortXTV/VortX/actions/runs/5"), ("workflow run attempt", "1"),
            ("Android versionCode", self.build), ("Android versionName", "0.5.6"),
        )]
        MODULE.validate_android_evidence(evidence, self.pointer, self.tag, self.source, "0.5.6", self.build)
        previous_candidates = (
            ("1", "296", "b" * 40), ("2", "297", "c" * 40), ("3", "298", "d" * 40), ("4", "299", "e" * 40),
            ("5", "300", "f" * 40),
        )
        for previous, previous_build, previous_source in previous_candidates:
            previous_tag = f"{self.tag}-candidate.{previous}"
            with self.subTest(previous_tag=previous_tag):
                for changed in ({"ref": "refs/tags/" + previous_tag},
                                {"sourceCommit": previous_source, "workflowCommit": previous_source}):
                    with self.assertRaisesRegex(ValueError, "original typed Apple dispatch inputs"):
                        MODULE.validate_dispatch({**receipt, **changed}, self.pointer, self.tag, self.source)
                for label, value in (("release tag", previous_tag), ("source commit", previous_source),
                                     ("Android versionCode", previous_build)):
                    changed = [f"{label}: {value}" if line.startswith(label + ": ") else line for line in evidence]
                    with self.assertRaisesRegex(ValueError, f"original Android evidence identity differs: {label}"):
                        MODULE.validate_android_evidence(changed, self.pointer, self.tag, self.source, "0.5.6", self.build)
                with self.assertRaisesRegex(ValueError, "exact cross-platform build"):
                    MODULE.source_versions(NativeBeta11Contract.project(build=previous_build),
                                           NativeBeta11Contract.gradle(build=previous_build), "0.5.6", self.tag)

    def test_update_playback_and_recovery_gates_cannot_be_skipped(self):
        for lane, gate in (("apple", "Verify protected Beta 15 artifact-only dispatch"),
                           ("apple", "Verify protected Apple legacy archive recovery"),
                           ("apple", MODULE.BETA15_APPLE_UPDATE), ("apple", MODULE.BETA15_APPLE_TRAILER),
                           ("apple", MODULE.BETA15_APPLE_SHORT_HISTORY), ("apple", MODULE.BETA12_LIVE_ABI),
                           ("android", MODULE.BETA13_ANDROID_BACKUP_CAS),
                           ("android", MODULE.BETA14_ANDROID_REGRESSIONS)):
            with self.subTest(lane=lane, gate=gate):
                original = NativeBeta7Contract.job(self, lane, self.tag)
                MODULE.successful_job([original], lane, 5, 1, self.source, self.tag)
                original["steps"] = [step for step in original["steps"] if step["name"] != gate]
                with self.assertRaisesRegex(ValueError, gate):
                    MODULE.successful_job([original], lane, 5, 1, self.source, self.tag)

    def test_host_preference_marker_binds_to_live_abi_step_and_source(self):
        self.assertTrue({
            "app/SourcesShared/VortxNativeHostPreferences.swift", "app/Tests/VortxNativeProfileEditHostTests.swift",
            "scripts/test-native-cutover-live-abi.sh", "app/Tests/VortxNativeLiveABITests.swift",
        } <= set(MODULE.BETA12_TOOLS + MODULE.BETA15_APPLE_TOOLS))
        ordered = (
            "Show toolchain", MODULE.BETA15_APPLE_UPDATE, MODULE.BETA15_APPLE_TRAILER,
            MODULE.BETA15_APPLE_SHORT_HISTORY, "Verify complete native engine ABI", MODULE.BETA12_LIVE_ABI,
            MODULE.BETA12_APPLE_GATE, MODULE.BETA12_APPLE_EVIDENCE,
            "Capture exact native SDK and player inputs before app compilation", "Build tvOS (Full)",
        )
        def stamp(second):
            return f"2026-11-16T00:00:{second:02d}Z"

        steps = [{"name": name, "number": index + 1, "started_at": stamp(3 * index),
                  "completed_at": stamp(3 * index + 2)} for index, name in enumerate(ordered)]
        job = {"steps": steps}
        moments = {name: stamp(3 * index + 1) for index, name in enumerate(ordered)}
        live_abi = moments[MODULE.BETA12_LIVE_ABI]
        marker = f"{live_abi} {MODULE.BETA15_APPLE_HOST_PREFS_MARKER}"
        standalone_markers = [
            f"{moments[MODULE.BETA15_APPLE_UPDATE]} {MODULE.BETA15_APPLE_UPDATE_MARKER}",
            f"{moments[MODULE.BETA15_APPLE_TRAILER]} {MODULE.BETA15_APPLE_TRAILER_MARKER}",
            f"{moments[MODULE.BETA15_APPLE_SHORT_HISTORY]} {MODULE.BETA15_APPLE_SHORT_HISTORY_MARKER}1 checks passed",
            f"{moments[MODULE.BETA15_APPLE_SHORT_HISTORY]} {MODULE.BETA15_APPLE_WATCHED_CALLSITE_MARKER}",
            f"{live_abi} app/Tests/VortxNativeLiveABITests.swift: OK",
            f"{live_abi} Verified unchanged library {'a' * 64}",
            f"{live_abi} Verified unchanged header {'b' * 64}",
        ]
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(MODULE, "protected_gate_zip", return_value=({}, {})), \
                mock.patch.object(MODULE, "protected_apple_gate", return_value={}):
            work = Path(directory)
            log = work / "apple.log"
            log.write_text("\n".join([*standalone_markers, marker]) + "\n")
            MODULE.protected_gate_proof("apple", self.pointer, self.tag, self.source, 1, job, log, work)
            for host_markers in ([], [marker, marker], [
                marker.replace(live_abi, moments[MODULE.BETA15_APPLE_SHORT_HISTORY]),
            ], [marker + " unexpectedly"]):
                with self.subTest(host_markers=host_markers):
                    log.write_text("\n".join([*standalone_markers, *host_markers]) + "\n")
                    with self.assertRaisesRegex(ValueError, "log marker"):
                        MODULE.protected_gate_proof("apple", self.pointer, self.tag, self.source, 1, job, log, work)


class NativeBeta058Contract(NativeBeta12Contract):
    """0.5.8 Beta 1: new engine pin, Build 303, AetherEngine 7.53.0 and the eleven class hosted JNI roster.

    Candidate 1 was cancelled and candidate 2 failed the tvOS smoke build. Candidate 3 retains Build 303.
    """
    tag = "v0.5.8-beta.1"
    dispatch_step = "Verify protected Beta 1 artifact-only dispatch"
    candidate = "v0.5.8-beta.1-candidate.3"
    apple_candidate = candidate
    alternates = ()
    unreviewed = "v0.5.8-beta.1-candidate.4"
    aether_graph = MODULE.BETA058_AETHER_PACKAGES
    prior = {
        "v0.5.8-beta.1-candidate.1": "7b7d2a1211afb30351f049ed2e6190a47c284b1c",
        "v0.5.8-beta.1-candidate.2": "0a8fa15b1008bf7f3b5a3b658e54a7b09b40debe",
    }
    frozen_source = "b9a01645ee341035e2e0c798d60234ac924b6ccb"
    build = "303"
    version = "0.5.8"
    engine = "4ad78b652dfa09bc2c4c0f3d6f6cb6bc6e4d87ac"
    jni_totals = (116, 61)
    preflight_mode = "beta058-1-candidate-preflight"
    rejected_candidates = ("1", "2", "4", "9")

    @classmethod
    def project(cls, build=None, version=None):
        return "name: VortX\ntargets:\n" + "".join(
            f'  {name}:\n    settings:\n      base:\n        MARKETING_VERSION: "{version or cls.version}"\n'
            f'        CURRENT_PROJECT_VERSION: "{build or cls.build}"\n' for name in NativeBeta11Contract.native_targets)

    @classmethod
    def gradle(cls, build=None, version=None):
        return f'versionName = "{version or cls.version}"\nversionCode = {build or cls.build}\n'

    def test_only_exact_protected_tag_candidate_and_build_are_admitted(self):
        self.assertEqual(MODULE.build_tag(self.tag), self.candidate)
        self.assertEqual(MODULE.expected_engine(self.tag), self.engine)
        self.assertEqual(MODULE.NATIVE_058_BETA1_ENGINE, NativeBeta058Contract.engine)
        self.assertNotEqual(MODULE.NATIVE_058_BETA1_ENGINE, MODULE.NATIVE_058_BETA2_ENGINE)
        self.assertEqual(MODULE.tag_version(self.tag), self.version)
        self.assertEqual(MODULE.PROTECTED_RELEASES[self.tag], (self.candidate, self.build, self.preflight_mode))
        self.assertEqual(MODULE.source_versions(self.project(), self.gradle(), self.version, self.tag), self.build)
        for build, version, message in ((str(int(self.build) - 1), None, "exact cross-platform build"),
                                        (str(int(self.build) + 1), None, "exact cross-platform build"),
                                        (None, "0.5.7", "source version differs|must agree")):
            with self.subTest(build=build, version=version), self.assertRaisesRegex(ValueError, message):
                MODULE.source_versions(self.project(build, version), self.gradle(build, version), version or self.version, self.tag)
        for tag in (self.candidate, "v0.5.8-beta.3", "v0.5.8-beta.3-candidate.1", "v0.5.8", "v0.5.9-beta.1",
                    *(self.tag + "-candidate." + suffix for suffix in self.rejected_candidates)):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                MODULE.expected_engine(tag)
        # Published betas keep authenticating against the engine they were built from.
        for tag in (NativeBeta7Contract.tag, NativeBeta11Contract.tag, NativeBeta12Contract.tag, NativeBeta15Contract.tag):
            self.assertEqual(MODULE.expected_engine(tag), MODULE.NATIVE_BETA7_ENGINE)
        self.assertNotEqual(MODULE.NATIVE_BETA7_ENGINE, self.engine)

    def frozen_android_source(self, path):
        return frozen_file(self, self.candidate, self.frozen_source, path)

    def test_release_tree_carries_exact_build_on_every_pair(self):
        # Build 306 used different candidates for Apple and Android.
        project = frozen_file(self, self.apple_candidate, FROZEN_SOURCES[self.apple_candidate], "app/project.yml")
        gradle = self.frozen_android_source("android/app/build.gradle.kts")
        self.assertEqual(MODULE.source_versions(project, gradle, self.version, self.tag), self.build)
        self.assertEqual(len(MODULE.NATIVE_TAG_TARGETS[self.tag]), 6)

    def rejected_apple_refs(self):
        return ({self.tag, *self.prior, self.candidate, self.unreviewed, NativeBeta15Contract.candidate}
                - {self.apple_candidate})

    def test_dispatch_and_android_evidence_bind_only_the_exact_candidate(self):
        receipt = {"schemaVersion": 1, "event": "workflow_dispatch", "ref": "refs/tags/" + self.apple_candidate,
                   "sourceCommit": self.source, "workflowCommit": self.source, "runId": 5, "attempt": 1,
                   "inputs": MODULE.APPLE_INPUTS}
        MODULE.validate_dispatch(receipt, self.pointer, self.tag, self.source)
        for ref in self.rejected_apple_refs():
            with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "original typed Apple dispatch inputs"):
                MODULE.validate_dispatch({**receipt, "ref": "refs/tags/" + ref}, self.pointer, self.tag, self.source)
        evidence = [f"{name}: {value}" for name, value in (
            ("release tag", self.candidate), ("release tag commit", self.source), ("source commit", self.source),
            ("native engine source commit", self.engine), ("native engine Cargo features", "jni,server,resource-host"),
            ("workflow run", "https://github.com/VortXTV/VortX/actions/runs/5"), ("workflow run attempt", "1"),
            ("Android versionCode", self.build), ("Android versionName", self.version),
        )]
        MODULE.validate_android_evidence(evidence, self.pointer, self.tag, self.source, self.version, self.build)
        for label, value in (*(("release tag", ref) for ref in self.prior), ("release tag", self.unreviewed),
                             ("release tag", self.tag),
                             ("native engine source commit", MODULE.NATIVE_BETA7_ENGINE), ("Android versionCode", str(int(self.build) - 1))):
            changed = [f"{label}: {value}" if line.startswith(label + ": ") else line for line in evidence]
            with self.subTest(label=label, value=value), \
                    self.assertRaisesRegex(ValueError, f"original Android evidence identity differs: {label}"):
                MODULE.validate_android_evidence(changed, self.pointer, self.tag, self.source, self.version, self.build)

    def test_every_required_and_forbidden_step_exists_once_in_the_actual_workflows(self):
        root = Path(__file__).resolve().parents[2]
        for lane in ("apple", "android"):
            workflow, job = MODULE.LANES[lane][:2]
            text = (root / ".github/workflows" / workflow).read_text()
            section = re.split(r'\n  [A-Za-z0-9_-]+:\n', text.split("  " + job + ":\n", 1)[1], maxsplit=1)[0]
            names = re.findall(r'^      - name: (.+)$', section, re.M)
            required, skipped = MODULE.job_contract(lane, self.tag)
            for name in required + skipped:
                with self.subTest(lane=lane, name=name):
                    self.assertEqual(names.count(name), 1)
        apple, _ = MODULE.job_contract("apple", self.tag)
        android, android_skipped = MODULE.job_contract("android", self.tag)
        for name in (self.dispatch_step, "Verify protected Apple legacy archive recovery",
                     MODULE.BETA15_APPLE_UPDATE, MODULE.BETA15_APPLE_TRAILER, MODULE.BETA15_APPLE_SHORT_HISTORY,
                     MODULE.BETA12_AETHER_RESOLVE, MODULE.BETA12_AETHER_VERIFY, MODULE.BETA12_AETHER_EVIDENCE):
            self.assertIn(name, apple)
        self.assertIn(MODULE.BETA13_ANDROID_BACKUP_CAS, android)
        self.assertIn(MODULE.BETA14_ANDROID_REGRESSIONS, android)
        self.assertIn(MODULE.ANDROID_DRAFT_STEP, android_skipped)
        self.assertNotIn("Verify protected Beta 15 artifact-only dispatch", apple)

    def test_protected_gates_run_for_the_exact_candidate_in_the_actual_workflows(self):
        root = Path(__file__).resolve().parents[2]
        def step(workflow, name):
            text = (root / ".github/workflows" / workflow).read_text()
            start = text.index(f"      - name: {name}\n")
            end = text.find("\n      - ", start + 1)
            return text[start:end]
        for candidate in (self.candidate, *self.alternates):
            with self.subTest(candidate=candidate):
                self.assert_protected_gates(step, root, candidate)

    def assert_protected_gates(self, step, root, candidate):
        ref = "refs/tags/" + candidate
        for name in ("Verify protected Apple legacy archive recovery", MODULE.BETA15_APPLE_UPDATE,
                     MODULE.BETA15_APPLE_TRAILER, MODULE.BETA15_APPLE_SHORT_HISTORY):
            with self.subTest(name=name):
                self.assertEqual(step("release-tvos.yml", name).count(ref), 1)
        # The protected Aether steps run for the candidate through the resolve step's mode, which the verifier's
        # PACKAGES_BY_REF decides; none of them lists refs of its own.
        script = root / "scripts/verify-protected-apple-aether.py"
        spec = importlib.util.spec_from_file_location("protected_apple_aether_gates", script)
        verifier = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(verifier)
        self.assertIn(ref, verifier.PACKAGES_BY_REF)
        self.assertIn("\n        id: aether_release\n", step("release-tvos.yml", MODULE.BETA12_AETHER_RESOLVE))
        for name in (MODULE.BETA12_AETHER_VERIFY, MODULE.BETA12_AETHER_EVIDENCE,
                     "Final-sign macOS before native app acceptance"):
            with self.subTest(name=name):
                block = step("release-tvos.yml", name)
                self.assertIn("steps.aether_release.outputs.mode", block)
                self.assertNotIn("refs/tags/", block)
        dispatch = step("release-tvos.yml", self.dispatch_step)
        self.assertEqual(dispatch.count(f'test "$GITHUB_REF" = {ref}'), 1)
        self.assertIn(f"refs/tags/{self.tag}:*|*:{self.tag})", dispatch)
        binding = step("android-release.yml", "Bind the build to the requested release tag (fail closed)")
        self.assertEqual(binding.count(f"{ref}:{candidate}"), 1)
        self.assertEqual(step("android-release.yml", MODULE.BETA13_ANDROID_BACKUP_CAS).count(ref), 1)
        # The if-list, extended, JNI and TV suite conditions, plus the new host capabilities on Beta 2.
        capabilities = candidate in ("v0.5.8-beta.2-candidate.3", "v0.5.8-beta.2-candidate.4",
                                     "v0.5.8-beta.2-candidate.5", "v0.5.8-beta.2-candidate.6")
        self.assertEqual(step("android-release.yml", MODULE.BETA14_ANDROID_REGRESSIONS).count(ref),
                         5 if capabilities else 4)
        self.assertEqual(MODULE.BETA058_ANDROID_SUITES,
                         MODULE.BETA15_ANDROID_SUITES + ("com.vortx.android.player.PlayerTvExitContractTest",))
        draft = step("android-release.yml", MODULE.ANDROID_DRAFT_STEP)
        attach = (root / ".github/workflows/release-tvos.yml").read_text().split("\n  attach-release:\n", 1)[1]
        for guard in (draft, attach.split("\n    concurrency:", 1)[0]):
            self.assertIn(f"github.ref != 'refs/tags/{self.tag}' && inputs.release_tag != '{self.tag}'", guard)
            self.assertIn(f"!startsWith(github.ref, 'refs/tags/{self.tag}-candidate.')", guard)
            self.assertIn(f"!startsWith(inputs.release_tag, '{self.tag}-candidate.')", guard)

    def test_workflow_ref_guards_admit_this_candidate_and_reject_unreviewed_refs(self):
        # Each earlier tag runs its own workflow. Only the selected candidate can supply the final tag's evidence.
        # Exercise the real shell guards against future candidates and the final tag itself.
        root = Path(__file__).resolve().parents[2]
        source = self.source

        def block(workflow, name, pattern):
            text = (root / ".github/workflows" / workflow).read_text()
            start = text.index(f"      - name: {name}\n")
            body = text[start:text.find("\n      - ", start + 1)]
            match = re.search(pattern, body, re.M | re.S)
            self.assertIsNotNone(match, name)
            return textwrap.dedent(match.group(0))

        apple = block("release-tvos.yml", self.dispatch_step,
                      r'^ *test "\$GITHUB_EVENT_NAME" = workflow_dispatch .*?\|\| exit 1$')
        android = block("android-release.yml", "Bind the build to the requested release tag (fail closed)",
                        r'^( *)case "\$GITHUB_REF:\$RELEASE_TAG" in\n.*?^\1esac$')

        def admitted(script, ref, release_tag):
            env = {"PATH": os.environ["PATH"], "GITHUB_EVENT_NAME": "workflow_dispatch",
                   "GITHUB_REPOSITORY": "VortXTV/VortX", "GITHUB_REF": ref, "RELEASE_TAG": release_tag,
                   "BUILD_SOURCE_SHA": source, "GITHUB_SHA": source, "source_commit": source}
            return subprocess.run(["bash", "-c", "set -euo pipefail\n" + script], env=env,
                                  capture_output=True).returncode == 0

        current = "refs/tags/" + self.candidate
        self.assertTrue(admitted(apple, current, ""))
        self.assertTrue(admitted(android, current, self.candidate))
        for alternate in self.alternates:
            alternate_ref = "refs/tags/" + alternate
            self.assertTrue(admitted(apple, alternate_ref, ""))
            self.assertTrue(admitted(android, alternate_ref, alternate))
            self.assertFalse(admitted(apple, alternate_ref, alternate))
            self.assertFalse(admitted(android, alternate_ref, self.candidate))
            self.assertFalse(admitted(android, current, alternate))
        for tag in (self.unreviewed, self.tag + "-candidate.10", self.candidate + "x", self.tag):
            ref = "refs/tags/" + tag
            with self.subTest(ref=ref):
                self.assertFalse(admitted(apple, ref, ""))
                self.assertFalse(admitted(android, ref, tag))
        # The Apple candidate takes no release tag; the Android candidate must name exactly its own ref.
        self.assertFalse(admitted(apple, current, self.candidate))
        for release_tag in ("", *self.prior, self.tag, self.unreviewed):
            with self.subTest(release_tag=release_tag):
                self.assertFalse(admitted(android, current, release_tag))
        for previous in self.prior:
            self.assertFalse(admitted(android, "refs/tags/" + previous, self.candidate))

    def test_reject_other_candidates_for_each_platform_even_with_the_same_version(self):
        for ref, source in self.prior.items():
            with self.subTest(ref=ref):
                self.assert_previous_build_rejected(ref, source)

    def assert_previous_build_rejected(self, previous, previous_source):
        self.assertEqual(MODULE.build_tag(self.tag), self.candidate)
        receipt = {"schemaVersion": 1, "event": "workflow_dispatch", "ref": "refs/tags/" + self.apple_candidate,
                   "sourceCommit": self.source, "workflowCommit": self.source, "runId": 5, "attempt": 1,
                   "inputs": MODULE.APPLE_INPUTS}
        MODULE.validate_dispatch(receipt, self.pointer, self.tag, self.source)
        wrong_ref = self.candidate if previous == self.apple_candidate else previous
        for changed in ({"ref": "refs/tags/" + wrong_ref},
                        {"sourceCommit": previous_source, "workflowCommit": previous_source},
                        {"ref": "refs/tags/" + wrong_ref, "sourceCommit": previous_source,
                         "workflowCommit": previous_source}):
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, "original typed Apple dispatch inputs"):
                MODULE.validate_dispatch({**receipt, **changed}, self.pointer, self.tag, self.source)
        evidence = [f"{name}: {value}" for name, value in (
            ("release tag", self.candidate), ("release tag commit", self.source), ("source commit", self.source),
            ("native engine source commit", self.engine), ("native engine Cargo features", "jni,server,resource-host"),
            ("workflow run", "https://github.com/VortXTV/VortX/actions/runs/5"), ("workflow run attempt", "1"),
            ("Android versionCode", self.build), ("Android versionName", self.version),
        )]
        MODULE.validate_android_evidence(evidence, self.pointer, self.tag, self.source, self.version, self.build)
        for label, value in (("release tag", previous), ("release tag commit", previous_source),
                             ("source commit", previous_source)):
            changed = [f"{label}: {value}" if line.startswith(label + ": ") else line for line in evidence]
            with self.subTest(label=label), \
                    self.assertRaisesRegex(ValueError, f"original Android evidence identity differs: {label}"):
                MODULE.validate_android_evidence(changed, self.pointer, self.tag, self.source, self.version, self.build)
        # Aether must come from the original Apple candidate.
        contents, natives = self.aether_contents(self.aether_graph, {"libtruehd": "absent"}, self.tag)
        stale = {**json.loads(contents["aether-resolved.json"]), "ref": "refs/tags/" + wrong_ref}
        with tempfile.TemporaryDirectory() as temporary:
            for key, raw in natives.items():
                (Path(temporary) / f"native-{key}.json").write_bytes(raw)
            with self.assertRaisesRegex(ValueError, "resolution source or pins"):
                MODULE.protected_aether_gate({**contents, "aether-resolved.json": MODULE.canonical(stale)},
                                             self.pointer, self.tag, self.source, Path(temporary))

    def test_update_playback_and_recovery_gates_cannot_be_skipped(self):
        for lane, gate in (("apple", self.dispatch_step),
                           ("apple", "Verify protected Apple legacy archive recovery"),
                           ("apple", MODULE.BETA15_APPLE_UPDATE), ("apple", MODULE.BETA15_APPLE_TRAILER),
                           ("apple", MODULE.BETA15_APPLE_SHORT_HISTORY), ("apple", MODULE.BETA12_LIVE_ABI),
                           ("apple", MODULE.BETA12_AETHER_VERIFY), ("android", MODULE.BETA12_ANDROID_GATE),
                           ("android", MODULE.BETA13_ANDROID_BACKUP_CAS), ("android", MODULE.BETA14_ANDROID_REGRESSIONS)):
            with self.subTest(lane=lane, gate=gate):
                original = NativeBeta7Contract.job(self, lane, self.tag)
                MODULE.successful_job([original], lane, 5, 1, self.source, self.tag)
                original["steps"] = [step for step in original["steps"] if step["name"] != gate]
                with self.assertRaisesRegex(ValueError, gate):
                    MODULE.successful_job([original], lane, 5, 1, self.source, self.tag)

    def test_beta15_apple_tools_and_host_preference_marker_apply(self):
        self.assertIn(self.tag, MODULE.BETA15_APPLE_TAGS)
        NativeBeta15Contract.test_host_preference_marker_binds_to_live_abi_step_and_source(self)

    def test_hosted_jni_roster_is_per_tag(self):
        classes, subset, executed, real = MODULE.jni_tables(self.tag)
        self.assertEqual((len(classes), executed, real), (11, *self.jni_totals))
        mutations = 21 if self.tag == "v0.5.8-beta.2" else 18
        self.assertEqual(classes[MODULE.MUTATION_JNI_CLASS], mutations)
        self.assertEqual(subset[MODULE.MUTATION_JNI_CLASS], mutations)
        self.assertEqual(classes["com.vortx.android.sync.HouseholdOnlyBackupReconcileJniTest"], 6)
        self.assertEqual(classes["com.vortx.android.sync.AppleShapedBackupReconcileJniTest"], 3)
        self.assertEqual(subset["com.vortx.android.sync.NativeAccountSyncTest"], 13)
        for tag in (NativeBeta12Contract.tag, NativeBeta15Contract.tag):
            old_classes, _, old_executed, old_real = MODULE.jni_tables(tag)
            self.assertEqual((len(old_classes), old_executed, old_real), (9, 107, 52))

    def assert_hosted_jni_roster(self, source, classes, subset):
        script = source("scripts/test-android-native-sync-host.sh")
        body = script.split("python3 - <<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
        scope = {}
        exec(compile(re.sub(r"^assert (os\.environ|pathlib\.Path\(os\.environ).*$", "", body.split(
            "assert all(names <= expected", 1)[0], flags=re.M), "native-sync-host", "exec"), scope)
        gradle = source("android/native-sync-hosted.init.gradle")
        counts = re.findall(r'^ +"(com[.]vortx[.]android[.][^"]+)": ([0-9]+)L,', gradle, re.M)
        self.assertEqual(len(counts), len(classes))
        self.assertEqual({name: int(count) for name, count in counts}, classes)
        kotlin = source("android/app/src/test/kotlin/com/vortx/android/engine/NativeRepositoryMutationJniTest.kt")
        methods = [quoted or plain for quoted, plain in re.findall(
            r"@Test\s+fun\s+(?:`([^`]+)`|([A-Za-z_][A-Za-z_0-9]*))\s*\(", kotlin)]
        self.assertEqual(len(methods), len(re.findall(r"@Test\b", kotlin)))
        self.assertCountEqual(methods, scope["expected"][MODULE.MUTATION_JNI_CLASS])
        self.assertCountEqual(methods, scope["jni_required"][MODULE.MUTATION_JNI_CLASS])
        additions = MODULE.BETA058_2_MUTATION_CASES
        self.assertEqual(set(methods) & additions, additions if self.tag == "v0.5.8-beta.2" else set())
        self.assertEqual({name: len(cases) for name, cases in scope["expected"].items()}, classes)
        self.assertEqual({name: len(scope["jni_required"].get(name, ())) for name in classes},
                         {name: subset.get(name, 0) for name in classes})
        return scope["expected"], scope["jni_required"]

    def test_hosted_jni_roster_matches_the_release_host_script(self):
        classes, subset, _, _ = MODULE.jni_tables(self.tag)
        self.assert_hosted_jni_roster(self.frozen_android_source, classes, subset)

    @staticmethod
    def jni_contents(tag, source, classes, subset, engine, toolchain=None):
        if toolchain is None:
            toolchain = "nightly-2026-12-13" if tag == "v0.5.8-beta.2" else "nightly-2026-07-19"
        contents, names, hashes = {}, {}, {}
        for class_name, count in classes.items():
            case_names = [f"case {index}" for index in range(count)]
            if tag == "v0.5.8-beta.2" and class_name == MODULE.MUTATION_JNI_CLASS and count == 21:
                case_names[18:] = sorted(MODULE.BETA058_2_MUTATION_CASES)
            cases = "".join(f'<testcase name="{name}" classname="{class_name}" time="0"/>' for name in case_names)
            raw = (f'<?xml version="1.0" encoding="UTF-8"?><testsuite name="{class_name}" tests="{count}" '
                   f'skipped="0" failures="0" errors="0">{cases}</testsuite>').encode()
            contents[f"test-results/testPlayDebugUnitTest/TEST-{class_name}.xml"] = raw
            hashes[f"TEST-{class_name}.xml"] = hashlib.sha256(raw).hexdigest()
            names[class_name] = case_names[:subset.get(class_name, 0)]
        host = {"schema": 1, "appSource": source, "engineSource": engine, "features": "jni,server,resource-host",
                "toolchain": toolchain, "hostTarget": "x86_64-unknown-linux-gnu",
                "librarySha256": "1" * 64, "sourceInputsSha256": "2" * 64}
        accepted = {**host, "postRuntimeLibrarySha256": "1" * 64, "postRuntimeSourceInputsSha256": "2" * 64,
                    "testClasses": dict(classes), "executed": sum(classes.values()),
                    "realJniCases": sum(len(value) for value in names.values()), "realJniCaseNames": names,
                    "junitXmlSha256": hashes, "skipped": 0, "failures": 0, "errors": 0}
        contents["reports/native-sync-host/host-jni.json"] = json.dumps(host).encode()
        contents["reports/native-sync-host/host-jni-accepted.json"] = json.dumps(accepted).encode()
        return contents

    def test_junit_rejects_structural_and_encoding_ambiguity(self):
        case = b'<testcase classname="A" name="one"/>'
        raw = (b'<testsuite name="A" tests="1" failures="0" errors="0" skipped="0">' + case +
               b'<system-out><![CDATA[<error/>]]></system-out></testsuite>')
        self.assertEqual(MODULE.junit_cases(raw, "A", 1), {"one"})
        for invalid in (raw[:-1], raw + raw, raw + b"\0", raw + b"\xff", raw.decode().encode("utf-16"),
                        b'<?xml version="1.0" encoding="ISO-8859-1"?>' + raw,
                        b'<!DOCTYPE testsuite [<!ENTITY value "x">]>' + raw,
                        b'<!DOCTYPE testsuite SYSTEM "file:///invalid">' + raw,
                        raw.replace(case, case + case), raw.replace(case, b"<wrap>" + case + b"</wrap>"),
                        raw.replace(case, b"<wrap>" * 33 + case + b"</wrap>" * 33),
                        raw.replace(case, case.replace(b'classname="A"', b'classname="B"')),
                        raw.replace(case, case.replace(b'/>', b' status="skipped"/>')),
                        raw.replace(b'tests="1"', b'tests="1" disabled="1"'),
                        raw.replace(b'tests="1"', b'tests="1" tests="1"'),
                        raw.replace(case, case + b'<x:failure xmlns:x="urn:invalid"/>'), raw.replace(case, case + b"<xml:failure/>"),
                        raw + b" " * (4 * 1024**2)):
            with self.subTest(length=len(invalid)), self.assertRaises(ValueError):
                MODULE.junit_cases(invalid, "A", 1)
        for flag in (b"error", b"failure", b"skipped", b"disabled"):
            nested = case.replace(b"/>", b"><details><" + flag + b"/></details></testcase>")
            with self.subTest(flag=flag), self.assertRaises(ValueError):
                MODULE.junit_cases(raw.replace(case, nested), "A", 1)

    def test_junit_requires_original_bytes_even_when_case_names_match(self):
        classes, subset, _, _ = MODULE.jni_tables(self.tag)
        contents = self.jni_contents(self.tag, self.source, classes, subset, self.engine)
        path = next(name for name in contents if name.endswith(".xml"))
        contents[path] += b"\n"
        with self.assertRaisesRegex(ValueError, "original JUnit bytes"):
            MODULE.protected_android_gate(contents, self.tag, self.source)

    def test_android_gate_requires_the_eleven_class_roster_on_the_new_engine(self):
        classes, subset, executed, real = MODULE.jni_tables(self.tag)
        contents = self.jni_contents(self.tag, self.source, classes, subset, self.engine)
        proof = MODULE.protected_android_gate(contents, self.tag, self.source)
        self.assertEqual((proof["executed"], proof["realJniCases"], len(proof["junitXmlSha256"])), (*self.jni_totals, 11))
        old_classes, old_subset, _, _ = MODULE.jni_tables(NativeBeta15Contract.tag)
        previous = MODULE.NATIVE_BETA7_ENGINE
        for label, changed, tag, message in (
                ("old nine class roster", self.jni_contents(self.tag, self.source, old_classes, old_subset, self.engine),
                 self.tag, "exact host JNI result"),
                ("previous engine", self.jni_contents(self.tag, self.source, classes, subset, previous),
                 self.tag, "host JNI identity"),
                ("new roster under Beta 15", self.jni_contents(NativeBeta15Contract.tag, self.source, classes, subset, previous),
                 NativeBeta15Contract.tag, "exact host JNI result")):
            with self.subTest(label=label), self.assertRaisesRegex(ValueError, message):
                MODULE.protected_android_gate(changed, tag, self.source)
        MODULE.protected_android_gate(self.jni_contents(NativeBeta15Contract.tag, self.source, old_classes, old_subset, previous),
                                      NativeBeta15Contract.tag, self.source)

    def test_android_marker_and_evidence_names_follow_the_tag_roster(self):
        ordered = ("Build exact host JNI for native sync release tests", MODULE.BETA12_ANDROID_GATE,
                   MODULE.BETA12_ANDROID_EVIDENCE, MODULE.BETA13_ANDROID_BACKUP_CAS, MODULE.BETA14_ANDROID_REGRESSIONS,
                   "Build release APKs and Play bundle")
        def stamp(second):
            return f"2026-12-11T00:{second // 60:02d}:{second % 60:02d}Z"
        steps = [{"name": name, "number": index + 1, "started_at": stamp(3 * index),
                  "completed_at": stamp(3 * index + 2)} for index, name in enumerate(ordered)]
        moment = {name: stamp(3 * index + 1) for index, name in enumerate(ordered)}
        cas = f"{moment[MODULE.BETA13_ANDROID_BACKUP_CAS]} Verified protected Android backup CAS: 16 cases; XML SHA256 {'c' * 64}"
        regression = moment[MODULE.BETA14_ANDROID_REGRESSIONS]
        suites = [f"{regression} Verified protected Android regression: {suite} (2 cases); XML SHA256 {'d' * 64}"
                  for suite in MODULE.BETA058_ANDROID_SUITES]
        total = f"{regression} Verified protected Android account setup and release regressions: {2 * len(suites)} cases"
        junit = moment[MODULE.BETA12_ANDROID_GATE] + " Verified exact JUnit XML: {} executed, {} real-JNI-required cases; zero skips/failures/errors"
        captured = []
        def gate_zip(name, names, *args):
            captured.append(names)
            return {}, {}
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(MODULE, "protected_gate_zip", side_effect=gate_zip), \
                mock.patch.object(MODULE, "protected_android_gate", return_value={}):
            log = Path(directory) / "android.log"
            log.write_text("\n".join([junit.format(*self.jni_totals), cas, *suites, total]) + "\n")
            result = MODULE.protected_gate_proof("android", self.pointer, self.tag, self.source, 1,
                                                 {"steps": steps}, log, Path(directory))
            self.assertEqual(result["accountRegressions"]["cases"], 2 * len(MODULE.BETA058_ANDROID_SUITES))
            xml = {name for name in captured[0] if name.endswith(".xml")}
            self.assertEqual(len(xml), 11)
            self.assertIn("test-results/testPlayDebugUnitTest/TEST-com.vortx.android.sync.AppleShapedBackupReconcileJniTest.xml", xml)
            other = (116, 61) if self.tag == "v0.5.8-beta.2" else (119, 64)
            for marker in (junit.format(107, 52), junit.format(116, 52), junit.format(*other),
                           junit.format(self.jni_totals[0], other[1])):
                log.write_text("\n".join([marker, cas, *suites, total]) + "\n")
                with self.subTest(marker=marker), self.assertRaisesRegex(ValueError, "log marker"):
                    MODULE.protected_gate_proof("android", self.pointer, self.tag, self.source, 1,
                                                {"steps": steps}, log, Path(directory))
            # Beta 15's regression set lacks the TV exit contract, so its total cannot satisfy this tag.
            short = [row for row in suites if "PlayerTvExitContractTest" not in row]
            log.write_text("\n".join([junit.format(*self.jni_totals), cas, *short,
                                      total.replace(f"{2 * len(suites)} cases", f"{2 * len(short)} cases")]) + "\n")
            with self.assertRaisesRegex(ValueError, "log marker"):
                MODULE.protected_gate_proof("android", self.pointer, self.tag, self.source, 1,
                                            {"steps": steps}, log, Path(directory))

    def test_aether_pins_match_the_protected_apple_verifier(self):
        script = Path(__file__).resolve().parents[1] / "verify-protected-apple-aether.py"
        spec = importlib.util.spec_from_file_location("protected_apple_aether_058", script)
        verifier = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(verifier)
        reviewed = verifier.PACKAGES_BY_REF["refs/tags/" + self.candidate]
        self.assertIs(reviewed, verifier.AETHER_7_82 if self.tag == MODULE.NATIVE_058_BETA2_TAG else verifier.AETHER_7_53_GRAPH)
        for previous in self.prior:
            expected = verifier.AETHER_7_82 if previous in self.alternates else verifier.AETHER_7_53_GRAPH
            self.assertIs(verifier.PACKAGES_BY_REF["refs/tags/" + previous], expected)
        as_receipt = {key: {"version": version, "revision": revision, "location": url}
                      for key, (_, url, version, revision) in reviewed.items() if key not in verifier.TRAIT_GATED}
        self.assertEqual(as_receipt, self.aether_graph)
        self.assertEqual(set(verifier.TRAIT_GATED), {"libtruehd"})
        self.assertEqual(MODULE.aether_resolutions(self.tag), ((as_receipt, {"libtruehd": "absent"}),))
        env = {"BUILD_SOURCE_SHA": self.source, "GITHUB_SHA": self.source, "GITHUB_REF": "refs/tags/" + self.candidate,
               "GITHUB_RUN_ID": "5", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_EVENT_NAME": "workflow_dispatch",
               "GITHUB_REPOSITORY": "VortXTV/VortX"}
        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(verifier, "run", return_value=self.source):
            self.assertEqual(verifier.identity()["ref"], "refs/tags/" + self.candidate)
            self.assertEqual(verifier.release_build_mode(), "protected")
            recovery = "refs/tags/v0.5.8-beta.3-candidate.1"
            self.assertIs(verifier.PACKAGES_BY_REF[recovery], verifier.AETHER_7_82)
            with mock.patch.dict(os.environ, {"GITHUB_REF": recovery}):
                self.assertEqual(verifier.identity()["ref"], recovery)
                self.assertEqual(verifier.release_build_mode(), "protected")
            for ref in (self.tag, self.unreviewed, "v0.5.8-beta.3-candidate.2"):
                with self.subTest(ref=ref), mock.patch.dict(os.environ, {"GITHUB_REF": "refs/tags/" + ref}):
                    with self.assertRaisesRegex(ValueError, "exact candidate"):
                        verifier.identity()
                    with self.assertRaisesRegex(ValueError, "no reviewed Aether package map"):
                        verifier.release_build_mode()

    def aether_contents(self, packages, trait_gated, tag):
        identity = {"schemaVersion": 1, "sourceCommit": self.source, "workflowCommit": self.source,
                    "ref": "refs/tags/" + MODULE.build_tag(tag, "apple"), "runId": 5, "attempt": 1}
        resolution = {**identity, "packageResolvedSha256": "1" * 64, "packages": packages}
        if trait_gated is not None:
            resolution["traitGatedPackages"] = trait_gated
        raw_resolution = MODULE.canonical(resolution)
        contents, natives = {"aether-resolved.json": raw_resolution}, {}
        for key, (platform, variant) in MODULE.BETA12_AETHER_APPS.items():
            prefix = "Contents/Frameworks/" if key == "macos" else "Frameworks/"
            binaries = {name: {"path": prefix + name + ".framework/" + name,
                               "architectures": ["arm64"] if name == "VortXAetherKit" else ["arm64", "x86_64"],
                               "rawSha256": "2" * 64, "normalizedSha256": "3" * 64}
                        for name in MODULE.BETA12_AETHER_BINARIES}
            natives[key] = MODULE.canonical({"bundlePayload": {item["path"]: {"sha256": item["normalizedSha256"]}
                                                               for item in binaries.values()}})
            contents[f"aether-{key}.json"] = MODULE.canonical({**identity, "key": key, "architecture": "arm64",
                "resolutionReceiptSha256": hashlib.sha256(raw_resolution).hexdigest(), "packageResolvedSha256": "1" * 64,
                "nativeAppReceiptSha256": hashlib.sha256(natives[key]).hexdigest(), "aetherLinkMapSha256": "4" * 64,
                "provider": {"platform": platform, "variant": variant, "libraryIdentifier": "fixture-arm64",
                             "upstreamSha256": "5" * 64, "processedSha256": "6" * 64, "arm64Sha256": "7" * 64},
                "binaries": binaries})
        return contents, natives

    def check_aether(self, packages, trait_gated, tag=None):
        tag = tag or self.tag
        contents, natives = self.aether_contents(packages, trait_gated, tag)
        with tempfile.TemporaryDirectory() as temporary:
            handoff = Path(temporary)
            for key, raw in natives.items():
                (handoff / f"native-{key}.json").write_bytes(raw)
            return MODULE.protected_aether_gate(contents, self.pointer, tag, self.source, handoff)

    def test_aether_sidecar_binds_every_original_native_receipt(self):
        # The hosted receipts bind the four linked packages and require LibTrueHD absent.
        graph, absent = self.aether_graph, {"libtruehd": "absent"}
        proof = self.check_aether(graph, absent)
        self.assertEqual(set(proof["apps"]), set(MODULE.BETA12_AETHER_APPS))
        contents, natives = self.aether_contents(graph, absent, self.tag)
        changed = json.loads(contents["aether-tvos-lite.json"])
        changed["binaries"]["VortXAetherKit"]["normalizedSha256"] = "8" * 64
        with tempfile.TemporaryDirectory() as temporary, self.assertRaisesRegex(ValueError, "normalized bytes"):
            for key, raw in natives.items():
                (Path(temporary) / f"native-{key}.json").write_bytes(raw)
            MODULE.protected_aether_gate({**contents, "aether-tvos-lite.json": MODULE.canonical(changed)},
                                         self.pointer, self.tag, self.source, Path(temporary))

    def test_aether_admits_only_the_reviewed_graph_receipt(self):
        graph = self.aether_graph
        absent = {"libtruehd": "absent"}
        proof = self.check_aether(graph, absent)
        self.assertEqual((proof["packages"], proof["traitGatedPackages"]), (graph, absent))
        self.assertEqual(set(proof["apps"]), set(MODULE.BETA12_AETHER_APPS))
        self.assertEqual(set(graph), {"aetherengine", "ffmpegbuild", "libdovi", "smbclient"})
        frozen = MODULE.BETA12_AETHER_PACKAGES
        location = "https://github.com/superuser404notfound/"
        beta2 = self.tag == MODULE.NATIVE_058_BETA2_TAG
        if beta2:
            self.assertEqual({key: pin["version"] for key, pin in graph.items()},
                             {"aetherengine": "7.82.0", "ffmpegbuild": "4.1.3", "libdovi": "2.2.0", "smbclient": "0.3.1"})
            truehd = {"version": "3.2.1", "revision": "75d2090039f09a52ac7bcc81e78fb2dafb1371af", "location": location + "LibTrueHD"}
        else:
            self.assertEqual({key: graph[key] for key in frozen}, frozen)
            truehd = {"version": "3.1.0", "revision": "73bee84d7ac7b8619db570e36490b92761fe91a6", "location": location + "LibTrueHD"}

        def changed(key, **fields):
            return {**graph, key: {**graph[key], **fields}}

        def missing(key):
            return {name: value for name, value in graph.items() if name != key}

        for label, packages, trait_gated in (
                ("frozen two-pin receipt", frozen, None),
                ("frozen two pins recorded absent", frozen, absent),
                ("graph without the trait record", graph, None),
                ("graph with LibTrueHD pinned", {**graph, "libtruehd": truehd}, {"libtruehd": "pinned"}),
                ("graph recorded pinned without a pin", graph, {"libtruehd": "pinned"}),
                ("LibTrueHD pin recorded absent", {**graph, "libtruehd": truehd}, absent),
                ("unknown trait state", graph, {"libtruehd": "skipped"}),
                ("drifted FFmpegBuild patch", changed("ffmpegbuild", version="4.1.4" if beta2 else "3.11.2", revision="d" * 40), absent),
                ("next FFmpegBuild minor", changed("ffmpegbuild", version="3.12.0",
                                                   revision="4eba12172680a357542368e36afce1b42d4c47bf"), absent),
                ("FFmpegBuild from another owner", changed("ffmpegbuild", location="https://github.com/someone-else/FFmpegBuild"),
                 absent),
                ("SMBClient at another revision", changed("smbclient", revision="d" * 40), absent),
                ("SMBClient from another owner", changed("smbclient", location=location + "SMBClient"), absent),
                ("missing FFmpegBuild", missing("ffmpegbuild"), absent),
                ("missing SMBClient", missing("smbclient"), absent),
                ("missing LibDovi", missing("libdovi"), absent),
                ("next AetherEngine patch", changed("aetherengine", version="7.82.1" if beta2 else "7.53.1",
                                                    revision="0839aeee18dd0818c5c307a3c5ecba8ea3161b22"), absent),
                ("next LibDovi minor", changed("libdovi", version="2.3.0" if beta2 else "2.2.0",
                                               revision="caff700968700467c089a3f38c8b4180620518b5"), absent),
                ("an extra package", {**graph, "unrelated": graph["smbclient"]}, absent)):
            with self.subTest(label=label), self.assertRaisesRegex(ValueError, "resolution source or pins"):
                self.check_aether(packages, trait_gated)
        for other in self.rejected_apple_refs():
            wrong_ref, natives = self.aether_contents(graph, absent, self.tag)
            wrong_ref["aether-resolved.json"] = MODULE.canonical(
                {**json.loads(wrong_ref["aether-resolved.json"]), "ref": "refs/tags/" + other})
            with self.subTest(ref=other), tempfile.TemporaryDirectory() as temporary, \
                    self.assertRaisesRegex(ValueError, "resolution source or pins"):
                for key, raw in natives.items():
                    (Path(temporary) / f"native-{key}.json").write_bytes(raw)
                MODULE.protected_aether_gate(wrong_ref, self.pointer, self.tag, self.source, Path(temporary))
        # Published betas keep admitting only their frozen receipt, never the 0.5.8 Beta 1 graph.
        self.assertNotIn("traitGatedPackages", self.check_aether(frozen, None, NativeBeta15Contract.tag))
        for packages, trait_gated in ((graph, absent), (graph, None), (frozen, absent)):
            with self.subTest(beta15=(sorted(packages), trait_gated)), \
                    self.assertRaisesRegex(ValueError, "resolution source or pins"):
                self.check_aether(packages, trait_gated, NativeBeta15Contract.tag)
        self.assertEqual(MODULE.aether_resolutions(NativeBeta15Contract.tag), ((frozen, None),))

    def test_two_admitted_aether_shapes_are_rejected(self):
        # A receipt must match exactly one admitted shape; a table that admits the same receipt twice is ambiguous.
        frozen = MODULE.BETA12_AETHER_PACKAGES
        with mock.patch.object(MODULE, "aether_resolutions", return_value=((frozen, None), (dict(frozen), None))):
            with self.assertRaisesRegex(ValueError, "resolution source or pins"):
                self.check_aether(frozen, None)


class NativeBeta058Beta2Contract(NativeBeta058Contract):
    """Build 306 uses the original Apple job on candidate 4 and Android job on candidate 6."""

    tag = "v0.5.8-beta.2"
    dispatch_step = "Verify protected Beta 2 artifact-only dispatch"
    candidate = "v0.5.8-beta.2-candidate.6"
    apple_candidate = "v0.5.8-beta.2-candidate.4"
    alternates = ("v0.5.8-beta.2-candidate.2", "v0.5.8-beta.2-candidate.3",
                  "v0.5.8-beta.2-candidate.4", "v0.5.8-beta.2-candidate.5")
    unreviewed = "v0.5.8-beta.2-candidate.7"

    @property
    def aether_graph(self):
        return MODULE.BETA058_2_AETHER_PACKAGES

    def test_compose_resolution_is_identical_before_tests_and_release(self):
        step = "Prepare verified Kotlin Compose plugin for Android CI"
        for filename in ("android-release.yml", "release-packaging-validation.yml"):
            with self.subTest(workflow=filename):
                workflow = (ROOT / ".github/workflows" / filename).read_text()
                marker = "      - name: " + step + "\n"
                self.assertEqual(workflow.count(marker), 1)
                before, after = workflow.split(marker)
                self.assertIn("uses: gradle/actions/setup-gradle@", before)
                self.assertNotIn("./gradlew ", before)
                self.assertNotIn("scripts/test-android-native-sync-host.sh", before)
                self.assertTrue(after.startswith("        run: bash scripts/prepare-android-compose-ci.sh\n\n"))
        required, _ = MODULE.job_contract("android", self.tag)
        self.assertIn(step, required)
        self.assertNotIn(step, MODULE.job_contract("android", NativeBeta058Contract.tag)[0])

    def test_compose_preparation_rejects_bad_bytes_and_unavailable_markers(self):
        script = ROOT / "scripts/prepare-android-compose-ci.sh"
        for failure in ("tamper", "missing"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as temp:
                sandbox = Path(temp)
                curl = sandbox / "curl"
                curl.write_text("""#!/bin/bash
set -eu
echo "$@" >> "$RUNNER_TEMP/attempts"
if [[ "$FAILURE" == missing ]]; then exit 22; fi
while [[ "$1" != -o ]]; do shift; done
printf 'invalid marker' > "$2"
""")
                curl.chmod(0o700)
                env = {"GITHUB_ACTIONS": "true", "RUNNER_TEMP": temp, "GRADLE_USER_HOME": temp,
                       "PATH": temp + os.pathsep + os.environ["PATH"], "FAILURE": failure}
                result = subprocess.run(["bash", str(script)], cwd=ROOT, env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((sandbox / "init.d").exists())
                attempts = (sandbox / "attempts").read_text().splitlines()
                self.assertIn("https://maven-central.storage-download.googleapis.com/maven2/", attempts[0])
                self.assertEqual(len(attempts), 2 if failure == "missing" else 1)
                if failure == "missing":
                    self.assertIn("https://repo.maven.apache.org/maven2/", attempts[1])

    def test_ci_mirrors_both_plugin_and_project_transitive_resolution(self):
        prepare = (ROOT / "scripts/prepare-android-compose-ci.sh").read_text()
        init = prepare.split("<<'GRADLE'\n", 1)[1].split("\nGRADLE", 1)[0]
        self.assertIn("[settings.pluginManagement.repositories, settings.dependencyResolutionManagement.repositories]", init)
        self.assertLess(init.index("repos.google()"), init.index("repos.maven {"))
        self.assertIn('url = "https://maven-central.storage-download.googleapis.com/maven2/"', init)
        self.assertIn('includeVersion("org.jetbrains.kotlin", "compose-compiler-gradle-plugin", "2.5.0")', init)

    def test_android_release_builds_both_editions_with_one_compiler_at_a_time(self):
        # Full and Play both compile the TV UI. Parallel release compilers exhausted the runner heap.
        for filename, step in (("android-release.yml", "Build release APKs and Play bundle"),
                               ("release-packaging-validation.yml", "Build Full+Play release packages with the ephemeral identity")):
            with self.subTest(workflow=filename):
                workflow = (ROOT / ".github/workflows" / filename).read_text()
                block = workflow.split("      - name: " + step + "\n", 1)[1].split("\n      - name:", 1)[0]
                command = block.split("        run: ./gradlew ", 1)[1].splitlines()[0].split()
                self.assertEqual(command, [":app:assembleFullRelease", ":app:assemblePlayRelease", ":app:bundlePlayRelease",
                                           "--no-daemon", "--max-workers=1", "--no-parallel",
                                           "-Pkotlin.compiler.execution.strategy=in-process", "--stacktrace"])

    def test_beta_2_rejects_beta_1_pins(self):
        absent = {"libtruehd": "absent"}
        with self.assertRaisesRegex(ValueError, "resolution source or pins"):
            self.check_aether(MODULE.BETA058_AETHER_PACKAGES, absent)
        with self.assertRaisesRegex(ValueError, "resolution source or pins"):
            self.check_aether(self.aether_graph, absent, NativeBeta058Contract.tag)

    prior = {**NativeBeta058Contract.prior,
             NativeBeta058Contract.candidate: NativeBeta058Contract.frozen_source,
             "v0.5.8-beta.2-candidate.1": "44375796520459fee7cdf55e4715fa81d0177f0a",
             "v0.5.8-beta.2-candidate.2": "808fb9722360c5cbb9afd08b5a0a89b4e3be53c8",
             "v0.5.8-beta.2-candidate.3": "c249b71e3f96576c4b6551bd671bee24ae3ae55b",
             "v0.5.8-beta.2-candidate.4": "5c9ea91bef90d1d081b694aa777f54bc7543a5c1",
             "v0.5.8-beta.2-candidate.5": "b537769078f6d94debcfd02d6deed6b1bcb9823d"}
    frozen_source = FROZEN_SOURCES[candidate]
    build = "306"
    engine = "e398eb352b9396ae02e86557a9edd191d51065e9"
    jni_totals = (119, 64)
    preflight_mode = "beta058-2-candidate-preflight"
    rejected_candidates = ("1", "2", "3", "4", "5", "7", "9")

    def test_current_hosted_jni_roster_extends_build_306_with_order_and_history(self):
        classes, subset, executed, real = MODULE.jni_tables(self.tag)
        self.assertEqual((executed, real), (119, 64))
        previous = self.assert_hosted_jni_roster(self.frozen_android_source, classes, subset)
        mutation = MODULE.MUTATION_JNI_CLASS
        current = self.assert_hosted_jni_roster(lambda path: (ROOT / path).read_text(),
                                                {**classes, mutation: 32}, {**subset, mutation: 32})
        self.assertEqual(tuple(sum(map(len, roster.values())) for roster in current), (130, 75))
        additions = {
            "direct removal honours the exact reviewed installation and keeps configured peers",
            "reorder needs the displayed revision and a complete permutation of installed rows",
            "offlineTraktPreviewRechecksOwnerAndDoesNotReplayHistory",
            "portableHistoryCannotMakeAValidGenericAccountTooLargeToSync",
            "portableHistoryUsesOneVerifiedCheckpointAndRejectsStalePreviews",
            "portableHistoryRejectsCrossKeyTypeConflictsBeforeWritingAnyRows",
            "portableHistoryChecksUnsavedContextsEvenAfterDismissal",
            "portableHistoryPreservesLocalArtworkAndKnownDurationWithoutExportingThePoster",
            "portableHistorySharedExamplesSurviveNativeCommitAndReopen",
            "portableHistoryRoundTripsOlderPartialEpisodesOutsideTheContinueWatchingRail",
            "portableHistoryRechecksTheMountAndLocalPlaybackImmediatelyBeforeWrite",
        }
        self.assertEqual(additions - {"direct removal honours the exact reviewed installation and keeps configured peers"},
                         MODULE.BETA058_4_MUTATION_CASES)
        for original, updated in zip(previous, current):
            self.assertEqual(updated, {**original, mutation: original[mutation] | additions})

    def test_protected_regressions_require_both_engine_capabilities_after_digest_from_candidate_3(self):
        workflow = (ROOT / ".github/workflows/android-release.yml").read_text()
        step = workflow.split("      - name: " + MODULE.BETA14_ANDROID_REGRESSIONS + "\n", 1)[1].split("\n      - name:", 1)[0]
        setup = step[step.index("          suites=("):step.index("          ./gradlew ")]
        # Exercise the actual release shell through selection of the Gradle filters. The
        # fixture only supplies bytes for the pre-test digest check, never a JNI result.
        probe = textwrap.dedent(setup) + r"""
[[ " ${filters[*]} " == *" --tests com.vortx.android.engine.NativeDurableWatchReceiptJniTest "* ]]
python3 -c 'import os; print(*(os.environ.get(k, "absent") for k in ("VORTX_JNI_SYNC", "VORTX_EXPECT_ARCHIVE_REPLAY", "VORTX_EXPECT_EDITION_RESUME")))'
"""
        with tempfile.TemporaryDirectory() as temp:
            library = Path(temp) / "fixture"
            library.write_bytes(b"host digest fixture")
            env = {"PATH": os.environ["PATH"], "VORTX_JNI_LIBRARY": str(library),
                   "VORTX_JNI_EXPECTED_SHA256": hashlib.sha256(library.read_bytes()).hexdigest()}
            for ref, expected in ((self.candidate, "1 1 1"), ("v0.5.8-beta.2-candidate.5", "1 1 1"),
                                  ("v0.5.8-beta.2-candidate.4", "1 1 1"),
                                  ("v0.5.8-beta.2-candidate.3", "1 1 1"),
                                  ("v0.5.8-beta.2-candidate.2", "1 absent absent"),
                                  ("v0.5.8-beta.2-candidate.1", "1 absent absent"),
                                  (NativeBeta058Contract.candidate, "1 absent absent")):
                env["GITHUB_REF"] = "refs/tags/" + ref
                with self.subTest(ref=ref):
                    result = subprocess.run(["bash", "-euc", probe], cwd=temp, env=env, capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), expected)
            for ref in ("v0.5.8-beta.2-candidate.3", "v0.5.8-beta.2-candidate.4",
                        "v0.5.8-beta.2-candidate.5", self.candidate):
                env.update(GITHUB_REF="refs/tags/" + ref, VORTX_JNI_EXPECTED_SHA256="0" * 64)
                with self.subTest(bad_digest=ref):
                    self.assertNotEqual(subprocess.run(["bash", "-euc", probe], cwd=temp, env=env,
                                                       capture_output=True).returncode, 0)

    def test_beta_1_and_2_reject_exchanged_jni_rosters_even_with_the_correct_engine(self):
        for current, other in ((self, NativeBeta058Contract), (NativeBeta058Contract, self)):
            classes, subset, _, _ = MODULE.jni_tables(other.tag)
            evidence = self.jni_contents(current.tag, self.source, classes, subset, current.engine)
            with self.subTest(tag=current.tag), self.assertRaisesRegex(ValueError, "exact host JNI result"):
                MODULE.protected_android_gate(evidence, current.tag, self.source)

    def test_beta_2_rejects_replaced_mutation_even_when_counts_and_xml_hashes_match(self):
        classes, subset, _, _ = MODULE.jni_tables(self.tag)
        xml = f"TEST-{MODULE.MUTATION_JNI_CLASS}.xml"
        report = "reports/native-sync-host/host-jni-accepted.json"
        for method in MODULE.BETA058_2_MUTATION_CASES:
            evidence = self.jni_contents(self.tag, self.source, classes, subset, self.engine)
            location = "test-results/testPlayDebugUnitTest/" + xml
            evidence[location] = evidence[location].replace(method.encode(), b"replacement")
            accepted = json.loads(evidence[report].replace(method.encode(), b"replacement"))
            accepted["junitXmlSha256"][xml] = hashlib.sha256(evidence[location]).hexdigest()
            evidence[report] = json.dumps(accepted).encode()
            with self.subTest(method=method), self.assertRaisesRegex(ValueError, "Beta 2 mutation cases missing"):
                MODULE.protected_android_gate(evidence, self.tag, self.source)

    def test_beta_1_and_2_reject_exchanged_native_pins_and_host_compilers(self):
        self.assertEqual(MODULE.NATIVE_058_BETA2_ENGINE, self.engine)
        for current, other, wrong_toolchain in (
                (self, NativeBeta058Contract, "nightly-2026-07-19"),
                (NativeBeta058Contract, self, "nightly-2026-12-13")):
            classes, subset, _, _ = MODULE.jni_tables(current.tag)
            for engine, compiler in ((other.engine, None), (current.engine, wrong_toolchain)):
                evidence = self.jni_contents(current.tag, self.source, classes, subset, engine, compiler)
                with self.subTest(tag=current.tag, engine=engine, compiler=compiler), self.assertRaisesRegex(
                        ValueError, "host JNI identity"):
                    MODULE.protected_android_gate(evidence, current.tag, self.source)

    def test_beta_1_and_2_require_their_own_dispatch_and_preflight(self):
        for current, other in ((self, NativeBeta058Contract), (NativeBeta058Contract, self)):
            required, _ = MODULE.job_contract("apple", current.tag)
            self.assertIn(current.dispatch_step, required)
            self.assertNotIn(other.dispatch_step, required)
            self.assertNotEqual(MODULE.build_tag(current.tag), other.candidate)
            self.assertNotEqual(MODULE.candidate_receipt({"tag": current.tag})["mode"], other.preflight_mode)


class Build306Originals(unittest.TestCase):
    tag = "v0.5.8-beta.2"

    def test_only_the_two_original_builds_can_be_paired(self):
        for lane, (suffix, commit, run, job) in {
                "apple": ("4", "5c9ea91bef90d1d081b694aa777f54bc7543a5c1", 49422154529, 152125103275),
                "android": ("6", "1acd7d7ce35ffd63c5df44ba41a426c154330db9", 49486567629, 152342632511)}.items():
            expected = MODULE.BUILD_306[lane]
            self.assertEqual(MODULE.build_tag(self.tag, lane), self.tag + "-candidate." + suffix)
            self.assertEqual((expected["sourceCommit"], expected["runId"], expected["attempt"], expected["jobId"]),
                             (commit, run, 1, job))
            record = {key: value for key, value in expected.items() if key not in ("tagObjectSha", "sourceTree")}
            MODULE.check_306_original(lane, record)
            self.assertGreater(record["artifactId"], 0)
            self.assertGreater(record["artifactSize"], 0)
            self.assertRegex(record["artifactSha256"], r"^[0-9a-f]{64}$")
            for key, value in record.items():
                changed = value + 1 if isinstance(value, int) else "0" * len(value)
                with self.subTest(lane=lane, key=key), self.assertRaisesRegex(ValueError, "original Build 306"):
                    MODULE.check_306_original(lane, {**record, key: changed})

    def test_manifest_records_the_two_actual_build_sources_and_the_separate_verification_commit(self):
        rows = MODULE.BUILD_306
        final = "c" * 40
        args = MODULE.argparse.Namespace(tag=self.tag, source_commit=final, release_id=9, repo_root=ROOT, bundletool=None)
        pointers = {lane: {k: row[k] for k in ("runId", "attempt", "artifactId")} for lane, row in rows.items()}
        def original(lane, pointer, tag, source, names, work):
            self.assertEqual((source, pointer), (rows[lane]["sourceCommit"], pointers[lane]))
            proof = {"sdkHeaderSha256": "h", "sdkArchiveSha256": "l", "fullLiveAbi": {"headerSha256": "h"},
                     "coordinatorSha256": source}
            return Path(lane), {**pointer, "sourceCommit": source, "protectedNativeGate": proof}
        def tools(root, source, tag, checkout):
            self.assertFalse(checkout)
            return {"scripts/run-protected-account-backup-abi.py": source}
        inputs = {"inputs": [{"kind": "header", "sha256": "h"},
                             {"kind": "engine", "sha256": "l", "slice": "macos-arm64"}]}
        with mock.patch.object(MODULE, "source_contract", return_value=("306", {"final": final})), \
                mock.patch.object(MODULE, "check_tag"), mock.patch.object(MODULE, "check_build_tags"), \
                mock.patch.object(MODULE, "source_tools", side_effect=tools), \
                mock.patch.object(MODULE, "authenticate_build", side_effect=original) as auth, \
                mock.patch.object(MODULE, "read_json", return_value=inputs), \
                mock.patch.object(MODULE, "inspect_apple", return_value=([], {})) as apple, \
                mock.patch.object(MODULE, "inspect_android", return_value=([], {})) as android:
            result, _ = MODULE.build_manifest(args, pointers, {}, None, ROOT)
            self.assertEqual((result["sourceCommit"], result["sourceFileSha256"]), (final, {"final": final}))
            for lane, inspection in (("apple", apple), ("android", android)):
                build = result["builds"][lane]
                self.assertEqual(inspection.call_args.args[3], rows[lane]["sourceCommit"])
                for key in ("sourceCommit", "sourceTree", "tagObjectSha"):
                    self.assertEqual(build[key], rows[lane][key])
                self.assertEqual(build["sourceFileSha256"], tools(ROOT, rows[lane]["sourceCommit"], self.tag, False))
            self.assertEqual(apple.call_args.args[6], result["builds"]["apple"]["sourceFileSha256"])
            auth.reset_mock()
            for lane in rows:
                for key in pointers[lane]:
                    wrong = copy.deepcopy(pointers)
                    wrong[lane][key] += 1
                    with self.subTest(lane=lane, key=key), self.assertRaisesRegex(ValueError, "original Build 306"):
                        MODULE.build_manifest(args, wrong, {}, None, ROOT, candidate_only=True)
            auth.assert_not_called()

    def test_both_annotated_objects_and_their_exact_commit_targets_are_mandatory(self):
        responses = {}
        for original in MODULE.BUILD_306.values():
            tag, obj = original["headBranch"], original["tagObjectSha"]
            responses["git/ref/tags/" + tag] = {"ref": "refs/tags/" + tag, "object": {"type": "tag", "sha": obj}}
            responses["git/tags/" + obj] = {"sha": obj, "tag": tag,
                                            "object": {"type": "commit", "sha": original["sourceCommit"]}}
        with mock.patch.object(MODULE, "api", side_effect=responses.__getitem__):
            MODULE.check_build_tags(self.tag, "b" * 40)
            for endpoint, row in responses.items():
                for field in ("sha", "type"):
                    with self.subTest(endpoint=endpoint, field=field), mock.patch.dict(row["object"], {field: "bad"}), \
                            self.assertRaisesRegex(ValueError, "Build 306"):
                        MODULE.check_build_tags(self.tag, "b" * 40)

    def test_unrelated_tree_entry_or_new_mode_is_never_a_verification_only_change(self):
        def entry(name, oid=b"1", mode=b"100644"):
            return mode + b" blob " + oid * 40 + b"\t" + name + b"\0"
        def tree(oid=b"1"):
            return b"".join(entry(path, oid) for path in sorted(MODULE.BUILD_306_CI)) + product
        product = entry(b"app/Player.swift")
        good = tree()
        with mock.patch.object(MODULE, "BUILD_306_PRODUCT", hashlib.sha256(product).hexdigest()):
            self.assertEqual(set(MODULE.check_306_tree(good)), MODULE.BUILD_306_CI)
            helper = MODULE.BUILD_306_COMPOSE + b"\0"
            self.assertEqual(MODULE.check_306_tree(good + helper, compose=True), MODULE.check_306_tree(good))
            for other in (b"", helper * 2, helper.replace(b"100644", b"100755"),
                          helper.replace(b"6696", b"7696"), helper.replace(b"prepare", b"rename")):
                with self.subTest(helper=other[:24]), self.assertRaisesRegex(ValueError, "Build 306"):
                    MODULE.check_306_tree(good + other, compose=True)
            with self.assertRaisesRegex(ValueError, "Build 306"):
                MODULE.check_306_tree(good + helper)
            for bad in (good.replace(product, entry(b"app/Player.swift", b"2")),
                        good + entry(b"android/new.kt"), good.replace(product, b""),
                        good.replace(b"100644", b"100755", 1), good.replace(b"100644", b"120000", 1),
                        good.replace(b".github/", b"rogue/", 1)):
                with self.subTest(change=bad[:40]), self.assertRaisesRegex(ValueError, "Build 306"):
                    MODULE.check_306_tree(bad)

    def test_release_must_be_directly_on_android_with_only_the_verifier_and_tests_changed(self):
        apple, android = (MODULE.BUILD_306[name] for name in ("apple", "android"))
        final = "c" * 40
        revisions = {android["sourceCommit"] + "^1": MODULE.BUILD_306_INTERMEDIATE,
                     MODULE.BUILD_306_INTERMEDIATE + "^1": apple["sourceCommit"],
                     final + "^1": android["sourceCommit"],
                     **{row["sourceCommit"] + "^{tree}": row["sourceTree"] for row in (apple, android)}}
        first = {path: b"1" for path in MODULE.BUILD_306_CI}
        second = {path: b"2" for path in first}
        last = {**second, b"scripts/verify-ci-direct-beta.py": b"3", b"scripts/tests/test_ci_direct_beta.py": b"3"}
        trees = {apple["sourceCommit"]: first, android["sourceCommit"]: second, final: last}
        def git(args, **kw):
            self.assertEqual(args[:3], ["git", "-C", str(ROOT)])
            return revisions[args[-1]] if args[3] == "rev-parse" else args[-1]
        with mock.patch.object(subprocess, "check_output", side_effect=git), \
                mock.patch.object(MODULE, "check_306_tree", side_effect=lambda ref, *, compose: trees[ref]):
            MODULE.check_306_sources(ROOT, final)
            for ref in revisions:
                with self.subTest(ref=ref), mock.patch.dict(revisions, {ref: "0" * 40}), \
                        self.assertRaisesRegex(ValueError, "Build 306"):
                    MODULE.check_306_sources(ROOT, final)
            for tree, key, value in ((second, b".github/workflows/android-release.yml", b"1"),
                                     (last, b".github/workflows/android-release.yml", b"4"),
                                     (last, b"scripts/verify-ci-direct-beta.py", b"2")):
                with self.subTest(key=key), mock.patch.dict(tree, {key: value}), \
                        self.assertRaisesRegex(ValueError, "Build 306"):
                    MODULE.check_306_sources(ROOT, final)


if __name__ == "__main__":
    unittest.main()
