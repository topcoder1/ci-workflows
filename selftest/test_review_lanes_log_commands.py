"""No text from a pull request, a model or a tool runs as a workflow command.

GitHub's runner reads every line a step prints, on stdout and stderr alike,
and obeys a workflow command in it, whoever wrote the line. On 2026-12-24 the
diff of a fleet pull request held the legacy masking command in a test.
codex-review.yml printed Codex's transcript, that diff included, as it came;
the runner masked every "0" from then on, withheld the outputs that hand the
verdict to the comment job, and the review was lost. A pull request could do
that on purpose, or set an output of the step that printed it.

The runner reads a command in two forms (actions/runner, ActionCommand.cs):

- two colons, the name, two colons: at the start of a line, once the runner
  has trimmed the whitespace before it, so indenting a line does not help;
- two hashes, an opening bracket, the name, a closing bracket: anywhere in a
  line.

A carriage return ends a line there as a line feed does. The review workflows
break both: a line gets `    | ` in front, or our own words, and the hashes
lose their bracket (`#?[`).

`obeyed` below is that reading, and each test runs a step or script as
shipped on text that holds commands, then checks which ones the runner would
obey: the step's own, and nothing else. Every command here is put together
from two pieces, never written whole, because a review of this file prints it
into a log; for the same reason a failed test shows the commands it found,
never the log it found them in.
"""

import base64
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

from selftest.test_codex_review_base_project_config import Checkout as CodexCheckout
from selftest.test_review_lanes_secret_redaction import failed_inline_comment
from selftest.test_review_lanes_secret_redaction import install as install_redactor
from selftest.test_review_lanes_submodule_ignore import (
    SUBMODULE_LANES,
    bumped_pointer_named,
)
from selftest.test_review_lanes_submodule_ignore import git, git_environment
from selftest.test_review_lanes_submodule_ignore import run_step as run_submodule_step

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
SCRIPTS = ROOT / ".github" / "scripts"

# The two prefixes, each from two pieces.
COLONS = ":" + ":"
HASHES = "#" + "#["


def command(name, data=""):
    """A workflow command in the runner's current form."""
    return f"{COLONS}{name}{COLONS}{data}"


def legacy(name, data=""):
    """The same in its old form, which the runner still obeys."""
    return f"{HASHES}{name}]{data}"


# ---------------------------------------------------------------------------
# What the runner makes of a log.

# The commands the runner registers (ActionCommandManager.cs and its
# extensions), plus the one that turns the others off.
REGISTERED = {
    "add-mask",
    "add-matcher",
    "add-path",
    "debug",
    "echo",
    "endgroup",
    "error",
    "group",
    "internal-set-repo-path",
    "notice",
    "remove-matcher",
    "save-state",
    "set-env",
    "set-output",
    "stop-commands",
    "warning",
}


def parse(line, registered):
    """The command the runner reads in one line, as (name, data), or None."""
    text = line.lstrip()
    if text.startswith(COLONS):
        end = text.find(COLONS, len(COLONS))
        if end >= 0:
            name = text[len(COLONS) : end].split(" ", 1)[0].lower()
            if name in registered:
                return name, text[end + len(COLONS) :]
    start = line.find(HASHES)
    if start >= 0:
        end = line.find("]", start)
        if end >= 0:
            name = line[start + len(HASHES) : end].split(" ", 1)[0].lower()
            if name in registered:
                return name, line[end + 1 :]
    return None


def obeyed(log):
    """The commands the runner obeys in a step's log, in order."""
    text = log.decode("utf-8", "replace") if isinstance(log, bytes) else log
    registered = set(REGISTERED)
    token = None
    found = []
    for line in re.split(r"\r\n|\r|\n", text):
        read = parse(line, registered)
        if read is None or (token is not None and read[0] != token):
            continue
        if token is not None:
            registered.discard(token)
            token = None
            continue
        found.append(read)
        if read[0] == "stop-commands":
            token = read[1].lower()
            registered.add(token)
    return found


def names(log):
    return [name for name, _ in obeyed(log)]


