#!/usr/bin/env bash
# Behavioral test for safe-paths-automerge.yml's TIER 2 risk-tier hold —
# the gate that stops a 100%-docs/tests diff from auto-merging when it
# touches a risk-tier path.
#
# Incident (a fleet pull request, 2026-08-10): a tests-only PR
# touching web/tests/e2e/auth/signup.spec.ts drew "Auto-merge blocked —
# risk-tier paths touched. Manual click-merge required" from
# claude-author-automerge.yml, and then merged HERE 12 minutes later. The
# two workflows never disagreed in any resolvable sense: claude-author-
# automerge cannot block a merge, only decline to ARM one, and this
# workflow is the only one that arms a docs/tests diff. The decline was an
# abstention, not a veto — so the permissive gate won silently and the
# merged PR kept an audit trail claiming a human had approved it.
#
# Pins:
#   1. The incident shape holds (all_safe=0, reason=risk-tier-hold).
#   2. The bypass label RELEASES the hold (all_safe=1, reason empty) —
#      claude-author-automerge's blocked-PR comment advertises that exact
#      one-click path, so a hold that ignored it would kill the advertised
#      escape hatch.
#   3. docs/legal/** (tier 1) is NOT releasable by the label.
#   4. The hold fires ONLY in the would-arm branch. A diff carrying a
#      non-safe file gets a revoke-triggering reason only from the
#      STANDING-ARM CHECK — a non-Dependabot PR with an arm standing — and
#      keeps reason empty otherwise: a wider
#      reason would make the revoke step disarm a SIBLING workflow's
#      legitimate arm (a Dependabot Dockerfile bump matches the risk
#      patterns and is armed by dependabot-auto-merge.yml).
#   5. Ordinary docs/tests still auto-merge (all_safe=1, reason empty) —
#      the carve-out this workflow exists to provide must not regress.
#   6. The tier-2 pattern list has not drifted from claude-author-
#      automerge.yml's `patterns=` block.
#   7. Only a PERSON's bypass label releases (CI security review,
#      2026-12-08): the newest timeline event that added or removed the
#      label must be an add by an account of type User. Applied by a GitHub
#      App or github-actions[bot] (type Bot), with no actor, re-added by a
#      bot after a person's add, with the deciding event on page 2 of the
#      timeline, or with a timeline that cannot be read, it releases
#      nothing, and a standing arm is revoked. Any account with issues
#      write can apply a label, so a release the PR's own author can apply
#      releases nothing.
#   8. Codex round 1 (2026-12-08), through safe-paths' copy of the shared
#      definitions: only for the head the person saw (an add older than the
#      head's push, before a force push the timeline shows, or with the
#      push time unreadable releases nothing); label names in any case (a
#      bot's re-add under another case holds); same-second ties by event id
#      (a person's re-add whose id is last releases); the timeline read
#      bounded to 30 pages of 100 (a longer one holds); a reply of the
#      wrong shape holds. Unless a case says otherwise, the head was pushed
#      at 08:00, before every label event.
#   9. Codex round 2 (2026-12-08): only server times count, and each must
#      be a UTC time in GitHub's form. An empty or malformed push time holds
#      (an empty one used to skip the check and release); a commit dated
#      after the add, 2030 included, releases (a commit's date is its
#      maker's, and used to make every approval stale).
#  10. Codex round 3 (2026-12-08): the run's own trigger. When a labeled
#      event for the bypass label started the run, the newest touch the
#      timeline shows must be that event, by that type of account: started
#      by a bot's add (in any case) while the timeline shows only a person's
#      earlier add, it holds; started by a person's add it shows, or by a
#      bot's add of another label, it releases.
#  11. Codex round 7 (2026-12-09): the read ends only on a page whose Link
#      header names no next page. A bot's re-add past a short page holds (a
#      comment there releases); a short page 30 that still has a next page,
#      a full page 2 with no Link header, a Link header that does not parse
#      or a next page that skips one, and a label event with an empty label
#      name hold; exactly 100 events with no Link header release.
#
# The classify block is EXTRACTED from the workflow YAML and executed, so
# this exercises the shipped bash rather than a mirrored copy that can drift.
#
# Run from the repo root:
#   bash selftest/test_safe_paths_risk_tier_hold.sh
set -euo pipefail

failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

WF=.github/workflows/safe-paths-automerge.yml
SIB=.github/workflows/claude-author-automerge.yml

awk '
  /^[[:space:]]*id: classify[[:space:]]*$/ { in_step = 1 }
  in_step && /^[[:space:]]*run: \|[[:space:]]*$/ { grab = 1; next }
  grab && /^      - name:/ { exit }
  grab { print }
' "$WF" | sed -e 's/^          //' > "$T/classify.sh"

