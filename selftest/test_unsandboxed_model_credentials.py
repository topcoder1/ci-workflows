"""A model run with its sandbox off can reach no credential that writes.

codex-review.yml runs Codex with --dangerously-bypass-approvals-and-sandbox (the
runner's nested containers break Codex's own sandbox; the comment on that step
says why). Codex then has a shell, the network and, on GitHub's hosted runners,
passwordless sudo. A pull request whose diff steers the model can use whatever
that job holds:

- the credential actions/checkout saves unless told `persist-credentials: false`
  (since checkout v6 a file under RUNNER_TEMP that .git/config includes, so
  `git config --get http.https://github.com/.extraheader` prints it);
- every secret any step of the job is handed, before or after the model runs: a
  process the model leaves running outlives its step;
- the job token itself, which the runner process holds in memory, where sudo can
  read it whatever the steps do. That is how the 2025 tj-actions/changed-files
  compromise (CVE-2025-30066) read tokens out of runners.

So the only job token such a job may hold is one that cannot write. Until
2026-12-03 the Codex job held `pull-requests: write` and a saved checkout
credential: a diff carrying instructions could have had Codex edit the labels of
any pull request in the repository, removing `manual-merge` or adding
`auto-merge-approved`, which release merge holds. The comment now goes out from a
second job, "Codex Review", which runs no model and checks out no code.

A job that runs a model with its sandbox off must:
1. check out with `persist-credentials: false`;
2. declare its permissions, none of them `write` (an undeclared block inherits
   the caller's grant or the repository's default token, which can write;
   `id-token: write` counts, since it mints credentials);
3. name no secret but the model's own key.

Static, over the parsed workflows. Controls: the detector must find the shipped
Codex job, so the check cannot pass by finding nothing; and putting each part of
the old shape back into the shipped workflow must fail it. The rest of the file
pins the split itself: where each check name lands, and that the verdict crosses
from one job to the other byte for byte.

The Claude Code lanes (claude-review.yml, claude-adversarial-review.yml,
verifier-on-high-risk.yml) keep their permission checks on, but their models
could still read the GitHub token claude-code-action holds, with tools their
allowlists let run, and until 2026-12-03 that was the Claude App's token, which
can write to pull requests. The last sections hold every job that runs the
action to one of two shapes; see "Claude Code lanes" below.
"""

import base64
import json
import os
import re
import subprocess
from pathlib import Path

import pytest
import yaml

from selftest.claude_args import claude_words, flag_values, tool_rules

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
CODEX_WORKFLOW = "codex-review.yml"
MODEL_JOB = "codex-review"
COMMENT_JOB = "comment"
# The comment job's last three steps: the review gate's lane result.
REVIEW_GATE_STEPS = [
    "Setup Node for the review gate",
    "Write the review gate's lane result",
    "Upload the review gate's lane result",
]
EXPRESSION = re.compile(r"\$\{\{\s*(.*?)\s*\}\}", re.DOTALL)

# Flags that turn a coding agent's sandbox or permission checks off: Codex's
# bypass and its --yolo alias, its full-access sandbox mode, and Claude Code's
# permission skip and bypass mode.
BYPASS = re.compile(
    r"--dangerously-bypass-approvals-and-sandbox"
    r"|--yolo\b"
    r"|danger-full-access"
    r"|--dangerously-skip-permissions"
    r"|bypassPermissions"
)
# The model's own key is the one secret such a job needs. GITHUB_TOKEN is the
# job token, which rule 2 already holds to scopes that cannot write.
MODEL_KEYS = {
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "GITHUB_TOKEN",
}
SECRET = re.compile(r"\bsecrets\b(?:\s*\.\s*([A-Za-z_][A-Za-z0-9_-]*))?")


def code_lines(text):
    """The lines of a script that are not shell comments."""
    return [line for line in text.splitlines() if not line.lstrip().startswith("#")]


def bypass_in_step(step):
    """The flag a step turns a model's sandbox off with, or None."""
    lines = code_lines(step["run"]) if isinstance(step.get("run"), str) else []
    for block in ("with", "env"):
        for value in (step.get(block) or {}).values():
            if isinstance(value, str):
                lines += value.splitlines()
    for line in lines:
        match = BYPASS.search(line)
        if match:
            return match.group(0)
    return None


def model_jobs(workflow):
    """{job id: flag} for each job that runs a model with its sandbox off. The
    workflow's own `env` is every job's environment, so a flag there marks each
    job that runs steps."""
    found = {}
    shared = workflow.get("env")
    shared = shared if isinstance(shared, dict) else {}
    shared_flag = next(
        (
            match.group(0)
            for value in shared.values()
            if isinstance(value, str)
            for match in [BYPASS.search(value)]
            if match
        ),
        None,
    )
    for job_id, job in (workflow.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        if shared_flag and "steps" in job:
            found[job_id] = shared_flag
        for value in (job.get("env") or {}).values():
            match = BYPASS.search(value) if isinstance(value, str) else None
            if match:
                found.setdefault(job_id, match.group(0))
        for step in job.get("steps") or []:
            flag = bypass_in_step(step)
            if flag:
                found.setdefault(job_id, flag)
    return found


def saves_a_credential(step):
    """Whether a step is a checkout that leaves the job token configured for git."""
    if str(step.get("uses", "")).split("@")[0] != "actions/checkout":
        return False
    persist = (step.get("with") or {}).get("persist-credentials", True)
    return not (persist is False or str(persist).strip().lower() == "false")


def write_grants(workflow, job):
    """The scopes a job's token holds beyond reading; a missing block is one."""
    if "permissions" in job:
        permissions = job["permissions"]
    elif "permissions" in workflow:
        permissions = workflow["permissions"]
    else:
        return [
            "no permissions block, so the caller's grant or the repository's default token, which can write"
        ]
    if permissions == {}:
        return []
    if isinstance(permissions, str):
        return (
            [] if permissions.strip() == "read-all" else [f"permissions: {permissions}"]
        )
    if not isinstance(permissions, dict):
        return [f"permissions: {permissions!r}"]
    return [
        f"{scope}: {level}"
        for scope, level in permissions.items()
        if str(level).strip() not in ("read", "none")
    ]


def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for key, item in value.items():
            yield from strings(key)
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)


def secrets_named(job, workflow):
    """Secrets a job's expressions reference, or the workflow's own `env` hands
    every job, except the model's own key."""
    names = set()
    for text in [*strings(job), *strings(workflow.get("env"))]:
        for expression in EXPRESSION.findall(text):
            for match in SECRET.finditer(expression):
                name = match.group(1)
                if name not in MODEL_KEYS:
                    names.add(
                        name or "secrets (the whole context, or an indexed lookup)"
                    )
    return sorted(names)


def violations(workflow, name):
    """Each way a job's sandbox-less model could reach a credential that writes."""
    found = []
    jobs = workflow.get("jobs") or {}
    for job_id, flag in model_jobs(workflow).items():
        job = jobs[job_id]
        where = f"{name}: job `{job_id}` runs a model with `{flag}`"
        for step in job.get("steps") or []:
            if saves_a_credential(step):
                found.append(
                    f"{where}, and its checkout '{step.get('name') or step.get('uses')}' saves the job token "
                    "for git: set persist-credentials: false"
                )
        for grant in write_grants(workflow, job):
            found.append(
                f"{where}, and its token can write ({grant}): give the job read-only permissions and do "
                "the writing in a job that runs no model"
            )
        for secret in secrets_named(job, workflow):
            found.append(
                f"{where}, and it is handed {secret}: only the model's own key may reach such a job"
            )
    return found


def load(name):
    return yaml.safe_load((WORKFLOWS / name).read_text())


def shipped_workflows():
    return {
        path.name: yaml.safe_load(path.read_text())
        for path in sorted(WORKFLOWS.glob("*.y*ml"))
    }


# -- the rule, over every shipped workflow -------------------------------------


def test_no_model_run_with_its_sandbox_off_can_reach_a_credential_that_writes():
    found = [
        v
        for name, workflow in shipped_workflows().items()
        for v in violations(workflow, name)
    ]
    assert not found, "\n".join(found)


def test_the_detector_finds_the_shipped_codex_job():
    """Positive control: a detector that found no job would pass the rule vacuously."""
    assert (
        model_jobs(load(CODEX_WORKFLOW)).get(MODEL_JOB)
        == "--dangerously-bypass-approvals-and-sandbox"
    )


@pytest.mark.parametrize(
    "step, flag",
    [
        (
            {"run": "codex --dangerously-bypass-approvals-and-sandbox review"},
            "--dangerously-bypass-approvals-and-sandbox",
        ),
        ({"run": "codex --yolo exec 'x'"}, "--yolo"),
        ({"run": "codex exec -s danger-full-access 'x'"}, "danger-full-access"),
        (
            {"run": "codex -c sandbox_mode=\"danger-full-access\" exec 'x'"},
            "danger-full-access",
        ),
        (
            {"run": "claude -p --dangerously-skip-permissions 'x'"},
            "--dangerously-skip-permissions",
        ),
        (
            {
                "uses": "anthropics/claude-code-action@v1",
                "with": {"claude_args": "--permission-mode bypassPermissions"},
            },
            "bypassPermissions",
        ),
        (
            {
                "uses": "anthropics/claude-code-action@v1",
                "with": {
                    "settings": '{"permissions": {"defaultMode": "bypassPermissions"}}'
                },
            },
            "bypassPermissions",
        ),
        (
            {
                "run": "codex $FLAGS review",
                "env": {"FLAGS": "--dangerously-bypass-approvals-and-sandbox"},
            },
            "--dangerously-bypass-approvals-and-sandbox",
        ),
        # Decoys: a shell comment naming a flag runs nothing, and the Claude
        # lanes' own mode keeps their allowlists binding.
        (
            {
                "run": "# --dangerously-bypass-approvals-and-sandbox: why the flag\ncodex review"
            },
            None,
        ),
        (
            {
                "uses": "anthropics/claude-code-action@v1",
                "with": {"claude_args": "--permission-mode default"},
            },
            None,
        ),
        ({"run": "codex review"}, None),
    ],
)
def test_the_detector_reads_each_way_to_turn_a_sandbox_off(step, flag):
    assert bypass_in_step(step) == flag


def test_a_flag_in_the_workflow_env_marks_every_job_that_runs_steps():
    """The workflow's `env` reaches every job, so a flag set there cannot be
    pinned to one: each job that runs steps answers to the rule (Codex review
    round 1, 2026-12-03, built this one and it passed)."""
    workflow = yaml.safe_load(
        """
env:
  FLAGS: --yolo
jobs:
  review:
    runs-on: ubuntu-latest
    permissions:
      pull-requests: write
    steps:
      - run: codex $FLAGS review
  caller:
    uses: ./.github/workflows/other.yml
"""
    )
    assert model_jobs(workflow) == {"review": "--yolo"}
    assert any("pull-requests: write" in v for v in violations(workflow, "flag in env"))


# -- negative controls: the old shape, put back ---------------------------------

# The Codex job as it stood on main on 2026-12-02 (ci-workflows f4f153c), cut
# to the parts this rule reads.
OLD_SHAPE = """
jobs:
  codex-review:
    name: Codex Review
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pull-requests: write
    steps:
      - name: Checkout (full history for diff against base)
        uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - name: Authenticate Codex with API key
        env:
          OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}
        run: printenv OPENAI_API_KEY | codex login --with-api-key
      - name: Run Codex adversarial review
        run: |
          set -euo pipefail
          git fetch origin "$BASE_REF" --depth=50
          codex \\
            --dangerously-bypass-approvals-and-sandbox \\
            -c model="$CODEX_MODEL" \\
            review "$PROMPT"
      - name: Post review comment
        env:
          GH_TOKEN: ${{ github.token }}
        run: gh pr comment "$PR" --body-file /tmp/comment.md
"""


