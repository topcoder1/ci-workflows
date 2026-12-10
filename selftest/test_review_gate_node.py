"""The review gate's node:test files, run through pytest.

selftest/test_review_gate_*.mjs pin the gate's scripts (.github/scripts/review-gate-*.mjs).
pytest does not collect .mjs files, so this runs them with `node --test`, and the
required "Tests (Python)" check fails when any of them does.

It fails, never skips, when node is missing or no file matches: a skip would pass the
check with none of the gate's tests run. node exits 0 when a test is skipped or marked
todo, so the TAP summary must also show tests passed and none skipped, todo or
cancelled.
"""

import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


def test_review_gate_node_tests_pass():
    node = shutil.which("node")
    if node is None:
        pytest.fail(
            "node is not on PATH, so the review gate's node:test files cannot run"
        )
    files = sorted(
        path.relative_to(ROOT).as_posix()
        for path in ROOT.glob("selftest/test_review_gate_*.mjs")
    )
    if not files:
        pytest.fail("selftest/test_review_gate_*.mjs matched no files")
    proc = subprocess.run(
        [node, "--test", "--test-reporter=tap", *files],
        cwd=ROOT,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        encoding="utf-8",  # node writes UTF-8 whatever the locale; test names hold “ and —
        timeout=300,
    )
    output = f"node --test exited {proc.returncode}\n--- stdout\n{proc.stdout}\n--- stderr\n{proc.stderr}"
    assert proc.returncode == 0, output
    summary = dict(
        re.findall(r"^# (pass|skipped|todo|cancelled) (\d+)$", proc.stdout, re.M)
    )
    assert summary.keys() == {"pass", "skipped", "todo", "cancelled"}, output
    assert int(summary["pass"]) > 0, output
    assert (summary["skipped"], summary["todo"], summary["cancelled"]) == (
        "0",
        "0",
        "0",
    ), output
