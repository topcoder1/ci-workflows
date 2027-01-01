#!/usr/bin/env bash
# validate-required-checks.sh — verify a repo's required-status-check contexts
# are actually produced by a workflow that triggers on pull_request.
#
# Catches the "phantom required check" class of bug: a context is in the
# branch ruleset but no workflow ever reports a status with that name on PRs,
# so PRs hang forever on a status that will never arrive.
#
# Usage:
#   validate-required-checks.sh <owner/repo> [--ruleset-name "main-protection*"]
#                                            [--branch main]
#                                            [--strict]   # exit 1 on warnings too
#
# Exit codes (audit-required-checks-fleet.sh files 1 as a finding, 5 as
# required checks missing, 6 as a review gate not required, and every other
# non-zero code as an error, so keep each one meaning one thing; the review
# gate's FAIL line can also print beside the verdict of a 1 or a 5, and the
# fleet then files the repo under the gate as well):
#   0  clean: every required context has a pull_request-triggered producer, or
#      no required_status_checks rule applies to the branch and no workflow
#      calls a topcoder1/ci-workflows reusable; and review_gate is not
#      enforce, or `review-gate` is required and pinned (see 6). The rules API
#      answers 200 `[]` for a branch no rule applies to, and that is the only
#      "no rules" it gives.
#   1  FINDING: a required context will never report on PRs (with --strict,
#      an unverified one too), always with a `==> FAIL: one or more required
#      contexts ...` line (`==> FAIL (--strict): ...` with --strict). No
#      handled path exits 1 otherwise; a bug that does (bash on an unbound
#      variable, Python on a SyntaxError) prints no FAIL line, so the fleet
#      wrapper also requires a FAIL line other than the review gate's before
#      it files a finding.
#   2  usage error (an AUDIT_RETRY_BUDGET or AUDIT_DEADLINE that is not a
#      whole number included), or gh / jq / python3 missing, or node (or
#      scripts/review-gate-mode.mjs) missing, older than 18 (the message
#      names the version found and needed) or of a version it will not say,
#      where a .github/risk-paths.yml is read (it always is when the branch,
#      or else the default branch, has one), or PyYAML missing where it decides the verdict: a required
#      review-gate's caller is judged, or no required check applies and no
#      workflow's `uses:` lines show a caller.
#   3  GitHub API error: a call failed (401, 403, 404; a 5xx or no response
#      on each of 3 tries) or answered something that is not the JSON it
#      should be, or the audit's deadline (AUDIT_DEADLINE) passed before the
#      call could start or while it ran (each gh call is cut at the deadline). stderr names the endpoint, the HTTP status and gh's
#      message, and never the response: this script treats the fleet digest
#      as public, though the workflow publishes no repo's name from it. A 404
#      is not "no rules": a private repo answers 404 to a token that cannot
#      see it. The one 404 that is not an error:
#      .github/workflows itself, when the repo's root listing (at the same
#      branch) is readable and is a listing. The directory is then absent,
#      and the repo is audited with no workflows of its own.
#   4  internal error: the validator itself failed (an uncaught Python
#      exception, or a command that failed unexpectedly), or could not read
#      a workflow that might hold the only call to a ci-workflows reusable,
#      or cannot judge the .github/risk-paths.yml it read: the file does not
#      parse (the gate's own parser, scripts/review-gate-mode.mjs), repeats a
#      key in any mapping (`1` and `0x1` too), has a carriage return that is
#      not part of a line break, makes the YAML parser warn (a key that is a
#      list or a mapping, an unknown tag; classify.mjs refuses these too), or
#      has a `review_gate` that is not exactly `shadow` or `enforce`. The gate refuses each of these, so the audit
#      cannot tell what it posts. A file that is no mapping has no key, as
#      the gate reads it. Also: a workflow no YAML loader reads, when a
#      required check has no other producer (it might be the producer), and
#      that also holds where a readable workflow matches the check but fires
#      only on other events or skips pull requests: "no producer on pull
#      requests" is never claimed beside a workflow that could not be loaded.
#      A workflow with a repeated key, which GitHub rejects, is not one of
#      these, and an external-looking check (codeql) stays a warning.
#   5  REQUIRED CHECKS MISSING: no required_status_checks rule applies to the
#      branch, yet a workflow under .github/workflows calls a
#      topcoder1/ci-workflows reusable, so the repo runs the fleet's CI with
#      nothing required: its PRs merge ungated. Always with a `==> MISSING`
#      line, which the fleet wrapper also requires (5 is jq's runtime-error
#      code too). A workflow the audit cannot read exits 3 here, never 0.
#      Where review_gate is enforce, the gate's two lines (see 6) follow the
#      MISSING line.
#   6  REVIEW GATE NOT REQUIRED: the base branch's .github/risk-paths.yml has
#      `review_gate: enforce` (the key's value is exactly `enforce`, after
#      YAML drops a comment and quotes), yet the rules do not require the
#      context `review-gate` pinned to the GitHub Actions app (integration_id
#      15368). `review-gate (shadow)` never satisfies it. Always with a
#      `==> FAIL: review_gate is enforce ...` line, which the fleet wrapper
#      also requires, after a line that names the file read and the two ways
#      out (require the pinned check, or, rolling the gate back, set the mode
#      to shadow or remove it). A finding (1) outranks it: with both, the
#      exit is 1 and both FAIL lines print. So does 5: with no required check
#      at all, the caller scan runs first, and a repo that runs the fleet's
#      CI exits 5 with the MISSING line and then the gate's (6 there hid
#      MISSING, and requiring review-gate, its remedy, would have switched
#      MISSING off for good, since a rule then applies). So with no required
#      check, 6 means no workflow calls a topcoder1/ci-workflows reusable,
#      the gate's caller included. The audited branch's file decides; only
#      when it has none (404) is the default branch's read, as the gate does,
#      and a 404 there too is a repo with no such file: no `review_gate`,
#      nothing changes. Only a file that comes back as `encoding: base64`
#      with its content and no text in it is a file with no key.
#      A risk-paths.yml the audit cannot judge is never read as "not
#      enforce": a GitHub API error, an answer that is not base64 content
#      (a submodule, a file over 1 MB), or content whose decoded bytes are not
#      as many as its stated `size` exits 3, node missing exits 2, and everything else exit 4 lists.
#
# What it checks for each context, against the audited repo's workflows as
# the audited branch holds them (dotfiles included) and the central
# ci-workflows repo's at its default branch:
#   - finds the workflow whose top-level `name:` matches the prefix before " / "
#     (or any workflow if the context has no slash)
#   - finds a job inside it whose `name:` matches the part after " / " (or the
#     whole context if no slash)
#   - confirms that workflow's `on:` block includes `pull_request`
#   - the context `review-gate` has no job of that name: the reusable
#     topcoder1/ci-workflows/.github/workflows/review-gate.yml posts it. It is
#     credited only for a workflow that EQUALS the review-gate caller template
#     (the review-gate caller template) but for three holes with
#     closed domains and one pair of lines it may add (publish_status, below),
#     else the line names the file and the first path where it
#     differs and what the template has there (never a value from the file).
#     The risk-paths.yml read (see exit 6) has `review_gate` exactly `enforce`
#     (shadow posts `review-gate (shadow)`, no key or no file posts nothing).
#     The workflow is read as GitHub reads YAML (`on:` and `"on":` are the
#     trigger key; `true:`, `yes:`, merge keys and tags are not), repeats no
#     key, has no anchor, alias, tag or directive, and raises no error while
#     it is read (any error refuses a would-be caller, naming the error's
#     type, and skips an unrelated file). The three holes: the ref after the
#     reusable's `@` (any non-empty ref with no blanks; owner and repo in any
#     case, the path exactly); `on.schedule`, exactly one `<minute> */3 * * *`
#     (minute 0-59); `codex_classes`, a literal naming exactly blocked,
#     sensitive and standard. The template has no `codex_paths_ignore` input,
#     so a caller that passes one is refused, naming the input. The file must be
#     .github/workflows/review-gate.yml: the same content under another path
#     is refused, naming the path, and it must be a regular file in the
#     workflows listing (`type: file`): a symlink, submodule or directory of
#     that name is refused naming the path, and never fetched (a listing
#     entry with no type is a malformed answer, exit 3). GitHub lists an
#     in-repository symlink as `file` and answers its read with the target's
#     content, so git's tree decides: the branch is resolved to one commit sha
#     (commits/<ref>), every read of the verdict uses that sha, and the caller
#     is credited only when git/trees/<sha>:.github/workflows lists it with
#     mode 100644 or 100755 and the contents answer's sha is the entry's;
#     mode 120000, 160000 or 040000, a missing entry or another sha refuses it
#     naming the path. A failed or malformed commit or tree read is exit 3.
#     Workflow files are decoded as strict UTF-8: a file that is not valid
#     UTF-8 is unreadable, never repaired into text that is credited.
#     Event lists `types` and `workflow_run.workflows`
#     compare as sets; everything else exactly, with no key extra or missing.
#     The block that does the comparing is self-contained, so another copy of
#     this validator can carry the same rule. On a branch that is not the
#     default one, the default branch needs a credited caller too:
#     workflow_run and schedule run its copy. Of several callers, any one
#     that is credited credits the check.
#   - the context `review-gate (shadow)` is always a finding: the gate posts
#     it only while review_gate is shadow, and stops at enforce
#
# Limitations (v1):
#   - Reports `unverified` (warning, not error) for contexts that look like
#     external services (Semgrep cloud, CodeQL, etc.) since their workflows
#     may live outside this repo. Use --strict to fail on warnings too.
#   - Caller workflows (`uses: org/repo/.github/workflows/foo.yml@ref`) are
#     resolved via gh API into the central ci-workflows repo when possible.
#   - The review-gate caller's ref is not resolved: a ref that names no
#     review-gate.yml in topcoder1/ci-workflows still counts. The template
#     pins @main, and resolving it would cost a call per caller.
#   - A check that classic branch protection requires is not seen: the rules
#     API lists rulesets only.

set -Eeuo pipefail
# A command that fails unexpectedly would otherwise end the script with its own
# status, and that is often 1: the code that means FINDING. Report it as an
# internal error instead. -E carries the trap into functions and $(...); inside
# a subshell it only passes the status up, because bash 3.2 (macOS /bin/bash)
# also fires it for a failure an `if` around the $(...) already handles.
# (Invoked by the trap, which shellcheck does not count as a call.)
# shellcheck disable=SC2329
on_err() {
  local rc=$?
  (( BASH_SUBSHELL == 0 )) || exit "$rc"
  [[ $rc -eq 4 ]] || echo "  internal error: a command failed unexpectedly (exit $rc, line ${BASH_LINENO[0]})" >&2
  exit 4
}
trap on_err ERR

REPO="${1:-}"
RULESET_NAME_GLOB="main-protection*"
BRANCH="main"
STRICT=0

if [[ -z "$REPO" ]]; then
  echo "Usage: $0 <owner/repo> [--ruleset-name <glob>] [--branch <name>] [--strict]" >&2
  exit 2
