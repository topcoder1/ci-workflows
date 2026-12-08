"""Guard: coverage-floor.yml pastes no input or job output into a script.

2026-12-08 review of ci-workflows 6d91c32: the step "Read coverage from
pre-measured artifact" printed its error with

    echo "::error::pre_measured_coverage_artifact '${{ inputs.pre_measured_coverage_artifact }}' is missing ..."

GitHub writes a `${{ }}` value into the script's text before bash reads it,
so the value ran as shell code, in the job that held contents: write and
pull-requests: write and whose checkout kept the token in .git/config.
whois-api-llc/wxa_vpn passes that input a name its pull-request job sets after
running the pull request's code, and an artifact name may hold `$`, `(`, `)`
and spaces, so an artifact named `x$(cmd)` that lacked coverage-percent.txt
ran cmd there. The same review found the artifact unpacked into the checkout:
the pull request's job uploads it, so it can carry a .git/config whose
core.fsmonitor runs a command on the next git call, the checkout's post step
at the latest.

Rules:
1. No `run:` script in a job with a write scope holds `${{ inputs.` or
   `${{ needs.`. A job has a write scope when its block grants `write` or
   `write-all`, or when it has no block, so that it holds the caller's grant.
   Stricter, over every job in the file: the only expression a script may
   hold is `${{ github.token }}`; every other value reaches a script through
   `env:`, where the shell reads it as data.
2. The artifact is unpacked under RUNNER_TEMP, and only coverage-percent.txt
   is read from it.

Since the split (test_coverage_floor_split.py) the jobs that write are
enforce, seed and alert, and the measuring jobs, which run the pull request's
code, can only read; the stricter rule covers those too.

Expectations are hardcoded, never read from the workflow under test: which
jobs hold a write scope, and which scripts the scan must see, so a scan that
finds nothing cannot pass. Negative controls: the old step, as a fixture and
run as GitHub would render it, must fail each rule.
"""

import os
import pathlib
import re
import subprocess

import pytest
import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "coverage-floor.yml"

EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.S)
# The one expression a script may hold: a token GitHub mints, not a value a
# caller, a pull request or another job chose.
ALLOWED_IN_SCRIPTS = {"github.token"}
PASTED = re.compile(r"\$\{\{\s*(inputs|needs)\.")

# Hardcoded: the jobs that hold a write scope. `alert` has no block, so it
# holds the caller's grant (issues: write once a caller opts in).
WRITE_SCOPED = {"enforce", "seed", "alert"}
# Hardcoded: (job, step) pairs whose scripts the scan must see: in the jobs
# that write, every script that reads an input or another job's output, and
# the measuring jobs' scripts, for the stricter rule.
MUST_SCAN = {
    ("measure", "Read .coverage-floor"),
    ("measure", "Read coverage from pre-measured artifact"),
    ("measure", "Measure coverage"),
    (
        "measure-git-deps",
        "Configure scoped git credential for cross-org clones (Python only)",
    ),
    ("enforce", "Take the measurement from the job that ran the tests"),
    ("enforce", "Enforce mode — compare measured vs floor"),
    ("enforce", "Fail when the tests failed"),
    ("seed", "Seed-not-yet on main — open follow-up seed PR"),
    ("alert", "Open, refresh or close the below-floor issue"),
}

ARTIFACT_DIR = "coverage-floor-pre-measured"
READ_STEP = "Read coverage from pre-measured artifact"
DOWNLOAD_STEP = "Download pre-measured coverage artifact"

# The step as it stood on main at 6d91c32, verbatim.
OLD_READ_SCRIPT = """\
set -euo pipefail
if [[ ! -f coverage-percent.txt ]]; then
  echo "::error::pre_measured_coverage_artifact '${{ inputs.pre_measured_coverage_artifact }}' is missing coverage-percent.txt at working_directory. Caller's test job must emit this file and include it in the uploaded artifact."
  exit 1
fi
RAW=$(tr -d '[:space:]' < coverage-percent.txt)
if ! [[ "$RAW" =~ ^[0-9]+(\\.[0-9]+)?$ ]]; then
  echo "::error::coverage-percent.txt contains non-numeric content: '$RAW'. Expected a single number like '87.4'."
  exit 1
fi
MEASURED=$(awk -v m="$RAW" 'BEGIN {printf "%.1f", m}')
echo "measured=$MEASURED" >> "$GITHUB_OUTPUT"
echo "measured coverage (from artifact): $MEASURED%"
"""


def load():
    return yaml.safe_load(WORKFLOW.read_text())


