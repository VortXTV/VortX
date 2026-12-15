#!/usr/bin/env python3
"""Verify the published Build 306 channel, its reviewed feed stage and the Latest beta Build 303 predecessor.

The operation deliberately replaces Beta 1 (Build 303) with the Latest beta Build 306 on every route.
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
RELEASE = 481597815
TAG = 'v0.5.8-beta.2'
VERSION = "0.5.8"
BUILD = 306
NAME = ('VortX 0.5.8 beta 2 • Watch Party, Contributor Engine access, smarter Next, custom source badges '
 'and much more (Build 306)')
NOTES = ('Start a Watch Party before you pick a film, chat while you watch and use your phone as the '
 'host’s remote. Next remembers your stream. Search sources by name, customise badges and try the '
 'updated player controls.')
PUBLISHED_AT = '2026-12-15T09:37:20Z'
BUILD_DATE = '2026-12-15'
BASE_BODY_SHA = '959b51917c6dcef22aa1c11dcfb4b3f027d6848e79f69955937761bcff375da9'
BODY_SHA = 'a2b6514729956989740b1a5cbf32a4db52a8c2d320b7801ffebc16e21052fc71'
CHANNEL_MARKER = "<!-- vortx-channel: latest-beta -->"
SOURCE = '6f2e1eb5a98c101c54ca0ae9f75e0edab4d1097d'
CANDIDATES = {'apple': ('v0.5.8-beta.2-candidate.4',
           '01ba1b6a6d07c218b9beb3e0d200722325cf871c',
           '5c9ea91bef90d1d081b694aa777f54bc7543a5c1',
           '7a4f18b1ead0759feeccc3dcc4121bb016db27d5'),
 'android': ('v0.5.8-beta.2-candidate.6',
             '8797b7edc1b13c6fdf5a27d9edfce86e8a2c11f7',
             '1acd7d7ce35ffd63c5df44ba41a426c154330db9',
             '2cdbf3e7459c760229c11c040248fd5f932b352f')}
TAG_OBJECT = 'ae280d6decf0e076ab8315756bd0bc39bbec189b'
FINAL_TREE = '98314e4d2a17f613bcabe672accb50a7f6ca6b6b'
MAIN = '700e6569051c2865739fbe55bb2f1a13fc3891d1'
STABLE_MAIN = '700e6569051c2865739fbe55bb2f1a13fc3891d1'
STAGE_SHA = 'a608a10d75be05e1b1744acf963614a9f2364e04f77341937fb7f3ab7588692a'
TARGET_RECEIPT = '610314cbafa66f6c47708e3d1f75751a285e49626edaf50dde5eedef7a848ce8'
TARGET = 'v0.5.8-beta.2:306:241e90c3ca73ea1422a7686d28950e1f732d20b8749e42b9950c4161176d546c'
OLD = {'id': 479731469,
 'tag': 'v0.5.8-beta.1',
 'build': 303,
 'source': 'b9a01645ee341035e2e0c798d60234ac924b6ccb',
 'publishedAt': '2026-12-12T18:52:54Z',
 'bodySha256': '8697f0dcef3761b8160966a848e2b1f59e475960c1a1a49f0b27d1b73761975e',
 'generation': 'v0.5.8-beta.1:303:db32efbf6090f72338fed831b7ae330e14fc8955dfe4be7b79d33d01686b6ddb',
 'receipt': '2e422cc7cb13af893e6c15361d1a7fa1e5dc8aad5b39cef74455adb40bfc737b',
 'sourceSha256': 'e5d977aa7964fc8d2b05a9df27fbc1591b08dd20b5aa7c24ad88dd71cd50235b',
 'appcastSha256': '93ad89734996d709abdef59c5ac45b17e50d9fece7e93aa6983b563234cb2f8e',
 'checksumSha256': '54b0e0b343a7022e492b7f8d7fa3be187486ee4c95056049ee60b43af0eef008'}
PROVENANCE_NAME = "VortX-Hosted-Direct-Beta-Provenance.json"
PROVENANCE_SHA = '74d05799bb3175b5ac3a3ace76498b98936723ba8e544d8a06a742b61a047dce'
SUMS_NAME = "SHA256SUMS.txt"
SUMS_SHA = '8fe0d6156ec043ff965134845902f606c71b680bcb02ed48d6322ebb33c57e00'
APPLE_SUMS_NAME = "SHA256SUMS-ci.txt"
APPLE_SUMS_SHA = '0cea387e7e3199873d22a9f8803fdb7bfa2efc59b4095db8ddb9962543060bd5'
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
ASSETS = {'VortX-iOS-v0.5.8-beta.2-ci.ipa': (884336824,
                                    76425520,
                                    'b74b2a4ab0fa80f758f6a897dea4229a044903403cac270ed3d67847f1771cc1'),
 'VortX-tvOS-v0.5.8-beta.2-ci.ipa': (884337491,
                                     71330357,
                                     'd10482c926d9337bd4e92b666d55a27ed032cb694694e55f3c9dcdcc07f77dae'),
 'VortX-tvOS-lite-v0.5.8-beta.2-ci.ipa': (884338248,
                                          70850314,
                                          '2f935ef0eab5f3c976d4ee809d3bab9d6aa1bc44f4d2194f648e05ae8a781cc3'),
 'VortX-macOS-v0.5.8-beta.2-ci.dmg': (884338916,
                                      98946215,
                                      'bf7a1b89b82e821c82fc3769f969c6da28ce2d0e304597d114dcb0c76feb06a6'),
 'VortX-0.5.8-full-mpv-universal.apk': (884332993,
                                        194964226,
                                        'cc85135bea824145cdd11b10bda6581c677a8581d800c30f3afdba782fcd0bca'),
 'VortX-0.5.8-play-media3-universal.apk': (884334603,
                                           114633382,
                                           '1299cd83619dd0f1440b202aaef383fe4284df75061685fd81fe7f2959588797'),
 'VortX-0.5.8-play-media3.aab': (884335463,
                                 107718345,
                                 '91084ada4fe96f53bccc96a9fb3e1dbf451b866d8292047620c5144e685645c2')}
SMALL_ASSETS = {'SHA256SUMS.txt': (884339781,
                    696,
                    '8fe0d6156ec043ff965134845902f606c71b680bcb02ed48d6322ebb33c57e00'),
 'VortX-Hosted-Direct-Beta-Provenance.json': (884340057,
                                              68137,
                                              '74d05799bb3175b5ac3a3ace76498b98936723ba8e544d8a06a742b61a047dce')}
# Original hosted handoffs: lane -> (run, workflow ID, workflow path, job ID, job, artifact ID, name, size, SHA-256).
BUILD_LANES = {'apple': (49422154529,
           293211344,
           '.github/workflows/release-tvos.yml',
           152125103275,
           'build-tvos',
           16840212918,
           'VortX-tvOS-ci',
           312090175,
           '5404cead3cf01ba2cc978355eb59e171c9d733539aa238e1d0c59584decc4bee'),
 'android': (49486567629,
             342394030,
             '.github/workflows/android-release.yml',
             152342632511,
             'release-android',
             16856326995,
             'VortX-Android-release',
             281694379,
             'c497eaf14b598cf1d518acab8de1cf2b00928cf3dacc0571d5978f9f69c0e581')}
APPLE_MEMBERS = {f"VortX-{platform}-ci.{kind}": PACKAGES[key] for key, platform, kind in (
    ("ios", "iOS", "ipa"), ("tvos", "tvOS", "ipa"), ("tvosLite", "tvOS-lite", "ipa"), ("mac", "macOS", "dmg"))}
ANDROID_EVIDENCE = ("SHA256SUMS-android.txt", "SIGNING_PROVENANCE.txt")
EVIDENCE_ANDROID = {'checksumEvidenceSha256': 'baefbf4061102aeca631fffbabe0441bff0e2083a360df2e133923110954c46c',
 'engineSourceCommit': 'e398eb352b9396ae02e86557a9edd191d51065e9',
 'nativeFeatures': 'jni,server,resource-host',
 'signingAndVersionEvidenceSha256': '4a942b0f11c75e2b2ac0a9db86418d224e0769a40ef0229203cb824c1eb63bb9'}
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



def tag_inputs():
    yield "", TAG, TAG_OBJECT, SOURCE
    for lane, (tag, obj, commit, _) in CANDIDATES.items():
        yield lane + "-candidate-", tag, obj, commit


def source_git(repo, *args, data=None):
    import os
    return subprocess.check_output(["git", "-C", str(repo), *args], input=data,
                                   env={**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "",
                                        "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_REPLACE_OBJECTS": "1"})


def source_contract(repo, commit, hashes):
    import io
    keys = sorted(hashes)
    require(all(re.fullmatch(r"[.A-Za-z0-9/_-]+", name) and
                all(part not in {"", ".", ".."} for part in name.split("/")) for name in keys),
            "invalid source contract path")
    require(len(keys) == 41 and sha256("\n".join(keys).encode()) ==
            "4113ca94216eb6cb71e816c480391036407d4dee2ce0cd5aa8ba33cf4068e8fa",
            "expected the exact 41 protected source paths")
    query = "".join(f"{commit}:{name}\n" for name in keys).encode()
    blobs = io.BytesIO(source_git(repo, "cat-file", "--batch", data=query))
    for name in keys:
        header = blobs.readline().split()
        require(len(header) == 3 and header[1] == b"blob", f"missing protected source blob {name}")
        content = blobs.read(int(header[2]))
        require(blobs.read(1) == b"\n" and sha256(content) == hashes[name],
                f"protected source bytes differ for {name}")
    require(not blobs.read(), "unexpected protected Git output")


def source_pair(repo, proof):
    def git(*args):
        return source_git(repo, *args)
    apple, android = (CANDIDATES[lane][2] for lane in ("apple", "android"))
    intermediate = "b537769078f6d94debcfd02d6deed6b1bcb9823d"
    reviewed = {b"scripts/verify-ci-direct-beta.py", b"scripts/tests/test_ci_direct_beta.py"}
    ci = reviewed | {b".github/workflows/android-release.yml", b".github/workflows/release-tvos.yml",
                     b".github/workflows/release-packaging-validation.yml",
                     b"scripts/verify-protected-apple-aether.py", b"scripts/tests/test_protected_apple_aether.py"}
    helper = b"scripts/prepare-android-compose-ci.sh"
    addition = b":000000 100644 " + b"0" * 40 + b" 6696f702ff3b3a9e6539a757984a34ff285abc81 A"
    for base, child, expected in ((apple, intermediate, ci), (intermediate, android, ci | {helper}),
                                  (android, SOURCE, reviewed)):
        parents = git("show", "-s", "--format=%P", child).decode().split()
        require(len(parents) == 2 and parents[0] == base, "unexpected paired merge parents")
        rows = git("diff", "--raw", "--abbrev=40", "--no-renames", "-z", base, child, "--").split(b"\0")
        require(len(rows) == 2 * len(expected) + 1 and set(rows[1::2]) == expected and
                all(r == addition if name == helper else re.fullmatch(rb":100644 100644 [0-9a-f]{40} [0-9a-f]{40} M", r)
                    for r, name in zip(rows[:-1:2], rows[1::2])),
                "unapproved paired release source change")
    entries = git("ls-tree", "--full-tree", "-r", "-z", apple).split(b"\0")[:-1]
    product = [r + b"\0" for r in entries if r.split(b"\t", 1)[1] not in ci]
    require(len(product) == 4369 and sha256(b"".join(product)) ==
            "103c208b0be74a538e5891d33972e665bfdd7da65397a4700ea816bda9af8a35",
            "reviewed product input set differs")
    for lane, (_, _, commit, tree) in CANDIDATES.items():
        require(git("rev-parse", "--verify", commit + "^{tree}").decode().strip() == tree,
                f"{lane} Git tree differs")
        hashes = proof["builds"][lane]["sourceFileSha256"]
        require(hashes.keys() == proof["sourceFileSha256"].keys(), f"{lane} source keys differ")
        source_contract(repo, commit, hashes)
    require(git("rev-parse", "--verify", SOURCE + "^{tree}").decode().strip() == FINAL_TREE,
            "final release Git tree differs")
    source_contract(repo, SOURCE, proof["sourceFileSha256"])


def check_original(lane, run, job, artifact):
    rid, wid, path, jid, job_name, aid, name, size, digest = BUILD_LANES[lane]
    tag, _, source, _ = CANDIDATES[lane]
    for who in ("actor", "triggering_actor"):
        require(run[who]["login"] == "mamaclapper" and run[who]["id"] == 50227842,
                f"unexpected {lane} dispatch identity")
    require(run["id"] == rid and run["workflow_id"] == wid and run["path"] == path and
            type(run["run_attempt"]) is int and run["run_attempt"] == 1 and run["event"] == "workflow_dispatch" and
            run["head_sha"] == source and run["head_branch"] == tag and run["status"] == "completed" and
            run["conclusion"] == "success" and all(run[k]["id"] == REPO_ID and run[k]["full_name"] == REPO
            for k in ("repository", "head_repository")), f"{lane} hosted run differs")
    require(job["id"] == jid and job["name"] == job_name and job["run_id"] == rid and
            type(job["run_attempt"]) is int and job["run_attempt"] == 1 and job["head_sha"] == source and
            job["status"] == "completed" and job["conclusion"] == "success", f"{lane} hosted job differs")
    origin = artifact["workflow_run"]
    require(artifact["id"] == aid and artifact["name"] == name and artifact["expired"] is False and
            artifact["size_in_bytes"] == size and artifact["digest"] == "sha256:" + digest and
            origin["id"] == rid and origin["head_sha"] == source and origin["head_branch"] == tag and
            origin["repository_id"] == origin["head_repository_id"] == REPO_ID,
            f"{lane} immutable hosted artifact metadata differs")


def verify_pair(read, repo, proof):
    require(proof["sourceCommit"] == SOURCE and proof["builds"].keys() == CANDIDATES.keys(),
            "expected original Apple and Android builds for the final release")
    for prefix, tag, obj, commit in tag_inputs():
        checks_ref(read, prefix, tag, obj, commit)
        ref = "refs/tags/" + tag
        actual = source_git(repo, "rev-parse", ref + "^{tag}", ref + "^{commit}").decode().splitlines()
        require(actual == [obj, commit], f"local annotated {tag} identity differs")
    for lane, (tag, obj, commit, tree) in CANDIDATES.items():
        receipt = proof["builds"][lane]
        rid, wid, path, jid, job_name, aid, name, size, digest = BUILD_LANES[lane]
        run, job, artifact = (load(read(f"{lane}-{name}.json")) for name in ("run", "job", "artifact"))
        check_original(lane, run, job, artifact)
        expected = dict(runId=rid, workflowId=wid, workflow=path, jobId=jid, jobName=job_name, artifactId=aid,
                        artifactName=name, artifactSize=size, artifactSha256=digest, artifactCreatedAt=artifact["created_at"],
                        repositoryId=REPO_ID, event="workflow_dispatch", attempt=1, sourceCommit=commit,
                        headBranch=tag, tagObjectSha=obj, sourceTree=tree)
        require(canonical({k: receipt[k] for k in expected}) == canonical(expected), f"{lane} build provenance differs")
        # Original protected job contracts, in verifier order (42 Apple and 18 Android steps).
        step_hash = {"apple": "b6964dfd8e2d65453f58aa8baae54479233258b21f4b6d3ce5bbd326ed6f17e0",
                     "android": "5a38ff95a4bb4244ee2913ccb418446e2cf5235182324b5c7494b34fc2d21a10"}
        steps = receipt["requiredSuccessfulSteps"]
        require(sha256(canonical(steps)) == step_hash[lane] and
                all([(s["status"], s["conclusion"]) for s in job["steps"] if s["name"] == step] ==
                    [("completed", "success")] for step in steps), f"{lane} successful steps differ")
        skipped = ("Refuse Android-only publication", "Create or append to the draft release") if lane == "android" else (
            "Validate immutable Beta 1 source recovery", "Build the content-addressed release feed artifact",
            "Upload the immutable feed handoff", "Reject removed legacy comparison builds",
            "Constrain Full tvOS test mode to artifact-only builds", "Package Full tvOS test IPA",
            "Checkout the immutable recovered app source", "Verify immutable recovered source checkout")
        require(all([s["conclusion"] for s in job["steps"] if s["name"] == step] == ["skipped"]
                    for step in skipped), f"{lane} skipped steps differ")
    tag, _, commit, _ = CANDIDATES["apple"]
    apple = proof["evidence"]["apple"]
    original = dict(schemaVersion=1, sourceCommit=commit, workflowCommit=commit,
                    runId=BUILD_LANES["apple"][0], attempt=1)
    verifier = proof["builds"]["apple"]["sourceFileSha256"]["scripts/verify-native-apple-package.py"]
    require(canonical(apple["originalWorkflow"]) == canonical(dict(original, tag="", verifierSha256=verifier)),
            "original Apple workflow receipt differs")
    dispatch = dict(original, ref="refs/tags/" + tag, event="workflow_dispatch",
                    inputs=dict(native_only=True, release_tag="", publish_release=False, publish_existing_055=False,
                                tvos_test_only=False, recovery_source_commit="", resume_handoff="",
                                mpvkit_artifacts_url="", mpvkit_artifacts_sha256="", apple_only=False,
                                release_id="", altstore_note=""))
    require(canonical(apple["originalDispatch"]) == canonical(dispatch), "original Apple dispatch receipt differs")
    source_pair(repo, proof)


def checks_ref(read, prefix, tag, object_sha, commit):
    reference = load(read(prefix + "tag-ref.json"))
    obj = load(read(prefix + "tag-object.json"))
    require(reference["ref"] == f"refs/tags/{tag}" and
            reference["object"]["type"] == "tag" and
            reference["object"]["sha"] == object_sha and
            obj["sha"] == object_sha and obj["tag"] == tag and
            obj["object"]["type"] == "commit" and obj["object"]["sha"] == commit,
            f"protected tag identity differs for {tag}")


def release_identity(record, *, promoted, exact=True):
    """The direct prerelease becomes Latest only during this protected operation.

    exact=False is for after the edge promote: the exact reviewed title and notes bytes are then no longer
    required, so a cosmetic edit cannot roll back a promoted feed. Flags and marker lines still are.
    """
    require(record["id"] == RELEASE and record["tag_name"] == TAG and
            record["target_commitish"] == SOURCE and record["draft"] is False and
            record["prerelease"] is (not promoted) and record["published_at"] == PUBLISHED_AT and
            (record["name"] == NAME or not exact), "Build 306 channel identity differs")
    body = record["body"]
    lines = body.splitlines()
    require(body.count("vortx-distribution:") == body.count("vortx-ci-provenance-sha256:") == 1
            and body.count("vortx-channel:") == int(promoted) and "vortx-platforms:" not in body,
            "ambiguous release marker")
    require(sha256(body.encode()) == (BODY_SHA if promoted else BASE_BODY_SHA) or not exact,
            "reviewed release body differs")
    require(lines.count(CHANNEL_MARKER) == int(promoted) and
            sum("vortx-channel:" in line for line in lines) == int(promoted), "Latest beta channel marker differs")
    for marker in ("<!-- vortx-distribution: hosted-direct-beta -->",
                   f"<!-- vortx-ci-provenance-sha256: {PROVENANCE_SHA} -->"):
        require(lines.count(marker) == 1, "release body binding differs")
    return record["name"], body


def promoted_body(base):
    require(sha256(base.encode()) == BASE_BODY_SHA, "base release body differs")
    body = base.rstrip("\r\n") + "\n\n" + CHANNEL_MARKER + "\n"
    require(sha256(body.encode()) == BODY_SHA, "Latest-beta notes marker bytes differ")
    return body


def previous_latest_identity(record):
    require(record["id"] == OLD["id"] and record["tag_name"] == OLD["tag"] and
            record["target_commitish"] == OLD["source"] and record["published_at"] == OLD["publishedAt"] and
            record["prerelease"] is False and record["draft"] is False and
            sha256(record["body"].encode()) == OLD["bodySha256"],
            "previous Latest beta Build 303 identity differs")


def verified_assets(record):
    expected = {**ASSETS, **SMALL_ASSETS}
    rows = record["assets"]
    require(next((row["name"] for row in rows if row["name"].endswith(".apk")), None) == PACKAGES["androidFull"],
            "first Android download must be the Full MPV APK")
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
    require(list(manifest) == MANIFEST_KEYS and canonical(manifest) == canonical(pinned) and manifest["generation"] == TARGET,
            "stage manifest differs from the pinned Build 306 release")
    require(sha256(checksum) == SUMS_SHA, "stage checksum text differs from the public checksum asset")
    parsed = load(appcast)
    require(set(parsed) == {"schemaVersion", "_generatedFromTag", "_generatedFromCommit",
                            "ios", "tvos", "mac", "android"}, "unexpected appcast keys")
    require(type(stage["schemaVersion"]) is int and type(parsed["schemaVersion"]) is int and
            canonical(parsed["android"]) == canonical(pinned["android"]), "appcast types differ")
    require(appcast == json.dumps(parsed, ensure_ascii=False, indent=2).encode() + b"\n" and
            parsed["schemaVersion"] == 2 and parsed["_generatedFromTag"] == TAG and
            parsed["_generatedFromCommit"] == SOURCE and parsed["android"] == pinned["android"],
            "stage appcast identity differs")
    for key in ("ios", "tvos", "mac"):
        entry = parsed[key]
        require(entry["prerelease"] is False and type(entry["build"]) is int and type(entry["size"]) is int,
                f"invalid {key} appcast types")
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

    main = load(read("main-ref.json"))
    require(main["ref"] == "refs/heads/main" and main["object"]["type"] == "commit" and
            main["object"]["sha"] == MAIN, "main compare-and-swap base differs")
    require(sha256(read("main-source.json")) == OLD["sourceSha256"], "main source rollback bytes differ")
    for name, digest in EXPECTED_ROUTES.items():
        require(sha256(read(name)) == digest, f"predecessor bytes differ for {name}")
        headers = read(name + ".headers").decode("ascii").lower().splitlines()
        require(sum(line.startswith("x-vortx-feed-generation:") for line in headers) == 1 and
                sum(line.startswith("x-vortx-feed-state:") for line in headers) == 1,
                f"ambiguous predecessor headers for {name}")
        require(headers.count("x-vortx-feed-generation: " + OLD["generation"]) == 1 and
                headers.count("x-vortx-feed-state: active") == 1, f"public predecessor identity differs for {name}")

    raw_provenance = read(PROVENANCE_NAME)
    require(sha256(raw_provenance) == PROVENANCE_SHA, "approved release provenance bytes differ")
    provenance = load(raw_provenance)
    # Built as a hosted direct beta, the provenance records Beta 1 as the release that had to remain.
    # Here it only proves which exact Latest predecessor this operation now replaces on every route.
    stable = provenance["stableMustRemain"]
    require(provenance["repository"] == REPO and provenance["releaseId"] == RELEASE and
            provenance["sourceCommit"] == SOURCE and provenance["tag"] == TAG and
            str(provenance["build"]) == str(BUILD) and provenance["version"] == VERSION and
            provenance["distribution"] == "hosted-direct-beta" and stable["mainCommit"] == STABLE_MAIN and
            stable["latest"] == {"id": OLD["id"], "tag": OLD["tag"]} and
            stable["routes"]["feedGeneration"] == OLD["generation"], "provenance identity differs")
    verify_pair(read, repo, provenance)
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
    previous_latest_identity(latest)
    release_identity(record, promoted=False)
    assets = verified_assets(record)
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
            re.findall(r"(?m)^source commit: ([0-9a-f]{40})$", signing_text) == [CANDIDATES["android"][2]],
            "Android signing evidence build, version or source differs")
    for label, expected in (
            ("release tag", CANDIDATES["android"][0]), ("release tag commit", CANDIDATES["android"][2]),
            ("source commit", CANDIDATES["android"][2]),
            ("native engine source commit", EVIDENCE_ANDROID["engineSourceCommit"]),
            ("native engine Cargo features", EVIDENCE_ANDROID["nativeFeatures"]),
            ("workflow run", f"https://github.com/{REPO}/actions/runs/{BUILD_LANES['android'][0]}"),
            ("workflow run attempt", "1")):
        require([line for line in signing_text.splitlines() if line.startswith(label + ": ")]
                == [f"{label}: {expected}"], f"Android signing evidence differs for {label}")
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
