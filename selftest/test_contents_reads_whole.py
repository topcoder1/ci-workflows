"""Every file a workflow reads through the contents API is taken whole or not at all.

review-gate.yml took its scripts that way from the start (wholeFile in review-gate.mjs): a
contents answer counts only with `encoding` base64 and a string `content` that decodes to
exactly `size` bytes, a whole number. The other workflows took `.content` through gh's
`--jq` and decoded whatever came: a file over 1 MB answers with encoding "none" and no
content, and a script or rules file cut short can still run, or still parse with its last
entries gone. Each of those reads now goes through one helper, `whole_answer` (with
`take_whole` for a plain GET), written the same in every step that has it.

1. No workflow takes `.content` through `--jq`.
2. Every contents read in the workflows is a `take_whole` call, a `whole_answer` read, the
   gate's own inline form, or claude-review's caller check (which reads only the file's
   blob sha, never its content).
3. Every copy of the helper is the same text.
4. The helper, run in bash: a whole answer is written byte for byte (across its base64
   lines, past the 128 KiB argument limit too); an answer that is not whole fails and
   leaves no file.

The fail-closed paths of each read are pinned where its step runs: the lanes' and the
gate's fetches in test_review_gate_workflow.py, the scripts in test_fetched_gate_scripts.py
and test_lint_draft_gate_job.py, the rules file in test_automerge_riskfile_gate.sh and
test_safe_paths_classifier_hold.sh (a cut answer, STUB_RISK_CUT).
"""

import base64
import json
import re
import shutil
import subprocess
import textwrap
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

JQ_CONTENT = re.compile(r"""--jq\s+(['"]?)\.content\1(\s|$)""")
CONTENTS_CALL = re.compile(r"\bgh api\b[^\n]*/contents/|/contents/[^\n]*\bgh api\b")


def run_blocks():
    """(workflow file, job id, step name, run text) for every step with a `run`."""
    for path in sorted(WORKFLOWS.glob("*.yml")):
        document = yaml.safe_load(path.read_text())
        for job_id, job in (document.get("jobs") or {}).items():
            for step in job.get("steps") or []:
                if "run" in step:
                    yield path.name, job_id, step.get("name", "?"), step["run"]


def test_no_workflow_takes_content_through_jq():
    found = [
        f"{path.name}:{n}: {line.strip()}"
        for path in sorted(WORKFLOWS.glob("*.yml"))
        for n, line in enumerate(path.read_text().splitlines(), 1)
        if JQ_CONTENT.search(line)
    ]
    assert found == [], (
        "a contents answer's .content taken without its size:\n" + "\n".join(found)
    )


def test_the_pattern_finds_what_it_must():
    for line in [
        "gh api repos/o/r/contents/x --jq '.content' | base64 -d",
        'gh api repos/o/r/contents/x --jq ".content"',
        "gh api repos/o/r/contents/x --jq .content | base64 -d",
        "  --jq .content",
    ]:
        assert JQ_CONTENT.search(line), line
    for line in [
        "jq -r '.content' <<< \"$1\"",
        "--jq '.content | length'",
        "--jq .contents",
    ]:
        assert not JQ_CONTENT.search(line), line


def contents_reads():
    """Each line of a step's script that makes a contents API call, with the step's script."""
    for name, job_id, step_name, run in run_blocks():
        lines = run.splitlines()
        for i, line in enumerate(lines):
            if line.lstrip().startswith("#") or "/contents/" not in line:
                continue
            # A call split over lines with backslashes: read it from its first line.
            start = i
            while start > 0 and lines[start - 1].rstrip().endswith("\\"):
                start -= 1
            call = " ".join(part.strip() for part in lines[start : i + 1])
            yield name, job_id, step_name, call, run


def test_every_contents_read_is_taken_whole():
    unchecked = []
    for name, job_id, step_name, call, run in contents_reads():
        if "take_whole " in call:
            assert "take_whole() {" in run, (
                f"{name} {job_id} / {step_name}: take_whole is not defined in its step"
            )
            continue
        if (
            call.lstrip().startswith("if answer=$(gh api -X GET")
            and 'whole_answer "$answer"' in run
        ):
            continue  # the automerge lanes' rules file: 404 told apart, then whole_answer
        if (
            name == "review-gate.yml"
            and 'answer="$(gh api' in call
            and '-eq "$size"' in run
        ):
            continue  # the gate's own inline form
        if name == "claude-review.yml" and job_id and "reply=$(gh api -X GET" in call:
            # The caller check reads the file's blob sha, never its content.
            assert re.search(r"\.sha //", run), (
                "claude-review's caller check reads more than the sha"
            )
            continue
        unchecked.append(f"{name} {job_id} / {step_name}: {call}")
    assert unchecked == [], "contents reads not taken whole:\n" + "\n".join(unchecked)


def test_there_are_reads_to_check():
    # A rename of the helper or a change in how steps are read must not pass vacuously.
    reads = list(contents_reads())
    assert len(reads) >= 15
    assert sum("take_whole " in call for _, _, _, call, _ in reads) >= 10


def helper_copies():
    """Each step's helper text, dedented: from `whole_answer() {` to take_whole's closing brace."""
    copies = []
    for name, job_id, step_name, run in run_blocks():
        lines = run.splitlines()
        starts = [
            i
            for i, line in enumerate(lines)
            if line.strip().startswith("whole_answer() {")
        ]
        for start in starts:
            end = next(
                i
                for i in range(start, len(lines))
                if lines[i].strip().startswith("take_whole() {")
            )
            close = next(i for i in range(end, len(lines)) if lines[i].strip() == "}")
            copies.append(
                (
                    f"{name} {job_id} / {step_name}",
                    textwrap.dedent("\n".join(lines[start : close + 1])),
                )
            )
    return copies


