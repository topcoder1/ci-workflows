"""No text from a pull request runs as a workflow command in the workflows that
are not review workflows either: the two automerge gates, lint, the Prettier
auto-fix, the regression convention and the OpenAPI types drift check.

selftest/test_review_lanes_log_commands.py has the background, the runner's
reading of a log (`obeyed`) and the rule every file here keeps too: a command is
put together from two pieces, never written whole, and a failed test shows the
commands it found, never the log.

Each case runs a step as shipped on hostile text and checks which commands the
runner would obey: the step's own, and nothing else. Its negative control takes
the step's filter out and the same text is obeyed. What a filter can't reach is
an action's own log, so the last section pins where actions run.
"""

import base64
import copy
import json
import os
import shutil
import subprocess
import sys

import pytest
import yaml

from selftest import test_safe_paths_standing_arm_revoke as safe_paths
from selftest.test_review_lanes_log_commands import (
    EXPRESSION,
    HASHES,
    HAS_MAPFILE,
    HOSTILE_LINES,
    MARK,
    ROOT,
    WORKFLOWS,
    actions_used,
    command,
    executable,
    legacy,
    names,
    obeyed,
    run_step,
)
from selftest.test_review_lanes_submodule_ignore import git

# The one filter these workflows print untrusted text through.
FILTER = r"tr '\r' '\n' | LC_ALL=C sed -e 's/##\[/#?[/g' -e 's/^/    | /'"
MASK = command("add-mask", MARK)
OLD_MASK = legacy("add-mask", MARK)
HOSTILE = "".join(f"{line}\n" for line in HOSTILE_LINES)

needs_mapfile = pytest.mark.skipif(
    HAS_MAPFILE.returncode != 0, reason="bash here has no mapfile"
)

EVENT = {
    "github.event_name": "pull_request",
    "github.token": "fixture",
    "github.repository": "o/r",
    "github.event.repository.default_branch": "main",
    "github.event.label.name": "",
    "github.event.action": "synchronize",
    "github.event.sender.type": "User",
    "github.event.pull_request.number": "7",
    "github.event.pull_request.html_url": "https://example.test/pull/7",
    "github.event.pull_request.created_at": "",
    "github.event.pull_request.base.ref": "main",
    "github.event.pull_request.base.sha": "b" * 40,
    "github.event.pull_request.head.ref": "feature",
    "github.event.pull_request.head.sha": "a" * 40,
    "github.event.pull_request.head.repo.full_name": "o/r",
    "github.event.pull_request.user.login": "octo-human",
}


def without_the_filter(script):
    assert FILTER in script, "the step prints nothing through the filter"
    return script.replace(FILTER, "cat")


def as_shipped(script):
    return script


class Lane:
    """Runs one step of a workflow in `cwd`, with stub commands on PATH."""

    def __init__(self, tmp_path, edit):
        self.tmp = tmp_path
        self.edit = edit
        self.cwd = tmp_path / "work"
        self.cwd.mkdir()
        self.output = tmp_path / "output"
        self.output.touch()
        self.environment = {
            "PATH": f"{tmp_path / 'bin'}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(tmp_path),
            "RUNNER_TEMP": str(tmp_path),
            "GITHUB_OUTPUT": str(self.output),
            "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"),
            "GITHUB_REPOSITORY": "o/r",
        }

    def stub(self, name, text):
        return executable(self.tmp / "bin" / name, "#!/usr/bin/env bash\n" + text)

    def printer(self, name, status, text=HOSTILE):
        """A stub command that prints `text`, half to stderr, and exits so."""
        said = self.tmp / f"{name}.txt"
        said.write_text(text, newline="")
        return self.stub(name, f"cat {said}\ncat {said} >&2\nexit {status}\n")

    def file(self, path, text="x\n"):
        target = self.cwd / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, newline="")
        return target

    def run(self, workflow, job, name, **values):
        document = yaml.safe_load((WORKFLOWS / workflow).read_text())
        (step,) = [s for s in document["jobs"][job]["steps"] if s.get("name") == name]
        known = {**EVENT, **values.pop("values", {})}
        script = self.edit(step["run"]).replace("/tmp/", f"{self.tmp}/tmp-")
        script = EXPRESSION.sub(lambda m: known[m.group(1)], script)
        return run_step(step, self.cwd, known, {**self.environment, **values}, script)


# ---------------------------------------------------------------------------
# safe-paths-automerge.yml: the changed names, on each path that prints them.
# Run through the job harness of test_safe_paths_standing_arm_revoke.py, which
# answers the step's reads the way GitHub does.

LABEL = "auto-merge-approved"


