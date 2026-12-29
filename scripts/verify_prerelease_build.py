"""Admit and authenticate a single platform build for an incremental GitHub beta."""
from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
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
CURRENT = direct.NATIVE_058_BETA4_TAG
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
    pins = {direct.NATIVE_058_BETA3_TAG: aether.AETHER_7_82, direct.NATIVE_058_BETA4_TAG: aether.AETHER_7_85}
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
    expected = {direct.NATIVE_058_BETA3_TAG: "307", direct.NATIVE_058_BETA4_TAG: "313"}[tag]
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


CLOCK_COMMIT = "673dd25e6150bdd868d309d2d33812f2698a4176"
CLOCK_RECIPE = "test/account-backup-repair-inputs.cjs"
CHECKOUT_313 = "Check out the original Apple 313 source for the reviewed test rerun"
CONTROLS_313 = {
    ".github/workflows/release-tvos.yml", ".github/workflows/prerelease-assets.yml",
    ".github/workflows/attach-apple-307.yml", "scripts/prerelease_assets.py",
    "scripts/verify_prerelease_build.py", "scripts/verify-protected-apple-aether.py",
    "scripts/verify-ci-direct-beta.py", "scripts/tests/test_protected_apple_aether.py",
    "scripts/tests/test_prerelease_assets.py",
}


def control_313(plan):
    # The tag workflow fetches exactly three generations. Verify both single-parent
    # commits, including the entire diff, before using any of its build controls.
    workflow, source = assets.workflow_source(plan), plan["source"]
    assets.check_313_workflow(plan)
    require(aether.PACKAGES_BY_REF.get("refs/tags/" + assets.APPLE_313_TAG) == aether.AETHER_7_85,
            "unreviewed Apple 313 workflow package map")
    for parent, child, paths in ((source, CLOCK_COMMIT, {CLOCK_RECIPE}), (CLOCK_COMMIT, workflow, CONTROLS_313)):
        require(git("rev-list", "-1", "--parents", child).split() == [child.encode(), parent.encode()] and
                set(git("diff", "--name-only", "--no-renames", "-z", parent, child).decode().split("\0")) == paths | {""},
                "unexpected Apple 313 test or workflow diff")
        entries = git("ls-tree", "-r", "-z", child, "--", *sorted(paths)).split(b"\0")[:-1]
        require(len(entries) == len(paths) and all(row.startswith(b"100644 blob ") for row in entries),
                "unexpected Apple 313 control mode")
    require(hashlib.sha256(git("show", workflow + ":" + CLOCK_RECIPE)).hexdigest() == assets.APPLE_313_FIXTURE,
            "wrong Apple 313 backup fixture")
    if os.environ["GITHUB_EVENT_NAME"] == "workflow_run":
        require((ROOT / assets.APPLE_313_PIN).read_text() == workflow + "\n", "wrong trusted Apple 313 workflow")
    else:
        require(os.environ["BUILD_SOURCE_SHA"] == source and os.environ["GITHUB_ACTOR_ID"] == "50227842" and
                os.environ["GITHUB_TRIGGERING_ACTOR"] == "mamaclapper", "wrong Apple 313 dispatch or rerun")


def bind_recovery(plan):
    if plan["tag"] == assets.APPLE_313_TAG:
        plan.update(tag=assets.STAGED_TAG, workflow_source=plan["source"], source=assets.APPLE_313_SOURCE)
        control_313(plan)
    elif plan["tag"] == assets.RECOVERY["build_tag"]:
        plan.update(tag=assets.RECOVERY_RELEASE, recovery=assets.RECOVERY)
        assets.build_tag(plan)  # Also binds lane, release ID and attempt.


