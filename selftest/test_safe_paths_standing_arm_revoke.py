"""A standing auto-merge arm must not survive a push that adds a gated path.

safe-paths-automerge.yml arms a PR while its diff is docs/tests-only, and
GitHub keeps that arm across later pushes by users with write access. A later
push that added a path the caller's .github/risk-paths.yml gates (or a tier-2
risk-regex path) together with any non-docs/tests file sent the classify step
down its defer branch: no reason, tiers 2 and 3 never ran, the revoke step
never fired, and the earlier arm merged the gated change once checks went
green. Found 2026-09-29 gating a fleet repo's docs/website/
(on one of its pull requests). claude-author-automerge does not cover a human-authored
PR: its revoke needs claude_authored == '1'.

Every case runs the job as Actions does: the SHIPPED steps in order, each
step's SHIPPED `if:` and `env:` expressions evaluated against the outputs of
the steps before it, and each run block executed against a gh stub that holds
one PR's state (files, labels, auto-merge arm) and answers every call with the
step's own --jq filter. Nothing here mirrors the workflow's wiring, so a
condition or an env mapping that drifts changes the verdict.

1. An armed docs-only human PR whose next push adds a caller-sensitive path
   and a src file loses its arm, as does one whose push adds a tier-2 path or
   a caller-blocked path with a src file.
2. A Dependabot PR keeps its arm, and the mixed branch neither reads the arm
   nor runs the classifier for it: a Dockerfile bump (the tier-2 arm
   dependabot-auto-merge places) and a workflow bump (caller-`blocked`; that
   workflow skips github_actions bumps, but the author test covers any arm).
   Control: the same workflow edit from a human loses its arm.
3. The all-safe path is unchanged: the shipped enable step arms a docs-only
   PR, a docs-only re-push keeps its arm, and the would-arm branch's tier-2
   and tier-3 holds still revoke.
4. No fight with a sibling's legitimate arm: a standard-class mixed diff keeps
   its arm; the bypass label releases tier 2 (claude-author's Option A) but
   not the caller's policy; the tier-2 verdict matches claude-author's regex,
   root .audit/ SQL exemption included; an unarmed PR costs one read and no
   classifier run. A Claude-authored PR's docs-only arm is revoked on tier 2
   too — claude-author's risk-tier branch only comments — and on tier 3.
5. Fail closed, as tier 3 does: an unreadable arm state counts as armed; a
   labeled run still revokes (it can cancel the push run); an unreadable
   risk-paths.yml, a classifier error, a failed Setup Node, or a crash of the
   classify step once it has seen an arm all revoke.
6. A crafted file name on the new branch cannot add an output key or inject a
   workflow command.
7. The revoke disarms as github-actions[bot], falling back to the PAT only when
   the bot cannot, so claude-author-automerge never reads it as a human's
   hold. Its ownership guard takes only a real SHA for a moved head (gh api
   prints an HTTP error's body to stdout), binds to the head classify read
   before listing (a stale re-run acts on the live head it classified; an
   unknown head never defers to the event's SHA), and re-checks before every
   disarm, so a head pushed mid-revoke keeps the arm a sibling gave it.
8. The enable step arms only a head that classify and tier 3 LISTED: a head
   that went A → B before either listing and back to A before the arm (where
   the pre-arm read and --match-head-commit see the event's head A again)
   is not armed on a verdict about B's files.
9. The enable step's removal of a bot's arm disarms the same way: as
   github-actions[bot], the PAT only after three refused attempts. When the
   step then stands down (here a push landed after its event), that removal
   is the PR's newest auto-merge event, and claude-author-automerge's own
   manual-hold step, run against the same PR, must not read it as a human's
   hold.
10. Codex round 2: an arm that rests on the bypass label rests on it as it
   stands right before the arm. A label a person removes, or a workflow
   token re-adds, while tier 3 runs (no run starts for either) is read again
   by the bypass re-read step, which holds; the revoke step then disarms a
   standing arm and the enable step does not arm. A re-read that fails or
   hangs does the same. And a classify step that fails or hangs once it has
   picked the docs/tests-only route revokes a standing arm, while one that
   fails before it picks a route still revokes nothing.
11. Codex round 3: the enable step judges the label once more right before
   its arm call, so an approval a person withdraws during its PAT probe, or a
   bot re-adds then, arms nothing and disarms a standing arm, as
   github-actions[bot]; a head that moves while it does keeps the arm placed
   for the newer head, as the revoke step leaves it. And the error path's
   would-arm marker is never set on a Dependabot PR, whose arm is
   dependabot-auto-merge's: a crash or a hung read in classify on a
   docs/tests-only Dependabot diff keeps that arm, while a positive tier-2
   hold still revokes it.
12. Codex round 4: the last look's own reads are slow (the timeline with
   every page, then the push time with its retries), so it ends in one fast
   read after them, with nothing slow before the arm call: an approval a
   person withdraws, or a bot removes and adds again, while it reads the push
   time arms nothing and disarms a standing arm as github-actions[bot]; a
   comment then still arms. And an enable step that fails or times out
   disarms: the revoke step now runs after it and counts its failure, behind
   the same head guard (a head that moved keeps the newer head's arm), while
   an enable step that succeeds leaves the revoke step skipped.
13. Codex round 5: the standing-arm route is marked before its first read,
   so an arm-state read that hangs until classify's timeout revokes a
   standing arm (not on a Dependabot PR, which never reaches that read; an
   unarmed PR still costs one read and no classifier run). And the last
   look's fast read starts at the last page its slow read saw entries on: on
   a timeline of exactly 200 events whose page 2 names a page 3 that comes
   back empty, two comments deleted from page 1 and the approval removed and
   added again by an app, which keep the total at 200, arm nothing; the same
   timeline unchanged arms. So does a page 1 of 60 entries that names a page
   2 its entries, invisible to the token, leave empty: the app's removal and
   re-add served on page 1 arm nothing, and unchanged it arms.
14. Codex round 6: the last look reads the API's clock right before its slow
   read, and a slow read holding a commit dated at or after that clock, or
   with a date that is not a UTC time, arms nothing: two comments deleted and
   an app's removal and re-add of the approval, placed before 197 commits
   dated in the future, leave the fast read's anchor page identical. A clock
   that cannot be read arms nothing either, and neither does a timeline entry
   the judging programs cannot read (an empty object, a label event with no
   label name), in the slow read or the fast one. Commits dated before the
   clock still arm.
"""

import json
import os
import re
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "safe-paths-automerge.yml"
CLASSIFY_MJS = ROOT / ".github" / "scripts" / "classify.mjs"
CLASSIFIER_DEPS = ROOT / ".github" / "scripts" / "classifier-deps.mjs"

DOC = yaml.safe_load(WORKFLOW.read_text())
# PyYAML reads the bare `on:` key as the boolean True (YAML 1.1).
TRIGGER = DOC.get("on", DOC.get(True))
INPUT_DEFAULTS = {
    name: spec.get("default", "")
    for name, spec in TRIGGER["workflow_call"]["inputs"].items()
}
STEPS = DOC["jobs"]["safe_paths_automerge"]["steps"]

REPO = "acme/fixture"
PR_NUMBER = 7
GITHUB_TOKEN = "ghs_stub"  # github.token: acts as github-actions[bot]
PAT = "pat_stub"  # secrets.automerge_pat: acts as the PAT's user
NEW_HEAD = "b" * 40  # a head pushed while a revoke is still retrying

# That pull request's shape: docs/website/** is the caller's own `sensitive:`
# entry, which neither fleet-wide tier knows about.
POLICY = """\
blocked:
  - 'ops/**'
  - '.github/workflows/**'
sensitive:
  - 'docs/website/**'
safe_test:
  - 'tests/**'
trivial:
  - 'docs/**'
"""

# ---------------------------------------------------------------------------
# GitHub expressions, for the subset this workflow uses. Anything outside it
# (`!`, a function call, indexing) raises, so a new construct in the workflow
# fails this test loudly instead of evaluating wrong.
# ---------------------------------------------------------------------------
_TOKEN = re.compile(
    r"\s*(?:"
    r"(?P<str>'(?:[^']|'')*')"
    r"|(?P<op>&&|\|\||==|!=|\(|\))"
    r"|(?P<func>always|success|failure|cancelled)\(\)"
    r"|(?P<name>[A-Za-z_][\w-]*(?:\.[\w-]+)*)"
    r")"
)
_STATUS = re.compile(r"\b(?:always|success|failure|cancelled)\(\)")
_WHOLE = re.compile(r"\A\$\{\{(.*)\}\}\Z", re.S)


def _translate(expr):
    expr = expr.strip()
    out, pos = [], 0
    while pos < len(expr):
        m = _TOKEN.match(expr, pos)
        if not m or m.end() == pos:
            raise ValueError(f"unsupported expression syntax at {expr[pos:]!r}")
        pos = m.end()
        if m["str"] is not None:
            out.append(repr(m["str"][1:-1].replace("''", "'")))
        elif m["op"]:
            out.append({"&&": " and ", "||": " or "}.get(m["op"], f" {m['op']} "))
        elif m["func"]:
            out.append(f"_{m['func']}()")
        elif m["name"] in ("true", "false", "null"):
            out.append({"true": "True", "false": "False", "null": "None"}[m["name"]])
        else:
            out.append(f"_get({m['name']!r})")
    return "".join(out)


def _evaluate(expr, ctx, prior_failed):
    def get(path):
        node = ctx
        for part in path.split("."):
            if not isinstance(node, dict) or part not in node:
                return ""
            node = node[part]
        return node

    scope = {
        "__builtins__": {},
        "_get": get,
        "_always": lambda: True,
        "_success": lambda: not prior_failed,
        "_failure": lambda: prior_failed,
        "_cancelled": lambda: False,
    }
    return eval(_translate(expr), scope)


def step_runs(step, ctx, prior_failed):
    """An `if:` without a status function carries an implicit success()."""
    cond = step.get("if")
    if cond is None:
        return not prior_failed
    value = bool(_evaluate(str(cond), ctx, prior_failed))
    return value if _STATUS.search(str(cond)) else value and not prior_failed


def step_env(step, ctx):
    env = {}
    for name, raw in (step.get("env") or {}).items():
        raw = str(raw)
        m = _WHOLE.match(raw.strip())
        if m:
            value = _evaluate(m[1], ctx, False)
        elif "${{" in raw:
            raise ValueError(f"{name}: an expression inside a string is not supported")
        else:
            value = raw
        if isinstance(value, bool):
            value = "true" if value else "false"
        env[name] = "" if value is None else str(value)
    return env


def parse_outputs(text):
    outputs, lines, i = {}, text.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        eq, heredoc = line.find("="), line.find("<<")
        if heredoc > 0 and (eq < 0 or heredoc < eq):
            name, delim = line[:heredoc], line[heredoc + 2 :]
            body, i = [], i + 1
            while i < len(lines) and lines[i] != delim:
                body.append(lines[i])
                i += 1
            outputs[name] = "\n".join(body)
        elif eq > 0:
            outputs[line[:eq]] = line[eq + 1 :]
        i += 1
    return outputs


