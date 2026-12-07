"""Guard: tests-runner.yml's test jobs fail when no language was detected.

The three test jobs (`Tests (Python)`, `Tests (Go)`, `Tests (JS)`) need the
`detect` job. When `detect` failed they were skipped: the Go and JS jobs
because a job-level `if:` that names no status function gets an implicit
`success()`, the Python job because no language had been detected (with gates
pinned it ran). GitHub reports a skipped job's check as passed, so a ruleset
that requires `Tests (Python)` would then let a pull request merge with no
test run. The skip happened on seven runs in four repos between May and
September 2026: GitHub never started `detect`, and all three test jobs were
skipped. No pull request was found to have merged that way. An explicit
`language:` that no job tests had the same effect: `detect` passed it on and
succeeded.

The rule now, which this module pins:

- `detect` did not succeed (it failed, timed out, was cancelled or never
  started): every test job starts and its first step fails it.
- That includes a run cancelled before detection finished. With a false
  condition GitHub normally reports the test jobs of such a run as cancelled,
  which satisfies no ruleset, but it reported them skipped once (August 2026,
  `detect` left queued; it did not reproduce). A condition that is true leaves
  GitHub no such choice wherever it evaluates the condition, at the cost of
  three short jobs and three red checks on a run cancelled that early.
- `detect` succeeded but named no language that a job here tests: the same.
- `detect` succeeded and named this job's language: the job runs the tests,
  and the other two are skipped, as before. That skip is wanted.
- `detect` succeeded and the run was then cancelled: no new test job starts,
  and GitHub can still cancel one that is running. In every such run observed
  (December 2026) GitHub reported the chosen test job as cancelled, running or
  not yet started, and a cancelled check does not satisfy a ruleset.
- Nothing around the first step can switch that step off: no `shell:`
  default, no matrix, no `continue-on-error`.
- A job that gets past its first step ends in the step that runs the tests.
  Nothing skips that step. It is handed the caller's `test_command` and no
  other, and runs it whole, as a shell reads it. When the tests do not
  pass it fails the job: for the step's own command and for a caller's
  `test_command`, with each JS runner and each Python layout, and for each
  status pytest gives a run that did not pass (5, no tests collected, among
  them). A Python repo with no manifest and no `test_command` has nothing to
  test, and there the step fails. Without all that, a green check would
  again say nothing about the tests.
- The script of that step is pinned here, line for line. The runs above try
  what the script reads today (the manifests, the runner, the git credential,
  the `test_command`), so a script that came to depend on anything else
  would pass them untried. A change to how the tests are run therefore has to
  be made here as well, where it is seen next to what the runs cover.
- Every job has a time limit.
- On this repository's own `pull_request` and `push` runs no caller passes a
  `language:`, and `detect` used to read it from the manifests in the
  checkout, which a pull request controls. The check this repository's
  ruleset requires is `Tests (Python)`: with a checkout that made `detect`
  choose another language that job was skipped, and a skipped check passes.
  On those runs `detect` is now told `python`, as a caller would tell it, and
  reads no manifest. For a caller in another repository nothing changes: its
  `language:` reaches `detect` as given, and an empty one still means `auto`.
  A workflow of this repository that called this one with an empty
  `language:` would get Python, because that cannot be told from no caller at
  all. No workflow here calls this one.
- The `detect` step's script is pinned line for line as well, and so is the
  rest of the step. The runs here try the four manifests the script reads
  when it is told `auto`, so a script that came to take the language from
  anything else (another file, the branch name) would pass them untried.

The `if:` conditions are not compared as text. A small reader for the few
operators they use evaluates each one over a table of run states, and the
shipped first step is executed with what it would receive in each state. The
step that runs the tests is executed too, with stand-ins for the tools it
calls. Each answers only to the test command as shipped, and only where its
tool is the one to run the tests, so a command that merely names the tests, a
flag that leaves it nothing to test, or another tool's run is no test run
here. The `detect` step's `env:` is read by the same reader, over a table of
who runs the workflow, and its script is executed in a checkout that holds
each set of manifests. Every expected result is a literal written here, never
read from the workflow. The negative controls feed the same checks a set of
plausible wrong edits, starting with the conditions as they were before the
fix, and each must be reported for its own reason.
"""

import copy
import functools
import itertools
import os
import pathlib
import re
import subprocess
import tempfile
from typing import NamedTuple

import pytest
import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "tests-runner.yml"

# Job id -> the language it tests. A literal: a fourth job has to be added
# here, and to the table below, on purpose.
TEST_JOBS = {"run-python": "python", "run-go": "go", "run-js": "js"}
# Rulesets in the calling repos require these names.
JOB_NAMES = {
    "detect": "Detect language and runner",
    "run-python": "Tests (Python)",
    "run-go": "Tests (Go)",
    "run-js": "Tests (JS)",
}
GUARD_NAME = "Fail unless language detection chose this job"
# The step that runs the tests, the last one in each job: all of it but its
# script. A green `Tests (<lang>)` has to mean that this step ran and passed.
# Another key could skip it or let the job pass when it fails (`if`,
# `continue-on-error`, `shell`), and another `env` could hand it a command
# that is not the caller's.
WORKDIR = "${{ inputs.working_directory || '.' }}"
TEST_COMMAND = {"INPUT_TEST_COMMAND": "${{ inputs.test_command || '' }}"}
TEST_STEP = {
    "run-python": {
        "name": "Install deps and run tests",
        "working-directory": WORKDIR,
        "env": TEST_COMMAND,
    },
    "run-go": {
        "name": "Run tests",
        "working-directory": WORKDIR,
        "env": TEST_COMMAND,
    },
    "run-js": {
        "name": "Install deps and run tests",
        "working-directory": WORKDIR,
        "env": TEST_COMMAND | {"RUNNER": "${{ needs.detect.outputs.runner }}"},
    },
}
# The script of each test step, comments and blank lines aside. `_commands`
# compares it line by line, indentation aside.
TEST_SCRIPT = {
    "run-python": """
        set -euo pipefail
        CROSS_ORG_GITCONFIG="$RUNNER_TEMP/cross-org-gitconfig"
        if [[ -f "$CROSS_ORG_GITCONFIG" ]]; then
          export GIT_CONFIG_GLOBAL="$CROSS_ORG_GITCONFIG"
        fi
        if [[ -n "$INPUT_TEST_COMMAND" ]]; then
          echo "Running override: $INPUT_TEST_COMMAND"
          eval "$INPUT_TEST_COMMAND"
          rm -f "$CROSS_ORG_GITCONFIG"; unset GIT_CONFIG_GLOBAL
        elif [[ -f pyproject.toml ]]; then
          uv sync --all-extras
          [[ -f requirements.txt ]]     && uv pip install -r requirements.txt
          [[ -f requirements-dev.txt ]] && uv pip install -r requirements-dev.txt
          rm -f "$CROSS_ORG_GITCONFIG"; unset GIT_CONFIG_GLOBAL
          uv run --no-sync pytest -q
        elif [[ -f requirements.txt ]]; then
          python -m venv .venv
          .venv/bin/pip install -q -r requirements.txt
          .venv/bin/pip install -q pytest
          rm -f "$CROSS_ORG_GITCONFIG"; unset GIT_CONFIG_GLOBAL
          .venv/bin/pytest -q
        else
          echo "::error::python language declared but no pyproject.toml or requirements.txt found"
          exit 1
        fi
    """,
    "run-go": """
        set -euo pipefail
        if [[ -n "$INPUT_TEST_COMMAND" ]]; then
          echo "Running override: $INPUT_TEST_COMMAND"
          eval "$INPUT_TEST_COMMAND"
        else
          go test ./...
        fi
    """,
    "run-js": """
        set -euo pipefail
        case "$RUNNER" in
          bun)   bun install --frozen-lockfile ;;
          pnpm)  pnpm install --frozen-lockfile ;;
          yarn)  yarn install --frozen-lockfile ;;
          npm)   npm ci ;;
        esac
        if [[ -n "$INPUT_TEST_COMMAND" ]]; then
          echo "Running override: $INPUT_TEST_COMMAND"
          eval "$INPUT_TEST_COMMAND"
        else
          "$RUNNER" test
        fi
    """,
}
DETECT_TIMEOUT = 10
TEST_TIMEOUT = "${{ inputs.timeout_minutes || 180 }}"
TIMEOUT_INPUT = {"required": False, "type": "number", "default": 180}
GATES = "tests/regression/test_example_gate.py"
# Every string a test job's `if:` may name. Another language here would
# excuse that language from the rule.
IF_STRINGS = {"success", "python", "go", "js", "{0}", ""}


def _guard_env(language):
    return {
        "DETECT_RESULT": "${{ needs.detect.result }}",
        "DETECT_LANGUAGE": "${{ needs.detect.outputs.language }}",
        "CHOSE_THIS_JOB": "${{ needs.detect.outputs.language == '%s' }}" % language,
    }


class Run(NamedTuple):
    """The state a test job's `if:` is evaluated in."""

    detect: str  # needs.detect.result
    language: str  # needs.detect.outputs.language
    cancelled: bool  # the workflow run was cancelled
    # inputs.pinned_gate_files. None on this repo's own pull_request and push
    # runs, where every input is null.
    pinned: str | None = ""


ALL_FAIL = ("fails", "fails", "fails")
NONE_STARTS = ("off", "off", "off")

