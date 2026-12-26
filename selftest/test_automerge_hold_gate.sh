#!/usr/bin/env bash
# Behavioral test for the manual-hold gate in claude-author-automerge.yml —
# the step that keeps a HUMAN's explicit "do not auto-merge this" decision
# in force across workflow re-runs.
#
# Incident context (a fleet pull request, 2026-07-02): a human ran
# `gh pr merge --disable-auto` and an in-flight run re-armed auto-merge 11
# seconds later; the PR merged with no human click. The hold step (label +
# timeline signals) exists to prevent exactly that. But both of its reads
# were fail-open: `... 2>/dev/null || echo ""` degraded ANY read failure to
# "no hold", so an API blip could defeat the human's explicit one-click
# hold under precisely the conditions (API misbehavior) where the defense
# matters. The sibling classifier-verdict step already fails closed on an
# unreadable label set after 3 retries (codex round-3 P1 on the
# base-riskpaths-gate PR); this test pins the same contract onto both hold
# signals.
#
# Two additional silent-defeat defects found while hardening, both pinned
# here:
#
#   * The label read was UNPAGINATED (default 30 labels/page) — a hold
#     label past position 30 read as absent. The classifier-verdict read
#     already paginates; the hold read now matches it.
#   * The timeline read piped `gh api --paginate` (now read_timeline,
#     which prints pages the same way) into an AGGREGATING jq
#     (max of created_at). `--paginate` emits each page as its own
#     top-level JSON array (see `gh api --help`), and jq runs the filter
#     once PER INPUT — so any timeline crossing one page produced one
#     verdict line per page, multi-line output the `= "yes"` string
#     comparison can never match. Reproduced 2026-07-16: newest event a
#     human auto_merge_disabled on page 2 ⇒ "no\nyes" ⇒ hold MISSED.
#     Timelines cross a page at >100 events (30 pre-fix); busy PRs — the
#     ones humans hold — get there routinely.
#
# This test EXTRACTS the step's bash from the workflow YAML (the shipped
# script, not a mirrored copy) and executes it against a stubbed `gh`:
#
#   1.  hold label present (among others) ⇒ hold=1, reason=label:<name>;
#       the timeline is NOT queried (label short-circuits).
#   2.  near-miss label names (prefix / suffix) do NOT hold — whole-name
#       semantics; 2a. a case variant does (GitHub label names are
#       case-insensitive).
#   3.  newest timeline event a HUMAN auto_merge_disabled ⇒ hold=1.
#   4.  newest event a github-actions[bot] disable (our own classifier /
#       hold revoke) ⇒ no hold — a bot revoke must not strand a PR.
#   5.  human disable then LATER re-enable ⇒ no hold (re-enable lifts).
#   6.  same-second enable + human disable tie ⇒ hold=1 (fail-safe: GitHub
#       timeline timestamps are whole-second, collisions are real).
#   7.  MULTI-PAGE: human disable newest, on page 2 of a concatenated
#       two-array payload ⇒ hold=1 (the per-page-max defect above).
#   8.  MULTI-PAGE inverse: disable on page 1, newer enable on page 2 ⇒
#       no hold (cross-page max, not any-page-yes).
#   9.  label read fails twice then succeeds ⇒ retry recovers, the
#       post-retry value is USED (hold=1), exactly 3 attempts made.
#  10.  FAIL CLOSED: label read fails 3× ⇒ nonzero exit, never "no hold".
#  11.  timeline read fails twice then succeeds ⇒ retry recovers (hold=1).
#  12.  FAIL CLOSED: timeline read fails 3× ⇒ nonzero exit.
#  13.  FAIL CLOSED: timeline responds 200-with-garbage (non-JSON) ⇒
#       nonzero exit — a mangled body must not read as "no hold".
#  14.  hold_label input empty ⇒ label signal skipped (no labels call),
#       timeline still consulted.
#  15.  empty timeline ⇒ no hold (the $t == null branch).
#
# Only a PERSON's removal lifts a label hold (CI security review,
# 2026-12-08). Any account with issues write can remove a label, the
# unattended builder's GitHub App included, so a hold the PR's own author
# can lift holds nothing. With the label absent, the newest timeline event
# that added or removed it decides:
#
#  16.  removed by an account of type Bot (a GitHub App, or
#       github-actions[bot]) or by an actor GitHub did not report ⇒
#       hold=1, reason=label-removed-by-bot:<label>.
#  17.  removed by a person (type User) ⇒ no hold, also when a bot had
#       added it.
#  18.  a person's removal, then a bot's add and removal ⇒ hold (the
#       newest removal decides, not any removal).
#  19.  never touched (only other labels' and near-miss names' events) ⇒
#       no hold.
#  20.  MULTI-PAGE: the deciding bot removal on page 2 ⇒ hold; a person's
#       removal on page 2 after a page-1 bot removal ⇒ no hold.
#  21.  fail-safe readings ⇒ hold: a person's add and a bot's removal in
#       the same (whole) second; a newest touch that is an ADD although the
#       label list no longer shows the label. A removal with no timestamp,
#       an empty one or one not in GitHub's form fails the read instead
#       (nonzero exit; Codex round 6).
#  22.  a bot's removal plus a newest human auto-merge disable ⇒ reason
#       label-removed-by-bot:<label> (the reason that needs the revoke).
#  23.  hold_label input empty ⇒ a bot's removal holds nothing.
#  24.  FAIL CLOSED: a body Signal 2 reads but the label check cannot (a
#       label field that is not an object) ⇒ nonzero exit.
#
# Codex round 1 (2026-12-08):
#
#  25.  FAIL CLOSED: a successful reply of the wrong shape (null, {}, an
#       empty body) ⇒ nonzero exit, never "no hold".
#  26.  same-second ties go by event id, and among persons only by
#       position: a person's add and removal in one second lift the hold;
#       ids outrank position.
#  27.  a history recorded in another case (Manual-Merge) is the hold
#       label's: a bot's removal of it holds.
#  28.  the timeline read is bounded: past 30 pages of 100 it fails closed;
#       a 30th, short page is still read.
#
# Codex round 3 (2026-12-08): the run's own trigger. When a labeled or
# unlabeled event for the hold label started the run, the newest touch the
# timeline shows must be that event, by that type of account; a timeline
# that does not show it yet is stale, and holds:
#
#  29.  started by a bot's add of the hold label, which the bot removed
#       again, while the timeline shows only a person's earlier add and
#       removal ⇒ hold=1, reason=label-removed-by-bot:<label>; started by a
#       person's removal the timeline shows ⇒ no hold.
#  30.  started by a person's removal the timeline does not show at all ⇒
#       held (fail closed: the next run reads it).
#
# Codex round 6 (2026-12-08): an entry the jq programs cannot read was
# skipped, so a malformed newest change left the change before it deciding.
#
#  31.  FAIL CLOSED: a timeline of one empty object ([{}]), an entry with no
#       event name after a person's removal, or a label event with no label
#       name ⇒ nonzero exit, never "no hold".
#
# Codex round 7 (2026-12-09): the read stopped at the first page of fewer
# than 100 entries, but a short page can have a page after it. It now ends
# only on a page whose Link header names no next page.
#
#  32.  a short page 1 (a person's removal) with a next page (a bot's add
#       and removal) ⇒ hold=1, reason=label-removed-by-bot:<label>, after
#       two page reads. FAIL CLOSED: a short page 30 that still has a next
#       page, a full page 2 of 3 with no Link header, a Link header that
#       does not parse. Exactly 100 events with no Link header ⇒ one page
#       read, no hold (control).
#  33.  FAIL CLOSED: a label event with an empty label name after a
#       person's removal.
#
# Structural pins: the extracted run block contains no `${{ }}`
# interpolation (extraction-safe AND injection-safe); the label read
# paginates and the timeline read is the bounded read_timeline (100 a page,
# by the Link header's next page, at most 30 pages); the step has a timeout;
# the always() error-revoke step counts steps.hold.outcome == 'failure' as
# a gate error (a failed hold read must also DISARM a stale arm from an
# earlier run — "refusing to arm" alone is not fail-closed for a PR that
# is already armed); the hold-label revoke also runs for reason
# label-removed-by-bot: (whatever armed the PR after a bot removed its
# hold must not outlast the hold); and the step's header comment no
# longer promises the graceful degradation ("can never crash the run")
# that made the hold defeatable.
#
# Run from the repo root:
#   bash selftest/test_automerge_hold_gate.sh
set -euo pipefail