# ---------------------------------------------------------------------------
# The gh stub: one pull request whose state lives in files under $STUB_DIR.
# Every read runs the caller's own --jq filter over API-shaped JSON; the arm is
# one piece of state seen through both the REST (`auto_merge`) and the GraphQL
# (`autoMergeRequest`) shapes, and only `gh pr merge` changes it. Each disarm
# is logged with the token that ran it, and each change of the arm lands on
# the PR's timeline under the actor that token stands for: the identity a
# disarm is recorded under decides whether claude-author-automerge will ever
# re-arm the PR (see claude_author_hold below).
# ---------------------------------------------------------------------------
GH_STUB = r"""#!/usr/bin/env bash
set -uo pipefail
d="$STUB_DIR"
printf '%s\n' "$*" >> "$d/calls.log"
filter=""
prev=""
for a in "$@"; do
  [ "$prev" = "--jq" ] && filter="$a"
  prev="$a"
done
out() { if [ -n "$filter" ]; then jq -r "$filter"; else cat; fi; }
arm=$(cat "$d/arm")
by=$(cat "$d/enabler")
case "${GH_TOKEN:-}" in
  "__BOT_TOKEN__") actor="github-actions[bot]" ;;
  "__PAT__") actor="pat-user" ;;
  *) actor="" ;;
esac
record() { # an auto-merge event on the PR's timeline, as this token's actor
  local n
  n=$(( $(cat "$d/clock") + 1 ))
  echo "$n" > "$d/clock"
  jq --arg event "$1" --arg login "$actor" \
    --arg at "$(printf '2026-09-30T10:%02d:%02dZ' $((n / 60)) $((n % 60)))" \
    '. + [{event: $event, created_at: $at, actor: {login: $login}}]' \
    "$d/timeline.json" > "$d/timeline.next" && mv "$d/timeline.next" "$d/timeline.json"
}
case "${1:-} ${2:-}" in
  "api --include")
    # The API's clock, read right before the last look's full timeline read:
    # the reply's Date header (api_clock, else after every event a case
    # records), or an HTTP error (clock_fails).
    [ "$*" = "api --include rate_limit" ] || { echo "gh-stub: unexpected call: $*" >&2; exit 64; }
    [ -e "$d/clock_fails" ] && { echo "gh: Internal Server Error (HTTP 500)" >&2; exit 1; }
    printf 'HTTP/2.0 200 OK\r\nDate: %s\r\n\r\n{"resources":{}}\n' \
      "$(cat "$d/api_clock" 2>/dev/null || echo 'Wed, 30 Sep 2026 12:00:00 GMT')"
    exit ;;
  "pr view")
    jq -n --arg arm "$arm" --arg by "$by" '{autoMergeRequest: (if $arm == "ON" then {enabledBy: {login: $by, is_bot: ($by == "github-actions[bot]")}} else null end)}' | out
    exit ;;
  "pr merge")
    [ -n "$actor" ] || { echo "gh-stub: GH_TOKEN is neither github.token nor the PAT: '${GH_TOKEN:-}'" >&2; exit 4; }
    case " $* " in
      *" --disable-auto "*)
        echo "${GH_TOKEN:-}" >> "$d/disable.log"
        if [ -e "$d/move_head_on_disarm" ]; then
          # A push lands mid-revoke and a sibling arms the new head.
          rm -f "$d/move_head_on_disarm"
          echo "__NEW_HEAD__" > "$d/head_sha"; echo ON > "$d/arm"
        fi
        if [ -e "$d/bot_cannot_disarm" ] && [ "${GH_TOKEN:-}" = "__BOT_TOKEN__" ]; then
          echo "gh: Resource not accessible by integration (HTTP 403)" >&2; exit 1
        fi
        [ "$(cat "$d/arm")" = ON ] && record auto_merge_disabled
        echo OFF > "$d/arm"; exit 0 ;;
      *" --auto "*)
        want=""; prev=""
        for a in "$@"; do [ "$prev" = "--match-head-commit" ] && want="$a"; prev="$a"; done
        [ "$want" = "$(cat "$d/head_sha")" ] || { echo "gh: head moved" >&2; exit 1; }
        echo arm >> "$d/arm.log"
        # Enabling on an armed PR keeps the original enabler (measured).
        if [ "$arm" != ON ]; then
          echo "$actor" > "$d/enabler"; record auto_squash_enabled
        fi
        echo ON > "$d/arm"; exit 0 ;;
    esac ;;
  "api user")
    if [ -e "$d/head_on_arm" ]; then
      # The enable step's first call: a push puts the event's head back.
      mv "$d/head_on_arm" "$d/head_sha"
    fi
    if [ -e "$d/label_events_on_user_probe.json" ]; then
      # The bypass label changes while the enable step probes the PAT, after
      # the bypass re-read step read it.
      jq -s '.[0] + .[1]' "$d/timeline.json" "$d/label_events_on_user_probe.json" > "$d/timeline.next" &&
        mv "$d/timeline.next" "$d/timeline.json"
      rm -f "$d/label_events_on_user_probe.json"
    fi
    [ -e "$d/labels_on_user_probe.json" ] && mv "$d/labels_on_user_probe.json" "$d/labels.json"
    [ -e "$d/move_head_after_user_probe" ] && mv "$d/move_head_after_user_probe" "$d/move_head_on_labels_read"
    if [ -e "$d/label_events_on_last_look_push_read.json" ]; then
      mv "$d/label_events_on_last_look_push_read.json" "$d/label_events_on_push_read.json"
    fi
    if [ -e "$d/labels_on_last_look_push_read.json" ]; then
      mv "$d/labels_on_last_look_push_read.json" "$d/labels_on_push_read.json"
    fi
    if [ -e "$d/comments_deleted_on_last_look_push_read" ]; then
      mv "$d/comments_deleted_on_last_look_push_read" "$d/comments_deleted_on_push_read"
    fi
    if [ -e "$d/timeline_after_user_probe" ]; then
      # From now on every timeline read fails, or hangs.
      touch "$d/timeline_$(cat "$d/timeline_after_user_probe")"; rm -f "$d/timeline_after_user_probe"
    fi
    echo '{"login": "pat-user", "type": "User"}' | out
    exit ;;
esac
url=""
for a in "$@"; do case "$a" in repos/* | /repos/*) url="${a#/}"; break ;; esac; done
case "$url" in
  "repos/__REPO__/pulls/__PR__/files"*)
    [ -e "$d/files_fail" ] && { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; }
    if [ -e "$d/move_head_on_listing" ]; then
      # A push lands just as the first listing is served.
      rm -f "$d/move_head_on_listing"; echo "__NEW_HEAD__" > "$d/head_sha"
    fi
    out < "$d/files.json"; exit ;;
  "repos/__REPO__/pulls/__PR__")
    case "$filter" in
      *auto_merge*)
        # classify's arm-state read. One that never answers ends the step
        # the way the timeline read's hang below does.
        [ -e "$d/arm_read_hangs" ] && kill -KILL 0
        [ -e "$d/arm_read_fails" ] && { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; } ;;
      .labels[].name)
        if [ -e "$d/move_head_on_labels_read" ]; then
          # The first label read after the enable step's PAT probe is its
          # last look: a push lands, and a person arms the new head.
          rm -f "$d/move_head_on_labels_read"
          echo "__NEW_HEAD__" > "$d/head_sha"; echo ON > "$d/arm"; echo octo-human > "$d/enabler"
        fi ;;
      .head.sha)
        # Real gh prints an HTTP error's JSON body to STDOUT, --jq or not
        # (gh 2.89), and exits 1. The first read is classify's; every later
        # one is tier 3's, the revoke step's or the enable step's.
        n=$(( $(cat "$d/head_reads" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$d/head_reads"
        if { [ "$n" -eq 1 ] && [ -e "$d/first_head_read_fails" ]; } ||
           { [ "$n" -gt 1 ] && [ -e "$d/later_head_reads_fail" ]; }; then
          echo '{"message":"Server Error","status":"502"}'
          echo "gh: Server Error (HTTP 502)" >&2; exit 1
        fi ;;
    esac
    jq -n --arg sha "$(cat "$d/head_sha")" --arg arm "$arm" --arg by "$by" --slurpfile labels "$d/labels.json" \
      '{head: {sha: $sha}, labels: $labels[0], auto_merge: (if $arm == "ON" then {enabled_by: {login: $by, type: (if $by == "github-actions[bot]" then "Bot" else "User" end)}, merge_method: "squash"} else null end)}' | out
    exit ;;
  "repos/__REPO__/issues/__PR__/labels"*)
    out < "$d/labels.json"; exit ;;
  "repos/__REPO__/issues/__PR__/timeline"*)
    if [ -e "$d/timeline_hangs" ]; then
      # A read that never answers. The runner kills a step at its
      # timeout-minutes, records a failure and keeps the outputs the step
      # wrote; run_job runs each step in a process group of its own, so this
      # ends the step the same way.
      kill -KILL 0
    fi
    [ -e "$d/timeline_fails" ] && { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; }
    # A page=N read gets the Nth page as GitHub serves it: 100 events a page,
    # or as many as page_sizes (a JSON array) gives the first pages; and,
    # with --include, the reply's headers: a Link header on every page of a
    # list that spans pages, naming the next page while there is one, which
    # link_<N> replaces (empty: no Link header).
    page=$(printf '%s\n' "$url" | sed -n 's/.*[?&]page=\([0-9][0-9]*\).*/\1/p')
    if [ -z "$page" ]; then
      out < "$d/timeline.json"; exit
    fi
    paged=$(jq -c --argjson p "$page" --argjson sizes "$(cat "$d/page_sizes" 2>/dev/null || echo '[]')" '
      length as $n
      | [foreach ($sizes + [range(30 + $n / 100) | 100])[] as $x (0; . + $x)] as $ends
      | {last: ([range($ends | length) | select($ends[.] >= $n)] | first + 1),
         body: .[(if $p > 1 then $ends[$p - 2] else 0 end):$ends[$p - 1]]}' "$d/timeline.json")
    body=$(printf '%s' "$paged" | jq -c .body)
    if [[ " $* " != *" --include "* ]]; then
      printf '%s\n' "$body" | out; exit
    fi
    last=$(printf '%s' "$paged" | jq .last)
    at="https://api.github.com/repositories/1/issues/__PR__/timeline?per_page=100&page"
    link=""
    if [ "$page" -lt "$last" ]; then link="<$at=$((page + 1))>; rel=\"next\", <$at=$last>; rel=\"last\""; fi
    if [ "$page" -gt 1 ]; then link="${link:+$link, }<$at=$((page - 1))>; rel=\"prev\", <$at=1>; rel=\"first\""; fi
    if [ -e "$d/link_$page" ]; then link=$(cat "$d/link_$page"); fi
    printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n'
    if [ -n "$link" ]; then printf 'Link: %s\r\n' "$link"; fi
    printf '\r\n%s' "$body"
    exit ;;
  "repos/__REPO__/activity?"*)
    if [ -e "$d/comments_deleted_on_push_read" ]; then
      # The first N comments are deleted while the enable step's last look
      # reads the push time; the events after them move back a place.
      jq --argjson n "$(cat "$d/comments_deleted_on_push_read")" \
        '[foreach .[] as $e (0; if $e.event == "commented" then . + 1 else . end;
            if $e.event == "commented" and . <= $n then empty else $e end)]' \
        "$d/timeline.json" > "$d/timeline.next" && mv "$d/timeline.next" "$d/timeline.json"
      rm -f "$d/comments_deleted_on_push_read"
    fi
    if [ -e "$d/label_events_on_push_read.json" ]; then
      # The bypass label changes while the enable step's last look reads the
      # push time, after it read the labels and the timeline. GitHub places
      # a commit by the date its maker set, so with events_before_commits the
      # new events land before the first commit, as they do before one dated
      # later than they are.
      if [ -e "$d/events_before_commits" ]; then
        jq -s '(.[0] | map(.event == "committed") | index(true) // length) as $i
          | .[0][:$i] + .[1] + .[0][$i:]' \
          "$d/timeline.json" "$d/label_events_on_push_read.json" > "$d/timeline.next"
      else
        jq -s '.[0] + .[1]' "$d/timeline.json" "$d/label_events_on_push_read.json" > "$d/timeline.next"
      fi && mv "$d/timeline.next" "$d/timeline.json"
      rm -f "$d/label_events_on_push_read.json"
    fi
    [ -e "$d/labels_on_push_read.json" ] && mv "$d/labels_on_push_read.json" "$d/labels.json"
    # The head branch's activity log: the live head, pushed before every
    # label event here (they are all at 09:00), so a person's label counts.
    jq -n --arg sha "$(cat "$d/head_sha")" \
      '[{after: $sha, timestamp: "2026-09-30T08:00:00Z", activity_type: "push"}]' | out
    exit ;;
  "repos/__REPO__/contents/.github/risk-paths.yml")
    if [ -e "$d/label_events_on_policy_read.json" ]; then
      # The bypass label changes while tier 3 runs, after classify read it.
      jq -s '.[0] + .[1]' "$d/timeline.json" "$d/label_events_on_policy_read.json" > "$d/timeline.next" &&
        mv "$d/timeline.next" "$d/timeline.json"
      rm -f "$d/label_events_on_policy_read.json"
    fi
    [ -e "$d/labels_on_policy_read.json" ] && mv "$d/labels_on_policy_read.json" "$d/labels.json"
    if [ -e "$d/timeline_on_policy_read" ]; then
      # From now on every timeline read fails, or hangs.
      touch "$d/timeline_$(cat "$d/timeline_on_policy_read")"; rm -f "$d/timeline_on_policy_read"
    fi
    if [ -e "$d/files_on_policy_read.json" ]; then
      # A push lands as tier 3 reads the policy, before its own listing.
      mv "$d/files_on_policy_read.json" "$d/files.json"; echo "__NEW_HEAD__" > "$d/head_sha"
    fi
    [ -e "$d/risk_500" ] && { echo "gh: Internal Server Error (HTTP 500)" >&2; exit 1; }
    [ -e "$d/risk.yml" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    printf '{"type":"file","encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "$d/risk.yml" | tr -d ' ')" "$(base64 < "$d/risk.yml" | tr -d '\n')"; exit ;;
  "repos/topcoder1/ci-workflows/contents/.github/scripts/classify.mjs")
    printf '{"type":"file","encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "$d/classify.mjs" | tr -d ' ')" "$(base64 < "$d/classify.mjs" | tr -d '\n')"; exit ;;
  "repos/topcoder1/ci-workflows/contents/.github/scripts/classifier-deps.mjs")
    printf '{"type":"file","encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "__DEPS__" | tr -d ' ')" "$(base64 < "__DEPS__" | tr -d '\n')"; exit ;;
esac
echo "gh-stub: unexpected call: $*" >&2
exit 64
"""