fi
shift || true
while [[ $# -gt 0 ]]; do
  # A value flag given last would trip `set -u` on "$2", and bash exits 1 there.
  if [[ "$1" == --ruleset-name || "$1" == --branch ]] && [[ $# -lt 2 ]]; then
    echo "$1 needs a value" >&2
    exit 2
  fi
  case "$1" in
    --ruleset-name) RULESET_NAME_GLOB="$2"; shift 2 ;;
    --branch) BRANCH="$2"; shift 2 ;;
    --strict) STRICT=1; shift ;;
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
done

# The retry limits are read by bash arithmetic: a value that is not a whole
# number (or one with a leading zero, which bash reads as octal) would break it
# or read as another number. Refused here, before any call.
for limit in AUDIT_RETRY_BUDGET AUDIT_DEADLINE; do
  limit_value="${!limit-}"
  if [[ -n "$limit_value" && ! "$limit_value" =~ ^(0|[1-9][0-9]{0,11})$ ]]; then
    echo "$limit must be a whole number (digits only, no leading zero)" >&2
    exit 2
  fi
done

command -v gh >/dev/null || { echo "gh CLI required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq required" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 required" >&2; exit 2; }
command -v perl >/dev/null || { echo "perl required (it times out each gh call at the audit's deadline)" >&2; exit 2; }

echo "==> Validating required status checks for $REPO (branch: $BRANCH)"

# Scratch space: workflow contents, and gh's stderr from the last API call.
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# A stop (INT, TERM, HUP) reaches the child `lim` runs in a group of its own:
# bash defers a trap while it waits on a foreground child (and on $(...)), so
# `lim` waits on its child with `wait`, which a trapped signal interrupts, and
# this handler passes the stop on and leaves with 128 plus the signal.
# The one rule for printing repo-derived text that could forge or hide a line:
# every character of the Unicode categories Cc (C0, DEL, C1), Cf (the
# bidirectional overrides and isolates among them), Zl and Zp is printed as
# \uXXXX, and the text then shows as a quoted string; other text is as it is.
# Used by the bash step that lists the contexts and by the Python step, so
# the two cannot differ.
cat > "$TMP/ctxesc.py" <<'PY'
import json, sys, unicodedata

def _bad(ch):
    return unicodedata.category(ch) in ("Cc", "Cf", "Zl", "Zp")

def esc(text):
    if not any(_bad(ch) for ch in text):
        return text
    out = ['"']
    for ch in text:
        n = ord(ch)
        if ch in '"\\':
            out.append("\\" + ch)
        elif _bad(ch):
            if n > 0xFFFF:
                n -= 0x10000
                out.append("\\u%04x\\u%04x" % (0xD800 + (n >> 10), 0xDC00 + (n & 0x3FF)))
            else:
                out.append("\\u%04x" % n)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)

if __name__ == "__main__":
    for name in json.load(sys.stdin):
        print(esc(name))
PY
LIM_PID=""
on_signal() {
  if [[ -n "$LIM_PID" ]]; then
    kill -TERM "$LIM_PID" 2> /dev/null || true
    wait "$LIM_PID" 2> /dev/null || true
  fi
  exit "$1"
}
trap 'on_signal 143' TERM
trap 'on_signal 130' INT
trap 'on_signal 129' HUP

# Every GitHub read goes through api_get, which fails CLOSED. `gh api` prints
# an HTTP error's JSON body to STDOUT and exits 1, even with --jq (gh 2.97.0:
# a 401 prints the 5-line {"message": "Bad credentials", ...} body). The old
# `2>/dev/null || true` fed that body to the rules filter, and jq died with
# its runtime-error code 5 on every topcoder1 repo in run 38234284948. The
# old `|| echo '[]'` on the contents calls turned the same failure into "no
# workflows", which reads as a missing producer: a false finding.
#
# On success the body is in $API_BODY. On failure the endpoint, the HTTP
# status and gh's message go to stderr and the script exits 3; with
# --allow-404 a 404 returns 1 instead, for the caller to settle. Call it as a
# plain command, never inside $(...): its exit would end only that subshell.
#
# A server error (5xx) or no response at all is tried 3 times, 5 s and then
# 10 s apart, as this repo's workflows retry gh; one blip would otherwise
# file the repo as an ERROR for the week. A 4xx answers the same again and is
# never retried. After the third try the call fails closed, as above. The
# retries are bounded: AUDIT_RETRY_BUDGET (default 6) in all for one run. And
# AUDIT_DEADLINE, an epoch time the fleet script sets, bounds every call: past
# it no request starts (exit 3 at the next call) and no retry waits.
#
# Error output names the endpoint and the status, never the response, which
# can hold a private repo's content and would land in the public digest. So
# no call here passes --jq: when gh's filter fails, gh's own error quotes part
# of the response (gh 2.97.0, a directory read with --jq .content:
# `expected an object but got: array ([{"_links":{"git":"https: ...])`).

# deadline_stop <what> <how>: the run ends at the audit's deadline (exit 3).
# The validator's own stdout line `==> DEADLINE` is what the fleet reads as
# "not reached".
deadline_stop() {
  echo "==> DEADLINE: the audit's deadline has passed"
  echo "  API error: $1 $2: the audit's deadline has passed" >&2
  exit 3
}

# lim <command> [args...]: runs the command under a limit of the seconds left
# before AUDIT_DEADLINE (at least 1), and stops it when they run out: exit 142.
# A plain `alarm` cannot do this: gh is a Go program, and Go catches SIGALRM
# and carries on, so a stalled gh outlived its alarm. So the command runs as a
# child in a process group of its own, and the wrapper terminates the whole
# group (TERM, then KILL when it is still alive half a second later). The
# wrapper does the same, and exits 128 plus the signal, when it is sent INT,
# TERM or HUP, and when the validator itself is gone (the child's group is not
# the validator's, so a kill of the validator's own group or pid would never
# reach it): it looks for the validator's pid ($$) every 0.1 s at most, and
# returns within milliseconds of its child's exit (SIGCHLD cuts the sleep, and
# the sleep starts at 2 ms and doubles up to 0.1 s). The child keeps
# stdin, stdout and stderr; its own exit status is passed on (a child killed by
# a signal is 128 plus it, as bash reports). perl, not `timeout`, because
# macOS bash 3.2 has none. With no AUDIT_DEADLINE there is no alarm.
lim() {
  local left=0
  if [[ -n "${AUDIT_DEADLINE:-}" ]]; then
    left=$(( AUDIT_DEADLINE - $(date +%s) ))
    [[ $left -ge 1 ]] || left=1
  fi
  perl -e 'use POSIX ":sys_wait_h"; my ($t, $owner) = (shift, shift); my $pid = fork; exit 127 unless defined $pid; if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 } my $stop = sub { my ($code) = @_; kill "TERM", -$pid; for (1 .. 10) { select(undef, undef, undef, 0.05); waitpid($pid, WNOHANG); last unless kill(0, -$pid) } kill "KILL", -$pid; exit $code }; $SIG{ALRM} = sub { $stop->(142) }; $SIG{INT} = sub { $stop->(130) }; $SIG{HUP} = sub { $stop->(129) }; $SIG{TERM} = sub { $stop->(143) }; $SIG{CHLD} = sub { }; alarm $t if $t; my $wait = 0.002; while (1) { if (waitpid($pid, WNOHANG) == $pid) { my $s = $?; exit($s & 127 ? 128 + ($s & 127) : $s >> 8) } $stop->(143) unless kill(0, $owner); select(undef, undef, undef, $wait); $wait = $wait * 2 > 0.1 ? 0.1 : $wait * 2 }' "$left" "$$" "$@" <&0 &
  LIM_PID=$!
  local rc=0
  wait "$LIM_PID" || rc=$?
  LIM_PID=""
  return "$rc"
}
# shown_endpoint <endpoint>: the endpoint as it may be printed. A workflow
# file name is the audited repo's own text, and percent-encoding hides
# nothing, so it is shown only when it passes the plain-name filter (an
# encoded plain name is itself, since @uri leaves exactly [A-Za-z0-9_.~-]
# alone); anything else is the fixed phrase. Every line that prints an
# endpoint goes through it.
shown_endpoint() {
  local e="$1" head tail name rest=""
  case "$e" in
    */contents/.github/workflows/*)
      head="${e%%/contents/.github/workflows/*}/contents/.github/workflows/"
      tail="${e#*/contents/.github/workflows/}"
      name="${tail%%\?*}"
      if [[ "$tail" == *\?* ]]; then rest="?${tail#*\?}"; fi
      if [[ ! "$name" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then name="(a file with an unusual name)"; fi
      printf '%s%s%s' "$head" "$name" "$rest" ;;
    *) printf '%s' "$e" ;;
  esac
}
API_BODY=""
RETRIES_LEFT="${AUDIT_RETRY_BUDGET:-6}"
api_get() { # [--allow-404] <endpoint> [extra gh api args...]
  local allow_404="" endpoint status try
  if [[ "$1" == --allow-404 ]]; then
    allow_404=1
    shift
  fi
  endpoint="$1"
  shift
  for try in 1 2 3; do
    # Past the deadline no request starts: the call fails closed now (exit 3),
    # whatever it would have been, so a slow API cannot carry the run past
    # its timeout before the fleet writes its digest.
    if [[ -n "${AUDIT_DEADLINE:-}" ]] && [[ $(date +%s) -ge $AUDIT_DEADLINE ]]; then
      deadline_stop "GET $(shown_endpoint "$endpoint")" "not sent"
    fi
    # Every call runs under lim, the seconds left before the deadline: a slow
    # request, and the pages --paginate fetches, end with it.
    gh_rc=0
    # lim is called in this shell (output to a file), never inside $(...), so a
    # stop sent to the validator reaches it.
    lim gh api "$endpoint" "$@" > "$TMP/gh.out" 2> "$TMP/gh.err" || gh_rc=$?
    API_BODY=$(cat "$TMP/gh.out")
    if [[ $gh_rc -eq 0 ]]; then
      return 0
    fi
    if [[ $gh_rc -eq 142 && -n "${AUDIT_DEADLINE:-}" ]]; then
      deadline_stop "GET $(shown_endpoint "$endpoint")" "not completed"
    fi
    status=$(grep -oE 'HTTP [0-9]{3}' "$TMP/gh.err" | tail -n 1 || true)
    case "$status" in
      "" | "HTTP 5"[0-9][0-9]) ;;
      *) break ;;
    esac
    # Retries are bounded: a budget per run (RETRIES_LEFT) and, when the
    # fleet passes one, a deadline (AUDIT_DEADLINE, epoch seconds) past which
    # nothing waits. Out of either, the call fails closed now (exit 3), so the
    # fleet job always finishes inside its timeout and writes its digest.
    if [[ $try -lt 3 ]]; then
      if [[ $RETRIES_LEFT -le 0 ]] || { [[ -n "${AUDIT_DEADLINE:-}" ]] && [[ $(( $(date +%s) + try * 5 )) -ge $AUDIT_DEADLINE ]]; }; then
        break
      fi
      RETRIES_LEFT=$((RETRIES_LEFT - 1))
      echo "  API retry: GET $(shown_endpoint "$endpoint") failed (${status:-no HTTP status}); trying again in $((try * 5)) s" >&2
      sleep $((try * 5)) &
      LIM_PID=$!
      wait "$LIM_PID" || true
      LIM_PID=""
    fi
  done
  if [[ -n "$allow_404" && "$status" == "HTTP 404" ]]; then
    return 1
  fi
  echo "  API error: GET $(shown_endpoint "$endpoint") failed (${status:-no HTTP status})" >&2
  # gh may quote the URL it was given: the workflow file name in it goes too.
  err_text=$(cat "$TMP/gh.err")
  case "$endpoint" in
    */contents/.github/workflows/*)
      enc_name="${endpoint#*/contents/.github/workflows/}"
      enc_name="${enc_name%%\?*}"
      if [[ -n "$enc_name" && ! "$enc_name" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
        err_text="${err_text//"$enc_name"/(a file with an unusual name)}"
      fi ;;
  esac
  printf '%s\n' "$err_text" | sed 's/^/    /' >&2
  if [[ "$status" == "HTTP 404" ]]; then
    echo "    (a 404 is also what a private repo answers to a token that cannot see it)" >&2
  fi
  exit 3
}

# uri <value>: <value> percent-encoded, all but `/`, to go into the endpoint
# of a gh api call. gh parses the endpoint as a URL, so a value spliced in as
# it is can read something else: gh never sends what follows a `#`, a `?`
# starts the query, and a `%` that starts no %XX escape fails inside gh
# before anything is sent, while GitHub decodes any %XX that is left.
# `--branch release#2` read release's rules, and a workflow file named
# `ci#2.yml` was read as `ci`. A `/` is sent as it is, so a branch with one
# reads exactly as it always did. Call it in an assignment: inside a
# command's arguments its failure would not stop the command.
uri() {
  jq -rn --arg v "$1" '$v | @uri | split("%2F") | join("/")'
}

# default_branch: the repo's default branch in $DEFAULT_BRANCH, read once from
# GET /repos/<owner>/<repo>. An answer that names none exits 3, echoing none
# of it. Call it as a plain command, like api_get.
DEFAULT_BRANCH=""
default_branch() {
  if [[ -n "$DEFAULT_BRANCH" ]]; then
    return 0
  fi
  api_get "/repos/$REPO"
  if ! DEFAULT_BRANCH=$(jq -er 'if type == "object" and (.default_branch | type) == "string" and .default_branch != ""
      then .default_branch else error("no default branch") end' 2>/dev/null <<< "$API_BODY"); then
    DEFAULT_BRANCH=""
    echo "  API error: GET /repos/$REPO did not answer a default branch" >&2
    exit 3
  fi
}

# resolve_commit <ref>: the commit sha the ref names now, in $COMMIT_SHA. A
# verdict reads one commit, never the moving branch: every read of the audited
# branch (the risk file, the workflows listing, the gate caller's tree and
# content) uses the sha resolved here, so a push between two calls cannot mix
# two commits. A failed or malformed answer exits 3. Call it as a plain command.
COMMIT_SHA=""
resolve_commit() {
  api_get "/repos/$REPO/commits/$(uri "$1")"
  if ! COMMIT_SHA=$(jq -er 'if type == "object" and (.sha | type) == "string" and (.sha | test("^[0-9a-f]{40,64}$"))
      then .sha else error("no sha") end' 2>/dev/null <<< "$API_BODY"); then
    COMMIT_SHA=""
    echo "  API error: GET /repos/$REPO/commits/$(uri "$1") did not answer a commit sha" >&2
    exit 3
  fi
}
BRANCH_SHA=""
DEFAULT_SHA=""

# 1. Fetch ruleset for the branch and pull required contexts.
#    Use the branch-rules endpoint (lists rulesets that apply to a branch),
#    then filter to the matching ruleset name. It pages its answer, 30 rules
#    a page, and the required_status_checks rule can be on any page: read
#    without --paginate, one past page 1 was never seen, and the branch passed
#    as having no required checks. gh 2.97.0 prints every page as one array;
#    its help, and older gh, describe an array per page. `jq -s add` merges
#    either into one list, once every page is an array: `add` takes a null
#    page for nothing at all, so a null page would merge away unseen.
RULES_ENDPOINT="/repos/$REPO/rules/branches/$(uri "$BRANCH")"
api_get "$RULES_ENDPOINT" --paginate
# An array of rule objects, each with a string type, whose
# required_status_checks rules each list their checks as objects with a
# non-empty string context, or exit 3: the filter below must never run on
# anything else. A rule missing its type or its list would read as no
# required checks, a clean pass. The check runs on the merged pages, because
# `jq -e` given several values goes by the last one only. `[]` (no rule
# applies) passes and exits 0 further down.
if ! RULESET_DATA=$(jq -cs 'if all(.[]; type == "array") then add else error("a page is not a list") end' 2>/dev/null <<< "$API_BODY") ||
  ! jq -e '
    type == "array" and all(.[]; type == "object" and (.type | type) == "string")
    and all(.[] | select(.type == "required_status_checks");
      (.parameters.required_status_checks | type) == "array"
      and all(.parameters.required_status_checks[];
        type == "object" and (.context | type) == "string" and .context != ""))
  ' >/dev/null 2>&1 <<< "$RULESET_DATA"; then
  echo "  API error: GET $RULES_ENDPOINT did not answer a valid list of rules" >&2
  exit 3
fi
# The required contexts stay a JSON array from here to every consumer (the
# count, the printed list, the Python step): as text, one name per line, a name
# with a newline or a lone CR would read as two, and `echo` would swallow a name
# like `-n`.
CONTEXTS_JSON=$(jq -c '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]?.context] | unique' <<< "$RULESET_DATA")
CTX_N=$(jq 'length' <<< "$CONTEXTS_JSON")

# The review gate. A repo opts in through its BASE branch's
# .github/risk-paths.yml key `review_gate:`, read exactly as the gate reads
# it: `shadow` posts `review-gate (shadow)`, `enforce` posts `review-gate`,
# and with no key, or no file, the gate posts nothing. `enforce` means the
# rules must require `review-gate` pinned to the GitHub Actions app. Read
# here, before the no-required-checks exit, because it applies to that case
# too.
#
# The audited branch's file decides. Only a missing one (404) falls back to
# the default branch's, as the gate itself does; a file that exists decides
# alone, with or without the key. A 404 reads as "no file" safely only
# because every path after this one calls dump_workflows, whose root-listing
# check proves the token can read the repo's contents (a private repo answers
# 404 to a token that cannot): a reorder that skipped it would fail open.
#
# A file the audit cannot judge is never "not enforce": a failed read exits
# 3; a file that does not parse, repeats a key in any mapping, has a lone
# carriage return (the gate's own reader, scripts/review-gate-mode.mjs,
# refuses each), or has a review_gate that is not exactly `shadow` or
# `enforce` (the gate refuses it) exits 4. A file that is no mapping has no
# key. None of the file's content is printed: the digest is public.
GATE_CTX="review-gate"
GATE_INTEGRATION_ID=15368
GATE_REUSABLE="topcoder1/ci-workflows/.github/workflows/review-gate.yml"
GATE_FAIL="==> FAIL: review_gate is enforce but review-gate is not required and pinned to GitHub Actions (15368)"
GATE_MODE=none # none (no key, or no file), shadow or enforce
RISK_LABEL="$BRANCH's .github/risk-paths.yml"
resolve_commit "$BRANCH"
BRANCH_SHA="$COMMIT_SHA"
RISK_ENDPOINT="/repos/$REPO/contents/.github/risk-paths.yml?ref=$BRANCH_SHA"
RISK_FOUND=0
if api_get --allow-404 "$RISK_ENDPOINT"; then
  RISK_FOUND=1
else
  default_branch
  if [[ "$DEFAULT_BRANCH" != "$BRANCH" ]]; then
    resolve_commit "$DEFAULT_BRANCH"
    DEFAULT_SHA="$COMMIT_SHA"
    RISK_ENDPOINT="/repos/$REPO/contents/.github/risk-paths.yml?ref=$DEFAULT_SHA"
    if api_get --allow-404 "$RISK_ENDPOINT"; then
      RISK_FOUND=1
      # shellcheck disable=SC2089 # display text: its apostrophe is meant literally
      RISK_LABEL="$DEFAULT_BRANCH's .github/risk-paths.yml ($BRANCH has none)"
    fi
  fi
fi
if [[ $RISK_FOUND -eq 1 ]]; then
  # The answer is read by scripts/review-gate-mode.mjs, which applies the
  # gate's own steps with the gate's own YAML parser (the vendored yaml@2 the
  # gate and classify.mjs use), so the three cannot read the file differently
  # (PyYAML read `%YAML 1.1` merge keys, `1` and `0x1`, and a lone CR or U+0085
  # as line breaks another way). Content that did not come back (a file over
  # 1 MB, a submodule answer, size 0 with no content) exits 3, never "no key".
  # Node is read here only: the mode is judged only when a file exists.
  MODE_HELPER="${REVIEW_GATE_MODE_HELPER:-$(dirname -- "$0")/review-gate-mode.mjs}"
  if ! command -v node > /dev/null || [[ ! -f "$MODE_HELPER" ]]; then
    echo "  node and $(basename -- "$MODE_HELPER") are required to read $RISK_LABEL for its review_gate key" >&2
    exit 2
  fi
  # The helper needs node 18 or newer (Object.hasOwn is 16.9; 18 is the oldest
  # the selftest checks the declared minimum). An older node would fail on it and file every repo
  # that has a risk file as an internal error. A version string that is not a
  # version is not printed.
  node_re='^v([0-9]+)\.[0-9]+\.[0-9]+(-[A-Za-z0-9.+-]{1,40})?$'
  node_version=$(node --version < /dev/null 2> /dev/null || true)
  if [[ ! "$node_version" =~ $node_re ]]; then
    echo "  could not read node's version (node --version), which must be 18 or newer to read $RISK_LABEL" >&2
    exit 2
  elif [[ ${BASH_REMATCH[1]} -lt 18 ]]; then
    echo "  node $node_version is too old to read $RISK_LABEL: scripts/review-gate-mode.mjs needs node 18 or newer" >&2
    exit 2
  fi
  printf '%s' "$API_BODY" > "$TMP/risk-answer.json"
  # The helper answers with one fixed word and an exit code, and nothing it
  # writes to stderr is shown: yaml quotes the file's text in its messages and
  # warnings, and this output is public. The words map to the messages here.
  gate_rc=0
  lim node -- "$MODE_HELPER" "$TMP/risk-answer.json" < /dev/null > "$TMP/gate.out" 2> /dev/null || gate_rc=$?
  GATE_MODE=$(cat "$TMP/gate.out")
  gate_cannot="  internal error: $RISK_LABEL"
  gate_tail=", so the audit cannot tell what the gate posts"
  # config_stop <word>: an expected refusal of the audited repo's own
  # configuration. The stdout line `==> CONFIG: <word>` (a fixed word, nothing
  # from the repo) tells the fleet this is not a crash of the validator.
  config_stop() {
    echo "==> CONFIG: $1"
    exit 4
  }
  case "$gate_rc:$GATE_MODE" in
    0:enforce | 0:shadow | 0:none) ;;
    142:*)
      deadline_stop "the read of $RISK_LABEL" "not completed" ;;
    3:content)
      echo "  API error: GET $RISK_ENDPOINT did not answer base64 file content" >&2
      exit 3 ;;
    3:size)
      echo "  API error: GET $RISK_ENDPOINT answered content that is not as many bytes as its stated size (a file over 1 MB comes back without content)" >&2
      exit 3 ;;
    4:cr)
      echo "$gate_cannot has a carriage return that is not part of a line break, which the gate refuses$gate_tail" >&2
      config_stop cr ;;
    4:duplicate)
      echo "$gate_cannot repeats a key, which the gate's YAML parser refuses$gate_tail" >&2
      config_stop duplicate ;;
    4:yaml)
      echo "$gate_cannot cannot be read as YAML$gate_tail" >&2
      config_stop yaml ;;
    4:warning)
      echo "$gate_cannot makes the YAML parser warn, which classify.mjs refuses$gate_tail" >&2
      config_stop warning ;;
    4:value)
      echo "  internal error: review_gate in $RISK_LABEL is neither shadow nor enforce, a value the gate refuses$gate_tail" >&2
      config_stop value ;;
    *)
      echo "  internal error: the risk-paths scan failed (exit $gate_rc)" >&2
      exit 4 ;;
  esac
