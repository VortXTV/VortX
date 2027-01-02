"""Admit and authenticate a single platform build for an incremental GitHub beta."""
from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

import prerelease_assets as assets
from prerelease_assets import positive, require

ROOT = Path(__file__).resolve().parents[1]
ADMIT = "Bind the incremental prerelease to this exact dispatch"
COMPOSE_SETUP = "Prepare verified Kotlin Compose plugin for Android CI"


def load_tool(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / f"{name}.py")
    tool = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(tool)
    return tool


direct = load_tool("verify-ci-direct-beta")
aether = load_tool("verify-protected-apple-aether")
# Only the job step names come from the previous release. All evidence belongs to this tag.
BASELINE = direct.NATIVE_058_BETA2_TAG
CURRENT = direct.NATIVE_058_BETA5_TAG
ENGINE = direct.receipt_engine(CURRENT)


def expected_inputs(lane, tag, rid):
    inputs = direct.APPLE_INPUTS if lane == "apple" else {"release_tag": tag, "publish_release": False}
    return {**inputs, "prerelease_id": str(rid)}


def validate_inputs(lane, tag, rid, actual):
    expected = expected_inputs(lane, tag, rid)
    # Actions can omit empty strings. It must preserve every typed boolean and the exact numeric string.
    defaults = {key: "" for key, value in expected.items() if value == ""}
    require(direct.canonical({**defaults, **actual}) == direct.canonical(expected),
            "incremental beta requires artifact-only defaults and an explicit prerelease ID")


def reviewed_tag(tag):
    assets.version(tag)
    pins = {direct.NATIVE_058_BETA3_TAG: aether.AETHER_7_82, direct.NATIVE_058_BETA4_TAG: aether.AETHER_7_85,
            direct.NATIVE_058_BETA5_TAG: aether.AETHER_7_85}
    require(tag in pins and aether.PACKAGES_BY_REF.get("refs/tags/" + tag) == pins[tag],
            "missing or unsupported reviewed Aether package map for this exact future tag")


def source_build(tag, project, gradle):
    reviewed_tag(tag)
    version = assets.version(tag)
    names = (*direct.NATIVE_TARGETS, "VortXAetherKit")
    sections = project.split("\ntargets:\n")
    require(len(sections) == 2, "missing Apple target list")
    targets = sections[1].split("\nschemes:\n", 1)[0]
    blocks = re.findall(r"^  (\w+):\n(.*?)(?=^  \w+:\n|\Z)", targets, re.M | re.S)
    builds = re.findall(r'^\s*CURRENT_PROJECT_VERSION:\s*"?([1-9][0-9]*)"?\s*$', project, re.M)
    expected = {direct.NATIVE_058_BETA3_TAG: "307", direct.NATIVE_058_BETA4_TAG: "313",
                direct.NATIVE_058_BETA5_TAG: "314"}[tag]
    require(len(builds) == len(names) and set(builds) == {expected},
            "all Apple targets require build " + expected)
    for name in names:
        block = [body for target, body in blocks if target == name]
        require(len(block) == 1 and re.findall(r'^\s*MARKETING_VERSION:\s*"?([0-9.]+)"?\s*$', block[0], re.M) == [version]
                and re.findall(r'^\s*CURRENT_PROJECT_VERSION:\s*"?([0-9]+)"?\s*$', block[0], re.M) == [builds[0]],
                "wrong Apple target version or build for " + name)
    require(re.findall(r'versionName = "([^"]+)"', gradle) == [version] and
            re.findall(r'^\s*versionCode = ([0-9]+)\s*$', gradle, re.M) == [builds[0]],
            "the tag, Apple targets and Android release must agree")
    return builds[0]


def git(*args):
    return subprocess.check_output(["git", "-C", str(ROOT), *args])


# Every Git entry except these seven release controls is frozen at the reviewed test commit.
# Include object type, mode and path. The dispatch checkout is deliberately shallow.
RECOVERY_CONTROLS = {
    ".github/workflows/prerelease-assets.yml", "scripts/prerelease_assets.py",
    "scripts/verify_prerelease_build.py", "scripts/verify-protected-apple-aether.py",
    "scripts/tests/test_prerelease_assets.py", "scripts/tests/test_protected_apple_aether.py",
    "scripts/tests/test_ci_direct_beta.py",
}
RECOVERY_TREE = "a4da28197b588cd4f222e15da78ab6974a6597f3bb0892654f33de848694e173"
RECOVERY_PIN = "scripts/apple-307-recovery.commit"


def recovery_source(source):
    recovery = assets.RECOVERY
    require(aether.PACKAGES_BY_REF.get("refs/tags/" + recovery["build_tag"]) == aether.AETHER_7_82,
            "unreviewed recovery package map")
    headers = git("cat-file", "commit", source).split(b"\n\n", 1)[0].splitlines()
    require([line for line in headers if line.startswith(b"parent ")] == [b"parent " + recovery["test_source"].encode()],
            "Apple recovery must directly follow the reviewed fixture")
    controls = {path.encode() for path in RECOVERY_CONTROLS}
    tree = hashlib.sha256()
    for row in git("ls-tree", "-r", "-z", source).split(b"\0"):
        if not row:
            continue
        entry, path = row.split(b"\t", 1)
        if path in controls:
            require(entry.startswith(b"100644 blob "), "unexpected release control mode")
            controls.remove(path)
        else:
            tree.update(row + b"\0")
    require(not controls and tree.hexdigest() == RECOVERY_TREE, "Apple recovery changed protected source")
    if os.environ["GITHUB_EVENT_NAME"] == "workflow_run":
        pin = (ROOT / RECOVERY_PIN).read_bytes()
        fixture, public = recovery["test_source"], recovery["release_source"]
        require(git("rev-list", "-1", "--parents", fixture).split() == [fixture.encode(), public.encode()] and
                git("diff", "--name-only", public, fixture) == b"test/account-backup-repair-inputs.cjs\n",
                "expected only the approved test fixture")
        changed = git("diff", "--no-renames", "--name-only", "-z", fixture, source).decode().split("\0")
        require(set(changed) == RECOVERY_CONTROLS | {""}, "unexpected recovery diff")
    else:
        pin = base64.b64decode(assets.api(f"contents/{RECOVERY_PIN}?ref=main")["content"])
    require(pin == (source + "\n").encode(), "unregistered Apple recovery commit")