@dataclass
class PR:
    """One revision of the PR, as the event that runs the job sees it."""

    files: list
    head_sha: str = "a" * 40
    author: str = "octo-human"
    branch: str = "feature/docs"
    action: str = "synchronize"
    labels: tuple = ()
    armed: object = None  # True/False sets the arm; None keeps the stub's state
    armed_by_bot: bool = False  # that arm is github-actions[bot]'s, not the PAT user's
    policy: object = None  # risk-paths.yml text; None is a 404
    risk_500: bool = False
    arm_read_fails: bool = False
    arm_read_hangs: bool = False  # classify's arm-state read never answers
    setup_node_fails: bool = False
    classify_mjs: object = None  # replacement classifier source
    bot_cannot_disarm: bool = False  # GITHUB_TOKEN's --disable-auto is refused
    first_head_read_fails: bool = False  # classify's head read returns an HTTP error
    later_head_reads_fail: bool = False  # the revoke step's head reads do
    head_moves_on_disarm: bool = False  # NEW_HEAD lands, armed, during the revoke
    head_moves_on_listing: bool = False  # NEW_HEAD lands at classify's first listing
    event_head_sha: object = None  # the run's payload head when it differs (a re-run)
    classify_mktemp_fails: bool = False  # an unanticipated error inside classify
    head_returns_on_arm: bool = False  # the event's head returns before the arm
    files_on_policy_read: object = None  # NEW_HEAD lands with these files at tier 3
    label_events_on_policy_read: tuple = ()  # timeline events added at tier 3's policy read
    labels_on_policy_read: object = None  # the live labels from then on; None keeps them
    timeline_on_policy_read: object = None  # "fails" or "hangs": each timeline read from then on
    timeline_read_hangs: bool = False  # every timeline read hangs, classify's included
    label_events_on_user_probe: tuple = ()  # timeline events added at the enable step's PAT probe
    labels_on_user_probe: object = None  # the live labels from then on; None keeps them
    head_moves_on_last_look: bool = False  # NEW_HEAD lands, armed by a person, at the last look
    label_events_on_last_look_push_read: tuple = ()  # timeline events added at the last look's push-time read
    labels_on_last_look_push_read: object = None  # the live labels from then on; None keeps them
    timeline_after_user_probe: object = None  # "fails" or "hangs": each timeline read after the enable step's PAT probe
    files_read_fails: bool = False  # the changed-files listing returns an HTTP error
    comments_before: int = 0  # comments on the timeline before the label events
    comments_deleted_on_last_look_push_read: int = 0  # the first N comments deleted at the last look's push-time read
    commits_after: tuple = ()  # dates of commits on the timeline after the label events
    events_before_commits: bool = False  # the last look's push-time label events land before the first commit
    api_clock: object = None  # the Date header of the API's clock read; None is 30 Sep 2026 12:00:00 GMT
    clock_read_fails: bool = False  # the API's clock read returns an HTTP error
    timeline_page_sizes: tuple = ()  # how many events the first pages hold; 100 a page after them
    timeline_links: tuple = ()  # (page, Link header) pairs that replace GitHub's; "" for none


class Stub:
    def __init__(self, tmp):
        self.tmp = tmp
        self.dir = tmp / "stub"
        self.bin = tmp / "bin"
        self.dir.mkdir()
        self.bin.mkdir()
        gh = self.bin / "gh"
        gh.write_text(
            GH_STUB.replace("__REPO__", REPO)
            .replace("__PR__", str(PR_NUMBER))
            .replace("__DEPS__", str(CLASSIFIER_DEPS))
            .replace("__BOT_TOKEN__", GITHUB_TOKEN)
            .replace("__PAT__", PAT)
            .replace("__NEW_HEAD__", NEW_HEAD)
        )
        gh.chmod(0o755)
        # The steps back off with sleep between retries; the stub never
        # recovers, so waiting only slows the test.
        sleep = self.bin / "sleep"
        sleep.write_text("#!/usr/bin/env bash\nexit 0\n")
        sleep.chmod(0o755)
        # A mktemp that fails on demand: the way to crash a step at a chosen
        # point on every platform (BSD mktemp falls back from a missing TMPDIR).
        mktemp = self.bin / "mktemp"
        mktemp.write_text(
            "#!/usr/bin/env bash\n"
            '[ -n "${STUB_MKTEMP_FAILS:-}" ] && { echo "mktemp: stub failure" >&2; exit 1; }\n'
            f'exec {shutil.which("mktemp")} "$@"\n'
        )
        mktemp.chmod(0o755)
        (self.dir / "arm").write_text("OFF\n")
        (self.dir / "enabler").write_text("pat-user\n")
        (self.dir / "timeline.json").write_text("[]")
        (self.dir / "clock").write_text("0\n")
        self.runs = 0

    def record(self, event, login):
        """An auto-merge event on the PR's timeline, the way the stub adds one."""
        n = int((self.dir / "clock").read_text()) + 1
        (self.dir / "clock").write_text(f"{n}\n")
        timeline = json.loads((self.dir / "timeline.json").read_text())
        timeline.append(
            {
                "event": event,
                "created_at": f"2026-09-30T10:{n // 60:02d}:{n % 60:02d}Z",
                "actor": {"login": login},
            }
        )
        (self.dir / "timeline.json").write_text(json.dumps(timeline))

    def stage(self, pr):
        d = self.dir
        rows = []
        for entry in pr.files:
            if "=>" in entry:
                old, new = entry.split("=>", 1)
                rows.append(
                    {"filename": new, "previous_filename": old, "status": "renamed"}
                )
            else:
                rows.append({"filename": entry, "status": "modified"})
        (d / "files.json").write_text(json.dumps(rows))
        (d / "labels.json").write_text(json.dumps([{"name": n} for n in pr.labels]))
        # A person applied each label: the bypass label releases tier 2 only
        # then (the bot cases: selftest/test_safe_paths_risk_tier_hold.sh).
        timeline = json.loads((d / "timeline.json").read_text())
        timeline += [
            {
                "event": "commented",
                "created_at": "2026-09-30T08:30:00Z",
                "actor": {"login": "octo-human", "type": "User"},
            }
            for _ in range(pr.comments_before)
        ]
        timeline += [
            {
                "event": "labeled",
                "label": {"name": n},
                "created_at": "2026-09-30T09:00:00Z",
                "actor": {"login": "octo-human", "type": "User"},
            }
            for n in pr.labels
        ]
        timeline += [
            {
                "event": "committed",
                "sha": f"{i:040x}",
                "author": {"date": date},
                "committer": {"date": date},
            }
            for i, date in enumerate(pr.commits_after, 1)
        ]
        (d / "timeline.json").write_text(json.dumps(timeline))
        (d / "head_sha").write_text(pr.head_sha + "\n")
        if pr.armed is not None:
            was_armed = self.arm() == "ON"
            (d / "arm").write_text("ON\n" if pr.armed else "OFF\n")
            if pr.armed and not was_armed:
                # Armed on an earlier revision: through the PAT, or by
                # github-actions[bot] (a GITHUB_TOKEN arm).
                login = "github-actions[bot]" if pr.armed_by_bot else "pat-user"
                (d / "enabler").write_text(login + "\n")
                self.record("auto_squash_enabled", login)
        for name in (
            "risk.yml",
            "risk_500",
            "arm_read_fails",
            "arm_read_hangs",
            "bot_cannot_disarm",
            "first_head_read_fails",
            "later_head_reads_fail",
            "head_reads",
            "move_head_on_disarm",
            "move_head_on_listing",
            "head_on_arm",
            "files_on_policy_read.json",
            "label_events_on_policy_read.json",
            "labels_on_policy_read.json",
            "label_events_on_user_probe.json",
            "labels_on_user_probe.json",
            "move_head_after_user_probe",
            "move_head_on_labels_read",
            "label_events_on_last_look_push_read.json",
            "labels_on_last_look_push_read.json",
            "label_events_on_push_read.json",
            "labels_on_push_read.json",
            "timeline_after_user_probe",
            "comments_deleted_on_last_look_push_read",
            "comments_deleted_on_push_read",
            "events_before_commits",
            "api_clock",
            "clock_fails",
            "page_sizes",
            "timeline_on_policy_read",
            "timeline_hangs",
            "timeline_fails",
            "files_fail",
            "calls.log",
            "disable.log",
            "arm.log",
        ):
            (d / name).unlink(missing_ok=True)
        if pr.policy is not None:
            (d / "risk.yml").write_text(pr.policy)
        if pr.risk_500:
            (d / "risk_500").touch()
        if pr.arm_read_fails:
            (d / "arm_read_fails").touch()
        if pr.arm_read_hangs:
            (d / "arm_read_hangs").touch()
        if pr.bot_cannot_disarm:
            (d / "bot_cannot_disarm").touch()
        if pr.first_head_read_fails:
            (d / "first_head_read_fails").touch()
        if pr.later_head_reads_fail:
            (d / "later_head_reads_fail").touch()
        if pr.head_moves_on_disarm:
            (d / "move_head_on_disarm").touch()
        if pr.head_moves_on_listing:
            (d / "move_head_on_listing").touch()
        if pr.head_returns_on_arm:
            (d / "head_on_arm").write_text((pr.event_head_sha or pr.head_sha) + "\n")
        if pr.label_events_on_policy_read:
            (d / "label_events_on_policy_read.json").write_text(
                json.dumps(list(pr.label_events_on_policy_read))
            )
        if pr.labels_on_policy_read is not None:
            (d / "labels_on_policy_read.json").write_text(
                json.dumps([{"name": n} for n in pr.labels_on_policy_read])
            )
        if pr.timeline_on_policy_read is not None:
            (d / "timeline_on_policy_read").write_text(pr.timeline_on_policy_read)
        if pr.label_events_on_user_probe:
            (d / "label_events_on_user_probe.json").write_text(
                json.dumps(list(pr.label_events_on_user_probe))
            )
        if pr.labels_on_user_probe is not None:
            (d / "labels_on_user_probe.json").write_text(
                json.dumps([{"name": n} for n in pr.labels_on_user_probe])
            )
        if pr.head_moves_on_last_look:
            (d / "move_head_after_user_probe").touch()
        if pr.label_events_on_last_look_push_read:
            (d / "label_events_on_last_look_push_read.json").write_text(
                json.dumps(list(pr.label_events_on_last_look_push_read))
            )
        if pr.labels_on_last_look_push_read is not None:
            (d / "labels_on_last_look_push_read.json").write_text(
                json.dumps([{"name": n} for n in pr.labels_on_last_look_push_read])
            )
        if pr.timeline_after_user_probe is not None:
            (d / "timeline_after_user_probe").write_text(pr.timeline_after_user_probe)
        if pr.comments_deleted_on_last_look_push_read:
            (d / "comments_deleted_on_last_look_push_read").write_text(
                f"{pr.comments_deleted_on_last_look_push_read}\n"
            )
        if pr.events_before_commits:
            (d / "events_before_commits").touch()
        if pr.api_clock is not None:
            (d / "api_clock").write_text(pr.api_clock + "\n")
        if pr.clock_read_fails:
            (d / "clock_fails").touch()
        for link in d.glob("link_*"):
            link.unlink()
        if pr.timeline_page_sizes:
            (d / "page_sizes").write_text(json.dumps(list(pr.timeline_page_sizes)))
        for page, link in pr.timeline_links:
            (d / f"link_{page}").write_text(link)
        if pr.timeline_read_hangs:
            (d / "timeline_hangs").touch()
        if pr.files_read_fails:
            (d / "files_fail").touch()
        if pr.files_on_policy_read is not None:
            moved = pr.files_on_policy_read
            rows = [{"filename": f, "status": "modified"} for f in moved]
            (d / "files_on_policy_read.json").write_text(json.dumps(rows))
        (d / "classify.mjs").write_text(
            pr.classify_mjs if pr.classify_mjs is not None else CLASSIFY_MJS.read_text()
        )

    def arm(self):
        return (self.dir / "arm").read_text().strip()

    def lines(self, name):
        path = self.dir / name
        return path.read_text().splitlines() if path.exists() else []


