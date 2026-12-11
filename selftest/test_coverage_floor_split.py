"""Guard: coverage-floor.yml runs a pull request's code where it can steal nothing.

Until 2026-12-08 one job, "Measure coverage and enforce floor", checked out the
pull request, installed it, ran its tests, posted the PR comment and pushed the
seed branch. Its token held contents: write and pull-requests: write, and its
runner held AUTOMERGE_PAT and GIT_DEPS_PAT on every run: GitHub hands a job
every secret its steps name, and any step can read the runner's memory with
sudo (how the 2025 tj-actions/changed-files compromise, CVE-2025-30066, took
tokens). So a same-repo pull request's tests or build hooks could take a token
that writes and the fleet PAT.

The workflow now has five jobs. `measure` checks out and runs the pull
request's code with a token that can only read and names no secret.
`measure-git-deps` is that job plus the git-deps credential, in its place only
on a push to the default branch or for a caller that sets use_pat_for_git_deps
(an opt-in that exposes the forwarded PATs, as its description says). The jobs
that write check out no pull request: `enforce`, the required check "Measure
coverage and enforce floor", takes the measurement as data and posts the
comment; `seed` opens the seed PR on a push to main; `alert` keeps the
below-floor issue. A skipped required check counts as passing, so `enforce`
runs under `always()` and fails unless exactly one measuring job succeeded.

Pins, each against hardcoded expectations:
1. The jobs that run pull request code hold exactly `contents: read`;
   `measure` names no secret; `measure-git-deps` names only GIT_DEPS_PAT and
   AUTOMERGE_PAT, and only in its credential step.
2. Routing, evaluated (with the evaluator in
   test_claude_review_live_draft_gate.py): exactly one measuring job runs on
   every run, and a pull_request run takes the one without secrets unless the
   caller opts in.
3. The two measuring jobs are one job but for the two credential steps.
4. Only the jobs that check out no pull request hold a write scope: enforce
   and alert check out nothing, seed checks out the commit the floor was read
   from and runs only on a push to main. enforce asks for exactly contents:
   read and pull-requests: write, seed for exactly contents: write and
   pull-requests: write.
5. The verdict job keeps the required name and starts whatever the measuring
   jobs did; its first step, run as shipped, passes only when exactly one of
   them succeeded and handed over values of the right shape, and admits no
   other value.
6. seed and alert start only after a verdict that passed. Their `if:`s call a
   status function: the implicit success() counts every job upstream, and one
   measuring job always skips, so it would skip them on every run. The tests
   model it that way.

Negative controls: the shipped workflow with each guarded property undone, the
take step's script with each check removed, and the pre-split shape as a
fixture must each fail.
"""

import copy
import itertools
import os
import pathlib
import re
import subprocess
from types import SimpleNamespace

import pytest
import yaml

from selftest.test_claude_review_live_draft_gate import job_runs
from selftest.test_coverage_floor_script_inputs import write_scoped

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "coverage-floor.yml"

VERDICT = "Measure coverage and enforce floor"
MEASURING = ("measure", "measure-git-deps")
READ_ONLY = {"contents": "read"}
WRITERS = {"enforce", "seed", "alert"}
CREDENTIAL_STEP = "Configure scoped git credential for cross-org clones (Python only)"
SCRUB_STEP = "Scrub scoped git credential"
GIT_DEPS_SECRETS = {"GIT_DEPS_PAT", "AUTOMERGE_PAT"}
TAKE_STEP = "Take the measurement from the job that ran the tests"
# The routing conditions' test for a push to the default branch. The
# evaluator has no format(), so this exact text is swapped for a context value.
DEFAULT_BRANCH_REF = "format('refs/heads/{0}', github.event.repository.default_branch)"
RESULTS = ("success", "failure", "cancelled", "skipped")
SHA = "0123456789abcdef0123456789abcdef01234567"
OTHER_SHA = "fedcba9876543210fedcba9876543210fedcba98"

