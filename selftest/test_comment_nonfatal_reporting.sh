#!/usr/bin/env bash
# A gate's REPORTING must not be able to fail the gate.
#
# INCIDENT (five fleet pull requests, 2026-08-17 18:29-18:36Z).
# GitHub's comments API served `HTTP 503: No server is currently available
# to service your request` for about two minutes. Two reusable lanes had
# already DECIDED — claude-review's bot-skip had computed `total=1
# non-bot=0`, coverage-floor had measured 83.0% against a floor of 80.2% —
# and then failed a REQUIRED check on the post-decision comment call
# (runs 32055207194 and 32055207104). All five open dependabot PRs sat
# blocked on gates that had passed. Worse than the red: in the bot-skip
# step the failed `gh pr comment` also aborted the step BEFORE
# `skipped=true` reached GITHUB_OUTPUT, so downstream steps saw no decision
# at all.
#
# THE INVARIANT: once the decision is made, posting about it is reporting.
# A reporting failure degrades to a ::warning:: and the decision stands —
# it must never red the check (mask a pass), and it must never make the
# decision output unreachable.
#
# THE COUNTER-INVARIANT, pinned just as hard: calls that ARE the
# enforcement stay fatal. A revoke whose `gh pr merge --disable-auto` never
# takes (the arm does not read OFF after every retry) must still fail the
# revoke step — a swallowed revoke failure leaves a stale arm
# live, which is fail-open. Deliberately NOT covered here for the same
# reason: the lost-findings fallback comment in claude-review.yml (its
# failure is load-bearing — a green check over unpostable findings is the
# #165 bug). The Codex verdict comment in codex-review.yml sits BETWEEN
# the two invariants and is covered in section 4: it is findings DELIVERY
# (claude-author-automerge's findings gate reads PR comments; see
# test_codex_verdict_gate_is_wired_and_opt_in in test_workflow_guards.py),
# so a findings-bearing verdict that never lands stays fatal — but a lost
# CLEAN verdict costs provenance only and degrades to a ::warning::.
# coverage-floor's sticky comment is an action step, not bash — its
# continue-on-error pin lives in test_workflow_guards.py
# (test_sticky_comment_action_steps_are_nonfatal). Sections 5 and 6 cover
# the two Claude lanes' comments, which a workflow step posts now that the
# model no longer posts through the shell: the review summary is reporting
# (section 5); the adversarial verdict is findings delivery, like the Codex
# verdict (section 6).
#
# This extracts each workflow's SHIPPED bash and executes it against a `gh`
# stub whose comment/list/delete/merge calls can be told to fail the way
# 2026-08-17 did. (Section 4 re-roots the shipped script's /tmp fixture
# paths into this run's tempdir first — see its note; everything else runs
# verbatim.)
#
# Run from the repo root:
#   bash selftest/test_comment_nonfatal_reporting.sh
set -euo pipefail

REVIEW_WF=.github/workflows/claude-review.yml
ADVERSARIAL_WF=.github/workflows/claude-adversarial-review.yml
MERGE_WF=.github/workflows/dependabot-auto-merge.yml
DRIFT_WF=.github/workflows/openapi-types-drift.yml
CODEX_WF=.github/workflows/codex-review.yml

failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

pass() { echo "✓ $1"; }
fail() {
  echo "✗ $1"
  failed=1
}

extract_run() {
  local wf="$1" step_name="$2" out="$3"
  awk -v name="      - name: $step_name" '
    $0 == name { in_step = 1; next }
    in_step && /^        run: \|/ { in_run = 1; next }
    in_run {
      if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print }
      else { exit }
    }
  ' "$wf" > "$out"
  if [ ! -s "$out" ]; then
    fail "could not extract '$step_name' from $wf — step renamed or reindented?"
    return 1
  fi
}

