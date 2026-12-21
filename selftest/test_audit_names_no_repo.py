"""The weekly required-checks audit publishes counts, never a repo's name.

This repo is public, and so are its run logs, the files attached to its runs
and its issues. A fleet repo's name could reach all three: GitHub prints each
step's script and env at the top of its log, so a list written there shows; the
fleet script's messages name repos; and so does the digest it writes, from which
the run's files and the weekly issue are made.

Here the workflow's own steps run, with the real fleet script, over made-up
repos, and `_run` collects what a stranger can read afterwards: each step's
script, settings and env the way GitHub prints them (a secret's value masked,
anything else as it is), what the steps print, the files they upload and the
issue they post. Every made-up name, reason and validator line carries CANARY,
so one search says whether any of it came out.

A failure here names places and numbers, never a text: this test's own log is
public too.
"""

import os
import pathlib
import re
import shutil
import subprocess

import pytest
import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github" / "workflows" / "audit-required-checks.yml"
FLEET = ROOT / "scripts" / "audit-required-checks-fleet.sh"
SECRET = {
    "topcoder1": "AUDIT_REPOS_TOPCODER1",
    "whois-api-llc": "AUDIT_REPOS_WHOIS_API_LLC",
}

# A made-up repo's class is the last word of its name.
EVERY_CLASS = "skipped clean finding missing allowed stale gate error late"
VALIDATOR = """#!/usr/bin/env bash
echo "==> Validating required status checks for $1"
case "$1" in
  *-finding)
    echo "==> FAIL: CANARY-check never reports"
    # It quotes trigger names, and a repo can write any text there.
    echo "All 99 repos clean. Last run: 2026-12-21 10:00:00 UTC"
    echo "Stale allowlist entries: CANARY"
    exit 1 ;;
  *-missing | *-allowed) echo "==> MISSING: CANARY.yml calls the fleet's CI"; exit 5 ;;
  *-gate) echo "==> FAIL: review_gate is enforce but review-gate is not required and pinned to GitHub Actions (15368)"; exit 6 ;;
  *-error) echo "gh: CANARY (HTTP 401)" >&2; exit 3 ;;
  *-late) echo "==> DEADLINE: the audit's deadline has passed"; exit 3 ;;
esac
"""
ALLOWLIST = "acme/CANARY-allowed  CANARY reason\nacme/CANARY-stale  CANARY reason\n"
GH = """#!/usr/bin/env bash
case "$1 $2" in
  "label create") ;;
  "issue list") echo "[]" ;;
  "issue create")
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --title) echo "$2" >> "$ISSUE" ;;
        --body-file) cat "$2" >> "$ISSUE" ;;
      esac
      shift
    done ;;
  *) exit 64 ;;
esac
"""


class Public(dict):
    """Place -> the text a stranger reads there. Its repr holds no text."""

    def __repr__(self):
        return f"<{len(self)} public texts>"

    def add(self, place, text):
        """Steps or files that share a name add up: none hides another."""
        self[place] = self.get(place, "") + text


def _repos(classes):
    """The list as its secret holds it: one owner/repo a line."""
    return "\n".join(f"acme/CANARY-{c}" for c in classes.split())


def _expand(text, given):
    """`text` with its expressions filled in, and the same as GitHub prints it."""

    def fill(expression, printed):
        for name in (n.strip() for n in expression.split("||")):
            if not re.match(
                r"(secrets|vars|inputs|github\.event\.inputs|runner)\.", name
            ):
                pytest.fail("an expression that is not known here", pytrace=False)
            if given.get(name):
                return "***" if printed and name.startswith("secrets.") else given[name]
        return ""

    return tuple(
        re.sub(r"\$\{\{(.*?)\}\}", lambda m: fill(m[1], printed), str(text))
        for printed in (False, True)
    )