def classify(**pr):
    def case(tmp_path, edit):
        steps = copy.deepcopy(safe_paths.STEPS)
        (step,) = [s for s in steps if s.get("id") == "classify"]
        step["run"] = edit(step["run"])
        shipped, safe_paths.STEPS = safe_paths.STEPS, steps
        try:
            job = safe_paths.run_job(safe_paths.Stub(tmp_path), safe_paths.PR(**pr))
        finally:
            safe_paths.STEPS = shipped
        assert job.arms == 0 or pr["labels"] == (LABEL,)
        return int(job.outcome("classify") != "success"), job.logs["classify"].encode()

    return case


# ---------------------------------------------------------------------------
# claude-author-automerge.yml.

# The timer's last sign of life, empty where the caller has set up no timer. The
# step then waits out the quiet period itself.
NO_RECHECK_TIMER = (
    "github.event_name == 'pull_request'"
    " && github.event.pull_request.base.ref == 'main'"
    " && github.event.pull_request.head.repo.full_name == github.repository"
    " && vars.AUTOMERGE_RECHECK_HEARTBEAT || ''"
)


def risk(tmp_path, edit):
    lane = Lane(tmp_path, edit)
    listing = tmp_path / "files"
    listing.write_text(f"{MASK}/auth/a.py\nsrc/auth/{OLD_MASK}.py\n")
    lane.stub(
        "gh",
        'case "$*" in *previous_filename*) ;; *.head.sha*) printf "%040d\\n" 1 ;; '
        f"*) cat {listing} ;; esac\n",
    )
    values = {"inputs.risk_main_go": "true", "inputs.risk_bypass_label": LABEL}
    result = lane.run(
        "claude-author-automerge.yml",
        "automerge",
        "Check risk-tier paths",
        values=values,
    )
    assert "risky=1" in lane.output.read_text().splitlines()
    return result


def findings(detector_status):
    """The detector's report quotes review comments, paths and PR titles."""

    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        report = tmp_path / "report"
        report.write_text(HOSTILE, newline="")
        detector = tmp_path / "detector"
        detector.write_text(f"cat {report}\nexit {detector_status}\n")
        answer = tmp_path / "answer.json"
        commits = [
            {
                "parents": [{"sha": "x"}],
                "commit": {"committer": {"date": "2020-01-01T00:00:00Z"}},
            }
        ]
        # GNU date reads the anchor; BSD date needs this one spelled out.
        lane.stub(
            "date",
            'if [ "$2" = -d ]; then echo 1577836800; else exec /bin/date "$@"; fi\n',
        )
        lane.stub(
            "gh",
            f"""case "$*" in
  *pulls/*/commits*) echo '{json.dumps(commits)}' ;;
  *contents/*unaddressed-findings.sh*) cat {answer} ;;
  *--jq*issues/*/comments*|*issues/*/comments*--jq*) ;;
  *pulls/*/comments*|*issues/*/comments*|*issues/*/timeline*) echo '[]' ;;
  "pr view"*) echo OFF ;;
esac
""",
        )
        source = b"#!/usr/bin/env bash\n" + detector.read_bytes()
        content = base64.b64encode(source).decode()
        answer.write_text(
            json.dumps({"encoding": "base64", "size": len(source), "content": content})
        )
        values = {
            "inputs.findings_quiet_minutes": "20",
            "inputs.review_check_names": "",
            NO_RECHECK_TIMER: "",
            "github.event.pull_request.updated_at": "",
        }
        return lane.run(
            "claude-author-automerge.yml",
            "automerge",
            "Quiet period + unaddressed findings",
            values=values,
        )

    return case


# ---------------------------------------------------------------------------
# lint.yml and prettier-autofix.yml.

NAMES = [f"{MASK}.md", f"docs/{OLD_MASK}.md"]
GATES = ("safe-paths-automerge.yml", "claude-author-automerge.yml")
CHECKS = ("regression-convention.yml", "coverage-floor.yml", "openapi-types-drift.yml")
PRETTIER = {
    "lint.yml": ("prettier", "prettier --check"),
    "prettier-autofix.yml": ("autofix", "prettier --write"),
}


def targets(workflow, linked=False):
    """The changed files Prettier will read, or the symlinks it won't."""

    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        for name in NAMES:
            path = lane.file(name)
            if linked:
                path.unlink()
                path.symlink_to("elsewhere")
        (tmp_path / "changed").write_text("".join(f"{n}\n" for n in NAMES))
        lane.stub("gh", f"cat {tmp_path / 'changed'}\n")
        values = {
            "inputs.changed_only": "true",
            "inputs.prettier_changed_only": "true",
            "inputs.markdown_glob || '**/*.{md,yml,yaml,json}'": "**/*.{md,yml}",
        }
        result = lane.run(
            workflow, PRETTIER[workflow][0], "Resolve prettier targets", values=values
        )
        mode = "mode=none" if linked else "mode=files"
        assert mode in lane.output.read_text().splitlines()
        return result

    return case