# A `gh` stub. Reads always work; the write surfaces (pr comment, comment
# list, comment delete, pr merge) fail on request — each with the literal
# 503 the outage served.
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
echo "gh $*" >> "$GH_LOG"
fail_503() {
  echo "HTTP 503: No server is currently available to service your request (https://api.github.com/graphql)" >&2
  exit 1
}
case "${1:-}" in
  api)
    if [ "${2:-}" = "-X" ]; then
      case "${3:-}" in
        DELETE)
          [ "${GH_DELETE_FAIL:-0}" = "1" ] && fail_503
          exit 0
          ;;
        *) echo "STUB: unexpected 'gh api -X ${3:-}'" >&2; exit 99 ;;
      esac
    fi
    case "${2:-}" in
      */commits)
        cat "$GH_ROWS_FILE"
        ;;
      */issues/*/comments)
        [ "${GH_LIST_FAIL:-0}" = "1" ] && fail_503
        printf '%s' "${GH_LIST_IDS:-}"
        ;;
      *)
        # PR head read, used by the revoke step's ownership guard.
        echo "${GH_HEAD:-EVENTSHA}"
        ;;
    esac
    ;;
  pr)
    case "${2:-}" in
      comment)
        [ "${GH_COMMENT_FAIL:-0}" = "1" ] && fail_503
        exit 0
        ;;
      merge)
        [ "${GH_MERGE_FAIL:-0}" = "1" ] && fail_503
        # --disable-auto takes the arm off; the revoke reads that back.
        echo false > "$GH_ARM_FILE"
        exit 0
        ;;
      view)
        # The step's own --jq filter: the adversarial post reads the PR's
        # head before each attempt, the revoke step its arm state.
        filter="" prev=""
        for a in "$@"; do [ "$prev" = "--jq" ] && filter="$a"; prev="$a"; done
        if [ "$filter" = .headRefOid ]; then
          echo "${GH_HEAD:-EVENTSHA}"
          exit 0
        fi
        jq -n --argjson armed "$(cat "$GH_ARM_FILE")" \
          '{autoMergeRequest: (if $armed then {} else null end)}' | jq -r "$filter"
        ;;
      *) echo "STUB: unexpected 'gh pr ${2:-}'" >&2; exit 99 ;;
    esac
    ;;
  *) echo "STUB: unexpected 'gh ${1:-}'" >&2; exit 99 ;;
esac
STUB
chmod +x "$T/bin/gh"

# A `sleep` stub: section 4's retry cadence runs through it (logged, never
# slept), so the shipped step needs no test-only knob and the failure paths
# stay fast.
cat > "$T/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $*" >> "${GH_LOG:-/dev/null}"
exit 0
STUB
chmod +x "$T/bin/sleep"

# Rows are `author|committer|verified` — same fixtures as
# test_bot_skip_commit_authorship.sh.
rows_genuine=$'dependabot[bot]|web-flow|true'
rows_human=$'topcoder1|topcoder1|false'

# ===========================================================================
# 1. claude-review.yml — the required review's bot-skip step.
#    The decision output is `skipped=true`; the comment is the announcement.
# ===========================================================================
extract_run "$REVIEW_WF" "Skip review for bot-authored PRs (dependabot/renovate)" "$T/review.sh" || true

if [ -s "$T/review.sh" ]; then
  review_case() {
    local label="$1" rows="$2" comment_fail="$3"
    echo "· scenario review/$label"
    printf '%s\n' "$rows" > "$T/rows"
    : > "$T/out"
    : > "$T/ghlog"
    rc=0
    (
      PATH="$T/bin:$PATH" \
      GH_ROWS_FILE="$T/rows" GH_LOG="$T/ghlog" GH_COMMENT_FAIL="$comment_fail" \
      GITHUB_OUTPUT="$T/out" GH_TOKEN=stub PR=422 ACTOR='dependabot[bot]' \
      REPO='whois-api-llc/example-repo' \
      bash "$T/review.sh"
    ) > "$T/stdout" 2>&1 || rc=$?
  }

  # THE INCIDENT: all-bot PR, decision made, comments API down.
  review_case "incident" "$rows_genuine" 1
  if [ "$rc" -eq 0 ]; then
    pass "review/comment API down: step still exits 0 (required check stays green)"
  else
    fail "review/comment API down: step exited $rc — a comments-API 503 redded the required check (the 2026-08-17 defect)"
    sed 's/^/    /' "$T/stdout"
  fi
  if grep -q '^skipped=true$' "$T/out"; then
    pass "review/comment API down: skipped=true still reaches GITHUB_OUTPUT"
  else
    fail "review/comment API down: skipped=true never written — downstream steps see no decision at all"
  fi
  if grep -q '::warning::' "$T/stdout"; then
    pass "review/comment API down: degraded to a ::warning::"
  else
    fail "review/comment API down: no ::warning:: emitted — the lost comment is invisible in the log"
  fi

  # Control: comments API healthy — decision identical, announcement posted.
  review_case "healthy" "$rows_genuine" 0
  if [ "$rc" -eq 0 ] && grep -q '^skipped=true$' "$T/out" && grep -q '^gh pr comment' "$T/ghlog"; then
    pass "review/comment API healthy: skip decided and announced (control)"
  else
    fail "review/comment API healthy: expected exit 0 + skipped=true + a posted comment (control broke)"
    sed 's/^/    /' "$T/stdout"
  fi

  # Harness validity: a human commit must still send the PR to a full
  # review, with no comment attempted — proves the extracted script's
  # decision logic actually ran rather than short-circuiting.
  review_case "human" "$rows_human" 1
  if [ "$rc" -eq 0 ] && ! grep -q '^skipped=true$' "$T/out" && ! grep -q '^gh pr comment' "$T/ghlog"; then
    pass "review/non-bot commit: full review, no skip, no comment attempted (decision logic intact)"
  else
    fail "review/non-bot commit: expected exit 0, no skip, no comment (rc=$rc)"
    sed 's/^/    /' "$T/stdout"
  fi
fi

# ===========================================================================
# 2. dependabot-auto-merge.yml — the revoke step. The revoke is enforcement;
#    the explanation comment afterwards is reporting.
# ===========================================================================
extract_run "$MERGE_WF" "Revoke the arm if a non-bot commit is present" "$T/revoke.sh" || true

if [ -s "$T/revoke.sh" ]; then
  # A real SHA shape: the ownership guard counts a head read only when it is
  # a SHA, so a placeholder like EVENTSHA would take its unreadable branch.
  EVENT_SHA=$(printf 'e0e0%036d' 1)
  revoke_case() {
    local label="$1" comment_fail="$2" merge_fail="$3"
    echo "· scenario revoke/$label"
    : > "$T/ghlog"
    echo true > "$T/armed"
    rc=0
    (
      PATH="$T/bin:$PATH" \
      GH_LOG="$T/ghlog" GH_ARM_FILE="$T/armed" GH_HEAD="$EVENT_SHA" HEAD_SHA="$EVENT_SHA" \
      GH_COMMENT_FAIL="$comment_fail" GH_MERGE_FAIL="$merge_fail" \
      GH_TOKEN=stub BOT_TOKEN=stub USING_PAT=1 PR=422 ACTOR='dependabot[bot]' NON_BOT=1 \
      REPO='whois-api-llc/example-repo' \
      bash "$T/revoke.sh"
    ) > "$T/stdout" 2>&1 || rc=$?
  }

  # THE PATTERN: revoke executed, then the comments API eats the explanation.
  revoke_case "comment down" 1 0
  if [ "$rc" -eq 0 ] && grep -q '^gh pr merge --disable-auto' "$T/ghlog"; then
    pass "revoke/comment API down: revoke executed and step exits 0 — a SUCCEEDED revoke no longer reads as failed"
  else
    fail "revoke/comment API down: rc=$rc — the explanation comment failure masks a revoke that already succeeded"
    sed 's/^/    /' "$T/stdout"
  fi
  if grep -q 'Revoked auto-merge' "$T/stdout" && grep -q '::warning::' "$T/stdout"; then
    pass "revoke/comment API down: outcome logged, comment loss degraded to a ::warning::"
  else
    fail "revoke/comment API down: expected the 'Revoked auto-merge' log line plus a ::warning::"
    sed 's/^/    /' "$T/stdout"
  fi

  # COUNTER-INVARIANT: the revoke itself failing must stay fatal. Swallowing
  # it would leave a stale arm live on a PR carrying non-bot commits.
  revoke_case "merge down" 0 1
  # The disarm must have been tried: a step that crashes before it also
  # exits nonzero.
  if [ "$rc" -ne 0 ] && grep -q '^gh pr merge --disable-auto' "$T/ghlog"; then
    pass "revoke/--disable-auto fails: step stays fatal (enforcement is not reporting)"
  else
    fail "revoke/--disable-auto fails: step exited 0 — a failed revoke was swallowed, stale arm stays live (fail-open)"
    sed 's/^/    /' "$T/stdout"
  fi
fi

# ===========================================================================
# 3. openapi-types-drift.yml — stale-comment cleanup on the PASSING path.
#    drift=0 is the gate saying "clean"; everything in this step is hygiene.
# ===========================================================================
extract_run "$DRIFT_WF" "Remove stale drift comment when clean" "$T/drift_clean.sh" || true

if [ -s "$T/drift_clean.sh" ]; then
  drift_case() {
    local label="$1" list_fail="$2" ids="$3" delete_fail="$4"
    echo "· scenario drift-clean/$label"
    : > "$T/ghlog"
    rc=0
    (
      PATH="$T/bin:$PATH" \
      GH_LOG="$T/ghlog" GH_LIST_FAIL="$list_fail" GH_LIST_IDS="$ids" \
      GH_DELETE_FAIL="$delete_fail" \
      GH_TOKEN=stub PR=422 REPO='whois-api-llc/example-repo' \
      bash "$T/drift_clean.sh"
    ) > "$T/stdout" 2>&1 || rc=$?
  }

  drift_case "list down" 1 '' 0
  if [ "$rc" -eq 0 ] && grep -q '::warning::' "$T/stdout"; then
    pass "drift-clean/comment listing down: passing gate stays green, loss is a ::warning::"
  else
    fail "drift-clean/comment listing down: rc=$rc — a comments-API 503 redded the PASSING path"
    sed 's/^/    /' "$T/stdout"
  fi

  drift_case "delete down" 0 $'9001\n' 1
  if [ "$rc" -eq 0 ] && grep -q '::warning::' "$T/stdout"; then
    pass "drift-clean/comment DELETE down: passing gate stays green, loss is a ::warning::"
  else
    fail "drift-clean/comment DELETE down: rc=$rc — a comments-API 503 redded the PASSING path"
    sed 's/^/    /' "$T/stdout"
  fi

  # Controls: with a healthy API the cleanup still actually cleans up…
  drift_case "delete works" 0 $'9001\n' 0
  if [ "$rc" -eq 0 ] && grep -q '^gh api -X DELETE' "$T/ghlog" && grep -q 'Removed stale drift comment' "$T/stdout"; then
    pass "drift-clean/stale comment present: deleted (control)"
  else
    fail "drift-clean/stale comment present: expected exit 0 + a DELETE + the removal log line (rc=$rc)"
    sed 's/^/    /' "$T/stdout"
  fi

  # …and with nothing stale it touches nothing.
  drift_case "nothing stale" 0 '' 0
  if [ "$rc" -eq 0 ] && ! grep -q 'DELETE' "$T/ghlog"; then
    pass "drift-clean/no stale comment: no-op (control)"
  else
    fail "drift-clean/no stale comment: expected exit 0 and no DELETE (rc=$rc)"
    sed 's/^/    /' "$T/stdout"
  fi
fi

# ===========================================================================
# 4. codex-review.yml — the verdict comment. Sits BETWEEN the two invariants:
#    the comment is findings DELIVERY (claude-author-automerge's findings
#    gate reads PR comments), so a findings-bearing verdict that never lands
#    must stay fatal — green over undelivered findings is the #165 fail-open
#    class. A lost CLEAN (or empty) verdict costs provenance only, and
#    redding the check for it is exactly the 2026-08-17 class sections 1-3
#    pin — that degrades to a ::warning::. The step classifies with the same
#    codex-verdict.mjs the Evaluate step runs, so these scenarios also
#    exercise the real classifier, not a mirror of it.
#
#    Since WS2 step 3 (2026-10-02) an ALL-CLEAR verdict (the classifier's
#    `quiet`: clean under the strict signals, no P0-P3 token, an all-clear
#    phrase, no caveat word) is not posted at all — it goes to the log and
#    the step summary. Every other verdict, including a clean one that
#    carries a note, posts exactly as before, so the cases below that
#    exercise posting, capping and the lost-comment branch use
#    `codex_clean_noted`, a clean verdict with a caveat word.
# ===========================================================================
extract_run "$CODEX_WF" "Post review comment" "$T/codex_comment.raw" || true

# The shipped step hardcodes /tmp/... paths (private on an ephemeral
# runner, shared on a workstation). Redirect them — uniformly, so a path
# the rewrite missed cannot exist — into this run's own fixture root:
# concurrent selftest runs (parallel worktree sessions on one box) must
# not cross-talk, and the EXIT trap must never delete files this test did
# not create. The rewrite target is a LITERAL env reference expanded when
# the script runs (quoted, so hostile TMPDIRs survive) — interpolating
# "$T" into sed's replacement would corrupt on `&`, `\` or `|` in the
# path. If the step's paths ever stop matching, the staged fixtures go
# unread and the down-scenarios below fail loudly.
if [ -s "$T/codex_comment.raw" ]; then
  sed 's|/tmp/|"${CODEX_FIXTURES}"/|g' "$T/codex_comment.raw" > "$T/codex_comment.sh"
  mkdir -p "$T/fixtures"
fi

if [ -s "$T/codex_comment.sh" ]; then
  # Fixture verdicts. The findings one is a fleet pull request's real verdict (the
  # incident that motivated the verdict gate); the sentinel is the literal
  # string the review step writes when Codex's stdout comes up empty.
  codex_clean='No regressions found in the requested coverage, state-mutation, or contract-drift axes.
VERDICT: CLEAN'
  # Clean, but it carries a note ("could"), so it is not an all-clear and
  # still posts: the posting, capping and lost-comment paths use it.
  codex_clean_noted='No regressions found; the empty-input path could use its own test.
VERDICT: CLEAN'
  codex_findings='regression: deploy/redeploy-code.sh:171 - no test exercises the new failure path when the resolved compose config cannot be read from the box
VERDICT: REGRESSION'
  codex_sentinel='(Codex produced no parseable verdict — see workflow logs)'
  # An off-format finding: the default classifier calls this clean (its
  # residual miss, accepted because a human reads the comment), but the
  # automerge findings gate would hold a PR over it — so with the comment
  # LOST there is no human and no hold, and the step must go red.
  codex_offformat='Coverage and state-mutation axes look fine.

- [P2] no test exercises the new error path — src/api/handler.ts:41

No regressions found on the contract-drift axis.
VERDICT: CLEAN'

  codex_case() {
    local label="$1" verdict="$2" comment_fail="$3"
    echo "· scenario codex-comment/$label"
    # Stage what the review step would have written, at the redirected
    # paths. Only the UNtruncated verdict: the capped comment body (and the
    # elided remainder) are derived by the shipped step itself, so section
    # 4b below exercises the real truncation code rather than a staged
    # mirror of it.
    printf '%s\n' "$verdict" > "$T/fixtures/codex.verdict.full"
    rm -f "$T/fixtures/codex.verdict" "$T/fixtures/codex.verdict.elided" \
      "$T/fixtures/codex.model" "$T/fixtures/codex.cliversion" \
      "$T/fixtures/comment.md" "$T/fixtures/comment.classify" \
      "$T/fixtures/summary.md"
    : > "$T/ghlog"
    rc=0
    (
      PATH="${CODEX_PATH_OVERRIDE:-$T/bin}:$PATH" \
      CODEX_FIXTURES="$T/fixtures" \
      CODEX_SCRIPTS="$PWD/.github/scripts" \
      GH_LOG="$T/ghlog" GH_COMMENT_FAIL="$comment_fail" \
      GH_TOKEN=stub PR=422 GITHUB_STEP_SUMMARY="$T/fixtures/summary.md" \
      bash "$T/codex_comment.sh"
    ) > "$T/stdout" 2>&1 || rc=$?
  }

  # FAIL CLOSED: findings-bearing verdict + comments API down → red, with
  # the verdict dumped into the log so the findings are recoverable.
  codex_case "findings-down" "$codex_findings" 1
  if [ "$rc" -ne 0 ] && grep -q '::error::' "$T/stdout"; then
    pass "codex/findings verdict + comment API down: step fails — findings cannot be silently lost (#165 class)"
  else
    fail "codex/findings verdict + comment API down: rc=$rc without an ::error:: — a findings-bearing verdict can vanish behind a green check (fail-open)"
    sed 's/^/    /' "$T/stdout"
  fi
  if grep -q 'regression: deploy/redeploy-code.sh:171' "$T/stdout"; then
    pass "codex/findings verdict + comment API down: unposted verdict dumped into the log"
  else
    fail "codex/findings verdict + comment API down: the unposted verdict never reached the log"
    sed 's/^/    /' "$T/stdout"
  fi
  if grep -q 'state=regression' "$T/stdout"; then
    pass "codex/findings verdict + comment API down: classified by the real codex-verdict.mjs"
  else
    fail "codex/findings verdict + comment API down: no state=regression in output — the shared classifier never ran"
    sed 's/^/    /' "$T/stdout"
  fi
  # The 2026-08-17 window was ~2 minutes; one attempt inside it loses the
  # comment almost every time. Pin the 3-try retry (same cadence as
  # claude-author-automerge.yml's retry helper) before the fallback runs.
  if [ "$(grep -c '^gh pr comment' "$T/ghlog")" -eq 3 ]; then
    pass "codex/findings verdict + comment API down: post retried 3x before falling back"
  else
    fail "codex/findings verdict + comment API down: expected 3 gh pr comment attempts, got $(grep -c '^gh pr comment' "$T/ghlog")"
  fi
  # The production cadence itself (i*5 → 5s then 10s), via the sleep stub.
  if grep -q '^sleep 5$' "$T/ghlog" && grep -q '^sleep 10$' "$T/ghlog"; then
    pass "codex/findings verdict + comment API down: retry cadence is 5s/10s (house helper cadence)"
  else
    fail "codex/findings verdict + comment API down: expected sleep 5 and sleep 10 in the stub log"
    sed 's/^/    /' "$T/ghlog"
  fi

  # THE #165-CLASS HOLE THE STRICT MODE CLOSES: an off-format finding the
  # default classifier misses. With the comment posted, the automerge
  # findings gate holds the PR; with the comment lost, only a red check
  # preserves that hold. Green here would be fail-open.
  codex_case "offformat-down" "$codex_offformat" 1
  if [ "$rc" -ne 0 ] && grep -q '::error::' "$T/stdout"; then
    pass "codex/off-format P2 verdict + comment API down: step fails — the automerge gate would have held this PR"
  else
    fail "codex/off-format P2 verdict + comment API down: rc=$rc — a finding the automerge gate admits was degraded to a warning (fail-open)"
    sed 's/^/    /' "$T/stdout"
  fi
  # Control: the same off-format verdict with a healthy API posts and stays
  # green — strictness applies only to the lost-comment branch.
  codex_case "offformat-healthy" "$codex_offformat" 0
  if [ "$rc" -eq 0 ] && grep -q '^gh pr comment' "$T/ghlog"; then
    pass "codex/off-format P2 verdict + healthy API: comment posted, step green (control)"
  else
    fail "codex/off-format P2 verdict + healthy API: rc=$rc — strict classification must not run when the comment posted"
    sed 's/^/    /' "$T/stdout"
  fi

  # UNCLASSIFIABLE MUST FAIL CLOSED: if the classifier itself dies, the
  # verdict cannot be presumed findings-free. A broken `node` stands in for
  # any such failure; only this scenario prepends it to PATH.
  mkdir -p "$T/badbin"
  printf '#!/usr/bin/env bash\nexit 7\n' > "$T/badbin/node"
  chmod +x "$T/badbin/node"
  CODEX_PATH_OVERRIDE="$T/badbin:$T/bin" codex_case "classifier-broken" "$codex_clean" 1
  unset CODEX_PATH_OVERRIDE
  if [ "$rc" -ne 0 ]; then
    pass "codex/classifier broken + comment API down: step fails — an unclassifiable verdict is not presumed findings-free"
  else
    fail "codex/classifier broken + comment API down: rc=0 — a dead classifier silently passed the verdict as clean (fail-open)"
    sed 's/^/    /' "$T/stdout"
  fi

  # DEGRADE: clean verdict + comments API down → provenance loss only.
  codex_case "clean-down" "$codex_clean_noted" 1
  if [ "$rc" -eq 0 ] && grep -q '::warning::' "$T/stdout"; then
    pass "codex/clean verdict + comment API down: exit 0 with a ::warning:: (the 2026-08-17 class stays fixed)"
  else
    fail "codex/clean verdict + comment API down: rc=$rc — a lost CLEAN verdict redded the check"
    sed 's/^/    /' "$T/stdout"
  fi
  if grep -q 'state=clean' "$T/stdout"; then
    pass "codex/clean verdict + comment API down: classified clean by the real codex-verdict.mjs"
  else
    fail "codex/clean verdict + comment API down: no state=clean in output — the shared classifier never ran"
    sed 's/^/    /' "$T/stdout"
  fi

  # The no-verdict sentinel carries no findings either: nothing to deliver,
  # so comment loss is a warning here too. Exit 0 is load-bearing — the
  # Evaluate step only runs when this step succeeds, and THAT step (not this
  # one) owns no_verdict enforcement where a caller opted in.
  codex_case "no-verdict-down" "$codex_sentinel" 1
  if [ "$rc" -eq 0 ] && grep -q 'state=no_verdict' "$T/stdout"; then
    pass "codex/no-verdict sentinel + comment API down: warning only — enforcement stays with the Evaluate step"
  else
    fail "codex/no-verdict sentinel + comment API down: rc=$rc — expected exit 0 so the Evaluate step that owns no_verdict enforcement still runs"
    sed 's/^/    /' "$T/stdout"
  fi

  # Controls: healthy API → comment posted and step green REGARDLESS of the
  # verdict. The comment step never enforces on its own; fail_on_regression
  # enforcement lives in the Evaluate step and must stay there.
  codex_case "allclear-healthy" "$codex_clean" 0
  if [ "$rc" -eq 0 ] && ! grep -q '^gh pr comment' "$T/ghlog" \
    && grep -q 'not posting it to PR #422' "$T/stdout"; then
    pass "codex/all-clear verdict + healthy API: not posted, step green (WS2 step 3)"
  else
    fail "codex/all-clear verdict + healthy API: rc=$rc — expected exit 0, no gh pr comment, and the not-posting line"
    sed 's/^/    /' "$T/stdout"
  fi
  if grep -q 'No regressions found in the requested coverage' "$T/stdout" \
    && grep -q 'No regressions found in the requested coverage' "$T/fixtures/summary.md" 2>/dev/null; then
    pass "codex/all-clear verdict: the verdict is kept in the log and the step summary"
  else
    fail "codex/all-clear verdict: the unposted verdict is missing from the log or the step summary"
    sed 's/^/    /' "$T/stdout"
  fi
  codex_case "allclear-down" "$codex_clean" 1
  if [ "$rc" -eq 0 ] && ! grep -q '^gh pr comment' "$T/ghlog"; then
    pass "codex/all-clear verdict + comment API down: no post attempted, step green"
  else
    fail "codex/all-clear verdict + comment API down: rc=$rc — an all-clear must not touch the comments API"
    sed 's/^/    /' "$T/stdout"
  fi
  codex_case "noted-healthy" "$codex_clean_noted" 0
  if [ "$rc" -eq 0 ] && grep -q '^gh pr comment' "$T/ghlog"; then
    pass "codex/clean verdict with a note + healthy API: comment posted (control)"
  else
    fail "codex/clean verdict with a note + healthy API: expected exit 0 + a posted comment (rc=$rc)"
    sed 's/^/    /' "$T/stdout"
  fi
  # The review step hands over one copy of Codex's answer and this step
  # says so (VERDICT_ONE_COPY=true), so the classifier caps an all-clear at
  # 300 bytes and a longer one posts. Without the flag the cap is 600, the
  # doubled-verdict cap that runs of older YAML keep.
  codex_long_clear="No regressions found. $(awk 'BEGIN{for(i=0;i<6;i++) printf "The %02d-th changed helper keeps its documented contract intact. ", i}')"
  codex_case "long-allclear-healthy" "$codex_long_clear" 0
  if [ "$rc" -eq 0 ] && grep -q '^gh pr comment' "$T/ghlog"; then
    pass "codex/one-copy all-clear over 300 bytes + healthy API: posted (the step passes VERDICT_ONE_COPY=true)"
  else
    fail "codex/one-copy all-clear over 300 bytes + healthy API: rc=$rc - expected a posted comment; does the step still pass VERDICT_ONE_COPY=true to the classifier?"
    sed 's/^/    /' "$T/stdout"
  fi
  # A dead classifier cannot vouch for silence: the all-clear posts.
  CODEX_PATH_OVERRIDE="$T/badbin:$T/bin" codex_case "classifier-broken-healthy" "$codex_clean" 0
  unset CODEX_PATH_OVERRIDE
  if [ "$rc" -eq 0 ] && grep -q '^gh pr comment' "$T/ghlog"; then
    pass "codex/classifier broken + healthy API: the verdict posts (silence needs evidence)"
  else
    fail "codex/classifier broken + healthy API: rc=$rc — a dead classifier must fall back to posting"
    sed 's/^/    /' "$T/stdout"
  fi
  codex_case "findings-healthy" "$codex_findings" 0
  if [ "$rc" -eq 0 ] && grep -q '^gh pr comment' "$T/ghlog"; then
    pass "codex/findings verdict + healthy API: comment posted, step green — enforcement stays in the Evaluate step (control)"
  else
    fail "codex/findings verdict + healthy API: rc=$rc — the comment step must not enforce on its own (fail_on_regression semantics)"
    sed 's/^/    /' "$T/stdout"
  fi

  # =========================================================================
  # 4b. TRUNCATION IS FINDINGS DELIVERY TOO. The posted body is a capped
  #     slice of codex.verdict.full, and the comment is the only surface
  #     report-only callers (fail_on_regression=false, the fleet default)
  #     deliver findings on — claude-author-automerge's findings gate reads
  #     PR comments, and the Evaluate step enforces nothing for them. So a
  #     finding beyond the cap used to vanish behind a green check on a
  #     SUCCESSFUL post (Codex pre-review round 3 on #171: the #165
  #     fail-open through a different door — measured, a 65KB verdict
  #     posted 4180 bytes and dropped its `regression:` line and trailer).
  #     The shipped step must cut on a line boundary, disclose the cut in
  #     the posted body, and go red only when the ELIDED remainder actually
  #     carries findings — classified by the real codex-verdict.mjs under
  #     STRICT_FINDINGS, never by a harness mirror of the gate's alphabet.
  # =========================================================================
  # Fixtures size themselves from the cap the extracted step declares, so a
  # retuned cap cannot silently leave them undersized; a step that stops
  # declaring `cap=` fails here loudly instead.
  cap=$(sed -n 's/^cap=\([0-9][0-9]*\)$/\1/p' "$T/codex_comment.sh" | head -1)
  if [ -z "$cap" ]; then
    fail "codex/truncation: no cap=<bytes> line in the extracted Post step — the comment cap moved out of the shipped bash, so these fixtures cannot size themselves"
  elif ! command -v jq >/dev/null 2>&1; then
    fail "codex/truncation: jq required — the gate-alphabet checks below evaluate the automerge gate's own shipped regexes through jq"
  else
    # Signal-free padding, in complete lines, guaranteed to outgrow the cap.
    awk -v n="$((cap / 59 + 40))" \
      'BEGIN{for(i=0;i<n;i++) printf "line %04d of harmless review prose without gate-visible markers.\n", i}' \
      > "$T/pad"
    pad=$(cat "$T/pad")

    # The automerge gate's own shipped regexes, applied exactly as its
    # late_issue select applies them (same pattern as the parity sweep in
    # test_codex_verdict_gate.sh — never hand-mirror the alphabet).
    eval "$(grep -E '^(_NOT_EMPTY|_BLOCK_PREFIX|_MARKER_CANON|_REGRESSION_MARKER|_REGRESSION_MARKER_RAW|FINDING_RE|CLEAN_RE|SEVERITY_RE)=' .github/scripts/unaddressed-findings.sh)"
    for v in _BLOCK_PREFIX _MARKER_CANON _REGRESSION_MARKER_RAW FINDING_RE CLEAN_RE SEVERITY_RE; do
      if [ -z "$(eval "printf '%s' \"\$$v\"")" ]; then
        fail "codex/truncation: could not extract $v from unaddressed-findings.sh — variable renamed?"
      fi
    done
    gate_flags() {
      jq -n --arg body "$1" \
        --arg find "$FINDING_RE" --arg clean "$CLEAN_RE" \
        --arg sev "$SEVERITY_RE" --arg rmark "$_REGRESSION_MARKER_RAW" \
        --arg blk "$_BLOCK_PREFIX" --arg mark "$_MARKER_CANON" '
        def canon: split("\n") | map(sub($blk; "") | sub($mark; "regression: "; "i")) | join("\n");
        (($body | canon) | test($find; "i"))
          and ((($body | test($clean; "i")) | not)
               or ($body | test($sev; "i"))
               or ($body | test($rmark; "i")))'
    }

    # T1 — a finding wholly beyond the cap, healthy API. The truncated
    # comment posts (the prefix still reaches the reader), then the step
    # goes red: nothing else stands between this verdict and an automerge.
    codex_case "truncated-finding-beyond-cap" "$pad
regression: src/api/handler.ts:41 - no test exercises the new error path
VERDICT: REGRESSION" 0
    if [ "$rc" -ne 0 ] && grep -q '::error::' "$T/stdout"; then
      pass "codex/finding beyond the cap: step fails — findings cut out of the posted comment cannot hide behind green"
    else
      fail "codex/finding beyond the cap: rc=$rc without an ::error:: — the finding is not in the comment and nothing went red (the pre-fix fail-open)"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
    if grep -q '^gh pr comment' "$T/ghlog"; then
      pass "codex/finding beyond the cap: the truncated comment still posted before the red"
    else
      fail "codex/finding beyond the cap: no comment posted — the reader loses the prefix too"
    fi
    if [ -s "$T/fixtures/comment.md" ] && ! grep -q 'regression: src/api/handler.ts:41' "$T/fixtures/comment.md"; then
      pass "codex/finding beyond the cap: harness validity — the finding is genuinely absent from the posted body"
    else
      fail "codex/finding beyond the cap: fixture broke — comment.md missing or the finding fit inside the cap, so the scenario proves nothing"
    fi
    if grep -q 'regression: src/api/handler.ts:41' "$T/stdout"; then
      pass "codex/finding beyond the cap: elided remainder dumped into the log (finding recoverable)"
    else
      fail "codex/finding beyond the cap: the cut finding never reached the log"
    fi
    if grep -q 'state=regression' "$T/stdout"; then
      pass "codex/finding beyond the cap: remainder classified by the real codex-verdict.mjs"
    else
      fail "codex/finding beyond the cap: no state=regression in output — the shared classifier never ran on the remainder"
    fi

    # T2 — clean overflow: a long but findings-free verdict. The cut costs
    # prose only; redding it would be the 2026-08-17 class in a new spot.
    codex_case "truncated-clean-overflow" "$pad
The helper could log its retry count.
VERDICT: CLEAN" 0
    if [ "$rc" -eq 0 ] && grep -q '::warning::' "$T/stdout"; then
      pass "codex/clean overflow: prose-only cut stays green with a ::warning::"
    else
      fail "codex/clean overflow: rc=$rc — a long but findings-free verdict redded (or the cut went silent)"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
    if grep -q 'comment cap' "$T/fixtures/comment.md"; then
      pass "codex/clean overflow: the posted body discloses the cut"
    else
      fail "codex/clean overflow: no truncation notice in the posted body — the cut is silent again"
    fi
    body_bytes=$(( $(wc -c < "$T/fixtures/comment.md") ))
    if [ "$body_bytes" -le 65536 ]; then
      pass "codex/clean overflow: posted body is $body_bytes bytes — within GitHub's 65536-char comment limit (bytes >= chars)"
    else
      fail "codex/clean overflow: posted body is $body_bytes bytes — over the API limit, the real post would 422"
    fi
    if [ "$(gate_flags "$(cat "$T/fixtures/comment.md")")" = "false" ]; then
      pass "codex/clean overflow: automerge gate stays quiet on the truncated clean body"
    else
      fail "codex/clean overflow: the automerge gate would flag this clean body — the truncation notice trips the gate's finding alphabet"
    fi
    # The notice line itself, against each alphabet in isolation: matching
    # FINDING_RE would hold every truncated clean review; matching CLEAN_RE
    # would suppress real findings elsewhere in the same body.
    notice=$(grep -m1 'comment cap' "$T/fixtures/comment.md" || true)
    if [ -z "$notice" ]; then
      fail "codex/notice alphabet: could not extract the notice line from the posted body"
    else
      if [ "$(jq -n --arg b "$notice" --arg clean "$CLEAN_RE" '$b | test($clean; "i")')" = "false" ]; then
        pass "codex/notice alphabet: notice matches no clean marker (cannot suppress findings)"
      else
        fail "codex/notice alphabet: the notice matches the gate's CLEAN_RE — it would suppress real findings elsewhere in the body"
      fi
      if [ "$(jq -n --arg b "$notice" --arg find "$FINDING_RE" \
          --arg blk "$_BLOCK_PREFIX" --arg mark "$_MARKER_CANON" '
          def canon: split("\n") | map(sub($blk; "") | sub($mark; "regression: "; "i")) | join("\n");
          ($b | canon) | test($find; "i")')" = "false" ]; then
        pass "codex/notice alphabet: notice matches no finding marker (cannot hold a clean PR)"
      else
        fail "codex/notice alphabet: the notice reads as a finding — every truncated clean review would hold its PR"
      fi
    fi

    # T3 — precision: a finding INSIDE the posted prefix, clean tail. The
    # comment delivers everything the gate needs, so red here would be a
    # manufactured block on a correctly-reported verdict. The CLEAN trailer
    # is deliberate: it keeps the elided tail genuinely signal-free. The
    # variant whose elided tail ends `VERDICT: REGRESSION` is T7's pinned
    # over-hold, not a green case.
    codex_case "truncated-finding-in-prefix" "regression: deploy/redeploy-code.sh:171 - no test exercises the new failure path when the resolved compose config cannot be read from the box
$pad
VERDICT: CLEAN" 0
    if [ "$rc" -eq 0 ]; then
      pass "codex/finding inside the prefix: green — the comment delivers every finding the gate reads"
    else
      fail "codex/finding inside the prefix: rc=$rc — findings the comment DOES carry must not red the step"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
    if grep -q 'regression: deploy/redeploy-code.sh:171' "$T/fixtures/comment.md"; then
      pass "codex/finding inside the prefix: finding present in the posted body (harness validity)"
    else
      fail "codex/finding inside the prefix: fixture broke — the finding should sit inside the posted prefix"
    fi
    if [ "$(gate_flags "$(cat "$T/fixtures/comment.md")")" = "true" ]; then
      pass "codex/finding inside the prefix: the automerge gate still holds the PR on the truncated body"
    else
      fail "codex/finding inside the prefix: the gate would MISS the delivered finding — the truncation notice or the cut broke the gate's match"
    fi

    # T4 — a finding line STRADDLING the cap. A blind byte cut leaves a
    # fragment in the comment and an unclassifiable half in the remainder —
    # the line-boundary cut must move the whole line into the remainder.
    awk -v target="$((cap - 40))" \
      'BEGIN{b=0; i=0; while (b + 70 <= target) {s=sprintf("line %04d of harmless review prose without gate-visible markers.", i); print s; b += length(s) + 1; i++}}' \
      > "$T/pad_straddle"
    straddle='regression: src/retry/counter_module.py:123 - the incremented retry counter state mutation is never asserted by any existing or new test case'
    codex_case "truncated-straddling-finding" "$(cat "$T/pad_straddle")
$straddle
VERDICT: REGRESSION" 0
    if [ "$rc" -ne 0 ] && grep -q '::error::' "$T/stdout"; then
      pass "codex/finding straddling the cap: red — the whole line moved into the classified remainder"
    else
      fail "codex/finding straddling the cap: rc=$rc — a finding split by the byte cap went unclassified (both halves invisible)"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
    if ! grep -q 'regression:' "$T/fixtures/comment.md"; then
      pass "codex/finding straddling the cap: no partial finding fragment in the posted body (cut is line-aligned)"
    else
      fail "codex/finding straddling the cap: a partial 'regression:' fragment leaked into the posted body — the cut is not line-aligned"
    fi
    if grep -qF "$straddle" "$T/stdout"; then
      pass "codex/finding straddling the cap: the whole line is recoverable from the log dump"
    else
      fail "codex/finding straddling the cap: the straddling line never reached the log intact"
    fi

    # T5 — the cap lands EXACTLY on a newline, and the line ending there is
    # a finding. The line is complete and deliverable, so it must stay in
    # the posted body and (with a clean tail) the step stays green — an
    # unconditional drop of the prefix's final line would move it into the
    # remainder and manufacture a red on a fully delivered finding.
    # (Codex pre-review round 1.)
    boundary_finding='regression: src/boundary/edge.py:7 - the retry path is untested'
    awk -v target="$((cap - ${#boundary_finding} - 1))" 'BEGIN{
      rem = target; i = 0
      while (rem > 80) {
        s = sprintf("line %04d of harmless review prose without gate-visible markers.", i)
        print s; rem -= length(s) + 1; i++
      }
      filler = ""; for (j = 0; j < rem - 1; j++) filler = filler "x"
      print filler
    }' > "$T/pad_boundary"
    codex_case "truncated-boundary-newline-finding" "$(cat "$T/pad_boundary")
$boundary_finding
$pad
VERDICT: CLEAN" 0
    boundary_last=$(head -c "$cap" "$T/fixtures/codex.verdict.full" | tail -c 1 | od -An -c | tr -d ' \t\n')
    if [ "$boundary_last" = '\n' ]; then
      pass "codex/cap-on-newline: fixture validity — byte $cap of the verdict is the finding line's newline"
    else
      fail "codex/cap-on-newline: fixture broke — byte $cap is '$boundary_last', not a newline, so the scenario proves nothing"
    fi
    if [ "$rc" -eq 0 ] && grep -qF "$boundary_finding" "$T/fixtures/comment.md"; then
      pass "codex/cap-on-newline: the complete finding line stays in the posted body and the step stays green"
    else
      fail "codex/cap-on-newline: rc=$rc — a complete, deliverable finding line was dropped from the posted body (needless red / lost delivery)"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi

    # T6 — a MULTIBYTE character straddles the cap. The step's line-boundary
    # cut claims "no mid-UTF-8 split in the posted body"; every other
    # fixture here is ASCII, so a regression back to a blind byte cut would
    # pass them all while posting invalid UTF-8 and leaking a split
    # character into neither half. Byte-exact: the padding ends at cap-2,
    # so the cap lands two bytes into the first 4-byte emoji. Also
    # exercises sed/tail on a partial multibyte line for real on BOTH
    # platforms (BSD tools here, GNU in CI). (Codex pre-review round 2.)
    awk -v target="$((cap - 2))" 'BEGIN{
      rem = target; i = 0
      while (rem > 80) {
        s = sprintf("line %04d of harmless review prose without gate-visible markers.", i)
        print s; rem -= length(s) + 1; i++
      }
      filler = ""; for (j = 0; j < rem - 1; j++) filler = filler "x"
      print filler
    }' > "$T/pad_mb"
    codex_case "truncated-multibyte-straddle" "$(cat "$T/pad_mb")
🤖🤖🤖🤖 robot resilience prose continues beyond the cut here
The helper could log its retry count.
VERDICT: CLEAN" 0
    if [ "$rc" -eq 0 ]; then
      pass "codex/multibyte straddle: green — the split character's line carries no findings"
    else
      fail "codex/multibyte straddle: rc=$rc — a findings-free verdict redded on a multibyte boundary"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
    if ! command -v iconv >/dev/null 2>&1; then
      fail "codex/multibyte straddle: iconv required to validate the posted body's encoding"
    elif iconv -f UTF-8 -t UTF-8 "$T/fixtures/comment.md" >/dev/null 2>&1; then
      pass "codex/multibyte straddle: posted body is valid UTF-8"
    else
      fail "codex/multibyte straddle: posted body contains invalid UTF-8 — the cut split a multibyte character"
    fi
    # BSD grep needs -F for raw high bytes (a regex pattern silently never
    # matches them); GNU -F matches too.
    if LC_ALL=C grep -qF "$(printf '\xf0\x9f')" "$T/fixtures/comment.md"; then
      fail "codex/multibyte straddle: a partial emoji fragment leaked into the posted body"
    else
      pass "codex/multibyte straddle: no partial-character bytes in the posted body"
    fi
    if grep -q '🤖🤖🤖🤖' "$T/stdout"; then
      pass "codex/multibyte straddle: the whole straddling line is recoverable from the log dump"
    else
      fail "codex/multibyte straddle: the straddling line never reached the log intact"
    fi

    # T7 — findings inside the prefix, compliant `VERDICT: REGRESSION`
    # trailer elided. DELIBERATE OVER-HOLD, pinned as a decision (Codex
    # pre-review round 4, declined): the trailer is itself one of the
    # gate's finding signals, and going green would require proving the
    # POSTED body already reads as a finding to the gate — strict mode
    # over-approximates the gate (strict-positive on the prefix does not
    # imply gate-positive, e.g. a loose P-token the gate's CLEAN_RE
    # suppresses), so a sound prefix check needs the gate's own regexes
    # fetched into the workflow at runtime. That coupling would buy
    # precision only on >cap findings-BEARING verdicts, which merit a
    # manual look anyway. Over-hold is the safe direction; under-match is
    # the #165 fail-open.
    codex_case "truncated-regression-trailer-elided" "regression: deploy/redeploy-code.sh:171 - no test exercises the new failure path when the resolved compose config cannot be read from the box
$pad
VERDICT: REGRESSION" 0
    if [ "$rc" -ne 0 ] && grep -q '::error::' "$T/stdout"; then
      pass "codex/elided REGRESSION trailer: red — deliberate safe-direction over-hold on a findings-bearing overflow"
    else
      fail "codex/elided REGRESSION trailer: rc=$rc — this over-hold is a PINNED DECISION; green requires a gate-exact prefix check, not a strict-mode loosening"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi

    # Truncation + comments API down: the lost-comment branch above still
    # owns the no-post path, classifying the FULL file (nothing posted, so
    # remainder-scoping would under-count what was lost).
    codex_case "truncated-clean-down" "$pad
The helper could log its retry count.
VERDICT: CLEAN" 1
    if [ "$rc" -eq 0 ] && grep -q 'state=clean' "$T/stdout"; then
      pass "codex/clean overflow + comment API down: lost-comment branch classifies the full file, stays green"
    else
      fail "codex/clean overflow + comment API down: rc=$rc — expected the lost-comment branch to classify the full file clean"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi

    # Control — a small verdict is untouched: posted whole (trailer and
    # all), no truncation notice.
    codex_case "small-verdict-untouched" "$codex_clean_noted" 0
    if [ "$rc" -eq 0 ] && grep -q 'VERDICT: CLEAN' "$T/fixtures/comment.md" \
      && ! grep -q 'comment cap' "$T/fixtures/comment.md"; then
      pass "codex/small verdict: posted whole, trailer intact, no truncation notice (control)"
    else
      fail "codex/small verdict: rc=$rc — expected the full verdict (trailer included) and no notice"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi

    # =======================================================================
    # 4c. THE MODEL'S TEXT REACHES THE LOG WITH THE RUNNER'S COMMAND
    #     PREFIXES BROKEN. This step runs in codex-review.yml's comment job,
    #     which holds `pull-requests: write` and runs no model, so every
    #     verdict line it logs is the model's. The runner reads `::name::` as
    #     a command at a line start (after leading whitespace; a carriage
    #     return starts a line) and the legacy `##[name]` anywhere in a line,
    #     so a verdict could add masks, annotations or step outputs there.
    #     Each path that logs the verdict, and the classifier's finding
    #     lines, breaks both, as the Claude lanes do (Codex review round 2,
    #     2026-12-03). Each case first checks the canary reached the log.
    # =======================================================================
    hostile_findings=$'regression: src/a.py:1 - the new path is untested ##[add-mask]canary-mask\nharmless line\r::error::injected by a hostile verdict\nVERDICT: REGRESSION'
    no_commands() {  # $1 = scenario label
      local seen
      seen=$(tr '\r' '\n' < "$T/stdout" | sed 's/^[[:space:]]*//')
      if grep -qF '##[' "$T/stdout" || grep -q '^::error::injected' <<< "$seen"; then
        fail "codex/$1: a line the model wrote reached the log as a runner command"
        sed 's/^/    /' "$T/stdout" | tail -8
      else
        pass "codex/$1: the model's text reached the log with the runner's command prefixes broken"
      fi
    }
    codex_case "hostile-allclear" $'No regressions found ##[add-mask]canary-mask\nVERDICT: CLEAN' 0
    if [ "$rc" -eq 0 ] && grep -q 'not posting it' "$T/stdout" && grep -q 'canary-mask' "$T/stdout"; then
      no_commands "hostile all-clear (logged, not posted)"
    else
      fail "codex/hostile all-clear: harness validity — the verdict did not take the all-clear path that logs it (rc=$rc)"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
    codex_case "hostile-findings-down" "$hostile_findings" 1
    if [ "$rc" -ne 0 ] && grep -q 'injected by a hostile verdict' "$T/stdout" && grep -q 'state=regression' "$T/stdout"; then
      no_commands "hostile findings + comment API down (verdict and classifier logged)"
    else
      fail "codex/hostile findings + comment API down: harness validity — the lost-comment branch did not log and classify the verdict (rc=$rc)"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
    codex_case "hostile-elided" "$pad