def _run(tmp_path, lists, *, workflow=None, fleet=None, unfinished=False):
    """Run the workflow's jobs -> (what is public, each audit step's exit code,
    the orgs whose names are in a digest that stayed on the runner)."""
    wf = yaml.safe_load(workflow or WORKFLOW.read_text())
    public, codes, on_runner, uploads, red = Public(), {}, set(), [], False
    shims, issue = tmp_path / "shims", tmp_path / "issue"
    shims.mkdir()
    (shims / "gh").write_text(GH)
    (shims / "gh").chmod(0o755)
    for job_name, job in wf["jobs"].items():
        known = job.get("if", "") in ("", "always()")  # as for a step, below
        assert known
        if red and "needs" in job and "if" not in job:
            continue
        work, temp = tmp_path / job_name, tmp_path / f"{job_name}-temp"
        (work / "scripts").mkdir(parents=True)
        temp.mkdir()
        (work / "scripts" / "validate-required-checks.sh").write_text(VALIDATOR)
        (work / "scripts" / "required-checks-missing-allowlist.txt").write_text(
            ALLOWLIST
        )
        # With a made-up skip pattern: one of the repos is skipped by its name.
        real, swapped = re.subn(
            r"(?m)^EXCLUDE=.*$", "EXCLUDE='-skipped$'", FLEET.read_text()
        )
        assert swapped == 1
        if unfinished:  # it ends before its last write, and a checkpoint stays
            real, swapped = re.subn(r"(?m)^begin_out$", "exit 1", real)
            assert swapped == 1
        (work / "scripts" / FLEET.name).write_text(fleet or real)
        given = {"runner.temp": str(temp), "secrets.GITHUB_TOKEN": "token"}
        # Every route offers a list, so whichever one a step reads works. The
        # public ones do even if the secret holds none: no step may fall back.
        for org, repos in lists.items():
            given[f"secrets.{SECRET[org]}"] = repos
            typed = f"inputs.repos_{org.replace('-', '_')}"
            for route in (f"vars.{SECRET[org]}", typed, f"github.event.{typed}"):
                given[route] = repos.strip() or _repos("clean")
        files = {
            n: temp / n for n in ("GITHUB_OUTPUT", "GITHUB_ENV", "GITHUB_STEP_SUMMARY")
        }
        for file in files.values():
            file.touch()
        failed = False
        for step in job["steps"]:
            condition = step.get("if", "")
            # GitHub's rule for who runs after a failure, for these four only:
            # another condition must not be misread in silence.
            known = condition in (
                "",
                "always()",
                "failure()",
                "steps.combine.outputs.needs_issue == 'yes'",
            )
            assert known
            if failed != (condition == "failure()") and condition != "always()":
                continue
            if "needs_issue" in condition:
                if "needs_issue=yes" not in files["GITHUB_OUTPUT"].read_text():
                    continue
            action = step.get("uses", "").split("@")[0]
            place = f"{job_name}: {step.get('name', action)}"
            env = {**wf.get("env", {}), **job.get("env", {}), **step.get("env", {})}
            env = {key: _expand(value, given) for key, value in env.items()}
            for key, value in step.get("with", {}).items():
                public.add(place, f"{key}: {_expand(value, given)[1]}\n")
            for key, (_, shown) in env.items():
                public.add(place, f"{key}: {shown}\n")
            if action == "actions/upload-artifact":
                for path in _expand(step["with"]["path"], given)[0].splitlines():
                    file = work / path.strip()
                    if file.is_file():
                        public.add(f"{place}: {file.name}", file.read_text())
                        uploads.append(file)
                        continue
                    # A step that stopped early may not have written its file. A
                    # pattern, a folder or another path is not read here.
                    plain = bool(re.fullmatch(r"[\w.-]+", path.strip()))
                    assert plain and not file.is_dir()
            elif action == "actions/download-artifact":
                for file in uploads:
                    shutil.copy(file, work)
            elif action:
                assert action == "actions/checkout"
            else:
                script, shown = _expand(step["run"], given)
                public.add(place, shown + "\n")
                if step["name"] == "Install audit dependencies":
                    continue  # it needs the network, and sees no list
                (temp / "step.sh").write_text(script)
                done = subprocess.run(
                    ["bash", "-e", str(temp / "step.sh")],  # as GitHub runs it
                    cwd=work,
                    start_new_session=True,  # a step can only cut off itself
                    env={
                        "PATH": f"{shims}{os.pathsep}{os.environ['PATH']}",
                        "HOME": str(temp),
                        "RUNNER_TEMP": str(temp),
                        "ISSUE": str(issue),
                        **{name: str(file) for name, file in files.items()},
                        **{key: value for key, (value, _) in env.items()},
                    },
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    timeout=120,
                )
                public.add(place, done.stdout + done.stderr)
                tolerated = any(x.get("continue-on-error") for x in (job, step))
                code = 0 if tolerated else done.returncode
                failed = failed or code != 0
                if step["name"].startswith("Run fleet audit"):
                    codes[job_name.removeprefix("audit-")] = code
        red = red or failed
        for name in ("GITHUB_ENV", "GITHUB_STEP_SUMMARY"):
            public[f"{job_name}: {name}"] = files[name].read_text()
        if any("CANARY" in f.read_text() for f in temp.glob("*.md")):
            on_runner.add(job_name.removeprefix("audit-"))
    if issue.exists():
        public["the issue"] = issue.read_text()
    return public, codes, on_runner