def prettier(workflow, mode, status):
    """Prettier names each file, and quotes the source it can't parse."""

    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        values = {
            "steps.targets.outputs.mode": mode,
            "steps.targets.outputs.files": "\n".join(NAMES),
            "inputs.markdown_glob || '**/*.{md,yml,yaml,json}'": "**/*.md",
            "steps.baseconfig.outputs.config_file": "config.json",
            "steps.ptool.outputs.prettier_bin": str(lane.printer("prettier", status)),
        }
        return lane.run(workflow, *PRETTIER[workflow], values=values)

    return case


def actionlint(shellcheck):
    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        values = {
            "steps.get_actionlint.outputs.executable": str(lane.printer("linter", 1)),
            "format('{0}', inputs.run_shellcheck)": shellcheck,
        }
        return lane.run("lint.yml", "actionlint", "Run actionlint", values=values)

    return case


def shellcheck(tmp_path, edit):
    lane = Lane(tmp_path, edit)
    lane.printer("shellcheck", 1)
    # `find .` puts `./` in front of a name.
    lane.file(f"{OLD_MASK}.sh")
    values = {
        "inputs.shellcheck_severity || 'error'": "error",
        "inputs.shellcheck_paths || '.'": ".",
    }
    return lane.run("lint.yml", "shellcheck", "Run shellcheck", values=values)


def ruff(check, form):
    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        lane.printer("pipx", 1)
        lane.file("ruff.toml", '[lint]\nselect = ["F"]\n')
        document = yaml.safe_load((WORKFLOWS / "lint.yml").read_text())
        (step,) = [
            s for s in document["jobs"]["ruff"]["steps"] if s.get("name") == "Run ruff"
        ]
        values = {
            EXPRESSION.fullmatch(step["env"][name]).group(1): value
            for name, value in {
                "RUFF_PATHS": "",
                "RUFF_VERSION": "0.15.10",
                "RUN_CHECK": check,
                "RUN_FORMAT": form,
            }.items()
        }
        return lane.run("lint.yml", "ruff", "Run ruff", values=values)

    return case


def draft_gate_crash(tmp_path, edit):
    """A workflow file the checker can't read, named in Python's traceback."""
    lane = Lane(tmp_path, edit)
    checker = ROOT / "selftest" / "check_draft_gate_triggers.py"
    lane.file("selftest/check_draft_gate_triggers.py", checker.read_text())
    lane.file(".github/workflows/a.yml").unlink()
    (lane.cwd / ".github" / "workflows" / f"{OLD_MASK}.yml").symlink_to("nowhere")
    return lane.run(
        "lint.yml",
        "draft-gate-triggers",
        "Check draft-gate triggers",
        values={"github.repository == 'topcoder1/ci-workflows'": "true"},
    )


HOSTILE_ATTRIBUTES = f"* {MASK}\n* text {OLD_MASK}\n"


def autofix_push(refused=False):
    """git names the files it commits, and quotes the PR's .gitattributes."""

    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        origin = tmp_path / "origin.git"
        git(tmp_path, "init", "-q", "--bare", str(origin))
        if refused:
            executable(origin / "hooks" / "pre-receive", "#!/bin/sh\nexit 1\n")
        git(lane.cwd, "init", "-q", "-b", "feature")
        page, workflow = f"docs/{OLD_MASK}.md", f".github/workflows/{OLD_MASK}.yml"
        for path in (page, workflow):
            lane.file(path, "before\n")
        lane.file(".gitattributes", HOSTILE_ATTRIBUTES)
        git(lane.cwd, "add", "-A")
        git(lane.cwd, "commit", "-qm", "head")
        git(lane.cwd, "remote", "add", "origin", str(origin))
        for path in (page, workflow):
            lane.file(path, "after\n")
        values = {
            "inputs.commit_message || 'style: prettier auto-fix'": "style: x",
            "secrets.automerge_pat": "fixture",
        }
        result = lane.run(
            "prettier-autofix.yml", "autofix", "Commit + push if changed", values=values
        )
        # The write to the page went out, the one to the workflow was undone.
        if not refused:
            shown = git(origin, "show", f"feature:{page}", f"feature:{workflow}")
            assert shown == "after\nbefore\n"
        return result

    return case


# ---------------------------------------------------------------------------
# regression-convention.yml.

LESSONS = "# Notes\n\n## Lessons\n\n"