def test_the_runners_reading():
    """`obeyed` against the runner's own rules, each expectation written out."""
    cases = {
        command("add-mask", "x"): ["add-mask"],
        " \t " + command("add-mask", "x"): ["add-mask"],
        "text " + command("add-mask", "x"): [],
        "    | " + command("add-mask", "x"): [],
        "text\r" + command("add-mask", "x"): ["add-mask"],
        legacy("add-mask", "x"): ["add-mask"],
        "    | text " + legacy("add-mask", "x"): ["add-mask"],
        "text #?[add-mask]x": [],
        command("set-output name=a", "b"): ["set-output"],
        legacy("set-output name=a", "b"): ["set-output"],
        command("no-such-command", "x"): [],
        # Our own annotation is read whole: nothing inside it runs.
        command("error", "quoted: " + legacy("add-mask", "x")): ["error"],
        # Stopped until the token comes back.
        "\n".join(
            [
                command("stop-commands", "tok"),
                command("add-mask", "x"),
                legacy("add-mask", "x"),
                command("tok"),
                command("notice", "y"),
            ]
        ): ["stop-commands", "notice"],
    }
    for number, (log, expected) in enumerate(cases.items()):
        assert names(log) == expected, f"case {number}"


# ---------------------------------------------------------------------------
# Running a step as shipped.

EXPRESSION = re.compile(r"\$\{\{\s*(.*?)\s*\}\}")


def shipped_step(workflow, job, name):
    document = yaml.safe_load((WORKFLOWS / workflow).read_text())
    (step,) = [s for s in document["jobs"][job]["steps"] if s.get("name") == name]
    assert "${{" not in step["run"], "the runner would substitute into this script"
    return step


def run_step(step, cwd, values, environment, script=None):
    """Run a step's script as the runner does, with its log in one stream."""

    def evaluate(match):
        assert match.group(1) in values, f"no fixture value for {match.group(0)}"
        return values[match.group(1)]

    env = {k: EXPRESSION.sub(evaluate, str(v)) for k, v in step.get("env", {}).items()}
    proc = subprocess.run(
        [
            "bash",
            "--noprofile",
            "--norc",
            "-eo",
            "pipefail",
            "-c",
            script or step["run"],
        ],
        cwd=cwd,
        env={**git_environment(), **env, **environment},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    return proc.returncode, proc.stdout


def executable(path, text):
    path.parent.mkdir(exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)
    return path


# ---------------------------------------------------------------------------
# Codex's transcript, in both steps that run Codex.

MARK = "from-the-pull-request"
# What a diff can put in the transcript: each form where the runner reads it,
# an attempt to turn the step's own commands off, and one to set its outputs.
HOSTILE_LINES = [
    command("add-mask", MARK),
    " \t" + command("add-mask", MARK),
    "+    text = " + legacy("add-mask", MARK),
    "progress\r" + command("add-mask", MARK),
    "progress\r" + legacy("add-mask", MARK),
    command("set-output name=verdict", MARK),
    legacy("set-output name=verdict", MARK),
    command("stop-commands", MARK),
]
SESSION = "01a27e3d-02d3-7f02-83d4-2e7e6f9cfbe5"
MODEL = "gpt-5.6-sol"

# CLI 0.158.0 on a runner: its transcript goes to stderr, its answer alone to
# stdout (selftest/test_codex_verdict_prints_once.py). WAIT_FOR names a file it
# waits for halfway through the transcript.
CODEX = f"""#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "codex-cli 0.158.0"; exit 0; fi
{{
  echo 'OpenAI Codex v0.158.0'
  echo '--------'
  echo "model: $RAN_MODEL"
  echo 'session id: {SESSION}'
  echo '--------'
  cat "$TRANSCRIPT"
  if [ -n "${{WAIT_FOR:-}}" ]; then
    n=0
    while [ ! -e "$WAIT_FOR" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
    if [ -e "$WAIT_FOR" ]; then echo 'the first half was read'; fi
  fi
  echo 'tokens used'
}} >&2
if [ "$CODEX_EXIT" = 0 ]; then printf '%s\\n' "$ANSWER"; fi
exit "$CODEX_EXIT"
"""

REVIEW = "Run Codex adversarial review"
RETRY = "Ask Codex once more for the review gate's verdict line"
# (step, the transcript file the step keeps)
CODEX_STEPS = {REVIEW: "codex.out", RETRY: "codex.retry.out"}


class CodexJob:
    """The model job up to the step under test, /tmp moved into `out`."""

    def __init__(self, tmp_path, name, codex_exit="0", ran_model=MODEL, **environment):
        self.checkout = tmp_path / "checkout"
        self.checkout.mkdir()
        self.out = tmp_path / "out"
        self.out.mkdir()
        self.log_file = self.out / CODEX_STEPS[name]
        runner_temp = tmp_path / "runner-temp"
        install_redactor(runner_temp)
        stub = executable(tmp_path / "bin" / "codex", CODEX)
        transcript = tmp_path / "transcript"
        transcript.write_bytes("".join(f"{line}\n" for line in HOSTILE_LINES).encode())
        # What the review step leaves for the second question.
        if name == RETRY:
            (self.out / "codex.verdict.full").write_text("No regressions found.\n")
            (self.out / "codex.out").write_text(f"session id: {SESSION}\n")
        self.step = shipped_step("codex-review.yml", "codex-review", name)
        self.script = self.step["run"].replace("/tmp/", f"{self.out}/")
        self.values = {
            "github.event.pull_request.base.ref": "main",
            "github.event.pull_request.base.sha": "0" * 40,
            "github.event.pull_request.title": "Fixture PR",
        }
        self.environment = {
            "PATH": f"{stub.parent}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(tmp_path),
            "RUNNER_TEMP": str(runner_temp),
            "GITHUB_OUTPUT": str(tmp_path / "output"),
            "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"),
            "CODEX_MODEL": MODEL,
            "CODEX_SCRIPTS": str(SCRIPTS),
            "RAN_MODEL": ran_model,
            "TRANSCRIPT": str(transcript),
            "ANSWER": "VERDICT: CLEAN",
            "CODEX_EXIT": codex_exit,
            **environment,
        }

    def run(self, script=None):
        return run_step(
            self.step,
            self.checkout,
            self.values,
            self.environment,
            script or self.script,
        )


