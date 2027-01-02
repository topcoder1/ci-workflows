"""Guard: coverage-floor.yml can alert someone when main falls below its floor.

2026-12-02, the fleet's private Claude configuration repository: main measured 85.3%, then 85.4%, against an
86.0% floor for about six hours. A push run on main only logged
"post-merge baseline: ... (no enforcement on main; PR gates handle
regressions)" and passed. Every PR's coverage-floor check went red, but the
check is not required there, so four PRs merged red and nobody was told until
a session noticed the red PRs. A later pull request restored the coverage.

A caller opts in with `alert_on_main_below_floor: true` and grants
`issues: write`. The `alert` job then keeps one issue per floor file (label
coverage-floor-alert, a fixed title): the first push run on main that
measures below the floor opens it and @mentions `alert_mention` (default: the
user who pushed; a new issue notifies nobody who does not watch the repo),
later runs that are still below rewrite its text instead of commenting, and
the first run at or above the floor closes it with a comment. The issue names
the commit the run measured, which can be newer than the pushed one.

Three layers:

1. Fleet safety. Every caller grants exactly contents: write and
   pull-requests: write (18 callers, read from each repo's default branch on
   GitHub on 2026-12-02); a reusable job that asks for more fails the
   caller's run at startup. The alert job declares no permissions, so it
   receives the caller's grant: issues: write once a caller opts in, and on
   every other caller it is skipped without asking for anything. Every other
   job declares its own block, so an opted-in caller's issues: write reaches
   no job but the alert job: not the measuring jobs, which run PR-controlled
   code with a token that can only read (test_coverage_floor_split.py pins
   that), nor the enforce and seed jobs.
2. Wiring. The alert job's `if:` is evaluated (with the evaluator in
   test_claude_review_live_draft_gate.py) against a hardcoded truth table,
   and the values its step reads must come from the enforce job's outputs,
   which that job admitted from the measuring job. The enforce job's
   main-branch step is run on hand-picked numbers.
3. The shipped bash, run under /bin/bash -eo pipefail (bash 3.2 on a Mac,
   bash 5 on CI) against a fake `gh` that keeps an issue store and behaves
   like the real CLI where the step depends on it: the REST listing honours
   state, labels and pagination and returns pull requests too; an HTTP error
   prints its JSON body on stdout and exits 1; `label create` refuses an
   existing label without --force; `issue create` resolves its label before
   filing. Any other call exits 99. Mutants of the script, each a plausible
   regression, are the negative controls.
"""

import itertools
import json
import os
import pathlib
import subprocess
import sys
from types import SimpleNamespace

import pytest
import yaml

from selftest.test_claude_review_live_draft_gate import Expr, job_runs

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "coverage-floor.yml"

# What every caller of coverage-floor.yml grants, on 2026-12-02.
FLEET_GRANT = {"contents": "write", "pull-requests": "write"}
LEVEL = {"none": 0, "read": 1, "write": 2}

LABEL = "coverage-floor-alert"
TITLE = "Coverage on main is below the floor in .coverage-floor"
# The commit the run measured, and a different one that started the run: a
# push run checks out the tip of main, which a later push can have moved.
SHA = "0123456789abcdef0123456789abcdef01234567"
PUSHED_SHA = "fedcba9876543210fedcba9876543210fedcba98"
RUN_URL = "https://github.com/o/r/actions/runs/4242"

ENFORCE_OUTPUTS = {
    "mode": "${{ steps.take.outputs.mode }}",
    "main_below_floor": "${{ steps.main_floor.outputs.below_floor }}",
    "measured": "${{ steps.take.outputs.measured }}",
    "floor": "${{ steps.take.outputs.current }}",
    "target": "${{ steps.take.outputs.target }}",
    "test_exit": "${{ steps.take.outputs.test_exit }}",
    "commit": "${{ steps.take.outputs.commit }}",
    "floor_commit": "${{ steps.take.outputs.floor_commit }}",
}
ALERT_ENV = {
    "GH_TOKEN": "${{ github.token }}",
    "GH_REPO": "${{ github.repository }}",
    "BELOW_FLOOR": "${{ needs.enforce.outputs.main_below_floor }}",
    "MEASURED": "${{ needs.enforce.outputs.measured }}",
    "FLOOR": "${{ needs.enforce.outputs.floor }}",
    "COMMIT": "${{ needs.enforce.outputs.commit }}",
    "FLOOR_COMMIT": "${{ needs.enforce.outputs.floor_commit }}",
    "INPUT_WORKDIR": "${{ inputs.working_directory || '.' }}",
    "INPUT_FLOOR_FILE": "${{ inputs.floor_file || '.coverage-floor' }}",
    "ALERT_MENTION": "${{ inputs.alert_mention }}",
}


def load():
    return yaml.safe_load(WORKFLOW.read_text())


# --- layer 1: fleet safety ---------------------------------------------------