def convention(name, **changes):
    """One of its steps on a PR that edits the lessons and adds a test."""

    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        origin = tmp_path / "origin.git"
        git(tmp_path, "init", "-q", "--bare", str(origin))
        git(lane.cwd, "init", "-q", "-b", "main")
        lane.file("NOTES.md", LESSONS)
        lane.file("tests/regression/old.py", "one\ntwo\nthree\n")
        git(lane.cwd, "add", "-A")
        git(lane.cwd, "commit", "-qm", "base")
        base = git(lane.cwd, "rev-parse", "HEAD").strip()
        git(lane.cwd, "remote", "add", "origin", str(origin))
        git(lane.cwd, "push", "-q", "origin", "main")
        for path, text in changes["files"].items():
            if text is None:
                (lane.cwd / path).unlink()
            else:
                lane.file(path, text)
        git(lane.cwd, "add", "-A")
        git(lane.cwd, "commit", "-qm", "head")
        # A pull request can commit these; `git add` in the fixture need not.
        lane.file(".gitmodules", f'[submodule "../{OLD_MASK}"]\n\tpath = one\n')
        lane.file(".gitattributes", HOSTILE_ATTRIBUTES)
        values = {
            "inputs.lessons_files || ''": "NOTES.md",
            "inputs.lessons_section_header || '## Lessons'": "## Lessons",
            "inputs.regression_dir || 'tests/regression'": "tests/regression",
            "inputs.max_test_backed_bullet_chars": "20",
            "steps.refs.outputs.base_sha": base,
            "steps.refs.outputs.head_sha": git(lane.cwd, "rev-parse", "HEAD").strip(),
        }
        return lane.run("regression-convention.yml", "check", name, values=values)

    return case


PAIRED = {
    "NOTES.md": f"{LESSONS}- **A rule.** Test: x\n",
    f"tests/regression/{OLD_MASK}.py": "x\n",
}
# git reads the attributes only to compare a renamed file that also changed.
RENAMED = {
    "NOTES.md": f"{LESSONS}- **A rule.** Test: x\n",
    "tests/regression/old.py": None,
    "tests/regression/new.py": "one\ntwo\nthree\nfour\n",
}
LONG_BULLET = {"NOTES.md": f"{LESSONS}- **A rule**\r{MASK} Test: x\n"}


# ---------------------------------------------------------------------------
# coverage-floor.yml, where a caller that passes a measurement in runs none of
# the pull request's code.


def floor_file(tmp_path, edit):
    lane = Lane(tmp_path, edit)
    dated = {"current": 90, "target": 95, "last_bumped": f"2026-01-01\nx={OLD_MASK}"}
    lane.file(".coverage-floor", json.dumps(dated))
    values = {
        "inputs.working_directory || '.'": ".",
        "inputs.floor_file || '.coverage-floor'": ".coverage-floor",
    }
    result = lane.run(
        "coverage-floor.yml", "measure", "Read .coverage-floor", values=values
    )
    assert "current=90" in lane.output.read_text().splitlines()
    return result


# ---------------------------------------------------------------------------
# openapi-types-drift.yml.


def run_revision(lane, source):
    values = {
        "inputs.contracts_rev_source": source,
        "inputs.contracts_rev_file": ".contracts-rev",
        "inputs.contracts_repo": "o/contracts",
        "inputs.contracts_package_name": "",
    }
    return lane.run(
        "openapi-types-drift.yml",
        "drift_check",
        "Resolve contracts revision",
        values=values,
    )


def contracts_revision(source, path, text):
    """The revision comes from a file of the PR's, and a warning quotes it."""

    def case(tmp_path, edit):
        lane = Lane(tmp_path, edit)
        lane.file(f"consumer/{path}", text)
        result = run_revision(lane, source)
        if edit is as_shipped:
            output = lane.output.read_text().splitlines()
            assert [line.split("=")[0] for line in output] == ["rev", "rev_display"]
        return result

    return case


def package(spec):
    return json.dumps({"dependencies": {"contracts": spec}})


def types_drift(tmp_path, edit):
    lane = Lane(tmp_path, edit)
    fresh = lane.file("fresh.ts", "export type A = 1;\n")
    lane.file("consumer/types.ts", HOSTILE)
    values = {
        "steps.codegen.outputs.fresh_file": str(fresh),
        "inputs.generated_types_path": "types.ts",
        "steps.resolve_rev.outputs.rev_display": "HEAD",
        "inputs.contracts_repo": "o/contracts",
    }
    result = lane.run(
        "openapi-types-drift.yml",
        "drift_check",
        "Diff against committed types",
        values=values,
    )
    assert "drift=1" in lane.output.read_text().splitlines()
    return result


# ---------------------------------------------------------------------------
# Each case: what runs, the step's own commands, its exit status, and how often
# the hostile text must still show in the log.

