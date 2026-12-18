#!/usr/bin/env python3
"""Protected one-time feed promotion for the already published Build 307.

Every GitHub call goes through the REST API with urllib; the operation never runs the gh CLI.

Operating notes:
- This run replaces Beta 2 (Build 306) with the Latest beta Build 307 on appcast.json and both
  AltStore routes. Android installs learn about updates only from appcast.json.
- Freeze the release title and notes from tagging until the run ends. Before the edge promote any drift
  stops the run and undoes its writes. After it, only identity, flags, Latest, assets and marker lines count.
- Create the operations tag only immediately before dispatch. Protected v* tags can never move or be deleted,
  so any re-pin needs a new tag name plus matching OPS_TAG and workflow gate edits.
- A run that stops before the edge promote leaves the stage bound to this release; it replays idempotently.
  Compensation adds a restore commit to main, so a re-run needs a new operations commit on that head.
- A run rolled back after the edge promote leaves the generation terminal, and the Worker refuses any other
  stage for this release or tag. The only way forward is the recover action of main's recover-release-feed.yml.
"""

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import hmac
import http.client
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
import zipfile


def _load_guard():
    # Loaded by path so the script also runs under python3 -I, which keeps its directory off sys.path.
    path = Path(__file__).resolve().with_name("guard-feed-307.py")
    spec = importlib.util.spec_from_file_location("guard_feed_307", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


guard = _load_guard()
REPO_ROOT = Path(__file__).resolve().parents[1]
STAGE_PATH = Path(__file__).resolve().with_name("feed-307-stage.json")
OPS_TAG = "v0.5.8-ops-feed307-20261218"
OPS_WORKFLOW = ".github/workflows/recover-release-feed.yml"
OPS_WORKFLOW_ID = 345603253
OPS_FILES = {OPS_WORKFLOW, "scripts/guard-feed-307.py", "scripts/promote-feed-307.py", "scripts/feed-307-stage.json"}
API = "https://api.github.com"
RAW_MAIN = f"https://raw.githubusercontent.com/{guard.REPO}/main/{guard.SOURCE_PATH}"
RECEIPT_URL = "https://vortx.tv/__release/receipt"
USER_AGENT = "vortx-release-feed-307"
BOT_IDENTITY = {"name": "mamaclapper", "email": "50227842+mamaclapper@users.noreply.github.com"}
RELEASE_HOSTS = {"release-assets.githubusercontent.com", "objects.githubusercontent.com"}
ARTIFACT_HOST_SUFFIX = ".blob.core.windows.net"
MAX_BYTES = 2 * 1024 * 1024
MAX_API_BYTES = 8 * 1024 * 1024
MAX_EVIDENCE_BYTES = 1024 * 1024
CHUNK = 1024 * 1024
RAW_WAIT = 330
EDGE_WAIT = 150
LATEST_WAIT = 45
DOWNLOAD_WAIT = 900
RETRY_DELAY = 3
POLL_DELAY = 5
APPLE_ROSTER = {
    "SHA256SUMS-ci.txt", "VortX-tvOS-ci.ipa", "VortX-macOS-ci.dmg", "VortX-iOS-ci.ipa", "VortX-tvOS-lite-ci.ipa",
    "native-build-inputs.json", "native-ci-dispatch.json", "native-ios-simulator.json", "native-ios.json",
    "native-macos.json", "native-package-ios.json", "native-package-macos.json", "native-package-tvos-lite.json",
    "native-package-tvos.json", "native-tvos-simulator.json", "native-tvos-lite.json", "native-tvos.json",
    "native-workflow-provenance.json",
}
OLD_ROUTES = {key: guard.OLD[key] for key in ("generation", "sourceSha256", "appcastSha256")}
# urllib raises dropped connections, resets, TLS faults and short reads without wrapping them in URLError.
TRANSIENT = (OSError, http.client.HTTPException)

require = guard.require
sha256 = guard.sha256
canonical = guard.canonical


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class ReleaseDownloads(HTTPRedirectHandler):
    """Public release assets may redirect only to GitHub's HTTPS download hosts, never with credentials."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urlsplit(newurl)
        require(parsed.scheme == "https" and parsed.netloc in RELEASE_HOSTS and
                not req.has_header("Authorization"), "unexpected public release download redirect")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def http_open(request, *, public_release=False, timeout=30):
    """The single network seam. Redirects are refused except public release downloads."""
    return build_opener(ReleaseDownloads() if public_release else NoRedirect()).open(request, timeout=timeout)


def api_headers():
    token = os.environ.get("GH_TOKEN", "")
    require(bool(token), "GitHub token is unavailable")
    return {"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28", "User-Agent": USER_AGENT}


def github(path, method="GET", body=None):
    label = f"{method} {path.split('?')[0]}"
    headers = api_headers()
    data = None if body is None else canonical(body)
    if data is not None:
        headers["Content-Type"] = "application/json"
    # Reads retry transient failures; a write is attempted once and any ambiguity is resolved by read-back.
    attempts = 3 if method == "GET" else 1
    for attempt in range(attempts):
        try:
            request = Request(f"{API}/repos/{guard.REPO}/{path}", data=data, headers=headers, method=method)
            with http_open(request) as response:
                raw = response.read(MAX_API_BYTES + 1)
                require(response.status in (200, 201) and 0 < len(raw) <= MAX_API_BYTES,
                        f"GitHub {label} response invalid or oversized")
                return guard.load(raw)
        except HTTPError as error:
            error.close()
            if method != "GET" or error.code not in (500, 502, 503, 504) or attempt == attempts - 1:
                raise ValueError(f"GitHub {label} failed: HTTP {error.code}") from None
        except TRANSIENT:
            if attempt == attempts - 1:
                raise ValueError(f"GitHub {label} transport failed") from None
        time.sleep(RETRY_DELAY)


def read_http(url, data=None, signature=None):
    headers = {"Accept-Encoding": "identity", "User-Agent": "curl/8.5.0", "Cache-Control": "no-cache"}
    if signature is not None:
        headers.update({"Content-Type": "application/json", "X-VortX-Receipt": f"sha256={signature}"})
    with http_open(Request(url, data=data, headers=headers), timeout=15) as response:
        raw = response.read(MAX_BYTES + 1)
        require(response.status == 200 and 0 < len(raw) <= MAX_BYTES, "HTTP response invalid or oversized")
        return raw, response.headers


def receipt(secret, payload, *, retry=False):
    body = payload if isinstance(payload, bytes) else canonical(payload)
    action = guard.load(body)["action"]
    signature = hmac.new(secret, body, hashlib.sha256).hexdigest()
    attempts = 3 if retry else 1
    for attempt in range(attempts):
        try:
            raw, _ = read_http(RECEIPT_URL, body, signature)
            return guard.load(raw)
        except HTTPError as error:
            error.close()
            if error.code not in (500, 502, 503, 504) or attempt == attempts - 1:
                raise ValueError(f"authenticated feed {action} failed: HTTP {error.code}") from None
        except TRANSIENT:
            if attempt == attempts - 1:
                raise ValueError(f"authenticated feed {action} transport failed") from None
        time.sleep(RETRY_DELAY)


def wait_readback(check, timeout):
    deadline = time.monotonic() + timeout
    while True:
        try:
            return check()
        except (*TRANSIENT, ValueError):
            if time.monotonic() >= deadline:
                raise
        time.sleep(POLL_DELAY)


def stream_verified(request, size, digest, deadline, *, public_release=False, sink=None):
    with http_open(request, public_release=public_release, timeout=30) as response:
        require(response.status == 200, "download response differs")
        hasher = hashlib.sha256()
        total = 0
        while chunk := response.read(CHUNK):
            total += len(chunk)
            require(total <= size and time.monotonic() <= deadline, "download exceeded its exact size or deadline")
            hasher.update(chunk)
            if sink is not None:
                sink.write(chunk)
    require(total == size and hasher.hexdigest() == digest, "downloaded bytes differ from the pinned digest")


def verified_public_asset(name, size, digest, deadline, sink=None):
    # Anonymous, credential-free download of the public tag URL with exact size and digest bounds.
    headers = {"Accept-Encoding": "identity", "User-Agent": "curl/8.5.0", "Cache-Control": "no-cache"}
    retry_until = min(deadline, time.monotonic() + 60)
    while True:
        try:
            if sink is not None:
                sink.seek(0)
                sink.truncate()
            stream_verified(Request(guard.asset_url(name), headers=headers), size, digest, deadline,
                            public_release=True, sink=sink)
            return
        except HTTPError as error:
            error.close()
            if error.code not in {500, 502, 503, 504} or time.monotonic() >= retry_until:
                raise ValueError(f"anonymous download of {name} failed: HTTP {error.code}") from None
        except TRANSIENT:
            if time.monotonic() >= retry_until:
                raise ValueError(f"anonymous download of {name} did not complete") from None
        time.sleep(RETRY_DELAY)


def public_small_asset(name, deadline):
    _, size, digest = guard.SMALL_ASSETS[name]
    sink = io.BytesIO()
    verified_public_asset(name, size, digest, deadline, sink)
    return sink.getvalue()


def verify_public_packages(deadline):
    with ThreadPoolExecutor(max_workers=3) as pool:
        pending = [pool.submit(verified_public_asset, name, size, digest, deadline)
                   for name, (_, size, digest) in guard.ASSETS.items()]
        for result in pending:
            result.result()


def artifact_location(artifact_id):
    try:
        with http_open(Request(f"{API}/repos/{guard.REPO}/actions/artifacts/{artifact_id}/zip",
                               headers=api_headers())):
            pass
    except HTTPError as error:
        error.close()
        require(error.code == 302, f"artifact download failed: HTTP {error.code}")
        location = error.headers.get("Location", "")
    else:
        raise ValueError("artifact download did not redirect to storage")
    parsed = urlsplit(location)
    require(parsed.scheme == "https" and parsed.port is None and parsed.hostname is not None and
            parsed.hostname.endswith(ARTIFACT_HOST_SUFFIX), "unexpected artifact storage location")
    return location


def fetch_archive(lane, directory, deadline):
    """Download one original hosted handoff ZIP; the storage URL is followed without the GitHub token."""
    _, _, _, _, _, artifact_id, _, size, digest = guard.BUILD_LANES[lane]
    path = directory / f"original-{lane}.zip"
    for attempt in range(2):
        try:
            location = artifact_location(artifact_id)
            with path.open("wb") as sink:
                stream_verified(Request(location, headers={"User-Agent": USER_AGENT, "Accept-Encoding": "identity"}),
                                size, digest, deadline, sink=sink)
            return path
        except (*TRANSIENT, ValueError):
            if attempt == 1 or time.monotonic() >= deadline:
                raise
        time.sleep(RETRY_DELAY)


def check_archive(path, roster, packages, evidence):
    """Exact ZIP roster; package members must hash to their pinned digests; returns small evidence members."""
    kept = {}
    with zipfile.ZipFile(path) as archive:
        infos = archive.infolist()
        names = [info.filename for info in infos]
        require(len(names) == len(set(names)) and set(names) == set(roster), "original handoff roster differs")
        for info in infos:
            if info.filename in packages:
                size, digest = packages[info.filename]
                hasher = hashlib.sha256()
                with archive.open(info) as stream:
                    while chunk := stream.read(CHUNK):
                        hasher.update(chunk)
                require(info.file_size == size and hasher.hexdigest() == digest,
                        f"original handoff member differs for {info.filename}")
            elif info.filename in evidence:
                require(0 < info.file_size <= MAX_EVIDENCE_BYTES, f"original evidence size differs for {info.filename}")
                kept[info.filename] = archive.read(info)
    require(set(kept) == set(evidence), "original handoff evidence is missing")
    return kept


def archive_evidence(lane, path):
    if lane == "apple":
        packages = {member: guard.ASSETS[public][1:] for member, public in guard.APPLE_MEMBERS.items()}
        return check_archive(path, APPLE_ROSTER, packages, {guard.APPLE_SUMS_NAME})
    packages = {guard.PACKAGES[key]: guard.ASSETS[guard.PACKAGES[key]][1:]
                for key in ("androidFull", "androidPlay", "androidBundle")}
    return check_archive(path, set(packages) | set(guard.ANDROID_EVIDENCE), packages, set(guard.ANDROID_EVIDENCE))


def verify_build_run(lane, directory):
    build = guard.BUILD_LANES[lane]
    release_run, artifact = build[0], build[5]
    upload_run = guard.ACCEPTED[lane][1]

    def full_jobs(run):
        page = github(f"actions/runs/{run}/attempts/1/jobs?per_page=100")
        require(page["total_count"] == len(page["jobs"]), "incomplete job roster")
        return page["jobs"]

    for kind, obj in (
            ("run", github(f"actions/runs/{release_run}")), ("jobs", full_jobs(release_run)),
            ("artifact", github(f"actions/artifacts/{artifact}")),
            ("attachment", github(f"actions/runs/{upload_run}")), ("attachjobs", full_jobs(upload_run))):
        (directory / f"{lane}-{kind}.json").write_bytes(canonical(obj))
    # Check the authenticated archive reference before requesting the download.
    jobs = guard.load((directory / f"{lane}-jobs.json").read_bytes())
    chosen = [j for j in jobs if j["id"] == build[3]]
    require(len(chosen) == 1, "missing accepted build")
    guard.check_original(lane, guard.load((directory / f"{lane}-run.json").read_bytes()), chosen[0],
                         guard.load((directory / f"{lane}-artifact.json").read_bytes()))


def verify_original_handoffs(directory, deadline):
    for lane in ("apple", "android"):
        verify_build_run(lane, directory)
        path = fetch_archive(lane, directory, deadline)
        for name, content in archive_evidence(lane, path).items():
            target = "archive-" + name if name == "SHA256SUMS-android.txt" else name
            (directory / target).write_bytes(content)
        path.unlink()


def check_release(directory=None, *, promoted=False):
    latest = github("releases/latest")
    record = github(f"releases/{guard.RELEASE}")
    guard.previous_latest_identity(github(f"releases/{guard.OLD['id']}"))
    _, body = guard.release_identity(record, promoted=promoted)
    assets = guard.verified_assets(record)
    if promoted:
        require(guard.release_identity(latest, promoted=True) == (record["name"], body) and
                guard.verified_assets(latest) == assets, "GitHub Latest differs from exact Build 307")
    else:
        guard.previous_latest_identity(latest)
    if directory is not None:
        (directory / "latest.json").write_bytes(canonical(latest))
        (directory / "release.json").write_bytes(canonical(record))
    return body


def check_promoted_release():
    """After the edge promote: a cosmetic title or notes edit must not roll back a promoted feed."""
    record = github(f"releases/{guard.RELEASE}")
    latest = github("releases/latest")
    for item in (record, latest):
        guard.release_identity(item, promoted=True, exact=False)
    require(guard.verified_assets(latest) == guard.verified_assets(record), "GitHub Latest assets differ")


def verified_tag_evidence():
    evidence = {}
    for prefix, tag, commit in guard.tag_inputs():
        evidence[f"{prefix}tag-ref.json"] = canonical(github(f"git/ref/tags/{tag}"))
        guard.checks_ref(evidence.__getitem__, prefix, tag, commit)
    return evidence


def promote_channel(original_body):
    require(check_release() == original_body, "release state moved before the Latest-beta channel marker")
    body = guard.promoted_body(original_body)
    verified_tag_evidence()
    updated = github(f"releases/{guard.RELEASE}", "PATCH", {"body": body, "prerelease": False, "make_latest": "true"})
    guard.release_identity(updated, promoted=True)
    guard.verified_assets(updated)
    wait_readback(lambda: check_release(promoted=True), LATEST_WAIT)


def restore_channel(original_body):
    record = github(f"releases/{guard.RELEASE}")
    latest = github("releases/latest")
    guard.verified_assets(record)
    guard.release_identity(record, promoted=not record["prerelease"])
    expected_previous = github(f"releases/{guard.OLD['id']}")
    guard.previous_latest_identity(expected_previous)
    if latest["id"] == guard.RELEASE:
        guard.release_identity(latest, promoted=True)
        guard.verified_assets(latest)
        guard.release_identity(record, promoted=True)
        restored = github(f"releases/{guard.OLD['id']}", "PATCH", {"make_latest": "true"})
        guard.previous_latest_identity(restored)
        wait_readback(lambda: guard.previous_latest_identity(github("releases/latest")), LATEST_WAIT)
    else:
        guard.previous_latest_identity(latest)
    if record["prerelease"] is False:
        record = github(f"releases/{guard.RELEASE}")
        guard.verified_assets(record)
        guard.release_identity(record, promoted=True)
        restored = github(f"releases/{guard.RELEASE}", "PATCH", {"body": original_body, "prerelease": True, "make_latest": "false"})
        guard.release_identity(restored, promoted=False)
        guard.verified_assets(restored)
    wait_readback(lambda: check_release(), LATEST_WAIT)


def current_main():
    ref = github("git/ref/heads/main")
    require(ref["ref"] == "refs/heads/main" and ref["object"]["type"] == "commit" and
            len(ref["object"]["sha"]) == 40, "main ref identity differs")
    return ref["object"]["sha"]


def main_source(head):
    content = github(f"contents/{guard.SOURCE_PATH}?ref={head}")
    require(content["type"] == "file" and content["path"] == guard.SOURCE_PATH and content["encoding"] == "base64" and
            0 < content["size"] <= MAX_BYTES, "main install-source identity differs")
    raw = base64.b64decode("".join(content["content"].split()), validate=True)
    require(len(raw) == content["size"], "main install-source size differs")
    return raw


def source_commit(head, body, message):
    require(current_main() == head, "main moved before install-source compare-and-swap")
    base_tree = github(f"git/commits/{head}")["tree"]["sha"]
    blob = github("git/blobs", "POST", {"content": base64.b64encode(body).decode(), "encoding": "base64"})["sha"]
    tree = github("git/trees", "POST", {"base_tree": base_tree, "tree": [
        {"path": guard.SOURCE_PATH, "mode": "100644", "type": "blob", "sha": blob},
    ]})["sha"]
    commit = github("git/commits", "POST", {"message": message, "tree": tree, "parents": [head],
                                        "author": BOT_IDENTITY, "committer": BOT_IDENTITY})["sha"]
    require(len(commit) == 40 and current_main() == head, "install-source commit invalid or main moved")
    compare = github(f"compare/{head}...{commit}")
    require(compare["status"] == "ahead" and compare["ahead_by"] == 1 and compare["behind_by"] == 0 and
            [row["filename"] for row in compare["files"]] == [guard.SOURCE_PATH] and main_source(commit) == body,
            "generated commit differs outside the install source")
    return commit


def advance_main(commit):
    ref = github("git/refs/heads/main", "PATCH", {"sha": commit, "force": False})
    require(ref["object"]["sha"] == commit, "main did not accept the exact install-source commit")


def wait_raw(expected):
    def check():
        raw, _ = read_http(RAW_MAIN)
        require(raw == expected, "anonymous raw main install source differs")
    wait_readback(check, RAW_WAIT)


def read_active(secret):
    return receipt(secret, {"action": "read-active-receipt"}, retry=True)


def verify_active(response, expected, *, stage=None):
    active = response.get("active")
    require(isinstance(active, dict) and response.get("inheritedAndroidState") == "active",
            "active receipt unavailable or missing its own complete Android feed")
    manifest = active["manifest"]
    require(manifest["generation"] == expected["generation"] and str(manifest["releaseId"]) == str(expected["id"]) and
            manifest["tag"] == expected["tag"] and manifest["build"] == expected["build"] and
            manifest["sourceCommit"] == expected["source"] and manifest["prerelease"] is False and
            active["receiptSha256"] == expected["receipt"], "durable active receipt identity differs")
    for key, raw_key in (("sourceSha256", "sourceText"), ("appcastSha256", "appcastText"),
                         ("checksumSha256", "checksumText")):
        require(manifest[key] == expected[key] and sha256(active[raw_key].encode()) == expected[key],
                f"durable active receipt {raw_key} differs")
    require(manifest["android"].keys() == {"full", "play"}, "durable active receipt does not cover both Android variants")
    if stage is not None:
        require(manifest == stage["manifest"] and all(active[raw] == stage[wire] for raw, wire in (
            ("sourceText", "source"), ("appcastText", "appcast"), ("checksumText", "checksum"),
        )), "durable Build 307 receipt differs from the reviewed stage payload")


def verify_routes(expected, *, queries=True):
    generation = expected["generation"]
    for path in ("appcast.json", "altstore.json", "vortx-altstore.json"):
        digest = expected["appcastSha256" if path == "appcast.json" else "sourceSha256"]
        for query in ("", "?feed-verify=" + generation) if queries else ("",):
            raw, headers = read_http(f"https://vortx.tv/{path}{query}")
            require(sha256(raw) == digest and headers.get_all("x-vortx-feed-generation") == [generation] and
                    headers.get_all("x-vortx-feed-state") == ["active"] and
                    headers.get_all("content-type") == ["application/json; charset=utf-8"] and
                    headers.get_all("cache-control") == ["public, max-age=120, s-maxage=120, must-revalidate"],
                    f"{path} did not return exact active bytes and generation")


def take_evidence(directory, deadline):
    for name, content in verified_tag_evidence().items():
        (directory / name).write_bytes(content)
    ref = github("git/ref/heads/main")
    (directory / "main-ref.json").write_bytes(canonical(ref))
    old_source = main_source(ref["object"]["sha"])
    (directory / "main-source.json").write_bytes(old_source)
    for name in guard.EXPECTED_ROUTES:
        raw, headers = read_http(f"https://vortx.tv/{name}")
        (directory / name).write_bytes(raw)
        (directory / (name + ".headers")).write_text(
            "".join(f"{key}: {value}\n" for key in ("x-vortx-feed-generation", "x-vortx-feed-state")
                    for value in headers.get_all(key) or []), encoding="ascii")
    for name in guard.SMALL_ASSETS:
        (directory / name).write_bytes(public_small_asset(name, deadline))
    return old_source


def target_identity(manifest):
    return {"id": guard.RELEASE, "tag": guard.TAG, "build": guard.BUILD, "source": guard.SOURCE,
            "generation": guard.TARGET, "receipt": guard.TARGET_RECEIPT,
            **{field: manifest[field] for field in ("sourceSha256", "appcastSha256", "checksumSha256")}}


def compensated_main(written, old_source, new_source):
    head = current_main()
    raw = main_source(head)
    if raw == new_source:
        if head != written:
            compare = github(f"compare/{written}...{head}")
            require(compare["status"] == "ahead" and compare["merge_base_commit"]["sha"] == written,
                    "current main does not descend from the exact promotion commit")
        restored = source_commit(head, old_source, "chore(release): restore verified Build 306 install feed")
        try:
            advance_main(restored)
        except (*TRANSIENT, ValueError):
            # The acknowledgement may be lost after the write. Read back the exact branch.
            require(current_main() == restored, "restoration commit could not be established")
        require(main_source(current_main()) == old_source, "restored GitHub source differs")
    else:
        require(raw == old_source, "unrelated main source change prevents compensation")
    wait_raw(old_source)


def compensate(secret, edge_attempted, written, old_source, new_source, target, stage):
    """Undo this run's own writes.

    Only the edge promote changes the active generation; a stage does not. Without an edge attempt the Build 306
    feed is still active, so main is restored without first needing an authenticated Worker read.
    """
    failures = []
    if edge_attempted:
        try:
            seen = read_active(secret)
            if ((seen.get("active") or {}).get("manifest") or {}).get("generation") == target["generation"]:
                verify_active(seen, target, stage=stage)
                try:
                    receipt(secret, {"action": "rollback", "expectedCurrentGeneration": target["generation"],
                                     "restoreGeneration": guard.OLD["generation"]})
                except (*TRANSIENT, ValueError):
                    # An ambiguous response is accepted only after the authenticated predecessor read below.
                    pass
            verify_active(read_active(secret), guard.OLD)
        except Exception:
            failures.append("durable feed")
            print("::error::Preserved main because the exact Build 306 durable feed could not be established.",
                  file=sys.stderr)
            return failures
    try:
        compensated_main(written, old_source, new_source)
    except Exception:
        failures.append("main source")
    if edge_attempted:
        try:
            wait_readback(lambda: verify_routes(OLD_ROUTES), EDGE_WAIT)
        except Exception:
            failures.append("public feed")
    return failures


def preflight(secret, repo, directory):
    """Read-only verification of every input before the first write."""
    deadline = time.monotonic() + DOWNLOAD_WAIT
    stage_raw = STAGE_PATH.read_bytes()
    old_source = take_evidence(directory, deadline)
    stage = guard.verify_stage(stage_raw, old_source)
    original_body = check_release(directory)
    verify_original_handoffs(directory, deadline)
    assets = guard.verify(directory, repo)
    require(all(assets[name]["sha256"] == digest for name, (_, _, digest) in guard.ASSETS.items()),
            "verified asset map differs")
    verify_public_packages(deadline)
    require(check_release() == original_body, "release moved during package verification")
    raw, _ = read_http(RAW_MAIN)
    require(raw == old_source, "initial anonymous raw main source bytes differ")
    verify_routes(OLD_ROUTES)
    verify_active(read_active(secret), guard.OLD)
    print(f"Verified Build 307 inputs and the authenticated predecessor {guard.OLD['generation']}.", flush=True)
    return stage_raw, stage, old_source, original_body


def promote(secret, repo=REPO_ROOT):
    with tempfile.TemporaryDirectory(prefix="vortx-feed307-", dir=os.environ["RUNNER_TEMP"]) as scratch:
        stage_raw, stage, old_source, original_body = preflight(secret, repo, Path(scratch))
    new_source = stage["source"].encode()
    target = target_identity(stage["manifest"])
    written = source_commit(guard.MAIN, new_source, "chore(release): promote Build 307 update feeds")
    edge_attempted = False
    channel_attempted = False
    try:
        channel_attempted = True
        promote_channel(original_body)
        staged = receipt(secret, stage_raw, retry=True)
        require(staged.get("staged") is True and staged.get("generation") == guard.TARGET and
                str(staged.get("releaseId")) == str(guard.RELEASE) and
                staged.get("receiptSha256") == guard.TARGET_RECEIPT, "stage did not accept the exact receipt")
        print(f"Staged immutable generation {guard.TARGET}, receipt {guard.TARGET_RECEIPT}", flush=True)
        check_release(promoted=True)
        verify_active(read_active(secret), guard.OLD)
        verify_routes(OLD_ROUTES, queries=False)
        advance_main(written)
        require(main_source(written) == new_source, "committed install source differs")
        wait_raw(new_source)
        require(current_main() == written, "main moved before feed promotion")
        check_release(promoted=True)
        verified_tag_evidence()
        verify_active(read_active(secret), guard.OLD)
        edge_attempted = True
        promoted = receipt(secret, {"action": "promote", "operationId": f"promote:{guard.RELEASE}:{guard.TARGET}",
                                    "releaseId": str(guard.RELEASE), "generation": guard.TARGET,
                                    "expectedActiveGeneration": guard.OLD["generation"]}, retry=True)
        require(promoted.get("promoted") is True and promoted.get("generation") == guard.TARGET and
                promoted.get("receiptSha256") == guard.TARGET_RECEIPT and
                (promoted.get("previousGeneration") == guard.OLD["generation"] or
                 (promoted.get("idempotent") is True and promoted.get("previousGeneration") == guard.TARGET)),
                "promotion did not accept the exact receipt and predecessor")
        # After the edge promote a failed check rolls back and retires this generation for good, so every
        # read here waits out transient faults (drops, 5xx, rate limits) before it may count as a failure.
        wait_readback(lambda: verify_active(read_active(secret), target, stage=stage), EDGE_WAIT)
        wait_readback(lambda: verify_routes(target), EDGE_WAIT)
        wait_raw(new_source)
        require(wait_readback(current_main, LATEST_WAIT) == written, "canonical main head drifted")
        wait_readback(check_promoted_release, LATEST_WAIT)
        wait_readback(verified_tag_evidence, LATEST_WAIT)
        print(f"Verified Latest beta Build 307 on all three routes and main commit {written}.", flush=True)
        return written
    except Exception:
        failures = compensate(secret, edge_attempted, written, old_source, new_source, target, stage)
        if channel_attempted and not failures:
            try:
                restore_channel(original_body)
            except Exception:
                failures.append("GitHub Latest and prerelease state")
        if failures:
            print(f"::error::Compensation incomplete for {', '.join(failures)}. Inspect exact state and read the "
                  "operating notes before any retry.", file=sys.stderr)
        else:
            print("Verified Build 306 feed, main source and Latest and the Build 307 prerelease after compensation.",
                  flush=True)
        raise


def run_context(repo=REPO_ROOT):
    expected = {"GITHUB_REPOSITORY": guard.REPO, "GITHUB_REPOSITORY_ID": str(guard.REPO_ID),
                "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_ACTOR": "mamaclapper",
                "GITHUB_ACTOR_ID": "50227842", "GITHUB_TRIGGERING_ACTOR": "mamaclapper", "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_REF": f"refs/tags/{OPS_TAG}",
                "GITHUB_WORKFLOW_REF": f"{guard.REPO}/{OPS_WORKFLOW}@refs/tags/{OPS_TAG}",
                "RELEASE_ID": str(guard.RELEASE), "RELEASE_TAG": guard.TAG, "GENERATION": guard.TARGET,
                "EXPECTED_ACTIVE_GENERATION": guard.OLD["generation"], "SOURCE_COMMIT": guard.SOURCE}
    require(all(os.environ.get(key) == value for key, value in expected.items()), "workflow dispatch identity differs")
    head = os.environ["GITHUB_SHA"]
    run_id = int(os.environ["GITHUB_RUN_ID"])
    git = ["git", "-C", str(repo)]
    require(len(head) == 40 and os.environ.get("GITHUB_WORKFLOW_SHA") == head and
            subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip() == head and
            not subprocess.check_output([*git, "status", "--porcelain"], text=True),
            "checked-out operation source differs")
    run = github(f"actions/runs/{run_id}")
    require(run["id"] == run_id and run["workflow_id"] == OPS_WORKFLOW_ID and run["head_sha"] == head and
            run["head_branch"] == OPS_TAG and run["path"].split("@", 1)[0] == OPS_WORKFLOW and
            run["run_attempt"] == 1 and run["event"] == "workflow_dispatch",
            "workflow ID, run or operations tag differs")
    ref = github(f"git/ref/tags/{OPS_TAG}")
    require(ref["ref"] == f"refs/tags/{OPS_TAG}" and ref["object"]["type"] == "tag", "operation tag is not annotated")
    obj = github(f"git/tags/{ref['object']['sha']}")
    require(obj["tag"] == OPS_TAG and obj["object"]["type"] == "commit" and obj["object"]["sha"] == head,
            "annotated operation tag does not resolve to the reviewed workflow")
    commit = github(f"commits/{head}")
    require([parent["sha"] for parent in commit["parents"]] == [guard.MAIN] and
            {row["filename"] for row in commit["files"]} == OPS_FILES and len(commit["files"]) == len(OPS_FILES) and
            all(row["status"] == ("modified" if row["filename"] == OPS_WORKFLOW else "added")
                for row in commit["files"]),
            "operations commit parent or file scope differs")
    return os.environ.pop("RELEASE_FEED_RECEIPT_SECRET").encode()


def main():
    try:
        secret = run_context()
        require(bool(secret), "protected feed secret is unavailable")
        promote(secret)
    except (KeyError, TypeError, ValueError, *TRANSIENT, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        print(f"::error::Build 307 feed operation stopped ({type(error).__name__}): {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
