"""A Codex review that leaves out its VERDICT: line is asked for it once more.

The review gate takes a Codex review only when its answer ends in the
`VERDICT: CLEAN` or `VERDICT: REGRESSION` line the prompt asks for; any other
answer is a lane error. With CLI 0.158.0 almost no answer ends in it: `codex
review` has the model reply in a fixed shape and prints the model's
explanation, then its findings (codex-rs/protocol/src/review_format.rs,
render_review_output_text), so a verdict line the model writes into its
explanation prints above the findings. Measured with CLI 0.158.0 and gpt-5.6-sol
on 2026-12-16: the answer below came back with `VERDICT: REGRESSION` at the end
of its first line, and `codex exec resume <session id> <question>` in the same
session answered the one line on stdout, the review's banner naming the
session.

So the Codex job asks once more, only where the comment job would read a clean
or a regression verdict without the line, and only with a review gate mode. It
adds the answer to the verdict only when the answer is exactly that one line.

Every expectation here is written out, never read from the workflow, and each
test runs the steps as shipped against a stand-in for CLI 0.158.0;
0.177.4, run on a stand-in API, resumed the session the same way.
"""

import json
import os
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "codex-review.yml"
SCRIPTS = ROOT / ".github" / "scripts"
INSTALL = "Install the secret redactor"
REVIEW = "Run Codex adversarial review"
RETRY = "Ask Codex once more for the review gate's verdict line"
HANDOFF = "Hand the verdict to the comment job"
PINNED_MODEL = "gpt-6.2-sol"
SESSION = "01a27e3d-02d3-7f02-83d4-2e7e6f9cfbe5"
NO_VERDICT = "(Codex produced no parseable verdict — see workflow logs)"

# The question, as Codex receives it.
QUESTION = (
    "Your review above does not end with the verdict line it was asked for. "
    "Do not run any command and do not review again. Reply with exactly one of "
    "these three lines and nothing else:\n"
    "VERDICT: REGRESSION\n"
    "VERDICT: CLEAN\n"
    "REVIEW INCOMPLETE\n"
    "Reply REVIEW INCOMPLETE if the review above did not read the whole change, "
    "for example because a diff, file or command it needed failed or was cut "
    "short. Otherwise reply VERDICT: REGRESSION if it reports any regression or "
    "other problem not marked [P3], and VERDICT: CLEAN if it reports none, or "
    "only [P3] items. A remark that a test is missing, or that no test covers "
    "something, is no problem for this line when that is all it says; one that "
    "also tells of something that goes wrong, or of a test removed, skipped or "
    "weakened while its code stays, counts like any other problem, listed or not."
)

# What the pinned CLI printed for a test repository's change (2026-12-16), cut
# short, its paths already as the review step writes them (from the repository
# root, behind ./): selftest/test_codex_verdict_prints_once.py tests that cut.
FINDINGS = (
    "The existing clamp test fails, and the changes introduce contract drift "
    "and an untested cache mutation. VERDICT: REGRESSION\n"
    "\n"
    "Full review comments:\n"
    "\n"
    "- [P1] Restore correct clamp bounds — ./calc.py:16-16\n"
    "  `test_clamp` expects `clamp(5, 0, 3) == 3`, but this expression returns `0`.\n"
    "\n"
    "- [P2] Add coverage for the cache mutation — ./calc.py:16-16\n"
    "  No test asserts that a miss populates `_cache`."
)
FINDINGS_VERDICT = FINDINGS + "\n"
CLEAN = "No regressions found in test coverage, state mutations or contract drift."
# A review that did not read the change; without the line, a lane error.
UNREAD = "I could not inspect the changes: git diff against the base failed."

