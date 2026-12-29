"""Create-only asset attachment for an explicitly opted-in beta. Build 313 stages both platforms on a draft.

The approval job downloads exactly this module at its trusted workflow revision
and verifies its digest. Never import code from a build or extract a whole ZIP.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile

REPO = "VortXTV/VortX"
STAGED_TAG = "v0.5.8-beta.4"
MARKER = "<!-- vortx-distribution: incremental-beta -->"
WORKFLOWS = {"apple": ".github/workflows/release-tvos.yml", "android": ".github/workflows/android-release.yml"}
MAX_ARCHIVE = 5 * 1024**3

# One test-only recovery, with separate public and hosted identities. Never retarget the release.
RECOVERY_RELEASE = "v0.5.8-beta.3"
RECOVERY_ID = 487223362
RECOVERY = {"build_tag": "v0.5.8-beta.3-candidate.1",
            "release_source": "c550fdd7d50e34af0a321f8a19836a587ea590f2",
            "test_source": "680eb6904eb9395dddc0b795211d02d250b54a28"}
ANDROID_INVENTORY = "5c2b7c54990ea20cb0645976ede79860863eacafd7b7a5dd53450bbf9eb3eadd"


# This recovery uses the immutable release checkout. The separate Actions revision
# supplies the reviewed backup test recipe and its verification tooling only.
APPLE_313_TAG = STAGED_TAG + "-candidate.1"
APPLE_313_ID = 501621267
APPLE_313_SOURCE = "8fec36174af2c0133f30f8406bd576f5f1dd600f"
APPLE_313_FIXTURE = "6c42219c291012f5cdfc24ea07d811fbdbf5237f6a26da71e7b2aa64c2eaace8"
APPLE_313_PIN = "scripts/apple-313-recovery.commit"
ANDROID_313_INVENTORY = "7d43543181891f05f026829d21b0e94ec13b95fda1cab93a21e6eb09c1f37ebf"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def positive(value):
    require(type(value) is int and 0 < value < 2**63, "invalid numeric identity")
    return value


def version(tag):
    match = re.fullmatch(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-beta\.([1-9][0-9]*)", tag)
    require(match and tuple(map(int, match.groups())) > (0, 5, 8, 2), "expected a future strict beta tag")
    return ".".join(match.groups()[:3])


def packages(tag, lane):
    """Map only the original package names to their public names. No raw build receipts."""
    base = version(tag)
    require(lane in WORKFLOWS, "unsupported release platform")
    if lane == "apple":
        names = ["VortX-iOS-ci.ipa", "VortX-tvOS-ci.ipa", "VortX-tvOS-lite-ci.ipa", "VortX-macOS-ci.dmg"]
        return {name: name.replace("-ci.", f"-{tag}-ci.") for name in names}
    return {f"VortX-{base}-{suffix}": f"VortX-{base}-{suffix}" for suffix in
            ("full-mpv-universal.apk", "play-media3-universal.apk", "play-media3.aab")}


def metadata(lane):
    return f"SHA256SUMS-{lane}.txt", f"VortX-{lane}-CI.json"


def release_build(row):
    # This is the first build indicator the installed Apple update checker reads.
    markers = [line for line in (row.get("body") or "").splitlines() if "vortx-build:" in line.lower()]
    match = len(markers) == 1 and re.fullmatch(r"<!-- vortx-build: ([1-9][0-9]*) -->", markers[0])
    require(match and int(match[1]) > 306, "missing, ambiguous or ineligible public build marker")
    return match[1]


def validate_release(row, rid, tag, source, *, staging=False):
    if staging:
        require(tag == STAGED_TAG and row.get("draft") is True and
                "published_at" in row and row["published_at"] is None, "expected the unpublished Beta 4 draft")
    else:
        require(row.get("draft") is False and isinstance(row.get("published_at"), str) and row["published_at"],
                "expected a published release")
    if tag == STAGED_TAG:
        require(release_build(row) == "313", "wrong Beta 4 build")
    version(tag)
    require(positive(row["id"]) == positive(rid) and row["tag_name"] == tag and
            re.fullmatch("[0-9a-f]{40}", source) and row["target_commitish"] == source and
            row.get("prerelease") is True and row.get("immutable") is False,
            "expected the exact mutable prerelease and source SHA")
    release_build(row)
    body = row.get("body") or ""
    require(body.splitlines().count(MARKER) == 1 and body.lower().count("vortx-distribution:") == 1 and
            not re.search(r"vortx-(?:channel|platforms|ci-provenance-sha256):", body, re.I),
            "expected the unique incremental beta marker and no channel overrides")
    allowed = {name for lane in WORKFLOWS for name in (*packages(tag, lane).values(), *metadata(lane))}
    names = [item["name"] for item in row["assets"]]
    require(len(names) == len(set(names)) and set(names) <= allowed and
            all(item["state"] == "uploaded" for item in row["assets"]),
            "unexpected, duplicate or unfinished asset on prerelease")


def workflow_source(plan):
    if "workflow_source" not in plan:
        return plan["source"]
    require(plan["tag"] == STAGED_TAG and plan["source"] == APPLE_313_SOURCE and
            plan["release_id"] == APPLE_313_ID and plan["lane"] == "apple" and "recovery" not in plan and
            re.fullmatch("[0-9a-f]{40}", plan["workflow_source"]) and plan["workflow_source"] != plan["source"],
            "unexpected Apple 313 recovery identity")
    return plan["workflow_source"]


def check_313_workflow(plan):
    workflow = workflow_source(plan)
    ref = api("git/ref/tags/" + APPLE_313_TAG)["object"]
    pin = base64.b64decode(api(f"contents/{APPLE_313_PIN}?ref=main")["content"])
    require(ref["type"] == "commit" and ref["sha"] == workflow and pin == (workflow + "\n").encode(),
            "Apple 313 workflow differs from the approved tag or pin")


def build_tag(plan):
    if "workflow_source" in plan:
        workflow_source(plan)
        return APPLE_313_TAG
    if "recovery" not in plan:
        return plan["tag"]
    require(plan["recovery"] == RECOVERY and plan["tag"] == RECOVERY_RELEASE and
            plan["release_id"] == RECOVERY_ID and plan["lane"] == "apple" and
            plan["attempt"] == 1 and
            plan["source"] not in RECOVERY.values(), "unexpected Apple recovery identity")
    return RECOVERY["build_tag"]


def release_source(plan):
    return plan["source"] if "recovery" not in plan else RECOVERY["release_source"]


def checked_release(plan):
    row = release(plan["release_id"], plan["tag"], release_source(plan), staging=plan["tag"] == STAGED_TAG)
    if "workflow_source" in plan:
        check_313_workflow(plan)
        android = {*packages(STAGED_TAG, "android").values(), *metadata("android")}
        items = sorted([a["name"], a["id"], a["size"], a["digest"]] for a in row["assets"] if a["name"] in android)
        require(hashlib.sha256(json.dumps(items, separators=(",", ":")).encode()).hexdigest() == ANDROID_313_INVENTORY,
                "original signed Android 313 inventory changed")
        require(plan["build"] == "313" and all(value in row["body"] for value in
                (APPLE_313_TAG, workflow_source(plan), APPLE_313_FIXTURE)), "missing Apple 313 recovery disclosure")
    if "recovery" in plan:
        ref = api("git/ref/tags/" + build_tag(plan))["object"]
        require(ref["type"] == "commit" and ref["sha"] == plan["source"], "Apple recovery tag moved")
        android = {*packages(plan["tag"], "android").values(), *metadata("android")}
        items = sorted([a["name"], a["id"], a["size"], a["digest"]] for a in row["assets"] if a["name"] in android)
        require(hashlib.sha256(json.dumps(items, separators=(",", ":")).encode()).hexdigest() == ANDROID_INVENTORY,
                "original Android assets changed")
        require(plan["build"] == "307", "unexpected Apple recovery build")
    require(release_build(row) == plan["build"], "published build marker differs from accepted packages")
    return row


def validate_run(run, plan, *, event=False):
    repo, head = run["repository"], run["head_repository"]
    if "workflow_source" in plan:
        # The webhook may omit the rerun actor. Require an authenticated live
        # record for the same attempt, never infer it from the initial actor.
        if event and "triggering_actor" not in run:
            validate_run(api(f"actions/runs/{positive(plan['run'])}"), plan)
        else:
            require((run.get("triggering_actor") or {}).get("id") == 50227842, "unexpected Apple 313 rerun actor")
        require(repo["id"] == 1261501126 and plan["workflow_id"] == 293211344 and run["actor"]["id"] == 50227842,
                "unexpected Apple 313 repository, workflow or actor")
    if "recovery" in plan:
        require(repo["id"] == 1261501126 and plan["workflow_id"] == 293211344,
                "unexpected recovery repository or workflow")
    require(repo["full_name"] == head["full_name"] == REPO and positive(repo["id"]) == positive(head["id"]) and
            run["id"] == plan["run"] and run["run_attempt"] == plan["attempt"] and
            run["workflow_id"] == plan["workflow_id"] and run["path"] == WORKFLOWS[plan["lane"]] and
            run["head_branch"] == build_tag(plan) and run["head_sha"] == workflow_source(plan) and
            run["display_title"] == f"VortX prerelease {plan['release_id']}" and
            run["event"] == "workflow_dispatch" and run["status"] == "completed" and run["conclusion"] == "success",
            "expected the same successful, opted-in hosted workflow dispatch and attempt")


def validate_plan(plan):
    keys = {"tag", "source", "release_id", "lane", "build", "run", "attempt", "workflow_id",
            "artifact", "archive_sha256", "archive_size", "files"}
    if "workflow_source" in plan:
        workflow_source(plan)
        require(plan["build"] == "313" and plan["workflow_id"] == 293211344, "wrong Apple 313 plan")
        keys.add("workflow_source")
    if "recovery" in plan:
        build_tag(plan)
        require(plan["build"] == "307" and plan["workflow_id"] == 293211344, "unexpected recovery build or workflow")
        keys.add("recovery")
    require(set(plan) == keys, "unexpected approval plan")
    for key in ("release_id", "run", "attempt", "artifact", "workflow_id", "archive_size"):
        positive(plan[key])
    require(re.fullmatch(r"[1-9][0-9]*", plan["build"]) and int(plan["build"]) > 306 and
            re.fullmatch("[0-9a-f]{40}", plan["source"]) and re.fullmatch("[0-9a-f]{64}", plan["archive_sha256"]) and
            plan["archive_size"] <= MAX_ARCHIVE, "unsupported build or invalid source/archive")
    require(set(plan["files"]) == set(packages(plan["tag"], plan["lane"])), "wrong verified package roster")
    for record in plan["files"].values():
        require(set(record) == {"size", "sha256"} and positive(record["size"]) <= 2 * 1024**3 and
                re.fullmatch("[0-9a-f]{64}", record["sha256"]), "invalid verified package digest/size")


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", "--method", "GET", "--", f"repos/{REPO}/{path}"]))


def check_tag(tag, source):
    version(tag)
    obj = api(f"git/ref/tags/{tag}")["object"]
    for _ in range(3):
        if obj["type"] != "tag":
            break
        require(re.fullmatch("[0-9a-f]{40}", obj["sha"]), "invalid tag object")
        obj = api("git/tags/" + obj["sha"])["object"]
    require(obj["type"] == "commit" and obj["sha"] == source, "release tag moved or does not match source")


def release(rid, tag, source, *, staging=False):
    check_tag(tag, source)
    row = api(f"releases/{positive(rid)}")
    validate_release(row, rid, tag, source, staging=staging)
    return row


def current(plan):
    validate_run(api(f"actions/runs/{plan['run']}"), plan)
    return checked_release(plan)


def digest(path):
    with path.open("rb") as stream:
        result = hashlib.sha256()
        while chunk := stream.read(1024**2):
            result.update(chunk)
        return result.hexdigest()


def extract(plan, directory):
    archive = directory / "handoff.zip"
    # curl never forwards the authorization header to the redirected storage host.
    subprocess.run(["curl", "-q", "--silent", "--show-error", "--fail", "--location", "--proto", "=https",
                    "--proto-redir", "=https", "--max-time", "600", "--max-filesize", str(plan["archive_size"]),
                    "--header", "@-", "--output", str(archive),
                    f"https://api.github.com/repos/{REPO}/actions/artifacts/{plan['artifact']}/zip"],
                   input=("Authorization: Bearer " + os.environ["GH_TOKEN"] + "\n").encode(), check=True)
    require(archive.stat().st_size == plan["archive_size"] and digest(archive) == plan["archive_sha256"],
            "approved CI handoff ZIP changed")
    with zipfile.ZipFile(archive) as zipped:
        for name, proof in plan["files"].items():
            entries = [row for row in zipped.infolist() if row.filename == name]
            require(len(entries) == 1 and entries[0].file_size == proof["size"] and
                    stat.S_IFMT(entries[0].external_attr >> 16) in (0, stat.S_IFREG), "unexpected archive member")
            with zipped.open(entries[0]) as source, (directory / name).open("xb") as target:
                shutil.copyfileobj(source, target)


def upload(rid, file):
    # Stream the file with a known length. Never follow redirects with the release credential.
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", file.name), "invalid asset name")
    url = f"https://uploads.github.com/repos/{REPO}/releases/{positive(rid)}/assets?name={file.name}"
    token = os.environ["GH_TOKEN"]
    require(token and not re.search(r"\s", token), "invalid upload credential")
    code = subprocess.check_output([
        "curl", "-q", "--silent", "--show-error", "--proto", "=https", "--max-time", "600",
        "--request", "POST", "--upload-file", str(file), "--header", "Content-Type: application/octet-stream",
        "--header", "@-", "--output", os.devnull, "--write-out", "%{http_code}", "--", url,
    ], input=f"Authorization: Bearer {token}\n".encode(), env={"PATH": os.environ["PATH"]})
    # A duplicate is accepted only if the next inventory and public readback match our original bytes.
    require(code in (b"201", b"422"), f"asset upload failed for {file.name}")


def readback(tag, file):
    public_readback(tag, file.name, file.stat().st_size, digest(file))


def public_readback(tag, name, expected, checksum):
    version(tag)
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name), "invalid asset name")
    url = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
    require(positive(expected) <= 2 * 1024**3 and re.fullmatch("[0-9a-f]{64}", checksum), "invalid public asset")
    size, hashed = 0, hashlib.sha256()
    command = ["curl", "-q", "--silent", "--show-error", "--fail", "--location", "--max-redirs", "4",
               "--proto", "=https", "--proto-redir", "=https", "--max-time", "600",
               "--max-filesize", str(expected), "--", url]
    with subprocess.Popen(command, stdout=subprocess.PIPE, env={"PATH": os.environ["PATH"]}) as download:
        while chunk := download.stdout.read(1024**2):
            size += len(chunk)
            require(size <= expected, "public asset exceeds approved size")
            hashed.update(chunk)
        require(download.wait() == 0, f"public read failed for {name}")
    require(size == expected and hashed.hexdigest() == checksum, f"public bytes differ for {name}")


def draft_readback(asset, file):
    """Read only the accepted asset ID through the repository API. Never forward credentials to a redirect."""
    size = positive(file.stat().st_size)
    require(asset["name"] == file.name and asset["size"] == size and size <= 2 * 1024**3 and
            asset["digest"] == "sha256:" + digest(file), "unexpected draft asset")
    command = ["gh", "api", "--method", "GET", "-H", "Accept: application/octet-stream", "--",
               f"repos/{REPO}/releases/assets/{positive(asset['id'])}"]
    hashed, seen = hashlib.sha256(), 0
    with subprocess.Popen(command, stdout=subprocess.PIPE) as download:
        try:
            while chunk := download.stdout.read(1024**2):
                seen += len(chunk)
                require(seen <= size, "draft asset exceeds approved size")
                hashed.update(chunk)
        finally:
            download.stdout.close()
        require(download.wait() == 0, f"draft read failed for {file.name}")
    require(seen == size and hashed.hexdigest() == digest(file), "draft bytes differ from approved artifact")


def attach(plan, directory):
    validate_plan(plan)
    tag, lane = plan["tag"], plan["lane"]
    roster = packages(tag, lane)
    checksums, proof = metadata(lane)
    files = {}
    for name, published in sorted(roster.items()):
        local = directory / name
        require(local.is_file() and not local.is_symlink() and
                {"size": local.stat().st_size, "sha256": digest(local)} == plan["files"][name],
                f"unverified package {name}")
        files[published] = directory / published
        if local != files[published] and not files[published].exists():
            os.link(local, files[published])
        require(local.samefile(files[published]), "unexpected public package path")
    files[checksums] = directory / checksums
    files[checksums].write_text("".join(f"{plan['files'][key]['sha256']}  {roster[key]}\n" for key in sorted(roster)))
    files[proof] = directory / proof
    # The tagged publication verifier expects the original build-input schema.
    # source is the actual checkout, run/attempt identify the hosted workflow.
    # Keep the additional workflow pin in the approval and the release notes.
    public_plan = {key: value for key, value in plan.items() if key != "workflow_source"}
    validate_plan(public_plan)
    files[proof].write_text(json.dumps(public_plan, sort_keys=True, indent=2) + "\n")
    expected = {name: (file.stat().st_size, "sha256:" + digest(file)) for name, file in files.items()}

    def inventory():
        row = current(plan)
        validate_release(row, plan["release_id"], tag, release_source(plan), staging=tag == STAGED_TAG)
        found = {item["name"]: (item["size"], item.get("digest")) for item in row["assets"]}
        for name in expected.keys() & found.keys():
            require(found[name] == expected[name], f"conflicting asset {name}, refusing replacement")
        return found

    # Check the complete set before the first upload, then recheck identity before each create.
    found = inventory()
    for name, file in files.items():
        if name not in found:
            upload(plan["release_id"], file)
            found = inventory()
            require(name in found, f"missing upload {name}, retry this attachment workflow")
    if tag == STAGED_TAG:
        staged = {item["name"]: item for item in current(plan)["assets"]}
        for name, file in files.items():
            draft_readback(staged[name], file)
        final = {item["name"]: item for item in current(plan)["assets"]}
        require(all(staged[name]["id"] == final[name]["id"] for name in files), "draft asset replaced during verification")
    else:
        for file in files.values():
            readback(tag, file)
    require(expected.keys() <= inventory().keys(), "asset removed during verification")
    print(f"Verified {len(files)} {lane} assets for {tag} from hosted run {plan['run']}.")


if __name__ == "__main__":
    plan = json.loads(os.environ["VERIFIED_PLAN"])
    validate_plan(plan)
    require(os.environ["GITHUB_REPOSITORY"] == REPO and os.environ["GITHUB_EVENT_NAME"] == "workflow_run" and
            os.environ["GITHUB_REF"] == "refs/heads/main", "release writer requires the default branch")
    validate_run(json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes())["workflow_run"], plan, event=True)
    current(plan)
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as work:
        extract(plan, Path(work))
        attach(plan, Path(work))
