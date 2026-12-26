#!/usr/bin/env bash
# audit-required-checks-fleet.sh — fleet-fanout wrapper around
# validate-required-checks.sh.
#
# Loops over the repo list given with --repos, calls
# validate-required-checks.sh on each, and emits a digest body. Used by the
# weekly audit-required-checks.yml cron GHA to decide whether to open / update
# a digest issue. That workflow is public: it publishes the digest's line of
# counts, which notes the digest has and the exit code, and the rest, which
# names repos, stays on the runner. Run this script yourself to see it.
#
# Each repo is filed by the validator's exit code (see its header):
#   0      clean: no digest block, counted in the "clean" total
#   1      FINDING: a required check will never report on PRs, but only with
#          a `==> FAIL` verdict line other than the review gate's (below).
#          Without one, exit 1 is an ERROR: bash exits 1 on an unbound
#          variable under set -u, and Python on a SyntaxError, before any
#          verdict exists.
#   5      REQUIRED CHECKS MISSING: the repo runs the fleet's CI (a workflow
#          calls a topcoder1/ci-workflows reusable), but no required status
#          check applies to main, so its PRs merge ungated. Only with the
#          validator's `==> MISSING` verdict line, as for exit 1; 5 is also
#          jq's runtime-error code.
#   6      REVIEW GATE NOT REQUIRED: the repo's base risk-paths.yml says
#          `review_gate: enforce`, but its rules do not require `review-gate`
#          pinned to the GitHub Actions app (15368). Only with the validator's
#          exact `==> FAIL: review_gate is enforce ...` verdict line, as for 1
#          and 5. Filed as its own class, under a heading that names both
#          ways out (require the check, or, rolling the gate back, set the
#          mode to shadow or remove it), and counted with the findings for the
#          exit code (1).
#          That line beside the verdict of an exit 1 or 5 files the repo
#          under this class as well, in the same digest block: a repo is
#          filed under every class whose verdict line its output carries, and
#          the run exits by the order below (MISSING and the gate: 4).
#   other  ERROR: the audit could not check the repo (3 = GitHub API error,
#          4 = validator crashed, 2 = usage / missing tool, anything else =
#          unexpected exit code)
# Findings, missing required checks, unrequired review gates and errors get
# differently worded digest headings and stderr lines, so "the audit found
# something" never reads like "the audit broke".
#
# The allowlist (scripts/required-checks-missing-allowlist.txt, or
# --allowlist FILE) names the repos that run the fleet's CI without required
# checks on purpose, each with its reason. An allowlisted repo the validator
# files as MISSING counts as clean, and the digest names it with its reason.
# An allowlisted repo the validator files as clean (it has required checks
# again, or no longer runs the fleet's CI) is a STALE ALLOWLIST ENTRY, filed
# like a missing repo until its line is deleted: an entry left behind would
# otherwise hide the repo's next loss of its required checks. So is one with
# a finding, which has required checks, and the finding is filed as well.
# Only a finding: a repo filed under the review gate alone keeps its entry
# (the gate's remedy adds a rule, and the run after it judges the entry). An
# allowlisted MISSING that carries the review gate's line is filed under the
# gate, never counted clean. An allowlisted repo's error is filed as usual.
# Entries for repos outside --repos are ignored: each org's job audits only
# its own repos.
#
# Attaxion repos are skipped by name, the same rule as the fleet red-workflow
# digest (templates/ci-workflows/scripts/fleet-red-workflow-sweep.sh in the
# fleet's private Claude configuration repository): the ERE
# '^(asm-|attaxion)' against the lowercased repo name, owner excluded. Skipped
# names go to stderr and the digest.
#
# Exit codes (audit-required-checks.yml fails the org's job on any non-zero):
#   0  every audited repo clean (allowlisted repos without required checks
#      included)
#   1  at least one finding, or a review gate that is enforced and not
#      required; every repo was audited, and none is filed under 4
#   2  usage error (an AUDIT_RETRY_WINDOW or AUDIT_DEADLINE that is not a
#      whole number included), validator not found, an allowlist that is
#      missing or malformed, or no repo left after the skip
#   3  at least one repo could not be audited, or was not reached because the
#      audit's deadline (AUDIT_DEADLINE, or AUDIT_RETRY_WINDOW seconds after
#      the start) passed first; the digest names those (anything else may
#      exist as well)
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
#   - One block per repo with a finding, missing required checks, a review
#     gate not required, a stale allowlist entry or an error, holding the
#     validator's output; a repo filed under two classes has one block,
#     headed by the first and naming the second on the line below
#   - "All N repos clean. Last run: <ISO date>" if zero blocks (the workflow's
#     digest job opens no issue when every org's first line reads so), then
#     the skip note and the allowlisted repos, if any
#
# The digest is rewritten after every repo (not for /dev/* outputs), headed
# "# Required-checks audit digest" and marked INCOMPLETE, and in full at the
# end: a run killed by its timeout leaves the repos audited so far.
#
# A repo is filed as not reached only on the validator's own stdout line
# `==> DEADLINE: the audit's deadline has passed` with its exit 3 (gh's text,
# which the validator copies indented, can never be that line). Each checkpoint
# is a file this run creates beside --out (mktemp), renamed over --out.
#
# Designed to be safely runnable from a GHA scheduled job AND from a
# local shell (the validate-required-checks.sh stub-substitution in
# tests works because we look up the script via $PATH, not a fixed path).