WF=.github/workflows/claude-author-automerge.yml
failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# ---------------------------------------------------------------------------
# 0a. Structural pins.
# ---------------------------------------------------------------------------
if grep -q "steps.hold.outcome == 'failure'" "$WF"; then
  echo "✓ error-revoke step counts a failed hold read as a gate error (stale arm disarmed)"
else
  echo "✗ error-revoke step does not include steps.hold.outcome == 'failure' — a failed hold read leaves a stale arm alive"
  failed=1
fi
if grep -q 'degrade gracefully' "$WF"; then
  echo "✗ hold-step header still promises graceful degradation ('degrade gracefully' / 'can never crash the run') — stale after fail-closed hardening"
  failed=1
else
  echo "✓ hold-step header no longer promises fail-open graceful degradation"
fi
if grep -qF "startsWith(steps.hold.outputs.reason, 'label-removed-by-bot:')" \
    <<<"$(awk '/^      - name: Revoke auto-merge on hold label$/ { f = 1 } f && /^        run: \|/ { exit } f' "$WF")"; then
  echo "✓ the hold-label revoke also runs for a hold label a bot removed"
else
  echo "✗ the hold-label revoke does not run for reason label-removed-by-bot: — an arm placed after a bot lifted the hold survives it"
  failed=1
fi

# ---------------------------------------------------------------------------
# 0b. Extract the manual-hold step's run block — the shipped bash, not a
#     mirrored copy.
# ---------------------------------------------------------------------------
awk '
  /^      - name: Check manual hold$/ { in_step=1 }
  in_step && /^        run: \|/ { in_run=1; next }
  in_run {
    if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print }
    else { exit }
  }
' "$WF" > "$T/hold.sh"

if ! grep -q 'HOLD_LABEL' "$T/hold.sh" || ! grep -q 'GITHUB_OUTPUT' "$T/hold.sh"; then
  echo "✗ could not extract the manual-hold run block from $WF"
  exit 1
fi
echo "✓ extracted manual-hold step ($(wc -l < "$T/hold.sh" | tr -d ' ') lines)"

if grep -q '${{' "$T/hold.sh"; then
  echo "✗ manual-hold run block contains \${{ }} interpolation — untestable standalone and an injection-risk pattern; use env vars (\$GITHUB_REPOSITORY)"
  failed=1
else
  echo "✓ manual-hold run block is interpolation-free (env vars only)"
fi

if grep -q 'labels?per_page=100' "$T/hold.sh" && grep -q -- '--paginate' <<<"$(grep -A1 'labels?per_page=100' "$T/hold.sh")"; then
  echo "✓ label read paginates (a hold label past the 30-label default page cannot read as absent)"
