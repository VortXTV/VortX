#!/usr/bin/env python3
"""Verify the published Build 303 channel, its reviewed feed stage and the stable Build 302 predecessor.

The operation deliberately replaces stable 0.5.7 (Build 302) with the Latest beta Build 303 on every route.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

REPO = "VortXTV/VortX"
REPO_ID = 1261501126
RELEASE = 479731469
TAG = "v0.5.8-beta.1"
VERSION = "0.5.8"
BUILD = 303
NAME = ("VortX 0.5.8 beta 1: Android Sign in Fix, Subtitle Timing, Usenet Memory and a Top Shelf Spotlight "
        "(Build 303)")
NOTES = "Subtitle timing, remembered usenet releases, a Top Shelf spotlight and Android sign-in fixes."
PUBLISHED_AT = "2026-12-12T18:52:54Z"
BUILD_DATE = "2026-12-12"
BASE_BODY_SHA = "6cba7b727a49d806631ff9b015e1f64b81b4bcdb3d3e259c71af285d2614eadf"
BODY_SHA = "8697f0dcef3761b8160966a848e2b1f59e475960c1a1a49f0b27d1b73761975e"
CHANNEL_MARKER = "<!-- vortx-channel: latest-beta -->"
SOURCE = "b9a01645ee341035e2e0c798d60234ac924b6ccb"
CANDIDATE = TAG + "-candidate.3"
TAG_OBJECT = "44dcc0a0f7f4384727d5d722fe20a89f670d4c2f"
CANDIDATE_OBJECT = "20b7b00dbd7dc42023dd9ce547c0c18f7cfff162"
MAIN = SOURCE
STABLE_MAIN = "ecfee7cfc3520582cdd83024ef449937466bb3c2"
STAGE_SHA = "f6d52091adedc61e8893ae5bca2061cb2a21a8845dc503ef7ba0ff3e57b99397"
TARGET_RECEIPT = "2e422cc7cb13af893e6c15361d1a7fa1e5dc8aad5b39cef74455adb40bfc737b"
TARGET = "v0.5.8-beta.1:303:db32efbf6090f72338fed831b7ae330e14fc8955dfe4be7b79d33d01686b6ddb"
OLD = {
    "id": 447897160, "tag": "v0.5.7", "build": 302, "source": "c56213a20fe064b0ac1ac0cc8e607c2ef449fea1",
    "publishedAt": "2026-11-17T04:41:28Z",
    "bodySha256": "19e15c33731a76d348fc033366a2ea80e6785c2387c2276e7e1186e307e2c985",
    "generation": "v0.5.7:302:94d6ab8f4d8d808d6f7f2179f14bc21546267a97be813c926f947ad6a9ecdeec",
    "receipt": "de08551c32b8a47dc6f57f3090963811eeedf85f18101b081c7366dc4710f378",
    "sourceSha256": "73f0f276c8dcc79a9a47fde280aa81753a2b39526d1a68753be0920b8f23083f",
    "appcastSha256": "b798c480f31c60955cccec7ff2b0f52a43a90c750de2016a3fa0b2911b68faf2",
    "checksumSha256": "044602ee3085aced5212ef8023e8f5a3d846220f77d902a69585a8dabe7a23eb",
}
PROVENANCE_NAME = "VortX-Hosted-Direct-Beta-Provenance.json"
PROVENANCE_SHA = "8ca4a6553c160b3a735e557379b12076feae995e0d697d2d4b7a6af2ffde4aa3"
SUMS_NAME = "SHA256SUMS.txt"
SUMS_SHA = "54b0e0b343a7022e492b7f8d7fa3be187486ee4c95056049ee60b43af0eef008"
APPLE_SUMS_NAME = "SHA256SUMS-ci.txt"
APPLE_SUMS_SHA = "7094e5ef7d86bcc6741c4b6ebd16b1c8c34590583e658144f3af649725fc40e3"
SIGNER = "FC22B87ECD9E4FA26930A1C3E227D8F7D918C646B216032B5DA820EF1AC218CA"
SOURCE_PATH = "altstore/source.json"
PACKAGES = {
    "ios": f"VortX-iOS-{TAG}-ci.ipa",
    "tvos": f"VortX-tvOS-{TAG}-ci.ipa",
    "tvosLite": f"VortX-tvOS-lite-{TAG}-ci.ipa",
    "mac": f"VortX-macOS-{TAG}-ci.dmg",
    "androidFull": f"VortX-{VERSION}-full-mpv-universal.apk",
    "androidPlay": f"VortX-{VERSION}-play-media3-universal.apk",
    "androidBundle": f"VortX-{VERSION}-play-media3.aab",
}
# Reviewed public asset metadata: name -> (asset ID, size, SHA-256).
ASSETS = {
    PACKAGES["androidFull"]: (871343479, 168432749, "5de1935d93fd9f4dbf093c48d53eed6d02dc20ee401c64016a334df5bd7b2077"),
    PACKAGES["androidPlay"]: (871343478, 88056495, "4e332fa354de29dec2fd164b6ba1b42c001e47554f5270005c960075bfe25118"),
    PACKAGES["androidBundle"]: (871343481, 56722753, "9574577915960e7f890d84b3178258bc81997ad2317b03aaeeff508cb887ee1e"),
    PACKAGES["ios"]: (871343543, 70918227, "6ada42a24c65b32bafdd1cc41208d431bb3e0a565a21c6b1de6015f3e6cfb497"),
    PACKAGES["mac"]: (871343544, 89666220, "97d9c3bb3918f7ebb120cec9bdbfcf3ec4dee16325f63c39d4284461a93f08eb"),
    PACKAGES["tvosLite"]: (871344382, 65665829, "0c408838a2e230f8c65f3e1a74e35b3f6a38e93e938137bd2a0a8ee555d39db9"),
    PACKAGES["tvos"]: (871344517, 65992071, "fc876150d9621756b01c02c4c3762e08d0ba3a456dab1ce40c47bf2149530684"),
}
SMALL_ASSETS = {
    SUMS_NAME: (871343485, 696, SUMS_SHA),
    PROVENANCE_NAME: (871343482, 57834, PROVENANCE_SHA),
}
# Original hosted handoffs: lane -> (run, workflow ID, workflow path, job ID, job, artifact ID, name, size, SHA-256).
BUILD_LANES = {
    "apple": (48961324018, 293211344, ".github/workflows/release-tvos.yml", 150590972668, "build-tvos",
              16619111210, "VortX-tvOS-ci", 289599376,
              "7d7f89c2465d3ff2b4e8587bb08d60c6e11664d053f40ffcb067ecae0cf0efb2"),
    "android": (48961327088, 342394030, ".github/workflows/android-release.yml", 150590983468, "release-android",
                16612930654, "VortX-Android-release", 204489697,
                "59f2920a369bc8d7549ac37fb8b3939b6b98eb9cfe24a266d4a9ffb9016d8c43"),
}
APPLE_MEMBERS = {f"VortX-{platform}-ci.{kind}": PACKAGES[key] for key, platform, kind in (
    ("ios", "iOS", "ipa"), ("tvos", "tvOS", "ipa"), ("tvosLite", "tvOS-lite", "ipa"), ("mac", "macOS", "dmg"))}
ANDROID_EVIDENCE = ("SHA256SUMS-android.txt", "SIGNING_PROVENANCE.txt")
EVIDENCE_ANDROID = {
    "checksumEvidenceSha256": "9bfd1eeb5627fe09545b67aecd6a4e8859261ab4f0b0f14dd1fb34813ab9c654",
    "engineSourceCommit": "4ad78b652dfa09bc2c4c0f3d6f6cb6bc6e4d87ac",
    "nativeFeatures": "jni,server,resource-host",
    "signingAndVersionEvidenceSha256": "43ffbb841ee96dbe59d63653951f58a60210eba7ff9f98acfaa65ff8a00ffd4e",
}
EXPECTED_ROUTES = {
    "appcast.json": OLD["appcastSha256"],
    "altstore.json": OLD["sourceSha256"],
    "vortx-altstore.json": OLD["sourceSha256"],
}
STAGE_KEYS = ["schemaVersion", "action", "manifest", "source", "appcast", "checksum"]
MANIFEST_KEYS = ["schemaVersion", "tag", "build", "version", "name", "notes", "prerelease", "sourceCommit",
                 "releaseId", "generation", "feedSha256", "sourceSha256", "appcastSha256", "checksumSha256",
                 "assets", "checksumAsset", "android"]
HISTORY_BUNDLES = {"com.stremiox.app.native": ("ios", "16.0"), "com.stremiox.tv": ("tvos", "18.0")}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(raw):
    return hashlib.sha256(raw).hexdigest()


def unique_json_keys(pairs):
    result = {}
    for name, value in pairs:
        require(name not in result, f"duplicate JSON key {name}")
        result[name] = value
    return result


def reject_constant(_value):
    raise ValueError("JSON contains a non-finite number")


def load(raw):
    return json.loads(raw, object_pairs_hook=unique_json_keys, parse_constant=reject_constant)


def canonical(obj):
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":")).encode()


def asset_url(name):
    return f"https://github.com/{REPO}/releases/download/{TAG}/{name}"


def checksum_records(raw):
    records = {}
    for line in raw.decode("ascii").splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9./-]+)", line)
        require(match is not None, "invalid checksum line")
        checksum, name = match.groups()
        require(name not in records, f"duplicate checksum for {name}")
        records[name] = checksum
    return records


def checks_ref(read, prefix, tag, object_sha):
    reference = load(read(prefix + "tag-ref.json"))
    obj = load(read(prefix + "tag-object.json"))
    require(reference["ref"] == f"refs/tags/{tag}" and
            reference["object"]["type"] == "tag" and
            reference["object"]["sha"] == object_sha and
            obj["sha"] == object_sha and obj["tag"] == tag and
            obj["object"]["type"] == "commit" and obj["object"]["sha"] == SOURCE,
            f"protected tag identity differs for {tag}")


def release_identity(record, *, promoted, exact=True):
    """Build 303 is already public, non-prerelease and GitHub Latest; on GitHub only the channel marker moves.

    exact=False is for after the edge promote: the exact reviewed title and notes bytes are then no longer
    required, so a cosmetic edit cannot roll back a promoted feed. Flags and marker lines still are.
    """
    require(record["id"] == RELEASE and record["tag_name"] == TAG and
            record["target_commitish"] == SOURCE and record["draft"] is False and
            record["prerelease"] is False and record["published_at"] == PUBLISHED_AT and
            (record["name"] == NAME or not exact), "Build 303 channel identity differs")
    body = record["body"]
    lines = body.replace("\r", "").split("\n")
    require(sha256(body.encode()) == (BODY_SHA if promoted else BASE_BODY_SHA) or not exact,
            "reviewed release body differs")
    require(lines.count(CHANNEL_MARKER) == int(promoted) and
            sum("vortx-channel:" in line for line in lines) == int(promoted), "Latest beta channel marker differs")
    for marker in ("<!-- vortx-distribution: hosted-direct-beta -->",
                   f"<!-- vortx-ci-provenance-sha256: {PROVENANCE_SHA} -->"):
        require(lines.count(marker) == 1, "release body binding differs")
    return record["name"], body


def promoted_body(base):
    # Keep the release body's own CRLF line convention; consumers compare the marker after removing CR.
    require(sha256(base.encode()) == BASE_BODY_SHA, "base release body differs")
    body = base.rstrip("\r\n") + "\r\n\r\n" + CHANNEL_MARKER + "\r\n"
    require(sha256(body.encode()) == BODY_SHA, "Latest-beta notes marker bytes differ")
    return body


def previous_stable_identity(record):
    require(record["id"] == OLD["id"] and record["tag_name"] == OLD["tag"] and
            record["target_commitish"] == OLD["source"] and record["published_at"] == OLD["publishedAt"] and
            record["prerelease"] is False and record["draft"] is False and
            sha256(record["body"].encode()) == OLD["bodySha256"],
            "previous stable Build 302 identity differs")


def verified_assets(record):
    expected = {**ASSETS, **SMALL_ASSETS}
    rows = record["assets"]
    require(len(rows) == len(expected), "release asset count differs")
    result = {}
    for row in rows:
        name = row["name"]
        require(name in expected and name not in result, f"unexpected or duplicate release asset {name}")
        aid, size, digest = expected[name]
        require(row["id"] == aid and row["size"] == size and row["digest"] == f"sha256:{digest}" and
                row["state"] == "uploaded" and row["browser_download_url"] == asset_url(name),
                f"release asset identity differs for {name}")
        result[name] = {"id": aid, "size": size, "sha256": digest, "url": asset_url(name)}
    return result


def stage_asset(name):
    aid, size, digest = {**ASSETS, **SMALL_ASSETS}[name]
    return {"name": name, "checksumName": name, "url": asset_url(name), "size": size, "sha256": digest,
            "state": "uploaded", "assetId": aid}


def android_entry(flavor, engine):
    _, size, digest = ASSETS[PACKAGES["androidFull" if flavor == "full" else "androidPlay"]]
    return {"tag": TAG, "version": VERSION, "build": BUILD, "versionCode": BUILD, "name": NAME, "notes": NOTES,
            "prerelease": False, "flavor": flavor, "applicationId": "com.vortx.android", "engine": engine,
            "artifactType": "apk", "signed": True,
            "url": asset_url(PACKAGES["androidFull" if flavor == "full" else "androidPlay"]),
            "size": size, "sha256": digest, "signer": SIGNER}


def verify_history(old, new):
    # The new entry is prepended to the eight-row window of each Apple bundle and nothing else changes.
    prior = load(old)
    target = load(new)
    for bundle, (key, minimum) in HISTORY_BUNDLES.items():
        before = [app for app in prior["apps"] if app["bundleIdentifier"] == bundle]
        after = [app for app in target["apps"] if app["bundleIdentifier"] == bundle]
        require(len(before) == len(after) == 1, f"install-source bundle roster differs for {bundle}")
        head = after[0]["versions"][0]
        _, size, digest = ASSETS[PACKAGES[key]]
        require(head == {"version": VERSION, "buildVersion": str(BUILD), "date": BUILD_DATE,
                         "localizedDescription": NOTES, "downloadURL": asset_url(PACKAGES[key]),
                         "size": size, "sha256": digest, "minOSVersion": minimum},
                f"install-source head differs for {bundle}")
        require(after[0]["versions"] == [head, *before[0]["versions"]][:8], f"install-source history differs for {bundle}")
        after[0]["versions"] = before[0]["versions"]
    require(prior == target, "install source changed outside the two release histories")


def verify_stage(raw, old_source):
    """Bind every reviewed stage byte to the pinned public release and the exact predecessor source."""
    require(sha256(raw) == STAGE_SHA, "unsigned stage request bytes differ from reviewed SHA-256")
    stage = load(raw)
    require(list(stage) == STAGE_KEYS and stage["schemaVersion"] == 2 and stage["action"] == "stage" and
            raw == json.dumps(stage, ensure_ascii=False, separators=(",", ":")).encode() + b"\n",
            "unsigned stage request shape differs")
    manifest = stage["manifest"]
    source, appcast, checksum = (stage[key].encode() for key in ("source", "appcast", "checksum"))
    feed = sha256(source + b"\n" + appcast + b"\n" + checksum)
    pinned = {"schemaVersion": 2, "tag": TAG, "build": BUILD, "version": VERSION, "name": NAME, "notes": NOTES,
              "prerelease": False, "sourceCommit": SOURCE, "releaseId": str(RELEASE),
              "generation": f"{TAG}:{BUILD}:{feed}", "feedSha256": feed, "sourceSha256": sha256(source),
              "appcastSha256": sha256(appcast), "checksumSha256": sha256(checksum),
              "assets": {key: stage_asset(name) for key, name in PACKAGES.items()},
              "checksumAsset": stage_asset(SUMS_NAME),
              "android": {"full": android_entry("full", "mpv"), "play": android_entry("play", "media3")}}
    require(list(manifest) == MANIFEST_KEYS and manifest == pinned and manifest["generation"] == TARGET,
            "stage manifest differs from the pinned Build 303 release")
    require(sha256(checksum) == SUMS_SHA, "stage checksum text differs from the public checksum asset")
    parsed = load(appcast)
    require(appcast == json.dumps(parsed, ensure_ascii=False, indent=2).encode() + b"\n" and
            parsed["schemaVersion"] == 2 and parsed["_generatedFromTag"] == TAG and
            parsed["_generatedFromCommit"] == SOURCE and parsed["android"] == pinned["android"],
            "stage appcast identity differs")
    for key in ("ios", "tvos", "mac"):
        entry = parsed[key]
        asset = pinned["assets"][key]
        require(entry == {"tag": TAG, "version": VERSION, "build": BUILD, "name": NAME, "notes": NOTES,
                          "prerelease": False, "ipa": asset["url"], "url": asset["url"], "size": asset["size"],
                          "sha256": asset["sha256"],
                          "altstore": "https://vortx.tv/altstore.json" if key == "ios" else None,
                          "artifactType": "dmg" if key == "mac" else "ipa"},
                f"stage appcast entry differs for {key}")
    require(sha256(old_source) == OLD["sourceSha256"], "predecessor install source differs")
    verify_history(old_source, source)
    semantic = canonical({key: stage[key] for key in ("action", "manifest", "source", "appcast", "checksum")})
    require(sha256(semantic) == TARGET_RECEIPT, "stage semantic receipt digest differs")
    return stage


def verify(evidence, repo):
    """Verify captured predecessor, release and original handoff evidence; returns the public asset map."""
    def read(name):
        path = evidence / name
        require(path.is_file() and path.stat().st_size <= 1024 * 1024, f"invalid evidence file {name}")
        return path.read_bytes()

    def git_show(commit, path):
        return subprocess.check_output(["git", "-C", str(repo), "show", f"{commit}:{path}"])

    checks_ref(read, "", TAG, TAG_OBJECT)
    checks_ref(read, "candidate-", CANDIDATE, CANDIDATE_OBJECT)
    main = load(read("main-ref.json"))
    require(main["ref"] == "refs/heads/main" and main["object"]["type"] == "commit" and
            main["object"]["sha"] == MAIN, "main compare-and-swap base differs")
    require(sha256(read("main-source.json")) == OLD["sourceSha256"], "main source rollback bytes differ")
    for name, digest in EXPECTED_ROUTES.items():
        require(sha256(read(name)) == digest, f"predecessor bytes differ for {name}")
        headers = read(name + ".headers").decode("ascii").lower().splitlines()
        require(headers.count("x-vortx-feed-generation: " + OLD["generation"]) == 1 and
                headers.count("x-vortx-feed-state: active") == 1, f"public predecessor identity differs for {name}")

    raw_provenance = read(PROVENANCE_NAME)
    require(sha256(raw_provenance) == PROVENANCE_SHA, "approved release provenance bytes differ")
    provenance = load(raw_provenance)
    # Built as a hosted direct beta, the provenance records stable 0.5.7 as the release that had to remain.
    # Here it only proves which exact stable predecessor this operation now replaces on every route.
    stable = provenance["stableMustRemain"]
    require(provenance["repository"] == REPO and provenance["releaseId"] == RELEASE and
            provenance["sourceCommit"] == SOURCE and provenance["tag"] == TAG and
            str(provenance["build"]) == str(BUILD) and provenance["version"] == VERSION and
            provenance["distribution"] == "hosted-direct-beta" and stable["mainCommit"] == STABLE_MAIN and
            stable["latest"] == {"id": OLD["id"], "tag": OLD["tag"]} and
            stable["routes"]["feedGeneration"] == OLD["generation"], "provenance identity differs")
    for lane, (run, workflow_id, workflow, job_id, job, artifact, name, size, digest) in BUILD_LANES.items():
        receipt = provenance["builds"][lane]
        require(receipt["runId"] == run and receipt["artifactId"] == artifact and receipt["attempt"] == 1 and
                receipt["sourceCommit"] == SOURCE and receipt["headBranch"] == CANDIDATE and
                receipt["workflowId"] == workflow_id and receipt["workflow"] == workflow and
                receipt["jobId"] == job_id and receipt["jobName"] == job and receipt["artifactName"] == name and
                receipt["artifactSize"] == size and receipt["artifactSha256"] == digest and
                receipt["repositoryId"] == REPO_ID and receipt["event"] == "workflow_dispatch",
                f"{lane} build provenance differs")
    for source_path, digest in provenance["sourceFileSha256"].items():
        require(re.fullmatch(r"[.A-Za-z0-9/_-]+", source_path) is not None and
                all(part not in {"", ".", ".."} for part in source_path.split("/")),
                "invalid source contract path")
        require(sha256(git_show(SOURCE, source_path)) == digest, f"protected source bytes differ for {source_path}")
    for commit in (MAIN, STABLE_MAIN):
        require(sha256(git_show(commit, SOURCE_PATH)) == OLD["sourceSha256"], "exact main Git object source differs")
    subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", STABLE_MAIN, MAIN], check=True)

    packages = provenance["artifacts"]
    require(len(packages) == 7 and {row["name"] for row in packages} == set(ASSETS) and
            all(row["build"] == str(BUILD) and row["version"] == VERSION and
                (row["size"], row["sha256"]) == ASSETS[row["name"]][1:] for row in packages),
            "public provenance package roster differs")
    record = load(read("release.json"))
    latest = load(read("latest.json"))
    previous_stable_identity(load(read("stable.json")))
    identity = release_identity(record, promoted=False)
    require(release_identity(latest, promoted=False) == identity, "GitHub Latest differs from exact Build 303")
    assets = verified_assets(record)
    require(verified_assets(latest) == assets, "GitHub Latest assets differ from exact Build 303")
    raw_sums = read(SUMS_NAME)
    require(sha256(raw_sums) == SUMS_SHA and
            checksum_records(raw_sums) == {name: row[2] for name, row in ASSETS.items()},
            "public checksums differ from the seven verified packages")

    raw_apple = read(APPLE_SUMS_NAME)
    require(sha256(raw_apple) == APPLE_SUMS_SHA and checksum_records(raw_apple) ==
            {f"out/{member}": ASSETS[public][2] for member, public in APPLE_MEMBERS.items()},
            "original Apple handoff checksums differ from public packages")
    require(provenance["evidence"]["android"] == EVIDENCE_ANDROID, "Android signing/native evidence binding differs")
    android_sums = read(ANDROID_EVIDENCE[0])
    android_signing = read(ANDROID_EVIDENCE[1])
    require(sha256(android_sums) == EVIDENCE_ANDROID["checksumEvidenceSha256"] and
            sha256(android_signing) == EVIDENCE_ANDROID["signingAndVersionEvidenceSha256"],
            "original Android handoff bytes differ")
    require(checksum_records(android_sums) == {PACKAGES[key]: ASSETS[PACKAGES[key]][2] for key in
                                               ("androidFull", "androidPlay", "androidBundle")},
            "original Android checksums differ from public provenance")
    signing_text = android_signing.decode("utf-8")
    require(re.findall(r"(?m)^Android versionCode: (\d+)$", signing_text) == [str(BUILD)] and
            re.findall(r"(?m)^Android versionName: ([^\r\n]+)$", signing_text) == [VERSION] and
            re.findall(r"(?m)^source commit: ([0-9a-f]{40})$", signing_text) == [SOURCE],
            "Android signing evidence build, version or source differs")
    signer_lines = re.findall(r"(?m)^  signer SHA-256: ([0-9A-F:]+)$", signing_text)
    require([item.replace(":", "") for item in signer_lines] == [SIGNER] * 3,
            "Android signer differs from the production signer")
    return assets


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--stage", type=Path, required=True)
    parser.add_argument("--repo", type=Path, required=True)
    args = parser.parse_args()
    try:
        assets = verify(args.evidence, args.repo)
        stage = verify_stage(args.stage.read_bytes(), (args.evidence / "main-source.json").read_bytes())
    except (OSError, KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Feed guard refused: {error}", file=sys.stderr)
        return 1
    print(json.dumps({"releaseId": RELEASE, "tag": TAG, "sourceCommit": SOURCE, "build": BUILD,
                      "provenanceSha256": PROVENANCE_SHA, "expectedMainCommit": MAIN,
                      "publicPredecessor": OLD["generation"], "generation": stage["manifest"]["generation"],
                      "receiptSha256": TARGET_RECEIPT, "stageSha256": STAGE_SHA, "assets": assets},
                     sort_keys=True, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