def context(pr, steps):
    return {
        "github": {
            "token": GITHUB_TOKEN,
            "repository": REPO,
            "event": {
                "action": pr.action,
                "repository": {"default_branch": "main"},
                "pull_request": {
                    "number": PR_NUMBER,
                    "draft": False,
                    "html_url": f"https://github.com/{REPO}/pull/{PR_NUMBER}",
                    "user": {"login": pr.author},
                    "head": {
                        "sha": pr.event_head_sha or pr.head_sha,
                        "ref": pr.branch,
                        "repo": {"full_name": REPO},
                    },
                    "base": {"ref": "main"},
                },
            },
        },
        "inputs": dict(INPUT_DEFAULTS),
        "secrets": {"automerge_pat": PAT},
        "steps": steps,
    }


@dataclass
class Job:
    steps: dict
    logs: dict
    arm: str
    disarmed_by: list  # the token each --disable-auto ran with, in order
    arms: int
    calls: list

    @property
    def disables(self):
        return len(self.disarmed_by)

    def out(self, step_id):
        return self.steps.get(step_id, {}).get("outputs", {})

    def verdict(self, step_id):
        """A step's outputs minus `classified_head`, the SHA a listing step
        (classify, tier 3) read before listing: the verdict alone, which the
        cases compare exactly."""
        return {k: v for k, v in self.out(step_id).items() if k != "classified_head"}

    def outcome(self, step_id):
        return self.steps.get(step_id, {}).get("outcome")

    def reads(self, needle):
        return sum(needle in call for call in self.calls)

    def __str__(self):
        parts = [f"arm={self.arm} disarmed_by={self.disarmed_by} arms={self.arms}"]
        for key, state in self.steps.items():
            parts.append(f"  {key}: {state['outcome']} {state['outputs']}")
        parts.append("  gh calls:")
        parts.extend(f"    {c}" for c in self.calls)
        for key, log in self.logs.items():
            parts.append(f"  --- {key} log ---")
            parts.extend(f"    {line}" for line in log.splitlines())
        return "\n".join(parts)


def run_job(stub, pr):
    stub.runs += 1
    work = stub.tmp / f"run{stub.runs}"
    work.mkdir()
    stub.stage(pr)
    steps, logs, prior_failed = {}, {}, False
    for index, step in enumerate(STEPS):
        key = step.get("id") or step["name"]
        ctx = context(pr, steps)
        if not step_runs(step, ctx, prior_failed):
            steps[key] = {"outcome": "skipped", "outputs": {}}
            continue
        if "uses" in step:
            failed = pr.setup_node_fails and step.get("id") == "setup_node"
            steps[key] = {"outcome": "failure" if failed else "success", "outputs": {}}
        else:
            step_dir = work / f"step{index}"
            step_dir.mkdir()
            script = step_dir / "run.sh"
            script.write_text(step["run"])
            output = step_dir / "github_output"
            output.write_text("")
            env = {
                "PATH": f"{stub.bin}{os.pathsep}{os.environ['PATH']}",
                "HOME": os.environ.get("HOME", str(step_dir)),
                "TMPDIR": str(step_dir),
                "GITHUB_OUTPUT": str(output),
                "GITHUB_STEP_SUMMARY": str(step_dir / "summary.md"),
                "GITHUB_REPOSITORY": REPO,
                "STUB_DIR": str(stub.dir),
            }
            env.update(step_env(step, ctx))
            if pr.classify_mktemp_fails and key == "classify":
                env["STUB_MKTEMP_FAILS"] = "1"
            proc = subprocess.run(
                ["bash", "-e", str(script)],
                env=env,
                cwd=step_dir,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=120,
                start_new_session=True,
            )
            logs[key] = proc.stdout + proc.stderr
            steps[key] = {
                "outcome": "success" if proc.returncode == 0 else "failure",
                "outputs": parse_outputs(output.read_text()),
            }
        prior_failed = prior_failed or steps[key]["outcome"] == "failure"
    return Job(
        steps=steps,
        logs=logs,
        arm=stub.arm(),
        disarmed_by=stub.lines("disable.log"),
        arms=len(stub.lines("arm.log")),
        calls=stub.lines("calls.log"),
    )


REVOKE = next(s["name"] for s in STEPS if s["name"].startswith("Revoke auto-merge"))
# The enable step's key in a Job: its id, or its name if it has none.
ENABLE = next(s.get("id") or s["name"] for s in STEPS if s["name"] == "Enable auto-merge")

CA_DOC = yaml.safe_load(
    (ROOT / ".github" / "workflows" / "claude-author-automerge.yml").read_text()
)
CA_INPUTS = {
    name: spec.get("default", "")
    for name, spec in CA_DOC.get("on", CA_DOC.get(True))["workflow_call"]["inputs"].items()
}
CA_HOLD = next(s for s in CA_DOC["jobs"]["automerge"]["steps"] if s.get("id") == "hold")


def claude_author_hold(stub):
    """claude-author-automerge's SHIPPED "Check manual hold" step, run against
    this stub's PR the way that workflow's next run would. Its verdict decides
    whether it ever arms a Claude-authored PR again: its enable step needs
    hold != '1', and a disable by anyone but github-actions[bot] as the
    newest auto-merge event reads as a human's durable hold."""
    stub.runs += 1
    step_dir = stub.tmp / f"run{stub.runs}-hold"
    step_dir.mkdir()
    script = step_dir / "run.sh"
    script.write_text(CA_HOLD["run"])
    output = step_dir / "github_output"
    output.write_text("")
    ctx = {
        "github": {
            "token": GITHUB_TOKEN,
            "repository": REPO,
            "event": {"pull_request": {"number": PR_NUMBER}},
        },
        "inputs": CA_INPUTS,
        "steps": {},
    }
    env = {
        "PATH": f"{stub.bin}{os.pathsep}{os.environ['PATH']}",
        "HOME": os.environ.get("HOME", str(step_dir)),
        "TMPDIR": str(step_dir),
        "GITHUB_OUTPUT": str(output),
        "GITHUB_REPOSITORY": REPO,
        "STUB_DIR": str(stub.dir),
        **step_env(CA_HOLD, ctx),
    }
    proc = subprocess.run(
        ["bash", "-e", str(script)],
        env=env,
        cwd=step_dir,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=120,
    )
    assert proc.returncode == 0, (
        f"claude-author's hold step failed:\n{proc.stdout}{proc.stderr}"
    )
    return parse_outputs(output.read_text())


def armed_by_a_docs_only_revision(tmp_path):
    """Revision 1 — docs-only, armed by the SHIPPED enable step."""
    stub = Stub(tmp_path)
    first = run_job(
        stub, PR(["docs/runbooks/restore.md"], head_sha="1" * 40, policy=POLICY)
    )
    assert first.arms == 1 and first.arm == "ON" and first.disables == 0, (
        f"the docs-only revision must be armed here:\n{first}"
    )
    return stub


# ---------------------------------------------------------------------------
# 1. The gap: a push that adds a gated path AND a src file revokes the arm.
# ---------------------------------------------------------------------------
@pytest.mark.parametrize(
    "push, policy, step_id, verdict",
    [
        pytest.param(
            ["docs/runbooks/restore.md", "docs/website/pricing.md", "src/x.py"],
            POLICY,
            "classifier_hold",
            {"hold": "1", "reason": "classifier-hold"},
            id="caller-sensitive",
        ),
        pytest.param(
            ["src/auth/login.py", "src/x.py"],
            None,
            "classify",
            {
                "all_safe": "0",
                "standing_arm_route": "1",
                "standing_arm_check": "1",
                "reason": "standing-arm-risk-tier",
            },
            id="tier-2-regex",
        ),
        pytest.param(
            ["ops/rotate.sh", "src/x.py"],
            POLICY,
            "classifier_hold",
            {"hold": "1", "reason": "classifier-hold"},
            id="caller-blocked",
        ),
    ],
)
def test_a_push_adding_a_gated_path_and_src_revokes_the_docs_only_arm(
    tmp_path, push, policy, step_id, verdict
):
    stub = armed_by_a_docs_only_revision(tmp_path)
    job = run_job(stub, PR(push, head_sha="2" * 40, policy=policy))
    assert job.arm == "OFF" and job.disables >= 1, (
        f"the arm from the docs-only revision survived a push adding a gated path:\n{job}"
    )
    assert job.outcome(REVOKE) == "success", (
        f"the revoke step did not finish clean:\n{job}"
    )
    assert job.verdict(step_id) == verdict, f"unexpected {step_id} outputs:\n{job}"


# ---------------------------------------------------------------------------
# 2. Dependabot: its arm belongs to dependabot-auto-merge.
# ---------------------------------------------------------------------------
@pytest.mark.parametrize(
    "files, policy",
    [
        pytest.param([".github/workflows/ci.yml"], POLICY, id="workflow-bump"),
        pytest.param(["Dockerfile"], None, id="docker-bump"),
    ],
)
def test_a_dependabot_bump_keeps_dependabot_auto_merges_arm(tmp_path, files, policy):
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            files,
            author="dependabot[bot]",
            branch="dependabot/github_actions/actions/checkout-7",
            armed=True,
            policy=policy,
        ),
    )
    assert job.arm == "ON" and job.disables == 0, (
        f"dependabot-auto-merge's arm was revoked:\n{job}"
    )
    assert job.verdict("classify") == {"all_safe": "0"}, (
        f"unexpected classify outputs:\n{job}"
    )
    assert job.reads("auto_merge") == 0 and job.reads("/contents/") == 0, (
        f"the mixed branch read the arm or ran the classifier on a Dependabot PR:\n{job}"
    )


def test_the_same_workflow_bump_from_a_human_loses_its_arm(tmp_path):
    """Control for the Dependabot case: the author, not the path, spares it."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR([".github/workflows/ci.yml"], armed=True, policy=POLICY))
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a human's workflow edit kept its arm:\n{job}"
    )


# ---------------------------------------------------------------------------
# 3. The all-safe path is unchanged.
# ---------------------------------------------------------------------------
def test_the_all_safe_path_still_arms_and_keeps_its_arm(tmp_path):
    stub = Stub(tmp_path)
    fresh = run_job(stub, PR(["docs/guide.md", "tests/test_guide.py"], policy=POLICY))
    assert fresh.arms == 1 and fresh.arm == "ON" and fresh.disables == 0, (
        f"a docs/tests-only PR was not armed:\n{fresh}"
    )
    assert fresh.verdict("classify") == {"would_arm_route": "1", "renames_safe": "1", "risk_released": "0", "all_safe": "1"}, str(
        fresh
    )
    # The arm does not rest on the bypass label, so it is not read again.
    assert fresh.outcome("bypass_recheck") == "skipped", str(fresh)
    assert fresh.verdict("classifier_hold") == {"hold": "0"}, str(fresh)
    assert fresh.reads("auto_merge") == 0, (
        f"the would-arm branch read the arm state:\n{fresh}"
    )

    repush = run_job(
        stub, PR(["docs/guide.md", "docs/faq.md"], head_sha="3" * 40, policy=POLICY)
    )
    assert repush.arm == "ON" and repush.disables == 0, (
        f"a docs-only re-push lost its arm:\n{repush}"
    )


@pytest.mark.parametrize(
    "files, policy, step_id, verdict",
    [
        pytest.param(
            ["docs/website/pricing.md"],
            POLICY,
            "classifier_hold",
            {"hold": "1", "reason": "classifier-hold"},
            id="tier-3",
        ),
        pytest.param(
            ["docs/decisions/0007-cache.md"],
            None,
            "classify",
            {"would_arm_route": "1", "all_safe": "0", "reason": "risk-tier-hold"},
            id="tier-2",
        ),
    ],
)
def test_the_would_arm_branch_still_revokes_its_holds(
    tmp_path, files, policy, step_id, verdict
):
    stub = Stub(tmp_path)
    job = run_job(stub, PR(files, armed=True, policy=policy))
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a docs-only hold kept a standing arm:\n{job}"
    )
    assert job.verdict(step_id) == verdict, f"unexpected {step_id} outputs:\n{job}"


# ---------------------------------------------------------------------------
# 4. No fight with a sibling's legitimate arm.
# ---------------------------------------------------------------------------
def test_a_standard_mixed_diff_keeps_a_siblings_arm(tmp_path):
    """claude-author-automerge arms standard-class diffs; this must not undo that."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["src/x.py", "docs/notes.md"],
            branch="claude/refactor",
            armed=True,
            policy=POLICY,
        ),
    )
    assert job.arm == "ON" and job.disables == 0, (
        f"a sibling's standard-class arm was revoked:\n{job}"
    )
    assert job.verdict("classify") == {
        "all_safe": "0",
        "standing_arm_route": "1",
        "standing_arm_check": "1",
    }, str(job)
    assert job.verdict("classifier_hold") == {"hold": "0"}, str(job)