else
  echo "✗ label read does not paginate — a hold label past the 30-label default page reads as absent"
  failed=1
fi

# shellcheck disable=SC2016  # the step's own text, matched literally
if grep -qF 'timeline=$(retry read_timeline "$GITHUB_REPOSITORY" "$PR")' "$T/hold.sh" \
    && grep -qF 'reply=$(gh api "repos/$1/issues/$2/timeline?per_page=100&page=$3" --include)' "$T/hold.sh" \
    && grep -qF 'reply=$(timeline_page "$1" "$2" "$page") || return 1' "$T/hold.sh" \
    && grep -qF 'for page in $(seq 1 30); do' "$T/hold.sh"; then
  echo "✓ timeline read goes a page of 100 at a time, at most 30 pages (read_timeline)"
else
  echo "✗ timeline read is not the bounded read_timeline (100 events a page, at most 30 pages)"
  failed=1
fi
if grep -qE '^        timeout-minutes: [0-9]+$' \
    <<<"$(awk '/^      - name: Check manual hold$/ { f = 1; next } f && /^        run: \|/ { exit } f' "$WF")"; then
  echo "✓ the hold step has a timeout (a hung read fails it, and the error revoke runs)"
else
  echo "✗ the hold step has no timeout-minutes — a hung timeline read holds the job to the 6-hour default, past any revoke"
  failed=1
fi

# ---------------------------------------------------------------------------
# 0c. Stubs. `gh` dispatches on the requested URL and logs every call;
#     `sleep` no-ops the retry backoffs. Knobs (env):
#       STUB_LABELS              — newline-separated label names ('' = none)
#       STUB_LABELS_FILE         — serve the labels from this file instead
#                                  (a large list exceeds Linux's 128 KiB
#                                  per-env-string limit)
#       STUB_LABELS_FAIL_TIMES   — first N labels calls fail (HTTP-500 shape)
#       STUB_TIMELINE_FILE       — the timeline's pages, one JSON array
#                                  each (MULTIPLE concatenated arrays, as
#                                  `gh api --paginate` prints them), or
#                                  garbage. A `page=N` call gets the Nth
#                                  value (`[]` past the last; page 1 of a
#                                  file jq cannot read gets its raw bytes,
#                                  of an empty file nothing); a call with
#                                  no page gets the whole file, as the
#                                  `--paginate` read before the bounded
#                                  reader did.
#       STUB_TIMELINE_FAIL_TIMES — first N timeline calls fail
# ---------------------------------------------------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
echo "$args" >> "$CALLS_LOG"
bump() { local f="$1" n; n=$(cat "$f" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$f"; echo "$n"; }
case "$args" in
  *issues/*/labels*)
    n=$(bump "$STUB_DIR/labels-attempts")
    if [ "$n" -le "${STUB_LABELS_FAIL_TIMES:-0}" ]; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    if [ -n "${STUB_LABELS_FILE:-}" ]; then cat "$STUB_LABELS_FILE"; else printf '%s\n' "${STUB_LABELS:-}"; fi
    ;;
  *issues/*/timeline*)
    n=$(bump "$STUB_DIR/timeline-attempts")
    if [ "$n" -le "${STUB_TIMELINE_FAIL_TIMES:-0}" ]; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    p=$(printf '%s\n' "$args" | sed -n 's/.*[?&]page=\([0-9][0-9]*\).*/\1/p')
    if [ -z "$p" ]; then
      cat "$STUB_TIMELINE_FILE"
      exit 0
    fi
    # The file holds one JSON array per page; page p is the pth.
    if pages=$(jq -c . "$STUB_TIMELINE_FILE" 2>/dev/null); then
      last=$(printf '%s\n' "$pages" | grep -c .)
      body=$(printf '%s\n' "$pages" | sed -n "${p}p")
      if [ -z "$body" ] && [ "$p" -gt 1 ]; then body='[]'; fi
    else
      last=1 body=""
      if [ "$p" -eq 1 ]; then body=$(cat "$STUB_TIMELINE_FILE"); fi
    fi
    if [[ " $args " != *" --include "* ]]; then
      [ -z "$body" ] || printf '%s\n' "$body"
      exit 0
    fi
    # GitHub's reply with its headers: a Link header on every page of a list
    # that spans pages, naming the next page while there is one, and none on
    # a list of one page. $STUB_DIR/link-<page> replaces it (empty: none).
    i=$(printf '%s\n' "$args" | sed -n 's|.*issues/\([0-9][0-9]*\)/timeline.*|\1|p')
    u="https://api.github.com/repositories/1/issues/$i/timeline?per_page=100&page"
    link=""
    if [ "$p" -lt "$last" ]; then link="<$u=$((p + 1))>; rel=\"next\", <$u=$last>; rel=\"last\""; fi
    if [ "$p" -gt 1 ]; then link="${link:+$link, }<$u=$((p - 1))>; rel=\"prev\", <$u=1>; rel=\"first\""; fi
    if [ -f "$STUB_DIR/link-$p" ]; then link=$(cat "$STUB_DIR/link-$p"); fi
    printf 'HTTP/2.0 200 OK\nContent-Type: application/json; charset=utf-8\r\n'
    if [ -n "$link" ]; then printf 'Link: %s\r\n' "$link"; fi
    printf '\r\n%s' "$body"
    ;;
  *)
    echo "gh-stub: unexpected call: $args" >&2
    exit 64
    ;;
esac
STUB
chmod +x "$T/bin/gh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/sleep"