def test_the_shape_before_the_fix_fails():
    found = violations(yaml.safe_load(OLD_SHAPE), "codex-review.yml as of f4f153c")
    assert any("persist-credentials: false" in v for v in found), found
    assert any("pull-requests: write" in v for v in found), found


def checkout_step(job):
    (step,) = [
        s
        for s in job["steps"]
        if str(s.get("uses", "")).startswith("actions/checkout@")
    ]
    return step


def put_back(part):
    """The shipped workflow, with one part of the old shape restored."""
    workflow = load(CODEX_WORKFLOW)
    job = workflow["jobs"][MODEL_JOB]
    if part == "the saved checkout credential":
        del checkout_step(job)["with"]["persist-credentials"]
    elif part == "pull-requests: write":
        job["permissions"]["pull-requests"] = "write"
    elif part == "id-token: write":
        job["permissions"]["id-token"] = "write"
    elif part == "write-all":
        job["permissions"] = "write-all"
    elif part == "no permissions block":
        del job["permissions"]
    elif part == "a second secret":
        job["steps"][-1].setdefault("env", {})["GH_TOKEN"] = (
            "${{ secrets.AUTOMERGE_PAT }}"
        )
    elif part == "every secret":
        job["steps"][-1].setdefault("env", {})["ALL"] = "${{ toJSON(secrets) }}"
    elif part == "a secret in the workflow's env":
        workflow.setdefault("env", {})["PAT"] = "${{ secrets.AUTOMERGE_PAT }}"
    elif part == "one job again":
        comment = workflow["jobs"].pop(COMMENT_JOB)
        job["permissions"] = comment["permissions"]
        job["steps"] += comment["steps"]
    else:
        raise AssertionError(f"unknown part {part!r}")
    return workflow


@pytest.mark.parametrize(
    "part",
    [
        "the saved checkout credential",
        "pull-requests: write",
        "id-token: write",
        "write-all",
        "no permissions block",
        "a second secret",
        "every secret",
        "a secret in the workflow's env",
        "one job again",
    ],
)
def test_putting_a_part_of_the_old_shape_back_fails(part):
    assert violations(load(CODEX_WORKFLOW), CODEX_WORKFLOW) == [], (
        "the shipped workflow must pass first"
    )
    assert violations(put_back(part), CODEX_WORKFLOW), (
        f"putting back {part} went unnoticed"
    )


# -- the split: which job carries which check ------------------------------------


def jobs():
    return load(CODEX_WORKFLOW)["jobs"]


def names(job):
    return [step.get("name") for step in job["steps"]]


def test_the_comment_job_carries_the_check_the_merge_gate_trusts():
    """claude-author-automerge.yml's Option B releases the risk-tier hold on a
    SUCCESS from the check named exactly `<caller job> / Codex Review`, and reads
    the first such check. That check must be the comment job's: its conclusion
    is the comment's delivery and the verdict's evaluation, as the one job's was.
    It checks out nothing, runs no model, and takes only data from the model job."""
    named = [
        job_id for job_id, job in jobs().items() if job.get("name") == "Codex Review"
    ]
    assert named == [COMMENT_JOB]
    comment = jobs()[COMMENT_JOB]
    assert comment["needs"] in (MODEL_JOB, [MODEL_JOB])
    # When it runs: see test_the_comment_job_runs_whenever_it_must_fail_closed.
    assert comment["permissions"] == {"contents": "read", "pull-requests": "write"}
    steps = names(comment)
    assert steps.index("Post review comment") < steps.index("Evaluate Codex verdict")
    # No action but setup-node, and the upload of the lane result the review
    # gate reads (review-gate.yml), which the steps before it wrote.
    assert [
        (s.get("name"), s["uses"])
        for s in comment["steps"]
        if "uses" in s and not str(s["uses"]).startswith("actions/setup-node@")
    ] == [(REVIEW_GATE_STEPS[-1], "actions/upload-artifact@v7")]
    assert not model_jobs({"jobs": {COMMENT_JOB: comment}})
    for job_id, job in jobs().items():
        if job_id != COMMENT_JOB:
            assert "Post review comment" not in names(
                job
            ) and "Evaluate Codex verdict" not in names(job)


def job_starts(condition, *, run_cancelled, model, draft=False, needs="codex-review"):
    """Whether GitHub starts (or, when a cancel arrives, keeps running) a job with
    this `if:`, for the three inputs the comment job's condition reads. As GitHub
    does: `always()` is true, `cancelled()` is whether the run was cancelled, and
    a condition with no status function gets `success()` added."""
    expression = EXPRESSION.fullmatch(condition.strip()).group(1)
    python = (
        expression.replace("&&", " and ")
        .replace("||", " or ")
        .replace("always()", "True")
        .replace("!cancelled()", f"(not {run_cancelled})")
        .replace("cancelled()", str(run_cancelled))
        .replace("github.event.pull_request.draft", str(draft))
        .replace(f"needs.{needs}.result", repr(model))
        .replace("false", "False")
        .replace("true", "True")
    )
    if not re.search(r"\b(always|cancelled|success|failure)\(\)", expression):
        python = f"(not {run_cancelled}) and {model!r} == 'success' and ({python})"
    return eval(python, {"__builtins__": {}})  # a fixed vocabulary, built above


# (run cancelled, the model job's result) -> must the comment job run? It must
# whenever the model job did not succeed, so the check fails rather than skips:
# a skipped check counts as passed where a ruleset requires it, and the one
# job's cancelled check never did (Codex review round 1, 2026-12-03). Every
# caller cancels a run a newer push overtakes. Once Codex has succeeded, a
# cancel stops the comment as it stopped the one job, so an overtaken commit's
# comment does not land after the new push.
RUNS_WHEN = {
    (False, "success"): True,
    (False, "failure"): True,
    (True, "cancelled"): True,
    (True, "failure"): True,
    (True, "success"): False,
}


def test_the_comment_job_runs_whenever_it_must_fail_closed():
    condition = jobs()[COMMENT_JOB]["if"]
    for (run_cancelled, model), runs in RUNS_WHEN.items():
        assert (
            job_starts(condition, run_cancelled=run_cancelled, model=model) is runs
        ), (
            run_cancelled,
            model,
        )
    for model in ("success", "failure"):
        assert not job_starts(condition, run_cancelled=False, model=model, draft=True)
    # Control: the first draft's `!cancelled()` skipped the check when a cancel
    # overtook Codex, and `always()` kept posting after one.
    first = "${{ !cancelled() && github.event.pull_request.draft == false }}"
    assert not job_starts(first, run_cancelled=True, model="cancelled")
    second = "${{ always() && github.event.pull_request.draft == false }}"
    assert job_starts(second, run_cancelled=True, model="success")


def test_the_quiet_gate_waits_for_the_model_job_and_the_bypass_never_trusts_it():
    """The quiet gate waits for every check run whose name is a review_check_names
    entry (default `Codex Review`) or ends with ` / <entry>`. A job that `needs`
    another is created only when that one completes (run 47030546020 on this repo,
    2026-12-03: its dependent jobs were created the second classify finished), so
    while Codex runs, the comment job has no check run to wait for. The model job's
    name therefore ends with ` / Codex Review`, and is never `Codex Review` itself,
    which Option B's exact match would trust."""
    automerge = load("claude-author-automerge.yml")
    inputs = automerge.get("on", automerge.get(True))["workflow_call"]["inputs"]
    entries = [
        line.strip() for line in inputs["review_check_names"]["default"].splitlines()
    ]
    assert "Codex Review" in entries
    published = f"review / {jobs()[MODEL_JOB]['name']}"  # as the pr-codex-review.yml caller publishes it
    assert published.endswith(" / Codex Review")
    assert published != "review / Codex Review"
    assert jobs()[MODEL_JOB]["if"] == "github.event.pull_request.draft == false"


def codex_bypass(
    tmp_path, check_runs, check_name="review / Codex Review", pages=None, fail=False
):
    """Run claude-author-automerge.yml's Option B step as shipped against a gh that
    serves these check runs for the head commit, and return its outputs. With
    `pages`, gh serves the first page alone unless asked to `--paginate`; with
    `fail`, it prints what it served and exits 1, as when a later page fails."""
    automerge = load("claude-author-automerge.yml")
    (step,) = [
        s
        for s in automerge["jobs"]["automerge"]["steps"]
        if s.get("id") == "bypass_codex"
    ]
    script = step["run"].replace("${{ github.repository }}", "o/r")
    assert "${{" not in script
    pages = pages or [check_runs]
    for n, page in enumerate(pages, 1):
        (tmp_path / f"check-runs-{n}.json").write_text(
            json.dumps({"total_count": sum(map(len, pages)), "check_runs": page})
        )
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "gh").write_text(
        "#!/usr/bin/env bash\n"
        'case "$*" in\n'
        f'  *check-runs*--paginate*) cat "{tmp_path}"/check-runs-*.json ;;\n'
        f'  *check-runs*) cat "{tmp_path}/check-runs-1.json" ;;\n'
        "  *) echo '{\"statuses\":[]}'; exit 0 ;;\n"
        "esac\n" + ("exit 1\n" if fail else "")
    )
    (bin_dir / "gh").chmod(0o755)
    (tmp_path / "github_output").touch()
    path = tmp_path / "bypass.sh"
    path.write_text(script)
    proc = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(path)],
        cwd=tmp_path,
        env={
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "GH_TOKEN": "ghs_fixturetoken",
            "PR": "7",
            "HEAD_SHA": "abc123",
            "CHECK_NAME": check_name,
            "GITHUB_OUTPUT": str(tmp_path / "github_output"),
        },
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    return outputs(tmp_path)


def at(second):
    """A check-run timestamp, `second` seconds into a fixed hour, in GitHub's
    fixed-width UTC form."""
    return f"2026-12-03T10:{second // 60:02d}:{second % 60:02d}Z"


def check(
    id_,
    stage,
    status="completed",
    conclusion="success",
    suite=1,
    started=None,
    done=None,
):
    """One check run as GitHub lists it. A model stage defaults to running
    from 0 s to 100 s and a comment stage to starting at 101 s, once the model
    stage it follows has finished; `suite` is the workflow run."""
    name = {
        "model": "review / model / Codex Review",
        "comment": "review / Codex Review",
    }[stage]
    if started is None:
        started = 0 if stage == "model" else 101
    if done is None:
        done = 100 if stage == "model" else 150
    return {
        "id": id_,
        "name": name,
        "status": status,
        "conclusion": conclusion,
        "check_suite": {"id": suite},
        "started_at": at(started),
        "completed_at": at(done) if status == "completed" else None,
    }