if ! grep -q 'risk_tier_overrides=' "$T/classify.sh"; then
  echo "FAIL: could not extract the classify block from $WF (no risk_tier_overrides found)"
  exit 1
fi

# Stub `gh`: the shipped block makes SEVEN distinct calls — the head read
# (.head.sha), the changed-file listing (.filename), the rename sources
# (.previous_filename), the live label read (.labels[].name), the timeline
# read that says who applied the bypass label (its URL; no --jq; a `page=N`
# call gets the Nth page), the head branch's activity log that says when
# the head was pushed (its URL) and, for the STANDING-ARM CHECK, the live
# arm-state read (.auto_merge). Discriminate on the --jq expression or URL
# so each returns its own fixture; a stub returning one list for all of
# them would make the bypass-label, rename and standing-arm cases pass
# vacuously.
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    */timeline*)
      [ "$(cat "$FAKE_TIMELINE")" = "unreadable" ] && { echo "gh: HTTP 502" >&2; exit 1; }
      p=$(printf '%s\n' "$a" | sed -n 's/.*[?&]page=\([0-9][0-9]*\).*/\1/p')
      if [ -z "$p" ]; then
        cat "$FAKE_TIMELINE"
        exit 0
      fi
      # The file holds one JSON array per page; page p is the pth.
      if pages=$(jq -c . "$FAKE_TIMELINE" 2>/dev/null); then
        last=$(printf '%s\n' "$pages" | grep -c .)
        body=$(printf '%s\n' "$pages" | sed -n "${p}p")
        if [ -z "$body" ] && [ "$p" -gt 1 ]; then body='[]'; fi
      else
        last=1 body=""
        if [ "$p" -eq 1 ]; then body=$(cat "$FAKE_TIMELINE"); fi
      fi
      if [[ " $* " != *" --include "* ]]; then
        [ -z "$body" ] || printf '%s\n' "$body"
        exit 0
      fi
      # GitHub's reply with its headers: a Link header on every page of a
      # list that spans pages, naming the next page while there is one, and
      # none on a list of one page. $FAKE_LINKS/<page> replaces it (empty:
      # none).
      i=$(printf '%s\n' "$a" | sed -n 's|.*issues/\([0-9][0-9]*\)/timeline.*|\1|p')
      u="https://api.github.com/repositories/1/issues/$i/timeline?per_page=100&page"
      link=""
      if [ "$p" -lt "$last" ]; then link="<$u=$((p + 1))>; rel=\"next\", <$u=$last>; rel=\"last\""; fi
      if [ "$p" -gt 1 ]; then link="${link:+$link, }<$u=$((p - 1))>; rel=\"prev\", <$u=1>; rel=\"first\""; fi
      if [ -n "${FAKE_LINKS:-}" ] && [ -f "$FAKE_LINKS/$p" ]; then link=$(cat "$FAKE_LINKS/$p"); fi
      printf 'HTTP/2.0 200 OK\nContent-Type: application/json; charset=utf-8\r\n'
      if [ -n "$link" ]; then printf 'Link: %s\r\n' "$link"; fi
      printf '\r\n%s' "$body"
      exit 0 ;;
    */activity\?*)
      [ "$(cat "$FAKE_ACTIVITY")" = "unreadable" ] && { echo "gh: HTTP 502" >&2; exit 1; }
      cat "$FAKE_ACTIVITY"; exit 0 ;;
    .head.sha) echo "$FAKE_HEAD"; exit 0 ;;
    *previous_filename*) cat "$FAKE_RENAMES"; exit 0 ;;
    *labels*)            cat "$FAKE_LABELS";  exit 0 ;;
    *auto_merge*)
      [ "$(cat "$FAKE_ARM")" = "unreadable" ] && { echo "gh: HTTP 502" >&2; exit 1; }
      cat "$FAKE_ARM"; exit 0 ;;
  esac
done
cat "$FAKE_FILES"
STUB
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH"

export GH_TOKEN=stub REPO=owner/repo PR=1 EXTRA_GLOBS="" BYPASS_LABEL="auto-merge-approved" \
  HEAD_REPO=owner/repo HEAD_REF=claude/x FAKE_HEAD=0123456789abcdef0123456789abcdef01234567

# Reset after every run_case so they never leak between cases. ARMED is what
# the arm-state read answers (none | armed | unreadable); AUTHOR feeds
# PR_AUTHOR. TIMELINE is what the timeline read answers (its pages, one
# JSON array each, every page but the last filled to 100 events as GitHub
# fills them; or `unreadable`); left empty, it answers that a person (type
# User) applied every label in LABELS at 09:00. PUSHED is when the head
# branch's activity log says the head was pushed (default 08:00), or
# `unreadable`. TRIGGER is the event that started the run, as
# "<action>|<label>|<sender type>" (default: a push, not a label event).
# PAD=0 leaves TIMELINE's pages as given, short ones too. LINKS replaces
# the Link header GitHub sends with a page, one "<page>=<header>" a line
# (an empty header: none).
RENAMED_FROM=""
LABELS=""
ARMED="none"
AUTHOR="octo-human"
TIMELINE=""
PUSHED="2026-12-01T08:00:00Z"
TRIGGER="synchronize||Bot"
PAD=1
LINKS=""