# (detect result, detected language, run cancelled, pinned gates)
#     -> what run-python, run-go and run-js must do, in that order:
#        "tests"  starts and goes on to the checkout and the tests
#        "fails"  starts, and its first step fails it before the checkout
#        "off"    never starts (GitHub shows it skipped or cancelled)
TABLE = [
    # Detection succeeded: one job tests and the other two stay off. That skip
    # is wanted: a JS repo has no Python or Go tests to run.
    (Run("success", "python", False), ("tests", "off", "off")),
    (Run("success", "go", False), ("off", "tests", "off")),
    (Run("success", "js", False), ("off", "off", "tests")),
    (Run("success", "python", False, GATES), ("tests", "off", "off")),
    (Run("success", "python", False, None), ("tests", "off", "off")),
    # GitHub ignores case when it compares strings, so `language: Python` has
    # always started the Python job. It must keep doing so.
    (Run("success", "Python", False), ("tests", "off", "off")),
    (Run("success", "GO", False), ("off", "tests", "off")),
    # Pinned gates with a language other than Python: `detect` cannot report
    # that today, because it chooses Python or fails when gates are pinned.
    # If it ever did, the Python job, where the gates run, must not stay off.
    (Run("success", "go", False, GATES), ("fails", "tests", "off")),
    (Run("success", "js", False, GATES), ("fails", "off", "tests")),
    # Detection failed: nothing was chosen, so every job fails.
    (Run("failure", "", False), ALL_FAIL),
    (Run("failure", "", False, GATES), ALL_FAIL),
    (Run("failure", "", False, None), ALL_FAIL),
    # `detect` ended `cancelled`: it hit its own time limit, or the run was
    # cancelled while it was queued or running. Whether or not GitHub counts
    # the run as cancelled then, the jobs start and fail.
    (Run("cancelled", "", False), ALL_FAIL),
    (Run("cancelled", "", True), ALL_FAIL),
    (Run("cancelled", "", True, GATES), ALL_FAIL),
    # A job stopped after its step wrote the output still has the output. It
    # must not count.
    (Run("cancelled", "js", True), ALL_FAIL),
    (Run("failure", "python", False, GATES), ALL_FAIL),
    # Detection succeeded but named nothing a job tests: an explicit
    # `language: rust`, or a `detect` that lost its output.
    (Run("success", "rust", False), ALL_FAIL),
    (Run("success", "", False), ALL_FAIL),
    (Run("success", "", False, GATES), ALL_FAIL),
    (Run("success", "", False, None), ALL_FAIL),
    (Run("success", "", True), ALL_FAIL),
    # The run was cancelled after detection succeeded: no new job starts.
    (Run("success", "python", True), NONE_STARTS),
    (Run("success", "go", True), NONE_STARTS),
    (Run("success", "js", True), NONE_STARTS),
    (Run("success", "python", True, GATES), NONE_STARTS),
]

# Wider than the table: whatever else is true, a `detect` result other than
# `success` fails every job. GitHub sends the first three. The last two are
# values it does not send today, and the first step must not pass on a result
# it does not know.
NOT_SUCCESS = ("failure", "cancelled", "skipped", "", "neutral")
# The language should not matter then. These are enough to show it does not.
A_FEW_LANGUAGES = ("python", "go", "js", "", "rust")
# And so does a successful `detect` that named none of the three languages.
NO_JOB_TESTS = ("", "rust", "ruby", "typescript", "pyhton", "python3", "jsx", "auto")
ANY_LANGUAGE = ("python", "go", "js", *NO_JOB_TESTS)
ANY_PINNED = (None, "", GATES)

# --- What `detect` is told, and what it then reports -------------------------
# This repository, as `github.repository` reads on its own runs. In a called
# workflow that context is the caller's repository, so no run of a caller in
# another repository reads this name. This repository's ruleset requires
# `Tests (Python)`.
THIS_REPO = "topcoder1/ci-workflows"
ANOTHER_REPO = "another-owner/a-caller"
# The files `detect` looks for when it is told `auto`.
MANIFESTS = ("pyproject.toml", "requirements.txt", "go.mod", "package.json")
PYPROJECT, REQUIREMENTS, GO_MOD, PACKAGE_JSON = MANIFESTS


class Start(NamedTuple):
    """Who runs the workflow and what its checkout holds: all that the
    `detect` step reads."""

    repository: str  # github.repository
    # inputs.language. None when no workflow called this one: on its own
    # pull_request and push runs every input is null. A caller that leaves
    # `language:` out sends the default, "auto".
    language: str | None
    manifests: tuple = ()  # the manifest files in the checkout


# (repository, the `language:` passed, manifests in the checkout)
#     -> the language `detect` reports, or "fails"
DETECT_TABLE = [
    # This repository's own run: Python, whatever the checkout holds. On a
    # pull request the checkout is the pull request's, and the second row is
    # one that swapped pyproject.toml for a package.json.
    (Start(THIS_REPO, None, (PYPROJECT,)), "python"),
    (Start(THIS_REPO, None, (PACKAGE_JSON,)), "python"),
    (Start(THIS_REPO, None, (PYPROJECT, PACKAGE_JSON)), "python"),
    (Start(THIS_REPO, None, (GO_MOD,)), "python"),
    (Start(THIS_REPO, None, ()), "python"),
    # A caller, as before. `auto` reads the manifests, and the caller's
    # checkout decides.
    (Start(ANOTHER_REPO, "auto", (PYPROJECT,)), "python"),
    (Start(ANOTHER_REPO, "auto", (REQUIREMENTS,)), "python"),
    (Start(ANOTHER_REPO, "auto", (GO_MOD,)), "go"),
    (Start(ANOTHER_REPO, "auto", (PACKAGE_JSON,)), "js"),
    (Start(ANOTHER_REPO, "auto", (PYPROJECT, PACKAGE_JSON)), "fails"),
    (Start(ANOTHER_REPO, "auto", ()), "fails"),
    # An empty `language:` has always meant `auto` there.
    (Start(ANOTHER_REPO, "", (PACKAGE_JSON,)), "js"),
    # A language the caller names is passed on as given, manifests unread.
    (Start(ANOTHER_REPO, "python", (PACKAGE_JSON,)), "python"),
    (Start(ANOTHER_REPO, "js", (PYPROJECT,)), "js"),
    (Start(ANOTHER_REPO, "go", ()), "go"),
    (Start(ANOTHER_REPO, "rust", (PYPROJECT,)), "rust"),
    # A copy of this workflow on its own triggers in another repository (a
    # fork's own runs): as before.
    (Start(ANOTHER_REPO, None, (PACKAGE_JSON,)), "js"),
    # A workflow of this repository that called this one would be a caller
    # like any other, as long as it named a language. An empty `language:`
    # cannot be told from no caller at all, and gets Python.
    (Start(THIS_REPO, "auto", (PACKAGE_JSON,)), "js"),
    (Start(THIS_REPO, "js", (PYPROJECT,)), "js"),
    (Start(THIS_REPO, "", (PACKAGE_JSON,)), "python"),
]
# Wider than the table: this repository's own run, with every set of
# manifests a checkout can hold. Each one must leave the Python job testing
# and the other two off.
OWN_RUNS = tuple(
    Start(THIS_REPO, None, found)
    for size in range(len(MANIFESTS) + 1)
    for found in itertools.combinations(MANIFESTS, size)
)
OWN_RUN_JOBS = ("tests", "off", "off")
# Every string the expression for the language may name. Another repository
# here would put that repository's runs under this one's rule, and another
# language would hand this repository's runs to a job its ruleset does not
# require. `{0}` and the empty string are what `format('{0}', x) == ''`
# names, which is how lint.yml asks whether an input is empty.
LANGUAGE_STRINGS = {THIS_REPO, "python", "auto", "{0}", ""}
# The step that chooses the language, its script and the language it is told
# aside, and what the job passes on to the test jobs. With an `if:`, a
# `shell:` or a `continue-on-error` there, one more variable in its `env:`
# (bash runs the file `BASH_ENV` names before the script), or an output that
# is not what the script wrote, running the script here would say nothing
# about what the test jobs read.
DETECT_STEP = {
    "id": "d",
    "env": {
        "INPUT_WORKDIR": WORKDIR,
        "INPUT_PINNED_GATE_FILES": "${{ inputs.pinned_gate_files || '' }}",
    },
}
# What those two variables hold in every Start here. No Start sets
# `working_directory` or `pinned_gate_files`, so each is at its fallback: on
# an own run, where the input is null, and for a caller, which sends the
# input's default.
DETECT_STEP_UNSET = {"INPUT_WORKDIR": ".", "INPUT_PINNED_GATE_FILES": ""}
DETECT_OUTPUTS = {
    "language": "${{ steps.d.outputs.language }}",
    "runner": "${{ steps.d.outputs.runner }}",
}
# The `language` input, as far as it decides what `detect` is told for a
# caller that leaves `language:` out: the "auto" of the table above.
LANGUAGE_INPUT = {"required": False, "type": "string", "default": "auto"}
# The script of that step, comments and blank lines aside, compared like
# TEST_SCRIPT. The runs here try what it reads today to choose the language:
# its three variables and the four manifests. A script that came to read
# anything else would pass them untried.
DETECT_SCRIPT = r"""
    set -euo pipefail
    cd "$INPUT_WORKDIR"
    if [[ -n "$INPUT_PINNED_GATE_FILES" ]]; then
      if [[ "$INPUT_LANGUAGE" != "auto" && "$INPUT_LANGUAGE" != "python" ]]; then
        echo "::error::pinned_gate_files is set but language is '$INPUT_LANGUAGE'; pinned gates are pytest files and run in the Python job"
        exit 1
      fi
      LANG="python"
    elif [[ "$INPUT_LANGUAGE" == "auto" ]]; then
      found=()
      { [[ -f pyproject.toml ]] || [[ -f requirements.txt ]]; } && found+=("python")
      [[ -f go.mod ]] && found+=("go")
      [[ -f package.json ]] && found+=("js")
      if [[ ${#found[@]} -eq 0 ]]; then
        echo "::error::no language manifest in '$INPUT_WORKDIR' (pyproject.toml / requirements.txt / go.mod / package.json). Pass \`language:\` explicitly, or set \`working_directory:\` to the correct subdir."
        exit 1
      elif [[ ${#found[@]} -gt 1 ]]; then
        echo "::error::ambiguous language detection in '$INPUT_WORKDIR' — found: ${found[*]}. Pass \`language:\` and \`working_directory:\` explicitly. Multi-language repos need one caller per language."
        exit 1
      fi
      LANG="${found[0]}"
    else
      LANG="$INPUT_LANGUAGE"
    fi
    echo "language=$LANG" >> "$GITHUB_OUTPUT"
    RUNNER=""
    if [[ "$LANG" == "js" ]]; then
      if [[ -f bun.lockb ]] || [[ -f bun.lock ]]; then RUNNER="bun";
      elif [[ -f pnpm-lock.yaml ]]; then RUNNER="pnpm";
      elif [[ -f yarn.lock ]]; then RUNNER="yarn";
      else RUNNER="npm"; fi
    fi
    echo "runner=$RUNNER" >> "$GITHUB_OUTPUT"
    echo "detected: language=$LANG runner=$RUNNER workdir=$INPUT_WORKDIR"
"""