def bind_recovery(plan):
    if plan["tag"] == assets.RECOVERY["build_tag"]:
        plan.update(tag=assets.RECOVERY_RELEASE, recovery=assets.RECOVERY)
        assets.build_tag(plan)  # Also binds lane, release ID and attempt.


def source_contract(tag, source, *, recovery=False):
    reviewed_tag(tag)
    require(tag == CURRENT == assets.STAGED_TAG or (recovery and tag == assets.RECOVERY_RELEASE),
            "only the reviewed current beta or the pinned earlier recovery may run")
    direct.sha(source, 40)
    require(git("rev-parse", "HEAD").decode().strip() == os.environ["GITHUB_SHA"], "unexpected verifier checkout")
    if recovery:
        require(tag == assets.RECOVERY_RELEASE, "wrong recovery release")
        recovery_source(source)
    # When the reviewed Android contract includes the resolver, bind its implementation too.
    resolver = ("scripts/prepare-android-compose-ci.sh",) if COMPOSE_SETUP in required_steps("android")[0] else ()
    if os.environ["GITHUB_EVENT_NAME"] == "workflow_run":
        # Only execute trusted default-branch code. Read the earlier tag as data, never a checkout.
        require(os.environ["GITHUB_REF"] == "refs/heads/main", "completion requires main")
        git("merge-base", "--is-ancestor", source, os.environ["GITHUB_SHA"])
        for path in (*assets.WORKFLOWS.values(), *resolver, ".github/workflows/prerelease-assets.yml",
                     "scripts/prerelease_assets.py", "scripts/verify_prerelease_build.py",
                     "scripts/verify-ci-direct-beta.py", "scripts/verify-protected-apple-aether.py",
                     "scripts/verify-native-apple-package.py", "scripts/verify-apple-direct-test-release.py",
                     "scripts/run-protected-account-backup-abi.py", "scripts/test-native-cutover-live-abi.sh",
                     "scripts/verify-native-engine-abi.sh", "scripts/verify-native-android-artifacts.sh",
                     "scripts/test-native-android-artifact-content.py", "scripts/test-android-native-sync-host.sh",
                     "android/native-sync-hosted.init.gradle", "android/owner-history-hosted.init.gradle",
                     "scripts/verify-android-release-signing.sh", "scripts/verify-android-release-version.sh"):
            require(git("show", f"{source}:{path}") == (ROOT / path).read_bytes(),
                    f"tag differs from trusted release tooling at {path}")
    else:
        ref = assets.RECOVERY["build_tag"] if recovery else tag
        require(os.environ["GITHUB_REF"] == "refs/tags/" + ref and source == os.environ["GITHUB_SHA"],
                "expected the exact reviewed build tag and checkout")
    apple, android = [(ROOT / path).read_text() for path in assets.WORKFLOWS.values()]
    require(bool(resolver) == (COMPOSE_SETUP in android) == ("bash scripts/prepare-android-compose-ci.sh" in android),
            "Compose resolver differs from the reviewed Android job contract")
    engine = direct.receipt_engine(tag)
    require(f"NORMAL_NATIVE_REVISION: {engine}\n" in apple and f"ref: {engine}\n" in android,
            "review the updated engine and receipt schema before using incremental betas")
    return source_build(tag, git("show", source + ":app/project.yml").decode(),
                        git("show", source + ":android/app/build.gradle.kts").decode())


def admission_marker(plan):
    return (f"Verified incremental beta {plan['release_id']} {plan['tag']} {plan['source']} build {plan['build']} "
            f"{plan['lane']} run {plan['run']} attempt {plan['attempt']}")


def admit(lane):
    env = os.environ
    tag, source = env["GITHUB_REF"].removeprefix("refs/tags/"), env["GITHUB_SHA"]
    require(env["GITHUB_EVENT_NAME"] == "workflow_dispatch" and env["GITHUB_WORKFLOW_SHA"] == source and
            env["GITHUB_WORKFLOW_REF"] == f"{assets.REPO}/{assets.WORKFLOWS[lane]}@refs/tags/{tag}",
            "expected the exact tagged platform workflow")
    inputs = json.loads(env["DISPATCH_INPUTS_JSON"])
    rid = positive(int(inputs["prerelease_id"]))
    validate_inputs(lane, tag, rid, inputs)
    plan = {"tag": tag, "source": source, "lane": lane, "release_id": rid,
            "run": positive(int(env["GITHUB_RUN_ID"])), "attempt": positive(int(env["GITHUB_RUN_ATTEMPT"]))}
    bind_recovery(plan)
    plan["build"] = source_contract(plan["tag"], source, recovery="recovery" in plan)
    assets.checked_release(plan)
    print(admission_marker(plan))


def required_steps(lane):
    required, skipped = direct.job_contract(lane, BASELINE)
    # An older candidate's tag guard cannot stand in for the actual opt-in.
    return (ADMIT, *(name for name in required if name != "Verify protected Beta 2 artifact-only dispatch")), skipped


SIMULATORS = {
    "tvos-simulator": "Smoke-test tvOS launch in a simulator (fail closed)",
    "ios-simulator": "Gate iOS-simulator link + dSYM (fail closed)",
}
DEVICE = direct.LANES["apple"][1]
PARTS = {DEVICE: ("tvos", "tvos-lite"), "ios-device": ("ios",), "macos-device": ("macos",),
         **{role: (role,) for role in SIMULATORS}}
