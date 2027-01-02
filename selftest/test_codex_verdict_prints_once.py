"""Each Codex review comment carries Codex's answer once, in repository paths.

Until December 2026 each Codex comment printed its review twice, one copy
after the other: all 125 that CLI 0.158.0 posted in a sample of the fleet's
recent pull requests, one from 2026-12-10 among them. Twelve
of them also held a log line between the copies:

    2026-12-10T20:22:44.598349Z ERROR codex_core::session: failed to record rollout items: thread ... not found

Codex 0.158.0 shows its whole run on stderr, its answer under a `codex`
heading included. When a turn completes and neither stream is a terminal, as
on a runner, it prints the answer once more on stdout as it shuts down
(codex-rs/exec/src/event_processor_with_human_output.rs,
should_print_final_message_to_stdout). The review step merged the two streams
with 2>&1 and cut the verdict after the last `codex` line, so both copies, and
any log line between them, went into the comment. The step now reads the
verdict from stdout alone. CODEX_0158 below behaves as 0.158.0 does on a
runner, and 0.177.4 prints the same way; the other stubs in selftest/ split
their output the same way.

Codex also names each file by its absolute path in the checkout
(/home/runner/work/<repo>/<repo>/config/claude-accounts.json:101-102).
The comment names it from the repository root, behind a ./ that keeps the
name looking like a file to the readers that classify findings.

Every expectation here is written out, never read from the workflow, and each
test runs the step as shipped.
"""

import os
import re
import subprocess
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "codex-review.yml"
REVIEW = "Run Codex adversarial review"
INSTALL = "Install the secret redactor"
NO_VERDICT = "(Codex produced no parseable verdict — see workflow logs)"

# What Codex answered on a fleet pull request (2026-12-10), cut short. {checkout} is the
# directory Codex ran in; the stub writes its own working directory there.
ANSWER = (
    "The roster mutations lack tests pinning their intended post-state.\n"
    "\n"
    "Review comment:\n"
    "\n"
    "- [P2] Pin the new roster assignments in a test — {checkout}/config/claude-accounts.json:101-102\n"
    "  No test asserts that dnsinspect owns the filing lane."
)
ROLLOUT_ERROR = (
    "2026-12-10T20:22:44.598349Z ERROR codex_core::session: failed to record "
    "rollout items: thread 01a2619e-fb39-72b1-9f16-f47a09f41d9e not found"
)

# Codex 0.158.0 on a runner: the banner, the prompt, each command and the
# answer under its `codex` heading go to stderr, then a log line, then the
# answer alone once more on stdout, which Codex prints only when its turn
# completes. ANSWER_STDOUT=no is a run whose events stopped before the turn
# ended: nothing on stdout, exit 0. CODEX_EXIT=1 is how a turn that failed or
# was interrupted exits.
CODEX_0158 = f"""#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "codex-cli 0.158.0"; exit 0; fi
for prompt; do :; done
answer=$(cat "$ANSWER_FILE")
answer=${{answer//'{{checkout}}'/$PWD}}
{{
  echo 'OpenAI Codex v0.158.0'
  echo '--------'
  echo "workdir: $PWD"
  echo "model: $CODEX_MODEL"
  echo 'reasoning effort: low'
  echo '--------'
  echo 'user'
  printf '%s\\n' "$prompt"
  echo 'exec'
  echo "/bin/bash -lc 'git diff origin/main...HEAD' in $PWD"
  echo ' succeeded in 12ms:'
  echo 'codex'
  printf '%s\\n' "$answer"
  echo '{ROLLOUT_ERROR}'
}} >&2
if [ "${{ANSWER_STDOUT:-yes}}" = yes ]; then printf '%s\\n' "$answer"; fi
exit "${{CODEX_EXIT:-0}}"
"""


def job():
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]["codex-review"]


def shipped(name):
    (step,) = [s for s in job()["steps"] if s.get("name") == name]
    run = step["run"]
    assert "${{" not in run, "the runner would substitute into this script"
    return run


def run_review(tmp_path, answer, answer_stdout="yes", codex_exit="0"):
    """Run the shipped review step against CODEX_0158 in a checkout.

    Returns (the finished step, the directory it wrote in place of /tmp, the
    checkout as the step's shell names it)."""
    checkout = tmp_path / "work" / "repo" / "repo"
    checkout.mkdir(parents=True)
    runner_temp = tmp_path / "runner_temp"
    runner_temp.mkdir()
    installed = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", shipped(INSTALL)],
        env={**os.environ, "RUNNER_TEMP": str(runner_temp)},
        capture_output=True,
        text=True,
    )
    assert installed.returncode == 0, installed.stdout + installed.stderr
    bindir = tmp_path / "bin"
    bindir.mkdir()
    stub = bindir / "codex"
    stub.write_text(CODEX_0158)
    stub.chmod(0o755)
    answer_file = tmp_path / "answer.txt"
    answer_file.write_text(answer)
    out = tmp_path / "out"
    out.mkdir()
    summary = tmp_path / "summary.md"
    summary.write_text("")
    # The shipped step writes /tmp/...; each test gets its own.
    script = shipped(REVIEW).replace("/tmp/", f"{out}/")
    proc = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
        cwd=checkout,
        env={
            "PATH": f"{bindir}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(tmp_path),
            "RUNNER_TEMP": str(runner_temp),
            "GITHUB_STEP_SUMMARY": str(summary),
            "CODEX_MODEL": job()["env"]["CODEX_MODEL"],
            "BASE_REF": "main",
            "PR_TITLE": "Move the filing lane",
            "GIT_ATTR_SOURCE": "0" * 40,
            "ANSWER_FILE": str(answer_file),
            "ANSWER_STDOUT": answer_stdout,
            "CODEX_EXIT": codex_exit,
        },
        capture_output=True,
        text=True,
    )
    # With no PWD handed down, bash takes the directory from getcwd(), as the
    # stub's own $PWD does: the physical path.
    return proc, out, os.path.realpath(checkout)