CASES = {
    "safe-paths: an override hit": (
        classify(files=[f"docs/legal/{OLD_MASK}.md"]),
        ([], 0, 1),
    ),
    "safe-paths: files outside the safe paths": (
        classify(files=[MASK, f"src/{OLD_MASK}.py"], armed=False),
        ([], 0, 2),
    ),
    "safe-paths: a risk-tier path under a standing arm": (
        classify(files=[f"{MASK}/auth/a.py", f"src/auth/{OLD_MASK}.py"], armed=True),
        (["warning"], 0, 4),
    ),
    "safe-paths: the same, released by the label": (
        classify(files=[f"src/auth/{OLD_MASK}.py"], armed=True, labels=(LABEL,)),
        (["notice"], 0, 2),
    ),
    "safe-paths: a risk-tier path in a docs-only diff": (
        classify(files=[f"docs/auth/{OLD_MASK}.md"]),
        (["warning"], 0, 1),
    ),
    "safe-paths: the same in a docs-only diff, released": (
        classify(files=[f"docs/auth/{OLD_MASK}.md"], labels=(LABEL,)),
        (["notice"], 0, 1),
    ),
    "safe-paths: a rename's old path": (
        classify(files=[f"{MASK}=>docs/a.md", f"src/{OLD_MASK}.py=>docs/b.md"]),
        ([], 0, 2),
    ),
    "claude-author: a risk-tier path": (risk, ([], 0, 2)),
    "claude-author: a clean findings report": (
        findings(0),
        ([], 0, len(HOSTILE_LINES)),
    ),
    "claude-author: a report with findings": (
        findings(1),
        (["notice"], 0, len(HOSTILE_LINES)),
    ),
    "claude-author: a report that failed": (
        findings(3),
        (["error"], 1, len(HOSTILE_LINES)),
    ),
    "lint: Prettier's targets": (targets("lint.yml"), ([], 0, 2)),
    "lint: symlinks Prettier skips": (targets("lint.yml", linked=True), ([], 0, 2)),
    "lint: Prettier on files": (
        prettier("lint.yml", "files", 1),
        ([], 1, 2 + 2 * len(HOSTILE_LINES)),
    ),
    "lint: Prettier on a glob": (
        prettier("lint.yml", "glob", 0),
        ([], 0, 2 * len(HOSTILE_LINES)),
    ),
    "lint: actionlint": (actionlint("false"), ([], 1, 2 * len(HOSTILE_LINES))),
    "lint: actionlint with shellcheck": (
        actionlint("true"),
        ([], 1, 2 * len(HOSTILE_LINES)),
    ),
    "lint: shellcheck": (shellcheck, ([], 1, 1 + 2 * len(HOSTILE_LINES))),
    "lint: ruff check": (ruff("true", "false"), ([], 1, 2 * len(HOSTILE_LINES))),
    "lint: ruff format": (ruff("false", "true"), ([], 1, 2 * len(HOSTILE_LINES))),
    "lint: the draft-gate checker's traceback": (draft_gate_crash, ([], 1, 1)),
    "autofix: Prettier's targets": (targets("prettier-autofix.yml"), ([], 0, 2)),
    "autofix: symlinks Prettier skips": (
        targets("prettier-autofix.yml", linked=True),
        ([], 0, 2),
    ),
    "autofix: Prettier on files": (
        prettier("prettier-autofix.yml", "files", 2),
        ([], 2, 2 + 2 * len(HOSTILE_LINES)),
    ),
    "autofix: Prettier on a glob": (
        prettier("prettier-autofix.yml", "glob", 0),
        ([], 0, 2 * len(HOSTILE_LINES)),
    ),
    "autofix: git's commit and push": (autofix_push(), (["notice"] * 2, 0, 4)),
    "autofix: a refused push": (
        autofix_push(refused=True),
        (["notice"] * 2, 1, 4),
    ),
    "regression: the added tests": (
        convention("Check lessons-vs-regression-tests contract", files=PAIRED),
        ([], 0, 1),
    ),
    "regression: git's warnings on the fetch": (
        convention("Resolve base + head refs", files=PAIRED),
        ([], 0, 1),
    ),
    "regression: git's warnings on a rename": (
        convention("Check lessons-vs-regression-tests contract", files=RENAMED),
        (["error"] * 5, 1, 2),
    ),
    "coverage: the floor file's values": (floor_file, ([], 0, 1)),
    "openapi: the types diff": (types_drift, (["error"], 0, len(HOSTILE_LINES))),
}
NEEDS_MAPFILE = ("Prettier's targets", "symlinks", "lint: shellcheck")
PARAMETERS = [
    pytest.param(
        *CASES[name],
        id=name,
        marks=[needs_mapfile] if any(n in name for n in NEEDS_MAPFILE) else [],
    )
    for name in CASES
]


@pytest.mark.parametrize("case, expected", PARAMETERS)
def test_only_the_steps_own_commands_are_obeyed(case, expected, tmp_path):
    own, exit_status, shown = expected
    status, log = case(tmp_path, as_shipped)
    found = names(log)
    assert found == own
    assert status == exit_status
    assert log.decode().count(MARK) >= shown


@pytest.mark.parametrize("case, expected", PARAMETERS)
def test_without_the_filter_the_text_is_obeyed(case, expected, tmp_path):
    """Negative control: the same run with the filter taken out."""
    _, log = case(tmp_path, without_the_filter)
    assert "add-mask" in names(log)


