"""Offline checks for early prereleases. No GitHub credentials or package tools needed."""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest
import zipfile
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "scripts/tests"))
import test_ci_direct_beta as fixtures
import prerelease_assets as assets
import verify_prerelease_build as verify

TAG = "v0.5.8-beta.3"
BETA4 = "v0.5.8-beta.4"
LATEST = "v0.5.8-beta.5"
SOURCE = "1" * 40
RID = 717
REPO = {"id": 111, "full_name": "VortXTV/VortX"}


def release(**changes):
    return {"id": RID, "tag_name": TAG, "target_commitish": SOURCE, "draft": False, "prerelease": True,
            "published_at": "2026-12-15T01:00:00Z", "body": "Beta notes\r\n<!-- vortx-build: 307 -->\r\n" + assets.MARKER,
            "immutable": False, "assets": [], **changes}


def run(lane, **changes):
    return {"event": "workflow_dispatch", "head_repository": REPO, "repository": REPO,
            "id": 812, "run_attempt": 2, "workflow_id": 31, "head_branch": TAG, "head_sha": SOURCE,
            "display_title": f"VortX prerelease {RID}", "path": assets.WORKFLOWS[lane],
            "status": "completed", "conclusion": "success", **changes}


def plan(lane="apple"):
    return {"tag": TAG, "source": SOURCE, "release_id": RID, "lane": lane, "build": "307",
            "run": 812, "attempt": 2, "workflow_id": 31, "artifact": 414,
            "archive_sha256": "2" * 64, "archive_size": 100,
            "files": {name: {"size": len(name), "sha256": hashlib.sha256(name.encode()).hexdigest()}
                      for name in assets.packages(TAG, lane)}}


def hosted_steps(lane, role=None):
    required, skipped = verify.apple_steps(role) if role else verify.required_steps(lane)
    text = (ROOT / assets.WORKFLOWS[lane]).read_text()
    stamp = "2026-12-15T01:11:00Z"
    return [{"name": name, "conclusion": "skipped" if name in skipped else "success", "status": "completed",
             "started_at": stamp, "completed_at": stamp, "number": text.index("      - name: " + name + "\n")}
            for name in (*required, *skipped)]