def review(tmp_path, answer, answer_stdout="yes"):
    """Returns (verdict file, codex.out, the step's log, the checkout)."""
    proc, out, checkout = run_review(tmp_path, answer, answer_stdout)
    log = proc.stdout + proc.stderr
    assert proc.returncode == 0, log
    return (
        (out / "codex.verdict.full").read_text(),
        (out / "codex.out").read_text(),
        log,
        checkout,
    )


def test_the_verdict_is_the_answer_once_with_repository_paths(tmp_path):
    verdict, _, _, _ = review(tmp_path, ANSWER)
    assert verdict == (
        "The roster mutations lack tests pinning their intended post-state.\n"
        "\n"
        "Review comment:\n"
        "\n"
        "- [P2] Pin the new roster assignments in a test — ./config/claude-accounts.json:101-102\n"
        "  No test asserts that dnsinspect owns the filing lane.\n"
    ), verdict


def test_a_log_line_codex_writes_after_its_answer_stays_in_the_log(tmp_path):
    verdict, stream, log, _ = review(tmp_path, ANSWER)
    assert "codex_core::session" not in verdict, verdict
    # The run itself still shows everything Codex said, the answer once.
    assert ROLLOUT_ERROR in stream and ROLLOUT_ERROR in log
    first = "The roster mutations lack tests pinning their intended post-state."
    assert stream.count(first) == 1, stream
    assert log.count(first) == 1, log


def test_only_the_checkout_prefix_is_cut(tmp_path):
    answer = (
        "- [P1] Guard the lookup — {checkout}/src/lookup.py:7\n"
        "  {checkout}2/notes.txt, /etc/hosts and https://github.com/o/r/pull/1 stay as written,\n"
        "  as does {checkout} with no file after it."
    )
    verdict, _, _, checkout = review(tmp_path, answer)
    assert verdict == (
        "- [P1] Guard the lookup — ./src/lookup.py:7\n"
        f"  {checkout}2/notes.txt, /etc/hosts and https://github.com/o/r/pull/1 stay as written,\n"
        f"  as does {checkout} with no file after it.\n"
    ), verdict


def test_a_root_file_named_without_a_line_still_reads_as_a_file(tmp_path):
    # The automerge findings gate reads a `regression:` line as a finding only
    # when its target looks like a file: a slash, an extension or a line
    # number. Codex's absolute path always had the slash; `Dockerfile` alone,
    # with no line number, has none of the three (Codex pre-review, round 1).
    verdict, _, _, _ = review(
        tmp_path, "regression: {checkout}/Dockerfile - the base image is stale"
    )
    gate = (ROOT / ".github" / "scripts" / "unaddressed-findings.sh").read_text()
    marker = re.search(r"^_REGRESSION_MARKER='([^']*)'$", gate, re.M).group(1)
    found = subprocess.run(
        [
            "jq",
            "-n",
            "--arg",
            "re",
            marker,
            "--arg",
            "s",
            verdict,
            '$s | test($re; "i")',
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=True,
    )
    assert found.stdout.strip() == "true", verdict
    assert verdict == "regression: ./Dockerfile - the base image is stale\n", verdict


def test_a_turn_that_ends_without_an_answer_has_no_verdict(tmp_path):
    # A run whose events stop before its turn ends: stdout is empty and Codex
    # exits 0, while stderr still shows what it last said under a `codex`
    # heading. That message is not a verdict: read as one, it has no findings
    # and passes as clean.
    verdict, stream, _, _ = review(
        tmp_path, "I'll start by reading the diff.", answer_stdout="no"
    )
    assert "I'll start by reading the diff." in stream
    assert verdict == NO_VERDICT + "\n", verdict


def test_a_codex_run_that_fails_leaves_no_verdict(tmp_path):
    # A turn that fails or is interrupted exits 1. Even with an answer on
    # stdout, the step fails before it writes the verdict that the comment
    # and the gate read.
    proc, out, _ = run_review(tmp_path, ANSWER, codex_exit="1")
    assert proc.returncode != 0, proc.stdout + proc.stderr
    assert not (out / "codex.verdict.full").exists()