def test_the_bypass_label_releases_the_tier_2_verdict_only(tmp_path):
    label = INPUT_DEFAULTS["risk_bypass_label"]
    stub = Stub(tmp_path)
    released = run_job(
        stub, PR(["src/auth/login.py", "src/x.py"], labels=(label,), armed=True)
    )
    assert released.arm == "ON" and released.disables == 0, (
        f"the bypass label did not release the tier-2 verdict (claude-author's Option A):\n{released}"
    )
    assert released.verdict("classify") == {
        "all_safe": "0",
        "standing_arm_route": "1",
        "standing_arm_check": "1",
    }, str(released)

    held = run_job(
        stub,
        PR(
            ["docs/website/pricing.md", "src/x.py"],
            labels=(label,),
            armed=True,
            policy=POLICY,
        ),
    )
    assert held.arm == "OFF" and held.disables >= 1, (
        f"the bypass label released the caller's own risk-paths.yml verdict:\n{held}"
    )


@pytest.mark.parametrize(
    "sql, kept",
    [
        pytest.param(".audit/2026-09-30/harness.sql", True, id="root-audit-exempt"),
        pytest.param("sub/.audit/harness.sql", False, id="nested-audit-not-exempt"),
        pytest.param(
            ".audit/auth/harness.sql", False, id="other-pattern-still-applies"
        ),
    ],
)
def test_the_tier_2_verdict_keeps_the_siblings_audit_sql_exemption(tmp_path, sql, kept):
    """claude-author-automerge's risk step skips `.*\\.sql$` for root .audit/
    evidence SQL (a fleet pull request, 2026-08-26) and applies every other pattern; the
    verdict here must agree, or it revokes what the source regex calls safe."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR([sql, "scripts/audit.py"], armed=True))
    if kept:
        assert job.arm == "ON" and job.disables == 0, str(job)
    else:
        assert job.arm == "OFF" and job.disables >= 1, str(job)


def test_an_unarmed_mixed_diff_costs_one_read_and_no_classifier_run(tmp_path):
    stub = Stub(tmp_path)
    job = run_job(
        stub, PR(["docs/website/pricing.md", "src/x.py"], armed=False, policy=POLICY)
    )
    assert job.disables == 0 and job.arm == "OFF", str(job)
    assert job.verdict("classify") == {"all_safe": "0", "standing_arm_route": "1"}, str(job)
    assert job.reads("auto_merge") == 1, f"expected exactly one arm-state read:\n{job}"
    assert job.reads("/contents/") == 0, (
        f"the classifier ran with nothing to revoke:\n{job}"
    )
    assert job.outcome("classifier_hold") == "skipped", str(job)


def test_a_labeled_run_still_revokes(tmp_path):
    """A run for an event that brings no content (a caller subscribed to
    `labeled`) cancels an in-flight push run through the concurrency group, so
    skipping the check there would drop that run's revoke."""
    stub = Stub(tmp_path)
    job = run_job(
        stub, PR(["src/auth/login.py", "src/x.py"], action="labeled", armed=True)
    )
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a labeled run left a gated diff armed:\n{job}"
    )


def test_a_claude_authored_prs_docs_only_arm_is_revoked_on_tier_2(tmp_path):
    """claude-author-automerge's risk-tier branch only comments, so on a
    Claude-authored PR nothing else revokes the arm this workflow placed on
    its docs-only revision. With the bypass label it stays: claude-author
    arms that diff itself (Option A)."""
    stub = Stub(tmp_path)
    first = run_job(
        stub,
        PR(
            ["docs/runbooks/restore.md"], head_sha="1" * 40, branch="claude/rotate-keys"
        ),
    )
    assert first.arm == "ON", str(first)
    job = run_job(
        stub,
        PR(
            ["src/auth/login.py", "src/x.py"],
            head_sha="2" * 40,
            branch="claude/rotate-keys",
        ),
    )
    assert job.arm == "OFF" and job.disarmed_by == [GITHUB_TOKEN], (
        f"a Claude-authored PR kept its docs-only arm on a tier-2 push:\n{job}"
    )

    # claude-author-automerge re-armed it under the bypass label.
    labeled = run_job(
        stub,
        PR(
            ["src/auth/login.py", "src/x.py"],
            head_sha="3" * 40,
            branch="claude/rotate-keys",
            labels=(INPUT_DEFAULTS["risk_bypass_label"],),
            armed=True,
        ),
    )
    assert labeled.arm == "ON" and labeled.disables == 0, str(labeled)


def test_tier_3_still_revokes_on_a_claude_authored_pr(tmp_path):
    """No sibling arms past blocked/sensitive, whoever wrote the PR."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["docs/website/pricing.md", "src/x.py"],
            branch="claude/pricing-copy",
            armed=True,
            policy=POLICY,
        ),
    )
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a Claude-authored PR kept its arm on a caller-sensitive diff:\n{job}"
    )


# ---------------------------------------------------------------------------
# 5. Fail closed, the way tier 3 does.
# ---------------------------------------------------------------------------
def test_an_unreadable_arm_state_counts_as_armed(tmp_path):
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["docs/website/pricing.md", "src/x.py"],
            armed=True,
            arm_read_fails=True,
            policy=POLICY,
        ),
    )
    assert job.arm == "OFF" and job.disables >= 1, (
        f"an unreadable arm state skipped the check:\n{job}"
    )
    assert job.out("classify").get("standing_arm_check") == "1", str(job)


@pytest.mark.parametrize(
    "fault, reason",
    [
        pytest.param({"risk_500": True}, "rules-unreadable", id="rules-unreadable"),
        pytest.param(
            {"classify_mjs": "process.stdout.write('bogus\\n');\n"},
            "classifier-enum",
            id="classifier-enum",
        ),
    ],
)
def test_a_tier_3_error_on_this_route_revokes(tmp_path, fault, reason):
    stub = Stub(tmp_path)
    job = run_job(
        stub, PR(["src/x.py", "docs/notes.md"], armed=True, policy=POLICY, **fault)
    )
    assert job.verdict("classifier_hold") == {"hold": "1", "reason": reason}, str(job)
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a tier-3 error left the arm standing:\n{job}"
    )


def test_a_classify_failure_on_this_route_revokes(tmp_path):
    """Once the step has seen an arm standing, a crash in it must not strand
    the arm: nothing after a failed step runs but the always() revoke."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(["src/auth/login.py", "src/x.py"], armed=True, classify_mktemp_fails=True),
    )
    assert job.outcome("classify") == "failure", str(job)
    assert job.out("classify").get("standing_arm_check") == "1", str(job)
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a classify failure after the arm read left the arm standing:\n{job}"
    )


def test_a_failed_setup_node_on_this_route_revokes(tmp_path):
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["src/x.py", "docs/notes.md"],
            armed=True,
            policy=POLICY,
            setup_node_fails=True,
        ),
    )
    assert job.outcome("classifier_hold") == "skipped", str(job)
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a failed Setup Node left the arm standing:\n{job}"
    )


# ---------------------------------------------------------------------------
# 6. PR-controlled file names on the new branch.
# ---------------------------------------------------------------------------
def test_a_crafted_file_name_cannot_steer_the_new_branch(tmp_path):
    bs = "\\"
    crafted = f"src/auth/x{bs}n::notice::injected{bs}nall_safe=1{bs}nEOF.py"
    stub = Stub(tmp_path)
    job = run_job(stub, PR([crafted, "src/x.py"], armed=True))
    assert job.verdict("classify") == {
        "all_safe": "0",
        "standing_arm_route": "1",
        "standing_arm_check": "1",
        "reason": "standing-arm-risk-tier",
    }, str(job)
    log = job.logs["classify"].splitlines()
    assert not any(line.startswith("::notice::injected") for line in log), str(job)
    assert "all_safe=1" not in log, str(job)
    assert job.arm == "OFF", str(job)


# ---------------------------------------------------------------------------
# 7. The revoke is recorded as github-actions[bot].
# ---------------------------------------------------------------------------
def test_the_revoke_disarms_as_github_actions_not_the_pat_user(tmp_path):
    """claude-author-automerge reads a disarm by any actor but
    github-actions[bot] as a human's durable hold and never re-arms after one,
    so a revoke recorded as the PAT user would strand a Claude-authored PR that
    later clears every gate."""
    stub = armed_by_a_docs_only_revision(tmp_path)
    job = run_job(stub, PR(["src/auth/login.py", "src/x.py"], head_sha="2" * 40))
    assert job.arm == "OFF" and job.disarmed_by == [GITHUB_TOKEN], (
        f"the revoke did not disarm as github-actions[bot] alone:\n{job}"
    )


def test_the_revoke_falls_back_to_the_pat_when_the_bot_cannot_disarm(tmp_path):
    stub = armed_by_a_docs_only_revision(tmp_path)
    job = run_job(
        stub,
        PR(
            ["src/auth/login.py", "src/x.py"], head_sha="2" * 40, bot_cannot_disarm=True
        ),
    )
    assert job.arm == "OFF" and job.outcome(REVOKE) == "success", (
        f"the arm survived a refused bot disarm:\n{job}"
    )
    assert job.disarmed_by[-1] == PAT and set(job.disarmed_by[:-1]) == {GITHUB_TOKEN}, (
        f"expected bot attempts, then the PAT:\n{job}"
    )


def test_an_error_body_from_the_head_read_does_not_skip_the_revoke(tmp_path):
    """gh api prints an HTTP error's JSON body to stdout even with --jq (gh
    2.89, measured), so the ownership guard must not take that body for a
    moved head and exit without disarming. classify's read succeeds here, so
    the guard has a head to compare the body with."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(["src/auth/login.py", "src/x.py"], armed=True, later_head_reads_fail=True),
    )
    assert job.out("classify").get("classified_head") == "a" * 40, str(job)
    assert job.arm == "OFF" and job.disables >= 1, (
        f"an unreadable head read skipped the revoke:\n{job}"
    )


def test_the_revoke_stops_when_the_head_moves_mid_revoke(tmp_path):
    """A push that lands while the revoke retries hands the decision to the new
    head's own run: no later attempt, the PAT fallback included, may disarm the
    arm a sibling placed on that head."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["src/auth/login.py", "src/x.py"],
            armed=True,
            bot_cannot_disarm=True,
            head_moves_on_disarm=True,
        ),
    )
    assert job.arm == "ON" and PAT not in job.disarmed_by, (
        f"the revoke disarmed the newer head's arm:\n{job}"
    )
    assert job.outcome(REVOKE) == "success", str(job)


def test_a_stale_re_run_revokes_for_the_head_it_classified(tmp_path):
    """Re-running an older head's run cancels the current head's in-flight run
    (per-PR concurrency, cancel-in-progress), so the re-run is the only run
    left. It classifies the LIVE diff; binding its revoke to its payload's
    old SHA made it read "head moved" and skip, leaving the arm on the gated
    head."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["src/auth/login.py", "src/x.py"],
            head_sha="1" * 40,  # the live head: the gated push
            event_head_sha="0" * 40,  # the re-run's payload: the docs-only head
            armed=True,
        ),
    )
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a stale re-run skipped the revoke on the head it classified:\n{job}"
    )
    assert job.out("classify").get("classified_head") == "1" * 40, str(job)


def test_a_push_during_classification_defers_to_the_newer_heads_run(tmp_path):
    """classify reads the head BEFORE listing, so a push that lands during
    the listing leaves the live head different from the classified one, and
    the revoke defers to that push's own run instead of acting on a verdict
    that may describe either head."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(["src/auth/login.py", "src/x.py"], armed=True, head_moves_on_listing=True),
    )
    assert job.out("classify").get("classified_head") == "a" * 40, str(job)
    assert job.arm == "ON" and job.disables == 0, (
        f"the revoke acted on a head pushed after classification began:\n{job}"
    )


def test_an_unknown_classified_head_never_defers_to_the_event_sha(tmp_path):
    """The same stale re-run with only classify's head read failing: the
    event's old SHA is no evidence of a later push, so the revoke must not
    read the recovered live head as "moved" and skip."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["src/auth/login.py", "src/x.py"],
            head_sha="1" * 40,
            event_head_sha="0" * 40,
            armed=True,
            first_head_read_fails=True,
        ),
    )
    assert "classified_head" not in job.out("classify"), str(job)
    assert job.arm == "OFF" and job.disables >= 1, (
        f"an unknown classified head deferred to the event's stale SHA:\n{job}"
    )


# ---------------------------------------------------------------------------
# 8. The arm binds to the heads the gates listed, not only to the event's.
# ---------------------------------------------------------------------------
def test_a_head_that_came_back_is_not_armed_on_a_verdict_about_another(tmp_path):
    """A → B → A. The event's head A carries a src change; B, a [skip ci]
    revert of it that starts no run to cancel this one, is the head while
    classify lists, so the verdict is all-safe; A is pushed back before the
    enable step. Its pre-arm read and --match-head-commit both see A, the
    event's head, so binding only to that armed a revision whose diff this
    run never classified."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["docs/guide.md"],  # B's diff, which is what classify lists
            head_sha="2" * 40,  # B, the live head while classify runs
            event_head_sha="1" * 40,  # A, the event's head
            head_returns_on_arm=True,  # A is back as the enable step starts
        ),
    )
    assert job.arms == 0 and job.arm == "OFF", (
        f"the run armed its event's head on a verdict about another head's files:\n{job}"
    )
    assert job.verdict("classify") == {"would_arm_route": "1", "renames_safe": "1", "risk_released": "0", "all_safe": "1"}, str(job)
    assert job.out("classify").get("classified_head") == "2" * 40, str(job)
    assert job.outcome(ENABLE) == "success", str(job)