class Admission(unittest.TestCase):
    def test_beta5_notes_fit_the_installed_updater(self):
        # Leave space for the other releases in Beta 3's 512 KiB list response.
        body = (ROOT / "docs/releases/0.5.8-beta.5.md").read_text(encoding="utf-8")
        self.assertLessEqual(len(body), 46_000)
        self.assertIn(assets.MARKER, body)
        self.assertEqual(assets.release_build({"body": body}), "314")

    def test_only_future_canonical_beta_tags(self):
        for tag in [TAG, "v0.5.9-beta.1", "v1.0.0-beta.1"]:
            self.assertEqual(assets.version(tag), tag[1:].split("-")[0])
        for tag in ["v0.5.8-beta.2", "v0.5.8-beta.1", "v0.5.6-beta.99", "v0.5.9", "v0.5.8-beta.03",
                    TAG + "-candidate.1", "v0.5.8-beta.0", "v00.5.8-beta.3", TAG + "\n", "main"]:
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                assets.version(tag)

    def test_release_must_be_explicit_public_prerelease(self):
        assets.validate_release(release(), RID, TAG, SOURCE)
        for changes in [{"id": 718}, {"tag_name": TAG + "0"}, {"target_commitish": "main"}, {"draft": True},
                        {"prerelease": False}, {"published_at": None}, {"immutable": True}, {"body": ""},
                        {"body": "prefix " + assets.MARKER}, {"body": assets.MARKER + "\n" + assets.MARKER},
                        {"body": assets.MARKER + "\n<!-- vortx-channel: latest-beta -->"},
                        {"body": assets.MARKER + "\n<!-- vortx-distribution: direct-test -->"},
                        {"body": assets.MARKER + "\n<!-- vortx-platforms: apple -->"}]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                assets.validate_release(release(**changes), RID, TAG, SOURCE)

    def test_only_exact_beta5_can_stage_before_publication(self):
        row = release(tag_name=LATEST, draft=True, published_at=None, body=assets.MARKER + "\n<!-- vortx-build: 314 -->")
        assets.validate_release(row, RID, LATEST, SOURCE, staging=True)
        with self.assertRaises(ValueError):
            assets.validate_release(row, RID, LATEST, SOURCE)
        for change in ({"tag_name": TAG}, {"published_at": "today"}, {"immutable": True}, {"draft": False},
                       {"body": row["body"].replace("314", "313")}, {"prerelease": False}, {"target_commitish": "main"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                assets.validate_release({**row, **change}, RID, LATEST, SOURCE, staging=True)
        with self.assertRaises(ValueError):
            assets.validate_release({**row, "tag_name": TAG}, RID, TAG, SOURCE, staging=True)
        frozen = release(tag_name=BETA4, body=row["body"].replace("314", "313"))
        assets.validate_release(frozen, RID, BETA4, SOURCE)
        with self.assertRaises(ValueError):
            assets.validate_release({**frozen, "body": row["body"]}, RID, BETA4, SOURCE)
        with self.assertRaises(ValueError):
            assets.validate_release({**frozen, "draft": True, "published_at": None}, RID, BETA4, SOURCE, staging=True)
        with self.assertRaisesRegex(ValueError, "only the reviewed current beta"):
            verify.source_contract(BETA4, SOURCE)

    def test_update_marker_cannot_advertise_a_different_build(self):
        self.assertEqual(assets.release_build(release()), "307")
        for suffix in ["", "<!-- vortx-build: 306 -->", "<!-- vortx-build: 0307 -->",
                       "<!-- vortx-build: 307 -->\n<!-- vortx-build: 307 -->"]:
            with self.subTest(suffix=suffix), self.assertRaises(ValueError):
                assets.release_build(release(body=assets.MARKER + "\n" + suffix))

    def test_trusted_exact_completed_dispatch(self):
        for lane in assets.WORKFLOWS:
            assets.validate_run(run(lane), plan(lane))
            for key, value in {"event": "push", "head_repository": {**REPO, "id": 112},
                               "repository": {**REPO, "full_name": "other/VortX"}, "head_branch": "main",
                               "head_sha": "2" * 40, "run_attempt": 1, "id": 818, "workflow_id": 32,
                               "path": ".github/workflows/fake.yml", "status": "waiting", "conclusion": "failure",
                               "display_title": "VortX prerelease 718"}.items():
                with self.subTest(lane=lane, key=key), self.assertRaises(ValueError):
                    assets.validate_run(run(lane, **{key: value}), plan(lane))

    def test_input_contract_is_explicit_and_exclusive(self):
        for lane in assets.WORKFLOWS:
            inputs = verify.expected_inputs(lane, TAG, RID)
            verify.validate_inputs(lane, TAG, RID, inputs)
            for extra in [{"publish_release": True}, {"prerelease_id": ""}, {"prerelease_id": RID},
                          {"release_tag": TAG if lane == "apple" else ""}, {"unknown": False},
                          {"native_only": False}, {"tvos_test_only": True}, {"resume_handoff": "123"}]:
                with self.subTest(lane=lane, extra=extra), self.assertRaises(ValueError):
                    verify.validate_inputs(lane, TAG, RID, {**inputs, **extra})

    def test_both_sources_and_reviewed_apple_packages_required(self):
        project = "\ntargets:\n" + "".join(
            f'  {name}:\n    CURRENT_PROJECT_VERSION: "307"\n    MARKETING_VERSION: "0.5.8"\n'
            for name in (*verify.direct.NATIVE_TARGETS, "VortXAetherKit"))
        gradle = 'versionCode = 307\nversionName = "0.5.8"\n'
        self.assertEqual(verify.source_build(TAG, project, gradle), "307")
        with self.assertRaises(ValueError):
            verify.source_build(TAG, project, gradle.replace("307", "306"))
        with self.assertRaises(ValueError):
            verify.source_build(TAG, project.replace("307", "306"), gradle.replace("307", "306"))
        with self.assertRaises(ValueError):
            verify.source_build(TAG, project.replace("VortXTopShelf:", "IncorrectTarget:", 1), gradle)
        with self.assertRaises(ValueError):
            verify.source_build("v0.5.9-beta.1", project, gradle)
        with patch.dict(verify.aether.PACKAGES_BY_REF, {}, clear=True), self.assertRaises(ValueError):
            verify.reviewed_tag(TAG)
        with patch.dict(verify.aether.PACKAGES_BY_REF, {"refs/tags/" + TAG: verify.aether.AETHER_7_82}):
            verify.reviewed_tag(TAG)


def current_jni_contents(source, engine, *, replace_removal=False, tag=TAG, replace_import=False):
    """Include the required mutation names and recompute both proof hashes."""
    d = verify.direct
    classes, subset, _, _ = d.jni_tables(tag)
    contents = fixtures.NativeBeta058Beta2Contract.jni_contents(
        tag, source, classes, subset, engine, toolchain="nightly-2026-12-13")
    suite = d.MUTATION_JNI_CLASS
    xml = f"test-results/testPlayDebugUnitTest/TEST-{suite}.xml"
    accepted = "reports/native-sync-host/host-jni-accepted.json"
    proof = json.loads(contents[accepted])
    names = proof["realJniCaseNames"][suite]
    extra = sorted(d.BETA058_4_MUTATION_CASES) if tag in (BETA4, LATEST) else []
    if replace_import:
        extra[extra.index("offlineTraktPreviewRechecksOwnerAndDoesNotReplayHistory")] = "another import"
    for index, name in enumerate([*extra, *sorted(d.BETA058_2_MUTATION_CASES),
                                  "another mutation" if replace_removal else
                                  "direct removal honours the exact reviewed installation and keeps configured peers"]):
        raw = contents[xml]
        old = f'name="{names[index]}"'.encode()
        assert raw.count(old) == 1
        contents[xml] = raw.replace(old, f'name="{name}"'.encode())
        names[index] = name
    proof["junitXmlSha256"][Path(xml).name] = hashlib.sha256(contents[xml]).hexdigest()
    contents[accepted] = json.dumps(proof).encode()
    return contents


class IncrementalEvidence(unittest.TestCase):
    def test_incremental_pin_and_roster_do_not_change_direct_releases(self):
        d = verify.direct
        self.assertEqual(verify.CURRENT, LATEST)
        self.assertEqual(assets.STAGED_TAG, LATEST)
        self.assertEqual(verify.ENGINE, d.receipt_engine(LATEST))
        self.assertEqual(d.receipt_engine(BETA4), verify.ENGINE)
        self.assertEqual(d.jni_tables(BETA4)[2:], (130, 75))
        self.assertEqual(d.jni_tables(LATEST), d.jni_tables(BETA4))
        self.assertNotEqual(verify.ENGINE, d.expected_engine(verify.BASELINE))
        self.assertEqual(d.jni_tables(verify.BASELINE)[2:], (119, 64))
        self.assertEqual(d.jni_tables(TAG)[2:], (120, 65))
        self.assertEqual(d.aether_resolutions(TAG), d.aether_resolutions(verify.BASELINE))
        for tag in (TAG, BETA4, LATEST):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                d.expected_engine(tag)
        for tag in (LATEST + "-candidate.1", "v0.5.8-beta.6"):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                d.receipt_engine(tag)
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                verify.reviewed_tag(tag)

    def test_beta4_and_beta5_require_history_cases_even_after_xml_is_rehashed(self):
        d = verify.direct
        for tag in (BETA4, LATEST):
            proof = current_jni_contents(SOURCE, verify.ENGINE, tag=tag)
            row = d.protected_android_gate(proof, tag, SOURCE)
            self.assertEqual((row["executed"], row["realJniCases"]), (130, 75))
            for change in (dict(replace_import=True), dict(replace_removal=True)):
                with self.subTest(tag=tag, change=change), self.assertRaises(ValueError):
                    d.protected_android_gate(current_jni_contents(SOURCE, verify.ENGINE, tag=tag, **change), tag, SOURCE)

    def test_android_regression_counts_are_bound_to_the_exact_tag(self):
        d = verify.direct
        stamp = "2026-12-15T01:11:00Z"
        step = {"started_at": stamp, "completed_at": stamp}
        suites = d.BETA058_ANDROID_SUITES
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "job.log"
            for tag, other, total in ((BETA4, LATEST, 488), (LATEST, BETA4, 505)):
                counts = [1] * (len(suites) - 1) + [total - len(suites) + 1]
                rows = [f"{stamp} Verified protected Android regression: {suite} ({n} cases); XML SHA256 {'d' * 64}"
                        for suite, n in zip(suites, counts)]
                rows.append(f"{stamp} Verified protected Android account setup and release regressions: {total} cases")
                log.write_text("\n".join(rows) + "\n")
                self.assertEqual(d.android_regression_proof(log, step, tag)["cases"], total)
                with self.assertRaisesRegex(ValueError, "regression roster differs"):
                    d.android_regression_proof(log, step, other)

    def test_same_size_substitution_and_old_proofs_do_not_admit_release(self):
        d = verify.direct
        row = d.protected_android_gate(current_jni_contents(SOURCE, d.receipt_engine(TAG)), TAG, SOURCE)
        self.assertEqual((row["executed"], row["realJniCases"]), (120, 65))
        old_classes, old_subset, _, _ = d.jni_tables(verify.BASELINE)
        old = fixtures.NativeBeta058Beta2Contract.jni_contents(
            verify.BASELINE, SOURCE, old_classes, old_subset, d.receipt_engine(TAG))
        for label, evidence in [
            ("old roster", old),
            ("different method", current_jni_contents(SOURCE, d.receipt_engine(TAG), replace_removal=True)),
            ("old engine", current_jni_contents(SOURCE, d.expected_engine(verify.BASELINE))),
            ("another revision", current_jni_contents("2" * 40, d.receipt_engine(TAG))),
        ]:
            with self.subTest(label=label), self.assertRaises(ValueError):
                d.protected_android_gate(evidence, TAG, SOURCE)

    def test_development_inputs_and_frozen_beta_receipts_have_exact_revisions(self):
        project = (ROOT / "app/project.yml").read_text()
        gradle = (ROOT / "android/app/build.gradle.kts").read_text()
        self.assertEqual(verify.source_build(LATEST, project, gradle), "314")
        old_project = project.replace('CURRENT_PROJECT_VERSION: "314"', 'CURRENT_PROJECT_VERSION: "313"')
        old_gradle = gradle.replace("versionCode = 314", "versionCode = 313")
        self.assertEqual(verify.source_build(BETA4, old_project, old_gradle), "313")
        with self.assertRaises(ValueError):
            verify.source_build(LATEST, old_project, old_gradle)
        with self.assertRaises(ValueError):
            verify.source_build(BETA4, project, gradle)
        # The published tag keeps its original proof. Pin the development inputs independently.
        historical = verify.direct.receipt_engine(TAG)
        self.assertEqual(historical, "fcd724faaa237604e6309a83b09c471b0d847dc8")
        development = "a3664c3cbea4d76655b3a3524178fcad5f6e7cdb"
        self.assertEqual(verify.ENGINE, development)
        for path, marker in [
            (assets.WORKFLOWS["apple"], "NORMAL_NATIVE_REVISION: "),
            (assets.WORKFLOWS["android"], "ref: "),
            (".github/workflows/android.yml", "ref: "),
            ("android/native-sync-hosted.init.gradle", 'receipt.engineSource != "'),
            ("android/owner-history-hosted.init.gradle", 'receipt.engineSource != "'),
        ]:
            with self.subTest(path=path):
                text = (ROOT / path).read_text()
                self.assertIn(marker + development, text)
                self.assertNotIn(marker + historical, text)
        accepted = (ROOT / "scripts/verify-native-android-artifacts.sh").read_text()
        for revision in (historical, development):
            self.assertIn(revision + ") abi_mode=protected-recovery ;;", accepted)


class Frameworks(unittest.TestCase):
    def test_live_abi_uses_a_dylib_and_the_packaged_sdk_uses_a_static_archive(self):
        d = verify.direct
        step = next(step for step in hosted_steps("apple") if step["name"] == d.BETA12_LIVE_ABI)
        proof = {"sdkArchiveSha256": "a" * 64, "sdkHeaderSha256": "b" * 64}
        line = "2026-12-15T01:11:00Z Verified unchanged "
        library = line + "library " + "c" * 64 + "\n"
        header = line + "header " + proof["sdkHeaderSha256"] + "\n"
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "job.log"
            log.write_text(library + header)
            verify.live_abi(log, step, proof)
            for bad in [header, library, library * 2 + header, library + header * 2,
                        library.replace("c" * 64, "c" * 63) + header, library + header.replace("b" * 64, "a" * 64)]:
                log.write_text(bad)
                with self.subTest(bad=bad), self.assertRaisesRegex(ValueError, "gate log marker"):
                    verify.live_abi(log, step, proof)

    def test_real_apple_log_requires_positive_playback_count_and_unchanged_test_source(self):
        d = verify.direct
        steps = {step["name"]: step for step in hosted_steps("apple")}
        markers = [d.BETA15_APPLE_UPDATE_MARKER, d.BETA15_APPLE_TRAILER_MARKER,
                   d.BETA15_APPLE_WATCHED_CALLSITE_MARKER, d.BETA15_APPLE_HOST_PREFS_MARKER,
                   "Protected Mac Aether link output sealed across final signing",
                   "PlaybackCompletionEvidenceTests: 30 checks passed", "app/Tests/VortxNativeLiveABITests.swift: OK"]
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "job.log"
            valid = "".join("2026-12-15T01:11:00Z " + marker + "\n" for marker in markers)
            log.write_text(valid)
            verify.apple_build_log(steps, log, TAG)
            history = ["Portable watch history round trips, escaping, limits, owner-free export and merge fields passed",
                       "PASS history import is scoped, repeatable, preserves newer progress and survives reopening"]
            tv_steps = {step["name"]: step for step in hosted_steps("apple", verify.DEVICE)}
            for tag, sequence in ((BETA4, steps), (LATEST, tv_steps)):
                with self.subTest(tag=tag), self.assertRaises(ValueError):
                    verify.apple_build_log(sequence, log, tag)
            log.write_text(valid + "".join("2026-12-15T01:11:00Z " + m + "\n" for m in history))
            verify.apple_build_log(steps, log, BETA4)
            verify.apple_build_log(tv_steps, log, LATEST)
            for marker in markers[-2:]:
                for replacement in ["", marker.replace("30", "0").replace(": OK", ": FAILED"), marker + "\n2026-12-15T01:11:00Z " + marker]:
                    log.write_text(valid.replace(marker, replacement))
                    with self.subTest(replacement=replacement), self.assertRaisesRegex(ValueError, "gate log marker"):
                        verify.verify_apple(plan(), {}, Path(temp), None, steps, log)
            log.write_text(valid)
            steps["Verify complete native engine ABI"]["number"] = 0
            with self.assertRaisesRegex(ValueError, "precede packaging"):
                verify.apple_build_log(steps, log, TAG)

    def test_aether_receipt_requires_future_tag_link_map_and_native_bytes(self):
        identity = {"schemaVersion": 1, "ref": "refs/tags/" + TAG, "sourceCommit": SOURCE, "workflowCommit": SOURCE,
                    "runId": 812, "attempt": 2}
        with tempfile.TemporaryDirectory() as temp:
            receipt = Path(temp) / "native-ios.json"
            receipt.write_bytes(b"native")
            report = {**identity, "key": "ios", "architecture": "arm64", "packageResolvedSha256": "a" * 64,
                      "resolutionReceiptSha256": "b" * 64, "nativeAppReceiptSha256": verify.direct.digest(receipt),
                      "aetherLinkMapSha256": "c" * 64, "provider": {}, "binaries": {}}
            def check(row):
                verify.aether_receipt("ios", row, identity, "a" * 64, "b" * 64, receipt)
            check(report)
            for changes in [{"aetherLinkMapSha256": "bad"}, {"nativeAppReceiptSha256": "d" * 64},
                            {"ref": "refs/tags/" + verify.BASELINE}, {"schemaVersion": True}, {"extra": 1}]:
                with self.subTest(changes=changes), self.assertRaises(ValueError):
                    check({**report, **changes})
            del report["aetherLinkMapSha256"]
            with self.assertRaises(ValueError):
                check(report)

    @patch.dict(verify.aether.PACKAGES_BY_REF, {"refs/tags/v0.0.0-candidate.1": dict(verify.aether.AETHER_7_85)})
    def test_exact_apple_payload_and_framework_binding(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp)
            for key, (platform, variant) in verify.direct.BETA12_AETHER_APPS.items():
                libraries, payload = {}, {}
                for name in verify.direct.BETA12_AETHER_BINARIES:
                    prefix = "Contents/Frameworks/" if key == "macos" else "Frameworks/"
                    relative = f"{prefix}{name}.framework/{name}"
                    file = app / relative
                    file.parent.mkdir(exist_ok=True, parents=True)
                    file.write_bytes(b"FelCurveLookahead\0DolbyVisionStillConverter\0DTSXObjectAudioDecoder"
                                     b"\0DoviFelComposer\0DualLayerVideoDecoder" if name == "VortXAetherKit" else b"fixture")
                    libraries[name] = {"path": relative, "architectures": ["arm64"], "rawSha256": verify.direct.digest(file),
                                       "normalizedSha256": "4" * 64}
                    payload[relative] = {"sha256": "4" * 64}
                provider = {"platform": platform, "variant": variant, "libraryIdentifier": "apple-arm64",
                            "upstreamSha256": "5" * 64, "processedSha256": "6" * 64, "arm64Sha256": "7" * 64}
                proof = {"ref": "refs/tags/v0.0.0-candidate.1", "provider": provider, "binaries": libraries}
                verify.frameworks(key, proof, payload, app)
                kit = libraries["VortXAetherKit"]
                binary = app / kit["path"]
                original = binary.read_bytes()
                for altered, reason in ((original.replace(b"DoviFelComposer", b""), "missing release Aether"),
                                        (original + b"\0TrueHDObjectAudioDecoder", "unapproved TrueHD")):
                    binary.write_bytes(altered)
                    digest = verify.direct.digest(binary)
                    changed = {**kit, "rawSha256": digest, "normalizedSha256": digest}
                    report = {**proof, "binaries": {**libraries, "VortXAetherKit": changed}}
                    with self.subTest(key=key, reason=reason), self.assertRaisesRegex(ValueError, reason):
                        verify.frameworks(key, report, {**payload, kit["path"]: {"sha256": digest}}, app)
                binary.write_bytes(original)
                for field in ("libraryIdentifier", "upstreamSha256", "processedSha256", "arm64Sha256"):
                    incomplete = {k: v for k, v in provider.items() if k != field}
                    for row in (incomplete, {**provider, field: "../bad"}):
                        with self.subTest(key=key, field=field), self.assertRaises(ValueError):
                            verify.frameworks(key, {**proof, "provider": row}, payload)
                for row in ({**libraries[name], "rawSha256": "bad"}, {**libraries[name], "extra": 1}):
                    with self.assertRaises(ValueError):
                        verify.frameworks(key, {**proof, "binaries": {**libraries, name: row}}, payload)
                previous = file.read_bytes()
                file.write_bytes(b"tampered")
                with self.assertRaises(ValueError):
                    verify.frameworks(key, proof, payload, app)
                file.write_bytes(previous)
                libraries[name]["path"] = "../untrusted"
                with self.assertRaises(ValueError):
                    verify.frameworks(key, proof, payload, app)


class Transport(unittest.TestCase):
    def test_public_readback_is_anonymous_bounded_and_checked(self):
        with tempfile.TemporaryDirectory() as directory:
            file = Path(directory) / "SHA256SUMS-apple.txt"
            file.write_bytes(b"ABC")
            fixtures.check_public_transport(self, lambda: assets.readback(TAG, file),
                                            f"https://github.com/VortXTV/VortX/releases/download/{TAG}/{file.name}")
            with patch.object(subprocess, "Popen") as start:
                with self.assertRaises(ValueError):
                    assets.readback(TAG + "/other", file)
                start.assert_not_called()

    def test_upload_is_create_only_and_does_not_redirect_or_expose_credentials(self):
        file = Path("VortX-ios.ipa")
        with patch.dict(os.environ, {"GH_TOKEN": "fixture-only"}), patch.object(subprocess, "check_output") as send:
            for code in (b"201", b"422"):
                send.return_value = code
                assets.upload(RID, file)
            command = send.call_args.args[0]
            self.assertEqual(command[:2], ["curl", "-q"])
            self.assertEqual(command[-1],
                             f"https://uploads.github.com/repos/VortXTV/VortX/releases/{RID}/assets?name={file.name}")
            self.assertEqual(command[command.index("--proto") + 1], "=https")
            self.assertEqual(command[command.index("--request") + 1], "POST")
            self.assertEqual(command[command.index("--upload-file") + 1], str(file))
            self.assertNotIn("--location", command)
            self.assertNotIn("-L", command)
            self.assertNotIn("fixture-only", str(command))
            self.assertEqual(set(send.call_args.kwargs["env"]), {"PATH"})
            self.assertEqual(send.call_args.kwargs["input"], b"Authorization: Bearer fixture-only\n")
            for code in (b"200", b"302", b"401", b"500"):
                send.return_value = code
                with self.assertRaises(ValueError):
                    assets.upload(RID, file)
            send.reset_mock()
            with self.assertRaises(ValueError):
                assets.upload(RID, Path("bad.ipa&name=other.ipa"))
            with self.assertRaises(ValueError):
                assets.upload(True, file)
            send.assert_not_called()


def apple_recovery():
    return {**plan(), "release_id": assets.RECOVERY_ID, "attempt": 1, "workflow_id": 293211344,
            "recovery": dict(assets.RECOVERY)}


class AppleRecovery(unittest.TestCase):
    def test_recovery_only_binds_one_hosted_apple_dispatch(self):
        p = apple_recovery()
        repo = {**REPO, "id": 1261501126}
        ref = "v0.5.8-beta.3-candidate.1"
        job = run("apple", head_branch=ref, repository=repo, head_repository=repo,
                  run_attempt=1, workflow_id=293211344, display_title="VortX prerelease 487223362")
        unbound = {k: v for k, v in p.items() if k != "recovery"}
        with self.assertRaises(ValueError):
            assets.validate_run(job, unbound)
        unbound["tag"] = ref
        verify.bind_recovery(unbound)
        self.assertEqual(unbound, p)
        assets.validate_plan(p)
        assets.validate_run(job, p)
        for change in (dict(tag=ref), dict(lane="android"), dict(attempt=2), dict(release_id=RID),
                       dict(source=assets.RECOVERY["release_source"]), dict(build="308"),
                       dict(workflow_id=31), dict(recovery={**p["recovery"], "test_source": SOURCE})):
            with self.subTest(change=change), self.assertRaises(ValueError):
                assets.validate_plan({**p, **change})
        for change in (dict(head_branch=TAG), dict(head_branch=ref[:-1]+"2"), dict(head_sha="a"*40),
                       dict(repository=REPO, head_repository=REPO), dict(path=assets.WORKFLOWS["android"])):
            with self.subTest(change=change), self.assertRaises(ValueError):
                assets.validate_run({**job, **change}, p)
        with self.assertRaises(ValueError):
            verify.reviewed_tag(ref)

    def test_recovery_rechecks_both_refs_and_all_android_assets(self):
        p = apple_recovery()
        android = sorted([*assets.packages(TAG, "android").values(), *assets.metadata("android")])
        entries = [[name, i, 123, "sha256:" + "5"*64] for i, name in enumerate(android, 1)]
        inventory = hashlib.sha256(json.dumps(entries, separators=(",", ":")).encode()).hexdigest()
        rows = [dict(name=name, id=i, size=size, digest=d, state="uploaded") for name, i, size, d in entries]
        original = p["recovery"]["release_source"]
        row = release(id=p["release_id"], target_commitish=original, assets=rows)
        refs = {"git/ref/tags/" + TAG: {"object": {"type": "commit", "sha": original}},
                "git/ref/tags/" + assets.build_tag(p): {"object": {"type": "commit", "sha": SOURCE}},
                "releases/" + str(p["release_id"]): row}
        with patch.object(assets, "api", side_effect=refs.__getitem__), patch.object(assets, "ANDROID_INVENTORY", inventory):
            assets.checked_release(p)
            for tag in (TAG, assets.build_tag(p)):
                with patch.dict(refs["git/ref/tags/" + tag]["object"], sha="0"*40), self.assertRaises(ValueError):
                    assets.checked_release(p)
            for entry in rows:
                for key, value in (("id", 999), ("size", 1), ("digest", "sha256:"+"6"*64)):
                    with patch.dict(entry, {key: value}), self.assertRaises(ValueError):
                        assets.checked_release(p)
            with patch.dict(row, assets=rows[1:]), self.assertRaises(ValueError):
                assets.checked_release(p)

    def test_dispatch_fails_on_different_parent_app_tool_mode_or_pin(self):
        parent = assets.RECOVERY["test_source"]
        head = ("parent " + parent + "\n\nmessage").encode()
        controls = b"".join(b"100644 blob " + b"1"*40 + b"\t" + path.encode() + b"\0"
                            for path in sorted(verify.RECOVERY_CONTROLS))
        app = b"100644 blob " + b"2"*40 + b"\tapp/project.yml\0"
        tree = app + controls
        with patch.dict(os.environ, GITHUB_EVENT_NAME="workflow_dispatch"), \
             patch.object(verify, "RECOVERY_TREE", hashlib.sha256(app).hexdigest()), \
             patch.object(assets, "api", return_value={"content": verify.base64.b64encode((SOURCE+"\n").encode())}):
            with patch.object(verify, "git", side_effect=[head, tree]):
                verify.recovery_source(SOURCE)
            for commit, files, sha in ((head, tree, "0"*40), (b"parent bad", tree, SOURCE),
                                       (b"parent bad\n"+head, tree, SOURCE), (head, controls, SOURCE),
                                       (head, tree.replace(b"project.yml", b"player.yml"), SOURCE),
                                       (head, tree.replace(b"100644", b"100755"), SOURCE), (head, app, SOURCE)):
                with patch.object(verify, "git", side_effect=[commit, files]), self.assertRaises(ValueError):
                    verify.recovery_source(sha)


class Workflow(unittest.TestCase):
    def test_completion_does_not_run_untrusted_code_or_modify_release_state(self):
        text = (ROOT / ".github/workflows/prerelease-assets.yml").read_text()
        for check in ("types: [completed]", "github.event.workflow_run.event == 'workflow_dispatch'",
                      "github.event.workflow_run.head_repository.full_name == 'VortXTV/VortX'",
                      "github.event.workflow_run.conclusion == 'success'", "github.ref == 'refs/heads/main'",
                      "permissions: {}", "environment: release-approval", "queue: max",
                      "cancel-in-progress: false", "verify_prerelease_build.py verify"):
            self.assertIn(check, text)
        writer = text.split("\n  attach:\n")[1]
        self.assertNotIn("actions/checkout", writer)
        self.assertIn(hashlib.sha256((ROOT / "scripts/prerelease_assets.py").read_bytes()).hexdigest(), writer)
        self.assertEqual(text.count("contents: write"), 1)
        self.assertNotRegex(text, r"(?:secrets[.]|workflow_dispatch:|--clobber|gh release|feed-artifact|repository_dispatch)")
        self.assertNotRegex((ROOT / "scripts/prerelease_assets.py").read_text(), r'"(?:DELETE|PATCH|PUT)"')

    def test_suppressed_or_mismatched_job_outputs_fail_before_write_access(self):
        text = (ROOT / ".github/workflows/prerelease-assets.yml").read_text()
        self.assertIn("\n  validate-output:\n", text)
        validator, writer = text.split("\n  validate-output:\n")[1].split("\n  attach:\n")
        self.assertIn("needs: verify", validator)
        self.assertIn("permissions: {}", validator)
        self.assertNotIn("if:", validator)
        for binding in ("PLAN: ${{ needs.verify.outputs.plan }}", "TAG: ${{ needs.verify.outputs.tag }}",
                        "RUN_TAG: ${{ github.event.workflow_run.head_branch }}"):
            self.assertIn(binding, validator)
        self.assertIn("needs: [verify, validate-output]", writer)
        self.assertNotIn("if:", writer)
        command = textwrap.dedent(validator.split("        run: |\n")[1])
        for tag in (TAG, "", TAG + "0"):
            for payload in (json.dumps(plan()), "", "{}"):
                result = subprocess.run(["bash", "-euc", command], capture_output=True,
                                        env=dict(os.environ, TAG=tag, PLAN=payload, RUN_TAG=TAG))
                self.assertEqual(result.returncode == 0, tag == TAG and payload == json.dumps(plan()), result.stderr)

    def test_recovery_outputs_must_match_the_public_and_hosted_identities(self):
        text = (ROOT / ".github/workflows/prerelease-assets.yml").read_text()
        validator = text.split("\n  validate-output:\n")[1].split("\n  attach:\n")[0]
        command = textwrap.dedent(validator.split("        run: |\n")[1])
        p = apple_recovery()
        env = dict(os.environ, TAG=TAG, RUN_TAG=assets.build_tag(p), RUN_SHA=SOURCE, PLAN=json.dumps(p))
        for override in ({}, dict(TAG=""), dict(RUN_TAG=TAG), dict(RUN_SHA="0"*40), dict(PLAN=""),
                         dict(PLAN=json.dumps(plan())), dict(PLAN=json.dumps({**p, "lane": "android"})),
                         dict(PLAN=json.dumps({**p, "release_id": RID})), dict(RUN_TAG=assets.build_tag(p)[:-1]+"2")):
            result = subprocess.run(["bash", "-euc", command], capture_output=True, env={**env, **override})
            self.assertEqual(result.returncode == 0, not override, result.stderr)

    def test_legacy_drafts_are_exclusive_and_regressions_run(self):
        for lane, filename in assets.WORKFLOWS.items():
            workflow = (ROOT / filename).read_text()
            self.assertIn("environment: engine-ci", workflow)
            start = "  attach-release:" if lane == "apple" else "- name: Create or append to the draft release"
            condition = workflow.split(start)[1].split("    concurrency:" if lane == "apple" else "        env:")[0]
            for tag in (BETA4, LATEST):
                self.assertIn(f"github.ref != 'refs/tags/{tag}' && inputs.release_tag != '{tag}'", condition)
            self.assertIn("VortX prerelease {0}", workflow)
            self.assertIn("verify_prerelease_build.py dispatch " + lane, workflow)
            self.assertLess(workflow.index("verify_prerelease_build.py dispatch " + lane),
                            workflow.index("      - name: Preflight the engine token"))
            if lane == "apple":
                self.assertIn("!inputs.prerelease_id", workflow.split("  attach-release:")[1].split("    concurrency:")[0])
                self.assertIn("verify_prerelease_build.py published", workflow)
                self.assertIn("!contains(github.event.release.body, 'vortx-distribution: incremental-beta')", workflow)
                guards = ("Apple legacy archive recovery", "Apple update checking and presentation",
                          "Apple trailer seek containment", "Apple short playback history")
            else:
                self.assertIn("inputs.prerelease_id == ''", workflow.split("- name: Create or append to the draft release")[1].split("        env:")[0])
                guards = ("Android backup format and CAS", "Android account setup and release regressions")
            for guard in guards:
                block = workflow.split("- name: Verify protected " + guard + "\n")[1].split("        run:")[0]
                self.assertIn("inputs.prerelease_id != ''", block)
            required, skipped = verify.required_steps(lane)
            for name in (*required, *skipped):
                self.assertIn("      - name: " + name + "\n", workflow)

    def test_missing_or_failed_build_step_blocks_attachment(self):
        for lane in assets.WORKFLOWS:
            required, skipped = verify.required_steps(lane)
            steps = [{"name": name, "status": "completed", "conclusion": "success"} for name in required]
            steps += [{"name": name, "status": "completed", "conclusion": "skipped"} for name in skipped]
            job = {"name": verify.direct.LANES[lane][1], "run_id": 812, "run_attempt": 2, "head_sha": SOURCE,
                   "status": "completed", "conclusion": "success", "steps": steps}
            verify.job_steps([job], plan(lane))
            for change in [steps[1:], steps + [steps[0]], [{**steps[0], "conclusion": "skipped"}, *steps[1:]],
                           [*steps[:-1], {**steps[-1], "conclusion": "success"}]]:
                with self.assertRaises(ValueError):
                    verify.job_steps([{**job, "steps": change}], plan(lane))
            with self.assertRaises(ValueError):
                verify.job_steps([job, {"name": "attach-release", "conclusion": "success"}], plan(lane))


    def test_current_apple_build_binds_five_producers_and_assembler_to_one_attempt(self):
        candidate = {**plan(), "tag": LATEST, "attempt": 1, "build": "314"}
        jobs = []
        for number, role in enumerate(("build-tvos", "ios-device", "macos-device",
                                       "tvos-simulator", "ios-simulator", "assemble-apple"), start=1):
            required, skipped = verify.apple_steps(role)
            self.assertFalse(set(required) & set(skipped))
            steps = [{"name": name, "status": "completed", "conclusion": "success"} for name in required]
            steps += [{"name": name, "status": "completed", "conclusion": "skipped"} for name in skipped]
            jobs.append({"id": number, "name": role, "run_id": 812, "run_attempt": 1, "head_sha": SOURCE,
                         "status": "completed", "conclusion": "success", "steps": steps})
        primary, _ = verify.job_steps(list(reversed(jobs)), candidate)
        self.assertEqual(primary, jobs[0])
        for i, job in enumerate(jobs):
            others = jobs[:i] + jobs[i+1:]
            for invalid in (others, [*jobs, job], [*jobs, {**job, "conclusion": "skipped"}],
                            [*jobs, {**job, "name": "unexpected"}]):
                with self.assertRaises(ValueError):
                    verify.job_steps(invalid, candidate)
            for change in ({"run_attempt": 2}, {"run_id": 813}, {"head_sha": "3" * 40}, {"status": "queued"},
                           {"id": others[0]["id"]}, {"conclusion": "failure"}, {"conclusion": "skipped"},
                           {"steps": jobs[(i + 1) % len(jobs)]["steps"]}):
                with self.assertRaises(ValueError):
                    verify.job_steps([*others, {**job, **change}], candidate)
            for step in job["steps"]:
                rest = [s for s in job["steps"] if s is not step]
                other = "success" if step["conclusion"] == "skipped" else "skipped"
                for changed in (rest, [*rest, step, step], [*rest, {**step, "conclusion": other}]):
                    with self.subTest(role=job["name"], step=step["name"]), self.assertRaises(ValueError):
                        verify.job_steps([*others, {**job, "steps": changed}], candidate)

        assembling = [*jobs[:-1], {**jobs[-1], "status": "in_progress", "conclusion": None, "steps": []}]
        _, results = verify.job_steps(assembling, candidate, assembling=True)
        self.assertEqual(set(results), set(verify.PARTS))
        for invalid in (assembling, [*assembling, jobs[-1]]):
            with self.assertRaises(ValueError):
                verify.job_steps(invalid, candidate)
        with self.assertRaises(ValueError):
            verify.job_steps(assembling[:-1], candidate, assembling=True)
        trial = {**candidate, "trial": True}
        with self.assertRaises(ValueError):
            verify.job_steps(assembling, trial, assembling=True)
        for job in assembling[:-1]:
            next(step for step in job["steps"] if step["name"] == verify.ADMIT)["conclusion"] = "skipped"
        verify.job_steps(assembling, trial, assembling=True)
        with self.assertRaises(ValueError):
            verify.job_steps(assembling, candidate, assembling=True)

    def test_current_apple_set_includes_six_link_records_and_only_the_four_boxed_apps(self):
        root = Path("apple-parts")
        parts = verify.apple_part_index(root)
        self.assertEqual(set(parts) | {"SHA256SUMS-ci.txt"}, verify.direct.file_matrix(LATEST, assets.version(LATEST))[1])
        self.assertEqual(len(parts), 17)
        for role, keys in verify.PARTS.items():
            for key in keys:
                self.assertEqual(parts[f"native-{key}.json"], root / role / f"native-{key}.json")
            names = verify.apple_part_names(role)
            if role in verify.SIMULATORS:
                self.assertEqual(names, {"native-build-inputs.json", "aether-resolved.json",
                                         f"native-{role}.json", f"aether-{role}.json"})
            self.assertFalse(any(name.endswith((".app", ".dSYM", ".a", ".h")) for name in names))
        self.assertEqual(parts["VortX-iOS-ci.ipa"].parent.name, "ios-device")
        self.assertEqual(parts["VortX-macOS-ci.dmg"].parent.name, "macos-device")

    def test_collect_apple_rejects_link_and_unexpected_evidence_and_ignores_rest_of_build_tree(self):
        role = "ios-simulator"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            aether, out = root / "aether", root / "out"
            aether.mkdir()
            out.mkdir()
            for name in verify.apple_part_names(role):
                ((aether if name.startswith("aether-") else out) / name).write_text("{}")
            (out / "symbols.dSYM").write_text("private")
            verify.collect_apple(role, out, aether, root / "ok")
            self.assertEqual({path.name for path in (root / "ok").iterdir()}, verify.apple_part_names(role))
            extra = aether / "extra.json"
            extra.write_text("{}")
            with self.assertRaises(ValueError):
                verify.collect_apple(role, out, aether, root / "extra")
            extra.unlink()
            receipt = out / "native-ios-simulator.json"
            receipt.unlink()
            receipt.symlink_to(out / "native-build-inputs.json")
            with self.assertRaises(ValueError):
                verify.collect_apple(role, out, aether, root / "link")

    def test_apple_assembler_and_every_original_part_require_their_own_upload_log(self):
        candidate = {**plan(), "tag": LATEST, "build": "314"}
        workflow, _, handoff, _, _ = verify.direct.LANES["apple"]
        jobs, downloads = [], {}
        responses = {f"actions/workflows/{workflow}": {"id": 31, "path": assets.WORKFLOWS["apple"]}}
        markers = {
            "macos-device": "Protected Mac Aether link output sealed across final signing",
            "tvos-simulator": "launch smoke verified: com.stremiox.tv process 123 remained alive with no new VortX crash report",
            "ios-simulator": "iOS-simulator link + dSYM gate passed: no newer-minOS, no missing-OSO",
        }
        for number, role in enumerate((*verify.PARTS, verify.ASSEMBLER), start=1):
            steps = hosted_steps("apple", role)
            stamp = steps[-1]["started_at"]
            jobs.append({"id": number, "name": role, "status": "completed", "conclusion": "success", "run_id": 812,
                         "run_attempt": 2, "head_sha": SOURCE, "steps": steps})
            if role == verify.ASSEMBLER:
                name = handoff
                members = verify.direct.file_matrix(LATEST, assets.version(LATEST))[1]
                messages = []
            else:
                name = f"VortX-Apple-{role}-part-812-2"
                members = verify.apple_part_names(role)
                messages = [verify.admission_marker(candidate)]
                if role in markers:
                    messages.append(markers[role])
            output = io.BytesIO()
            with zipfile.ZipFile(output, "w") as zipped:
                for member in members:
                    zipped.writestr(member, member)
            body = output.getvalue()
            sha = hashlib.sha256(body).hexdigest()
            aid = 100 + number
            artifact = {"name": name, "id": aid, "expired": False, "digest": "sha256:" + sha,
                        "size_in_bytes": len(body), "created_at": stamp, "workflow_run": {
                            "id": 812, "head_branch": LATEST, "head_sha": SOURCE, "repository_id": 111, "head_repository_id": 111}}
            responses[f"actions/runs/812/artifacts?name={name}&per_page=100"] = {"total_count": 1, "artifacts": [artifact]}
            responses[f"actions/artifacts/{aid}"] = artifact
            downloads[f"actions/artifacts/{aid}/zip"] = body
            messages += [f"SHA256 digest of uploaded artifact is {sha}",
                         f"Artifact {name} successfully finalized. Artifact ID {aid}",
                         f"Artifact {name} has been successfully uploaded! Final size is {len(body)} bytes. Artifact ID is {aid}"]
            downloads[f"actions/jobs/{number}/logs"] = "".join(f"{stamp} {line}\n" for line in messages).encode()
        responses["actions/runs/812/attempts/2/jobs?per_page=100"] = {"total_count": len(jobs), "jobs": jobs}

        def check():
            with tempfile.TemporaryDirectory() as tmp, patch.object(assets, "api", responses.__getitem__), \
                    patch.object(verify.direct, "api_download", lambda key, path, limit: path.write_bytes(downloads[key])):
                result = candidate.copy()
                steps, log = verify.authenticate(run("apple", head_branch=LATEST), result, Path(tmp))
                self.assertEqual(result["artifact"], 106)
                self.assertEqual(log.name, "build-tvos.log")
                self.assertIn(verify.direct.BETA12_APPLE_EVIDENCE, steps)
                self.assertEqual(len(list((Path(tmp) / "apple").iterdir())), 18)
        check()
        for job in jobs:
            key = f"actions/jobs/{job['id']}/logs"
            for needle in [b"SHA256 digest", markers.get(job["name"], "Artifact ID").encode()]:
                with self.subTest(role=job["name"], needle=needle), \
                        patch.dict(downloads, {key: downloads[key].replace(needle, b"absent")}), self.assertRaises(ValueError):
                    check()
            pointer = responses[f"actions/artifacts/{job['id'] + 100}"]["workflow_run"]
            for field, bad in (("head_branch", "main"), ("head_sha", "0" * 40), ("id", 811), ("head_repository_id", 110)):
                with self.subTest(role=job["name"], field=field), patch.dict(pointer, {field: bad}), self.assertRaises(ValueError):
                    check()

    def test_actual_apple_dispatch_and_aether_receipt_keep_opt_in_separate(self):
        workflow = (ROOT / assets.WORKFLOWS["apple"]).read_text()

        def script(name):
            step = workflow.split("      - name: " + name + "\n", 1)[1].split("\n      - name:", 1)[0]
            return textwrap.dedent(step.split("        run: |\n", 1)[1])

        record = script("Record artifact-only dispatch inputs for hosted beta verification")
        admit = script("Resolve pinned Apple Aether release packages")
        admit = admit[admit.index('if [ "$GITHUB_REF" != refs/tags/v0.5.7 ];'):admit.index('test "$BUILD_SOURCE_SHA"')]
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            (directory / "out").mkdir()
            for rid in ("", str(RID)):
                inputs = {**verify.direct.APPLE_INPUTS, "prerelease_id": rid}
                env = dict(os.environ, GITHUB_REF="refs/tags/" + TAG, GITHUB_SHA=SOURCE, GITHUB_RUN_ID="812",
                           BUILD_SOURCE_SHA=SOURCE, GITHUB_RUN_ATTEMPT="2", GITHUB_EVENT_NAME="workflow_dispatch",
                           DISPATCH_INPUTS_JSON=json.dumps(inputs), PRERELEASE_ID=rid)
                subprocess.run(["bash", "-euc", record + "\n" + admit], env=env, cwd=temp, check=True)
                receipt = json.loads((directory / "out/native-ci-dispatch.json").read_bytes())
                self.assertEqual(receipt["inputs"], inputs if rid else verify.direct.APPLE_INPUTS)
                wrong = subprocess.run(["bash", "-euc", admit], env={**env, "PRERELEASE_ID": "901"}, cwd=temp)
                self.assertNotEqual(wrong.returncode, 0)


class Attach(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.remote = {}
        self.writes = []

    def stage(self, lane):
        payload = plan(lane)
        directory = self.root / lane
        directory.mkdir(exist_ok=True)
        for name in payload["files"]:
            (directory / name).write_bytes(name.encode())
        return payload, directory

    def state(self, payload):
        return release(assets=[{"id": i + 111, "name": name, "state": "uploaded", "size": len(data),
                               "digest": "sha256:" + hashlib.sha256(data).hexdigest()}
                              for i, (name, data) in enumerate(self.remote.items())])

    def upload(self, rid, file):
        self.assertEqual(rid, RID)
        self.assertNotIn(file.name, self.remote)
        self.writes.append(file.name)
        self.remote[file.name] = file.read_bytes()

    def readback(self, tag, file):
        self.assertEqual(tag, TAG)
        self.assertEqual(self.remote[file.name], file.read_bytes())

    def attach(self, payload, directory, **options):
        with patch.object(assets, "current", side_effect=options.get("current", self.state)), \
             patch.object(assets, "upload", side_effect=options.get("upload", self.upload)), \
             patch.object(assets, "readback", side_effect=options.get("readback", self.readback)):
            assets.attach(payload, directory)

    def test_frozen_beta4_cannot_receive_new_attachments(self):
        payload, directory = self.stage("apple")
        payload.update(tag=BETA4, build="313")
        with self.assertRaisesRegex(ValueError, "Beta 4 attachments are frozen"):
            self.attach(payload, directory)
        self.assertEqual(self.writes, [])

    def test_draft_requires_authenticated_reads_before_publication_and_cannot_be_replaced(self):
        def staged(payload):
            return {**self.state(payload), "tag_name": LATEST, "published_at": None, "draft": True,
                    "body": assets.MARKER + "\n<!-- vortx-build: 314 -->"}
        def read(asset, file):
            self.assertEqual(asset["name"], file.name)
            self.assertEqual(self.remote[file.name], file.read_bytes())
        for lane in ("apple", "android"):
            payload, directory = self.stage(lane)
            payload.update(tag=LATEST, build="314")
            with patch.object(assets, "draft_readback", side_effect=read) as inspect:
                self.attach(payload, directory, current=staged)
                self.assertEqual(inspect.call_count, len(payload["files"]) + 2)
            with self.assertRaises(ValueError):
                self.attach(payload, directory, current=lambda p: {**staged(p), "draft": False})
        self.assertEqual(len(self.remote), 11)
        self.assertEqual(len(self.writes), 11)
        row = {**staged(payload), "draft": False, "published_at": "2026-12-28T18:00:00Z"}
        plans = {lane: json.loads(self.remote[assets.metadata(lane)[1]]) for lane in assets.WORKFLOWS}
        def download(endpoint, path, size, accept):
            self.assertEqual(accept, "application/octet-stream")
            path.write_bytes(self.remote[path.name])
        with patch.object(verify.direct, "api_download", side_effect=download), \
             patch.object(assets, "release", return_value=row), patch.object(assets, "public_readback") as check:
            verify.verify_public_files(row, SOURCE)
            self.assertEqual({call.args[1] for call in check.call_args_list}, set(self.remote))
        self.assertEqual(len(verify.distribution(row, SOURCE, plans)), 11)
        for altered in ([*row["assets"][:-1]], [{**row["assets"][0], "digest": "sha256:" + "0"*64}, *row["assets"][1:]]):
            with self.assertRaises(ValueError):
                verify.distribution({**row, "assets": altered}, SOURCE, plans)
        with self.assertRaises(ValueError):
            verify.distribution(row, "a" * 40, plans)

    def test_independent_lanes_are_additive_and_replay_safe(self):
        for lane in ("android", "apple"):
            payload, directory = self.stage(lane)
            self.attach(payload, directory)
            count = len(self.writes)
            self.attach(payload, directory)
            self.assertEqual(len(self.writes), count)
        self.assertEqual(len(self.remote), 11)
        self.assertIn("VortX-0.5.8-full-mpv-universal.apk", self.remote)
        self.assertIn(f"VortX-tvOS-{TAG}-ci.ipa", self.remote)
        self.assertTrue(all(not name.startswith("native-") for name in self.remote))

    def test_partial_upload_can_resume_but_conflict_fails_before_any_write(self):
        payload, directory = self.stage("apple")
        def interrupt(rid, file):
            if len(self.writes) == 2:
                raise OSError("offline")
            self.upload(rid, file)
        with self.assertRaises(OSError):
            self.attach(payload, directory, upload=interrupt)
        self.assertEqual(len(self.remote), 2)
        self.attach(payload, directory)
        self.assertEqual(len(self.remote), 6)
        self.remote[self.writes[-1]] = b"conflict"
        self.remote.pop(self.writes[0])
        self.writes.clear()
        with self.assertRaises(ValueError):
            self.attach(payload, directory)
        self.assertEqual(self.writes, [])

    def test_release_movement_and_wrong_public_bytes_fail(self):
        payload, directory = self.stage("android")
        def changed(payload):
            return {**self.state(payload), "draft": bool(self.writes)}
        with self.assertRaises(ValueError):
            self.attach(payload, directory, current=changed)
        self.assertEqual(len(self.writes), 1)
        with self.assertRaisesRegex(ValueError, "wrong bytes"):
            self.attach(payload, directory, readback=lambda *_: (_ for _ in ()).throw(ValueError("wrong bytes")))

    def test_no_unexpected_asset_or_source_can_reach_upload(self):
        payload, directory = self.stage("apple")
        for bad in [{"build": "306"}, {"release_id": True}, {"tag": "v0.5.8-beta.2"},
                    {"files": {**payload["files"], "../bad": {}}}, {"files": {}}]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.attach({**payload, **bad}, directory)
        self.remote["rogue.bin"] = b"extra"
        with self.assertRaises(ValueError):
            self.attach(payload, directory)
        self.assertEqual(self.writes, [])

    def test_complete_hosted_android_run_and_tampered_handoff(self):
        # Use the real metadata, upload-log, archive, tag, checksum and routing checks.
        # Stand in for network I/O and external package tools. Parse the exact JNI fixture and regression logs.
        tag, rid, source = TAG, RID, SOURCE
        job_run = run("android")
        snapshot = plan("android")
        d = verify.direct
        evidence = current_jni_contents(source, d.receipt_engine(tag))
        stamp = "2026-12-15T01:11:00Z"
        job = {"name": "release-android", "run_id": 812, "run_attempt": 2, "head_sha": source, "id": 32,
               "status": "completed", "conclusion": "success",
               "steps": hosted_steps("android")}
        handoff = io.BytesIO()
        with zipfile.ZipFile(handoff, "w") as zipped:
            sums = ""
            for name in assets.packages(tag, "android"):
                payload = io.BytesIO()
                with zipfile.ZipFile(payload, "w") as apk:
                    for abi in ("arm64-v8a", "armeabi-v7a", "x86_64"):
                        prefix = "base/" if name.endswith(".aab") else ""
                        apk.writestr(f"{prefix}lib/{abi}/libvortx_ffi.so", "fixture")
                data = payload.getvalue()
                zipped.writestr(name, data)
                sums += f"{hashlib.sha256(data).hexdigest()}  {name}\n"
            zipped.writestr("SHA256SUMS-android.txt", sums)
            zipped.writestr("SIGNING_PROVENANCE.txt", "\n".join([
                f"release tag: {tag}", f"release tag commit: {source}", f"source commit: {source}",
                "native engine source commit: " + d.receipt_engine(tag), "native engine Cargo features: jni,server,resource-host",
                "workflow run: https://github.com/VortXTV/VortX/actions/runs/812", "workflow run attempt: 2",
                "Android versionName: 0.5.8", "Android versionCode: 307"]))
        size, sha = len(handoff.getvalue()), hashlib.sha256(handoff.getvalue()).hexdigest()
        artifact = {"id": 414, "name": "VortX-Android-release", "size_in_bytes": size, "expired": False,
                    "digest": "sha256:" + sha, "created_at": stamp, "workflow_run": {
                        "id": 812, "head_branch": tag, "head_sha": source, "head_repository_id": 111, "repository_id": 111}}
        rows = {"actions/runs/812": job_run, "git/ref/tags/" + tag: {"object": {"type": "commit", "sha": source}},
                f"releases/{rid}": release(), "actions/workflows/android-release.yml": {"id": 31, "path": job_run["path"]},
                "actions/runs/812/attempts/2/jobs?per_page=100": {"total_count": 1, "jobs": [job]},
                "actions/runs/812/artifacts?name=VortX-Android-release&per_page=100": {"total_count": 1, "artifacts": [artifact]},
                "actions/artifacts/414": artifact}
        messages = [verify.admission_marker(snapshot), f"SHA256 digest of uploaded artifact is {sha}",
                    "Artifact VortX-Android-release successfully finalized. Artifact ID 414",
                    f"Artifact VortX-Android-release has been successfully uploaded! Final size is {size} bytes. Artifact ID is 414",
                    "Verified exact JUnit XML: 120 executed, 65 real-JNI-required cases; zero skips/failures/errors",
                    "Verified protected Android backup CAS: 16 cases; XML SHA256 " + "f" * 64,
                    *[f"Verified protected Android regression: {suite} (1 cases); XML SHA256 " + "b" * 64
                      for suite in d.BETA058_ANDROID_SUITES],
                    f"Verified protected Android account setup and release regressions: {len(d.BETA058_ANDROID_SUITES)} cases"]
        log = "".join(stamp + " " + message + "\n" for message in messages).encode()
        raw = {"actions/jobs/32/logs": log, "actions/artifacts/414/zip": handoff.getvalue()}
        def download(endpoint, file, limit):
            file.write_bytes(raw[endpoint])
        output = self.root / "output"
        tool = self.root / "tool"
        tool.write_bytes(b"fixture")
        event = {"action": "completed", "workflow_run": job_run}
        with patch.dict(os.environ, GITHUB_EVENT_NAME="workflow_run", GITHUB_OUTPUT=str(output),
                        BUNDLETOOL_JAR=str(tool), RUNNER_TEMP=str(self.root)), \
             patch.object(assets, "api", side_effect=rows.__getitem__), patch.object(verify, "source_contract", return_value="307"), \
             patch.object(verify.direct, "api_download", side_effect=download), \
             patch.object(verify.direct, "protected_gate_zip", autospec=True, return_value=(evidence, {})) as gate, \
             patch.object(verify.direct, "BUNDLETOOL_SHA", verify.direct.digest(tool)), patch.object(subprocess, "run") as invoked:
            verify.verify(event)
            gate.assert_called_once()
            self.assertEqual(gate.call_args.args[-1], "android")
            self.assertEqual([call.args[0][1] for call in invoked.call_args_list],
                             ["scripts/verify-android-release-signing.sh", "scripts/verify-android-release-version.sh"])
            checked = json.loads(output.read_text().splitlines()[0].removeprefix("plan="))
            output.unlink()
            marker = next(line for line in log.splitlines(keepends=True) if b"Verified exact JUnit XML:" in line)
            for replacement in [b"", marker.replace(b"120", b"119"), marker.replace(b"65 real", b"64 real"), marker * 2]:
                raw["actions/jobs/32/logs"] = log.replace(marker, replacement)
                with self.subTest(replacement=replacement), self.assertRaisesRegex(ValueError, "gate log marker"):
                    verify.verify(event)
                self.assertFalse(output.exists())
            raw["actions/jobs/32/logs"] = log
            read_text = Path.read_text
            def legacy(path, *args, **kwargs):
                value = read_text(path, *args, **kwargs)
                return value + "\nlegacy Stremio source commit (not packaged): stale" if path.name == "SIGNING_PROVENANCE.txt" else value
            with patch.object(Path, "read_text", legacy), self.assertRaisesRegex(ValueError, "legacy engine source"):
                verify.verify(event)
            self.assertFalse(output.exists())
            steps = {step["name"]: step for step in job["steps"]}
            ordered = ("Build exact host JNI for native sync release tests", d.BETA12_ANDROID_GATE, d.BETA12_ANDROID_EVIDENCE,
                       d.BETA13_ANDROID_BACKUP_CAS, d.BETA14_ANDROID_REGRESSIONS, "Build release APKs and Play bundle")
            if verify.COMPOSE_SETUP in steps:
                ordered = (verify.COMPOSE_SETUP, *ordered)
            for name in ordered:
                with self.subTest(name=name), patch.dict(steps[name], number=0), self.assertRaisesRegex(ValueError, "precede packaging"):
                    verify.verify(event)
                self.assertFalse(output.exists())
            with patch.dict(evidence, {"reports/native-sync-host/host-jni.json": b"{}"}), self.assertRaisesRegex(ValueError, "host JNI identity"):
                verify.verify(event)
            self.assertFalse(output.exists())
            self.assertEqual(invoked.call_count, 2)
            def store(command, **kwargs):
                Path(command[command.index("--output") + 1]).write_bytes(handoff.getvalue())
            invoked.side_effect = store
            with patch.dict(os.environ, GH_TOKEN="fixture"):
                assets.extract(checked, self.root)
            self.attach(checked, self.root)
            self.assertEqual(len(self.remote), 5)
            invoked.side_effect = subprocess.CalledProcessError(1, "signer")
            with self.assertRaises(subprocess.CalledProcessError):
                verify.verify(event)
            self.assertFalse(output.exists())
            raw["actions/artifacts/414/zip"] = b"X" * size
            with self.assertRaisesRegex(ValueError, "ZIP digest"):
                verify.verify(event)
            self.assertFalse(output.exists())

    def test_same_file_race_requires_matching_readback(self):
        payload, directory = self.stage("apple")
        def race(rid, file):
            self.upload(rid, file)
            return False
        self.attach(payload, directory, upload=race)
        self.assertEqual(len(self.remote), 6)
        self.remote.clear()
        with self.assertRaises(ValueError):
            self.attach(payload, directory, upload=lambda *_: False)


if __name__ == "__main__":
    unittest.main()
