#!/usr/bin/env bash
# Behavioral test for the attribution gate in both auto-merge ARMING
# reusables: claude-author-automerge.yml (the `id: arm` step) and
# safe-paths-automerge.yml ("Enable auto-merge").
#
# Incident context (a fleet pull request, 2026-09-16): the PR was
# auto-merged at 2:54 PM PT; a review report pushed to its head branch at
# 3:06 PM PT was accepted by git and never reached main, and an accepted
# ADR cited the missing evidence for two days (recovered in a later pull
# request). (Its twin in another fleet repo is NOT this bug: that user-merged branch WAS deleted
# at merge and the later push re-created it.) The branch was still there
# to push to because GitHub runs the repo's "Automatically delete head
# branches" only for a USER-attributed merge. That repo's callers used
# `secrets: inherit` across accounts, which delivers nothing, so the arm
# ran on the GITHUB_TOKEN fallback (the run log shows `USING_PAT: 0`) and
# GitHub performed the merge as github-actions[bot].
#
# Measured 2026-09-18 over the 44 caller repos, merges since 2026-05-03
# (when delete_branch_on_merge was on fleet-wide): 0 of 97 bot-attributed
# merges had their head branch auto-deleted; 1746 of 1746 user-attributed
# merges did. A controlled repeat in a scratch repo with one required check
# matched: GITHUB_TOKEN armed or merged 4 of 4 survived, a user token or
# the fleet PAT 5 of 5 were deleted within 2 s. So the gate: neither
# workflow arms unless the caller's PAT arrived AND is a user credential
# (GET /user returns type=User; App installation tokens get a 403).
# Dependabot's own PRs are excepted — their runs never get Actions
# secrets, and Dependabot deletes its own branch (0 of 281 survived).
#
# The arm steps are EXTRACTED from the workflow YAML (the shipped bash,
# not a mirrored copy) and run against a stubbed `gh`:
#
#   claude-author-automerge.yml
#    1.  no PAT, non-Dependabot author ⇒ exit 0, NO arm, NO disarm, no
#        /user probe, stood_down=no-pat, an ::error:: naming the fix.
#    1b. same, but a USER already armed the PR ⇒ that arm is never
#        disarmed; the reconciler decides the label from the live arm
#        state at publish time (Codex rounds 2, 3, 5).
#    1c. same, but a BOT armed it ⇒ the bot's arm is removed (it would
#        merge as the bot; re-arming keeps the enabler), then the refusal.
#    1d. the arm state is unreadable ⇒ nothing disarmed, stood_down=no-pat.
#    1e. a bot's arm that will not come off ⇒ exit 1 (fail closed).
#    2.  PAT that is a user ⇒ arms (head-bound), armed=1, no stood_down.
#    2b. PAT whose /user read fails 3× (an App installation token's 403)
#        ⇒ refused after exactly 3 attempts, no arm, stood_down=no-pat.
#    2c. PAT whose /user answer is not a User ⇒ refused, 1 attempt.
#    2d. /user fails twice, then answers ⇒ arms (the retry recovers).
#    2e. the /user probe precedes the base/body revalidation reads, so its
#        retries never widen the revalidate-to-arm window (Codex round 3).
#    2f. user PAT + a BOT's arm ⇒ the bot's arm is removed before the
#        live-state reads, then the PR is armed as the user (Codex round 5).
#    2g. the first arm read fails and a bot's arm stays ⇒ the read-back
#        after the arm catches it, removes it, exit 1 (review pass 2).
#    3.  no PAT, author dependabot[bot] ⇒ arms, no /user probe (exception).
#    4.  near-miss authors (dependabot, Dependabot[bot], dependabot[bot]x)
#        ⇒ refused — the exception is an exact login match.
#    5.  no PAT AND the base moved ⇒ the base revalidation still runs first:
#        disarm + stood_down=base, not no-pat.
#    5b. a user PAT AND the base moved ⇒ that stand-down disarms as
#        github-actions[bot] (BOT_TOKEN), never as the PAT user.
#    2h. the classifier or risk-tier step listed the files of a head other
#        than the event's (CLASSIFIER_HEAD / RISK_HEAD) ⇒ no arm, no disarm,
#        exit 0 with a notice. Both steps classify the PR's LIVE files while
#        the arm binds the event's head: a head that went A → B before a
#        listing and back to A before the arm passes --match-head-commit A.
#    2i. the risk-tier step ran (RISKY set) but recorded no head ⇒ exit 1
#        with no disarm in the step: the error revoke disarms, as
#        github-actions[bot], which the hold step never reads as a hold.
#    2j. no step listed anything (no policy, bypass label) ⇒ the bound arm.
#    2k. no PAT with a mismatched head ⇒ the refusal still comes first.
#    2l. a mismatched classifier head with no risk-tier head ⇒ the clean
#        stand-down: a positive mismatch is decided before a missing head.
#   safe-paths-automerge.yml
#    6.  no PAT, non-Dependabot author ⇒ exit 0, NO arm, ::error:: + summary.
#    7.  PAT that is a user ⇒ arms, bound with --match-head-commit.
#    7a. the /user probe precedes the head read (Codex round 3).
#    7b. PAT whose /user read fails 3× ⇒ refused, no arm.
#    7c. the head moves before the bound arm ⇒ rejected, exit 0 + notice.
#    7d. the arm fails on an unchanged head ⇒ exit 1.
#    7e. the arm fails and the head read answers an HTTP error's JSON body
#        on stdout, rc=1 (gh api does this even with --jq) ⇒ exit 1 with no
#        "head moved" claim, and the ::error:: says the head could not be read.
#    7f. the arm fails and the head read fails with nothing on stdout ⇒
#        exit 1, and the ::error:: does not claim the head still matches.
#    7g. the head read exits 0 with a non-SHA answer ⇒ exit 1 (only a SHA
#        counts as a moved head).
#    7h. the head read exits 1 with a well-formed, different SHA on stdout
#        ⇒ exit 1 (a failed read never counts as a move). Either half of
#        the fix alone keeps 7e failing closed; 7g and 7h pin each half.
#    7i. the head moved to a 64-hex (SHA-256) head ⇒ exit 0 with a notice.
#    7j. the PRE-ARM head read answers an HTTP error's JSON body (404, 403,
#        502), rc=1, on all 3 attempts ⇒ no arm, exit 1 with an ::error::,
#        gh's own error line in the log, and no "head is" notice claiming a
#        newer run owns the decision.
#    7k. the pre-arm read fails with nothing on stdout ⇒ no arm, exit 1.
#    7l. the pre-arm read exits 0 with a non-SHA answer ⇒ no arm, exit 1.
#    7m. the pre-arm read exits 1 with a well-formed SHA on stdout ⇒ no
#        arm, exit 1 (a failed read is never a move).
#    7o. the pre-arm read fails twice, then answers ⇒ arms (the retry).
#    7p. no PAT while the API fails ⇒ the refusal (exit 0, step summary),
#        and the head is never read: refusals are decided before that read.
#    7q. a rejected credential while the API fails ⇒ the refusal, exit 0.
#    7r. Dependabot's own PR while the API fails ⇒ no arm, exit 1.
#    7n. the pre-arm read answers a different, well-formed head (40 or 64
#        hex) ⇒ no arm, exit 0 with the notice (that head's own run owns
#        the decision).
#    7s. the classify step listed the files of a different head (40 or 64
#        hex; CLASSIFIED_HEAD) ⇒ no arm, exit 0 with a notice, and no head
#        read: the reported A → B → A, where the pre-arm read and
#        --match-head-commit both see the event's head A again.
#    7t. the classified head is empty (classify's read failed) or not a SHA
#        ⇒ no arm, exit 1 with an ::error::.
#    7u. no PAT with an empty classified head ⇒ the refusal still comes
#        first (exit 0).
#    7v. tier 3 listed a different head (TIER3_HEAD) ⇒ no arm, exit 0.
#    7w. tier 3 listed nothing (no caller policy, empty TIER3_HEAD) ⇒ arms.
#    7x. a mismatched tier-3 head with an empty classified head ⇒ the clean
#        stand-down: a positive mismatch is decided before an unknown head.
#    8.  no PAT, author dependabot[bot] ⇒ the script alone still arms. The
#        step's `if:`, which this test does not run, keeps such a PR out.
#    6b. no PAT + a BOT's arm ⇒ the bot's arm is removed, then the refusal.
#    8b. user PAT + a BOT's arm ⇒ removed, as github-actions[bot], before
#        the head read, then the bound arm as the user.
#    8c. a bot's arm that will not come off ⇒ 3 disable attempts as
#        github-actions[bot], then 3 as the PAT user, exit 1.
#    8d. the first arm read fails and a bot's arm stays ⇒ the read-back
#        after the arm catches it, removes it, exit 1 (review pass 2).
#   negative controls (each proves a case above can fail)
#    9.  claude-author with both refusal calls neutralized ⇒ arms under no
#        PAT (case 1).
#    9b. claude-author with only the /user refusal neutralized ⇒ arms with
#        an App-token-shaped credential (case 2b).
#    9c. claude-author with only the bot-arm removal neutralized ⇒ a
#        bot-armed PR is re-armed over with no disarm first (case 2f).
#    10. safe-paths with both refusal calls neutralized ⇒ arms (case 6).
#    9d/10b. the arm-owner jq path misspelled (`.enabled_by.is_bot`) in
#        each step ⇒ a bot's arm slips through; the stub runs the shipped
#        filters, so the harness sees it (review pass 2).
#    10c. safe-paths with the old post-failure head read planted back ⇒ an
#        error body reads as a moved head and the failed arm exits 0 (case
#        7e can fail).
#    10d. safe-paths with the old pre-arm head read planted back ⇒ an error
#        body reads as a moved head and the step exits 0 behind the "head
#        is" notice (case 7j can fail).
#    10e. each read's reset alone planted back ⇒ a failed read's SHA on
#        stdout reads as a moved head (cases 7h and 7m can fail, and the
#        stub's `sha` shape really prints a SHA).
#    9e/10f. each step's listed-head comparison replaced by `false` ⇒ the
#        mismatched-head case arms (cases 2h and 7s can fail).
#
# Structural pins (hardcoded, not derived from the files under test):
#   * exactly ONE non-comment `gh pr merge --auto` per workflow, and both
#     the refusal and the /user probe precede it in the same step — a
#     second arm path would bypass the gate;
#   * PR_AUTHOR comes from github.event.pull_request.user.login (the one
#     field PR contents cannot set) and USING_PAT from
#     secrets.automerge_pat, in both arm steps;
#   * GH_TOKEN keeps its `|| github.token` fallback: the Dependabot path
#     and the pre-arm revalidation reads run without a PAT;
#   * BOT_TOKEN is github.token in both arm steps: their disarms run as
#     github-actions[bot] first, because claude-author's manual-hold step
#     reads a disable by any other actor as a human's durable hold;
#   * each arm step reads the listed heads from the listing steps' own
#     `classified_head` outputs — a mapping to the event's SHA would make
#     every comparison vacuous;
#   * automerge_pat stays `required: false` in both: a required secret
#     fails a misconfigured caller at STARTUP, which would also stop the
#     hold-label and error revokes that protect already-armed PRs;
#   * the refusal helper never calls --disable-auto (any arm already
#     present is user-attributed);
#   * both run blocks are `${{ }}`-free — Actions evaluates expressions in
#     a run block before bash starts, so even an error message quoting
#     `${{ secrets.AUTOMERGE_PAT }}` would inject the secret into the script;
#   * the decision label: stood_down=no-pat ⇒ automerge:refused-no-pat,
#     with a description within GitHub's 100-character label limit;
#   * the docstrings ask for a user PAT, not an App token.
#
# Run from the repo root:
#   bash selftest/test_automerge_pat_attribution_gate.sh
set -euo pipefail

