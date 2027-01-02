"""The review Codex saved as data, recorded in shadow beside the text it printed.

`codex review` asks the model for an answer in a fixed shape, prints it as text and saves
it as data in the session's file. Where the review gate watches, one step puts both in one
line of the job's log, so they can be compared later. Nothing acts on the line. Here the
step runs as shipped, on session files as CLI 0.158.0 writes them (0.177.4 was seen
writing the `item_completed` shape, with the same fields). Every expectation is written
out, never read from the workflow.
"""

import json
import os
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "codex-review.yml"
INSTALL = "Install the secret redactor"
HANDOFF = "Hand the verdict to the comment job"
STEP = "Record the review Codex saved beside its text (shadow)"
MARK = "codex saved-review record: "
SESSION = "01a2bb1f-1640-7743-bf40-662d7701b975"
OTHER = "01a2bb1f-1645-7ba0-80ba-d97f2d34005b"
# Workflow commands, split so that no log of this file holds one.
MASK, OLD_MASK = ":" + ":add-mask::0", "#" + "#[add-mask]0"


def steps():
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]["codex-review"]["steps"]


def step(name):
    (found,) = [s for s in steps() if s.get("name") == name]
    return found


def review(root, title="[P1] Stop retrying on a 4xx reply"):
    lines = {"start": 40, "end": 42}
    return {
        "findings": [
            {
                "title": title,
                "body": f"The loop in {root}/src/app.py never ends.\n\n## Why\nNo limit.",
                "confidence_score": 0.9,
                "priority": 1,
                "code_location": {
                    "absolute_file_path": f"{root}/src/app.py",
                    "line_range": lines,
                },
            }
        ],
        "overall_correctness": "patch is incorrect",
        "overall_explanation": "The retry never ends.",
        "overall_confidence_score": 0.9,
    }


# The two shapes CLI 0.158.0 saves a finished review in, by how the session keeps its
# history (codex-rs/rollout/src/policy.rs).
def completed(output):
    item = {"type": "ExitedReviewMode", "id": "x", "review_output": output}
    return {"type": "event_msg", "payload": {"type": "item_completed", "item": item}}


def exited(output):
    payload = {"type": "exited_review_mode", "review_output": output}
    return {"type": "event_msg", "payload": payload}


def text(root):
    return (
        "The retry never ends.\n\nFull review comments:\n\n"
        f"- [P1] Stop retrying on a 4xx reply — {root}/src/app.py:40-42\n"
        f"  The loop in {root}/src/app.py never ends.\n"
    )


def transcript(banner):
    """What the CLI logs as it runs: its banner, then its work, here another `codex review`."""
    top = (
        "OpenAI Codex v0.158.0\n--------\nworkdir: /work\nmodel: m\nprovider: openai\n"
    )
    top += "approval: never\nsandbox: danger-full-access\nreasoning effort: medium\n"
    top += f"reasoning summaries: none\n{banner}\n--------\n"
    return top + "exec\n" * 30 + f"session id: {OTHER}\n"


def run(tmp_path, files, asked=None, banner=f"session id: {SESSION}", unreadable=()):
    """(what the step printed, its record). `files`: a session's id to its lines."""
    runner, out, checkout = (tmp_path / n for n in ("runner", "out", "checkout"))
    day = runner / "codex-home" / "sessions" / "2026" / "12" / "31"
    for directory in (out, checkout) if files is None else (out, checkout, day):
        directory.mkdir(parents=True)
    root = checkout.resolve()
    (out / "codex.out").write_text(transcript(banner))
    (out / "codex.answer").write_text(text(root))
    # as the job hands it on, its last line added
    (out / "codex.verdict.full").write_text(text(".") + "\nVERDICT: REGRESSION\n")
    if asked is not None:
        (out / "codex.retry.answer").write_text(asked)
    for name, lines in (files or {}).items():
        written = [x if isinstance(x, str) else json.dumps(x) for x in lines(root)]
        path = day / f"rollout-2026-12-31T09-00-00-{name}.jsonl"
        path.write_text("\n".join(written) + "\n")
    for name in unreadable:
        (day / name).write_text("{}\n")
        (day / name).chmod(0)
    before = {p: p.stat().st_mtime_ns for p in tmp_path.rglob("*") if p.is_file()}
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(tmp_path),
        "RUNNER_TEMP": str(runner),
        "GITHUB_OUTPUT": str(tmp_path / "output"),
        "GITHUB_ENV": str(tmp_path / "env"),
        "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"),
        "CODEX_HOME": str(runner / "codex-home"),
        "PR": "8",
        "HEAD_SHA": "a" * 40,
    }
    runner.mkdir(exist_ok=True)
    for name in (INSTALL, STEP):
        script = step(name)["run"]
        assert "${{" not in script
        done = subprocess.run(
            ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c"]
            + [script.replace("/tmp/", f"{out}/")],
            cwd=checkout,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )
        assert done.returncode == 0, (name, done.stdout + done.stderr)
    # It leaves the review as it was, and hands nothing on.
    assert {p: p.stat().st_mtime_ns for p in before} == before
    assert not [n for n in ("output", "env", "summary") if (tmp_path / n).exists()]
    printed = done.stdout + done.stderr
    (line,) = printed.splitlines()
    assert line.startswith(MARK)
    return printed, json.loads(line.removeprefix(MARK))


