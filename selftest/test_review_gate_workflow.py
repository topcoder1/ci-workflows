"""The review gate's reusable workflow (.github/workflows/review-gate.yml).

Static pins over the parsed workflow. Every expectation is written out here, never read
back from the file under test.

The gate runs base-branch code only: it checks nothing out, fetches its scripts at run
time at one commit of topcoder1/ci-workflows, and reads the pull request through the API.
Its checks are `review-gate` and `review-gate (shadow)`, written through the Checks API;
no job may carry either name.
"""

import base64
import copy
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "review-gate.yml"

CHECK_NAMES = {"review-gate", "review-gate (shadow)"}
# What the caller template grants its one job, and so all this job may ask for.
JOB_PERMISSIONS = {
    "checks": "write",
    "contents": "read",
    "pull-requests": "read",
    "issues": "read",
    "actions": "read",
}
SCRIPTS = [
    "review-gate.mjs",
    "review-gate-core.mjs",
    "classify.mjs",
    "classifier-deps.mjs",
]


def load(path=WORKFLOW):
    return yaml.safe_load(path.read_text())


def triggers(wf):
    # PyYAML reads the bare key `on` as the boolean True.
    return wf.get("on", wf.get(True))


def steps_of(wf):
    return wf["jobs"]["compute"]["steps"]


def step(wf, step_id):
    found = [s for s in steps_of(wf) if s.get("id") == step_id]
    assert len(found) == 1, f"expected one step with id {step_id}"
    return found[0]


# --- checks that run on any workflow dict, so a negative control can mutate a copy -----


def problems(wf):
    """Everything wrong with a candidate workflow; empty when it is right."""
    bad = []
    on = triggers(wf)
    if set(on) != {"workflow_call"}:
        bad.append(f"triggers are {sorted(map(str, on))}, not workflow_call alone")
    inputs = on["workflow_call"].get("inputs", {})
    secrets = on["workflow_call"].get("secrets", {})
    expected_defaults = {
        "gate_workflow": ".github/workflows/review-gate.yml",
        "claude_workflow": ".github/workflows/pr-review.yml",
        "codex_workflow": ".github/workflows/pr-codex-review.yml",
        "scripts_ref": "main",
    }
    if set(inputs) != set(expected_defaults) | {"codex_classes"}:
        bad.append(f"inputs are {sorted(inputs)}")
    for name, default in expected_defaults.items():
        spec = inputs.get(name, {})
        if spec.get("default") != default or spec.get("type") != "string":
            bad.append(f"input {name} is not a string defaulting to {default}")
        if spec.get("required"):
            bad.append(f"input {name} is required")
    classes = inputs.get("codex_classes", {})
    if classes.get("required") is not True or "default" in classes:
        bad.append("codex_classes must be required with no default")
    if classes.get("type") != "string":
        bad.append("codex_classes must be a string")
    if set(secrets) != {"ANTHROPIC_API_KEY", "OPENAI_API_KEY"}:
        bad.append(f"secrets are {sorted(secrets)}")
    for name, spec in secrets.items():
        if spec.get("required"):
            bad.append(f"secret {name} is required")

    jobs = wf["jobs"]
    if list(jobs) != ["compute"]:
        bad.append(f"jobs are {list(jobs)}, not compute alone")
    for job_id, job in jobs.items():
        if job_id in CHECK_NAMES or job.get("name") in CHECK_NAMES:
            bad.append(f"job {job_id} is named like a check")
        for s in job.get("steps", []):
            if str(s.get("uses", "")).startswith("actions/checkout"):
                bad.append(f"job {job_id} checks out code")
    compute = jobs.get("compute", {})
    if compute.get("name") != "review-gate compute":
        bad.append("the job is not named `review-gate compute`")
    if compute.get("permissions") != JOB_PERMISSIONS:
        bad.append(f"permissions are {compute.get('permissions')}")
    if wf.get("permissions") != {}:
        bad.append("workflow-level permissions must be empty")
    if "concurrency" in wf or "concurrency" in compute:
        bad.append("the caller owns concurrency; a group here would collide with it")
    return bad


