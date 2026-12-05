#!/usr/bin/env bash
# audit-required-checks-fleet.sh — fleet-fanout wrapper around
# validate-required-checks.sh.
#
# Loops over the supplied repo list (default: hardcoded 14-repo GH fleet),
# calls validate-required-checks.sh on each, and emits a digest body. Used
# by the weekly audit-required-checks.yml cron GHA to decide whether to
# open / update a digest issue.
#
# Each repo is filed by the validator's exit code (see its header):
#   0      clean: no digest block, counted in the "clean" total
#   1      FINDING: a required check will never report on PRs, but only with
#          the validator's `==> FAIL` verdict line. Without it, exit 1 is an
#          ERROR: bash exits 1 on an unbound variable under set -u, and Python
#          on a SyntaxError, before any verdict exists.
#   5      REQUIRED CHECKS MISSING: the repo runs the fleet's CI (a workflow
#          calls a topcoder1/ci-workflows reusable), but no required status
#          check applies to main, so its PRs merge ungated. Only with the
#          validator's `==> MISSING` verdict line, as for exit 1; 5 is also
#          jq's runtime-error code.
#   6      REVIEW GATE NOT REQUIRED: the repo's base risk-paths.yml says
#          `review_gate: enforce`, but its rules do not require `review-gate`
#          pinned to the GitHub Actions app (15368). Only with the validator's
#          `==> FAIL: review_gate` verdict line, as for 1 and 5. Filed as its
#          own class and counted with the findings for the exit code (1).
#   other  ERROR: the audit could not check the repo (3 = GitHub API error,
#          4 = validator crashed, 2 = usage / missing tool, anything else =
#          unexpected exit code)
# Findings, missing required checks, unrequired review gates and errors get differently worded digest
# headings and stderr lines, so "the audit found something" never reads like
# "the audit broke".
#
# The allowlist (scripts/required-checks-missing-allowlist.txt, or
# --allowlist FILE) names the repos that run the fleet's CI without required
# checks on purpose, each with its reason. An allowlisted repo the validator
# files as MISSING counts as clean, and the digest names it with its reason.
# An allowlisted repo the validator files as clean (it has required checks
# again, or no longer runs the fleet's CI) is a STALE ALLOWLIST ENTRY, filed
# like a missing repo until its line is deleted: an entry left behind would
# otherwise hide the repo's next loss of its required checks. So is one with
# a finding, which has required checks, and the finding is filed as well. An
# allowlisted repo's error is filed as usual. Entries for repos outside
# --repos are ignored: each org's job audits only its own repos.
#
# Attaxion repos are skipped by name, the same rule as the fleet red-workflow
# digest (topcoder1/dotclaude templates/ci-workflows/scripts/
# fleet-red-workflow-sweep.sh): the ERE '^(asm-|attaxion)' against the
# lowercased repo name, owner excluded. Skipped names go to stderr and the
# digest.
#
# Exit codes (audit-required-checks.yml fails the org's job on any non-zero):
#   0  every audited repo clean (allowlisted repos without required checks
#      included)
#   1  at least one finding, or a review gate that is enforced and not
#      required; every repo was audited, and none is filed under 4
#   2  usage error, validator not found, an allowlist that is missing or
#      malformed, or no repo left after the skip
#   3  at least one repo could not be audited (anything else may exist as
#      well)
#   4  every repo was audited, and the required checks of at least one
#      disagree with the allowlist: missing on a repo that runs the fleet's CI
#      and is not listed, or not missing on one that is (findings may exist
#      as well)
#
# Usage:
#   audit-required-checks-fleet.sh --repos "owner/repo1 owner/repo2 ..."
#                                  [--out FILE]   # default stdout
#                                  [--allowlist FILE]
#                                  # default: required-checks-missing-allowlist.txt
#                                  # beside this script
#
# Stdout / --out content (digest body):
#   - One block per repo with a finding, missing required checks, a stale
#     allowlist entry or an error, holding the validator's output
#   - "All N repos clean. Last run: <ISO date>" if zero blocks (the workflow's
#     digest job opens no issue when every org's first line reads so), then
#     the skip note and the allowlisted repos, if any
#
# Designed to be safely runnable from a GHA scheduled job AND from a
# local shell (the validate-required-checks.sh stub-substitution in
# tests works because we look up the script via $PATH, not a fixed path).