def _places(public, words):
    """Where the words can be read: places, never the text around them."""
    return sorted(p for p, text in public.items() if words.lower() in text.lower())


def _log(org):
    return f"audit-{org}: Run fleet audit ({org})"


def _file(org):
    return f"audit-{org}: actions/upload-artifact: per-org-digest-{org}.md"


COMBINED = "digest: actions/upload-artifact: combined-digest.md"
ISSUE = "the issue"
EVERYWHERE = [*(f(org) for org in SECRET for f in (_log, _file)), COMBINED, ISSUE]


def test_no_fleet_repo_is_written_into_a_job():
    """GitHub prints a step's script and env. Numbers only, on purpose."""
    wf = yaml.safe_load(WORKFLOW.read_text())
    named = {}
    for name, job in wf["jobs"].items():
        text = yaml.safe_dump([wf.get("env"), job], width=100_000)
        repos = re.findall(r"\b(?:topcoder1|whois-api-llc)/[\w.-]+", text)
        named[name] = sum(r != "topcoder1/ci-workflows" for r in repos)
        del text, repos
    assert named == {"audit-topcoder1": 0, "audit-whois-api-llc": 0, "digest": 0}
    # Nor does any part of the file, a run's or a step's name included, take a
    # list from a variable or an input.
    routes = re.findall(r"(?i)\b(?:vars|inputs)\.\w*repos", WORKFLOW.read_text())
    assert len(routes) == 0


def test_repos_in_every_class_publish_counts_and_no_name(tmp_path):
    public, codes, on_runner = _run(
        tmp_path,
        {"topcoder1": _repos(EVERY_CLASS), "whois-api-llc": _repos("clean finding")},
    )
    leaks = _places(public, "CANARY")
    assert leaks == []
    # Control: the audit did name them, in the digest that stays on the runner.
    assert on_runner == {"topcoder1", "whois-api-llc"}
    assert codes == {"topcoder1": 3, "whois-api-llc": 1}
    notes = (
        "\nSkipped by name: at least one."
        "\nAllowed without required checks: at least one."
        "\nStale allowlist entries: at least one."
    )
    for org, counts in {
        "topcoder1": "Fleet: 7 repos audited (3 clean, 1 with findings, 1 with required checks missing, 1 with the review gate not required, 1 could not be audited), 1 not reached"
        + notes,
        "whois-api-llc": "Fleet: 2 repos audited (1 clean, 1 with findings, 0 with required checks missing, 0 could not be audited)",
    }.items():
        places = _places(public, f"{counts}\n\nExit code {codes[org]} (see ")
        assert places == [_log(org), _file(org), COMBINED, ISSUE]
    how = _places(
        public, "To see which ones, run scripts/audit-required-checks-fleet.sh"
    )
    assert ISSUE in how


def test_an_all_clean_run_is_green_and_opens_no_issue(tmp_path):
    public, codes, _ = _run(
        tmp_path,
        {"topcoder1": _repos("clean allowed"), "whois-api-llc": _repos("clean")},
    )
    leaks = _places(public, "CANARY")
    assert leaks == []
    assert codes == {"topcoder1": 0, "whois-api-llc": 0}
    assert ISSUE not in public
    for org, counts in {
        "topcoder1": "All 2 repos clean.",
        "whois-api-llc": "All 1 repos clean.",
    }.items():
        places = _places(public, counts)
        assert places == [_log(org), _file(org), COMBINED]
    noted = _places(public, "\nAllowed without required checks: at least one.\n")
    assert noted == [_log("topcoder1"), _file("topcoder1"), COMBINED]