def permission_problems(workflow):
    problems = []
    if "permissions" in workflow:
        problems.append(
            "a top-level permissions block caps every job, so the alert job "
            "could never hold issues: write"
        )
    jobs = workflow["jobs"]
    for job_id, job in jobs.items():
        perms = job.get("permissions")
        if perms is None:
            continue
        if not isinstance(perms, dict):
            problems.append(f"job {job_id!r}: permissions {perms!r} is not a mapping")
            continue
        for scope, level in perms.items():
            granted = FLEET_GRANT.get(scope, "none")
            if LEVEL.get(level, 99) > LEVEL[granted]:
                problems.append(
                    f"job {job_id!r} asks for `{scope}: {level}`, beyond the callers' "
                    f"`{scope}: {granted}`: every caller's run would fail at startup"
                )
    for job_id, job in jobs.items():
        if job_id != "alert" and "permissions" not in job:
            problems.append(
                f"job {job_id!r} has no permissions block, so it would hold the caller's "
                "whole grant, an opted-in caller's issues: write included"
            )
    if "alert" not in jobs:
        problems.append("there is no alert job")
    elif "permissions" in jobs["alert"]:
        problems.append(
            "the alert job must inherit the caller's grant: a block without "
            "issues: write cannot file, and one with it fails every caller that "
            "does not grant it"
        )
    return problems


def test_the_shipped_workflow_fits_every_callers_grant():
    assert permission_problems(load()) == []


def _top_level_block(w):
    w["permissions"] = dict(FLEET_GRANT)


def _alert_asks_for_issues(w):
    w["jobs"]["alert"]["permissions"] = {"issues": "write"}


def _alert_downgraded(w):
    # Inside every caller's grant, so only the inherit rule catches it: the
    # block would drop an opted-in caller's issues: write.
    w["jobs"]["alert"]["permissions"] = {"contents": "read"}


def _measure_inherits(w):
    del w["jobs"]["measure"]["permissions"]


def _measure_widened(w):
    w["jobs"]["measure"]["permissions"]["issues"] = "write"


def _measure_write_all(w):
    w["jobs"]["measure"]["permissions"] = "write-all"


def _enforce_inherits(w):
    del w["jobs"]["enforce"]["permissions"]


@pytest.mark.parametrize(
    "mutate",
    [
        _top_level_block,
        _alert_asks_for_issues,
        _alert_downgraded,
        _measure_inherits,
        _measure_widened,
        _measure_write_all,
        _enforce_inherits,
    ],
)
def test_the_permission_guard_catches_each_regression(mutate):
    workflow = load()
    mutate(workflow)
    assert permission_problems(workflow), f"{mutate.__name__} went unnoticed"


# --- layer 2: wiring ---------------------------------------------------------


def _expected_alert_runs(opted_in, event, ref, mode, enforce_result, cancelled):
    return (
        opted_in is True
        # A caller may test main on a timer, or by hand, instead of on every push.
        and event in ("push", "workflow_dispatch")
        and ref == "refs/heads/main"
        and mode == "enforce"
        and enforce_result == "success"
        and not cancelled
    )


def alert_decisions_wrong(alert):
    if alert.get("needs") != "enforce":
        return [f"needs {alert.get('needs')!r}"]
    wrong = []
    for case in itertools.product(
        (True, False, None),  # the input; None on this repo's own runs
        ("push", "pull_request", "workflow_dispatch", "schedule"),
        ("refs/heads/main", "refs/heads/release", "refs/pull/7/merge"),
        ("enforce", "seed", None),
        ("success", "failure", "cancelled", "skipped"),
        (False, True),
    ):
        opted_in, event, ref, mode, enforce_result, cancelled = case
        ctx = {
            "inputs.alert_on_main_below_floor": opted_in,
            "github.event_name": event,
            "github.ref": ref,
            "needs.enforce.outputs.mode": mode,
            "needs.enforce.result": enforce_result,
        }
        # success() counts every job upstream, and one of the two measuring
        # jobs always skips.
        upstream = [enforce_result, "success", "skipped"]
        runs = job_runs(alert, ctx, upstream, cancelled)
        if runs != _expected_alert_runs(*case):
            wrong.append((case, runs))
    return wrong


def test_the_alert_runs_only_for_an_opted_in_run_of_main_in_enforce_mode():
    wrong = alert_decisions_wrong(load()["jobs"]["alert"])
    assert not wrong, f"{len(wrong)} wrong decisions, e.g. {wrong[:3]}"


@pytest.mark.parametrize(
    "old, new",
    [
        # The implicit success(), as before the split: with a measuring job
        # skipped upstream on every run, the alert would never run.
        ("!cancelled() && needs.enforce.result == 'success' && ", ""),
        # It would read a verdict that never arrived.
        ("needs.enforce.result == 'success' && ", ""),
        ("!cancelled()", "always()"),
        # A main tested on a timer could fall below its floor unseen.
        (" || github.event_name == 'workflow_dispatch'", ""),
    ],
)
def test_the_alert_table_catches_each_regression(old, new):
    alert = dict(load()["jobs"]["alert"])
    assert alert["if"].count(old) == 1, f"re-point this control: {old!r}"
    alert["if"] = alert["if"].replace(old, new)
    assert alert_decisions_wrong(alert), f"{old!r} -> {new!r} went unnoticed"


def test_the_alert_is_off_unless_a_caller_opts_in():
    """A default of true would run the alert job on every caller, none of
    which grants issues: write, so each below-floor main run would fail."""
    workflow = load()
    declared = workflow.get("on", workflow.get(True))["workflow_call"]["inputs"]
    spec = declared["alert_on_main_below_floor"]
    assert spec.get("type") == "boolean", spec
    assert spec.get("default") is False, spec
    assert spec.get("required", False) is False, spec
    assert declared["alert_mention"].get("type") == "string", declared["alert_mention"]