CA=.github/workflows/claude-author-automerge.yml
SP=.github/workflows/safe-paths-automerge.yml
failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

pass() { echo "✓ $1"; }
fail() { echo "✗ $1"; failed=1; }

# ---------------------------------------------------------------------------
# 0a. Extraction — the shipped run blocks.
# ---------------------------------------------------------------------------
extract_run() { # workflow → the "Enable auto-merge" step's run block
  awk '
    /^      - name: Enable auto-merge$/ { in_step=1; next }
    in_step && /^        run: \|/ { in_run=1; next }
    in_run {
      if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print }
      else { exit }
    }
  ' "$1"
}
step_header() { # workflow → the step's lines from its name to `run: |`
  awk '/^      - name: Enable auto-merge$/{f=1} f && /^        run: \|/{exit} f' "$1"
}

extract_run "$CA" > "$T/ca.sh"
extract_run "$SP" > "$T/sp.sh"
for f in ca sp; do
  if ! grep -q 'gh pr merge --auto' "$T/$f.sh" || ! grep -q 'USING_PAT' "$T/$f.sh"; then
    echo "✗ could not extract the arm step ($f) — no arm command or USING_PAT in the extracted block"
    exit 1
  fi
done
pass "extracted both arm steps (claude-author $(wc -l < "$T/ca.sh" | tr -d ' ') lines, safe-paths $(wc -l < "$T/sp.sh" | tr -d ' ') lines)"

# ---------------------------------------------------------------------------
# 0b. Structural pins.
# ---------------------------------------------------------------------------
for wf in "$CA" "$SP"; do
  n=$(awk '!/^[[:space:]]*#/ && /gh pr merge --auto/' "$wf" | wc -l | tr -d ' ')
  if [ "$n" = "1" ]; then
    pass "$wf has exactly one arm call site"
  else
    fail "$wf has $n non-comment 'gh pr merge --auto' lines, expected 1 — a second arm path bypasses the attribution gate"
  fi
done

precedes_arm() { # extracted block, fixed string → 0 when that string's first line precedes the arm line
  awk -v s="$2" '
    index($0, s) && !mark { mark=NR }
    !/^[[:space:]]*#/ && /gh pr merge --auto/ && !arm { arm=NR }
    END { exit !(mark && arm && mark < arm) }
  ' "$1"
}
for f in ca sp; do
  if precedes_arm "$T/$f.sh" 'refuse_unattributed_arm "No automerge_pat reached this workflow."' \
    && precedes_arm "$T/$f.sh" "gh api user --jq 'select(.type == \"User\") | .login'"; then
    pass "$f: the no-PAT refusal and the /user probe both precede the arm"
  else
    fail "$f: the attribution gate (refusal + /user probe) does not precede the arm command"
  fi
done

for wf in "$CA" "$SP"; do
  hdr=$(step_header "$wf")
  if grep -qF 'PR_AUTHOR: ${{ github.event.pull_request.user.login }}' <<< "$hdr"; then
    pass "$wf: PR_AUTHOR is the PR author's login"
  else
    fail "$wf: PR_AUTHOR is not github.event.pull_request.user.login — the Dependabot exception must key on a field PR contents cannot set"
  fi
  if grep -qF "USING_PAT: \${{ secrets.automerge_pat != '' && '1' || '0' }}" <<< "$hdr"; then
    pass "$wf: USING_PAT reflects whether the PAT arrived"
  else
    fail "$wf: USING_PAT is not computed from secrets.automerge_pat"
  fi
  if grep -qF 'GH_TOKEN: ${{ secrets.automerge_pat || github.token }}' <<< "$hdr"; then
    pass "$wf: GH_TOKEN keeps the github.token fallback (Dependabot path, revalidation reads)"
  else
    fail "$wf: GH_TOKEN lost its github.token fallback — the Dependabot path and the no-PAT revalidation reads would run with no token"
  fi
  if grep -qF 'BOT_TOKEN: ${{ github.token }}' <<< "$hdr"; then
    pass "$wf: BOT_TOKEN is github.token (the step's disarms run as github-actions[bot])"
  else
    fail "$wf: BOT_TOKEN is not github.token — the step's disarms would be recorded under another actor, which claude-author's hold step reads as a human's durable hold"
  fi
  req=$(awk '/^      automerge_pat:$/{f=1} f && /^        required:/{print $2; exit}' "$wf")
  if [ "$req" = "false" ]; then
    pass "$wf: automerge_pat stays required: false"
  else
    fail "$wf: automerge_pat is 'required: ${req:-<missing>}' — a required secret fails misconfigured callers at startup, killing their hold/error revokes"
  fi
  if grep -q 'Optional fine-grained PAT (or GitHub App token)' "$wf" || ! grep -q 'Use a USER PAT, not an App token' "$wf"; then
    fail "$wf: the automerge_pat docstring still offers a GitHub App token — GITHUB_TOKEN is one, and its merges keep the branch"
  else
    pass "$wf: docstring asks for a user PAT, not an App token"
  fi
done

# The listed heads come from the listing steps' own outputs. Mapped to the
# event's SHA instead, every comparison in the cases below would hold
# trivially and the binding would be decorative.
for pin in "$SP|CLASSIFIED_HEAD: \${{ steps.classify.outputs.classified_head }}" \
           "$SP|TIER3_HEAD: \${{ steps.classifier_hold.outputs.classified_head }}" \
           "$CA|CLASSIFIER_HEAD: \${{ steps.classifier_verdict.outputs.classified_head }}" \
           "$CA|RISK_HEAD: \${{ steps.risk.outputs.classified_head }}"; do
  wf=${pin%%|*}; line=${pin#*|}
  if grep -qF -- "$line" <<< "$(step_header "$wf")"; then
    pass "$wf: the arm step reads ${line%%:*} from the listing step's own output"
  else
    fail "$wf: the arm step lacks '$line' — its binding check would compare the wrong head"
  fi
done

for f in ca sp; do
  if grep -q '\${{' "$T/$f.sh"; then
    fail "$f arm run block contains \${{ }} — Actions would evaluate it before bash runs (a quoted secret expression is an injection)"
  else
    pass "$f arm run block is \${{ }}-free"
  fi
done

refuse_body=$(awk '/refuse_unattributed_arm\(\) \{/{f=1} f{print} f && /^ *\}$/{exit}' "$T/ca.sh")
if [ -n "$refuse_body" ] && ! grep -q 'disable-auto' <<< "$refuse_body" && grep -q 'stood_down=no-pat' <<< "$refuse_body"; then
  pass "refuse_unattributed_arm publishes stood_down=no-pat and never disarms"
else
  fail "refuse_unattributed_arm is missing, disarms, or does not publish stood_down=no-pat"
fi

if grep -qF '"${ARM_STOOD_DOWN:-}" = "no-pat"' "$CA" && grep -qF 'decision="automerge:refused-no-pat"' "$CA"; then
  pass "reconciler maps stood_down=no-pat to automerge:refused-no-pat"
else
  fail "reconciler does not map stood_down=no-pat to automerge:refused-no-pat — the refusal would read as the unlabeled wedge"
fi
if grep -qF 'if [ "$decision" = "automerge:refused-no-pat" ]; then' "$CA" \
   && grep -qF '.auto_merge.enabled_by.type == "Bot"' "$CA"; then
  pass "reconciler re-reads the live arm state before publishing refused-no-pat"
else
  fail "reconciler publishes refused-no-pat without re-reading the arm state — a user-armed PR could carry a refusal label"
fi
desc=$(awk -F'desc="' '/automerge:refused-no-pat\)[[:space:]]+color=/{split($2, a, "\""); print a[1]}' "$CA")
dlen=$(printf '%s' "$desc" | python3 -c 'import sys; print(len(sys.stdin.read()))')
if [ -n "$desc" ] && [ "$dlen" -le 100 ]; then
  pass "automerge:refused-no-pat has a description within GitHub's 100-char limit ($dlen)"
else
  fail "automerge:refused-no-pat description missing or over 100 chars (${dlen:-0}) — gh label create would reject it"
fi

# ---------------------------------------------------------------------------
# 0c. Stubs: `gh` logs every call and models the PR's auto-merge state; its
#     `pr view` and `api user` answers are computed by running the SHIPPED
#     --jq filter over gh-shaped JSON, so a wrong field path in a workflow
#     filter (e.g. `.enabled_by.is_bot`) gives a wrong answer here exactly
#     as it would in production (independent review, second pass).
#     `sleep` no-ops the retry backoffs. Knobs (env):
#       STUB_ARMED_BY              — the arm at the start: none|bot|user
#       STUB_ARMED_BY_FAIL_TIMES   — first N `pr view` reads exit 1
#       STUB_DISARM_STUCK          — 1 ⇒ --disable-auto leaves the arm on
#       STUB_ARM_FAIL              — 1 ⇒ `gh pr merge --auto` exits 1
#       STUB_BASE / STUB_HEAD / STUB_HEAD_LATER — the live-state reads
#       STUB_HEAD_LATER_FAIL       — later head reads exit 1: 404|403|502
#                                    print gh's HTTP-error JSON body on
#                                    STDOUT, stderr prints nothing there,
#                                    sha prints a different, well-formed SHA
#       STUB_HEAD_FIRST_FAIL       — the first STUB_HEAD_FIRST_FAIL_TIMES head
#                                    reads (default 3: every attempt of
#                                    safe-paths' pre-arm read) fail, in the
#                                    same shapes. "Later" reads are every
#                                    read after the first, so pre-arm
#                                    retries past those failures take the
#                                    STUB_HEAD_LATER(_FAIL) answers.
#     `sleep` is a no-op that logs "sleep <s>" to the gh call log.
#       STUB_USER_TYPE             — GET /user's `type` (default User)
#       STUB_USER_FAIL_TIMES       — first N /user reads exit 1 (a 403, with
#                                    gh's error line on stderr)
#     `gh pr merge --auto` models GitHub: it sets the enabler only when the
#     PR is not armed (USING_PAT=1 ⇒ the user, else the Actions bot) and
#     KEEPS an existing enabler — measured 2026-09-18. Each --disable-auto
#     logs the token it ran with to $DISARM_TOKENS.
# ---------------------------------------------------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
arm_state() { cat "$ARM_STATE" 2>/dev/null || echo none; }
jq_filter() { while [ $# -gt 0 ]; do [ "$1" = "--jq" ] && { printf '%s' "$2"; return; }; shift; done; }
case "$1 $2" in
  "pr merge")
    case " $* " in
      *" --disable-auto "*)
        echo "${GH_TOKEN:-}" >> "$DISARM_TOKENS"
        [ "${STUB_DISARM_STUCK:-0}" = "1" ] || echo none > "$ARM_STATE" ;;
      *" --auto "*)
        [ "${STUB_ARM_FAIL:-0}" = "1" ] && exit 1
        if [ "$(arm_state)" = "none" ]; then
          if [ "${USING_PAT:-0}" = "1" ]; then echo user > "$ARM_STATE"; else echo bot > "$ARM_STATE"; fi
        fi ;;
    esac
    exit 0 ;;
  "pr view")
    n=$(cat "$VIEW_READS" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$VIEW_READS"
    [ "$n" -le "${STUB_ARMED_BY_FAIL_TIMES:-0}" ] && exit 1
    case "$(arm_state)" in
      none) json='{"autoMergeRequest":null}' ;;
      bot)  json='{"autoMergeRequest":{"enabledBy":{"login":"app/github-actions","is_bot":true}}}' ;;
      user) json='{"autoMergeRequest":{"enabledBy":{"login":"topcoder1","is_bot":false}}}' ;;
    esac
    printf '%s\n' "$json" | jq -r "$(jq_filter "$@")"
    exit $? ;;