MEASURE_OUTPUTS = {
    "mode": "${{ steps.floor.outputs.mode }}",
    "current": "${{ steps.floor.outputs.current }}",
    "target": "${{ steps.floor.outputs.target }}",
    "last_bumped": "${{ steps.floor.outputs.last_bumped }}",
    "measured": "${{ steps.measure_fresh.outputs.measured || steps.measure_cached.outputs.measured }}",
    "test_exit": "${{ steps.measure_fresh.outputs.test_exit }}",
    "commit": "${{ steps.measure_cached.outputs.measured && github.sha || steps.checkout.outputs.commit }}",
    "floor_commit": "${{ steps.checkout.outputs.commit }}",
}
TAKE_ENV = {
    "MEASURE_JOB": "${{ needs.measure.result }}",
    "GIT_DEPS_JOB": "${{ needs.measure-git-deps.result }}",
    "MODE": "${{ needs.measure.outputs.mode || needs.measure-git-deps.outputs.mode }}",
    "CURRENT": "${{ needs.measure.outputs.current || needs.measure-git-deps.outputs.current }}",
    "TARGET": "${{ needs.measure.outputs.target || needs.measure-git-deps.outputs.target }}",
    "LAST_BUMPED": "${{ needs.measure.outputs.last_bumped || needs.measure-git-deps.outputs.last_bumped }}",
    "MEASURED": "${{ needs.measure.outputs.measured || needs.measure-git-deps.outputs.measured }}",
    "TEST_EXIT": "${{ needs.measure.outputs.test_exit || needs.measure-git-deps.outputs.test_exit }}",
    "COMMIT": "${{ needs.measure.outputs.commit || needs.measure-git-deps.outputs.commit }}",
    "FLOOR_COMMIT": "${{ needs.measure.outputs.floor_commit || needs.measure-git-deps.outputs.floor_commit }}",
}
SEED_ENV = {
    "MEASURED": "${{ needs.enforce.outputs.measured }}",
    "TARGET": "${{ needs.enforce.outputs.target }}",
    "INPUT_FLOOR_FILE": "${{ inputs.floor_file || '.coverage-floor' }}",
    "SEED_MIN": "${{ inputs.seed_minimum || '1.0' }}",
    "AUTOMERGE_PAT": "${{ secrets.AUTOMERGE_PAT }}",
    "TEST_EXIT": "${{ needs.enforce.outputs.test_exit }}",
}

EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.S)
SECRETS = re.compile(r"\bsecrets\b(?:\s*\.\s*([A-Za-z_][A-Za-z0-9_-]*))?")


def load():
    return yaml.safe_load(WORKFLOW.read_text())


def strings(node):
    """Every string in a parsed YAML node, mapping keys included."""
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for key, value in node.items():
            yield from strings(key)
            yield from strings(value)
    elif isinstance(node, list):
        for item in node:
            yield from strings(item)


def secrets_named(node):
    """The secrets a node's expressions name; '*' for the whole context."""
    return {
        match.group(1) or "*"
        for text in strings(node)
        for expr in EXPRESSION.findall(text)
        for match in SECRETS.finditer(expr)
    }


def step_label(step):
    return step.get("name") or step.get("uses") or step.get("id")


# --- 1. the jobs that run pull request code ------------------------------------


def pr_code_problems(workflow):
    jobs = workflow.get("jobs") or {}
    problems = []
    for job_id in MEASURING:
        if job_id not in jobs:
            problems.append(f"there is no {job_id} job")
        elif jobs[job_id].get("permissions") != READ_ONLY:
            problems.append(
                f"{job_id}: permissions {jobs[job_id].get('permissions')!r}, want exactly "
                f"{READ_ONLY!r}: it runs the pull request's code, which can use the token"
            )
    if "measure" in jobs and secrets_named(jobs["measure"]):
        problems.append(
            f"measure names {sorted(secrets_named(jobs['measure']))}: its runner would hold "
            "them while it runs the pull request's code"
        )
    if "measure-git-deps" in jobs:
        job = jobs["measure-git-deps"]
        around = {key: value for key, value in job.items() if key != "steps"}
        if secrets_named(around):
            problems.append(
                f"measure-git-deps names {sorted(secrets_named(around))} outside its steps"
            )
        for step in job.get("steps") or []:
            named = secrets_named(step)
            if named and step.get("name") != CREDENTIAL_STEP:
                problems.append(
                    f"measure-git-deps / {step_label(step)} names {sorted(named)}: only "
                    "the credential step may"
                )
            elif not named <= GIT_DEPS_SECRETS:
                problems.append(
                    f"measure-git-deps / {step_label(step)} names "
                    f"{sorted(named - GIT_DEPS_SECRETS)}, beyond the git-deps credentials"
                )
    return problems


def test_the_jobs_that_run_pull_request_code_can_steal_nothing():
    assert pr_code_problems(load()) == []


