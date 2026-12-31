"""Gate scripts fetched at run time live outside the caller's checkout.

pr-classify.yml and codex-review.yml fetch their scripts from this repository
and run them with node: classify.mjs and codex-gate.mjs, each importing
classifier-deps.mjs from beside itself. The caller's checkout is the PR's
tree, where the PR decides what every path holds, so the scripts go to a
directory each job makes for itself under RUNNER_TEMP.

For each workflow, the shipped fetch step and the step that runs the script,
in a fixture checkout with a stub `gh` that serves this repository's scripts:
1. A PR that commits entries at the scripts' own paths: only this
   repository's scripts run, and the verdict is theirs.
2. Control: without those entries, the same verdict.

The review gate's steps in both lanes fetch review-gate-lane.mjs and the
review-gate-core.mjs it imports (which Codex's cost gate, with a mode, imports
too) the same way, so they run here too, with the gate on in the base branch's
.github/risk-paths.yml, which the stub serves through the contents API.

The classifier, both review lanes and the gate fetch every script at the commit
their own workflow file runs at, so a caller on a ref that moves on its own
(`stable`) never runs an older workflow with main's newest scripts. A commit
that can't be told fetches nothing.
"""

import os
import re
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
SCRIPTS = ROOT / ".github" / "scripts"

STUB_GH = """#!/usr/bin/env bash
# Logs each call. Serves this repository's scripts for the contents API and a fixed file list
# for the pulls API (and the rules file, and an empty comment listing for the
# review gate's steps); anything else is a call the test does not model.
args="$*"
echo "$args" >> "$GH_LOG"
case "$args" in
  *"/contents/.github/scripts/"*)
    # The first FAILING_CALLS calls fail, as gh does on a 503: an error body on stdout, exit 1.
    if [ "$(grep -c "/contents/.github/scripts/" "$GH_LOG")" -le "${FAILING_CALLS:-0}" ]; then
      echo '{"message":"Service Unavailable","status":"503"}'; exit 1
    fi
    name="${args##*/contents/.github/scripts/}"
    # A contents answer as GitHub sends one: base64 content beside its size in bytes.
    f="$SCRIPTS_SOURCE/${name%%[? ]*}"
    printf '{"encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "$f" | tr -d ' ')" \\
      "$(base64 < "$f" | tr -d '\\n')" ;;
  *"/contents/.github/risk-paths.yml"*)
    # The rules, as the contents API returns a file: its size beside its bytes.
    if [ ! -f "$STUB_BASE_RULES" ]; then
      echo '{"message":"Not Found"}'; echo 'gh: Not Found (HTTP 404)' >&2; exit 1
    fi
    printf '{"encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "$STUB_BASE_RULES" | tr -d ' ')" \\
      "$(base64 < "$STUB_BASE_RULES" | tr -d '\\n')" ;;
  *"/issues/"*"/comments"*) echo '[[]]' ;;  # --paginate --slurp: one empty page
  *previous_filename*) ;;
  *"/pulls/"*"/files"*) printf '%s\\n' "$STUB_CHANGED" ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 64 ;;
esac
"""

# Runs, when imported, only if node loads it instead of this repository's
# classifier-deps.mjs.
OTHER_MODULE = """import { writeFileSync } from "node:fs";
writeFileSync(process.env.OTHER_MODULE_RAN, "ran\\n");
"""