# What the step itself tells the runner, by step and Codex's exit status.
OWN_COMMANDS = {
    (REVIEW, "0"): [],
    (REVIEW, "1"): [],
    (RETRY, "0"): ["notice"],
    (RETRY, "1"): ["warning"],
}


@pytest.mark.parametrize("codex_exit", ["0", "1"])
@pytest.mark.parametrize("name", CODEX_STEPS)
def test_nothing_codex_prints_is_obeyed(name, codex_exit, tmp_path):
    job = CodexJob(tmp_path, name, codex_exit)
    status, log = job.run()
    found = names(log)
    assert found == OWN_COMMANDS[name, codex_exit]
    # A failed review fails the step; the second question never does.
    assert (status == 0) == (codex_exit == "0" or name == RETRY)
    # The log still shows every line, and the end of the run.
    shown = log.decode()
    assert shown.count(MARK) == len(HOSTILE_LINES)
    assert "tokens used" in shown


@pytest.mark.parametrize("name", CODEX_STEPS)
def test_the_kept_transcript_is_what_codex_printed(name, tmp_path):
    """The steps read the model and the session id at a line's start in it."""
    job = CodexJob(tmp_path, name)
    status, _ = job.run()
    assert status == 0
    kept = job.log_file.read_bytes().split(b"\n")
    assert f"model: {MODEL}".encode() in kept
    assert f"session id: {SESSION}".encode() in kept
    missing = [n for n, line in enumerate(HOSTILE_LINES) if line.encode() not in kept]
    assert missing == []


def test_the_steps_own_error_is_still_obeyed(tmp_path):
    """After a transcript that tries to turn commands off."""
    status, log = CodexJob(tmp_path, REVIEW, ran_model="gpt-0").run()
    assert status == 1
    ((name, text),) = obeyed(log)
    assert name == "error"
    assert text.startswith("codex-review: pinned model")