def write_scoped(job, workflow):
    """Whether a job's token holds any write scope."""
    if "permissions" in job:
        permissions = job["permissions"]
    elif "permissions" in workflow:
        permissions = workflow["permissions"]
    else:
        return True  # the caller's grant, which every fleet caller gives write
    if isinstance(permissions, str):
        return permissions.strip() != "read-all"
    if not isinstance(permissions, dict):
        return True
    return any(str(level).strip() == "write" for level in permissions.values())


def scripts(workflow):
    """(job id, step name, script) for every `run:` step."""
    for job_id, job in (workflow.get("jobs") or {}).items():
        for step in job.get("steps") or []:
            if isinstance(step.get("run"), str):
                yield job_id, step.get("name") or step.get("id"), step["run"]


def pasted_into_writing_jobs(workflow):
    """Rule 1 as asked: `${{ inputs.` or `${{ needs.` in a script of a job
    with a write scope."""
    jobs = workflow.get("jobs") or {}
    return [
        f"{job_id} / {name}: {match.group(0)}"
        for job_id, name, script in scripts(workflow)
        if write_scoped(jobs[job_id], workflow)
        for match in PASTED.finditer(script)
    ]


def expressions_in_scripts(workflow):
    """Rule 1, stricter: any expression but `${{ github.token }}` in any script."""
    return [
        f"{job_id} / {name}: ${{{{ {' '.join(expr.split())} }}}}"
        for job_id, name, script in scripts(workflow)
        for expr in EXPRESSION.findall(script)
        if " ".join(expr.split()) not in ALLOWED_IN_SCRIPTS
    ]


# -- rule 1, on the shipped workflow -------------------------------------------


def test_no_script_in_a_writing_job_pastes_an_input_or_a_job_output():
    assert pasted_into_writing_jobs(load()) == []


def test_no_script_holds_any_expression_but_the_job_token():
    assert expressions_in_scripts(load()) == []


def test_the_scan_sees_the_jobs_and_scripts_it_guards():
    """Positive control: a scan that found no writing job or no script would
    pass both rules above vacuously."""
    workflow = load()
    jobs = workflow["jobs"]
    assert {j for j in jobs if write_scoped(jobs[j], workflow)} == WRITE_SCOPED
    seen = {(job_id, name) for job_id, name, _ in scripts(workflow)}
    assert MUST_SCAN <= seen, MUST_SCAN - seen


# -- rule 1, negative controls --------------------------------------------------


def _fixture(permissions, script, env=None):
    job = {"runs-on": "ubuntu-latest", "steps": [{"name": READ_STEP, "run": script}]}
    if permissions is not None:
        job["permissions"] = permissions
    if env:
        job["steps"][0]["env"] = env
    return {"jobs": {"measure": job}}


# The old step in the job that held it at 6d91c32.
OLD_SHAPE = _fixture({"contents": "write", "pull-requests": "write"}, OLD_READ_SCRIPT)


def test_the_old_step_fails_both_rules():
    assert pasted_into_writing_jobs(OLD_SHAPE) == [
        f"measure / {READ_STEP}: ${{{{ inputs."
    ]
    assert expressions_in_scripts(OLD_SHAPE) == [
        f"measure / {READ_STEP}: ${{{{ inputs.pre_measured_coverage_artifact }}}}"
    ]


@pytest.mark.parametrize(
    "permissions",
    [
        None,  # inherits the caller's grant
        "write-all",
        {"issues": "write"},
        {"contents": "read", "pull-requests": "write"},
    ],
)
def test_every_kind_of_write_scope_counts(permissions):
    script = 'echo "${{ needs.measure.outputs.measured }}"'
    assert pasted_into_writing_jobs(_fixture(permissions, script)) == [
        f"measure / {READ_STEP}: ${{{{ needs."
    ]


def test_a_read_only_job_answers_to_the_stricter_rule_only():
    workflow = _fixture({"contents": "read"}, 'echo "${{ inputs.x }}"')
    assert pasted_into_writing_jobs(workflow) == []
    assert expressions_in_scripts(workflow) == [
        f"measure / {READ_STEP}: ${{{{ inputs.x }}}}"
    ]
    assert expressions_in_scripts(
        _fixture({"contents": "read"}, 'echo "${{ steps.a.outputs.b }}"')
    ) == [f"measure / {READ_STEP}: ${{{{ steps.a.outputs.b }}}}"]


def test_values_handed_through_env_and_the_job_token_pass():
    """Controls: the fixed shape, and the one expression a script may hold."""
    fixed = _fixture(
        {"contents": "write"},
        'echo "::error::\'$PRE_MEASURED\'"\nexport GH_TOKEN="${{ github.token }}"',
        env={"PRE_MEASURED": "${{ inputs.pre_measured_coverage_artifact }}"},
    )
    assert pasted_into_writing_jobs(fixed) == []
    assert expressions_in_scripts(fixed) == []