# ---------------------------------------------------------------------------
# Our own annotations that quote the PR: the runner reads the line to its end
# as data, so only a line break in the quoted text can start a command.


def body_gate(tmp_path, edit):
    """GitHub's web editor writes a body with carriage returns."""
    lane = Lane(tmp_path, edit)
    body = f"Closes #12 later\r{MASK}\r\nmore\r\n"
    values = {"github.event.pull_request.body": body}
    result = lane.run(
        "claude-author-automerge.yml",
        "automerge",
        "Check PR body closing keywords",
        values=values,
    )
    assert "refuse=1" in lane.output.read_text().splitlines()
    return result


def classifier_error(tmp_path, edit):
    """Tier 3 quotes what the classifier said when it failed."""
    said = f"process.stderr.write({json.dumps(f'x{chr(13)}{MASK}{chr(10)}')});"
    steps = copy.deepcopy(safe_paths.STEPS)
    (step,) = [s for s in steps if s.get("id") == "classifier_hold"]
    step["run"] = edit(step["run"])
    shipped, safe_paths.STEPS = safe_paths.STEPS, steps
    try:
        job = safe_paths.run_job(
            safe_paths.Stub(tmp_path),
            safe_paths.PR(
                files=["docs/a.md"],
                policy=safe_paths.POLICY,
                classify_mjs=f"{said} process.exitCode = 1;\n",
            ),
        )
    finally:
        safe_paths.STEPS = shipped
    assert job.out("classifier_hold")["hold"] == "1"
    return 0, job.logs["classifier_hold"].encode()


# (what runs, the step's own commands, the text that drops the line break, what
# stood there before)
ANNOTATIONS = {
    "claude-author: the closing keyword": (
        body_gate,
        ["notice"],
        "${reason//$'\\r'/ }",
        "$reason",
    ),
    "safe-paths: what the classifier said": (
        classifier_error,
        ["error"],
        "tr '\\r\\n' '  '",
        "tr '\\n' ' '",
    ),
    "regression: a lessons bullet": (
        convention("Cap test-backed lessons bullets", files=LONG_BULLET),
        ["error"] * 5,
        "${shown//$'\\r'/ }",
        "${shown}",
    ),
    "openapi: a go.mod pseudo-version": (
        contracts_revision(
            "go-mod", "go.mod", f"\tcontracts v0\r{MASK}-0123456789ab\n"
        ),
        ["warning"] * 2,
        "tr -d '\\r'",
        "cat",
    ),
    "openapi: a package.json range": (
        contracts_revision("package-json", "package.json", package(f"^1\n{MASK}")),
        ["warning"],
        "tr -d '\\r\\n'",
        "cat",
    ),
    "openapi: a package.json fragment": (
        contracts_revision("package-json", "package.json", package(f"a#b\r{MASK}")),
        ["warning"],
        "tr -d '\\r\\n'",
        "cat",
    ),
    "openapi: a package.json value it can't read": (
        contracts_revision("package-json", "package.json", package(f"a\n{MASK}")),
        ["warning"],
        "tr -d '\\r\\n'",
        "cat",
    ),
}


@pytest.mark.parametrize("name", ANNOTATIONS)
def test_an_annotation_holds_all_it_quotes(name, tmp_path):
    case, own, _, _ = ANNOTATIONS[name]
    status, log = case(tmp_path, as_shipped)
    found = names(log)
    assert found == own
    assert status == (1 if name.startswith("regression") else 0)
    assert any(MARK in data for _, data in obeyed(log))


@pytest.mark.parametrize("name", ANNOTATIONS)
def test_a_line_break_in_an_annotation_would_be_obeyed(name, tmp_path):
    """Negative control: the same run with the line break left in."""
    case, _, guarded, before = ANNOTATIONS[name]

    def with_the_line_break(script):
        assert guarded in script
        return script.replace(guarded, before)

    _, log = case(tmp_path, with_the_line_break)
    assert "add-mask" in names(log)


