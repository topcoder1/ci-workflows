"""The review gate's reusable workflow (.github/workflows/review-gate.yml).

Static pins over the parsed workflow. Every expectation is written out here, never read
back from the file under test.

The gate runs base-branch code only: it checks nothing out, fetches its scripts at run
time at one commit of topcoder1/ci-workflows, and reads the pull request through the API.
Its checks are `review-gate` and `review-gate (shadow)`, written through the Checks API;
no job may carry either name.

When findings are due a re-check, two jobs re-check them with each lane's own model, each
holding only its own lane's key and a read-only token, and `review-gate apply` runs the
gate again with their results; the jobs that write checks see no key.

The second half pins the review lanes' side (claude-review.yml, codex-review.yml): the
jobs and permissions they keep, the steps that read the gate's mode and publish a lane
result, and those steps' scripts run as shipped against a stand-in `gh`.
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

# The commit a reusable workflow's own file runs at, as its jobs see it; `github.workflow_sha` is the
# caller's. Read through JSON, as actionlint 1.7.12 doesn't know the field.
OWN_COMMIT = "${{ fromJSON(toJSON(job)).workflow_sha }}"
# What the workflow could be told in its place, each of which must run nothing.
NO_COMMIT = ["", "main", "c" * 39, "C" * 40, "c" * 40 + "\nmain"]

CHECK_NAMES = {"review-gate", "review-gate (shadow)"}
SCRIPTS = [
    "review-gate.mjs",
    "review-gate-core.mjs",
    "classify.mjs",
    "classifier-deps.mjs",
]
JOBS = ["compute", "recheck-claude", "recheck-codex", "apply"]
# The re-check jobs, each with its lane and the one key it may see.
RECHECK_JOBS = {"recheck-claude": "claude", "recheck-codex": "codex"}
KEY_OF = {"recheck-claude": "ANTHROPIC_API_KEY", "recheck-codex": "OPENAI_API_KEY"}
MODEL_KEYS = {"ANTHROPIC_API_KEY", "OPENAI_API_KEY"}
# Read-only: a re-check job reads the pull request, calls its model and writes nothing to
# GitHub but its artifact.
RECHECK_PERMISSIONS = {"contents": "read", "pull-requests": "read"}
# The model each lane runs today (claude-review.yml's --model, codex-review.yml's
# CODEX_MODEL): each lane's findings are re-checked by the lane's own model.
LANE_MODELS = {"claude": "claude-sonnet-5-6", "codex": "gpt-6.2-sol"}
# Decided from compute's outputs, never from its result: a compute job whose script exits 1
# (it held a pull request, or a GitHub call failed as it gated one) ends red and still sets
# them. `!cancelled()`, not always(): a cancelled run starts no paid model calls.
JOB_IF = {
    "recheck-claude": "${{ !cancelled() && needs.compute.outputs.recheck_claude == 'true' }}",
    "recheck-codex": "${{ !cancelled() && needs.compute.outputs.recheck_codex == 'true' }}",
    "apply": "${{ !cancelled() && (needs.compute.outputs.recheck_claude == 'true' || needs.compute.outputs.recheck_codex == 'true') }}",
}
JOB_NEEDS = {
    "recheck-claude": "compute",
    "recheck-codex": "compute",
    "apply": ["compute", "recheck-claude", "recheck-codex"],
}
RECHECK_SCRIPTS = ["review-gate-recheck.mjs", "review-gate-recheck-prompt.md"]
RECHECKS_DIR = "${{ runner.temp }}/review-gate-rechecks"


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


def job_step(wf, job_id, step_id):
    found = [s for s in wf["jobs"][job_id]["steps"] if s.get("id") == step_id]
    assert len(found) == 1, f"expected one step with id {step_id} in {job_id}"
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
        "scripts_ref": "",
        "claude_recheck_model": LANE_MODELS["claude"],
        "codex_recheck_model": LANE_MODELS["codex"],
    }
    if set(inputs) != set(expected_defaults) | {"codex_classes", "publish_status"}:
        bad.append(f"inputs are {sorted(inputs)}")
    for name, default in expected_defaults.items():
        spec = inputs.get(name, {})
        if spec.get("default") != default or spec.get("type") != "string":
            bad.append(f"input {name} is not a string defaulting to {default}")
        if spec.get("required"):
            bad.append(f"input {name} is required")
    publish = inputs.get("publish_status", {})
    if publish.get("type") != "boolean" or publish.get("default") is not False or publish.get("required"):
        bad.append("publish_status is not a boolean, off unless the caller sets it")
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
    if list(jobs) != JOBS:
        bad.append(f"jobs are {list(jobs)}, not {JOBS}")
    for job_id, job in jobs.items():
        if job_id in CHECK_NAMES or job.get("name") in CHECK_NAMES:
            bad.append(f"job {job_id} is named like a check")
        for s in job.get("steps", []):
            if str(s.get("uses", "")).startswith("actions/checkout"):
                bad.append(f"job {job_id} checks out code")
        if "timeout-minutes" not in job:
            bad.append(f"job {job_id} has no timeout-minutes")
        if "concurrency" in job:
            bad.append(f"job {job_id}: the caller owns concurrency; a group here would collide with it")
        # One key per job: a re-check job names and reads only its own lane's key; the jobs
        # that write checks name and read none, and no job reads any other secret.
        text = json.dumps(job)
        own = {KEY_OF[job_id]} if job_id in KEY_OF else set()
        named = {key for key in MODEL_KEYS if key in text}
        read = set(re.findall(r"secrets\.(\w+)", text))
        if named != own or read != own:
            bad.append(f"job {job_id} names key(s) {sorted(named)} and reads secret(s) {sorted(read)}, not {sorted(own)}")
        if "needs.compute.result" in text:
            bad.append(f"job {job_id} decides from needs.compute.result, not compute's outputs")
        if job_id in JOB_IF and job.get("if") != JOB_IF[job_id]:
            bad.append(f"job {job_id}'s if is {job.get('if')!r}")
        if job_id in JOB_NEEDS and job.get("needs") != JOB_NEEDS[job_id]:
            bad.append(f"job {job_id} needs {job.get('needs')!r}")
    compute = jobs.get("compute", {})
    if compute.get("name") != "review-gate compute":
        bad.append("the job is not named `review-gate compute`")
    # Neither job may name its permissions, nor the workflow for them: a job that named
    # `statuses: write` would fail at startup in every repository whose caller doesn't grant it,
    # and one that named the rest without it could write no status where the caller does.
    for job_id in ("compute", "apply"):
        if "permissions" in (jobs.get(job_id) or {}):
            bad.append(f"job {job_id} permissions are {jobs[job_id]['permissions']}, not the caller's")
    for job_id in RECHECK_JOBS:
        got = (jobs.get(job_id) or {}).get("permissions")
        if got != RECHECK_PERMISSIONS:
            bad.append(f"job {job_id} permissions are {got}")
    if (jobs.get("apply") or {}).get("name") != "review-gate apply":
        bad.append("the apply job is not named `review-gate apply`")
    if "permissions" in wf:
        bad.append(f"workflow-level permissions are {wf['permissions']}, not the caller's")
    if "concurrency" in wf:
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
        (lambda wf: wf["jobs"]["compute"].update(permissions={"checks": "write", "statuses": "write"}), "permissions are"),
        (lambda wf: wf["jobs"]["compute"].update(permissions={}), "permissions are"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["publish_status"].update(default=True), "publish_status"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["publish_status"].update(type="string"), "publish_status"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"].pop("publish_status"), "inputs are"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["codex_classes"].update(default="standard"), "codex_classes"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["codex_classes"].update(required=False), "codex_classes"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"]["scripts_ref"].update(default="main"), "scripts_ref"),
        (lambda wf: triggers(wf)["workflow_call"]["inputs"].update(codex_paths_ignore={"type": "string"}), "inputs are"),
        (lambda wf: triggers(wf)["workflow_call"]["secrets"]["OPENAI_API_KEY"].update(required=True), "required"),
        (lambda wf: triggers(wf)["workflow_call"]["secrets"].pop("ANTHROPIC_API_KEY"), "secrets are"),
        (lambda wf: wf.update(concurrency={"group": "x"}), "concurrency"),
        (lambda wf: wf.update(permissions={}), "workflow-level permissions"),
        (lambda wf: wf.update(permissions={"contents": "read"}), "workflow-level permissions"),
        # The re-check jobs and apply.
        (lambda wf: wf["jobs"].pop("apply"), "jobs are"),
        (lambda wf: wf["jobs"]["recheck-claude"]["permissions"].update(checks="write"), "permissions are"),
        (lambda wf: wf["jobs"]["recheck-codex"]["permissions"].update({"pull-requests": "write"}), "permissions are"),
        (lambda wf: wf["jobs"]["recheck-codex"]["permissions"].update(issues="read"), "permissions are"),
        (lambda wf: wf["jobs"]["recheck-codex"].pop("permissions"), "permissions are"),
        (lambda wf: wf["jobs"]["apply"].update(permissions={"checks": "write"}), "permissions are"),
        (
            lambda wf: job_step(wf, "recheck-codex", "recheck")["env"].update(
                ANTHROPIC_API_KEY="${{ secrets.ANTHROPIC_API_KEY }}"
            ),
            "key",
        ),
        (lambda wf: job_step(wf, "recheck-claude", "recheck")["env"].pop("ANTHROPIC_API_KEY"), "key"),
        (lambda wf: step(wf, "gate")["env"].update(OPENAI_API_KEY="${{ secrets.OPENAI_API_KEY }}"), "key"),
        (
            lambda wf: job_step(wf, "apply", "gate")["env"].update(ANTHROPIC_API_KEY="${{ secrets.ANTHROPIC_API_KEY }}"),
            "key",
        ),
        (lambda wf: job_step(wf, "apply", "gate")["env"].update(TOKEN="${{ secrets.AUTOMERGE_PAT }}"), "secret"),
        (
            lambda wf: wf["jobs"]["recheck-claude"].update(
                {"if": "${{ always() && needs.compute.outputs.recheck_claude == 'true' }}"}
            ),
            "if is",
        ),
        (lambda wf: wf["jobs"]["recheck-codex"].update({"if": "needs.compute.outputs.recheck_codex == 'true'"}), "if is"),
        (
            lambda wf: wf["jobs"]["apply"].update({"if": "${{ !cancelled() && needs.compute.result == 'success' }}"}),
            "needs.compute.result",
        ),
        (lambda wf: wf["jobs"]["apply"].update(needs=["compute", "recheck-claude"]), "needs"),
        (lambda wf: wf["jobs"]["recheck-claude"].update(needs=["compute", "recheck-codex"]), "needs"),
        (lambda wf: wf["jobs"]["apply"].update(name="review-gate"), "named like a check"),
        (lambda wf: wf["jobs"]["apply"].update(name="apply"), "review-gate apply"),
        (lambda wf: wf["jobs"]["recheck-codex"].pop("timeout-minutes"), "timeout-minutes"),
        (lambda wf: wf["jobs"]["recheck-claude"].update(concurrency={"group": "x"}), "concurrency"),
        (
            lambda wf: triggers(wf)["workflow_call"]["inputs"]["claude_recheck_model"].update(default="claude-opus-4-6"),
            "claude_recheck_model",
        ),
        (
            lambda wf: triggers(wf)["workflow_call"]["inputs"]["codex_recheck_model"].update(default="gpt-5.5"),
            "codex_recheck_model",
        ),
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

    # Every fetch names that commit and no other ref.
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


def test_only_each_recheck_job_sees_its_own_key():
    wf = load()
    for job_id in ("compute", "apply"):
        text = json.dumps(wf["jobs"][job_id])
        assert "secrets." not in text, job_id
        assert "ANTHROPIC_API_KEY" not in text and "OPENAI_API_KEY" not in text, job_id
    for job_id, key in KEY_OF.items():
        job = wf["jobs"][job_id]
        other = (MODEL_KEYS - {key}).pop()
        assert other not in json.dumps(job), job_id
        # Only the step that runs the model holds the key, from the secret of its name.
        holders = [s for s in job["steps"] if key in json.dumps(s)]
        assert [s.get("id") for s in holders] == ["recheck"], job_id
        assert holders[0]["env"][key] == "${{ secrets." + key + " }}"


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
    assert env["PUBLISH_STATUS"] == "${{ inputs.publish_status }}"
    assert "jq -cn" in run and "--config" in run
    assert "GITHUB_SERVER_URL" in run and "GITHUB_RUN_ID" in run


def test_every_step_is_hardened():
    for job_id, job in load()["jobs"].items():
        for s in job["steps"]:
            if "run" not in s:
                continue
            run = s["run"]
            assert run.lstrip().startswith("set -euo pipefail"), (job_id, s.get("name"))
            assert "${{" not in run, (job_id, s.get("name"))
            # Every `gh` and `node` reads no stdin.
            for line in run.replace("\\\n", " ").splitlines():
                if re.search(r"(^|[;&|!(]|\$\(|\b(?:if|then|else|elif|do)\b)\s*(node|gh)\s", line):
                    assert "< /dev/null" in line, (job_id, line)


def test_actions_are_pinned_as_the_repo_pins_them():
    pinned = {"actions/setup-node@v7", "actions/upload-artifact@v7", "actions/download-artifact@v8"}
    for job_id, job in load()["jobs"].items():
        for s in job["steps"]:
            if "uses" in s:
                assert s["uses"] in pinned, (job_id, s["uses"])


# --- the gate step, run for real against a stand-in script ---------------------------


def run_gate_step(tmp_path, exit_code, classes, log="", merged=False, publish="false"):
    """Run the `gate` step's shell with a stand-in review-gate.mjs; return its outputs.

    The stand-in writes `log` to stderr, as the script logs, and both due files, as runGate
    writes them before it returns. `merged` sends the step's stderr into its stdout, one stream
    in the order written, as the runner's log shows them.
    """

    scripts = tmp_path / "scripts"
    scripts.mkdir()
    (scripts / "review-gate.mjs").write_text(
        "import { writeFileSync } from 'node:fs';\n"
        "const a = process.argv.slice(2);\n"
        "const at = (f) => a[a.indexOf(f) + 1];\n"
        "writeFileSync(at('--due-out') + '/argv.json', JSON.stringify(a));\n"
        "for (const lane of ['claude', 'codex']) writeFileSync(at('--due-out') + `/due-${lane}.json`, '[]\\n');\n"
        f"process.stderr.write({json.dumps(log)});\n"
        "process.stdout.write('recheck_claude=true\\nrecheck_codex=false\\n');\n"
        f"process.exitCode = {exit_code};\n"
    )
    proc, outputs, runner = gate_step(tmp_path, scripts, classes, merged, publish)
    argv = json.loads(next(runner.glob("review-gate-due.*/argv.json")).read_text())
    return proc, outputs, argv


def gate_step(tmp_path, scripts, classes, merged=False, publish="false"):
    """Run the `gate` step's shell on the scripts in `scripts`; return the process, the outputs
    and the runner's temp directory."""

    if shutil.which("node") is None or shutil.which("jq") is None:
        pytest.fail("node and jq are needed to run the gate step")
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
        "PUBLISH_STATUS": publish,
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
    return proc, outputs, runner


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
        "publish_status": False,
    }


