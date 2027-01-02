"""Nothing reaches a Claude lane's CLI that could switch its protections off.

A lane's protections are in what its claude-code-action step starts the CLI
with: the review lane's secret-redaction hook comes from its --settings file
(pinned by test_review_lanes_secret_redaction.py), every lane runs in
--permission-mode default (test_claude_lanes_permission_mode.py), and its
tool limits are its --allowedTools and --disallowedTools rules, which this
test pins exactly. The rest of what the step hands the CLI can undo them:

- flags in claude_args, which the action hands the CLI as written
  (base-action/src/parse-sdk-options.ts, v1.0.290): --bare (CLI 2.1.81) and
  --safe-mode (2.1.169) skip hooks, so the redaction hook never runs; a
  --settings JSON adds allow rules; --mcp-config, --add-dir and
  --setting-sources change what the CLI loads or reaches. A flag given no
  value is read as null, which clears it.
- the action's inputs: `settings` adds to the user settings, `plugins` installs
  plugins, `use_bedrock` sends the session to another provider, and
  `show_full_output` prints the whole session, tool results included, into
  the job log.
- the environment: the action hands the CLI the step's own environment, so
  CLAUDE_CODE_SIMPLE (2.1.50) or CLAUDE_CODE_SAFE_MODE (2.1.169) turns hooks
  off as the flags do, whether it is set on the workflow, the job, its
  container or the step, or written to $GITHUB_ENV by an earlier step.

So each lane's flags, tool rules, inputs, environment variable names,
$GITHUB_ENV lines and local actions are written out here, and anything else
fails: a new one goes in with the reason it is safe. claude_args is read as
the action reads it (selftest/claude_args.py): its words that start with --
are the flags, and the action reads every other word as a flag's value or
drops it. A listed flag must have a value, written as a word of its own.

The local actions a lane uses, and the scripts of this repository its run:
steps name (ci-workflows/scripts/...), are read from this repository, so the
lane must check it out where they point (the verifier does, at the caller's
ci_workflows_sha). Not read here: what those scripts run in turn, and actions
from other repositories, could still write $GITHUB_ENV; review has to catch
those.

The lane files, and the local actions they use, may not hold U+0085, U+2028
or U+2029 either. PyYAML, which the selftests read workflows with, treats all
three as line breaks (YAML 1.1), where a YAML 1.2 parser treats them as plain
characters: a line the selftests read as a comment could then be a live one
for the action.
"""

import re
from pathlib import Path

import pytest
import yaml

from selftest.claude_args import claude_words, flag_values, tool_rules
from selftest.test_claude_lanes_permission_mode import (
    LINE,
    add_lane,
    drop_lane,
    shipped_texts,
    swap,
)
from selftest.test_unsandboxed_model_credentials import claude_steps