# CLI 0.158.0 on a runner, as selftest/test_codex_verdict_prints_once.py stands
# in for it: `review` prints its banner (with the session id), the prompt and
# the answer on stderr, then the answer alone on stdout. `exec resume` records
# its arguments, then does the same with its own answer. NO_SESSION=yes leaves
# the id out of the review's banner; RETRY_MODEL, RETRY_EXIT and
# RETRY_STDOUT=no change the second call.
CODEX_0158 = r"""#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "codex-cli 0.158.0"; exit 0; fi
for prompt; do :; done
if [ "$1" = "exec" ] && [ "$2" = "resume" ]; then
  printf '%s\0' "$@" > "$RESUME_ARGS"
  answer=$(cat "$RETRY_FILE")
  {
    echo 'OpenAI Codex v0.158.0'
    echo '--------'
    echo "workdir: $PWD"
    if [ "${RETRY_MODEL-unset}" != none ]; then echo "model: ${RETRY_MODEL:-$CODEX_MODEL}"; fi
    echo 'sandbox: read-only'
    echo "session id: @SESSION@"
    echo '--------'
    echo 'user'
    printf '%s\n' "$prompt"
    echo 'codex'
    printf '%s\n' "$answer"
    echo "${RETRY_TRANSCRIPT:-}"
    echo 'tokens used'
  } >&2
  if [ "${RETRY_STDOUT:-yes}" = yes ]; then printf '%s\n' "$answer"; fi
  exit "${RETRY_EXIT:-0}"
fi
answer=$(cat "$ANSWER_FILE")
{
  echo 'OpenAI Codex v0.158.0'
  echo '--------'
  echo "workdir: $PWD"
  echo "model: $CODEX_MODEL"
  echo 'reasoning effort: low'
  if [ "${NO_SESSION:-no}" != yes ]; then echo "session id: @SESSION@"; fi
  echo '--------'
  echo 'user'
  printf '%s\n' "$prompt"
  echo 'codex'
  printf '%s\n' "$answer"
} >&2
printf '%s\n' "$answer"
""".replace("@SESSION@", SESSION)


def job():
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]["codex-review"]


def step(name):
    (found,) = [s for s in job()["steps"] if s.get("name") == name]
    return found


def shipped(name):
    run = step(name)["run"]
    assert "${{" not in run, "the runner would substitute into this script"
    return run


class Run:
    def __init__(self, tmp_path, answer, retry, **env):
        self.tmp = tmp_path
        self.checkout = tmp_path / "work" / "repo" / "repo"
        self.checkout.mkdir(parents=True)
        self.runner_temp = tmp_path / "runner_temp"
        self.runner_temp.mkdir()
        self.out = tmp_path / "out"
        self.out.mkdir()
        bindir = tmp_path / "bin"
        bindir.mkdir()
        stub = bindir / "codex"
        stub.write_text(CODEX_0158)
        stub.chmod(0o755)
        (tmp_path / "answer.txt").write_text(answer)
        (tmp_path / "retry.txt").write_text(retry)
        self.args = tmp_path / "resume-args"
        self.summary = tmp_path / "summary.md"
        self.summary.write_text("")
        self.env = {
            "PATH": f"{bindir}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(tmp_path),
            "RUNNER_TEMP": str(self.runner_temp),
            "GITHUB_STEP_SUMMARY": str(self.summary),
            "CODEX_MODEL": job()["env"]["CODEX_MODEL"],
            "CODEX_SCRIPTS": str(SCRIPTS),
            "BASE_REF": "main",
            "PR_TITLE": "Cache clamp",
            "GIT_ATTR_SOURCE": "0" * 40,
            "ANSWER_FILE": str(tmp_path / "answer.txt"),
            "RETRY_FILE": str(tmp_path / "retry.txt"),
            "RESUME_ARGS": str(self.args),
            **env,
        }

    def run(self, name):
        # The shipped steps write /tmp/...; each test gets its own.
        script = shipped(name).replace("/tmp/", f"{self.out}/")
        return subprocess.run(
            ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
            cwd=self.checkout,
            env=self.env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )

    def steps(self):
        """Runs the review, then the question; returns the question's run."""
        for name in (INSTALL, REVIEW):
            done = self.run(name)
            assert done.returncode == 0, done.stdout + done.stderr
        self.before = self.verdict()
        # Each step has a summary of its own: keep only the question's.
        self.summary.write_text("")
        return self.run(RETRY)

    def verdict(self):
        return (self.out / "codex.verdict.full").read_text()

    def asked(self):
        """The arguments of `codex exec resume`, or None when it never ran."""
        if not self.args.exists():
            return None
        return self.args.read_bytes().decode().split("\0")[:-1]