# Fixtures list check runs newest id first, as GitHub does.
@pytest.mark.parametrize(
    "check_runs, bypass, state",
    [
        ([check(12, "comment"), check(10, "model")], "1", "success"),
        ([check(22, "comment"), check(20, "model")], "1", "success"),
        (
            [check(20, "model", "in_progress", None), check(12, "comment")],
            "0",
            "pending",
        ),
        ([check(20, "model", done=300), check(12, "comment")], "0", "pending"),
        (
            [
                check(20, "model", conclusion="failure", done=300),
                check(12, "comment"),
            ],
            "0",
            "pending",
        ),
        ([check(20, "model", "in_progress", None)], "0", "pending"),
        ([], "0", "absent"),
        (
            [
                check(12, "comment"),
                check(11, "model", "in_progress", None, suite=2),
                check(10, "model"),
            ],
            "0",
            "pending",
        ),
        (
            [
                check(12, "comment"),
                check(11, "model", suite=2, done=200),
                check(10, "model"),
            ],
            "0",
            "pending",
        ),
        (
            [check(14, "model"), check(13, "comment", started=400, done=450)],
            "1",
            "success",
        ),
        (
            [
                check(12, "comment", suite=2, started=301, done=350),
                check(11, "model", suite=2, started=200, done=300),
                check(9, "comment", conclusion="skipped"),
                check(8, "model", conclusion="skipped"),
            ],
            "1",
            "success",
        ),
        (
            [
                {**check(12, "comment"), "check_suite": None},
                {**check(10, "model"), "check_suite": None},
            ],
            "0",
            "pending",
        ),
        (
            [
                check(13, "comment", started=201, done=260),
                check(
                    12,
                    "comment",
                    "completed",
                    "skipped",
                    suite=2,
                    started=201,
                    done=200,
                ),
                check(11, "model", suite=2, done=200),
                check(10, "model", done=199),
            ],
            "0",
            "pending",
        ),
        (
            [check(12, "comment", "in_progress", None), check(10, "model")],
            "0",
            "pending",
        ),
        (
            [
                check(13, "comment", "in_progress", None, suite=2, started=201),
                check(12, "comment"),
                check(11, "model", suite=2, done=200),
                check(10, "model"),
            ],
            "0",
            "pending",
        ),
        (
            [
                check(13, "comment", started=201, done=260),
                check(12, "comment", "in_progress", None, suite=2, started=151),
                check(11, "model", suite=2, started=10, done=150),
                check(10, "model", done=200),
            ],
            "0",
            "pending",
        ),
        (
            [
                check(13, "comment", started=201, done=260),
                check(12, "comment", conclusion="failure", suite=2, started=151),
                check(11, "model", suite=2, started=10, done=150),
                check(10, "model", done=200),
            ],
            "0",
            "failure",
        ),
        (
            [
                check(13, "comment", conclusion="failure", started=201, done=260),
                check(12, "comment", suite=2, started=151),
                check(11, "model", suite=2, started=10, done=150),
                check(10, "model", done=200),
            ],
            "1",
            "success",
        ),
        (
            [
                check(13, "comment", "in_progress", None, started=201),
                check(12, "comment", suite=2, started=151),
                check(11, "model", suite=2, started=10, done=150),
                check(10, "model", done=200),
            ],
            "0",
            "pending",
        ),
        ([check(12, "comment", started=100), check(10, "model")], "1", "success"),
        (
            [
                check(14, "comment", conclusion="skipped", suite=2, started=301),
                check(13, "model", conclusion="skipped", suite=2, started=300),
                check(12, "comment"),
                check(10, "model"),
            ],
            "0",
            "skipped",
        ),
    ],
    ids=[
        "reviewed",
        "re-run-reviewed",
        "re-run-model-running",
        "re-run-between-stages",
        "re-run-model-failed",
        "first-run-model-running",
        "no-review",
        "other-run-model-running",
        "other-run-between-stages",
        "re-run-failed-jobs-copy",
        "draft-run-skipped-then-reviewed",
        "no-check-suite",
        "other-run-cancelled-between-stages",
        "comment-running",
        "other-run-comment-running",
        "newer-run-comment-running-under-a-lower-id",
        "newer-run-failed-older-passed",
        "older-run-failed-newer-passed",
        "older-run-comment-running-newer-passed",
        "comment-started-the-second-its-model-finished",
        "draft-run-after-a-review",
    ],
)
def test_option_b_trusts_no_earlier_review_while_a_newer_one_runs(
    tmp_path, check_runs, bypass, state
):
    """Option B lifts the risk tier on a SUCCESS from the check it is named
    (`review / Codex Review`). The one job's check took that name the moment a
    re-run on the same commit started, so an earlier success stopped counting
    while the new review ran. The comment job's check appears only once Codex
    has finished, so while any model stage on the commit runs, or has finished
    with no comment stage from its own run (check suite) started since, a
    review is under way and nothing is trusted (Codex review rounds 2 and 3,
    2026-12-03). Pairing by id order failed twice: another run's higher-id
    comment check answered a model stage still in its gap, and "Re-run failed
    jobs" copies the finished model stage with a NEW, higher id and its old
    times, which read as a review under way forever. A skipped model stage
    (a draft run) carries no review. A comment check takes its id when its
    model finishes, so with two runs on one commit the newer run's can hold
    the lower id: the newest check of the name then belonged to the older
    run, whose pass covered the newer run's review still running or failed
    (independent review, 2026-12-03). The newest run decides, as with the one
    job, and nothing is trusted while any comment check runs. A draft run
    after a review still reads `skipped`, as the one job's skipped check did
    when it came last, so the bypass waits for a review of the ready PR. The
    first two cases, the copy, a draft run before a review, an older failure
    under a newer pass and a comment started the second its model finished
    are the controls: a finished review is still trusted."""
    found = codex_bypass(tmp_path, check_runs)
    assert (found["bypass"], found["state"]) == (bypass, state)


# A check of the trusted name from a run with no model stage (suite 3 below)
# is the one job's: a run that resolved `@main` before this change merged.
@pytest.mark.parametrize(
    "check_runs, bypass, state",
    [
        (
            [
                check(
                    15, "comment", conclusion="failure", suite=3, started=400, done=500
                ),
                check(12, "comment"),
                check(10, "model"),
            ],
            "0",
            "failure",
        ),
        (
            [
                check(
                    15, "comment", conclusion="skipped", suite=3, started=400, done=400
                ),
                check(12, "comment"),
                check(10, "model"),
            ],
            "0",
            "skipped",
        ),
        (
            [
                check(15, "comment", suite=3, started=400, done=500),
                check(12, "comment", conclusion="failure"),
                check(10, "model"),
            ],
            "1",
            "success",
        ),
        (
            [
                check(12, "comment", started=401, done=450),
                check(10, "model", started=300, done=400),
                check(8, "comment", conclusion="failure", suite=3, started=0),
            ],
            "1",
            "success",
        ),
        (
            [
                check(15, "comment", "in_progress", None, suite=3, started=400),
                check(12, "comment"),
                check(10, "model"),
            ],
            "0",
            "pending",
        ),
    ],
    ids=[
        "one-job-failed-after-a-two-job-pass",
        "one-job-skipped-after-a-two-job-pass",
        "one-job-passed-after-a-two-job-failure",
        "one-job-failed-before-a-two-job-pass",
        "one-job-running-beside-a-two-job-pass",
    ],
)
def test_option_b_lets_a_newer_one_job_review_decide(
    tmp_path, check_runs, bypass, state
):
    """While this change rolls out, one commit can carry checks from both
    lanes: a run that resolved `@main` before it merged, or a re-run of one,
    publishes the one job's check under the trusted name with no model stage
    in its run. Option B read only the model stages once any existed, so a
    newer one-job run's failure or skip was ignored and an earlier two-job
    pass granted the bypass, where the one job's newest check withheld it
    (Codex review round 8, 2026-12-03). Such a check now counts as a run of
    its own, ranked with the model stages by id, as the one job's checks
    were. Controls: a newer one-job pass decides as it always did, an older
    one-job failure does not outweigh a newer two-job pass, and a one-job
    run still running holds the bypass."""
    found = codex_bypass(tmp_path, check_runs)
    assert (found["bypass"], found["state"]) == (bypass, state)


def test_option_b_never_trusts_a_first_stage_by_name(tmp_path):
    """The model job's check (`<caller> / model / Codex Review`) succeeds before
    the comment job evaluates the verdict, so its SUCCESS says nothing about
    findings. Option B named after it would lift the risk tier on a review whose
    comment job failed on a finding (independent review of bc85b52,
    2026-12-03). Such a name switches the bypass off, with a warning."""
    found = codex_bypass(
        tmp_path,
        [check(12, "comment", conclusion="failure"), check(10, "model")],
        check_name="review / model / Codex Review",
    )
    assert (found["bypass"], found["state"]) == ("0", "misconfigured")


def risk_comment(tmp_path, codex_check, codex_state, bypass_label=""):
    """Run claude-author-automerge.yml's risk-tier comment step as shipped, against
    a gh that finds no earlier comment, and return the comment it posts."""
    automerge = load("claude-author-automerge.yml")
    step = step_named(automerge["jobs"]["automerge"], "Comment + skip when risky")
    script = step["run"].replace("${{ github.repository }}", "o/r")
    assert "${{" not in script
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "gh").write_text(
        "#!/usr/bin/env bash\n"
        'if [ "$1 $2" = "pr comment" ]; then\n'
        f'  cp "$5" "{tmp_path}/posted.md"\n'
        "fi\n"
    )
    (bin_dir / "gh").chmod(0o755)
    path = tmp_path / "comment.sh"
    path.write_text(script.replace("/tmp/", f"{tmp_path}/"))
    proc = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(path)],
        cwd=tmp_path,
        env={
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "GH_TOKEN": "ghs_fixturetoken",
            "PR": "7",
            "MATCHED": ".github/workflows/deploy.yml",
            "BYPASS_LABEL": bypass_label,
            "CODEX_CHECK": codex_check,
            "CODEX_STATE": codex_state,
        },
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    return (tmp_path / "posted.md").read_text()


def test_the_risk_comment_offers_no_bypass_the_gate_refuses(tmp_path):
    """A `codex_check_name` naming a first stage switches the bypass off, so the
    risk-tier comment must say to fix that name, not offer a SUCCESS from it as
    a way through (Codex review round 5, 2026-12-03), nor open by promising one
    or list it under a "Bypass options" heading (independent reviews,
    2026-12-03)."""
    posted = risk_comment(tmp_path, "review / model / Codex Review", "misconfigured")
    assert "a SUCCESS from" not in posted
    assert "`codex_check_name`" in posted
    assert "`review / Codex Review`" in posted
    assert "OR use one of" not in posted
    assert "only bypass is switched off" in posted
    assert "Bypass options" not in posted


def test_the_risk_comment_still_offers_a_bypass_the_gate_trusts(tmp_path):
    """Controls: a well-named check keeps its bypass line, and a bypass label
    beside a misnamed check is still offered."""
    posted = risk_comment(tmp_path, "review / Codex Review", "pending")
    assert "a SUCCESS from the `review / Codex Review` check" in posted
    assert "decision time: `pending`" in posted
    assert "OR use one of" in posted
    assert "Bypass options" in posted
    labelled = tmp_path / "labelled"
    labelled.mkdir()
    posted = risk_comment(
        labelled,
        "review / model / Codex Review",
        "misconfigured",
        bypass_label="auto-merge-approved",
    )
    assert "OR use one of" in posted
    assert "Apply the `auto-merge-approved` label" in posted
    assert "a SUCCESS from" not in posted
    assert "Bypass options" in posted


def test_option_b_reads_every_page_of_check_runs(tmp_path):
    """GitHub lists 30 check runs a page by default, newest id first. "Re-run
    failed jobs" copies the finished model check with a new, higher id, so on a
    commit with many checks the copy can sit on page one and the comment check
    that answers it on page two: a first page alone read `pending` for good
    (Codex review round 4, 2026-12-03)."""
    found = codex_bypass(
        tmp_path,
        None,
        pages=[
            [check(14, "model")],
            [check(13, "comment", started=400, done=450)],
        ],
    )
    assert (found["bypass"], found["state"]) == ("1", "success")