def test_the_alert_reads_what_the_enforce_job_exports():
    """The behaviour tests below inject the step's env themselves, so they
    cannot see a broken mapping: an empty verdict would fail every alert.
    What the measuring jobs export, and how the enforce job takes it, is
    pinned in test_coverage_floor_split.py."""
    jobs = load()["jobs"]
    assert jobs["enforce"].get("outputs") == ENFORCE_OUTPUTS, jobs["enforce"].get(
        "outputs"
    )
    step_ids = {s.get("id") for s in jobs["enforce"]["steps"]}
    assert {"take", "main_floor"} <= step_ids, step_ids
    step_ids = {s.get("id") for s in jobs["measure"]["steps"]}
    assert {"checkout", "floor", "measure_fresh", "measure_cached"} <= step_ids, (
        step_ids
    )
    (checkout,) = [s for s in jobs["measure"]["steps"] if s.get("id") == "checkout"]
    assert checkout["uses"].startswith("actions/checkout@"), checkout
    (step,) = jobs["alert"]["steps"]
    assert step.get("env") == ALERT_ENV, step.get("env")
    minutes = jobs["alert"].get("timeout-minutes")
    assert isinstance(minutes, int) and 0 < minutes <= 10, minutes


@pytest.mark.parametrize(
    "imported, want",
    [
        (None, SHA),  # measured here: the commit the checkout step checked out
        ("", SHA),
        ("85.3", PUSHED_SHA),  # read from the caller's artifact: the pushed commit
    ],
)
def test_the_reported_commit_is_the_one_the_run_measured(imported, want):
    """A push run checks out the tip of main (`ref: github.ref`), which a
    push that lands before the checkout has moved past the pushed commit.
    Coverage read from a caller's artifact was measured by the caller's own
    job, which checked out the pushed commit."""
    expr = load()["jobs"]["measure"]["outputs"]["commit"]
    inner = expr.strip()[len("${{") : -len("}}")]
    ctx = {
        "steps.measure_cached.outputs.measured": imported,
        "github.sha": PUSHED_SHA,
        "steps.checkout.outputs.commit": SHA,
    }
    assert Expr(inner, ctx, {}).value() == want, expr


@pytest.mark.parametrize("imported", [None, "", "85.3"])
def test_the_floor_commit_is_the_one_the_checkout_took(imported):
    """The floor file is read from the checkout, whichever way coverage
    arrived."""
    expr = load()["jobs"]["measure"]["outputs"]["floor_commit"]
    inner = expr.strip()[len("${{") : -len("}}")]
    ctx = {
        "steps.measure_cached.outputs.measured": imported,
        "github.sha": PUSHED_SHA,
        "steps.checkout.outputs.commit": SHA,
    }
    assert Expr(inner, ctx, {}).value() == SHA, expr


def _main_step():
    (step,) = [
        s for s in load()["jobs"]["enforce"]["steps"] if s.get("id") == "main_floor"
    ]
    return step


@pytest.mark.parametrize(
    "measured, floor, below",
    [
        ("85.3", "86.0", "true"),  # the 2026-12-02 incident
        ("86.0", "86.0", "false"),  # at the floor passes, as on a PR
        ("92.4", "86.0", "false"),
        ("100.0", "99.5", "false"),  # a string comparison gets these two wrong
        ("9.9", "10.0", "true"),
    ],
)
def test_the_main_run_reports_its_verdict_and_never_fails(
    tmp_path, measured, floor, below
):
    step = _main_step()
    assert step["if"] == (
        "steps.take.outputs.mode == 'enforce' && (github.event_name == 'push' "
        "|| github.event_name == 'workflow_dispatch') && github.ref == 'refs/heads/main'"
    ), step["if"]
    script = tmp_path / "main.sh"
    script.write_text(step["run"])
    out = tmp_path / "github_output"
    out.write_text("")
    proc = subprocess.run(
        ["/bin/bash", "--noprofile", "--norc", "-eo", "pipefail", str(script)],
        env={
            "PATH": os.environ["PATH"],
            "GITHUB_OUTPUT": str(out),
            "MEASURED": measured,
            "FLOOR": floor,
        },
        capture_output=True,
        text=True,
        timeout=60,
    )
    log = proc.stdout + proc.stderr
    assert proc.returncode == 0, log
    assert out.read_text().splitlines() == [f"below_floor={below}"], out.read_text()
    assert ("::warning::" in log) is (below == "true"), log


# --- layer 3: the shipped bash ----------------------------------------------

