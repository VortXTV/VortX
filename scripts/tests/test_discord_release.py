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