@pytest.mark.parametrize("name", CODEX_STEPS)
def test_the_log_stays_live(name, tmp_path):
    """The transcript reaches the log while Codex is still running: the stub
    prints its last lines only once the test has read the first ones."""
    read = tmp_path / "first-half-read"
    job = CodexJob(tmp_path, name, WAIT_FOR=str(read))
    env = {k: "0" * 40 for k in job.step["env"]}
    proc = subprocess.Popen(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", job.script],
        cwd=job.checkout,
        env={**git_environment(), **env, **job.environment},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    seen = b""
    for line in proc.stdout:
        seen += line
        if seen.count(MARK.encode()) == len(HOSTILE_LINES):
            read.touch()
    assert proc.wait(timeout=60) == 0
    assert b"the first half was read" in seen


@pytest.mark.parametrize("name", CODEX_STEPS)
def test_without_the_filter_the_transcript_is_obeyed(name, tmp_path):
    """Negative control: the same run with the filter taken out."""
    job = CodexJob(tmp_path, name)
    keeps = f"| tee {job.log_file}"
    before, found, after = job.script.partition(keeps)
    assert found
    # The filter is the rest of that pipeline.
    rest = re.compile(r"\A \\\n\s+\| LC_ALL=C sed [^\n;]*")
    unfiltered, cut = rest.subn("", after, count=1)
    assert cut == 1, "the step no longer filters the transcript right after keeping it"
    _, log = job.run(before + keeps + unfiltered)
    assert names(log).count("add-mask") == 5


# ---------------------------------------------------------------------------
# Names and settings the pull request chooses.


# The lost-findings guard logs each inline comment that failed to post: Claude's text, written
# after reading the pull request.
FAILED_COMMENTS = {
    "a comment": {},
    "an input that is a string": {"given": "\r" + "\r".join(HOSTILE_LINES)},
    "a field of another name": {
        "given": {"path": "a.py", "line": 1, "body": "x", "\n".join(HOSTILE_LINES): "y"}
    },
    "a path": {"given": {"path": "\n".join(HOSTILE_LINES), "line": 1, "body": "x"}},
}


@pytest.mark.parametrize("case", FAILED_COMMENTS)
def test_a_comment_that_failed_to_post_is_not_obeyed(case, tmp_path):
    harness = failed_inline_comment(
        tmp_path, "\r\n".join(HOSTILE_LINES), **FAILED_COMMENTS[case]
    )
    log = harness.logs[-1]
    assert names(log) == []
    counted = "inline-comment calls=1 (errored=1)" in log
    shown = "inline comment failed to post: " in log and MARK in log
    assert counted
    assert shown == (case in ("a comment", "a path"))


def test_a_guard_that_logs_a_failed_comment_as_it_came_is_caught(tmp_path):
    script = shipped_step(
        "claude-review.yml",
        "review",
        "Lost-findings guard (summary claim vs inline comments posted)",
    )["run"]
    filtered = ' | gsub("##\\\\["; "#?[")'
    assert script.count(filtered) == 1, "the filter moved; update the mutation"
    mutant = script.replace(filtered, "")
    harness = failed_inline_comment(
        tmp_path, "\r\n".join(HOSTILE_LINES), guard_script=mutant
    )
    assert names(harness.logs[-1]) != []


@pytest.mark.parametrize("lane", sorted(SUBMODULE_LANES), ids=lambda lane: lane[0])
def test_a_submodule_name_is_not_obeyed(lane, tmp_path):
    name = "vendor/" + legacy("add-mask", MARK)
    checkout = bumped_pointer_named(tmp_path, name)
    result = run_submodule_step(checkout, lane, tmp_path)
    assert result.returncode == 0
    found = obeyed(result.stdout) + obeyed(result.stderr)
    assert found == []
    # The setting itself is for the name as the pull request has it.
    setting = git(checkout.repo, "config", "--local", f"submodule.{name}.ignore")
    assert setting == "none\n"
    assert MARK in result.stdout


HOSTILE_ATTRIBUTES = (
    f"* {command('add-mask', MARK)}\n* text {legacy('add-mask', MARK)}\n"
)


def test_gits_warnings_about_the_prs_attributes_are_not_obeyed(tmp_path):
    """git quotes an attribute it will not use."""
    checkout = CodexCheckout(
        tmp_path,
        {"AGENTS.md": "base\n"},
        {"AGENTS.md": "pr\n", ".gitattributes": HOSTILE_ATTRIBUTES},
    )
    # Control: git does quote it, for the command the step starts with.
    raw = subprocess.run(
        ["git", "ls-files", "-z", "--others", "--modified"],
        cwd=checkout.repo,
        env=git_environment(),
        capture_output=True,
    )
    assert "add-mask" in names(raw.stderr)
    step = shipped_step(
        "codex-review.yml",
        "codex-review",
        "Review with the base branch's Codex project config",
    )
    status, log = run_step(
        step, checkout.repo, checkout.event, {"RUNNER_TEMP": str(checkout.runner_temp)}
    )
    found = obeyed(log)
    assert found == []
    assert status == 0
    assert (checkout.repo / "AGENTS.md").read_text() == "base\n"
    assert MARK in log.decode()


def test_gits_warnings_about_the_prs_submodules_are_not_obeyed(tmp_path):
    """git quotes a submodule name it will not use when it fetches. The step's
    own masking of its credential comes first, and is obeyed."""
    checkout = CodexCheckout(tmp_path, {"app.py": "x = 1\n"}, {"app.py": "x = 2\n"})
    # A pull request can commit this; `git add` in the fixture need not.
    (checkout.repo / ".gitmodules").write_text(
        f'[submodule "../{legacy("add-mask", MARK)}"]\n\tpath = one\n'
        f'[submodule "../two\\n{command("add-mask", MARK)}"]\n\tpath = two\n'
    )
    raw = subprocess.run(
        ["git", "fetch", "origin", "main"],
        cwd=checkout.repo,
        env=git_environment(),
        capture_output=True,
    )
    assert "add-mask" in names(raw.stderr)
    step = shipped_step(
        "codex-review.yml", "codex-review", "Fetch the base branch for the review"
    )
    token = "fixture"
    status, log = run_step(
        step,
        checkout.repo,
        {**checkout.event, "github.token": token},
        {"GITHUB_SERVER_URL": "https://example.test"},
    )
    found = obeyed(log)
    credential = base64.b64encode(f"x-access-token:{token}".encode()).decode()
    assert found == [("add-mask", credential)]
    assert status == 0
    assert MARK in log.decode()


def test_a_failed_fetch_still_fails_the_step(tmp_path):
    checkout = CodexCheckout(tmp_path, {"app.py": "x = 1\n"}, {"app.py": "x = 2\n"})
    step = shipped_step(
        "codex-review.yml", "codex-review", "Fetch the base branch for the review"
    )
    values = {**checkout.event, "github.token": "fixture"}
    values["github.event.pull_request.base.ref"] = "no-such-branch"
    status, log = run_step(
        step, checkout.repo, values, {"GITHUB_SERVER_URL": "https://example.test"}
    )
    assert status != 0
    assert b"no-such-branch" in log


# ---------------------------------------------------------------------------
# Changed file names, and the rules file, where the classifier prints them.

# gh as pr-classify.yml calls it: the changed files, then the rename sources.
GH = """#!/usr/bin/env bash
case "$*" in
  *previous_filename*) printf '%s' "$RENAMED_FROM" ;;
  *) printf '%s\\n' "$CHANGED" ;;
esac
"""


def classify(tmp_path, rules, changed, renamed_from=""):
    """pr-classify.yml's step on a PR; returns (status, log, its class)."""
    (tmp_path / ".github").mkdir()
    (tmp_path / ".github" / "risk-paths.yml").write_text(rules)
    stub = executable(tmp_path / "bin" / "gh", GH)
    output = tmp_path / "output"
    status, log = run_step(
        shipped_step("pr-classify.yml", "classify", "Compute highest-priority class"),
        tmp_path,
        {"github.token": "fixture", "github.event.pull_request.number": "7"},
        {
            "PATH": f"{stub.parent}{os.pathsep}{os.environ['PATH']}",
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_OUTPUT": str(output),
            "CLASSIFY_SCRIPTS": str(SCRIPTS),
            "CHANGED": "\n".join(changed),
            "RENAMED_FROM": renamed_from,
        },
    )
    return status, log, output.read_text() if output.exists() else ""


def test_a_changed_file_name_is_not_obeyed(tmp_path):
    """Masking the class would withhold it from the workflows that read it,
    and those run a review only when it says `sensitive` or `standard`."""
    changed = [
        "src/app.py",
        command("add-mask", MARK),
        "docs/" + legacy("add-mask", MARK),
    ]
    status, log, output = classify(
        tmp_path,
        "sensitive:\n  - 'src/**'\n",
        changed,
        renamed_from=legacy("set-output name=class", MARK),
    )
    found = obeyed(log)
    assert found == []
    assert status == 0
    assert output == "class=sensitive\n"
    assert log.decode().count(MARK) == 3


# A rules file or a path classify.mjs refuses, which its message quotes.
REFUSED = {
    "yaml does not parse": (
        f"sensitive: [\n{command('add-mask', MARK)} {legacy('add-mask', MARK)}: {{\n",
        "app.py",
    ),
    "a pattern with a bracket": (
        f"sensitive:\n  - 'src/{legacy('add-mask', MARK)}'\n",
        "app.py",
    ),
    # YAML reads the escape as a carriage return, which starts a line.
    "a pattern with a carriage return": (
        'sensitive:\n  - "a[\\r' + command("add-mask", MARK) + '"\n',
        "app.py",
    ),
    "a path that ends in a space": (
        "sensitive:\n  - 'src/**'\n",
        "src/" + legacy("add-mask", MARK) + " ",
    ),
}


@pytest.mark.parametrize("case", REFUSED)
def test_what_the_classifier_refuses_is_not_obeyed(case, tmp_path):
    rules, path = REFUSED[case]
    status, log, output = classify(tmp_path, rules, [path])
    found = obeyed(log)
    assert found == []
    assert status == 1
    assert output == ""
    assert "classify.mjs: " in log.decode()
    assert MARK in log.decode()


def codex_gate(tmp_path, rules, path):
    """codex-gate.mjs on a PR that changes `path`; returns its log."""
    (tmp_path / ".github").mkdir()
    (tmp_path / ".github" / "risk-paths.yml").write_text(rules)
    output = tmp_path / "output"
    proc = subprocess.run(
        ["node", str(SCRIPTS / "codex-gate.mjs")],
        cwd=tmp_path,
        env={
            "PATH": os.environ["PATH"],
            "CHANGED_FILES": path,
            "DIFF_LINES": "500",
            "GITHUB_OUTPUT": str(output),
        },
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    assert proc.returncode == 0
    assert "should_run=true" in output.read_text().splitlines()
    return proc.stdout


def test_a_path_in_the_codex_gates_reason_is_not_obeyed(tmp_path):
    path = "docs/" + legacy("add-mask", MARK)
    log = codex_gate(tmp_path, "always_review:\n  - '**'\n", path)
    found = obeyed(log)
    assert found == []
    assert MARK in log.decode()


# Rules the yaml library reads with a warning, which quotes the PR's file. The
# matched pattern shows the gate still read the rest of it.
WARNED = {
    "an unresolved tag": f"  - !x y # {legacy('add-mask', MARK)}\n",
    "a list as a key": f'? [a, "{legacy("add-mask", MARK)}"]\n: b\n',
}


@pytest.mark.parametrize("case", WARNED)
def test_the_codex_gates_yaml_warnings_are_not_obeyed(case, tmp_path):
    rules = "always_review:\n  - 'docs/**'\n" + WARNED[case]
    log = codex_gate(tmp_path, rules, "docs/a.md")
    found = obeyed(log)
    assert found == []
    assert "docs/a.md" in log.decode()


# ---------------------------------------------------------------------------
# The verifier: a path, a matched path and a verdict it refuses.
#
# bash's printf %q escapes a bracket on its own, but a word with a control
# character in it is quoted as $'...', which leaves the bracket as it is.

VERIFIER = "verifier-on-high-risk.yml"


def test_a_path_the_verifier_refuses_is_not_obeyed(tmp_path):
    path = "a\t" + legacy("add-mask", MARK)
    checkout = CodexCheckout(tmp_path, {"app.py": "x = 1\n"}, {path: "x\n"})
    scratch = tmp_path / "scratch"
    scratch.mkdir()
    status, log = run_step(
        shipped_step(
            VERIFIER, "verify", "Compute PR diff (changed file paths, NUL-delimited)"
        ),
        checkout.repo,
        {
            "github.event.pull_request.base.sha": checkout.base,
            "github.event.pull_request.head.sha": checkout.head,
        },
        {"VERIFIER_SCRATCH": str(scratch), "GITHUB_OUTPUT": str(tmp_path / "output")},
    )
    found = obeyed(log)
    assert found == []
    assert status == 1
    assert MARK in log.decode()


def test_a_matched_path_the_verifier_refuses_is_not_obeyed(tmp_path):
    scratch = tmp_path / "scratch"
    scratch.mkdir()
    (scratch / "matches.txt").write_text(
        "a\x01" + legacy("add-mask", MARK) + "\t(matched: x)\n"
    )
    status, log = run_step(
        shipped_step(
            VERIFIER, "verify", "Build verifier prompt (substitute matches.txt content)"
        ),
        tmp_path,
        {
            "github.event.pull_request.base.ref": "main",
            "github.event.pull_request.base.sha": "0" * 40,
        },
        {"VERIFIER_SCRATCH": str(scratch), "GITHUB_OUTPUT": str(tmp_path / "output")},
    )
    found = obeyed(log)
    assert found == []
    assert status == 1
    assert MARK in log.decode()


# The step reads the verdict with mapfile, which macOS's own bash 3.2 lacks.
HAS_MAPFILE = subprocess.run(["bash", "-c", "type mapfile"], capture_output=True)


@pytest.mark.skipif(HAS_MAPFILE.returncode != 0, reason="bash here has no mapfile")
def test_a_verdict_the_verifier_refuses_is_not_obeyed(tmp_path):
    evidence = tmp_path / "evidence"
    evidence.mkdir()
    (evidence / "transcript.md").write_text("checked\n" * 60)
    (evidence / "verdict.txt").write_text("a\x01" + legacy("add-mask", MARK))
    output = tmp_path / "output"
    status, log = run_step(
        shipped_step(VERIFIER, "verify", "Verify transcript and verdict file"),
        tmp_path,
        {},
        {"GITHUB_OUTPUT": str(output)},
    )
    found = obeyed(log)
    assert found == []
    assert status == 0
    assert "verdict=invalid-verdict-payload" in output.read_text().splitlines()
    assert MARK in log.decode()


def test_an_evidence_file_name_is_not_obeyed(tmp_path):
    """The verifier's model can leave files of its own naming in evidence/."""
    key = "AKIA" + "Q" * 16
    first = tmp_path / f"a{legacy('add-mask', MARK)}.md"
    second = tmp_path / f"a\r{command('add-mask', MARK)}.md"
    for path in (first, second):
        path.write_text(key)
    proc = subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts" / "verifier-redact-secrets.py"),
            first.name,
            second.name,
            f"missing{legacy('add-mask', MARK)}",
        ],
        cwd=tmp_path,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    found = obeyed(proc.stdout)
    assert found == []
    assert proc.returncode == 2
    assert [key in path.read_text() for path in (first, second)] == [False, False]
    assert proc.stdout.decode().count(MARK) == 3


@pytest.mark.skipif(os.geteuid() == 0, reason="root reads and writes any file")
@pytest.mark.parametrize("mode", [0o000, 0o400], ids=["unreadable", "read-only"])
def test_an_evidence_file_it_cannot_scrub_is_not_obeyed(mode, tmp_path):
    path = tmp_path / f"a{legacy('add-mask', MARK)}.md"
    path.write_text("AKIA" + "Q" * 16)
    path.chmod(mode)
    proc = subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts" / "verifier-redact-secrets.py"),
            path.name,
        ],
        cwd=tmp_path,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    found = obeyed(proc.stdout)
    assert found == []
    assert proc.returncode != 0
    assert MARK in proc.stdout.decode()