def test_option_b_grants_nothing_on_a_failed_read(tmp_path):
    """A read that fails part way may have left out a review still running, so
    no part of it counts, however clean the pages that arrived look."""
    found = codex_bypass(
        tmp_path, [check(12, "comment"), check(10, "model")], fail=True
    )
    assert (found["bypass"], found["state"]) == ("0", "absent")


def test_the_model_job_reads_only_and_hands_over_only_data():
    model = jobs()[MODEL_JOB]
    assert model["permissions"] == {"contents": "read", "pull-requests": "read"}
    assert checkout_step(model)["with"]["persist-credentials"] is False
    handed = ["verdict_length", *PARTS, "model", "cli_version"]
    assert model["outputs"] == {
        "should_run": "${{ steps.gate.outputs.should_run }}",
        **{name: f"${{{{ steps.handoff.outputs.{name} }}}}" for name in handed},
        # The review gate's: its mode, read before Codex runs, and the cost
        # gate's kind of skip, for the lane result the comment job writes.
        "review_gate_mode": "${{ steps.gate_mode.outputs.mode }}",
        "skip_kind": "${{ steps.gate.outputs.skip_kind }}",
    }
    take = step_named(jobs()[COMMENT_JOB], TAKE)
    assert take["env"] == {
        "MODEL_JOB": "${{ needs.codex-review.result }}",
        "SHOULD_RUN": "${{ needs.codex-review.outputs.should_run }}",
        **{
            name.upper(): f"${{{{ needs.codex-review.outputs.{name} }}}}"
            for name in handed
        },
    }
    steps = jobs()[COMMENT_JOB]["steps"]
    assert [step.get("name") for step in steps[-3:]] == REVIEW_GATE_STEPS
    for step in steps[1:-3]:
        assert step["if"] == "needs.codex-review.outputs.should_run == 'true'", (
            step.get("name")
        )
    # The review gate's last three run whether or not the review ran, and only
    # with a mode: a skip and a failed model job are results too.
    for step in steps[-3:]:
        assert step["if"] == (
            "${{ always() && needs.codex-review.outputs.review_gate_mode != '' }}"
        ), step.get("name")


def test_codex_itself_fetches_nothing():
    """The base branch is fetched in a step of its own before Codex starts; the
    review step runs no git command that would want a credential."""
    review = step_named(jobs()[MODEL_JOB], "Run Codex adversarial review")
    assert not [
        line
        for line in code_lines(review["run"])
        if re.search(r"\bgit\s+(fetch|pull|push|ls-remote)\b", line)
    ]
    steps = names(jobs()[MODEL_JOB])
    # Between the two, only the step that takes the caller's withheld paths out:
    # it reads what the fetch brought.
    assert steps[steps.index(FETCH) :][:3] == [
        FETCH,
        "Take the withheld paths out of Codex's reach",
        "Run Codex adversarial review",
    ]


# -- the hand-over and the fetch, run as shipped ---------------------------------

HANDOFF = "Hand the verdict to the comment job"
# The verdict's base64 crosses in four parts (see MAX_ARG_STRLEN and
# OUTPUT_BUDGET below).
PARTS = [f"verdict_{n}" for n in range(4)]
TAKE = "Take the verdict from the model job"
FETCH = "Fetch the base branch for the review"


def step_named(job, name):
    (step,) = [s for s in job["steps"] if s.get("name") == name]
    return step


def run_step(step, workdir, values, extra_env=None):
    """Run a shipped step's script the way the runner does, its /tmp/ paths moved
    into workdir and its env expressions taken from values."""
    script = step["run"]
    assert "${{" not in script, "the runner would substitute into this script"
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(workdir),
        "RUNNER_TEMP": str(workdir),
        "GITHUB_OUTPUT": str(workdir / "github_output"),
        "GITHUB_ENV": str(workdir / "github_env"),
        "GITHUB_STEP_SUMMARY": str(workdir / "step_summary"),
    }
    for name, value in (step.get("env") or {}).items():

        def evaluate(match):
            assert match.group(1) in values, f"no fixture value for {match.group(0)}"
            return values[match.group(1)]

        env[name] = EXPRESSION.sub(evaluate, str(value))
    env.update(extra_env or {})
    for name in ("github_output", "github_env", "step_summary"):
        (workdir / name).touch()
    path = workdir / "step.sh"
    path.write_text(script.replace("/tmp/", f"{workdir}/"))
    return subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(path)],
        cwd=workdir,
        env=env,
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
    )


def outputs(workdir):
    found = {}
    for line in (workdir / "github_output").read_text().splitlines():
        name, _, value = line.partition("=")
        found[name] = value
    return found


def take_values(result="success", should_run="true", handed=None):
    """Fixture values for the take step: the model job's result, the cost gate's
    decision, and each output the step reads, from what the hand-over wrote. An
    output the hand-over did not write arrives empty, as the runner delivers it."""
    handed = handed or {}
    prefix = "needs.codex-review.outputs."
    values = {"needs.codex-review.result": result, prefix + "should_run": should_run}
    for value in step_named(jobs()[COMMENT_JOB], TAKE)["env"].values():
        for expression in EXPRESSION.findall(str(value)):
            if expression.startswith(prefix) and expression not in values:
                values[expression] = handed.get(expression.removeprefix(prefix), "")
    return values


# A verdict with what a byte-wise hand-over must keep: non-ASCII, a CR, the
# `=` and `<<` the output file format reads, blank lines, trailing blanks, and
# no newline at the end.
VERDICT = (
    "regression: src/a.py:12 - the café path lost its test — see `x == y`\r\n"
    "name=value <<EOF\n\n   \n"
    "VERDICT: REGRESSION"
)


def hand_over(tmp_path, verdict=VERDICT, model="gpt-5.6-sol", cli="codex-cli 0.158.0"):
    model_dir = tmp_path / "model-job"
    model_dir.mkdir()
    (model_dir / "codex.verdict.full").write_bytes(verdict.encode())
    (model_dir / "codex.model").write_bytes(model.encode())
    (model_dir / "codex.cliversion").write_bytes(cli.encode())
    proc = run_step(step_named(jobs()[MODEL_JOB], HANDOFF), model_dir, {})
    return proc, outputs(model_dir)


def test_the_verdict_crosses_to_the_comment_job_byte_for_byte(tmp_path):
    proc, handed = hand_over(tmp_path)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert set(handed) == {"verdict_length", *PARTS, "model", "cli_version"}
    comment_dir = tmp_path / "comment-job"
    comment_dir.mkdir()
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), comment_dir, take_values(handed=handed)
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert (comment_dir / "codex.verdict.full").read_bytes() == VERDICT.encode()
    assert (comment_dir / "codex.model").read_bytes() == b"gpt-5.6-sol"
    assert (comment_dir / "codex.cliversion").read_bytes() == b"codex-cli 0.158.0"


@pytest.mark.parametrize("result", ["failure", "cancelled", ""])
def test_the_comment_job_fails_when_the_model_job_did_not_succeed(tmp_path, result):
    """The one job failed when its review failed (an install error, a refused
    model): `Codex Review` must not read success then, or Option B trusts it."""
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), tmp_path, take_values(result=result)
    )
    assert proc.returncode != 0
    assert "model / Codex Review" in proc.stdout + proc.stderr
    assert not (tmp_path / "codex.verdict.full").exists()


def test_the_comment_job_passes_when_the_cost_gate_skipped_the_review(tmp_path):
    """The one job succeeded with every review step skipped; so does this one."""
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), tmp_path, take_values(should_run="false")
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert not (tmp_path / "codex.verdict.full").exists()


@pytest.mark.parametrize("should_run", ["", "yes"], ids=["dropped", "unknown"])
def test_the_comment_job_fails_unless_the_cost_gate_decided(tmp_path, should_run):
    """codex-gate.mjs writes `should_run=true` or `should_run=false`, or fails its
    step. Anything else means the decision never arrived (GitHub can drop a job's
    outputs past its limit): read as a skip, the check would pass with nothing
    posted or evaluated, and Option B trusts that pass (independent review,
    2026-12-03). The model job succeeded here, so re-running only the failed
    job would read the same missing output: the advice is to re-run all jobs
    (Codex review round 5, 2026-12-03)."""
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE),
        tmp_path,
        take_values(should_run=should_run),
    )
    assert proc.returncode != 0
    log = proc.stdout + proc.stderr
    assert "cost gate" in log
    assert "re-run all jobs" in log.lower()
    assert "re-run the failed jobs" not in log.lower()
    assert not (tmp_path / "codex.verdict.full").exists()


def handed_as(verdict_0, length=None, model="eA==", cli_version="eA=="):
    return {
        "verdict_length": str(len(verdict_0)) if length is None else length,
        "verdict_0": verdict_0,
        "model": model,
        "cli_version": cli_version,
    }


@pytest.mark.parametrize(
    "handed",
    [
        {},
        handed_as(""),
        handed_as("eA==", length=""),
        handed_as("eA==", length="8"),
        handed_as("eA==", length="04"),
        handed_as("not base64!"),
        handed_as("eA==\nwhoami"),
        handed_as("eA==", model="eA="),
    ],
    ids=[
        "nothing",
        "empty-verdict",
        "no-length",
        "length-mismatch",
        "length-not-canonical",
        "not-base64",
        "two-lines",
        "bad-padding",
    ],
)
def test_the_comment_job_fails_closed_on_a_missing_or_malformed_verdict(
    tmp_path, handed
):
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), tmp_path, take_values(handed=handed)
    )
    assert proc.returncode != 0
    assert not (tmp_path / "codex.verdict.full").exists()


@pytest.mark.parametrize(
    "model, cli, shown",
    [
        (
            "gpt-5.6-sol",
            "codex-cli 0.158.0",
            "Model: `gpt-5.6-sol` · CLI: `codex-cli 0.158.0`",
        ),
        ("", "", "Model: `unknown` · CLI: `unknown`"),
        ("gpt-5.6-sol", "", "Model: `gpt-5.6-sol` · CLI: `unknown`"),
    ],
    ids=["handed-over", "neither-arrived", "cli-did-not-arrive"],
)
def test_provenance_that_did_not_arrive_reads_unknown(tmp_path, model, cli, shown):
    """The review step always writes a model and a CLI version, so the one job's
    comment never showed an empty one. An output the runner withholds arrives
    empty; the comment then reads `unknown`, the Post step's own fallback for a
    file that is not there, not an empty pair of backticks (Codex review round
    2, 2026-12-03). The first case is the control."""
    _, handed = hand_over(tmp_path)
    handed["model"] = base64.b64encode(model.encode()).decode()
    handed["cli_version"] = base64.b64encode(cli.encode()).decode()
    comment_dir = tmp_path / "comment-job"
    comment_dir.mkdir()
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), comment_dir, take_values(handed=handed)
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    post = step_named(jobs()[COMMENT_JOB], "Post review comment")["run"]
    (line,) = [line for line in post.splitlines() if "<sub>Model:" in line]
    printed = subprocess.run(
        ["bash", "-c", line.strip().replace("/tmp/", f"{comment_dir}/")],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
    ).stdout
    assert shown in printed


# Linux starts no process with an environment string longer than
# MAX_ARG_STRLEN, 32 pages of 4 KiB, name and `=` included: the step dies before
# its first line ("Argument list too long"). The comment job takes each value
# handed over as an environment variable, so each must fit, for every verdict
# the hand-over accepts. codex-gate.mjs's file list hit the same limit in this
# workflow, which is why the gate reads a file.
MAX_ARG_STRLEN = 32 * 4096
# GitHub: "Outputs can be a maximum of 1 MB per job ... Size is approximated
# based on UTF-16 encoding" (workflow syntax, jobs.<job_id>.outputs): two bytes
# for each base64 character. Names are counted too, to be safe.
OUTPUT_BUDGET = 1_000_000
# Large, varied and multibyte: about 330 KB, under the hand-over's cap and long
# enough to reach the fourth part.
BIG_VERDICT = "".join(
    f"P2 src/module_{n}.py:{n} - the café path lost its test — finding {n}\n"
    for n in range(4_400)
)