def reading(verdict_file):
    """How the comment job and the gate read a verdict: codex-verdict.mjs's
    state and trailer, and review-gate-core.mjs's hasVerdictTrailer."""
    out = verdict_file.parent / "evaluate.out"
    out.write_text("")
    subprocess.run(
        ["node", str(SCRIPTS / "codex-verdict.mjs")],
        env={
            **os.environ,
            "VERDICT_FILE": str(verdict_file),
            "GITHUB_OUTPUT": str(out),
        },
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=True,
    )
    fields = dict(line.split("=", 1) for line in out.read_text().splitlines())
    gate = subprocess.run(
        [
            "node",
            "--input-type=module",
            "-e",
            "import { readFileSync } from 'node:fs';"
            f"import {{ hasVerdictTrailer }} from {json.dumps((SCRIPTS / 'review-gate-core.mjs').as_uri())};"
            "process.stdout.write(String(hasVerdictTrailer(readFileSync(process.argv[1], 'utf8'))));",
            str(verdict_file),
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=True,
    )
    return fields["verdict_state"], fields["trailer"], gate.stdout


def test_the_step_runs_after_the_review_only_with_a_gate_mode():
    names = [s.get("name") for s in job()["steps"]]
    at = names.index(RETRY)
    assert names[at - 1 : at + 2] == [REVIEW, RETRY, HANDOFF]
    s = step(RETRY)
    assert (
        s["if"]
        == "steps.gate.outputs.should_run == 'true' && steps.gate_mode.outputs.mode != ''"
    )
    assert s["continue-on-error"] is True
    assert s["timeout-minutes"] == 5
    # No secret, no token (the login is already in CODEX_HOME): only the base's
    # attributes for any git command Codex runs, as in the review step.
    assert s["env"] == {"GIT_ATTR_SOURCE": "${{ github.event.pull_request.base.sha }}"}


def test_a_review_the_gate_reads_blocking_findings_in_gets_regression_unasked(
    tmp_path,
):
    # [P1] and [P2] items: Codex reported them whatever the last line says, so
    # the line is REGRESSION, and Codex's answer (CLEAN here) is never asked.
    r = Run(tmp_path, FINDINGS, "VERDICT: CLEAN")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.before == FINDINGS_VERDICT
    assert r.asked() is None
    assert r.verdict() == FINDINGS_VERDICT + "\nVERDICT: REGRESSION\n"
    assert reading(r.out / "codex.verdict.full") == ("regression", "regression", "true")
    assert "(the comment job: clean; the gate: 2 finding(s))" in done.stdout
    assert r.summary.read_text() == (
        "- Verdict line: added without asking, as the review already reads as a "
        "regression: `VERDICT: REGRESSION`\n"
    )


@pytest.mark.parametrize(
    "review",
    [
        # Codex's verdict in its explanation, beside a [P3] item only: the gate
        # reads that VERDICT: REGRESSION as a blocking finding, so a CLEAN line
        # would only contradict the review.
        "Only a naming nit. VERDICT: REGRESSION\n\nFull review comments:\n\n"
        "- [P3] Rename the helper — ./calc.py:3-3\n  A clearer name would help.",
        "regression: ./app.py:3 - the retry never stops",
    ],
)
def test_a_review_with_a_regression_marker_gets_no_clean_line(tmp_path, review):
    r = Run(tmp_path, review, "VERDICT: CLEAN")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is None
    assert r.verdict() == review + "\n\nVERDICT: REGRESSION\n"
    assert reading(r.out / "codex.verdict.full") == ("regression", "regression", "true")


def test_a_review_the_gate_reads_nothing_blocking_in_is_asked_about(tmp_path):
    r = Run(tmp_path, CLEAN, "VERDICT: REGRESSION")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.before == CLEAN + "\n"
    assert r.verdict() == CLEAN + "\n\nVERDICT: REGRESSION\n"
    assert r.asked() == [
        "exec",
        "resume",
        "-c",
        f"model={PINNED_MODEL}",
        "-c",
        "model_reasoning_effort=medium",
        "-c",
        "sandbox_mode=read-only",
        SESSION,
        QUESTION,
    ]
    assert reading(r.out / "codex.verdict.full") == ("regression", "regression", "true")
    assert "it answered VERDICT: REGRESSION" in done.stdout
    assert (
        r.summary.read_text()
        == "- Verdict line: asked once more in the same session: `VERDICT: REGRESSION`\n"
    )


def test_before_the_question_the_gate_reads_no_review(tmp_path):
    # The control for the test above: the same answer, as the review step
    # leaves it, is the lane-error case the question is for (a clean or a
    # regression state with no trailer; codex-verdict.mjs counts `regression:`
    # lines and the trailer, not [Pn] items, which the gate reads itself).
    r = Run(tmp_path, FINDINGS, "VERDICT: REGRESSION")
    for name in (INSTALL, REVIEW):
        assert r.run(name).returncode == 0
    assert reading(r.out / "codex.verdict.full") == ("clean", "", "false")


def test_a_clean_answer_gets_its_clean_line(tmp_path):
    r = Run(tmp_path, CLEAN, "VERDICT: CLEAN")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.verdict() == CLEAN + "\n\nVERDICT: CLEAN\n"
    assert reading(r.out / "codex.verdict.full") == ("clean", "clean", "true")


@pytest.mark.parametrize(
    "answer, word",
    [
        ("**VERDICT: regression.**", "REGRESSION"),
        ("`VERDICT: CLEAN`", "CLEAN"),
        ("\n  verdict:clean  \n\n", "CLEAN"),
        ("VERDICT: REGRESSION\r", "REGRESSION"),
    ],
)
def test_the_line_is_read_as_the_gate_reads_a_trailer_and_added_in_one_spelling(
    tmp_path, answer, word
):
    r = Run(tmp_path, CLEAN, answer)
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.verdict() == f"{CLEAN}\n\nVERDICT: {word}\n"


@pytest.mark.parametrize(
    "answer",
    [
        "VERDICT: CLEAN\nNo findings to report.",
        "No findings to report.\nVERDICT: CLEAN",
        "VERDICT: CLEAN\nVERDICT: REGRESSION",
        "Sure. VERDICT: CLEAN",
        "The verdict is CLEAN.",
        "VERDICT: MAYBE",
        "VERDICT: CLEAN VERDICT: REGRESSION",
        "REVIEW INCOMPLETE\nVERDICT: CLEAN",
        "REVIEW COMPLETE",
        "",
        "Review was interrupted. Please re-run /review and wait for it to complete.",
    ],
)
def test_any_other_answer_leaves_the_verdict_as_it_was(tmp_path, answer):
    r = Run(tmp_path, CLEAN, answer)
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is not None
    assert r.verdict() == r.before == CLEAN + "\n"
    assert "Codex answered something other than one VERDICT: line" in done.stdout
    assert r.summary.read_text() == ""


@pytest.mark.parametrize(
    "answer",
    ["REVIEW INCOMPLETE", "**review incomplete.**", "  `Review  Incomplete`\n"],
)
def test_a_review_that_did_not_read_the_change_stays_a_lane_error(tmp_path, answer):
    # The question's third answer: a review that never read the change must
    # not turn into a clean one because the question had only two answers.
    r = Run(tmp_path, UNREAD, answer)
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is not None
    assert r.verdict() == r.before == UNREAD + "\n"
    assert reading(r.out / "codex.verdict.full") == ("clean", "", "false")
    assert "Codex says its review did not read the whole change" in done.stdout
    assert r.summary.read_text() == ""


def test_a_question_that_fails_leaves_the_verdict_as_it_was(tmp_path):
    r = Run(tmp_path, CLEAN, "VERDICT: REGRESSION", RETRY_EXIT="1")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is not None
    assert r.verdict() == CLEAN + "\n"
    assert "asking Codex again for its VERDICT: line failed" in done.stdout


def test_an_answer_from_another_model_is_not_used(tmp_path):
    r = Run(tmp_path, CLEAN, "VERDICT: REGRESSION", RETRY_MODEL="gpt-6-astra")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.verdict() == CLEAN + "\n"
    assert "Codex ran gpt-6-astra, not the pinned gpt-6.2-sol" in done.stdout


@pytest.mark.parametrize("model", ["GPT-6.2-Sol", "none"])
def test_the_pin_is_read_as_the_review_step_reads_it(tmp_path, model):
    # Case folded; a banner with no model only warns, as in the review step.
    r = Run(tmp_path, CLEAN, "VERDICT: REGRESSION", RETRY_MODEL=model)
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.verdict() == CLEAN + "\n\nVERDICT: REGRESSION\n"
    assert ("did not report its model" in done.stdout) == (model == "none")


def test_with_no_session_id_nothing_is_asked(tmp_path):
    r = Run(tmp_path, CLEAN, "VERDICT: REGRESSION", NO_SESSION="yes")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is None
    assert r.verdict() == CLEAN + "\n"
    assert "names no session to ask again" in done.stdout


def test_a_blocking_review_needs_no_session_for_its_line(tmp_path):
    r = Run(tmp_path, FINDINGS, "VERDICT: CLEAN", NO_SESSION="yes")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is None
    assert r.verdict() == FINDINGS_VERDICT + "\nVERDICT: REGRESSION\n"


@pytest.mark.parametrize(
    "answer",
    [
        # It ends in the line already.
        CLEAN + "\nVERDICT: CLEAN",
        "- [P1] Guard the lookup — ./src/lookup.py:7\n  It can be null.\n\n**VERDICT: REGRESSION**",
        # A review that never happened: nothing on stdout, or Codex's text in
        # place of a review, which the comment job reads as no verdict.
        "",
        "Review was interrupted. Please re-run /review and wait for it to complete.",
        "Reviewer failed to output a response.",
    ],
)
def test_nothing_is_asked_where_the_gate_reads_a_verdict_or_no_review_happened(
    tmp_path, answer
):
    r = Run(tmp_path, answer, "VERDICT: CLEAN")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is None
    assert r.verdict() == r.before
    assert "Nothing to ask" in done.stdout


def test_the_second_transcript_goes_through_the_redactor(tmp_path):
    # AWS's own example key id, in what Codex prints while it answers.
    r = Run(
        tmp_path,
        CLEAN,
        "VERDICT: REGRESSION",
        RETRY_TRANSCRIPT="exec: AKIAIOSFODNN7EXAMPLE",
    )
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert "AKIAIOSFODNN7EXAMPLE" not in done.stdout + done.stderr
    assert "AKIAIOSFODNN7EXAMPLE" not in (r.out / "codex.retry.out").read_text()
    assert "[REDACTED aws-access-key-id]" in done.stdout


def big(n):
    """A review of n bytes, with nothing the gate reads as blocking."""
    line = "No regressions on the three axes. " * 3 + "\n"
    text = line * (n // len(line))
    return text + "x" * (n - len(text))


@pytest.mark.parametrize("size, added", [(359_980, True), (359_990, False)])
def test_the_line_is_added_only_while_the_verdict_fits_the_handoff(
    tmp_path, size, added
):
    # The hand-off carries at most 480000 base64 characters, 360,000 bytes of
    # verdict: a line that crosses that would lose the whole review.
    r = Run(tmp_path, CLEAN, "VERDICT: CLEAN")
    for name in (INSTALL, REVIEW):
        assert r.run(name).returncode == 0
    before = big(size) + "\n"
    (r.out / "codex.verdict.full").write_text(before)
    done = r.run(RETRY)
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is not None
    expected = before + "\nVERDICT: CLEAN\n" if added else before
    assert r.verdict() == expected
    assert ("too large to hand to the comment job" in done.stdout) == (not added)


def test_the_limit_is_the_handoffs():
    assert "-gt 480000 ]" in shipped(HANDOFF)
    assert '[ "$((chars))" -gt 480000 ]' in shipped(RETRY)


def gate_blocking(text):
    """How many blocking findings the gate reads in a review."""
    done = subprocess.run(
        [
            "node",
            "--input-type=module",
            "-e",
            f"import * as core from {json.dumps((SCRIPTS / 'review-gate-core.mjs').as_uri())};"
            "process.stdout.write(String(core.codexBlocking(core.parseCodexItems(process.argv[1]))));",
            text,
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=True,
    )
    return int(done.stdout)


def test_a_review_only_the_comment_job_reads_as_a_regression_gets_no_clean_line(
    tmp_path,
):
    # A marker mid-line: codex-verdict.mjs reads a regression, the gate's own
    # parser nothing. A CLEAN answer would have let the gate pass it.
    review = "One regression: ./app.py:3 - the retry never stops"
    assert gate_blocking(review) == 0
    r = Run(tmp_path, review, "VERDICT: CLEAN")
    for name in (INSTALL, REVIEW):
        assert r.run(name).returncode == 0
    assert reading(r.out / "codex.verdict.full") == ("regression", "", "false")
    done = r.run(RETRY)
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is None
    assert r.verdict() == review + "\n\nVERDICT: REGRESSION\n"
    assert reading(r.out / "codex.verdict.full") == ("regression", "regression", "true")


@pytest.mark.parametrize(
    "summary, blocks",
    [
        ("The retry loop is new.", 0),
        # The gate holds a problem told like this, with the verdict or without it.
        ("I found one regression: the retry loop never stops.", 1),
    ],
)
def test_a_review_of_test_requests_gets_the_regression_line_without_asking(
    tmp_path, summary, blocks
):
    # The gate holds nothing for them, but Codex did report them: a CLEAN line would
    # contradict the review, and asking would be a paid call for an answer already known.
    review = (
        f"{summary}\n\nReview comment:\n\n"
        "- [P2] Add a test for the retry loop — ./app.py:3-9\n  Nothing tests it."
    )
    assert gate_blocking(review) == blocks
    r = Run(tmp_path, review, "VERDICT: CLEAN")
    done = r.steps()
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is None
    assert r.verdict() == review + "\n\nVERDICT: REGRESSION\n"
    assert gate_blocking(r.verdict()) == blocks


@pytest.mark.parametrize(
    "tool, shim",
    [
        # a copy that stops partway, and a count that fails after printing one
        ("cp", 'head -c 10 "$1" > "$2"; exit 1'),
        ("base64", "cat > /dev/null; echo QUJD; exit 1"),
    ],
)
def test_a_failed_write_never_replaces_the_verdict(tmp_path, tool, shim):
    r = Run(tmp_path, CLEAN, "VERDICT: CLEAN")
    for name in (INSTALL, REVIEW):
        assert r.run(name).returncode == 0
    before = r.verdict()
    fake = r.tmp / "bin" / tool
    fake.write_text(f"#!/bin/bash\n{shim}\n")
    fake.chmod(0o755)
    done = r.run(RETRY)
    assert done.returncode == 0, done.stdout + done.stderr
    assert r.asked() is not None
    assert r.verdict() == before
    assert not (r.out / "codex.verdict.full.new").exists()
    assert "could not write the verdict with its VERDICT: line" in done.stdout
