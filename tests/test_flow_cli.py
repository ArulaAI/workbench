"""speed flow runs plan, run, diagnose, review, security, integrate, eval and ci in order.

No model is called: the agent CLI is a stub that records its arguments and fails,
so a flow stops at the first step that needs it, and --from skips earlier steps.
"""

import json
import subprocess
from pathlib import Path

SPEED_DIR = Path(__file__).resolve().parent.parent
SPEED = SPEED_DIR / "speed"
ENV = {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "NO_COLOR": "1", "HOME": "/tmp",
       "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}


def _project(tmp_path: Path) -> Path:
    repo = tmp_path / "proj"
    for kind in ("product", "tech"):
        (repo / "specs" / kind).mkdir(parents=True)
        (repo / "specs" / kind / "x.md").write_text(f"# X {kind}\n")
    (repo / "specs/product/overview.md").write_text("# Vision\n")
    subprocess.run(["git", "init", "-q", "-b", "main"], cwd=repo, check=True, env=ENV)
    subprocess.run(["git", "add", "-A"], cwd=repo, check=True, env=ENV)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, check=True, env=ENV)
    return repo


def _stub_claude(tmp_path: Path) -> tuple[Path, Path]:
    calls = tmp_path / "claude-calls.log"
    stub = tmp_path / "claude"
    stub.write_text(f'#!/bin/sh\necho "$@" >> "{calls}"\necho "blocked" >&2\nexit 97\n')
    stub.chmod(0o755)
    return stub, calls


def _flow(repo: Path, stub: Path, *args: str) -> subprocess.CompletedProcess:
    env = {**ENV, "CLAUDE_BIN": str(stub)}
    return subprocess.run([str(SPEED), "flow", *args], check=False, cwd=repo, capture_output=True,
                          text=True, env=env, timeout=300)


def test_bad_input_is_a_config_error(tmp_path):
    repo = _project(tmp_path)
    stub, calls = _stub_claude(tmp_path)
    assert _flow(repo, stub).returncode == 3
    assert _flow(repo, stub, "specs/tech/nope.md").returncode == 3
    assert _flow(repo, stub, "specs/tech/x.md", "--max-tasks", "0").returncode == 3
    assert _flow(repo, stub, "specs/tech/x.md", "--budget", "ten").returncode == 3
    bad_from = _flow(repo, stub, "specs/tech/x.md", "--from", "deploy")
    assert bad_from.returncode == 3 and "--from must be one of" in bad_from.stdout + bad_from.stderr
    assert not calls.exists()


def test_flow_stops_at_the_first_failed_step_and_prints_a_summary(tmp_path):
    repo = _project(tmp_path)
    stub, calls = _stub_claude(tmp_path)
    r = _flow(repo, stub, "specs/tech/x.md")
    out = r.stdout + r.stderr
    assert r.returncode == 1, out
    assert "SPEED flow summary: x" in out
    assert "plan       failed" in out
    assert "Flow stopped at plan" in out
    assert "[flow] run" not in out  # nothing after the failed step ran
    assert "Audit: skipped (--skip-audit)" in out


def test_from_skips_earlier_steps_without_calling_a_model(tmp_path):
    repo = _project(tmp_path)
    stub, calls = _stub_claude(tmp_path)
    r = _flow(repo, stub, "specs/tech/x.md", "--from", "eval")
    out = r.stdout + r.stderr
    for step in ("plan", "run", "diagnose", "review", "security", "integrate"):
        assert f"{step:<10} skipped (--from)" in out, out
    assert "[flow] eval" in out and "[flow] plan" not in out
    assert "Flow stopped at eval" in out  # x was never planned, so eval has no tasks
    assert r.returncode == 1
    assert not calls.exists()


