"""Values handed to the context bridge's Python programs arrive unchanged.

The bridge pasted diffs, agent output and specs into Python string literals, so
Python interpreted their backslash escapes: a diff's regex \\b reached the
reviewer as a backspace, and a reviewer rejected correct code for "dropping" it.
"""

import json
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

DIFF = (
    "diff --git a/scan.ts b/scan.ts\n"
    "-const CANDIDATE = /\\b(?:\\d[ -]?){12,18}\\d\\b/g;\n"
    "+const CANDIDATE = /\\b(?:\\d[ -]?){11,18}\\d\\b/g;\n"
    "+const lines = text.split('\\n');\n"
    '+const doc = """a triple-quoted string""";\n'
    "+const path = 'C:\\Users\\new\\tmp';\n"
)


def _bash(tmp_path: Path, script: str) -> str:
    env_setup = f"""
set -euo pipefail
export PROJECT_ROOT={tmp_path} PROJECT_ROOT_PY={tmp_path} SPEED_DIR={REPO} SPEED_DIR_PY={REPO}
STATE_DIR={tmp_path}/.speed
export SPEED_PYTHON={sys.executable}
source {REPO}/lib/context_bridge.sh
"""
    r = subprocess.run(["bash", "-c", env_setup + script], capture_output=True, text=True, timeout=120)
    assert r.returncode == 0, r.stderr
    return r.stdout


def test_the_reviewer_sees_the_diff_exactly_as_git_wrote_it(tmp_path):
    task = tmp_path / "1.json"
    task.write_text(json.dumps({"id": "1", "title": "t", "description": "d", "acceptance_criteria": []}))
    (tmp_path / "diff.txt").write_text(DIFF)
    out = _bash(tmp_path, f'context_assemble_reviewer {task} "$(cat {tmp_path}/diff.txt)" ""')
    for line in DIFF.splitlines()[1:]:
        assert line in out, f"diff line changed on its way to the reviewer: {line!r}"
    assert "\b" not in out  # no backspace characters


def test_the_failure_classifier_reads_agent_output_unchanged(tmp_path):
    task = tmp_path / "1.json"
    task.write_text(json.dumps({"id": "1", "title": "t"}))
    (tmp_path / "out.txt").write_text('ended with """ and C:\\Users\\new and \\n')
    out = _bash(tmp_path, f'context_classify_failure {task} "$(cat {tmp_path}/out.txt)" false false')
    json.loads(out)  # a """ in the output used to end the literal and break the program


def test_no_temporary_files_are_left_behind(tmp_path):
    task = tmp_path / "1.json"
    task.write_text(json.dumps({"id": "1", "title": "t", "description": "d", "acceptance_criteria": []}))
    out = _bash(tmp_path, f'export TMPDIR={tmp_path}/tmp; mkdir -p "$TMPDIR"; '
                          f'context_assemble_reviewer {task} "some diff" "" >/dev/null; ls -A "$TMPDIR" | wc -l')
    assert out.strip() == "0"


def test_plan_layer1_receives_a_multi_line_spec(tmp_path):
    # plan.sh builds this JSON with jq, so a spec's newlines and quotes are JSON escapes.
    (tmp_path / "app.py").write_text("def pay():\n    return 1\n")
    spec = '# Spec\nThe service says "hi" and keeps C:\\Users paths.\n'
    (tmp_path / "spec.json").write_text(json.dumps({"specs/tech/x.md": spec}))
    out = _bash(tmp_path, f'context_build_layer1 true "$(cat {tmp_path}/spec.json)"')
    result = json.loads(out.strip().splitlines()[-1])
    assert "spec_alignment" in result["artifacts"], result  # silently skipped before