@functools.cache
def _load():
    """The shipped workflow, parsed once: PyYAML takes about a second on it.
    Nothing here changes what this returns; the negative controls edit a deep
    copy."""
    return yaml.safe_load(WORKFLOW.read_text())


def _workflow_call_inputs(wf):
    # PyYAML reads the bare `on:` key as the boolean True.
    on = wf.get("on", wf.get(True))
    return on["workflow_call"]["inputs"]


# --- A reader for the `if:` conditions ---------------------------------------
# It covers what these conditions use: || && ! == != ( ), 'strings', the three
# contexts below, format('{0}', x) and always(), cancelled(), failure().
# Anything else raises, wherever it stands in the condition, so one this
# cannot read turns the test red instead of passing unread. That includes an
# explicit success(): only the implicit one is modelled.
STATUS_FUNCTIONS = ("always", "cancelled", "success", "failure")
FUNCTION_ARGS = {"always": 0, "cancelled": 0, "failure": 0, "format": 2}
CONTEXT = {
    "needs.detect.result": lambda run: run.detect,
    "needs.detect.outputs.language": lambda run: run.language,
    "inputs.pinned_gate_files": lambda run: run.pinned,
}
# The language the `detect` step is told is read with these contexts instead,
# over a Start, not a Run. Each table of contexts is closed: a condition that
# named `github.repository` would be one this reader cannot read, and so
# would a language that named `needs.detect.result` or another input. One
# that depended on the caller's `working_directory`, say, could drop the
# language a caller names, and no Start here sets a working directory.
DETECT_CONTEXT = {
    "github.repository": lambda start: start.repository,
    "inputs.language": lambda start: start.language,
}
_TOKEN = re.compile(
    r"\s*(?:(?P<op>\|\||&&|==|!=|!|\(|\)|,)"
    r"|'(?P<str>(?:[^']|'')*)'"
    r"|(?P<name>[A-Za-z_][A-Za-z0-9_.-]*))"
)


class Unreadable(Exception):
    """The reader met syntax, a context or a function it does not model."""


def _tokens(text):
    text = text.strip()
    out, pos = [], 0
    while pos < len(text):
        m = _TOKEN.match(text, pos)
        if m is None:
            raise Unreadable(f"cannot read {text[pos:]!r}")
        pos = m.end()
        if m.group("op"):
            out.append(("op", m.group("op")))
        elif m.group("str") is not None:
            out.append(("str", m.group("str").replace("''", "'")))
        else:
            out.append(("name", m.group("name")))
    return out


class _Parser:
    """GitHub's precedence: `!`, then `==` `!=`, then `&&`, then `||`."""

    def __init__(self, tokens, names=frozenset(CONTEXT)):
        # `names`: the contexts this expression may read.
        self.tokens, self.i, self.names = tokens, 0, names

    def _peek(self):
        return self.tokens[self.i] if self.i < len(self.tokens) else (None, None)

    def _expect(self, op):
        if self._peek() != ("op", op):
            raise Unreadable(f"expected {op!r}, found {self._peek()[1]!r}")
        self.i += 1

    def parse(self):
        node = self._or()
        if self.i != len(self.tokens):
            raise Unreadable(f"unexpected {self._peek()[1]!r}")
        return node

    def _or(self):
        node = self._and()
        while self._peek() == ("op", "||"):
            self.i += 1
            node = ("or", node, self._and())
        return node

    def _and(self):
        node = self._equality()
        while self._peek() == ("op", "&&"):
            self.i += 1
            node = ("and", node, self._equality())
        return node

    def _equality(self):
        node = self._unary()
        while self._peek() in (("op", "=="), ("op", "!=")):
            kind = "eq" if self._peek()[1] == "==" else "ne"
            self.i += 1
            node = (kind, node, self._unary())
        return node

    def _unary(self):
        if self._peek() == ("op", "!"):
            self.i += 1
            return ("not", self._unary())
        return self._primary()

    def _primary(self):
        kind, value = self._peek()
        self.i += 1
        if (kind, value) == ("op", "("):
            node = self._or()
            self._expect(")")
            return node
        if kind == "str":
            return ("str", value)
        if kind != "name":
            raise Unreadable(f"unexpected {value!r}")
        if self._peek() != ("op", "("):
            if value not in self.names:
                raise Unreadable(f"unknown context {value!r}")
            return ("ctx", value)
        self.i += 1
        args = []
        while self._peek() != ("op", ")"):
            if args:
                self._expect(",")
            args.append(self._or())
        self.i += 1
        if FUNCTION_ARGS.get(value) != len(args):
            raise Unreadable(f"unknown function {value}()")
        return ("call", value, args)


def _names_a_status_function(tokens):
    return any(
        token[0] == "name"
        and token[1] in STATUS_FUNCTIONS
        and tokens[i + 1 : i + 2] == [("op", "(")]
        for i, token in enumerate(tokens)
    )


@functools.cache
def _parse(text, names=frozenset(CONTEXT)):
    """The expression of an `env:` value. The status functions belong to an
    `if:`, and GitHub refuses them anywhere else."""
    tokens = _tokens(text)
    if _names_a_status_function(tokens):
        raise Unreadable("a status function outside an `if:`")
    return _Parser(tokens, names).parse()


def _truthy(value):
    return value not in (False, None, "")


def _value(node, run, context=CONTEXT):
    kind = node[0]
    if kind == "str":
        return node[1]
    if kind == "ctx":
        return context[node[1]](run)
    if kind == "not":
        return not _truthy(_value(node[1], run, context))
    if kind == "and":
        left = _value(node[1], run, context)
        return _value(node[2], run, context) if _truthy(left) else left
    if kind == "or":
        left = _value(node[1], run, context)
        return left if _truthy(left) else _value(node[2], run, context)
    if kind in ("eq", "ne"):
        left, right = _value(node[1], run, context), _value(node[2], run, context)
        if not (isinstance(left, str) and isinstance(right, str)):
            # GitHub turns mismatched types into numbers. Nothing here may
            # depend on that.
            raise Unreadable(f"comparison of {left!r} with {right!r}")
        # GitHub ignores case when it compares strings.
        return (left.lower() == right.lower()) == (kind == "eq")
    name, args = node[1], [_value(arg, run, context) for arg in node[2]]
    if name == "always":
        return True
    if name == "cancelled":
        return run.cancelled
    if name == "failure":
        return run.detect == "failure"
    if args[0] != "{0}":
        raise Unreadable(f"format({args[0]!r}, ...)")
    return "" if args[1] is None else str(args[1])


def _expression(text):
    """The inside of a value that is exactly `${{ ... }}`, or None for a value
    with no `${{` in it. Nothing is stripped first: GitHub joins any text
    around a `${{ }}` with its result into one string. In an `if:` that string
    is never empty, so the condition is always true, and the trailing newline
    of an `if: >` is enough to do it. Such a value is refused, not read."""
    text = str(text)
    if "${{" not in text:
        return None
    if not (text.startswith("${{") and text.endswith("}}")):
        raise Unreadable(f"text around `${{{{ }}}}` makes the value a string: {text!r}")
    return text[3:-2]


@functools.cache
def _read_condition(condition):
    """A job's `if:` as (its tree, whether it names a status function, the
    strings it names). Read once per text: the checks below evaluate each
    condition in about two thousand run states."""
    inner = _expression(condition)
    tokens = _tokens(condition if inner is None else inner)
    strings = frozenset(token[1] for token in tokens if token[0] == "str")
    return _Parser(tokens).parse(), _names_a_status_function(tokens), strings


def starts(condition, run):
    """Whether a job with this `if:` starts in `run`. With no status function
    in the condition, GitHub evaluates `success() && (condition)`; with no
    condition at all, `success()`. That implicit success() is false when the
    needed job did not succeed and when the run is cancelled."""
    implicit_success = run.detect == "success" and not run.cancelled
    if condition is None:
        return implicit_success
    tree, names_a_status_function, _ = _read_condition(str(condition))
    result = _truthy(_value(tree, run))
    if not names_a_status_function:
        result = result and implicit_success
    return result