set -euo pipefail

REPOS=""
OUT="/dev/stdout"
SELF_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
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

# The time limits are read by bash arithmetic: a value that is not a whole
# number, or has a leading zero (read as octal), would break it or read as
# another number. Refused before any repo is audited.
for limit in AUDIT_RETRY_WINDOW AUDIT_DEADLINE; do
  limit_value="${!limit-}"
  if [[ -n "$limit_value" && ! "$limit_value" =~ ^(0|[1-9][0-9]{0,11})$ ]]; then
    echo "audit-required-checks-fleet: $limit must be a whole number (digits only, no leading zero)" >&2
    exit 2
  fi
done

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

# The review gate's verdict line, exactly as the validator prints it. Exit 6
# is that line alone; beside the verdict of an exit 1 or 5 it files the repo
# under the gate too.
GATE_LINE="==> FAIL: review_gate is enforce but review-gate is not required and pinned to GitHub Actions (15368)"
# Both ways out: requiring the check would undo a rollback, which removes the
# rule first and the mode in a later PR.
GATE_HEADING="REVIEW GATE NOT REQUIRED: it enforces the review gate, but its rules do not require review-gate pinned to GitHub Actions (15368); require it, or, when rolling the gate back, set review_gate to shadow or remove it"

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

# The audit's deadline, an epoch time every validator run gets: past it no
# request starts (the validator exits 3 at its next call) and no retry waits,
# and this script starts no new repo (below), so the whole run finishes inside
# the job's timeout. AUDIT_RETRY_WINDOW (seconds, default 600) after the start,
# unless the caller already set AUDIT_DEADLINE. The digest is written as each
# repo finishes (write_partial), so a run that is cut short keeps what it has.
if [[ -z "${AUDIT_DEADLINE:-}" ]]; then
  AUDIT_DEADLINE=$(( $(date +%s) + ${AUDIT_RETRY_WINDOW:-600} ))
fi
export AUDIT_DEADLINE

# One digest block for the repo in the loop below: its heading, a line under
# it when the repo is filed under a second class, and the validator's output.
add_block() { # heading[, line]
  DIGEST="$DIGEST"$'\n'"### $repo — $1"$'\n\n'
  if [[ -n "${2:-}" ]]; then DIGEST="$DIGEST$2"$'\n\n'; fi
  DIGEST="$DIGEST"'```'$'\n'"$out"$'\n''```'$'\n'
}

UNREACHED=""
NOT_REACHED=0
# The repos the audit will start, in order (the excluded ones never are), and
# how many have been started: a checkpoint names the rest.
ELIGIBLE=()
for repo in $REPOS; do
  lname=$(printf '%s' "${repo#*/}" | tr '[:upper:]' '[:lower:]')
  if [[ ! "$lname" =~ $EXCLUDE ]]; then ELIGIBLE+=("$repo"); fi