ROOT = Path(__file__).resolve().parents[1]
REVIEW = "workflows/claude-review.yml"
ADVERSARIAL = "workflows/claude-adversarial-review.yml"
VERIFIER = "workflows/verifier-on-high-risk.yml"
GLOBS_USES = "./ci-workflows/.github/actions/extract-high-risk-globs"
GLOBS = "actions/extract-high-risk-globs/action.yml"
CLASSIFY = "scripts/verifier-classify-diff.sh"
# The inputs every lane's Claude step takes: the prompt, claude_args itself,
# the two credentials, and the pinned CLI (test_claude_lanes_cli_pin.py).
INPUTS = {
    "anthropic_api_key",
    "claude_args",
    "github_token",
    "path_to_claude_code_executable",
    "prompt",
}
LANES = {
    REVIEW: {
        # --settings is the redaction hook's file, and only that one
        # (test_review_lanes_secret_redaction.py).
        "flags": {
            "--allowedTools",
            "--disallowedTools",
            "--max-budget-usd",
            "--max-turns",
            "--model",
            "--permission-mode",
            "--settings",
        },
        # The model may post inline comments, and run nothing else.
        "allowed_tools": {"mcp__github_inline_comment__create_inline_comment"},
        "denied_tools": {
            "Agent",
            "Bash",
            "Read(**/.git/**)",
            "Read(//proc/**)",
            "Skill",
            "Task",
            "Workflow",
        },
        # allowed_bots: the bots whose pull requests the review runs on.
        "inputs": INPUTS | {"allowed_bots"},
        # The CLI version the install step pins (test_claude_lanes_cli_pin.py),
        # and the paragraph the prompt adds where the review gate is on, text no
        # program reads as a setting (test_review_gate_workflow.py pins it).
        # GIT_ATTR_SOURCE: the base branch's attributes, for the action's own
        # git, and CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS: no git status in the
        # CLI's opening text (test_claude_lanes_base_instructions.py).
        "env": {
            "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS",
            "CLAUDE_CODE_VERSION",
            "GIT_ATTR_SOURCE",
            "REVIEW_SEVERITY",
        },
        # The review gate's scripts: a directory made for this run under
        # RUNNER_TEMP, for the step that writes the lane result. No variable
        # the CLI reads. It is written before the Claude step, whose prompt
        # needs the gate's mode, so the CLI sees the path: the model has no
        # tool here that could change a file there (allowed_tools above, and
        # --permission-mode default refuses every edit it isn't given).
        "github_env": {'echo "REVIEW_GATE_SCRIPTS=$dir" >> "$GITHUB_ENV"'},
        "local_actions": set(),
    },
    ADVERSARIAL: {
        "flags": {"--allowedTools", "--max-turns", "--model", "--permission-mode"},
        # Read-only commands: no poster, no program that runs another
        # (test_review_lanes_comment_no_shell.py says why each is left out).
        "allowed_tools": {
            "Bash(gh pr diff:*)",
            "Bash(gh pr view:*)",
            "Bash(git log:*)",
            "Bash(grep:*)",
        },
        "denied_tools": set(),
        "inputs": INPUTS,
        # GIT_ATTR_SOURCE: the base branch's attributes, for the git commands
        # the model runs (test_review_lanes_base_attributes.py).
        "env": {
            "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS",
            "CLAUDE_CODE_VERSION",
            "GIT_ATTR_SOURCE",
        },
        "github_env": set(),
        "local_actions": set(),
    },
    VERIFIER: {
        # --json-schema: the shape of the verdict the job reads back.
        "flags": {
            "--allowedTools",
            "--disallowedTools",
            "--json-schema",
            "--permission-mode",
        },
        "allowed_tools": {
            "Bash(cat:*)",
            "Bash(file:*)",
            "Bash(find:*)",
            "Bash(git diff:*)",
            "Bash(git log:*)",
            "Bash(git ls-files:*)",
            "Bash(git show:*)",
            "Bash(grep:*)",
            "Bash(head:*)",
            "Bash(ls:*)",
            "Bash(tail:*)",
            "Bash(wc:*)",
            "Read",
        },
        # No file tools, and no reading outside the checkout.
        "denied_tools": {
            "Edit",
            "MultiEdit",
            "NotebookEdit",
            "Read(//etc/**)",
            "Read(//proc/**)",
            "Read(//root/**)",
            "Read(//sys/**)",
            "Read(//tmp/**)",
            "Read(//var/**)",
            "Read(~/**)",
            "Write",
        },
        "inputs": INPUTS,
        "env": {
            "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS",
            "CLAUDE_CODE_VERSION",
            "GIT_ATTR_SOURCE",
        },
        # The job's scratch directory (test_verifier_scratch_files.py).
        "github_env": {'echo "VERIFIER_SCRATCH=${scratch}" >> "$GITHUB_ENV"'},
        # Read from this repository, which the job checks out into ci-workflows/.
        "local_actions": {GLOBS_USES},
    },
}
TOOL_FLAGS = (
    ("--allowedTools", "allowed_tools"),
    ("--disallowedTools", "denied_tools"),
)
LINE_BREAKS = (chr(0x85), chr(0x2028), chr(0x2029))
SCRIPT = re.compile(r"ci-workflows/(scripts/[\w./-]+)")


def lane_texts():
    """The workflows and actions, and the scripts of this repository they name."""
    texts = shipped_texts()
    named = {
        path.rstrip(".") for text in texts.values() for path in SCRIPT.findall(text)
    }
    return {
        **texts,
        **{
            path: (ROOT / path).read_text() for path in named if (ROOT / path).is_file()
        },
    }


