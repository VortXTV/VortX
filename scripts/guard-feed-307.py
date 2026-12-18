#!/usr/bin/env python3
"""Bind the Build 307 release, both hosted handoffs and the exact Build 306 feed predecessor."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

REPO = "VortXTV/VortX"
REPO_ID = 1261501126
RELEASE = 487223362
TAG = 'v0.5.8-beta.3'
VERSION = '0.5.8'
BUILD = 307
NAME = 'VortX 0.5.8 Beta 3 (Build 307) • Visual changes, Faster Next, Skip Intro fixes and clearer player controls'
NOTES = ('VortX can start loading the next episode with six minutes left. Play Next and the countdown use the same '
 'prepared video. This beta also fixes an Apple TV playback crash, improves Skip Intro and makes player '
 'controls easier to read.')
PUBLISHED_AT = '2026-12-18T00:36:11Z'
BUILD_DATE = '2026-12-18'
BASE_BODY_SHA = '0c9102c21a425417aded1e9c93b68f957eb3df32e49c42914e13de9086b7a73a'
BODY_SHA = 'ceaa8661258d406885a7615b55b78d6286a9191b04c21052073d1c2c28c8fece'
CHANNEL_MARKER = '<!-- vortx-channel: latest-beta -->'
PENDING_COPY = ('Apple and Android packages appear under **Assets** as each platform passes its checks. The source archives '
 'come first.')
AVAILABLE_COPY = 'Download the Apple and Android packages under **Assets**.'
MAC_INSTALL = ('### Opening VortX on macOS\r\n'
 '\r\n'
 'Check the DMG’s SHA-256 against `SHA256SUMS.txt` under **Assets**. If it matches, drag VortX to '
 '**Applications** and try opening it. Stop if macOS reports malware or a damaged app.\r\n'
 '\r\n'
 'If macOS blocks the official copy after you’ve verified it, go to **System Settings > Privacy & Security > '
 'Open Anyway**. You can also clear the download flag on that copy in Terminal.\r\n'
 '\r\n'
 '```sh\r\n'
 'xattr -dr com.apple.quarantine /Applications/VortX.app\r\n'
 '```')
KNOWN_EDITS = [('[What to test](#what-to-test)', '[Known Issues](#known-issues) · [What to test](#what-to-test)'),
 ('## What to test\r\n',
  '## Known Issues\r\n'
  '\r\n'
  'Check [#known-issues on Discord](https://discord.com/channels/1349583288917950494/1582443026368827573) '
  'for the current list, workarounds and updates on fixes. [Join the VortX '
  'Discord](https://discord.gg/p4cyzFYfNm) if you’re new.\r\n'
  '\r\n'
  '- **Mac** — [Automatic Next](#next-episode) can fail after a long pause. The error message can be hard to '
  'read over video.\r\n'
  '- **Apple TV Full** — [Top Shelf](#home-and-library) can stay blank after a restart or sync.\r\n'
  '\r\n'
  '## What to test\r\n')]
SOURCE = 'c550fdd7d50e34af0a321f8a19836a587ea590f2'
RELEASE_TREE = 'e0196c4bb704507bc3ff381386e961ce65a224cd'
FIXTURE = '680eb6904eb9395dddc0b795211d02d250b54a28'
FIXTURE_MERGE = '9d1f95e7fe1757715f1dff959bf859cb283db9d0'
REGISTRATION = 'f5f7088a9359183d7ee123a929a78e7eb28d8161'
RECOVERY_MAIN = 'd8f80524eccca3af214a7461a592fffc3d84cc9c'
ADAPTER = '2397e8de14dbda7afc3a7d910b0da570901f69db'
ADAPTER_ID = 459129269
MAIN = '01d7a3ce1304695cfe26973bfcae6c9c4bc4f912'
RECOVERY_CONTROLS = ['.github/workflows/prerelease-assets.yml',
 'scripts/prerelease_assets.py',
 'scripts/tests/test_ci_direct_beta.py',
 'scripts/tests/test_prerelease_assets.py',
 'scripts/tests/test_protected_apple_aether.py',
 'scripts/verify-protected-apple-aether.py',
 'scripts/verify_prerelease_build.py']
CANDIDATES = {'apple': ('v0.5.8-beta.3-candidate.1', 'efd1e6877fc49fecb921b4fb4e229cecf994928d'),
 'android': ('v0.5.8-beta.3', 'c550fdd7d50e34af0a321f8a19836a587ea590f2')}
STAGE_SHA = '0b4a155db3109bcb84cd8e94a1d1819916d5d9135fb18692d9d38cbbfbb5356b'
TARGET_RECEIPT = 'bc1cbf66eee7347005598c7d18a4cbe5cbb9f8e5dd4f225602428957e0cf9e02'
TARGET = 'v0.5.8-beta.3:307:0312f4555db285c378c02267b5ff2b323277458f8cdca3adafa8e0a986894798'
OLD = {'id': 481597815,
 'tag': 'v0.5.8-beta.2',
 'build': 306,
 'source': '6f2e1eb5a98c101c54ca0ae9f75e0edab4d1097d',
 'publishedAt': '2026-12-15T09:37:20Z',
 'bodySha256': 'ef197570834bf8471a5c79e3e93d29d5648e8e92168b337f7be506926ac49587',
 'generation': 'v0.5.8-beta.2:306:241e90c3ca73ea1422a7686d28950e1f732d20b8749e42b9950c4161176d546c',
 'receipt': '610314cbafa66f6c47708e3d1f75751a285e49626edaf50dde5eedef7a848ce8',
 'sourceSha256': '204927c3182c5648805f4a17a13e396d0f2106af74b15ad467c7abc69785d046',
 'appcastSha256': '2ff8f8230c2e9ed262738a06d9117fe9fb65e8ee5cbbc1020163b7dc82d40676',
 'checksumSha256': '8fe0d6156ec043ff965134845902f606c71b680bcb02ed48d6322ebb33c57e00'}
SUMS_NAME = 'SHA256SUMS.txt'
SUMS_SHA = 'a0d89801c86a6a41294fb49b97009b0386c29715e9c00e0dd631a3590786a5a2'
APPLE_SUMS_NAME = 'SHA256SUMS-ci.txt'
APPLE_SUMS_SHA = 'f06f196dbada2f57f5ec8001134406d66f0f32687eba76ec28cadd996b61cdc4'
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
ASSETS = {'VortX-iOS-v0.5.8-beta.3-ci.ipa': (900685799,
                                    79813865,
                                    'd809385ac4d1905bbfc20f4cc6d9317fffa1d2c11570b2c59e9ef3cd66490091'),
 'VortX-tvOS-v0.5.8-beta.3-ci.ipa': (900686298,
                                     74406387,
                                     'e1c09f7261e8bb8d9420cef8fdd73b0102135f633196b71452c877e3b657ddbc'),
 'VortX-tvOS-lite-v0.5.8-beta.3-ci.ipa': (900686584,
                                          73732423,
                                          '7ce46bed099245165231fd55274b893b82ce5111979d623afcee0ef23ad6dff3'),
 'VortX-macOS-v0.5.8-beta.3-ci.dmg': (900686026,
                                      100873258,
                                      '108ec13cb31b138276e0c1770b9a466fbb3725ac0e9757222c4ce4b8e16ec956'),
 'VortX-0.5.8-full-mpv-universal.apk': (898710708,
                                        200145102,
                                        'ce84864f6dedcedba8aad963a87bfbc91ffbf4fd561cfa354836d8217a2a29f7'),
 'VortX-0.5.8-play-media3-universal.apk': (898711184,
                                           119786283,
                                           '3a498450116086ac27c4317c6521137945a2148c3f5ff05b9ed5a8ed20fcd46c'),
 'VortX-0.5.8-play-media3.aab': (898711505,
                                 112904870,
                                 '08fa6798c18d935e94a97bdc2854b476d74f6a345001425f594e088630eccc20')}
SMALL_ASSETS = {'SHA256SUMS-android.txt': (898711815,
                            299,
                            '82c118afdc3518092ec2c058c129533f8224d55f02d174fa62ebbd562fd9f447'),
 'SHA256SUMS-apple.txt': (900686806, 397, '6f9a5f09a89abda5f29f9aedce32ba26d899a1ca576bbe0ac80585e1a65dad10'),
 'SHA256SUMS.txt': (900697162, 696, 'a0d89801c86a6a41294fb49b97009b0386c29715e9c00e0dd631a3590786a5a2'),
 'VortX-android-CI.json': (898711939,
                           851,
                           'a2006d976703bf72893aa78118251ee32f8cc514546332814b3d33697b8b97bb'),
 'VortX-apple-CI.json': (900686898, 1141, '35120e4be27cad8ab8535bf70e0530b5c1638e195bf4c524512c078680f9ae35')}
BUILD_LANES = {'apple': (50244454817,
           293211344,
           '.github/workflows/release-tvos.yml',
           154964672668,
           'build-tvos',
           17217507691,
           'VortX-tvOS-ci',
           324293081,
           'd13d6461429f6997c386f4b57c7ee1242480a71f8a640a420ac3bd17858686bc'),
 'android': (50193910136,
             342394030,
             '.github/workflows/android-release.yml',
             154797926397,
             'release-android',
             17182804497,
             'VortX-Android-release',
             292635482,
             '43034e79e77cd214c2a9b87111b81b35fec98096d6e580f66cbe61ab36ce76b0')}
ACCEPTED = {'apple': ('c287c803257d31057980cc0fe3a631f80f21fdf85fb4bebb325e1805b8899f57',
           50281469900,
           '01d7a3ce1304695cfe26973bfcae6c9c4bc4f912',
           '0f213973a810cecf4d69a56712768e64fca2de266955bc6112d512222734c6f8'),
 'android': ('de894355b61906a19ed510c20b046f262d7012bc623bbeed7ddb10148cfdb4b7',
             50199031247,
             'c550fdd7d50e34af0a321f8a19836a587ea590f2',
             'd45972d1a0da85fff123b575f935055ddcc492f1370a4f624413789c38a761a3')}
APPLE_MEMBERS = {f"VortX-{platform}-ci.{kind}": PACKAGES[key] for key, platform, kind in (
    ("ios", "iOS", "ipa"), ("tvos", "tvOS", "ipa"), ("tvosLite", "tvOS-lite", "ipa"), ("mac", "macOS", "dmg"))}
ANDROID_EVIDENCE = ("SHA256SUMS-android.txt", "SIGNING_PROVENANCE.txt")
EVIDENCE_ANDROID = {'checksumEvidenceSha256': '82c118afdc3518092ec2c058c129533f8224d55f02d174fa62ebbd562fd9f447',
 'engineSourceCommit': 'fcd724faaa237604e6309a83b09c471b0d847dc8',
 'nativeFeatures': 'jni,server,resource-host',
 'signingAndVersionEvidenceSha256': '234923732025cfe4da1fed430c5f975cac017f68928cf8516b3a23b004c4c25f'}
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



def source_git(repo, *args, data=None):
    import os
    return subprocess.check_output(["git", "-C", str(repo), *args], input=data,
                                   env={**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "",
                                        "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_REPLACE_OBJECTS": "1"})


def check_original(lane, run, job, artifact):
    rid, wid, path, jid, job_name, aid, name, size, digest = BUILD_LANES[lane]
    tag, source = CANDIDATES[lane]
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


def tag_inputs():
    yield "", TAG, SOURCE
    yield "apple-", CANDIDATES["apple"][0], CANDIDATES["apple"][1]


def checks_ref(read, prefix, tag, commit):
    ref = load(read(prefix + "tag-ref.json"))
    require(ref["ref"] == "refs/tags/" + tag and ref["object"]["type"] == "commit" and
            ref["object"]["sha"] == commit, f"protected tag differs for {tag}")


def source_pair(repo):
    """The two application trees differ only in the approved fixture and release verification files."""
    def git(*args):
        return source_git(repo, *args)

    def ancestry(commit, *parents):
        headers = git("cat-file", "commit", commit).split(b"\n\n", 1)[0].splitlines()
        require([s for s in headers if s.startswith(b"parent ")] ==
                [b"parent " + p.encode() for p in parents], "unreviewed commit parent")

    def files(base, head):
        return set(git("diff", "--no-renames", "--name-only", "-z", base, head).decode().split("\0")[:-1])

    apple = CANDIDATES["apple"][1]
    pin = "scripts/apple-307-recovery.commit"
    ancestry(FIXTURE, SOURCE)
    ancestry(apple, FIXTURE)
    ancestry(REGISTRATION, apple)
    ancestry(FIXTURE_MERGE, SOURCE, FIXTURE)
    ancestry(RECOVERY_MAIN, FIXTURE_MERGE, REGISTRATION)
    ancestry(ADAPTER, RECOVERY_MAIN)
    ancestry(MAIN, RECOVERY_MAIN, ADAPTER)
    require(files(RECOVERY_MAIN, ADAPTER) == {".github/workflows/attach-apple-307.yml",
            "scripts/attach_apple_307.py", "scripts/tests/test_attach_apple_307.py"} and
            git("rev-parse", MAIN + "^{tree}") == git("rev-parse", ADAPTER + "^{tree}"),
            "unreviewed upload merge")
    require(git("rev-parse", SOURCE + "^{tree}").strip().decode() == RELEASE_TREE and
            git("rev-parse", FIXTURE_MERGE + "^{tree}") == git("rev-parse", FIXTURE + "^{tree}") and
            git("rev-parse", RECOVERY_MAIN + "^{tree}") == git("rev-parse", REGISTRATION + "^{tree}") and
            files(SOURCE, FIXTURE) == {"test/account-backup-repair-inputs.cjs"} and
            files(FIXTURE, apple) == set(RECOVERY_CONTROLS) and files(apple, REGISTRATION) == {pin} and
            git("show", MAIN + ":" + pin) == (apple + "\n").encode(), "unreviewed recovery changes")
    require(sha256(git("show", MAIN + ":" + SOURCE_PATH)) == OLD["sourceSha256"] and
            git("show", SOURCE + ":" + SOURCE_PATH) == git("show", MAIN + ":" + SOURCE_PATH),
            "predecessor Git source differs")


def job_digest(jobs):
    stable = sorted([[j["name"], j["id"], j["run_id"], j["run_attempt"], j["head_sha"], j["status"], j["conclusion"],
                      [[s["number"], s["name"], s["status"], s["conclusion"]] for s in j["steps"]]] for j in jobs])
    return sha256(canonical(stable))


def verify_handoffs(read):
    for prefix, tag, commit in tag_inputs():
        checks_ref(read, prefix, tag, commit)
    for lane, (build, workflow, _, jid, _, aid, _, size, digest) in BUILD_LANES.items():
        expected_steps, attached, attach_sha, expected_attach = ACCEPTED[lane]
        run = load(read(lane + "-run.json"))
        jobs = load(read(lane + "-jobs.json"))
        asset = load(read(lane + "-artifact.json"))
        require(job_digest(jobs) == expected_steps and
                [j["id"] for j in jobs if j["conclusion"] != "skipped"] == [jid], "accepted build steps differ")
        check_original(lane, run, next(j for j in jobs if j["id"] == jid), asset)
        require(run["display_title"] == f"VortX prerelease {RELEASE}", "dispatch did not opt in to this release")
        attach = load(read(lane + "-attachment.json"))
        checks = load(read(lane + "-attachjobs.json"))
        release_path = ((ADAPTER_ID, ".github/workflows/attach-apple-307.yml", "workflow_dispatch")
                        if lane == "apple" else (455141223, ".github/workflows/prerelease-assets.yml", "workflow_run"))
        require(attach["id"] == attached and
                (attach["workflow_id"], attach["path"], attach["event"]) == release_path and
                attach["head_branch"] == "main" and attach["head_sha"] == attach_sha == (MAIN if lane == "apple" else SOURCE)
                and attach["run_attempt"] == 1 and attach["status"] == "completed" and attach["conclusion"] == "success"
                and all(attach[k]["id"] == REPO_ID and attach[k]["full_name"] == REPO for k in ("repository", "head_repository"))
                and all(attach[k]["id"] == 50227842 and attach[k]["login"] == "mamaclapper" for k in ("actor", "triggering_actor"))
                and job_digest(checks) == expected_attach and len(checks) == 3 and
                {j["name"] for j in checks} == {"verify", "validate-output", "attach"} and
                all(j["conclusion"] == "success" and j["run_id"] == attached and j["head_sha"] == attach_sha for j in checks),
                "attachment approval chain differs")
        members = APPLE_MEMBERS if lane == "apple" else {PACKAGES[k]: PACKAGES[k] for k in
                                                        ("androidFull", "androidPlay", "androidBundle")}
        expected = {"build": str(BUILD), "release_id": RELEASE, "lane": lane, "source": CANDIDATES[lane][1], "tag": TAG,
                    "workflow_id": workflow, "run": build, "attempt": 1, "artifact": aid, "archive_size": size,
                    "archive_sha256": digest, "files": {key: {"size": ASSETS[value][1], "sha256": ASSETS[value][2]}
                                                         for key, value in members.items()}}
        if lane == "apple":
            expected["recovery"] = {"release_source": SOURCE, "test_source": FIXTURE, "build_tag": CANDIDATES[lane][0]}
        proof = read("VortX-" + lane + "-CI.json")
        require(canonical(load(proof)) == canonical(expected), "published approval record differs from hosted run")
        sums = read("SHA256SUMS-" + lane + ".txt")
        require(sums == "".join(ASSETS[members[key]][2] + "  " + members[key] + "\n" for key in sorted(members)).encode(),
                "platform checksum manifest differs")
    for name, (_, size, digest) in SMALL_ASSETS.items():
        raw = read(name)
        require(len(raw) == size and sha256(raw) == digest, "release record differs")


def release_identity(record, *, promoted, exact=True):
    require(record["id"] == RELEASE and record["tag_name"] == TAG and record["target_commitish"] == SOURCE and
            record["draft"] is False and record["immutable"] is False and record["prerelease"] is (not promoted) and
            record["published_at"] == PUBLISHED_AT and (record["name"] == NAME or not exact),
            "Build 307 channel identity differs")
    body = record["body"]
    lines = body.splitlines()
    require((not exact or sha256(body.encode()) == (BODY_SHA if promoted else BASE_BODY_SHA)) and len(body) < 50000,
            "release body differs")
    for prefix, line, count in (("vortx-distribution:", "<!-- vortx-distribution: incremental-beta -->", 1),
                                ("vortx-build:", "<!-- vortx-build: 307 -->", 1),
                                ("vortx-channel:", CHANNEL_MARKER, int(promoted))):
        require(lines.count(line) == body.lower().count(prefix) == count, "release marker mismatch")
    return record["name"], body


def promoted_body(base):
    require(sha256(base.encode()) == BASE_BODY_SHA and base.count(PENDING_COPY) == 1, "base release body differs")
    body = base.replace(PENDING_COPY, AVAILABLE_COPY).rstrip("\r\n") + "\r\n\r\n" + MAC_INSTALL + "\r\n\r\n" + CHANNEL_MARKER + "\r\n"
    for old_text, new_text in KNOWN_EDITS:
        require(body.count(old_text) == 1, "expected original release links")
        body = body.replace(old_text, new_text)
    require(sha256(body.encode()) == BODY_SHA, "Latest beta release notes differ")
    return body


def previous_latest_identity(record):
    require(record["id"] == OLD["id"] and record["tag_name"] == OLD["tag"] and
            record["target_commitish"] == OLD["source"] and record["published_at"] == OLD["publishedAt"] and
            record["prerelease"] is False and record["draft"] is False and
            sha256(record["body"].encode()) == OLD["bodySha256"],
            "previous Latest beta Build 306 identity differs")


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
            "stage manifest differs from the pinned Build 307 release")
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

    source_pair(repo)
    verify_handoffs(read)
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
    android_sums = read("archive-" + ANDROID_EVIDENCE[0])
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
            re.findall(r"(?m)^source commit: ([0-9a-f]{40})$", signing_text) == [CANDIDATES["android"][1]],
            "Android signing evidence build, version or source differs")
    for label, expected in (
            ("release tag", CANDIDATES["android"][0]), ("release tag commit", CANDIDATES["android"][1]),
            ("source commit", CANDIDATES["android"][1]),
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
                      "hostedArchives": {key: row[-1] for key, row in BUILD_LANES.items()}, "expectedMainCommit": MAIN,
                      "publicPredecessor": OLD["generation"], "generation": stage["manifest"]["generation"],
                      "receiptSha256": TARGET_RECEIPT, "stageSha256": STAGE_SHA, "assets": assets},
                     sort_keys=True, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