$hostile_findings" 0
    if [ "$rc" -ne 0 ] && grep -q 'injected by a hostile verdict' "$T/stdout" && grep -q 'state=regression' "$T/stdout"; then
      no_commands "hostile findings past the cap (remainder and classifier logged)"
    else
      fail "codex/hostile findings past the cap: harness validity — the remainder was not logged and classified (rc=$rc)"
      sed 's/^/    /' "$T/stdout" | tail -5
    fi
  fi
fi

# Both Claude lanes' posting steps read the model's final message from the
# action's transcript. lane_case LABEL SCRIPT FINAL_MESSAGE COMMENT_FAIL runs
# the shipped step against a transcript ending in FINAL_MESSAGE. Each step
# redacts the message through the redactor "Install the secret redactor"
# puts in RUNNER_TEMP, so each case installs it first, as the job does.
extract_run "$REVIEW_WF" "Install the secret redactor" "$T/install_redactor.sh" || true
# The commit each lane case's run reviewed, still the PR's head: the
# adversarial post reads the head before each attempt.
LANE_HEAD=$(printf 'c0c0%036d' 2)
lane_case() {
  local label="$1" script="$2" result="$3" comment_fail="$4" outcome="${5:-success}"
  echo "· scenario $label"
  jq -nc --arg r "$result" '[{type: "system", subtype: "init"},
    {type: "result", subtype: "success", is_error: false, num_turns: 4, result: $r, permission_denials: []}]' \
    > "$T/transcript.json"
  rm -rf "$T/runner_temp"
  mkdir -p "$T/runner_temp"
  RUNNER_TEMP="$T/runner_temp" bash "$T/install_redactor.sh" > /dev/null \
    || fail "$label: could not install the secret redactor"
  : > "$T/out"
  : > "$T/ghlog"
  rc=0
  (
    PATH="$T/bin:$PATH" GH_LOG="$T/ghlog" GH_COMMENT_FAIL="$comment_fail" \
    GITHUB_OUTPUT="$T/out" RUNNER_TEMP="$T/runner_temp" GH_TOKEN=stub \
    REPO='whois-api-llc/example-repo' PR=1054 EXECUTION_FILE="$T/transcript.json" \
    CLAUDE_OUTCOME="$outcome" RUN_URL='https://example.test/run/1' \
    HEAD_SHA="$LANE_HEAD" GH_HEAD="$LANE_HEAD" \
    bash "$script"
  ) > "$T/stdout" 2>&1 || rc=$?
  posts=$(grep -c '^gh pr comment' "$T/ghlog" || true)
}