fi
GATE_BAD=0
gate_required() { jq -e --arg c "$GATE_CTX" 'any(.[]; . == $c)' > /dev/null 2>&1 <<< "$CONTEXTS_JSON"; }
echo '[]' > "$TMP/lookalikes.json"
if [[ "$GATE_MODE" == enforce ]]; then
  GATE_PINNED=$(echo "$RULESET_DATA" | jq -r --arg ctx "$GATE_CTX" --argjson id "$GATE_INTEGRATION_ID" \
    '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]
      | select(.context == $ctx and .integration_id == $id)] | length')
  if [[ "$GATE_PINNED" == 0 ]]; then GATE_BAD=1; fi
  # Every applicable entry for the context counts, not the deduplicated name:
  # one pinned to another app can never be satisfied by the gate's check (an
  # unpinned one can: the gate's check satisfies it), and every PR would wait
  # on it. The app ids are numbers, safe for the public digest.
  GATE_OTHER_APPS=$(echo "$RULESET_DATA" | jq -r --arg ctx "$GATE_CTX" --argjson id "$GATE_INTEGRATION_ID" \
    '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]
      | select(.context == $ctx and .integration_id != null and .integration_id != $id)
      | .integration_id | if type == "number" then tostring else "not a number" end] | unique | join(", ")')
  if [[ -n "$GATE_OTHER_APPS" ]]; then GATE_BAD=1; fi
  # A required name that is review-gate but for what surrounds it (blanks, any
  # control or other non-alphanumeric character) or for letter case is one the
  # gate never posts (GitHub compares names exactly), so every PR would wait on
  # it, and it must not be read as the gate's own requirement. ONE predicate,
  # here, makes the set; GATE_BAD and the Python step's filter both use it.
  echo "$RULESET_DATA" | jq -c --arg ctx "$GATE_CTX" \
    '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context
      | select(. != $ctx and ((gsub("^[^A-Za-z0-9]+|[^A-Za-z0-9]+$"; "") | ascii_downcase) == $ctx))] | unique' \
    > "$TMP/lookalikes.json"
  GATE_LOOKALIKE=$(jq 'length' "$TMP/lookalikes.json")
  if [[ "$GATE_LOOKALIKE" != 0 ]]; then GATE_BAD=1; fi