# pad_pages <file>: fill every page but the last to 100 events with older
# comment events, as GitHub fills them for a token that sees every entry
# (the reader follows the Link header past a short page too).
pad_pages() {
  jq -c -s '(length - 1) as $last | to_entries[]
    | if .key < $last
      then [range(100 - (.value | length))
            | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]
           + .value
      else .value end' "$1" > "$1.padded"
  mv "$1.padded" "$1"
}
# filler_pages <count>: that many full pages of comment events.
filler_pages() {
  jq -cn --argjson n "$1" 'range($n)
    | [range(100) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]'
}

# ---------------------------------------------------------------------------
# Runner + assertions.
# ---------------------------------------------------------------------------
STUB_LABELS=""; STUB_LABELS_FILE=""; STUB_LABELS_FAIL_TIMES=0; STUB_TIMELINE_FAIL_TIMES=0
STUB_TIMELINE_FILE="$T/timeline.json"; CASE_HOLD_LABEL="manual-merge"
# The event that started the run: by default a push, not a label event.
CASE_TRIGGER_ACTION=synchronize; CASE_TRIGGER_LABEL=""; CASE_TRIGGER_TYPE=Bot

reset_case() {
  STUB_LABELS=""; STUB_LABELS_FILE=""; STUB_LABELS_FAIL_TIMES=0; STUB_TIMELINE_FAIL_TIMES=0
  STUB_TIMELINE_FILE="$T/timeline.json"; CASE_HOLD_LABEL="manual-merge"
  CASE_TRIGGER_ACTION=synchronize; CASE_TRIGGER_LABEL=""; CASE_TRIGGER_TYPE=Bot
  echo '[]' > "$T/timeline.json"  # A Link header for one page of the timeline, replacing GitHub's (see the
  # stub): link-<page>, its value, empty for none.
  rm -f "$T"/link-*
}

run_hold() {
  OUT_FILE="$T/gh-output.txt"
  CALLS_LOG="$T/calls.log"
  : > "$OUT_FILE"
  : > "$CALLS_LOG"
  rm -f "$T/labels-attempts" "$T/timeline-attempts"
  set +e
  HOLD_LOG=$(cd "$T" && \
    PATH="$T/bin:$PATH" \
    GITHUB_REPOSITORY="acme/fixture" PR=123 HOLD_LABEL="$CASE_HOLD_LABEL" \
    TRIGGER_ACTION="$CASE_TRIGGER_ACTION" TRIGGER_LABEL="$CASE_TRIGGER_LABEL" \
    TRIGGER_SENDER_TYPE="$CASE_TRIGGER_TYPE" \
    GITHUB_OUTPUT="$OUT_FILE" GH_TOKEN=stub \
    STUB_DIR="$T" CALLS_LOG="$CALLS_LOG" \
    STUB_LABELS="$STUB_LABELS" STUB_LABELS_FILE="$STUB_LABELS_FILE" \
    STUB_LABELS_FAIL_TIMES="$STUB_LABELS_FAIL_TIMES" \
    STUB_TIMELINE_FILE="$STUB_TIMELINE_FILE" \
    STUB_TIMELINE_FAIL_TIMES="$STUB_TIMELINE_FAIL_TIMES" \
    bash "${HOLD_SH:-hold.sh}" 2>&1)
  HOLD_RC=$?
  set -e
}

out_get() { grep "^$1=" "$OUT_FILE" | tail -1 | cut -d= -f2- || true; }

# expect_hold <desc> <hold> <reason>
expect_hold() {
  local desc="$1" want_hold="$2" want_reason="$3"
  if [ "$HOLD_RC" != "0" ]; then
    echo "✗ $desc — step exited rc=$HOLD_RC (want 0). Output:"
    echo "$HOLD_LOG" | sed 's/^/    /'
    failed=1
    return
  fi
  local got_hold got_reason
  got_hold=$(out_get hold); got_reason=$(out_get reason)
  if [ "$got_hold" = "$want_hold" ] && [ "$got_reason" = "$want_reason" ]; then
    echo "✓ $desc"
  else
    echo "✗ $desc — got hold='$got_hold' reason='$got_reason' (want '$want_hold'/'$want_reason'). Output:"
    echo "$HOLD_LOG" | sed 's/^/    /'
    failed=1
  fi
}

# expect_fail_closed <desc> <needle>
expect_fail_closed() {
  local desc="$1" needle="$2"
  if [ "$HOLD_RC" -ne 0 ] && grep -q "$needle" <<<"$HOLD_LOG"; then
    echo "✓ $desc"
  else
    echo "✗ $desc — want nonzero rc + '$needle'; got rc=$HOLD_RC. Output:"
    echo "$HOLD_LOG" | sed 's/^/    /'
    failed=1
  fi
}

# expect_calls <desc> <endpoint-substr> <want-count>
expect_calls() {
  local desc="$1" needle="$2" want="$3" got
  got=$(grep -c "$needle" "$CALLS_LOG" || true)
  if [ "$got" = "$want" ]; then
    echo "✓ $desc"
  else
    echo "✗ $desc — $needle called $got time(s), want $want. Calls:"
    sed 's/^/    /' "$CALLS_LOG"
    failed=1
  fi
}

echo ""
echo "— behavioral cases —"

# 1. hold label present among others ⇒ hold, label short-circuits timeline.
reset_case
STUB_LABELS=$(printf '%s\n' 'risk:standard' 'manual-merge' 'auto-merge')
run_hold
expect_hold "hold label present (among others) ⇒ hold via label" 1 "label:manual-merge"
expect_calls "  … and the timeline is not queried (label short-circuits)" "/timeline" 0