GH_FAKE = r'''#!__PYTHON__ -S
import json, os, sys
from urllib.parse import parse_qs, urlsplit

argv = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write(json.dumps(argv) + "\n")
with open(os.environ["FAKE_STORE"]) as fh:
    store = json.load(fh)


def done(rc=0, out="", err=""):
    with open(os.environ["FAKE_STORE"], "w") as fh:
        json.dump(store, fh)
    sys.stdout.write(out)
    sys.stderr.write(err)
    sys.exit(rc)


def unexpected():
    done(99, err="FAKE gh: unexpected call %r\n" % (argv,))


def parse(args, valued=(), boolean=()):
    """--flag value pairs (each at most once), boolean flags, positionals."""
    flags, positional, i = {}, [], 0
    while i < len(args):
        arg = args[i]
        if arg in boolean and arg not in flags:
            flags[arg], i = True, i + 1
        elif arg in valued and arg not in flags and i + 1 < len(args):
            flags[arg], i = args[i + 1], i + 2
        elif arg.startswith("-"):
            unexpected()
        else:
            positional, i = positional + [arg], i + 1
    return flags, positional


def issue(number):
    for item in store["issues"]:
        if str(item["number"]) == number and not item.get("pr"):
            return item
    done(1, err="GraphQL: Could not resolve to an issue with the number of %s.\n" % number)


if argv[:1] == ["api"]:
    flags, positional = parse(argv[1:], valued=("--jq",), boolean=("--paginate",))
    if len(positional) != 1:
        unexpected()
    url = urlsplit(positional[0])
    if url.path.startswith("users/"):
        # GET /users/{login}, read with --jq .type. Logins match in any case.
        if flags != {"--jq": ".type"} or url.query:
            unexpected()
        login = url.path[len("users/"):].lower()
        kinds = {name.lower(): kind for name, kind in store["users"].items()}
        if login not in kinds:
            # As gh reports it: the error's JSON body on STDOUT, even with
            # --jq, and exit 1.
            done(1, out='{"message":"Not Found","status":"404"}\n',
                 err="gh: Not Found (HTTP 404)\n")
        done(out=kinds[login] + "\n")
    if url.path != "repos/o/r/issues" or "--jq" in flags:
        unexpected()
    if store.get("fail_list"):
        # How gh reports an HTTP error: the JSON body on STDOUT, exit 1.
        done(1, out='{"message":"Resource not accessible by integration","status":"403"}\n',
             err="gh: Resource not accessible by integration (HTTP 403)\n")
    if "list_output" in store:
        # An answer that exits 0 but holds no list of issues.
        done(out=store["list_output"])
    query = parse_qs(url.query)
    state = query.get("state", ["open"])[0]
    wanted = [name for name in query.get("labels", [""])[0].split(",") if name]
    items = [item for item in store["issues"]
             if state in ("all", item["state"])
             and all(name in item["labels"] for name in wanted)]
    items.sort(key=lambda item: -item["number"])  # the endpoint's default order
    if "--paginate" not in flags:
        per_page = min(int(query.get("per_page", ["30"])[0]), 100)
        items = items[: min(per_page, store.get("page_size", 100))]
    page = []
    for item in items:
        entry = {"number": item["number"], "title": item["title"],
                 "state": item["state"], "body": item["body"],
                 "labels": [{"name": name} for name in item["labels"]]}
        if item.get("pr"):
            entry["pull_request"] = {"url": "https://api.github.com/repos/o/r/pulls/%d" % item["number"]}
        page.append(entry)
    if "--paginate" in flags and store.get("page_arrays"):
        # How gh printed pages before it merged them (2.92.0 merges): each
        # page's array as the API sent it, back to back.
        size = store.get("page_size", 100)
        done(out="".join(json.dumps(page[i:i + size])
                         for i in range(0, len(page), size)) or "[]")
    done(out=json.dumps(page) + "\n")

if argv[:1] in (["issue"], ["label"]) and os.environ.get("GH_REPO") != "o/r":
    done(1, err="failed to determine base repo: not a git repository\n")

if argv[:2] == ["label", "create"]:
    flags, positional = parse(argv[2:], valued=("--color", "--description"), boolean=("--force",))
    if len(positional) != 1:
        unexpected()
    name = positional[0]
    if name in store["labels"] and "--force" not in flags:
        done(1, err='label with name "%s" already exists; use `--force` to update its color and description\n' % name)
    if name not in store["labels"]:
        store["labels"].append(name)
    done()

if argv[:2] == ["issue", "create"]:
    flags, positional = parse(argv[2:], valued=("--title", "--body", "--label"))
    if positional or set(flags) != {"--title", "--body", "--label"}:
        unexpected()
    if flags["--label"] not in store["labels"]:
        # gh resolves labels before it creates anything: nothing is filed.
        done(1, err="could not add label: '%s' not found\n" % flags["--label"])
    number = max([item["number"] for item in store["issues"]] + [0]) + 1
    store["issues"].append({"number": number, "title": flags["--title"],
                            "body": flags["--body"], "labels": [flags["--label"]],
                            "state": "open", "comments": [], "pr": False})
    if store.get("fail_create_after_filing"):
        done(1, err="HTTP 502: Bad Gateway\n")
    done(out="https://github.com/o/r/issues/%d\n" % number)

if argv[:2] == ["issue", "edit"]:
    flags, positional = parse(argv[2:], valued=("--body",))
    if len(positional) != 1 or set(flags) != {"--body"}:
        unexpected()
    issue(positional[0])["body"] = flags["--body"]
    done(out="https://github.com/o/r/issues/%s\n" % positional[0])

if argv[:2] == ["issue", "close"]:
    flags, positional = parse(argv[2:], valued=("--comment",))
    if len(positional) != 1 or set(flags) != {"--comment"}:
        unexpected()
    item = issue(positional[0])
    item["comments"].append(flags["--comment"])
    item["state"] = "closed"
    done()

unexpected()
'''