set -euo pipefail

REPOS=""
OUT="/dev/stdout"
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
ALLOWLIST="$SELF_DIR/required-checks-missing-allowlist.txt"
# How the digest names it: the repo path for the shipped file, the path as
# given for --allowlist.
ALLOWLIST_SHOWN="scripts/required-checks-missing-allowlist.txt"

usage() {
  cat <<EOF
Usage: $0 --repos "owner/repo1 owner/repo2 ..." [--out FILE] [--allowlist FILE]
EOF
}

while [[ $# -gt 0 ]]; do
  # A value flag given last would trip `set -u` on "$2", and bash exits 1
  # there: the code that means FINDINGS.
  if [[ "$1" == --repos || "$1" == --out || "$1" == --allowlist ]] && [[ $# -lt 2 ]]; then
    echo "$1 needs a value" >&2
    usage >&2
    exit 2
  fi
  case "$1" in
    --repos) REPOS="$2"; shift 2 ;;
    --out)   OUT="$2"; shift 2 ;;
    --allowlist) ALLOWLIST="$2"; ALLOWLIST_SHOWN="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$REPOS" ]]; then
  usage >&2
  exit 2
fi

# Locate validate-required-checks.sh — try $PATH first (so tests can stub
# it), then fall back to ../scripts/ relative to this file (so the GHA
# checkout works).
VALIDATOR="$(command -v validate-required-checks.sh || true)"
if [[ -z "$VALIDATOR" ]]; then
  if [[ -x "$SELF_DIR/validate-required-checks.sh" ]]; then
    VALIDATOR="$SELF_DIR/validate-required-checks.sh"
  fi
fi
if [[ -z "$VALIDATOR" || ! -x "$VALIDATOR" ]]; then
  echo "audit-required-checks-fleet: validate-required-checks.sh not found on PATH or in $SELF_DIR" >&2
  exit 2
fi

# The allowlist, read whole before any repo is audited: a bad line stops the
# run, never drops out of it unseen. Its entries are kept in ALLOWED as one
# "owner/repo<TAB>reason" line each, owner/repo lowercased (GitHub's names
# ignore case).
if [[ ! -f "$ALLOWLIST" || ! -r "$ALLOWLIST" ]]; then
  echo "audit-required-checks-fleet: allowlist not found or unreadable: $ALLOWLIST" >&2
  exit 2
fi
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
ALLOWED=""
allow_reason() { # owner/repo -> its allowlist reason, or nothing if unlisted
  local want name reason
  want=$(lower "$1")
  while IFS=$'\t' read -r name reason; do
    if [[ -n "$name" && "$name" == "$want" ]]; then
      printf '%s' "$reason"
      return 0
    fi
  done <<< "$ALLOWED"
}
SKIP_LINE='^[[:space:]]*(#|$)'
ENTRY='^[[:space:]]*([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)[[:space:]]+([^[:space:]].*)$'
n=0
while IFS= read -r line || [[ -n "$line" ]]; do
  n=$((n + 1))
  if [[ "$line" =~ $SKIP_LINE ]]; then
    continue
  fi
  if [[ ! "$line" =~ $ENTRY ]]; then
    echo "audit-required-checks-fleet: $ALLOWLIST line $n is not 'owner/repo  reason': $line" >&2
    exit 2
  fi
  name="${BASH_REMATCH[1]}"
  reason="${BASH_REMATCH[2]}"
  if [[ -n "$(allow_reason "$name")" ]]; then
    echo "audit-required-checks-fleet: $ALLOWLIST lists $name twice (line $n)" >&2
    exit 2
  fi
  ALLOWED="$ALLOWED$(lower "$name")"$'\t'"$reason"$'\n'
done < "$ALLOWLIST"

# Attaxion repos are out of scope for this fleet tooling (see the header).
EXCLUDE='^(asm-|attaxion)'