def test_a_caller_that_asks_for_the_commit_status_gets_it_from_both_gate_runs(tmp_path):
    for name in ("compute", "apply"):
        (tmp_path / name).mkdir()
    proc, _, argv = run_gate_step(tmp_path / "compute", 0, "standard", publish="true")
    assert proc.returncode == 0, proc.stderr
    assert json.loads(argv[argv.index("--config") + 1])["publish_status"] is True
    proc, argv = run_apply_gate_step(tmp_path / "apply", 0, publish="true")
    assert proc.returncode == 0, proc.stderr
    assert json.loads(argv[argv.index("--config") + 1])["publish_status"] is True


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


@pytest.mark.parametrize("script", ["declares-only", "cut-before-its-call"])
def test_gate_step_fails_a_script_that_exits_0_without_its_due_files(tmp_path, script):
    """The script exits 0 only after writing both due files, so one that exits 0 without them
    never started gating: a module that only declares, or review-gate.mjs cut before the lines
    that call main (it parses, and gates nothing). The step keeps the exit, then fails, once
    workflow commands are back on, so the runner reads its error."""

    scripts = tmp_path / "scripts"
    scripts.mkdir()
    if script == "declares-only":
        (scripts / "review-gate.mjs").write_text("export const x = 1;\n")
    else:
        source = (ROOT / ".github" / "scripts" / "review-gate.mjs").read_text()
        (scripts / "review-gate.mjs").write_text(source[: source.index("\nlet invoked") + 1])
        # its only local imports
        for name in ("review-gate-core.mjs", "classifier-deps.mjs"):
            shutil.copy(ROOT / ".github" / "scripts" / name, scripts / name)
    proc, outputs, runner = gate_step(tmp_path, scripts, "standard")
    assert outputs["gate_rc"] == "0"
    assert proc.returncode != 0, proc.stdout
    assert not list(runner.glob("review-gate-due.*/*"))
    lines = proc.stdout.splitlines()
    error = [i for i, line in enumerate(lines) if line.startswith("::error::")]
    assert error and "without writing its due files" in lines[error[0]], proc.stdout
    resume = re.compile(r"::[0-9a-f]{32,}::")
    assert any(resume.fullmatch(line) for line in lines[: error[0]]), proc.stdout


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


@pytest.mark.parametrize("ref", ["../x", "a..b", "main?x=1", "main#f", "a b", "main\nx", "$(id)"])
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
# Two statements: cut after the first, the file still parses.
TWO_STATEMENTS = "export const x = 1;\nexport const y = 2;\n"


def contents_answer(body, **change):
    """A contents-API answer for the file `body`, as GitHub sends one: its bytes in base64, a
    line break after every 60 characters, and `size` in bytes. A change to None drops that field."""
    data = body.encode()
    packed = base64.b64encode(data).decode()
    answer = {
        "type": "file",
        "encoding": "base64",
        "size": len(data),
        "content": "".join(packed[i : i + 60] + "\n" for i in range(0, len(packed), 60)),
    }
    answer.update(change)
    return {k: v for k, v in answer.items() if v is not None}


def answering_gh(tmp_path, answer):
    """The body of a stand-in `gh` that answers as GitHub does: `answer` as JSON (a string as it
    is), or, called with `--jq <filter>`, that filter's result over it, a string printed raw, as
    gh prints it."""
    if shutil.which("jq") is None:
        pytest.fail("jq is needed to fetch the scripts")
    path = tmp_path / "answer.json"
    path.write_text(answer if isinstance(answer, str) else json.dumps(answer))
    return (
        'filter=""; prev=""\n'
        'for a in "$@"; do [ "$prev" = "--jq" ] && filter="$a"; prev="$a"; done\n'
        f"if [ -n \"$filter\" ]; then jq -r \"$filter\" '{path}'; else cat '{path}'; fi\n"
    )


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
    log = tmp_path / "gh-calls"
    gh = f"echo \"$@\" >> '{log}'\n" + answering_gh(tmp_path, contents_answer(SCRIPT_BODY))
    proc, output, runner = run_fetch_step(tmp_path, gh)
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
        lambda tmp_path: "exit 0\n",  # an empty answer
        lambda tmp_path: answering_gh(tmp_path, contents_answer("")),  # an empty file
        lambda tmp_path: "exit 1\n",  # gh fails every time
        lambda tmp_path: answering_gh(tmp_path, contents_answer(SCRIPT_BODY, content="!!!not base64!!!\n")),
    ],
    ids=["empty-answer", "empty-file", "gh-fails", "undecodable"],
)
def test_fetch_step_refuses_an_empty_or_failing_fetch(tmp_path, gh_body):
    proc, output, _ = run_fetch_step(tmp_path, gh_body(tmp_path))
    assert proc.returncode != 0
    assert "refusing to run the gate" in proc.stdout + proc.stderr
    assert output == ""


def test_fetch_step_takes_a_whole_answer_byte_for_byte_across_its_lines(tmp_path):
    # 111 bytes, four of them in two non-ASCII letters: 148 base64 characters, in three lines
    body = "export const note = 'café, naïve';\n" * 3
    answer = contents_answer(body)
    assert answer["size"] == 111 and answer["content"].count("\n") == 3
    proc, output, _ = run_fetch_step(tmp_path, answering_gh(tmp_path, answer))
    assert proc.returncode == 0, proc.stderr
    directory = Path(output.strip().removeprefix("dir="))
    for name in SCRIPTS:
        assert (directory / name).read_bytes() == body.encode()


# Contents answers that are not whole, refused by every job's fetch.
NOT_WHOLE = [
    # cut between its two statements: the first alone, still valid base64, beside the file's size
    pytest.param(contents_answer(TWO_STATEMENTS[:20], size=len(TWO_STATEMENTS)), id="short-content"),
    # the answer itself cut off before its end
    pytest.param(json.dumps(contents_answer(TWO_STATEMENTS))[:60], id="truncated-answer"),
    pytest.param(contents_answer(TWO_STATEMENTS, encoding="none"), id="encoding-none"),
    pytest.param(contents_answer(TWO_STATEMENTS, size=None), id="no-size"),
    pytest.param(contents_answer(TWO_STATEMENTS, size=str(len(TWO_STATEMENTS))), id="size-a-string"),
    pytest.param(contents_answer(TWO_STATEMENTS, size=len(TWO_STATEMENTS) + 0.5), id="size-a-fraction"),
]


@pytest.mark.parametrize("answer", NOT_WHOLE)
def test_fetch_step_refuses_an_answer_that_is_not_whole(tmp_path, answer):
    """A contents answer counts only when whole: `encoding` base64, a string `content` decoding to
    exactly `size` bytes, `size` a whole number. A copy of review-gate.mjs cut between two
    statements can still run and exit 0, having gated nothing."""

    proc, output, _ = run_fetch_step(tmp_path, answering_gh(tmp_path, answer))
    assert proc.returncode != 0
    assert "refusing to run the gate" in proc.stdout + proc.stderr
    assert output == ""


def test_fetch_step_retries_a_flaky_gh_three_times(tmp_path):
    counter = tmp_path / "count"
    counter.write_text("0")
    # every file's first two tries fail: the counter is per call, so fail on calls 1, 2 of each file
    body = (
        f"n=$(($(cat '{counter}') + 1)); echo $n > '{counter}'\n"
        "[ $((n % 3)) -ne 0 ] && exit 1\n"
    ) + answering_gh(tmp_path, contents_answer(SCRIPT_BODY))
    proc, output, _ = run_fetch_step(tmp_path, body)
    assert proc.returncode == 0, proc.stderr
    assert counter.read_text().strip() == "12"


# --- the re-check jobs and apply ----------------------------------------------------------


def test_the_recheck_models_are_each_lanes_own():
    inputs = triggers(load())["workflow_call"]["inputs"]
    defaults = {name: inputs[f"{name}_recheck_model"]["default"] for name in LANE_MODELS}
    assert defaults == LANE_MODELS
    # Read back from the lanes too, so a main merge that moves a lane's model fails here
    # until the re-check default follows it.
    review = lane(CLAUDE_LANE)["jobs"]["review"]["steps"]
    claude_args = [s["with"]["claude_args"] for s in review if "claude_args" in (s.get("with") or {})]
    assert len(claude_args) == 1
    assert re.findall(r"--model\s+(\S+)", claude_args[0]) == [defaults["claude"]]
    assert lane(CODEX_LANE)["jobs"]["codex-review"]["env"]["CODEX_MODEL"] == defaults["codex"]