done
STARTED=0
# Not for /dev/stdout or any other device: rewriting it would print the digest
# again at every repo.
INCREMENTAL=yes
case "$OUT" in /dev/*) INCREMENTAL=no ;; esac
# Every write of --out, the checkpoints and the final digest alike, goes to a
# file this run creates (never a predictable `$OUT.partial`, which could be
# somebody's file) beside --out, and is moved over --out in one step: opening
# --out itself would truncate the last checkpoint before the new text is
# written. The temp file is removed on every way out while it still exists.
OUT_TMP=""
trap '[[ -z "$OUT_TMP" ]] || rm -f -- "$OUT_TMP"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT HUP
# begin_out names where the new text is written ($WTARGET); finish_out moves
# it into place. Both run in the main shell (never in a pipeline's subshell),
# so the EXIT trap sees the temp file.
begin_out() {
  WTARGET=$OUT
  if [[ $OUT != /dev/* ]]; then
    OUT_TMP=$(mktemp -- "$OUT.XXXXXX")
    WTARGET=$OUT_TMP
    # The replacement has the mode --out has, or, for a new --out, the mode a
    # plain `>` would give under this umask (mktemp's own is always 0600).
    if [[ -f "$OUT" ]]; then
      cp -p -- "$OUT" "$OUT_TMP"
    else
      chmod -- "$(printf '%o' $((0666 & ~$(umask))))" "$OUT_TMP"
    fi
  fi
}
finish_out() {
  if [[ -n "$OUT_TMP" ]]; then
    mv -- "$OUT_TMP" "$OUT"
    OUT_TMP=""
  fi
}
# The notes under the digest's header, built from what is established so far:
# one function for every checkpoint and the final digest, so a run cut short
# keeps every finding it had (the stale entries included).
build_notes() {
  SKIP_NOTE=""
  ALLOW_NOTE=""
  STALE_NOTE=""
  if [[ -n "$SKIPPED" ]]; then SKIP_NOTE="Skipped by name ($EXCLUDE): $SKIPPED."; fi
  if [[ -n "$ALLOWED_REPOS" ]]; then ALLOW_NOTE="Allowed without required checks ($ALLOWLIST_SHOWN): $ALLOWED_REPOS."; fi
  # Stale entries count their repos as clean, so the summary line alone would
  # read as a clean run that failed.
  if [[ -n "$STALE_REPOS" ]]; then
    STALE_NOTE="Stale allowlist entries, which fail this run until their lines are deleted from $ALLOWLIST_SHOWN: $STALE_REPOS."
  fi
}
write_partial() {
  if [[ $INCREMENTAL != yes ]]; then return 0; fi
  build_notes
  begin_out
  {
    echo "# Required-checks audit digest"
    echo
    echo "Run: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "INCOMPLETE: the audit was still running when this was written; the repos below were audited so far."
    echo "A run cut short leaves this, and the repos after them were not audited."
    pending=""
    for (( i = STARTED; i < ${#ELIGIBLE[@]}; i++ )); do pending="${pending:+$pending, }${ELIGIBLE[$i]}"; done
    if [[ -n "$pending" ]]; then echo "Not started yet: $pending"; fi
    if [[ -n "$SKIP_NOTE" ]]; then echo "$SKIP_NOTE"; fi
    if [[ -n "$ALLOW_NOTE" ]]; then echo "$ALLOW_NOTE"; fi
    if [[ -n "$STALE_NOTE" ]]; then echo "$STALE_NOTE"; fi
    echo
    if [[ -n "$UNREACHED" ]]; then echo "Not reached, the audit's deadline passed: $UNREACHED"; fi
    echo
    echo "$DIGEST"
  } > "$WTARGET"
  finish_out
}
# --out is first written once there is a repo to audit: a run with none exits 2
# and leaves an existing file alone (nothing here deletes a file it did not write).
if [[ ${#ELIGIBLE[@]} -gt 0 ]]; then write_partial; fi

for repo in $REPOS; do
  lname=$(printf '%s' "${repo#*/}" | tr '[:upper:]' '[:lower:]')
  if [[ "$lname" =~ $EXCLUDE ]]; then
    SKIPPED="${SKIPPED:+$SKIPPED, }$repo"
    continue
  fi
  TOTAL=$((TOTAL + 1))
  STARTED=$((STARTED + 1))
  # Past the deadline no new repo starts: it is named as not reached.
  if [[ $(date +%s) -ge $AUDIT_DEADLINE ]]; then
    UNREACHED="${UNREACHED:+$UNREACHED, }$repo"
    NOT_REACHED=$((NOT_REACHED + 1))
    ERRORS=$((ERRORS + 1))
    ERROR_REPOS="${ERROR_REPOS:+$ERROR_REPOS, }$repo (not reached: the audit's deadline passed)"
    write_partial
    continue
  fi
  allowed=$(allow_reason "$repo")
  # Capture stdout + stderr for the digest. The validator always prints a
  # header, so only its exit code says how the repo is filed.
  rc=0
  out=$("$VALIDATOR" "$repo" 2>&1) || rc=$?
  # A request cut at the deadline (the validator's exit 3 saying so) is a repo
  # the audit did not reach, not a GitHub API error.
  # Only the validator's own marker line counts: gh's text it copies is indented.
  if [[ $rc -eq 3 ]] && grep -qxF "==> DEADLINE: the audit's deadline has passed" <<< "$out"; then
    UNREACHED="${UNREACHED:+$UNREACHED, }$repo"
    NOT_REACHED=$((NOT_REACHED + 1))
    ERRORS=$((ERRORS + 1))
    ERROR_REPOS="${ERROR_REPOS:+$ERROR_REPOS, }$repo (not reached: the audit's deadline passed)"
    write_partial
    continue
  fi
  # ERROR unless proven otherwise: a code with no arm below stays an error,
  # and exits 1, 5 and 6 count only beside the validator's own verdict line.
  kind=error
  cfg=""
  why="unexpected exit code"
  gate=no
  if grep -qxF "$GATE_LINE" <<< "$out"; then gate=yes; fi
  case "$rc" in
    0)
      kind=clean
      if [[ -n "$allowed" ]]; then kind=stale; fi
      ;;
    1)
      # A FAIL line other than the gate's: the gate's alone is no finding.
      # Captured first: `grep | grep -q` can fail under pipefail on a match.
      fails=$(grep '^==> FAIL' <<< "$out" || true)
      if [[ -n "$fails" ]] && grep -qvxF "$GATE_LINE" <<< "$fails"; then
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
      if [[ $gate == yes ]]; then
        kind=gate
      else
        why="no review_gate FAIL verdict in the output"
      fi
      ;;
    2) why="usage error or missing tool" ;;
    3) why="GitHub API error" ;;
    4)
      why="validator crashed"
      # The validator's own marker for a refusal of the repo's configuration:
      # a fixed word, and only a line of its own (gh's copied text is indented).
      cfg=$(grep -xE '==> CONFIG: (cr|duplicate|yaml|warning|value)' <<< "$out" | head -n 1 || true)
      if [[ -n "$cfg" ]]; then why="configuration refused"; cfg=${cfg#==> CONFIG: }; fi
      ;;
  esac
  # Filed under the gate as well: the gate's line beside the verdict of an
  # exit 1 or 5. Never beside an error, which is filed as that alone.
  gate_too=no
  if [[ $gate == yes && ($kind == finding || $kind == missing || $kind == allowed) ]]; then
    gate_too=yes
  fi
  if [[ $kind == gate || $gate_too == yes ]]; then
    GATES=$((GATES + 1))
    GATE_REPOS="${GATE_REPOS:+$GATE_REPOS, }$repo"
  fi
  also=""
  if [[ $gate_too == yes ]]; then also="Also $GATE_HEADING."; fi
  case "$kind" in
    clean)
      CLEAN=$((CLEAN + 1))
      ;;
    allowed)
      ALLOWED_REPOS="${ALLOWED_REPOS:+$ALLOWED_REPOS; }$repo ($allowed)"
      # Its missing checks are allowed; an enforced gate they do not
      # require is not, so the repo is filed under the gate, never clean.
      if [[ $gate_too == yes ]]; then
        add_block "$GATE_HEADING"
      else
        CLEAN=$((CLEAN + 1))
      fi
      ;;
    stale)
      CLEAN=$((CLEAN + 1))
      STALE=$((STALE + 1))
      STALE_REPOS="${STALE_REPOS:+$STALE_REPOS, }$repo"
      add_block "STALE ALLOWLIST ENTRY: allowed to run the fleet's CI without required checks, but has them or no fleet CI now; delete its line from $ALLOWLIST_SHOWN"
      ;;
    finding)
      FINDINGS=$((FINDINGS + 1))
      FINDING_REPOS="${FINDING_REPOS:+$FINDING_REPOS, }$repo"
      # A finding means required checks exist, so an entry is stale here too:
      # left in place, it would allow the repo again once the rule is deleted
      # to clear the finding. Only a finding: the gate's remedy adds a rule,
      # and the run after it judges the entry.
      if [[ -n "$allowed" ]]; then
        STALE=$((STALE + 1))
        STALE_REPOS="${STALE_REPOS:+$STALE_REPOS, }$repo"
      fi
      add_block "FINDING: a required check will never report on PRs" "$also"
      ;;
    gate)
      add_block "$GATE_HEADING"
      ;;
    missing)
      MISSING=$((MISSING + 1))
      MISSING_REPOS="${MISSING_REPOS:+$MISSING_REPOS, }$repo"
      add_block "REQUIRED CHECKS MISSING: it runs the fleet's CI, but no required status check applies" "$also"
      ;;
    *)
      ERRORS=$((ERRORS + 1))
      ERROR_REPOS="${ERROR_REPOS:+$ERROR_REPOS, }$repo (exit $rc: $why)"
      if [[ -n "$cfg" ]]; then
        add_block "CONFIGURATION: .github/risk-paths.yml cannot be judged ($cfg)"
      else
        add_block "ERROR: not audited (exit $rc: $why)"
      fi
      ;;
  esac
  write_partial