DIGEST=""
TOTAL=0
CLEAN=0
FINDINGS=0
MISSING=0
GATES=0
STALE=0
ERRORS=0
FINDING_REPOS=""
MISSING_REPOS=""
GATE_REPOS=""
STALE_REPOS=""
ALLOWED_REPOS=""
ERROR_REPOS=""
SKIPPED=""

for repo in $REPOS; do
  lname=$(printf '%s' "${repo#*/}" | tr '[:upper:]' '[:lower:]')
  if [[ "$lname" =~ $EXCLUDE ]]; then
    SKIPPED="${SKIPPED:+$SKIPPED, }$repo"
    continue
  fi
  TOTAL=$((TOTAL + 1))
  allowed=$(allow_reason "$repo")
  # Capture stdout + stderr for the digest. The validator always prints a
  # header, so only its exit code says how the repo is filed.
  rc=0
  out=$("$VALIDATOR" "$repo" 2>&1) || rc=$?
  # ERROR unless proven otherwise: a code with no arm below stays an error,
  # and exits 1 and 5 count only beside the validator's own verdict line.
  kind=error
  why="unexpected exit code"
  case "$rc" in
    0)
      kind=clean
      if [[ -n "$allowed" ]]; then kind=stale; fi
      ;;
    1)
      if grep -q '^==> FAIL' <<< "$out"; then
        kind=finding
      else
        why="no FAIL verdict in the output"
      fi
      ;;
    5)
      if grep -q '^==> MISSING' <<< "$out"; then
        kind=missing
        if [[ -n "$allowed" ]]; then kind=allowed; fi
      else
        why="no MISSING verdict in the output"
      fi
      ;;
    6)
      if grep -q '^==> FAIL: review_gate' <<< "$out"; then
        kind=gate
      else
        why="no review_gate FAIL verdict in the output"
      fi
      ;;
    2) why="usage error or missing tool" ;;
    3) why="GitHub API error" ;;
    4) why="validator crashed" ;;
  esac
  case "$kind" in
    clean)
      CLEAN=$((CLEAN + 1))
      ;;
    allowed)
      CLEAN=$((CLEAN + 1))
      ALLOWED_REPOS="${ALLOWED_REPOS:+$ALLOWED_REPOS; }$repo ($allowed)"
      ;;
    stale)
      CLEAN=$((CLEAN + 1))
      STALE=$((STALE + 1))
      STALE_REPOS="${STALE_REPOS:+$STALE_REPOS, }$repo"
      DIGEST="$DIGEST"$'\n'"### $repo — STALE ALLOWLIST ENTRY: allowed to run the fleet's CI without required checks, but has them or no fleet CI now; delete its line from $ALLOWLIST_SHOWN"$'\n\n```'$'\n'"$out"$'\n''```'$'\n'
      ;;
    finding | gate)
      if [[ "$kind" == gate ]]; then
        GATES=$((GATES + 1))
        GATE_REPOS="${GATE_REPOS:+$GATE_REPOS, }$repo"
        heading="REVIEW GATE NOT REQUIRED: it enforces the review gate, but its rules do not require review-gate pinned to GitHub Actions (15368)"
      else
        FINDINGS=$((FINDINGS + 1))
        FINDING_REPOS="${FINDING_REPOS:+$FINDING_REPOS, }$repo"
        heading="FINDING: a required check will never report on PRs"
      fi
      # A finding means required checks exist, so an entry is stale here too:
      # left in place, it would allow the repo again once the rule is deleted
      # to clear the finding.
      if [[ -n "$allowed" ]]; then
        STALE=$((STALE + 1))
        STALE_REPOS="${STALE_REPOS:+$STALE_REPOS, }$repo"
      fi
      DIGEST="$DIGEST"$'\n'"### $repo — $heading"$'\n\n```'$'\n'"$out"$'\n''```'$'\n'
      ;;
    missing)
      MISSING=$((MISSING + 1))
      MISSING_REPOS="${MISSING_REPOS:+$MISSING_REPOS, }$repo"
      DIGEST="$DIGEST"$'\n'"### $repo — REQUIRED CHECKS MISSING: it runs the fleet's CI, but no required status check applies"$'\n\n```'$'\n'"$out"$'\n''```'$'\n'
      ;;
    *)
      ERRORS=$((ERRORS + 1))
      ERROR_REPOS="${ERROR_REPOS:+$ERROR_REPOS, }$repo (exit $rc: $why)"
      DIGEST="$DIGEST"$'\n'"### $repo — ERROR: not audited (exit $rc: $why)"$'\n\n```'$'\n'"$out"$'\n''```'$'\n'
      ;;
  esac
