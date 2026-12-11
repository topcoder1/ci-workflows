#!/usr/bin/env bash
# Behavioral test for the required-checks audit's REQUIRED CHECKS MISSING class
# (2026-12-01).
#
# validate-required-checks.sh exited 0, "clean", whenever no
# required_status_checks rule applied to the branch. The fleet wrapper files
# exit 0 as clean, and the weekly workflow opens its digest issue only for
# findings and errors. So a fleet repo whose ruleset lost its required-checks
# rule, through a manual edit or an installer bug, read as clean every Monday,
# and a repo left ungated was never flagged.
#
# Now the validator exits 5, with a `==> MISSING` line, when no required check
# applies to the branch and a workflow under .github/workflows calls a
# topcoder1/ci-workflows reusable: the fleet's CI install. It reads each
# workflow as YAML (a job's `uses:`), and a file PyYAML cannot read as a
# workflow, or a run without PyYAML, by its `uses:` lines. Without such a
# workflow, no rule still exits 0. The fleet wrapper files exit 5 as REQUIRED
# CHECKS MISSING, apart from FINDING and ERROR, and exits 4, unless
# scripts/required-checks-missing-allowlist.txt names the repo with a reason.
# An entry for a repo whose required checks are not missing is a STALE
# ALLOWLIST ENTRY, filed the same way, so an entry cannot hide a later loss.
# (Where review_gate is enforce without the pinned check, the MISSING line is
# followed by the review gate's lines, and the fleet files the repo under
# both classes; test_audit_required_checks.sh's section k pins that.)
#
# The validator runs against a PATH-shim `gh` serving a fake GitHub from
# $T/gh/<owner>/<repo>/: rules.json, workflows/<file>, and `fail`, which holds
# "<endpoint after /repos/<owner>/<repo>/> <status>" lines. Failures take gh's
# real shape, as selftest/test_audit_required_checks.sh measured it (gh
# 2.97.0): the JSON error body on STDOUT, `gh: <message> (HTTP <status>)` on
# stderr, rc=1. Every expected value below is hardcoded.
#
# Cases:
#   v0 control: a repo whose required check has a PR producer exits 0
#   v1 no rule applies, and pr-review.yml calls claude-review.yml => exit 5,
#      the MISSING line naming the branch, pr-review.yml named as the caller
#   v2 a ruleset applies, but holds no required_status_checks rule, or one
#      that lists no check => exit 5
#   v3 no rule and no caller => exit 0: a comment, another owner, a repo whose
#      name only starts with ci-workflows, a local reusable, an action from
#      ci-workflows, the text of a run step and a `uses:` line inside a run
#      script are not callers
#   v4 no rule and no .github/workflows (root listing readable) => exit 0
#   v5 no rule and the workflows cannot be read => exit 3, never 0 or 5; so
#      is a root listing that answers no listing, after a 404 on the
#      workflows directory
#   v6 callers in every form GitHub runs: double- and single-quoted, any
#      letter case in owner/repo, pinned to a SHA, a .yaml file, a dotfile, a
#      flow mapping, a quoted key, a folded value
#   v7 a caller scan that cannot run (python3 fails) => exit 4, never "no
#      caller" and exit 0
#   v8 the line fallback: without PyYAML the line-form callers still count,
#      and finding none exits 2 (PyYAML missing), never 0: a call no `uses:`
#      line shows could be there; with PyYAML, a file that does not parse,
#      or is no mapping, still counts by its lines, a commented-out call
#      does not, a file that does not parse and shows no caller exits 4
#      (nothing rules one out), never 0, and a file of blank lines scans in
#      linear time
#   v9 values YAML 1.1 types and GitHub's YAML does not: a date PyYAML's
#      safe loader rejects (`name: 2026-02-30`) beside a flow-mapping
#      caller still counts, and `!!int <text>` is never printed, neither by
#      the scan nor by the required-context check (the digest is public),
#      which skips that file and still credits another's producer
#   v10 the scan reads the audited branch's workflows: --branch release
#      with the caller only on release exits 5, with it only on the default
#      branch exits 0
#   w1 through the fleet wrapper: exit 4, its own heading and count, and the
#      workflow's digest step opens the issue
#   w2 an allowlisted repo => exit 0, named with its reason under the
#      all-clean line, and no issue; the digest names the allowlist it read
#   w3 an allowlist entry for a repo with required checks, or with no caller,
#      is STALE => exit 4 and the issue, and the summary names it; an entry
#      for a repo outside the run is not; an allowlisted repo with a finding
#      has required checks too, so its entry is stale as well
#   w4 a malformed or missing allowlist, or a value flag given no value =>
#      exit 2 before any repo is audited
#   w5 the shipped allowlist parses
#   w6 against stub validators: exit 5 without the MISSING line is an ERROR;
#      exit 3 outranks 4, and 4 outranks 1; the allowlist hides no finding
#      and no error, and matches a repo named in any letter case
#
# Run from the repo root:
#   bash selftest/test_audit_required_checks_missing.sh
set -euo pipefail

VALIDATOR="$PWD/scripts/validate-required-checks.sh"
FLEET="$PWD/scripts/audit-required-checks-fleet.sh"
WORKFLOW=.github/workflows/audit-required-checks.yml
failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

pass() { echo "✓ $1"; }
fail() {
  echo "✗ $1"
  failed=1
}
has() { grep -qF -- "$2" "$1"; } # file, literal
# Failure diagnostics. Never fatal: under set -e a dump with nothing to show
# would end the run and hide every check after it.
show() { cat -- "$@" 2>/dev/null || true; }

# ---------------------------------------------------------------------------
# The shim: one fake repo per directory. rules.json is the rules answer, with
# or without --paginate (one page), for any branch; workflows/ is
# .github/workflows, absent when the repo has none; root.json, when present,
# replaces the root listing; `fail` scripts a failure per endpoint ("<rest>
# <status>", <rest> being the endpoint after /repos/<owner>/<repo>/, query
# included). Those contents are the default branch's (`main`); another ref's
# are under refs/<ref>/, and a contents request for a ref with no fixture is
# refused (exit 96), as a request with no ref reads the default branch.
# /repos/<owner>/<repo> answers its default branch. Every call is logged, and
# a `sleep` shim logs each wait and returns at once.
# ---------------------------------------------------------------------------
mkdir -p "$T/bin" "$T/gh"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$GH_FAKE/calls.log"
if [ "${1:-}" != api ]; then
  echo "shim: unexpected gh $*" >&2
  exit 98
