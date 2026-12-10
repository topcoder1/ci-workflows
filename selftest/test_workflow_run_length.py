"""Guard: no run step that holds a `${{ }}` expression makes GitHub build an
expression longer than 20,000 characters.

GitHub does not read such a run as text. Its template reader (actions/runner,
TemplateReader.ParseScalar) rewrites the whole run as one expression,
`format('<literal>', expr0, expr1, ...)`: the literal is the run's text with
every `'` doubled, every `{` turned into `{{` and every `}` into `}}`, and
expression N replaced by `{N}`; each expression's text follows as an argument,
after ", ". The expression parser refuses an expression longer than
ExpressionConstants.MaxLength, 21,000 characters, and GitHub then refuses the
whole workflow file: every caller's run fails as an invalid workflow ("This
run likely failed because of a workflow file issue", no jobs), before any of
its guards or revokes start. A run that holds no expression stays text and has
no such limit.

Measured on GitHub on 2026-12-09 (Codex round 8 on the label-actor change,
probed twice on a throwaway branch of a private repo): one `${{ github.sha }}`
in a run of 19,977 characters ran, and in a run of 22,109 the workflow file
was refused; with no expression, a run of 55,044 characters in a step of a
called workflow ran, and one of 110,066 in a direct step ran. Several steps
here are far past the cap with no expression (claude-author-automerge's arm
step and safe-paths-automerge's classify and arm steps among them): one
expression added to any of them would break every caller.

format_length() builds that expression from the run's parsed value (a block
scalar's indentation is not part of it) and counts it as .NET does, in UTF-16
code units. The guard fails above 20,000, not 21,000: the margin is for what
the computation may miss, such as a YAML value PyYAML reads differently from
GitHub, or a `}}` inside a quoted string in an expression, which ends the
expression here but not in the runner.

Controls: format_length is pinned to a value worked out by hand, on
origin/main's claude-author arm step (05fd263) with one expression added:
20,980 characters, under the cap, but 21,155 in format() form, over it.
Synthetic runs pin the boundary (20,000 in format() form pass, 20,001 fail),
and a run of 18,000 characters full of quotes and braces fails; a plain run of
110,066 passes, and a run whose YAML text is over the limit but whose parsed
value is not passes. One expression added to the longest real run step is the
one offender.
"""

import pathlib
import re

import pytest
import yaml

SELFTEST_DIR = pathlib.Path(__file__).resolve().parent
WORKFLOWS_DIR = SELFTEST_DIR.parent / ".github" / "workflows"

# GitHub refuses an expression longer than this (ExpressionConstants.MaxLength).
EXPRESSION_CAP = 21_000
# The guard fails above this: a margin under the cap for what format_length misses.
LIMIT = 20_000

EXPRESSION = "${{ github.sha }}"

# An expression in a run: `${{` up to the first `}}`, its text in group 1.
EXPRESSION_RE = re.compile(r"\$\{\{(.*?)\}\}", re.S)


def workflows():
    return sorted(WORKFLOWS_DIR.glob("*.yml")) + sorted(WORKFLOWS_DIR.glob("*.yaml"))


def run_steps(doc):
    """(job id, step name, run) for every step of every job that has a run."""
    for job_id, job in ((doc or {}).get("jobs") or {}).items():
        for i, step in enumerate((job or {}).get("steps") or []):
            run = step.get("run")
            if isinstance(run, str):
                yield job_id, step.get("name") or f"step {i + 1}", run