# The accounts GitHub knows, by type, as GET /users/{login} reports them.
USERS = {
    "topcoder1": "User",
    "octo-pusher": "User",
    "alice": "User",
    "Bob": "User",
    "jdoe_acme": "User",
    "octo-org": "Organization",
}


def alert_script(workflow=None):
    (step,) = (workflow or load())["jobs"]["alert"]["steps"]
    return step["run"]


def _issue(number, title=TITLE, state="open", labels=(LABEL,), pr=False):
    return {
        "number": number,
        "title": title,
        "body": "",
        "labels": list(labels),
        "state": state,
        "comments": [],
        "pr": pr,
    }


class Repo:
    """A fake repository the alert step runs against, run after run."""

    def __init__(self, tmp_path, issues=(), labels=(), broken_commands=(), **faults):
        self.dir = tmp_path
        bin_dir = tmp_path / "bin"
        bin_dir.mkdir(parents=True)
        gh = bin_dir / "gh"
        gh.write_text(GH_FAKE.replace("__PYTHON__", sys.executable))
        gh.chmod(0o755)
        for name in broken_commands:  # shadows the real command: always fails
            shim = bin_dir / name
            shim.write_text("#!/bin/sh\nexit 1\n")
            shim.chmod(0o755)
        self.path = f"{bin_dir}{os.pathsep}{os.environ['PATH']}"
        self.store = tmp_path / "store.json"
        self.store.write_text(
            json.dumps(
                {
                    "labels": list(labels),
                    "issues": list(issues),
                    "users": USERS,
                    **faults,
                }
            )
        )
        self.log = tmp_path / "gh.log"

    def run(
        self,
        below,
        measured="85.3",
        floor="86.0",
        commit=SHA,
        floor_commit=None,  # None: the floor was read at the measured commit
        mention="topcoder1",
        actor="topcoder1",
        workdir=".",
        floor_file=".coverage-floor",
        script=None,
    ):
        self.log.write_text("")
        script_file = self.dir / "alert.sh"
        script_file.write_text(alert_script() if script is None else script)
        env = {
            "PATH": self.path,
            "HOME": str(self.dir),
            "FAKE_LOG": str(self.log),
            "FAKE_STORE": str(self.store),
            "GH_TOKEN": "fake",
            "GH_REPO": "o/r",
            "BELOW_FLOOR": below,
            "MEASURED": measured,
            "FLOOR": floor,
            "COMMIT": commit,
            "FLOOR_COMMIT": commit if floor_commit is None else floor_commit,
            "INPUT_WORKDIR": workdir,
            "INPUT_FLOOR_FILE": floor_file,
            "ALERT_MENTION": mention,
            "GITHUB_ACTOR": actor,
            "GITHUB_SHA": PUSHED_SHA,
            "GITHUB_SERVER_URL": "https://github.com",
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_RUN_ID": "4242",
        }
        proc = subprocess.run(
            ["/bin/bash", "--noprofile", "--norc", "-eo", "pipefail", str(script_file)],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        calls = [json.loads(line) for line in self.log.read_text().splitlines() if line]
        return SimpleNamespace(
            rc=proc.returncode, log=proc.stdout + proc.stderr, calls=calls
        )

    @property
    def issues(self):
        return json.loads(self.store.read_text())["issues"]

    def open_issues(self):
        return [i for i in self.issues if i["state"] == "open" and not i["pr"]]


def writes(calls):
    return [c for c in calls if c[:1] != ["api"]]


def test_the_first_run_below_the_floor_opens_one_issue_that_mentions_someone(tmp_path):
    repo = Repo(tmp_path)
    run = repo.run("true")
    assert run.rc == 0, run.log
    (opened,) = repo.open_issues()
    assert opened["title"] == TITLE
    assert opened["labels"] == [LABEL]
    for fact in ("@topcoder1", "85.3%", "86.0%", RUN_URL, SHA, ".coverage-floor"):
        assert fact in opened["body"], (fact, opened["body"])
    assert PUSHED_SHA not in opened["body"], "names a commit the run did not measure"


def test_later_runs_below_the_floor_refresh_the_issue_instead_of_filing_another(
    tmp_path,
):
    repo = Repo(tmp_path)
    assert repo.run("true").rc == 0
    run = repo.run("true", measured="84.9")
    assert run.rc == 0, run.log
    (still_open,) = repo.open_issues()
    assert "84.9%" in still_open["body"], still_open["body"]
    assert [c[:2] for c in writes(run.calls)] == [["issue", "edit"]], run.calls
    assert still_open["comments"] == [], "a refresh edits the text; it must not comment"


def test_recovery_closes_the_issue_and_the_next_drop_opens_a_new_one(tmp_path):
    repo = Repo(tmp_path)
    assert repo.run("true").rc == 0
    recovered = repo.run("false", measured="86.4")
    assert recovered.rc == 0, recovered.log
    assert repo.open_issues() == []
    (closed,) = repo.issues
    (comment,) = closed["comments"]
    for fact in ("86.4%", "86.0%", RUN_URL, SHA):
        assert fact in comment, (fact, comment)
    assert PUSHED_SHA not in comment, "names a commit the run did not measure"
    again = repo.run("true", measured="85.0")
    assert again.rc == 0, again.log
    (reopened,) = repo.open_issues()
    assert reopened["number"] != closed["number"]
    assert "85.0%" in reopened["body"], reopened["body"]


def test_at_or_above_the_floor_with_no_open_alert_changes_nothing(tmp_path):
    repo = Repo(tmp_path, issues=[_issue(5, title="Unrelated", labels=("bug",))])
    run = repo.run("false", measured="90.0")
    assert run.rc == 0, run.log
    assert writes(run.calls) == [], run.calls
    assert repo.issues == [_issue(5, title="Unrelated", labels=("bug",))]


# Open issues that must NOT count as this floor's alert, each a near miss.
NEAR_MISSES = [
    _issue(3, state="closed"),
    _issue(4, title=TITLE + " (old)"),
    _issue(6, title="Coverage on main is below the floor in backend/.coverage-floor"),
    _issue(7, labels=("bug",)),
    _issue(8, pr=True),
]


def test_only_an_open_labelled_issue_with_the_exact_title_counts(tmp_path):
    repo = Repo(tmp_path, issues=NEAR_MISSES, labels=(LABEL, "bug"))
    run = repo.run("true")
    assert run.rc == 0, run.log
    new = [i for i in repo.open_issues() if i["number"] > 8]
    assert [i["title"] for i in new] == [TITLE], run.log
    assert all(i["body"] == "" for i in repo.issues if i["number"] <= 8), repo.issues


def _paged_repo(tmp_path, page_arrays=False):
    # The alert is #1; ten newer labelled issues push it past the first page.
    others = [
        _issue(n, title=f"Coverage on main is below the floor in x{n}")
        for n in range(2, 12)
    ]
    return Repo(
        tmp_path,
        issues=[_issue(1)] + others,
        labels=(LABEL,),
        page_size=4,
        page_arrays=page_arrays,
    )


@pytest.mark.parametrize(
    "page_arrays",
    [False, True],
    ids=["one merged array (gh 2.92.0)", "one array per page (older gh)"],
)
def test_the_listing_reads_every_page(tmp_path, page_arrays):
    repo = _paged_repo(tmp_path, page_arrays=page_arrays)
    run = repo.run("true")
    assert run.rc == 0, run.log
    assert len(repo.issues) == 11, "a duplicate was filed"
    assert "85.3%" in repo.issues[0]["body"], repo.issues[0]


def test_duplicates_refresh_the_oldest_and_recovery_closes_them_all(tmp_path):
    repo = Repo(tmp_path, issues=[_issue(4), _issue(9)], labels=(LABEL,))
    run = repo.run("true")
    assert run.rc == 0, run.log
    assert [c[:3] for c in writes(run.calls)] == [["issue", "edit", "4"]], run.calls
    assert "::warning::" in run.log, run.log
    assert repo.run("false", measured="86.1").rc == 0
    assert repo.open_issues() == []


def test_a_failed_listing_files_nothing(tmp_path):
    repo = Repo(tmp_path, fail_list=True)
    run = repo.run("true")
    assert run.rc != 0, run.log
    assert "::error::" in run.log, run.log
    assert writes(run.calls) == [], run.calls
    assert repo.issues == []


@pytest.mark.parametrize(
    "answer",
    [
        "",  # jq reads no input as an empty list and succeeds
        "null\n",
        '{"message": "Moved Permanently"}\n',
        '[]\n{"message": "Bad credentials"}\n',
    ],
)
def test_a_listing_that_is_not_json_arrays_files_nothing(tmp_path, answer):
    """An answer that exits 0 without a list of issues would read as "no
    alert open" and file a duplicate beside the open one."""
    repo = Repo(tmp_path, issues=[_issue(4)], labels=(LABEL,), list_output=answer)
    run = repo.run("true")
    assert run.rc != 0, run.log
    assert "::error::" in run.log, run.log
    assert writes(run.calls) == [], run.calls
    assert repo.issues == [_issue(4)]


def test_a_failed_create_is_not_retried(tmp_path):
    repo = Repo(tmp_path, fail_create_after_filing=True)
    run = repo.run("true")
    assert run.rc != 0, run.log
    assert [c[:2] for c in run.calls].count(["issue", "create"]) == 1, run.calls
    assert len(repo.issues) == 1


@pytest.mark.parametrize(
    "below, measured, floor, commit, floor_commit",
    [
        ("", "85.3", "86.0", SHA, SHA),  # the enforce job's output never arrived
        ("yes", "85.3", "86.0", SHA, SHA),
        ("true", "", "86.0", SHA, SHA),
        ("true", "85.3%", "86.0", SHA, SHA),
        ("false", "86.4", "n/a", SHA, SHA),
        ("true", "85.3", "86.0", "", SHA),  # the checkout's output never arrived
        ("false", "86.4", "86.0", SHA[:7], SHA),
        ("true", "85.3", "86.0", SHA.upper(), SHA),
        ("true", "85.3", "86.0", SHA, ""),
        ("false", "86.4", "86.0", SHA, SHA[:7]),
        # Coverage cannot pass 100%: a report that says so is broken, and
        # reading it as "above the floor" would close a real alert.
        ("false", "1000.0", "86.0", SHA, SHA),
        ("false", "100.1", "86.0", SHA, SHA),
        ("true", "85.3", "100.5", SHA, SHA),
    ],
)
def test_an_unreadable_value_fails_before_any_call(
    tmp_path, below, measured, floor, commit, floor_commit
):
    repo = Repo(tmp_path, issues=[_issue(4)], labels=(LABEL,))
    run = repo.run(
        below, measured=measured, floor=floor, commit=commit, floor_commit=floor_commit
    )
    assert run.rc != 0, run.log
    assert "::error::" in run.log, run.log
    assert run.calls == [], run.calls


def test_full_coverage_is_read_and_closes_the_alert(tmp_path):
    repo = Repo(tmp_path, issues=[_issue(4)], labels=(LABEL,))
    run = repo.run("false", measured="100.0", floor="100.0")
    assert run.rc == 0, run.log
    assert repo.open_issues() == [], repo.issues


def test_a_failing_tr_cannot_drop_the_mentions(tmp_path):
    """Codex round 5's probe: with the mentions split by `tr` inside a
    process substitution, a failing `tr` went unnoticed under
    `set -euo pipefail`, and the issue was opened with no mentions and a
    warning that blamed an app pusher."""
    repo = Repo(tmp_path, broken_commands=("tr",))
    run = repo.run("true", mention="alice, bob")
    assert run.rc == 0, run.log
    (opened,) = repo.open_issues()
    assert opened["body"].endswith("cc @alice @bob"), opened["body"]
    assert "::warning::" not in run.log, run.log


@pytest.mark.parametrize(
    "below, issues",
    [
        ("true", []),  # would open a false alert
        ("true", [_issue(4)]),  # would rewrite it with a false comparison
        ("false", [_issue(4)]),  # would close a real alert
    ],
)
def test_coverage_and_floor_from_different_commits_change_nothing(
    tmp_path, below, issues
):
    """Coverage handed over as a caller's artifact was measured on the
    pushed commit, while the floor was read where this job checked out:
    main's tip, which a later push can have moved. Comparing the two would
    compare different commits, so the run leaves the issue alone; the
    mentions are still checked, as on every run."""
    repo = Repo(tmp_path, issues=issues, labels=(LABEL,))
    run = repo.run(below, commit=PUSHED_SHA, floor_commit=SHA)
    assert run.rc == 0, run.log
    assert "::notice::" in run.log, run.log
    assert run.calls == [["api", "users/topcoder1", "--jq", ".type"]], run.calls
    assert repo.issues == issues


def lookups(calls):
    return [c[1] for c in calls if c[:1] == ["api"] and c[1].startswith("users/")]


@pytest.mark.parametrize(
    "mention, actor, present, absent, looked_up",
    [
        ("", "octo-pusher", ["@octo-pusher"], [], []),
        (
            "alice, @bob",  # GitHub matches logins in any case ("Bob")
            "octo-pusher",
            ["@alice", "@bob"],
            ["@octo-pusher", "@@"],
            ["users/alice", "users/bob"],
        ),
        ("", "dependabot[bot]", [], ["@dependabot"], []),
        # An Enterprise Managed User's login carries an underscore.
        ("", "jdoe_acme", ["@jdoe_acme"], [], []),
        # Blank names nobody, so the pusher is mentioned.
        (" , \t", "octo-pusher", ["@octo-pusher"], [], []),
    ],
)
def test_the_issue_mentions_the_named_logins_or_else_the_pusher(
    tmp_path, mention, actor, present, absent, looked_up
):
    """Each name in alert_mention is looked up; the pusher, an account
    GitHub itself names, is not."""
    repo = Repo(tmp_path)
    run = repo.run("true", mention=mention, actor=actor)
    assert run.rc == 0, run.log
    (opened,) = repo.open_issues()
    for login in present:
        assert login in opened["body"], (login, opened["body"])
    for text in absent:
        assert text not in opened["body"], (text, opened["body"])
    assert ("::warning::" in run.log) is (not present), run.log
    assert lookups(run.calls) == looked_up, run.calls


@pytest.mark.parametrize("below", ["true", "false"])
@pytest.mark.parametrize(
    "mention",
    [
        "alice, alcie",  # a typo: no such user, so its mention notifies nobody
        "alice-",  # GitHub allows no login that ends in a hyphen
        "octo-org",  # an organization: a mention notifies nobody
    ],
)
def test_a_mention_that_is_not_a_github_user_fails_before_any_listing(
    tmp_path, below, mention
):
    """Checked on every run, so a misspelt alert_mention turns the first
    main run after opting in red, rather than leaving the alert to notify
    nobody when main finally drops."""
    repo = Repo(tmp_path, issues=[_issue(4)], labels=(LABEL,))
    run = repo.run(below, mention=mention)
    assert run.rc != 0, run.log
    assert "::error::" in run.log, run.log
    assert run.calls and lookups(run.calls) == [c[1] for c in run.calls], run.calls
    assert repo.issues == [_issue(4)]


@pytest.mark.parametrize("below", ["true", "false"])
@pytest.mark.parametrize(
    "mention",
    [
        "topcoder1 not-a-login!",
        # Not offered: whether an issue a workflow opens notifies a team is
        # unverified, and a mention that may notify nobody must not pass.
        "whois-api-llc/devs",
        # Named on purpose, an app is refused: its mention notifies nobody.
        # Only a pusher that is an app is skipped.
        "topcoder1, dependabot[bot]",
        "topcoder1 @",  # a bare @ names nobody
    ],
)
def test_an_invalid_mention_fails_every_run_before_any_call(tmp_path, below, mention):
    """Checked on every run, so a bad alert_mention turns the first main run
    after opting in red, not the run that finally finds main below."""
    repo = Repo(tmp_path)
    run = repo.run(below, mention=mention)
    assert run.rc != 0, run.log
    assert "::error::" in run.log, run.log
    assert run.calls == [], run.calls


def test_the_title_names_the_floor_file(tmp_path):
    repo = Repo(tmp_path)
    run = repo.run("true", workdir="backend", floor_file=".coverage-floor")
    assert run.rc == 0, run.log
    (opened,) = repo.open_issues()
    assert (
        opened["title"]
        == "Coverage on main is below the floor in backend/.coverage-floor"
    )


# The title before the floor path; GitHub refuses a title over 256 characters.
TITLE_PREFIX = "Coverage on main is below the floor in "
TITLE_LIMIT = 256


def test_a_title_at_the_limit_is_used(tmp_path):
    floor_file = "x" * (TITLE_LIMIT - len(TITLE_PREFIX))
    repo = Repo(tmp_path)
    run = repo.run("true", floor_file=floor_file)
    assert run.rc == 0, run.log
    (opened,) = repo.open_issues()
    assert opened["title"] == TITLE_PREFIX + floor_file
    assert len(opened["title"]) == TITLE_LIMIT


@pytest.mark.parametrize("below", ["true", "false"])
@pytest.mark.parametrize(
    "floor_file",
    [
        "x" * (TITLE_LIMIT - len(TITLE_PREFIX) + 1),  # one past GitHub's limit
        "cov|floor",  # splits the issue's table cell
        "cov`floor",  # ends the code span around the path early
        "cov\nfloor",  # a control character: splits the title
    ],
)
def test_a_floor_path_the_issue_cannot_carry_fails_before_any_call(
    tmp_path, below, floor_file
):
    """Checked on every run, so such a path turns the first main run after
    opting in red, not the run that finally needs to open the issue."""
    repo = Repo(tmp_path, issues=[_issue(4)], labels=(LABEL,))
    run = repo.run(below, floor_file=floor_file)
    assert run.rc != 0, run.log
    assert "::error::" in run.log, run.log
    assert run.calls == [], run.calls


# --- negative controls -------------------------------------------------------


def _near_miss_creates(tmp_path, script):
    repo = Repo(tmp_path, issues=NEAR_MISSES, labels=(LABEL, "bug"))
    run = repo.run("true", script=script)
    return run.rc == 0 and [
        i["title"] for i in repo.open_issues() if i["number"] > 8
    ] == [TITLE]


def _paged_alert_refreshed(tmp_path, script, page_arrays=False):
    repo = _paged_repo(tmp_path, page_arrays=page_arrays)
    run = repo.run("true", script=script)
    return run.rc == 0 and len(repo.issues) == 11


def _paged_alert_refreshed_from_page_arrays(tmp_path, script):
    return _paged_alert_refreshed(tmp_path, script, page_arrays=True)


def _cycle_reopens(tmp_path, script):
    repo = Repo(tmp_path)
    for below in ("true", "false", "true"):
        if repo.run(below, script=script).rc != 0:
            return False
    return len(repo.open_issues()) == 1


def _single_create_on_failure(tmp_path, script):
    repo = Repo(tmp_path, fail_create_after_filing=True)
    repo.run("true", script=script)
    return len(repo.issues) == 1


CREATE = 'gh issue create --title "$TITLE" --body "$BODY" --label "$LABEL"'

MUTANTS = [
    # A substring match takes a near-miss title for the alert.
    (".title == $title", "(.title | startswith($title))", _near_miss_creates),
    # PRs come back from the issues endpoint too.
    (".pull_request == null and ", "", _near_miss_creates),
    # A closed alert is history, not the open one.
    ("state=open", "state=all", _near_miss_creates),
    # One page of the listing misses an older alert.
    ("gh api --paginate ", "gh api ", _paged_alert_refreshed),
    # So does a parser that reads only the first of the pages' arrays.
    (
        """jq -r --arg title "$TITLE" '.[]""",
        """jq -r -n --arg title "$TITLE" 'input | .[]""",
        _paged_alert_refreshed_from_page_arrays,
    ),
    # The label already exists from the previous alert.
    (" --force", "", _cycle_reopens),
    # `create || create` files twice when gh fails after filing.
    (CREATE, f"{CREATE} || {CREATE}", _single_create_on_failure),
]


@pytest.mark.parametrize(
    "old, new, holds", MUTANTS, ids=[m[1] or m[0] for m in MUTANTS]
)
def test_the_harness_catches_each_script_regression(tmp_path, old, new, holds):
    script = alert_script()
    assert old in script, f"re-point this control: {old!r} is not in the step"
    assert holds(tmp_path / "shipped", script), "the shipped step fails its own case"
    assert not holds(tmp_path / "mutant", script.replace(old, new)), (
        f"replacing {old!r} with {new!r} went unnoticed"
    )