def test_speed_all_uses_the_flow_spec_from_speed_toml(tmp_path):
    repo = _project(tmp_path)
    (repo / "speed.toml").write_text('[flow]\nspec = "specs/tech/x.md"\nmax_tasks = 1\n')
    stub, calls = _stub_claude(tmp_path)
    env = {**ENV, "CLAUDE_BIN": str(stub)}
    r = subprocess.run([str(SPEED), "all"], check=False, cwd=repo, capture_output=True, text=True, env=env, timeout=300)
    out = r.stdout + r.stderr
    assert "SPEED flow: x" in out and "Spec: specs/tech/x.md" in out, out
    assert "Task budget: at most 1 task(s)" in out
    assert "Flow stopped at plan" in out and r.returncode == 1


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, text=True, env=ENV).stdout


def test_a_full_run_sets_aside_the_earlier_run_of_the_feature(tmp_path):
    repo = _project(tmp_path)
    old = repo / ".speed/features/x"
    (old / "tasks").mkdir(parents=True)
    (old / "tasks/1.json").write_text('{"id": "1", "status": "done"}')
    _git(repo, "branch", "speed/x/task-1-old")
    stub, calls = _stub_claude(tmp_path)
    out = (r := _flow(repo, stub, "specs/tech/x.md")).stdout + r.stderr
    assert "Set aside the earlier run of x" in out, out
    branches = _git(repo, "branch", "--list", "--format=%(refname:short)").split()
    assert "speed/x/task-1-old" not in branches
    assert any(b.startswith("archive/") and b.endswith("/speed/x/task-1-old") for b in branches)
    archived = list((repo / ".speed/archive").glob("*/x/tasks/1.json"))
    assert len(archived) == 1


def test_a_run_from_a_later_step_keeps_the_earlier_state(tmp_path):
    repo = _project(tmp_path)
    (repo / ".speed/features/x/tasks").mkdir(parents=True)
    _git(repo, "branch", "speed/x/task-1-old")
    stub, calls = _stub_claude(tmp_path)
    out = (r := _flow(repo, stub, "specs/tech/x.md", "--from", "eval")).stdout + r.stderr
    assert "Set aside" not in out
    assert "speed/x/task-1-old" in _git(repo, "branch", "--list")


def test_flow_stops_at_run_when_a_blocked_task_holds_back_the_rest(tmp_path):
    repo = _project(tmp_path)
    tasks = repo / ".speed/features/x/tasks"
    tasks.mkdir(parents=True)
    common = {"description": "d", "acceptance_criteria": [], "files_touched": ["a.txt"]}
    (tasks / "1.json").write_text(json.dumps({**common, "id": "1", "title": "T1", "status": "blocked",
                                              "depends_on": [], "branch": "speed/x/task-1-t1"}))
    (tasks / "2.json").write_text(json.dumps({**common, "id": "2", "title": "T2", "status": "pending",
                                              "depends_on": ["1"], "branch": "speed/x/task-2-t2"}))
    (repo / ".speed/features/x/state.json").write_text('{"status": "idle", "agents": []}')
    (repo / ".speed/active_feature").write_text("x\n")
    stub, calls = _stub_claude(tmp_path)
    r = _flow(repo, stub, "specs/tech/x.md", "--from", "run")
    out = r.stdout + r.stderr
    assert r.returncode == 1, out
    assert "Not every task finished: 1 (blocked) 2 (pending)" in out, out
    assert "Flow stopped at run" in out and "[flow] review" not in out
    assert not calls.exists()


def test_a_failing_ci_step_still_prints_the_summary(tmp_path):
    repo = _project(tmp_path)
    stub, calls = _stub_claude(tmp_path)
    r = _flow(repo, stub, "specs/tech/x.md", "--from", "ci")  # x was never planned, so ci rejects it
    out = r.stdout + r.stderr
    assert r.returncode == 1, out
    assert "[flow] ci" in out and "Unknown check for --skip" not in out, out
    assert "SPEED flow summary: x" in out and "ci         failed" in out
    assert "Flow stopped at ci" in out