def test_workflow_is_right():
    assert problems(load()) == []


# --- negative controls: each part of the shape, put back wrong, must be caught ---------


@pytest.mark.parametrize(
    "mutate, expect",
    [
        (lambda wf: wf["jobs"]["compute"]["steps"].insert(0, {"uses": "actions/checkout@v6"}), "checks out"),
        (lambda wf: wf["jobs"]["compute"].update(name="review-gate"), "named like a check"),
        (lambda wf: wf["jobs"]["compute"].update(name="review-gate (shadow)"), "named like a check"),
        (lambda wf: wf["jobs"].update({"review-gate": copy.deepcopy(wf["jobs"]["compute"])}), "jobs are"),
        (lambda wf: wf["jobs"]["compute"]["permissions"].update(checks="read"), "permissions are"),
        (lambda wf: wf["jobs"]["compute"]["permissions"].update(statuses="write"), "permissions are"),
        (lambda wf: wf["jobs"]["compute"]["permissions"].pop("issues"), "permissions are"),
        (lambda wf: wf["jobs"]["compute"].pop("permissions"), "permissions are"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["codex_classes"].update(default="standard"), "codex_classes"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["codex_classes"].update(required=False), "codex_classes"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["scripts_ref"].update(default="v1"), "scripts_ref"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"].update(codex_paths_ignore={"type": "string"}), "inputs are"),
        (lambda wf: triggers(wf)["workflow_call"]["secrets"]["OPENAI_API_KEY"].update(required=True), "required"),
        (lambda wf: triggers(wf)["workflow_call"]["secrets"].pop("ANTHROPIC_API_KEY"), "secrets are"),
        (lambda wf: wf.update(concurrency={"group": "x"}), "concurrency"),
        (lambda wf: wf.pop("permissions"), "workflow-level permissions"),
        (lambda wf: wf.update(permissions={"contents": "read"}), "workflow-level permissions"),
    ],
)
def test_pins_catch_the_regression(mutate, expect):
    wf = load()
    mutate(wf)
    found = problems(wf)
    assert found and any(expect in p for p in found), found


# --- how the scripts get fetched ----------------------------------------------------


def test_the_scripts_are_fetched_at_the_one_resolved_commit():
    wf = load()
    resolve = step(wf, "resolve")
    fetch = next(s for s in steps_of(wf) if s.get("name") == "Fetch gate scripts")
    run = step(wf, "gate")

    # scripts_ref reaches the resolve step through env, never interpolated into the shell.
    assert resolve["env"]["SCRIPTS_REF"] == "${{ inputs.scripts_ref }}"
    assert "inputs." not in resolve["run"]
    assert re.search(r"gh api[^\n]*repos/topcoder1/ci-workflows/commits/\"?\$\{?SCRIPTS_REF", resolve["run"])
    assert "--jq .sha" in resolve["run"] or "--jq '.sha'" in resolve["run"]
    assert "scripts_sha=" in resolve["run"] and "GITHUB_OUTPUT" in resolve["run"]

    # Every fetch names that commit and no other ref; nothing in the file says `main`
    # except the input's default.
    assert fetch["env"]["SCRIPTS_SHA"] == "${{ steps.resolve.outputs.scripts_sha }}"
    assert "inputs." not in fetch["run"]
    for name in SCRIPTS:
        assert name in fetch["run"]
    assert re.search(r"contents/\.github/scripts/\$\{?s\}?\?ref=\$\{?SCRIPTS_SHA", fetch["run"])
    assert "ref=main" not in fetch["run"]
    assert 'mktemp -d "${RUNNER_TEMP:?' in fetch["run"]
    assert "[ ! -s" in fetch["run"]  # an empty fetch refuses to run the gate

    # The gate runs from that directory, stamped with the same commit.
    assert run["env"]["GH_TOKEN"] == "${{ github.token }}"
    assert "--scripts-sha" in run["run"] and "--due-out" in run["run"]
    assert "node " in run["run"] and 'review-gate.mjs" gate' in run["run"]
    assert "ref=main" not in WORKFLOW.read_text()


def test_ref_is_validated_before_it_reaches_a_url():
    run = step(load(), "resolve")["run"]
    # A ref that could rewrite the API path (a `..`, a `?`, a `#`) is refused first.
    assert re.search(r"\[\[ .*SCRIPTS_REF.* =~", run) or re.search(r"grep -[Eq]+ .*SCRIPTS_REF", run) or "case " in run


def test_the_gate_carries_no_model_key():
    wf = load()
    text = WORKFLOW.read_text()
    body = text.split("jobs:")[1]
    assert "secrets." not in body
    assert "ANTHROPIC_API_KEY" not in body and "OPENAI_API_KEY" not in body


# --- outputs and the due artifact --------------------------------------------------


def test_outputs_and_the_due_artifact():
    wf = load()
    job_outputs = wf["jobs"]["compute"]["outputs"]
    assert job_outputs == {
        "scripts_sha": "${{ steps.resolve.outputs.scripts_sha }}",
        "recheck_claude": "${{ steps.gate.outputs.recheck_claude }}",
        "recheck_codex": "${{ steps.gate.outputs.recheck_codex }}",
    }
    call_outputs = triggers(wf)["workflow_call"]["outputs"]
    assert {k: v["value"] for k, v in call_outputs.items()} == {
        "scripts_sha": "${{ jobs.compute.outputs.scripts_sha }}",
        "recheck_claude": "${{ jobs.compute.outputs.recheck_claude }}",
        "recheck_codex": "${{ jobs.compute.outputs.recheck_codex }}",
    }
    upload = next(s for s in steps_of(wf) if str(s.get("uses", "")).startswith("actions/upload-artifact"))
    assert upload["uses"] == "actions/upload-artifact@v7"
    assert upload["with"]["name"] == "review-gate-due"
    assert upload["with"]["if-no-files-found"] == "error"
    assert upload["with"]["path"] == "${{ steps.gate.outputs.due_dir }}"
    cond = upload["if"]
    assert "steps.gate.outputs.recheck_claude == 'true'" in cond
    assert "steps.gate.outputs.recheck_codex == 'true'" in cond
    assert " || " in cond


def test_a_failed_gate_still_reports_outputs_then_fails_the_job():
    wf = load()
    run = step(wf, "gate")["run"]
    assert "set -euo pipefail" in run
    # The script exits 1 when a PR was held, and still prints its two lines: the step must
    # keep both, and the job must fail afterwards so the next gate run is not skipped over.
    assert "set +e" in run and "rc=$?" in run and "gate_rc=" in run
    last = steps_of(wf)[-1]
    assert last["if"] == "${{ steps.gate.outputs.gate_rc != '0' }}"
    assert "exit 1" in last["run"]


def test_the_command_line_is_built_without_interpolating_inputs():
    run = step(load(), "gate")["run"]
    assert "${{" not in run
    assert "< /dev/null" in run
    env = step(load(), "gate")["env"]
    assert env["CODEX_CLASSES"] == "${{ inputs.codex_classes }}"
    assert env["GATE_WORKFLOW"] == "${{ inputs.gate_workflow }}"
    assert env["CLAUDE_WORKFLOW"] == "${{ inputs.claude_workflow }}"
    assert env["CODEX_WORKFLOW"] == "${{ inputs.codex_workflow }}"
    assert "jq -cn" in run and "--config" in run
    assert "GITHUB_SERVER_URL" in run and "GITHUB_RUN_ID" in run


def test_every_step_is_hardened():
    for s in steps_of(load()):
        if "run" in s:
            assert "set -euo pipefail" in s["run"], s.get("name")


# --- the gate step, run for real against a stand-in script ---------------------------


def run_gate_step(tmp_path, exit_code, classes, log="", merged=False):
    """Run the `gate` step's shell with a stand-in review-gate.mjs; return its outputs.

    The stand-in writes `log` to stderr, as the script logs. `merged` sends the step's stderr
    into its stdout, one stream in the order written, as the runner's log shows them.
    """

    if shutil.which("node") is None or shutil.which("jq") is None:
        pytest.fail("node and jq are needed to run the gate step")
    scripts = tmp_path / "scripts"
    scripts.mkdir()
    (scripts / "review-gate.mjs").write_text(
        "import { writeFileSync } from 'node:fs';\n"
        "const a = process.argv.slice(2);\n"
        "const at = (f) => a[a.indexOf(f) + 1];\n"
        "writeFileSync(at('--due-out') + '/argv.json', JSON.stringify(a));\n"
        f"process.stderr.write({json.dumps(log)});\n"
        "process.stdout.write('recheck_claude=true\\nrecheck_codex=false\\n');\n"
        f"process.exitCode = {exit_code};\n"
    )
    out = tmp_path / "output.txt"
    out.write_text("")
    runner = tmp_path / "runner"
    runner.mkdir()
    env = {
        "PATH": os.environ["PATH"],
        "SCRIPTS": str(scripts),
        "SCRIPTS_SHA": "a" * 40,
        "GATE_WORKFLOW": ".github/workflows/review-gate.yml",
        "CLAUDE_WORKFLOW": ".github/workflows/pr-review.yml",
        "CODEX_WORKFLOW": ".github/workflows/pr-codex-review.yml",
        "CODEX_CLASSES": classes,
        "RUNNER_TEMP": str(runner),
        "GITHUB_OUTPUT": str(out),
        "GITHUB_REPOSITORY": "example/app",
        "GITHUB_SERVER_URL": "https://github.com",
        "GITHUB_RUN_ID": "77",
        "GITHUB_RUN_ATTEMPT": "2",
        "GITHUB_EVENT_PATH": str(tmp_path / "event.json"),
    }
    proc = subprocess.run(
        ["bash", "-e", "-c", step(load(), "gate")["run"]],
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT if merged else subprocess.PIPE,
        text=True,
    )
    outputs = dict(line.split("=", 1) for line in out.read_text().splitlines())
    argv = json.loads(next(runner.glob("review-gate-due.*/argv.json")).read_text())
    return proc, outputs, argv


@pytest.mark.parametrize("code", [0, 1])
def test_gate_step_keeps_outputs_and_exit_whatever_the_script_exits(tmp_path, code):

    proc, outputs, argv = run_gate_step(tmp_path, code, "blocked, sensitive,standard,")
    assert proc.returncode == 0, proc.stderr
    assert outputs["recheck_claude"] == "true" and outputs["recheck_codex"] == "false"
    assert outputs["gate_rc"] == str(code)
    assert outputs["due_dir"].startswith(str(tmp_path / "runner" / "review-gate-due."))
    assert argv[0] == "gate"
    assert argv[argv.index("--repo") + 1] == "example/app"
    assert argv[argv.index("--run-url") + 1] == "https://github.com/example/app/actions/runs/77/attempts/2"
    assert argv[argv.index("--scripts-sha") + 1] == "a" * 40
    assert json.loads(argv[argv.index("--config") + 1]) == {
        "gate_workflow": ".github/workflows/review-gate.yml",
        "claude_workflow": ".github/workflows/pr-review.yml",
        "codex_workflow": ".github/workflows/pr-codex-review.yml",
        "codex_classes": ["blocked", "sensitive", "standard"],
    }


def test_gate_step_passes_a_shell_looking_class_list_as_data(tmp_path):

    proc, _, argv = run_gate_step(tmp_path, 0, "standard\"; touch pwned; echo \"")
    assert proc.returncode == 0, proc.stderr
    assert json.loads(argv[argv.index("--config") + 1])["codex_classes"] == ['standard"; touch pwned; echo "']
    assert not list(tmp_path.rglob("pwned"))


@pytest.mark.parametrize("code", [0, 1])
def test_gate_step_stops_workflow_commands_while_the_script_runs(tmp_path, code):
    """The script logs what pull requests name, and the runner reads a workflow command in a log
    line; commands are off from before the script starts until it ends, behind a token made
    fresh for each run that nothing else prints."""

    forged = "::warning::forged\n##[warning]forged\n"
    stop_line = re.compile(r"::stop-commands::([0-9a-f]{32,})\n")
    tokens = []
    for name, merged in (("apart", False), ("merged", True)):
        work = tmp_path / name
        work.mkdir()
        proc, outputs, argv = run_gate_step(work, code, "standard", log=forged, merged=merged)
        assert proc.returncode == 0, proc.stdout
        assert outputs["gate_rc"] == str(code)
        found = stop_line.match(proc.stdout)
        assert found, proc.stdout
        token = found.group(1)
        # the stop line, then (in the one stream) the script's log, then the line that resumes
        between = forged if merged else ""
        assert proc.stdout == f"::stop-commands::{token}\n{between}::{token}::\n"
        if not merged:
            assert proc.stderr == forged
        assert token not in (work / "output.txt").read_text()
        assert not any(token in a for a in argv)
        tokens.append(token)
    assert tokens[0] != tokens[1]


def run_resolve_step(tmp_path, ref, gh_says):
    """Run the `resolve` step's shell with a stand-in `gh` that prints gh_says."""

    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh = bin_dir / "gh"
    gh.write_text(f"#!/bin/sh\necho \"$@\" >> '{tmp_path}/gh-calls'\necho '{gh_says}'\n")
    gh.chmod(0o755)
    out = tmp_path / "output.txt"
    out.write_text("")
    proc = subprocess.run(
        ["bash", "-e", "-c", step(load(), "resolve")["run"]],
        env={"PATH": f"{bin_dir}:{os.environ['PATH']}", "SCRIPTS_REF": ref, "GITHUB_OUTPUT": str(out)},
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    calls = (tmp_path / "gh-calls").read_text() if (tmp_path / "gh-calls").exists() else ""
    return proc, out.read_text(), calls


def test_resolve_step_outputs_the_commit_the_ref_names(tmp_path):
    sha = "0123456789abcdef0123456789abcdef01234567"
    proc, output, calls = run_resolve_step(tmp_path, "claude/review-gate", sha)
    assert proc.returncode == 0, proc.stderr
    assert output == f"scripts_sha={sha}\n"
    assert "repos/topcoder1/ci-workflows/commits/claude/review-gate" in calls


@pytest.mark.parametrize("ref", ["", "../x", "a..b", "main?x=1", "main#f", "a b", "main\nx", "$(id)"])
def test_resolve_step_refuses_a_ref_that_could_rewrite_the_path(tmp_path, ref):
    proc, output, calls = run_resolve_step(tmp_path, ref, "0" * 40)
    assert proc.returncode != 0
    assert output == "" and calls == ""


@pytest.mark.parametrize(
    "answer",
    [
        "",
        "not-a-sha",
        "0123456789abcdef",
        "0123456789abcdef0123456789abcdef0123456",  # 39 hex
        "0123456789abcdef0123456789abcdef012345678",  # 41 hex
        "0123456789ABCDEF0123456789ABCDEF01234567",  # upper case
        "0123456789abcdef0123456789abcdef01234567 x",
    ],
)
def test_resolve_step_refuses_an_answer_that_is_not_a_full_commit(tmp_path, answer):
    proc, output, _ = run_resolve_step(tmp_path, "main", answer)
    assert proc.returncode != 0
    assert output == ""


def test_node_is_pinned_before_the_gate_runs():
    wf = load()
    steps = steps_of(wf)
    node = next(i for i, x in enumerate(steps) if str(x.get("uses", "")).startswith("actions/setup-node"))
    assert steps[node]["uses"] == "actions/setup-node@v7"
    assert steps[node]["with"] == {"node-version": "22"}  # codex-review.yml's Node; no cache
    assert node < next(i for i, x in enumerate(steps) if x.get("id") == "gate")


def test_the_due_upload_may_replace_an_earlier_attempts():
    upload = next(s for s in steps_of(load()) if str(s.get("uses", "")).startswith("actions/upload-artifact"))
    assert upload["with"]["overwrite"] is True


# --- the fetch step, run for real against a stand-in `gh` -----------------------------

SCRIPT_BODY = "export const x = 1;\n"


def run_fetch_step(tmp_path, gh_body):
    """Run the `fetch` step's shell; `gh_body` is the stand-in gh's shell script. A no-op `sleep` keeps retries instant."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for name, body in {"gh": gh_body, "sleep": ""}.items():
        tool = bin_dir / name
        tool.write_text("#!/bin/sh\n" + body)
        tool.chmod(0o755)
    runner = tmp_path / "runner"
    runner.mkdir()
    out = tmp_path / "output.txt"
    out.write_text("")
    env = {
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "SCRIPTS_SHA": "b" * 40,
        "RUNNER_TEMP": str(runner),
        "GITHUB_OUTPUT": str(out),
    }
    proc = subprocess.run(
        ["bash", "-e", "-c", step(load(), "fetch")["run"]],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    return proc, out.read_text(), runner


def test_fetch_step_gets_all_four_scripts_at_the_resolved_commit(tmp_path):
    content = base64.b64encode(SCRIPT_BODY.encode()).decode()
    log = tmp_path / "gh-calls"
    proc, output, runner = run_fetch_step(tmp_path, f"echo \"$@\" >> '{log}'\necho '{content}'\n")
    assert proc.returncode == 0, proc.stderr
    directory = Path(output.strip().removeprefix("dir="))
    assert directory.parent == runner
    assert sorted(f.name for f in directory.iterdir()) == sorted(SCRIPTS)
    for name in SCRIPTS:
        assert (directory / name).read_text() == SCRIPT_BODY
    calls = log.read_text().splitlines()
    assert len(calls) == 4
    for name in SCRIPTS:
        assert any(f"contents/.github/scripts/{name}?ref={'b' * 40}" in call for call in calls)


@pytest.mark.parametrize(
    "gh_body",
    [
        "exit 0\n",  # an empty answer
        "echo ''\n",  # an empty file
        "exit 1\n",  # gh fails every time
        "echo '!!!not base64!!!'\n",  # undecodable
    ],
)
def test_fetch_step_refuses_an_empty_or_failing_fetch(tmp_path, gh_body):
    proc, output, _ = run_fetch_step(tmp_path, gh_body)
    assert proc.returncode != 0
    assert "refusing to run the gate" in proc.stdout + proc.stderr
    assert output == ""


def test_fetch_step_retries_a_flaky_gh_three_times(tmp_path):
    content = base64.b64encode(SCRIPT_BODY.encode()).decode()
    counter = tmp_path / "count"
    counter.write_text("0")
    # every file's first two tries fail: the counter is per call, so fail on calls 1, 2 of each file
    body = (
        f"n=$(($(cat '{counter}') + 1)); echo $n > '{counter}'\n"
        "[ $((n % 3)) -ne 0 ] && exit 1\n"
        f"echo '{content}'\n"
    )
    proc, output, _ = run_fetch_step(tmp_path, body)
    assert proc.returncode == 0, proc.stderr
    assert counter.read_text().strip() == "12"