def test_the_secret_scan_sees_the_credential_step():
    """Positive control: a scan that finds no secret anywhere would pass the
    rule above vacuously."""
    steps = load()["jobs"]["measure-git-deps"]["steps"]
    (step,) = [s for s in steps if s.get("name") == CREDENTIAL_STEP]
    assert secrets_named(step) == GIT_DEPS_SECRETS
    assert secrets_named({"env": {"A": "${{ toJSON(secrets) }}"}}) == {"*"}
    assert secrets_named({"with": {"t": "${{ secrets['X'] }}"}}) == {"*"}


def _own_step(workflow, job_id, index):
    """A job's step as an object no other job shares: the measuring jobs share
    theirs through YAML aliases, which PyYAML loads as one object."""
    steps = workflow["jobs"][job_id]["steps"]
    steps[index] = copy.deepcopy(steps[index])
    return steps[index]


def _index(workflow, job_id, name):
    (index,) = [
        i
        for i, s in enumerate(workflow["jobs"][job_id]["steps"])
        if s.get("name") == name
    ]
    return index


def _measure_writes(w):
    w["jobs"]["measure"]["permissions"] = {"contents": "read", "pull-requests": "write"}


def _measure_contents_write(w):
    w["jobs"]["measure"]["permissions"] = {"contents": "write"}


def _measure_write_all(w):
    w["jobs"]["measure"]["permissions"] = "write-all"


def _measure_inherits(w):
    # The caller's grant, contents: write and pull-requests: write.
    del w["jobs"]["measure"]["permissions"]


def _git_deps_writes(w):
    w["jobs"]["measure-git-deps"]["permissions"] = {
        "contents": "read",
        "issues": "write",
    }


def _measure_step_names_a_secret(w):
    step = _own_step(w, "measure", _index(w, "measure", "Measure coverage"))
    step["env"]["PAT"] = "${{ secrets.AUTOMERGE_PAT }}"


def _measure_checkout_takes_a_pat(w):
    step = _own_step(w, "measure", 0)
    step["with"]["token"] = "${{ secrets.AUTOMERGE_PAT }}"


def _measure_job_env_names_the_context(w):
    w["jobs"]["measure"]["env"] = {"ALL": "${{ toJSON(secrets) }}"}


def _credential_step_back_in_measure(w):
    # The shape before the split: the credential step in the job every pull
    # request runs in.
    credential = w["jobs"]["measure-git-deps"]["steps"][
        _index(w, "measure-git-deps", CREDENTIAL_STEP)
    ]
    w["jobs"]["measure"]["steps"].insert(9, copy.deepcopy(credential))


def _git_deps_secret_beside_the_tests(w):
    step = _own_step(
        w, "measure-git-deps", _index(w, "measure-git-deps", "Measure coverage")
    )
    step["env"]["PAT"] = "${{ secrets.GIT_DEPS_PAT }}"


def _git_deps_names_another_secret(w):
    step = w["jobs"]["measure-git-deps"]["steps"][
        _index(w, "measure-git-deps", CREDENTIAL_STEP)
    ]
    step["env"]["KEY"] = "${{ secrets.ANTHROPIC_API_KEY }}"


@pytest.mark.parametrize(
    "mutate",
    [
        _measure_writes,
        _measure_contents_write,
        _measure_write_all,
        _measure_inherits,
        _git_deps_writes,
        _measure_step_names_a_secret,
        _measure_checkout_takes_a_pat,
        _measure_job_env_names_the_context,
        _credential_step_back_in_measure,
        _git_deps_secret_beside_the_tests,
        _git_deps_names_another_secret,
    ],
)
def test_the_pull_request_code_guard_catches_each_regression(mutate):
    workflow = load()
    mutate(workflow)
    assert pr_code_problems(workflow), f"{mutate.__name__} went unnoticed"


# The pre-split shape, reduced to what this guard reads: one job that runs
# the pull request's code with the caller's write grant, and names both PATs.
OLD_SHAPE = {
    "jobs": {
        "measure": {
            "name": VERDICT,
            "permissions": {"contents": "write", "pull-requests": "write"},
            "steps": [
                {
                    "uses": "actions/checkout@v7",
                    "with": {"token": "${{ github.token }}"},
                },
                {
                    "name": CREDENTIAL_STEP,
                    "env": {
                        "CROSS_ORG_PAT": "${{ secrets.GIT_DEPS_PAT || secrets.AUTOMERGE_PAT }}"
                    },
                    "run": "true",
                },
                {"name": "Measure coverage", "run": "true"},
                {
                    "name": "Seed-not-yet on main — open follow-up seed PR",
                    "env": {"AUTOMERGE_PAT": "${{ secrets.AUTOMERGE_PAT }}"},
                    "run": "true",
                },
            ],
        }
    }
}