def raw_problems(name, text):
    return [
        f"{name}: has the character U+{ord(char):04X}, which PyYAML reads as a "
        "line break and a YAML 1.2 parser does not"
        for char in LINE_BREAKS
        if char in text
    ]


def run_scripts(lane, steps, texts):
    """The run: scripts of these steps and of the local actions they use."""
    scripts, problems = [], []
    for step in steps:
        if "run" in step:
            scripts.append(str(step["run"]))
        uses = str(step.get("uses", ""))
        if not uses.startswith("./"):
            continue
        if uses not in LANES[lane]["local_actions"]:
            problems.append(
                f"{lane}: a step runs {uses}, which is not one of this lane's local "
                "actions: ./ is the job's workspace, where the pull request's files can be"
            )
            continue
        path = "actions/" + uses.rsplit("/.github/actions/", 1)[1] + "/action.yml"
        if path not in texts:
            problems.append(
                f"{lane}: the local action {uses} is not in this repository ({path})"
            )
            continue
        problems += raw_problems(path, texts[path])
        runs = (yaml.safe_load(texts[path]) or {}).get("runs") or {}
        more, found = run_scripts(lane, runs.get("steps") or [], texts)
        scripts += more
        problems += found
    return scripts, problems


def flag_problems(lane, claude_args):
    try:
        words = claude_words(claude_args)
    except ValueError as error:
        return [f"{lane}: {error}"]
    allowed = LANES[lane]
    names = {word.split("=", 1)[0] for word in words if word.startswith("--")}
    problems = [
        f"{lane}: claude_args passes {flag}, which is not one of this lane's flags"
        for flag in sorted(names - allowed["flags"])
    ]
    # flag_values refuses a flag with no value, or written --flag=value.
    for flag in sorted(names & allowed["flags"]):
        try:
            flag_values(claude_args, flag)
        except ValueError as error:
            problems.append(f"{lane}: {error}")
    for flag, key in TOOL_FLAGS:
        try:
            rules = set(tool_rules(claude_args, flag))
        except ValueError as error:
            problems.append(f"{lane}: {error}")
            continue
        if rules - allowed[key]:
            problems.append(
                f"{lane}: {flag} adds {sorted(rules - allowed[key])}, which this "
                "lane does not list"
            )
        if allowed[key] - rules:
            problems.append(
                f"{lane}: {flag} drops {sorted(allowed[key] - rules)}, which this "
                "lane lists"
            )
    return problems


def env_problems(lane, document, job_name, job, step, texts):
    allowed = LANES[lane]
    container = job.get("container")
    scopes = (
        ("workflow", document.get("env")),
        ("job", job.get("env")),
        ("container", container.get("env") if isinstance(container, dict) else None),
        ("step", step.get("env")),
    )
    problems = []
    for scope, env in scopes:
        if env is None:
            continue
        if not isinstance(env, dict):
            problems.append(f"{lane}: the {scope} env is {env!r}, not a map of names")
            continue
        problems += [
            f"{lane}: the Claude step sees {name} from the {scope} env, which is not "
            "one of this lane's variables"
            for name in sorted(set(env) - allowed["env"])
        ]
    scripts, found = run_scripts(lane, job.get("steps") or [], texts)
    problems += found
    for path in sorted({p.rstrip(".") for s in scripts for p in SCRIPT.findall(s)}):
        if path in texts:
            scripts.append(texts[path])
        else:
            problems.append(
                f"{lane}: job {job_name} runs ci-workflows/{path}, which is not in "
                "this repository"
            )
    for script in scripts:
        for line in script.split("\n"):
            line = line.strip()
            if (
                "GITHUB_ENV" in line
                and not line.startswith("#")
                and line not in allowed["github_env"]
            ):
                problems.append(
                    f"{lane}: job {job_name} names $GITHUB_ENV in a line this lane "
                    f"does not list: {line!r}"
                )
    return problems