# -- the shipped read step, run ---------------------------------------------------


def _step(name):
    (step,) = [s for s in load()["jobs"]["measure"]["steps"] if s.get("name") == name]
    return step


def _render(script, value):
    """The script as GitHub hands it to bash: each `${{ inputs.<name> }}`
    replaced by the value's text."""
    return re.sub(
        r"\$\{\{\s*inputs\.pre_measured_coverage_artifact\s*\}\}", value, script
    )


def _run(tmp_path, script, env):
    (tmp_path / "step.sh").write_text(script)
    output = tmp_path / "github_output"
    output.write_text("")
    proc = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(tmp_path / "step.sh")],
        cwd=tmp_path / "checkout",
        env={"PATH": os.environ["PATH"], "GITHUB_OUTPUT": str(output), **env},
        capture_output=True,
        text=True,
        timeout=60,
    )
    return proc.returncode, proc.stdout + proc.stderr, output.read_text()


def _layout(tmp_path, in_checkout=None, in_artifact=None):
    """A checkout and a RUNNER_TEMP, each holding coverage-percent.txt if given."""
    (tmp_path / "checkout").mkdir()
    temp = tmp_path / "runner_temp"
    (temp / ARTIFACT_DIR).mkdir(parents=True)
    if in_checkout is not None:
        (tmp_path / "checkout" / "coverage-percent.txt").write_text(in_checkout)
    if in_artifact is not None:
        (temp / ARTIFACT_DIR / "coverage-percent.txt").write_text(in_artifact)
    return temp


def test_the_artifact_is_unpacked_outside_the_checkout():
    """Rule 2. RUNNER_TEMP is the runner's own scratch directory, outside the
    checkout; the step that reads the number reads it from there."""
    download = _step(DOWNLOAD_STEP)
    assert download["uses"].startswith("actions/download-artifact@"), download
    assert download["with"] == {
        "name": "${{ inputs.pre_measured_coverage_artifact }}",
        "path": "${{ runner.temp }}/" + ARTIFACT_DIR,
    }, download["with"]
    read = _step(READ_STEP)
    assert "working-directory" not in read, read
    assert read["env"] == {
        "PRE_MEASURED": "${{ inputs.pre_measured_coverage_artifact }}"
    }


def test_the_step_reads_the_number_from_the_artifact_not_the_checkout(tmp_path):
    temp = _layout(tmp_path, in_checkout="99.9\n", in_artifact="87.4\n")
    rc, log, output = _run(
        tmp_path,
        _step(READ_STEP)["run"],
        {"RUNNER_TEMP": str(temp), "PRE_MEASURED": "coverage-percent"},
    )
    assert rc == 0, log
    assert output.splitlines() == ["measured=87.4"], output


def test_the_old_step_read_whatever_the_checkout_held(tmp_path):
    """Negative control for the test above: the old step, run in the checkout
    as its working-directory made it, takes the checkout's file."""
    temp = _layout(tmp_path, in_checkout="99.9\n", in_artifact="87.4\n")
    rc, log, output = _run(
        tmp_path,
        _render(OLD_READ_SCRIPT, "coverage-percent"),
        {"RUNNER_TEMP": str(temp)},
    )
    assert rc == 0, log
    assert output.splitlines() == ["measured=99.9"], output


def _hostile_name(tmp_path):
    return f'x$(touch "{tmp_path / "pwned"}")'


def test_a_hostile_artifact_name_stays_data(tmp_path):
    """An artifact named `x$(cmd)`, holding no coverage-percent.txt: the step
    fails, prints the name as text, and runs nothing."""
    temp = _layout(tmp_path)
    name = _hostile_name(tmp_path)
    script = _step(READ_STEP)["run"]
    assert "${{" not in script
    rc, log, output = _run(
        tmp_path, script, {"RUNNER_TEMP": str(temp), "PRE_MEASURED": name}
    )
    assert rc == 1, log
    assert (
        f"::error::pre_measured_coverage_artifact '{name}' holds no coverage-percent.txt"
        in log
    )
    assert not (tmp_path / "pwned").exists(), "the artifact name ran as a command"
    assert output == ""


def test_the_old_step_ran_a_hostile_artifact_name(tmp_path):
    """Negative control: the old step, rendered as GitHub rendered it, runs the
    command inside the name."""
    temp = _layout(tmp_path)
    rc, log, _ = _run(
        tmp_path,
        _render(OLD_READ_SCRIPT, _hostile_name(tmp_path)),
        {"RUNNER_TEMP": str(temp)},
    )
    assert rc == 1, log
    assert (tmp_path / "pwned").exists(), "the harness no longer shows the injection"