def handover_cap():
    """The longest base64 verdict the hand-over step accepts, read from it."""
    script = step_named(jobs()[MODEL_JOB], HANDOFF)["run"]
    (cap,) = re.findall(r'\[ "\$\{#verdict\}" -gt (\d+) \]', script)
    return int(cap)


def utf16_size(handed):
    return sum(2 * (len(name) + len(value)) for name, value in handed.items())


def take_environment(handed):
    """The take step's environment strings, as the runner would build them."""
    values = take_values(handed=handed)
    return {
        name: EXPRESSION.sub(lambda match: values[match.group(1)], str(value))
        for name, value in step_named(jobs()[COMMENT_JOB], TAKE)["env"].items()
    }


def test_every_value_handed_over_fits_in_one_environment_string(tmp_path):
    proc, handed = hand_over(tmp_path, verdict=BIG_VERDICT)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    for name, value in take_environment(handed).items():
        size = len(f"{name}={value}".encode()) + 1
        assert size <= MAX_ARG_STRLEN, (
            f"{name} would be a {size}-byte environment string; Linux would not "
            f"start the comment job's step (the limit is {MAX_ARG_STRLEN})"
        )
    comment_dir = tmp_path / "comment-job"
    comment_dir.mkdir()
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), comment_dir, take_values(handed=handed)
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert (comment_dir / "codex.verdict.full").read_bytes() == BIG_VERDICT.encode()


def test_a_failed_take_prints_nothing_the_model_job_handed_over(tmp_path):
    """The model job's outputs are Codex's to choose once a diff steers it. A line
    of its choosing printed in this job's log could read as a workflow command,
    so a failed take prints counts only."""
    command = "::add-mask::codex-chose-this-line"
    handed = handed_as("eA==", length=f"4\n{command}")
    take = step_named(jobs()[COMMENT_JOB], TAKE)
    proc = run_step(take, tmp_path, take_values(handed=handed))
    assert proc.returncode != 0
    assert command not in proc.stdout + proc.stderr
    # Control: printing the declared length, as a first draft did, lets the line
    # through, so the check above can see the leak it guards against.
    shown = "(${#verdict} characters arrived, not the length it declared)"
    assert shown in take["run"]
    leaky = {**take, "run": take["run"].replace(shown, "(declared ${VERDICT_LENGTH})")}
    control = tmp_path / "control"
    control.mkdir()
    proc = run_step(leaky, control, take_values(handed=handed))
    assert proc.returncode != 0
    assert command in proc.stdout


def test_the_largest_verdict_accepted_fits_the_job_output_budget(tmp_path):
    """The cap must leave every output the model job hands over inside GitHub's
    1 MB, counted in UTF-16, and the parts must carry all of it. A cap of 900000
    passed every other test while it let through 1.8 MB as GitHub counts it
    (Codex review round 1 and the independent review, 2026-12-03)."""
    cap = handover_cap()
    verdict = "x" * (cap // 4 * 3)
    proc, handed = hand_over(tmp_path, verdict=verdict)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert int(handed["verdict_length"]) == cap
    size = utf16_size({"should_run": "true", **handed})
    assert size <= OUTPUT_BUDGET, (
        f"a verdict at the cap hands over {size} bytes as GitHub counts them; a "
        f"job's outputs hold {OUTPUT_BUDGET}"
    )
    comment_dir = tmp_path / "comment-job"
    comment_dir.mkdir()
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), comment_dir, take_values(handed=handed)
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert (comment_dir / "codex.verdict.full").read_bytes() == verdict.encode()


def test_a_verdict_past_the_cap_fails_the_model_job(tmp_path):
    """A verdict whose encoding passes the cap fails here, where the log names
    the cause, instead of reaching the comment job empty."""
    proc, handed = hand_over(tmp_path, verdict="x" * (handover_cap() // 4 * 3 + 1))
    assert proc.returncode != 0
    assert "too large" in proc.stdout + proc.stderr
    assert handed == {}


def test_a_part_the_runner_withholds_fails_the_comment_job_closed(tmp_path):
    """The runner sends no output its secret masker would change, and sends the
    rest. A verdict short of one part, its findings perhaps, must not post."""
    proc, handed = hand_over(tmp_path, verdict=BIG_VERDICT)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert handed["verdict_3"], "the fixture verdict no longer reaches a fourth part"
    handed["verdict_3"] = ""
    comment_dir = tmp_path / "comment-job"
    comment_dir.mkdir()
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], TAKE), comment_dir, take_values(handed=handed)
    )
    assert proc.returncode != 0
    assert "did not arrive whole" in proc.stdout + proc.stderr
    assert not (comment_dir / "codex.verdict.full").exists()


def fetch_values():
    return {
        "github.event.pull_request.base.ref": "main",
        "github.token": "ghs_fixturetoken",
    }