# 2. near-miss label names must NOT hold (whole-name semantics).
reset_case
STUB_LABELS=$(printf '%s\n' 'manual-merge-now' 'not-manual-merge')
run_hold
expect_hold "near-miss label names (prefix/suffix) do not hold" 0 ""

# 2a. A case variant IS the hold label: GitHub label names are
#     case-insensitive (Codex round 1, 2026-12-08), and for a hold the
#     wider match is the safe one.
reset_case
STUB_LABELS=$(printf '%s\n' 'risk:standard' 'Manual-Merge')
run_hold
expect_hold "the hold label in another case (Manual-Merge) ⇒ hold via label" 1 "label:manual-merge"

# 2b. The hold label FIRST in a ~285 KB label list ⇒ still hold. The check
#     was `echo "$labels" | grep -qxF` under pipefail. bash writes a label
#     list one line per write(), grep -q exits at its first match, the next
#     write takes EPIPE, and pipefail read the hold as absent: a manual-merge
#     PR could arm (a race first seen in the fleet's private Claude configuration repository). A real list loses
#     that race rarely; this size makes it deterministic. The control
#     rebuilds the step with the old pipe and must miss the hold, or the
#     fixture no longer exercises the race.
reset_case
{ echo 'manual-merge'; awk 'BEGIN { for (i = 1; i <= 15000; i++) printf "filler-label-%05d\n", i }'; } > "$T/many-labels.txt"
STUB_LABELS_FILE="$T/many-labels.txt"
run_hold
expect_hold "hold label first in a ~285 KB label list ⇒ still hold" 1 "label:manual-merge"
# shellcheck disable=SC2016  # the step's own text, matched literally
if SHIPPED='if grep -qixF "$HOLD_LABEL" <<<"$labels"; then' \
   PIPED='if echo "$labels" | grep -qixF "$HOLD_LABEL"; then' awk '
     (i = index($0, ENVIRON["SHIPPED"])) > 0 {
       $0 = substr($0, 1, i - 1) ENVIRON["PIPED"] substr($0, i + length(ENVIRON["SHIPPED"]))
       n++
     }
     { print }
     END { exit n != 1 }
   ' "$T/hold.sh" > "$T/hold_pipe.sh"; then
  reset_case
  STUB_LABELS_FILE="$T/many-labels.txt"
  HOLD_SH=hold_pipe.sh run_hold
  expect_hold "CONTROL: the old echo | grep form misses that hold" 0 ""
else
  echo "✗ CONTROL could not be built: the step no longer has exactly one here-string hold-label test"
  failed=1
fi