ASSEMBLER = "assemble-apple"
ASSEMBLE = "Verify and assemble Apple parts"
FINAL_UPLOAD = "Upload the verified Apple set"
COLLECT = "Collect verified Apple part"
PART_UPLOAD = "Upload verified Apple part"
TRIAL = "refs/heads/beta-native-engine-integration-20261008"
SIGN = "Final-sign macOS before native app acceptance"
ACCEPT = "Verify exact native app selection and linked inputs"
AUDIT = "Audit bundle symlinks (fail closed)"
PACKAGE = "Package the IPAs"
APPLE_CHECKS = {
    DEVICE: ("Build tvOS (Full)", "Build tvOS (Lite)", ACCEPT, direct.BETA12_AETHER_VERIFY,
             "Verify tvOS device artifact metadata (fail closed)", AUDIT, PACKAGE, direct.BETA12_AETHER_EVIDENCE),
    "ios-device": ("Build iOS", ACCEPT, direct.BETA12_AETHER_VERIFY, AUDIT, PACKAGE),
    "macos-device": ("Build macOS", SIGN, ACCEPT, direct.BETA12_AETHER_VERIFY, AUDIT, PACKAGE),
    **{role: (step,) for role, step in SIMULATORS.items()},
}


def split_apple(plan):
    return plan["lane"] == "apple" and plan["tag"] == CURRENT


def apple_steps(role, trial=False):
    if role == ASSEMBLER:
        return (ASSEMBLE, FINAL_UPLOAD), ()
    required, skipped = required_steps("apple")
    separate = {name for steps in APPLE_CHECKS.values() for name in steps}
    omitted = separate.difference(APPLE_CHECKS[role]) | {"Upload the immutable app handoff"}
    if role != DEVICE:
        omitted.add(direct.BETA12_APPLE_EVIDENCE)
    if trial:
        omitted.add(ADMIT)
    return ((*(name for name in required if name not in omitted), COLLECT, PART_UPLOAD),
            (*skipped, *sorted(omitted)))


def job_steps(jobs, plan, *, assembling=False):
    primary = direct.LANES[plan["lane"]][1]
    split = split_apple(plan)
    roles = (*PARTS, ASSEMBLER) if split else (primary,)
    selected = {job["name"]: job for job in jobs if job["name"] in roles}
    require(len(selected) == len(roles) and sum(job["name"] in roles for job in jobs) == len(roles) and
            all(job["name"] in roles or job["conclusion"] == "skipped" for job in jobs),
            "missing, duplicate or unexpected platform job")
    if split:
        require(len({positive(job["id"]) for job in selected.values()}) == len(roles), "duplicate Apple job ID")
    by_role = {}
    for role, job in selected.items():
        require(job["head_sha"] == plan["source"] and job["run_id"] == plan["run"] and
                job["run_attempt"] == plan["attempt"], "wrong platform job attempt")
        if assembling and role == ASSEMBLER:
            require(job["status"] == "in_progress" and job["conclusion"] is None, "unexpected assembler")
            continue
        require(job["status"] == "completed" and job["conclusion"] == "success", "unsuccessful platform job")
        required, skipped = apple_steps(role, plan.get("trial", False)) if split else required_steps(plan["lane"])
        steps = {}
        for name in (*required, *skipped):
            rows = [step for step in job["steps"] if step["name"] == name]
            expected = "skipped" if name in skipped else "success"
            require(len(rows) == 1 and rows[0]["status"] == "completed" and rows[0]["conclusion"] == expected,
                    f"expected {expected} for {role} / {name}")
            steps[name] = rows[0]
        by_role[role] = steps
    return selected[primary], by_role


def apple_part_names(role):
    packages = direct.file_matrix(CURRENT, assets.version(CURRENT))[0]
    names = {"native-build-inputs.json", "aether-resolved.json"}
    for key in PARTS[role]:
        names.update((f"native-{key}.json", f"aether-{key}.json"))
        if key in packages:
            names.update((packages[key], f"native-package-{key}.json"))
    if role == DEVICE:
        names.update(("native-ci-dispatch.json", "native-workflow-provenance.json"))
    return names


def collect_apple(role, output, aether, destination):
    names = apple_part_names(role)
    require({entry.name for entry in aether.iterdir()} == {name for name in names if name.startswith("aether-")},
            "unexpected Aether evidence roster")
    destination.mkdir()
    for name in sorted(names):
        path = (aether if name.startswith("aether-") else output) / name
        require(not path.is_symlink() and path.is_file() and path.stat().st_size > 0, "invalid Apple part member")
        if name.endswith(".json"):
            direct.read_json(path)
        shutil.copyfile(path, destination / name)


def artifact_for(plan, repo_id, name):
    rows = assets.api(f"actions/runs/{plan['run']}/artifacts?name={name}&per_page=100")
    require(rows["total_count"] == len(rows["artifacts"]) == 1, "expected one immutable platform handoff")
    artifact_id = positive(rows["artifacts"][0]["id"])
    artifact = assets.api(f"actions/artifacts/{artifact_id}")
    pointer = artifact["workflow_run"]
    branch = TRIAL.removeprefix("refs/heads/") if plan.get("trial") else assets.build_tag(plan)
    require(artifact["id"] == artifact_id and artifact["name"] == name and artifact["expired"] is False and
            positive(artifact["size_in_bytes"]) <= assets.MAX_ARCHIVE and re.fullmatch("sha256:[0-9a-f]{64}", artifact["digest"]) and
            pointer["id"] == plan["run"] and pointer["head_sha"] == plan["source"] and pointer["head_branch"] == branch and
            pointer["repository_id"] == pointer["head_repository_id"] == repo_id,
            "invalid or stale handoff metadata")
    return artifact


def attempt_jobs(plan):
    jobs = assets.api(f"actions/runs/{plan['run']}/attempts/{plan['attempt']}/jobs?per_page=100")
    require(jobs["total_count"] == len(jobs["jobs"]), "missing platform jobs")
    return jobs["jobs"]