def source_contract(tag, source, *, recovery=False, workflow=None):
    control = workflow or source
    if workflow is not None:
        require(not recovery and tag == CURRENT and source == assets.APPLE_313_SOURCE and
                direct.sha(workflow, 40) != source, "wrong Apple 313 source and workflow")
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
        git("merge-base", "--is-ancestor", control, os.environ["GITHUB_SHA"])
        for path in (*assets.WORKFLOWS.values(), *resolver, ".github/workflows/prerelease-assets.yml",
                     "scripts/prerelease_assets.py", "scripts/verify_prerelease_build.py",
                     "scripts/verify-ci-direct-beta.py", "scripts/verify-protected-apple-aether.py",
                     "scripts/verify-native-apple-package.py", "scripts/verify-apple-direct-test-release.py",
                     "scripts/run-protected-account-backup-abi.py", "scripts/test-native-cutover-live-abi.sh",
                     "scripts/verify-native-engine-abi.sh", "scripts/verify-native-android-artifacts.sh",
                     "scripts/test-native-android-artifact-content.py", "scripts/test-android-native-sync-host.sh",
                     "android/native-sync-hosted.init.gradle", "android/owner-history-hosted.init.gradle",
                     "scripts/verify-android-release-signing.sh", "scripts/verify-android-release-version.sh"):
            require(git("show", f"{control}:{path}") == (ROOT / path).read_bytes(),
                    f"tag differs from trusted release tooling at {path}")
    else:
        ref = assets.RECOVERY["build_tag"] if recovery else tag
        if workflow is not None:
            ref = assets.APPLE_313_TAG
        require(os.environ["GITHUB_REF"] == "refs/tags/" + ref and control == os.environ["GITHUB_SHA"],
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
    plan["build"] = source_contract(plan["tag"], plan["source"], recovery="recovery" in plan,
                                    workflow=plan.get("workflow_source"))
    assets.checked_release(plan)
    if "workflow_source" in plan:
        with Path(env["GITHUB_ENV"]).open("a") as output:
            print("APPLE_313_WORKFLOW=" + plan["workflow_source"], file=output)
        with Path(env["GITHUB_STEP_SUMMARY"]).open("a") as summary:
            print(f"Apple app source `{plan['source']}`  \nWorkflow `{plan['workflow_source']}`  "
                  f"\nAccount test recipe SHA-256 `{assets.APPLE_313_FIXTURE}`", file=summary)
    print(admission_marker(plan))


def required_steps(lane):
    required, skipped = direct.job_contract(lane, BASELINE)
    # An older candidate's tag guard cannot stand in for the actual opt-in.
    return (ADMIT, *(name for name in required if name != "Verify protected Beta 2 artifact-only dispatch")), skipped


def job_steps(jobs, plan):
    required, skipped = required_steps(plan["lane"])
    if "workflow_source" in plan:
        required = (*required, CHECKOUT_313)
    selected = [job for job in jobs if job["name"] == direct.LANES[plan["lane"]][1]]
    require(len(selected) == 1 and all(job is selected[0] or job["conclusion"] == "skipped" for job in jobs),
            "unexpected platform job or coordinator ran")
    job = selected[0]
    require(job["status"] == "completed" and job["conclusion"] == "success" and job["head_sha"] == assets.workflow_source(plan) and
            job["run_id"] == plan["run"] and job["run_attempt"] == plan["attempt"], "wrong platform job attempt")
    steps = {}
    for name in (*required, *skipped):
        rows = [step for step in job["steps"] if step["name"] == name]
        expected = "skipped" if name in skipped else "success"
        require(len(rows) == 1 and rows[0]["status"] == "completed" and rows[0]["conclusion"] == expected,
                f"expected {expected} for {name}")
        steps[name] = rows[0]
    return job, steps


def authenticate(run, plan, work):
    lane, source, tag = plan["lane"], assets.workflow_source(plan), plan["tag"]
    workflow, _, artifact_name, _, upload = direct.LANES[lane]
    meta = assets.api(f"actions/workflows/{workflow}")
    require(meta["path"] == assets.WORKFLOWS[lane] and meta["id"] == plan["workflow_id"], "workflow identity changed")
    jobs = assets.api(f"actions/runs/{plan['run']}/attempts/{plan['attempt']}/jobs?per_page=100")
    require(jobs["total_count"] == len(jobs["jobs"]), "missing platform jobs")
    job, steps = job_steps(jobs["jobs"], plan)
    rows = assets.api(f"actions/runs/{plan['run']}/artifacts?name={artifact_name}&per_page=100")
    require(rows["total_count"] == len(rows["artifacts"]) == 1, "expected one immutable platform handoff")
    artifact_id = positive(rows["artifacts"][0]["id"])
    artifact = assets.api(f"actions/artifacts/{artifact_id}")
    pointer = artifact["workflow_run"]
    require(artifact["id"] == artifact_id and artifact["name"] == artifact_name and artifact["expired"] is False and
            positive(artifact["size_in_bytes"]) <= assets.MAX_ARCHIVE and re.fullmatch("sha256:[0-9a-f]{64}", artifact["digest"]) and
            pointer["id"] == plan["run"] and pointer["head_sha"] == source and pointer["head_branch"] == assets.build_tag(plan) and
            pointer["repository_id"] == pointer["head_repository_id"] == run["repository"]["id"],
            "invalid or stale handoff metadata")
    log = work / "job.log"
    direct.api_download(f"actions/jobs/{positive(job['id'])}/logs", log, 512 * 1024**2)
    direct.unique_step_marker(log, steps[ADMIT], "Verified incremental beta ", re.escape(admission_marker(plan)))
    if "workflow_source" in plan:
        direct.unique_step_marker(log, steps[CHECKOUT_313], "Reviewed Apple test rerun ",
                                  re.escape(f"Reviewed Apple test rerun {source} on {plan['source']}"))
    with log.open() as stream:
        direct.upload_proof(artifact, steps[upload], stream)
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


def apple_build_log(steps, log, tag):
    direct.require_step_order(steps, (ADMIT, "Show toolchain", direct.BETA15_APPLE_UPDATE, direct.BETA15_APPLE_TRAILER,
                              direct.BETA15_APPLE_SHORT_HISTORY, "Verify complete native engine ABI",
                              direct.BETA12_LIVE_ABI, direct.BETA12_APPLE_GATE, direct.BETA12_APPLE_EVIDENCE,
                              "Generate the Xcode project", direct.BETA12_AETHER_RESOLVE,
                              "Capture exact native SDK and player inputs before app compilation", "Build tvOS (Full)",
                              "Final-sign macOS before native app acceptance", "Verify exact native app selection and linked inputs",
                              direct.BETA12_AETHER_VERIFY, "Package the IPAs", direct.BETA12_AETHER_EVIDENCE,
                              "Upload the immutable app handoff"))
    prefix = direct.BETA15_APPLE_SHORT_HISTORY_MARKER
    direct.unique_step_marker(log, steps[direct.BETA15_APPLE_SHORT_HISTORY], prefix,
                              re.escape(prefix) + r"[1-9][0-9]{0,3} checks passed")
    direct.unique_step_marker(log, steps[direct.BETA12_LIVE_ABI], "app/Tests/VortxNativeLiveABITests.swift:",
                              r"app/Tests/VortxNativeLiveABITests\.swift: OK")
    if tag == direct.NATIVE_058_BETA4_TAG:
        for marker in ("Portable watch history round trips, escaping, limits, owner-free export and merge fields passed",
                       "PASS history import is scoped, repeatable, preserves newer progress and survives reopening"):
            direct.unique_step_marker(log, steps[direct.BETA12_LIVE_ABI], marker, re.escape(marker))
    for name, marker in ((direct.BETA15_APPLE_UPDATE, direct.BETA15_APPLE_UPDATE_MARKER),
                         (direct.BETA15_APPLE_TRAILER, direct.BETA15_APPLE_TRAILER_MARKER),
                         (direct.BETA15_APPLE_SHORT_HISTORY, direct.BETA15_APPLE_WATCHED_CALLSITE_MARKER),
                         (direct.BETA12_LIVE_ABI, direct.BETA15_APPLE_HOST_PREFS_MARKER),
                         ("Final-sign macOS before native app acceptance", "Protected Mac Aether link output sealed across final signing")):
        direct.unique_step_marker(log, steps[name], marker, re.escape(marker))


def live_abi(log, step, proof):
    # The runtime probe loads a dylib. Only the header is shared with the static SDK below.
    direct.unique_step_marker(log, step, "Verified unchanged library ", r"Verified unchanged library [0-9a-f]{64}")
    direct.unique_step_marker(log, step, "Verified unchanged header ",
                              re.escape("Verified unchanged header " + proof["sdkHeaderSha256"]))


def verify_apple(plan, files, directory, gate, steps, log):
    apple_build_log(steps, log, plan["tag"])
    helper = load_tool("verify-apple-direct-test-release")
    pointer = {"runId": plan["run"], "attempt": plan["attempt"]}
    source, tag = plan["source"], plan["tag"]
    identity = {"schemaVersion": 1, "sourceCommit": source, "workflowCommit": assets.workflow_source(plan), **pointer}
    build_ref = "refs/tags/" + assets.build_tag(plan)
    dispatch = {**identity, "event": "workflow_dispatch", "ref": build_ref,
                "inputs": expected_inputs("apple", tag, plan["release_id"])}
    require(direct.canonical(direct.read_json(directory / "native-ci-dispatch.json")) == direct.canonical(dispatch),
            "unexpected Apple dispatch receipt")
    require(direct.read_json(directory / "native-workflow-provenance.json") ==
            {**identity, "tag": "", "verifierSha256": direct.digest(ROOT / "scripts/verify-native-apple-package.py")},
            "wrong native verifier or Apple workflow")
    abi = gate(f"VortX-account-backup-abi-evidence-{plan['run']}-{plan['attempt']}",
               {"gate.json", "eligibility.json", "workflow-step.json", "converter.json", "service.json", "restore.json"},
               direct.BETA12_APPLE_EVIDENCE)
    proof = direct.protected_apple_gate(abi, pointer, tag, source, workflow=plan.get("workflow_source"))
    if "workflow_source" in plan:
        require(all(json.loads(abi[label + ".json"])["sourceHashes"][CLOCK_RECIPE] == assets.APPLE_313_FIXTURE
                    for label in ("converter", "service", "restore")), "unreviewed Apple 313 test input")
    inputs = direct.read_json(directory / "native-build-inputs.json")
    index = {(row["kind"], row.get("slice"), row.get("target")): direct.sha(row["sha256"]) for row in inputs["inputs"]}
    required = {(kind, arch, None) for kind in ("header", "engine") for arch in helper.NATIVE.ENGINE_SLICES.values()}
    required |= {("mpv", arch, target) for arch in helper.NATIVE.MPV_SLICES.values() for target in helper.NATIVE.MPV_TARGETS}
    required |= {("mac-server", None, None), ("mpv-manifest", None, None)}
    require(inputs["schema"] == 1 and set(index) == required and
            inputs["engineSourceRevision"] == direct.receipt_engine(tag) and inputs["features"] == helper.EXPECTED_NATIVE_FEATURES and
            len(index) == len(inputs["inputs"]) and index["engine", "macos-arm64", None] == proof["sdkArchiveSha256"] and
            {value for key, value in index.items() if key[0] == "header"} == {proof["sdkHeaderSha256"]} and
            proof["coordinatorSha256"] == direct.digest(ROOT / "scripts/run-protected-account-backup-abi.py"),
            "protected ABI evidence does not match the Apple SDK")
    live_abi(log, steps[direct.BETA12_LIVE_ABI], proof)
    names = {"aether-resolved.json", *(f"aether-{key}.json" for key in direct.BETA12_AETHER_APPS)}
    aether_reports = gate("VortX-Apple-Aether-release-evidence", names, direct.BETA12_AETHER_EVIDENCE)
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
        receipt = directory / f"native-{key}.json"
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
            require(index[binding] == value, "linked Apple input differs from captured SDK")
        aether_proof = json.loads(aether_reports[f"aether-{key}.json"])
        aether_receipt(key, aether_proof, identity, resolved["packageResolvedSha256"], resolution_sha, receipt)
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


def distribution(row, source, plans):
    """Both hosted approvals must describe the same tag, build and complete release inventory."""
    tag, rid = row["tag_name"], row["id"]
    require(tag == CURRENT and set(plans) == set(assets.WORKFLOWS), "missing platform approval")
    expected = {}
    for lane, plan in plans.items():
        assets.validate_plan(plan)
        require(plan["lane"] == lane and plan["source"] == source and plan["release_id"] == rid and
                plan["tag"] == tag and plan["build"] == "313" and "recovery" not in plan and "workflow_source" not in plan,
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
        if "workflow_source" in plan:
            assets.check_313_workflow(plan)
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
    assets.validate_run(run, plan, event=True)
    plan["build"] = source_contract(plan["tag"], plan["source"], recovery="recovery" in plan,
                                    workflow=plan.get("workflow_source"))
    check_handoff(plan)
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as directory:
        work = Path(directory)
        steps, log = authenticate(run, plan, work)

        def gate(name, roster, step):
            return direct.protected_gate_zip(name, roster, plan["run"], run["repository"]["id"], assets.build_tag(plan),
                                             assets.workflow_source(plan), steps[step], log, work, plan["lane"])[0]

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
