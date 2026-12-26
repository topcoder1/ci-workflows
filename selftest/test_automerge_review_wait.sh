#!/usr/bin/env bash
# Behavioral test for the REVIEW-COMPLETION wait in claude-author-automerge.yml's
# quiet-period gate (WS2 step 1 of a fleet repo's maintenance program, 2026-09-29).
#
# WHY. The quiet gate arms only after findings_quiet_minutes of silence since
# the newest authored commit, inline comment, top-level bot comment,
# ready/reopen event and the PR's creation. Today a review lane's CLEAN comment
# is what stretches that window while a slower lane is still working: Claude
# Review lands at minute 7, the window moves to minute 27, and a Codex finding
# at minute 16 is read by the detector before the arm. WS2 steps 2-5 stop the
# clean comments. Without this wait the window would then be anchored on the
# push alone, and a review that finishes after minute 20 (a slow model, a
# queued runner) would post its finding after the arm: the hole the gate closes.
# So the gate now also requires the newest non-skipped attempt of each
# matching review check (per app and name) on the head commit to have
# completed with success, neutral or skipped before it consults the detector.
#
# Cases:
#   R1  THE HOLE (AC2.3): the window has passed but a review is still running
#       and posts a finding when it completes. The gate waits for completion
#       and the detector declines. Before the change the gate consulted
#       before the finding existed and armed.
#   R2  a late clean review: wait for completion, then arm.
#   R3  over-correction guard: a review that already completed adds no wait.
#   R4a over-correction guard: only REVIEW checks hold the gate. A running
#       pytest, lint job or look-alike name does not.
#   R4b a caller-prefixed review lane (`review_standard / Codex Review`) holds it.
#   R5  the newest attempt of a check decides (a re-run supersedes).
#   R6  a token without `checks: read` falls back to the pre-change behavior,
#       loudly: one ::warning:: per run, never silently.
#   R7  any other read failure fails CLOSED, including a 403 that is a rate
#       limit rather than a missing permission.
#   R8  a review still running at the cap declines (quiet-cap) and names it.
#   R9  an empty review_check_names input is the pre-change behavior: no read.
#   R10 pagination: a running review on page 2 still holds the gate (the stub
#       serves page 2 only to a --paginate read).
#   R11 a failed newest attempt is not a finished review: the gate waits for
#       the re-run, which posts a finding the detector then sees.
#   R12 a failed attempt nobody re-runs declines at the cap, named with its
#       conclusion.
#   R13 a queued review (not yet in_progress) holds the gate.
#   R14 an empty HEAD_SHA fails closed without reading check runs.
#   R15 a control character in a check-run name cannot start a workflow
#       command in the log.
#   R16 two apps publishing the same check name are judged separately: one
#       app's finished run cannot hide another app's running review.
#   R17 a successful read whose body is empty or not the documented shape
#       fails closed, never reads as "no reviews".
#   R18 the runner's legacy `##[command]` syntax, which it recognises
#       anywhere in a line, is neutralised in printed names too.
#   R19 a newer SKIPPED attempt cannot hide a running one: a PR readied
#       seconds after a push gets a skipped draft-payload run of the same
#       lane that can carry the higher id (seen in the fleet's private Claude configuration repository).
#   R20 the cap bounds the waiting, not the clearing: a review that
#       completes during the poll that crosses the cap clears on that poll.
#   R21 an all-skipped check counts as done: a lane that skipped every
#       attempt (drafts, cost gates) carries no review to wait for.
#   R22 a lane that runs its model in a job of its own (codex-review.yml)
#       publishes `<caller> / model / Codex Review`, and `<caller> / Codex
#       Review` only once that job has finished, about a second later. A
#       poll in that second must not read the lane as done.
#   R23 an entry naming the second stage (`review / Codex Review`) covers
#       the first stage too, so the gate waits while the model runs.
#   R24 an earlier run's second stage does not stand in for this run's.
#   R25 over-correction guard: a ` / model / ` name that matches no entry
#       never holds the gate, and a lane whose two stages finished clears.
#   R26 a first stage that skipped (a draft) needs no second stage.
#   R27 another app's same-named check does not stand in for the second
#       stage.
#   R28 a skipped second stage from another run does not stand in for this
#       run's either: only one that ran counts.
#   R29 a run cancelled between the stages (the model stage succeeded, the
#       second stage skipped) waits until the cap, as the one job's
#       cancelled check did, rather than reading as done with nothing posted.
#   R30 two runs on one commit: another run's finished second stage does
#       not stand in for this run's, even with a higher id. Stages pair by
#       run (check suite), not by id order.
#   R31 "Re-run failed jobs" re-runs only the second stage and copies the
#       finished first stage with a NEW, higher id and its old times (seen
#       on this repo, run 45621613009). The re-run second stage answers the
#       copy, so the gate clears once it finishes rather than at the cap.
#   R32 "Re-run all jobs": the first attempt's second stage, in the same run
#       but started before this attempt's first stage finished, does not
#       stand in for this attempt's. Guards the time rule.
#   R33 a check run without a check suite answers nothing (fails closed:
#       the gate waits until the cap).
#   R34 a run cancelled between its stages is not answered by another run's
#       comment stage that started after its model stage finished: only its
#       own run's counts. Guards the run rule (the time rule alone passes it).
#   R35 two runs on one commit, the newer one's model stage finished first,
#       so its comment stage holds the LOWER id: the older run's finished
#       comment stage must not hide the newer one's, still running.
#   R36 the same two runs, both finished: the newer run's comment stage
#       failed (an outage, nothing posted) and the older run's passed. The
#       newer run's failure waits for a re-run until the cap, as the one
#       job's newest check did, rather than reading as done.
#   S1  structural: the read paginates and asks for every attempt (filter=all).
#   S2  structural: HEAD_SHA and REVIEW_CHECK_NAMES are bound in THIS step's env.
#
# Run from the repo root:
#   bash selftest/test_automerge_review_wait.sh
set -euo pipefail