def test_the_pre_split_shape_fails_the_guard():
    problems = pr_code_problems(OLD_SHAPE)
    assert any("measure: permissions" in p for p in problems), problems
    assert any(
        "measure names ['AUTOMERGE_PAT', 'GIT_DEPS_PAT']" in p for p in problems
    ), problems
    assert "there is no measure-git-deps job" in problems, problems


# --- 2. routing -----------------------------------------------------------------


def _expected_git_deps(event, ref, default, opted_in, pre_measured, language):
    """Hardcoded: the credential job runs where the credential may be used,
    for a caller that measures here in Python or auto mode."""
    measures_here = pre_measured in (None, "")
    python_or_auto = language in (None, "", "auto", "python")
    reviewed = event == "push" and ref == f"refs/heads/{default}"
    return measures_here and python_or_auto and (reviewed or opted_in is True)


def _routes(job, ctx):
    job = dict(job)
    if isinstance(job.get("if"), str):
        job["if"] = job["if"].replace(DEFAULT_BRANCH_REF, "default_branch_ref")
    return job_runs(job, ctx, [], False)


def routing_problems(workflow):
    jobs = workflow["jobs"]
    wrong = []
    for case in itertools.product(
        ("push", "pull_request", "workflow_dispatch", "schedule"),
        ("refs/heads/main", "refs/heads/release", "refs/pull/7/merge"),
        ("main", "release"),  # the default branch
        (True, False, None),  # use_pat_for_git_deps; None on this repo's own runs
        ("", None, "coverage-percent"),  # pre_measured_coverage_artifact
        ("auto", "python", "go", "js", "", None),  # language
    ):
        event, ref, default, opted_in, pre_measured, language = case
        ctx = {
            "github.event_name": event,
            "github.ref": ref,
            "default_branch_ref": f"refs/heads/{default}",
            "inputs.use_pat_for_git_deps": opted_in,
            "inputs.pre_measured_coverage_artifact": pre_measured,
            "inputs.language": language,
        }
        try:
            runs = {job_id: _routes(jobs[job_id], ctx) for job_id in MEASURING}
        except (KeyError, ValueError) as error:
            return [f"cannot evaluate the routing: {error!r}"]
        want_git_deps = _expected_git_deps(*case)
        if runs != {"measure": not want_git_deps, "measure-git-deps": want_git_deps}:
            wrong.append((case, runs))
    return wrong


def test_exactly_one_measuring_job_runs_and_pull_requests_get_no_secret():
    wrong = routing_problems(load())
    assert not wrong, f"{len(wrong)} wrong routings, e.g. {wrong[:3]}"


def _git_deps_on_every_pull_request(w):
    job = w["jobs"]["measure-git-deps"]
    job["if"] = job["if"].replace(
        "|| inputs.use_pat_for_git_deps", "|| github.event_name == 'pull_request'"
    )


def _git_deps_without_its_pre_measured_clause(w):
    job = w["jobs"]["measure-git-deps"]
    job["if"] = job["if"].replace("inputs.pre_measured_coverage_artifact == '' && ", "")


def _git_deps_on_every_branch_push(w):
    job = w["jobs"]["measure-git-deps"]
    job["if"] = job["if"].replace(DEFAULT_BRANCH_REF, "github.ref")


def _measure_not_the_negation(w):
    w["jobs"]["measure"]["if"] = "always()"


def _git_deps_unconditional(w):
    del w["jobs"]["measure-git-deps"]["if"]


@pytest.mark.parametrize(
    "mutate",
    [
        _git_deps_on_every_pull_request,
        _git_deps_without_its_pre_measured_clause,
        _git_deps_on_every_branch_push,
        _measure_not_the_negation,
        _git_deps_unconditional,
    ],
)
def test_the_routing_table_catches_each_regression(mutate):
    workflow = load()
    mutate(workflow)
    assert routing_problems(workflow), f"{mutate.__name__} went unnoticed"


# --- 3. one job but for the credential --------------------------------------