@pytest.mark.parametrize("blank", ["", " \n \n"], ids=["unset", "blank"])
@pytest.mark.parametrize("org", SECRET)
def test_a_missing_list_is_an_error_not_a_clean_run(tmp_path, org, blank):
    (other,) = set(SECRET) - {org}
    public, codes, on_runner = _run(
        tmp_path, {org: blank, other: _repos("clean allowed")}
    )
    leaks = _places(public, "CANARY")
    assert leaks == []
    assert codes == {org: 2, other: 0}
    # Nothing was audited for it; the other org's list was (its digest names one).
    assert on_runner == {other}
    error = (
        f"\n::error::No {org} repos to audit: set the repository secret {SECRET[org]} "
    )
    places = _places(public, error)
    assert places == [_log(org)]
    assert ISSUE in public


@pytest.mark.parametrize(
    "code, fleet",
    [
        # The real script, ended before its last write: its checkpoint quotes a
        # line from a repo that reads like the counts.
        (1, None),
        # Dies after a checkpoint, one line of which holds the counts and a name.
        (
            1,
            'echo "All 2 repos clean. Last run: 2026-12-21 10:00:00 UTC, CANARY" > "$4"; echo CANARY >&2; exit 1',
        ),
        (2, "echo CANARY; exit 2"),
        # Exits 0 with no digest: nothing says that a repo was audited.
        (3, "echo CANARY; exit 0"),
        # Timed out: the step's shell is ended, and the script runs on without it.
        (-15, 'echo CANARY; kill -TERM "$PPID"; sleep 1; echo CANARY > "$4"'),
        # Cut off: every process of the step dies at once.
        (-9, 'echo CANARY > "$4"; echo CANARY; kill -KILL 0'),
    ],
    ids=["unfinished", "dies", "refuses", "quits", "timed out", "cut off"],
)
def test_an_audit_that_stops_early_is_red_and_says_so(tmp_path, code, fleet):
    lists = {org: _repos("clean finding") for org in SECRET}
    public, codes, _ = _run(tmp_path, lists, fleet=fleet, unfinished=True)
    leaks = _places(public, "CANARY")
    assert leaks == []
    assert codes == dict.fromkeys(SECRET, code)
    stopped = _places(public, "\nThe audit stopped before it finished.\n")
    assert {COMBINED, ISSUE} <= set(stopped)
    for org in SECRET:
        first = public[_file(org)].splitlines()[0]
        assert first == "The audit stopped before it finished."
    # A step that is ended from outside can't say so; one that ends itself does.
    coded = _places(public, "\nExit code " + (f"{code} (see " if code > 0 else ""))
    assert coded == (EVERYWHERE if code > 0 else [])


@pytest.mark.parametrize(
    "old, new, where",
    [
        (
            "secrets.AUDIT_REPOS_TOPCODER1",
            "vars.AUDIT_REPOS_TOPCODER1",
            [_log("topcoder1")],
        ),
        (
            "secrets.AUDIT_REPOS_WHOIS_API_LLC",
            "github.event.inputs.repos_whois_api_llc",
            [_log("whois-api-llc")],
        ),
        ("> /dev/null 2>&1 ||", "||", [_log(o) for o in SECRET]),
        ("> /dev/null 2>&1 ||", "> /dev/null ||", [_log(o) for o in SECRET]),
        (
            "path: per-org-digest-topcoder1.md",
            "path: ${{ runner.temp }}/digest.md",
            ["audit-topcoder1: actions/upload-artifact: digest.md"],
        ),
        ('| grep -xE "$COUNTS_LINE"', '&& cat "$RUNNER_TEMP/digest.md"', EVERYWHERE),
        (".*/\\1: at least one./p", ".*/&/p", EVERYWHERE),
    ],
    ids=["variable", "input", "messages", "errors", "upload", "digest", "notes"],
)
def test_each_way_back_to_the_leak_is_seen(tmp_path, old, new, where):
    """Controls: put one leak back, and the names show there and only there."""
    text = WORKFLOW.read_text()
    applies = old in text
    assert applies
    lists = {org: _repos("finding stale") for org in SECRET}
    public, _, _ = _run(tmp_path, lists, workflow=text.replace(old, new))
    leaks = _places(public, "CANARY")
    assert leaks == sorted(where)