def test_every_copy_of_the_helper_is_the_same():
    copies = helper_copies()
    assert len(copies) >= 9, [where for where, _ in copies]
    first_where, first = copies[0]
    for where, text in copies[1:]:
        assert text == first, f"{where} differs from {first_where}"


# --- the helper, run in bash ---------------------------------------------------------------


def contents_answer(data, **change):
    """A contents-API answer for `data` (bytes), as GitHub sends one: base64 in lines of 60
    characters, and `size` in bytes. A change to None drops that field."""
    packed = base64.b64encode(data).decode()
    answer = {
        "type": "file",
        "encoding": "base64",
        "size": len(data),
        "content": "".join(
            packed[i : i + 60] + "\n" for i in range(0, len(packed), 60)
        ),
    }
    answer.update(change)
    return {k: v for k, v in answer.items() if v is not None}


def run_helper(tmp_path, answer):
    """Run the shipped helper's `take_whole` with a stand-in gh that prints `answer`.
    Returns (exit status, the written file's bytes or None)."""
    if shutil.which("jq") is None:
        pytest.fail("jq is needed to run the helper")
    _, helper = helper_copies()[0]
    answer_file = tmp_path / "answer.json"
    answer_file.write_text(answer if isinstance(answer, str) else json.dumps(answer))
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(exist_ok=True)
    gh = bin_dir / "gh"
    gh.write_text(f"#!/bin/sh\ncat '{answer_file}'\n")
    gh.chmod(0o755)
    out = tmp_path / "file"
    script = (
        "set -euo pipefail\n"
        + helper
        + f'\nif take_whole "repos/o/r/contents/x" "{out}"; then echo ok; else echo refused; fi\n'
    )
    proc = subprocess.run(
        ["bash", "-c", script],
        env={"PATH": f"{bin_dir}:/usr/bin:/bin"},
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.strip(), (out.read_bytes() if out.exists() else None)


TWO_STATEMENTS = b"export const x = 1;\nexport const y = 2;\n"


@pytest.mark.parametrize(
    "data",
    [
        pytest.param(
            "export const note = 'café, naïve';\n".encode() * 3,
            id="non-ascii-across-lines",
        ),
        pytest.param(bytes(range(256)) * 4, id="binary"),
        # past the 128 KiB a single argument may be: the helper passes the answer to a
        # function, never to a program, so a classifier-deps.mjs-sized file still reads
        pytest.param(b"// vendored\n" * 30000, id="over-128-KiB"),
        pytest.param(b"", id="empty-file"),
    ],
)
def test_a_whole_answer_is_written_byte_for_byte(tmp_path, data):
    verdict, written = run_helper(tmp_path, contents_answer(data))
    assert verdict == "ok"
    assert written == data


NOT_WHOLE = [
    # cut between its two statements: the first alone, still valid base64, beside the file's size
    pytest.param(
        contents_answer(TWO_STATEMENTS[:20], size=len(TWO_STATEMENTS)),
        id="short-content",
    ),
    pytest.param(
        contents_answer(TWO_STATEMENTS, size=len(TWO_STATEMENTS) - 1), id="long-content"
    ),
    # the answer itself cut off before its end
    pytest.param(
        json.dumps(contents_answer(TWO_STATEMENTS))[:60], id="truncated-answer"
    ),
    # a file over 1 MB: no content, encoding "none"
    pytest.param(
        contents_answer(TWO_STATEMENTS, encoding="none", content=""), id="encoding-none"
    ),
    pytest.param(contents_answer(TWO_STATEMENTS, content=None), id="no-content"),
    pytest.param(
        contents_answer(TWO_STATEMENTS, content=["x"]), id="content-not-a-string"
    ),
    pytest.param(contents_answer(TWO_STATEMENTS, size=None), id="no-size"),
    pytest.param(
        contents_answer(TWO_STATEMENTS, size=str(len(TWO_STATEMENTS))),
        id="size-a-string",
    ),
    pytest.param(
        contents_answer(TWO_STATEMENTS, size=len(TWO_STATEMENTS) + 0.5),
        id="size-a-fraction",
    ),
    pytest.param(contents_answer(TWO_STATEMENTS, size=-1), id="size-negative"),
    pytest.param(
        contents_answer(TWO_STATEMENTS, content="!!!not base64!!!\n"), id="not-base64"
    ),
    pytest.param([contents_answer(TWO_STATEMENTS)], id="a-directory-listing"),
    pytest.param("", id="empty-answer"),
]


@pytest.mark.parametrize("answer", NOT_WHOLE)
def test_an_answer_that_is_not_whole_fails_and_leaves_no_file(tmp_path, answer):
    verdict, written = run_helper(tmp_path, answer)
    assert verdict == "refused"
    assert written is None


def test_a_failing_gh_fails_and_leaves_no_file(tmp_path):
    _, helper = helper_copies()[0]
    out = tmp_path / "file"
    out.write_bytes(b"left over from an earlier try")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh = bin_dir / "gh"
    gh.write_text("#!/bin/sh\necho 'gh: Service Unavailable (HTTP 503)' >&2\nexit 1\n")
    gh.chmod(0o755)
    script = (
        "set -euo pipefail\n"
        + helper
        + f'\nif take_whole "repos/o/r/contents/x" "{out}"; then echo ok; else echo refused; fi\n'
    )
    proc = subprocess.run(
        ["bash", "-c", script],
        env={"PATH": f"{bin_dir}:/usr/bin:/bin"},
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    assert proc.stdout.strip() == "refused"
    # An earlier try's file goes too, so a caller's `-s` check never reads it.
    assert not out.exists()