fi
ep="${2#/}"
ep="${ep#repos/}"
owner="${ep%%/*}"
ep="${ep#*/}"
repo="${ep%%/*}"
case "$ep" in
  */*) rest="${ep#*/}" ;;
  *) rest="" ;; # /repos/<owner>/<repo> itself
esac
dir="$GH_FAKE/$owner/$repo"
fail_with() { # status -> gh's stdout and stderr for that failure, rc=1
  case "$1" in
    403)
      echo '{"message":"Resource not accessible by personal access token","documentation_url":"https://docs.github.com/rest/repos/contents#get-repository-content","status":"403"}'
      echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2 ;;
    404)
      echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest/repos/contents#get-repository-content","status":"404"}'
      echo "gh: Not Found (HTTP 404)" >&2 ;;
    *)
      echo "shim: no failure shape for $1" >&2
      exit 99 ;;
  esac
  exit 1
}
if [ -f "$dir/fail" ]; then
  while read -r f_rest f_status; do
    if [ "${rest:-.}" = "$f_rest" ]; then fail_with "$f_status"; fi
  done < "$dir/fail"
fi
[ -d "$dir" ] || fail_with 404
decode() { printf '%b' "${1//%/\\x}"; }
path=$(decode "${rest%%\?*}")
ref=""
case "$rest" in
  *\?ref=*) ref=$(decode "${rest#*\?ref=}") ;;
esac
# A tree read names its commit in the path: git/trees/<sha>:<dir>.
case "$path" in
  git/trees/*) ref="${path#git/trees/}"; ref="${ref%%:*}" ;;
esac
# A fake commit sha per ref name, and its reverse (a request whose ref is such a
# sha reads that ref's fixtures).
sha_of() { printf 'commit:%s' "$1" | shasum | cut -c1-40; }
if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
  want="$ref"
  ref="?"
  for cand in main $(cd "$dir/refs" 2> /dev/null && ls -A); do
    if [ "$(sha_of "$cand")" = "$want" ]; then ref="$cand"; fi
  done
  if [ "$ref" = "?" ]; then
    echo "shim: no commit $want in $owner/$repo" >&2
    exit 96
  fi
fi
cdir="$dir"
case "$path" in
  contents | contents/* | git/trees/*)
    if [ -n "$ref" ] && [ "$ref" != main ]; then
      if [ ! -d "$dir/refs/$ref" ]; then
        echo "shim: no contents fixture for ref $ref in $owner/$repo" >&2
        exit 96
      fi
      cdir="$dir/refs/$ref"
    fi ;;
esac
case "$path" in
  "")
    jq -n --arg o "$owner" --arg r "$repo" '{name: $r, full_name: ($o + "/" + $r), default_branch: "main"}' ;;
  rules/branches/*)
    cat "$dir/rules.json" ;;
  git/trees/*)
    [ -d "$cdir/workflows" ] || fail_with 404
    (cd "$cdir/workflows" && ls -A | while IFS= read -r f; do
      printf '%s\t%s\n' "$f" "$(git hash-object -- "$f")"
    done) | jq -R 'split("\t") | {path: .[0], mode: "100644", type: "blob", sha: .[1]}' | jq -s '{sha: "tree", tree: ., truncated: false}' ;;
  actions/workflows/*)
    jq -n '{id: 1, state: "active"}' ;;
  commits/*)
    jq -n --arg s "$(sha_of "${path#commits/}")" '{sha: $s}' ;;
  contents)
    if [ -f "$cdir/root.json" ]; then
      cat "$cdir/root.json"
    else
      echo '[{"name":"README.md","type":"file"}]'
    fi ;;
  contents/.github/risk-paths.yml)
    [ -f "$cdir/risk-paths.yml" ] || fail_with 404
    jq -n --arg c "$(base64 < "$cdir/risk-paths.yml")" --argjson s "$(wc -c < "$cdir/risk-paths.yml" | tr -d ' ')" \
      '{type: "file", name: "risk-paths.yml", size: $s, encoding: "base64", content: $c}' ;;
  contents/.github/workflows)
    [ -d "$cdir/workflows" ] || fail_with 404
    (cd "$cdir/workflows" && ls -A) | jq -R . | jq -s 'map({name: ., type: "file"})' ;;
  contents/.github/workflows/*)
    f="$cdir/workflows/${path#contents/.github/workflows/}"
    [ -f "$f" ] || fail_with 404
    jq -n --arg n "${f##*/}" --arg c "$(base64 < "$f")" --arg s "$(git hash-object -- "$f")" --argjson z "$(wc -c < "$f" | tr -d ' ')" \
      '{type: "file", name: $n, sha: $s, size: $z, encoding: "base64", content: $c}' ;;
  *)
    echo "shim: unexpected endpoint $2" >&2
    exit 97 ;;
esac
STUB
chmod +x "$T/bin/gh"
cat > "$T/bin/sleep" <<'STUB'
#!/usr/bin/env bash
if [ -n "${GH_FAKE:-}" ]; then printf '%s\n' "$*" >> "$GH_FAKE/sleep.log"; fi
exit 0
STUB
chmod +x "$T/bin/sleep"

# ---------------------------------------------------------------------------
# Workflow fixtures.
# ---------------------------------------------------------------------------
SHA_MAIN=$(printf 'commit:%s' main | shasum | cut -c1-40)
SHA_RELEASE=$(printf 'commit:%s' release | shasum | cut -c1-40)
mkdir -p "$T/wf"
# The fleet's CI install: the caller install-pr-review.sh drops in.
cat > "$T/wf/pr-review.yml" <<'YML'
name: PR Review
on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review]
permissions:
  contents: read
  pull-requests: write
  id-token: write
jobs:
  review:
    uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main
    secrets:
      ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
YML
# A repo's own CI, calling nothing.
cat > "$T/wf/ci.yml" <<'YML'
name: CI
on:
  pull_request:
  push:
    branches: [main]
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
YML
# Look-alikes, none of which calls a topcoder1/ci-workflows reusable.
cat > "$T/wf/not-callers.yml" <<'YML'
name: Not callers
on:
  pull_request:
jobs:
  # review:
  #   uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main
  other-owner:
    uses: nottopcoder1/ci-workflows/.github/workflows/lint.yml@main
  other-repo:
    uses: topcoder1/ci-workflows-fork/.github/workflows/lint.yml@main
  local:
    uses: ./.github/workflows/local.yml
  steps:
    runs-on: ubuntu-latest
    steps:
      - uses: topcoder1/ci-workflows/.github/actions/setup@main
      - run: 'echo "uses: topcoder1/ci-workflows/.github/workflows/lint.yml@main"'
  script:
    runs-on: ubuntu-latest
    steps:
      - run: |
          cat > caller.yml <<'EOF'
          jobs:
            lint:
              uses: topcoder1/ci-workflows/.github/workflows/lint.yml@main
          EOF