def test_the_draft_gate_checkers_annotations_hold_the_whole_finding(tmp_path):
    """The file's name and its job ids are the pull request's."""
    workflows = tmp_path / ".github" / "workflows"
    workflows.mkdir(parents=True)
    for name in (f"a\n{OLD_MASK}.yml", f"b\r{MASK}.yml", "c.yml"):
        job = json.dumps(f"x\r{MASK}\n{OLD_MASK}")
        (workflows / name).write_text(
            "on: {pull_request: {types: [opened]}}\n"
            f"jobs: {{{job}: {{if: github.event.pull_request.draft == false}}}}\n"
        )
    proc = subprocess.run(
        [
            sys.executable,
            str(ROOT / "selftest" / "check_draft_gate_triggers.py"),
            ".github/workflows",
        ],
        cwd=tmp_path,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    assert names(proc.stdout) == ["error"] * 3
    assert proc.returncode == 1
    # GitHub turns the escapes back into the text.
    texts = [
        data.replace("%0D", "\r").replace("%0A", "\n")
        for _, data in obeyed(proc.stdout)
    ]
    broken = OLD_MASK.replace(HASHES, "#?[")
    assert all(f"job `x\r{MASK}\n{broken}` gates on" in text for text in texts)
    # The runner tries the older form on a line it can't read as an annotation,
    # and a combining accent at the start of a name makes ours such a line.
    assert HASHES.encode() not in proc.stdout


def test_jqs_own_error_never_quotes_the_file(tmp_path):
    """jq says what it can't add up, in full when it is short."""
    lane = Lane(tmp_path, as_shipped)
    command_text = legacy("notice", "x")
    lane.file(
        "consumer/package.json",
        json.dumps({"dependencies": command_text, "devDependencies": {"a": "1"}}),
    )
    status, log = run_revision(lane, "package-json")
    assert (status, names(log)) == (1, ["error"])
    assert lane.output.read_text() == ""


@pytest.mark.parametrize("workflow", sorted({*PRETTIER, *GATES, *CHECKS}))
def test_a_filtered_step_keeps_the_exit_status_it_filters(workflow):
    """The runner's default shell sets no pipefail; run_step here always does."""
    document = yaml.safe_load((WORKFLOWS / workflow).read_text())
    scripts = [
        step["run"]
        for job in document["jobs"].values()
        for step in job["steps"]
        if FILTER in step.get("run", "")
    ]
    assert scripts
    for script in scripts:
        before = script[: script.index(FILTER)]
        assert "set -euo pipefail\n" in before or "set -o pipefail\n" in before


# ---------------------------------------------------------------------------
# Actions, whose log no step can filter.
#
# actions/checkout prints the subject of a commit it is given by SHA and git's
# warnings about the tree's .gitattributes; actions/setup-node prints what npm
# and yarn say after reading .npmrc and .yarnrc in the workspace.

AUTOMERGE = "claude-author-automerge.yml"


def test_the_automerge_gate_never_has_the_prs_files():
    """It needs the PR's commits, for their messages, and none of its files."""
    steps = yaml.safe_load((WORKFLOWS / AUTOMERGE).read_text())["jobs"]["automerge"][
        "steps"
    ]
    (checkout,) = [s for s in steps if "checkout" in s.get("uses", "")]
    assert checkout["with"] == {
        "fetch-depth": 0,
        "ref": "${{ github.event.repository.default_branch }}",
    }


@pytest.mark.parametrize(
    "event, repository, status",
    [
        ("pull_request_target", "fork/r", 1),
        ("pull_request_target", "o/r", 0),
        ("pull_request", "fork/r", 0),
    ],
)
def test_a_forks_pull_request_never_runs_beside_the_secrets(
    event, repository, status, tmp_path
):
    """actions/checkout refused the fork's head under pull_request_target. The
    default branch gets past it, so the next step has to refuse."""
    lane = Lane(tmp_path, as_shipped)
    values = {
        "github.event.pull_request.head.ref": "claude/x",
        "github.event.pull_request.head.repo.full_name": repository,
        "inputs.override_label": "claude-authored",
        "toJson(github.event.pull_request.labels)": "[]",
    }
    result, _ = lane.run(
        AUTOMERGE,
        "automerge",
        "Detect Claude authorship",
        values=values,
        GITHUB_EVENT_NAME=event,
    )
    assert result == status
    output = lane.output.read_text()
    assert ("claude_authored=1" in output.splitlines()) == (status == 0)


@pytest.mark.parametrize(
    "source, path, text, rev",
    [
        ("go-mod", "go.mod", "\tcontracts v1.2.3{}\n", ""),
        ("package-json", "package.json", "1.2.3{}", ""),
        ("package-json", "package.json", "v1.2.3{}", ""),
        ("package-json", "package.json", "o/contracts#v1.2{}", ""),
        ("go-mod", "go.mod", "\tcontracts v1.2.3-rc.1\n", "v1.2.3-rc.1"),
        (
            "go-mod",
            "go.mod",
            "\tcontracts v2.0.0+incompatible\n",
            "v2.0.0+incompatible",
        ),
        ("package-json", "package.json", "1.2.3-beta.4", "v1.2.3-beta.4"),
        ("package-json", "package.json", "v1.2.3", "v1.2.3"),
        ("package-json", "package.json", "o/contracts#v1.2", "v1.2"),
        ("package-json", "package.json", f"o/contracts#{'a' * 40}", "a" * 40),
    ],
)
def test_checkout_is_given_a_version_and_nothing_else(
    source, path, text, rev, tmp_path
):
    """actions/checkout prints the ref it is given, and git repeats it."""
    lane = Lane(tmp_path, as_shipped)
    text = text.format(legacy("notice", "x"))
    lane.file(f"consumer/{path}", package(text) if path == "package.json" else text)
    status, log = run_revision(lane, source)
    assert status == 0
    assert lane.output.read_text().splitlines()[0] == f"rev={rev}"
    assert set(names(log)) <= {"warning"}


def test_the_docs_automerge_checks_nothing_out():
    used = actions_used("safe-paths-automerge.yml")
    assert used == {"safe_paths_automerge": ["setup-node"]}


@pytest.mark.parametrize(
    "workflow, job", [("lint.yml", "prettier"), ("prettier-autofix.yml", "autofix")]
)
def test_node_is_not_set_up_among_the_prs_files(workflow, job):
    assert actions_used(workflow)[job] == ["setup-node", "checkout"]


@pytest.mark.parametrize(
    "fetched", [True, False], ids=["a branch", "only the PR's ref"]
)
@pytest.mark.parametrize("trailer", [True, False])
def test_authorship_is_read_without_the_prs_files(fetched, trailer, tmp_path):
    """The checkout brings every branch. A fork's head is on none of them, nor is
    one a force-push replaced, so the step fetches a head it does not have."""
    origin = tmp_path / "origin"
    origin.mkdir()
    git(origin, "init", "-q", "-b", "main")
    git(origin, "commit", "-q", "--allow-empty", "-m", "base")
    base = git(origin, "rev-parse", "HEAD").strip()
    git(origin, "switch", "-qc", "feature")
    (origin / ".gitattributes").write_text(HOSTILE_ATTRIBUTES)
    (origin / ".gitmodules").write_text(f'[submodule "../{OLD_MASK}"]\n\tpath = one\n')
    git(origin, "add", ".gitattributes", ".gitmodules")
    messages = [f"{MASK} {OLD_MASK}", "More."]
    if trailer:
        messages.append("Co-Authored-By: Claude <noreply@anthropic.com>")
    git(origin, "commit", "-q", *(a for m in messages for a in ("-m", m)))
    head = git(origin, "rev-parse", "HEAD").strip()
    git(origin, "switch", "-q", "main")
    if not fetched:
        git(origin, "update-ref", "refs/pull/7/head", head)
        git(origin, "branch", "-q", "-D", "feature")
    git(tmp_path, "clone", "-q", origin.as_uri(), "work-tree")
    lane = Lane(tmp_path, as_shipped)
    shutil.rmtree(lane.cwd)
    lane.cwd = tmp_path / "work-tree"
    values = {
        "github.event.pull_request.base.sha": base,
        "github.event.pull_request.head.sha": head,
        "inputs.override_label": "claude-authored",
        "toJson(github.event.pull_request.labels)": "[]",
    }
    status, log = lane.run(
        AUTOMERGE, "automerge", "Detect Claude authorship", values=values
    )
    assert (status, names(log)) == (0, [])
    output = lane.output.read_text().splitlines()
    assert f"claude_authored={int(trailer)}" in output


@pytest.mark.parametrize("comes_back", [True, False])
def test_a_head_that_cannot_be_fetched_fails_the_detection(comes_back, tmp_path):
    """After three tries. Never "not Claude's", which skips every gate in green."""
    origin = tmp_path / "origin"
    origin.mkdir()
    git(origin, "init", "-q", "-b", "main")
    git(origin, "commit", "-q", "--allow-empty", "-m", "x\n\nCo-Authored-By: Claude")
    head = git(origin, "rev-parse", "HEAD").strip()
    origin.rename(tmp_path / "away")
    git(tmp_path, "init", "-q", "-b", "main", "work-tree")
    lane = Lane(tmp_path, as_shipped)
    lane.cwd = tmp_path / "work-tree"
    git(lane.cwd, "commit", "-q", "--allow-empty", "-m", "base")
    git(lane.cwd, "remote", "add", "origin", str(origin))
    # The second wait ends with the repository back, or not.
    back = f"[ $n -lt 2 ] || mv {tmp_path / 'away'} {origin}" if comes_back else ":"
    lane.stub(
        "sleep",
        f"echo >> {tmp_path / 'waits'}\nn=$(wc -l < {tmp_path / 'waits'})\n{back}\n",
    )
    values = {
        "github.event.pull_request.base.sha": git(
            lane.cwd, "rev-parse", "HEAD"
        ).strip(),
        "github.event.pull_request.head.sha": head,
        "inputs.override_label": "claude-authored",
        "toJson(github.event.pull_request.labels)": "[]",
    }
    status, _ = lane.run(
        AUTOMERGE, "automerge", "Detect Claude authorship", values=values
    )
    assert (tmp_path / "waits").read_text() == "\n\n"
    output = lane.output.read_text().splitlines()
    if comes_back:
        assert (status, output[0]) == (0, "claude_authored=1")
    else:
        assert (status != 0, output) == (True, [])
