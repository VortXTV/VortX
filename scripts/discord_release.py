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


def request(host, path, message=None, *, method=None):
    # No redirects, no retries after a possible send, no untrusted response or URL in logs.
    require(host in {"discord.com", "api.github.com", "vortx.tv"} and path.startswith("/"), "Invalid destination.")
    client = build_opener(ProxyHandler({}), NoRedirect(), HTTPSHandler(context=ssl.create_default_context()))
    try:
        headers = {"User-Agent": "VortX-Release-Notices", "Content-Type": "application/json"}
        if host == "api.github.com":
            headers["Authorization"] = "Bearer " + os.environ["GH_TOKEN"]
        body = None if message is None else json.dumps(message).encode()
        req = Request("https://" + host + path, data=body, headers=headers, method=method)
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


# Message IDs returned by the original Build 307 delivery. Edits never call send().
RECEIPTS = {
    "APP_UPDATES": "1583452738375786668",
    "NEW_FEATURES": "1583452740393246761",
    "ANNOUNCEMENTS": "1583452742356045909",
    "RELEASES": "1583452744784810135",
}
SECTIONS = ("New", "Changed", "Fixed", "Performance", "Known Issues")


def reviewed_sections(text, build):
    """Only short, complete bullet points from the reviewed main checkout may enter an embed."""
    if re.findall(r"^<!-- vortx-build: (\d+) -->$", text, re.M) != [str(build)]:
        return {}
    groups = {}
    section = None
    for line in text.splitlines():
        if line.startswith("#"):
            section = line.removeprefix("## ")
        elif section in SECTIONS and line.startswith("- "):
            item = line[2:].replace("**", "")
            if (re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 ’'“”(),.?!+%/–—→-]{3,239}", item)
                    and not re.search(r"\.[A-Za-z]|//", item)):
                groups.setdefault(section, []).append(item)
    return groups


def release_sections(tag, build):
    notes = Path(__file__).resolve().parents[1] / "docs" / "releases" / (tag[1:] + ".md")
    if not notes.is_file() or notes.is_symlink():
        return {}
    return reviewed_sections(notes.read_text(encoding="utf-8"), build)


def highlights(key, tag, build):
    groups = release_sections(tag, build)
    if key == "NEW_FEATURES":
        order, limit = ("New", "Changed"), 6
    elif key == "ANNOUNCEMENTS":
        order, limit = ("New", "Fixed", "Known Issues"), 2
    else:
        order, limit = SECTIONS, 3
    parts = []
    for section in order:
        bullets = groups.get(section, [])[:limit]
        if bullets:
            parts.append("**" + section + "**\n" + "\n".join("• " + b for b in bullets))
    return "\n\n".join(parts)


def downloads(tag):
    base = f"{PUBLIC}/download/{tag}/VortX-"
    android = base + tag[1:].split("-")[0]
    return (f"**Apple**  [iPhone & iPad]({base}iOS-{tag}-ci.ipa) · [Mac]({base}macOS-{tag}-ci.dmg)\n"
            f"**Apple TV**  [Full]({base}tvOS-{tag}-ci.ipa) · [Lite]({base}tvOS-lite-{tag}-ci.ipa)\n"
            f"**Android**  [Full · mpv]({android}-full-mpv-universal.apk) · "
            f"[Play · Media3]({android}-play-media3-universal.apk)")