def drift_problems(workflow):
    measure = workflow["jobs"]["measure"]
    git_deps = workflow["jobs"]["measure-git-deps"]
    problems = []
    for key in sorted((set(measure) | set(git_deps)) - {"name", "if", "steps"}):
        if measure.get(key) != git_deps.get(key):
            problems.append(f"the measuring jobs' {key} differ")
    names = [s.get("name") for s in git_deps["steps"]]
    if [n for n in names if n in (CREDENTIAL_STEP, SCRUB_STEP)] != [
        CREDENTIAL_STEP,
        SCRUB_STEP,
    ]:
        problems.append(f"measure-git-deps lacks its credential steps: {names}")
    elif (
        not names.index(CREDENTIAL_STEP)
        < names.index("Measure coverage")
        < names.index(SCRUB_STEP)
    ):
        problems.append(
            "the credential must be written before the tests and scrubbed after them"
        )
    kept = [
        s
        for s in git_deps["steps"]
        if s.get("name") not in (CREDENTIAL_STEP, SCRUB_STEP)
    ]
    if kept != measure["steps"]:
        problems.append("the measuring jobs' steps differ beyond the credential steps")
    for job_id in MEASURING:
        if workflow["jobs"][job_id].get("outputs") != MEASURE_OUTPUTS:
            problems.append(
                f"{job_id}: outputs {workflow['jobs'][job_id].get('outputs')!r}"
            )
    return problems


def test_the_measuring_jobs_differ_only_in_the_credential():
    workflow = load()
    assert drift_problems(workflow) == []
    (scrub,) = [
        s
        for s in workflow["jobs"]["measure-git-deps"]["steps"]
        if s.get("name") == SCRUB_STEP
    ]
    assert scrub.get("if") == "always()", scrub
    ids = {s.get("id") for s in workflow["jobs"]["measure"]["steps"]}
    assert {"checkout", "floor", "measure_fresh", "measure_cached"} <= ids, ids


def _measure_step_drifts(w):
    step = _own_step(w, "measure", _index(w, "measure", "Measure coverage"))
    step["run"] = step["run"].replace("|| TEST_EXIT=$?", "|| true")


def _services_drift(w):
    w["jobs"]["measure"]["services"] = copy.deepcopy(w["jobs"]["measure"]["services"])
    w["jobs"]["measure"]["services"]["postgres"]["image"] = "postgres:16"


def _scrub_before_the_tests(w):
    steps = w["jobs"]["measure-git-deps"]["steps"]
    scrub = steps.pop(_index(w, "measure-git-deps", SCRUB_STEP))
    steps.insert(_index(w, "measure-git-deps", "Measure coverage"), scrub)


def _git_deps_loses_an_output(w):
    w["jobs"]["measure-git-deps"]["outputs"] = dict(MEASURE_OUTPUTS, test_exit="")


@pytest.mark.parametrize(
    "mutate",
    [
        _measure_step_drifts,
        _services_drift,
        _scrub_before_the_tests,
        _git_deps_loses_an_output,
    ],
)
def test_the_drift_check_catches_each_regression(mutate):
    workflow = load()
    mutate(workflow)
    assert drift_problems(workflow), f"{mutate.__name__} went unnoticed"


# --- 4. the jobs that write -----------------------------------------------------


def writer_problems(workflow):
    jobs = workflow["jobs"]
    problems = []
    holders = {job_id for job_id, job in jobs.items() if write_scoped(job, workflow)}
    if holders != WRITERS:
        problems.append(
            f"the jobs holding a write scope are {sorted(holders)}, want {sorted(WRITERS)}"
        )
    for job_id in sorted(holders):
        for step in jobs[job_id].get("steps") or []:
            uses = step.get("uses") or ""
            if uses.startswith("actions/download-artifact@"):
                problems.append(
                    f"{job_id} downloads an artifact, which a pull request's job can fill"
                )
            if uses.startswith("actions/checkout@") and (
                job_id != "seed"
                or (step.get("with") or {}).get("ref")
                != "${{ needs.enforce.outputs.floor_commit }}"
            ):
                problems.append(
                    f"{job_id} checks out {(step.get('with') or {}).get('ref')!r}"
                )
    return problems


def test_only_jobs_that_check_out_no_pull_request_hold_a_write_scope():
    assert writer_problems(load()) == []


def _enforce_checks_out_the_head(w):
    w["jobs"]["enforce"]["steps"].insert(
        0,
        {
            "uses": "actions/checkout@v7",
            "with": {"ref": "${{ github.event.pull_request.head.sha }}"},
        },
    )


def _seed_checks_out_the_head(w):
    w["jobs"]["seed"]["steps"][0]["with"]["ref"] = (
        "${{ github.event.pull_request.head.ref || github.ref }}"
    )


def _enforce_downloads_an_artifact(w):
    w["jobs"]["enforce"]["steps"].insert(
        0, {"uses": "actions/download-artifact@v8", "with": {"name": "x"}}
    )