def apple_parts(jobs, plan, by_role, work, repo_id, *, assembling=False):
    logs = {}
    for job in jobs:
        role = job["name"]
        if role not in by_role:
            continue
        steps = by_role[role]
        if role == ASSEMBLER:
            direct.require_step_order(steps, (ASSEMBLE, FINAL_UPLOAD))
        else:
            checks = ("Show toolchain", "Verify complete native engine ABI", direct.BETA12_LIVE_ABI,
                      direct.BETA12_APPLE_GATE, direct.BETA12_AETHER_RESOLVE,
                      "Capture exact native SDK and player inputs before app compilation", *APPLE_CHECKS[role],
                      COLLECT, PART_UPLOAD)
            direct.require_step_order(steps, checks if plan.get("trial") else (ADMIT, *checks))
        if not assembling:
            log = work / f"{role}.log"
            direct.api_download(f"actions/jobs/{positive(job['id'])}/logs", log, 512 * 1024**2)
            logs[role] = log
            if role == ASSEMBLER:
                continue
            direct.unique_step_marker(log, steps[ADMIT], "Verified incremental beta ", re.escape(admission_marker(plan)))
            if role == "tvos-simulator":
                direct.unique_step_marker(log, steps[SIMULATORS[role]], "launch smoke verified:",
                                          r"launch smoke verified: com\.stremiox\.tv process [1-9][0-9]* remained alive with no new VortX crash report")
            elif role == "ios-simulator":
                message = "iOS-simulator link + dSYM gate passed: no newer-minOS, no missing-OSO"
                direct.unique_step_marker(log, steps[SIMULATORS[role]], message, re.escape(message))
            elif role == "macos-device":
                message = "Protected Mac Aether link output sealed across final signing"
                direct.unique_step_marker(log, steps[SIGN], message, re.escape(message))
        name = f"VortX-Apple-{role}-part-{plan['run']}-{plan['attempt']}"
        artifact = artifact_for(plan, repo_id, name)
        if not assembling:
            with logs[role].open() as stream:
                direct.upload_proof(artifact, steps[PART_UPLOAD], stream)
        archive = work / f"{role}.zip"
        direct.api_download(f"actions/artifacts/{artifact['id']}/zip", archive, artifact["size_in_bytes"])
        direct.extract_exact(archive, artifact, apple_part_names(role), work / role)
    return logs


def authenticate(run, plan, work):
    lane, tag = plan["lane"], plan["tag"]
    workflow, _, artifact_name, _, upload = direct.LANES[lane]
    meta = assets.api(f"actions/workflows/{workflow}")
    require(meta["path"] == assets.WORKFLOWS[lane] and meta["id"] == plan["workflow_id"], "workflow identity changed")
    jobs = attempt_jobs(plan)
    job, by_role = job_steps(jobs, plan)
    steps = by_role[job["name"]]
    artifact = artifact_for(plan, run["repository"]["id"], artifact_name)
    artifact_id = artifact["id"]
    if split_apple(plan):
        logs = apple_parts(jobs, plan, by_role, work, run["repository"]["id"])
        log = logs[DEVICE]
        upload_log, upload_step = logs[ASSEMBLER], by_role[ASSEMBLER][FINAL_UPLOAD]
    else:
        log = work / "job.log"
        direct.api_download(f"actions/jobs/{positive(job['id'])}/logs", log, 512 * 1024**2)
        direct.unique_step_marker(log, steps[ADMIT], "Verified incremental beta ", re.escape(admission_marker(plan)))
        upload_log, upload_step = log, steps[upload]
    with upload_log.open() as stream:
        direct.upload_proof(artifact, upload_step, stream)
    archive = work / "handoff.zip"
    direct.api_download(f"actions/artifacts/{artifact_id}/zip", archive, artifact["size_in_bytes"])
    _, apple, android = direct.file_matrix(tag, assets.version(tag))
    roster = apple if lane == "apple" else android | {"SIGNING_PROVENANCE.txt", "SHA256SUMS-android.txt"}
    direct.extract_exact(archive, artifact, roster, work / lane)
    plan.update(artifact=artifact_id, archive_sha256=artifact["digest"][7:], archive_size=artifact["size_in_bytes"])
    return steps, log



def verify_android(plan, files, directory, gate, steps, log):
    setup = (COMPOSE_SETUP,) if COMPOSE_SETUP in steps else ()
    direct.require_step_order(steps, (ADMIT, *setup, "Build exact host JNI for native sync release tests",
                              direct.BETA12_ANDROID_GATE, direct.BETA12_ANDROID_EVIDENCE,
                              direct.BETA13_ANDROID_BACKUP_CAS, direct.BETA14_ANDROID_REGRESSIONS,
                              "Build release APKs and Play bundle"))
    tag = plan["tag"]
    classes, _, executed, real = direct.jni_tables(tag)
    marker = (f"Verified exact JUnit XML: {executed} executed, {real} real-JNI-required cases; "
              "zero skips/failures/errors")
    direct.unique_step_marker(log, steps[direct.BETA12_ANDROID_GATE], "Verified exact JUnit XML:", re.escape(marker))
    names = {f"test-results/testPlayDebugUnitTest/TEST-{key}.xml" for key in classes}
    names |= {"reports/native-sync-host/host-jni.json", "reports/native-sync-host/host-jni-accepted.json"}
    evidence = gate("VortX-Android-native-sync-host-tests", names, direct.BETA12_ANDROID_EVIDENCE)
    direct.protected_android_gate(evidence, tag, plan["source"])
    direct.android_regression_proof(log, steps[direct.BETA14_ANDROID_REGRESSIONS], tag)
    direct.unique_step_marker(log, steps[direct.BETA13_ANDROID_BACKUP_CAS], "Verified protected Android backup CAS:",
                              r"Verified protected Android backup CAS: 16 cases; XML SHA256 [0-9a-f]{64}")
    direct.checksums(directory / "SHA256SUMS-android.txt", files)
    lines = (directory / "SIGNING_PROVENANCE.txt").read_text().splitlines()
    require(not any(line.startswith("legacy Stremio source commit") for line in lines),
            "native Android evidence must not record a legacy engine source")
    version = assets.version(plan["tag"])
    for key, value in {"release tag": plan["tag"], "release tag commit": plan["source"],
                       "source commit": plan["source"], "native engine source commit": direct.receipt_engine(tag),
                       "native engine Cargo features": "jni,server,resource-host", "Android versionName": version,
                       "Android versionCode": plan["build"], "workflow run attempt": plan["attempt"],
                       "workflow run": f"https://github.com/{assets.REPO}/actions/runs/{plan['run']}"}.items():
        require([line for line in lines if line.startswith(key + ": ")] == [f"{key}: {value}"],
                f"wrong Android {key}")
    require(direct.digest(Path(os.environ["BUNDLETOOL_JAR"])) == direct.BUNDLETOOL_SHA, "unexpected bundletool digest")
    paths = list(files.values())
    subprocess.run(["bash", "scripts/verify-android-release-signing.sh", "verify", *paths], check=True, cwd=ROOT)
    subprocess.run(["bash", "scripts/verify-android-release-version.sh", plan["build"], version, *paths],
                   check=True, cwd=ROOT)
    for name, path in files.items():
        with zipfile.ZipFile(path) as archive:
            entries = archive.namelist()
            prefix = "base/" if name.endswith(".aab") else ""
            require(archive.testzip() is None and len(entries) == len(set(entries)) and
                    {entry for entry in entries if entry.endswith("/libvortx_ffi.so")} ==
                    {f"{prefix}lib/{abi}/libvortx_ffi.so" for abi in ("arm64-v8a", "armeabi-v7a", "x86_64")} and
                    not any("libstremiox" in entry or "libnode" in entry for entry in entries) and
                    ("-play-" not in name or not any(re.search(r"/lib(mpv|player|avcodec|avformat|avutil)\.so$", entry)
                                                   for entry in entries)), "unexpected Android payload")