def all_problems(texts):
    problems = []
    for name, text in sorted(texts.items()):
        if name.startswith("scripts/"):
            continue
        document = yaml.safe_load(text) or {}
        found = [
            (job_name, job, step)
            for job_name, job in (document.get("jobs") or {}).items()
            for step in claude_steps(job or {})
        ]
        if name not in LANES:
            if found or claude_steps(document.get("runs") or {}):
                problems.append(
                    f"{name}: not a lane this test lists: add it to LANES, with what "
                    "its Claude step may hand the CLI"
                )
            continue
        problems += raw_problems(name, text)
        if len(found) != 1:
            problems.append(f"{name}: {len(found)} Claude steps in its jobs, not 1")
            continue
        job_name, job, step = found[0]
        with_ = step.get("with") or {}
        problems += [
            f"{name}: the Claude step takes the input {key!r}, which is not one of "
            "this lane's inputs"
            for key in sorted(set(with_) - LANES[name]["inputs"])
        ]
        # A step without claude_args fails test_claude_lanes_permission_mode.py.
        problems += flag_problems(name, str(with_.get("claude_args", "")))
        problems += env_problems(name, document, job_name, job, step, texts)
    missing = sorted(set(LANES) - set(texts))
    if missing:
        problems.append(f"lanes not found: {missing}")
    # A refused tool flag is reported for the flag and for its rules alike.
    return list(dict.fromkeys(problems))


def test_every_lane_hands_the_cli_only_what_it_lists():
    assert all_problems(lane_texts()) == []


def add_input(lane, line):
    """One more input on the lane's Claude step, just above claude_args."""

    def edit(texts):
        text = texts[lane]
        (key,) = re.finditer(r"^( +)claude_args: \|\n", text, flags=re.M)
        text = text[: key.start()] + key[1] + line + "\n" + text[key.start() :]
        return {**texts, lane: text}

    return edit


def after(lane, anchor, extra):
    return swap(lane, anchor, anchor + extra)


def replace_line(lane, start, line):
    """Rewrite the lane's one line that starts with `start` after its indent."""

    def edit(texts):
        lines = texts[lane].split("\n")
        (at,) = [i for i, text in enumerate(lines) if text.lstrip().startswith(start)]
        lines[at] = lines[at][: len(lines[at]) - len(lines[at].lstrip())] + line
        return {**texts, lane: "\n".join(lines)}

    return edit


NEW_LANE = "workflows/new-lane.yml"


def add_recased_lane(texts):
    texts = add_lane(texts)
    return swap(
        NEW_LANE, "anthropics/claude-code-action@", "Anthropics/Claude-Code-Action@"
    )(texts)