def beta_three(key, link):
    if key == "APP_UPDATES":
        return (
            "**What changed since Beta 2 · 18 December 2026**\n\n"
            "**▶ Playback and performance**\n"
            "• With six minutes left, VortX can start loading the next video. **Play Next** and the countdown now use the same prepared file when it still matches.\n"
            "• Playable sources appear while badges load. VortX also checks the filename for conflicting episode and quality information.\n"
            "• **Skip Intro** uses this episode’s timing, even after a longer recap. Marked scenes during the credits keep playing.\n\n"
            "**Apple TV**\n"
            "• Profiles are ready to select sooner. The Home banner can load without moving down a row first.\n"
            "• Choose **Subtitles → Second subtitle** on a compatible player. Aether also supports Picture in Picture on eligible videos.\n\n"
            "**iPhone, iPad and Mac**\n"
            "• The entire Skip button responds. On Mac it stays in place when the pointer brings the controls back.\n"
            "• Mac controls float individually above a brighter timeline. iPhone menus lose the extra glass border and compact controls move into More.\n\n"
            "**Android phones, tablets and TVs · Technical preview**\n"
            "• Resume a supported peer download from a saved checkpoint. Save a text subtitle with a verified media-server download.\n"
            "• Eligible Media3 sessions can request a 4 Mbps Jellyfin stream. A late Cast progress update no longer undoes a rewind.\n\n"
            "**Watch Party and Home**\n"
            "• Change TV audio and subtitles from an approved phone. A timed-out track request no longer disconnects chat.\n"
            "• Continue Watching checks again as soon as your profile is ready. Finishing an older episode keeps your place in a later one.\n\n"
            f"**Before updating** · Keep your edition and signing identity. [Install guide]({GUIDE}updates/)\n"
            f"[Full changelog]({link}) · [Known issues]({ISSUES})"
        )
    if key == "NEW_FEATURES":
        return (
            f"**[Try the next episode]({GUIDE}next-episode/)**\n"
            "With six minutes left, VortX can read the start of the next file and its index. Pick **Play Next** or let the timer finish. "
            "Both can use that work. Android needs an unmetered connection and eligible autoplay. Opening a link early can add the file to your debrid account.\n\n"
            f"**[Use your phone during a Watch Party]({GUIDE}watch-party/)**\n"
            "Pair an approved phone and switch between the audio and subtitle tracks offered by the TV. "
            "On a private phone, opt into **Recover chat if this tab reloads** when pairing. You can recover chat once within an hour while the room and approval are active. Pair again for TV controls.\n\n"
            f"**[Follow two languages on Apple TV]({GUIDE}subtitles/)**\n"
            "Choose the first language, then open **Subtitles → Second subtitle**. A compatible player needs two selectable tracks. Your first choice stays in place.\n\n"
            f"**[Resume and repair downloads]({GUIDE}downloads/)**\n"
            "• On Android, select the same episode and source and choose **Check and resume** if a checkpoint is available.\n"
            "• For a damaged MP4 or MKV on supported Apple and Android devices, pick up to 32 matching PAR2 files. VortX verifies the copy before export.\n\n"
            f"**[Use less bandwidth with Jellyfin]({GUIDE}media-servers/)**\n"
            "In Android Media3 playback, open **More → Lower bandwidth**. Your server must allow conversion to request the 4 Mbps target.\n\n"
            f"[All new features]({link}#new) · [Player changes]({link}#player) · [Known issues]({ISSUES})"
        )
    if key == "ANNOUNCEMENTS":
        return (
            "**Beta 3 is available for Apple TV, iPhone, iPad, Mac and Android.**\n\n"
            "Watching a series? With six minutes left, VortX can start opening the next episode. Press **Play Next** or let the countdown finish. Either can use the prepared video.\n\n"
            "**Also in this update**\n"
            "• Change TV audio and subtitles from an approved Watch Party phone.\n"
            "• Show two subtitle tracks together on supported Apple TV players.\n"
            "• Find playable sources while the rest of the list loads.\n"
            "• Skip Intro follows the current episode’s timing. Continue Watching refreshes when your profile is ready.\n\n"
            "**Which file should I use?**\n"
            "Keep your current edition. Sign the IPA for your device. Choose the DMG for Apple silicon or an APK for Android, which remains a technical preview.\n\n"
            f"**[Known issues]({ISSUES})**\n"
            "Next can fail after a long pause on Mac. Open the episode and choose **Re-find sources**. Apple TV Full can show a blank Top Shelf. Use Continue Watching inside VortX. "
            "On iPhone the Settings screen can show through Edit Profile.\n\n"
            f"[Download Beta 3]({link}) · [Update guide]({GUIDE}updates/) · [See every change]({link}#new)"
        )
    commit = "https://github.com/VortXTV/VortX/commit/"
    return (
        f"**[Build 306 → 307](https://github.com/VortXTV/VortX/compare/v0.5.8-beta.2...v0.5.8-beta.3)** · 18 December 2026\n\n"
        "**Playback fixes**\n"
        f"• Keep the prepared episode when Play Next overlaps autoplay on Mac and iOS. [bc8733e]({commit}bc8733e76)\n"
        f"• Resolve a simultaneous countdown, manual choice and playback end once on Android. [1860170]({commit}1860170c9)\n"
        f"• Make the whole Skip button respond to clicks and taps. [e5132a3]({commit}e5132a3c2)\n\n"
        "**New features**\n"
        f"• Preserve the first subtitle when adding another on Apple TV. [e1788dc]({commit}e1788dca8)\n"
        f"• Select matching PAR2 recovery volumes on [Apple]({commit}7908d82f2) and [Android]({commit}61f651dfc).\n\n"
        f"**[Performance measurements]({link}#performance)**\n"
        "In three local Mac mpv tests with generated video, the median time from autoplay switching to the first frame fell from **668 ms to 16 ms** with the next file prepared. "
        "Actual times depend on the player, source and connection.\n\n"
        "Use the APK for direct Android installs. The AAB is for distribution."
    )