fi
# Printed before the FAIL line: requiring the check is one way out; during a
# rollback (the rule goes first, then the mode, in a later PR) it would undo
# the rollback, so the line names the other way too.
GATE_NOTE="  review_gate is enforce in $RISK_LABEL: require review-gate in the rules for $BRANCH, pinned to GitHub Actions ($GATE_INTEGRATION_ID), or, when rolling the gate back, set review_gate to shadow or remove it"
if [[ "${GATE_LOOKALIKE:-0}" != 0 ]]; then
  GATE_NOTE="  a required context differs from review-gate only in blanks, other characters around it that are not letters or digits, or letter case, so the gate's check can never satisfy it and every PR would wait on it: require review-gate exactly, pinned to GitHub Actions ($GATE_INTEGRATION_ID)
$GATE_NOTE"
fi
if [[ -n "${GATE_OTHER_APPS:-}" ]]; then
  GATE_NOTE="  review-gate is also required pinned to another app (id $GATE_OTHER_APPS), which the gate's check can never satisfy, so every PR would wait on it: remove that requirement or pin it to GitHub Actions ($GATE_INTEGRATION_ID)
$GATE_NOTE"
fi

# 2. List workflow files in target repo + the central ci-workflows reusable
#    workflows. Cache contents in a temp dir so we don't hammer the API.
#    Any failure exits 3: a workflow the audit could not read must never
#    count as a workflow that does not exist.
#    The audited repo's workflows are read at the audited branch (a third
#    argument, the ref), as GitHub runs that branch's copy for its PRs: read
#    at the default branch, one branch's rules were judged against another
#    branch's producers. The central repo's are read at its default branch.
dump_workflows() { # repo, out_dir[, commit sha[, branch name]]
  local repo="$1"
  local out_dir="$2"
  mkdir -p "$out_dir"
  # The cache files carry names this script makes (f1.yml, f2.yml...), never the
  # repo's: on a case- or normalization-insensitive volume (macOS's default),
  # `Review-Gate.yml` and `review-gate.yml` would share one file. The repo's
  # own name travels as data beside them, in .names.json.
  echo '{}' > "$out_dir/.names.json"
  local cache_n=0 cache
  local f content endpoint q="" at=""
  if [[ -n "${3:-}" ]]; then
    q="?ref=$3"
    at=" on ${4:-$3}"
  fi
  endpoint="/repos/$repo/contents/.github/workflows$q"
  if ! api_get --allow-404 "$endpoint"; then
    # 404: no workflows directory, which is a state to audit (its required
    # checks have no producer here). But a private repo also answers 404 to a
    # token that cannot read its contents, and the rules call above proves
    # only that the token sees the repo. So the directory counts as absent
    # only if the root listing, at the same ref, is readable; api_get exits 3
    # if it is not. And only if it answers a listing: an empty answer, `{}`
    # or `[]` proves nothing, and a repo with no workflows and no required
    # checks is clean.
    api_get "/repos/$repo/contents$q"
    if ! jq -e 'type == "array" and length > 0 and all(.[]; type == "object")' >/dev/null 2>&1 <<< "$API_BODY"; then
      echo "  API error: GET /repos/$repo/contents$q did not answer a directory listing" >&2
      exit 3
    fi
    echo "  $repo has no .github/workflows directory$at"
    return 0
  fi
  # An array of entries, or exit 3: `.[]` over `{}` yields nothing, which
  # would read as an empty directory and so as a missing producer.
  if ! jq -e 'type == "array" and all(.[]; type == "object" and (.type | type) == "string")' >/dev/null 2>&1 <<< "$API_BODY"; then
    echo "  API error: GET $(shown_endpoint "$endpoint") did not answer a directory listing" >&2
    exit 3
  fi
  mark_type() { # name, kind: record why a workflow file is no regular file
    jq -c --arg n "$1" --arg t "$2" '.[$n] = $t' "$out_dir/.types.json" > "$out_dir/.types.tmp"
    mv -- "$out_dir/.types.tmp" "$out_dir/.types.json"
  }
  tree_file="$out_dir.tree.json"
  rm -f -- "$tree_file"
  if [[ -n "${3:-}" ]]; then
    # The workflow files of the audited repo are the entries of git's tree at
    # the one resolved commit, not the contents listing: the listing stops at
    # 1000 entries, and calls an in-repository symlink a `file` and answers
    # its read with the target's content, though GitHub runs no workflow from
    # a symlink. `git/trees/<sha>:.github/workflows` gives each entry its mode:
    # only 100644 and 100755 are files; a symlink (120000), submodule (160000)
    # or directory (040000) produces nothing, and the gate caller among them
    # is refused by name (see not_regular). Each file's contents answer must
    # carry the tree entry's sha. A truncated tree is exit 3, as is a failed or
    # malformed read, so a workflow the audit could not list never reads as a
    # workflow that is absent. (The directory's existence was settled above.)
    # The listing still has to be a well-formed answer (a malformed one is exit
    # 3), and what it says of an entry (a symlink, a submodule...) refuses that
    # entry too: the tree is the authority for which files exist, never a
    # reason to credit one the listing calls anything but a file.
    if ! jq -e 'type == "array" and all(.[]; type == "object" and (.type | type) == "string")' >/dev/null 2>&1 <<< "$API_BODY"; then
      echo "  API error: GET $(shown_endpoint "$endpoint") did not answer a directory listing" >&2
      exit 3
    fi
    listed_gate=no
    if jq -e 'any(.[]; .name == "review-gate.yml")' > /dev/null 2>&1 <<< "$API_BODY"; then listed_gate=yes; fi
    # Through a file, never an argument: it grows with the repo's directory.
    jq -c 'map(select(.name | endswith(".yml") or endswith(".yaml")) | {key: .name, value: .type}) | from_entries' <<< "$API_BODY" > "$out_dir/.listing-types.json"
    tree_endpoint="/repos/$repo/git/trees/$3%3A.github/workflows"
    api_get "$tree_endpoint"
    if ! jq -e 'type == "object" and (.tree | type) == "array"
        and all(.tree[]; type == "object" and (.path | type) == "string" and (.mode | type) == "string" and (.sha | type) == "string" and (.type | type) == "string")' \
      >/dev/null 2>&1 <<< "$API_BODY"; then
      echo "  API error: GET $tree_endpoint did not answer a directory tree" >&2
      exit 3
    fi
    # `truncated` must be there, as a boolean: a missing one read as "not
    # truncated" would turn an answer with no tree into an empty directory.
    if ! jq -e '.truncated | type == "boolean"' > /dev/null 2>&1 <<< "$API_BODY"; then
      echo "  API error: GET $tree_endpoint did not answer a directory tree" >&2
      exit 3
    fi
    if ! jq -e '.truncated == false' > /dev/null 2>&1 <<< "$API_BODY"; then
      echo "  API error: GET $tree_endpoint did not answer a complete directory tree" >&2
      exit 3
    fi
    printf '%s\n' "$API_BODY" > "$tree_file"
    jq -c '[.tree[] | select(.path | endswith(".yml") or endswith(".yaml"))
        | {key: .path, value: (if (.mode == "100644" or .mode == "100755") and .type == "blob" then "file"
            elif .mode == "120000" then "tree-symlink" elif .mode == "160000" then "tree-submodule"
            elif .mode == "040000" then "tree-dir" else "tree-mode" end)}] | from_entries
        | with_entries(if .value == "file" and ($l[0][.key] // "file") != "file" then .value = $l[0][.key] else . end)' \
      --slurpfile l "$out_dir/.listing-types.json" "$tree_file" > "$out_dir/.types.json"
    if [[ $listed_gate == yes ]] && ! jq -e 'has("review-gate.yml")' > /dev/null 2>&1 < "$out_dir/.types.json"; then
      mark_type review-gate.yml tree-missing
    fi
    jq -c '[to_entries[] | select(.value == "file") | .key]' "$out_dir/.types.json" > "$out_dir/.todo.json"
  else
    # An array of entries, or exit 3: `.[]` over `{}` yields nothing, which
    # would read as an empty directory and so as a missing producer.
    if ! jq -e 'type == "array" and all(.[]; type == "object" and (.type | type) == "string")' >/dev/null 2>&1 <<< "$API_BODY" ||
      ! jq -c '[.[] | select(.name | endswith(".yml") or endswith(".yaml")) | select(.type == "file") | .name]' > "$out_dir/.todo.json" 2>/dev/null <<< "$API_BODY"; then
      echo "  API error: GET $(shown_endpoint "$endpoint") did not answer a directory listing" >&2
      exit 3
    fi
    jq -c 'map(select(.name | endswith(".yml") or endswith(".yaml")) | {key: .name, value: (.type | if type == "string" then . else "" end)}) | from_entries' \
      <<< "$API_BODY" > "$out_dir/.types.json"
  fi
  # The names go over as a JSON list, by index, never as lines of text: a git
  # file name may hold a newline, and read line by line it would become several
  # requests whose fragments could look plain. The loop runs in this shell, so
  # exit 3 ends the script.
  local n_names i
  n_names=$(jq 'length' "$out_dir/.todo.json")
  for ((i = 0; i < n_names; i++)); do
    f=$(jq -r --argjson i "$i" '.[$i]' "$out_dir/.todo.json")
    endpoint="/repos/$repo/contents/.github/workflows/$(uri "$f")$q"
    api_get "$endpoint"
    answer_type=$(jq -r 'if type == "array" then "dir" elif type == "object" and (.type | type) == "string" then .type else "none" end' 2>/dev/null <<< "$API_BODY" || echo none)
    if [[ "$answer_type" == none ]]; then
      # An object with no `type`: not an answer that says what it is.
      echo "  API error: GET $(shown_endpoint "$endpoint") did not answer base64 file content" >&2
      exit 3
    fi
    if [[ "$answer_type" != file ]]; then
      # A file the list holds (a regular tree entry, or a listed file) whose
      # read answers another type is an inconsistent answer, and dropping it
      # would read as "no such workflow": exit 3. Only the gate caller keeps
      # its refusal by name (a symlink or submodule, as GitHub names it).
      if [[ -n "${3:-}" && "$f" == review-gate.yml ]]; then
        mark_type "$f" "$answer_type"
        continue
      fi
      echo "  API error: GET $(shown_endpoint "$endpoint") did not answer a file for an entry the listing holds as one" >&2
      exit 3
    fi
    # Base64 file content, or exit 3. A directory under that name, a file
    # over 1 MB (`encoding: none`, no inline content) and malformed base64
    # would otherwise leave an empty or garbled workflow, which reads as a
    # missing producer: macOS base64 -d exits 0 and writes nothing for `A` or
    # `====`. So the content must be whole 4-character groups, padded only at
    # the end, once GitHub's line breaks are dropped.
    cache_n=$((cache_n + 1))
    cache="$out_dir/f$cache_n.yml"
    if ! content=$(jq -er 'select(type == "object" and .type == "file" and .encoding == "base64" and (.content | type) == "string" and (.content | gsub("\\s"; "") | test("^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$"))) | .content' 2>/dev/null <<< "$API_BODY") ||
      ! printf '%s\n' "$content" | base64 -d > "$cache" 2>/dev/null; then
      echo "  API error: GET $(shown_endpoint "$endpoint") did not answer base64 file content" >&2
      exit 3
    fi
    # The decoded bytes must be as many as the answer's own integer `size`
    # (one rule for every content reader): an empty or short `content` beside
    # a larger size is no file, and would read as an empty workflow.
    stated=$(jq -r 'if (.size | type) == "number" and .size >= 0 and (.size | floor) == .size then .size else "" end' <<< "$API_BODY")
    if [[ -z "$stated" || "$stated" != "$(wc -c < "$cache" | tr -d ' ')" ]]; then
      echo "  API error: GET $(shown_endpoint "$endpoint") did not answer base64 file content of its stated size" >&2
      exit 3
    fi
    # The content answer must be the tree entry's blob: another sha is an
    # answer that is not that file, and the file must not just drop out of the
    # scan (the only CI caller would read as "no workflow calls").
    if [[ -s "$tree_file" ]]; then
      tree_sha=$(jq -r --arg n "$f" '[.tree[] | select(.path == $n)][0].sha // ""' "$tree_file")
      answer_sha=$(jq -r 'if (.sha | type) == "string" then .sha else "" end' <<< "$API_BODY")
      if [[ "$answer_sha" != "$tree_sha" ]]; then
        echo "  API error: GET $(shown_endpoint "$endpoint") did not answer the blob the tree lists (its sha is not the tree's)" >&2
        exit 3
      fi
    fi
    jq -c --arg k "f$cache_n.yml" --arg v "$f" '.[$k] = $v' "$out_dir/.names.json" > "$out_dir/.names.tmp"
    mv -- "$out_dir/.names.tmp" "$out_dir/.names.json"
  done
}

# No required check applies to the branch. That is clean only for a repo that
# does not run the fleet's CI: one whose ruleset lost its required-checks rule
# (a manual edit of the ruleset, or an installer bug) merges every PR ungated,
# and until 2026-12-01 the weekly audit filed it as clean. The fleet's CI
# install is a job that calls a topcoder1/ci-workflows reusable
# (`uses: topcoder1/ci-workflows/.github/workflows/<file>@<ref>`, owner and
# repo in any letter case).
# The scan runs even when review_gate is enforce with nothing required: a
# repo that runs the fleet's CI then exits 5, with the gate's lines too.
# Exit 6 there hid MISSING, and its remedy, a rule for review-gate, would
# have switched MISSING off for good, since a rule then applies. So 6 alone
# means no workflow calls a ci-workflows reusable, and so no gate caller.
if [[ "$CTX_N" -eq 0 ]]; then
  echo "  no required_status_checks rule on $BRANCH"
  dump_workflows "$REPO" "$TMP/target" "$BRANCH_SHA" "$BRANCH"
  # Each workflow is read as YAML, so a call in any form GitHub reads counts
  # (a flow mapping, a quoted key, a folded value) and a `uses:` line inside a
  # run script does not. PyYAML's BaseLoader reads every value as a string,
  # as GitHub's YAML reads `2026-02-30`; the safe loader types it as a date
  # (YAML 1.1) and raises on one that does not exist. A file that is no
  # workflow mapping still counts by its `uses:` lines, erring toward MISSING.
  # A file PyYAML cannot read counts by its lines too, and when no file shows
  # a caller it exits 4: nothing rules out a call no line shows. Without
  # PyYAML every file is read by its lines, and finding no caller exits 2
  # (PyYAML missing). Neither is ever 0. No PyYAML error reaches a traceback:
  # its message can quote a private workflow, and the digest is public. The
  # script goes in a file, not a here-document inside $(...), whose quotes
  # bash 3.2's parser can misread.
  cat > "$TMP/callers.py" <<'PY'
import json, os, re, sys

# [ \t], not \s: under re.M, `^\s*` runs on across blank lines, which made
# the scan quadratic in a run of them.
LINE = re.compile(r"""^[ \t]*(?:-[ \t]+)?uses:[ \t]*["']?topcoder1/ci-workflows/\.github/workflows/[^\s"']""", re.I | re.M)
TARGET = re.compile(r"""\s*topcoder1/ci-workflows/\.github/workflows/[^\s"']""", re.I)
try:
    import yaml
except ImportError:
    yaml = None

def calls(text):
    """True or False, or None: the file does not parse and its lines show
    no caller, so nothing settles it."""
    if yaml is not None:
        try:
            doc = yaml.load(text, Loader=yaml.BaseLoader)
        except Exception:
            return True if LINE.search(text) else None
        if isinstance(doc, dict) and isinstance(doc.get("jobs"), dict):
            return any(isinstance(job, dict) and isinstance(job.get("uses"), str)
                       and TARGET.match(job["uses"]) for job in doc["jobs"].values())
    return LINE.search(text) is not None

d = sys.argv[1]
# The files are cached under names the validator made; the repo's own name
# for each is in .names.json. Dotfiles too: GitHub runs a .yml in
# .github/workflows whatever its name.
with open(os.path.join(d, ".names.json"), encoding="utf-8") as fh:
    names = json.load(fh)
found, unread = [], []
for cached in sorted(names):
    name = names[cached]
    if not os.path.isfile(os.path.join(d, cached)):
        continue
    # Strict: invalid UTF-8 is a file GitHub rejects, never silently repaired
    # into text that reads as a caller (or as no caller).
    try:
        with open(os.path.join(d, cached), encoding="utf-8") as fh:
            verdict = calls(fh.read())
    except UnicodeDecodeError:
        verdict = None
    if verdict:
        found.append(name)
    elif verdict is None:
        unread.append(name)
if not found and yaml is None:
    print("  PyYAML is not installed (python3-yaml), so the scan cannot rule out a call no `uses:` line shows", file=sys.stderr)
    sys.exit(2)
def shown(name):
    # Printed on public output: a plain name or a fixed phrase.
    return name if re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", name) else "(a file with an unusual name)"
if not found and unread:
    print(f"  internal error: PyYAML cannot read {', '.join(shown(n) for n in unread)}, and no `uses:` line shows a caller, so the scan cannot rule one out", file=sys.stderr)
    sys.exit(4)
print(", ".join(shown(n) for n in found))
PY
  # Its exit code, read here: the ERR trap would turn a 2 into a 4.
  scan_rc=0
  lim python3 "$TMP/callers.py" "$TMP/target" > "$TMP/callers.out" || scan_rc=$?
  CALLERS=$(cat "$TMP/callers.out")
  case "$scan_rc" in
    0) ;;
    142) deadline_stop "the caller scan" "not completed" ;;
    2 | 4) exit "$scan_rc" ;; # the scan said why on stderr
    *)
      echo "  internal error: the caller scan failed (exit $scan_rc)" >&2
      exit 4 ;;
  esac
  if [[ -z "$CALLERS" ]]; then
    echo "  no workflow calls a topcoder1/ci-workflows reusable: the repo does not run the fleet's CI"
    if [[ $GATE_BAD -eq 1 ]]; then
      echo
      echo "$GATE_NOTE"
      echo "$GATE_FAIL"
      exit 6
    fi
    exit 0
  fi
  echo "  workflows that call a topcoder1/ci-workflows reusable: $CALLERS"
  echo "  (the rules API lists rulesets only: a check that classic branch protection requires is not seen)"
  echo
  echo "==> MISSING: this repo runs the fleet's CI, but no required status check applies to $BRANCH."
  if [[ $GATE_BAD -eq 1 ]]; then
    echo "$GATE_NOTE"
    echo "$GATE_FAIL"
  fi
  exit 5