# ---------------------------------------------------------------------------
# Actions, whose log no step can filter, kept away from the PR's files.
#
# actions/setup-node runs `npm config get cache` and `yarn --version` in the
# workspace and prints what they print, and the PR's .npmrc and .yarnrc decide
# that. actions/checkout prints git's warnings about the PR's .gitattributes
# and .gitmodules; the lanes that need the PR's tree live with that and fail
# closed (selftest/README.md), but the classifier must not: a run whose class
# the runner withheld would skip the reviews that wait for it.

REVIEW_WORKFLOWS = [
    "claude-adversarial-review.yml",
    "claude-review.yml",
    "codex-review.yml",
    "pr-classify.yml",
    "review-gate.yml",
    "verifier-on-high-risk.yml",
]


def actions_used(workflow):
    """Each job's actions, in order: {job: ["checkout", "setup-node", ...]}."""
    jobs = yaml.safe_load((WORKFLOWS / workflow).read_text())["jobs"]
    return {
        name: [
            step["uses"].split("@")[0].removeprefix("actions/")
            for step in job.get("steps", [])
            if "uses" in step
        ]
        for name, job in jobs.items()
    }


@pytest.mark.parametrize("workflow", REVIEW_WORKFLOWS)
def test_node_is_never_set_up_among_the_prs_files(workflow):
    jobs = actions_used(workflow)
    assert any(jobs.values())
    for job, used in jobs.items():
        if "checkout" in used:
            assert "setup-node" not in used[used.index("checkout") :], job