YML
# Callers in each form GitHub runs.
cat > "$T/wf/quoted-dq.yml" <<'YML'
name: Lint
on: [pull_request]
jobs:
  lint:
    uses: "topcoder1/ci-workflows/.github/workflows/lint.yml@main"
YML
cat > "$T/wf/quoted-sq.yml" <<'YML'
name: Classify
on: [pull_request]
jobs:
  classify:
    uses: 'topcoder1/ci-workflows/.github/workflows/pr-classify.yml@main'
YML
cat > "$T/wf/mixed-case.yml" <<'YML'
name: Tests
on: [pull_request]
jobs:
  tests:
    uses:   TopCoder1/CI-Workflows/.github/workflows/tests-runner.yml@main
YML
cat > "$T/wf/pinned.yaml" <<'YML'
name: Coverage
on: [pull_request]
jobs:
  coverage:
    uses: topcoder1/ci-workflows/.github/workflows/coverage-floor.yml@3f2a1b4c5d6e7f8091a2b3c4d5e6f708192a3b4c
YML
cat > "$T/wf/.hidden.yml" <<'YML'
name: Regression convention
on: [pull_request]
jobs:
  convention:
    uses: topcoder1/ci-workflows/.github/workflows/regression-convention.yml@main
YML
# Valid YAML whose call no `uses:` line shows.
cat > "$T/wf/flow.yml" <<'YML'
name: Flow
on: [pull_request]
jobs: {lint: {uses: topcoder1/ci-workflows/.github/workflows/lint.yml@main}}
YML
cat > "$T/wf/quoted-key.yml" <<'YML'
name: Quoted key
on: [pull_request]
jobs:
  review:
    "uses": topcoder1/ci-workflows/.github/workflows/claude-review.yml@main
YML
cat > "$T/wf/folded.yml" <<'YML'
name: Folded
on: [pull_request]
jobs:
  classify:
    uses: >-
      topcoder1/ci-workflows/.github/workflows/pr-classify.yml@main
YML
# Not YAML at all (a tab indents a mapping), with a caller line.
printf 'name: Broken\non: [pull_request]\njobs:\n\treview:\n    uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main\n' \
  > "$T/wf/broken.yml"

rules_json() { # required contexts... -> a rules answer in the API's shape
  local ctx="" c
  for c in "$@"; do ctx="$ctx${ctx:+,}{\"context\":\"$c\"}"; done
  printf '[{"type":"deletion","ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1},{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"do_not_enforce_on_create":false,"required_status_checks":[%s]},"ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1}]\n' "$ctx"
}
# main-protection (ci-install) with its required_status_checks rule removed.
NO_CHECKS_RULESET='[{"type":"deletion","ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1},{"type":"non_fast_forward","ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1},{"type":"pull_request","parameters":{"required_approving_review_count":0,"dismiss_stale_reviews_on_push":false,"require_code_owner_review":false,"require_last_push_approval":false,"required_review_thread_resolution":false},"ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1}]'
fake_repo() { # owner/repo, rules answer, workflow fixtures...
  local d="$T/gh/$1" w
  mkdir -p "$d/workflows"
  printf '%s\n' "$2" > "$d/rules.json"
  shift 2
  for w in "$@"; do cp "$T/wf/$w" "$d/workflows/"; done
}

# The central repo every validation of a required context also reads. Like
# the real one, it calls its own reusables: a scan that read it would find a
# caller in every repo.
fake_repo topcoder1/ci-workflows '[]' pr-review.yml
fake_repo topcoder1/gated "$(rules_json "review / Claude Review")" pr-review.yml
fake_repo topcoder1/missing '[]' pr-review.yml ci.yml
fake_repo topcoder1/rulesetonly "$NO_CHECKS_RULESET" pr-review.yml
fake_repo topcoder1/emptylist "$(rules_json)" pr-review.yml
fake_repo topcoder1/plainci '[]' ci.yml not-callers.yml
fake_repo topcoder1/noworkflows '[]'
rmdir "$T/gh/topcoder1/noworkflows/workflows"
fake_repo topcoder1/nolisting '[]' pr-review.yml
echo "contents/.github/workflows?ref=$SHA_MAIN 403" > "$T/gh/topcoder1/nolisting/fail"
fake_repo topcoder1/nofile '[]' ci.yml pr-review.yml
echo "contents/.github/workflows/pr-review.yml?ref=$SHA_MAIN 404" > "$T/gh/topcoder1/nofile/fail"
fake_repo topcoder1/nocontents '[]'
rmdir "$T/gh/topcoder1/nocontents/workflows"
echo "contents?ref=$SHA_MAIN 404" > "$T/gh/topcoder1/nocontents/fail"
fake_repo topcoder1/variants '[]' ci.yml not-callers.yml quoted-dq.yml quoted-sq.yml \
  mixed-case.yml pinned.yaml .hidden.yml flow.yml quoted-key.yml folded.yml
fake_repo topcoder1/brokenyaml '[]' ci.yml broken.yml
# Only a commented-out call (v8): in YAML, and in a file that does not parse.
fake_repo topcoder1/commentonly '[]' ci.yml
printf 'name: Review\non: [pull_request]\njobs:\n  # review:\n  #   uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n' \
  > "$T/gh/topcoder1/commentonly/workflows/review.yml"
fake_repo topcoder1/brokencomment '[]' ci.yml
printf 'name: Broken\non: [pull_request]\njobs:\n\treview:\n    # uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main\n' \
  > "$T/gh/topcoder1/brokencomment/workflows/broken.yml"
# 50,000 blank lines, which PyYAML reads as no document, so the line scan
# reads them (v8); pr-review.yml is the repo's caller.
fake_repo topcoder1/blanklines '[]' pr-review.yml
awk 'BEGIN { for (i = 0; i < 50000; i++) print "" }' > "$T/gh/topcoder1/blanklines/workflows/blank.yml"
# A value PyYAML cannot construct, holding a canary (v9): with no rule, and
# beside a required context's producer.
printf 'name: Scalar\non: [pull_request]\nenv:\n  RETRIES: !!int PRIVATE-BODY-CANARY-scalar\njobs:\n  review:\n    uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main\n' \
  > "$T/wf/scalar.yml"
fake_repo topcoder1/badscalar '[]' ci.yml scalar.yml
fake_repo topcoder1/badscalarctx "$(rules_json test)" ci.yml scalar.yml
# A string to GitHub's YAML, a bad date to YAML 1.1 (v9), beside a caller no
# `uses:` line shows.
printf 'name: 2026-02-30\non: [pull_request]\njobs: {lint: {uses: topcoder1/ci-workflows/.github/workflows/lint.yml@main}}\n' \
  > "$T/wf/baddate.yml"