def test_the_base_branch_fetch_uses_a_credential_it_saves_nowhere(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    record = tmp_path / "git-call"
    git = bin_dir / "git"
    git.write_text(
        "#!/usr/bin/env bash\n"
        f'{{ printf "%s\\n" "$*"; printf "%s\\n" "$GIT_CONFIG_COUNT" "$GIT_CONFIG_KEY_0" "$GIT_CONFIG_VALUE_0"; }} >> "{record}"\n'
    )
    git.chmod(0o755)
    workdir = tmp_path / "job"
    workdir.mkdir()
    proc = run_step(
        step_named(jobs()[MODEL_JOB], FETCH),
        workdir,
        fetch_values(),
        {
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "GITHUB_SERVER_URL": "https://github.com",
        },
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    header = (
        "AUTHORIZATION: basic "
        + base64.b64encode(b"x-access-token:ghs_fixturetoken").decode()
    )
    assert record.read_text().splitlines() == [
        "fetch origin main --depth=50",
        "1",
        "http.https://github.com/.extraheader",
        header,
    ]
    # One git call, the header in its environment alone: nothing handed on to
    # the steps after this one, Codex's among them.
    assert (workdir / "github_env").read_text() == ""
    assert (workdir / "github_output").read_text() == ""
    assert f"::add-mask::{header.removeprefix('AUTHORIZATION: basic ')}" in proc.stdout


# -- the comment job's own copy of the verdict script ----------------------------

VERDICT_SCRIPT = "Fetch the verdict script"
SCRIPT_TEXT = "export const verdict = 1;\n"
# The commit codex-review.yml itself runs at, which its scripts are fetched at.
OWN_COMMIT = "fromJSON(toJSON(job)).workflow_sha"
OWN_SHA = "c" * 40


def fetch_script(tmp_path, failures, sha=OWN_SHA):
    """Run the comment job's script fetch against a gh that fails its first
    `failures` calls (as gh does on a 503: an error body on stdout, rc 1) and
    then serves the script. Returns the process, the gh calls and the sleeps."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "gh-calls"
    naps = tmp_path / "sleeps"
    # A contents answer as GitHub sends one: base64 content beside its size in bytes.
    answer = json.dumps(
        {
            "type": "file",
            "encoding": "base64",
            "size": len(SCRIPT_TEXT.encode()),
            "content": base64.b64encode(SCRIPT_TEXT.encode()).decode(),
        }
    )
    (bin_dir / "gh").write_text(
        "#!/usr/bin/env bash\n"
        f'printf "%s\\n" "$*" >> "{calls}"\n'
        f'if [ "$(wc -l < "{calls}")" -le {failures} ]; then\n'
        '  echo \'{"message":"Service Unavailable","status":"503"}\'; exit 1\n'
        "fi\n"
        f"printf '%s\\n' '{answer}'\n"
    )
    (bin_dir / "sleep").write_text(f'#!/usr/bin/env bash\necho "$1" >> "{naps}"\n')
    for stub in ("gh", "sleep"):
        (bin_dir / stub).chmod(0o755)
    workdir = tmp_path / "job"
    workdir.mkdir()
    proc = run_step(
        step_named(jobs()[COMMENT_JOB], VERDICT_SCRIPT),
        workdir,
        {"github.token": "ghs_fixturetoken", OWN_COMMIT: sha},
        {"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"},
    )
    return proc, workdir, lines_of(calls), lines_of(naps)


def lines_of(path):
    return path.read_text().splitlines() if path.exists() else []


# The 2026-08-17 GitHub API outage: 503s for about two minutes.
OUTAGE_SECONDS = 120


def test_the_verdict_script_fetch_rides_out_a_two_minute_api_outage(tmp_path):
    """The Post step keeps a clean verdict green through a comments-API outage
    (the 2026-08-17 503s, about two minutes): it retries, then classifies the
    verdict with a script already on disk. In the one job that script came
    before Codex ran; here it is fetched after, so the fetch keeps trying for
    longer than that outage lasted rather than turning it red (Codex review
    rounds 1 and 2, 2026-12-03)."""
    proc, workdir, calls, naps = fetch_script(tmp_path, failures=5)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert len(calls) == 6 and naps == ["10", "20", "30", "40", "50"]
    # Each try asks for the same commit's script, never the default branch's.
    assert all(call.endswith(f"/codex-verdict.mjs?ref={OWN_SHA}") for call in calls), (
        calls
    )
    assert sum(int(n) for n in naps) > OUTAGE_SECONDS
    (line,) = (workdir / "github_env").read_text().splitlines()
    name, _, where = line.partition("=")
    assert name == "CODEX_SCRIPTS"
    assert (Path(where) / "codex-verdict.mjs").read_text() == SCRIPT_TEXT


def test_the_verdict_script_fetch_fails_closed_when_the_outage_lasts(tmp_path):
    proc, workdir, calls, naps = fetch_script(tmp_path, failures=6)
    assert proc.returncode != 0
    assert len(calls) == 6 and naps == ["10", "20", "30", "40", "50"]
    assert (workdir / "github_env").read_text() == ""
    assert "after 6 attempts" in proc.stdout


@pytest.mark.parametrize("sha", ["", "main", "c" * 39, "C" * 40, "c" * 40 + "\nmain"])
def test_the_verdict_script_fetch_refuses_a_commit_it_cannot_tell(tmp_path, sha):
    proc, workdir, calls, naps = fetch_script(tmp_path, failures=0, sha=sha)
    assert proc.returncode != 0
    assert (calls, naps) == ([], []), "no other commit's script in its place"
    assert not lines_of(workdir / "github_env")
    assert "::error::could not tell which commit" in proc.stdout


# -- Claude Code lanes -----------------------------------------------------------
#
# claude-code-action hands its model the GitHub token it holds: the model's
# tools run beside it, and the action writes it where the checkout keeps its git
# config. Without a `github_token` input that token is the Claude App's, which
# the action mints through the job's OIDC token (`id-token: write`) and which
# can write to pull requests whatever the job's `permissions:` say. Until
# 2026-12-03 each Claude lane's model could read it with tools its allowlist let
# run (checked with stand-in tokens in a copy of the runner's layout), so a diff
# could have steered a review into printing it where a reader could use it.
#
# A job that runs the action must now take one of two shapes:
# - READS ONLY: its token can only read (no write scope, no `id-token: write`),
#   and the action gets that token as `github_token: ${{ github.token }}`, so
#   it mints nothing. The adversarial and verifier lanes post from a second job
#   that runs no model.
# - LOCKED: its model has no shell (`Bash` disallowed, none allowed) and reads
#   nothing inside any `.git` (`Read(**/.git/**)` disallowed, which covers Read,
#   Grep and Glob, through a symlink too). claude-review.yml takes this one: its
#   inline-comment tool posts with the action's token while the model runs.
# Either way the job checks out with `persist-credentials: false` and names no
# secret but the model's key.

CLAUDE_ACTION = "anthropics/claude-code-action"
GIT_DIR_DENIED = "Read(**/.git/**)"
PROC_DENIED = "Read(//proc/**)"
CLAUDE_LANES = {
    "claude-review.yml": "review",
    "claude-adversarial-review.yml": "adversarial-review",
    "verifier-on-high-risk.yml": "verify",
}


def claude_steps(job):
    """The job's steps that run the action, or any action of its repository
    (its base-action included), in any letter case: GitHub's owner and
    repository names ignore case."""
    found = []
    for step in job.get("steps") or []:
        action = str(step.get("uses", "")).split("@")[0].lower()
        if action == CLAUDE_ACTION or action.startswith(f"{CLAUDE_ACTION}/"):
            found.append(step)
    return found


def claude_jobs(workflow):
    return {
        job_id: job
        for job_id, job in (workflow.get("jobs") or {}).items()
        if isinstance(job, dict) and claude_steps(job)
    }


def reads_only(workflow, job, step):
    token = str((step.get("with") or {}).get("github_token", "")).strip()
    return not write_grants(workflow, job) and token == "${{ github.token }}"


# The one tool the locked shape allows: posting inline comments.
LOCKED_ALLOWED = {"mcp__github_inline_comment__create_inline_comment"}
# Flags that reach past the deny rules or outside the checkout.
WIDENING_FLAGS = {
    "--add-dir",
    "--dangerously-skip-permissions",
    "--allow-dangerously-skip-permissions",
    "--permission-prompt-tool",
}


def locked(step):
    """No shell, nothing read inside .git or /proc, no tool allowed but the
    inline comment, in the permission mode that keeps the allowlist binding,
    and no flag that widens what the model may reach. claude_args is read as
    the action reads it (selftest/claude_args.py)."""
    args = str((step.get("with") or {}).get("claude_args", ""))
    denied = tool_rules(args, "--disallowedTools")
    allowed = tool_rules(args, "--allowedTools")
    flags = {word.partition("=")[0] for word in claude_words(args)}
    return (
        "Bash" in denied
        and GIT_DIR_DENIED in denied
        and PROC_DENIED in denied
        and set(allowed) <= LOCKED_ALLOWED
        and flag_values(args, "--permission-mode") == ["default"]
        and not flags & WIDENING_FLAGS
    )


def claude_violations(workflow, name):
    """Each way a job's Claude model could read a GitHub token that writes."""
    found = []
    for job_id, job in claude_jobs(workflow).items():
        where = f"{name}: job `{job_id}` runs {CLAUDE_ACTION}"
        for step in job.get("steps") or []:
            if saves_a_credential(step):
                found.append(
                    f"{where}, and its checkout '{step.get('name') or step.get('uses')}' saves the job token "
                    "for git: set persist-credentials: false"
                )
        for secret in secrets_named(job, workflow):
            found.append(
                f"{where}, and it is handed {secret}: only the model's own key may reach the job"
            )
        for step in claude_steps(job):
            if reads_only(workflow, job, step) or locked(step):
                continue
            grants = write_grants(workflow, job)
            why = (
                f"the job's token can write ({', '.join(grants)})"
                if grants
                else "the action mints the Claude App's token, as it is not given `github_token: ${{ github.token }}`"
            )
            found.append(
                f"{where} in '{step.get('name')}', whose model can read the action's token, and {why}. "
                "Give the job read-only permissions and the action that token, and post from a job that "
                f"runs no model; or, for a model that must post while it runs, disallow Bash and {GIT_DIR_DENIED}, "
                "allow only the inline-comment tool, keep --permission-mode default and add no directory"
            )
    return found


def test_no_claude_model_can_read_a_github_token_that_writes():
    found = [
        v
        for name, workflow in shipped_workflows().items()
        for v in claude_violations(workflow, name)
    ]
    assert not found, "\n".join(found)


def test_the_detector_finds_each_shipped_claude_lane_in_its_shape():
    """Positive control: the rule must see the three lanes it is for, each in the
    shape it was given, so it cannot pass by finding nothing."""
    found = {
        name: sorted(claude_jobs(workflow))
        for name, workflow in shipped_workflows().items()
        if claude_jobs(workflow)
    }
    assert found == {name: [job] for name, job in CLAUDE_LANES.items()}
    for name, job_id in CLAUDE_LANES.items():
        workflow = load(name)
        job = workflow["jobs"][job_id]
        (step,) = claude_steps(job)
        if name == "claude-review.yml":
            assert locked(step) and not reads_only(workflow, job, step)
        else:
            assert reads_only(workflow, job, step) and not locked(step)


def test_the_detector_sees_any_action_of_the_claude_action_repository():
    job = {
        "permissions": {"pull-requests": "write"},
        "steps": [{"uses": "anthropics/claude-code-action/base-action@v1"}],
    }
    workflow = {"jobs": {"lane": job}}
    assert list(claude_jobs(workflow)) == ["lane"]
    assert claude_violations(workflow, "x.yml")
    assert not claude_jobs(
        {"jobs": {"lane": {"steps": [{"uses": "anthropics/claude-code-actions@v1"}]}}}
    )
    # Owner and repository names ignore case on GitHub.
    assert claude_jobs(
        {"jobs": {"lane": {"steps": [{"uses": "Anthropics/Claude-Code-Action@v1"}]}}}
    )


@pytest.mark.parametrize(
    "args, flag, rules",
    [
        ('--allowedTools "A,Bash(x:*)" --x', "--allowedTools", ["A", "Bash(x:*)"]),
        ('--allowed-tools "A,B"', "--allowedTools", ["A", "B"]),
        (
            '--disallowedTools "Bash" --disallowedTools Y',
            "--disallowedTools",
            ["Bash", "Y"],
        ),
        ("--model m", "--disallowedTools", []),
    ],
)
def test_the_detector_reads_each_spelling_of_a_tool_flag(args, flag, rules):
    assert tool_rules(args, flag) == rules


# Each lane as it stood on main at ci-workflows acb921f, cut to the parts the
# rule reads.
OLD_CLAUDE_SHAPES = {
    "claude-review.yml": """
jobs:
  review:
    name: Claude Review
    permissions:
      contents: read
      pull-requests: write
      id-token: write
    steps:
      - name: Checkout code
        uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - name: Claude Code Review
        uses: anthropics/claude-code-action@a26b07d8c778b0c43f64618e5fd29fd0f8af72e8
        with:
          anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}
          github_token: ${{ steps.caller.outputs.changed != 'false' && github.token || '' }}
          claude_args: |
            --allowedTools "mcp__github_inline_comment__create_inline_comment,Bash(gh pr diff:*),Bash(gh pr view:*)"
            --disallowedTools "Task,Agent,Skill,Workflow"
            --permission-mode default
""",
    "claude-adversarial-review.yml": """
jobs:
  adversarial-review:
    name: Claude Adversarial Review
    permissions:
      contents: read
      pull-requests: write
      id-token: write
    steps:
      - name: Checkout
        uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - name: Adversarial pass
        uses: anthropics/claude-code-action@a26b07d8c778b0c43f64618e5fd29fd0f8af72e8
        with:
          anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}
          claude_args: |
            --allowedTools "Bash(gh pr diff:*),Bash(gh pr view:*),Bash(grep:*),Bash(git log:*)"
            --permission-mode default
      - name: Post adversarial verdict
        env:
          GH_TOKEN: ${{ github.token }}
        run: gh pr comment "$PR" -R "$REPO" --body-file "$comment"
""",
    "verifier-on-high-risk.yml": """
permissions:
  contents: read
  pull-requests: read
  checks: write
  id-token: write
jobs:
  verify:
    name: verifier-evidence-bound-runner
    steps:
      - name: Checkout caller code
        uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - name: Run verifier (claude-code-action)
        uses: anthropics/claude-code-action@a26b07d8c778b0c43f64618e5fd29fd0f8af72e8
        with:
          anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}
          claude_args: |
            --allowedTools "Read,Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(grep:*),Bash(cat:*)"
            --disallowedTools "Write,Edit,MultiEdit,NotebookEdit,Read(//proc/**),Read(~/**)"
            --permission-mode default
""",
}


@pytest.mark.parametrize("name", sorted(OLD_CLAUDE_SHAPES))
def test_each_claude_lane_before_the_fix_fails(name):
    found = claude_violations(yaml.safe_load(OLD_CLAUDE_SHAPES[name]), name)
    assert any("persist-credentials: false" in v for v in found), found
    assert any("whose model can read the action's token" in v for v in found), found


SECOND_JOB = {
    "claude-adversarial-review.yml": "comment",
    "verifier-on-high-risk.yml": "report",
}


def put_back_claude(name, part):
    """A shipped Claude lane, with one part of its old shape restored."""
    workflow = load(name)
    job = workflow["jobs"][CLAUDE_LANES[name]]
    (step,) = claude_steps(job)
    inputs = step["with"]
    if part == "the saved checkout credential":
        for checkout in job["steps"]:
            if str(checkout.get("uses", "")).startswith("actions/checkout@"):
                del checkout["with"]["persist-credentials"]
    elif part == "the App's token":
        del inputs["github_token"]
    elif part == "pull-requests: write":
        job["permissions"]["pull-requests"] = "write"
    elif part == "id-token: write":
        job["permissions"]["id-token"] = "write"
    elif part == "one job again":
        second = workflow["jobs"].pop(SECOND_JOB[name])
        job["permissions"] = {**job["permissions"], **second["permissions"]}
        job["steps"] += second["steps"]
    elif part == "a shell allowed":
        inputs["claude_args"] = inputs["claude_args"].replace(
            '--allowedTools "mcp__github_inline_comment__create_inline_comment"',
            '--allowedTools "mcp__github_inline_comment__create_inline_comment,Bash(gh pr diff:*)"',
        )
    elif part == "Bash not disallowed":
        inputs["claude_args"] = inputs["claude_args"].replace(
            "Workflow,Bash,", "Workflow,"
        )
    elif part == ".git readable":
        inputs["claude_args"] = inputs["claude_args"].replace(f",{GIT_DIR_DENIED}", "")
    elif part == "/proc readable":
        inputs["claude_args"] = inputs["claude_args"].replace(f",{PROC_DENIED}", "")
    elif part == "reads outside the checkout allowed":
        inputs["claude_args"] = inputs["claude_args"].replace(
            '--allowedTools "mcp__github_inline_comment__create_inline_comment"',
            '--allowedTools "mcp__github_inline_comment__create_inline_comment,Read(//**)"',
        )
    elif part == "a directory added":
        inputs["claude_args"] += "--add-dir /home/runner\n"
    elif part == "permission checks skipped":
        inputs["claude_args"] += "--dangerously-skip-permissions\n"
    elif part == "another permission mode":
        inputs["claude_args"] = inputs["claude_args"].replace(
            "--permission-mode default", "--permission-mode acceptEdits"
        )
    else:
        raise AssertionError(f"unknown part {part!r}")
    assert workflow != load(name), f"putting back {part} changed nothing"
    return workflow


@pytest.mark.parametrize(
    "name, part",
    [
        *[
            (name, part)
            for name in SECOND_JOB
            for part in (
                "the saved checkout credential",
                "the App's token",
                "pull-requests: write",
                "id-token: write",
                "one job again",
            )
        ],
        *[
            ("claude-review.yml", part)
            for part in (
                "the saved checkout credential",
                "a shell allowed",
                "Bash not disallowed",
                ".git readable",
                "/proc readable",
                "reads outside the checkout allowed",
                "a directory added",
                "permission checks skipped",
                "another permission mode",
            )
        ],
    ],
)
def test_putting_a_part_of_a_claude_lanes_old_shape_back_fails(name, part):
    assert claude_violations(load(name), name) == [], "the shipped lane must pass first"
    assert claude_violations(put_back_claude(name, part), name), (
        f"putting back {part} in {name} went unnoticed"
    )


def review_lane_with_claude_args(edit):
    """claude-review.yml, the locked lane, with its claude_args edited."""
    workflow = load("claude-review.yml")
    (step,) = claude_steps(workflow["jobs"][CLAUDE_LANES["claude-review.yml"]])
    step["with"]["claude_args"] = edit(step["with"]["claude_args"])
    assert workflow != load("claude-review.yml"), "the edit changed nothing"
    return workflow


DENY_FLAG = re.compile(r"(?m)^--disallowedTools ")
ALLOW_LINE = re.compile(r'(?m)^(--allowedTools "[^"]*")$')
# claude_args whose raw text still shows the locked shape, while
# claude-code-action, which drops comment lines before it splits the rest and
# gives a tool flag every word up to the next flag, reads a lane that is not
# locked.
WRITTEN_PAST_A_RAW_READING = {
    "the deny rules only in a comment line": lambda args: DENY_FLAG.sub(
        "# --disallowedTools ", args
    ),
    "a directory added between two comment lines that quote": lambda args: (
        args
        + "# don't widen what the model reads\n--add-dir /home/runner\n# it's for this run\n"
    ),
    "a read outside the checkout allowed as a second value": lambda args: (
        ALLOW_LINE.sub(r'\1 "Read(//**)"', args)
    ),
}


@pytest.mark.parametrize("edit", sorted(WRITTEN_PAST_A_RAW_READING))
def test_a_locked_lane_that_only_looks_locked_fails(edit):
    workflow = review_lane_with_claude_args(WRITTEN_PAST_A_RAW_READING[edit])
    assert claude_violations(workflow, "claude-review.yml"), f"{edit} went unnoticed"


def insert_after_first_line(line):
    return lambda args: args.replace("\n", "\n" + line + "\n", 1)


# claude_args that the action, at the pinned v1.0.290, reads with no deny rule
# or with a directory added, while shlex reads the locked shape. The reader
# refuses each instead of guessing.
UNREADABLE_CLAUDE_ARGS = {
    # shell-quote reads nothing after an unquoted #, on any later line either.
    "a comment after a flag": (
        lambda args: ALLOW_LINE.sub(r"\1  # the one tool it may use", args),
        "a # inside a line",
    ),
    # The action puts its own --mcp-config in front of the first line, on that
    # line, which makes a comment there one after a flag.
    "a comment as the first line": (
        lambda args: "# The review model's flags.\n" + args,
        "first line",
    ),
    # A flag with no value clears it in the action, accumulated values too.
    "a bare deny flag after the deny rules": (
        lambda args: args + "--disallowedTools\n",
        "no value",
    ),
    # shell-quote turns the backslash-newline into an empty word, which clears
    # the flag, and the rules become a word of no flag.
    "the deny rules wrapped onto the next line": (
        lambda args: DENY_FLAG.sub(lambda m: "--disallowedTools \\\n", args),
        "backslash",
    ),
    # shell-quote runs a double-quoted value that ends in a backslash, an
    # escaped one too, on to the next double quote: over the turn cap and both
    # tool lists.
    "a quoted value ending in a backslash": (
        insert_after_first_line('--append-system-prompt "Windows paths end in C:\\\\"'),
        "backslash",
    ),
    # GitHub renders every ${{ }} expression before the action reads
    # claude_args: into a deny flag with no value, a # that drops every flag
    # after it, or whatever a caller passes in a string input.
    "a bare deny flag split by an expression": (
        lambda args: args + "\"--disallowed${{ '' }}Tools\"\n",
        "expression",
    ),
    "a # made by an expression": (
        insert_after_first_line("--verbose ${{ '#' }}"),
        "expression",
    ),
    "a flag from a string input": (
        lambda args: args + "--model ${{ inputs.model }}\n",
        "expression",
    ),
    # GitHub joins the lines an expression spans: the action drops the }} line
    # with the comment line, and reads a deny flag with no value.
    "a bare deny flag whose value an expression hides": (
        lambda args: args + "--disallowedTools\n# ${{ runner.temp\n}}\n",
        "spans a line break",
    ),
    # shell-quote splits at a no-break space; shlex keeps it in the word.
    "a directory added after a no-break space": (
        lambda args: args + "--verbose\u00a0--add-dir /home/runner\n",
        "character",
    ),
}


@pytest.mark.parametrize("edit", sorted(UNREADABLE_CLAUDE_ARGS))
def test_claude_args_the_action_reads_otherwise_fails(edit):
    change, refusal = UNREADABLE_CLAUDE_ARGS[edit]
    workflow = review_lane_with_claude_args(change)
    with pytest.raises(ValueError, match=refusal):
        claude_violations(workflow, "claude-review.yml")


# -- the adversarial split -------------------------------------------------------

ADVERSARIAL = "claude-adversarial-review.yml"
ADV_TAKE = "Take the adversarial verdict"
ADV_HANDOFF = "Hand the verdict to the comment job"
ADV_COMMENT_TAKE = "Take the verdict from the model job"
ADV_POST = "Post adversarial verdict"
ADV_KEEP_FAILURE = "Fail as the model job failed"


def adversarial_jobs():
    return load(ADVERSARIAL)["jobs"]


def test_the_adversarial_check_names_and_tokens_land_on_the_right_jobs():
    model = adversarial_jobs()["adversarial-review"]
    comment = adversarial_jobs()["comment"]
    assert model["name"] == "model / Claude Adversarial Review"
    assert comment["name"] == "Claude Adversarial Review"
    assert model["permissions"] == {"contents": "read", "pull-requests": "read"}
    assert comment["permissions"] == {"contents": "read", "pull-requests": "write"}
    assert comment["needs"] == "adversarial-review"
    assert comment["if"] == (
        "${{ always() && github.event.pull_request.draft == false }}"
    )
    # A cancel does not stop this job the way it stopped the one job, so its
    # own limit bounds a hung API call.
    assert comment["timeout-minutes"] == 10
    assert not claude_steps(comment) and not any(
        str(step.get("uses", "")).startswith("actions/checkout@")
        for step in comment["steps"]
    ), "the comment job runs no model and checks out no code"
    assert [step["name"] for step in comment["steps"]] == [
        ADV_COMMENT_TAKE,
        ADV_POST,
        ADV_KEEP_FAILURE,
    ]
    # A failed take stops the post: both run on the implicit success(), and
    # neither continues on error.
    for name in (ADV_COMMENT_TAKE, ADV_POST):
        assert "if" not in step_named(comment, name), name
        assert "continue-on-error" not in step_named(comment, name), name
    assert step_named(comment, ADV_KEEP_FAILURE)["if"] == (
        "${{ success() && needs.adversarial-review.result != 'success' }}"
    )
    assert "gh pr comment" not in "\n".join(
        str(step.get("run", "")) for step in model["steps"]
    ), "the model job posts nothing"


def adversarial_hand_over(tmp_path, verdict):
    model_dir = tmp_path / "model-job"
    model_dir.mkdir()
    (model_dir / "claude-adversarial-verdict.md").write_bytes(verdict.encode())
    proc = run_step(
        step_named(adversarial_jobs()["adversarial-review"], ADV_HANDOFF), model_dir, {}
    )
    return proc, outputs(model_dir)


def adversarial_take(tmp_path, result="success", handed=None):
    handed = handed or {}
    prefix = "needs.adversarial-review.outputs."
    values = {"needs.adversarial-review.result": result}
    step = step_named(adversarial_jobs()["comment"], ADV_COMMENT_TAKE)
    for value in step["env"].values():
        for expression in EXPRESSION.findall(str(value)):
            if expression.startswith(prefix):
                values[expression] = handed.get(expression.removeprefix(prefix), "")
    workdir = tmp_path / "comment-job"
    workdir.mkdir()
    return run_step(step, workdir, values), workdir / "claude-adversarial-verdict.md"


def test_the_adversarial_verdict_crosses_to_the_comment_job_byte_for_byte(tmp_path):
    proc, handed = adversarial_hand_over(tmp_path, VERDICT)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert set(handed) == {"verdict_length", *PARTS}
    proc, landed = adversarial_take(tmp_path, handed=handed)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert landed.read_bytes() == VERDICT.encode()


def test_a_failed_model_job_still_gets_its_verdict_posted_and_the_check_fails(
    tmp_path,
):
    """The one job posted a finished run's verdict when the action failed it
    (past the turn cap), and was red: the take step lets that verdict through,
    and "Fail as the model job failed" keeps the check red."""
    _, handed = adversarial_hand_over(tmp_path, VERDICT)
    proc, landed = adversarial_take(tmp_path, result="failure", handed=handed)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert landed.read_bytes() == VERDICT.encode()


@pytest.mark.parametrize(
    "result, handed, says",
    [
        ("cancelled", "whole", "was cancelled"),
        ("failure", None, "ended failure without a verdict"),
        ("", None, "ended with no result without a verdict"),
        ("success", None, "no verdict arrived"),
        ("success", {"verdict_length": "0"}, "no verdict arrived"),
        ("success", "short", "did not arrive whole"),
        ("success", {"verdict_length": "4", "verdict_0": "eA=!"}, "malformed"),
        ("success", {"verdict_length": "3", "verdict_0": "eA="}, "malformed"),
    ],
)
def test_the_adversarial_comment_job_posts_nothing_it_cannot_trust(
    tmp_path, result, handed, says
):
    if handed in ("whole", "short"):
        _, whole = adversarial_hand_over(tmp_path, VERDICT)
        handed = (
            whole
            if handed == "whole"
            else {**whole, "verdict_0": whole["verdict_0"][:-4]}
        )
    proc, landed = adversarial_take(tmp_path, result=result, handed=handed)
    assert proc.returncode != 0
    assert says in proc.stdout + proc.stderr
    assert not landed.exists()
    assert "VERDICT" not in proc.stdout + proc.stderr


def test_the_adversarial_comment_job_runs_whatever_became_of_the_model_job():
    """A cancel can land between the two jobs, once the model job has finished.
    codex-review.yml's `if:` skips its comment job there, and a skipped check
    counts as passed where a ruleset requires it; the one job's cancelled check
    never passed (Codex review round 1 of this change, 2026-12-03). This job
    runs in every case but a draft; the post's head check, not the `if:`,
    keeps an overtaken commit's verdict off the PR."""
    condition = adversarial_jobs()["comment"]["if"]
    for run_cancelled in (False, True):
        for model in ("success", "failure", "cancelled"):
            case = dict(
                run_cancelled=run_cancelled, model=model, needs="adversarial-review"
            )
            assert job_starts(condition, **case), case
            assert not job_starts(condition, draft=True, **case), case
    # Control: codex-review.yml's condition skips the case this one must not.
    codex = (
        "${{ github.event.pull_request.draft == false && "
        "(!cancelled() || needs.adversarial-review.result != 'success') }}"
    )
    assert not job_starts(
        codex, run_cancelled=True, model="success", needs="adversarial-review"
    )


REVIEWED = "a" * 40  # the commit the model job reviewed
MOVED_ON = "b" * 40  # a newer push

# Stands in for gh: records each call's arguments, then answers `pr view` from
# $STUB_HEADS and `pr comment` from $STUB_POSTS, the nth call of each kind from
# the file's nth line: a line `fail` exits 1, any other line is printed.
POST_STUB = r"""#!/bin/sh
n=$(ls "$STUB_CALLS" | wc -l | tr -d ' ')
printf '%s\n' "$@" > "$STUB_CALLS/call.$((n + 1))"
case "$1 $2" in
  "pr view") answers="$STUB_HEADS" ;;
  "pr comment") answers="$STUB_POSTS" ;;
  *) echo "stub gh: unexpected call: $*" >&2; exit 2 ;;
esac
k=$(for f in "$STUB_CALLS"/call.*; do sed -n 2p "$f"; done | grep -cx -- "$2")
line=$(sed -n "${k}p" "$answers")
[ "$line" = fail ] && exit 1
printf '%s\n' "$line"
"""
HEAD_READ = [
    "pr",
    "view",
    "7",
    "-R",
    "owner/repo",
    "--json",
    "headRefOid",
    "--jq",
    ".headRefOid",
]
POSTED = "https://github.com/owner/repo/pull/7#issuecomment-1"


def adversarial_post(tmp_path, heads, posts=(), verdict=VERDICT, run=None):
    """Run "Post adversarial verdict" as shipped (or `run`, a changed script)
    on a verdict the take step left, against a stub gh."""
    bin_dir, calls = tmp_path / "bin", tmp_path / "calls"
    bin_dir.mkdir()
    calls.mkdir()
    (bin_dir / "gh").write_text(POST_STUB)
    (bin_dir / "sleep").write_text("#!/bin/sh\nexit 0\n")
    for stub in bin_dir.iterdir():
        stub.chmod(0o755)
    (tmp_path / "heads").write_text("".join(f"{answer}\n" for answer in heads))
    (tmp_path / "posts").write_text("".join(f"{answer}\n" for answer in posts))
    (tmp_path / "claude-adversarial-verdict.md").write_bytes(verdict.encode())
    step = step_named(adversarial_jobs()["comment"], ADV_POST)
    values = {
        "github.token": "token-fixture",
        "github.repository": "owner/repo",
        "github.event.pull_request.number": "7",
        "github.event.pull_request.head.sha": REVIEWED,
        "github.server_url": "https://github.example",
        "github.run_id": "1",
    }
    proc = run_step(
        step if run is None else {**step, "run": run},
        tmp_path,
        values,
        {
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "STUB_CALLS": str(calls),
            "STUB_HEADS": str(tmp_path / "heads"),
            "STUB_POSTS": str(tmp_path / "posts"),
        },
    )
    made = [
        (calls / f"call.{n}").read_text().splitlines()
        for n in range(1, len(list(calls.iterdir())) + 1)
    ]
    return proc, made


CLEAN = '"No regressions found."'
# Each case: the PR heads the post reads in turn, the answers to its comment
# requests, the verdict, then whether the step succeeds, the calls it makes in
# order (`view` reads the head, `post` asks for the comment) and what it says.
POST_CASES = {
    "at the reviewed commit": (
        [REVIEWED],
        [POSTED],
        VERDICT,
        True,
        ["view", "post"],
        None,
    ),
    "moved on before the first attempt": (
        [MOVED_ON],
        [],
        VERDICT,
        False,
        ["view"],
        f"has moved on from the commit this run reviewed ({REVIEWED}) to {MOVED_ON}",
    ),
    "a head read failed, then the head": (
        ["fail", REVIEWED],
        [POSTED],
        VERDICT,
        True,
        ["view", "view", "post"],
        None,
    ),
    "an error body, a failure, then moved on": (
        ['{"message":"Bad credentials"}', "fail", MOVED_ON],
        [],
        VERDICT,
        False,
        ["view", "view", "view"],
        "has moved on",
    ),
    # Codex review round 2 of this change (2026-12-03): a push landing while a
    # failed comment request waits for its retry. The next attempt reads the
    # head again and posts nothing.
    "moved on between two attempts": (
        [REVIEWED, MOVED_ON],
        ["fail", POSTED],
        VERDICT,
        False,
        ["view", "post", "view"],
        "has moved on",
    ),
    "the comments API down": (
        [REVIEWED] * 3,
        ["fail"] * 3,
        VERDICT,
        False,
        ["view", "post"] * 3,
        "could not be posted to PR #7 after 3 attempts",
    ),
    # Codex review round 2 too: a head that cannot be read is never posted
    # over, unchecked; the lost post is judged as any other.
    "no head readable": (
        ["fail"] * 3,
        [POSTED],
        VERDICT,
        False,
        ["view"] * 3,
        "could not be posted to PR #7 after 3 attempts",
    ),
    "no head in a shape a head has": (
        ["", REVIEWED.upper(), "not a commit"],
        [POSTED],
        VERDICT,
        False,
        ["view"] * 3,
        "could not be posted",
    ),
    "no head readable, a clean verdict": (
        ["fail"] * 3,
        [POSTED],
        CLEAN,
        True,
        ["view"] * 3,
        "::warning::could not post the adversarial verdict on PR #7 after 3 attempts",
    ),
}


@pytest.mark.parametrize("case", sorted(POST_CASES))
def test_the_verdict_is_posted_only_while_the_pr_is_at_the_reviewed_commit(
    tmp_path, case
):
    heads, posts, verdict, succeeds, kinds, says = POST_CASES[case]
    proc, made = adversarial_post(tmp_path, heads, posts, verdict)
    assert_post(proc, made, succeeds, kinds, says)


def assert_post(proc, made, succeeds, kinds, says):
    log = proc.stdout + proc.stderr
    assert (proc.returncode == 0) is succeeds, log
    assert [{"view": "view", "comment": "post"}[call[1]] for call in made] == kinds
    for call in made:
        if call[1] == "view":
            assert call == HEAD_READ
        else:
            assert call[:6] == ["pr", "comment", "7", "-R", "owner/repo", "--body-file"]
    if says:
        assert says in log
    else:
        assert log == ""


def test_a_post_that_reads_the_head_once_is_caught(tmp_path):
    """Control: put back the shape Codex round 2 found, a head read once and
    then up to three comment requests, and the case it missed fails."""
    step = step_named(adversarial_jobs()["comment"], ADV_POST)
    once = (
        'head=$(gh pr view "$PR" -R "$REPO" --json headRefOid --jq .headRefOid)\n'
        '[ "$head" = "$HEAD_SHA" ] || exit 1\n'
        "for i in 1 2 3; do\n"
        '  if gh pr comment "$PR" -R "$REPO" --body-file "$comment" > /dev/null; then\n'
        "    exit 0\n"
        "  fi\n"
        "done\n"
    )
    run, count = re.subn(r"(?ms)^for i in 1 2 3; do\n.*?^done\n", once, step["run"])
    assert count == 1, "the post's loop moved; update this control"
    heads, posts, verdict, succeeds, kinds, says = POST_CASES[
        "moved on between two attempts"
    ]
    proc, made = adversarial_post(tmp_path, heads, posts, verdict, run=run)
    with pytest.raises(AssertionError):
        assert_post(proc, made, succeeds, kinds, says)


# -- the verifier split ----------------------------------------------------------

VERIFIER = "verifier-on-high-risk.yml"
VER_HANDOFF = "Hand the result to the report job"
VER_TAKE = "Take the result from the model job"


def verifier_jobs():
    return load(VERIFIER)["jobs"]


def test_the_verifier_check_names_and_tokens_land_on_the_right_jobs():
    model = verifier_jobs()["verify"]
    report = verifier_jobs()["report"]
    assert model["name"] == "model / verifier-evidence-bound-runner"
    assert report["name"] == "verifier-evidence-bound-runner"
    assert load(VERIFIER)["permissions"] == {"contents": "read"}
    assert model["permissions"] == {"contents": "read", "pull-requests": "read"}
    assert report["permissions"] == {"checks": "write"}
    assert report["needs"] == "verify"
    # always(): a cancelled run fails this job's own check rather than
    # skipping it into a pass. That a cancelled model job posts nothing, and a
    # failed one is reported as one that did not finish, is the failure step's
    # condition (selftest/test_verifier_failure_result.py).
    assert report["if"] == "${{ always() }}"
    assert not claude_steps(report) and not any(
        str(step.get("uses", "")).startswith("actions/checkout@")
        for step in report["steps"]
    ), "the report job runs no model and checks out no code"
    posts = [s for s in report["steps"] if "check-runs" in str(s.get("run", ""))]
    assert [s["name"] for s in posts] == [
        "Post check-run — skipped",
        "Post check-run — verifier result",
        "Post check-run — verifier did not finish",
    ]
    assert not any("check-runs" in str(s.get("run", "")) for s in model["steps"]), (
        "the model job posts nothing"
    )
    for step in model["steps"]:
        assert "GH_TOKEN" not in (step.get("env") or {}), step.get("name")


GOOD_RESULT = {
    "matched": "yes",
    "changed_count": "7",
    "matched_count": "2",
    "verifier_outcome": "success",
    "transcript_ok": "yes",
    "verdict": "pass",
}


def verifier_take(tmp_path, result="success", handed=GOOD_RESULT):
    step = step_named(verifier_jobs()["report"], VER_TAKE)
    values = {"needs.verify.result": result}
    for name in GOOD_RESULT:
        values[f"needs.verify.outputs.{name}"] = handed.get(name, "")
    return run_step(step, tmp_path, values)


def test_the_verifier_result_crosses_to_the_report_job(tmp_path):
    model_dir = tmp_path / "model-job"
    model_dir.mkdir()
    (model_dir / "matches.txt").write_text("auth/a.py\tauth/**\nauth/b.py\tauth/**\n")
    proc = run_step(
        step_named(verifier_jobs()["verify"], VER_HANDOFF),
        model_dir,
        {
            "steps.classify.outputs.matched": "yes",
            "steps.diff.outputs.changed_count": "7",
            "steps.verifier.outcome": "success",
            "steps.transcript_check.outputs.transcript_ok": "yes",
            "steps.transcript_check.outputs.verdict": "pass",
        },
        {"VERIFIER_SCRATCH": str(model_dir)},
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    handed = outputs(model_dir)
    assert handed == GOOD_RESULT
    report_dir = tmp_path / "report-job"
    report_dir.mkdir()
    assert verifier_take(report_dir, handed=handed).returncode == 0


def test_a_skipped_verifier_result_is_taken_too(tmp_path):
    skipped = {
        "matched": "no",
        "changed_count": "3",
        "matched_count": "0",
        "verifier_outcome": "skipped",
        "transcript_ok": "",
        "verdict": "",
    }
    proc = verifier_take(tmp_path, handed=skipped)
    assert proc.returncode == 0, proc.stdout + proc.stderr


@pytest.mark.parametrize(
    "result, field, value",
    [
        ("failure", None, None),
        ("cancelled", None, None),
        ("", None, None),
        ("success", "matched", ""),
        ("success", "matched", "yes\nno"),
        ("success", "changed_count", "-1"),
        ("success", "matched_count", "2 "),
        ("success", "verifier_outcome", "neutral"),
        ("success", "transcript_ok", "maybe"),
        ("success", "verdict", "PASS"),
    ],
)
def test_the_report_job_fails_on_a_result_it_cannot_trust(
    tmp_path, result, field, value
):
    handed = dict(GOOD_RESULT)
    if field:
        handed[field] = value
    proc = verifier_take(tmp_path, result=result, handed=handed)
    assert proc.returncode != 0
    if field is None:
        assert "model / verifier-evidence-bound-runner" in proc.stdout + proc.stderr