def aether_receipt(key, report, identity, lock_sha, resolution_sha, receipt):
    fields = {**identity, "key": key, "architecture": "arm64", "resolutionReceiptSha256": resolution_sha,
              "packageResolvedSha256": lock_sha, "nativeAppReceiptSha256": direct.digest(receipt),
              "aetherLinkMapSha256": direct.sha(report.get("aetherLinkMapSha256"))}
    require(set(report) == set(fields) | {"provider", "binaries"} and
            direct.canonical({name: report[name] for name in fields}) == direct.canonical(fields),
            "Aether evidence differs from app or tagged workflow")


def frameworks(key, report, payload, app=None):
    provider, binaries = report["provider"], report["binaries"]
    hashes = ("upstreamSha256", "processedSha256", "arm64Sha256")
    require(set(provider) == {"platform", "variant", "libraryIdentifier", *hashes} and
            (provider["platform"], provider["variant"]) == direct.BETA12_AETHER_APPS[key] and
            re.fullmatch(r"[A-Za-z0-9_-]{1,100}", provider["libraryIdentifier"]) and
            set(binaries) == direct.BETA12_AETHER_BINARIES, "unexpected Aether provider or frameworks")
    for name in hashes:
        direct.sha(provider[name])
    prefix = "Contents/Frameworks/" if key == "macos" else "Frameworks/"
    version = r"(?:Versions/[A-Za-z0-9_-]+/)?" if key == "macos" else ""
    for name, row in binaries.items():
        path = row["path"]
        require(set(row) == {"path", "architectures", "rawSha256", "normalizedSha256"} and
                re.fullmatch(re.escape(prefix + name + ".framework/") + version + re.escape(name), path) and
                row["architectures"] in (["arm64"], ["arm64", "x86_64"]) and
                (name != "VortXAetherKit" or row["architectures"] == ["arm64"]) and
                direct.sha(row["normalizedSha256"]) == payload[path]["sha256"], "wrong Aether slice or signed payload")
        direct.sha(row["rawSha256"])
        if app is not None:
            binary = app / path
            require(binary.is_file() and binary.resolve() == app.resolve() / path and
                    direct.digest(binary) == row["rawSha256"], "packaged Aether framework bytes changed")
            if name == "VortXAetherKit":
                aether.verify_shipping_kit(report["ref"], binary)


def apple_build_log(steps, log, tag):
    sequence = (ADMIT, "Show toolchain", direct.BETA15_APPLE_UPDATE, direct.BETA15_APPLE_TRAILER,
                direct.BETA15_APPLE_SHORT_HISTORY, "Verify complete native engine ABI",
                direct.BETA12_LIVE_ABI, direct.BETA12_APPLE_GATE, direct.BETA12_APPLE_EVIDENCE,
                "Generate the Xcode project", direct.BETA12_AETHER_RESOLVE,
                "Capture exact native SDK and player inputs before app compilation", "Build tvOS (Full)")
    if tag == CURRENT:
        direct.require_step_order(steps, (*sequence, ACCEPT, direct.BETA12_AETHER_VERIFY, PACKAGE,
                                          direct.BETA12_AETHER_EVIDENCE, COLLECT, PART_UPLOAD))
    else:
        direct.require_step_order(steps, (*sequence, SIGN, ACCEPT, direct.BETA12_AETHER_VERIFY, PACKAGE,
                                          direct.BETA12_AETHER_EVIDENCE, "Upload the immutable app handoff"))
    prefix = direct.BETA15_APPLE_SHORT_HISTORY_MARKER
    direct.unique_step_marker(log, steps[direct.BETA15_APPLE_SHORT_HISTORY], prefix,
                              re.escape(prefix) + r"[1-9][0-9]{0,3} checks passed")
    direct.unique_step_marker(log, steps[direct.BETA12_LIVE_ABI], "app/Tests/VortxNativeLiveABITests.swift:",
                              r"app/Tests/VortxNativeLiveABITests\.swift: OK")
    if tag in (direct.NATIVE_058_BETA4_TAG, direct.NATIVE_058_BETA5_TAG):
        for marker in ("Portable watch history round trips, escaping, limits, owner-free export and merge fields passed",
                       "PASS history import is scoped, repeatable, preserves newer progress and survives reopening"):
            direct.unique_step_marker(log, steps[direct.BETA12_LIVE_ABI], marker, re.escape(marker))
    for name, marker in ((direct.BETA15_APPLE_UPDATE, direct.BETA15_APPLE_UPDATE_MARKER),
                         (direct.BETA15_APPLE_TRAILER, direct.BETA15_APPLE_TRAILER_MARKER),
                         (direct.BETA15_APPLE_SHORT_HISTORY, direct.BETA15_APPLE_WATCHED_CALLSITE_MARKER),
                         (direct.BETA12_LIVE_ABI, direct.BETA15_APPLE_HOST_PREFS_MARKER),
                         ("Final-sign macOS before native app acceptance", "Protected Mac Aether link output sealed across final signing")):
        if tag != CURRENT or name != SIGN:
            direct.unique_step_marker(log, steps[name], marker, re.escape(marker))