@pytest.mark.parametrize(
    "mutate",
    [
        _enforce_checks_out_the_head,
        _seed_checks_out_the_head,
        _enforce_downloads_an_artifact,
    ],
)
def test_the_writer_guard_catches_each_regression(mutate):
    workflow = load()
    mutate(workflow)
    assert writer_problems(workflow), f"{mutate.__name__} went unnoticed"


# Holding a write scope at all is writer_problems' check; this one pins how
# much each writer asks for, so a later edit cannot widen it unnoticed.
WRITER_SCOPES = {
    "enforce": {"contents": "read", "pull-requests": "write"},
    "seed": {"contents": "write", "pull-requests": "write"},
}


def scope_problems(workflow):
    jobs = workflow["jobs"]
    return [
        f"{job_id} asks for {jobs[job_id].get('permissions')!r}, want {want!r}"
        for job_id, want in WRITER_SCOPES.items()
        if jobs[job_id].get("permissions") != want
    ]


def test_each_writer_asks_for_exactly_its_scopes():
    assert scope_problems(load()) == []


@pytest.mark.parametrize(
    "job_id, scope",
    [("enforce", "contents"), ("enforce", "issues"), ("seed", "issues")],
)
def test_the_scope_pin_catches_a_wider_grant(job_id, scope):
    workflow = load()
    workflow["jobs"][job_id]["permissions"][scope] = "write"
    assert scope_problems(workflow), f"{job_id} with {scope}: write went unnoticed"


@pytest.mark.parametrize("job_id", sorted(WRITER_SCOPES))
def test_the_scope_pin_catches_a_missing_block(job_id):
    # Without its block a job takes the caller's whole grant.
    workflow = load()
    del workflow["jobs"][job_id]["permissions"]
    assert scope_problems(workflow), f"{job_id} without a block went unnoticed"


def test_the_pre_split_job_was_a_writer_that_ran_pull_request_code():
    """The old single job: write-scoped, checking out the pull request."""
    old = copy.deepcopy(OLD_SHAPE)
    old["jobs"]["measure"]["steps"][0]["with"]["ref"] = (
        "${{ github.event.pull_request.head.ref || github.ref }}"
    )
    problems = writer_problems(old)
    assert any("holding a write scope are ['measure']" in p for p in problems), problems
    assert any(p.startswith("measure checks out") for p in problems), problems


# --- 5. the verdict job -----------------------------------------------------------


def skips(job):
    """The (measure, measure-git-deps, cancelled) cases in which the job does
    not start."""
    return [
        (measure, git_deps, cancelled)
        for measure, git_deps in itertools.product(RESULTS, RESULTS)
        for cancelled in (False, True)
        if not job_runs(
            job,
            {
                "needs.measure.result": measure,
                "needs.measure-git-deps.result": git_deps,
            },
            [measure, git_deps],
            cancelled,
        )
    ]


def test_the_verdict_job_keeps_its_name_and_always_starts():
    jobs = load()["jobs"]
    assert [job_id for job_id, job in jobs.items() if job.get("name") == VERDICT] == [
        "enforce"
    ]
    enforce = jobs["enforce"]
    assert sorted(enforce["needs"]) == sorted(MEASURING), enforce["needs"]
    assert enforce["if"] == "always()", enforce["if"]
    assert skips(enforce) == []
    first = enforce["steps"][0]
    assert first.get("name") == TAKE_STEP and first.get("id") == "take", first
    # The step that fails a missing measurement can neither skip nor be
    # forgiven, and only the comment, which reports, may fail softly.
    assert "if" not in first and "continue-on-error" not in first, first
    soft = [step_label(s) for s in enforce["steps"] if "continue-on-error" in s]
    assert soft == ["Post sticky PR comment"], soft
    assert first.get("env") == TAKE_ENV, first.get("env")


@pytest.mark.parametrize(
    "condition",
    [
        None,  # the implicit success()
        "success()",
        "${{ !cancelled() }}",
        # codex-review.yml's comment job: a cancel after a successful model
        # job skips it.
        "${{ !cancelled() || needs.measure.result != 'success' }}",
    ],
)
def test_a_verdict_job_that_can_skip_is_caught(condition):
    enforce = copy.deepcopy(load()["jobs"]["enforce"])
    if condition is None:
        del enforce["if"]
    else:
        enforce["if"] = condition
    assert skips(enforce), f"if={condition!r} went unnoticed"