WF=.github/workflows/claude-author-automerge.yml
failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# ---------------------------------------------------------------------------
# Extract the gate's run block and env block: the shipped bash, not a copy.
# ---------------------------------------------------------------------------
awk '
  /^      - name: Quiet period \+ unaddressed findings$/ { in_step=1 }
  in_step && /^        run: \|/ { in_run=1; next }
  in_run {
    if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print }
    else { exit }
  }
' "$WF" > "$T/qf.sh"
awk '
  /^      - name: Quiet period \+ unaddressed findings$/ { in_step=1 }
  in_step && /^        run: \|/ { exit }
  in_step { print }
' "$WF" > "$T/qf_env.yml"

if ! grep -q 'read_anchor' "$T/qf.sh"; then
  echo "✗ could not extract the quiet/findings run block from $WF"
  exit 1
fi
echo "✓ extracted quiet/findings step ($(wc -l < "$T/qf.sh" | tr -d ' ') lines)"

# S1. One page of check runs holds at most 100; a PR with many checks pushes a
# review lane onto page 2 (R10 exercises the aggregation). filter=all returns
# every attempt so the newest one can decide (R5), whatever GitHub's default
# `latest` filter treats as latest.
# shellcheck disable=SC2016  # ${HEAD_SHA} is the literal text searched for.
if grep -q -- '--paginate' <<<"$(grep -F 'commits/${HEAD_SHA}/check-runs?filter=all&per_page=100' "$T/qf.sh")"; then
  echo "✓ S1 the check-runs read paginates and asks for every attempt"
else
  echo "✗ S1 the check-runs read must use filter=all&per_page=100 with --paginate"
  failed=1
fi

# S2. The run block is ${{ }}-free, so the two values live in the step's env.
# A missing binding leaves REVIEW_CHECK_NAMES empty, which is R9: the wait
# silently switched off with nothing red.
# shellcheck disable=SC2016  # the ${{ }} is the literal workflow text searched for.
if grep -q 'HEAD_SHA: ${{ github.event.pull_request.head.sha }}' "$T/qf_env.yml" &&
   grep -q 'REVIEW_CHECK_NAMES: ${{ inputs.review_check_names }}' "$T/qf_env.yml"; then
  echo "✓ S2 HEAD_SHA and REVIEW_CHECK_NAMES are bound in the step env"
else
  echo "✗ S2 the quiet step's env must bind HEAD_SHA and REVIEW_CHECK_NAMES"
  failed=1
fi

# ---------------------------------------------------------------------------
# Stubs. Fake clock: NOW lives in $T_NOW; `date -u +%s` reads it and `sleep N`
# advances it by N. Anchor timestamps:
#   OLD    2026-01-01T00:00:00Z -> 1000000   (age 7000s at NOW0: window passed)
#   YOUNG  2026-01-01T02:00:00Z -> 1006800   (age  200s at NOW0: 1000s left)
# A check run is fixture {id, name, done_at}; the gh stub reports it completed
# once NOW >= done_at, so a review "finishes" while the gate sleeps. It is
# listed once NOW >= appear_at (default 0), started at start_at (default
# appear_at), in check suite `suite` (default 1: one run) from app app_id.
# ---------------------------------------------------------------------------
NOW0=1007000
DONE=$((NOW0 + 360))
PAST=$((NOW0 - 100))
NEVER=$((NOW0 + 999999))
mkdir -p "$T/bin"

cat > "$T/bin/date" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-u" ] && [ "$2" = "+%s" ]; then cat "$T_NOW"; exit 0; fi
if [ "$1" = "-u" ] && [ "$2" = "-d" ]; then
  case "$3" in
    2026-01-01T00:00:00Z) echo 1000000 ;;
    2026-01-01T02:00:00Z) echo 1006800 ;;
    *) echo "date-stub: unmapped timestamp '$3'" >&2; exit 1 ;;
  esac
  exit 0
fi
echo "date-stub: unexpected args: $*" >&2; exit 1
EOF

cat > "$T/bin/sleep" <<'EOF'
#!/usr/bin/env bash
echo "$1" >> "$T_DIR/sleep.log"
n=$(cat "$T_NOW"); echo $(( n + ${1%.*} )) > "$T_NOW"
exit 0
EOF

cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$T_DIR/gh.log"
case "$*" in
  *commits/*/check-runs*)
    if [ -f "$T_DIR/checkruns_error" ]; then cat "$T_DIR/checkruns_error" >&2; exit 1; fi
    if [ -f "$T_DIR/checkruns_raw" ]; then cat "$T_DIR/checkruns_raw"; exit 0; fi
    now=$(cat "$T_NOW")
    for page in "$T_DIR"/checkruns_page*.json; do
      case "$page" in
        */checkruns_page1.json) ;;
        *) case "$*" in *--paginate*) ;; *) continue ;; esac ;;
      esac
      jq -c --argjson now "$now" '{total_count: length, check_runs: map(select($now >= (.appear_at // 0))
        | {id, name, app: {id: (.app_id // 1)},
           check_suite: (if .suite == "none" then null else {id: (.suite // 1)} end),
           status: (if $now >= .done_at then "completed" else (.before // "in_progress") end),
           conclusion: (if $now >= .done_at then (.conclusion // "success") else null end),
           started_at: ((.start_at // .appear_at // 0) | todate),
           completed_at: (if $now >= .done_at then (.done_at | todate) else null end)})}' "$page"
    done
    exit 0 ;;
  *pulls/*/commits*)
    cat "$T_DIR/commits.json"; exit 0 ;;
  *pulls/*/comments*)
    echo '[]'; exit 0 ;;
  *issues/*/timeline*)
    echo '[]'; exit 0 ;;
  *contents/.github/scripts/unaddressed-findings.sh*)
    printf '{"type":"file","encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "$T_DIR/checker_stub.sh" | tr -d ' ')" "$(base64 < "$T_DIR/checker_stub.sh" | tr -d '\n')"; exit 0 ;;
  *issues/*/comments*--jq*)
    exit 0 ;;
  *issues/*/comments*)
    echo '[]'; exit 0 ;;
  "pr merge --disable-auto"*)
    echo "disable-auto" >> "$T_DIR/calls.log"; exit 0 ;;
  "pr view"*)
    echo "OFF"; exit 0 ;;
  "pr comment"*)
    echo "comment-posted" >> "$T_DIR/calls.log"; exit 0 ;;
  "api -X PATCH"*)
    echo "comment-patched" >> "$T_DIR/calls.log"; exit 0 ;;
  *)
    echo "gh-stub: unmatched: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/date" "$T/bin/sleep" "$T/bin/gh"

DEFAULT_NAMES=$'Claude Review\nCodex Review\nClaude Adversarial Review\nverifier-evidence-bound-runner\n'

new_case() {
  CASE=$(mktemp -d "$T/case.XXXXXX")
  # The detector reports a finding only once the late review has posted it.
  cat > "$CASE/checker_stub.sh" <<'EOF'
#!/usr/bin/env bash
now=$(cat "$T_NOW")
if [ -f "$T_DIR/finding_at" ] && [ "$now" -ge "$(cat "$T_DIR/finding_at")" ]; then
  echo "stub: a finding the late review posted"; exit 1
fi
echo "stub: no unaddressed findings"; exit 0
EOF
  echo "$NOW0" > "$CASE/now"
  : > "$CASE/gh.log"; : > "$CASE/sleep.log"; : > "$CASE/calls.log"; : > "$CASE/output"
  echo '[{"parents":[{"sha":"x"}],"commit":{"committer":{"date":"2026-01-01T00:00:00Z"}}}]' > "$CASE/commits.json"
  echo '[]' > "$CASE/checkruns_page1.json"
}
runs() {  # $1 = page number, then "id|name|done_at[|appear_at|before|conclusion|suite]" per run
  local page=$1; shift
  printf '%s\n' "$@" | jq -R -s 'split("\n") | map(select(length > 0) | split("|")
    | {id: (.[0] | tonumber), name: .[1], done_at: (.[2] | tonumber),
       appear_at: ((.[3] // "0") | if . == "" then 0 else tonumber end),
       before: ((.[4] // "") | if . == "" then "in_progress" else . end),
       conclusion: ((.[5] // "") | if . == "" then "success" else . end),
       suite: ((.[6] // "") | if . == "" then 1 else tonumber end)})' > "$CASE/checkruns_page$page.json"
}
exec_gate() {  # $1 = REVIEW_CHECK_NAMES, $2 = HEAD_SHA (default abc123)
  set +e
  PATH="$T/bin:$PATH" T_DIR="$CASE" T_NOW="$CASE/now" \
    GITHUB_OUTPUT="$CASE/output" GITHUB_REPOSITORY="o/r" \
    PR=1 PR_URL="https://example.invalid/pr/1" QUIET_MINUTES=20 \
    PR_CREATED_AT="" HEAD_SHA="${2-abc123}" REVIEW_CHECK_NAMES="$1" \
    bash "$T/qf.sh" > "$CASE/stdout" 2>&1
  RC=$?
  set -e
}
polls() { grep -c '^60$' "$CASE/sleep.log" || true; }
report() {  # $1 = case id, $2 = description; uses RC and the case files
  echo "     rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] sleeps=[$(tr '\n' ' ' < "$CASE/sleep.log")]"
  echo "     stdout tail: $(tail -3 "$CASE/stdout" | tr '\n' ' ')"
}

# ---------------------------------------------------------------------------
# R1. THE HOLE. Every anchor is 7000s old, so the 1200s window has passed.
# Codex is still running and posts a finding when it completes 360s from now.
# The gate must poll until the review completes, then let the detector see
# the finding and decline.
# ---------------------------------------------------------------------------
new_case
runs 1 "10|review / Claude Review|$PAST" "11|review / Codex Review|$DONE"
echo "$DONE" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 6 ] && grep -q 'disable-auto' "$CASE/calls.log"; then
  echo "✓ R1 a review still running past the window is waited for; its finding declines the arm"
else
  echo "✗ R1 the gate did not wait for the running review (the hole WS2 steps 2-5 would reopen)"
  report
  failed=1
fi

# R2. The same late review comes back clean: wait for it, then arm.
new_case
runs 1 "10|review / Claude Review|$PAST" "11|review / Codex Review|$DONE"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && grep -q '^reason=quiet+clean$' "$CASE/output" \
   && [ "$(polls)" -eq 6 ]; then
  echo "✓ R2 a late clean review is waited for, then the gate clears"
else
  echo "✗ R2 a late clean review did not produce wait-then-clear"
  report
  failed=1
fi

# R3. Over-correction guard: reviews that already completed add no wait.
new_case
runs 1 "10|review / Claude Review|$PAST" "11|review / Codex Review|$PAST"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ R3 completed reviews add no wait"
else
  echo "✗ R3 completed reviews still held the gate"
  report
  failed=1
fi

# R4a. Over-correction guard: only review lanes hold the gate. The rest of CI
# (pytest, lint) and names that merely resemble a lane never do; the required
# checks already gate the merge itself.
new_case
runs 1 "20|pytest|$NEVER" "21|lint / actionlint|$NEVER" "22|Codex Review Summary|$NEVER" \
  "23|review / Codex Reviewer|$NEVER" "24|review / Claude Review|$PAST" "25|pre-Codex Review|$NEVER"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ R4a running non-review checks and look-alike names do not hold the gate"
else
  echo "✗ R4a a non-review check held the gate"
  report
  failed=1
fi

# R4b. A caller job id prefixes the reusable job name: `review_standard / Codex Review`.
new_case
runs 1 "30|review_standard / Codex Review|$DONE"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ "$(polls)" -eq 6 ]; then
  echo "✓ R4b a caller-prefixed review lane holds the gate until it completes"
else
  echo "✗ R4b the gate did not match '<caller job> / Codex Review'"
  report
  failed=1
fi

# R5. The newest attempt decides. A re-run (higher id) still running holds the
# gate even though an earlier attempt completed, and an earlier attempt still
# listed as running does not hold it once a newer attempt completed.
new_case
runs 1 "41|review / Claude Review|$DONE" "40|review / Claude Review|$PAST"
exec_gate "$DEFAULT_NAMES"
r5a_ok=0
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ "$(polls)" -eq 6 ]; then r5a_ok=1; fi
new_case
runs 1 "41|review / Claude Review|$PAST" "40|review / Claude Review|$NEVER"
exec_gate "$DEFAULT_NAMES"
if [ "$r5a_ok" -eq 1 ] && [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ R5 the newest attempt of each review check decides"
else
  echo "✗ R5 the gate did not judge each review by its newest attempt (r5a_ok=$r5a_ok)"
  report
  failed=1
fi

# R6. A token without `checks: read` (28 of 42 callers on 2026-09-29) falls
# back to the pre-change behavior and says so once per run. A YOUNG commit
# makes the loop run twice, so "once" is tested, not assumed.
new_case
echo '[{"parents":[{"sha":"x"}],"commit":{"committer":{"date":"2026-01-01T02:00:00Z"}}}]' > "$CASE/commits.json"
echo 'gh: Resource not accessible by integration (HTTP 403)' > "$CASE/checkruns_error"
exec_gate "$DEFAULT_NAMES"
warnings=$(grep -c '::warning::' "$CASE/stdout" || true)
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ "$warnings" -eq 1 ] \
   && [ "$(tr '\n' ' ' < "$CASE/sleep.log")" = "1000 " ]; then
  echo "✓ R6 a token without checks: read falls back to the comment window with one warning"
else
  echo "✗ R6 the missing-permission fallback misbehaved (warnings=$warnings)"
  report
  failed=1
fi

# R7. Every other failure fails closed: a server error, and a 403 that is a
# secondary rate limit, not a missing permission. Three attempts, then exit 1.
r7_ok=1
for err in 'gh: Server Error (HTTP 502)' 'gh: You have exceeded a secondary rate limit (HTTP 403)'; do
  new_case
  echo "$err" > "$CASE/checkruns_error"
  exec_gate "$DEFAULT_NAMES"
  attempts=$(grep -c 'check-runs' "$CASE/gh.log" || true)
  if [ "$RC" -ne 1 ] || grep -q '^clear=' "$CASE/output" || [ "$attempts" -ne 3 ] \
     || ! grep -q 'check runs' "$CASE/stdout"; then
    echo "✗ R7 '$err' did not fail closed after 3 attempts (attempts=$attempts)"
    report
    r7_ok=0
  fi
done
if [ "$r7_ok" -eq 1 ]; then
  echo "✓ R7 other check-runs read failures fail closed after 3 attempts"
else
  failed=1
fi

# R8. A review that never finishes: poll to the cap (3 x 1200s), then decline
# via quiet-cap, disarm, and name the lane that was still running.
new_case
runs 1 "50|review / Codex Review|$NEVER"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=quiet-cap$' "$CASE/output" \
   && grep -q 'disable-auto' "$CASE/calls.log" && grep -q 'review / Codex Review' "$CASE/stdout"; then
  echo "✓ R8 a review still running at the cap declines via quiet-cap and is named"
else
  echo "✗ R8 the cap path did not decline and name the running review"
  report
  failed=1
fi

# R9. An empty input is the pre-change behavior: no check-runs read at all.
new_case
runs 1 "60|review / Codex Review|$NEVER"
exec_gate ""
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && ! grep -q 'check-runs' "$CASE/gh.log" \
   && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ R9 an empty review_check_names reads no check runs and waits for none"
else
  echo "✗ R9 an empty review_check_names still read or waited on check runs"
  report
  failed=1
fi

# R10. Pagination: page 1 is complete, page 2 has the running review.
new_case
runs 1 "70|review / Claude Review|$PAST"
runs 2 "71|review / Codex Review|$DONE"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ "$(polls)" -eq 6 ]; then
  echo "✓ R10 a running review on page 2 still holds the gate"
else
  echo "✗ R10 the gate read only page 1 of the check runs"
  report
  failed=1
fi

# R11. The newest attempt FAILED 100s ago (a Claude API error, a runner
# loss). That is not a finished review: the gate waits for the re-run, which
# appears 300s from now, completes at 600s and posts a finding. Counting the
# failure as done would consult now, before the finding exists, and arm
# (a fleet pull request's timeline, where only a manual-merge label stopped it).
new_case
REDO=$((NOW0 + 600))
runs 1 "81|review / Claude Review|$REDO|$((NOW0 + 300))" "80|review / Claude Review|$PAST|||failure"
echo "$REDO" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 10 ]; then
  echo "✓ R11 a failed newest attempt is waited on; the re-run's finding declines the arm"
else
  echo "✗ R11 a failed review attempt was treated as a finished review"
  report
  failed=1
fi

# R12. A failed attempt that nobody re-runs: poll to the cap, then decline
# via quiet-cap and name the lane with its conclusion.
new_case
runs 1 "90|review / Codex Review|$PAST|||timed_out"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=quiet-cap$' "$CASE/output" \
   && grep -q 'review / Codex Review (timed_out)' "$CASE/stdout"; then
  echo "✓ R12 a failed attempt nobody re-runs declines at the cap, named with its conclusion"
else
  echo "✗ R12 a failed attempt nobody re-ran did not decline at the cap with its conclusion"
  report
  failed=1
fi

# R13. Queued, waiting, pending and requested are running too, not just
# in_progress.
new_case
runs 1 "100|review / Codex Review|$DONE||queued"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ "$(polls)" -eq 6 ]; then
  echo "✓ R13 a queued review holds the gate until it completes"
else
  echo "✗ R13 a queued review did not hold the gate"
  report
  failed=1
fi

# R14. An empty HEAD_SHA would read commits//check-runs: fail closed before
# reading anything.
new_case
runs 1 "110|review / Codex Review|$NEVER"
exec_gate "$DEFAULT_NAMES" ""
if [ "$RC" -eq 1 ] && ! grep -q '^clear=' "$CASE/output" && ! grep -q 'check-runs' "$CASE/gh.log"; then
  echo "✓ R14 an empty HEAD_SHA fails closed without a check-runs read"
else
  echo "✗ R14 an empty HEAD_SHA did not fail closed before reading check runs"
  report
  failed=1
fi

# R15. Check-run names come from workflow job names, which a PR can set. A
# newline in one must not start a line with a workflow command in the log
# (the gate prints pending names on its poll and cap lines).
new_case
jq -n --argjson never "$NEVER" '[{id: 120, name: "x\n::error::injected / Codex Review", done_at: $never}]' \
  > "$CASE/checkruns_page1.json"
exec_gate "$DEFAULT_NAMES"
if grep -q '^reason=quiet-cap$' "$CASE/output" && ! grep -q '^::error::injected' "$CASE/stdout"; then
  echo "✓ R15 a control character in a check-run name cannot start a workflow command"
else
  echo "✗ R15 a check-run name reached the log with its control characters"
  report
  failed=1
fi

# R16. Two apps can publish a check with the same name. Judging by name
# alone keeps only the highest id, so app 2's finished run would hide app
# 1's running review. Each app's newest attempt is judged on its own.
new_case
jq -n --argjson finish "$DONE" --argjson past "$PAST" \
  '[{id: 130, app_id: 1, name: "review / Codex Review", done_at: $finish},
    {id: 131, app_id: 2, name: "review / Codex Review", done_at: $past}]' > "$CASE/checkruns_page1.json"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ "$(polls)" -eq 6 ]; then
  echo "✓ R16 one app's finished check cannot hide another app's running review"
else
  echo "✗ R16 a same-named check from another app hid a running review"
  report
  failed=1
fi

# R17. gh exits 0 but the body is empty, an object without check_runs, or
# check_runs null. None of those says "no reviews": each fails closed.
r17_ok=1
for body in '' '{}' '{"check_runs":null}' '[]'; do
  new_case
  runs 1 "140|review / Codex Review|$NEVER"
  printf '%s' "$body" > "$CASE/checkruns_raw"
  exec_gate "$DEFAULT_NAMES"
  if [ "$RC" -ne 1 ] || grep -q '^clear=' "$CASE/output"; then
    echo "✗ R17 a check-runs body of '${body}' did not fail closed"
    report
    r17_ok=0
  fi
done
if [ "$r17_ok" -eq 1 ]; then
  echo "✓ R17 an empty or malformed check-runs body fails closed"
else
  failed=1
fi

# R18. The runner still parses the legacy ##[command] syntax anywhere in a
# line (actions/runner ActionCommand.TryParse uses IndexOf), so a job name
# carrying it must not reach the poll or cap lines intact.
new_case
jq -n --argjson never "$NEVER" '[{id: 150, name: "##[add-mask]true / Codex Review", done_at: $never}]' \
  > "$CASE/checkruns_page1.json"
exec_gate "$DEFAULT_NAMES"
if grep -q '^reason=quiet-cap$' "$CASE/output" && ! grep -qF '##[add-mask]' "$CASE/stdout"; then
  echo "✓ R18 a legacy ##[command] in a check-run name is neutralised"
else
  echo "✗ R18 a legacy ##[command] in a check-run name reached the log intact"
  report
  failed=1
fi

# R19. Readying a PR seconds after a push runs the review lanes twice on one
# commit: the draft-payload run skips `review / Claude Review` (the lane is
# gated on draft == false), and its check run can get the HIGHER id than the
# live one (seen in the fleet's private Claude configuration repository: live 108465151842, skipped
# 108465152578). A skipped attempt carries no review, so it must never
# stand in for the live attempt that is still running.
new_case
runs 1 "10|review / Claude Review|$DONE" "11|review / Claude Review|$PAST|||skipped"
echo "$DONE" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 6 ]; then
  echo "✓ R19 a newer skipped attempt cannot hide a running review"
else
  echo "✗ R19 a newer skipped attempt hid a running review"
  report
  failed=1
fi

# R20. The cap bounds the waiting, not the clearing. A young commit makes the
# first sleep 1000s, so the 60s polls reach 3580s, then 3640s: past the
# 3600s cap. The review completes at 3620s, inside that last poll, so the
# gate clears on it (quiet window elapsed, review finished) rather than
# declining a PR that is ready.
new_case
echo '[{"parents":[{"sha":"x"}],"commit":{"committer":{"date":"2026-01-01T02:00:00Z"}}}]' > "$CASE/commits.json"
runs 1 "160|review / Codex Review|$((NOW0 + 3620))"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && grep -q '^reason=quiet+clean$' "$CASE/output" \
   && ! grep -q 'disable-auto' "$CASE/calls.log"; then
  echo "✓ R20 a review completing during the poll that crosses the cap still clears"
else
  echo "✗ R20 a review completing during the poll that crosses the cap did not clear"
  report
  failed=1
fi

# R21. A check whose every attempt was skipped carries no review, so it counts
# as done: no wait, and the gate clears on an aged window. Pins the fallback
# in the grouping (dropping it makes jq error and fail closed) and the
# acceptance of `skipped` (dropping it polls to the cap and declines).
new_case
runs 1 "170|review / Claude Review|$PAST|||skipped" "171|review / Claude Review|$PAST|||skipped"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ R21 an all-skipped check counts as done"
else
  echo "✗ R21 an all-skipped check did not count as done"
  report
  failed=1
fi

# R22. THE GAP between a two-job lane's stages. A job that `needs` another is
# created only when that one completes (codex-review.yml's comment job, about
# a second after the model job). The poll at DONE sees the model stage
# finished and no `review / Codex Review` yet; the comment stage appears a
# second later and posts a finding. Before the two-stage rule the gate read
# that poll as done and armed.
new_case
runs 1 "10|review / Claude Review|$PAST" "11|review / model / Codex Review|$DONE" \
  "12|review / Codex Review|$((DONE + 30))|$((DONE + 1))"
echo "$((DONE + 30))" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 7 ] && grep -q 'disable-auto' "$CASE/calls.log"; then
  echo "✓ R22 a finished model stage waits for its comment stage, whose finding declines the arm"
else
  echo "✗ R22 the gate read a two-job lane as done between its stages"
  report
  failed=1
fi

# R23. An entry naming the second stage covers the first: with only
# `review / Codex Review` configured, the gate still waits while the model
# stage runs, and then for the comment stage.
new_case
runs 1 "11|review / model / Codex Review|$DONE" "12|review / Codex Review|$((DONE + 30))|$((DONE + 1))"
echo "$((DONE + 30))" > "$CASE/finding_at"
exec_gate "review / Codex Review"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 7 ]; then
  echo "✓ R23 an entry naming the comment stage also waits for the model stage"
else
  echo "✗ R23 an entry naming the comment stage did not wait for the model stage"
  report
  failed=1
fi

# R24. An earlier run's comment stage (lower id than this run's model stage)
# does not stand in for this run's.
new_case
runs 1 "5|review / Codex Review|$PAST" "11|review / model / Codex Review|$DONE" \
  "12|review / Codex Review|$((DONE + 30))|$((DONE + 1))"
echo "$((DONE + 30))" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 7 ]; then
  echo "✓ R24 an earlier run's comment stage does not stand in for this run's"
else
  echo "✗ R24 an earlier run's comment stage stood in for this run's"
  report
  failed=1
fi

# R25. Over-correction guard: a ` / model / ` check that matches no entry
# never holds the gate, and a two-job lane whose stages both finished clears.
new_case
runs 1 "20|ml / model / train|$NEVER" "21|review / model / Codex Review|$PAST" "22|review / Codex Review|$PAST|$PAST"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ R25 a finished two-job lane clears, and an unlisted ' / model / ' check holds nothing"
else
  echo "✗ R25 a finished two-job lane or an unlisted ' / model / ' check held the gate"
  report
  failed=1
fi

# R26. A model stage that skipped (a draft) carries no review and needs no
# comment stage.
new_case
runs 1 "30|review / model / Codex Review|$PAST|||skipped"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ R26 a skipped model stage needs no comment stage"
else
  echo "✗ R26 a skipped model stage held the gate"
  report
  failed=1
fi

# R27. Another app's check with the comment stage's name does not stand in
# for it: the stages are one lane, so one app.
new_case
jq -n --argjson done "$DONE" --argjson past "$PAST" '[
  {id: 11, name: "review / model / Codex Review", done_at: $done},
  {id: 13, name: "review / Codex Review", done_at: $past, app_id: 2},
  {id: 14, name: "review / Codex Review", done_at: ($done + 30), appear_at: ($done + 1)}
]' > "$CASE/checkruns_page1.json"
echo "$((DONE + 30))" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 7 ]; then
  echo "✓ R27 another app's same-named check does not stand in for the comment stage"
else
  echo "✗ R27 another app's same-named check stood in for the comment stage"
  report
  failed=1
fi

# R28. A skipped check with the comment stage's name, from another run (a
# newer id than this run's model stage), does not stand in for this run's
# comment stage: it posted nothing and evaluated nothing.
new_case
runs 1 "11|review / model / Codex Review|$DONE" "12|review / Codex Review|$PAST|||skipped" \
  "14|review / Codex Review|$((DONE + 30))|$((DONE + 1))"
echo "$((DONE + 30))" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 7 ]; then
  echo "✓ R28 a skipped comment-stage check from another run does not stand in for this run's"
else
  echo "✗ R28 a skipped comment-stage check stood in for this run's comment stage"
  report
  failed=1
fi

# R29. A run cancelled between the stages: the model stage succeeded and the
# comment stage skipped, so nothing was posted or evaluated. The one job's
# check read `cancelled` there, which waits for a re-run up to the cap.
new_case
runs 1 "11|review / model / Codex Review|$PAST" "12|review / Codex Review|$PAST|||skipped"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=quiet-cap$' "$CASE/output"; then
  echo "✓ R29 a run cancelled between the stages waits until the cap"
else
  echo "✗ R29 a run cancelled between the stages read as done with nothing posted"
  report
  failed=1
fi

# R30. Two runs on one commit (Codex review round 3): run A finished both
# stages; run B's model stage has just finished and its comment stage is a
# second away. A's comment stage (12) has a higher id than B's model stage
# (11), so pairing by id order read B as answered and armed before B's
# finding landed. Stages pair by run (check suite).
new_case
runs 1 "10|review / model / Codex Review|$((PAST - 60))|||success|1" \
  "12|review / Codex Review|$PAST|$((PAST - 59))|||1" \
  "11|review / model / Codex Review|$DONE||||2" \
  "13|review / Codex Review|$((DONE + 30))|$((DONE + 1))|||2"
echo "$((DONE + 30))" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 7 ]; then
  echo "✓ R30 another run's comment stage does not stand in for this run's"
else
  echo "✗ R30 another run's comment stage stood in for this run's"
  report
  failed=1
fi

# R31. "Re-run failed jobs" after the comment stage failed (say, an outage
# while it fetched its script): GitHub re-runs only that job and copies the
# finished model stage with a NEW id, higher than the re-run's, keeping the
# copy's old start and finish times (run 45621613009 on this repo, attempt
# 2, 2026-11-25). The re-run comment stage started after the model stage
# finished, so it answers the copy: the gate waits for it, then clears.
# Pairing by id order waited until the cap instead.
new_case
jq -n --argjson done "$DONE" --argjson past "$PAST" --argjson now0 "$NOW0" '[
  {id: 14, name: "review / model / Codex Review", done_at: ($past - 120), start_at: 0},
  {id: 13, name: "review / Codex Review", done_at: $done, start_at: ($now0 - 10)},
  {id: 12, name: "review / Codex Review", done_at: ($past - 60), start_at: ($past - 119), conclusion: "failure"},
  {id: 11, name: "review / model / Codex Review", done_at: ($past - 120), start_at: 0}
]' > "$CASE/checkruns_page1.json"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && grep -q '^reason=quiet+clean$' "$CASE/output" \
   && [ "$(polls)" -eq 6 ]; then
  echo "✓ R31 a re-run comment stage answers the copied model stage: the gate clears once it finishes"
else
  echo "✗ R31 the gate did not clear after a re-run of the failed comment stage"
  report
  failed=1
fi

# R32. "Re-run all jobs": the first attempt's comment stage (12) is in the
# same run, but it started before this attempt's model stage (13) finished,
# so it does not stand in for this attempt's (14). Guards the time rule: a
# pairing by run alone reads this as done at the gap.
new_case
runs 1 "11|review / model / Codex Review|$((PAST - 120))" \
  "12|review / Codex Review|$((PAST - 60))|$((PAST - 119))" \
  "13|review / model / Codex Review|$DONE" \
  "14|review / Codex Review|$((DONE + 30))|$((DONE + 1))"
echo "$((DONE + 30))" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 7 ]; then
  echo "✓ R32 an earlier attempt's comment stage does not stand in for this attempt's"
else
  echo "✗ R32 an earlier attempt's comment stage stood in for this attempt's"
  report
  failed=1
fi

# R33. A check run that names no check suite cannot be paired with a run,
# so it answers nothing: the gate waits until the cap (fails closed).
new_case
jq -n --argjson past "$PAST" '[
  {id: 11, name: "review / model / Codex Review", done_at: ($past - 60), suite: "none"},
  {id: 12, name: "review / Codex Review", done_at: $past, start_at: ($past - 59), suite: "none"}
]' > "$CASE/checkruns_page1.json"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=quiet-cap$' "$CASE/output"; then
  echo "✓ R33 stages without a check suite pair with nothing: the gate waits until the cap"
else
  echo "✗ R33 stages without a check suite were paired"
  report
  failed=1
fi

# R34. Run B (suite 2) was cancelled between its stages: its model stage
# succeeded and its comment stage skipped, so B posted nothing. Run A's
# comment stage (suite 1) started after B's model stage finished. Only B's
# own run can answer B's model stage, so the gate waits until the cap, as
# the one job's cancelled check did (R29). Guards the run rule.
new_case
runs 1 "10|review / model / Codex Review|$((PAST - 61))|||success|1" \
  "11|review / model / Codex Review|$((PAST - 60))|||success|2" \
  "12|review / Codex Review|$((PAST - 59))|$((PAST - 60))||skipped|2" \
  "13|review / Codex Review|$PAST|$((PAST - 60))|||1"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=quiet-cap$' "$CASE/output"; then
  echo "✓ R34 another run's comment stage does not answer a run cancelled between its stages"
else
  echo "✗ R34 another run's comment stage answered a run cancelled between its stages"
  report
  failed=1
fi

# R35 (independent review, 2026-12-03). Run B (suite 2) started after run A
# (suite 1), so its model stage holds the higher id (11), but it finished
# first, so its comment stage was created first and holds the LOWER id (12).
# A's comment stage (13) has finished; B's is still running and posts a
# finding when it ends. Newest-per-name keeps A's 13 for the comment name,
# so B's stage is judged through its model stage: the gate must wait for it.
# The one job's checks took their ids at the start of each run, so the
# newest run was never the one hidden.
new_case
runs 1 "10|review / model / Codex Review|$((PAST - 60))|||success|1" \
  "11|review / model / Codex Review|$((PAST - 120))|||success|2" \
  "12|review / Codex Review|$DONE|$((PAST - 119))|||2" \
  "13|review / Codex Review|$PAST|$((PAST - 59))|||1"
echo "$DONE" > "$CASE/finding_at"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && [ "$(polls)" -eq 6 ]; then
  echo "✓ R35 the newer run's running comment stage is waited for"
else
  echo "✗ R35 the newer run's running comment stage was hidden by the other run's finished one"
  report
  failed=1
fi

# R36. The same two runs, both finished: B's comment stage (12) failed with
# nothing posted (say, an outage while it fetched its script), A's (13)
# passed. The one job's newest check was B's, so a failure there waited for
# a re-run until the cap; reading A's pass instead armed over a review that
# never posted.
new_case
runs 1 "10|review / model / Codex Review|$((PAST - 60))|||success|1" \
  "11|review / model / Codex Review|$((PAST - 120))|||success|2" \
  "12|review / Codex Review|$((PAST - 100))|$((PAST - 119))||failure|2" \
  "13|review / Codex Review|$PAST|$((PAST - 59))|||1"
exec_gate "$DEFAULT_NAMES"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=quiet-cap$' "$CASE/output"; then
  echo "✓ R36 the newer run's failed comment stage waits until the cap"
else
  echo "✗ R36 the older run's pass stood in for the newer run's failed comment stage"
  report
  failed=1
fi

if [ "$failed" -ne 0 ]; then
  echo "FAILED"
  exit 1
fi
echo "PASSED"