def live_abi(log, step, proof):
    # The runtime probe loads a dylib. Only the header is shared with the static SDK below.
    direct.unique_step_marker(log, step, "Verified unchanged library ", r"Verified unchanged library [0-9a-f]{64}")
    direct.unique_step_marker(log, step, "Verified unchanged header ",
                              re.escape("Verified unchanged header " + proof["sdkHeaderSha256"]))


def apple_inputs(inputs, tag, helper):
    index = {(row["kind"], row.get("slice"), row.get("target")): direct.sha(row["sha256"]) for row in inputs["inputs"]}
    required = {(kind, arch, None) for kind in ("header", "engine") for arch in helper.NATIVE.ENGINE_SLICES.values()}
    required |= {("mpv", arch, target) for arch in helper.NATIVE.MPV_SLICES.values() for target in helper.NATIVE.MPV_TARGETS}
    required |= {("mac-server", None, None), ("mpv-manifest", None, None)}
    require(inputs["schema"] == 1 and set(index) == required and
            inputs["engineSourceRevision"] == direct.receipt_engine(tag) and inputs["features"] == helper.EXPECTED_NATIVE_FEATURES and
            len(index) == len(inputs["inputs"]), "wrong Apple SDK inputs")
    return index


def runner_inputs(directory, tag, helper, device, resolved):
    # Rust archives are built independently on each runner. Check them against their own
    # link map but require the same engine pin, generated header and pinned player bytes.
    index = apple_inputs(direct.read_json(directory / "native-build-inputs.json"), tag, helper)
    require(all(index[key] == value for key, value in device.items() if key[0] not in ("engine", "mac-server")),
            "Apple job used different headers or player inputs")
    require(direct.canonical(direct.read_json(directory / "aether-resolved.json")) == direct.canonical(resolved),
            "Apple job used different Aether packages or workflow")
    return index


def verify_apple(plan, files, directory, gate, steps, log):
    apple_build_log(steps, log, plan["tag"])
    pointer = {"runId": plan["run"], "attempt": plan["attempt"]}
    source, tag = plan["source"], plan["tag"]
    helper = load_tool("verify-apple-direct-test-release")
    abi = gate(f"VortX-account-backup-abi-evidence-{plan['run']}-{plan['attempt']}",
               {"gate.json", "eligibility.json", "workflow-step.json", "converter.json", "service.json", "restore.json"},
               direct.BETA12_APPLE_EVIDENCE)
    proof = direct.protected_apple_gate(abi, pointer, tag, source)
    inputs = direct.read_json(directory / "native-build-inputs.json")
    index = apple_inputs(inputs, tag, helper)
    require(index["engine", "macos-arm64", None] == proof["sdkArchiveSha256"] and
            {value for key, value in index.items() if key[0] == "header"} == {proof["sdkHeaderSha256"]} and
            proof["coordinatorSha256"] == direct.digest(ROOT / "scripts/run-protected-account-backup-abi.py"),
            "protected ABI evidence does not match the Apple SDK")
    live_abi(log, steps[direct.BETA12_LIVE_ABI], proof)
    split = split_apple(plan)
    names = {"aether-resolved.json", *(f"aether-{key}.json" for key in direct.BETA12_AETHER_APPS
                                       if not split or key in PARTS[DEVICE])}
    aether_reports = gate("VortX-Apple-Aether-release-evidence", names, direct.BETA12_AETHER_EVIDENCE)
    verify_apple_payloads(plan, files, directory, aether_reports)