# run_case <name> <expected all_safe> <expected reason|none|-> <file>...
#
# `none` asserts reason is EMPTY; `-` skips the reason check. Every case
# here that expects no verdict asserts `none`, arming runs included: the
# revoke step's reason checks ignore all_safe, so a stray revoke-triggering
# reason disarms whatever is armed, a sibling's arm or a human's. Section 4
# once passed `-` for its "reason MUST stay empty" claim, so a classify
# block that emitted reason=risk-tier-hold on a non-safe diff passed every
# case (2026-09-24).
run_case() {
  local name="$1" want_safe="$2" want_reason="$3"
  shift 3
  printf '%s\n' "$@" > "$T/files.txt"
  export FAKE_FILES="$T/files.txt"
  printf '%s' "$RENAMED_FROM" > "$T/renames.txt"
  export FAKE_RENAMES="$T/renames.txt"
  printf '%s' "$LABELS" > "$T/labels.txt"
  export FAKE_LABELS="$T/labels.txt"
  if [ -n "$TIMELINE" ]; then
    printf '%s\n' "$TIMELINE" > "$T/timeline.json"
    if [ "$PAD" = 1 ] && jq -c -s '(length - 1) as $last | to_entries[]
        | if .key < $last
          then [range(100 - (.value | length))
                | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]
               + .value
          else .value end' "$T/timeline.json" > "$T/timeline.padded" 2>/dev/null; then
      mv "$T/timeline.padded" "$T/timeline.json"
    fi
  else
    printf '%s\n' "$LABELS" | jq -Rn '[inputs | select(length > 0)
      | {event: "labeled", label: {name: .}, created_at: "2026-12-01T09:00:00Z",
         actor: {login: "octo-human", type: "User"}}]' > "$T/timeline.json"
  fi
  export FAKE_TIMELINE="$T/timeline.json"
  mkdir -p "$T/links"
  rm -f "$T"/links/*
  if [ -n "$LINKS" ]; then
    printf '%s\n' "$LINKS" | while IFS='=' read -r page header; do printf '%s' "$header" > "$T/links/$page"; done
  fi
  export FAKE_LINKS="$T/links"
  if [ "$PUSHED" = "unreadable" ]; then
    echo unreadable > "$T/activity.json"
  else
    jq -cn --arg a "$FAKE_HEAD" --arg t "$PUSHED" \
      '[{after: $a, timestamp: $t, activity_type: "push", ref: "refs/heads/claude/x"}]' > "$T/activity.json"
  fi
  export FAKE_ACTIVITY="$T/activity.json"
  printf '%s' "$ARMED" > "$T/arm.txt"
  export FAKE_ARM="$T/arm.txt"
  export PR_AUTHOR="$AUTHOR"
  TRIGGER_ACTION=${TRIGGER%%|*}
  TRIGGER_LABEL=${TRIGGER#*|}; TRIGGER_LABEL=${TRIGGER_LABEL%|*}
  TRIGGER_SENDER_TYPE=${TRIGGER##*|}
  export TRIGGER_ACTION TRIGGER_LABEL TRIGGER_SENDER_TYPE
  RENAMED_FROM=""
  LABELS=""
  ARMED="none"
  AUTHOR="octo-human"
  TIMELINE=""
  PUSHED="2026-12-01T08:00:00Z"
  TRIGGER="synchronize||Bot"
  PAD=1
  LINKS=""
  : > "$T/gh_output"
  export GITHUB_OUTPUT="$T/gh_output"

  if ! bash "${CLASSIFY_SH:-$T/classify.sh}" > "$T/log" 2>&1; then
    echo "FAIL[$name]: classify block exited non-zero"
    sed 's/^/    /' "$T/log"
    failed=1
    return
  fi

  local got_safe got_reason reason_ok=1
  got_safe=$(grep -E '^all_safe=' "$T/gh_output" | tail -1 | cut -d= -f2)
  got_reason=$(grep -E '^reason=' "$T/gh_output" | tail -1 | cut -d= -f2- || true)
  case "$want_reason" in
    -)    ;;
    none) [ -z "$got_reason" ] || reason_ok=0 ;;
    *)    [ "$got_reason" = "$want_reason" ] || reason_ok=0 ;;
  esac

  if [ "$got_safe" != "$want_safe" ] || [ "$reason_ok" -eq 0 ]; then
    echo "FAIL[$name]: all_safe=$got_safe reason='$got_reason', want $want_safe/$want_reason (files: $*)"
    failed=1
    return
  fi
  echo "ok[$name] all_safe=$got_safe reason='$got_reason'"
}

# 1. The incident case, exactly as it merged.
run_case "incident-auth-spec" 0 risk-tier-hold "web/tests/e2e/auth/signup.spec.ts"
run_case "incident-pr215-full" 0 risk-tier-hold \
  "web/tests/e2e/auth/signup.spec.ts" \
  "web/tests/e2e/kb/knowledge-base.spec.ts" \
  "web/tests/e2e/marketing/landing.spec.ts" \
  "web/tests/e2e/stripe/stripe-integration.spec.ts"

# Other risk directories under a test root hold the same way.
run_case "risk-session-dir" 0 risk-tier-hold "web/tests/e2e/session/expiry.spec.ts"
run_case "risk-billing-dir" 0 risk-tier-hold "web/tests/e2e/checkout/pay.spec.ts"
# A .sql fixture under tests/ is safe-by-glob but risk-tier by content.
run_case "risk-sql-fixture" 0 risk-tier-hold "tests/fixtures/seed.sql"
# .gitattributes (2026-09-24). A `-diff` or `binary` attribute makes `git log
# -p` print "Binary files ... differ", and git-mode gitleaks skips those
# diffs. So a copy nested in a safe tree can hide the secrets beneath it from
# the scan while the diff stays 100% docs/tests: the scan goes green, and
# without the hold this workflow arms.
run_case "risk-gitattributes-docs" 0 risk-tier-hold "docs/.gitattributes"
run_case "risk-gitattributes-tests" 0 risk-tier-hold \
  "tests/fixtures/.gitattributes" "tests/fixtures/config.json"
# .gitmodules (2026-09-28). The regex gates it at any depth, so a copy under
# docs/ or tests/ is safe-by-glob and risk-tier at once, and the hold must
# agree with the regex there.
run_case "risk-gitmodules-docs" 0 risk-tier-hold "docs/.gitmodules"
run_case "risk-gitmodules-tests" 0 risk-tier-hold \
  "tests/fixtures/.gitmodules" "tests/fixtures/config.json"
# The root copy is not safe-by-glob, so claude-author-automerge's regex gates
# it, until a caller's extra_safe_globs sweeps it in. A glob that treats git's
# dotfiles as housekeeping is the plausible shape. For .gitmodules this is the
# live shape: the root copy decides where CI fetches each submodule from.
export EXTRA_GLOBS='(^|/)\.git[^/]*$'
run_case "risk-gitattributes-via-extra-glob" 0 risk-tier-hold ".gitattributes"
run_case "risk-gitmodules-via-extra-glob" 0 risk-tier-hold ".gitmodules"
# Control for the cases above: the same glob still arms a plain .gitignore, so
# the holds come from the .gitattributes and .gitmodules patterns, not from the
# glob.
run_case "extra-glob-arms-gitignore" 1 none ".gitignore"
export EXTRA_GLOBS=""
# An ADR amendment is 100% docs — safe-by-glob — and exactly the diff the
# tier-2 hold must catch (a fleet repo's gap, 2026-08-27).
run_case "risk-adr-amendment" 0 risk-tier-hold "docs/decisions/ADR-0003-cluster-algorithm.md"
# Customer-facing pricing/marketing wording (a fleet pull request, 2026-08-30). Also
# 100% docs, and the case the caller-side risk-paths.yml CANNOT reach: this
# workflow never reads that file, so its `sensitive:` entry does not stop the
# arm. Measured on origin/main before the pattern landed, all four armed.
run_case "risk-pricing-handoff" 0 risk-tier-hold "docs/marketing/pricing-block-handoff.md"
run_case "risk-pricing-schema" 0 risk-tier-hold "docs/marketing-launch/03-seo/schema-json-ld.html"
run_case "risk-pricing-product-page" 0 risk-tier-hold "docs/product-page/index.html"
# Beside the directory, not in it — docs/pricing/** alone would miss it.
run_case "risk-pricing-top-level-file" 0 risk-tier-hold "docs/pricing.md"
# Boundary: a name that merely STARTS with a token is ordinary docs and must
# still auto-merge, or the exception over-blocks.
run_case "safe-marketingnotes" 1 none "docs/marketingnotes.md"
run_case "safe-product-pages-overview" 1 none "docs/product-pages-overview.md"
# gitleaks config and ignore files (2026-09-24). gitleaks reads them from the
# PR's own checkout, so editing one can allowlist a secret leaked in the same
# diff. A root copy is not safe-by-glob, so for the usual shape
# claude-author-automerge's regex is the gate. One reaches the would-arm
# branch in two ways: nested under a safe tree, where `gitleaks --source
# tests/fixtures` would read it (a .gitleaks.json there silently shadows the
# .gitleaks.toml beside it), or through a caller's extra_safe_globs. An
# "ignore files are harmless" glob is the plausible one, and it swallows
# .gitleaksignore along with .gitignore.
run_case "risk-gitleaks-fixture-config" 0 risk-tier-hold "tests/fixtures/.gitleaks.toml"
run_case "risk-gitleaks-fixture-json-shadow" 0 risk-tier-hold "tests/fixtures/.gitleaks.json"
export EXTRA_GLOBS='(^|/)\.[^/]*ignore$'
run_case "risk-gitleaksignore-via-extra-glob" 0 risk-tier-hold "docs/runbook.md" ".gitleaksignore"
# Control for the case above: the same extra glob still arms a plain
# .gitignore, so the hold comes from the gitleaks pattern, not the glob.
run_case "extra-glob-gitignore-still-arms" 1 none "docs/runbook.md" ".gitignore"
export EXTRA_GLOBS=""
# The usual shape, a root .gitleaksignore beside a docs change, never arms
# here. The empty reason shows it defers as not safe-by-glob, not held.
run_case "gitleaks-root-shape-never-arms" 0 none "docs/runbook.md" ".gitleaksignore"

# 2. The bypass label releases the hold — all_safe=1 AND an empty reason.
#    A release that still emitted reason=risk-tier-hold would fire the
#    revoke step on the PR the label just released.
LABELS="auto-merge-approved"
run_case "bypass-releases-hold" 1 none "web/tests/e2e/auth/signup.spec.ts"
# The bypass label FIRST in a ~285 KB label list still releases. The check
# was `printf '%s\n' "$pr_labels" | grep -Fxq` under pipefail: grep -q exits
# at its first match, printf's next write takes EPIPE, and pipefail read the
# label as absent, so the hold stood (fail-closed, but a spurious hold; the
# race first seen in the fleet's private Claude configuration repository). The control reverts the check to the old
# pipe and must keep the hold, or the fixture no longer exercises the race.
LARGE_LABELS="auto-merge-approved
$(awk 'BEGIN { for (i = 1; i <= 15000; i++) printf "filler-label-%05d\n", i }')"
LABELS="$LARGE_LABELS"
run_case "bypass-first-in-large-label-list-releases" 1 none "web/tests/e2e/auth/signup.spec.ts"
# shellcheck disable=SC2016  # the block's own text, matched literally
if SHIPPED='if grep -Fxq "$bypass_label" <<<"$pr_labels"; then' \
   PIPED='if printf '"'%s\n'"' "$pr_labels" | grep -Fxq "$bypass_label"; then' awk '
     (i = index($0, ENVIRON["SHIPPED"])) > 0 {
       $0 = substr($0, 1, i - 1) ENVIRON["PIPED"] substr($0, i + length(ENVIRON["SHIPPED"]))
       n++
     }
     { print }
     END { exit n != 1 }
   ' "$T/classify.sh" > "$T/classify_pipe.sh"; then
  LABELS="$LARGE_LABELS"
  CLASSIFY_SH="$T/classify_pipe.sh" run_case "CONTROL-old-printf-pipe-keeps-the-hold" 0 risk-tier-hold "web/tests/e2e/auth/signup.spec.ts"
else
  echo "FAIL[control]: the block no longer has exactly one here-string bypass-label test"
  failed=1
fi
# ADRs are tier-2, not tier-1: unlike docs/legal below, the label DOES
# release them — a label click on an ADR PR is a human decision on that PR.
LABELS="auto-merge-approved"
run_case "bypass-releases-adr" 1 none "docs/decisions/ADR-0003-cluster-algorithm.md"
# Pricing is tier-2 as well: a price is a commercial decision a human can
# approve with a label click. This case is what pins the TIER — promoting the
# pattern into unsafe_overrides would yield reason=unsafe-override here, and
# the drift guard could not catch it (it only compares the two
# risk_tier_overrides blocks, never the tier a pattern sits in).
LABELS="auto-merge-approved"
run_case "bypass-releases-pricing" 1 none "docs/marketing/pricing-block-handoff.md"
# gitleaks config is tier-2 too, like .env and the workflows: a label click
# on a PR that edits the allowlist is a human deciding on that allowlist.
LABELS="auto-merge-approved"
run_case "bypass-releases-gitleaks" 1 none "tests/fixtures/.gitleaks.toml"
# An unrelated label must NOT release it.
LABELS="dependencies"
run_case "unrelated-label-holds" 0 risk-tier-hold "web/tests/e2e/auth/signup.spec.ts"
# .gitattributes is tier-2 too: a label click on a PR that edits it is a human
# deciding on that edit. Like the pricing case above, this pins the TIER.
LABELS="auto-merge-approved"
run_case "bypass-releases-gitattributes" 1 none "docs/.gitattributes"
# .gitmodules is tier-2 as well, for the same reason. This pins its TIER.
LABELS="auto-merge-approved"
run_case "bypass-releases-gitmodules" 1 none "docs/.gitmodules"

# 2b. Only a PERSON's label releases. The cases above answer that a person
#     applied every label; these serve their own timeline. A GitHub App
#     (the unattended builder) or a workflow token can apply the label too,
#     so neither may release the hold on the PR it wrote.
SPEC="web/tests/e2e/auth/signup.spec.ts"
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}}]'
run_case "bypass-by-person-releases" 1 none "$SPEC"
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]'
run_case "bypass-by-github-app-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"github-actions[bot]","type":"Bot"}}]'
run_case "bypass-by-github-actions-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":null}]'
run_case "bypass-with-no-actor-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE="unreadable"
run_case "bypass-timeline-api-error-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE='<html>upstream gateway error</html>'
run_case "bypass-timeline-garbage-holds" 0 risk-tier-hold "$SPEC"
# Removed and re-added: the newest add decides, not the first.
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"unlabeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]'
run_case "bypass-re-added-by-bot-holds" 0 risk-tier-hold "$SPEC"
# The deciding event on page 2 of the per-page arrays `gh api --paginate`
# prints, both ways round.
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"}}]
[{"event":"unlabeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}},
 {"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]'
run_case "bypass-bot-re-add-on-page-2-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]
[{"event":"unlabeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"}},
 {"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T11:00:00Z","actor":{"login":"topcoder1","type":"User"}}]'
run_case "bypass-person-re-add-on-page-2-releases" 1 none "$SPEC"
# 2c. Codex round 1 (2026-12-08), through safe-paths' copy of the shared
#     definitions. Bound to the head the person saw: a push after the add
#     needs a fresh add, and the push time comes from the head branch's
#     activity log (a commit's own date is set by whoever made it).
LABELS="auto-merge-approved"; PUSHED="2026-12-01T09:30:00Z"
run_case "bypass-older-than-the-head-push-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"; PUSHED="unreadable"
run_case "bypass-push-time-unreadable-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"head_ref_force_pushed","created_at":"2026-12-01T09:10:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":2}]'
run_case "bypass-before-a-force-push-holds" 0 risk-tier-hold "$SPEC"
# Label names are case-insensitive: a bot's re-add under another case.
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"labeled","label":{"name":"Auto-Merge-Approved"},"created_at":"2026-12-01T09:20:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":2}]'
run_case "bypass-bot-re-add-in-another-case-holds" 0 risk-tier-hold "$SPEC"
# A same-second tie ordered by event ids: the person's re-add is last.
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"unlabeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":2},
 {"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T10:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":3}]'
run_case "bypass-same-second-re-add-ordered-by-id-releases" 1 none "$SPEC"
# The timeline read is bounded: past 30 pages of 100 it reads as unreadable.
LABELS="auto-merge-approved"
TIMELINE="$(jq -cn 'range(30) | [range(100) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]')
[{\"event\":\"labeled\",\"label\":{\"name\":\"auto-merge-approved\"},\"created_at\":\"2026-12-01T09:00:00Z\",\"actor\":{\"login\":\"topcoder1\",\"type\":\"User\"},\"id\":1}]"
run_case "bypass-on-page-31-holds" 0 risk-tier-hold "$SPEC"
# A successful reply of the wrong shape is no answer.
LABELS="auto-merge-approved"; TIMELINE="null"
run_case "bypass-timeline-null-holds" 0 risk-tier-hold "$SPEC"
# 2d. Codex round 2 (2026-12-08). Every time read must be a UTC time in
#     GitHub's form, and an empty push time is never "no time, so no check".
LABELS="auto-merge-approved"; PUSHED=""
run_case "bypass-push-time-empty-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"; PUSHED="2026-12-01 08:00:00"
run_case "bypass-push-time-not-utc-holds" 0 risk-tier-hold "$SPEC"
# Only server times count: a commit dated after the person's add (here in
# 2030), but pushed at 08:00, before it, does not make the approval stale.
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"committed","sha":"2222222222222222222222222222222222222222","author":{"date":"2030-01-01T00:00:00Z"},"committer":{"date":"2030-01-01T00:00:00Z"}}]'
run_case "bypass-future-dated-commit-releases" 1 none "$SPEC"
# 2e. Codex round 3 (2026-12-08). A run a labeled event for the bypass label
#     started (a caller may subscribe to `labeled`) checks the timeline
#     against it: one that shows only a person's earlier add, not the bot's
#     add that started the run, is stale. The default timeline is a person's
#     add at 09:00.
LABELS="auto-merge-approved"; TRIGGER="labeled|auto-merge-approved|Bot"
run_case "bypass-trigger-a-bots-add-the-timeline-lacks-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"; TRIGGER="labeled|Auto-Merge-Approved|Bot"
run_case "bypass-trigger-in-another-case-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"; TRIGGER="labeled|auto-merge-approved|User"
run_case "bypass-trigger-the-persons-add-releases" 1 none "$SPEC"
LABELS="auto-merge-approved"; TRIGGER="labeled|documentation|Bot"
run_case "bypass-trigger-another-label-releases" 1 none "$SPEC"

# 2f. Codex round 7 (2026-12-09). A read ends only where GitHub says the
#     list ends: the read stopped at the first page of fewer than 100
#     entries, but a short page can have a page after it (GitHub can drop,
#     after paging, entries the token cannot see), so a bot's newer change
#     there went unread. It now follows the Link header's next page, at most
#     30 pages, and fails closed when page 30 still has a next page, when a
#     page after the first has no Link header, when the header does not
#     parse, or when its next page is not the page after. A page with no next
#     page ends the read, full or not. An empty label name is no name.
PERSON_ADD='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1}]'
BOT_READD='[{"event":"unlabeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:30:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":2},
 {"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:31:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":3}]'
FILLER="$(jq -cn '[range(100) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]')"
LABELS="auto-merge-approved"; PAD=0
TIMELINE="$PERSON_ADD
$BOT_READD"
run_case "bypass-bot-re-add-past-a-short-page-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"; PAD=0
TIMELINE="$PERSON_ADD
[{\"event\":\"commented\",\"created_at\":\"2026-12-01T09:30:00Z\",\"actor\":{\"login\":\"reviewer\",\"type\":\"User\"}}]"
run_case "bypass-short-page-then-a-comment-releases" 1 none "$SPEC"
LABELS="auto-merge-approved"; PAD=0
TIMELINE="$(jq -cn 'range(29) | [range(100) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]')
$PERSON_ADD
$BOT_READD"
run_case "bypass-short-page-30-with-a-next-page-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE="$FILLER
$FILLER
$PERSON_ADD"; LINKS="2="
run_case "bypass-page-2-without-a-link-header-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE="$FILLER
$PERSON_ADD"; LINKS="1=garbage"
run_case "bypass-link-header-that-does-not-parse-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE="$FILLER
$PERSON_ADD"; LINKS='1=<https://api.github.com/repositories/1/issues/1/timeline?per_page=100&page=3>; rel="next"'
run_case "bypass-next-page-that-skips-one-holds" 0 risk-tier-hold "$SPEC"
LABELS="auto-merge-approved"
TIMELINE="$(jq -cn --argjson a "$PERSON_ADD" '[range(99) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}] + $a')"
run_case "bypass-one-full-page-without-a-link-header-releases" 1 none "$SPEC"
LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"topcoder1","type":"User"},"id":1},
 {"event":"unlabeled","label":{"name":""},"created_at":"2026-12-01T09:30:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"},"id":2}]'
run_case "bypass-empty-label-name-holds" 0 risk-tier-hold "$SPEC"

# A bot's label does not keep a standing arm either: the STANDING-ARM CHECK
# still revokes it.
ARMED="armed"; LABELS="auto-merge-approved"
TIMELINE='[{"event":"labeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:00:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}]'
run_case "armed-auth-source-bot-label-standing-arm" 0 standing-arm-risk-tier "src/auth/login.ts"

# 3. Tier 1 is absolute — the label does not release customer-facing legal
#    wording. A label click is not evidence anyone read the clause.
LABELS="auto-merge-approved"
run_case "legal-not-bypassable" 0 unsafe-override "docs/legal/acceptable-use-policy.md"

# 4. The hold is scoped to the would-arm branch. These carry a non-safe file,
#    so this workflow never arms them, and a revoke-triggering reason is
#    earned only through the STANDING-ARM CHECK. Everywhere else reason MUST
#    stay empty, or the revoke step would disarm whatever sibling
#    legitimately armed the PR. End to end, with the revoke itself:
#    selftest/test_safe_paths_standing_arm_revoke.py.
AUTHOR="dependabot[bot]"; ARMED="armed"
run_case "dependabot-workflow-bump-no-reason" 0 none ".github/workflows/ci.yml"
AUTHOR="dependabot[bot]"; ARMED="armed"
run_case "dependabot-workflow-bump-mixed-no-reason" 0 none ".github/workflows/ci.yml" "docs/changelog.md"
run_case "unarmed-workflow-edit-no-reason" 0 none ".github/workflows/ci.yml"
run_case "unarmed-auth-source-no-reason" 0 none "src/auth/login.ts"
ARMED="armed"; LABELS="auto-merge-approved"
run_case "armed-auth-source-bypass-releases" 0 none "src/auth/login.ts"
# The positive half: a human's PR with an arm standing from an earlier
# revision. An unreadable arm state counts as one standing (fail closed).
ARMED="armed"
run_case "armed-auth-source-standing-arm" 0 standing-arm-risk-tier "src/auth/login.ts"
ARMED="armed"
run_case "armed-workflow-edit-standing-arm" 0 standing-arm-risk-tier \
  ".github/workflows/ci.yml" "docs/changelog.md"
ARMED="unreadable"
run_case "unreadable-arm-auth-source-standing-arm" 0 standing-arm-risk-tier "src/auth/login.ts"

# 5. Regression guard: the carve-out still works.
run_case "plain-docs" 1 none "docs/architecture.md"
run_case "plain-tests" 1 none "tests/test_a.py" "tests/test_b.py"
run_case "specs-no-risk-dir" 1 none \
  "web/tests/e2e/kb/knowledge-base.spec.ts" \
  "web/tests/e2e/marketing/landing.spec.ts" \
  "web/tests/e2e/stripe/stripe-integration.spec.ts"

# 6. Rename bypass: relocating an auth spec OUT of auth/ reports only the
#    destination in .filename. The destination is safe-by-glob, so without
#    scanning previous_filename the move would auto-merge.
RENAMED_FROM="web/tests/e2e/auth/signup.spec.ts"
run_case "rename-auth-out" 0 risk-tier-hold "web/tests/e2e/misc/signup2.spec.ts"
# A rename with no risk path on either end stays safe.
RENAMED_FROM="web/tests/e2e/kb/old.spec.ts"
run_case "rename-benign" 1 none "web/tests/e2e/kb/new.spec.ts"

# 6b. Name-gated files under docs/ or tests/ (2026-09-25). Compose files,
#     suffix-style Dockerfiles and CODEOWNERS are gated by name, so a copy in
#     a safe tree is safe-by-glob and risk-tier at once, and only this hold
#     stops the arm. docs/CODEOWNERS matters most: GitHub reads it when a repo
#     has no .github/ or root copy, so a docs-only diff could change who must
#     review every other file.
run_case "risk-codeowners-docs" 0 risk-tier-hold "docs/CODEOWNERS"
run_case "risk-compose-tests" 0 risk-tier-hold "tests/integration/docker-compose.yml"
run_case "risk-compose-v2-docs" 0 risk-tier-hold "docs/examples/compose.yaml"
run_case "risk-dockerfile-suffix-tests" 0 risk-tier-hold "tests/e2e/e2e.Dockerfile"
# Tier 2, not tier 1: the bypass label releases it, like the pricing case.
LABELS="auto-merge-approved"
run_case "bypass-releases-codeowners" 1 none "docs/CODEOWNERS"
# Boundary: a doc that only names the file still auto-merges.
run_case "safe-codeowners-doc" 1 none "docs/codeowners-guide.md"

# 7. DRIFT GUARD. The tier-2 list is a verbatim copy of the sibling gate's
#    `patterns=` block. If they diverge, the two gates disagree about what
#    is risky and this whole fix silently develops holes.
python3 - "$WF" "$SIB" <<'PY' || failed=1
import re, sys
wf, sib = (open(p).read() for p in sys.argv[1:3])
def block(text, name):
    m = re.search(r"^ +%s='(.*?)'\n" % name, text, re.S | re.M)
    if not m:
        sys.exit("FAIL[drift-guard]: could not locate %s=' block" % name)
    # Leading indentation only, as both gates strip it. A trailing space
    # stays part of the regex (`$ ` never matches), so it must count as drift.
    return [l.lstrip() for l in m.group(1).splitlines() if l.strip()]
a, b = block(wf, "risk_tier_overrides"), block(sib, "patterns")
if a != b:
    only_wf = [p for p in a if p not in b]
    only_sib = [p for p in b if p not in a]
    print("FAIL[drift-guard]: tier-2 list has drifted from claude-author-automerge.yml")
    for p in only_wf:
        print("    only in safe-paths-automerge.yml:      %r" % p)
    for p in only_sib:
        print("    only in claude-author-automerge.yml:   %r" % p)
    sys.exit(1)
print("ok[drift-guard] %d patterns identical in both gates" % len(a))
PY

if [ "$failed" -ne 0 ]; then
  echo "FAILED"
  exit 1
fi
echo "All safe-paths risk-tier-hold cases passed."