# 3. newest timeline event a HUMAN disable ⇒ hold.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"risk:standard"},"created_at":"2026-07-10T09:00:00Z","actor":{"login":"github-actions[bot]"}},
 {"event":"auto_merge_enabled","created_at":"2026-07-10T10:00:00Z","actor":{"login":"topcoder1"}},
 {"event":"auto_merge_disabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}}]
JSON
run_hold
expect_hold "newest event = human --disable-auto ⇒ hold via timeline" 1 "timeline:human-disable-newest"

# 4. newest event a bot disable (our own revoke) ⇒ no hold.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"auto_merge_enabled","created_at":"2026-07-10T10:00:00Z","actor":{"login":"topcoder1"}},
 {"event":"auto_merge_disabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"github-actions[bot]"}}]
JSON
run_hold
expect_hold "newest event = github-actions[bot] disable (self-revoke) ⇒ no hold" 0 ""

# 5. human disable then LATER re-enable ⇒ no hold.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"auto_merge_disabled","created_at":"2026-07-10T10:00:00Z","actor":{"login":"topcoder1"}},
 {"event":"auto_merge_enabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}}]
JSON
run_hold
expect_hold "human disable then later re-enable ⇒ no hold (re-enable lifts)" 0 ""

# 6. same-second tie between enable and human disable ⇒ hold (fail-safe).
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"auto_merge_enabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}},
 {"event":"auto_merge_disabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}}]
JSON
run_hold
expect_hold "same-second enable/disable tie resolves toward the human disable" 1 "timeline:human-disable-newest"

# 6a. An auto-merge event whose time is missing, empty or not in GitHub's
#     YYYY-MM-DDTHH:MM:SSZ form cannot be placed (Codex round 2: a time
#     that cannot be read is no time). Before, a person's disable with such
#     a time sorted below every real time and read as no hold.
for created in '"created_at":"",' '' '"created_at":"2026-07-10 12:00:00",'; do
  reset_case
  printf '%s\n' \
    '[{"event":"auto_merge_enabled","created_at":"2026-07-10T10:00:00Z","actor":{"login":"topcoder1"}},' \
    " {\"event\":\"auto_merge_disabled\",${created}\"actor\":{\"login\":\"topcoder1\"}}]" > "$T/timeline.json"
  run_hold
  expect_fail_closed "a human disable with time '${created:-<none>}' fails closed, never 'no hold'" "could not be read"
done

# 7. MULTI-PAGE: `gh api --paginate` emits one JSON array PER PAGE. The
#    newest event (human disable) sits on page 2. The old per-page jq
#    computed a per-page max and printed one verdict line per page —
#    reproduced output "no\nyes", which the = "yes" comparison missed.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"auto_merge_enabled","created_at":"2026-07-10T10:00:00Z","actor":{"login":"topcoder1"}}]
[{"event":"labeled","label":{"name":"risk:standard"},"created_at":"2026-07-10T11:00:00Z","actor":{"login":"github-actions[bot]"}},
 {"event":"auto_merge_disabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}}]
JSON
pad_pages "$T/timeline.json"
run_hold
expect_hold "multi-page timeline: human disable newest on page 2 ⇒ hold" 1 "timeline:human-disable-newest"

# 8. MULTI-PAGE inverse: the disable is older than a page-2 enable — the
#    aggregation must be a cross-page max, not any-page-yes.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"auto_merge_disabled","created_at":"2026-07-10T10:00:00Z","actor":{"login":"topcoder1"}}]
[{"event":"auto_merge_enabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}}]
JSON
pad_pages "$T/timeline.json"
run_hold
expect_hold "multi-page timeline: newer enable on page 2 outranks page-1 disable ⇒ no hold" 0 ""

# 9. label read fails twice then succeeds ⇒ retry recovers and the fetched
#    value is used.
reset_case
STUB_LABELS="manual-merge"
STUB_LABELS_FAIL_TIMES=2
run_hold
expect_hold "label read fails ×2 then succeeds ⇒ retry recovers, hold honored" 1 "label:manual-merge"
if [ "$(cat "$T/labels-attempts" 2>/dev/null)" = "3" ]; then
  echo "✓   … exactly 3 label-read attempts made"
else
  echo "✗   … expected 3 label-read attempts, got '$(cat "$T/labels-attempts" 2>/dev/null)'"
  failed=1
fi

# 10. FAIL CLOSED: label read fails 3× ⇒ nonzero, never silent "no hold".
reset_case
STUB_LABELS="manual-merge"
STUB_LABELS_FAIL_TIMES=3
run_hold
expect_fail_closed "unreadable label set (HTTP 500 ×3) fails closed" "could not read PR labels"

# 11. timeline read fails twice then succeeds ⇒ retry recovers.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"auto_merge_disabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}}]
JSON
STUB_TIMELINE_FAIL_TIMES=2
run_hold
expect_hold "timeline read fails ×2 then succeeds ⇒ retry recovers, hold honored" 1 "timeline:human-disable-newest"

# 12. FAIL CLOSED: timeline read fails 3× ⇒ nonzero.
reset_case
STUB_TIMELINE_FAIL_TIMES=3
run_hold
expect_fail_closed "unreadable timeline (HTTP 500 ×3) fails closed" "could not read the PR timeline"

# 13. FAIL CLOSED: timeline responds 200-with-garbage — a mangled body must
#     not be read as "no hold".
reset_case
printf 'upstream gateway error (text/html)\n' > "$T/timeline.json"
run_hold
expect_fail_closed "garbled (non-JSON) timeline body fails closed" "PR timeline"

# 14. hold_label input empty ⇒ label signal disabled; timeline still gates.
reset_case
CASE_HOLD_LABEL=""
cat > "$T/timeline.json" <<'JSON'
[{"event":"auto_merge_disabled","created_at":"2026-07-10T12:00:00Z","actor":{"login":"topcoder1"}}]
JSON
run_hold
expect_hold "hold_label input empty ⇒ label signal off, timeline still holds" 1 "timeline:human-disable-newest"
expect_calls "  … and the labels endpoint is never called" "/labels" 0

# 15. empty timeline ⇒ no hold.
reset_case
run_hold
expect_hold "no labels + empty timeline ⇒ no hold" 0 ""

# 16. HOLD LABEL REMOVED BY A BOT ⇒ still held. The label is gone, but the
#     newest event that added or removed it is not a person's removal: the
#     builder's GitHub App lifting the hold on its own PR (then a push
#     re-arms it), a workflow token, or an actor GitHub did not report.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
JSON
run_hold
expect_hold "hold label removed by a GitHub App (type Bot) ⇒ still held" 1 "label-removed-by-bot:manual-merge"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"github-actions[bot]","type":"Bot"}}]
JSON
run_hold
expect_hold "hold label removed by github-actions[bot] ⇒ still held" 1 "label-removed-by-bot:manual-merge"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":null}]
JSON
run_hold
expect_hold "hold label removal with no actor ⇒ still held" 1 "label-removed-by-bot:manual-merge"

# 17. Removed by a PERSON ⇒ released, whoever added it.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_hold "hold label removed by a person (type User) ⇒ released" 0 ""

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_hold "a bot's hold label removed by a person ⇒ released" 0 ""

# 18. A person's removal, then a bot's add and removal ⇒ held: the newest
#     removal decides, not any removal.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T12:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
JSON
run_hold
expect_hold "a person's removal, then a bot's add and removal ⇒ held" 1 "label-removed-by-bot:manual-merge"

# 19. Never touched ⇒ not held. Bots add and remove OTHER labels, and
#     near-miss names, freely: only the configured name counts (in any
#     case; case 27 below).
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"risk:standard"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"github-actions[bot]","type":"Bot"}},
 {"event":"unlabeled","label":{"name":"risk:standard"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"github-actions[bot]","type":"Bot"}},
 {"event":"unlabeled","label":{"name":"not-manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}},
 {"event":"unlabeled","label":{"name":"manual-merge-now"},"created_at":"2026-12-01T12:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
JSON
run_hold
expect_hold "hold label never touched (only other or near-miss names) ⇒ not held" 0 ""

# 20. MULTI-PAGE: the deciding event sits on page 2 of the concatenated
#     per-page arrays `gh api --paginate` prints. A per-page reading prints
#     one verdict per page and misses the first case, as in case 7.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T12:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
JSON
pad_pages "$T/timeline.json"
run_hold
expect_hold "multi-page timeline: bot removal newest on page 2 ⇒ held" 1 "label-removed-by-bot:manual-merge"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T12:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
JSON
pad_pages "$T/timeline.json"
run_hold
expect_hold "multi-page timeline: a person's removal on page 2 outranks a page-1 bot removal ⇒ released" 0 ""

# 21. Fail-safe readings ⇒ held. Timestamps are whole seconds, so a
#     person's add and a bot's removal in the same second have no known
#     order. A newest touch that is an ADD while the label list no longer
#     shows the label means a removal the timeline does not show. A removal
#     with no timestamp cannot be placed.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
JSON
run_hold
expect_hold "a person's add and a bot's removal in the same second ⇒ held (fail-safe tie)" 1 "label-removed-by-bot:manual-merge"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_hold "newest touch an add, label not on the PR (removal missing from the timeline) ⇒ held" 1 "label-removed-by-bot:manual-merge"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_fail_closed "a removal with no timestamp ⇒ the read fails closed (Codex round 6; it held before)" "could not read the PR timeline"

# An empty time, or one not in GitHub's YYYY-MM-DDTHH:MM:SSZ form, cannot be
# placed either (Codex round 2): before, the empty one, alone, read as a
# person's removal, and the other sorted as text. Round 2 held on both;
# since Codex round 6 the timeline read itself fails on a label event
# whose time is not a UTC time, which fails the step closed.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"","actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_fail_closed "a person's removal with an empty time ⇒ the read fails closed" "could not read the PR timeline"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00+00:00","actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_fail_closed "a person's removal with a time not in GitHub's form ⇒ the read fails closed" "could not read the PR timeline"

# 22. A bot removed the hold label AND the newest auto-merge event is a
#     human disable: the label reason wins, being the one that needs the
#     hold-label revoke (auto-merge may be armed again since).
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}},
 {"event":"auto_merge_disabled","created_at":"2026-12-01T11:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_hold "a bot's removal plus a newest human disable ⇒ the label reason wins" 1 "label-removed-by-bot:manual-merge"

# 23. hold_label input empty ⇒ the label signal is off, removals included.
reset_case
CASE_HOLD_LABEL=""
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
JSON
run_hold
expect_hold "hold_label input empty ⇒ a bot's removal of manual-merge holds nothing" 0 ""

# 24. FAIL CLOSED: a body Signal 2 reads but the label check cannot (a
#     label field that is not an object) is an unknown hold state. Since
#     Codex round 6 the timeline read itself refuses it.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"unlabeled","label":"manual-merge","created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
JSON
run_hold
expect_fail_closed "a label event the check cannot read fails closed" "could not read the PR timeline"

echo ""
echo "— Codex round 1 (2026-12-08) —"

# 25. FAIL CLOSED: a SUCCESSFUL reply of the wrong shape. `(add // [])`
#     read null, {} and an empty body as an empty timeline, so the step
#     printed "No manual hold detected" for each: a mangled answer lifted
#     a hold a bot had removed. Every page must be a JSON array of events.
for shape in null '{}' ''; do
  reset_case
  printf '%s' "$shape" > "$T/timeline.json"
  run_hold
  expect_fail_closed "timeline reply '${shape:-<empty body>}' (HTTP 200) fails closed, never 'no hold'" "PR timeline"
done

# 26. Same-second ties. Timestamps are whole seconds and the label events
#     in one second are common (946 of 5097 adjacent label events on 340
#     kubernetes PRs, measured 2026-12-08); their event ids rise with time
#     (no inversion in those 5097). So a tie goes by id, and a tie among
#     persons only goes by position when ids are missing: a person who
#     adds and removes the label in one second has lifted the hold. A tie
#     with a non-person that ids cannot order still holds (case 21).
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":7},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":8}]
JSON
run_hold
expect_hold "a person's add and removal in one second, ordered by id ⇒ released" 0 ""

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
JSON
run_hold
expect_hold "a person's add and removal in one second, no ids ⇒ released (persons only: by position)" 0 ""

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":7},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":8}]
JSON
run_hold
expect_hold "a bot's add and a person's removal in one second, the removal's id last ⇒ released" 0 ""

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":9},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":8}]
JSON
run_hold
expect_hold "ids outrank position: a bot's removal with the higher id, listed first ⇒ held" 1 "label-removed-by-bot:manual-merge"