done

SKIP_NOTE=""
if [[ -n "$SKIPPED" ]]; then
  SKIP_NOTE="Skipped by name ($EXCLUDE): $SKIPPED."
  echo "audit-required-checks-fleet: $SKIP_NOTE" >&2
fi
if [[ $TOTAL -eq 0 ]]; then
  echo "audit-required-checks-fleet: no repo left to audit" >&2
  exit 2
fi
ALLOW_NOTE=""
if [[ -n "$ALLOWED_REPOS" ]]; then
  ALLOW_NOTE="Allowed without required checks ($ALLOWLIST_SHOWN): $ALLOWED_REPOS."
  echo "audit-required-checks-fleet: $ALLOW_NOTE" >&2
fi
# Stale entries count their repos as clean, so the summary line alone would
# read as a clean run that failed.
STALE_NOTE=""
if [[ -n "$STALE_REPOS" ]]; then
  STALE_NOTE="Stale allowlist entries, which fail this run until their lines are deleted from $ALLOWLIST_SHOWN: $STALE_REPOS."
fi

GATE_NOTE_COUNT=""
if [[ $GATES -gt 0 ]]; then GATE_NOTE_COUNT=" $GATES with the review gate not required,"; fi
ISO_DATE="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
if [[ -z "$DIGEST" ]]; then
  {
    echo "All $TOTAL repos clean. Last run: $ISO_DATE"
    if [[ -n "$SKIP_NOTE" ]]; then echo "$SKIP_NOTE"; fi
    if [[ -n "$ALLOW_NOTE" ]]; then echo "$ALLOW_NOTE"; fi
  } > "$OUT"
else
  {
    echo "# Required-checks audit digest"
    echo
    echo "Run: $ISO_DATE"
    echo "Fleet: $TOTAL repos audited ($CLEAN clean, $FINDINGS with findings, $MISSING with required checks missing,${GATE_NOTE_COUNT} $ERRORS could not be audited)"
    if [[ -n "$SKIP_NOTE" ]]; then echo "$SKIP_NOTE"; fi
    if [[ -n "$ALLOW_NOTE" ]]; then echo "$ALLOW_NOTE"; fi
    if [[ -n "$STALE_NOTE" ]]; then echo "$STALE_NOTE"; fi
    echo
    echo "$DIGEST"
  } > "$OUT"
fi

if [[ $FINDINGS -gt 0 ]]; then
  echo "audit-required-checks-fleet: FINDINGS in $FINDINGS repo(s), a required check that will never report on PRs: $FINDING_REPOS" >&2
fi
if [[ $GATES -gt 0 ]]; then
  echo "audit-required-checks-fleet: REVIEW GATE NOT REQUIRED in $GATES repo(s), which enforce review_gate without a pinned required review-gate: $GATE_REPOS" >&2
fi
if [[ $MISSING -gt 0 ]]; then
  echo "audit-required-checks-fleet: REQUIRED CHECKS MISSING in $MISSING repo(s), which run the fleet's CI with no required status check: $MISSING_REPOS" >&2
fi
if [[ $STALE -gt 0 ]]; then
  echo "audit-required-checks-fleet: STALE ALLOWLIST ENTRIES in $STALE repo(s), whose required checks are not missing: $STALE_REPOS" >&2
fi
if [[ $ERRORS -gt 0 ]]; then
  echo "audit-required-checks-fleet: ERRORS: $ERRORS repo(s) could not be audited: $ERROR_REPOS" >&2
  exit 3
fi
if [[ $MISSING -gt 0 || $STALE -gt 0 ]]; then
  exit 4
fi
if [[ $FINDINGS -gt 0 || $GATES -gt 0 ]]; then
  exit 1
fi
exit 0