def test_a_head_that_moved_during_tier_3_is_not_armed_on_its_verdict(tmp_path):
    """The same shape around tier 3. classify lists A, the event's head, whose
    one file is caller-sensitive docs (tiers 1 and 2 pass it); B, clean docs,
    lands as tier 3 reads the policy, so tier 3 lists and clears B; A is back
    before the enable step. Unbound, the run armed A, a revision the caller's
    own risk-paths.yml gates."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["docs/website/pricing.md"],  # A: `sensitive:` under POLICY
            policy=POLICY,
            files_on_policy_read=["docs/guide.md"],  # B lands as tier 3 starts
            head_returns_on_arm=True,  # A is back as the enable step starts
        ),
    )
    assert job.arms == 0 and job.arm == "OFF", (
        f"the run armed a caller-gated revision on tier 3's verdict about another head:\n{job}"
    )
    assert job.out("classify").get("classified_head") == "a" * 40, str(job)
    assert job.verdict("classifier_hold") == {"hold": "0"}, str(job)
    assert job.out("classifier_hold").get("classified_head") == NEW_HEAD, str(job)
    assert job.outcome(ENABLE) == "success", str(job)


# ---------------------------------------------------------------------------
# 9. The enable step's own disarm is recorded as github-actions[bot] too.
# ---------------------------------------------------------------------------
def test_removing_a_bots_arm_before_a_stand_down_is_not_a_human_hold(tmp_path):
    """A bot's arm (a GITHUB_TOKEN arm from before the attribution gate)
    merges as the bot, so the enable step removes it before its head read.
    When the step then stands down instead of arming as the PAT user, because
    a push landed after this run's event, that removal is the PR's newest
    auto-merge event. On a Claude-authored PR, claude-author-automerge's run
    for the new head reads it with its manual-hold step, which takes a
    disable by anyone but github-actions[bot] for a human's durable hold."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["docs/runbooks/restore.md"],
            head_sha="2" * 40,  # the live head
            event_head_sha="1" * 40,  # this run's event: the push before it
            branch="claude/rotate-keys",
            armed=True,
            armed_by_bot=True,
            policy=POLICY,
        ),
    )
    hold = claude_author_hold(stub)
    assert hold == {"hold": "0", "reason": ""}, (
        f"the enable step's removal of the bot's arm {job.disarmed_by} read as "
        f"a human's hold ({hold}), so claude-author-automerge never re-arms "
        f"the PR:\n{job}"
    )
    assert job.arm == "OFF" and job.arms == 0, str(job)
    assert job.disarmed_by == [GITHUB_TOKEN], str(job)

    # Control: the same hold step does hold on a human's disable.
    stub.record("auto_squash_enabled", "pat-user")
    stub.record("auto_merge_disabled", "octo-human")
    assert claude_author_hold(stub) == {
        "hold": "1",
        "reason": "timeline:human-disable-newest",
    }


def test_the_bot_arm_removal_falls_back_to_the_pat_when_the_bot_cannot(tmp_path):
    """The revoke step's fallback: the PAT only after the bot's attempts, and
    verified like them, so the removal stays fail-closed."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            ["docs/runbooks/restore.md"],
            armed=True,
            armed_by_bot=True,
            bot_cannot_disarm=True,
            policy=POLICY,
        ),
    )
    assert job.disarmed_by == [GITHUB_TOKEN] * 3 + [PAT], (
        f"expected three attempts as github-actions[bot], then the PAT:\n{job}"
    )
    assert job.arm == "ON" and job.arms == 1, (
        f"the bot's arm was not replaced by the PAT user's:\n{job}"
    )
    assert (stub.dir / "enabler").read_text().strip() == "pat-user", str(job)


# ---------------------------------------------------------------------------
# 10. Codex round 2 (2026-12-08).
# ---------------------------------------------------------------------------
BYPASS = INPUT_DEFAULTS["risk_bypass_label"]
TIER_2_DOCS = ["docs/decisions/0007-cache.md"]  # docs/tests-only, and tier-2


def bypass_event(event, login, kind, at):
    return {
        "event": event,
        "label": {"name": BYPASS},
        "created_at": f"2026-09-30T{at}Z",
        "actor": {"login": login, "type": kind},
    }


# While tier 3 runs, a person removes the approval the classify step read and
# a workflow token adds it back; or the person only removes it. Neither starts
# a run when the caller does not subscribe to `unlabeled`.
RE_ADDED_BY_A_BOT = (
    bypass_event("unlabeled", "octo-human", "User", "09:30:00"),
    bypass_event("labeled", "github-actions[bot]", "Bot", "09:31:00"),
)
REMOVED_BY_A_PERSON = (bypass_event("unlabeled", "octo-human", "User", "09:30:00"),)


@pytest.mark.parametrize("armed", [False, True], ids=["unarmed", "armed-earlier"])
@pytest.mark.parametrize(
    "events, labels",
    [
        pytest.param(RE_ADDED_BY_A_BOT, None, id="a-bot-re-added-it"),
        pytest.param(REMOVED_BY_A_PERSON, (), id="a-person-removed-it"),
    ],
)
def test_a_bypass_that_changed_during_tier_3_does_not_arm(tmp_path, events, labels, armed):
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            armed=armed,
            label_events_on_policy_read=events,
            labels_on_policy_read=labels,
        ),
    )
    assert job.arms == 0 and job.arm == "OFF", (
        f"armed on an approval that changed after the classify step read it:\n{job}"
    )
    if armed:
        assert job.disarmed_by[:1] == [GITHUB_TOKEN], (
            f"the standing arm was not revoked as github-actions[bot]:\n{job}"
        )
    assert job.out("classify").get("risk_released") == "1", (
        f"the classify step did not release on the person's add it read:\n{job}"
    )
    assert job.verdict("bypass_recheck") == {"hold": "1", "reason": "bypass-recheck"}, str(
        job
    )
    assert job.outcome(ENABLE) == "skipped", str(job)


def test_an_unchanged_bypass_is_read_again_and_arms(tmp_path):
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, labels=(BYPASS,)))
    assert job.verdict("classify") == {
        "would_arm_route": "1",
        "renames_safe": "1",
        "risk_released": "1",
        "all_safe": "1",
    }, str(job)
    assert job.verdict("bypass_recheck") == {"hold": "0"}, str(job)
    assert job.arms == 1 and job.arm == "ON" and job.disables == 0, str(job)
    assert job.reads("/timeline") == 4 and job.reads("/activity") == 3, (
        "expected one timeline and one push-time read each in classify, the re-read"
        " and the enable step's last look, and one more timeline read in the last"
        f" look's fast read after its push-time read:\n{job}"
    )
    # Control for the error revoke after the enable step: an enable step that
    # succeeds leaves it skipped, and the arm it placed standing.
    assert job.outcome(ENABLE) == "success" and job.outcome(REVOKE) == "skipped", str(job)


@pytest.mark.parametrize("mode, outcome", [("fails", "success"), ("hangs", "failure")])
def test_a_re_read_that_fails_or_hangs_revokes_and_does_not_arm(tmp_path, mode, outcome):
    stub = Stub(tmp_path)
    job = run_job(
        stub, PR(TIER_2_DOCS, labels=(BYPASS,), armed=True, timeline_on_policy_read=mode)
    )
    assert job.arms == 0 and job.arm == "OFF" and job.disables >= 1, (
        f"a re-read that {mode} left the arm standing:\n{job}"
    )
    assert job.out("classify").get("risk_released") == "1", str(job)
    assert job.outcome("bypass_recheck") == outcome, str(job)
    assert job.outcome(REVOKE) == "success", str(job)


def test_a_tier_2_read_that_hangs_on_the_would_arm_route_revokes(tmp_path):
    """The classify step reads the label's history only for a tier-2 hit, on a
    docs/tests-only diff here. That read hangs until the step's timeout, which
    ends the step with no all_safe and no reason; an arm an earlier head was
    given must not outlive a release nobody could check."""
    stub = Stub(tmp_path)
    job = run_job(
        stub, PR(TIER_2_DOCS, labels=(BYPASS,), armed=True, timeline_read_hangs=True)
    )
    assert job.arm == "OFF" and job.disables >= 1 and job.arms == 0, (
        f"a hung tier-2 read left the earlier head's arm standing:\n{job}"
    )
    assert job.outcome("classify") == "failure", str(job)
    assert job.verdict("classify") == {"would_arm_route": "1"}, str(job)
    assert job.outcome(REVOKE) == "success", str(job)


def test_a_classify_crash_on_the_would_arm_route_revokes(tmp_path):
    stub = Stub(tmp_path)
    job = run_job(stub, PR(["docs/guide.md"], armed=True, classify_mktemp_fails=True))
    assert job.arm == "OFF" and job.disables >= 1, (
        f"a classify crash on the docs/tests-only route left the arm standing:\n{job}"
    )
    assert job.outcome("classify") == "failure", str(job)
    assert job.verdict("classify") == {"would_arm_route": "1"}, str(job)


def test_a_classify_failure_before_it_picks_a_route_revokes_nothing(tmp_path):
    """The exclusion the error path keeps: before a route is picked the diff
    may carry source files, and a sibling's legitimate arm must not be revoked
    on a PR this workflow never had a view on."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(["docs/guide.md"], armed=True, files_read_fails=True))
    assert job.outcome("classify") == "failure", str(job)
    assert "would_arm_route" not in job.out("classify"), str(job)
    assert job.outcome(REVOKE) == "skipped", str(job)
    assert job.arm == "ON" and job.disables == 0, str(job)


# ---------------------------------------------------------------------------
# 11. Codex round 3 (2026-12-08).
# ---------------------------------------------------------------------------
@pytest.mark.parametrize("armed", [False, True], ids=["unarmed", "armed-earlier"])
@pytest.mark.parametrize(
    "events, labels",
    [
        pytest.param(RE_ADDED_BY_A_BOT, None, id="a-bot-re-added-it"),
        pytest.param(REMOVED_BY_A_PERSON, (), id="a-person-removed-it"),
    ],
)
def test_a_bypass_that_changed_during_the_pat_probe_does_not_arm(
    tmp_path, events, labels, armed
):
    """The bypass re-read step read the approval, then the enable step probes
    the PAT (and may remove a bot's arm, and reads the head) before its arm
    call, and any of those can stall. A withdrawal in that time starts no run,
    so the enable step reads the label once more right before the arm."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            armed=armed,
            label_events_on_user_probe=events,
            labels_on_user_probe=labels,
        ),
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, (
        f"the bypass re-read step did not clear the approval it read:\n{job}"
    )
    assert job.arms == 0 and job.arm == "OFF", (
        f"armed on an approval that changed during the enable step:\n{job}"
    )
    # One disarm, as github-actions[bot], armed or not: like the revoke step's,
    # it is idempotent, and its first attempt verifies OFF.
    assert job.disarmed_by == [GITHUB_TOKEN], (
        f"the standing arm was not revoked as github-actions[bot]:\n{job}"
    )
    assert job.outcome(ENABLE) == "success", str(job)


@pytest.mark.parametrize(
    "labels",
    [pytest.param(None, id="approval-kept"), pytest.param((), id="approval-withdrawn")],
)
def test_a_head_that_moves_during_the_last_look_keeps_the_newer_heads_arm(tmp_path, labels):
    """A push that lands while the enable step reads the label once more
    leaves this run's head without a push time (the head branch's newest
    activity names the new head), so the last look does not clear the arm,
    and it disarms. It reads the head before every disarm attempt, as the
    revoke step does: a moved head stands down, and the arm a person placed
    for the new head stays, for that head's own run to judge."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            labels_on_user_probe=labels,
            head_moves_on_last_look=True,
        ),
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, (
        f"the bypass re-read step did not clear the approval it read:\n{job}"
    )
    assert job.arms == 0, f"armed although the head moved:\n{job}"
    assert job.disarmed_by == [] and job.arm == "ON", (
        f"the last look disarmed the arm placed for the newer head:\n{job}"
    )
    assert job.outcome(ENABLE) == "success", str(job)


DEPENDABOT = {"author": "dependabot[bot]", "branch": "dependabot/npm_and_yarn/docs-tool-2"}