fi

echo "  found $CTX_N required context(s):"
# A name with a control, format or line-separator character is printed escaped
# as a quoted string, so none can start a line of its own or forge a marker
# line.
python3 "$TMP/ctxesc.py" <<< "$CONTEXTS_JSON" | sed 's/^/    - /'
echo

dump_workflows "$REPO" "$TMP/target" "$BRANCH_SHA" "$BRANCH"
dump_workflows "topcoder1/ci-workflows" "$TMP/central"
# A required review-gate on a branch that is not the default one needs a
# conforming caller on the default branch too: workflow_run and schedule run
# the default branch's copy of a workflow. Read only when it can decide: under
# any other mode the gate posts no review-gate, whatever the callers.
if [[ "$GATE_MODE" == enforce ]] && gate_required; then
  default_branch
  if [[ "$DEFAULT_BRANCH" != "$BRANCH" ]]; then
    if [[ -z "$DEFAULT_SHA" ]]; then
      resolve_commit "$DEFAULT_BRANCH"
      DEFAULT_SHA="$COMMIT_SHA"
    fi
    dump_workflows "$REPO" "$TMP/default" "$DEFAULT_SHA" "$DEFAULT_BRANCH"
  fi
fi

# The gate's caller runs only while GitHub has its workflow active: disabling
# it (by hand, or after 60 days of inactivity in a public fork) leaves the
# file, its mode and the required check as they were, and posts nothing. The
# state is one fixed word on public output, never the answer's own text. A 404
# is a workflow GitHub has not registered (it reads the default branch); any
# other failure is exit 3 (this call needs a token with Actions: read).
# The call is made only when the caller would otherwise be credited (the
# Python step exits 70 then): a repo whose gate already has a finding needs
# no call, and so no Actions: read.
GATE_WF_STATE=""
if [[ "$GATE_MODE" == enforce ]] && gate_required; then GATE_WF_STATE="?"; fi
gate_state() {
  local wf_endpoint="/repos/$REPO/actions/workflows/review-gate.yml"
  if api_get --allow-404 "$wf_endpoint"; then
    if ! jq -e 'type == "object" and (.state | type) == "string"' > /dev/null 2>&1 <<< "$API_BODY"; then
      echo "  API error: GET $wf_endpoint did not answer a workflow" >&2
      exit 3
    fi
    GATE_WF_STATE=$(jq -r '.state' <<< "$API_BODY")
    case "$GATE_WF_STATE" in
      active | deleted | disabled_fork | disabled_inactivity | disabled_manually) ;;
      *) GATE_WF_STATE="not active" ;;
    esac
  else
    GATE_WF_STATE=unregistered
  fi
}

# 3. For each context, parse YAML and look for a (workflow_name, job_name) match.
#    Done in Python because shell-level YAML parsing is masochism.
# shellcheck disable=SC2090 # GATE_NOTE and RISK_LABEL are display text, printed as they are
export TMP CONTEXTS_FILE STRICT GATE_CTX GATE_REUSABLE GATE_BAD GATE_FAIL \
  GATE_MODE RISK_FOUND RISK_LABEL BRANCH DEFAULT_BRANCH GATE_WF_STATE
CONTEXTS_FILE="$TMP/contexts.json"
printf '%s\n' "$CONTEXTS_JSON" > "$CONTEXTS_FILE"
export LOOKALIKES_FILE="$TMP/lookalikes.json"
# The note holds the list of other apps' ids, which grows with the answer: it
# goes through a file, never the environment.
export GATE_NOTE_FILE="$TMP/gate-note.txt"
printf '%s\n' "$GATE_NOTE" > "$GATE_NOTE_FILE"

# The review-gate caller template and how a workflow is compared with it: a
# self-contained block (it needs only re and PyYAML), written to a file and
# loaded by the audit when it first judges a caller.
cat > "$TMP/gatetemplate.py" <<'GATE_TEMPLATE_PY'
# >>> review-gate caller template
# The review-gate caller template as validate-required-checks.sh credits it.
# The block is self-contained: it needs only re and PyYAML and reads no file.
# Another copy of this validator carries the same rule, with the same
# expected document, normalization and holes; the only differences are in
# what a refusal prints (see gt_describe), because this digest is public.
#
# A workflow is credited only when, read as GitHub reads YAML, it EQUALS
# the review-gate caller template but for three holes, each
# with a closed domain (no `${{` in any of them):
#   jobs.gate.uses     topcoder1/ci-workflows/.github/workflows/review-gate.yml
#                      (owner and repo in any ASCII case, the path exactly),
#                      `@`, and a ref with no blanks
#   on.schedule        exactly one entry, {cron: '<M> */3 * * *'}, M 0-59 in
#                      one or two digits
#   jobs.gate.with.codex_classes      comma-separated items that, trimmed,
#                      are blocked, sensitive and standard, each once, in any
#                      order (GT_CODEX_CLASSES)
# Both sides are normalized first: an event under `on:` with no settings
# (null) is {}; blanks just inside `${{ }}` do not count; on.<event>.types
# and on.workflow_run.workflows compare as sets. Everything else is exact:
# value types (false is not 'false'), the keys at every level (none extra,
# none missing), other lists in order. gt_difference names the first path
# that differs, the template's keys in its order first, then extra keys.
#
# One pair of lines may be added, both or neither (GT_PUBLISHES): under
# jobs.gate, `with.publish_status: true` and the permission it needs,
# `permissions.statuses: write`. The template has neither.
#
# Reading (gt_load): YAML 1.2's core schema, as GitHub reads workflows.
# PyYAML's own loaders read YAML 1.1, where `on`, `yes` and `no` are booleans,
# `<<` merges a mapping and 017 is octal; here `on` is the string "on" and
# `true:` or `yes:` is no `on:` key. A repeated key, an anchor, an alias, a
# tag or a directive is refused; anchors, aliases, tags and directives are
# found from the token stream, before a document is built, so an alias bomb
# costs nothing.
#
# The class list (GT_CODEX_CLASSES), the gate template's codex_classes and the
# classes the Codex caller template reviews move together.
#
# A refusal names the first path that differs and what the template has
# there, and never a value from the audited file (a string, a list, a number
# or an exception's message): the digest is public.
import re
import yaml