def format_length(run):
    """The length of the expression GitHub builds from a run that holds `${{ }}`."""
    parts = EXPRESSION_RE.split(run)  # text, expression, text, ..., text
    literal = "".join(
        "{" + str(i // 2) + "}"
        if i % 2
        else part.replace("'", "''").replace("{", "{{").replace("}", "}}")
        for i, part in enumerate(parts)
    )
    args = "".join(", " + expression.strip() for expression in parts[1::2])
    # .NET counts UTF-16 code units: a character past U+FFFF counts twice.
    return len(f"format('{literal}'{args})".encode("utf-16-le")) // 2


def long_runs_with_expressions(doc):
    """(job id, step name, format() length) for each run that holds `${{` and
    builds an expression longer than LIMIT."""
    return [
        (job_id, name, length)
        for job_id, name, run in run_steps(doc)
        if "${{" in run and (length := format_length(run)) > LIMIT
    ]


def test_no_run_step_builds_an_expression_over_the_limit():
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
        "a run that holds a ${{ }} expression is one expression to GitHub, "
        "format() of its text with every ', { and } doubled, and these are "
        f"longer than {LIMIT} characters in that form (GitHub refuses one longer "
        f"than {EXPRESSION_CAP}, and with it the workflow file, so every caller's "
        "run fails before any step starts): pass the value through the step's env "
        "instead, or move the script out of the run. " + "; ".join(offenders)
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
    assert length > LIMIT, (
        f"no run step is longer than {LIMIT} characters any more (the "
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


def test_the_measure_matches_a_case_worked_out_by_hand():
    """The reviewer's case: origin/main's claude-author "Enable auto-merge" run
    at 05fd263, kept in the fixture (20,949 characters, 167 of them quotes and
    braces, no expression), with `echo "head: ${{ github.sha }}"` put first.
    That run is 20,980 characters, under the cap. In format() form the text
    around the expression is 20,980 - 17 + 3 = 20,966 characters, plus 167 for
    the doubled quotes and braces, 21,133; `format('` and `')` add 10 and
    `, github.sha` 12: 21,155, over the cap, so GitHub refuses it, and a guard
    that measured the run would pass it."""
    step = (SELFTEST_DIR / "run_length_claude_author_arm_step_05fd263.txt").read_text(
        encoding="utf-8"
    )
    assert (len(step), sum(step.count(c) for c in "'{}"), "${{" in step) == (
        20_949,
        167,
        False,
    )
    run = f'echo "head: {EXPRESSION}"\n' + step
    assert (len(run), format_length(run)) == (20_980, 21_155)
    assert long_runs_with_expressions(one_step(run)) == [("j", "s", 21_155)]


def with_expression(length, quoted=0):
    """A run of `length` characters: a line holding one expression, `quoted`
    quotes and braces, then `#`."""
    head = f'echo "{EXPRESSION}"\n'
    return head + ("'{}" * quoted)[:quoted] + "#" * (length - len(head) - quoted)


# In format() form with_expression(n, quoted=q) is n + 8 + q characters:
# `${{ github.sha }}` (17) becomes `{0}` (3), `format('` and `')` add 10,
# `, github.sha` adds 12, and each quote or brace is doubled.
@pytest.mark.parametrize(
    "run, length, formatted, caught",
    [
        (with_expression(19_992), 19_992, 20_000, False),
        (with_expression(19_993), 19_993, 20_001, True),
        (with_expression(19_992, quoted=1), 19_992, 20_001, True),
        (with_expression(18_000, quoted=4_000), 18_000, 22_008, True),
        (with_expression(21_000), 21_000, 21_008, True),
    ],
    ids=[
        "20000-in-format-form-passes",
        "20001-in-format-form-fails",
        "one-quote-more-fails",
        "18000-full-of-quotes-and-braces-fails",
        "21000-raw-is-21008-and-fails",
    ],
)
def test_the_guard_measures_the_format_expression(run, length, formatted, caught):
    assert (len(run), format_length(run)) == (length, formatted)
    assert bool(long_runs_with_expressions(one_step(run))) is caught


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
        (one_step("#" * 110_066), False),
        # 380 lines of 50 characters: 23,180 characters of YAML text, 19,380
        # parsed, 19,388 in format() form.
        (yaml.safe_load(block_run(380, 50)), False),
        # 400 such lines: 20,400 parsed, 20,408 in format() form.
        (yaml.safe_load(block_run(400, 50)), True),
    ],
    ids=[
        "110066-plain-passes",
        "yaml-text-over-limit-parsed-under-passes",
        "parsed-over-limit-fails",
    ],
)
def test_the_guard_measures_the_parsed_run(doc, caught):
    assert bool(long_runs_with_expressions(doc)) is caught