def payload(key, tag, build):
    version = tag[1:].replace("-beta.", " Beta ").replace("-alpha.", " Alpha ").replace("-rc.", " RC ")
    title = f"VortX {version} · Build {build}"
    link = f"{PUBLIC}/tag/{tag}"
    footer = f"[Full release notes]({link}) · [Update guide]({GUIDE}updates/) · [Known issues]({ISSUES})"
    if key == "NEW_FEATURES":
        title = "What’s new in " + title
    if key == "RELEASES":
        footer += f" · [SHA-256 checksums]({PUBLIC}/download/{tag}/SHA256SUMS.txt)"
    if key in ("APP_UPDATES", "RELEASES"):
        footer = downloads(tag) + "\n\n" + footer
    if (tag, build) == ("v0.5.8-beta.3", 307):
        detail = beta_three(key, link)
        if key == "APP_UPDATES":
            detail += "\n\n" + downloads(tag)
        elif key == "RELEASES":
            detail += "\n\n" + footer
    else:
        sections = highlights(key, tag, build)
        if not sections:
            sections = {
                "APP_UPDATES": "Choose the same edition you already use. Keep your signing identity when updating an IPA.",
                "NEW_FEATURES": f"[New features]({link}#new) · [Changes]({link}#changed) · [Fixes]({link}#fixed)",
                "ANNOUNCEMENTS": "VortX is available for Apple TV, iPhone, iPad, Mac and Android.",
                "RELEASES": "Choose an APK for direct installation on Android and the DMG for Mac.",
            }[key]
        # Keep complete bullet points and reserve space for all download and support links.
        while len(sections + "\n\n" + footer) > 4096:
            sections = sections.rsplit("\n", 1)[0].rstrip()
            if sections.endswith("**"):
                sections = sections.rsplit("\n", 1)[0].rstrip()
        detail = sections + "\n\n" + footer
    require(len(detail.encode("utf-16-le")) <= 8192 and "@" not in detail, "Invalid release embed.")
    # Only this fixed literal can be parsed as a mention. Never relay free-form API data.
    ping = key == "APP_UPDATES"
    return {"flags": 0 if ping else 1 << 12, "content": "@here" if ping else "", "allowed_mentions": {"parse": ["everyone"] if ping else []},
            "embeds": [{"title": title, "url": link, "color": 0xF59E0B, "description": detail}]}


def refresh(rid, tag, build):
    require((rid, tag, build) == (487223362, "v0.5.8-beta.3", 307), "Unexpected release for edit.")
    for key, mid in RECEIPTS.items():
        path, hook = destination(key)
        endpoint = f"{path}/messages/{mid}"
        message = payload(key, tag, build)
        expected = message["embeds"][0]
        channel = CHANNELS[key][0]

        def verify(record):
            embeds = record.get("embeds", [])
            require(record.get("id") == mid and record.get("channel_id") == channel
                    and record.get("webhook_id") == hook and record.get("content") == message["content"]
                    and len(embeds) == 1 and embeds[0].get("url") == expected["url"]
                    and embeds[0].get("title") == expected["title"], f"Unexpected {key} message.")
            return all(embeds[0].get(field) == value for field, value in expected.items())

        if not verify(request("discord.com", endpoint)):
            # Discord reparses mentions when content is supplied. Leave it and the flags untouched.
            request("discord.com", endpoint, {"embeds": [expected]}, method="PATCH")
            require(verify(request("discord.com", endpoint)), f"Could not confirm {key} edit.")
        print(f"Verified https://discord.com/channels/{GUILD}/{channel}/{mid}")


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
    if action == "refresh":
        require(os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch"
                and os.environ.get("GITHUB_ACTOR_ID") == "50227842"
                and os.environ.get("GITHUB_TRIGGERING_ACTOR") == "mamaclapper", "Owner dispatch only.")
        refresh(rid, tag, build)
        return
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