fake_repo topcoder1/baddate '[]' ci.yml baddate.yml
# YAML, but a list rather than a workflow's mapping, with a caller line.
printf -- '- uses: topcoder1/ci-workflows/.github/workflows/lint.yml@main\n' \
  > "$T/gh/topcoder1/brokenyaml/workflows/list.yml"
# No .github/workflows, and a root listing that proves nothing: each canary
# must stay out of the output, which reaches a public issue.
for r in oddroot emptyroot blankroot; do
  fake_repo "topcoder1/$r" '[]'
  rmdir "$T/gh/topcoder1/$r/workflows"
done
echo '{"message":"PRIVATE-BODY-CANARY-root"}' > "$T/gh/topcoder1/oddroot/root.json"
echo '[]' > "$T/gh/topcoder1/emptyroot/root.json"
: > "$T/gh/topcoder1/blankroot/root.json"

run_validator() { # repo [flags...] -> $VRC, $T/v.out, $T/v.err
  VRC=0
  PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" "$@" \
    > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
}
callers_line() { # the validator's list of caller workflows, from $T/v.out
  sed -n 's/^  workflows that call a topcoder1\/ci-workflows reusable: //p' "$T/v.out"
}
lists() { # list ("a, b, c"), name -> whether the name is one of its items
  [[ ", $1, " == *", $2, "* ]]
}

# ---------------------------------------------------------------------------
# v. The validator.
# ---------------------------------------------------------------------------
run_validator topcoder1/gated
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  review / Claude Review" &&
  has "$T/v.out" "==> OK: every required context has a pull_request-triggered producer." &&
  ! has "$T/v.out" "==> MISSING"; then
  pass "v0: a CI repo whose required check has a PR producer exits 0"
else
  fail "v0: the gated control repo should exit 0 with a ✓ (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

run_validator topcoder1/missing
if [[ $VRC -eq 5 ]] && has "$T/v.out" "no required_status_checks rule on main" &&
  [[ "$(grep '^==> ' "$T/v.out" | tail -n 1)" == "==> MISSING: this repo runs the fleet's CI, but no required status check applies to main." ]] &&
  [[ "$(callers_line)" == "pr-review.yml" ]] && [[ ! -s "$T/v.err" ]]; then
  pass "v1: no rule on main and a fleet caller exits 5, MISSING, naming pr-review.yml alone"
else
  fail "v1: no rule plus pr-review.yml should exit 5 with the MISSING verdict (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err"
fi

for r in rulesetonly emptylist; do
  run_validator "topcoder1/$r"
  if [[ $VRC -eq 5 ]] && has "$T/v.out" "==> MISSING: this repo runs the fleet's CI, but no required status check applies to main." &&
    [[ "$(callers_line)" == "pr-review.yml" ]] && [[ ! -s "$T/v.err" ]]; then
    pass "v2: a ruleset that requires no check ($r) exits 5, MISSING"
  else
    fail "v2: $r should exit 5 with the MISSING verdict (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

: > "$T/gh/calls.log"
run_validator topcoder1/plainci
if [[ $VRC -eq 0 ]] && has "$T/v.out" "no required_status_checks rule on main" &&
  has "$T/v.out" "no workflow calls a topcoder1/ci-workflows reusable" &&
  ! has "$T/v.out" "==> MISSING" && [[ -z "$(callers_line)" ]] && [[ ! -s "$T/v.err" ]] &&
  has "$T/gh/calls.log" "api /repos/topcoder1/plainci/contents/.github/workflows/not-callers.yml"; then
  pass "v3: no rule and no caller exits 0, having read the look-alikes (a comment, another owner or repo, a local reusable, an action, a run step, a uses: line in a run script)"
else
  fail "v3: plainci should exit 0 with no caller found (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err" "$T/gh/calls.log"
fi

run_validator topcoder1/noworkflows
if [[ $VRC -eq 0 ]] && has "$T/v.out" "topcoder1/noworkflows has no .github/workflows directory" &&
  ! has "$T/v.out" "==> MISSING" && [[ ! -s "$T/v.err" ]]; then
  pass "v4: no rule and no .github/workflows (root readable) exits 0"
else
  fail "v4: noworkflows should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# The workflows cannot be read: whether the repo runs the fleet's CI is
# unknown, so it is an API error, never clean and never MISSING.
api_error_only() { ! grep -qE '✗|✓|==> (FAIL|OK|MISSING)|internal error|does not run the fleet' "$T/v.out" "$T/v.err"; }
run_validator topcoder1/nolisting
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/nolisting/contents/.github/workflows?ref=$SHA_MAIN failed (HTTP 403)" &&
  api_error_only; then
  pass "v5: no rule and a 403 listing the workflows exits 3"
else
  fail "v5: nolisting should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
run_validator topcoder1/nofile
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/nofile/contents/.github/workflows/pr-review.yml?ref=$SHA_MAIN failed (HTTP 404)" &&
  api_error_only; then
  pass "v5: no rule and a 404 reading the caller itself exits 3"
else
  fail "v5: nofile should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
run_validator topcoder1/nocontents
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/nocontents/contents?ref=$SHA_MAIN failed (HTTP 404)" &&
  api_error_only; then
  pass "v5: no rule, a 404 listing and an unreadable root exits 3"
else
  fail "v5: nocontents should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A 404 on .github/workflows counts as "no directory" only once the root
# listing proves the token reads this repo: `{}`, `[]` or an empty answer
# proves nothing, and read as proof it would pass the repo as clean.
for r in oddroot emptyroot blankroot; do
  run_validator "topcoder1/$r"
  if [[ $VRC -eq 3 ]] &&
    has "$T/v.err" "API error: GET /repos/topcoder1/$r/contents?ref=$SHA_MAIN did not answer a directory listing" &&
    api_error_only && ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err"; then
    pass "v5: no rule, a 404 listing and a root answer that is no listing ($r) exits 3"
  else
    fail "v5: $r should exit 3 without echoing the answer (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# The YAML forms need PyYAML in the python3 the validator runs; CI's uv
# environment has it.
if ! PATH="$T/bin:$PATH" python3 -c 'import yaml' 2> /dev/null; then
  fail "v6: python3 has no PyYAML: run this file through 'uv run pytest'"
fi
run_validator topcoder1/variants
line=$(callers_line)
ok=yes
for name in quoted-dq.yml quoted-sq.yml mixed-case.yml pinned.yaml .hidden.yml \
  flow.yml quoted-key.yml folded.yml; do
  lists "$line" "$name" || ok=no