# The settings file the Claude lane's review step passes with --settings, and how the step
# that writes it names it: a jq program's output into the secret redactor's folder.
CLAUDE_SETTINGS_ARG = '"${{ runner.temp }}/secret-redactor/settings.json"'
CLAUDE_SETTINGS_DIR = 'dir="${RUNNER_TEMP:?RUNNER_TEMP is not set}/secret-redactor"'
CLAUDE_SETTINGS_WRITE = '> "$dir/settings.json"'
# All the Claude lane says about effort or thinking: one variable in that settings file. The
# re-check sends the same effort (CLAUDE_EFFORT in review-gate-recheck.mjs).
LANE_EFFORT = ['CLAUDE_CODE_EFFORT_LEVEL: "high']


def claude_settings_writer(wf):
    """The review job's one step that writes the settings file its review step passes."""
    writers = [s for s in wf["jobs"]["review"]["steps"] if CLAUDE_SETTINGS_WRITE in (s.get("run") or "")]
    assert len(writers) == 1
    assert CLAUDE_SETTINGS_DIR in writers[0]["run"]
    return writers[0]


def claude_lane_effort_or_thinking(wf):
    """Each word about effort or thinking where the Claude lane's review step takes its
    settings, with the value after it: in the step's claude_args; in the env it runs with (the
    workflow's, its job's and its own); and in the jq program that writes the settings file
    it passes with --settings."""
    job = wf["jobs"]["review"]
    review = [s for s in job["steps"] if "claude_args" in (s.get("with") or {})]
    assert len(review) == 1
    args = review[0]["with"]["claude_args"]
    assert re.findall(r'--settings\s+("[^"]*"|\S+)', args) == [CLAUDE_SETTINGS_ARG]
    run = claude_settings_writer(wf)["run"]
    end = run.index(CLAUDE_SETTINGS_WRITE)
    program = run[run.rindex("jq ", 0, end) : end]
    env = {**(wf.get("env") or {}), **(job.get("env") or {}), **(review[0].get("env") or {})}
    said = [args, program, *(f"{name}={value}" for name, value in env.items())]
    return re.findall(r"""[\w-]*(?:effort|thinking)\w*(?:[=: ]+["']?\w+)?""", "\n".join(said), re.I)


def test_the_claude_lane_sets_high_effort_and_nothing_else_about_thinking():
    # The Claude re-check sends `effort: high` and no thinking setting, as the lane runs it
    # (test_review_gate_recheck.mjs's request tests). Read back only from where the lane's
    # review step takes its settings, so a word anywhere else doesn't count.
    text = (LANE_WORKFLOWS / CLAUDE_LANE).read_text()
    assert claude_lane_effort_or_thinking(yaml.safe_load(text)) == LANE_EFFORT
    # Controls. A word outside those places doesn't fail it: here the name of the step that
    # writes the settings file, and a line of its script outside the jq program.
    wf = yaml.safe_load(text)
    writer = claude_settings_writer(wf)
    writer["name"] += " (best-effort, no extended thinking)"
    assert writer["run"].count("\njq -n ") == 1
    writer["run"] = writer["run"].replace("\njq -n ", "\n# A best-effort note on thinking.\njq -n ")
    assert claude_lane_effort_or_thinking(wf) == LANE_EFFORT
    # An effort flag in claude_args fails it.
    model_line = f"--model {LANE_MODELS['claude']}\n"
    assert text.count(model_line) == 1
    flagged = text.replace(model_line, f"{model_line}            --effort high\n")
    assert claude_lane_effort_or_thinking(yaml.safe_load(flagged)) == ["--effort high", *LANE_EFFORT]
    # So does a thinking setting in the settings file's jq program, in the step's env, or in
    # the workflow's top-level env.
    wf = yaml.safe_load(text)
    writer = claude_settings_writer(wf)
    hooks = "disableAllHooks: false,\n"
    assert writer["run"].count(hooks) == 1
    writer["run"] = writer["run"].replace(hooks, f"{hooks}  alwaysThinkingEnabled: true,\n")
    assert claude_lane_effort_or_thinking(wf) == ["alwaysThinkingEnabled: true", *LANE_EFFORT]
    wf = yaml.safe_load(text)
    step = next(s for s in wf["jobs"]["review"]["steps"] if "claude_args" in (s.get("with") or {}))
    step["env"] = {"MAX_THINKING_TOKENS": "0"}
    assert claude_lane_effort_or_thinking(wf) == [*LANE_EFFORT, "MAX_THINKING_TOKENS=0"]
    wf = yaml.safe_load(text)
    wf["env"] = {"MAX_THINKING_TOKENS": "0"}
    assert claude_lane_effort_or_thinking(wf) == [*LANE_EFFORT, "MAX_THINKING_TOKENS=0"]


def test_the_recheck_jobs_steps():
    wf = load()
    for job_id, lane_name in RECHECK_JOBS.items():
        steps = wf["jobs"][job_id]["steps"]
        assert [s.get("id") or s.get("uses") for s in steps] == [
            "fetch",
            "actions/setup-node@v7",
            "actions/download-artifact@v8",
            "recheck",
            "actions/upload-artifact@v7",
        ], job_id
        fetch, node, download, run, upload = steps
        assert fetch["env"] == {
            "GH_TOKEN": "${{ github.token }}",
            "SCRIPTS_SHA": "${{ needs.compute.outputs.scripts_sha }}",
        }
        assert node["with"] == {"node-version": "22"}
        # This run's due findings. A missing artifact fails the job (no if, no
        # continue-on-error), and apply then reports the lane's re-check failed.
        assert download["with"] == {"name": "review-gate-due", "path": "${{ runner.temp }}/review-gate-due"}
        key = KEY_OF[job_id]
        assert run["env"] == {
            key: "${{ secrets." + key + " }}",
            "GH_TOKEN": "${{ github.token }}",
            "SCRIPTS": "${{ steps.fetch.outputs.dir }}",
            "DUE_DIR": "${{ runner.temp }}/review-gate-due",
            "MODEL": "${{ inputs." + lane_name + "_recheck_model }}",
        }
        assert upload["with"] == {
            "name": f"review-gate-recheck-{lane_name}",
            "path": "${{ steps.recheck.outputs.out_dir }}",
            "if-no-files-found": "error",
            # "Re-run failed jobs" uploads again.
            "overwrite": True,
        }
        for s in steps:
            assert "if" not in s and "continue-on-error" not in s, (job_id, s.get("name"))


def test_the_apply_jobs_steps():
    steps = load()["jobs"]["apply"]["steps"]
    assert [s.get("id") or s.get("uses") for s in steps] == [
        "fetch",
        "actions/setup-node@v7",
        "actions/download-artifact@v8",
        "actions/download-artifact@v8",
        "mark",
        "gate",
    ]
    fetch, node, claude, codex, mark, gate = steps
    assert fetch["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "SCRIPTS_SHA": "${{ needs.compute.outputs.scripts_sha }}",
    }
    assert node["with"] == {"node-version": "22"}
    # A lane's results are read only from its job that succeeded; any other result is the
    # lane's .failed marker (the mark step), never a pass.
    for download, lane_name in ((claude, "claude"), (codex, "codex")):
        assert download["if"] == "${{ needs.recheck-" + lane_name + ".result == 'success' }}"
        assert download["continue-on-error"] is True
        assert download["with"] == {"name": f"review-gate-recheck-{lane_name}", "path": RECHECKS_DIR}
    assert mark["env"] == {
        "RECHECKS": RECHECKS_DIR,
        "WANT_CLAUDE": "${{ needs.compute.outputs.recheck_claude }}",
        "WANT_CODEX": "${{ needs.compute.outputs.recheck_codex }}",
        "CLAUDE_RESULT": "${{ needs.recheck-claude.result }}",
        "CODEX_RESULT": "${{ needs.recheck-codex.result }}",
    }
    assert gate["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "SCRIPTS": "${{ steps.fetch.outputs.dir }}",
        "SCRIPTS_SHA": "${{ needs.compute.outputs.scripts_sha }}",
        "RECHECKS": RECHECKS_DIR,
        "GATE_WORKFLOW": "${{ inputs.gate_workflow }}",
        "CLAUDE_WORKFLOW": "${{ inputs.claude_workflow }}",
        "CODEX_WORKFLOW": "${{ inputs.codex_workflow }}",
        "CODEX_CLASSES": "${{ inputs.codex_classes }}",
        "PUBLISH_STATUS": "${{ inputs.publish_status }}",
    }
    for s in (fetch, node, mark, gate):
        assert "if" not in s and "continue-on-error" not in s, s.get("name")


def test_the_scripts_commit_is_the_workflows_own_unless_a_trial_names_one(tmp_path):
    assert step(load(), "resolve")["env"]["OWN_SHA"] == OWN_COMMIT
    # No call at all: a stand-in `gh` that is reached fails the step.
    env = {"GH_TOKEN": "stub", "SCRIPTS_REF": "", "OWN_SHA": "c" * 40}
    proc, outputs, _ = run_job_step(tmp_path, "compute", "resolve", env)
    assert (proc.returncode, outputs) == (0, {"scripts_sha": "c" * 40}), proc.stderr
    for ref in ("main", "a-trial"):
        says = f'[ "$2" = repos/topcoder1/ci-workflows/commits/{ref} ] && echo {"d" * 40}\n'
        proc, outputs, _ = run_job_step(tmp_path, "compute", "resolve", {**env, "SCRIPTS_REF": ref}, says)
        assert (proc.returncode, outputs) == (0, {"scripts_sha": "d" * 40}), proc.stderr


@pytest.mark.parametrize("sha", [*NO_COMMIT, "c" * 40 + "\nscripts_sha=" + "d" * 40])
def test_a_workflow_commit_that_cannot_be_told_runs_nothing(tmp_path, sha):
    env = {"GH_TOKEN": "stub", "SCRIPTS_REF": "", "OWN_SHA": sha}
    proc, outputs, _ = run_job_step(tmp_path, "compute", "resolve", env)
    assert proc.returncode == 1 and outputs == {}, outputs
    assert "::error::could not tell which commit" in proc.stdout


def test_only_compute_resolves_the_scripts_commit():
    for job_id, job in load()["jobs"].items():
        if job_id != "compute":
            text = json.dumps(job)
            assert "scripts_ref" not in text and "/commits/" not in text, job_id


STUB_GH_UNEXPECTED = 'echo "gh stub: unexpected call: $*" >&2\nexit 64\n'