esac
if [ "$1" = "api" ] && [ "$2" = "user" ]; then
  n=$(cat "$USER_CALLS" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$USER_CALLS"
  if [ "$n" -le "${STUB_USER_FAIL_TIMES:-0}" ]; then echo "gh: Resource not accessible by integration (HTTP 403)" >&2; exit 1; fi
  printf '{"login":"topcoder1","type":"%s"}\n' "${STUB_USER_TYPE:-User}" | jq -r "$(jq_filter "$@")"
  exit $?
fi
if [ "$1" = "api" ]; then
  case "$*" in
    # claude-author's label re-check before the arm: STUB_LABELS (default
    # none), STUB_TIMELINE (default empty) and STUB_ACTIVITY, the head
    # branch's activity log (default empty: read only for an arm that rests
    # on the bypass label).
    # The API's clock, read right before each arm step's full timeline read.
    "api --include rate_limit")
      printf 'HTTP/2.0 200 OK\r\nDate: Tue, 01 Dec 2026 10:00:00 GMT\r\n\r\n{"resources":{}}\n' ;;
    *"/labels?"*) printf '%s\n' "${STUB_LABELS:-}" ;;
    # One page, with GitHub's headers: a list of one page has no Link header.
    *"/timeline?"*) printf 'HTTP/2.0 200 OK\r\n\r\n%s\n' "${STUB_TIMELINE:-[]}" ;;
    *"/activity?"*) printf '%s\n' "${STUB_ACTIVITY:-[]}" ;;
    *"--jq .base.ref"*) printf '%s\n' "${STUB_BASE:-main}" ;;
    *"--jq .head.sha"*)
      # The first head read answers STUB_HEAD (default: the event's head);
      # the first STUB_HEAD_FIRST_FAIL_TIMES reads fail as
      # STUB_HEAD_FIRST_FAIL says. Later reads answer STUB_HEAD_LATER when
      # set (a push mid-run), or fail as STUB_HEAD_LATER_FAIL says. gh's
      # HTTP-error shape: the JSON body on STDOUT even with --jq, the
      # message on stderr, rc=1 (measured 2026-09-30 on gh 2.89.0).
      h=$(cat "$HEAD_READS" 2>/dev/null || echo 0); h=$((h + 1)); echo "$h" > "$HEAD_READS"
      if [ -n "${STUB_HEAD_FIRST_FAIL:-}" ] && [ "$h" -le "${STUB_HEAD_FIRST_FAIL_TIMES:-3}" ]; then
        fail="$STUB_HEAD_FIRST_FAIL"
      elif [ "$h" -gt 1 ]; then fail="${STUB_HEAD_LATER_FAIL:-}"
      else fail=""; fi
      if [ -n "$fail" ]; then
        case "$fail" in
          404) echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest/pulls/pulls#get-a-pull-request","status":"404"}'
               echo "gh: Not Found (HTTP 404)" >&2 ;;
          403) echo '{"message":"API rate limit exceeded for user ID 1234567.","documentation_url":"https://docs.github.com/rest/overview/rate-limits-for-the-rest-api","status":"403"}'
               echo "gh: API rate limit exceeded for user ID 1234567. (HTTP 403)" >&2 ;;
          502) echo '{"message":"Server Error","status":"502"}'
               echo "gh: Server Error (HTTP 502)" >&2 ;;
          stderr) echo "error connecting to api.github.com" >&2 ;;
          sha) echo "0000000000000000000000000000000000000bad" ;;
          *) echo "STUB: unknown head-read failure '$fail'" >&2; echo "$fail" >> "$STUB_ERRORS"; exit 99 ;;
        esac
        exit 1
      fi
      if [ "$h" -gt 1 ] && [ -n "${STUB_HEAD_LATER:-}" ]; then printf '%s\n' "$STUB_HEAD_LATER"
      else printf '%s\n' "${STUB_HEAD:-$HEAD_SHA}"; fi ;;
  esac
  exit 0
fi
exit 0
STUB
# claude-author's arm step re-reads the PR body with curl, never gh (gh's JSON
# sanitizer rewrites control characters; selftest/test_automerge_body_rebind.sh),
# and reads the PR once more with curl right before the arm (its base, body and
# labels). It gets an empty body, and the base and labels the gh stub serves;
# GATE_BODY_SHA is empty in every case here, so no body is compared.
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null # the token header, piped in on stdin
echo "curl $*" >> "$GH_LOG"
jq -cn --arg r "${STUB_BASE:-main}" --arg l "${STUB_LABELS:-}" \
  '{body: "", base: {ref: $r}, labels: [$l | splits("\n") | select(length > 0) | {name: .}]}'
STUB
printf '#!/usr/bin/env bash\necho "sleep $*" >> "${GH_LOG:-/dev/null}"\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/gh" "$T/bin/curl" "$T/bin/sleep"

HEAD="c0ffee0000000000000000000000000000000001"