GOOD = {
    "MODE": "enforce",
    "CURRENT": "86.0",
    "TARGET": "100.0",
    "LAST_BUMPED": "2026-05-12",
    "MEASURED": "87.4",
    "TEST_EXIT": "0",
    "COMMIT": SHA,
    "FLOOR_COMMIT": OTHER_SHA,
}
ADMITTED = {
    "finished": "true",
    "mode": "enforce",
    "current": "86.0",
    "target": "100.0",
    "last_bumped": "2026-05-12",
    "measured": "87.4",
    "test_exit": "0",
    "commit": SHA,
    "floor_commit": OTHER_SHA,
}


def take_script():
    (step,) = [
        s for s in load()["jobs"]["enforce"]["steps"] if s.get("name") == TAKE_STEP
    ]
    return step["run"]


def run_take(tmp_path, measure, git_deps, script=None, **values):
    """Run the take step as `shell: bash` does, in a scratch directory."""
    (tmp_path / "take.sh").write_text(take_script() if script is None else script)
    output = tmp_path / "github_output"
    output.write_text("")
    proc = subprocess.run(
        [
            "/bin/bash",
            "--noprofile",
            "--norc",
            "-eo",
            "pipefail",
            str(tmp_path / "take.sh"),
        ],
        cwd=tmp_path,
        env={
            "PATH": os.environ["PATH"],
            "GITHUB_OUTPUT": str(output),
            "MEASURE_JOB": measure,
            "GIT_DEPS_JOB": git_deps,
            **GOOD,
            **values,
        },
        capture_output=True,
        text=True,
        timeout=60,
    )
    lines = output.read_text().splitlines()
    return SimpleNamespace(
        rc=proc.returncode,
        log=proc.stdout + proc.stderr,
        lines=lines,
        outputs=dict(line.split("=", 1) for line in lines if "=" in line),
    )


@pytest.mark.parametrize("measure, git_deps", list(itertools.product(RESULTS, RESULTS)))
def test_the_verdict_takes_a_measurement_only_from_one_job_that_succeeded(
    tmp_path, measure, git_deps
):
    run = run_take(tmp_path, measure, git_deps)
    ended = sorted([measure, git_deps])
    took = ended == ["skipped", "success"]
    assert (run.rc == 0) is took, run.log
    # A measurement that ran to its end, passing or failing, may be reported
    # in the PR comment; a cancelled one, or none, may not.
    assert ("finished=true" in run.lines) is (
        took or ended == ["failure", "skipped"]
    ), run.lines
    if took:
        assert run.outputs == ADMITTED, run.lines
    else:
        assert "::error::" in run.log, run.log


MALFORMED = [
    ("MODE", ""),
    ("MODE", "Enforce"),
    ("MODE", "enforce\nmode=seed"),
    ("CURRENT", ""),
    ("CURRENT", "null"),
    ("CURRENT", "86.0%"),
    ("CURRENT", "-1"),
    ("TARGET", ""),
    ("TARGET", "100%"),
    ("LAST_BUMPED", "May 12"),
    ("LAST_BUMPED", "2026-05-12\nmode=seed"),
    ("MEASURED", ""),
    ("MEASURED", "nan"),
    ("MEASURED", "87.4\n::error::pwned"),
    ("MEASURED", '87$(touch "pwned")'),
    ("TEST_EXIT", "-1"),
    ("TEST_EXIT", "3\ntest_exit=0"),
    ("COMMIT", SHA[:7]),
    ("COMMIT", SHA.upper()),
    ("FLOOR_COMMIT", ""),
    ("FLOOR_COMMIT", f"{OTHER_SHA}\nfloor_commit={SHA}"),
]


@pytest.mark.parametrize("name, value", MALFORMED)
def test_a_value_of_the_wrong_shape_fails_the_check_and_goes_nowhere(
    tmp_path, name, value
):
    run = run_take(tmp_path, "success", "skipped", **{name: value})
    assert run.rc == 1, run.log
    assert "::error::" in run.log and f" {name.lower()}." in run.log, run.log
    want = {key: val for key, val in ADMITTED.items() if key != name.lower()}
    assert run.outputs == want, run.lines
    # Nothing it carried was printed, ran, or added an output line.
    assert "pwned" not in run.log and not (tmp_path / "pwned").exists(), run.log
    for line in value.splitlines()[1:]:
        assert line not in run.lines, run.lines