done
for name in ci.yml not-callers.yml; do
  if lists "$line" "$name"; then ok=no; fi
done
if [[ $VRC -eq 5 && $ok == yes ]] && has "$T/v.out" "==> MISSING" && [[ ! -s "$T/v.err" ]]; then
  pass "v6: quoted, mixed-case, SHA-pinned, .yaml, dotfile, flow, quoted-key and folded callers all count; look-alikes do not"
else
  fail "v6: expected exit 5 and exactly the eight callers, got $VRC and '$line'"
  show "$T/v.out" "$T/v.err"
fi

# A python3 that fails: the scan cannot run.
mkdir -p "$T/badpython"
printf '#!/bin/sh\necho "python3: crashed" >&2\nexit 1\n' > "$T/badpython/python3"
chmod +x "$T/badpython/python3"
VRC=0
PATH="$T/badpython:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/missing \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: the caller scan failed (exit 1)" &&
  ! grep -qE '==> MISSING|does not run the fleet' "$T/v.out"; then
  pass "v7: a caller scan whose python3 fails exits 4, not 'no caller'"
else
  fail "v7: a failing caller scan should exit 4 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# v8. Without PyYAML (a yaml module that refuses to import, first on
# PYTHONPATH), the scan reads `uses:` lines. flow.yml, which no line shows,
# must then go unseen: proof the fallback ran.
mkdir -p "$T/noyaml"
echo 'raise ImportError("PyYAML hidden by the selftest")' > "$T/noyaml/yaml.py"
VRC=0
PYTHONPATH="$T/noyaml" PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/variants \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
line=$(callers_line)
ok=yes
for name in quoted-dq.yml quoted-sq.yml mixed-case.yml pinned.yaml .hidden.yml; do
  lists "$line" "$name" || ok=no
done
if [[ $VRC -eq 5 && $ok == yes ]] && ! lists "$line" flow.yml && [[ ! -s "$T/v.err" ]]; then
  pass "v8: without PyYAML, the five callers written as uses: lines still count"
else
  fail "v8: without PyYAML, expected exit 5 and the five line-form callers, got $VRC and '$line'"
  show "$T/v.out" "$T/v.err"
fi
# Without PyYAML, no caller in the lines proves nothing: a flow mapping
# would be missed, so it is a missing tool (exit 2), never clean.
VRC=0
PYTHONPATH="$T/noyaml" PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/commentonly \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 2 ]] && has "$T/v.err" "PyYAML is not installed" &&
  ! grep -qE '==> (MISSING|OK)|does not run the fleet' "$T/v.out"; then
  pass "v8: without PyYAML, a repo with no caller in its uses: lines exits 2, not 0"
else
  fail "v8: without PyYAML, commentonly should exit 2 naming PyYAML (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A file PyYAML cannot read, and one that is no mapping, count by their lines.
run_validator topcoder1/brokenyaml
if [[ $VRC -eq 5 && "$(callers_line)" == "broken.yml, list.yml" ]] && [[ ! -s "$T/v.err" ]]; then
  pass "v8: a workflow that does not parse, or is no mapping, still counts by its uses: line"
else
  fail "v8: brokenyaml should exit 5 naming broken.yml and list.yml (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err"
fi
# Its lines show only a commented-out call, which does not count; and since
# it does not parse, nothing rules out a call no line shows: exit 4, never 0.
run_validator topcoder1/brokencomment
if [[ $VRC -eq 4 ]] && has "$T/v.err" "PyYAML cannot read broken.yml" &&
  ! grep -qE '==> (MISSING|OK)|does not run the fleet' "$T/v.out" && [[ -z "$(callers_line)" ]]; then
  pass "v8: a file that does not parse, showing only a commented-out call, exits 4, not 0"
else
  fail "v8: brokencomment should exit 4 naming broken.yml (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err"
fi
# The line scan once matched `^\s*` across lines: quadratic in a run of
# blank lines (Codex measured 0.5 s for 8,000 lines; about 20 s for these
# 50,000). Timed alone, the validator's own scan script run on that file, so
# the shimmed API calls and start-up a loaded runner slows are not counted.
run_validator topcoder1/blanklines
if [[ $VRC -eq 5 && "$(callers_line)" == "pr-review.yml" ]] && [[ ! -s "$T/v.err" ]]; then
  pass "v8: a repo with a file of 50,000 blank lines is still MISSING through its caller"
else
  fail "v8: blanklines should exit 5 naming pr-review.yml (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err"
fi
awk '/^  cat > "\$TMP\/callers\.py" <<.PY.$/ { f = 1; next } /^PY$/ { f = 0 } f' "$VALIDATOR" > "$T/callers.py"
if ! grep -q "def calls" "$T/callers.py"; then
  fail "v8: could not extract the validator's caller scan"
else
  mkdir -p "$T/blankscan"
  # The scan reads files the validator cached under names of its own.
  cp "$T/gh/topcoder1/blanklines/workflows/blank.yml" "$T/blankscan/f1.yml"
  printf '{"f1.yml":"blank.yml"}\n' > "$T/blankscan/.names.json"
  SRC=0
  started=$(date +%s)
  python3 "$T/callers.py" "$T/blankscan" > "$T/scan.out" 2> "$T/scan.err" || SRC=$?
  took=$(($(date +%s) - started))
  if [[ $SRC -eq 0 && $took -le 5 ]] && [[ ! -s "$T/scan.err" ]]; then
    pass "v8: the scan reads 50,000 blank lines in ${took}s (at most 5)"
  else
    fail "v8: the scan of 50,000 blank lines should exit 0 within 5 s (got $SRC in ${took}s)"
    show "$T/scan.err"
  fi
fi

# v9. YAML 1.1 types values GitHub's YAML reads as strings: PyYAML's safe
# loader rejects the date, and `!!int PRIVATE-...` raises ValueError whose
# message quotes the value. Neither may cost the caller or print the value.
run_validator topcoder1/baddate
if [[ $VRC -eq 5 && "$(callers_line)" == "baddate.yml" ]] && [[ ! -s "$T/v.err" ]]; then
  pass "v9: a date YAML 1.1 rejects, beside a flow-mapping caller, still counts"
else
  fail "v9: baddate should exit 5 naming baddate.yml (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err"
fi
run_validator topcoder1/badscalar
if [[ $VRC -eq 5 && "$(callers_line)" == "scalar.yml" ]] && [[ ! -s "$T/v.err" ]] &&
  ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err"; then
  pass "v9: a value with an explicit !!int tag still counts its caller, printing none of it"