# CASE_* knobs (env) override a step input for one case; unset, each takes
# the common path's value. The listed heads default to the event's head:
# every listing step listed it. An empty value is passed through as empty.
#   CASE_CLASSIFIED_HEAD / CASE_TIER3_HEAD     — safe-paths' listed heads
#   CASE_CLASSIFIER_HEAD / CASE_RISK_HEAD      — claude-author's listed heads
#   CASE_RISKY / CASE_BYPASS_LABEL / CASE_BYPASS_CODEX — claude-author's
#                                                verdicts (default 0, 0, 0)
run_step() { # script, using_pat, author → $T/out.log, $T/gh.log, $T/ghout, $T/summary
  : > "$T/gh.log"; : > "$T/ghout"; : > "$T/summary"; : > "$T/disarm_tokens"
  rm -f "$T/user_calls" "$T/head_reads" "$T/view_reads"
  echo "${STUB_ARMED_BY:-none}" > "$T/arm_state"
  # The arm steps' env: GH_TOKEN is the PAT when it arrived, else
  # github.token; BOT_TOKEN is always github.token.
  local rc=0 gh_token=bot-stub
  [ "$2" = "1" ] && gh_token=pat-stub
  ( export PATH="$T/bin:$PATH" GH_LOG="$T/gh.log" USER_CALLS="$T/user_calls" HEAD_READS="$T/head_reads" \
      ARM_STATE="$T/arm_state" VIEW_READS="$T/view_reads" STUB_ERRORS="$T/stub_errors" \
      DISARM_TOKENS="$T/disarm_tokens" \
      GITHUB_OUTPUT="$T/ghout" GITHUB_STEP_SUMMARY="$T/summary" GITHUB_REPOSITORY="stub/repo" \
      GH_TOKEN="$gh_token" BOT_TOKEN=bot-stub PR=42 PR_URL="https://github.com/stub/repo/pull/42" \
      HEAD_SHA="$HEAD" METHOD=squash REASON="branch=claude/x" RISKY="${CASE_RISKY-0}" \
      BYPASS_LABEL="${CASE_BYPASS_LABEL-0}" BYPASS_CODEX="${CASE_BYPASS_CODEX-0}" \
      GATE_BASE_REF=main GATE_BODY_SHA="" \
      DEFAULT_BRANCH=main OPTIN_LABEL=auto-merge-nonmain \
      CLASSIFIED_HEAD="${CASE_CLASSIFIED_HEAD-$HEAD}" TIER3_HEAD="${CASE_TIER3_HEAD-$HEAD}" \
      CLASSIFIER_HEAD="${CASE_CLASSIFIER_HEAD-$HEAD}" RISK_HEAD="${CASE_RISK_HEAD-$HEAD}" \
      USING_PAT="$2" PR_AUTHOR="$3" \
      HOLD_LABEL=manual-merge RISK_BYPASS_LABEL=auto-merge-approved HEAD_REPO=stub/repo HEAD_REF=claude/x
    bash "$1" ) > "$T/out.log" 2>&1 || rc=$?
  echo "rc=$rc" >> "$T/out.log"
}
has() { grep -qF -- "$2" "$1"; }
armed() { grep -q 'gh pr merge --auto' "$T/gh.log"; }
# No backoff sleep sits between the last head read before the arm and the
# arm itself: the read-to-arm window stays as tight as one call.
no_sleep_before_arm() {
  awk '/--jq \.head\.sha/ { r = NR; s = 0 } /^sleep / { if (r) s = 1 }
       /^gh pr merge --auto/ && !done { ok = (r && !s); done = 1 }
       END { exit !(done && ok) }' "$T/gh.log"
}
disarmed() { grep -q 'gh pr merge --disable-auto' "$T/gh.log"; }
disarm_tokens() { tr '\n' ' ' < "$T/disarm_tokens" | sed 's/ $//'; } # space-separated, in order
user_calls() { grep -c '^gh api user' "$T/gh.log" || true; }
# Codex round 3: the /user probe's retries must never sit between a
# live-state read and the arm, so its first call must PRECEDE the step's
# first live-state read in the call log.
probe_before() { # fixed string of the first live-state read
  local p r
  p=$(grep -n -m1 -F -- "gh api user" "$T/gh.log" | cut -d: -f1)
  r=$(grep -n -m1 -F -- "$1" "$T/gh.log" | cut -d: -f1)
  [ -n "$p" ] && [ -n "$r" ] && [ "$p" -lt "$r" ]
}
dump() { sed 's/^/    /' "$T/out.log" "$T/gh.log" "$T/ghout"; }

# ---------------------------------------------------------------------------
# claude-author-automerge.yml
# ---------------------------------------------------------------------------
run_step "$T/ca.sh" 0 "topcoder1"
if ! armed && ! disarmed && [ "$(user_calls)" = "0" ] && has "$T/out.log" "rc=0" \
   && has "$T/ghout" "stood_down=no-pat" && ! has "$T/ghout" "armed=1" \
   && has "$T/out.log" "::error::No automerge_pat reached this workflow."; then
  pass "1: claude-author, no PAT ⇒ no arm, no disarm, no probe, stood_down=no-pat, exit 0"
else
  fail "1: claude-author, no PAT should refuse cleanly"; dump
fi

export STUB_ARMED_BY="user"
run_step "$T/ca.sh" 0 "topcoder1"
unset STUB_ARMED_BY
if ! armed && ! disarmed && has "$T/ghout" "stood_down=no-pat" && has "$T/out.log" "rc=0"; then
  pass "1b: no PAT, a USER already armed the PR ⇒ that arm is kept (no disarm); the reconciler decides the label"
else
  fail "1b: a user's existing arm must never be disarmed by the attribution gate"; dump
fi

export STUB_ARMED_BY="bot"
run_step "$T/ca.sh" 0 "topcoder1"
unset STUB_ARMED_BY
if ! armed && disarmed && has "$T/ghout" "stood_down=no-pat" && has "$T/out.log" "rc=0"; then
  pass "1c: no PAT, a BOT armed the PR ⇒ the bot's arm is removed, then the refusal (stood_down=no-pat)"
else
  fail "1c: a bot's arm on a non-Dependabot PR must be removed — it would merge as the bot (Codex round 5)"; dump
fi

export STUB_ARMED_BY_FAIL_TIMES=1
run_step "$T/ca.sh" 0 "topcoder1"
unset STUB_ARMED_BY_FAIL_TIMES
if ! armed && ! disarmed && has "$T/ghout" "stood_down=no-pat" && has "$T/out.log" "rc=0"; then
  pass "1d: no PAT, arm state unreadable ⇒ nothing disarmed, stood_down=no-pat, exit 0"
else
  fail "1d: an unreadable arm state must leave arms alone and still refuse"; dump
fi

export STUB_ARMED_BY="bot" STUB_DISARM_STUCK=1
run_step "$T/ca.sh" 1 "topcoder1"
unset STUB_ARMED_BY STUB_DISARM_STUCK
if ! armed && has "$T/out.log" "rc=1" && has "$T/out.log" "::error::could not verify the bot's arm is off"; then
  pass "1e: a bot's arm that will not come off ⇒ exit 1 (fail closed), no arm"
else
  fail "1e: an unverifiable bot-arm removal must fail the step"; dump
fi

run_step "$T/ca.sh" 1 "topcoder1"
if has "$T/gh.log" "gh pr merge --auto --squash --match-head-commit $HEAD https://github.com/stub/repo/pull/42" \
   && has "$T/ghout" "armed=1" && ! has "$T/ghout" "stood_down=" && has "$T/out.log" "Arming as topcoder1" \
   && has "$T/out.log" "rc=0"; then
  pass "2: claude-author, user PAT ⇒ head-bound arm, armed=1"
else
  fail "2: claude-author with a user PAT should arm"; dump
fi
if probe_before "--jq .base.ref"; then
  pass "2e: claude-author probes /user BEFORE the base/body revalidation reads (no retry gap before the arm)"
else
  fail "2e: the /user probe runs after the live-state revalidation — its retries widen the revalidate-to-arm window (Codex round 3)"; dump
fi

# before_in_log A B: the first log line containing A precedes the first containing B.
before_in_log() {
  local a b
  a=$(grep -n -m1 -F -- "$1" "$T/gh.log" | cut -d: -f1)
  b=$(grep -n -m1 -F -- "$2" "$T/gh.log" | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
export STUB_ARMED_BY="bot"
run_step "$T/ca.sh" 1 "topcoder1"
unset STUB_ARMED_BY
if has "$T/ghout" "armed=1" && before_in_log "gh pr merge --disable-auto" "--jq .base.ref" \
   && before_in_log "gh pr merge --disable-auto" "gh pr merge --auto" && [ "$(disarm_tokens)" = "bot-stub" ]; then
  pass "2f: user PAT + a BOT's arm ⇒ the bot's arm is removed, as github-actions[bot], before the live-state reads, then the PR is armed as the user"
else
  fail "2f: a bot's arm must be replaced, not re-armed over — GitHub keeps the original enabler (Codex round 5)"; dump
fi

export STUB_ARMED_BY="bot" STUB_ARMED_BY_FAIL_TIMES=1
run_step "$T/ca.sh" 1 "topcoder1"
unset STUB_ARMED_BY STUB_ARMED_BY_FAIL_TIMES
if has "$T/out.log" "rc=1" && ! has "$T/ghout" "armed=1" \
   && has "$T/out.log" "::error::after arming, auto-merge is enabled by 'bot'" && disarmed \
   && [ "$(disarm_tokens)" = "bot-stub" ]; then
  pass "2g: the first arm read fails and a BOT's arm stays ⇒ the read-back after the arm catches it, removes it as github-actions[bot], exit 1"
else
  fail "2g: an arm left with a bot as enabler must not be reported as armed (review pass 2, #1)"; dump
fi

export STUB_USER_FAIL_TIMES=3
run_step "$T/ca.sh" 1 "topcoder1"
unset STUB_USER_FAIL_TIMES
if ! armed && ! disarmed && [ "$(user_calls)" = "3" ] && has "$T/ghout" "stood_down=no-pat" \
   && has "$T/out.log" "::error::automerge_pat is not a user credential" && has "$T/out.log" "rc=0"; then
  pass "2b: claude-author, App-token-shaped PAT (/user 403 ×3) ⇒ refused after 3 attempts"
else
  fail "2b: a credential GET /user refuses must not arm"; dump
fi

export STUB_USER_TYPE="Bot"
run_step "$T/ca.sh" 1 "topcoder1"
unset STUB_USER_TYPE
if ! armed && [ "$(user_calls)" = "1" ] && has "$T/ghout" "stood_down=no-pat"; then
  pass "2c: claude-author, /user answers but not as a User ⇒ refused, no retry"
else
  fail "2c: a non-User /user answer must refuse"; dump
fi

export STUB_USER_FAIL_TIMES=2
run_step "$T/ca.sh" 1 "topcoder1"
unset STUB_USER_FAIL_TIMES
if armed && [ "$(user_calls)" = "3" ] && has "$T/ghout" "armed=1"; then
  pass "2d: claude-author, /user fails twice then answers ⇒ arms (retry recovers)"
else
  fail "2d: a transient /user failure should be retried"; dump
fi

run_step "$T/ca.sh" 0 "dependabot[bot]"
if armed && has "$T/ghout" "armed=1" && ! has "$T/ghout" "stood_down=no-pat" && [ "$(user_calls)" = "0" ]; then
  pass "3: claude-author, no PAT, dependabot[bot] ⇒ arms, no probe (exception kept)"
else
  fail "3: claude-author must keep arming Dependabot's own PRs without a PAT"; dump
fi

for author in "dependabot" "Dependabot[bot]" "dependabot[bot]x"; do
  run_step "$T/ca.sh" 0 "$author"
  if ! armed && has "$T/ghout" "stood_down=no-pat"; then
    pass "4: near-miss author '$author' ⇒ refused (exact-match exception)"
  else
    fail "4: near-miss author '$author' took the Dependabot exception"; dump
  fi
done

export STUB_BASE="feature/other"
run_step "$T/ca.sh" 0 "topcoder1"
unset STUB_BASE
if disarmed && has "$T/ghout" "stood_down=base" && ! has "$T/ghout" "stood_down=no-pat" && ! armed; then
  pass "5: no PAT + moved base ⇒ the base revalidation still disarms first (stood_down=base)"
else
  fail "5: the attribution gate pre-empted the base revalidation's disarm"; dump
fi

export STUB_BASE="feature/other"
run_step "$T/ca.sh" 1 "topcoder1"
unset STUB_BASE
if [ "$(disarm_tokens)" = "bot-stub" ] && has "$T/ghout" "stood_down=base" && ! armed; then
  pass "5b: user PAT + moved base ⇒ the stand-down disarms as github-actions[bot], not the PAT user"
else
  fail "5b: the stand-down disarmed as '$(disarm_tokens)' — claude-author's hold step reads a disable by any actor but github-actions[bot] as a human's durable hold, so the PR would never re-arm"; dump
fi

# 2h–2k: the arm binds to the heads the classifier and risk-tier steps
# LISTED. Both classify the PR's LIVE files while --match-head-commit binds
# the event's head, so a head that went A → B before a listing and back to A
# before the arm would arm A on a verdict about B's files.
OTHER="0000000000000000000000000000000000000bad"
for which in classifier risk-tier; do
  case "$which" in
    classifier) export CASE_CLASSIFIER_HEAD="$OTHER" ;;
    risk-tier) export CASE_RISK_HEAD="$OTHER" ;;
  esac
  run_step "$T/ca.sh" 1 "topcoder1"
  unset CASE_CLASSIFIER_HEAD CASE_RISK_HEAD
  if ! armed && ! disarmed && has "$T/out.log" "rc=0" && ! has "$T/out.log" "::error::" \
     && ! has "$T/ghout" "armed=1" && ! has "$T/ghout" "stood_down=" \
     && ! has "$T/out.log" "Arming as" \
     && has "$T/out.log" "the $which step listed the files of '$OTHER', not of this run's head '$HEAD'"; then
    pass "2h: claude-author, the $which step listed a different head ⇒ no arm, no disarm, exit 0 with the notice"
  else
    fail "2h: claude-author armed its event's head on a $which verdict about another head's files"; dump
  fi