# 27. Label names are case-insensitive on GitHub: a history recorded as
#     Manual-Merge is the hold label's. Matched exactly, a bot's removal of
#     it read as "never touched" and lifted the hold.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"Manual-Merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"unlabeled","label":{"name":"Manual-Merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":2}]
JSON
run_hold
expect_hold "a bot removed the hold label recorded as Manual-Merge ⇒ held" 1 "label-removed-by-bot:manual-merge"

# 28. The timeline read is bounded: 30 pages of 100 at most, past which it
#     fails closed. Unbounded, a 31-page timeline was read whole, its
#     person's removal on page 31 lifting the hold. A 30th, short page is
#     still read (the cap is not off by one).
reset_case
{ filler_pages 30
  echo '[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":2}]'
} > "$T/timeline.json"
run_hold
expect_fail_closed "a timeline longer than 30 pages of 100 fails closed" "longer than 30 pages"
expect_calls "  … after 30 page reads per attempt, 3 attempts" "/timeline" 90

reset_case
{ filler_pages 29
  echo '[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":2}]'
} > "$T/timeline.json"
run_hold
expect_hold "a bot's removal on page 30 of 30 ⇒ held (page 30 is read)" 1 "label-removed-by-bot:manual-merge"

echo ""
echo "— Codex round 3 (2026-12-08) —"