else
  fail "v9: badscalar should exit 5 naming scalar.yml, with no canary (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The required-context check skips such a file, which costs nothing but its
# own jobs (it crashed the whole audit, exit 4, until 2026-12-10): ci.yml
# still produces `test`.
run_validator topcoder1/badscalarctx
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && ! grep -q "Traceback" "$T/v.err" &&
  ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err"; then
  pass "v9: the required-context check skips such a file and prints none of its value (exit 0)"
else
  fail "v9: badscalarctx should exit 0 through ci.yml, printing no canary (got $VRC)"
  grep -n "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err" || true
  show "$T/v.out" "$T/v.err"
fi

# v10. The MISSING scan reads the audited branch's workflows (2026-12-10):
# they were read at the default branch whatever --branch named. No rule
# applies to release in either repo; only one branch has the caller.
fake_repo topcoder1/caller-on-release '[]' ci.yml
mkdir -p "$T/gh/topcoder1/caller-on-release/refs/release/workflows"
cp "$T/wf/pr-review.yml" "$T/gh/topcoder1/caller-on-release/refs/release/workflows/"
fake_repo topcoder1/caller-on-main '[]' pr-review.yml
mkdir -p "$T/gh/topcoder1/caller-on-main/refs/release/workflows"
cp "$T/wf/ci.yml" "$T/gh/topcoder1/caller-on-main/refs/release/workflows/"
: > "$T/gh/calls.log"
run_validator topcoder1/caller-on-release --branch release
if [[ $VRC -eq 5 && "$(callers_line)" == "pr-review.yml" ]] &&
  has "$T/v.out" "==> MISSING: this repo runs the fleet's CI, but no required status check applies to release." &&
  grep -qxF "api /repos/topcoder1/caller-on-release/contents/.github/workflows?ref=$SHA_RELEASE" "$T/gh/calls.log"; then
  pass "v10: --branch release with the caller only on release exits 5, read at ?ref=$SHA_RELEASE"
else
  fail "v10: caller-on-release should exit 5 naming pr-review.yml (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err"
fi
run_validator topcoder1/caller-on-main --branch release
if [[ $VRC -eq 0 ]] && has "$T/v.out" "no workflow calls a topcoder1/ci-workflows reusable"; then
  pass "v10: --branch release with the caller only on the default branch exits 0"
else
  fail "v10: caller-on-main should exit 0 for release (got $VRC, callers '$(callers_line)')"
  show "$T/v.out" "$T/v.err"
fi

# ---------------------------------------------------------------------------
# w. The fleet wrapper, then the workflow's digest step on its output.
# ---------------------------------------------------------------------------
mkdir -p "$T/vbin"
ln -s "$VALIDATOR" "$T/vbin/validate-required-checks.sh"
printf '# no entries\n' > "$T/allow-none.txt"
run_fleet() { # repos, allowlist -> $FRC, $T/digest.md, $T/f.err
  FRC=0
  PATH="$T/vbin:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$FLEET" --repos "$1" --allowlist "$2" \
    --out "$T/digest.md" > /dev/null 2> "$T/f.err" < /dev/null || FRC=$?
}

extract_run() { # workflow, step name -> that step's run block
  awk -v name="      - name: $2" '
    $0 == name { in_step = 1; next }
    in_step && /^      - name: / { exit }
    in_step && /^        run: \|/ { in_run = 1; next }
    in_run {
      if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print }
      else { exit }
    }
  ' "$1"
}
extract_run "$WORKFLOW" "Combine per-org digests + decide whether to open issue" > "$T/combine.sh"
needs_issue() { # topcoder1 digest, whois-api-llc digest -> the step's verdict
  local d="$T/combine-run"
  rm -rf "$d" && mkdir -p "$d"
  cp "$1" "$d/per-org-digest-topcoder1.md"
  cp "$2" "$d/per-org-digest-whois-api-llc.md"
  (cd "$d" && GITHUB_OUTPUT="$d/out" bash "$T/combine.sh" > /dev/null)
  sed -n 's/^needs_issue=//p' "$d/out"
}
if ! grep -q "needs_issue" "$T/combine.sh"; then
  fail "w: could not extract the workflow's digest step"
fi

run_fleet "topcoder1/gated" "$T/allow-none.txt"
# Not fatal: a run that wrote no digest fails this control, below.
cp "$T/digest.md" "$T/clean.md" 2> /dev/null || : > "$T/clean.md"
if [[ $FRC -eq 0 && "$(cat "$T/clean.md")" == "All 1 repos clean. Last run: "* ]] &&
  [[ $(wc -l < "$T/clean.md") -eq 1 && "$(needs_issue "$T/clean.md" "$T/clean.md")" == no ]]; then
  pass "w: control: a gated CI repo is clean, exit 0, one line, no issue"
else
  fail "w: the gated repo alone should be all clean (got $FRC)"
  show "$T/clean.md" "$T/f.err"
fi

run_fleet "topcoder1/gated topcoder1/missing" "$T/allow-none.txt"
if [[ $FRC -eq 4 ]] &&
  has "$T/digest.md" "Fleet: 2 repos audited (1 clean, 0 with findings, 1 with required checks missing, 0 could not be audited)" &&
  has "$T/digest.md" "### topcoder1/missing — REQUIRED CHECKS MISSING: it runs the fleet's CI, but no required status check applies" &&
  has "$T/digest.md" "==> MISSING: this repo runs the fleet's CI, but no required status check applies to main." &&
  ! has "$T/digest.md" "### topcoder1/gated" && ! has "$T/digest.md" "FINDING" && ! has "$T/digest.md" "ERROR" &&
  has "$T/f.err" "audit-required-checks-fleet: REQUIRED CHECKS MISSING in 1 repo(s), which run the fleet's CI with no required status check: topcoder1/missing" &&
  [[ "$(needs_issue "$T/digest.md" "$T/clean.md")" == yes ]]; then
  pass "w1: the wrapper files exit 5 as REQUIRED CHECKS MISSING, exits 4, and the digest step opens the issue"
else
  fail "w1: missing should be its own class, exit 4, opening the issue (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi

cat > "$T/allow-missing.txt" <<'TXT'
# A comment, then a blank line.

TopCoder1/Missing	public docs, nothing ships from it (decided 2026-12-01)
TXT
run_fleet "topcoder1/gated topcoder1/missing" "$T/allow-missing.txt"
allow_line="Allowed without required checks ($T/allow-missing.txt): topcoder1/missing (public docs, nothing ships from it (decided 2026-12-01))."
if [[ $FRC -eq 0 && "$(sed -n 1p "$T/digest.md")" == "All 2 repos clean. Last run: "* ]] &&
  [[ "$(sed -n 2p "$T/digest.md")" == "$allow_line" && $(wc -l < "$T/digest.md") -eq 2 ]] &&
  has "$T/f.err" "audit-required-checks-fleet: $allow_line" &&
  [[ "$(needs_issue "$T/digest.md" "$T/clean.md")" == no ]]; then
  pass "w2: an allowlisted repo exits 0, named with its reason under the all-clean line; no issue"