done

# 2l: a positively mismatched head stands down BEFORE a missing one fails:
# a stale run (the classifier listed a newer head) whose risk-tier read also
# failed must end as the clean stand-down. Failing would claim an error
# revoke that its head guard then skips, on a head this run does not own.
export CASE_CLASSIFIER_HEAD="$OTHER" CASE_RISK_HEAD=""
run_step "$T/ca.sh" 1 "topcoder1"
unset CASE_CLASSIFIER_HEAD CASE_RISK_HEAD
if ! armed && ! disarmed && has "$T/out.log" "rc=0" && ! has "$T/out.log" "::error::" \
   && has "$T/out.log" "the classifier step listed the files of '$OTHER'"; then
  pass "2l: claude-author, a mismatched classifier head and no risk-tier head ⇒ the clean stand-down, not a failure"
else
  fail "2l: claude-author failed a stale run whose verdict is about another head"; dump
fi

# 2i: the risk-tier step ran (RISKY is set) but recorded no head — it keeps
# going on an unreadable head so that its revoke still works — ⇒ exit 1, no
# arm, no stood_down label, and NO disarm here: the always() error revoke
# disarms as github-actions[bot] behind its head guard, which a disarm in
# this step lacks (test_automerge_standing_arm_revoke.py runs that path).
# risky=1 reaches the arm only through a bypass (the Codex one here).
for risky in 0 1; do
  export CASE_RISK_HEAD="" CASE_RISKY="$risky" CASE_BYPASS_CODEX="$risky"
  run_step "$T/ca.sh" 1 "topcoder1"
  unset CASE_RISK_HEAD CASE_RISKY CASE_BYPASS_CODEX
  if ! armed && ! disarmed && has "$T/out.log" "rc=1" && ! has "$T/ghout" "armed=1" \
     && ! has "$T/ghout" "stood_down=" \
     && has "$T/out.log" "::error::the risk-tier step could not read the PR's head before listing its files"; then
    pass "2i: claude-author, the risk-tier step ran (risky=$risky) without a head ⇒ no arm, no disarm here, exit 1"
  else
    fail "2i: claude-author armed on a risk-tier verdict that carries no head (risky=$risky)"; dump
  fi
done

# 2j: nothing listed — no risk-paths.yml (no classifier head) and the bypass
# label skipped the risk-tier step (RISKY empty) ⇒ the bound arm, as before.
# The arm rests on that label, so the step reads it again first: a person
# added it at 09:00, after the head's 08:00 push.
export CASE_CLASSIFIER_HEAD="" CASE_RISK_HEAD="" CASE_RISKY="" CASE_BYPASS_LABEL=1 \
  STUB_LABELS=auto-merge-approved \
  STUB_TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"actor":{"login":"topcoder1","type":"User"},"created_at":"2026-12-01T09:00:00Z","id":1}]' \
  STUB_ACTIVITY="[{\"after\":\"$HEAD\",\"timestamp\":\"2026-12-01T08:00:00Z\",\"activity_type\":\"push\"}]"
run_step "$T/ca.sh" 1 "topcoder1"
unset CASE_CLASSIFIER_HEAD CASE_RISK_HEAD CASE_RISKY CASE_BYPASS_LABEL STUB_LABELS STUB_TIMELINE STUB_ACTIVITY
if has "$T/gh.log" "gh pr merge --auto --squash --match-head-commit $HEAD https://github.com/stub/repo/pull/42" \
   && has "$T/ghout" "armed=1" && has "$T/out.log" "rc=0"; then
  pass "2j: claude-author, no step listed (no policy, bypass label) ⇒ arms, head-bound"
else
  fail "2j: a run whose gates listed nothing must still arm"; dump
fi

# 2k: the refusals still come first: no PAT with a mismatched head ends on
# stood_down=no-pat, which the reconciler labels, not on a silent stand-down.
export CASE_RISK_HEAD="$OTHER"
run_step "$T/ca.sh" 0 "topcoder1"
unset CASE_RISK_HEAD
if ! armed && has "$T/ghout" "stood_down=no-pat" && has "$T/out.log" "rc=0" \
   && ! has "$T/out.log" "listed the files of"; then
  pass "2k: claude-author, no PAT and a mismatched risk-tier head ⇒ the refusal (stood_down=no-pat)"
else
  fail "2k: a mismatched head pre-empted the no-PAT refusal"; dump
fi

# ---------------------------------------------------------------------------
# safe-paths-automerge.yml
# ---------------------------------------------------------------------------
run_step "$T/sp.sh" 0 "wxacoeur"
if ! armed && ! disarmed && has "$T/out.log" "rc=0" \
   && has "$T/out.log" "::error::No automerge_pat reached this workflow." \
   && has "$T/summary" "No automerge_pat reached this workflow."; then
  pass "6: safe-paths, no PAT ⇒ no arm, no disarm, ::error:: + step summary, exit 0"
else
  fail "6: safe-paths, no PAT should refuse cleanly"; dump; sed 's/^/    /' "$T/summary"
fi

run_step "$T/sp.sh" 1 "wxacoeur"
if has "$T/gh.log" "gh pr merge --auto --squash --match-head-commit $HEAD https://github.com/stub/repo/pull/42" \
   && has "$T/out.log" "rc=0" && no_sleep_before_arm; then
  pass "7: safe-paths, user PAT ⇒ arms, bound to the classified head, no sleep between the head read and the arm"
else
  fail "7: safe-paths with a user PAT should arm with --match-head-commit"; dump
fi
if probe_before "--jq .head.sha"; then
  pass "7a: safe-paths probes /user BEFORE the head read (no retry gap before the arm)"
else
  fail "7a: the /user probe runs after the head read — its retries widen the read-to-arm window (Codex round 3)"; dump
fi

export STUB_ARM_FAIL=1 STUB_HEAD_LATER="0000000000000000000000000000000000000bad"
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARM_FAIL STUB_HEAD_LATER
if has "$T/out.log" "rc=0" && has "$T/out.log" "head moved ($HEAD → 0000000000000000000000000000000000000bad)" \
   && ! has "$T/out.log" "::error::"; then
  pass "7c: safe-paths, the head moves before the bound arm ⇒ the arm is rejected, exit 0 with a notice"
else
  fail "7c: a head-moved arm rejection must stand down cleanly"; dump
fi

export STUB_ARM_FAIL=1
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARM_FAIL
if has "$T/out.log" "rc=1" && has "$T/out.log" "::error::enable auto-merge failed and the head still matches $HEAD"; then
  pass "7d: safe-paths, the arm fails with the head unchanged ⇒ exit 1 (investigate)"
else
  fail "7d: an arm failure on an unchanged head must fail the step"; dump
fi

# 7e/7f: the head read after a failed arm FAILS. `gh api` prints an HTTP
# error's JSON body to STDOUT even with --jq, and a capture that kept stdout
# took that body for a moved head: the failed arm ended green behind a false
# "head moved" notice instead of the ::error:: that asks for a look. 10c
# walks the same list, so a code the stub does not know fails there.
HTTP_ERROR_CODES="404 403 502"
for code in $HTTP_ERROR_CODES; do
  export STUB_ARM_FAIL=1 STUB_HEAD_LATER_FAIL="$code"
  run_step "$T/sp.sh" 1 "wxacoeur"
  unset STUB_ARM_FAIL STUB_HEAD_LATER_FAIL
  if has "$T/out.log" "rc=1" && ! has "$T/out.log" "head moved" \
     && has "$T/out.log" "::error::enable auto-merge failed and the live head could not be read"; then
    pass "7e: safe-paths, the arm fails and the head read answers an HTTP $code error body ⇒ exit 1, no 'head moved' claim"
  else
    fail "7e: safe-paths took an HTTP $code error body for a moved head — the failed arm ends green and its ::error:: is lost"; dump
  fi
done

export STUB_ARM_FAIL=1 STUB_HEAD_LATER_FAIL=stderr
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARM_FAIL STUB_HEAD_LATER_FAIL
if has "$T/out.log" "rc=1" && ! has "$T/out.log" "the head still matches" \
   && has "$T/out.log" "::error::enable auto-merge failed and the live head could not be read"; then
  pass "7f: safe-paths, the arm fails and the head read fails with nothing on stdout ⇒ exit 1, and the error says the head could not be read"