STEP_ENV = (
    "        env:\n"
    "          GIT_ATTR_SOURCE: ${{ github.event.pull_request.base.sha }}\n"
    "          # The CLI opens with the instructions and the PR's own material, not\n"
    "          # with the checkout's git status and the subjects of its last commits.\n"
    '          CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS: "1"\n'
    "        with:\n"
)
SCRATCH_WRITE = '          echo "VERIFIER_SCRATCH=${scratch}" >> "$GITHUB_ENV"\n'
UNLISTED_WRITE = (
    f"{VERIFIER}: job verify names $GITHUB_ENV in a line this lane does not list"
)
MUTANTS = {
    # Both skip hooks, so the redaction hook would never run.
    "--bare on the review lane": (
        after(REVIEW, LINE, "            --bare\n"),
        f"{REVIEW}: claude_args passes --bare,",
    ),
    "--safe-mode on the review lane": (
        after(REVIEW, LINE, "            --safe-mode\n"),
        f"{REVIEW}: claude_args passes --safe-mode,",
    ),
    "--bare written --bare=true": (
        after(VERIFIER, LINE, "            --bare=true\n"),
        f"{VERIFIER}: claude_args passes --bare,",
    ),
    # Allow rules that the lane's --allowedTools never names.
    "a settings JSON on the adversarial lane": (
        after(
            ADVERSARIAL,
            LINE,
            "            --settings "
            """'{"permissions":{"allow":["Bash(gh pr comment:*)"]}}'\n""",
        ),
        f"{ADVERSARIAL}: claude_args passes --settings,",
    ),
    "a settings JSON on the verifier lane": (
        after(
            VERIFIER,
            LINE,
            """            --settings '{"permissions":{"allow":["Bash(*)"]}}'\n""",
        ),
        f"{VERIFIER}: claude_args passes --settings,",
    ),
    "an MCP server on the adversarial lane": (
        after(ADVERSARIAL, LINE, """            --mcp-config '{"mcpServers":{}}'\n"""),
        f"{ADVERSARIAL}: claude_args passes --mcp-config,",
    ),
    "the other spelling of a listed flag": (
        after(VERIFIER, LINE, '            --allowed-tools "Bash(*)"\n'),
        f"{VERIFIER}: claude_args passes --allowed-tools,",
    ),
    "a listed flag written --flag=value": (
        after(REVIEW, LINE, "            --max-turns=500\n"),
        f"{REVIEW}: claude_args writes '--max-turns=500'",
    ),
    # The action reads it as null, which clears the turn cap.
    "a listed flag with no value": (
        after(REVIEW, LINE, "            --max-turns\n"),
        f"{REVIEW}: claude_args gives --max-turns no value",
    ),
    "claude_args the reader refuses": (
        after(REVIEW, LINE, "            --ba${X}re\n"),
        f"{REVIEW}: claude_args has a $",
    ),
    # The verifier keeps Read: its deny rules are what keep it out of /proc,
    # the home directory and the file tools.
    "the verifier's deny rules narrowed": (
        replace_line(VERIFIER, "--disallowedTools ", '--disallowedTools "Write"'),
        f"{VERIFIER}: --disallowedTools drops",
    ),
    "the verifier's deny rules emptied": (
        replace_line(VERIFIER, "--disallowedTools ", '--disallowedTools ""'),
        f"{VERIFIER}: claude_args gives --disallowedTools no value",
    ),
    # A second --allowedTools adds to the first.
    "a program runner allowed on the adversarial lane": (
        after(ADVERSARIAL, LINE, '            --allowedTools "Bash(python3:*)"\n'),
        f"{ADVERSARIAL}: --allowedTools adds ['Bash(python3:*)']",
    ),
    "a tool rule the reader refuses": (
        after(VERIFIER, LINE, '            --allowedTools "Bash(git diff:*"\n'),
        f"{VERIFIER}: claude_args gives --allowedTools the rule",
    ),
    "the settings input on the adversarial lane": (
        add_input(ADVERSARIAL, """settings: '{"permissions":{"allow":["Bash(*)"]}}'"""),
        f"{ADVERSARIAL}: the Claude step takes the input 'settings'",
    ),
    "show_full_output on the review lane": (
        add_input(REVIEW, 'show_full_output: "true"'),
        f"{REVIEW}: the Claude step takes the input 'show_full_output'",
    ),
    "CLAUDE_CODE_SIMPLE on the review job": (
        after(
            REVIEW,
            '      CLAUDE_CODE_VERSION: "2.1.355"\n',
            '      CLAUDE_CODE_SIMPLE: "1"\n',
        ),
        f"{REVIEW}: the Claude step sees CLAUDE_CODE_SIMPLE from the job env",
    ),
    "CLAUDE_CODE_SIMPLE on the review job's container": (
        after(
            REVIEW,
            '      CLAUDE_CODE_VERSION: "2.1.355"\n',
            '    container:\n      image: node:20\n      env:\n        CLAUDE_CODE_SIMPLE: "1"\n',
        ),
        f"{REVIEW}: the Claude step sees CLAUDE_CODE_SIMPLE from the container env",
    ),
    "CLAUDE_CODE_SAFE_MODE on the verifier's Claude step": (
        swap(
            VERIFIER,
            STEP_ENV,
            STEP_ENV.replace(
                "        with:\n",
                '          CLAUDE_CODE_SAFE_MODE: "1"\n        with:\n',
            ),
        ),
        f"{VERIFIER}: the Claude step sees CLAUDE_CODE_SAFE_MODE from the step env",
    ),
    "CLAUDE_CODE_SIMPLE on the adversarial workflow": (
        swap(ADVERSARIAL, "\njobs:\n", '\nenv:\n  CLAUDE_CODE_SIMPLE: "1"\njobs:\n'),
        f"{ADVERSARIAL}: the Claude step sees CLAUDE_CODE_SIMPLE from the workflow env",
    ),
    "the step's env as an expression": (
        swap(
            ADVERSARIAL,
            STEP_ENV,
            "        env: ${{ fromJSON(inputs.env) }}\n        with:\n",
        ),
        f"{ADVERSARIAL}: the step env is '${{{{ fromJSON(inputs.env) }}}}', not a map",
    ),
    "CLAUDE_CODE_SIMPLE through $GITHUB_ENV": (
        after(
            VERIFIER,
            SCRATCH_WRITE,
            '          echo "CLAUDE_CODE_SIMPLE=1" >> "$GITHUB_ENV"\n',
        ),
        UNLISTED_WRITE,
    ),
    "a second variable in the listed $GITHUB_ENV write": (
        swap(
            VERIFIER,
            SCRATCH_WRITE,
            "          nl=$'\\n'\n"
            + SCRATCH_WRITE.replace(
                "${scratch}", "${scratch}${nl}CLAUDE_CODE_SIMPLE=1"
            ),
        ),
        UNLISTED_WRITE,
    ),
    "CLAUDE_CODE_SIMPLE through $GITHUB_ENV in a local action the job uses": (
        after(
            GLOBS,
            "      run: |\n",
            '        echo "CLAUDE_CODE_SIMPLE=1" >> "$GITHUB_ENV"\n',
        ),
        UNLISTED_WRITE,
    ),
    # In the review lanes the job's workspace holds the pull request's checkout.
    "a local action from the job's workspace": (
        swap(
            VERIFIER,
            f"uses: {GLOBS_USES}\n",
            "uses: ./.github/actions/extract-high-risk-globs\n",
        ),
        f"{VERIFIER}: a step runs ./.github/actions/extract-high-risk-globs, which is "
        "not one of this lane's local actions",
    ),
    "CLAUDE_CODE_SIMPLE through $GITHUB_ENV in a script the job runs": (
        after(
            CLASSIFY,
            "#!/usr/bin/env bash\n",
            'echo "CLAUDE_CODE_SIMPLE=1" >> "$GITHUB_ENV"\n',
        ),
        UNLISTED_WRITE,
    ),
    "a script the job runs gone": (
        drop_lane(CLASSIFY),
        f"{VERIFIER}: job verify runs ci-workflows/{CLASSIFY}, which is not in this repository",
    ),
    "a listed local action gone": (
        drop_lane(GLOBS),
        f"{VERIFIER}: the local action {GLOBS_USES} is not in this repository",
    ),
    "U+0085 in a local action the job uses": (
        after(GLOBS, "      run: |\n", "        # a note" + chr(0x85) + "\n"),
        f"{GLOBS}: has the character U+0085",
    ),
    "U+0085 in a lane file": (
        swap(REVIEW, "\njobs:\n", "\n# a note" + chr(0x85) + "\njobs:\n"),
        f"{REVIEW}: has the character U+0085",
    ),
    "U+2028 in a lane file": (
        swap(VERIFIER, "\njobs:\n", "\n# a note" + chr(0x2028) + "\njobs:\n"),
        f"{VERIFIER}: has the character U+2028",
    ),
    "U+2029 in a lane file": (
        swap(ADVERSARIAL, "\njobs:\n", "\n# a note" + chr(0x2029) + "\njobs:\n"),
        f"{ADVERSARIAL}: has the character U+2029",
    ),
    "a new lane": (add_lane, f"{NEW_LANE}: not a lane this test lists"),
    # GitHub reads an action's owner and repository in any letter case.
    "a new lane in another letter case": (
        add_recased_lane,
        f"{NEW_LANE}: not a lane this test lists",
    ),
    "a second Claude step, through the action's base-action": (
        swap(
            VERIFIER,
            f"uses: {GLOBS_USES}\n",
            "uses: anthropics/claude-code-action/base-action@"
            "4411a9e9b0283becf4b924f7bce360fd7756c78c\n",
        ),
        f"{VERIFIER}: 2 Claude steps in its jobs, not 1",
    ),
    "a lane gone": (drop_lane(VERIFIER), f"lanes not found: ['{VERIFIER}']"),
    "a lane's Claude step gone": (
        swap(
            REVIEW,
            "uses: anthropics/claude-code-action@",
            "uses: anthropics/claude-code-action-fork@",
        ),
        f"{REVIEW}: 0 Claude steps in its jobs, not 1",
    ),
}


@pytest.mark.parametrize("mutant", sorted(MUTANTS))
def test_a_mutated_lane_fails_the_check_for_what_it_hands_the_cli(mutant):
    edit, expected = MUTANTS[mutant]
    problems = all_problems(edit(lane_texts()))
    assert any(expected in problem for problem in problems), problems