else
  fail "w2: the allowlisted repo should be clean by decision and named (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi

cat > "$T/allow-stale.txt" <<'TXT'
topcoder1/gated      had no required checks while its ruleset was rebuilt
topcoder1/plainci    ran the fleet's CI without required checks
whois-api-llc/elsewhere   audited by the other org's job
TXT
run_fleet "topcoder1/gated topcoder1/plainci" "$T/allow-stale.txt"
if [[ $FRC -eq 4 ]] &&
  has "$T/digest.md" "Fleet: 2 repos audited (2 clean, 0 with findings, 0 with required checks missing, 0 could not be audited)" &&
  has "$T/digest.md" "Stale allowlist entries, which fail this run until their lines are deleted from $T/allow-stale.txt: topcoder1/gated, topcoder1/plainci." &&
  has "$T/digest.md" "### topcoder1/gated — STALE ALLOWLIST ENTRY: allowed to run the fleet's CI without required checks, but has them or no fleet CI now; delete its line from $T/allow-stale.txt" &&
  has "$T/digest.md" "### topcoder1/plainci — STALE ALLOWLIST ENTRY: allowed to run the fleet's CI without required checks, but has them or no fleet CI now; delete its line from $T/allow-stale.txt" &&
  ! has "$T/digest.md" "elsewhere" && ! has "$T/digest.md" "Allowed without required checks" &&
  has "$T/f.err" "audit-required-checks-fleet: STALE ALLOWLIST ENTRIES in 2 repo(s), whose required checks are not missing: topcoder1/gated, topcoder1/plainci" &&
  [[ "$(needs_issue "$T/digest.md" "$T/clean.md")" == yes ]]; then
  pass "w3: entries for a gated repo and a repo without callers are STALE (exit 4, issue); one outside the run is not"
else
  fail "w3: stale entries should exit 4 and open the issue (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi

# A stub validator that logs every repo it is given.
mkdir -p "$T/stubbin"
cat > "$T/stubbin/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$STUB_LOG"
echo "==> Validating required status checks for $1 (branch: main)"
case "${1#*/}" in
  ok-*) exit 0 ;;
  miss-* | Miss-*)
    echo "  no required_status_checks rule on main"
    echo "  workflows that call a topcoder1/ci-workflows reusable: pr-review.yml"
    echo
    echo "==> MISSING: this repo runs the fleet's CI, but no required status check applies to main."
    exit 5 ;;
  bare5-*)
    echo 'jq: error (at <stdin>:5): Cannot index string with string "type"' >&2
    exit 5 ;;
  find-*)
    echo "    ✗  plan-proofs / verify"
    echo "==> FAIL: one or more required contexts will never report on PRs."
    exit 1 ;;
  err-*)
    echo "  API error: GET /repos/$1/rules/branches/main failed (HTTP 401)" >&2
    exit 3 ;;
esac
echo "stub: no behavior for $1" >&2
exit 99
STUB
chmod +x "$T/stubbin/validate-required-checks.sh"
run_stub_fleet() { # repos, then flags... -> $SRC, $T/digest-s.md, $T/s.err, $T/stub.log
  SRC=0
  rm -f "$T/stub.log"
  PATH="$T/stubbin:$PATH" STUB_LOG="$T/stub.log" bash "$FLEET" --repos "$1" "${@:2}" \
    > /dev/null 2> "$T/s.err" < /dev/null || SRC=$?
}

# w4. Each malformed allowlist stops the run before any repo is validated.
printf 'topcoder1/ok-a\n' > "$T/allow-noreason.txt"
printf 'topcoder1/ok-a   \n' > "$T/allow-blankreason.txt"
printf 'ok-a  no owner in the name\n' > "$T/allow-noowner.txt"
printf 'topcoder1/ok-a  one reason\nTopCoder1/OK-A  another reason\n' > "$T/allow-twice.txt"
for f in noreason blankreason noowner twice; do
  run_stub_fleet "topcoder1/ok-a" --allowlist "$T/allow-$f.txt" --out "$T/digest-s.md"
  if [[ $SRC -eq 2 && ! -e "$T/stub.log" ]] && has "$T/s.err" "audit-required-checks-fleet: $T/allow-$f.txt"; then
    pass "w4: a malformed allowlist ($f) exits 2 before validating any repo"
  else
    fail "w4: allowlist $f should exit 2 naming the file, validating nothing (got $SRC)"
    show "$T/s.err" "$T/stub.log"
  fi
done
for f in "$T/no-such-allowlist.txt" "$T"; do
  run_stub_fleet "topcoder1/ok-a" --allowlist "$f" --out "$T/digest-s.md"
  if [[ $SRC -eq 2 && ! -e "$T/stub.log" ]] && has "$T/s.err" "audit-required-checks-fleet: allowlist not found or unreadable: $f"; then
    pass "w4: an allowlist that is not a readable file ($f) exits 2"
  else
    fail "w4: allowlist $f should exit 2 (got $SRC)"
    show "$T/s.err"
  fi
done
for flag in --allowlist --repos; do
  SRC=0
  PATH="$T/stubbin:$PATH" STUB_LOG="$T/stub.log" bash "$FLEET" --repos "topcoder1/ok-a" "$flag" \
    > /dev/null 2> "$T/s.err" < /dev/null || SRC=$?
  if [[ $SRC -eq 2 ]] && has "$T/s.err" "$flag needs a value"; then
    pass "w4: $flag given no value exits 2, not set -u's 1"
  else
    fail "w4: $flag with no value should exit 2 (got $SRC)"
    show "$T/s.err"
  fi
done

# w5. The allowlist this repo ships is the one the weekly run reads.
run_stub_fleet "topcoder1/ok-a" --out "$T/digest-s.md"
if [[ $SRC -eq 0 && "$(cat "$T/stub.log")" == "topcoder1/ok-a" ]] &&
  [[ "$(sed -n 1p "$T/digest-s.md")" == "All 1 repos clean. Last run: "* ]]; then
  pass "w5: the shipped scripts/required-checks-missing-allowlist.txt parses"
else
  fail "w5: the default allowlist should parse and the run exit 0 (got $SRC)"
  show "$T/s.err"
fi