else
  fail "7f: a failed head read must fail the step without claiming the head still matches"; dump
fi

# 7g/7h: either half of the fix alone keeps 7e failing closed, so each half
# gets a case only it passes. 7g: a read that SUCCEEDS with an answer that
# is not a SHA is no moved head (the SHA check).
export STUB_ARM_FAIL=1 STUB_HEAD_LATER='{"message":"x"}'
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARM_FAIL STUB_HEAD_LATER
if has "$T/out.log" "rc=1" && ! has "$T/out.log" "head moved" \
   && has "$T/out.log" "::error::enable auto-merge failed and the live head could not be read"; then
  pass "7g: safe-paths, the head read exits 0 with a non-SHA answer ⇒ exit 1 (only a SHA counts as a moved head)"
else
  fail "7g: safe-paths took a non-SHA head answer for a moved head"; dump
fi

# 7h: a read that FAILS is no moved head, even with a well-formed SHA on
# stdout (the reset).
export STUB_ARM_FAIL=1 STUB_HEAD_LATER_FAIL=sha
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARM_FAIL STUB_HEAD_LATER_FAIL
if has "$T/out.log" "rc=1" && ! has "$T/out.log" "head moved" \
   && has "$T/out.log" "::error::enable auto-merge failed and the live head could not be read"; then
  pass "7h: safe-paths, the head read exits 1 with a SHA on stdout ⇒ exit 1 (a failed read is never a move)"
else
  fail "7h: safe-paths took a failed head read for a moved head because its stdout held a SHA"; dump
fi

# 7i: a moved SHA-256 head (64 hex) stands down like a 40-hex one.
HEAD256=$(printf 'c0ffee%058d' 2)
export STUB_ARM_FAIL=1 STUB_HEAD_LATER="$HEAD256"
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARM_FAIL STUB_HEAD_LATER
if has "$T/out.log" "rc=0" && has "$T/out.log" "head moved ($HEAD → $HEAD256)" \
   && ! has "$T/out.log" "::error::"; then
  pass "7i: safe-paths, the head moved to a SHA-256 head ⇒ exit 0 with the notice"
else
  fail "7i: a moved 64-hex (SHA-256) head must stand down like a 40-hex one"; dump
fi

# 7j–7n: the PRE-ARM head read (the step's first head read) fails closed and
# says so. The old read kept an HTTP error's JSON body, took it for a moved
# head, and ended the step green and unarmed behind a notice that "the
# current head's own run owns that decision", with no newer run coming. It
# now makes 3 attempts and leaves gh's own error line in the log.
head_reads() { grep -c -- '--jq .head.sha' "$T/gh.log" || true; }
for code in $HTTP_ERROR_CODES; do
  export STUB_HEAD_FIRST_FAIL="$code"
  run_step "$T/sp.sh" 1 "wxacoeur"
  unset STUB_HEAD_FIRST_FAIL
  if ! armed && has "$T/out.log" "rc=1" && ! has "$T/out.log" "head is '" \
     && has "$T/out.log" "::error::could not read the live head before arming" \
     && [ "$(head_reads)" = "3" ] && has "$T/out.log" "(HTTP $code)"; then
    pass "7j: safe-paths, the pre-arm head read answers an HTTP $code error body 3 times ⇒ no arm, exit 1, gh's error in the log"
  else
    fail "7j: safe-paths took an HTTP $code error body at the pre-arm read for a moved head, or did not retry it, or hid gh's error"; dump
  fi
done

export STUB_HEAD_FIRST_FAIL=stderr
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_HEAD_FIRST_FAIL
if ! armed && has "$T/out.log" "rc=1" && ! has "$T/out.log" "head is '" \
   && has "$T/out.log" "::error::could not read the live head before arming" \
   && [ "$(head_reads)" = "3" ] && has "$T/out.log" "error connecting to api.github.com"; then
  pass "7k: safe-paths, the pre-arm head read fails 3 times with nothing on stdout ⇒ no arm, exit 1"
else
  fail "7k: a failed pre-arm head read must be retried and then fail the step, not stand down quietly"; dump
fi

export STUB_HEAD='{"message":"x"}'
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_HEAD
if ! armed && has "$T/out.log" "rc=1" && [ "$(head_reads)" = "3" ] \
   && has "$T/out.log" "::error::could not read the live head before arming"; then
  pass "7l: safe-paths, the pre-arm head read exits 0 with a non-SHA answer 3 times ⇒ no arm, exit 1"
else
  fail "7l: safe-paths took a non-SHA pre-arm head answer for a moved head"; dump
fi

export STUB_HEAD_FIRST_FAIL=sha
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_HEAD_FIRST_FAIL
if ! armed && has "$T/out.log" "rc=1" && ! has "$T/out.log" "head is '" && [ "$(head_reads)" = "3" ] \
   && has "$T/out.log" "::error::could not read the live head before arming"; then
  pass "7m: safe-paths, the pre-arm head read exits 1 with a SHA on stdout ⇒ no arm, exit 1"
else
  fail "7m: safe-paths took a failed pre-arm head read for a moved head because its stdout held a SHA"; dump
fi

# 7o: a transient failure is retried: two 502s, then the classified head ⇒
# the bound arm, after exactly 3 reads.
export STUB_HEAD_FIRST_FAIL=502 STUB_HEAD_FIRST_FAIL_TIMES=2
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_HEAD_FIRST_FAIL STUB_HEAD_FIRST_FAIL_TIMES
if has "$T/gh.log" "gh pr merge --auto --squash --match-head-commit $HEAD https://github.com/stub/repo/pull/42" \
   && has "$T/out.log" "rc=0" && [ "$(head_reads)" = "3" ] && ! has "$T/out.log" "::error::" \
   && no_sleep_before_arm; then
  pass "7o: safe-paths, the pre-arm head read fails twice then answers ⇒ arms, bound to the classified head, no sleep after the good read"
else
  fail "7o: a transient pre-arm read failure must be retried, not end the run"; dump
fi

# 7p/7q: a run that must refuse ends on its refusal (exit 0, naming the fix)
# even while the API is failing; the head is never read.
export STUB_HEAD_FIRST_FAIL=403
run_step "$T/sp.sh" 0 "wxacoeur"
unset STUB_HEAD_FIRST_FAIL
if ! armed && has "$T/out.log" "rc=0" && has "$T/out.log" "::error::No automerge_pat reached this workflow." \
   && has "$T/summary" "No automerge_pat reached this workflow." && [ "$(head_reads)" = "0" ] \
   && ! has "$T/out.log" "could not read the live head"; then
  pass "7p: safe-paths, no PAT while the API fails ⇒ the refusal (exit 0, step summary), no head read"
else
  fail "7p: a failing head read must not pre-empt the no-PAT refusal"; dump
fi

export STUB_HEAD_FIRST_FAIL=403 STUB_USER_FAIL_TIMES=3
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_HEAD_FIRST_FAIL STUB_USER_FAIL_TIMES
if ! armed && has "$T/out.log" "rc=0" && has "$T/out.log" "::error::automerge_pat is not a user credential" \
   && [ "$(head_reads)" = "0" ] && ! has "$T/out.log" "could not read the live head" \
   && has "$T/out.log" "gh: Resource not accessible by integration (HTTP 403)"; then
  pass "7q: safe-paths, a rejected credential while the API fails ⇒ the refusal (exit 0), no head read, gh's /user error in the log"
else
  fail "7q: a failing head read must not pre-empt the rejected-credential refusal"; dump
fi

# 7r: Dependabot's own PR has no refusal to end on: a failing read fails it.
export STUB_HEAD_FIRST_FAIL=403
run_step "$T/sp.sh" 0 "dependabot[bot]"
unset STUB_HEAD_FIRST_FAIL
if ! armed && has "$T/out.log" "rc=1" && has "$T/out.log" "::error::could not read the live head before arming"; then
  pass "7r: safe-paths, Dependabot's own PR while the API fails ⇒ no arm, exit 1"
else
  fail "7r: Dependabot's PR with an unreadable head must fail closed"; dump
fi

# 7n: a positively read move, 40 or 64 hex, still stands down with the notice.
for other in "0000000000000000000000000000000000000bad" "$(printf 'c0ffee%058d' 3)"; do
  export STUB_HEAD="$other"
  run_step "$T/sp.sh" 1 "wxacoeur"
  unset STUB_HEAD
  if ! armed && has "$T/out.log" "rc=0" \
     && has "$T/out.log" "head is '$other' but this run classified '$HEAD'" \
     && ! has "$T/out.log" "::error::"; then
    pass "7n: safe-paths, the pre-arm head read answers a different ${#other}-hex head ⇒ no arm, exit 0 with the notice"
  else
    fail "7n: a positively read moved ${#other}-hex head must stand down with the notice, not fail"; dump
  fi
done

# 7s–7w: the arm binds to the heads the classify step and tier 3 LISTED, not
# only to the event's head. Both list the PR's LIVE files; a head that went
# A → B before a listing and back to A before the pre-arm read passes that
# read and --match-head-commit A, so the run armed A on a verdict about B's
# files. These checks come before the pre-arm read: no head is read.
for other in "$OTHER" "$(printf 'c0ffee%058d' 4)"; do
  export CASE_CLASSIFIED_HEAD="$other"
  run_step "$T/sp.sh" 1 "wxacoeur"
  unset CASE_CLASSIFIED_HEAD
  if ! armed && has "$T/out.log" "rc=0" && ! has "$T/out.log" "::error::" \
     && has "$T/out.log" "the classify step listed the files of '$other', not of this run's head '$HEAD'" \
     && [ "$(head_reads)" = "0" ]; then
    pass "7s: safe-paths, the classify step listed a different ${#other}-hex head ⇒ no arm, exit 0 with the notice"
  else
    fail "7s: safe-paths armed its event's head on a verdict about another head's files (${#other}-hex)"; dump
  fi
done