class GtUnreadable(Exception):
    """Why a file cannot be judged against the template."""


class GtRepeatedKey(GtUnreadable):
    """A key repeated in a mapping, which GitHub rejects: the file is known to
    produce nothing."""


class GtHole:
    """A value the template leaves open; `what` says what may fill it."""

    def __init__(self, what):
        self.what = what

    def __repr__(self):
        return "<hole: %s>" % self.what


class GtSet(frozenset):
    """A list compared as a set."""


GT_CODEX_CLASSES = ("blocked", "sensitive", "standard")
GT_OWNER_REPO = "topcoder1/ci-workflows"
GT_REUSABLE_PATH = "/.github/workflows/review-gate.yml"
GT_MENTION = "ci-workflows/.github/workflows/review-gate.yml"
GT_CALLER_PATH = ".github/workflows/review-gate.yml"
GT_USES = GtHole(GT_OWNER_REPO + GT_REUSABLE_PATH + "@<ref> (owner and repo in any case, a ref with no blanks)")
GT_SCHEDULE = GtHole("one entry, {cron: '<minute> */3 * * *'}, the minute 0-59")
GT_CLASSES = GtHole("blocked, sensitive and standard, comma-separated, each once, in any order")

GT_EXPECTED = {
    "name": "Review Gate",
    "on": {
        "pull_request_target": {
            "types": ["opened", "synchronize", "reopened", "ready_for_review", "converted_to_draft", "edited"],
        },
        "workflow_run": {
            "workflows": ["PR Review", "PR Codex Review"],
            "types": ["completed"],
        },
        "schedule": GT_SCHEDULE,
        "workflow_dispatch": None,
    },
    "permissions": {},
    "concurrency": {
        "group": "review-gate-${{ github.event.pull_request.head.ref || github.event.workflow_run.head_branch || github.run_id }}",
        "cancel-in-progress": False,
    },
    "jobs": {
        "gate": {
            "permissions": {
                "checks": "write",
                "contents": "read",
                "pull-requests": "read",
                "issues": "read",
                "actions": "read",
            },
            "uses": GT_USES,
            "with": {"codex_classes": GT_CLASSES},
            "secrets": {
                "ANTHROPIC_API_KEY": "${{ secrets.ANTHROPIC_API_KEY }}",
                "OPENAI_API_KEY": "${{ secrets.OPENAI_API_KEY }}",
            },
        },
    },
}

# The template for a caller that also has each result written as a commit status.
_GT_GATE = GT_EXPECTED["jobs"]["gate"]
GT_PUBLISHES = {**GT_EXPECTED, "jobs": {"gate": {
    **_GT_GATE,
    "permissions": {**_GT_GATE["permissions"], "statuses": "write"},
    "with": {**_GT_GATE["with"], "publish_status": True},
}}}


class GtLoader(yaml.SafeLoader):
    """YAML 1.2's core schema (the resolvers below, nothing else implicit),
    and a key repeated in a mapping an error, as GitHub rejects it."""

    yaml_implicit_resolvers = {}

    def construct_mapping(self, node, deep=False):
        seen = set()
        for key_node, _ in node.value:
            key = self.construct_object(key_node, deep=True)
            if key in seen:  # an unhashable key raises TypeError here
                raise GtRepeatedKey("repeats a key, which GitHub rejects")
            seen.add(key)
        return super().construct_mapping(node, deep)


for _gt_tag, _gt_pattern, _gt_first in (
    ("null", r"~|null|Null|NULL|", ["~", "n", "N", ""]),
    ("bool", r"true|True|TRUE|false|False|FALSE", list("tTfF")),
    ("int", r"[-+]?[0-9]+|0o[0-7]+|0x[0-9a-fA-F]+", list("-+0123456789")),
    ("float", r"[-+]?(?:\.[0-9]+|[0-9]+(?:\.[0-9]*)?)(?:[eE][-+]?[0-9]+)?"
              r"|[-+]?\.(?:inf|Inf|INF)|\.(?:nan|NaN|NAN)", list("-+.0123456789")),
):
    GtLoader.add_implicit_resolver(
        "tag:yaml.org,2002:" + _gt_tag, re.compile("^(?:%s)$" % _gt_pattern), _gt_first)


def _gt_int(loader, node):
    text = loader.construct_scalar(node)
    if text.startswith(("0o", "0x")):
        return int(text[2:], 8 if text[1] == "o" else 16)
    return int(text, 10)  # 017 is seventeen in YAML 1.2


GtLoader.add_constructor("tag:yaml.org,2002:int", _gt_int)


def gt_load(text):
    """The document in `text` read as GitHub reads it, or GtUnreadable."""
    try:
        for token in yaml.scan(text, Loader=yaml.BaseLoader):
            if isinstance(token, (yaml.AnchorToken, yaml.AliasToken)):
                raise GtUnreadable("uses YAML anchors or aliases")
            if isinstance(token, (yaml.TagToken, yaml.DirectiveToken)):
                raise GtUnreadable("uses YAML tags or directives")
        return yaml.load(text, Loader=GtLoader)
    except GtUnreadable:
        raise
    except yaml.YAMLError:
        raise GtUnreadable("is not valid YAML") from None
    except Exception as exc:
        raise GtUnreadable("could not be read (%s)" % type(exc).__name__) from None


_GT_BLANKS_IN_EXPRESSION = re.compile(r"\$\{\{[ \t\r\n]*(.*?)[ \t\r\n]*\}\}", re.S)


def gt_normalize(value, path=()):
    """`value` with spellings GitHub reads alike made alike (see above)."""
    if isinstance(value, dict):
        out = {}
        for key, item in value.items():
            item = gt_normalize(item, path + (key,))
            if item is None and path == ("on",):
                item = {}
            out[key] = item
        return out
    if isinstance(value, list):
        items = [gt_normalize(item, path + ("[]",)) for item in value]
        if len(path) == 3 and path[0] == "on" and (
                path[2] == "types" or path[1:] == ("workflow_run", "workflows")):
            try:
                return GtSet(items)
            except TypeError:  # an unhashable item: no set of it is the template's
                return items
        return items
    if isinstance(value, str):
        return _GT_BLANKS_IN_EXPRESSION.sub(lambda m: "${{ " + m.group(1) + " }}", value)
    return value


def gt_describe(value, template=True):
    """`value` in a refusal line. The template's own values are shown; a
    value of the audited file (template=False) only by its kind, since the
    digest is public."""
    if isinstance(value, GtHole):
        return value.what
    if isinstance(value, dict):
        return "a mapping" if value else "an empty mapping"
    if isinstance(value, (list, GtSet)):
        if not template:
            return "a list" if value else "an empty list"
        items = [x if isinstance(x, str) else gt_describe(x, template) for x in value]
        if isinstance(value, GtSet):
            return "[%s] (in any order)" % ", ".join(sorted(items))
        return "[%s]" % ", ".join(items)
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "true" if value else "false"
    if not template:
        return "a string" if isinstance(value, str) else "a number"
    text = repr(value)
    return text if len(text) <= 160 else text[:157] + "..."


def _gt_names_reusable(target):
    head = target[: -len(GT_REUSABLE_PATH)]
    return target.endswith(GT_REUSABLE_PATH) and head.isascii() and head.lower() == GT_OWNER_REPO


def _gt_literal(value):
    return isinstance(value, str) and "${{" not in value


def _gt_hole(hole, have):
    """None when `have` fills `hole`, else what the template has there."""
    if hole is GT_USES:
        target, at, ref = have.partition("@") if isinstance(have, str) else ("", "", "")
        ok = bool(at) and _gt_names_reusable(target) and _gt_literal(ref) and re.fullmatch(r"\S+", ref)
    elif hole is GT_SCHEDULE:
        entry = have[0] if isinstance(have, list) and len(have) == 1 else None
        cron = entry.get("cron") if isinstance(entry, dict) and list(entry) == ["cron"] else None
        minute = re.fullmatch(r"([0-9]{1,2}) \*/3 \* \* \*", cron) if isinstance(cron, str) else None
        ok = minute is not None and int(minute.group(1)) <= 59
    else:  # GT_CLASSES
        ok = _gt_literal(have) and sorted(x.strip(" \t") for x in have.split(",")) == sorted(GT_CODEX_CLASSES)
    return None if ok else hole.what


# Keys the template once had or the installer once wrote, safe to name when a
# file passes them: they are fixed strings of ours, not text of the file.
GT_RETIRED_KEYS = ("codex_paths_ignore",)


def _gt_key(key):
    return key if isinstance(key, str) else gt_describe(key, False)


def _gt_extra(path, key):
    """The refusal for a key the template does not have. Only a template key
    is ever named: any other key of the audited file is "an extra key" (under
    `jobs`, "an extra job"), at every level, since a name could carry another
    repo's job or secret names, a workflow command, a mention or markdown
    into a public digest and the log."""
    if isinstance(key, str) and key in GT_RETIRED_KEYS:
        return "%s: the template has no such key" % ".".join(_gt_key(p) for p in path + (key,))
    what = "job" if path == ("jobs",) else "key"
    return "%s: this file has an extra %s, which the template does not have" % (
        ".".join(_gt_key(p) for p in path) or "the document", what)


def _gt_diff(want, have, path):
    where = ".".join(_gt_key(p) for p in path) or "the document"
    if isinstance(want, GtHole):
        why = _gt_hole(want, have)
        if why is None:
            return None
        return "%s: the template has %s; this file has %s" % (where, why, gt_describe(have, False))
    if isinstance(want, dict) and isinstance(have, dict):
        for key, item in want.items():
            if key not in have:
                return "%s: the template has %s; this file has no such key" % (
                    ".".join(_gt_key(p) for p in path + (key,)), gt_describe(item))
            found = _gt_diff(item, have[key], path + (key,))
            if found:
                return found
        for key in have:
            if key not in want:
                return _gt_extra(path, key)
        return None
    if isinstance(want, list) and isinstance(have, list) and len(want) == len(have):
        for index, (a, b) in enumerate(zip(want, have)):
            found = _gt_diff(a, b, path + ("[%d]" % index,))
            if found:
                return found
        return None
    if type(want) is type(have) and want == have:
        return None
    return "%s: the template has %s; this file has %s" % (where, gt_describe(want), gt_describe(have, False))


def _gt_publishes(doc):
    try:
        return doc["jobs"]["gate"]["with"]["publish_status"] is True
    except (KeyError, TypeError):
        return False


def gt_difference(doc, path=None):
    """None when `doc` (from gt_load) equals the template but for its holes,
    else `<path>: the template has <x>; this file has <y>` at the first path
    that differs. With `path` (where the file lives in the repo), a file not
    at GT_CALLER_PATH is refused first, naming the path."""
    if path is not None and path != GT_CALLER_PATH:
        return "%s: the template is the file %s" % (path, GT_CALLER_PATH)
    want = GT_PUBLISHES if _gt_publishes(doc) else GT_EXPECTED
    return _gt_diff(gt_normalize(want), gt_normalize(doc), ())


def gt_calls_reusable(doc):
    """Whether a job of `doc` calls the review-gate reusable, at any ref or
    none: such a file is judged against the template."""
    jobs = doc.get("jobs") if isinstance(doc, dict) else None
    return isinstance(jobs, dict) and any(
        isinstance(job, dict) and isinstance(job.get("uses"), str)
        and _gt_names_reusable(job["uses"].strip().partition("@")[0])
        for job in jobs.values())