def _rendered(value, run, context=CONTEXT):
    """An `env:` value as the step receives it, read with `context`."""
    inner = _expression(value)
    if inner is None:
        return str(value)
    result = _value(_parse(inner, frozenset(context)), run, context)
    if result is None:
        return ""
    if isinstance(result, bool):
        return "true" if result else "false"
    return str(result)


def _run_script(script, env, files=None):
    """Run a `run:` step's script as GitHub runs a step that sets no `shell:`
    on a Linux runner, `bash -e {0}`. `files` are put in its working directory
    first: name -> text, or None for a folder. (returncode, output)."""
    with tempfile.TemporaryDirectory() as tmp:
        for name, content in (files or {}).items():
            if content is None:
                (pathlib.Path(tmp) / name).mkdir()
            else:
                (pathlib.Path(tmp) / name).write_text(content)
        path = pathlib.Path(tmp) / "step.sh"
        path.write_text(script)
        proc = subprocess.run(
            ["bash", "-e", str(path)],
            cwd=tmp,
            env={**os.environ, **env},
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=30,
        )
    return proc.returncode, proc.stdout + proc.stderr


_SCRIPT_RUNS = {}


def _first_step_run(step, run):
    env = {key: _rendered(value, run) for key, value in step.get("env", {}).items()}
    key = (step["run"], tuple(sorted(env.items())))
    if key not in _SCRIPT_RUNS:
        _SCRIPT_RUNS[key] = _run_script(step["run"], env)
    return _SCRIPT_RUNS[key]


def _is_the_guard(step):
    # Any key beyond these three could switch the step off or let the job
    # carry on past it: `if`, `continue-on-error`, `shell`, `working-directory`.
    return step.get("name") == GUARD_NAME and set(step) == {"name", "env", "run"}


# Stand-ins for the tools a test step calls: shell functions, defined ahead of
# its script. Each succeeds, except on the command that runs the tests, which
# exits as $TESTS_EXIT says. A stand-in answers to that command as shipped,
# argument for argument: `uv run --no-sync echo pytest -q` and
# `go test -run '^$' ./...` test nothing, and here they are no test run
# either. So a changed test command is reported until its stand-in is changed
# with it, on purpose. $TESTS_BY names whose run counts in this run: the tool
# this way in calls for, or "caller" for a caller's test_command. Every other
# stand-in succeeds, so a step that runs the wrong one passes when it must
# fail. `"$#:$*"` settles the arguments only while none of them has a space
# in it, so the caller's stand-in, whose first argument has one, compares
# them one by one. The two `.venv/bin` names are what `python -m venv` and
# pip leave behind where only requirements.txt exists. bash calls a function
# by such a name too, slashes and all, so they need no file here.
STAND_INS = """\
tests_by() { if [[ "$TESTS_BY" == "$1" ]]; then return "$TESTS_EXIT"; fi; }
uv() { if [[ "$#:$*" == "4:run --no-sync pytest -q" ]]; then tests_by uv; fi; }
function .venv/bin/pytest { if [[ "$#:$*" == "1:-q" ]]; then tests_by .venv/bin/pytest; fi; }
go() { if [[ "$#:$*" == "2:test ./..." ]]; then tests_by go; fi; }
npm() { if [[ "$#:$*" == "1:test" ]]; then tests_by npm; fi; }
bun() { if [[ "$#:$*" == "1:test" ]]; then tests_by bun; fi; }
pnpm() { if [[ "$#:$*" == "1:test" ]]; then tests_by pnpm; fi; }
yarn() { if [[ "$#:$*" == "1:test" ]]; then tests_by yarn; fi; }
callers_setup() { :; }
callers_tests() {
  if [[ "$#" == 2 && "$1" == "the suite" && "$2" == -x ]]; then tests_by caller; fi
}
python() { :; }
function .venv/bin/pip { :; }
"""
A_TEST_COMMAND = "a caller's test_command"
# A caller's command: two lines, and an argument with a space in it. The step
# has to run it whole, as a shell reads it. Flattened to one line, the first
# command takes the second as its arguments and no tests run. Split into
# words, the argument breaks in two. As one word it is no command at all.
CALLER = {
    "INPUT_TEST_COMMAND": 'callers_setup\ncallers_tests "the suite" -x',
    "TESTS_BY": "caller",
}


def _own(tool):
    """No test_command: the step's own command runs the tests, with `tool`."""
    return {"INPUT_TEST_COMMAND": "", "TESTS_BY": tool}


# layout -> (the manifests found, the tool that then runs the tests). Every
# manifest the Python step looks for is there in one layout and missing in
# another.
PYTHON_LAYOUTS = {
    "pyproject.toml": (("pyproject.toml",), "uv"),
    "pyproject.toml with requirements files": (
        ("pyproject.toml", "requirements.txt", "requirements-dev.txt"),
        "uv",
    ),
    "requirements.txt": (("requirements.txt",), ".venv/bin/pytest"),
}
# What an earlier step leaves in $RUNNER_TEMP for a caller that sets
# use_pat_for_git_deps. The step exports it to git, then deletes it.
CREDENTIAL = "cross-org-gitconfig"
JS_RUNNERS = ("npm", "bun", "pnpm", "yarn")
# job -> every way into its test step that has tests to run: (as reported, the
# step's environment, the files it finds). The step's own command and a
# caller's test_command, each with every Python layout and every JS runner: a
# test_command honoured for one layout or one runner only runs the wrong suite
# for the callers on another. Then each branch of the Python step once more,
# with the git credential in place.
TEST_STEP_RUNS = {
    "run-python": (
        *(
            (layout, _own(tool), found)
            for layout, (found, tool) in PYTHON_LAYOUTS.items()
        ),
        (f"{A_TEST_COMMAND}, no manifest", CALLER, ()),
        *(
            (f"{A_TEST_COMMAND}, {layout}", CALLER, found)
            for layout, (found, _) in PYTHON_LAYOUTS.items()
        ),
        (
            "pyproject.toml, with the git credential",
            _own("uv"),
            ("pyproject.toml", CREDENTIAL),
        ),
        (
            "requirements.txt, with the git credential",
            _own(".venv/bin/pytest"),
            ("requirements.txt", CREDENTIAL),
        ),
        (f"{A_TEST_COMMAND}, with the git credential", CALLER, (CREDENTIAL,)),
    ),
    "run-go": (
        ("go test", _own("go"), ()),
        (A_TEST_COMMAND, CALLER, ()),
    ),
    "run-js": (
        *((runner, _own(runner) | {"RUNNER": runner}, ()) for runner in JS_RUNNERS),
        *(
            (f"{A_TEST_COMMAND}, {runner}", CALLER | {"RUNNER": runner}, ())
            for runner in JS_RUNNERS
        ),
    ),
}
# The one way in with nothing to test. The step must fail there, whatever
# $TESTS_EXIT says: no command runs any tests.
NOTHING_TO_TEST = {
    "run-python": (
        "no pyproject.toml, no requirements.txt, no test_command",
        _own("uv"),
        (),
    ),
}
# Every status pytest gives a run that did not pass: 1 tests failed, 2
# interrupted or not collected (an import error), 3 internal error, 4 wrong
# usage, 5 no tests collected. A step that forgives one of them reports a pass
# with no test result behind it, and `|| [[ $? == 5 ]]` is a known way to
# quiet a repo that has no tests yet. `go test` and the JS runners are tried
# with the same five.
TESTS_DID_NOT_PASS = (1, 2, 3, 4, 5)


# Runs test-step.sh once for each status the tests may exit with, each time as
# GitHub runs a step and in a folder of its own, and says which statuses left
# the step passing. One folder for all of them would let what an earlier run
# left behind fail a later one, and hide a failure the step swallowed.
EVERY_EXIT = f"""\
for status in 0 {" ".join(map(str, TESTS_DID_NOT_PASS))}; do
  if (cd "$status" && TESTS_EXIT=$status bash -e ../test-step.sh) > /dev/null 2>&1; then
    echo "passes:$status"
  fi
done
"""


def _test_step_passes(step, way_in):
    """The statuses the tests can exit with, among 0 and TESTS_DID_NOT_PASS,
    that leave a job's test step passing when it is entered one way (a row of
    TEST_STEP_RUNS)."""
    _, env, found = way_in
    files = {"test-step.sh": STAND_INS + step["run"]}
    for status in (0, *TESTS_DID_NOT_PASS):
        files[str(status)] = None
        files |= {f"{status}/{name}": "" for name in found}
    env = {"RUNNER_TEMP": ".", **env}
    key = (EVERY_EXIT, tuple(sorted(env.items())), tuple(files.items()))
    if key not in _SCRIPT_RUNS:
        _SCRIPT_RUNS[key] = _run_script(EVERY_EXIT, env, files)
    # Lines of this shape only: a shell may print a warning of its own.
    return {
        int(status)
        for status in re.findall(r"^passes:(\d+)$", _SCRIPT_RUNS[key][1], re.M)
    }


def _commands(script):
    """A script's lines, without indentation, blank lines and comment lines."""
    lines = (line.strip() for line in script.splitlines())
    return [line for line in lines if line and not line.startswith("#")]


def outcome(wf, job, run):
    """What `job` does in `run`: "off", "fails" or "tests" (see TABLE). What a
    job goes on to after "tests" is `_test_step_problems`' business."""
    spec = wf["jobs"][job]
    if not starts(spec.get("if"), run):
        return "off"
    first = spec["steps"][0]
    if _is_the_guard(first) and _first_step_run(first, run)[0] != 0:
        return "fails"
    return "tests"