LANES = {
    "pr-classify": {
        "workflow": "pr-classify.yml",
        "fetch": "Fetch classifier script and vendored deps from this reusable's repo",
        "run": "Compute highest-priority class",
        "script": "classify.mjs",
        # It checks nothing out: its rules come from the contents API too.
        "api_rules": "blocked:\n  - 'src/auth/**'\n",
        "verdict": "class=blocked",
    },
    "codex-review": {
        "workflow": "codex-review.yml",
        "fetch": "Fetch gate scripts",
        "run": "Codex cost gate",
        "script": "codex-gate.mjs",
        "risk_paths": "always_review:\n  - 'src/auth/**'\n",
        "verdict": "should_run=true",
    },
    # With the gate on, the cost gate reads always_review from the base
    # branch's file, which the mode step fetched: the checkout's lists
    # nothing, so only the base file's entry can run Codex.
    "codex-review, review gate on": {
        "workflow": "codex-review.yml",
        "fetch": "Fetch gate scripts",
        "between": [
            "Read the review gate's mode",
            "Read the PR's earlier Codex reviews",
        ],
        "run": "Codex cost gate",
        "script": "review-gate-lane.mjs",
        "also": ["review-gate-core.mjs"],
        "risk_paths": "always_review: []\n",
        "verdict": "skip_reason=always_review match (src/auth/session.py) — running Codex",
        "gate_on": True,
    },
    # The Claude lane's mode step fetches and runs the lane script itself.
    "claude-review, review gate on": {
        "workflow": "claude-review.yml",
        "fetch": "Read the review gate's mode",
        "run": None,
        "script": "review-gate-lane.mjs",
        "also": ["review-gate-core.mjs"],
        "risk_paths": "always_review: []\n",
        "verdict": "mode=enforce",
        "gate_on": True,
    },
}

BASE_RULES = "review_gate: enforce\nalways_review:\n  - 'src/auth/**'\n"


# The commit the run is for: a checkout would take it.
SHA = "0123456789abcdef0123456789abcdef01234567"
# The commit a reusable workflow's own file runs at, as its jobs see it; `github.workflow_sha` is
# the caller's. Read through JSON, as actionlint 1.7.12 doesn't know the field.
OWN_COMMIT = "${{ fromJSON(toJSON(job)).workflow_sha }}"
OWN_SHA = "c" * 40


def find_step(document, name):
    steps = [
        step
        for job in document["jobs"].values()
        for step in job.get("steps") or []
        if step.get("name") == name
    ]
    assert len(steps) == 1, f"expected one step named {name!r}"
    return steps[0]


def run_lane(tmp_path, lane, entries, api_rules=BASE_RULES, own_sha=OWN_SHA):
    """Run the lane's fetch step, then the step that runs its script, in a
    fixture checkout holding `entries`; return what the second step wrote to
    $GITHUB_OUTPUT and whether a module other than the fetched one ran.
    `api_rules` is the rules file the API serves, None for a repository
    without one; `own_sha` the commit the workflow says it runs at."""
    spec = LANES[lane]
    document = yaml.safe_load((WORKFLOWS / spec["workflow"]).read_text())
    repo = tmp_path / "checkout"
    repo.mkdir()
    if "risk_paths" in spec:
        (repo / ".github").mkdir()
        (repo / ".github" / "risk-paths.yml").write_text(spec["risk_paths"])
    for path, make in entries.items():
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        make(repo / path)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(exist_ok=True)
    (bin_dir / "gh").write_text(STUB_GH)
    (bin_dir / "gh").chmod(0o755)
    runner_temp = tmp_path / "runner-temp"
    runner_temp.mkdir()
    (runner_temp / "codex-gate-paths.txt").write_text("src/auth/session.py\n")
    github_env = tmp_path / "github-env"
    github_env.write_text("")
    marker = tmp_path / "other-module-ran"
    base_rules = tmp_path / "base-risk-paths.yml"
    if api_rules is not None:
        base_rules.write_text(api_rules)
    gate_on = {}
    if spec.get("gate_on"):
        # What the steps' env expressions give with a mode (see each step's env).
        gate_on = {
            "REPO": "acme/fixture",
            "BASE_REF": "main",
            "DEFAULT_BRANCH": "main",
            "RISK_PATHS_FILE": str(runner_temp / "review-gate" / "risk-paths.yml"),
            "CODEX_COMMENTS_FILE": str(runner_temp / "review-gate" / "codex-comments.json"),
        }
    environment = {
        **{k: v for k, v in os.environ.items() if not k.startswith("GIT_")},
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "SCRIPTS_SOURCE": str(SCRIPTS),
        "STUB_CHANGED": "src/auth/session.py",
        "OTHER_MODULE_RAN": str(marker),
        "RUNNER_TEMP": str(runner_temp),
        "GITHUB_ENV": str(github_env),
        "GITHUB_REPOSITORY": "acme/fixture",
        "GITHUB_SHA": SHA,
        "SCRIPTS_SHA": own_sha,
        "GH_LOG": str(tmp_path / "gh-log"),
        "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"),
        "GH_TOKEN": "stub",
        "PR": "7",
        "CHANGED_FILES_FILE": str(runner_temp / "codex-gate-paths.txt"),
        "DIFF_LINES": "100",
        "SIZE_THRESHOLD": "30",
        "STUB_BASE_RULES": str(base_rules),
        **gate_on,
    }
    output = tmp_path / "github-output"
    names = [spec["fetch"], *spec.get("between", []), spec["run"]]
    for name in [n for n in names if n is not None]:
        script = find_step(document, name)["run"]
        assert "${{" not in script, "an expression the fixture does not substitute"
        exported = dict(
            line.split("=", 1) for line in github_env.read_text().splitlines()
        )
        output.unlink(missing_ok=True)
        result = subprocess.run(
            ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
            cwd=repo,
            env={**environment, **exported, "GITHUB_OUTPUT": str(output)},
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
        )
        if result.returncode != 0:
            return None, marker.exists(), result.stdout + result.stderr
    return output.read_text(), marker.exists(), ""