@pytest.mark.parametrize(
    "files, fault",
    [
        pytest.param(["docs/guide.md"], {"classify_mktemp_fails": True}, id="a-crash"),
        pytest.param(
            TIER_2_DOCS,
            {"labels": (BYPASS,), "timeline_read_hangs": True},
            id="a-hung-tier-2-read",
        ),
    ],
)
def test_a_classify_failure_on_a_dependabot_docs_diff_keeps_its_arm(tmp_path, files, fault):
    """The would-arm route carries a Dependabot PR too, and
    dependabot-auto-merge arms it on the same event. A classify step that fails
    on that route, before it has any verdict, must not revoke that arm: the
    marker is the standing-arm route's ownership test, which spares Dependabot."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(files, armed=True, **DEPENDABOT, **fault))
    assert job.outcome("classify") == "failure", str(job)
    assert "would_arm_route" not in job.out("classify"), str(job)
    assert job.outcome(REVOKE) == "skipped", str(job)
    assert job.arm == "ON" and job.disables == 0, (
        f"a classify failure revoked dependabot-auto-merge's arm:\n{job}"
    )


DOCS_UPDATE = ["docs/package.json", "docs/package-lock.json"]


@pytest.mark.parametrize("armed", [False, True], ids=["unarmed", "armed-by-its-own-lane"])
def test_a_dependabot_docs_update_is_never_armed_here(tmp_path, armed):
    """An arm from here merged the major versions dependabot-auto-merge had
    left for a person, as github-actions[bot], so no workflow ran on main:
    two of them broke a caller's docs build and main stayed green."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(DOCS_UPDATE, armed=armed, **DEPENDABOT))
    assert job.out("classify").get("all_safe") == "1", str(job)
    assert job.outcome(ENABLE) == "skipped" and job.arms == 0, (
        f"safe-paths armed a Dependabot PR:\n{job}"
    )
    # A skipped enable step is not a failed one: the other lane's arm stays.
    assert job.outcome(REVOKE) == "skipped" and job.disables == 0, str(job)
    assert job.arm == ("ON" if armed else "OFF"), str(job)


def test_the_same_docs_update_from_a_person_is_still_armed(tmp_path):
    """Control: the author, not the files, keeps the step from arming."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(DOCS_UPDATE))
    assert job.outcome(ENABLE) == "success" and job.arms == 1, str(job)
    assert job.arm == "ON" and job.disables == 0, str(job)


DEPENDABOT_LANE = yaml.safe_load(
    (ROOT / ".github" / "workflows" / "dependabot-auto-merge.yml").read_text()
)
DEPENDABOT_ARM = next(
    s
    for s in DEPENDABOT_LANE["jobs"]["auto-merge"]["steps"]
    if "gh pr merge --auto" in s.get("run", "")
)


@pytest.mark.parametrize(
    "bump, allow_minor, arms",
    [("patch", True, True), ("minor", True, True), ("minor", False, False), ("major", True, False)],
    ids=["patch", "minor", "minor-not-allowed", "major"],
)
def test_dependabots_own_lane_leaves_major_versions_for_a_person(bump, allow_minor, arms):
    """The rule the two tests above lean on. With safe-paths out of the way,
    only this condition keeps a major docs update that only Dependabot has
    touched from merging itself. (claude-author-automerge may arm one of any
    version that carries a Claude commit or its override label.) It does not
    keep two patch or minor updates apart: each merges on checks that ran
    without the other, and main's own docs build is what shows a clash."""
    ctx = {
        "inputs": {"allow_minor": allow_minor},
        "steps": {
            "meta": {
                "outputs": {
                    "package-ecosystem": "npm_and_yarn",
                    "update-type": f"version-update:semver-{bump}",
                }
            }
        },
    }
    assert step_runs(DEPENDABOT_ARM, ctx, False) is arms


def test_a_tier_2_hold_on_a_dependabot_docs_diff_still_revokes(tmp_path):
    """Control: only the error path is narrowed. A positive tier-2 verdict on a
    docs/tests-only Dependabot diff still revokes, as before."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, armed=True, **DEPENDABOT))
    assert job.out("classify").get("reason") == "risk-tier-hold", str(job)
    assert job.arm == "OFF" and job.disarmed_by[:1] == [GITHUB_TOKEN], str(job)


@pytest.mark.parametrize("tier", ["blocked", "sensitive"])
def test_a_tier_3_hold_on_a_dependabot_docs_update_still_revokes(tmp_path, tier):
    """Never arming a Dependabot PR is no reason to skip tier 3 on one: the
    caller's own policy still takes the other lane's arm away."""
    stub = Stub(tmp_path)
    policy = f"{tier}:\n  - docs/**\n"
    job = run_job(stub, PR(DOCS_UPDATE, armed=True, policy=policy, **DEPENDABOT))
    assert job.arm == "OFF" and job.disarmed_by[:1] == [GITHUB_TOKEN], str(job)


def test_the_job_itself_still_runs_on_a_dependabot_pr():
    """run_job() does not evaluate the job's own `if:`. Moving the author
    condition there would lose both revokes above and fail no other test."""
    assert DOC["jobs"]["safe_paths_automerge"]["if"] == (
        "github.event.pull_request.draft == false"
    )


# ---------------------------------------------------------------------------
# 12. Codex round 4: the last look ends in one fast read after its slow ones,
#     and a failed or timed-out enable step disarms through the revoke step.
# ---------------------------------------------------------------------------
@pytest.mark.parametrize("armed", [False, True], ids=["unarmed", "armed-earlier"])
@pytest.mark.parametrize(
    "events, labels",
    [
        pytest.param(RE_ADDED_BY_A_BOT, None, id="a-bot-re-added-it"),
        pytest.param(REMOVED_BY_A_PERSON, (), id="a-person-removed-it"),
    ],
)
def test_a_bypass_that_changed_during_the_last_looks_push_read_does_not_arm(
    tmp_path, events, labels, armed
):
    """The last look reads the labels, then the timeline, then the push time
    with its retries, its slowest read. Before round 4 nothing was read after
    it, so a withdrawal, or a bot's removal and re-add, while it ran armed; the
    fast read after it sees the change."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            armed=armed,
            label_events_on_last_look_push_read=events,
            labels_on_last_look_push_read=labels,
        ),
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, (
        f"the bypass re-read step did not clear the approval it read:\n{job}"
    )
    assert job.arms == 0 and job.arm == "OFF", (
        f"armed on an approval that changed while the last look read the push time:\n{job}"
    )
    assert job.disarmed_by == [GITHUB_TOKEN], (
        f"the standing arm was not revoked as github-actions[bot]:\n{job}"
    )
    assert job.outcome(ENABLE) == "success", str(job)


def test_a_comment_during_the_last_looks_push_read_still_arms(tmp_path):
    """Control: only a change to the approval counts in the fast read."""
    stub = Stub(tmp_path)
    comment = {
        "event": "commented",
        "id": 77,
        "created_at": "2026-09-30T09:30:00Z",
        "actor": {"login": "octo-human", "type": "User"},
    }
    job = run_job(
        stub, PR(TIER_2_DOCS, labels=(BYPASS,), label_events_on_last_look_push_read=(comment,))
    )
    assert job.arms == 1 and job.arm == "ON" and job.disables == 0, str(job)


@pytest.mark.parametrize(
    "mode, outcome, revoke",
    [("fails", "success", "skipped"), ("hangs", "failure", "success")],
)
def test_an_enable_step_that_fails_or_times_out_disarms(tmp_path, mode, outcome, revoke):
    """A timeline read in the last look that fails is the step's own: it does
    not arm, and disarms in the step. One that hangs until the step's timeout
    fails the step, and before round 4 nothing ran after it (the revoke step
    ran before it), so an arm an earlier run placed stayed standing. The
    revoke step now runs after the enable step and counts its failure."""
    stub = Stub(tmp_path)
    job = run_job(
        stub, PR(TIER_2_DOCS, labels=(BYPASS,), armed=True, timeline_after_user_probe=mode)
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, str(job)
    assert job.outcome(ENABLE) == outcome, str(job)
    assert job.outcome(REVOKE) == revoke, str(job)
    assert job.arms == 0 and job.arm == "OFF" and job.disarmed_by[:1] == [GITHUB_TOKEN], (
        f"an enable step whose timeline read {mode} left the arm standing:\n{job}"
    )


def test_an_enable_step_that_times_out_after_a_push_keeps_the_newer_heads_arm(tmp_path):
    """Control for the head guard: a push lands, and a person arms the new
    head, as the last look starts; its timeline read then hangs. The revoke
    step runs for the failed enable step, reads the head, finds it moved, and
    stands down: that arm belongs to the new head's run."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            head_moves_on_last_look=True,
            timeline_after_user_probe="hangs",
        ),
    )
    assert job.outcome(ENABLE) == "failure", str(job)
    assert job.outcome(REVOKE) == "success", str(job)
    assert job.disarmed_by == [] and job.arm == "ON", (
        f"the error revoke disarmed the arm placed for the newer head:\n{job}"
    )


# ---------------------------------------------------------------------------
# 13. Codex round 5 (2026-12-08): the standing-arm route is marked before its
#     first read, and the last look's fast read starts at a page its slow read
#     saw entries on.
# ---------------------------------------------------------------------------
def test_a_hung_arm_state_read_on_the_standing_arm_route_revokes(tmp_path):
    """The standing-arm route reads the PR's auto-merge state first. A read
    that hung until classify's timeout ended the step before it wrote
    standing_arm_check, the only marker the revoke step counted there, so an
    arm an earlier revision was given outlived checks that never ran."""
    stub = Stub(tmp_path)
    job = run_job(
        stub, PR(["src/auth/login.py", "src/x.py"], armed=True, arm_read_hangs=True)
    )
    assert job.outcome("classify") == "failure", str(job)
    assert job.arm == "OFF" and job.disarmed_by[:1] == [GITHUB_TOKEN], (
        f"a hung arm-state read left the arm standing:\n{job}"
    )
    assert job.out("classify").get("standing_arm_route") == "1", str(job)
    assert "standing_arm_check" not in job.out("classify"), str(job)
    assert job.outcome("classifier_hold") == "skipped", str(job)


def test_a_dependabot_pr_never_reaches_the_arm_state_read(tmp_path):
    """Control: the marker comes after round 3's Dependabot exclusion, so a
    Dependabot PR's mixed diff reads no arm state, is not marked, and keeps
    dependabot-auto-merge's arm."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(["src/auth/login.py", "src/x.py"], armed=True, arm_read_hangs=True, **DEPENDABOT),
    )
    assert job.outcome("classify") == "success", str(job)
    assert "standing_arm_route" not in job.out("classify"), str(job)
    assert job.reads("auto_merge") == 0, str(job)
    assert job.arm == "ON" and job.disables == 0, str(job)


APP_REMOVED_AND_RE_ADDED = (
    bypass_event("unlabeled", "claude-builder[bot]", "Bot", "09:30:00"),
    bypass_event("labeled", "claude-builder[bot]", "Bot", "09:31:00"),
)
TIMELINE_PAGE = f"https://api.github.com/repositories/1/issues/{PR_NUMBER}/timeline?per_page=100&page"
# Page 2 names a page 3, which comes back empty: GitHub's Link header counts
# entries the token cannot see, and entries deleted after page 2 was read
# leave page 3 empty too. A read ends where the Link header says, so a slow
# read reaches an empty page only when the page before names it.
PAGE_2_NAMES_PAGE_3 = (
    (2, f'<{TIMELINE_PAGE}=3>; rel="next", <{TIMELINE_PAGE}=3>; rel="last", '
        f'<{TIMELINE_PAGE}=1>; rel="prev", <{TIMELINE_PAGE}=1>; rel="first"'),
)


def test_a_200_event_timeline_that_moves_under_the_last_look_does_not_arm(tmp_path):
    """Codex round 5's case. With exactly 200 events, page 2 naming a page 3
    that comes back empty, the slow read's pages are two full ones and an
    empty third, and the fast read started at that empty page, which anchors
    nothing: two comments deleted from page 1 and the app's removal and
    re-add of the approval keep the total at 200, page 3 stays empty, and the
    step armed on a bot's add. It now starts at page 2, the last page that
    held an entry."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            comments_before=199,
            comments_deleted_on_last_look_push_read=2,
            label_events_on_last_look_push_read=APP_REMOVED_AND_RE_ADDED,
            timeline_links=PAGE_2_NAMES_PAGE_3,
        ),
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, str(job)
    assert job.arms == 0 and job.arm == "OFF", (
        f"armed on a bot's re-add that an empty last page hid:\n{job}"
    )
    assert "deleted or moved" in job.logs[ENABLE], str(job)
    assert job.reads("timeline?per_page=100&page=3 ") > 0, f"no read reached the empty page 3:\n{job}"


def test_a_200_event_timeline_that_does_not_change_still_arms(tmp_path):
    """Control: the same 200 events, page 2 naming an empty page 3, nothing
    changed."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(TIER_2_DOCS, labels=(BYPASS,), comments_before=199, timeline_links=PAGE_2_NAMES_PAGE_3),
    )
    assert job.arms == 1 and job.arm == "ON" and job.disables == 0, str(job)
    assert job.reads("timeline?per_page=100&page=3 ") > 0, f"no read reached the empty page 3:\n{job}"