# 29. A bot adds the hold label, which starts this run (callers subscribe to
#     `labeled`), and removes it again before the step reads; the timeline
#     does not show either yet, only a person's earlier add and removal.
#     Read alone, that history lifts the hold; checked against the run's own
#     trigger, it is stale.
reset_case
CASE_TRIGGER_ACTION=labeled; CASE_TRIGGER_LABEL=manual-merge; CASE_TRIGGER_TYPE=Bot
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":2}]
JSON
run_hold
expect_hold "started by a bot's add the timeline does not show yet ⇒ held" 1 "label-removed-by-bot:manual-merge"

reset_case
CASE_TRIGGER_ACTION=unlabeled; CASE_TRIGGER_LABEL=Manual-Merge; CASE_TRIGGER_TYPE=User
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":2}]
JSON
run_hold
expect_hold "started by a person's removal the timeline shows (trigger in another case) ⇒ released" 0 ""

# 30. Started by a person's removal the timeline does not show at all: "never
#     touched" would lift the hold on no evidence; it holds until a run
#     whose timeline shows the removal.
reset_case
CASE_TRIGGER_ACTION=unlabeled; CASE_TRIGGER_LABEL=manual-merge; CASE_TRIGGER_TYPE=User
run_hold
expect_hold "started by a person's removal the timeline does not show at all ⇒ held (fail closed)" 1 "label-removed-by-bot:manual-merge"

echo ""
echo "— Codex round 6 (2026-12-08) —"

# 31. An entry that is not a timeline event fails the read. Codex's case: a
#     reply of one empty object ([{}]) read as a timeline with no touch of
#     the hold label, which, with the label off the PR, lifted the hold. So
#     did an entry with no event name after a person's removal, though it
#     may be a bot's newer change. A label event with no label name fails
#     the read too; one with no actor reads, and holds (case 16).
reset_case
echo '[{}]' > "$T/timeline.json"
run_hold
expect_fail_closed "a timeline of one empty object ([{}]) ⇒ the read fails closed, never 'no hold'" "could not read the PR timeline"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":2},
 {"label":{"name":"manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":3}]
JSON
run_hold
expect_fail_closed "a person's removal, then an entry with no event name ⇒ the read fails closed" "could not read the PR timeline"

reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":2},
 {"event":"labeled","created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":3}]
JSON
run_hold
expect_fail_closed "a person's removal, then a label event with no label name ⇒ the read fails closed" "could not read the PR timeline"

echo ""
echo "— Codex round 7 (2026-12-09) —"

# 32. A read ends only where GitHub says the list ends. The read stopped at
#     the first page of fewer than 100 entries, but a short page can have a
#     page after it (GitHub can drop, after paging, entries the token cannot
#     see), so a bot's newer removal there went unread and a person's older
#     removal lifted the hold. The read now follows the Link header's next
#     page, at most 30 pages, and fails closed when page 30 still has a next
#     page, when a page after the first has no Link header, when the header
#     does not parse, or when its next page is not the page after. A page
#     with no next page ends the read, full or not.
PERSON_REMOVES='[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":2}]'
BOT_CYCLES='[{"event":"labeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":3},{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T12:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":4}]'
reset_case
printf '%s\n%s\n' "$PERSON_REMOVES" "$BOT_CYCLES" > "$T/timeline.json"
run_hold
expect_hold "a short page 1 (a person's removal) with a next page (a bot's add and removal) ⇒ held" 1 "label-removed-by-bot:manual-merge"
expect_calls "  … after reading both pages" "/timeline" 2

reset_case
{ filler_pages 29; echo "$PERSON_REMOVES"; echo "$BOT_CYCLES"; } > "$T/timeline.json"
run_hold
expect_fail_closed "page 30 is short and still has a next page (a bot's removal on page 31) ⇒ fails closed" "longer than 30 pages"

reset_case
{ filler_pages 2; echo "$PERSON_REMOVES"; } > "$T/timeline.json"
: > "$T/link-2"
run_hold
expect_fail_closed "page 2 of 3 is full and has no Link header ⇒ fails closed" "could not read the PR timeline"

reset_case
{ filler_pages 1; echo "$PERSON_REMOVES"; } > "$T/timeline.json"
echo 'garbage' > "$T/link-1"
run_hold
expect_fail_closed "page 1 is full and its Link header does not parse ⇒ fails closed" "could not read the PR timeline"

reset_case
jq -cn --argjson e "$PERSON_REMOVES" \
  '[range(98) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}] + $e' \
  > "$T/timeline.json"
run_hold
expect_hold "exactly 100 events on one page with no Link header, a person's removal last ⇒ released" 0 ""
expect_calls "  … after one page read (the read ends where GitHub says, not on an empty page 2)" "/timeline" 1

# 33. An empty label name is no name: the read fails. The judge skipped the
#     event, as a change of some other label, so the person's older removal
#     lifted the hold.
reset_case
cat > "$T/timeline.json" <<'JSON'
[{"event":"unlabeled","label":{"name":"manual-merge"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":2},
 {"event":"labeled","label":{"name":""},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":3}]
JSON
run_hold
expect_fail_closed "a person's removal, then a label event with an empty label name ⇒ the read fails closed" "could not read the PR timeline"

echo ""
if [ "$failed" -gt 0 ]; then
  echo "FAIL: manual-hold gate case(s) regressed."
  exit 1
fi
echo "OK: all manual-hold gate cases pass."