def api_rules_of(lane):
    return LANES[lane].get("api_rules", BASE_RULES)


def entries_at_the_script_paths(lane):
    """The PR commits the script's own path as a link into a directory of its
    own, which also holds a classifier-deps.mjs (and any other module the
    lane's scripts import, each a module that marks it ran)."""
    entries = {
        "elsewhere/classifier-deps.mjs": lambda path: path.write_text(OTHER_MODULE),
    }
    for script in [LANES[lane]["script"], *LANES[lane].get("also", [])]:
        entries[f".github/scripts/{script}"] = (
            lambda path, script=script: path.symlink_to(f"../../elsewhere/{script}")
        )
        if script != LANES[lane]["script"]:
            entries[f"elsewhere/{script}"] = lambda path: path.write_text(OTHER_MODULE)
    entries[f"elsewhere/{LANES[lane]['script']}"] = lambda path: path.write_text(
        OTHER_MODULE
    )
    return entries


@pytest.mark.parametrize("lane", sorted(LANES))
def test_only_the_fetched_scripts_run(tmp_path, lane):
    output, other_ran, log = run_lane(
        tmp_path, lane, entries_at_the_script_paths(lane), api_rules_of(lane)
    )
    assert not other_ran, "a module from the PR's tree ran"
    assert output is not None, log
    assert LANES[lane]["verdict"] in output.splitlines(), output


@pytest.mark.parametrize("lane", sorted(LANES))
def test_without_those_entries_the_verdict_is_the_same(tmp_path, lane):
    # Control: the fixture's change reaches the verdict the test expects.
    output, other_ran, log = run_lane(tmp_path, lane, {}, api_rules_of(lane))
    assert not other_ran
    assert output is not None, log
    assert LANES[lane]["verdict"] in output.splitlines(), output


def test_the_classifier_reads_the_rules_at_the_runs_own_commit(tmp_path):
    output, _, log = run_lane(tmp_path, "pr-classify", {}, api_rules_of("pr-classify"))
    assert output == "class=blocked\n", log
    path = "repos/acme/fixture/contents/.github/risk-paths.yml"
    calls = (tmp_path / "gh-log").read_text().splitlines()
    assert [c for c in calls if path in c] == [f"api {path}?ref={SHA}"]


def test_the_classifier_refuses_a_repository_without_rules(tmp_path):
    """gh prints the error's JSON on stdout, so a careless read would keep it
    as the rules."""
    no_waiting(tmp_path)
    output, _, log = run_lane(tmp_path, "pr-classify", {}, api_rules=None)
    assert output is None
    assert "::error::.github/risk-paths.yml is missing" in log
    assert not (tmp_path / "checkout" / ".github" / "risk-paths.yml").exists()
    # Three tries: a passing API error must not turn a caller's check red.
    calls = (tmp_path / "gh-log").read_text()
    assert calls.count("/contents/.github/risk-paths.yml?ref=") == 3


