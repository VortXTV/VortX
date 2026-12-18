"""Publish a verified VortX release, once per destination, using channel-only webhooks."""
from datetime import datetime, timedelta, timezone
from urllib.request import HTTPRedirectHandler, HTTPSHandler, ProxyHandler, Request, build_opener
import ssl
import json
import os
from pathlib import Path
import re
import sys

GUILD = "1349583288917950494"
CHANNELS = {
    "APP_UPDATES": ("1582316364436086784", "VortX App Updates"),
    "NEW_FEATURES": ("1582316325164814486", "VortX Features"),
    "ANNOUNCEMENTS": ("1582167561850585228", "VortX Announcements"),
    "RELEASES": ("1582171545982472192", "VortX Releases"),
}
REPO = "/repos/VortXTV/VortX"
PUBLIC = "https://github.com/VortXTV/VortX/releases"
GUIDE = "https://vortx.tv/docs/"
ISSUES = f"https://discord.com/channels/{GUILD}/1582443026368827573"
VERSION = r"[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}"


def require(ok, reason):
    if not ok:
        raise SystemExit(reason)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, hdrs, newurl):
        return None


def request(host, path, message=None):
    # No redirects, no retries after a possible send, no untrusted response or URL in logs.
    require(host in {"discord.com", "api.github.com", "vortx.tv"} and path.startswith("/"), "Invalid destination.")
    client = build_opener(ProxyHandler({}), NoRedirect(), HTTPSHandler(context=ssl.create_default_context()))
    try:
        headers = {"User-Agent": "VortX-Release-Notices", "Content-Type": "application/json"}
        if host == "api.github.com":
            headers["Authorization"] = "Bearer " + os.environ["GH_TOKEN"]
        body = None if message is None else json.dumps(message).encode()
        req = Request("https://" + host + path, data=body, headers=headers)
        with client.open(req, timeout=15) as response:
            require(response.status == 200, "Unexpected HTTP status. Check delivery before retrying.")
            return json.loads(response.read(4_000_000))
    except Exception:
        raise SystemExit("Could not verify the response. Check delivery before retrying.") from None


def github(path):
    return request("api.github.com", REPO + path)


def public_release():
    release = github("/releases/latest")
    tag = release["tag_name"]
    require(re.fullmatch(rf"v({VERSION})(?:-(?:alpha|beta|rc)\.[0-9]{{1,4}})?", tag)
            and release["draft"] is False and release["prerelease"] is False
            and type(release["id"]) is int and release["id"] > 0
            and release["html_url"] == f"{PUBLIC}/tag/{tag}", "Expected an official public release.")
    # Keep the eligible delivery window well inside the Actions history window.
    published = datetime.fromisoformat(release["published_at"].replace("Z", "+00:00"))
    require(timedelta(0) <= datetime.now(timezone.utc) - published < timedelta(days=14),
            "Release outside the announcement window.")
    builds = re.findall(r"\(Build ([1-9][0-9]{0,8})\)", release["name"])
    require(len(builds) == 1, "Missing or ambiguous release build.")
    build = int(builds[0])
    version = tag[1:].split("-")[0]
    source = os.environ.get("SOURCE_REF")
    if source is not None:
        if os.environ["FEED_PROMOTION"] == "true":
            require(re.fullmatch(rf"v{re.escape(version)}-ops-feed{build}-[0-9]{{8}}", source),
                    "Promotion does not match the current build.")
        else:
            require(source == tag, "The requested tag is not Latest.")
    if "RELEASE_ID" in os.environ:
        require(str(release["id"]) == os.environ["RELEASE_ID"], "Latest changed during delivery.")
    prefix = f"{PUBLIC}/download/{tag}/"
    assets = {x["name"]: x for x in release["assets"] if x["state"] == "uploaded" and x["size"] > 0
              and x["browser_download_url"] == prefix + x["name"]}
    required = {"SHA256SUMS.txt", f"VortX-tvOS-lite-{tag}-ci.ipa", f"VortX-{version}-play-media3.aab"}
    require(required <= assets.keys(), "Missing distribution files.")
    feed = request("vortx.tv", "/appcast.json")
    require(feed["_generatedFromTag"] == tag, "The public update feed has not switched yet.")
    for entry, name in (
        (feed["ios"], f"VortX-iOS-{tag}-ci.ipa"),
        (feed["tvos"], f"VortX-tvOS-{tag}-ci.ipa"),
        (feed["mac"], f"VortX-macOS-{tag}-ci.dmg"),
        (feed["android"]["full"], f"VortX-{version}-full-mpv-universal.apk"),
        (feed["android"]["play"], f"VortX-{version}-play-media3-universal.apk"),
    ):
        require(name in assets and entry["tag"] == tag and entry["build"] == build
                and entry["url"] == prefix + name and entry["size"] == assets[name]["size"]
                and re.fullmatch("[a-f0-9]{64}", entry["sha256"])
                and assets[name]["digest"] == "sha256:" + entry["sha256"], "Package and feed disagree.")
    return release["id"], tag, build