# 7t: an unknown classified head (classify's read failed, so it recorded
# nothing; or anything that is not a SHA) fails the step: no newer run may be
# coming, and nothing ties the verdict to the head the arm would bind.
for value in "" '{"message":"Server Error","status":"502"}'; do
  export CASE_CLASSIFIED_HEAD="$value"
  run_step "$T/sp.sh" 1 "wxacoeur"
  unset CASE_CLASSIFIED_HEAD
  if ! armed && has "$T/out.log" "rc=1" && [ "$(head_reads)" = "0" ] \
     && has "$T/out.log" "::error::the classify step could not read the PR's head before listing its files"; then
    pass "7t: safe-paths, classified head '${value:-<empty>}' ⇒ no arm, exit 1 with the ::error::"
  else
    fail "7t: safe-paths armed, or stood down quietly, with classified head '${value:-<empty>}'"; dump
  fi
done

# 7u: the refusals still come first: a no-PAT run with an unknown classified
# head ends on its refusal (exit 0, naming the fix), not on the ::error::.
export CASE_CLASSIFIED_HEAD=""
run_step "$T/sp.sh" 0 "wxacoeur"
unset CASE_CLASSIFIED_HEAD
if ! armed && has "$T/out.log" "rc=0" && has "$T/out.log" "::error::No automerge_pat reached this workflow." \
   && ! has "$T/out.log" "could not read the PR's head before listing"; then
  pass "7u: safe-paths, no PAT and an unknown classified head ⇒ the refusal (exit 0), not the classified-head error"
else
  fail "7u: an unknown classified head pre-empted the no-PAT refusal"; dump
fi

# 7v: tier 3 listed a different head ⇒ the same stand-down.
export CASE_TIER3_HEAD="$OTHER"
run_step "$T/sp.sh" 1 "wxacoeur"
unset CASE_TIER3_HEAD
if ! armed && has "$T/out.log" "rc=0" && ! has "$T/out.log" "::error::" \
   && has "$T/out.log" "tier 3 listed the files of '$OTHER', not of this run's head '$HEAD'"; then
  pass "7v: safe-paths, tier 3 listed a different head ⇒ no arm, exit 0 with the notice"
else
  fail "7v: safe-paths armed its event's head on a tier-3 verdict about another head's files"; dump
fi

# 7x: a positively mismatched head stands down BEFORE an unknown one fails:
# a run whose tier 3 listed another head ends as the clean stand-down even
# when classify recorded no head.
export CASE_CLASSIFIED_HEAD="" CASE_TIER3_HEAD="$OTHER"
run_step "$T/sp.sh" 1 "wxacoeur"
unset CASE_CLASSIFIED_HEAD CASE_TIER3_HEAD
if ! armed && has "$T/out.log" "rc=0" && ! has "$T/out.log" "::error::" \
   && has "$T/out.log" "tier 3 listed the files of '$OTHER'"; then
  pass "7x: safe-paths, a mismatched tier-3 head and no classified head ⇒ the clean stand-down, not a failure"
else
  fail "7x: safe-paths failed a run whose tier-3 verdict is about another head"; dump
fi

# 7w: no caller policy, so tier 3 listed nothing and recorded no head ⇒ the
# bound arm, as before.
export CASE_TIER3_HEAD=""
run_step "$T/sp.sh" 1 "wxacoeur"
unset CASE_TIER3_HEAD
if has "$T/gh.log" "gh pr merge --auto --squash --match-head-commit $HEAD https://github.com/stub/repo/pull/42" \
   && has "$T/out.log" "rc=0"; then
  pass "7w: safe-paths, tier 3 listed nothing (no caller policy) ⇒ arms, bound to the classified head"
else
  fail "7w: a policy-free run must still arm"; dump
fi

export STUB_USER_FAIL_TIMES=3
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_USER_FAIL_TIMES
if ! armed && [ "$(user_calls)" = "3" ] && has "$T/out.log" "::error::automerge_pat is not a user credential"; then
  pass "7b: safe-paths, App-token-shaped PAT ⇒ refused after 3 attempts"
else
  fail "7b: safe-paths must not arm with a non-user credential"; dump
fi

run_step "$T/sp.sh" 0 "dependabot[bot]"
if armed && has "$T/out.log" "rc=0" && [ "$(user_calls)" = "0" ] && ! disarmed; then
  pass "8: safe-paths, no PAT, dependabot[bot] ⇒ the script alone arms (the step's if: keeps such a PR out)"
else
  fail "8: safe-paths' script changed for dependabot[bot], which its step's if: keeps out: update or drop this case"; dump
fi

export STUB_ARMED_BY="bot"
run_step "$T/sp.sh" 0 "wxacoeur"
unset STUB_ARMED_BY
if ! armed && disarmed && has "$T/out.log" "::error::No automerge_pat reached this workflow." && has "$T/out.log" "rc=0"; then
  pass "6b: safe-paths, no PAT + a BOT's arm ⇒ the bot's arm is removed, then the refusal"
else
  fail "6b: safe-paths must remove a bot's arm on a non-Dependabot PR"; dump
fi

export STUB_ARMED_BY="bot"
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARMED_BY
if armed && before_in_log "gh pr merge --disable-auto" "--jq .head.sha" \
   && before_in_log "gh pr merge --disable-auto" "gh pr merge --auto" && has "$T/out.log" "rc=0" \
   && [ "$(disarm_tokens)" = "bot-stub" ]; then
  pass "8b: safe-paths, user PAT + a BOT's arm ⇒ removed, as github-actions[bot], before the head read, then the bound arm as the user"
else
  fail "8b: safe-paths must replace a bot's arm before arming as the user"; dump
fi

export STUB_ARMED_BY="bot" STUB_DISARM_STUCK=1
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARMED_BY STUB_DISARM_STUCK
if ! armed && has "$T/out.log" "rc=1" && has "$T/out.log" "::error::could not verify the bot's arm is off" \
   && [ "$(disarm_tokens)" = "bot-stub bot-stub bot-stub pat-stub pat-stub pat-stub" ]; then
  pass "8c: safe-paths, a bot's arm that will not come off ⇒ 3 disable attempts as github-actions[bot], then 3 as the PAT user, then exit 1 (fail closed), no arm"
else
  fail "8c: an unverifiable bot-arm removal must fail the safe-paths step"; dump
fi

export STUB_ARMED_BY="bot" STUB_ARMED_BY_FAIL_TIMES=1
run_step "$T/sp.sh" 1 "wxacoeur"
unset STUB_ARMED_BY STUB_ARMED_BY_FAIL_TIMES
if has "$T/out.log" "rc=1" && has "$T/out.log" "::error::after arming, auto-merge is enabled by 'bot'" && disarmed \
   && [ "$(disarm_tokens)" = "bot-stub" ]; then
  pass "8d: safe-paths, the first arm read fails and a BOT's arm stays ⇒ caught after the arm, removed as github-actions[bot], exit 1"
else
  fail "8d: safe-paths must not leave a bot's arm behind when the first read failed (review pass 2, #1)"; dump
fi

# ---------------------------------------------------------------------------
# Negative controls: neutralize a refusal; the harness must then see the
# bot arm it exists to prevent. Each mutation is verified to have applied
# the expected number of times, so no control can pass vacuously.
# ---------------------------------------------------------------------------
neutralize() { # script, which-regex, expected-count, out
  sed "s/^\( *\)refuse_unattributed_arm \"$2.*\"$/\1: neutralized/" "$1" > "$4"
  [ "$(grep -c ': neutralized' "$4")" = "$3" ]
}

if neutralize "$T/ca.sh" "" 2 "$T/ca_mut.sh"; then
  run_step "$T/ca_mut.sh" 0 "topcoder1"
  if armed; then
    pass "9: negative control — claude-author without its refusals arms under no PAT (case 1 can fail)"
  else
    fail "9: negative control — the neutralized claude-author step did not arm; case 1 proves nothing"
  fi
else
  fail "9: negative control mutation did not neutralize exactly two refusal calls"
fi

if neutralize "$T/ca.sh" "automerge_pat is not a user credential" 1 "$T/ca_mut2.sh"; then
  export STUB_USER_FAIL_TIMES=3
  run_step "$T/ca_mut2.sh" 1 "topcoder1"
  unset STUB_USER_FAIL_TIMES
  if armed; then
    pass "9b: negative control — without the /user refusal an App-token-shaped PAT arms (case 2b can fail)"
  else
    fail "9b: negative control — the neutralized /user refusal did not arm; case 2b proves nothing"
  fi
else
  fail "9b: negative control mutation did not neutralize exactly the /user refusal"
fi

# 9c: neutralize only the bot-arm REMOVAL (the first `if ! disarm; then` after
# the "a bot armed this PR" notice); case 2f must then see no disarm before the arm.
awk '/a bot armed this PR/{seen=1} seen && !done && /if ! disarm; then/{sub(/if ! disarm; then/, "if false; then # removal-neutralized"); done=1} {print}' \
  "$T/ca.sh" > "$T/ca_mut3.sh"
if [ "$(grep -c 'removal-neutralized' "$T/ca_mut3.sh")" = "1" ]; then
  export STUB_ARMED_BY="bot"
  run_step "$T/ca_mut3.sh" 1 "topcoder1"
  unset STUB_ARMED_BY
  if ! before_in_log "gh pr merge --disable-auto" "gh pr merge --auto"; then
    pass "9c: negative control — without the bot-arm removal, a bot-armed PR is re-armed over (case 2f can fail)"
  else
    fail "9c: negative control — a disarm still preceded the arm with the removal neutralized; case 2f proves nothing"
  fi
else
  fail "9c: negative control mutation did not neutralize exactly the bot-arm removal"
fi

if neutralize "$T/sp.sh" "" 2 "$T/sp_mut.sh"; then
  run_step "$T/sp_mut.sh" 0 "wxacoeur"
  if armed; then
    pass "10: negative control — safe-paths without its refusals arms under no PAT (case 6 can fail)"
  else
    fail "10: negative control — the neutralized safe-paths step did not arm; case 6 proves nothing"
  fi
else
  fail "10: negative control mutation did not neutralize exactly two refusal calls"
fi