# --- at which commit ------------------------------------------------------------------


FOUR = ("claude-review.yml", "codex-review.yml", "pr-classify.yml", "review-gate.yml")


def script_fetches():
    """(workflow, step) for each step of these four workflows that fetches a script."""
    found = []
    for name in FOUR:
        for job in yaml.safe_load((WORKFLOWS / name).read_text())["jobs"].values():
            for step in job.get("steps") or []:
                if "contents/.github/scripts/" in step.get("run", ""):
                    found.append((name, step))
    return found


def test_every_script_is_fetched_at_a_named_commit():
    fetches = script_fetches()
    # Written out: a fetch that moved to another call would drop out of the scan.
    assert sorted((name, step["name"]) for name, step in fetches) == [
        ("claude-review.yml", "Read the review gate's mode"),
        ("codex-review.yml", "Fetch gate scripts"),
        ("codex-review.yml", "Fetch the verdict script"),
        ("codex-review.yml", "Read the review gate's mode"),
        ("codex-review.yml", "Write the review gate's lane result"),
        ("pr-classify.yml", LANES["pr-classify"]["fetch"]),
        ("review-gate.yml", "Fetch gate scripts"),
        ("review-gate.yml", "Fetch gate scripts"),
        ("review-gate.yml", "Fetch the re-check scripts"),
        ("review-gate.yml", "Fetch the re-check scripts"),
    ]
    for name, step in fetches:
        calls = re.findall(r"contents/\.github/scripts/[^\"\s]*", step["run"])
        assert calls and all(call.endswith("?ref=${SCRIPTS_SHA}") for call in calls), (name, step["name"])
        if name != "review-gate.yml":  # the gate resolves one commit for all its jobs
            assert step["env"]["SCRIPTS_SHA"] == OWN_COMMIT, (name, step["name"])


def script_calls(tmp_path):
    log = tmp_path / "gh-log"
    calls = log.read_text().splitlines() if log.exists() else []
    return [c for c in calls if "/contents/.github/scripts/" in c]


@pytest.mark.parametrize("lane", sorted(LANES))
def test_a_workflow_fetches_its_scripts_at_its_own_commit(tmp_path, lane):
    output, _, log = run_lane(tmp_path, lane, {}, api_rules_of(lane))
    assert output is not None, log
    calls = script_calls(tmp_path)
    assert calls and all(call.endswith(f"?ref={OWN_SHA}") for call in calls), calls


@pytest.mark.parametrize("sha", ["", "main", "c" * 39, "C" * 40, "c" * 40 + "\nmain"])
@pytest.mark.parametrize("lane", ["pr-classify", "codex-review", "claude-review, review gate on"])
def test_a_commit_that_cannot_be_told_fetches_nothing(tmp_path, lane, sha):
    output, _, log = run_lane(tmp_path, lane, {}, api_rules_of(lane), own_sha=sha)
    assert script_calls(tmp_path) == [], "never main's scripts in place of its own"
    if lane == "claude-review, review gate on":
        # The review itself still runs, and publishes no result for the gate to pass on.
        assert output == "mode=\n"
    else:
        assert output is None and "::error::could not tell which commit" in log


# These four workflows reach this repository in these two ways and no other.
OWN_REPO_CALL = re.compile(
    r'"repos/topcoder1/ci-workflows/(contents/\.github/scripts/[^"\s]*\?ref=\$\{SCRIPTS_SHA\}|commits/\$\{SCRIPTS_REF\})"'
)
# Anywhere else, only a message may name it ("of", "from" or "in" topcoder1/ci-workflows).
OWN_REPO = re.compile(r"(?<!\bof )(?<!\bfrom )(?<!\bin )topcoder1/ci-workflows(?!/blob/main/README\.md)")


def strings(value):
    if isinstance(value, str):
        return [value]
    values = value.values() if isinstance(value, dict) else value if isinstance(value, list) else []
    return [s for v in values for s in strings(v)]