# <<< review-gate caller template
GATE_TEMPLATE_PY

EXIT=0
run_main() {
lim python3 - <<'PY' && RC=$? || RC=$?
import json, os, sys, re, traceback

# An uncaught exception exits 1, the code that means FINDING, so the fleet
# audit would file a crash as a phantom check. Exit 4 (internal error) instead.
def _internal_error(kind, exc, tb):
    traceback.print_exception(kind, exc, tb)
    sys.stdout.flush()
    sys.stderr.flush()
    os._exit(4)

sys.excepthook = _internal_error

try:
    import yaml
except ImportError:
    print("  ! python3-yaml not installed; falling back to regex parser", file=sys.stderr)
    yaml = None

# Exactly as GitHub returns each name, as a JSON array: never split into lines
# and never trimmed, since blanks and line breaks are part of a name.
with open(os.environ["CONTEXTS_FILE"], encoding="utf-8") as fh:
    contexts = [c for c in json.load(fh) if isinstance(c, str) and c != ""]
strict = os.environ.get("STRICT") == "1"
tmp = os.environ["TMP"]
gate_ctx = os.environ["GATE_CTX"]
# The lookalikes of the gate's name are the set the validator's one predicate
# made (GATE_BAD already counts them); each is reported once, by the gate's own
# note, never as a context with no producer.
with open(os.environ["LOOKALIKES_FILE"], encoding="utf-8") as fh:
    lookalikes = set(json.load(fh))
contexts = [c for c in contexts if c not in lookalikes]
gate_reusable = os.environ["GATE_REUSABLE"]
gate_bad = os.environ["GATE_BAD"] == "1"
gate_fail = os.environ["GATE_FAIL"]
with open(os.environ["GATE_NOTE_FILE"], encoding="utf-8") as fh:
    gate_note = fh.read().rstrip("\n")

# External-service contexts we don't fail on if not found locally.
KNOWN_EXTERNAL = {
    'codeql', 'snyk', 'sonarcloud', 'codacy', 'codecov',
}

_gt_module = None

def gt():
    """The caller-template block, loaded on first use: it needs PyYAML, which
    a run that judges no caller never does."""
    global _gt_module
    if _gt_module is None:
        import importlib.util
        spec = importlib.util.spec_from_file_location("gatetemplate", os.path.join(tmp, "gatetemplate.py"))
        _gt_module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(_gt_module)
    return _gt_module

def parse_workflow(path):
    """Return (workflow_name, jobs_by_name, job_ids, on_keys) — robust enough
    for our needs. Any error while reading or inspecting the file, not only a
    YAMLError, skips it: it adds no job and costs nothing else. GitHub rejects
    such a workflow, and each of these crashed the whole repo's audit (exit 4)
    until 2026-12-10: a list for a job's name or for `jobs:`, a document that
    is no mapping. No message is printed: `!!int <text>` raises a ValueError
    that quotes the text, and the digest is public."""
    global parse_failed
    parse_failed = False
    try:
        return _parse_workflow(path)
    except Exception as exc:
        # A repeated key is a file GitHub itself rejects: it is known to
        # produce nothing, which is no uncertainty.
        parse_failed = not (yaml and isinstance(exc, gt().GtRepeatedKey))
        return None, {}, set(), set()

def _parse_workflow(path):
    with open(path, encoding="utf-8") as fh:  # strict: invalid UTF-8 is unreadable
        txt = fh.read()
    if yaml:
        # YAML 1.2's core schema, as GitHub reads a workflow: PyYAML's own
        # loaders read YAML 1.1 and raise on `name: 2026-02-30` (a timestamp
        # that is no date), which GitHub accepts. Anchors stay allowed here.
        doc = yaml.load(txt, Loader=gt().GtLoader) or {}
        wname = doc.get('name', repo_name(path).rsplit('.', 1)[0])
        on = doc.get('on') or doc.get(True) or {}  # PyYAML quirk: `on:` can parse to True
        if isinstance(on, str):
            on_keys = {on}
        elif isinstance(on, list):
            on_keys = set(on)
        elif isinstance(on, dict):
            on_keys = set(on.keys())
        else:
            on_keys = set()
        jobs = {}
        job_ids = set()
        for jid, jdef in (doc.get('jobs') or {}).items():
            job_ids.add(jid)
            if isinstance(jdef, dict):
                # Stash the raw `if:` expression on the job dict so callers
                # can inspect whether the job will actually run on PRs.
                jdef = dict(jdef)
                jdef['_if_expr'] = jdef.get('if', '')
                jname = jdef.get('name', jid)
                jobs[jname] = jdef
                jobs[jid] = jdef  # match either display name or job id

                # Matrix template expansion: a job with
                #   name: Test (Python ${{ matrix.python-version }})
                #   strategy.matrix.python-version: [3.9, 3.11, 3.12]
                # produces three actual checks at runtime — register each
                # expansion so required-context lookups can match them.
                # Without this, every matrix-templated check reports as
                # phantom (false positive).
                strat = jdef.get('strategy') or {}
                mat = strat.get('matrix') if isinstance(strat, dict) else None
                if isinstance(mat, dict) and isinstance(jname, str) and '${{' in jname:
                    import re as _re
                    tpl_pat = _re.compile(r"\$\{\{\s*matrix\.([\w-]+)\s*\}\}")
                    refs = tpl_pat.findall(jname)
                    if refs and all(k in mat and isinstance(mat[k], list) for k in refs):
                        # Cross-product over referenced matrix axes only
                        # (other axes don't affect the name).
                        axes = [(k, [str(v) for v in mat[k]]) for k in refs]
                        from itertools import product
                        for combo in product(*[v for _, v in axes]):
                            expanded = jname
                            for (k, _), val in zip(axes, combo):
                                expanded = expanded.replace(
                                    "${{ matrix." + k + " }}", val
                                ).replace(
                                    "${{matrix." + k + "}}", val
                                )
                            jobs[expanded] = jdef
        return wname, jobs, job_ids, on_keys
    # Fallback regex parser (best-effort)
    wname = None
    on_keys = set()
    jobs = {}
    job_ids = set()
    m = re.search(r'^name:\s*(.+)$', txt, re.M)
    if m: wname = m.group(1).strip().strip('"\'')
    on_match = re.search(r'^on:\s*(.+?)^\S', txt, re.M | re.S)
    if on_match:
        on_text = on_match.group(1)
        for trigger in ('pull_request', 'push', 'workflow_run', 'workflow_dispatch', 'schedule'):
            if re.search(rf'\b{trigger}\b', on_text):
                on_keys.add(trigger)
    for jm in re.finditer(r'^\s{2}([\w-]+):\s*$\n\s+name:\s*(.+)$', txt, re.M):
        jobs[jm.group(2).strip().strip('"\'')] = {}
        jobs[jm.group(1)] = {}
        job_ids.add(jm.group(1))
    return wname, jobs, job_ids, on_keys

_names = {}
def repo_name(path):
    """The repo's own name for a cached workflow file (the cache files are
    named by the validator, never by the repo)."""
    d = os.path.dirname(path)
    if d not in _names:
        try:
            with open(os.path.join(d, ".names.json"), encoding="utf-8") as fh:
                _names[d] = json.load(fh)
        except Exception:
            _names[d] = {}
    return _names[d].get(os.path.basename(path), os.path.basename(path))

sys.path.insert(0, tmp)
from ctxesc import esc  # the one escape rule, shared with the contexts list

def workflow_files(sub):
    """The workflow files dumped under $TMP/<sub>, sorted by name. Dotfiles
    too: GitHub runs a .yml in .github/workflows whatever its name, and a
    glob for *.yml skips them."""
    d = os.path.join(tmp, sub)
    if not os.path.isdir(d):
        return []
    return [os.path.join(d, n) for n in sorted(os.listdir(d)) if n.endswith((".yml", ".yaml"))]

# Index every workflow we have access to.
index = []  # list of (workflow_name, jobs_dict, job_ids_set, on_keys, source_label, file)
unreadable = []  # the audited repo's workflows that cannot be loaded
for src in ("target", "central"):
    for f in workflow_files(src):
        wname, jobs, job_ids, on_keys = parse_workflow(f)
        if parse_failed and src == "target":
            base = repo_name(f)
            unreadable.append(base if re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", base) else "(a file with an unusual name)")
        # Printed in verdict lines: a plain name or a fixed phrase, never the
        # repo's own text.
        base = repo_name(f)
        index.append((wname, jobs, job_ids, on_keys, src,
                      base if re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", base) else "(a file with an unusual name)"))

def job_excluded_from_prs(if_expr):
    """Heuristic: does this `if:` guarantee the job WON'T run on pull_request?

    Returns (excluded, reason). Conservative — only flags well-known
    push-only patterns to avoid false positives on complex expressions.
    Patterns flagged:
      - `github.event_name == 'push'` (string literal, no PR alternative)
      - `github.ref == 'refs/heads/main'` style (PRs have refs/pull/N/merge)
      - `github.event_name != 'pull_request'`
    Patterns NOT flagged (treated as runs-on-PR by default):
      - empty string
      - any `if:` that mentions `pull_request` literally
      - anything else
    """
    if not if_expr:
        return False, ""
    s = str(if_expr).strip()
    # Strip the optional ${{ ... }} wrapper.
    if s.startswith("${{") and s.endswith("}}"):
        s = s[3:-2].strip()
    s_lower = s.lower()
    # Escape clause: if the expr explicitly mentions pull_request, assume
    # the author handled it.
    if "pull_request" in s_lower:
        return False, ""
    # Pattern A: event_name == 'push'  (or "push", or `push` etc.)
    import re as _re
    if _re.search(r"event_name\s*==\s*['\"]push['\"]", s_lower):
        return True, "if: contains event_name == 'push' without a pull_request alternative"
    # Pattern B: event_name != 'pull_request' (already handled above; redundant)
    if _re.search(r"event_name\s*!=\s*['\"]pull_request['\"]", s_lower):
        return True, "if: contains event_name != 'pull_request'"
    # Pattern C: github.ref == 'refs/heads/...'  (PR refs are refs/pull/N/merge)
    if _re.search(r"github\.ref\s*==\s*['\"]refs/heads/", s_lower):
        return True, "if: requires github.ref == 'refs/heads/...' (PRs use refs/pull/N/merge)"
    return False, ""

# The review gate posts `review-gate` itself, through the Checks API from the
# reusable topcoder1/ci-workflows/.github/workflows/review-gate.yml, so no job
# carries that name. Rather than emulate GitHub's workflow semantics (branch
# globs, `if:` expressions, `needs`, permissions, cron dates), a workflow earns
# the credit only by EQUALLING the review-gate caller template but for three
# holes with closed domains and one pair of lines it may add: the comparison is
# the block in $TMP/gatetemplate.py (written above, loaded when a caller is
# first judged). A refusal names the
# file and the first path where it differs and what the template has there,
# never a value from the file: the digest is public.
gate_mode = os.environ["GATE_MODE"]
risk_found = os.environ["RISK_FOUND"] == "1"
risk_label = os.environ["RISK_LABEL"]
branch = os.environ["BRANCH"]
default_branch = os.environ["DEFAULT_BRANCH"]
GATE_CALLER_FILE = "the review-gate caller template"
GATE_CREDIT = (f"the audit credits only a file equal to {GATE_CALLER_FILE}, but for its three holes "
               "and the pair publish_status: true with statuses: write (both or neither)")
NO_GATE_CALLER = f"no job calls {gate_reusable}"
SHADOW_CTX = gate_ctx + " (shadow)"

def workflow_text(path):
    """The file's text, or the GtUnreadable (from the block) saying why not."""
    with open(path, "rb") as fh:
        data = fh.read()
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        raise gt().GtUnreadable("is not UTF-8 text") from None

def not_regular(kind):
    """The refusal for a gate caller that is not a regular file. The kind is
    named only from GitHub's own set, never from text of the listing."""
    words = {
        "tree-symlink": "git's tree for the commit lists it as a symlink",
        "tree-submodule": "git's tree for the commit lists it as a submodule",
        "tree-dir": "git's tree for the commit lists it as a directory",
        "tree-missing": "git's tree for the commit does not list it",
        "tree-mode": "git's tree for the commit lists it with a mode that is no regular file",
        "mismatch": "the contents answer's sha is not the tree entry's",
    }
    says = (words[kind] if kind in words
            else "the listing says " + kind if kind in ("symlink", "submodule", "dir")
            else "the listing gives no type" if not kind else "the listing gives another type")
    return (f"is not a regular file ({says}): {gt().GT_CALLER_PATH} must be a regular file, "
            "as GitHub runs no symlink, submodule or directory as a workflow")

def gate_callers(sub):
    """Read the workflows dumped under $TMP/<sub> (dotfiles too), each raw,
    never through `index`: ([file] credited, [(file, why)] that call the
    reusable and are not). A file that cannot be read is skipped when it does
    not name the reusable, else refused, naming the error's type, never its
    message."""
    g = gt()
    credited, refused = [], []
    try:
        with open(os.path.join(tmp, sub, ".types.json"), encoding="utf-8") as fh:
            types = json.load(fh)
    except Exception:
        types = {}  # no listing types: nothing is a regular file, so nothing is credited
    gate_file = os.path.basename(g.GT_CALLER_PATH)
    if gate_file in types and types[gate_file] != "file":
        # Never fetched (or answered as another type): no file to read, but the
        # caller is refused naming the path.
        refused.append((gate_file, not_regular(types[gate_file])))
    for f in workflow_files(sub):
        # The file's name reaches the output only if it is plain: a name is
        # the audited repo's text (a newline and `::` make a workflow command,
        # `@x` a mention).
        name = repo_name(f)
        shown = name if re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", name) else "(a file with an unusual name)"
        try:
            with open(f, "rb") as fh:
                mentions = g.GT_MENTION.encode() in fh.read().lower()
        except Exception:
            continue
        try:
            doc = g.gt_load(workflow_text(f))
        except g.GtUnreadable as exc:
            if mentions:
                refused.append((shown, str(exc)))
            continue
        try:
            if not g.gt_calls_reusable(doc):
                continue
            why = g.gt_difference(doc, ".github/workflows/" + shown)
        except Exception as exc:
            if mentions:
                refused.append((shown, "could not be read (%s)" % type(exc).__name__))
            continue
        if why is not None:
            refused.append((shown, "is not the template: " + why))
        elif types.get(name) != "file":
            # The Contents API follows an in-repository symlink and answers
            # the file it points at, which GitHub does not run as a workflow;
            # a listing with no type fails closed. The kind is named only from
            # GitHub's own set, never from text of the listing.
            refused.append((shown, not_regular(types.get(name))))
        else:
            credited.append(shown)
    return credited, refused

def gate_refusal(label, name, why):
    return f"{label}/{name} {why}\n        ({GATE_CREDIT})"

def gate_verdict():
    """(verdict line, produced) for a required `review-gate`. Both must hold,
    else no credit and a line naming what failed: the risk-paths.yml read (the
    audited branch's, or the default branch's when it has none) has
    review_gate exactly `enforce`, and a workflow file equals the template but
    for its holes, on the default branch too when the audited branch is
    another."""
    bad = f"    ✗  {gate_ctx}\n        "
    if gate_mode != "enforce":
        if not risk_found:
            where = branch if default_branch in ("", branch) else f"{branch} or {default_branch}"
            what = f"review_gate: .github/risk-paths.yml does not exist on {where} (not enforced)"
        elif gate_mode == "shadow":
            what = f"review_gate in {risk_label} is shadow"
        else:
            what = f"review_gate in {risk_label} is not set (no review_gate key; not enforced)"
        return (bad + f"{what}: the gate posts no `review-gate` check,"
                "\n        so nothing can report it. Set `review_gate: enforce`, or un-require the check"
                "\n        (rollback order: the rule first, then the mode).", False)
    if yaml is None:
        # The risk file is read by node, so enforce can be read with no PyYAML:
        # the callers cannot be judged then, and the regex fallback never
        # judges one.
        print("  PyYAML is not installed (python3-yaml), so the callers of a required review-gate cannot be judged",
              file=sys.stderr)
        sys.exit(2)
    credited, refused = gate_callers("target")
    if not credited:
        if not refused:
            return (bad + f"{NO_GATE_CALLER}; install {GATE_CALLER_FILE}"
                    "\n        (never name a job review-gate)", False)
        return (bad + gate_refusal("target", *refused[0]), False)
    line = (f"    ✓  {gate_ctx}\n        target/{credited[0]} (equals {GATE_CALLER_FILE} "
            "but for its holes, review_gate: enforce)")
    if os.path.isdir(os.path.join(tmp, "default")):
        # workflow_run and schedule run the default branch's copy.
        default_credited, default_refused = gate_callers("default")
        if not default_credited:
            lead = (f"{branch} is not the default branch, and workflow_run and schedule run the default "
                    f"branch's copy ({default_branch}): ")
            if not default_refused:
                return (bad + lead + f"{default_branch} has no caller: {NO_GATE_CALLER}; install "
                        f"{GATE_CALLER_FILE} there", False)
            return (bad + lead + gate_refusal("default", *default_refused[0]), False)
        line += f"\n        default/{default_credited[0]} too (workflow_run and schedule run the default branch's copy)"
    # Last: only a caller that everything else credits needs its state, and the
    # call needs a token with Actions: read. With another gate finding standing
    # (an unpinned requirement, a pin to another app, a lookalike) no call is
    # made, so that finding is reported instead of an exit 3.
    wf_state = os.environ.get("GATE_WF_STATE", "")
    if wf_state == "?":
        if gate_bad:
            wf_state = ""
        else:
            # The validator asks GitHub for the state (exit 70) and runs this
            # step again.
            sys.exit(70)
    if wf_state == "unregistered":
        return (bad + f"GitHub has not registered review-gate.yml as a workflow (it reads the default branch), "
                "so nothing runs it", False)
    if wf_state and wf_state != "active":
        return (bad + f"{GATE_CALLER_FILE} is not credited: the workflow's state is {wf_state}, so none of its "
                "triggers run", False)
    return line, True

verdict_lines = []
undecidable = False
fail = False
warn = False

for ctx in contexts:
    cs = esc(ctx)
    if ctx == gate_ctx:
        line, produced = gate_verdict()
        verdict_lines.append(line)
        fail = fail or not produced
        continue
    # The gate posts the shadow check only while review_gate is shadow, and
    # stops at enforce: a rule that requires it then holds every PR.
    if ctx == SHADOW_CTX:
        verdict_lines.append(f"    ✗  {cs}\n        never require the shadow check; the gate stops posting it at enforce,"
                             " and every PR then waits on it")
        fail = True
        continue
    # Status check name shapes (GitHub):
    #   "Y"        — workflow has a top-level job named Y (rare for required checks)
    #   "X / Y"    — caller workflow has a job whose id is X; that job either uses
    #                a reusable workflow whose internal job display-name is Y, OR
    #                the workflow's display name is X and the job name is Y.
    if ' / ' in ctx:
        head, tail = ctx.split(' / ', 1)
    else:
        head, tail = None, ctx

    # Three plausible match shapes to try, in priority order:
    #   1. caller pattern: a workflow file with a job whose id == head
    #      (the reusable-workflow chain — Y is produced by the called workflow)
    #   2. display-name pattern: workflow.name == head AND a job (id or name) == tail
    #   3. no-slash pattern: any workflow with a job named tail
    matches = []  # (label, on_keys, src, f, if_excluded_reason)
    for wname, jobs, job_ids, on_keys, src, f in index:
        if head is not None:
            if head in job_ids:
                # Caller pattern — Y comes from the reusable workflow that this
                # job uses. Inspect the caller job's `if:` to catch
                # `if: github.event_name == 'push'` etc. that prevent PR runs.
                jdef = jobs.get(head, {})
                excluded, reason = job_excluded_from_prs(jdef.get('_if_expr', ''))
                matches.append(("caller", on_keys, src, f, reason if excluded else ""))
                continue
            if wname == head and tail in jobs:
                jdef = jobs.get(tail, {})
                excluded, reason = job_excluded_from_prs(jdef.get('_if_expr', ''))
                matches.append(("display-name", on_keys, src, f, reason if excluded else ""))
                continue
        else:
            if tail in jobs:
                jdef = jobs.get(tail, {})
                excluded, reason = job_excluded_from_prs(jdef.get('_if_expr', ''))
                matches.append(("direct", on_keys, src, f, reason if excluded else ""))

    # Three verdicts rest on "no workflow produces this on pull requests": no
    # match at all, a match that fires only on other events, and a match whose
    # job skips pull requests. With any workflow unloadable (`unreadable`) none
    # of them can be claimed, since that file might be the producer: an error
    # naming it. An external-looking check is only ever a warning.
    if not matches:
        if any(k in ctx.lower() for k in KNOWN_EXTERNAL):
            verdict_lines.append(f"    ⚠  {cs}\n        (no workflow file found locally — looks external; pass --strict to fail on this)")
            warn = True
        elif unreadable:
            undecidable = True
        else:
            verdict_lines.append(f"    ✗  {cs}\n        no caller workflow has a job id '{esc(head)}'" if head else
                                 f"    ✗  {cs}\n        no workflow contains a job named '{esc(tail)}'")
            fail = True
        continue

    pr_matches = [m for m in matches if 'pull_request' in m[1]]
    if not pr_matches and unreadable:
        undecidable = True
        continue
    if not pr_matches:
        on_summary = ", ".join(sorted(set(t for m in matches for t in m[1])) or ["<no triggers>"])
        verdict_lines.append(
            f"    ✗  {cs}\n        matched in {matches[0][2]}/{matches[0][3]}, but workflow's on: only fires for {{{on_summary}}}"
            f"\n        (required-status will never report on PRs — this is the 'phantom check' bug)"
        )
        fail = True
        continue

    # Workflow's on: includes pull_request. But the matched job's `if:`
    # may still exclude PRs (canonical example: `if: github.ref ==
    # 'refs/heads/main' && github.event_name == 'push'` on a deploy job).
    # If every PR-trigger match has an exclusion reason, this is also a
    # phantom check — just one with a deeper hiding place.
    excluded_pr_matches = [m for m in pr_matches if m[4]]
    runnable_pr_matches = [m for m in pr_matches if not m[4]]
    if not runnable_pr_matches and unreadable:
        undecidable = True
        continue
    if not runnable_pr_matches:
        m = excluded_pr_matches[0]
        verdict_lines.append(
            f"    ✗  {cs}\n        matched in {m[2]}/{m[3]}, workflow on: pull_request — but the matched job is gated by an `if:` that excludes PRs"
            f"\n        ({m[4]})"
            f"\n        (required-status will never report on PRs — this is the 'phantom check' bug, job-level variant)"
        )
        fail = True
    else:
        m = runnable_pr_matches[0]
        verdict_lines.append(f"    ✓  {cs}\n        {m[2]}/{m[3]} ({m[0]} match, triggers: {', '.join(sorted(m[1]))})")

if undecidable:
    # A workflow the audit cannot load might be the producer, so neither a
    # finding nor MISSING can be claimed: an error, naming the file(s) by the
    # plain-name rule, nothing else of them.
    print(f"  internal error: {', '.join(unreadable)} could not be loaded as YAML, so the audit cannot tell "
          "whether every required check has a producer", file=sys.stderr)
    sys.exit(4)
print("\n".join(verdict_lines))
print()
if fail:
    print("==> FAIL: one or more required contexts will never report on PRs.")
    if gate_bad:
        print(gate_note)
        print(gate_fail)
    sys.exit(1)
if warn and strict:
    print("==> FAIL (--strict): one or more contexts unverified.")
    if gate_bad:
        print(gate_note)
        print(gate_fail)
    sys.exit(1)
if gate_bad:
    print(gate_note)
    print(gate_fail)
    sys.exit(6)
print("==> OK: every required context has a pull_request-triggered producer.")
PY
}
run_main
if [[ $RC -eq 70 ]]; then
  gate_state
  run_main
fi
if [[ $RC -eq 142 ]]; then deadline_stop "the check of the required contexts" "not completed"; fi
exit $RC