# Page 1, with 60 entries, names a page 2 that comes back empty: the entries
# on both that the token cannot see are dropped after paging.
PAGE_1_NAMES_PAGE_2 = ((1, f'<{TIMELINE_PAGE}=2>; rel="next", <{TIMELINE_PAGE}=2>; rel="last"'),)


def test_an_app_re_add_before_a_last_page_left_empty_does_not_arm(tmp_path):
    """The last page is empty because its entries are invisible to the token.
    While the last look reads the push time, an app removes the approval and
    adds it again, and the stub serves both on page 1, after the entries the
    token sees. The fast read starts at page 1, the last page that held an
    entry, and reads them; one that started at the empty page 2 would read
    neither, and arm on the bot's add."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            comments_before=59,
            label_events_on_last_look_push_read=APP_REMOVED_AND_RE_ADDED,
            timeline_links=PAGE_1_NAMES_PAGE_2,
        ),
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, str(job)
    assert job.arms == 0 and job.arm == "OFF", (
        f"armed on a bot's re-add before a last page left empty:\n{job}"
    )
    assert "labeled by claude-builder[bot]" in job.logs[ENABLE], str(job)
    assert job.reads("timeline?per_page=100&page=2 ") > 0, f"no read reached the empty page 2:\n{job}"


def test_a_page_before_a_last_page_left_empty_that_does_not_change_still_arms(tmp_path):
    """Control: the same 60 entries and empty page 2, nothing changed."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(TIER_2_DOCS, labels=(BYPASS,), comments_before=59, timeline_links=PAGE_1_NAMES_PAGE_2),
    )
    assert job.arms == 1 and job.arm == "ON" and job.disables == 0, str(job)
    assert job.reads("timeline?per_page=100&page=2 ") > 0, f"no read reached the empty page 2:\n{job}"


# ---------------------------------------------------------------------------
# 14. Codex round 6 (2026-12-08): the last look's slow read holds no commit
#     dated at or after the API's clock, read right before it, and a timeline
#     entry the judging programs cannot read fails the read.
# ---------------------------------------------------------------------------
FUTURE = "2030-01-01T00:00:00Z"


def test_events_added_before_future_dated_commits_do_not_arm(tmp_path):
    """Codex's case. Two comments, the person's approval and 197 commits dated
    in the future make 200 events. While the last look reads the push time,
    the two comments are deleted and an app removes the approval and adds it
    again: GitHub places those events before the commits, which sort by their
    own dates, so page 2, the fast read's anchor, stays identical and the
    step armed on a bot's add. A commit dated after the clock now counts as a
    change."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            comments_before=2,
            commits_after=(FUTURE,) * 197,
            comments_deleted_on_last_look_push_read=2,
            label_events_on_last_look_push_read=APP_REMOVED_AND_RE_ADDED,
            events_before_commits=True,
        ),
    )
    # The events the case places, an arm's own events aside.
    timeline = [
        e
        for e in json.loads((stub.dir / "timeline.json").read_text())
        if not e["event"].startswith("auto_")
    ]
    assert len(timeline) == 200 and timeline[2]["actor"]["login"] == "claude-builder[bot]", (
        "the case no longer keeps the total at 200 with the app's events before the commits"
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, str(job)
    assert job.arms == 0 and job.arm == "OFF", (
        f"armed on a bot's re-add hidden before future-dated commits:\n{job}"
    )
    assert f"a commit dated {FUTURE}, not before 2026-09-30T12:00:00Z" in job.logs[ENABLE], str(job)


@pytest.mark.parametrize("armed", [False, True], ids=["unarmed", "armed-earlier"])
def test_a_future_dated_commit_alone_does_not_arm(tmp_path, armed):
    """The rule needs no change to be seen: an event added during the slow
    read could sort before such a commit, so the step does not arm, and
    disarms a standing arm as github-actions[bot]."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(TIER_2_DOCS, labels=(BYPASS,), armed=armed, commits_after=(FUTURE,) * 197),
    )
    assert job.arms == 0 and job.arm == "OFF", str(job)
    assert job.disarmed_by == [GITHUB_TOKEN], str(job)
    assert job.outcome(ENABLE) == "success", str(job)


@pytest.mark.parametrize(
    "date, arms",
    [
        ("2026-09-30T08:45:00Z", 1),
        ("2026-09-30T11:59:59Z", 1),
        ("2026-09-30T12:00:00Z", 0),
        ("2026-09-30T12:00:00+00:00", 0),
    ],
    ids=["before-the-approval", "a-second-before-the-clock", "at-the-clock", "not-a-utc-time"],
)
def test_the_clock_rule_counts_commits_dated_at_or_after_it(tmp_path, date, arms):
    """Control and edges: commits dated before the clock arm; one dated at
    it, or with a date that is not a UTC time, does not."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, labels=(BYPASS,), commits_after=(date,) * 197))
    assert job.arms == arms and job.disables == 1 - arms, str(job)
    # The clock is read once, right before the last look's full read.
    clock = [i for i, c in enumerate(job.calls) if c == "api --include rate_limit"]
    assert len(clock) == 1, str(job)
    assert re.search(r"/timeline\?per_page=100&page=1 --include$", job.calls[clock[0] + 1]), (
        f"the clock read is not right before the last look's full read:\n{job}"
    )


@pytest.mark.parametrize(
    "knobs",
    [{"clock_read_fails": True}, {"api_clock": "Wed, 30 Foo 2026 12:00:00 GMT"}],
    ids=["read-fails", "no-month"],
)
def test_an_unreadable_clock_does_not_arm(tmp_path, knobs):
    """The clock read is part of the last look: a reply without a usable Date
    header, or no reply, arms nothing and disarms a standing arm."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, labels=(BYPASS,), armed=True, **knobs))
    assert job.arms == 0 and job.arm == "OFF", str(job)
    assert job.disarmed_by == [GITHUB_TOKEN], str(job)
    assert "(unreadable:" in job.logs[ENABLE], str(job)
    assert job.calls.count("api --include rate_limit") == 1, str(job)


@pytest.mark.parametrize(
    "knobs",
    [
        {"label_events_on_user_probe": ({},)},
        {"label_events_on_last_look_push_read": ({},)},
        {"label_events_on_last_look_push_read": ({"event": "labeled", "created_at": "2026-09-30T09:30:00Z",
                                                  "actor": {"login": "claude-builder[bot]", "type": "Bot"}},)},
        {"label_events_on_last_look_push_read": ({"event": "labeled", "label": {"name": ""},
                                                  "created_at": "2026-09-30T09:30:00Z",
                                                  "actor": {"login": "claude-builder[bot]", "type": "Bot"}},)},
    ],
    ids=[
        "empty-entry-in-the-slow-read",
        "empty-entry-in-the-fast-read",
        "nameless-label-in-the-fast-read",
        "empty-label-name-in-the-fast-read",
    ],
)
def test_a_timeline_entry_that_cannot_be_read_does_not_arm(tmp_path, knobs):
    """Codex round 6's P2: an entry the judging programs skip (an empty
    object, or a label event that names no label) read as no change, so a
    bot's newer change to the approval left the person's add deciding. An
    empty label name names no label either (Codex round 7)."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, labels=(BYPASS,), armed=True, **knobs))
    assert job.arms == 0 and job.arm == "OFF", str(job)
    assert job.disarmed_by == [GITHUB_TOKEN], str(job)
    assert "(unreadable:" in job.logs[ENABLE], str(job)


# ---------------------------------------------------------------------------
# 15. Codex round 7 (2026-12-09): a read ends only where GitHub says the list
#     ends. The readers stopped at the first page of fewer than 100 entries,
#     but a short page can have a page after it (GitHub can drop, after
#     paging, entries the token cannot see). They now follow the Link
#     header's next page, at most 30 pages in a slow read and 3 in the fast
#     one, and fail closed when the last page allowed still has a next page,
#     when a page after the first has no Link header, when the header does
#     not parse, or when its next page is not the page after.
# ---------------------------------------------------------------------------
def comment(at):
    return {
        "event": "commented",
        "created_at": f"2026-09-30T{at}Z",
        "actor": {"login": "octo-human", "type": "User"},
    }


def test_a_bots_re_add_past_a_short_page_does_not_arm(tmp_path):
    """Codex's case, in the last look's slow read: the person's add fills a
    short page 1, and GitHub serves a page 2 after it, where an app removed
    the approval and added it again while the enable step probed the PAT. The
    slow read stopped at page 1, and the step armed on the bot's add."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            timeline_page_sizes=(1,),
            label_events_on_user_probe=APP_REMOVED_AND_RE_ADDED,
        ),
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, str(job)
    assert job.arms == 0 and job.arm == "OFF", f"armed on a bot's add past a short page:\n{job}"
    assert "(not-person:" in job.logs[ENABLE], str(job)


def test_a_third_fast_read_page_that_has_a_next_page_does_not_arm(tmp_path):
    """The fast read reads at most 3 pages. While the last look reads the push
    time, 105 comments and an app's removal and re-add of the approval land
    after the slow read's one full page: pages 2 and 3 hold 100 and 5, and
    the app's events sit on page 4. The fast read stopped at the short page
    3, and the step armed on the bot's add; page 3 has a next page, so the
    read now fails at its cap."""
    stub = Stub(tmp_path)
    job = run_job(
        stub,
        PR(
            TIER_2_DOCS,
            labels=(BYPASS,),
            comments_before=99,
            timeline_page_sizes=(100, 100, 5),
            label_events_on_last_look_push_read=(
                tuple(comment("09:20:00") for _ in range(105)) + APP_REMOVED_AND_RE_ADDED
            ),
        ),
    )
    assert job.verdict("bypass_recheck") == {"hold": "0"}, str(job)
    assert job.arms == 0 and job.arm == "OFF", (
        f"armed on a fast read that stopped short of its next page:\n{job}"
    )
    assert "(unreadable:" in job.logs[ENABLE], str(job)


@pytest.mark.parametrize(
    "links",
    [
        ((2, ""),),
        ((1, "garbage"),),
        ((1, f'<https://api.github.com/repositories/1/issues/{PR_NUMBER}/timeline?per_page=100&page=3>; rel="next"'),),
    ],
    ids=["page-2-without-a-link-header", "a-link-header-that-does-not-parse", "a-next-page-that-skips-one"],
)
def test_a_link_header_that_cannot_be_read_does_not_arm(tmp_path, links):
    """Three full pages of comments and the person's add on page 3: a page
    after the first without a Link header, a header that does not parse, or
    a next page other than the page after fails the read, which arms
    nothing. The readers read on by page number."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, labels=(BYPASS,), comments_before=250, timeline_links=links))
    assert job.out("classify").get("risk_released") != "1", str(job)
    assert job.arms == 0 and job.arm == "OFF", str(job)


def test_one_full_page_with_no_link_header_is_the_whole_timeline(tmp_path):
    """Control: exactly 100 events fit one page, which GitHub serves with no
    Link header: each read is that one page, and the step arms. The readers
    read an empty page 2 after every full page."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, labels=(BYPASS,), comments_before=99))
    assert job.arms == 1 and job.arm == "ON" and job.disables == 0, str(job)
    assert job.reads("/timeline") == 4, (
        f"expected one page read each in classify, the re-read, the slow read and the fast read:\n{job}"
    )


def test_a_short_page_before_the_last_still_arms(tmp_path):
    """Control: five comments and the person's add on pages of 3 and 3, the
    first page short with a next page, and nothing changed. Every read
    follows the next page to the add, and the fast read starts at page 2,
    the last page that held an entry, which it finds unchanged. The readers
    stopped at the short page 1, before the add, and armed nothing."""
    stub = Stub(tmp_path)
    job = run_job(stub, PR(TIER_2_DOCS, labels=(BYPASS,), comments_before=5, timeline_page_sizes=(3,)))
    assert job.arms == 1 and job.arm == "ON" and job.disables == 0, str(job)
    assert job.reads("/timeline") == 7, (
        "expected two page reads each in classify, the re-read and the slow read,"
        f" and the fast read's one, of page 2:\n{job}"
    )
    timeline_reads = [c for c in job.calls if "/timeline?" in c]
    assert timeline_reads[-1].endswith("page=2 --include"), str(job)