def run_job_step(tmp_path, job_id, step_id, env, gh_body=STUB_GH_UNEXPECTED, merged=False):
    """Run a step's shell as the runner would, with a stand-in `gh` (gh_body) and a `sleep`
    that returns at once. `merged` sends stderr into stdout, one stream in the order written,
    as the runner's log shows them. Returns (process, GITHUB_OUTPUT as a dict, RUNNER_TEMP)."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(exist_ok=True)
    for name, body in {"gh": gh_body, "sleep": ""}.items():
        tool = bin_dir / name
        tool.write_text("#!/bin/sh\n" + body)
        tool.chmod(0o755)
    runner = tmp_path / "runner"
    runner.mkdir(exist_ok=True)
    out = tmp_path / "output.txt"
    out.write_text("")
    proc = subprocess.run(
        ["bash", "-e", "-c", job_step(load(), job_id, step_id)["run"]],
        env={"PATH": f"{bin_dir}:{os.environ['PATH']}", "RUNNER_TEMP": str(runner), "GITHUB_OUTPUT": str(out), **env},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT if merged else subprocess.PIPE,
        text=True,
    )
    outputs = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
    return proc, outputs, runner


# The files each job fetches at compute's commit, and what its refusal ends with.
FETCHED = {"recheck-claude": RECHECK_SCRIPTS, "recheck-codex": RECHECK_SCRIPTS, "apply": SCRIPTS}
REFUSAL = {
    "recheck-claude": "refusing to re-check.",
    "recheck-codex": "refusing to re-check.",
    "apply": "refusing to run the gate.",
}


@pytest.mark.parametrize("job_id", sorted(FETCHED))
def test_fetch_gets_the_jobs_files_at_computes_commit(tmp_path, job_id):
    log = tmp_path / "gh-calls"
    gh_body = f"echo \"$@\" >> '{log}'\n" + answering_gh(tmp_path, contents_answer(SCRIPT_BODY))
    proc, outputs, runner = run_job_step(tmp_path, job_id, "fetch", {"SCRIPTS_SHA": "b" * 40}, gh_body)
    assert proc.returncode == 0, proc.stderr
    directory = Path(outputs["dir"])
    assert directory.parent == runner
    assert sorted(f.name for f in directory.iterdir()) == sorted(FETCHED[job_id])
    for name in FETCHED[job_id]:
        assert (directory / name).read_text() == SCRIPT_BODY
    calls = log.read_text().splitlines()
    assert len(calls) == len(FETCHED[job_id])
    for name in FETCHED[job_id]:
        url = f"repos/topcoder1/ci-workflows/contents/.github/scripts/{name}?ref={'b' * 40}"
        assert any(url in call for call in calls), name


@pytest.mark.parametrize("job_id", sorted(FETCHED))
@pytest.mark.parametrize(
    "sha", ["", "main", "b" * 39, "b" * 41, "B" * 40, "b" * 40 + " x", "b" * 40 + "\nx", "$(id)"]
)
def test_fetch_refuses_anything_but_a_full_commit(tmp_path, job_id, sha):
    log = tmp_path / "gh-calls"
    proc, outputs, _ = run_job_step(tmp_path, job_id, "fetch", {"SCRIPTS_SHA": sha}, f"echo \"$@\" >> '{log}'\necho 'eA=='\n")
    assert proc.returncode != 0
    assert "::error::" in proc.stdout
    assert not log.exists() and outputs == {}


@pytest.mark.parametrize("job_id", sorted(FETCHED))
@pytest.mark.parametrize(
    "gh_body",
    [
        lambda tmp_path: "exit 1\n",  # gh fails every time
        lambda tmp_path: "echo ''\n",  # an empty answer
        lambda tmp_path: answering_gh(tmp_path, contents_answer("")),  # an empty file
        lambda tmp_path: answering_gh(tmp_path, contents_answer(SCRIPT_BODY, content="!!!not base64!!!\n")),
    ],
    ids=["gh-fails", "empty-answer", "empty-file", "undecodable"],
)
def test_fetch_refuses_a_failing_or_empty_fetch(tmp_path, job_id, gh_body):
    proc, outputs, _ = run_job_step(tmp_path, job_id, "fetch", {"SCRIPTS_SHA": "b" * 40}, gh_body(tmp_path))
    assert proc.returncode != 0
    assert "::error::" in proc.stdout and "refusing" in proc.stdout
    assert outputs == {}


@pytest.mark.parametrize("job_id", sorted(FETCHED))
def test_fetch_takes_a_whole_answer_byte_for_byte_across_its_lines(tmp_path, job_id):
    # compute's case: 111 bytes, four of them in two non-ASCII letters, in three base64 lines
    body = "export const note = 'café, naïve';\n" * 3
    proc, outputs, _ = run_job_step(
        tmp_path, job_id, "fetch", {"SCRIPTS_SHA": "b" * 40}, answering_gh(tmp_path, contents_answer(body))
    )
    assert proc.returncode == 0, proc.stderr
    for name in FETCHED[job_id]:
        assert (Path(outputs["dir"]) / name).read_bytes() == body.encode()


@pytest.mark.parametrize("job_id", sorted(FETCHED))
@pytest.mark.parametrize("answer", NOT_WHOLE)
def test_fetch_refuses_an_answer_that_is_not_whole(tmp_path, job_id, answer):
    """Each job takes its files as compute does, whole or not at all: a cut review-gate.mjs in
    apply can exit 0 having applied nothing, and a cut prompt would have the re-check model work
    from part of its instructions."""

    proc, outputs, _ = run_job_step(tmp_path, job_id, "fetch", {"SCRIPTS_SHA": "b" * 40}, answering_gh(tmp_path, answer))
    assert proc.returncode != 0
    errors = [line for line in proc.stdout.splitlines() if line.startswith("::error::")]
    assert len(errors) == 1, proc.stdout
    assert errors[0].startswith("::error::could not fetch a whole, non-empty ")
    assert errors[0].endswith(f" from topcoder1/ci-workflows at {'b' * 40}; {REFUSAL[job_id]}")
    assert outputs == {}


def run_recheck_step(tmp_path, job_id, exit_code):
    """The recheck step with a stand-in review-gate-recheck.mjs that records its argv and
    whether the lane's key reached it, writes an empty result and exits exit_code."""
    key = KEY_OF[job_id]
    scripts = tmp_path / "scripts"
    scripts.mkdir()
    (scripts / "review-gate-recheck.mjs").write_text(
        "import { writeFileSync } from 'node:fs';\n"
        "const a = process.argv.slice(2);\n"
        f"const seen = {{ argv: a, key: process.env.{key} === 'stand-in-key' }};\n"
        "writeFileSync(process.env.RUNNER_TEMP + '/seen.json', JSON.stringify(seen));\n"
        "writeFileSync(a[a.indexOf('--out') + 1], '[]\\n');\n"
        f"process.exitCode = {exit_code};\n"
    )
    env = {
        key: "stand-in-key",
        "GH_TOKEN": "stub",
        "SCRIPTS": str(scripts),
        "DUE_DIR": "/due",
        "MODEL": "model-1",
        "GITHUB_REPOSITORY": "example/app",
    }
    proc, outputs, runner = run_job_step(tmp_path, job_id, "recheck", env)
    seen = json.loads((runner / "seen.json").read_text())
    return proc, outputs, runner, seen


@pytest.mark.parametrize("job_id", sorted(RECHECK_JOBS))
def test_recheck_step_runs_the_script_for_its_lane(tmp_path, job_id):
    if shutil.which("node") is None:
        pytest.fail("node is needed to run the recheck step")
    lane_name = RECHECK_JOBS[job_id]
    proc, outputs, runner, seen = run_recheck_step(tmp_path, job_id, 0)
    assert proc.returncode == 0, proc.stderr
    out_dir = Path(outputs["out_dir"])
    assert out_dir.parent == runner
    assert seen == {
        "argv": [
            "--repo",
            "example/app",
            "--lane",
            lane_name,
            "--due",
            f"/due/due-{lane_name}.json",
            "--model",
            "model-1",
            "--out",
            str(out_dir / f"recheck-{lane_name}.json"),
        ],
        "key": True,
    }
    assert (out_dir / f"recheck-{lane_name}.json").read_text() == "[]\n"


@pytest.mark.parametrize("job_id", sorted(RECHECK_JOBS))
def test_recheck_step_fails_the_job_when_the_script_fails(tmp_path, job_id):
    if shutil.which("node") is None:
        pytest.fail("node is needed to run the recheck step")
    proc, outputs, _, _ = run_recheck_step(tmp_path, job_id, 1)
    assert proc.returncode != 0
    # Nothing to upload: apply finds the job failed and marks the lane's re-check failed.
    assert "out_dir" not in outputs


# (wanted, the re-check job's result, the file apply downloaded) per lane -> files left.
MARK_CASES = [
    (("true", "success", "[]\n"), ("false", "skipped", None), ["recheck-claude.json"]),
    (("true", "success", None), ("false", "skipped", None), ["recheck-claude.failed"]),
    (("true", "success", ""), ("false", "skipped", None), ["recheck-claude.failed", "recheck-claude.json"]),
    (("true", "failure", None), ("false", "skipped", None), ["recheck-claude.failed"]),
    (("true", "failure", "[]\n"), ("false", "skipped", None), ["recheck-claude.failed", "recheck-claude.json"]),
    (("true", "skipped", None), ("false", "skipped", None), ["recheck-claude.failed"]),
    (("true", "cancelled", None), ("false", "skipped", None), ["recheck-claude.failed"]),
    (("false", "skipped", None), ("true", "success", "[]\n"), ["recheck-codex.json"]),
    (("false", "skipped", None), ("true", "failure", None), ["recheck-codex.failed"]),
    (("true", "success", "[]\n"), ("true", "failure", None), ["recheck-claude.json", "recheck-codex.failed"]),
    (("true", "skipped", None), ("true", "skipped", None), ["recheck-claude.failed", "recheck-codex.failed"]),
    (("false", "skipped", None), ("false", "skipped", None), []),
]


@pytest.mark.parametrize("claude, codex, left", MARK_CASES)
def test_apply_marks_a_wanted_lane_without_results_failed(tmp_path, claude, codex, left):
    rechecks = tmp_path / "rechecks"
    env = {"RECHECKS": str(rechecks)}
    for lane_name, (wanted, result, content) in (("claude", claude), ("codex", codex)):
        env[f"WANT_{lane_name.upper()}"] = wanted
        env[f"{lane_name.upper()}_RESULT"] = result
        if content is not None:
            rechecks.mkdir(exist_ok=True)
            (rechecks / f"recheck-{lane_name}.json").write_text(content)
    proc, _, _ = run_job_step(tmp_path, "apply", "mark", env)
    assert proc.returncode == 0, proc.stderr
    assert sorted(p.name for p in rechecks.iterdir()) == left
    for name in left:
        if name.endswith(".failed"):
            assert (rechecks / name).read_text() == ""
            assert re.search(rf"^::warning::.*{name.split('.')[0].split('-')[1]} re-check", proc.stdout, re.M), proc.stdout


def run_apply_gate_step(tmp_path, exit_code, log="", merged=False, publish="false"):
    """apply's gate step with a stand-in review-gate.mjs that records its argv and writes `log`
    to stderr, as the script logs. `merged`: as run_job_step."""
    if shutil.which("node") is None or shutil.which("jq") is None:
        pytest.fail("node and jq are needed to run the apply step")
    scripts = tmp_path / "scripts"
    scripts.mkdir()
    (scripts / "review-gate.mjs").write_text(
        "import { writeFileSync } from 'node:fs';\n"
        "writeFileSync(process.env.RUNNER_TEMP + '/argv.json', JSON.stringify(process.argv.slice(2)));\n"
        f"process.stderr.write({json.dumps(log)});\n"
        f"process.exitCode = {exit_code};\n"
    )
    env = {
        "GH_TOKEN": "stub",
        "SCRIPTS": str(scripts),
        "SCRIPTS_SHA": "a" * 40,
        "RECHECKS": str(tmp_path / "rechecks"),
        "GATE_WORKFLOW": ".github/workflows/review-gate.yml",
        "CLAUDE_WORKFLOW": ".github/workflows/pr-review.yml",
        "CODEX_WORKFLOW": ".github/workflows/pr-codex-review.yml",
        "CODEX_CLASSES": "blocked, sensitive,standard,",
        "PUBLISH_STATUS": publish,
        "GITHUB_REPOSITORY": "example/app",
        "GITHUB_SERVER_URL": "https://github.com",
        "GITHUB_RUN_ID": "77",
        "GITHUB_RUN_ATTEMPT": "2",
        "GITHUB_EVENT_PATH": str(tmp_path / "event.json"),
    }
    proc, _, runner = run_job_step(tmp_path, "apply", "gate", env, merged=merged)
    return proc, json.loads((runner / "argv.json").read_text())