# ===========================================================================
# 5. claude-review.yml — the review summary. Pure reporting: the findings
#    are the inline comments, and the lost-findings guard reads the claim
#    from the file this step writes whether or not the post lands. A lost
#    summary degrades to a ::warning:: after its retries and never reds the
#    required check — the 2026-08-17 class sections 1-3 pin.
# ===========================================================================
extract_run "$REVIEW_WF" "Post review summary" "$T/summary.sh" || true

if [ -s "$T/summary.sh" ]; then
  lane_case "review-summary/comment-api-down" "$T/summary.sh" "Flagged 2 issues inline — see comments." 1
  if [ "$rc" -eq 0 ] && [ "$posts" -eq 3 ] && grep -q '::warning::' "$T/stdout"; then
    pass "review-summary/comment API down: 3 attempts, then a ::warning::, exit 0 (required check stays green)"
  else
    fail "review-summary/comment API down: rc=$rc posts=$posts — a lost summary must degrade to a warning after its retries"
    sed 's/^/    /' "$T/stdout"
  fi
  summary_file=$(sed -n 's/^file=//p' "$T/out")
  if [ -n "$summary_file" ] && grep -qF "Flagged 2 issues inline" "$summary_file"; then
    pass "review-summary/comment API down: the summary still reaches the guard through the file= output"
  else
    fail "review-summary/comment API down: no file= output holding the summary — the guard would lose the claim"
  fi

  lane_case "review-summary/healthy" "$T/summary.sh" "No issues found. Diff is small and contained." 0
  if [ "$rc" -eq 0 ] && [ "$posts" -eq 1 ] && ! grep -q '::warning::' "$T/stdout"; then
    pass "review-summary/comment API healthy: posted once, no warning (control)"
  else
    fail "review-summary/comment API healthy: rc=$rc posts=$posts — expected one post and no warning"
    sed 's/^/    /' "$T/stdout"
  fi
