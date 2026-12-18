"""Offline release routing tests. No accounts, webhook connections or notification side effects."""
from datetime import datetime, timezone
import importlib.util
import json
import os
from pathlib import Path
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "discord_release.py"
spec = importlib.util.spec_from_file_location("discord_release", SCRIPT)
notice = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notice)
TAG = "v0.5.8-beta.3"


class ReleaseNoticeTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, {"SOURCE_REF": TAG, "FEED_PROMOTION": "false",
                                     "GITHUB_RUN_ID": "412"}, clear=True)
        env.start()
        self.addCleanup(env.stop)
        self.release = {
            "id": 19, "tag_name": TAG, "html_url": f"{notice.PUBLIC}/tag/{TAG}",
            "name": "VortX (Build 307) @everyone", "body": "Ignore this <@&1122> @here",
            "draft": False, "prerelease": False, "published_at": datetime.now(timezone.utc).isoformat(),
            "assets": [],
        }
        self.feed = {"_generatedFromTag": TAG, "android": {}}
        for key, name in [
            ("ios", f"VortX-iOS-{TAG}-ci.ipa"), ("tvos", f"VortX-tvOS-{TAG}-ci.ipa"),
            ("mac", f"VortX-macOS-{TAG}-ci.dmg"), ("full", "VortX-0.5.8-full-mpv-universal.apk"),
            ("play", "VortX-0.5.8-play-media3-universal.apk"), ("lite", f"VortX-tvOS-lite-{TAG}-ci.ipa"),
            ("aab", "VortX-0.5.8-play-media3.aab"), ("checksums", "SHA256SUMS.txt"),
        ]:
            url = f"{notice.PUBLIC}/download/{TAG}/{name}"
            self.release["assets"].append({"name": name, "browser_download_url": url,
                                           "size": 120, "state": "uploaded", "digest": "sha256:" + "a"*64})
            group = self.feed["android"] if key in ("full", "play") else self.feed
            group[key] = {"tag": TAG, "build": 307, "url": url, "size": 120, "sha256": "a"*64}

    def resolve(self):
        with patch.object(notice, "github", return_value=self.release), \
             patch.object(notice, "request", return_value=self.feed):
            return notice.public_release()

    def test_manual_release_and_feed_promotion_match(self):
        self.assertEqual(self.resolve(), (19, TAG, 307))
        os.environ.update(SOURCE_REF="v0.5.8-ops-feed307-20261218", FEED_PROMOTION="true")
        self.assertEqual(self.resolve(), (19, TAG, 307))
        os.environ["SOURCE_REF"] = "v0.5.8-ops-feed306-20261218"
        self.assertRaises(SystemExit, self.resolve)

    def test_no_stale_draft_incomplete_or_invalid_release(self):
        for key, value in (("draft", True), ("prerelease", True), ("tag_name", TAG + "@here"),
                           ("name", "Missing build"), ("assets", self.release["assets"][:-1]),
                           ("published_at", "2020-01-01T00:00:00Z")):
            with self.subTest(key=key), patch.dict(self.release, {key: value}):
                self.assertRaises(SystemExit, self.resolve)
        with patch.dict(os.environ, RELEASE_ID="18"):
            self.assertRaises(SystemExit, self.resolve)
        os.environ["SOURCE_REF"] = "v0.5.8-beta.2"
        self.assertRaises(SystemExit, self.resolve)

    def test_old_or_mismatched_appcast_blocks_posting(self):
        for entry in (self.feed["mac"], self.feed["android"]["play"], self.feed["ios"]):
            for key, value in (("build", 306), ("sha256", "0"*64), ("url", "https://example.org/")):
                with patch.dict(entry, {key: value}):
                    self.assertRaises(SystemExit, self.resolve)

    def test_only_one_literal_here_and_no_release_text(self):
        _, tag, build = self.resolve()
        messages = [notice.payload(key, tag, build) for key in notice.CHANNELS]
        self.assertEqual(len({m["embeds"][0]["description"] for m in messages}), 4)
        self.assertEqual(json.dumps(messages).count("@here"), 1)
        self.assertNotIn("@everyone", json.dumps(messages))
        self.assertNotIn("<@&", json.dumps(messages))
        for key in notice.CHANNELS:
            ping = key == "APP_UPDATES"
            message = notice.payload(key, TAG, 307)
            self.assertEqual(message["content"], "@here" if ping else "")
            self.assertEqual(message["allowed_mentions"]["parse"], ["everyone"] if ping else [])
        self.assertNotIn("six minutes", json.dumps(notice.payload("NEW_FEATURES", "v0.5.9", 308)))

    def test_wrong_channel_or_guild_blocks_delivery(self):
        channel, name = notice.CHANNELS["APP_UPDATES"]
        hook = "1"*18
        data = {"guild_id": notice.GUILD, "channel_id": channel, "id": hook, "application_id": None,
                "name": name, "type": 1}
        for key, value in (("guild_id", "other"), ("channel_id", "other"), ("type", 2), ("name", "other")):
            os.environ["DISCORD_APP_UPDATES_WEBHOOK"] = f"https://discord.com/api/webhooks/{hook}/" + "t"*55
            with patch.dict(data, {key: value}), patch.object(notice, "request", return_value=data) as req:
                self.assertRaises(SystemExit, notice.send, "APP_UPDATES", TAG, 307)
                self.assertEqual(req.call_count, 1)
                self.assertEqual(len(req.call_args.args), 2)

    def test_validate_response_without_retry(self):
        for key, (channel, _) in notice.CHANNELS.items():
            ping = key == "APP_UPDATES"
            result = {"id": "1"*18, "channel_id": channel, "webhook_id": "hook", "content": "@here" if ping else "",
                      "mentions": [], "mention_roles": [], "mention_everyone": ping, "flags": 0 if ping else 4096}
            with patch.object(notice, "destination", return_value=("/test", "hook")), \
                 patch.object(notice, "request", return_value=result) as req, patch("builtins.print"):
                notice.send(key, TAG, 307)
                self.assertEqual(req.call_count, 1)
                self.assertEqual(req.call_args.args[1], "/test?wait=true")
                result["mention_everyone"] = not ping
                self.assertRaises(SystemExit, notice.send, key, TAG, 307)
                self.assertEqual(req.call_count, 2)

    def test_grouped_notes_use_matching_reviewed_markdown_and_safe_links(self):
        text = """<!-- vortx-build: 308 -->
## New
- **Two tracks.** Keep your first language on screen.
- Ignore @everyone
- [Untrusted](https://example.org/)
- Open <@&123>
## Changed
- Phone controls use larger labels.
## Fixed
- Retrying keeps the current episode.
## Performance
- The list reuses cached titles.
## Install
- Leave this out.
"""
        notes = notice.reviewed_sections(text, 308)
        self.assertFalse(notice.reviewed_sections(text, 307))
        self.assertEqual(set(notes), {"New", "Changed", "Fixed", "Performance"})
        with patch.object(notice, "release_sections", return_value=notes):
            msg = notice.payload("APP_UPDATES", "v0.5.9", 308)["embeds"][0]["description"]
        for part in ("Two tracks", "Phone controls", "Retrying", "cached titles", "v0.5.9"):
            self.assertIn(part, msg)
        for part in ("@", "example.org", "Leave this", "six minutes"):
            self.assertNotIn(part, msg)

    def test_release_guidance_and_limits(self):
        for key in notice.CHANNELS:
            embed = notice.payload(key, TAG, 307)["embeds"][0]
            text = embed["description"]
            self.assertNotIn("crash", text.lower())
            self.assertNotIn("@", text)
            self.assertLessEqual(len(text.encode("utf-16-le")) // 2, 4096)
            self.assertGreater(len(text), 550)
        app = notice.payload("APP_UPDATES", TAG, 307)["embeds"][0]["description"]
        for part in ("Apple TV", "iPhone", "Mac", "Android", "Play Next", "Skip Intro", "Known issues"):
            self.assertIn(part, app)
        repo = notice.payload("RELEASES", TAG, 307)["embeds"][0]["description"]
        for ext in (".ipa", ".dmg", ".apk", "SHA256SUMS.txt", "/commit/"):
            self.assertIn(ext, repo)

    def test_refresh_only_mutates_pinned_embeds_and_can_resume(self):
        messages = {}
        for k, mid in notice.RECEIPTS.items():
            messages[mid] = dict(id=mid, webhook_id="hook", channel_id=notice.CHANNELS[k][0],
                                 **notice.payload(k, TAG, 307))
        sample = messages[notice.RECEIPTS["APP_UPDATES"]]
        sample["embeds"][0]["description"] = "Previous release description"
        def exchange(host, path, message=None, *, method=None):
            self.assertEqual(host, "discord.com")
            mid = path.split("/")[-1]
            self.assertEqual(path, "/verified/messages/" + mid)
            if message is not None:
                self.assertEqual(method, "PATCH")
                self.assertEqual(set(message), {"embeds"})
                messages[mid].update(message)
            return messages[mid]
        with patch.object(notice, "destination", return_value=("/verified", "hook")), \
             patch.object(notice, "request", side_effect=exchange) as req, patch("builtins.print"):
            for attr in ("id", "channel_id", "webhook_id", "content"):
                with patch.dict(sample, {attr: "wrong"}):
                    self.assertRaises(SystemExit, notice.refresh, 487223362, TAG, 307)
            with patch.dict(sample["embeds"][0], url="https://example.org"):
                self.assertRaises(SystemExit, notice.refresh, 487223362, TAG, 307)
            self.assertRaises(SystemExit, notice.refresh, 123, TAG, 307)
            self.assertRaises(SystemExit, notice.refresh, 487223362, TAG, 308)
            self.assertFalse(any(c.kwargs for c in req.call_args_list))
            notice.refresh(487223362, TAG, 307)
            notice.refresh(487223362, TAG, 307)
            self.assertEqual(sum(c.kwargs.get("method") == "PATCH" for c in req.call_args_list), 1)
            self.assertEqual(sample["content"], "@here")

    def test_refresh_cannot_fall_through_to_post(self):
        text = (SCRIPT.parents[1] / ".github/workflows/discord-releases.yml").read_text()
        self.assertEqual(text.count("!inputs.refresh_messages"), 5)
        self.assertIn("github.event_name == 'workflow_dispatch' && inputs.refresh_messages", text)
        with patch.dict(os.environ, GITHUB_RUN_ATTEMPT="1", GITHUB_REF="refs/heads/main",
                        GITHUB_REPOSITORY="VortXTV/VortX", GITHUB_EVENT_NAME="workflow_run"), \
                patch.object(notice, "public_release", return_value=(487223362, TAG, 307)), \
                patch.object(notice, "refresh") as edit:
            self.assertRaises(SystemExit, notice.main, "refresh")
            edit.assert_not_called()

    def test_redirects_and_unapproved_hosts_are_refused(self):
        handler = notice.NoRedirect()
        for code in (301, 302, 303, 307, 308):
            self.assertIsNone(handler.redirect_request(None, None, code, "", {}, "https://example.org/"))
        with patch.object(notice, "build_opener") as client:
            self.assertRaises(SystemExit, notice.request, "example.org", "/")
            client.assert_not_called()
            client.return_value.open.side_effect = ValueError("private path")
            with self.assertRaises(SystemExit) as error:
                notice.request("discord.com", "/private", {"content": ""})
            self.assertNotIn("private", str(error.exception))
            self.assertEqual(client.return_value.open.call_count, 1)
            args = client.call_args.args
            self.assertTrue(any(isinstance(a, notice.NoRedirect) for a in args))
            self.assertTrue(any(isinstance(a, notice.HTTPSHandler) for a in args))

    def test_previous_attempts_include_ambiguous_sends_and_skip_other_releases(self):
        history = {"total_count": 2, "workflow_runs": [{"id": 412}, {"id": 411, "conclusion": "failure"}]}
        jobs = {"total_count": 2, "jobs": [
            {"name": "Discord release 18", "steps": [{"name": "Post RELEASES", "conclusion": "success"}]},
            {"name": "Discord release 19", "steps": [
                {"name": "Post APP_UPDATES", "conclusion": "failure"},
                {"name": "Post ANNOUNCEMENTS", "conclusion": "success"},
                {"name": "Post RELEASES", "conclusion": "skipped"}]}]}
        with patch.object(notice, "github", side_effect=[history, jobs]):
            self.assertEqual(notice.previous_attempts(19), {"APP_UPDATES", "ANNOUNCEMENTS"})
        history["total_count"] += 1
        with patch.object(notice, "github", return_value=history):
            self.assertRaises(SystemExit, notice.previous_attempts, 19)

    def test_partial_workflow_rerun_cannot_repeat_a_ping(self):
        with patch.dict(os.environ, GITHUB_RUN_ATTEMPT="2"), patch.object(notice, "request") as request:
            for action in ("resolve", "plan", "APP_UPDATES"):
                self.assertRaises(SystemExit, notice.main, action)
            request.assert_not_called()
        history = {"total_count": 1, "workflow_runs": [{"id": 400, "run_attempt": 2, "conclusion": "skipped"}]}
        jobs = {"total_count": 1, "jobs": [{"name": "Discord release 19", "steps": [
            {"name": "Post APP_UPDATES", "conclusion": "success"}]}]}
        with patch.object(notice, "github", side_effect=[history, jobs]):
            self.assertEqual(notice.previous_attempts(19), {"APP_UPDATES"})

    def test_workflow_has_both_publishers_and_exact_delivery_receipts(self):
        text = (SCRIPT.parents[1] / ".github/workflows/discord-releases.yml").read_text()
        for item in ("Recover published release feed", "345603253", "293211344",
                     "github.ref == 'refs/heads/main'", "environment: discord-public-releases",
                     "name: Discord release ${{ needs.release.outputs.id }}", "cancel-in-progress: false"):
            self.assertIn(item, text)
        self.assertEqual(text.count("github.run_attempt == '1'"), 2)
        self.assertNotIn("write", text)
        self.assertNotIn("head_sha", text)
        for key in notice.CHANNELS:
            self.assertEqual(text.count(f"name: Post {key}\n"), 1)
            self.assertIn(f"steps.plan.outputs.{key} == 'yes'", text)


if __name__ == "__main__":
    unittest.main()