def _describe(run):
    pinned = "set" if run.pinned else "unset"
    return (
        f"detect={run.detect!r} language={run.language!r} "
        f"run cancelled={run.cancelled} pinned gates {pinned}"
    )


def _shape_problems(wf):
    """What surrounds the conditions and the first step."""
    out = []
    # A `shell:` default such as `true {0}` would run no script at all.
    if "defaults" in wf:
        out.append("the workflow must not set defaults")
    jobs = wf["jobs"]
    for job, name in JOB_NAMES.items():
        spec = jobs[job]
        if spec.get("name") != name:
            out.append(f"{job} is named {spec.get('name')!r}, not {name!r}")
        for key in ("defaults", "strategy", "continue-on-error"):
            if key in spec:
                out.append(f"{job} must not set {key}")

    if jobs["detect"].get("timeout-minutes") != DETECT_TIMEOUT:
        out.append(
            f"detect: timeout-minutes is {jobs['detect'].get('timeout-minutes')!r}, "
            f"not {DETECT_TIMEOUT!r}"
        )
    spec = _workflow_call_inputs(wf).get("timeout_minutes") or {}
    if {key: spec.get(key) for key in TIMEOUT_INPUT} != TIMEOUT_INPUT:
        out.append(f"input timeout_minutes must be {TIMEOUT_INPUT}, not {spec!r}")

    for job, language in TEST_JOBS.items():
        spec = jobs[job]
        if spec.get("timeout-minutes") != TEST_TIMEOUT:
            out.append(
                f"{job}: timeout-minutes is {spec.get('timeout-minutes')!r}, "
                f"not {TEST_TIMEOUT!r}"
            )
        # The reader models one needed job. A second one would change what
        # the implicit success() means.
        if spec.get("needs") not in ("detect", ["detect"]):
            out.append(f"{job} must need `detect` and nothing else")
        first = spec["steps"][0]
        if first.get("name") != GUARD_NAME:
            out.append(f"{job}: the first step must be {GUARD_NAME!r}")
        elif not _is_the_guard(first):
            out.append(
                f"{job}: the first step may only have name, env and run, "
                f"not {sorted(first)}"
            )
        elif first["env"] != _guard_env(language):
            out.append(f"{job}: the first step's env is {first['env']!r}")
    return out


def _behaviour_problems(wf):
    """The conditions and the first step, state by state."""
    out = []

    def check(run, wanted):
        for job, want in zip(TEST_JOBS, wanted, strict=True):
            got = outcome(wf, job, run)
            if got != want:
                out.append(f"{job} is {got!r}, wanted {want!r}, with {_describe(run)}")

    for job in TEST_JOBS:
        condition = wf["jobs"][job].get("if")
        if condition is not None:
            strings = _read_condition(str(condition))[2]
            for extra in sorted(strings - IF_STRINGS):
                out.append(f"{job}: `if:` names {extra!r}")
    for run, wanted in TABLE:
        check(run, wanted)
    for cancelled in (False, True):
        for pinned in ANY_PINNED:
            for detect in NOT_SUCCESS:
                for language in A_FEW_LANGUAGES:
                    check(Run(detect, language, cancelled, pinned), ALL_FAIL)
            for language in NO_JOB_TESTS:
                check(Run("success", language, cancelled, pinned), ALL_FAIL)
    # The point of it all: in a run that was not cancelled, the three jobs are
    # never all off.
    conditions = [wf["jobs"][job].get("if") for job in TEST_JOBS]
    for detect in ("success", *NOT_SUCCESS):
        for language in ANY_LANGUAGE:
            for pinned in ANY_PINNED:
                run = Run(detect, language, False, pinned)
                if not any(starts(condition, run) for condition in conditions):
                    out.append(f"no job starts with {_describe(run)}")
    return out


def _test_step_problems(wf):
    """The step that runs the tests: last in its job, never skipped, and
    failing whenever the tests do not pass."""
    out = []
    for job, wanted in TEST_STEP.items():
        last = wf["jobs"][job]["steps"][-1]
        rest = {key: value for key, value in last.items() if key != "run"}
        if last.get("name") != wanted["name"]:
            out.append(
                f"{job}: the last step must be {wanted['name']!r}, which runs the tests"
            )
        elif rest != wanted or "run" not in last:
            out.append(
                f"{job}: the test step, its script aside, must be {wanted!r}, not {rest!r}"
            )
        else:
            if _commands(last["run"]) != _commands(TEST_SCRIPT[job]):
                out.append(
                    f"{job}: the test step's script is not the one pinned here: "
                    "change TEST_SCRIPT with it, and what the runs below try"
                )
            for way_in in TEST_STEP_RUNS[job]:
                passes = _test_step_passes(last, way_in)
                forgiven = passes.intersection(TESTS_DID_NOT_PASS)
                if forgiven:
                    out.append(
                        f"{job}: the test step passes when the tests exit "
                        f"{min(forgiven)} ({way_in[0]})"
                    )
                # The positive control: the stand-ins do not fail every run.
                if 0 not in passes:
                    out.append(
                        f"{job}: the test step fails when the tests pass ({way_in[0]})"
                    )
            if job in NOTHING_TO_TEST and _test_step_passes(last, NOTHING_TO_TEST[job]):
                out.append(
                    f"{job}: the test step passes with nothing to test "
                    f"({NOTHING_TO_TEST[job][0]})"
                )
    return out


_DETECT_RUNS = {}


def _detect(wf, start):
    """What the shipped `detect` step reports in `start`: the language its
    script writes to the step's output, or "fails". The language it is told
    is rendered as GitHub renders it there, and the script runs in a checkout
    that holds `start.manifests` and nothing else."""
    step = wf["jobs"]["detect"]["steps"][-1]
    env = dict(DETECT_STEP_UNSET)
    if "INPUT_LANGUAGE" in step["env"]:
        env["INPUT_LANGUAGE"] = _rendered(
            step["env"]["INPUT_LANGUAGE"], start, DETECT_CONTEXT
        )
    key = (step["run"], tuple(sorted(env.items())), start.manifests)
    if key not in _DETECT_RUNS:
        with tempfile.TemporaryDirectory() as tmp:
            written = pathlib.Path(tmp) / "github_output"
            written.write_text("")
            rc, _ = _run_script(
                step["run"],
                env | {"GITHUB_OUTPUT": str(written)},
                dict.fromkeys(start.manifests, ""),
            )
            # A later line for the same output replaces an earlier one.
            languages = re.findall(r"^language=(.*)$", written.read_text(), re.M)
        _DETECT_RUNS[key] = "fails" if rc != 0 else (languages or [""])[-1]
    return _DETECT_RUNS[key]


def _describe_start(start):
    where = "this repository" if start.repository == THIS_REPO else "another repository"
    if start.language is None:
        who = f"on {where}'s own run"
    else:
        who = f"for a caller in {where} with language={start.language!r}"
    found = " and ".join(start.manifests) or "no manifest"
    return f"{who}, with {found} in the checkout"


def _detect_problems(wf):
    """What the `detect` step is told and what it then reports, start by
    start. Returns the problems and, for `_own_run_problems`, what the step
    reports on each of this repository's own runs: [(start, language)], empty
    when the step is not the one pinned here."""
    job = wf["jobs"]["detect"]
    step = job["steps"][-1]
    rest = {key: value for key, value in step.items() if key != "run"}
    rest["env"] = {
        key: value
        for key, value in (step.get("env") or {}).items()
        if key != "INPUT_LANGUAGE"
    }
    if rest != DETECT_STEP or "run" not in step:
        return [
            "detect: its last step, its script and INPUT_LANGUAGE aside, must be "
            f"{DETECT_STEP!r}, not {rest!r}"
        ], []
    out = []
    if job.get("outputs") != DETECT_OUTPUTS:
        out.append(
            f"detect: its outputs must be {DETECT_OUTPUTS!r}, not {job.get('outputs')!r}"
        )
    declared = _workflow_call_inputs(wf).get("language") or {}
    declared = {key: declared.get(key) for key in LANGUAGE_INPUT}
    if declared != LANGUAGE_INPUT:
        out.append(f"input language must be {LANGUAGE_INPUT}, not {declared}")
    if _commands(step["run"]) != _commands(DETECT_SCRIPT):
        out.append(
            "detect: its script is not the one pinned here: change DETECT_SCRIPT "
            "with it, and what the runs below try"
        )
    inner = _expression(step["env"].get("INPUT_LANGUAGE", ""))
    if inner is not None:
        strings = {token[1] for token in _tokens(inner) if token[0] == "str"}
        for extra in sorted(strings - LANGUAGE_STRINGS):
            out.append(f"detect: its language names {extra!r}")
    for start, want in DETECT_TABLE:
        got = _detect(wf, start)
        if got != want:
            out.append(
                f"detect reports {got!r}, wanted {want!r}, {_describe_start(start)}"
            )
    return out, [(start, _detect(wf, start)) for start in OWN_RUNS]


def _own_run_problems(wf, reports):
    """The point of it all: on this repository's own run the Python job, the
    one its ruleset requires, tests, whatever the checkout holds. `reports`
    is what `detect` reports on each such run (see `_detect_problems`)."""
    out = []
    for start, language in reports:
        if language == "fails":
            run = Run("failure", "", False, None)
        else:
            run = Run("success", language, False, None)
        for name, want in zip(TEST_JOBS, OWN_RUN_JOBS, strict=True):
            got = outcome(wf, name, run)
            if got != want:
                out.append(
                    f"{name} is {got!r}, wanted {want!r}, {_describe_start(start)}"
                )
    return out