def test_the_classifier_checks_nothing_out():
    assert actions_used("pr-classify.yml") == {"classify": ["setup-node"]}
    # Control: the lanes that do check the PR out are seen to.
    assert "checkout" in actions_used("codex-review.yml")["codex-review"]


# ---------------------------------------------------------------------------
# The action's outputs.
#
# Bun runs claude-code-action in the workspace, and itself prints a line of the
# PR's package.json it can't use. The action escapes only what it prints through
# `console`, so that line gets past it, and the runner takes a step's outputs
# from commands in its log. A run that ends early (a fork's pull request without
# credentials) ends green with the PR's outputs. So nothing is believed without
# the transcript the action writes in RUNNER_TEMP, read from there by name. A
# session that errors leaves a transcript too, and then fails its step.

TRANSCRIPT = "claude-execution-output.json"
PASSED = {"verdict": "PASS", "transcript_markdown": "checked every path\n" * 20}


def forged(tmp_path):
    """The outputs a pull request can set, and the file it can commit."""
    workspace, runner_temp = tmp_path / "workspace", tmp_path / "runner_temp"
    workspace.mkdir()
    runner_temp.mkdir()
    result = {"type": "result", "subtype": "success", "result": "No regressions."}
    (workspace / "docs.json").write_text(json.dumps([result]))
    # The redactor an earlier step installs there.
    script = runner_temp / "secret-redactor" / "redact_secrets.py"
    executable(script, "")
    return workspace, {
        "steps.claude.outputs.conclusion": "success",
        "steps.claude.outputs.execution_file": "docs.json",
        "steps.claude.outcome": "success",
        "steps.verifier.outputs.structured_output": json.dumps(PASSED),
        "github.event.pull_request.number": "7",
        "runner.temp": str(runner_temp),
    }