def previous_attempts(release_id):
    """A timeout after Discord accepts a POST is ambiguous. Never ping again automatically."""
    current = int(os.environ["GITHUB_RUN_ID"])
    start = (datetime.now(timezone.utc) - timedelta(days=15)).date()
    history = github(f"/actions/workflows/discord-releases.yml/runs?per_page=100&created=%3E%3D{start}")
    require(history["total_count"] == len(history["workflow_runs"]) <= 100, "Incomplete run history.")
    attempted = set()
    for run in history["workflow_runs"]:
        if run["id"] == current or (run.get("run_attempt") == 1 and run["conclusion"] == "skipped"):
            continue
        require(type(run["id"]) is int, "Invalid run ID.")
        jobs = github(f"/actions/runs/{run['id']}/jobs?filter=all&per_page=100")
        require(jobs["total_count"] == len(jobs["jobs"]), "Incomplete delivery history.")
        for job in jobs["jobs"]:
            if job["name"] != f"Discord release {release_id}":
                continue
            for step in job["steps"]:
                if step["name"].startswith("Post ") and step["conclusion"] != "skipped":
                    attempted.add(step["name"][5:])
    return attempted


def destination(key):
    channel, name = CHANNELS[key]
    hook = os.environ.pop(f"DISCORD_{key}_WEBHOOK")
    match = re.fullmatch(r"https://discord\.com/api/webhooks/([0-9]{17,20})/[a-zA-Z0-9_.-]{50,160}", hook)
    require(match, f"Missing or invalid {key} webhook.")
    path = hook.removeprefix("https://discord.com")
    info = request("discord.com", path)
    require(info.get("id") == match[1] and info.get("application_id") is None and info.get("type") == 1
            and info.get("guild_id") == GUILD and info.get("channel_id") == channel and info.get("name") == name,
            f"Unexpected {key} destination.")
    return path, info["id"]


def payload(key, tag, build):
    version = tag[1:].replace("-beta.", " Beta ").replace("-alpha.", " Alpha ").replace("-rc.", " RC ")
    title = f"VortX {version} · Build {build}"
    link = f"{PUBLIC}/tag/{tag}"
    current = (tag, build) == ("v0.5.8-beta.3", 307)
    if key == "APP_UPDATES":
        detail = ("This build fixes a crash when starting playback on Apple TV. " if current else "")
        detail += ("Update with the same edition you already use. Sign the iPhone, iPad or Apple TV IPA for your device.\n\n"
                   f"[Downloads and release notes]({link}) · [How to update]({GUIDE}updates/) · [Known issues]({ISSUES})")
    elif key == "NEW_FEATURES":
        title = "What’s new in " + title
        detail = ("**Next episode** can start loading with six minutes left. Choose **Play Next** or let the countdown finish. Both can use the prepared video.\n\n"
                  "**Watch Party** lets an approved phone change TV audio and subtitles. On a private phone, opt in when pairing to recover chat once within an hour while the room and approval are active.\n\n"
                  if current else "")
        detail += f"[New features]({link}#new) · [Changes]({link}#changed) · [Fixes]({link}#fixed)"
    elif key == "ANNOUNCEMENTS":
        detail = ("The new build is available for Apple TV, iPhone, iPad, Mac and Android. "
                  f"Android remains a technical preview.\n\n[Get VortX]({link}) · [Setup guide]({GUIDE}) · [Known issues]({ISSUES})")
    else:
        detail = f"[GitHub release and assets]({link}) · [SHA-256 checksums]({PUBLIC}/download/{tag}/SHA256SUMS.txt)"
    # Only this fixed literal can be parsed as a mention. No user-provided release text.
    ping = key == "APP_UPDATES"
    return {"flags": 0 if ping else 1 << 12, "content": "@here" if ping else "", "allowed_mentions": {"parse": ["everyone"] if ping else []},
            "embeds": [{"title": title, "url": link, "color": 0xF59E0B, "description": detail}]}


def send(key, tag, build):
    path, hook_id = destination(key)
    message = payload(key, tag, build)
    sent = request("discord.com", path + "?wait=true", message)
    channel = CHANNELS[key][0]
    require(sent.get("channel_id") == channel and sent.get("webhook_id") == hook_id
            and sent.get("content") == message["content"] and sent.get("mention_roles") == []
            and sent.get("mentions") == [] and sent.get("mention_everyone") is (key == "APP_UPDATES")
            and (sent.get("flags", 0) & (1 << 12)) == message["flags"]
            and re.fullmatch("[0-9]{17,20}", sent.get("id", "")),
            "Delivery or mention could not be confirmed. Inspect Discord before retrying.")
    print(f"Verified https://discord.com/channels/{GUILD}/{channel}/{sent['id']}")


def main(action):
    require(os.environ["GITHUB_RUN_ATTEMPT"] == "1", "Start a fresh dispatch to check prior attempts.")
    require(os.environ["GITHUB_REF"] == "refs/heads/main" and os.environ["GITHUB_REPOSITORY"] == "VortXTV/VortX"
            and os.environ["GITHUB_EVENT_NAME"] in ("workflow_run", "workflow_dispatch"), "Unexpected workflow.")
    if action in CHANNELS:
        rid, tag, build = json.loads(Path(os.environ["RUNNER_TEMP"], "verified-release.json").read_text())
        require(str(rid) == os.environ["RELEASE_ID"], "Unexpected release.")
        send(action, tag, build)
        return
    rid, tag, build = public_release()
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        if action == "resolve":
            print(f"id={rid}", file=out)
        elif action == "plan":
            attempted = previous_attempts(rid)
            Path(os.environ["RUNNER_TEMP"], "verified-release.json").write_text(json.dumps([rid, tag, build]))
            for key in CHANNELS:
                if key in attempted:
                    print(f"{key} already attempted for {tag}. Skipping.")
                    continue
                print("Checking", key, flush=True)
                destination(key)
                print(f"{key}=yes", file=out)
        else:
            raise SystemExit("Invalid action.")


if __name__ == "__main__":
    try:
        main(sys.argv[1])
    except Exception:
        raise SystemExit("Unexpected release data. No automatic retry.") from None