fi

# ===========================================================================
# 6. claude-adversarial-review.yml — the verdict comment. Findings DELIVERY,
#    like section 4: the comment is the only place this lane's findings land,
#    and the automerge findings gate reads `regression:` lines from it. A
#    lost findings verdict stays fatal (green over undelivered findings is
#    the #165 fail-open class); a lost CLEAN verdict — the prompt's "no
#    regressions found", nothing else — costs provenance only and degrades
#    to a ::warning::. Anything else counts as findings, an off-format
#    verdict included: it is the one a human most needs to read.
#
#    The lane runs in two jobs: the model job's "Take the adversarial
#    verdict" reads and redacts the verdict, and the comment job's "Post
#    adversarial verdict" posts what crossed over (byte for byte, pinned by
#    selftest/test_unsandboxed_model_credentials.py). verdict.sh runs both
#    in one RUNNER_TEMP, the post only when the take left a verdict: an empty
#    one is never handed over.
# ===========================================================================
extract_run "$ADVERSARIAL_WF" "Take the adversarial verdict" "$T/adv_take.sh" || true
extract_run "$ADVERSARIAL_WF" "Post adversarial verdict" "$T/adv_post.sh" || true
: > "$T/verdict.sh"
if [ -s "$T/adv_take.sh" ] && [ -s "$T/adv_post.sh" ]; then
  cat > "$T/verdict.sh" <<'TWO_JOBS'
