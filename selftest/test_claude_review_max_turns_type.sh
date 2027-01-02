#!/usr/bin/env bash
# Guards the input TYPE of claude-review.yml's `max_turns`.
#
# `inputs.max_turns` is interpolated into `claude_args`, which the action parses as
# CLI arguments. Declared as `string` and passed on as it is, any calling repo can
# smuggle extra flags through it:
#
#   max_turns: "25 --allowedTools 'Bash(*),mcp__github__*'"
#
# That widens the tool allowlist of a workflow the entire fleet runs, from a
# per-repo caller file that no central review sees. `type: number` closes it at
# GitHub's input validation, before interpolation ever happens — a non-numeric
# value is rejected and the run never starts. (Since 2027-01-01 the expression has
# a floor of 100, which also reads such a string as 100. The type is the guard that
# stays if the floor goes.)
#
# Caught in review on ci-workflows#152, which originally shipped `type: string`
# with `default: "25"`.
#
# The default must also stay a BARE integer: GitHub rejects a quoted string
# literal as the default of a `number` input, and that failure mode is a
# startup_failure, which emits no check-run at all — so a required
# `review / Claude Review` context would simply never report and every PR in
# every calling repo would wedge on a check that cannot arrive.
#
# Run from the repo root:
#   bash selftest/test_claude_review_max_turns_type.sh
set -euo pipefail

WF=".github/workflows/claude-review.yml"
failed=0

fail() { echo "  FAIL: $*"; failed=1; }
pass() { echo "  ok: $*"; }

echo "== claude-review.yml max_turns input type =="

# The check, as a function of the workflow file, so that the negative
# controls at the end can run it on an edited copy.
check() {
python3 - "$1" <<'PY'
import re, sys, yaml

from selftest.claude_args import flag_values

path = sys.argv[1]
with open(path) as fh:
    doc = yaml.safe_load(fh)

# PyYAML parses the bare `on:` key as the boolean True.
trigger = doc.get("on", doc.get(True))
inputs = trigger["workflow_call"]["inputs"]

problems = []

if "max_turns" not in inputs:
    problems.append("max_turns input is missing entirely")
else:
    mt = inputs["max_turns"]

    if mt.get("type") != "number":
        problems.append(
            f"max_turns type is {mt.get('type')!r}, must be 'number' — "
            "without the floor, 'string' lets a caller inject extra CLI flags into claude_args"
        )

    default = mt.get("default")
    if not isinstance(default, int) or isinstance(default, bool):
        problems.append(
            f"max_turns default is {default!r} ({type(default).__name__}); a "
            "number input needs a bare integer, and a quoted default is a "
            "startup_failure that emits no check-run"
        )
    elif default != 100:
        problems.append(
            f"inputs.max_turns defaults to {default}, must be 100: should the floor go, "
            "the action would fail finished reviews with more turns than that"
        )

# The interpolation this all protects must still be the thing being fed, as
# claude-code-action reads the review step's claude_args
# (selftest/claude_args.py): no comment line, and a flag given twice keeps its
# last value. max_turns is a number input, so GitHub renders the ${{ }} to one
# word before the action reads it, and the reader refuses any other
# expression. Text the reader cannot vouch for (a flag with
# no value leaves the action no turn cap) counts as no cap.
claude = next((s for s in doc["jobs"]["review"]["steps"] if s.get("id") == "claude"), {})
args = re.sub(r"\$\{\{\s*(.*?)\s*\}\}", r"${{\1}}", str((claude.get("with") or {}).get("claude_args") or ""))
try:
    turns = flag_values(args, "--max-turns")
except ValueError as error:
    turns = f"nothing the reader can vouch for ({error})"
# The floor of 100: the action fails a finished review whose reported turns are over the
# cap, and claude-sonnet-5-6 reported up to 58 (the comment at --max-turns in the workflow).
if turns != ["${{inputs.max_turns>100&&inputs.max_turns||100}}"]:
    problems.append(
        f"the review step's claude_args gives --max-turns {turns}, as the action reads it; it must give "
        "`${{ inputs.max_turns>100&&inputs.max_turns||100 }}`, once. If the flag moved, move this guard with it"
    )

for p in problems:
    print(f"  FAIL: {p}")
sys.exit(1 if problems else 0)
PY
}

check "$WF" || failed=1

if [ "$failed" -eq 0 ]; then
  pass "max_turns is type: number with a bare-integer default, interpolated into claude_args"
fi

# ---- negative controls ---------------------------------------------------------------
# The interpolation counts only as claude-code-action reads claude_args (see
# selftest/claude_args.py): outside comment lines, and once, as the action
# keeps the last value of a flag given twice; and a flag with no value clears
# it. A search of the raw file passed each edit below.
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
control() { # control <what> <line> <what replaces it>
  python3 - "$WF" "$T/claude-review.yml" "$2" "$3" <<'PY'
import sys

source, target, old, new = sys.argv[1:]
text = open(source).read()
assert text.count("\n" + old + "\n") == 1, f"{old!r} is not one line of {source}; update the control"
open(target, "w").write(text.replace("\n" + old + "\n", "\n" + new + "\n"))
PY
  local out
  if out=$(check "$T/claude-review.yml" 2>&1); then
    fail "the check passed $1"
  elif [[ "$out" != *"inputs.max_turns"* ]]; then
    fail "the check failed $1 without naming inputs.max_turns: $out"
  else
    pass "the check fails $1"
  fi
}
TURNS='            --max-turns ${{ inputs.max_turns>100&&inputs.max_turns||100 }}'
control 'the old default of 25' '        default: 100' '        default: 25'
control 'the turn cap in a comment line' "$TURNS" '            # --max-turns ${{ inputs.max_turns>100&&inputs.max_turns||100 }}'
control 'the cap without its floor' "$TURNS" '            --max-turns ${{ inputs.max_turns }}'
control 'a second turn cap after it' "$TURNS" "$TURNS"$'\n''            --max-turns 500'
# The action reads a flag with no value as null, and null as no turn cap.
control 'a bare turn flag after it' "$TURNS" "$TURNS"$'\n''            --max-turns'
# GitHub renders every ${{ }} expression before the action reads claude_args;
# this one renders to nothing, and leaves a second turn cap, which wins.
control 'a second turn cap split by an expression' "$TURNS" \
  "$TURNS"$'\n'$'            "--max${{ \'\' }}-turns" 500'

echo
if [ "$failed" -ne 0 ]; then
  echo "FAILED"
  exit 1
fi
echo "PASSED"