def other_roads(text):
    """The steps (or jobs) of a workflow that name this repository for anything but a script at the
    workflow's own commit: an action, a called workflow, a checkout, a URL, a clone, a tarball."""
    document = yaml.safe_load(text)
    parts = [("env", document.get("env"))]
    for job_id, job in document["jobs"].items():
        parts.append((job_id, {key: value for key, value in job.items() if key != "steps"}))
        parts += [(step.get("name") or step.get("uses"), step) for step in job.get("steps") or []]
    found = []
    for name, part in parts:
        code = [line for s in strings(part) for line in s.splitlines() if not line.strip().startswith("#")]
        if any(OWN_REPO.search(OWN_REPO_CALL.sub("", line)) for line in code):
            found.append(name)
    return found


@pytest.mark.parametrize("name", FOUR)
def test_nothing_comes_from_this_repository_by_another_road(name):
    assert other_roads((WORKFLOWS / name).read_text()) == []


@pytest.mark.parametrize(
    "step",
    [
        {"uses": "topcoder1/ci-workflows/.github/actions/x@main"},
        {"uses": "actions/checkout@v4", "with": {"repository": "topcoder1/ci-workflows"}},
        {"run": "curl -fsSL https://raw.githubusercontent.com/topcoder1/ci-workflows/main/.github/scripts/x.mjs"},
        {"run": "git clone --depth 1 https://github.com/topcoder1/ci-workflows x"},
        {"run": "gh api repos/topcoder1/ci-workflows/tarball > x.tgz"},
        {"run": 'gh api "repos/topcoder1/ci-workflows/contents/.github/scripts/x.mjs"'},
        {"run": 'gh api "repos/topcoder1/ci-workflows/contents/.github/scripts/x.mjs?ref=main"'},
        {"run": 'gh api "repos/topcoder1/ci-workflows/contents/selftest/x.py?ref=${SCRIPTS_SHA}"'},
        {"run": "git clone git@github.com:topcoder1/ci-workflows.git x"},
        {"run": "gh repo clone topcoder1/ci-workflows x"},
        {"run": "gh run download 1 -R topcoder1/ci-workflows"},
        {"run": "repo=topcoder1/ci-workflows"},
        {"run": 'curl -fsSL "$URL"', "env": {"URL": "https://github.com/topcoder1/ci-workflows/raw/main/x"}},
    ],
)
def test_another_road_is_seen(step):
    assert other_roads(yaml.safe_dump({"jobs": {"a": {"steps": [{"name": "x", **step}]}}})) == ["x"]


def test_a_job_that_calls_another_workflow_of_this_repository_is_seen():
    job = {"uses": "topcoder1/ci-workflows/.github/workflows/x.yml@main"}
    assert other_roads(yaml.safe_dump({"jobs": {"a": job}})) == ["a"]


def no_waiting(tmp_path):
    (tmp_path / "bin").mkdir()
    (tmp_path / "bin" / "sleep").write_text("#!/bin/sh\n")
    (tmp_path / "bin" / "sleep").chmod(0o755)


@pytest.mark.parametrize("lane", sorted(LANES))
def test_two_failed_calls_in_a_row_stop_no_fetch(tmp_path, monkeypatch, lane):
    no_waiting(tmp_path)
    monkeypatch.setenv("FAILING_CALLS", "2")
    output, _, log = run_lane(tmp_path, lane, {}, api_rules_of(lane))
    assert output is not None, log
    assert LANES[lane]["verdict"] in output.splitlines(), output


def test_codex_refuses_to_run_on_a_script_that_three_tries_could_not_get(tmp_path, monkeypatch):
    no_waiting(tmp_path)
    monkeypatch.setenv("FAILING_CALLS", "99")
    output, _, log = run_lane(tmp_path, "codex-review", {}, api_rules_of("codex-review"))
    assert output is None and "::error::could not fetch a whole, non-empty codex-gate.mjs" in log
    assert len(script_calls(tmp_path)) == 3