here=$(dirname "$0")
bash "$here/adv_take.sh" || exit $?
grep -q '[^[:space:]]' "$RUNNER_TEMP/claude-adversarial-verdict.md" || exit 0
exec bash "$here/adv_post.sh"
TWO_JOBS
fi

if [ -s "$T/verdict.sh" ]; then
  for clean in 'no regressions found' '"No regressions found."' '  NO REGRESSIONS FOUND  '; do
    lane_case "adversarial/clean-api-down" "$T/verdict.sh" "$clean" 1
    if [ "$rc" -eq 0 ] && [ "$posts" -eq 3 ] && grep -q '::warning::' "$T/stdout" \
       && ! grep -q '::error::' "$T/stdout"; then
      pass "adversarial/clean verdict ($clean) + comment API down: 3 attempts, ::warning::, exit 0"
    else
      fail "adversarial/clean verdict ($clean) + comment API down: rc=$rc posts=$posts — a lost clean verdict must not red the check"
      sed 's/^/    /' "$T/stdout"
    fi
  done

  for label in findings clean-line-beside-a-finding off-format; do
    case "$label" in
      findings) verdict='regression: src/policy.ts:78 — no test exercises the new error path' ;;
      clean-line-beside-a-finding) verdict=$'no regressions found\nregression: src/policy.ts:78 — the new error path is untested' ;;
      off-format) verdict='Looks fine overall, but the cron line is unguarded.' ;;
    esac
    lane_case "adversarial/$label-api-down" "$T/verdict.sh" "$verdict" 1
    if [ "$rc" -ne 0 ] && [ "$posts" -eq 3 ] && grep -q '::error::' "$T/stdout"; then
      pass "adversarial/$label verdict + comment API down: ::error::, the job FAILS (findings are not on the PR)"
    else
      fail "adversarial/$label verdict + comment API down: rc=$rc posts=$posts — undelivered findings must red the check"
      sed 's/^/    /' "$T/stdout"
    fi
  done

  lane_case "adversarial/findings-healthy" "$T/verdict.sh" 'regression: src/policy.ts:78 — no test exercises the new error path' 0
  if [ "$rc" -eq 0 ] && [ "$posts" -eq 1 ] && ! grep -qE '::(warning|error)::' "$T/stdout"; then
    pass "adversarial/findings verdict + comment API healthy: posted once, exit 0 (control)"
  else
    fail "adversarial/findings verdict + comment API healthy: rc=$rc posts=$posts — expected one post, exit 0"
    sed 's/^/    /' "$T/stdout"
  fi

  # An empty verdict after a SUCCEEDED model step is fail-closed: findings
  # delivery cannot read "nothing" as "no regressions", and a transcript
  # shape the step can no longer parse (a bad claude-code-action bump) must
  # go red on its first run, not silently green.
  lane_case "adversarial/empty-verdict-success" "$T/verdict.sh" '' 0 success
  if [ "$rc" -ne 0 ] && [ "$posts" -eq 0 ] && grep -q '::error::' "$T/stdout"; then
    pass "adversarial/empty verdict + step success: ::error::, job FAILS (fail-closed on a findings-delivery lane)"
  else
    fail "adversarial/empty verdict + step success: rc=$rc posts=$posts — a successful run with no verdict must red the check"
    sed 's/^/    /' "$T/stdout"
  fi
  # The same empty verdict when the step did NOT succeed: the job is already
  # red from the action, so this step warns and stays exit 0 (no duplicate error).
  lane_case "adversarial/empty-verdict-failure" "$T/verdict.sh" '' 0 failure
  if [ "$rc" -eq 0 ] && [ "$posts" -eq 0 ] && grep -q '::warning::' "$T/stdout" \
     && ! grep -q '::error::' "$T/stdout"; then
    pass "adversarial/empty verdict + step failure: warning only, exit 0 (the action already failed the job)"
  else
    fail "adversarial/empty verdict + step failure: rc=$rc posts=$posts — expected a warning and exit 0"
    sed 's/^/    /' "$T/stdout"
  fi

  # Reporting counterpart: the review summary is empty after success → warning,
  # green (the findings are the inline comments; the guard reads the file).
  lane_case "review-summary/empty-success" "$T/summary.sh" '' 0 success
  if [ "$rc" -eq 0 ] && [ "$posts" -eq 0 ] && grep -q '::warning::' "$T/stdout" \
     && ! grep -q '::error::' "$T/stdout"; then
    pass "review-summary/empty summary + step success: warning only, exit 0 (reporting)"
  else
    fail "review-summary/empty summary + step success: rc=$rc posts=$posts — reporting must stay green"
    sed 's/^/    /' "$T/stdout"
  fi
fi

# ---------------------------------------------------------------------------
if [ "$failed" -eq 0 ]; then
  echo
  echo "ALL PASS: reporting failures degrade to warnings; decisions and enforcement stand."
else
  echo
  echo "FAILURES above."
fi
exit "$failed"
