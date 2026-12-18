"""Offline refusal checks for the single completed Apple handoff."""
import hashlib
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import attach_apple_307 as handoff


class Apple307(unittest.TestCase):
    def test_dispatch(self):
        sha = "a" * 40
        env = {
            "GITHUB_REPOSITORY": "VortXTV/VortX", "GITHUB_REPOSITORY_ID": "1261501126",
            "GITHUB_ACTOR": "mamaclapper", "GITHUB_ACTOR_ID": "50227842", "GITHUB_TRIGGERING_ACTOR": "mamaclapper",
            "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_WORKFLOW_REF": "VortXTV/VortX/.github/workflows/attach-apple-307.yml@refs/heads/main",
            "GITHUB_SHA": sha, "GITHUB_WORKFLOW_SHA": sha,
        }
        with patch.dict(os.environ, env, clear=True), patch.object(handoff.assets, "api", return_value={"object": {"sha": sha}}):
            self.assertEqual(handoff.authorize(), sha)
            for key in env:
                with self.subTest(key=key), patch.dict(os.environ, {key: "other"}), self.assertRaises(ValueError):
                    handoff.authorize()
            with patch.object(handoff.assets, "api", return_value={"object": {"sha": "b" * 40}}), self.assertRaises(ValueError):
                handoff.authorize()

    def test_plan_bytes_must_match(self):
        with self.assertRaises(ValueError):
            handoff.check_plan("{}")
        with self.assertRaises(ValueError):
            handoff.check_plan("")

    def test_writer_never_runs_after_a_mismatch(self):
        with patch.object(handoff.assets, "attach") as writer, patch.dict(os.environ, {"VERIFIED_PLAN": "{}"}):
            with self.assertRaises(ValueError):
                handoff.attach()
            writer.assert_not_called()

    def test_same_build_and_actor(self):
        p = handoff.identity()
        repo = {"full_name": "VortXTV/VortX", "id": 1261501126}
        actor = {"login": "mamaclapper", "id": 50227842}
        row = dict(repository=repo, head_repository=repo, actor=actor, triggering_actor=actor,
                   name="Release apps (iOS + tvOS + macOS)", display_title="VortX prerelease 487223362",
                   workflow_id=293211344, path=".github/workflows/release-tvos.yml",
                   head_sha="efd1e6877fc49fecb921b4fb4e229cecf994928d", head_branch="v0.5.8-beta.3-candidate.1",
                   id=50244454817, run_attempt=1, event="workflow_dispatch", status="completed", conclusion="success")
        handoff.check_run(row, p)
        for key in row.keys() - {"name"}:
            bad = {"id": 1, "login": "other", "full_name": "wrong"} if isinstance(row[key], dict) else 2
            with self.subTest(key=key), self.assertRaises(ValueError):
                handoff.check_run({**row, key: bad}, p)

    def test_no_inputs_or_extra_permissions(self):
        y = (Path(__file__).resolve().parents[2] / ".github/workflows/attach-apple-307.yml").read_text()
        self.assertNotIn("inputs:", y)
        self.assertNotIn("secrets.", y)
        self.assertIn("environment: release-approval", y)
        self.assertIn("group: vortx-release-v0.5.8-beta.3", y)
        self.assertIn("needs: [verify, validate-output]", y)
        self.assertEqual(y.count("contents: write"), 1)
        writer = y.split("\n  attach:\n", 1)[1]
        self.assertNotIn("checkout", writer)
        for name in ("attach_apple_307.py", "prerelease_assets.py"):
            digest = hashlib.sha256((Path(handoff.__file__).parent / name).read_bytes()).hexdigest()
            self.assertIn(digest + "  " + name, writer)
        self.assertIn(handoff.PLAN_SHA, y)


if __name__ == "__main__":
    unittest.main()