def test_it_runs_last_only_where_the_gate_watches_with_no_token_and_can_fail_nothing():
    assert [s.get("name") for s in steps()][-2:] == [HANDOFF, STEP]
    shipped = step(STEP)
    assert (
        shipped["if"]
        == "steps.gate.outputs.should_run == 'true' && steps.gate_mode.outputs.mode == 'shadow'"
    )
    assert shipped["continue-on-error"] is True and shipped["timeout-minutes"] == 1
    assert set(shipped["env"]) == {"PR", "HEAD_SHA"}
    assert "id" not in shipped  # no output of its own to hand on


@pytest.mark.parametrize("shape", [completed, exited])
def test_the_record_holds_the_saved_review_whole_and_the_text(tmp_path, shape):
    """The last review saved in this run's session, with file names from the checkout."""
    quoted = json.dumps(exited(None))
    files = {
        SESSION: lambda root: [
            {"type": "session_meta", "payload": {}},
            {"type": "event_msg", "payload": "text"},
            '{"type":"event_msg","payload":{"type":"exited_review_mode"',
            shape({**review(root), "findings": []}),
            shape(review(root)),
            {"type": "response_item", "payload": exited(None)["payload"]},
            {
                "type": "event_msg",
                "payload": {
                    "type": "item_completed",
                    "item": {
                        "type": "CommandExecution",
                        "aggregated_output": quoted,
                        "review_output": None,
                    },
                },
            },
        ],
        # Codex ran another review while it reviewed
        OTHER: lambda root: [
            shape({**review(root), "overall_correctness": "patch is correct"})
        ],
    }
    _, record = run(tmp_path, files)
    assert record == {
        "schema": 1,
        "pr": 8,
        "head": "a" * 40,
        "asked": None,
        "last_line": "VERDICT: REGRESSION\n",
        "saved": review("."),
        "text": text("."),
    }


@pytest.mark.parametrize(
    "case",
    [
        {"files": None},
        {"files": {OTHER: lambda root: [completed(review(root))]}},
        {"files": {SESSION: lambda root: [{"type": "session_meta", "payload": {}}]}},
        # the last one did not finish
        {"files": {SESSION: lambda root: [completed(review(root)), completed(None)]}},
        {
            "files": {SESSION: lambda root: [completed(review(root))]},
            "banner": "session id: *",
        },
    ],
    ids=["no folder", "another session's", "none saved", "unfinished", "no id"],
)
def test_a_run_with_no_saved_review_is_recorded_too(tmp_path, case):
    _, record = run(tmp_path, **case)
    assert record["saved"] is None and record["text"] == text(".")


@pytest.mark.parametrize("asked", ["", "REVIEW INCOMPLETE\n", "VERDICT: CLEAN\n"])
def test_the_record_says_what_codex_answered_when_asked_again(tmp_path, asked):
    """Asked and failed is empty; not asked is null (above)."""
    files = {SESSION: lambda root: [completed(review(root))]}
    assert run(tmp_path, files, asked=asked)[1]["asked"] == asked


@pytest.mark.parametrize("shift", [0, 1, 2])
def test_a_long_review_keeps_every_character(tmp_path, shift):
    """jq 1.7 reads a raw line 4095 bytes at a time, and breaks a character on the edge."""
    title = "[P1] " + "x" * shift + "—" * 3000
    files = {
        SESSION: lambda root: [
            json.dumps(completed(review(root, title)), ensure_ascii=False)
        ]
    }
    assert run(tmp_path, files)[1]["saved"] == review(".", title)


def test_nothing_in_it_is_obeyed_or_leaks(tmp_path):
    """The saved review never went through the redactor, and a model that read the pull
    request wrote it. The model's shell could leave files in the folder too."""
    secret, word = "ghp_" + "a1B2" * 9, "a1B2" * 4
    title = f"Drop password={word}\nkept {secret}\n{MASK} {OLD_MASK}\r{MASK}"
    printed, record = run(
        tmp_path,
        {SESSION: lambda root: [completed(review(root, title))]},
        asked=f"{secret}\n{OLD_MASK}",
        unreadable=[f"rollout-{OLD_MASK}-{SESSION}.jsonl"],
    )
    said = record["saved"]["findings"][0]["title"]
    assert said.startswith("Drop password=") and "\nkept " in said
    assert secret not in printed and word not in printed
    assert "#" + "#[" not in printed
    assert (
        "\r" not in printed
    )  # one line, as run() checks, that opens with its own mark