# 9d / 10b: the TYPO controls for the arm-owner jq (independent review, pass
# 2). With the enabler path misspelled, a bot's arm reads as a user's; the
# stub runs the SHIPPED filter, so the bot-armed cases must then fail —
# proving the harness can see a filter typo that would be silent in prod.
typo_control() { # label, script, author
  sed 's/\.autoMergeRequest\.enabledBy\.is_bot/.autoMergeRequest.enabled_by.is_bot/g' "$2" > "$2.typo"
  if [ "$(grep -c 'enabled_by.is_bot' "$2.typo")" -ge 2 ]; then
    export STUB_ARMED_BY="bot"
    run_step "$2.typo" 1 "$3"
    unset STUB_ARMED_BY
    if disarmed; then
      fail "$1: negative control — a misspelled enabler path still removed the bot's arm; the stub is not running the shipped filter"
    else
      pass "$1: negative control — a misspelled enabler path lets a bot's arm through unseen by the step, and the harness catches it"
    fi
  else
    fail "$1: typo mutation did not reach both enabler reads (top-of-step and read-back)"
  fi
}
typo_control "9d" "$T/ca.sh" "topcoder1"
typo_control "10b" "$T/sp.sh" "wxacoeur"

# 10c: the old post-failure head read, planted back into safe-paths' arm
# step. An error body must then read as a moved head and end the failed arm
# green — case 7e sees exactly this regression. Both halves go back: either
# one alone already fails closed. Only the text after the arm command is
# touched: the pre-arm read shares the reset.
if python3 - "$T/sp.sh" "$T/sp_old_read.sh" <<'PY'; then
import sys
src = open(sys.argv[1]).read()
ARM = "if ! gh pr merge --auto"
if src.count(ARM) != 1:
    sys.exit(f"cannot plant the old read: {ARM!r} appears {src.count(ARM)} times")
before, after = src.split(ARM)
for new, old in [
    ('2>/dev/null) || now=""', '2>/dev/null || echo "")'),
    ('[[ "$now" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]', '[ -n "$now" ]'),
]:
    if after.count(new) != 1:
        sys.exit(f"cannot plant the old read: {new!r} appears {after.count(new)} times after the arm")
    after = after.replace(new, old)
open(sys.argv[2], "w").write(before + ARM + after)
PY
  for code in $HTTP_ERROR_CODES; do
    export STUB_ARM_FAIL=1 STUB_HEAD_LATER_FAIL="$code"
    run_step "$T/sp_old_read.sh" 1 "wxacoeur"
    unset STUB_ARM_FAIL STUB_HEAD_LATER_FAIL
    if has "$T/out.log" "rc=0" && has "$T/out.log" "head moved ($HEAD → {\"message\""; then
      pass "10c: negative control — with the old read, an HTTP $code error body reads as a moved head (case 7e can fail)"
    else
      fail "10c: negative control — the planted old read did not stand down on an HTTP $code body; case 7e proves nothing"; dump
    fi
  done
else
  fail "10c: negative control — the arm step no longer carries the SHA-checked head read to plant the old one over"
fi

# 10d: the old pre-arm head read, planted back (only the text before the arm
# command is touched). An error body must then read as a moved head: no arm,
# exit 0, and the "head is" notice quoting the body — case 7j sees exactly
# this regression.
if python3 - "$T/sp.sh" "$T/sp_old_prearm.sh" <<'PY'; then
import sys
src = open(sys.argv[1]).read()
ARM = "if ! gh pr merge --auto"
if src.count(ARM) != 1:
    sys.exit(f"cannot plant the old pre-arm read: {ARM!r} appears {src.count(ARM)} times")
before, after = src.split(ARM)
lines = before.split("\n")
reads = [i for i, line in enumerate(lines) if '--jq .head.sha) || now=""' in line]
if len(reads) != 1:
    sys.exit(f"cannot plant the old pre-arm read: {len(reads)} pre-arm reads before the arm")
r = reads[0]
if lines[r - 1] != "for _ in 1 2 3; do" or lines[r - 2] != 'now=""':
    sys.exit("cannot plant the old pre-arm read: the read is not inside its retry loop")
check = next(j for j in range(r, len(lines)) if lines[j] == 'if [ -z "$now" ]; then')
end = next(j for j in range(check, len(lines)) if lines[j] == "fi")
old_read = 'now=$(gh api "repos/${GITHUB_REPOSITORY}/pulls/${PR}" --jq .head.sha 2>/dev/null || echo "")'
lines[r - 2:end + 1] = [old_read]
open(sys.argv[2], "w").write("\n".join(lines) + ARM + after)
PY
  for code in $HTTP_ERROR_CODES; do
    export STUB_HEAD_FIRST_FAIL="$code"
    run_step "$T/sp_old_prearm.sh" 1 "wxacoeur"
    unset STUB_HEAD_FIRST_FAIL
    if ! armed && has "$T/out.log" "rc=0" && has "$T/out.log" "head is '{\"message\""; then
      pass "10d: negative control — with the old pre-arm read, an HTTP $code error body reads as a moved head (case 7j can fail)"
    else
      fail "10d: negative control — the planted old pre-arm read did not stand down on an HTTP $code body; case 7j proves nothing"; dump
    fi
  done
else
  fail "10d: negative control — the arm step no longer carries the SHA-checked pre-arm read to plant the old one over"
fi

# 10e: each read's RESET alone, planted back (its SHA check kept). A failed
# read whose stdout holds a well-formed SHA must then read as a moved head,
# which proves the stub's `sha` shape really prints a SHA and that 7h and 7m
# each pin their own read's reset.
if python3 - "$T/sp.sh" "$T/sp_reset_post.sh" "$T/sp_reset_pre.sh" <<'PY'; then
import sys
src = open(sys.argv[1]).read()
ARM = "if ! gh pr merge --auto"
if src.count(ARM) != 1:
    sys.exit(f"cannot plant a reset: {ARM!r} appears {src.count(ARM)} times")
before, after = src.split(ARM)
post_new, post_old = '2>/dev/null) || now=""', '2>/dev/null || echo "")'
pre_new, pre_old = '--jq .head.sha) || now=""', '--jq .head.sha || echo "")'
if after.count(post_new) != 1:
    sys.exit(f"cannot plant a reset: the post-failure reset appears {after.count(post_new)} times after the arm")
if before.count(pre_new) != 1:
    sys.exit(f"cannot plant a reset: the pre-arm reset appears {before.count(pre_new)} times before the arm")
open(sys.argv[2], "w").write(before + ARM + after.replace(post_new, post_old))
open(sys.argv[3], "w").write(before.replace(pre_new, pre_old) + ARM + after)
PY
  export STUB_ARM_FAIL=1 STUB_HEAD_LATER_FAIL=sha
  run_step "$T/sp_reset_post.sh" 1 "wxacoeur"
  unset STUB_ARM_FAIL STUB_HEAD_LATER_FAIL
  if has "$T/out.log" "rc=0" && has "$T/out.log" "head moved ($HEAD → 0000000000000000000000000000000000000bad)"; then
    pass "10e: negative control — without the post-failure reset, a failed read's SHA reads as a moved head (case 7h can fail)"
  else
    fail "10e: negative control — the post-failure reset is not load-bearing, or the stub's sha shape prints no SHA; case 7h proves nothing"; dump
  fi
  export STUB_HEAD_FIRST_FAIL=sha
  run_step "$T/sp_reset_pre.sh" 1 "wxacoeur"
  unset STUB_HEAD_FIRST_FAIL
  if ! armed && has "$T/out.log" "rc=0" && has "$T/out.log" "head is '0000000000000000000000000000000000000bad'"; then
    pass "10e: negative control — without the pre-arm reset, a failed read's SHA reads as a moved head (case 7m can fail)"
  else
    fail "10e: negative control — the pre-arm reset is not load-bearing, or the stub's sha shape prints no SHA; case 7m proves nothing"; dump
  fi
else
  fail "10e: negative control — a head read's reset is missing, so it cannot be planted back"
fi

# 9e / 10f: each step's listed-head comparison replaced by `false`. The
# mismatched-head case must then arm: cases 2h and 7s see the binding, not
# some other stand-down.
unbind() { # script, out, the one comparison to replace
  python3 - "$1" "$2" "$3" <<'PY'
import sys
src, out, needle = sys.argv[1:]
text = open(src).read()
if text.count(needle) != 1:
    sys.exit(f"cannot unbind: {needle!r} appears {text.count(needle)} times")
open(out, "w").write(text.replace(needle, "false"))
PY
}
if unbind "$T/ca.sh" "$T/ca_unbound.sh" '[ "$RISK_HEAD" != "$HEAD_SHA" ]'; then
  export CASE_RISK_HEAD="$OTHER"
  run_step "$T/ca_unbound.sh" 1 "topcoder1"
  unset CASE_RISK_HEAD
  if armed; then
    pass "9e: negative control — without the risk-tier head comparison, claude-author arms on another head's verdict (case 2h can fail)"
  else
    fail "9e: negative control — the unbound claude-author step did not arm; case 2h proves nothing"; dump
  fi
else
  fail "9e: negative control — claude-author's arm step has no risk-tier head comparison to replace"
fi
if unbind "$T/sp.sh" "$T/sp_unbound.sh" '[ "$CLASSIFIED_HEAD" != "$HEAD_SHA" ]'; then
  export CASE_CLASSIFIED_HEAD="$OTHER"
  run_step "$T/sp_unbound.sh" 1 "wxacoeur"
  unset CASE_CLASSIFIED_HEAD
  if armed; then
    pass "10f: negative control — without the classified-head comparison, safe-paths arms on another head's verdict (case 7s can fail)"
  else
    fail "10f: negative control — the unbound safe-paths step did not arm; case 7s proves nothing"; dump
  fi
else
  fail "10f: negative control — safe-paths' arm step has no classified-head comparison to replace"
fi

# A failure shape the stub does not know is swallowed by the step under test
# (the read just comes back empty), so a misspelled knob would quietly turn a
# case into a different one. The stub records every unknown shape it was
# handed, across all runs above.
if [ -s "$T/stub_errors" ]; then
  fail "the gh stub was handed unknown head-read failure shape(s): $(sort -u "$T/stub_errors" | tr '\n' ' ')— a misspelled knob turned a case into an empty read"
else
  pass "every head-read failure shape a case asked for is one the stub knows"
fi

# ---------------------------------------------------------------------------
if [ "$failed" -ne 0 ]; then
  echo ""
  echo "FAILED — see ✗ lines above."
  exit 1
fi
echo ""
echo "All attribution-gate selftests passed."
