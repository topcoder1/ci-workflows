"""Guard: no run step longer than 21,000 characters holds a `${{ }}` expression.

GitHub caps an expression at 21,000 characters, and a step's `run` that holds
any `${{ }}` is evaluated as one expression. Such a run longer than the cap
makes GitHub refuse the whole workflow file: every caller's run fails as an
invalid workflow ("This run likely failed because of a workflow file issue",
no jobs), before any of its guards or revokes start. A run that holds no
expression has no such limit.

Measured on GitHub on 2026-12-09 (Codex round 8 on the label-actor change,
probed twice on a throwaway branch of a private repo): one `${{ github.sha }}`
in a run of 19,977 characters ran, and in a run of 22,109 the workflow file
was refused; with no expression, a run of 55,044 characters in a step of a
called workflow ran, and one of 110,066 in a direct step ran. Several steps
here are far past the cap with no expression (claude-author-automerge's arm
step and safe-paths-automerge's classify and arm steps among them): one
expression added to any of them would break every caller.

The length is the parsed value's, as GitHub reads it: a block scalar's
indentation is not part of it. Negative controls: one expression added to
the longest real run step is caught; synthetic steps pin the boundary
(21,000 characters with an expression pass, 21,001 fail), a plain run of
110,066 characters passes, and a run whose YAML text is longer than the cap
but whose parsed value is not passes, while the same run made longer than
the cap fails.
"""

import pathlib
import re

import pytest
import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOWS_DIR = REPO_ROOT / ".github" / "workflows"

# GitHub's cap on the length of one expression.
EXPRESSION_CAP = 21_000

EXPRESSION = "${{ github.sha }}"


def workflows():
    return sorted(WORKFLOWS_DIR.glob("*.yml")) + sorted(WORKFLOWS_DIR.glob("*.yaml"))


def run_steps(doc):
    """(job id, step name, run) for every step of every job that has a run."""
    for job_id, job in ((doc or {}).get("jobs") or {}).items():
        for i, step in enumerate((job or {}).get("steps") or []):
            run = step.get("run")
            if isinstance(run, str):
                yield job_id, step.get("name") or f"step {i + 1}", run


def long_runs_with_expressions(doc):
    """(job id, step name, length) for each run longer than the cap that holds `${{`."""
    return [
        (job_id, name, len(run))
        for job_id, name, run in run_steps(doc)
        if len(run) > EXPRESSION_CAP and "${{" in run
    ]


def test_no_run_step_longer_than_the_cap_holds_an_expression():
    measured = 0
    offenders = []
    for wf in workflows():
        doc = yaml.safe_load(wf.read_text())
        measured += len(list(run_steps(doc)))
        offenders += [
            f"{wf.name}: job {job_id}, step {name!r}: {length} characters"
            for job_id, name, length in long_runs_with_expressions(doc)
        ]
    assert measured, (
        f"no run step found under {WORKFLOWS_DIR}: the guard measured nothing"
    )
    assert not offenders, (
        f"a run longer than {EXPRESSION_CAP} characters holds a ${{{{ }}}} expression, "
        "so GitHub refuses the workflow file and every caller's run fails before "
        "any step starts: pass the value through the step's env instead, or move "
        "the script out of the run. " + "; ".join(offenders)
    )


def test_an_expression_added_to_the_longest_real_step_is_caught():
    """Negative control on the shipped files: the longest run step, with one
    expression added to its YAML text, is the one offender."""
    best = None
    for wf in workflows():
        for job_id, name, run in run_steps(yaml.safe_load(wf.read_text())):
            if best is None or len(run) > best[3]:
                best = (wf, job_id, name, len(run))
    wf, job_id, name, length = best
    assert length > EXPRESSION_CAP, (
        f"no run step is longer than {EXPRESSION_CAP} characters any more (the "
        f"longest, {wf.name}'s {name!r}, has {length}): this control has no real "
        "step to add an expression to; the synthetic controls below still pin the guard"
    )
    lines = wf.read_text().splitlines(keepends=True)
    starts = [i for i, line in enumerate(lines) if line.strip() == f"- name: {name}"]
    assert len(starts) == 1, (
        f"{wf.name}: want one step named {name!r}, found {len(starts)}"
    )
    run_at = next(
        i
        for i in range(starts[0] + 1, len(lines))
        if re.fullmatch(r"run: [|>][-+]?", lines[i].strip())
    )
    indent = re.match(r" *", lines[run_at + 1]).group(0)
    mutant = (
        lines[: run_at + 1]
        + [f'{indent}echo "head: {EXPRESSION}"\n']
        + lines[run_at + 1 :]
    )
    found = long_runs_with_expressions(yaml.safe_load("".join(mutant)))
    assert [(j, n) for j, n, _ in found] == [(job_id, name)], (
        f"one expression added to {wf.name}'s {name!r} ({length} characters) "
        f"was not the one offender found: {found}"
    )


def one_step(run):
    return {
        "jobs": {
            "j": {"runs-on": "ubuntu-latest", "steps": [{"name": "s", "run": run}]}
        }
    }


def with_expression(length):
    """A run of exactly `length` characters holding one expression."""
    head = f'echo "{EXPRESSION}"\n'
    return head + "#" * (length - len(head))


def block_run(lines, width):
    """A workflow's YAML text whose one run holds `lines` lines of `width`
    characters (an expression in the first), each indented ten spaces."""
    first = f'echo "{EXPRESSION}"'.ljust(width, "#")
    body = "".join(
        f"          {line}\n" for line in [first] + ["#" * width] * (lines - 1)
    )
    return (
        "on: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n"
        "      - name: s\n        run: |\n" + body
    )


@pytest.mark.parametrize(
    "doc, caught",
    [
        (one_step(with_expression(EXPRESSION_CAP)), False),
        (one_step(with_expression(EXPRESSION_CAP + 1)), True),
        (one_step("#" * 110_066), False),
        # 400 lines of 50 characters: 24,400 characters of YAML text, 20,400 parsed.
        (yaml.safe_load(block_run(400, 50)), False),
        # 420 such lines: 21,420 parsed.
        (yaml.safe_load(block_run(420, 50)), True),
    ],
    ids=[
        "21000-with-expression-passes",
        "21001-with-expression-fails",
        "110066-plain-passes",
        "yaml-text-over-cap-parsed-under-passes",
        "parsed-over-cap-fails",
    ],
)
def test_the_guard_measures_the_parsed_run(doc, caught):
    assert bool(long_runs_with_expressions(doc)) is caught
