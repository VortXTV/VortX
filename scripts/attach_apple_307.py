"""Authenticate the original Build 307 Apple run if the completion notification is missing."""
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import prerelease_assets as assets
from prerelease_assets import require

BASE = "d8f80524eccca3af214a7461a592fffc3d84cc9c"
SOURCE = "efd1e6877fc49fecb921b4fb4e229cecf994928d"
RUN = 50244454817
JOB = 154964672668
PLAN_SHA = "48a7f0b2eda0d1014bb88367af89cd057e1fd8e4c8668f16ac0d22365fd3c98d"
WORKFLOW = ".github/workflows/attach-apple-307.yml"


def authorize():
    env = os.environ
    sha = env["GITHUB_SHA"]
    require(env["GITHUB_REPOSITORY"] == assets.REPO and env["GITHUB_REPOSITORY_ID"] == "1261501126" and
            env["GITHUB_ACTOR"] == env["GITHUB_TRIGGERING_ACTOR"] == "mamaclapper" and
            env["GITHUB_ACTOR_ID"] == "50227842" and env["GITHUB_RUN_ATTEMPT"] == "1" and
            env["GITHUB_EVENT_NAME"] == "workflow_dispatch" and env["GITHUB_REF"] == "refs/heads/main" and
            env["GITHUB_WORKFLOW_REF"] == f"{assets.REPO}/{WORKFLOW}@refs/heads/main" and
            re.fullmatch("[0-9a-f]{40}", sha) and env["GITHUB_WORKFLOW_SHA"] == sha and
            assets.api("git/ref/heads/main")["object"]["sha"] == sha, "expected the reviewed main dispatch")
    return sha


def identity():
    return dict(lane="apple", tag=assets.RECOVERY_RELEASE, recovery=assets.RECOVERY,
                source=SOURCE, run=RUN, attempt=1, workflow_id=293211344, release_id=487223362, build="307")


def check_run(run, plan):
    assets.validate_run(run, plan)
    require(all(run[key]["login"] == "mamaclapper" and run[key]["id"] == 50227842
                for key in ("actor", "triggering_actor")), "unknown original actor")


def check_plan(text):
    require(hashlib.sha256(text.encode()).hexdigest() == PLAN_SHA, "unexpected signed-off package inventory")
    plan = json.loads(text)
    assets.validate_plan(plan)
    require(all(plan[k] == v for k, v in identity().items()), "unexpected original dispatch")
    return plan


def source_check(b, head):
    git = b.git
    require(git("rev-parse", "HEAD").decode().strip() == head, "unexpected checkout")
    parents = git("rev-list", "-1", "--parents", head).decode().split()
    require(len(parents) == 3 and parents[1] == BASE and
            git("rev-list", "-1", "--parents", parents[2]).decode().split() == [parents[2], BASE] and
            git("rev-parse", head + "^{tree}") == git("rev-parse", parents[2] + "^{tree}"),
            "expected just the reviewed attachment merge")
    git("merge-base", "--is-ancestor", SOURCE, BASE)
    additions = {WORKFLOW, "scripts/attach_apple_307.py", "scripts/tests/test_attach_apple_307.py"}
    require(set(git("diff", "--no-renames", "--name-status", BASE, head).decode().splitlines()) ==
            {"A\t" + path for path in additions}, "unexpected changes to trusted main")
    require(git("diff", "--no-renames", "--name-only", SOURCE, BASE).decode().splitlines() == [b.RECOVERY_PIN]
            and git("show", BASE + ":" + b.RECOVERY_PIN) == (SOURCE + "\n").encode(), "candidate pin differs")
    fixture, public = assets.RECOVERY["test_source"], assets.RECOVERY["release_source"]
    require(git("rev-list", "-1", "--parents", fixture).decode().split() == [fixture, public] and
            git("diff", "--name-only", public, fixture) == b"test/account-backup-repair-inputs.cjs\n" and
            set(git("diff", "--no-renames", "--name-only", fixture, SOURCE).decode().splitlines()) ==
            b.RECOVERY_CONTROLS, "unreviewed recovery changes")
    b.reviewed_tag(assets.RECOVERY_RELEASE)
    b.recovery_source(SOURCE)
    require(b.source_build(assets.RECOVERY_RELEASE, git("show", SOURCE + ":app/project.yml").decode(),
                           git("show", SOURCE + ":android/app/build.gradle.kts").decode()) == "307",
            "wrong platform versions")


def verify(head):
    import verify_prerelease_build as b
    source_check(b, head)
    plan = identity()
    run = assets.api(f"actions/runs/{RUN}")
    check_run(run, plan)
    assets.current(plan)
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as directory:
        work = Path(directory)
        steps, log = b.authenticate(run, plan, work)
        jobs = assets.api(f"actions/runs/{RUN}/attempts/1/jobs?per_page=100")
        require(jobs["total_count"] == len(jobs["jobs"]) and b.job_steps(jobs["jobs"], plan)[0]["id"] == JOB,
                "unexpected Apple job")

        def gate(name, roster, step):
            return b.direct.protected_gate_zip(name, roster, RUN, 1261501126, assets.build_tag(plan),
                                               SOURCE, steps[step], log, work, "apple")[0]

        files = {key: work / "apple" / key for key in assets.packages(plan["tag"], "apple")}
        plan["files"] = {k: {"size": f.stat().st_size, "sha256": assets.digest(f)} for k, f in files.items()}
        text = json.dumps(plan, sort_keys=True, separators=(",", ":"))
        check_plan(text)
        b.verify_apple(plan, files, work / "apple", gate, steps, log)
        assets.current(plan)
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        print("plan=" + text, file=output)


def attach():
    plan = check_plan(os.environ["VERIFIED_PLAN"])
    check_run(assets.api(f"actions/runs/{RUN}"), plan)
    assets.current(plan)
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as directory:
        work = Path(directory)
        assets.extract(plan, work)
        authorize()
        assets.attach(plan, work)


if __name__ == "__main__":
    sha = authorize()
    if sys.argv[1:] == ["verify"]:
        verify(sha)
    elif sys.argv[1:] == ["attach"]:
        attach()
    else:
        raise SystemExit("Unknown step")