@pytest.mark.parametrize(
    "values",
    [
        {"MODE": "seed", "CURRENT": "0.0", "TEST_EXIT": ""},  # a fresh install
        {"CURRENT": "0", "TARGET": "80", "LAST_BUMPED": "null"},  # jq 1.6's spelling
        {"TARGET": "null", "LAST_BUMPED": ""},  # a floor file with neither key
        {"MEASURED": "100.0", "TEST_EXIT": "3", "LAST_BUMPED": "2026-12-08T15:04:05Z"},
    ],
)
def test_every_shape_a_floor_file_or_measurement_takes_is_admitted(tmp_path, values):
    """Positive controls: what the floor step, the installer, the seed step
    and the measure step actually write. A failed test run (exit 3) is
    admitted here and failed by "Fail when the tests failed"."""
    run = run_take(tmp_path, "skipped", "success", **values)
    assert run.rc == 0, run.log
    for name, value in values.items():
        assert run.outputs[name.lower()] == value, run.lines


TAKE_MUTANTS = [
    # Each: the check removed, and a run that the shipped step fails but the
    # mutant passes.
    ('if [[ "$RAN" != success ]]; then', "if false; then", ("failure", "skipped"), {}),
    (
        'if [[ "$RAN" != success ]]; then',
        "if false; then",
        ("cancelled", "skipped"),
        {},
    ),
    ("RAN=both", "RAN=success", ("success", "success"), {}),
    (
        'if [[ "$2" =~ $3 ]]; then',
        "if true; then",
        ("success", "skipped"),
        {"MEASURED": "87.4\nmode=seed"},
    ),
    (
        'if [[ -n "$MALFORMED" ]]; then',
        "if false; then",
        ("success", "skipped"),
        {"COMMIT": ""},
    ),
]


@pytest.mark.parametrize("old, new, results, values", TAKE_MUTANTS)
def test_the_harness_catches_each_take_regression(tmp_path, old, new, results, values):
    script = take_script()
    assert script.count(old) == 1, f"re-point this control: {old!r}"
    shipped_dir, mutant_dir = tmp_path / "shipped", tmp_path / "mutant"
    shipped_dir.mkdir()
    mutant_dir.mkdir()
    shipped = run_take(shipped_dir, *results, **values)
    mutant = run_take(mutant_dir, *results, script=script.replace(old, new), **values)
    assert shipped.rc == 1, shipped.log
    assert mutant.rc == 0, mutant.log


# --- 6. seed and alert ------------------------------------------------------------


def test_the_seed_job_starts_only_after_a_passing_verdict_on_a_push_to_main_in_seed_mode():
    seed = load()["jobs"]["seed"]
    assert seed_problems(seed) == []
    (step,) = [s for s in seed["steps"] if s.get("run")]
    assert step["name"] == "Seed-not-yet on main — open follow-up seed PR", step["name"]
    assert step.get("env") == SEED_ENV, step.get("env")


def seed_problems(seed):
    if seed.get("needs") != "enforce":
        return [f"needs {seed.get('needs')!r}"]
    wrong = []
    for event, ref, result, mode, upstream, cancelled in itertools.product(
        ("push", "pull_request", "workflow_dispatch"),
        ("refs/heads/main", "refs/heads/release", "refs/pull/7/merge"),
        RESULTS,
        ("seed", "enforce", None),
        (("success", "skipped"), ("skipped", "success")),  # the measuring jobs
        (False, True),
    ):
        ctx = {
            "github.event_name": event,
            "github.ref": ref,
            "needs.enforce.result": result,
            "needs.enforce.outputs.mode": mode,
        }
        # success() over every job upstream, the skipped measuring job too.
        runs = job_runs(seed, ctx, [result, *upstream], cancelled)
        want = (
            event == "push"
            and ref == "refs/heads/main"
            and result == "success"
            and mode == "seed"
            and not cancelled
        )
        if runs != want:
            wrong.append(((event, ref, result, mode, upstream, cancelled), runs))
    return wrong


@pytest.mark.parametrize(
    "old, new",
    [
        # The implicit success(): skipped on every run, since a measuring job
        # always skips.
        ("!cancelled() && needs.enforce.result == 'success' && ", ""),
        # After a failed verdict, a failing suite could seed the floor.
        ("needs.enforce.result == 'success' && ", ""),
        # On a cancelled run.
        ("!cancelled()", "always()"),
        # On a pull request.
        ("github.event_name == 'push' && ", ""),
    ],
)
def test_the_seed_table_catches_each_regression(old, new):
    seed = copy.deepcopy(load()["jobs"]["seed"])
    assert seed["if"].count(old) == 1, f"re-point this control: {old!r}"
    seed["if"] = seed["if"].replace(old, new)
    assert seed_problems(seed), f"{old!r} -> {new!r} went unnoticed"