@pytest.mark.parametrize("wrote", ["nothing", "its transcript"])
def test_an_adversarial_verdict_is_only_the_actions_own(wrote, tmp_path):
    workspace, values = forged(tmp_path)
    runner_temp = Path(values["runner.temp"])
    if wrote != "nothing":
        result = {"type": "result", "subtype": "success", "result": "1 regression."}
        (runner_temp / TRANSCRIPT).write_text(json.dumps([result]))
    status, log = run_step(
        shipped_step(
            "claude-adversarial-review.yml",
            "adversarial-review",
            "Take the adversarial verdict",
        ),
        workspace,
        values,
        {"RUNNER_TEMP": str(runner_temp)},
    )
    verdict = (runner_temp / "claude-adversarial-verdict.md").read_text()
    if wrote == "nothing":
        assert (status, verdict) == (1, ""), log.decode()
    else:
        assert (status, verdict) == (0, "1 regression.\n"), log.decode()


@pytest.mark.parametrize(
    "wrote, outcome, verdict",
    [
        ("", "success", "MISSING"),
        ("[]", "failure", "MISSING"),
        ("[]", "success", "PASS"),
    ],
)
def test_a_verifier_verdict_needs_a_finished_session(wrote, outcome, verdict, tmp_path):
    workspace, values = forged(tmp_path)
    values["steps.verifier.outcome"] = outcome
    if wrote:
        (Path(values["runner.temp"]) / TRANSCRIPT).write_text(wrote)
    status, log = run_step(
        shipped_step(VERIFIER, "verify", "Materialize evidence from structured_output"),
        workspace,
        values,
        {"RUNNER_TEMP": values["runner.temp"]},
    )
    assert status == 0, log.decode()
    assert (workspace / "evidence" / "verdict.txt").read_text() == verdict