@pytest.mark.parametrize("code", [0, 1])
def test_apply_runs_the_gate_with_the_rechecks_and_fails_when_it_holds(tmp_path, code):
    proc, argv = run_apply_gate_step(tmp_path, code)
    # Exit 1 (a pull request held, or a GitHub call failed as it gated one) fails the job, so the
    # run shows red and the next run retries; a decision it posts, pending or failure too, exits 0.
    assert (proc.returncode == 0) == (code == 0), proc.stderr
    assert argv[0] == "gate"
    assert argv[argv.index("--rechecks") + 1] == str(tmp_path / "rechecks")
    assert "--due-out" not in argv
    assert argv[argv.index("--repo") + 1] == "example/app"
    assert argv[argv.index("--event") + 1] == str(tmp_path / "event.json")
    assert argv[argv.index("--run-url") + 1] == "https://github.com/example/app/actions/runs/77/attempts/2"
    assert argv[argv.index("--scripts-sha") + 1] == "a" * 40
    assert json.loads(argv[argv.index("--config") + 1]) == {
        "gate_workflow": ".github/workflows/review-gate.yml",
        "claude_workflow": ".github/workflows/pr-review.yml",
        "codex_workflow": ".github/workflows/pr-codex-review.yml",
        "codex_classes": ["blocked", "sensitive", "standard"],
        "publish_status": False,
    }


@pytest.mark.parametrize("code", [0, 1])
def test_apply_stops_workflow_commands_while_the_script_runs(tmp_path, code):
    """As in compute's gate step: the script logs what pull requests name, and the runner reads a
    workflow command in a log line; commands are off from before the script starts until it ends,
    behind a token made fresh for each run that nothing else prints, and the step keeps the
    script's exit."""

    forged = "::warning::forged\n##[warning]forged\n"
    stop_line = re.compile(r"::stop-commands::([0-9a-f]{32,})\n")
    tokens = []
    for name, merged in (("apart", False), ("merged", True)):
        work = tmp_path / name
        work.mkdir()
        proc, argv = run_apply_gate_step(work, code, log=forged, merged=merged)
        assert proc.returncode == code, proc.stdout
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


# =========================================================================================
# The review lanes' side: claude-review.yml and codex-review.yml publish a result for the
# gate and read its mode. Every expectation is written out here, never read back from the
# workflows under test.
# =========================================================================================

LANE_WORKFLOWS = ROOT / ".github" / "workflows"
SCRIPTS_DIR = ROOT / ".github" / "scripts"
CLAUDE_LANE = "claude-review.yml"
CODEX_LANE = "codex-review.yml"

# The jobs each lane had before the gate, and each job's permissions: the gate adds no job
# and no permission to either lane.
LANE_JOBS = {
    CLAUDE_LANE: {
        "live_draft": {"pull-requests": "read"},
        "review": {"contents": "read", "pull-requests": "write", "id-token": "write"},
    },
    CODEX_LANE: {
        "codex-review": {"contents": "read", "pull-requests": "read"},
        "comment": {"contents": "read", "pull-requests": "write"},
    },
}

MODE_STEP = "Read the review gate's mode"
COMMENTS_STEP = "Read the PR's earlier Codex reviews"
NODE_STEP = "Setup Node for the review gate"
RESULT_STEP = "Write the review gate's lane result"
UPLOAD_STEP = "Upload the review gate's lane result"
RETRY_STEP = "Ask Codex once more for the review gate's verdict line"
CLAUDE_GATE_ON = "${{ always() && steps.gate_mode.outputs.mode != '' }}"
COMMENT_GATE_ON = "${{ always() && needs.codex-review.outputs.review_gate_mode != '' }}"
HEAD = "c" * 40


def lane(name):
    return yaml.safe_load((LANE_WORKFLOWS / name).read_text())


def lane_step(job, name):
    found = [s for s in job["steps"] if s.get("name") == name]
    assert len(found) == 1, f"expected one step named {name!r}"
    return found[0]


def lane_problems(name, wf):
    """Everything wrong with a lane's jobs and permissions; empty when they are right."""
    bad = []
    want = LANE_JOBS[name]
    jobs = wf.get("jobs") or {}
    if list(jobs) != list(want):
        bad.append(f"{name}: jobs are {list(jobs)}")
    for job_id, permissions in want.items():
        got = (jobs.get(job_id) or {}).get("permissions")
        if got != permissions:
            bad.append(f"{name}: job {job_id} permissions are {got}")
    if "permissions" in wf:
        bad.append(f"{name}: workflow-level permissions {wf['permissions']}")
    return bad


@pytest.mark.parametrize("name", sorted(LANE_JOBS))
def test_the_lanes_keep_their_jobs_and_permissions(name):
    assert lane_problems(name, lane(name)) == []


@pytest.mark.parametrize(
    "name, mutate, expect",
    [
        (CLAUDE_LANE, lambda wf: wf["jobs"].update(publish={"runs-on": "ubuntu-latest"}), "jobs are"),
        (CLAUDE_LANE, lambda wf: wf["jobs"]["review"]["permissions"].update(actions="read"), "review permissions"),
        (CLAUDE_LANE, lambda wf: wf["jobs"]["review"]["permissions"].update(contents="write"), "review permissions"),
        (CLAUDE_LANE, lambda wf: wf["jobs"]["live_draft"]["permissions"].update(checks="write"), "live_draft permissions"),
        (CODEX_LANE, lambda wf: wf["jobs"]["codex-review"]["permissions"].update({"pull-requests": "write"}), "codex-review permissions"),
        (CODEX_LANE, lambda wf: wf["jobs"]["comment"]["permissions"].update(actions="write"), "comment permissions"),
        (CODEX_LANE, lambda wf: wf["jobs"].pop("comment"), "jobs are"),
        (CODEX_LANE, lambda wf: wf.update(permissions={"contents": "read"}), "workflow-level"),
    ],
)
def test_the_lane_pins_catch_a_new_job_or_permission(name, mutate, expect):
    wf = lane(name)
    mutate(wf)
    found = lane_problems(name, wf)
    assert found and any(expect in p for p in found), found


def upload_settings(lane_name):
    return {
        "name": f"review-gate-lane-{lane_name}",
        "path": "${{ runner.temp }}/review-gate/lane-result.json",
        "if-no-files-found": "error",
        "retention-days": 30,
        # A re-run attempt replaces the first attempt's result.
        "overwrite": True,
    }


def test_the_claude_lane_reads_the_mode_before_its_review_and_publishes_last_and_only_with_a_mode():
    steps = lane(CLAUDE_LANE)["jobs"]["review"]["steps"]
    names = [s.get("name") for s in steps]
    assert names[-3:] == [
        "Check what the review posted for credentials",
        RESULT_STEP,
        UPLOAD_STEP,
    ]
    # Read before the review, whose prompt depends on it, and before the start mark, so the time
    # it takes is none of the review's.
    at = names.index(MODE_STEP)
    assert names[at : at + 3] == [
        MODE_STEP,
        "Record review start (lost-findings guard anchor)",
        "Claude Code Review",
    ]
    mode = steps[at]
    result, upload = steps[-2:]
    # always(): a failed step before it is still a lane result, an error one.
    assert mode["id"] == "gate_mode" and mode["if"] == "${{ always() }}"
    for s in (result, upload):
        assert s["if"] == CLAUDE_GATE_ON, s["name"]
    for s in (mode, result, upload):
        assert s["continue-on-error"] is True, s["name"]
    assert result["id"] == "gate_result"
    assert upload["uses"] == "actions/upload-artifact@v7"
    assert upload["with"] == upload_settings("claude")
    # Of the other steps, only the review's prompt reads the mode, once (SEVERITY_ASK).
    for s in steps[:-2]:
        want = 1 if s.get("id") == "claude" else 0
        assert json.dumps({k: v for k, v in s.items() if k != "id"}).count("gate_mode") == want, s.get("name")
    assert result["env"] == {
        "JOB_STATUS": "${{ job.status }}",
        "BOT_SKIPPED": "${{ steps.bot_check.outputs.skipped }}",
        "REVIEW_OUTCOME": "${{ steps.claude.outcome }}",
        "REVIEWED": "${{ steps.ran.outputs.reviewed }}",
        "SUMMARY_FILE": "${{ steps.summary.outputs.file }}",
        "EXECUTION_FILE": "${{ runner.temp }}/claude-execution-output.json",
        "REPO": "${{ github.repository }}",
        "PR": "${{ github.event.pull_request.number }}",
        "HEAD_SHA": "${{ github.event.pull_request.head.sha }}",
        "BASE_REF": "${{ github.event.pull_request.base.ref }}",
        "RUN_ID": "${{ github.run_id }}",
        "RUN_ATTEMPT": "${{ github.run_attempt }}",
    }
    assert mode["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "REPO": "${{ github.repository }}",
        "BASE_REF": "${{ github.event.pull_request.base.ref }}",
        "DEFAULT_BRANCH": "${{ github.event.repository.default_branch }}",
        "SCRIPTS_SHA": OWN_COMMIT,
    }


# Where the gate is on, the review's prompt asks for each finding's severity, which the gate reads
# back (review-gate-core.mjs, claudePrio). With no mode the expression is '', so the prompt is
# byte for byte the one a repository without the gate always had.
SEVERITY_ASK = "${{ steps.gate_mode.outputs.mode != '' && env.REVIEW_SEVERITY || '' }}"


SEVERITIES = (
    "Start every inline comment with the finding's severity, one of these four\n"
    "tags, with nothing before it:\n"
    "[P0] loses or corrupts data, opens a security hole, leaks a secret, or\n"
    "breaks the main use for everyone.\n"
    "[P1] a real bug that people or calling code will meet in ordinary use; it\n"
    "should be fixed before this PR merges.\n"
    "[P2] a real problem that can wait: a bug that takes unusual input or rare\n"
    "timing to reach, or missing test coverage.\n"
    "[P3] a minor point.\n"
    "The tag never decides whether you post a finding: post everything you would\n"
    "have posted without it. Between two tags, use the more severe. One finding\n"
    "per comment. Leave the tags out of your final message.\n"
    "\n"
)


def test_the_claude_prompt_asks_for_severities_only_where_the_gate_is_on():
    job = lane(CLAUDE_LANE)["jobs"]["review"]
    prompt = next(s for s in job["steps"] if s.get("id") == "claude")["with"]["prompt"]
    before, after = prompt.split(SEVERITY_ASK)
    assert before.endswith('Still skip style, naming and generic "consider" suggestions.\n\n')
    assert after.startswith("Never repeat a credential from the diff")
    for tag in ("[P0]", "[P1]", "[P2]", "[P3]", "severity"):
        assert tag not in before + after, tag
    ask = job["env"]["REVIEW_SEVERITY"]
    # Whole: what each severity means decides what holds a merge. It ends in a blank line, so the
    # prompt's next paragraph stays one of its own.
    assert ask == SEVERITIES
    # Nothing in it is an expression, and no other step or job reads it.
    assert "${{" not in ask
    assert (LANE_WORKFLOWS / CLAUDE_LANE).read_text().count("env.REVIEW_SEVERITY") == 1