done
if [[ -n "$UNREACHED" ]]; then
  DIGEST="$DIGEST"$'\n'"### Not audited — the audit's deadline passed"$'\n\n'"Not audited, the audit's deadline passed before they were reached: $UNREACHED"$'\n'
fi

build_notes
if [[ -n "$SKIP_NOTE" ]]; then echo "audit-required-checks-fleet: $SKIP_NOTE" >&2; fi
if [[ $TOTAL -eq 0 ]]; then
  echo "audit-required-checks-fleet: no repo left to audit" >&2
  exit 2
fi
if [[ -n "$ALLOW_NOTE" ]]; then echo "audit-required-checks-fleet: $ALLOW_NOTE" >&2; fi

GATE_NOTE_COUNT=""
if [[ $GATES -gt 0 ]]; then GATE_NOTE_COUNT=" $GATES with the review gate not required,"; fi
ISO_DATE="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
begin_out
if [[ -z "$DIGEST" ]]; then
  {
    echo "All $TOTAL repos clean. Last run: $ISO_DATE"
    if [[ -n "$SKIP_NOTE" ]]; then echo "$SKIP_NOTE"; fi
    if [[ -n "$ALLOW_NOTE" ]]; then echo "$ALLOW_NOTE"; fi
  } > "$WTARGET"
else
  {
    echo "# Required-checks audit digest"
    echo
    echo "Run: $ISO_DATE"
    echo "Fleet: $((TOTAL - NOT_REACHED)) repos audited ($CLEAN clean, $FINDINGS with findings, $MISSING with required checks missing,${GATE_NOTE_COUNT} $((ERRORS - NOT_REACHED)) could not be audited)$( [[ $NOT_REACHED -gt 0 ]] && echo ", $NOT_REACHED not reached" )"
    if [[ -n "$SKIP_NOTE" ]]; then echo "$SKIP_NOTE"; fi
    if [[ -n "$ALLOW_NOTE" ]]; then echo "$ALLOW_NOTE"; fi
    if [[ -n "$STALE_NOTE" ]]; then echo "$STALE_NOTE"; fi
    echo
    echo "$DIGEST"
  } > "$WTARGET"
fi
finish_out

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