# w6. Exit 5 is MISSING only beside its verdict: 5 is also jq's runtime-error
# code, which this validator exited with on 2026-10-12 (run 38234284948).
run_stub_fleet "topcoder1/bare5-a topcoder1/ok-b" --allowlist "$T/allow-none.txt" --out "$T/digest-s.md"
if [[ $SRC -eq 3 ]] &&
  has "$T/digest-s.md" "### topcoder1/bare5-a — ERROR: not audited (exit 5: no MISSING verdict in the output)" &&
  has "$T/digest-s.md" "Fleet: 2 repos audited (1 clean, 0 with findings, 0 with required checks missing, 1 could not be audited)" &&
  ! has "$T/digest-s.md" "REQUIRED CHECKS MISSING"; then
  pass "w6: exit 5 without the MISSING verdict is an ERROR"
else
  fail "w6: a bare exit 5 should be an ERROR (got $SRC)"
  show "$T/digest-s.md" "$T/s.err"
fi

run_stub_fleet "topcoder1/miss-a topcoder1/find-b" --allowlist "$T/allow-none.txt" --out "$T/digest-s.md"
if [[ $SRC -eq 4 ]] &&
  has "$T/digest-s.md" "Fleet: 2 repos audited (0 clean, 1 with findings, 1 with required checks missing, 0 could not be audited)" &&
  has "$T/digest-s.md" "### topcoder1/miss-a — REQUIRED CHECKS MISSING" &&
  has "$T/digest-s.md" "### topcoder1/find-b — FINDING: a required check will never report on PRs"; then
  pass "w6: missing and a finding together exit 4, each under its own heading"
else
  fail "w6: missing + finding should exit 4 (got $SRC)"
  show "$T/digest-s.md" "$T/s.err"
fi

run_stub_fleet "topcoder1/miss-a topcoder1/err-b" --allowlist "$T/allow-none.txt" --out "$T/digest-s.md"
if [[ $SRC -eq 3 ]] &&
  has "$T/digest-s.md" "Fleet: 2 repos audited (0 clean, 0 with findings, 1 with required checks missing, 1 could not be audited)"; then
  pass "w6: missing and an error together exit 3"
else
  fail "w6: missing + error should exit 3 (got $SRC)"
  show "$T/digest-s.md" "$T/s.err"
fi

printf 'topcoder1/find-a  reason a\ntopcoder1/err-b  reason b\ntopcoder1/bare5-d  reason d\n' > "$T/allow-hides.txt"
run_stub_fleet "topcoder1/find-a topcoder1/err-b topcoder1/ok-c topcoder1/bare5-d" --allowlist "$T/allow-hides.txt" --out "$T/digest-s.md"
if [[ $SRC -eq 3 ]] &&
  has "$T/digest-s.md" "Fleet: 4 repos audited (1 clean, 1 with findings, 0 with required checks missing, 2 could not be audited)" &&
  has "$T/digest-s.md" "### topcoder1/find-a — FINDING: a required check will never report on PRs" &&
  has "$T/digest-s.md" "### topcoder1/err-b — ERROR: not audited (exit 3: GitHub API error)" &&
  has "$T/digest-s.md" "### topcoder1/bare5-d — ERROR: not audited (exit 5: no MISSING verdict in the output)" &&
  has "$T/digest-s.md" "Stale allowlist entries, which fail this run until their lines are deleted from $T/allow-hides.txt: topcoder1/find-a." &&
  ! has "$T/digest-s.md" "Allowed without required checks"; then
  pass "w6: an allowlisted repo's finding and errors (a bare exit 5 too) are filed as such"
else
  fail "w6: the allowlist should hide no finding and no error (got $SRC)"
  show "$T/digest-s.md" "$T/s.err"
fi

# w3. A finding means the repo has required checks, so its allowlist entry is
# stale too: left in place, it would allow the repo again once someone
# "fixes" the finding by deleting the rule. Stale outranks the finding.
printf 'topcoder1/find-a  reason a\n' > "$T/allow-findstale.txt"
run_stub_fleet "topcoder1/find-a topcoder1/ok-b" --allowlist "$T/allow-findstale.txt" --out "$T/digest-s.md"
if [[ $SRC -eq 4 ]] &&
  has "$T/digest-s.md" "### topcoder1/find-a — FINDING: a required check will never report on PRs" &&
  has "$T/digest-s.md" "Stale allowlist entries, which fail this run until their lines are deleted from $T/allow-findstale.txt: topcoder1/find-a." &&
  has "$T/s.err" "audit-required-checks-fleet: STALE ALLOWLIST ENTRIES in 1 repo(s), whose required checks are not missing: topcoder1/find-a"; then
  pass "w3: an allowlisted repo with a finding is also a stale entry (exit 4)"
else
  fail "w3: find-a should be a FINDING and a stale entry, exit 4 (got $SRC)"
  show "$T/digest-s.md" "$T/s.err"
fi

# An entry names one repo exactly: not by prefix, not under another owner.
printf 'topcoder1/miss  a prefix of the repo\nanother-owner/miss-a  the repo name under another owner\n' > "$T/allow-near.txt"
run_stub_fleet "topcoder1/miss-a" --allowlist "$T/allow-near.txt" --out "$T/digest-s.md"
if [[ $SRC -eq 4 ]] && has "$T/digest-s.md" "### topcoder1/miss-a — REQUIRED CHECKS MISSING" &&
  ! has "$T/digest-s.md" "Allowed without required checks"; then
  pass "w6: entries for a prefix of the repo, or its name under another owner, allow nothing"
else
  fail "w6: topcoder1/miss-a should stay MISSING under near-miss entries (got $SRC)"
  show "$T/digest-s.md" "$T/s.err"
fi

# GitHub's names ignore case: w2's entry is mixed-case, this run's repo is.
# This file also ends without a newline, and its last entry still counts.
printf 'topcoder1/miss-case  decided for the test' > "$T/allow-case.txt"
run_stub_fleet "TopCoder1/Miss-Case" --allowlist "$T/allow-case.txt" --out "$T/digest-s.md"
if [[ $SRC -eq 0 ]] &&
  [[ "$(sed -n 2p "$T/digest-s.md")" == "Allowed without required checks ($T/allow-case.txt): TopCoder1/Miss-Case (decided for the test)." ]]; then
  pass "w6: an allowlist entry matches a repo named in another letter case"
else
  fail "w6: TopCoder1/Miss-Case should match the entry topcoder1/miss-case (got $SRC)"
  show "$T/digest-s.md" "$T/s.err"
fi

echo
if [[ $failed -ne 0 ]]; then
  echo "FAILED"
  exit 1
fi
echo "all required-checks-missing cases pass"