def test_the_gate_reads_each_severity_the_claude_prompt_asks_for():
    ask = lane(CLAUDE_LANE)["jobs"]["review"]["env"]["REVIEW_SEVERITY"]
    tags = re.findall(r"^\[P\d\]", ask, re.M)
    core = (SCRIPTS_DIR / "review-gate-core.mjs").as_uri()
    done = subprocess.run(
        [
            "node",
            "--input-type=module",
            "-e",
            f"import {{ claudePrio }} from {json.dumps(core)};"
            "process.stdout.write(JSON.stringify(process.argv.slice(1).map(claudePrio)));",
            *[f"{tag} the retry never stops" for tag in tags],
            "the retry never stops",
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=True,
    )
    assert json.loads(done.stdout) == [0, 1, 2, 3, None]


def test_the_codex_lane_reads_the_mode_and_earlier_reviews_before_its_cost_gate():
    model = lane(CODEX_LANE)["jobs"]["codex-review"]
    names = [s.get("name") for s in model["steps"]]
    fetch = names.index("Fetch gate scripts")
    assert names[fetch + 1 : fetch + 3] == [MODE_STEP, COMMENTS_STEP]
    assert names.index("Codex cost gate") > fetch + 2
    assert names.index("Run Codex adversarial review") > names.index("Codex cost gate")
    mode, comments = model["steps"][fetch + 1 : fetch + 3]
    assert mode["id"] == "gate_mode" and "if" not in mode and mode["continue-on-error"] is True
    assert comments["if"] == "steps.gate_mode.outputs.mode != ''" and comments["continue-on-error"] is True
    assert mode["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "REPO": "${{ github.repository }}",
        "BASE_REF": "${{ github.event.pull_request.base.ref }}",
        "DEFAULT_BRANCH": "${{ github.event.repository.default_branch }}",
        "SCRIPTS_SHA": OWN_COMMIT,
    }
    assert comments["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "REPO": "${{ github.repository }}",
        "PR": "${{ github.event.pull_request.number }}",
        "CODEX_COMMENTS_FILE": "${{ runner.temp }}/review-gate/codex-comments.json",
    }
    gate = lane_step(model, "Codex cost gate")
    assert gate["env"] == {
        "CHANGED_FILES_FILE": "${{ runner.temp }}/codex-gate-paths.txt",
        "DIFF_LINES": "${{ steps.diff.outputs.lines }}",
        "SIZE_THRESHOLD": "30",
        # Only with a mode: with none, codex-gate.mjs reads the checkout as it always has.
        "RISK_PATHS_FILE": "${{ steps.gate_mode.outputs.mode != '' && format('{0}/review-gate/risk-paths.yml', runner.temp) || '' }}",
        "CODEX_COMMENTS_FILE": "${{ steps.gate_mode.outputs.mode != '' && format('{0}/review-gate/codex-comments.json', runner.temp) || '' }}",
    }
    assert model["outputs"]["review_gate_mode"] == "${{ steps.gate_mode.outputs.mode }}"
    assert model["outputs"]["skip_kind"] == "${{ steps.gate.outputs.skip_kind }}"


def test_the_codex_comment_job_publishes_last_and_only_with_a_mode():
    comment = lane(CODEX_LANE)["jobs"]["comment"]
    steps = comment["steps"]
    names = [s.get("name") for s in steps]
    assert names[-4:] == ["Evaluate Codex verdict", NODE_STEP, RESULT_STEP, UPLOAD_STEP]
    # The result step reads the classifier's state and trailer from it (steps.evaluate.outputs).
    assert steps[-4]["id"] == "evaluate"
    node, result, upload = steps[-3:]
    for s in steps[-3:]:
        assert s["if"] == COMMENT_GATE_ON, s["name"]
        assert s["continue-on-error"] is True, s["name"]
    assert node["uses"] == "actions/setup-node@v7" and node["with"] == {"node-version": "22"}
    assert result["id"] == "gate_result"
    assert upload["uses"] == "actions/upload-artifact@v7"
    assert upload["with"] == upload_settings("codex")
    assert result["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "SCRIPTS_SHA": OWN_COMMIT,
        "JOB_STATUS": "${{ job.status }}",
        "MODEL_JOB": "${{ needs.codex-review.result }}",
        "SHOULD_RUN": "${{ needs.codex-review.outputs.should_run }}",
        "SKIP_KIND": "${{ needs.codex-review.outputs.skip_kind }}",
        "VERDICT_STATE": "${{ steps.evaluate.outputs.verdict_state }}",
        "VERDICT_TRAILER": "${{ steps.evaluate.outputs.trailer }}",
        "REPO": "${{ github.repository }}",
        "PR": "${{ github.event.pull_request.number }}",
        "HEAD_SHA": "${{ github.event.pull_request.head.sha }}",
        "BASE_REF": "${{ github.event.pull_request.base.ref }}",
        "RUN_ID": "${{ github.run_id }}",
        "RUN_ATTEMPT": "${{ github.run_attempt }}",
    }
    post = lane_step(comment, "Post review comment")
    for name, value in {
        "REVIEW_GATE_MODE": "${{ needs.codex-review.outputs.review_gate_mode }}",
        "RUN_ID": "${{ github.run_id }}",
        "RUN_ATTEMPT": "${{ github.run_attempt }}",
        "HEAD_SHA": "${{ github.event.pull_request.head.sha }}",
    }.items():
        assert post["env"][name] == value, name


@pytest.mark.parametrize(
    "name, job, step_name",
    [
        (CLAUDE_LANE, "review", MODE_STEP),
        (CLAUDE_LANE, "review", RESULT_STEP),
        (CODEX_LANE, "codex-review", MODE_STEP),
        (CODEX_LANE, "codex-review", COMMENTS_STEP),
        (CODEX_LANE, "codex-review", RETRY_STEP),
        (CODEX_LANE, "comment", RESULT_STEP),
    ],
)
def test_each_new_step_is_hardened(name, job, step_name):
    run = lane_step(lane(name)["jobs"][job], step_name)["run"]
    assert run.lstrip().startswith("set -euo pipefail"), step_name
    assert "${{" not in run
    calls = 0
    for line in run.replace("\\\n", " ").splitlines():
        if re.search(r"(^|[;&|!(]|\b(?:if|then|else|elif|do)\b)\s*node\s", line):
            calls += 1
            assert "< /dev/null" in line, line
    # Every one of these steps runs the lane script but the comments read.
    assert calls >= (0 if step_name == COMMENTS_STEP else 1), step_name


# Each review-gate step of the lanes has its own time limit, well above the few seconds it takes,
# so a slow GitHub read can't take the job's: 2 minutes for a step that reads GitHub with three
# tries (at most 75 s of waits between them, 15 s for each read that fails twice), 1 for setting
# up Node, writing the result from files at hand and uploading it, and 5 for asking Codex once more for
# its verdict line (a few seconds and one model call). The Claude job's three take at most its 40 minutes less its
# review step's 30 and 5 for the steps before the review; the Codex jobs have GitHub's 360-minute default. A step that runs out of time
# fails, and continue-on-error lets the job go on: GitHub's runner marks a timed-out step failed
# before it applies continue-on-error (actions/runner, StepsRunner.cs).
STEP_TIMEOUTS = {
    (CLAUDE_LANE, "review", MODE_STEP): 2,
    (CLAUDE_LANE, "review", RESULT_STEP): 1,
    (CLAUDE_LANE, "review", UPLOAD_STEP): 1,
    (CODEX_LANE, "codex-review", MODE_STEP): 2,
    (CODEX_LANE, "codex-review", COMMENTS_STEP): 2,
    (CODEX_LANE, "codex-review", RETRY_STEP): 5,
    (CODEX_LANE, "comment", NODE_STEP): 1,
    (CODEX_LANE, "comment", RESULT_STEP): 2,
    (CODEX_LANE, "comment", UPLOAD_STEP): 1,
}


@pytest.mark.parametrize("name, job, step_name", sorted(STEP_TIMEOUTS))
def test_each_review_gate_step_has_its_own_time_limit(name, job, step_name):
    s = lane_step(lane(name)["jobs"][job], step_name)
    assert s.get("timeout-minutes") == STEP_TIMEOUTS[(name, job, step_name)], step_name
    assert s["continue-on-error"] is True, step_name


def test_every_review_gate_step_of_the_lanes_is_listed_with_its_time_limit():
    found = set()
    for name in (CLAUDE_LANE, CODEX_LANE):
        for job_id, job in lane(name)["jobs"].items():
            for s in job.get("steps", []):
                if "review gate" in s.get("name", "") or s.get("name") == COMMENTS_STEP:
                    found.add((name, job_id, s["name"]))
    assert found == set(STEP_TIMEOUTS)


def test_the_claude_jobs_review_gate_steps_fit_in_what_its_review_step_leaves():
    job = lane(CLAUDE_LANE)["jobs"]["review"]
    review = next(s for s in job["steps"] if s.get("id") == "claude")
    assert (job["timeout-minutes"], review["timeout-minutes"]) == (40, 30)
    limits = [lane_step(job, n)["timeout-minutes"] for n in (MODE_STEP, RESULT_STEP, UPLOAD_STEP)]
    before_review = 5  # checkout, diff, install, caller check, redactor, start mark: all but the mode
    assert sum(limits) + before_review <= job["timeout-minutes"] - review["timeout-minutes"]


# --- the new steps, run as shipped against a stand-in `gh` ----------------------------

STUB_GH = r"""#!/usr/bin/env bash
# This repository's scripts for the contents API, the base branch's rules, the PR's
# comments and `gh pr comment`; anything else is a call the test does not model.
echo "$*" >> "$GH_LOG"
case "$*" in
  *"/contents/.github/scripts/"*)
    if [ -n "${GH_SCRIPTS_FAIL:-}" ]; then echo "gh: Service Unavailable (HTTP 503)" >&2; exit 1; fi
    # On "$*" as one word: ${*##...} would trim each argument on its own.
    args="$*"
    name="${args##*/contents/.github/scripts/}"
    # A contents answer as GitHub sends one: base64 content beside its size in bytes.
    f="$SCRIPTS_SOURCE/${name%%[? ]*}"
    printf '{"encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "$f" | tr -d ' ')" "$(base64 < "$f" | tr -d '\n')" ;;
  *"/contents/.github/risk-paths.yml"*)
    case "${GH_RULES:-missing}" in
      missing) echo '{"message":"Not Found"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
      no-content) echo '{"encoding":"none","content":""}' ;;
      *) printf '{"encoding":"base64","size":%s,"content":"%s"}' "$(printf '%s' "$GH_RULES" | wc -c | tr -d ' ')" \
           "$(printf '%s' "$GH_RULES" | base64 | tr -d '\n')" ;;
    esac ;;
  *"/issues/"*"/comments"*)
    if [ -n "${GH_COMMENTS_FAIL:-}" ]; then echo '{"message":"Server Error"}'; echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
    printf '%s' "${GH_COMMENTS:-[[]]}" ;;
  "pr comment "*)
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --body-file ]; then cp "$2" "$GH_POSTED"; fi
      shift
    done ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 64 ;;
esac
"""


def run_shipped(tmp_path, step_dict, env, scripts_source=SCRIPTS_DIR):
    """Run a shipped step's script as the runner does, its /tmp/ paths moved under tmp_path,
    with a stand-in `gh` and a `sleep` that returns at once. `env` stands in for the step's
    env expressions. Returns (process, GITHUB_OUTPUT lines, GITHUB_ENV lines)."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    (bin_dir / "gh").write_text(STUB_GH)
    (bin_dir / "sleep").write_text("#!/bin/sh\nexit 0\n")
    for tool in ("gh", "sleep"):
        (bin_dir / tool).chmod(0o755)
    runner = tmp_path / "runner"
    runner.mkdir(exist_ok=True)
    (tmp_path / "tmp").mkdir(exist_ok=True)
    files = {name: tmp_path / name for name in ("github_output", "github_env", "step_summary", "gh.log")}
    for path in files.values():
        path.touch()
    script = step_dict["run"]
    assert "${{" not in script
    proc = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script.replace("/tmp/", f"{tmp_path}/tmp/")],
        cwd=tmp_path,
        env={
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(tmp_path),
            "RUNNER_TEMP": str(runner),
            "GITHUB_OUTPUT": str(files["github_output"]),
            "GITHUB_ENV": str(files["github_env"]),
            "GITHUB_STEP_SUMMARY": str(files["step_summary"]),
            "GH_LOG": str(files["gh.log"]),
            "GH_POSTED": str(tmp_path / "posted.md"),
            "SCRIPTS_SOURCE": str(scripts_source),
            **env,
        },
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
    )
    output = dict(line.split("=", 1) for line in files["github_output"].read_text().splitlines() if "=" in line)
    exported = dict(line.split("=", 1) for line in files["github_env"].read_text().splitlines() if "=" in line)
    return proc, output, exported


MODE_ENV = {"GH_TOKEN": "stub", "SCRIPTS_SHA": "c" * 40, "REPO": "example/app", "BASE_REF": "main", "DEFAULT_BRANCH": "main"}


def codex_scripts_dir(tmp_path):
    """What "Fetch gate scripts" leaves for the steps after it."""
    directory = tmp_path / "runner" / "codex-review.fixture"
    directory.mkdir(parents=True)
    shutil.copy(SCRIPTS_DIR / "classifier-deps.mjs", directory / "classifier-deps.mjs")
    shutil.copy(SCRIPTS_DIR / "codex-gate.mjs", directory / "codex-gate.mjs")
    return directory


def mode_step(name):
    job = "review" if name == CLAUDE_LANE else "codex-review"
    return lane_step(lane(name)["jobs"][job], MODE_STEP)


def mode_env(name, tmp_path, **extra):
    env = dict(MODE_ENV, **extra)
    if name == CODEX_LANE:
        env["CODEX_SCRIPTS"] = str(codex_scripts_dir(tmp_path))
    return env


@pytest.mark.parametrize("name", [CLAUDE_LANE, CODEX_LANE])
@pytest.mark.parametrize("mode", ["shadow", "enforce"])
def test_mode_step_reads_the_base_branch_rules(tmp_path, name, mode):
    rules = f"review_gate: {mode}\nalways_review:\n  - 'src/auth/**'\n"
    proc, output, exported = run_shipped(tmp_path, mode_step(name), mode_env(name, tmp_path, GH_RULES=rules))
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert output == {"mode": mode}
    assert (tmp_path / "runner" / "review-gate" / "risk-paths.yml").read_text() == rules
    calls = (tmp_path / "gh.log").read_text()
    assert "contents/.github/risk-paths.yml" in calls and "ref=main" in calls
    if name == CLAUDE_LANE:
        # The Claude lane's scripts sit in a directory of their own, for its result step: the
        # lane script, and the core and the bundle it imports.
        scripts = Path(exported["REVIEW_GATE_SCRIPTS"])
        assert scripts.parent == tmp_path / "runner"
        assert sorted(p.name for p in scripts.iterdir()) == [
            "classifier-deps.mjs",
            "review-gate-core.mjs",
            "review-gate-lane.mjs",
        ]
    else:
        # Codex's go beside codex-gate.mjs, which imports the core with a mode.
        scripts = tmp_path / "runner" / "codex-review.fixture"
        assert sorted(p.name for p in scripts.iterdir()) == [
            "classifier-deps.mjs",
            "codex-gate.mjs",
            "review-gate-core.mjs",
            "review-gate-lane.mjs",
        ]
        assert exported == {}
    for script in ("review-gate-lane.mjs", "review-gate-core.mjs", "classifier-deps.mjs"):
        assert (scripts / script).read_bytes() == (SCRIPTS_DIR / script).read_bytes()


@pytest.mark.parametrize("name", [CLAUDE_LANE, CODEX_LANE])
@pytest.mark.parametrize("rules", ["missing", "always_review:\n  - 'src/**'\n"])
def test_mode_step_without_a_review_gate_key_is_off(tmp_path, name, rules):
    proc, output, _ = run_shipped(tmp_path, mode_step(name), mode_env(name, tmp_path, GH_RULES=rules))
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert output == {"mode": ""}
    assert not (tmp_path / "runner" / "review-gate" / "risk-paths.yml").exists()


@pytest.mark.parametrize("name", [CLAUDE_LANE, CODEX_LANE])
@pytest.mark.parametrize("failure", ["GH_SCRIPTS_FAIL", "GH_RULES"])
def test_mode_step_that_cannot_read_publishes_nothing_and_fails_nothing(tmp_path, name, failure):
    extra = {"GH_SCRIPTS_FAIL": "1", "GH_RULES": "review_gate: enforce\n"} if failure == "GH_SCRIPTS_FAIL" else {"GH_RULES": "no-content"}
    proc, output, _ = run_shipped(tmp_path, mode_step(name), mode_env(name, tmp_path, **extra))
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert output == {"mode": ""}
    assert "::warning::" in proc.stdout
    if failure == "GH_SCRIPTS_FAIL":
        # Three tries at the first script, then it gives up.
        assert (tmp_path / "gh.log").read_text().count("contents/.github/scripts/") == 3


@pytest.mark.parametrize("name", [CLAUDE_LANE, CODEX_LANE])
@pytest.mark.parametrize("sha", NO_COMMIT)
def test_mode_step_that_cannot_tell_its_own_commit_publishes_nothing(tmp_path, name, sha):
    env = mode_env(name, tmp_path, GH_RULES="review_gate: enforce\n", SCRIPTS_SHA=sha)
    proc, output, _ = run_shipped(tmp_path, mode_step(name), env)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert output == {"mode": ""}
    assert "::warning::review gate: could not tell which commit" in proc.stdout
    assert (tmp_path / "gh.log").read_text() == "", "never main's in place of its own"


def comments_step():
    return lane_step(lane(CODEX_LANE)["jobs"]["codex-review"], COMMENTS_STEP)


def comments_env(tmp_path, **extra):
    target = tmp_path / "runner" / "review-gate" / "codex-comments.json"
    return dict({"GH_TOKEN": "stub", "REPO": "example/app", "PR": "7", "CODEX_COMMENTS_FILE": str(target)}, **extra), target


def test_comments_step_keeps_the_listing_as_gh_slurps_it(tmp_path):
    listing = json.dumps([[{"id": 1, "user": {"login": "github-actions[bot]"}, "body": "### Codex review\n\n- [P1] x — a.py:1\n"}], []])
    env, target = comments_env(tmp_path, GH_COMMENTS=listing)
    proc, _, _ = run_shipped(tmp_path, comments_step(), env)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert target.read_text() == listing
    (call,) = (tmp_path / "gh.log").read_text().splitlines()
    assert "--paginate" in call and "--slurp" in call and "repos/example/app/issues/7/comments" in call


def test_comments_step_that_cannot_read_leaves_no_file_and_fails_nothing(tmp_path):
    env, target = comments_env(tmp_path, GH_COMMENTS_FAIL="1")
    proc, _, _ = run_shipped(tmp_path, comments_step(), env)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    # No file: the cost gate reads that as a failed read and runs Codex. gh's error body
    # (stdout, as `gh api` prints it) must not be left behind as the listing.
    assert not target.exists()
    assert "::warning::" in proc.stdout
    assert (tmp_path / "gh.log").read_text().count("/comments") == 3


# Claude's result step, with the scripts the mode step fetched (this repository's).

INLINE_TOOL = "mcp__github_inline_comment__create_inline_comment"
CLAUDE_REVIEWED = {
    "JOB_STATUS": "success",
    "BOT_SKIPPED": "",
    "REVIEW_OUTCOME": "success",
    "REVIEWED": "true",
    "REPO": "example/app",
    "PR": "7",
    "HEAD_SHA": HEAD,
    "BASE_REF": "main",
    "RUN_ID": "901",
    "RUN_ATTEMPT": "2",
}


def claude_result(tmp_path, summary, comments=(), **extra):
    summary_file = tmp_path / "summary.md"
    if summary is not None:
        summary_file.write_text(summary)
    transcript = tmp_path / "execution.json"
    transcript.write_text(
        json.dumps(
            [
                {"type": "system", "subtype": "init", "model": "claude-sonnet-4-6"},
                *[
                    {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": INLINE_TOOL, "input": {"body": b}}]}}
                    for b in comments
                ],
                {"type": "result", "subtype": "success", "is_error": False, "result": summary or ""},
            ]
        )
    )
    env = dict(
        CLAUDE_REVIEWED,
        SUMMARY_FILE=str(summary_file),
        EXECUTION_FILE=str(transcript),
        REVIEW_GATE_SCRIPTS=str(SCRIPTS_DIR),
    )
    env.update(extra)
    step = lane_step(lane(CLAUDE_LANE)["jobs"]["review"], RESULT_STEP)
    proc, _, _ = run_shipped(tmp_path, step, env)
    written = tmp_path / "runner" / "review-gate" / "lane-result.json"
    return proc, json.loads(written.read_text()) if written.exists() else None


def lane_result(lane_name, outcome, **fields):
    found = {
        "schema": 1,
        "lane": lane_name,
        "repo": "example/app",
        "pr": 7,
        "head_sha": HEAD,
        "base_ref": "main",
        "run_id": 901,
        "run_attempt": 2,
        "outcome": outcome,
        "skip_reason": None,
        "model": "",
    }
    found.update(fields)
    return found


SONNET = {"model": "claude-sonnet-4-6"}
# Every commit bot-authored: the review step and the steps after it never ran, so their
# outputs arrive empty.
BOT_SKIP = {"BOT_SKIPPED": "true", "REVIEW_OUTCOME": "skipped", "REVIEWED": "", "SUMMARY_FILE": "", "EXECUTION_FILE": ""}


@pytest.mark.parametrize(
    "summary, extra, want",
    [
        ("Flagged 2 issues inline — see comments.\n", {}, ("reviewed", {"claimed_count": 2, "wrote_blocking": False, **SONNET})),
        ("No issues found. Diff is small and contained.\n", {}, ("reviewed", {"claimed_count": 0, "wrote_blocking": False, **SONNET})),
        ("Skipped: changes are docs-only / out of review scope.\n", {}, ("skipped", {"skip_reason": "docs_only", **SONNET})),
        ("Flagged 2 low-severity issues inline: see comments.\n", {}, ("reviewed", {"claimed_count": 2, "wrote_blocking": False, **SONNET})),
        ("The fix is correct.\n\nNo issues found.\n", {}, ("error", SONNET)),
        (None, BOT_SKIP, ("skipped", {"skip_reason": "bot_pr"})),
        ("LGTM\n", {}, ("error", SONNET)),
        ("", {}, ("error", SONNET)),
        ("Flagged 2 issues inline.\n", {"JOB_STATUS": "failure"}, ("error", SONNET)),
        ("Flagged 2 issues inline.\n", {"JOB_STATUS": "cancelled"}, ("error", SONNET)),
        ("Flagged 2 issues inline.\n", {"REVIEW_OUTCOME": "failure"}, ("error", SONNET)),
        ("Flagged 2 issues inline.\n", {"REVIEWED": "false"}, ("error", SONNET)),
        ("Flagged 2 issues inline.\n", {"REVIEWED": ""}, ("error", SONNET)),
        # A bot skip in a job that failed is no skip.
        (None, {**BOT_SKIP, "JOB_STATUS": "failure"}, ("error", {})),
    ],
)
def test_claude_result_step_writes_the_lane_result(tmp_path, summary, extra, want):
    proc, found = claude_result(tmp_path, summary, **extra)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    outcome, fields = want
    assert found == lane_result("claude", outcome, **fields)


@pytest.mark.parametrize("comments, wrote", [(["[P2] a", "[P3] b"], False), (["[P2] a", "[P1] b"], True), (["a"], True)])
def test_claude_result_step_says_whether_the_review_wrote_a_finding_that_blocks(tmp_path, comments, wrote):
    proc, found = claude_result(tmp_path, "Flagged 1 issue inline.\n", comments)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert found == lane_result("claude", "reviewed", claimed_count=1, wrote_blocking=wrote, **SONNET)
    # The tool is the one the review is given.
    assert INLINE_TOOL in next(s for s in lane(CLAUDE_LANE)["jobs"]["review"]["steps"] if s.get("id") == "claude")["with"]["claude_args"]


def test_claude_result_step_writes_no_result_for_a_review_whose_transcript_it_cannot_read(tmp_path):
    # The gate then holds the pull request: "left no readable result; re-run it".
    proc, found = claude_result(tmp_path, "No issues found.\n", EXECUTION_FILE=str(tmp_path / "missing.json"))
    assert proc.returncode == 1 and found is None
    assert "::error::review gate: could not write this run's lane result" in proc.stdout


# Codex's result step: it fetches the lane script itself, as the comment job fetches its other script.

CODEX_REVIEWED = {
    "GH_TOKEN": "stub",
    "SCRIPTS_SHA": "c" * 40,
    "JOB_STATUS": "success",
    "MODEL_JOB": "success",
    "SHOULD_RUN": "true",
    "SKIP_KIND": "",
    # What "Evaluate Codex verdict" reads in CODEX_VERDICT (steps.evaluate.outputs); the
    # chained cases below run it.
    "VERDICT_STATE": "regression",
    "VERDICT_TRAILER": "regression",
    "REPO": "example/app",
    "PR": "7",
    "HEAD_SHA": HEAD,
    "BASE_REF": "main",
    "RUN_ID": "901",
    "RUN_ATTEMPT": "2",
}
CODEX_VERDICT = "- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n\nVERDICT: REGRESSION\n"


def codex_result(tmp_path, verdict=CODEX_VERDICT, without=(), **extra):
    (tmp_path / "tmp").mkdir(exist_ok=True)
    if verdict is not None:
        (tmp_path / "tmp" / "codex.verdict.full").write_text(verdict)
        (tmp_path / "tmp" / "codex.model").write_text("gpt-5.6-sol")
    step = lane_step(lane(CODEX_LANE)["jobs"]["comment"], RESULT_STEP)
    env = {k: v for k, v in dict(CODEX_REVIEWED, **extra).items() if k not in without}
    proc, _, _ = run_shipped(tmp_path, step, env)
    written = tmp_path / "runner" / "review-gate" / "lane-result.json"
    return proc, json.loads(written.read_text()) if written.exists() else None


@pytest.mark.parametrize(
    "extra, verdict, want",
    [
        ({}, CODEX_VERDICT, ("reviewed", {"verdict_text": CODEX_VERDICT, "model": "gpt-5.6-sol"})),
        ({"SHOULD_RUN": "false", "SKIP_KIND": "cost_gate_small"}, None, ("skipped", {"skip_reason": "cost_gate_small"})),
        ({"SHOULD_RUN": "false", "SKIP_KIND": "cost_gate_docs_tests"}, None, ("skipped", {"skip_reason": "cost_gate_docs_tests"})),
        ({"SHOULD_RUN": "false", "SKIP_KIND": ""}, None, ("error", {})),
        ({"SHOULD_RUN": "false", "SKIP_KIND": "docs_only"}, None, ("error", {})),
        ({"MODEL_JOB": "failure", "SHOULD_RUN": ""}, None, ("error", {})),
        ({"MODEL_JOB": "cancelled"}, CODEX_VERDICT, ("error", {})),
        ({"JOB_STATUS": "failure"}, CODEX_VERDICT, ("error", {})),
        ({}, None, ("error", {})),
        ({"SHOULD_RUN": ""}, CODEX_VERDICT, ("error", {})),
    ],
)
def test_codex_result_step_writes_the_lane_result(tmp_path, extra, verdict, want):
    proc, found = codex_result(tmp_path, verdict, **extra)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    outcome, fields = want
    assert found == lane_result("codex", outcome, **fields)
    # Its own copies of the lane script and of the core the lane script imports.
    fetched = (tmp_path / "gh.log").read_text()
    for script in ("review-gate-lane.mjs", "review-gate-core.mjs", "classifier-deps.mjs"):
        assert f"contents/.github/scripts/{script}?ref={'c' * 40}\n" in fetched, script


def test_codex_result_step_without_its_script_writes_nothing_and_fails(tmp_path):
    proc, found = codex_result(tmp_path, GH_SCRIPTS_FAIL="1")
    assert proc.returncode != 0 and found is None
    assert "::error::" in proc.stdout


@pytest.mark.parametrize("sha", NO_COMMIT)
def test_codex_result_step_refuses_a_commit_it_cannot_tell(tmp_path, sha):
    proc, found = codex_result(tmp_path, SCRIPTS_SHA=sha)
    assert proc.returncode != 0 and found is None
    assert "::error::review gate: could not tell which commit" in proc.stdout
    assert (tmp_path / "gh.log").read_text() == "", "never main's in place of its own"


# A review is published only when "Evaluate Codex verdict" read one: a clean or a regression
# verdict that ends in its VERDICT: trailer. Run as the runner runs them, Evaluate on the
# verdict file, then the result step with the state and trailer Evaluate wrote.

# What the review step writes when Codex's output holds no verdict.
NO_VERDICT_SENTINEL = "(Codex produced no parseable verdict — see workflow logs)\n"
CLEAN_VERDICT = "No regressions found in the retry path.\n\nVERDICT: CLEAN\n"
# Verdicts without the trailer the prompt asks for.
NO_TRAILER_CLEAN = "No regressions found in the retry path.\n"
NO_TRAILER_REGRESSION = "regression: src/app.py:12 - drops the retry\n"
# Codex's own text in place of a review it never finished (codex-verdict.mjs's
# NO_REVIEW_NOTICES).
INTERRUPTED = "Review was interrupted. Please re-run /review and wait for it to complete.\n"

CODEX_READS = [
    # (the verdict, what Evaluate reads in it: state and trailer, what the gate is told)
    (NO_VERDICT_SENTINEL, ("no_verdict", ""), "error"),
    (CLEAN_VERDICT, ("clean", "clean"), "reviewed"),
    (CODEX_VERDICT, ("regression", "regression"), "reviewed"),
    # With the review gate on, a verdict without its trailer is no verdict (fail closed).
    (NO_TRAILER_CLEAN, ("clean", ""), "error"),
    (NO_TRAILER_REGRESSION, ("regression", ""), "error"),
    # A review that never happened is no verdict, a CLEAN trailer after its notice too.
    (INTERRUPTED, ("no_verdict", ""), "error"),
    (INTERRUPTED + "\nVERDICT: CLEAN\n", ("no_verdict", "clean"), "error"),
]


def evaluate(tmp_path, verdict, fail_on_regression="false"):
    """The shipped "Evaluate Codex verdict" on `verdict`, with the env its step sets."""
    (tmp_path / "tmp").mkdir(parents=True, exist_ok=True)
    (tmp_path / "tmp" / "codex.verdict.full").write_text(verdict)
    step = lane_step(lane(CODEX_LANE)["jobs"]["comment"], "Evaluate Codex verdict")
    env = {
        "VERDICT_FILE": str(tmp_path / "tmp" / "codex.verdict.full"),
        "FAIL_ON_REGRESSION": fail_on_regression,
        "CODEX_SCRIPTS": str(SCRIPTS_DIR),
    }
    proc, output, _ = run_shipped(tmp_path, step, env)
    return proc, output


@pytest.mark.parametrize("verdict, read, want", CODEX_READS)
def test_codex_result_step_publishes_a_review_only_when_evaluate_read_one(tmp_path, verdict, read, want):
    proc, output = evaluate(tmp_path / "evaluate", verdict)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    proc, found = codex_result(
        tmp_path,
        verdict,
        VERDICT_STATE=output.get("verdict_state", ""),
        VERDICT_TRAILER=output.get("trailer", ""),
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    fields = {"verdict_text": verdict, "model": "gpt-5.6-sol"} if want == "reviewed" else {}
    assert found == lane_result("codex", want, **fields)


@pytest.mark.parametrize("verdict, read, want", CODEX_READS)
def test_evaluate_reads_the_state_and_the_trailer(tmp_path, verdict, read, want):
    proc, output = evaluate(tmp_path, verdict)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert (output.get("verdict_state"), output.get("trailer")) == read


@pytest.mark.parametrize(
    "state",
    [
        None,  # Evaluate never ran, or wrote no state
        "",
        "no_verdict",
        "Clean",
        "unknown",
    ],
)
def test_codex_result_step_without_a_state_it_knows_publishes_an_error(tmp_path, state):
    extra = {} if state is None else {"VERDICT_STATE": state}
    proc, found = codex_result(tmp_path, without=("VERDICT_STATE",) if state is None else (), **extra)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert found == lane_result("codex", "error")


def test_without_a_mode_a_verdict_without_its_trailer_still_reads_clean_with_a_warning(tmp_path):
    # With no mode the result step never runs, and the classifier is as it was: a verdict
    # without the trailer is clean with a warning, and no caller's job fails on it.
    for fail_on_regression in ("false", "true"):
        proc, output = evaluate(tmp_path / fail_on_regression, NO_TRAILER_CLEAN, fail_on_regression)
        assert proc.returncode == 0, proc.stdout + proc.stderr
        assert output["verdict_state"] == "clean"
        assert "::warning::Codex answered without the `VERDICT:` trailer" in proc.stdout


# Codex's comment carries the run's marker as its last line, with a mode only.

MARKER = re.compile(r"<!-- review-gate run=([1-9]\d*) attempt=([1-9]\d*) head=([0-9a-f]{40}) -->$")


def post_codex_comment(tmp_path, mode):
    (tmp_path / "tmp").mkdir(exist_ok=True)
    (tmp_path / "tmp" / "codex.verdict.full").write_text(CODEX_VERDICT)
    (tmp_path / "tmp" / "codex.model").write_text("gpt-5.6-sol")
    (tmp_path / "tmp" / "codex.cliversion").write_text("codex-cli 0.158.0")
    post = lane_step(lane(CODEX_LANE)["jobs"]["comment"], "Post review comment")
    env = {
        "GH_TOKEN": "stub",
        "GH_REPO": "example/app",
        "PR": "7",
        "CODEX_SCRIPTS": str(SCRIPTS_DIR),
        "REVIEW_GATE_MODE": mode,
        "RUN_ID": "901",
        "RUN_ATTEMPT": "2",
        "HEAD_SHA": HEAD,
    }
    proc, _, _ = run_shipped(tmp_path, post, env)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    return (tmp_path / "posted.md").read_text()


@pytest.mark.parametrize("mode", ["shadow", "enforce"])
def test_codex_comment_ends_with_the_runs_marker_with_a_mode(tmp_path, mode):
    body = post_codex_comment(tmp_path, mode)
    assert body.startswith("### Codex review\n")
    assert CODEX_VERDICT in body
    last = body.rstrip("\n").split("\n")[-1]
    assert last == f"<!-- review-gate run=901 attempt=2 head={HEAD} -->"
    # As the gate reads it: the trimmed body ends with the marker.
    assert MARKER.search(body.rstrip()).groups() == ("901", "2", HEAD)


def test_codex_comment_without_a_mode_is_unchanged(tmp_path):
    body = post_codex_comment(tmp_path, "")
    assert "review-gate" not in body
    assert body.rstrip("\n").split("\n")[-1].startswith("<sub>Model:")