def verify_apple_payloads(plan, files, directory, aether_reports):
    split = split_apple(plan)
    if split:
        for name, path in apple_part_index(directory.parent).items():
            require(direct.digest(directory / name) == direct.digest(path), "assembled Apple member differs from its producer")
        for name, data in aether_reports.items():
            require((directory.parent / DEVICE / name).read_bytes() == data, "primary Apple proof differs")
    helper = load_tool("verify-apple-direct-test-release")
    pointer = {"runId": plan["run"], "attempt": plan["attempt"]}
    source, tag = plan["source"], plan["tag"]
    identity = {"schemaVersion": 1, "sourceCommit": source, "workflowCommit": source, **pointer}
    build_ref = TRIAL if plan.get("trial") else "refs/tags/" + assets.build_tag(plan)
    dispatch = {**identity, "event": "workflow_dispatch", "ref": build_ref,
                "inputs": direct.APPLE_INPUTS if plan.get("trial") else expected_inputs("apple", tag, plan["release_id"])}
    require(direct.canonical(direct.read_json(directory / "native-ci-dispatch.json")) == direct.canonical(dispatch),
            "unexpected Apple dispatch receipt")
    require(direct.read_json(directory / "native-workflow-provenance.json") ==
            {**identity, "tag": "", "verifierSha256": direct.digest(ROOT / "scripts/verify-native-apple-package.py")},
            "wrong native verifier or Apple workflow")
    index = apple_inputs(direct.read_json(directory / "native-build-inputs.json"), tag, helper)
    resolved = json.loads(aether_reports["aether-resolved.json"])
    resolution_sha = hashlib.sha256(aether_reports["aether-resolved.json"]).hexdigest()
    identity["ref"] = build_ref
    lock = direct.sha(resolved["packageResolvedSha256"])
    require(any(direct.canonical(resolved) == direct.canonical({**identity, "packageResolvedSha256": lock,
                "packages": packages, "traitGatedPackages": traits})
                for packages, traits in direct.aether_resolutions(tag)),
            "unexpected Aether resolution or workflow")
    direct.checksums(directory / "SHA256SUMS-ci.txt", files, "out/")
    package_names = direct.file_matrix(tag, assets.version(tag))[0]
    for key in direct.BETA12_AETHER_APPS:
        platform = {"tvos-lite": "tvos", "ios-simulator": "ios-sim", "tvos-simulator": "tvos-sim"}.get(key, key)
        runner, linked, report_sha = directory, index, resolution_sha
        if split and key not in PARTS[DEVICE]:
            role = next(role for role, keys in PARTS.items() if key in keys)
            runner = directory.parent / role
            linked = runner_inputs(runner, tag, helper, index, resolved)
            report_sha = direct.digest(runner / "aether-resolved.json")
            aether_reports[f"aether-{key}.json"] = (runner / f"aether-{key}.json").read_bytes()
        receipt = runner / f"native-{key}.json"
        raw = direct.read_json(receipt)
        accepted = helper._portable_receipt(raw, platform)
        require(accepted["engineSourceRevision"] == direct.receipt_engine(tag) and accepted["version"] == assets.version(tag) and
                accepted["build"] == plan["build"], "wrong native Apple revision or version")
        for name, value in accepted["loadedArchives"].items():
            if name == "libvortx_ffi.a":
                binding = ("engine", helper.NATIVE.ENGINE_SLICES[platform], None)
            else:
                targets = [key for key, binary in helper.NATIVE.MPV_TARGETS.items() if binary == name]
                require(len(targets) == 1, "unexpected linked player archive")
                binding = ("mpv", helper.NATIVE.MPV_SLICES[platform], targets[0])
            require(linked[binding] == value, "linked Apple input differs from captured SDK")
        aether_proof = json.loads(aether_reports[f"aether-{key}.json"])
        aether_receipt(key, aether_proof, identity, resolved["packageResolvedSha256"], report_sha, receipt)
        if key not in package_names:
            frameworks(key, aether_proof, accepted["bundlePayload"])
            continue
        require(accepted["bundleIdentifier"] == helper.ARTIFACTS[key][3], "native bundle identifier differs")
        package = files[package_names[key]]
        expected = {field: raw[field] for field in ("engineSourceRevision", "platform", "bundleIdentifier", "version", "build")}
        require(direct.read_json(directory / f"native-package-{key}.json") ==
                {**expected, "schema": 1, "artifact": package.name, "artifactSha256": direct.digest(package)},
                "wrong Apple archive receipt")
        helper.inspect_artifact(package, {**plan["files"][package.name], "bundleIdentifier": helper.ARTIFACTS[key][3],
                                          "version": assets.version(tag), "build": plan["build"],
                                          "acceptedAppReceipt": accepted}, key)
        with helper.open_app(package, helper.ARTIFACTS[key][0]) as app:
            frameworks(key, aether_proof, accepted["bundlePayload"], app)


def apple_part_index(work):
    """Each upload has its own compiler inputs. Only the TV manifest is the public set's main manifest."""
    roster = direct.file_matrix(CURRENT, assets.version(CURRENT))[1] - {"SHA256SUMS-ci.txt"}
    members = {}
    for role in PARTS:
        for name in apple_part_names(role) & roster:
            if name == "native-build-inputs.json" and role != DEVICE:
                continue
            require(name not in members, "ambiguous Apple part")
            members[name] = work / role / name
    require(set(members) == roster, "incomplete Apple set")
    return members


def assemble_apple(plan, work, destination):
    directory = work / "apple"
    directory.mkdir()
    for name, original in apple_part_index(work).items():
        shutil.copyfile(original, directory / name)
    files = {name: directory / name for name in assets.packages(CURRENT, "apple")}
    plan["files"] = {name: {"size": path.stat().st_size, "sha256": direct.digest(path)} for name, path in files.items()}
    (directory / "SHA256SUMS-ci.txt").write_text("".join(
        f"{plan['files'][name]['sha256']}  out/{name}\n" for name in sorted(files)))
    reports = {path.name: path.read_bytes() for path in (work / DEVICE).glob("aether-*.json")}
    verify_apple_payloads(plan, files, directory, reports)
    directory.rename(destination)


def assemble_dispatch():
    ref = os.environ["GITHUB_REF"]
    trial = ref == TRIAL
    rid = os.environ["PRERELEASE_ID"]
    source = direct.sha(os.environ["GITHUB_SHA"], 40)
    require(os.environ["GITHUB_REPOSITORY"] == assets.REPO and os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch" and
            git("rev-parse", "HEAD").decode().strip() == source and
            ((trial and rid == "") or (ref == "refs/tags/" + CURRENT and re.fullmatch("[1-9][0-9]*", rid))),
            "unexpected Apple assembly dispatch")
    plan = {"lane": "apple", "tag": CURRENT, "trial": trial, "source": source,
            "run": positive(int(os.environ["GITHUB_RUN_ID"])), "attempt": positive(int(os.environ["GITHUB_RUN_ATTEMPT"])),
            "build": source_build(CURRENT, (ROOT / "app/project.yml").read_text(), (ROOT / "android/app/build.gradle.kts").read_text())}
    if not trial:
        plan["release_id"] = positive(int(rid))
    jobs = attempt_jobs(plan)
    _, by_role = job_steps(jobs, plan, assembling=True)
    root = Path(os.environ["RUNNER_TEMP"])
    with tempfile.TemporaryDirectory(dir=root) as temp:
        work = Path(temp)
        apple_parts(jobs, plan, by_role, work, positive(int(os.environ["GITHUB_REPOSITORY_ID"])), assembling=True)
        assemble_apple(plan, work, root / "assembled-apple")
    print("Verified all five Apple producers and four packaged apps for this dispatch.")