def problems(wf) -> list:
    if set(wf["jobs"]) != set(JOB_NAMES):
        return [f"jobs are {sorted(wf['jobs'])}: a new job needs its own rows here"]
    out = _shape_problems(wf) + _test_step_problems(wf)
    # Two readings, each reported as its own when it fails: what `detect` is
    # told, then the conditions, which is all that `_own_run_problems` reads.
    own_runs = []
    try:
        found, own_runs = _detect_problems(wf)
        out += found
    except Unreadable as exc:
        out.append(
            f"cannot read the `detect` step's env ({exc}): change it, or teach "
            "this reader the syntax"
        )
    try:
        out += _behaviour_problems(wf) + _own_run_problems(wf, own_runs)
    except Unreadable as exc:
        out.append(
            f"cannot read a condition ({exc}): change it, or teach this reader the syntax"
        )
    return out


def test_shipped_workflow_fails_every_test_job_unless_a_language_was_detected():
    assert problems(_load()) == []


@pytest.mark.parametrize("result", NOT_SUCCESS)
def test_the_first_step_says_that_detection_did_not_succeed(result):
    for job, language in TEST_JOBS.items():
        step = _load()["jobs"][job]["steps"][0]
        # With this job's language already written, so only the result can
        # be what fails the step.
        rc, out = _first_step_run(step, Run(result, language, False))
        errors = [line for line in out.splitlines() if line.startswith("::error::")]
        assert rc != 0 and len(errors) == 1, f"{job}: rc={rc}\n{out}"
        assert f"'{result or 'unknown'}'" in errors[0], errors[0]
        assert "Detect language and runner" in errors[0], errors[0]


@pytest.mark.parametrize("language", NO_JOB_TESTS)
def test_the_first_step_says_that_no_job_tests_the_language(language):
    for job in TEST_JOBS:
        step = _load()["jobs"][job]["steps"][0]
        rc, out = _first_step_run(step, Run("success", language, False))
        errors = [line for line in out.splitlines() if line.startswith("::error::")]
        assert rc != 0 and len(errors) == 1, f"{job}: rc={rc}\n{out}"
        assert f"'{language}'" in errors[0], errors[0]
        assert "language: auto, python, go or js" in errors[0], errors[0]


def test_the_first_step_passes_for_its_own_language():
    """The positive control for the step itself: it does not fail every run."""
    for job, language in TEST_JOBS.items():
        step = _load()["jobs"][job]["steps"][0]
        for spelling in (language, language.upper()):
            rc, out = _first_step_run(step, Run("success", spelling, False))
            assert (rc, out) == (0, ""), f"{job} {spelling}: rc={rc}\n{out}"


def test_comments_and_indentation_in_a_pinned_script_are_not_a_change():
    """The positive control for TEST_SCRIPT and DETECT_SCRIPT: they do not
    report every edit."""
    wf = copy.deepcopy(_load())
    for job in (*TEST_JOBS, "detect"):
        step = wf["jobs"][job]["steps"][-1]
        lines = step["run"].splitlines()
        step["run"] = "\n".join(
            ["# why this step exists", "", *("    " + line for line in lines)]
        )
    assert problems(wf) == []


# --- Negative controls --------------------------------------------------------
# The conditions as they shipped before the fix, with no first step to fail
# the job.
BEFORE_THE_FIX = {
    "run-python": (
        "${{ !cancelled() && (needs.detect.outputs.language == 'python' "
        "|| format('{0}', inputs.pinned_gate_files) != '') }}"
    ),
    "run-go": "needs.detect.outputs.language == 'go'",
    "run-js": "needs.detect.outputs.language == 'js'",
}


def _as_before_the_fix(job):
    def mutate(wf):
        wf["jobs"][job]["if"] = BEFORE_THE_FIX[job]
        wf["jobs"][job]["steps"].pop(0)

    return mutate


def _set_if(job, condition):
    def mutate(wf):
        wf["jobs"][job]["if"] = condition

    return mutate


def _text_around_if(job, before="", after=""):
    def mutate(wf):
        wf["jobs"][job]["if"] = before + wf["jobs"][job]["if"] + after

    return mutate


def _first_step(job, **changes):
    def mutate(wf):
        wf["jobs"][job]["steps"][0].update(changes)

    return mutate


def _first_step_env(job, **changes):
    def mutate(wf):
        wf["jobs"][job]["steps"][0]["env"].update(changes)

    return mutate


def _first_step_script(job, old, new):
    def mutate(wf):
        step = wf["jobs"][job]["steps"][0]
        assert old in step["run"], f"the step no longer contains {old!r}"
        step["run"] = step["run"].replace(old, new)

    return mutate


def _moved_after_checkout(wf):
    steps = wf["jobs"]["run-js"]["steps"]
    steps.insert(1, steps.pop(0))


def _only_the_first_step(wf):
    del wf["jobs"]["run-js"]["steps"][1:]


def _test_step(job, **changes):
    def mutate(wf):
        wf["jobs"][job]["steps"][-1].update(changes)

    return mutate


def _test_step_script(job, old, new):
    def mutate(wf):
        step = wf["jobs"][job]["steps"][-1]
        assert old in step["run"], f"the step no longer contains {old!r}"
        step["run"] = step["run"].replace(old, new)

    return mutate


def _job_key(job, key, value):
    def mutate(wf):
        wf["jobs"][job][key] = value

    return mutate


def _detect_language(expression):
    """Hands the `detect` step another expression for its language."""

    def mutate(wf):
        wf["jobs"]["detect"]["steps"][-1]["env"]["INPUT_LANGUAGE"] = expression

    return mutate


def _detect_step(**changes):
    def mutate(wf):
        wf["jobs"]["detect"]["steps"][-1].update(changes)

    return mutate


def _detect_env(**changes):
    def mutate(wf):
        wf["jobs"]["detect"]["steps"][-1]["env"].update(changes)

    return mutate


def _detect_script(old, new):
    def mutate(wf):
        step = wf["jobs"]["detect"]["steps"][-1]
        assert old in step["run"], f"the step no longer contains {old!r}"
        step["run"] = step["run"].replace(old, new)

    return mutate


NO_SCRIPT_SHELL = {"run": {"shell": "true {0}"}}

