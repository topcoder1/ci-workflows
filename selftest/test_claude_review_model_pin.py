"""Claude Review runs the model and the prompt paragraph it was measured with.

On 2026-12-10, 40 PRs merged Dec 7-10 (10 with a logic bug Codex caught and
this lane passed, 30 with no finding from either reviewer) were replayed
through six model and prompt setups. claude-sonnet-5-5 with the paragraph
below caught as many of the bugs as claude-sonnet-4-6 with the old "only for
issues you're 80%+ sure are real bugs" paragraph (4 of 10 against 3, within
noise), commented on none of the 30, and cost 40% less on those PRs, all of
30 or more changed lines. The model and the paragraph were measured together,
so this test holds both: a change to either is a reviewed change to this file
too, after a new replay. The expectations are written out here, not read from
the workflow.

On 2026-12-31, 76 merged PRs (38 with a known bug, 38 clean) were replayed
with the same paragraph through claude-sonnet-5-5 and claude-sonnet-5-6, at
high effort each: the newer one named 22 of the 38 bugs against 14, and held 4
of the 38 clean ones against 1. It runs since 2027-01-01, as a two-week trial.
The effort it was measured at and the listed comment tool are in the settings
file the review step passes, which test_review_lanes_secret_redaction.py pins.

claude-code-action hands the SDK `process.env.ANTHROPIC_MODEL` ahead of the
`--model` in claude_args (src/entrypoints/run.ts and
base-action/src/parse-sdk-options.ts at the pinned v1.0.290), so a workflow
that sets that variable anywhere would run another model past the flag this
test reads. The workflow may not name it at all.
"""

import shlex
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "claude-review.yml"
EXPECTED_MODEL = "claude-sonnet-5-6"
EXPECTED_PARAGRAPH = (
    "Report every issue that is more likely than not a real bug, not only the\n"
    "ones you are sure of. Post each as an inline comment\n"
    "(mcp__github_inline_comment__create_inline_comment) that says what goes\n"
    "wrong, on what input, and how sure you are. Before you call a change\n"
    "correct, trace each changed function through its callers and its edge\n"
    "cases: empty or missing input, boundaries, error and retry paths, and\n"
    'concurrent use. Still skip style, naming and generic "consider" suggestions.\n'
)
OLD_PARAGRAPH = (
    'Skip nits, style, and "consider"-grade suggestions. Use inline comments\n'
    "(mcp__github_inline_comment__create_inline_comment) only for issues\n"
    "you're 80%+ sure are real bugs.\n"
)
OLD_THRESHOLD = "80%+ sure"
MODEL_ENV = "ANTHROPIC_MODEL"
PROMPT_INDENT = " " * 12


def review_step(text):
    document = yaml.safe_load(text) or {}
    steps = [
        step
        for job in (document.get("jobs") or {}).values()
        for step in job.get("steps") or []
        if str(step.get("uses", "")).startswith("anthropics/claude-code-action@")
    ]
    assert len(steps) == 1, f"expected one claude-code-action step, found {len(steps)}"
    return steps[0]


def claude_words(claude_args):
    """claude_args as the action reads it: every line whose first non-space
    character is # dropped (stripShellComments in
    base-action/src/parse-sdk-options.ts at the pinned v1.0.290), the rest
    parsed as shell words."""
    lines = claude_args.splitlines()
    return shlex.split("\n".join(x for x in lines if not x.strip().startswith("#")))


def models_in(claude_args):
    words = claude_words(claude_args)
    models = [a.split("=", 1)[1] for a in words if a.startswith("--model=")]
    for i, word in enumerate(words):
        if word == "--model":
            models.append(words[i + 1] if i + 1 < len(words) else "")
    return models


def problems(text):
    inputs = review_step(text).get("with") or {}
    found = []
    models = models_in(str(inputs.get("claude_args", "")))
    if models != [EXPECTED_MODEL]:
        found.append(f"claude_args --model is {models}, expected [{EXPECTED_MODEL!r}]")
    prompt = str(inputs.get("prompt", ""))
    if prompt.count(EXPECTED_PARAGRAPH) != 1:
        found.append("the prompt lacks the measured every-likely-bug paragraph")
    if OLD_THRESHOLD in prompt:
        found.append("the prompt still carries the old 80%+ threshold")
    if MODEL_ENV in text:
        found.append(
            f"the workflow names {MODEL_ENV}, which the action takes ahead of --model"
        )
    return found


def indented(paragraph):
    return "".join(PROMPT_INDENT + line + "\n" for line in paragraph.splitlines())


def swap(old, new):
    def edit(text):
        assert text.count(old) == 1, old
        return text.replace(old, new)

    return edit


MODEL_LINE = f"            --model {EXPECTED_MODEL}\n"
STEP_WITH = (
    "        with:\n          anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}\n"
)
MUTANTS = {
    "the old model": (
        swap(MODEL_LINE, "            --model claude-sonnet-5-5\n"),
        "claude_args --model is ['claude-sonnet-5-5']",
    ),
    "a typo in the model": (
        swap(MODEL_LINE, "            --model claude-sonnet-56\n"),
        "claude_args --model is ['claude-sonnet-56']",
    ),
    "no model flag": (swap(MODEL_LINE, ""), "claude_args --model is []"),
    "the model line commented out": (
        swap(MODEL_LINE, f"            # --model {EXPECTED_MODEL}\n"),
        "claude_args --model is []",
    ),
    "a second model flag": (
        swap(MODEL_LINE, MODEL_LINE + "            --model=claude-opus-5-5\n"),
        "claude_args --model is ['claude-opus-5-5', 'claude-sonnet-5-6']",
    ),
    "the old paragraph back": (
        swap(indented(EXPECTED_PARAGRAPH), indented(OLD_PARAGRAPH)),
        "the prompt still carries the old 80%+ threshold",
    ),
    "the paragraph dropped": (
        swap(indented(EXPECTED_PARAGRAPH), ""),
        "the prompt lacks the measured every-likely-bug paragraph",
    ),
    "the paragraph reworded": (
        swap("more likely than not a real bug", "very likely a real bug"),
        "the prompt lacks the measured every-likely-bug paragraph",
    ),
    "a model set through the environment": (
        swap(
            STEP_WITH,
            f"        env:\n          {MODEL_ENV}: claude-opus-5-5\n" + STEP_WITH,
        ),
        f"the workflow names {MODEL_ENV}",
    ),
}


def test_the_review_runs_the_measured_model_and_paragraph():
    assert problems(WORKFLOW.read_text()) == []


@pytest.mark.parametrize("mutant", sorted(MUTANTS))
def test_a_mutated_workflow_fails_for_what_it_broke(mutant):
    edit, expected = MUTANTS[mutant]
    found = problems(edit(WORKFLOW.read_text()))
    assert any(expected in problem for problem in found), found