def distribution(row, source, plans):
    """Both hosted approvals must describe the same tag, build and complete release inventory."""
    tag, rid = row["tag_name"], row["id"]
    require(tag == CURRENT and set(plans) == set(assets.WORKFLOWS), "missing platform approval")
    expected = {}
    for lane, plan in plans.items():
        assets.validate_plan(plan)
        require(plan["lane"] == lane and plan["source"] == source and plan["release_id"] == rid and
                plan["tag"] == tag and plan["build"] == "314" and "recovery" not in plan,
                "approval belongs to another release")
        roster = assets.packages(tag, lane)
        sums, proof = assets.metadata(lane)
        for name, info in plan["files"].items():
            expected[roster[name]] = (info["size"], "sha256:" + info["sha256"])
        checksums = "".join(f"{plan['files'][key]['sha256']}  {roster[key]}\n" for key in sorted(roster))
        for name, data in [(proof, json.dumps(plan, sort_keys=True, indent=2) + "\n"), (sums, checksums)]:
            body = data.encode()
            expected[name] = (len(body), "sha256:" + hashlib.sha256(body).hexdigest())
    inventory = {a["name"]: (positive(a["id"]), positive(a["size"]), a["digest"]) for a in row["assets"]}
    require(len(row["assets"]) == len(inventory) == len({record[0] for record in inventory.values()}) and
            {name: record[1:] for name, record in inventory.items()} == expected,
            "release assets differ from approved packages and checksums")
    return inventory


def verify_public_files(row, source):
    tag, rid = row["tag_name"], row["id"]
    plans = {}
    with tempfile.TemporaryDirectory() as work:
        for lane in assets.WORKFLOWS:
            name = assets.metadata(lane)[1]
            matches = [a for a in row["assets"] if a["name"] == name]
            require(len(matches) == 1 and positive(matches[0]["size"]) <= 65536, "missing or oversized approval")
            path = Path(work) / name
            direct.api_download(f"releases/assets/{positive(matches[0]['id'])}", path, matches[0]["size"],
                                "application/octet-stream")
            plans[lane] = direct.read_json(path)
    expected = distribution(row, source, plans)
    require(distribution(assets.release(rid, tag, source), source, plans) == expected, "release inventory changed")
    for name, (_, size, digest) in expected.items():
        assets.public_readback(tag, name, size, digest.removeprefix("sha256:"))
    require(distribution(assets.release(rid, tag, source), source, plans) == expected, "published asset replaced")


def check_handoff(plan):
    # The read-only completion job cannot list drafts. Verify the live attempt and tag here.
    # The dispatch and the approval-gated writer both check the exact draft, including the ID
    # bound into the authenticated dispatch log. The writer rechecks it before every upload.
    if plan["tag"] == assets.STAGED_TAG:
        assets.validate_run(assets.api(f"actions/runs/{plan['run']}"), plan)
        assets.check_tag(plan["tag"], plan["source"])
    else:
        assets.current(plan)


def verify(event):
    require(event["action"] == "completed" and os.environ["GITHUB_EVENT_NAME"] == "workflow_run",
            "expected a completed build event")
    run = event["workflow_run"]
    title = re.fullmatch(r"VortX prerelease ([1-9][0-9]*)", run["display_title"])
    require(title, "missing explicit prerelease ID")
    plan = {"tag": run["head_branch"], "source": direct.sha(run["head_sha"], 40), "release_id": positive(int(title[1])),
            "lane": next(key for key, value in assets.WORKFLOWS.items() if run["path"] == value),
            "run": positive(run["id"]), "attempt": positive(run["run_attempt"]), "workflow_id": positive(run["workflow_id"])}
    bind_recovery(plan)
    assets.validate_run(run, plan)
    plan["build"] = source_contract(plan["tag"], plan["source"], recovery="recovery" in plan)
    check_handoff(plan)
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as directory:
        work = Path(directory)
        steps, log = authenticate(run, plan, work)

        def gate(name, roster, step):
            return direct.protected_gate_zip(name, roster, plan["run"], run["repository"]["id"], assets.build_tag(plan),
                                             plan["source"], steps[step], log, work, plan["lane"])[0]

        lane = plan["lane"]
        files = {name: work / lane / name for name in assets.packages(plan["tag"], lane)}
        plan["files"] = {name: {"size": file.stat().st_size, "sha256": direct.digest(file)} for name, file in files.items()}
        assets.validate_plan(plan)
        checker = verify_apple if lane == "apple" else verify_android
        checker(plan, files, work / lane, gate, steps, log)
        check_handoff(plan)
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        print("plan=" + json.dumps(plan, sort_keys=True, separators=(",", ":")), file=output)
        print("tag=" + plan["tag"], file=output)


if __name__ == "__main__":
    if sys.argv[1] == "collect-apple":
        collect_apple(os.environ["APPLE_JOB"], ROOT / "out", Path(os.environ["AETHER_RELEASE_EVIDENCE"]),
                      Path(os.environ["RUNNER_TEMP"]) / "apple-part")
        sys.exit(0)
    if sys.argv[1] == "assemble-apple":
        assemble_dispatch()
        sys.exit(0)
    if sys.argv[1] == "preflight":
        tag = sys.argv[2]
        reviewed_tag(tag)
        build = source_build(tag, (ROOT / "app/project.yml").read_text(), (ROOT / "android/app/build.gradle.kts").read_text())
        print(f"{tag} matches the reviewed package map and Build {build}. Include both lines in the release notes.")
        print(assets.MARKER)
        print(f"<!-- vortx-build: {build} -->")
        sys.exit(0)
    require(os.environ["GITHUB_REPOSITORY"] == assets.REPO, "wrong repository")
    event = direct.read_json(Path(os.environ["GITHUB_EVENT_PATH"]))
    require(event["repository"]["full_name"] == assets.REPO, "wrong event repository")
    if sys.argv[1] == "published":
        row = event["release"]
        require(os.environ["GITHUB_EVENT_NAME"] == "release" and event["action"] == "published", "wrong event type")
        tag, rid, source = row["tag_name"], row["id"], os.environ["GITHUB_SHA"]
        assets.validate_release(row, rid, tag, source)
        build = source_contract(tag, source)
        require(assets.release_build(row) == build == assets.release_build(assets.release(rid, tag, source)),
                "release build marker differs from source")
        if tag == assets.STAGED_TAG:
            verify_public_files(row, source)
        print("Verified published prerelease and exact build.")
    elif sys.argv[1] == "dispatch":
        admit(sys.argv[2])
    elif sys.argv[1] == "verify":
        verify(event)
    else:
        raise ValueError("unknown verification mode")