# name -> (the edit, a piece of the problem it must be reported as)
MUTANTS = {
    "run-python as it was before the fix": (
        _as_before_the_fix("run-python"),
        "run-python is 'off', wanted 'fails', with detect='failure'",
    ),
    "run-go as it was before the fix": (
        _as_before_the_fix("run-go"),
        "run-go is 'off', wanted 'fails', with detect='failure'",
    ),
    "run-js as it was before the fix": (
        _as_before_the_fix("run-js"),
        "run-js is 'off', wanted 'fails', with detect='failure'",
    ),
    "the new condition, but no first step": (
        lambda wf: wf["jobs"]["run-go"]["steps"].pop(0),
        "run-go is 'tests', wanted 'fails', with detect='failure'",
    ),
    "first step moved after the checkout": (
        _moved_after_checkout,
        "run-js: the first step must be",
    ),
    "first step given an `if:`": (
        _first_step("run-python", **{"if": "${{ needs.detect.result == 'failure' }}"}),
        "run-python: the first step may only have name, env and run",
    ),
    "first step given a shell that runs no script": (
        _first_step("run-js", shell="true {0}"),
        "run-js: the first step may only have name, env and run",
    ),
    "first step allowed to fail": (
        _first_step("run-go", **{"continue-on-error": True}),
        "run-go is 'tests', wanted 'fails', with detect='failure'",
    ),
    "first step fails only on a `failure` result": (
        _first_step_script("run-js", '!= "success"', '== "failure"'),
        "run-js is 'tests', wanted 'fails', with detect='cancelled' language='js'",
    ),
    "first step accepts any language": (
        _first_step_script("run-go", '!= "true"', '== "no"'),
        "run-go is 'tests', wanted 'fails', with detect='success' language=''",
    ),
    "first step compares the language with another job's": (
        _first_step_env(
            "run-go", CHOSE_THIS_JOB="${{ needs.detect.outputs.language == 'js' }}"
        ),
        "run-go: the first step's env is",
    ),
    "first step handed a fixed `success`": (
        _first_step_env("run-js", DETECT_RESULT="success"),
        "run-js is 'tests', wanted 'fails', with detect='failure' language='js'",
    ),
    "job allowed to fail": (
        _job_key("run-python", "continue-on-error", True),
        "run-python must not set continue-on-error",
    ),
    "every step after the first deleted: a green job that tested nothing": (
        _only_the_first_step,
        "run-js: the last step must be 'Install deps and run tests'",
    ),
    "test step switched off": (
        _test_step("run-js", **{"if": False}),
        "run-js: the test step, its script aside, must be",
    ),
    "test step allowed to fail": (
        _test_step("run-go", **{"continue-on-error": True}),
        "run-go: the test step, its script aside, must be",
    ),
    "test step handed a command of its own, not the caller's": (
        _test_step("run-go", env={"INPUT_TEST_COMMAND": "true"}),
        "run-go: the test step, its script aside, must be",
    ),
    "a failing `go test` swallowed": (
        _test_step_script("run-go", "go test ./...", "go test ./... || true"),
        "run-go: the test step passes when the tests exit 1 (go test)",
    ),
    "a failing test_command swallowed": (
        _test_step_script(
            "run-python",
            'eval "$INPUT_TEST_COMMAND"',
            'eval "$INPUT_TEST_COMMAND" || true',
        ),
        "run-python: the test step passes when the tests exit 1 "
        "(a caller's test_command, no manifest)",
    ),
    "a caller's test_command ignored": (
        _test_step_script("run-go", 'eval "$INPUT_TEST_COMMAND"', "go test ./..."),
        "run-go: the test step passes when the tests exit 1 (a caller's test_command)",
    ),
    "an install where the tests were": (
        _test_step_script("run-js", '"$RUNNER" test', '"$RUNNER" install test'),
        "run-js: the test step passes when the tests exit 1 (npm)",
    ),
    "one runner's tests dropped": (
        _test_step_script(
            "run-js", '"$RUNNER" test', '[[ "$RUNNER" == pnpm ]] || "$RUNNER" test'
        ),
        "run-js: the test step passes when the tests exit 1 (pnpm)",
    ),
    "a failure swallowed where only requirements.txt exists": (
        _test_step_script(
            "run-python", ".venv/bin/pytest -q", ".venv/bin/pytest -q || true"
        ),
        "run-python: the test step passes when the tests exit 1 (requirements.txt)",
    ),
    "words that name the tests, and no test run": (
        _test_step_script(
            "run-python",
            "uv run --no-sync pytest -q",
            "uv run --no-sync echo pytest -q",
        ),
        "run-python: the test step passes when the tests exit 1 (pyproject.toml)",
    ),
    "a flag that leaves `go test` nothing to run": (
        _test_step_script("run-go", "go test ./...", "go test -run '^$' ./..."),
        "run-go: the test step passes when the tests exit 1 (go test)",
    ),
    "tests collected and not run, where only requirements.txt exists": (
        _test_step_script(
            "run-python", ".venv/bin/pytest -q", ".venv/bin/pytest -q --collect-only"
        ),
        "run-python: the test step passes when the tests exit 1 (requirements.txt)",
    ),
    "a caller's test_command ignored where pyproject.toml exists": (
        _test_step_script(
            "run-python",
            'if [[ -n "$INPUT_TEST_COMMAND" ]]; then',
            'if [[ -n "$INPUT_TEST_COMMAND" && ! -f pyproject.toml ]]; then',
        ),
        "run-python: the test step passes when the tests exit 1 "
        "(a caller's test_command, pyproject.toml)",
    ),
    "a caller's test_command honoured for npm only": (
        _test_step_script(
            "run-js",
            'if [[ -n "$INPUT_TEST_COMMAND" ]]; then',
            'if [[ -n "$INPUT_TEST_COMMAND" && "$RUNNER" == npm ]]; then',
        ),
        "run-js: the test step passes when the tests exit 1 "
        "(a caller's test_command, bun)",
    ),
    "a run that collects no tests counted as a pass": (
        _test_step_script(
            "run-python",
            "uv run --no-sync pytest -q",
            "uv run --no-sync pytest -q || [[ $? == 5 ]]",
        ),
        "run-python: the test step passes when the tests exit 5 (pyproject.toml)",
    ),
    "the same where only requirements.txt exists": (
        _test_step_script(
            "run-python", ".venv/bin/pytest -q", ".venv/bin/pytest -q || [[ $? == 5 ]]"
        ),
        "run-python: the test step passes when the tests exit 5 (requirements.txt)",
    ),
    "a Python repo with nothing to test waved through": (
        _test_step_script("run-python", "exit 1", "exit 0"),
        "run-python: the test step passes with nothing to test",
    ),
    "an argument added to a caller's test_command": (
        _test_step_script(
            "run-go",
            'eval "$INPUT_TEST_COMMAND"',
            'eval "$INPUT_TEST_COMMAND --collect-only"',
        ),
        "run-go: the test step passes when the tests exit 1 (a caller's test_command)",
    ),
    "a caller's test_command split into words, quotes and all": (
        _test_step_script(
            "run-python", 'eval "$INPUT_TEST_COMMAND"', "$INPUT_TEST_COMMAND"
        ),
        "run-python: the test step passes when the tests exit 1 "
        "(a caller's test_command, no manifest)",
    ),
    "a caller's test_command run as one word": (
        _test_step_script(
            "run-js", 'eval "$INPUT_TEST_COMMAND"', '"$INPUT_TEST_COMMAND"'
        ),
        "run-js: the test step fails when the tests pass (a caller's test_command, npm)",
    ),
    "every runner's tests run with npm": (
        _test_step_script("run-js", '"$RUNNER" test', "npm test"),
        "run-js: the test step passes when the tests exit 1 (bun)",
    ),
    "a failure swallowed, then a command that works only once": (
        _test_step_script(
            "run-go", "go test ./...", "go test ./... || true\n  mkdir out"
        ),
        "run-go: the test step passes when the tests exit 1 (go test)",
    ),
    "a job that stops once it has the git credential": (
        _test_step_script(
            "run-python",
            'export GIT_CONFIG_GLOBAL="$CROSS_ORG_GITCONFIG"',
            'export GIT_CONFIG_GLOBAL="$CROSS_ORG_GITCONFIG"; exit 0',
        ),
        "run-python: the test step passes when the tests exit 1 "
        "(pyproject.toml, with the git credential)",
    ),
    "a variable that leaves pytest nothing to run": (
        _test_step_script(
            "run-python",
            "uv run --no-sync pytest -q",
            "PYTEST_ADDOPTS=--collect-only uv run --no-sync pytest -q",
        ),
        "run-python: the test step's script is not the one pinned here",
    ),
    "a new layout that installs and tests nothing": (
        _test_step_script(
            "run-python",
            "elif [[ -f requirements.txt ]]; then",
            "elif [[ -f setup.py ]]; then\n  uv pip install .\n"
            "elif [[ -f requirements.txt ]]; then",
        ),
        "run-python: the test step's script is not the one pinned here",
    ),
    "a caller's test_command flattened to one line": (
        _test_step_script(
            "run-go",
            'eval "$INPUT_TEST_COMMAND"',
            'INPUT_TEST_COMMAND=$(echo $INPUT_TEST_COMMAND)\n  eval "$INPUT_TEST_COMMAND"',
        ),
        "run-go: the test step passes when the tests exit 1 (a caller's test_command)",
    ),
    "a caller's test_command given to eval without its quotes": (
        _test_step_script(
            "run-python", 'eval "$INPUT_TEST_COMMAND"', "eval $INPUT_TEST_COMMAND"
        ),
        "run-python: the test step passes when the tests exit 1 "
        "(a caller's test_command, no manifest)",
    ),
    "the caller's words, divided into other arguments": (
        _test_step_script(
            "run-js", 'eval "$INPUT_TEST_COMMAND"', 'callers_tests the "suite -x"'
        ),
        "run-js: the test step passes when the tests exit 1 "
        "(a caller's test_command, npm)",
    ),
    "tests run by a tool with no stand-in here": (
        _test_step_script("run-go", "go test ./...", "no-such-test-tool ./..."),
        "run-go: the test step fails when the tests pass (go test)",
    ),
    "job given a matrix": (
        _job_key("run-go", "strategy", {"matrix": {"n": [1]}}),
        "run-go must not set strategy",
    ),
    "job given a shell that runs no script": (
        _job_key("run-go", "defaults", NO_SCRIPT_SHELL),
        "run-go must not set defaults",
    ),
    "workflow given a shell that runs no script": (
        lambda wf: wf.__setitem__("defaults", NO_SCRIPT_SHELL),
        "the workflow must not set defaults",
    ),
    "job renamed: the required check would never report": (
        _job_key("run-go", "name", "Tests (Golang)"),
        "run-go is named 'Tests (Golang)'",
    ),
    "`!cancelled()` in front: a cancelled run skips again": (
        _set_if(
            "run-go",
            "${{ !cancelled() && (needs.detect.result != 'success' "
            "|| needs.detect.outputs.language == 'go') }}",
        ),
        "run-go is 'off', wanted 'fails', with detect='cancelled' language='' "
        "run cancelled=True",
    ),
    "only a `failure` result counted": (
        _set_if(
            "run-js",
            "${{ always() && (needs.detect.result == 'failure' "
            "|| (!cancelled() && needs.detect.outputs.language == 'js')) }}",
        ),
        "run-js is 'off', wanted 'fails', with detect='cancelled'",
    ),
    "`failure()` in place of the result": (
        _set_if("run-go", "${{ failure() || needs.detect.outputs.language == 'go' }}"),
        "run-go is 'off', wanted 'fails', with detect='cancelled'",
    ),
    "a language no job tests starts no job": (
        _set_if(
            "run-go",
            "${{ always() && (needs.detect.result != 'success' "
            "|| (!cancelled() && needs.detect.outputs.language == 'go')) }}",
        ),
        "run-go is 'off', wanted 'fails', with detect='success' language=''",
    ),
    "one more language excused from the rule": (
        _set_if(
            "run-go",
            "${{ always() && (needs.detect.result != 'success' "
            "|| (needs.detect.outputs.language != 'python' "
            "&& needs.detect.outputs.language != 'go' "
            "&& needs.detect.outputs.language != 'js' "
            "&& needs.detect.outputs.language != 'kotlin') "
            "|| (!cancelled() && needs.detect.outputs.language == 'go')) }}",
        ),
        "run-go: `if:` names 'kotlin'",
    ),
    "every job always starts: the wanted skip is lost": (
        _set_if("run-go", "${{ always() }}"),
        "run-go is 'fails', wanted 'off', with detect='success' language='python'",
    ),
    "a cancelled run still starts the tests": (
        _set_if(
            "run-go",
            "${{ always() && (needs.detect.result != 'success' "
            "|| needs.detect.outputs.language == 'go') }}",
        ),
        "run-go is 'tests', wanted 'off', with detect='success' language='go' "
        "run cancelled=True",
    ),
    "pinned gates clause dropped from run-python": (
        _set_if(
            "run-python",
            "${{ always() && (needs.detect.result != 'success' "
            "|| (needs.detect.outputs.language != 'python' "
            "&& needs.detect.outputs.language != 'go' "
            "&& needs.detect.outputs.language != 'js') "
            "|| (!cancelled() && needs.detect.outputs.language == 'python')) }}",
        ),
        "run-python is 'off', wanted 'fails', with detect='success' language='go' "
        "run cancelled=False pinned gates set",
    ),
    "`if:` reflowed with `>`: its trailing newline makes it always true": (
        _text_around_if("run-go", after="\n"),
        "cannot read a condition (text around `${{ }}` makes the value a string",
    ),
    "`if:` quoted with a space in front: always true as well": (
        _text_around_if("run-js", before=" "),
        "cannot read a condition (text around `${{ }}` makes the value a string",
    ),
    "a function the reader does not model": (
        _set_if("run-js", "${{ always() && contains(needs.detect.result, 'fail') }}"),
        "cannot read a condition (unknown function contains())",
    ),
    "an explicit success(), which may ignore a cancelled run": (
        _set_if(
            "run-js",
            "${{ always() && (needs.detect.result != 'success' "
            "|| (success() && needs.detect.outputs.language == 'js')) }}",
        ),
        "cannot read a condition (unknown function success())",
    ),
    "an unread function in a branch no state reaches": (
        _set_if("run-js", "${{ always() || contains('a', 'b') }}"),
        "cannot read a condition (unknown function contains())",
    ),
    "a second needed job": (
        _job_key("run-go", "needs", ["detect", "run-js"]),
        "run-go must need `detect` and nothing else",
    ),
    "a fourth job": (
        lambda wf: wf["jobs"].__setitem__("run-rust", {"runs-on": "ubuntu-latest"}),
        "a new job needs its own rows here",
    ),
    "time limit dropped from detect": (
        lambda wf: wf["jobs"]["detect"].pop("timeout-minutes"),
        "detect: timeout-minutes is None",
    ),
    "time limit dropped from a test job": (
        lambda wf: wf["jobs"]["run-js"].pop("timeout-minutes"),
        "run-js: timeout-minutes is None",
    ),
    "time limit input dropped": (
        lambda wf: _workflow_call_inputs(wf).pop("timeout_minutes"),
        "input timeout_minutes must be",
    ),
    "detect's language as it was before the fix: the checkout's, on this "
    "repository's own run": (
        _detect_language("${{ inputs.language || 'auto' }}"),
        "run-python is 'off', wanted 'tests', on this repository's own run, "
        "with package.json in the checkout",
    ),
    "the own-run rule under a repository name that is not this one": (
        _detect_language(
            "${{ inputs.language "
            "|| (github.repository == 'topcoder1/ci-workflow' && 'python') "
            "|| 'auto' }}"
        ),
        "run-python is 'off', wanted 'tests', on this repository's own run, "
        "with package.json in the checkout",
    ),
    "the own-run rule for a second repository as well": (
        _detect_language(
            "${{ inputs.language "
            "|| ((github.repository == 'topcoder1/ci-workflows' "
            "|| github.repository == 'someone/else') && 'python') "
            "|| 'auto' }}"
        ),
        "detect: its language names 'someone/else'",
    ),
    "the own-run rule names JS": (
        _detect_language(
            "${{ inputs.language "
            "|| (github.repository == 'topcoder1/ci-workflows' && 'js') "
            "|| 'auto' }}"
        ),
        "run-python is 'off', wanted 'tests', on this repository's own run, "
        "with pyproject.toml in the checkout",
    ),
    "Python for every repository: a caller's empty language no longer means auto": (
        _detect_language("${{ inputs.language || 'python' }}"),
        "detect reports 'python', wanted 'js', for a caller in another "
        "repository with language=''",
    ),
    "the own-run rule for every repository's own run": (
        _detect_language(
            "${{ inputs.language "
            "|| (github.repository != 'topcoder1/ci-workflows' && 'python') "
            "|| 'auto' }}"
        ),
        "detect reports 'python', wanted 'js', on another repository's own run",
    ),
    "`||` where the own-run rule has `&&`": (
        _detect_language(
            "${{ inputs.language "
            "|| (github.repository == 'topcoder1/ci-workflows' || 'python') "
            "|| 'auto' }}"
        ),
        "detect reports 'true', wanted 'python', on this repository's own run",
    ),
    "the own-run rule ahead of the language a caller names": (
        _detect_language(
            "${{ (github.repository == 'topcoder1/ci-workflows' && 'python') "
            "|| inputs.language || 'auto' }}"
        ),
        "detect reports 'python', wanted 'js', for a caller in this repository "
        "with language='js'",
    ),
    "a context this reader does not model, in detect's env": (
        _detect_language(
            "${{ inputs.language "
            "|| (github.repository_owner == 'topcoder1' && 'python') "
            "|| 'auto' }}"
        ),
        "cannot read the `detect` step's env (unknown context "
        "'github.repository_owner')",
    ),
    # No Start here sets a working directory, so the table would pass this
    # one unread: a caller with `working_directory: web` would lose the
    # language it names.
    "the language a caller names, kept only without a working directory": (
        _detect_language(
            "${{ (inputs.working_directory == '.' && inputs.language) "
            "|| (github.repository == 'topcoder1/ci-workflows' && 'python') "
            "|| 'auto' }}"
        ),
        "cannot read the `detect` step's env (unknown context "
        "'inputs.working_directory')",
    ),
    "a status function in detect's env, where GitHub refuses it": (
        _detect_language(
            "${{ inputs.language "
            "|| (always() && github.repository == 'topcoder1/ci-workflows' "
            "&& 'python') || 'auto' }}"
        ),
        "cannot read the `detect` step's env (a status function outside an `if:`)",
    ),
    "detect's language with text around it: a string, not the expression": (
        _detect_language(
            "${{ inputs.language "
            "|| (github.repository == 'topcoder1/ci-workflows' && 'python') "
            "|| 'auto' }}\n"
        ),
        "cannot read the `detect` step's env (text around `${{ }}` makes the "
        "value a string",
    ),
    "the manifests read although the language was given": (
        _detect_script(
            'elif [[ "$INPUT_LANGUAGE" == "auto" ]]; then',
            'elif [[ "$INPUT_LANGUAGE" == "auto" || -f package.json ]]; then',
        ),
        "run-python is 'off', wanted 'tests', on this repository's own run, "
        "with package.json in the checkout",
    ),
    # The next two pass every run here: no run puts a yarn.lock in the
    # checkout or names a branch. Only the pinned script reports them.
    "the language taken from a file that no run here tries": (
        _detect_script(
            'echo "language=$LANG" >> "$GITHUB_OUTPUT"',
            '[[ -f yarn.lock ]] && LANG="js"\n'
            'echo "language=$LANG" >> "$GITHUB_OUTPUT"',
        ),
        "detect: its script is not the one pinned here",
    ),
    "the language taken from the branch name": (
        _detect_script(
            'echo "language=$LANG" >> "$GITHUB_OUTPUT"',
            '[[ "${GITHUB_HEAD_REF:-}" == js/* ]] && LANG="js"\n'
            'echo "language=$LANG" >> "$GITHUB_OUTPUT"',
        ),
        "detect: its script is not the one pinned here",
    ),
    "detect's step given an `if:`": (
        _detect_step(**{"if": "${{ github.event_name == 'push' }}"}),
        "detect: its last step, its script and INPUT_LANGUAGE aside, must be",
    ),
    "detect's step allowed to fail": (
        _detect_step(**{"continue-on-error": True}),
        "detect: its last step, its script and INPUT_LANGUAGE aside, must be",
    ),
    "detect's step handed one more variable": (
        _detect_env(BASH_ENV="ci/detect-env.sh"),
        "detect: its last step, its script and INPUT_LANGUAGE aside, must be",
    ),
    "detect no longer looks in the caller's working_directory": (
        _detect_env(INPUT_WORKDIR="."),
        "detect: its last step, its script and INPUT_LANGUAGE aside, must be",
    ),
    "detect's output no longer what its step wrote": (
        lambda wf: wf["jobs"]["detect"]["outputs"].__setitem__("language", "js"),
        "detect: its outputs must be",
    ),
    "a `language:` left out by a caller no longer means auto": (
        lambda wf: _workflow_call_inputs(wf)["language"].__setitem__(
            "default", "python"
        ),
        "input language must be",
    ),
}


def test_each_reading_is_reported_as_its_own():
    """A job's `if:` that the reader cannot read is not blamed on the `detect`
    step's env, nor the other way round."""
    wf = copy.deepcopy(_load())
    _text_around_if("run-js", after="\n")(wf)
    found = problems(wf)
    assert any("cannot read a condition" in problem for problem in found), found
    assert not any("`detect` step's env" in problem for problem in found), found

    wf = copy.deepcopy(_load())
    _detect_language("${{ inputs.language || github.repository_owner }}")(wf)
    found = problems(wf)
    assert any("`detect` step's env" in problem for problem in found), found
    assert not any("cannot read a condition" in problem for problem in found), found


@pytest.mark.parametrize("mutate,reported_as", MUTANTS.values(), ids=MUTANTS.keys())
def test_checker_rejects_every_known_bad_shape(mutate, reported_as):
    """The checker must not go vacuous: each wrong edit is caught, and for the
    reason given, not for some other one."""
    wf = copy.deepcopy(_load())
    mutate(wf)
    found = problems(wf)
    assert any(reported_as in problem for problem in found), found