# gh as it is with no checkout around it: `gh api` names its repository, and
# any other command needs GH_REPO, or it stops.
GH_OUTSIDE_A_CHECKOUT = """#!/usr/bin/env bash
if [ "$1" != api ] && [ -z "${GH_REPO:-}" ]; then
  echo "failed to run git: fatal: not a git repository" >&2
  exit 1
fi
echo "${GH_REPO:-} $*" >> "$GH_LOG"
"""


@pytest.mark.parametrize(
    "name, call",
    [
        ("Set risk label on PR", "o/r pr edit 7 --add-label risk:blocked"),
        (
            "Annotate `blocked` class (manual-merge required)",
            "o/r pr comment 7 --body <!-- pr-classify:blocked -->",
        ),
    ],
)
def test_the_classifiers_gh_calls_need_no_checkout(name, call, tmp_path):
    stub = executable(tmp_path / "bin" / "gh", GH_OUTSIDE_A_CHECKOUT)
    executable(tmp_path / "bin" / "sleep", "#!/bin/sh\n")
    calls = tmp_path / "calls"
    status, log = run_step(
        shipped_step("pr-classify.yml", "classify", name),
        tmp_path,
        {
            "github.token": "fixture",
            "github.repository": "o/r",
            "github.event.pull_request.number": "7",
            "steps.compute.outputs.class": "blocked",
        },
        {
            "PATH": f"{stub.parent}{os.pathsep}{os.environ['PATH']}",
            "GH_LOG": str(calls),
        },
    )
    assert status == 0, log.decode()
    assert call in calls.read_text().splitlines()
