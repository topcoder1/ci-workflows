#!/usr/bin/env bash
# Behavioral test for the required-checks audit's exit-code contract:
# validate-required-checks.sh exits 1 for a FINDING and for nothing else, and
# audit-required-checks-fleet.sh files a 1 as a finding, a 5 as REQUIRED
# CHECKS MISSING (pinned in test_audit_required_checks_missing.sh), a 6 as
# REVIEW GATE NOT REQUIRED (section k), and every other non-zero code as an
# error; the review gate's FAIL line beside the verdict of a 1 or a 5 files
# the repo under the gate as well.
#
# 2026-10-12, run 38234284948: every topcoder1 repo reported "script error,
# exit 5". `gh api` prints an HTTP error's JSON body to STDOUT and exits 1; the
# validator's `2>/dev/null || true` fed the dead token's 401 body to its rules
# filter, and jq died with its runtime-error code 5 ("Cannot index string with
# string "type""). The contents calls' `|| echo '[]'` / `|| true` turned the
# same failure into "no workflows", which is a false phantom-check FINDING.
# And the fleet wrapper headed every validator exit 1, the code for a REAL
# finding, "script error".
#
# The validator runs against a PATH-shim `gh` serving a fake GitHub from
# $T/gh/<owner>/<repo>/ (rules.json, workflows/*.yml). Scripted failures take
# gh's real shape (measured 2026-10-15, gh 2.97.0): the JSON error body on
# STDOUT, `gh: <message> (HTTP <status>)` on stderr, rc=1. Every expected value
# below is hardcoded; none is read from the scripts under test.
#
# Cases:
#   0  control: a repo whose required check has a PR producer exits 0
#   a  the rules call answers 401 => exit 3 naming HTTP 401 and "Bad
#      credentials"; never 5, no jq error. A 404 => exit 3 (a private repo
#      answers 404 to a token that cannot see it, so it is not "no rules");
#      no response => exit 3; 200 `[]` => exit 0; 200 with anything but an
#      array of rules => exit 3
#   b  a contents call on a private repo fails (the listing 403, one file 404,
#      the central listing with no response; a listing that is not one; a
#      file answer that is not base64 content) => exit 3, with no verdict
#      lines, no FAIL line and none of the answer's bytes; no gh call uses
#      --jq. A repo with no .github/workflows (listing 404) is audited when
#      its root listing is readable (a finding), and exits 3 when that 404s
#      too
#   c  a required check with no PR producer => exit 1 with its ✗ line, and
#      the fleet wrapper files it under FINDING and exits 1
#   d  Attaxion repos are skipped by name, as in the fleet red-workflow digest
#      of the fleet's private Claude configuration repository:
#      ^(asm-|attaxion) against the lowercased repo name, owner excluded. They
#      are never validated, and are named on stderr and in the
#      digest; look-alikes are still audited; skipping every repo exits 2
#   e  an uncaught Python exception exits 4, an unexpected command failure
#      exits 4, and a value flag given no value exits 2: none exits 1
#   f  the fleet wrapper over clean + finding + error repos exits 3 with
#      distinct headings and counts and no block for the clean repo; the
#      workflow's digest step opens the issue for a finding and not for an
#      all-clean run
#   g  against stub validators: exits 4 and 7 are ERRORs worded "validator
#      crashed" and "unexpected exit code"; exit 1 is a FINDING only with the
#      `==> FAIL` verdict, so an unbound variable or a SyntaxError (both exit
#      1) is an ERROR; and malformed answers reach the digest, which the
#      validator treats as public, as API errors carrying none of their bytes
#   h  the rules call reads every page (2026-10-17): a required_status_checks
#      rule as rule 31 (past the 30 an unpaginated call read) or rule 101
#      (past a page of 100) is validated, in both forms gh --paginate prints;
#      a bad rule on page 1 of 2, a page 2 that is not a list, and a page 2
#      that fails each exit 3, echoing none of the answer
#   i  --branch and workflow file names go into the URL percent-encoded, `/`
#      kept (2026-10-17): a file name with `#`, `?`, `%`, gh's `{repo}` or
#      `:repo` placeholder or a space is read as that file, a branch with `#` or
#      `%41` is read as that branch, and an API error names the endpoint as
#      it was sent
#   j  every rule has a string type, and every required_status_checks rule
#      lists its checks as objects with a non-empty string context
#      (2026-10-17): a rule with no type or a number for one, a
#      required_status_checks rule with no list, a string or an empty object
#      for one, or a string for its parameters, a check that is a string, a
#      check with no, an empty, a numeric or an object context, a bad check
#      before or after a good one, and a bad rule beside a good one each exit
#      3 with the endpoint and nothing else; through the fleet they are
#      ERRORs, and the digest step opens the issue. A full answer, and a rule
#      with an empty list, still exit 0
#   k  the review gate (2026-12-05): a required `review-gate` has no job of
#      that name; the reusable topcoder1/ci-workflows' review-gate.yml posts
#      it, and without a caller it is a phantom (exit 1). Where the base
#      branch's .github/risk-paths.yml has `review_gate: enforce` (a comment
#      and quotes around the value are fine), the rules must require
#      `review-gate` with integration_id 15368, else exit 6 with the FAIL
#      line: no rule for it, no pin, another app's id, and no required check
#      at all where no workflow calls a ci-workflows reusable each exit 6,
#      after a line that names the file read and the rollback way out. With
#      no required check and such a caller, the scan runs first and the exit
#      is 5, with the MISSING line and then the gate's lines (6 there hid
#      MISSING, and requiring review-gate would then have switched MISSING
#      off for good); a failure reading the workflows there exits 3, never 6.
#      `shadow`, no key, a commented key, a nested key, a
#      blank file, a zero-byte file and no file add nothing. A file that
#      cannot be read is never "not enforce": a 403 or content that is not
#      base64 exits 3; one that does not parse, or (k8, 2026-12-10) repeats
#      a key in any mapping or has a review_gate that is not exactly `shadow`
#      or `enforce` (`"enforce "`, `Enforce`, `enforced`, a bare key,
#      `[enforce]`) exits 4, each with its own message and none of the file
#      printed; a file that is no YAML mapping has no key, as the gate reads
#      it (exit 0, u-list); with PyYAML missing a required review-gate exits 2.
#      k9: a branch with no file reads the default branch's (one GET
#      /repos/<owner>/<repo> names it; an odd answer or a 403 there exits 3),
#      and a branch with its own file is judged by it alone. A finding
#      outranks 6 (exit 1, both FAIL lines). The fleet files 6 as its own
#      class, under a heading that names both ways out, and exits 1; it files
#      a repo under every class whose verdict line it prints (MISSING and
#      gate both: exit 4; a finding and gate both: exit 1), an exit 1 whose
#      only FAIL line is the gate's is an ERROR, an allowlisted exit 5 with
#      the gate's line is filed under the gate and never clean, and only a
#      finding marks an allowlist entry stale. k10-k15 (2026-12-10): a
#      required review-gate is credited only to a file that EQUALS the review-gate
#      caller template but for three holes (the `uses:` ref, one `<minute> */3 * * *`
#      schedule, a `codex_classes` of exactly blocked, sensitive and standard), under
#      review_gate: enforce, and only as .github/workflows/review-gate.yml (the same
#      content elsewhere is refused, naming the path). A caller that still passes
#      codex_paths_ignore differs, naming the input. A refusal names the file and the
#      first path that differs and what the template has there, never a value from
#      the file. k10 holds the equality cases: extra and missing keys at every level, a
#      `false` trigger, a cron with no date, an expression for the classes, another
#      job, YAML 1.1 spellings (`true:`, `yes:`, merge keys, tags), anchors and
#      aliases (an alias bomb is refused at once), read errors; reordered types,
#      `${{secrets.X}}`, a capitalized owner, `workflow_dispatch: {}`, a quoted
#      "on" and minute 0 or 05 are credited. Shadow, no key, no file and a zero-byte
#      file credit nothing. An unrelated file that cannot
#      be read is skipped, never a crash. A required `review-gate (shadow)`
#      is its own finding, in any mode. --strict prints the gate line too.
#      --branch release needs a conforming caller on main as well (read at
#      ?ref=main; its line names main), and a failure reading main's copy
#      exits 3.
#   l  the audited branch, every file, retries (2026-12-10): every contents
#      call for the audited repo carries ?ref=<branch> (the root listing
#      too), the central repo's none; --branch release credits a producer
#      only release has and never one only the default branch has, and a
#      failure on release's listing exits 3; a dotfile workflow is indexed; a
#      workflow the safe loader rejects costs nothing but itself; a 5xx or no
#      response is tried 3 times, 5 s then 10 s apart (a `sleep` shim logs
#      the waits), and a 4xx once
#   m  fix round 5 (2026-12-10): m1/m7 only a regular file (listing `type: file`,
#      decided before any content read, GitHub-shaped answers for a directory,
#      symlink and submodule) is a gate caller; m2 an unreadable workflow beside
#      any "no producer on PRs" verdict is exit 4 (a repeated key is not
#      unreadable; codeql stays a warning); m3 no YAML text on any output (the
#      helper refuses a parser warning, its stderr is never forwarded); m4 the
#      deadline bounds every request and every repo, the digest is written per
#      repo, the workflow's timeouts; m5 the node minimum (18); m6 numeric limits
# Negative controls (the shim reproduces each old failure, run verbatim):
#   n1 the old rules fetch + filter dies with jq exit 5 on case a's 401
#   n4 the old rules fetch reads case a's no-response failure as "no branch
#      rules found" and exits 0: a repo it never reached passes as clean
#   n2 the old listing fetch reads case b's 403 as zero workflow names
#   n3 the old per-file fetch turns case b's 404 into an empty workflow file
# Shim controls: cases h and i tell the fix from the bug only while the shim
# reads a request as gh and GitHub do, so these pin it on the requests the
# validator sent before them (the rules call without --paginate, each value
# as it was given) and on both forms --paginate prints:
#   s1 the rules answer comes 30 rules a page, per_page and page select, and
#      a bad % in its query gets HTTP 400
#   s2 --paginate prints every page, as one array or as an array per page
#   s3 GitHub's pages print as gh prints them, with and without --paginate,
#      a null and a failing page 2 included
#   s4 an unencoded `#`, `?`, bad `%`, `{repo}` or `:repo` reads another file
#      or fails in gh, and an unencoded branch reads another branch's rules
#
# Run from the repo root:
#   bash selftest/test_audit_required_checks.sh
set -euo pipefail

VALIDATOR="$PWD/scripts/validate-required-checks.sh"
# The validator copied alone onto a PATH (the workflow, the fleet cases) finds
# its risk-file reader here.
export REVIEW_GATE_MODE_HELPER="$PWD/scripts/review-gate-mode.mjs"
FLEET="$PWD/scripts/audit-required-checks-fleet.sh"
WORKFLOW=.github/workflows/audit-required-checks.yml
failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# The fake commit sha the shim answers for a ref (see the shim's sha_of): every
# read of the audited branch carries it as ?ref=.
csha() { printf 'commit:%s' "$1" | shasum | cut -c1-40; }
SHA_MAIN=$(csha main)
SHA_RELEASE=$(csha release)
pass() { echo "✓ $1"; }
fail() {
  echo "✗ $1"
  failed=1
}
has() { grep -qF -- "$2" "$1"; } # file, literal
# Failure diagnostics. Never fatal: under set -e a dump with nothing to show
# (a grep without a match, a file the failed run never wrote) would end the
# run and hide every check after it.
show() { cat -- "$@" 2>/dev/null || true; }

# ---------------------------------------------------------------------------
# The shim. One fake repo per directory; `fail` holds "<rest> <status>
# [<times>]" lines (<rest> is the endpoint after /repos/<owner>/<repo>/ in the
# request gh sends, query string included, or `.` for /repos/<owner>/<repo>
# itself; with <times>, only the first <times> such requests fail),
# `listing.json`, when present, replaces the generated directory listing, and
# `answers/<file>` replaces a workflow file's contents answer. The contents
# fixtures (workflows/, risk-paths.yml, listing.json, answers/) are the
# default branch's, `main` unless `default_branch` names another; another
# ref's are under refs/<ref>/, and a contents request for a ref with no
# fixture is refused (exit 96), as a request with no ref reads the default
# branch, as GitHub does. /repos/<owner>/<repo> answers the default branch,
# or `repo.json` when present. With a `branch-rules/` directory, each branch's rules are
# in branch-rules/<branch>/rules.json and any other branch has none;
# `pages_apart` prints a --paginate rules answer as an array per page; and
# `rule-pages/<n>.json` holds GitHub's body for page <n> of the rules answer,
# which the shim prints as gh would, or `<n>.fail` the status that page fails
# with. Every call is logged. Like gh, it applies a --jq filter itself, and a filter that fails
# prints part of the response in its error (measured 2026-10-16, gh 2.97.0:
# `expected an object but got: array ([{"_links":{"git":"https: ...])`).
# A `sleep` shim beside it logs each wait to sleep.log and returns at once,
# so the validator's retries cost no time here.
#
# It reads an endpoint the way gh 2.97.0 and GitHub did, measured 2026-10-16
# on a private fleet repository and against a local server, and 2026-10-17 on this
# repo. gh first fills the placeholders {owner}, {repo} and {branch}, and
# :owner, :repo and :branch where no letter, digit or `_` follows, from the
# checkout it runs in: in this repo's worktree `contents/{repo}.yml` and
# `contents/:repo.yml` requested `contents/ci-workflows.yml`, while
# `:repository.yml`, `%7Brepo%7D.yml` and `%3Arepo.yml` were sent as they
# were, and outside any checkout gh fails (`unable to expand placeholder in
# path`). The shim fills them as for the scheduled audit, this repo's
# checkout on main. Then gh parses the endpoint as a URL. It never sends a
# #fragment (`rules/branches/main#x` read main's rules), and a % in the path
# that starts no %XX escape fails in gh before anything is sent (`invalid URL
# escape "%zz"`, rc 1). GitHub decodes %XX in the path
# (`rules/branches/ma%69n` read main's rules) and in the query, where `&`
# starts the next parameter. A query parameter with a bad % is dropped on the
# contents endpoint (`?ref=no-such%zz` read the default branch), and gets
# HTTP 400 on the rules endpoint (`gh: HTTP 400`, no stdout, rc 1). GitHub
# pages the rules answer, 30 rules a page unless per_page asks for up to 100.
# gh --paginate asks for 100 unless the endpoint names a per_page, follows
# every next page, and prints the pages of an array as one array (its
# paginatedArrayReader): a page with another after it loses its closing `]`,
# a later page's opening `[` becomes `,`, and anything else is printed as it
# came (a null page 2 printed `[{"type":"deletion"}null`, rc 0; a 403 on page
# 2 printed page 1, then the error body, rc 1). gh's help instead describes
# an array per page, the form `pages_apart` gives. Without --paginate, gh
# prints the one page as GitHub sent it.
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
url="${2//\{owner\}/topcoder1}"
url="${url//\{repo\}/ci-workflows}"
url="${url//\{branch\}/main}"
url=$(printf '%s' "$url" | sed -E 's/:owner([^0-9A-Za-z_]|$)/topcoder1\1/g; s/:repo([^0-9A-Za-z_]|$)/ci-workflows\1/g; s/:branch([^0-9A-Za-z_]|$)/main\1/g')
url="${url%%#*}"
bad_escape='%($|[^0-9A-Fa-f]|[0-9A-Fa-f]($|[^0-9A-Fa-f]))'
if grep -Eq "$bad_escape" <<< "${url%%\?*}"; then
  echo "parse \"https://api.github.com/${url#/}\": invalid URL escape" >&2
  exit 1
fi
ep="${url#/}"
ep="${ep#repos/}"
owner="${ep%%/*}"
ep="${ep#*/}"
repo="${ep%%/*}"
case "$ep" in
  */*) rest="${ep#*/}" ;;
  *) rest="" ;; # /repos/<owner>/<repo> itself
esac
dir="$GH_FAKE/$owner/$repo"
filter=""
paginate=no
prev=""
for a in "$@"; do
  if [ "$prev" = "--jq" ]; then filter="$a"; fi
  if [ "$a" = --paginate ]; then paginate=yes; fi
  prev="$a"
done
pct_decode() { printf '%b' "${1//%/\\x}"; }
path=$(pct_decode "${rest%%\?*}")
per_page="" page=1 bad_query=no ref=""
case "$rest" in
  *\?*) query="${rest#*\?}" ;;
  *) query="" ;;
esac
while [ -n "$query" ]; do
  param="${query%%&*}"
  case "$query" in
    *'&'*) query="${query#*&}" ;;
    *) query="" ;;
  esac
  if grep -Eq "$bad_escape" <<< "$param"; then
    bad_query=yes
    continue
  fi
  case "$param" in
    per_page=*) per_page=$(pct_decode "${param#*=}") ;;
    page=*) page=$(pct_decode "${param#*=}") ;;
    ref=*) ref=$(pct_decode "${param#*=}") ;;
  esac
done
if [ -z "$per_page" ]; then
  if [ "$paginate" = yes ]; then per_page=100; else per_page=30; fi
fi
respond() { # the answer on stdin -> stdout, through --jq when one was given
  local body
  body=$(cat)
  if [ -z "$filter" ]; then
    printf '%s\n' "$body"
    return
  fi
  if ! printf '%s' "$body" | jq -r "$filter" 2>/dev/null; then
    echo "expected an object but got: $(printf '%s' "$body" | jq -r type 2>/dev/null) (${body:0:30} ...)" >&2
    exit 1
  fi
}
fail_with() { # status -> gh's stdout and stderr for that failure, rc=1
  case "$1" in
    400)
      echo "gh: HTTP 400" >&2 ;;
    401)
      printf '{\n  "message": "Bad credentials",\n  "documentation_url": "https://docs.github.com/rest",\n  "status": "401"\n}\n'
      echo "gh: Bad credentials (HTTP 401)" >&2 ;;
    403)
      echo '{"message":"Resource not accessible by personal access token","documentation_url":"https://docs.github.com/rest/repos/contents#get-repository-content","status":"403"}'
      echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2 ;;
    404)
      echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest/repos/contents#get-repository-content","status":"404"}'
      echo "gh: Not Found (HTTP 404)" >&2 ;;
    500 | 502 | 503)
      echo '{"message":"Server Error"}'
      if [ -f "$dir/urlerr" ]; then
        echo "gh: Get \"https://api.github.com/${url#/}\": Server Error (HTTP $1)" >&2
      else
        echo "gh: Server Error (HTTP $1)" >&2
      fi ;;
    none)
      echo "error connecting to api.github.com" >&2 ;;
    *)
      echo "shim: no failure shape for $1" >&2
      exit 99 ;;
  esac
  exit 1
}
if [ -f "$dir/fail" ]; then
  n=0
  while read -r f_rest f_status f_times; do
    n=$((n + 1))
    if [ "${rest:-.}" = "$f_rest" ]; then
      if [ -n "$f_times" ]; then
        done_times=0
        if [ -f "$dir/.failed-$n" ]; then done_times=$(cat "$dir/.failed-$n"); fi
        if [ "$done_times" -ge "$f_times" ]; then continue; fi
        echo $((done_times + 1)) > "$dir/.failed-$n"
      fi
      fail_with "$f_status"
    fi
  done < "$dir/fail"
fi
[ -d "$dir" ] || fail_with 404
default_branch=main
if [ -f "$dir/default_branch" ]; then default_branch=$(cat "$dir/default_branch"); fi
# A fake commit sha per ref name (40 hex, stable), and its reverse: a request
# whose ref is such a sha reads that ref's fixtures. A ref name still works.
sha_of() { printf 'commit:%s' "$1" | shasum | cut -c1-40; }
case "$path" in
  git/trees/*) ref="${path#git/trees/}"; ref="${ref%%:*}" ;; # the sha is in the path
esac
case "$ref" in
  [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
    want="$ref"
    ref="?"
    for cand in "$default_branch" $(cd "$dir/refs" 2> /dev/null && ls -A); do
      if [ "$(sha_of "$cand")" = "$want" ]; then ref="$cand"; fi
    done
    if [ "$ref" = "?" ]; then
      echo "shim: no commit $want in $owner/$repo" >&2
      exit 96
    fi ;;
esac
# The contents fixture for the ref asked: the default branch's for no ref or
# its name, refs/<ref>/ for another, and none at all is refused.
cdir="$dir"
case "$path" in
  contents | contents/* | git/trees/*)
    if [ -n "$ref" ] && [ "$ref" != "$default_branch" ]; then
      if [ ! -d "$dir/refs/$ref" ]; then
        echo "shim: no contents fixture for ref $ref in $owner/$repo" >&2
        exit 96
      fi
      cdir="$dir/refs/$ref"
    fi ;;
esac
serve_rules() { # rules file -> the rules answer, paged
  local n from total body more
  if [ -d "$dir/rule-pages" ]; then
    # GitHub's pages, printed as gh prints them; with --paginate, up to the
    # first page that fails, which ends the call with that page's error.
    n="$page"
    while :; do
      if [ -f "$dir/rule-pages/$n.fail" ]; then
        fail_with "$(cat "$dir/rule-pages/$n.fail")"
      fi
      body=$(cat "$dir/rule-pages/$n.json")
      more=no
      if [ "$paginate" = yes ] &&
        { [ -f "$dir/rule-pages/$((n + 1)).json" ] || [ -f "$dir/rule-pages/$((n + 1)).fail" ]; }; then
        more=yes
      fi
      if [ "$paginate" = yes ] && [ ! -f "$dir/pages_apart" ]; then
        if [ "$n" != "$page" ]; then
          case "$body" in
            '[]'*) body=" ${body#?}" ;;
            '['*) body=",${body#?}" ;;
          esac
        fi
        if [ "$more" = yes ]; then body="${body%]}"; fi
      fi
      printf '%s' "$body"
      if [ "$more" = no ]; then break; fi
      n=$((n + 1))
    done
    return
  fi
  if ! jq -e 'type == "array"' "$1" > /dev/null 2>&1; then
    cat "$1" # not a list: nothing to page
    return
  fi
  case "$per_page" in '' | *[!0-9]*) per_page=30 ;; esac
  case "$page" in '' | *[!0-9]*) page=1 ;; esac
  if [ "$per_page" -gt 100 ]; then per_page=100; fi
  from=$(((page - 1) * per_page))
  if [ "$paginate" = no ]; then
    jq -c --argjson from "$from" --argjson n "$per_page" '.[$from:$from + $n]' "$1"
  elif [ -f "$dir/pages_apart" ]; then
    total=$(jq length "$1")
    while :; do
      jq -jc --argjson from "$from" --argjson n "$per_page" '.[$from:$from + $n]' "$1"
      from=$((from + per_page))
      if [ "$from" -ge "$total" ]; then break; fi
    done
  else
    jq -c --argjson from "$from" '.[$from:]' "$1"
  fi
}
case "$path" in
  "")
    if [ -f "$dir/repo.json" ]; then
      respond < "$dir/repo.json"
    else
      jq -n --arg o "$owner" --arg r "$repo" --arg d "$default_branch" \
        '{name: $r, full_name: ($o + "/" + $r), default_branch: $d}' | respond
    fi ;;
  rules/branches/*)
    if [ "$bad_query" = yes ]; then fail_with 400; fi
    branch="${path#rules/branches/}"
    if [ ! -d "$dir/branch-rules" ]; then
      serve_rules "$dir/rules.json"
    elif [ -f "$dir/branch-rules/$branch/rules.json" ]; then
      serve_rules "$dir/branch-rules/$branch/rules.json"
    else
      echo '[]'
    fi ;;
  actions/workflows/*)
    # The workflow's registration: `wf-state` holds its state, or an HTTP status.
    wf_state=active
    if [ -f "$dir/wf-state" ]; then wf_state=$(cat "$dir/wf-state"); fi
    case "$wf_state" in
      403 | 404) fail_with "$wf_state" ;;
      malformed) echo '[]' | respond ;;
      *) jq -n --arg s "$wf_state" '{id: 1, name: "Review Gate", state: $s}' | respond ;;
    esac ;;
  commits/*)
    # The ref's commit; with `commit-moves`, the branch moves after the first
    # answer (a later request gets a commit no fixture has).
    cref="${path#commits/}"
    n=0
    if [ -f "$dir/.commits-n" ]; then n=$(cat "$dir/.commits-n"); fi
    echo $((n + 1)) > "$dir/.commits-n"
    if [ -f "$dir/commit-moves" ] && [ "$n" -ge 1 ]; then cref="$cref-moved"; fi
    jq -n --arg s "$(sha_of "$cref")" '{sha: $s}' | respond ;;
  git/trees/*)
    # git/trees/<sha>:<dir>, the colon as %3A; entries with their git mode.
    tpath="${path#git/trees/}"
    tpath="${tpath#*:}"
    if [ -f "$cdir/tree-fail" ]; then fail_with "$(cat "$cdir/tree-fail")"; fi
    if [ -f "$cdir/tree.json" ] && [ "$tpath" = .github/workflows ]; then
      respond < "$cdir/tree.json"
    elif [ "$tpath" = .github/workflows ] && [ -d "$cdir/workflows" ]; then
      (cd "$cdir/workflows" && ls -A | while IFS= read -r f; do
        printf '%s\t%s\n' "$f" "$(git hash-object -- "$f")"
      done) | jq -R 'split("\t") | {path: .[0], mode: "100644", type: "blob", sha: .[1]}' | jq -s '{sha: "tree", tree: ., truncated: false}' | respond
    else
      fail_with 404
    fi ;;
  contents)
    echo '[{"name":"README.md","type":"file"}]' | respond ;;
  contents/.github/risk-paths.yml)
    if [ -f "$cdir/answers/risk-paths.yml" ]; then
      respond < "$cdir/answers/risk-paths.yml"
    else
      [ -f "$cdir/risk-paths.yml" ] || fail_with 404
      jq -n --arg c "$(base64 < "$cdir/risk-paths.yml")" --argjson s "$(wc -c < "$cdir/risk-paths.yml" | tr -d ' ')" \
        '{type: "file", name: "risk-paths.yml", size: $s, encoding: "base64", content: $c}' | respond
    fi ;;
  contents/.github/workflows)
    [ -d "$cdir/workflows" ] || fail_with 404
    if [ -f "$cdir/listing.json" ]; then
      respond < "$cdir/listing.json"
    else
      # GitHub lists at most 1000 entries of a directory.
      (cd "$cdir/workflows" && ls -A | head -n 1000) | jq -R . | jq -s 'map({name: ., type: "file"})' | respond
    fi ;;
  contents/.github/workflows/*)
    name="${path#contents/.github/workflows/}"
    # answers-h/<sha1 of the name, 16 hex>: for names that differ by case only,
    # which one file name cannot hold on a case-insensitive volume.
    hname=$(printf '%s' "$name" | shasum | cut -c1-16)
    if [ -f "$cdir/answers-h/$hname" ]; then
      respond < "$cdir/answers-h/$hname"
    elif [ -f "$cdir/answers/$name" ]; then
      respond < "$cdir/answers/$name"
    else
      f="$cdir/workflows/$name"
      [ -f "$f" ] || fail_with 404
      jq -n --arg n "$name" --arg c "$(base64 < "$f")" --arg sha "$(git hash-object -- "$f")" --argjson size "$(wc -c < "$f" | tr -d ' ')" \
        '{type: "file", name: $n, encoding: "base64", content: $c, sha: $sha, size: $size}' | respond
    fi ;;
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

# Workflow fixtures.
mkdir -p "$T/wf"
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

rules_json() { # required contexts... -> a rules answer in the API's shape
  local ctx="" c
  for c in "$@"; do ctx="$ctx${ctx:+,}{\"context\":\"$c\"}"; done
  printf '[{"type":"deletion","ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1},{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"do_not_enforce_on_create":false,"required_status_checks":[%s]},"ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1}]\n' "$ctx"
}
rules_after() { # count, required contexts... -> a rules answer: count rules
  # that require no check, then a required_status_checks rule listing the
  # contexts, rule count + 1
  jq -nc --argjson n "$1" '
    [range(1; $n + 1)
     | {type: "deletion", ruleset_source_type: "Repository", ruleset_source: "o/r", ruleset_id: .}]
    + [{type: "required_status_checks",
        parameters: {strict_required_status_checks_policy: false, do_not_enforce_on_create: false,
                     required_status_checks: [$ARGS.positional[] | {context: .}]},
        ruleset_source_type: "Repository", ruleset_source: "o/r", ruleset_id: ($n + 1)}]' \
    --args "${@:2}"
}
fake_repo() { # owner/repo, rules answer, workflow fixtures...
  local d="$T/gh/$1" w
  mkdir -p "$d/workflows"
  printf '%s\n' "$2" > "$d/rules.json"
  shift 2
  for w in "$@"; do
    # A gate caller is credited only as .github/workflows/review-gate.yml (k10).
    case "$w" in
      gate-caller.yml | gate-push-only.yml | g-*.yml) cp "$T/wf/$w" "$d/workflows/review-gate.yml" ;;
      *) cp "$T/wf/$w" "$d/workflows/" ;;
    esac
  done
}

# The central repo every validation also reads: present, no workflows needed.
fake_repo topcoder1/ci-workflows '[]'
fake_repo topcoder1/clean-a "$(rules_json test)" ci.yml
fake_repo topcoder1/phantom "$(rules_json test "plan-proofs / verify")" ci.yml
fake_repo topcoder1/badtoken "$(rules_json test)" ci.yml
echo "rules/branches/main 401" > "$T/gh/topcoder1/badtoken/fail"
fake_repo topcoder1/gone "$(rules_json test)" ci.yml
echo "rules/branches/main 404" > "$T/gh/topcoder1/gone/fail"
fake_repo topcoder1/offline "$(rules_json test)" ci.yml
echo "rules/branches/main none" > "$T/gh/topcoder1/offline/fail"
fake_repo topcoder1/norules '[]' ci.yml
# Each malformed answer carries a canary: the validator treats the digest as
# public, so an error must name the endpoint and the status, never echo the
# response.
fake_repo topcoder1/oddrules '{"message":"not a list","leak":"PRIVATE-BODY-CANARY-rules"}' ci.yml
fake_repo topcoder1/oddrules2 '["PRIVATE-BODY-CANARY-rules2"]' ci.yml
# The validator reads the audited repo's contents at the branch (?ref=main);
# the negative controls below replay the old fetches, which sent no ref, so
# each failure answers both requests.
fake_repo topcoder1/nolisting "$(rules_json test)" ci.yml
printf '%s\n' "contents/.github/workflows?ref=$SHA_MAIN 403" "contents/.github/workflows 403" > "$T/gh/topcoder1/nolisting/fail"
fake_repo topcoder1/nofile "$(rules_json test)" ci.yml
printf '%s\n' "contents/.github/workflows/ci.yml?ref=$SHA_MAIN 404" "contents/.github/workflows/ci.yml 404" > "$T/gh/topcoder1/nofile/fail"
fake_repo topcoder1/oddlisting "$(rules_json test)" ci.yml
echo '{"name":"workflows","type":"file","content":"PRIVATE-BODY-CANARY-listing"}' > "$T/gh/topcoder1/oddlisting/listing.json"
fake_repo topcoder1/emptylisting "$(rules_json test)" ci.yml
echo '{}' > "$T/gh/topcoder1/emptylisting/listing.json"
fake_repo topcoder1/noworkflows "$(rules_json test)"
rmdir "$T/gh/topcoder1/noworkflows/workflows"
fake_repo topcoder1/nocontents "$(rules_json test)"
rmdir "$T/gh/topcoder1/nocontents/workflows"
echo "contents?ref=$SHA_MAIN 404" > "$T/gh/topcoder1/nocontents/fail"
answer() { # owner/repo, workflow file, contents answer
  mkdir -p "$T/gh/$1/answers"
  printf '%s\n' "$3" > "$T/gh/$1/answers/$2"
}
fake_repo topcoder1/notbase64 "$(rules_json test)" ci.yml
answer topcoder1/notbase64 ci.yml '{"type":"file","name":"ci.yml","encoding":"base64","content":"PRIVATE-BODY-CANARY not base64!"}'
fake_repo topcoder1/notafile "$(rules_json test)" ci.yml
answer topcoder1/notafile ci.yml '[{"name":"PRIVATE-BODY-CANARY-dir","type":"file"}]'
fake_repo topcoder1/bigfile "$(rules_json test)" ci.yml
answer topcoder1/bigfile ci.yml '{"type":"file","name":"ci.yml","encoding":"none","content":""}'
# Base64-alphabet characters in no valid shape: macOS base64 -d exits 0 on
# both and writes nothing (measured 2026-10-16), an empty workflow.
fake_repo topcoder1/badpadding "$(rules_json test)" ci.yml
answer topcoder1/badpadding ci.yml '{"type":"file","name":"ci.yml","encoding":"base64","content":"===="}'
fake_repo topcoder1/shortb64 "$(rules_json test)" ci.yml
answer topcoder1/shortb64 ci.yml '{"type":"file","name":"ci.yml","encoding":"base64","content":"A"}'

run_validator() { # repo [flags...] -> $VRC, $T/v.out, $T/v.err
  VRC=0
  PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" "$@" \
    > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
}
api_error_only() { # stopped on the API error: judged nothing, claimed no crash
  ! grep -qE '✗|✓|==> (FAIL|OK)|internal error' "$T/v.out" "$T/v.err"
}
no_body_bytes() { # no byte of a malformed answer reached the output
  ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err"
}

# ---------------------------------------------------------------------------
# 0. Control: the shim serves a repo the validator can pass.
# ---------------------------------------------------------------------------
run_validator topcoder1/clean-a
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" &&
  has "$T/v.out" "==> OK: every required context has a pull_request-triggered producer."; then
  pass "0: a required check with a PR producer exits 0"
else
  fail "0: the control repo should exit 0 with a ✓ (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# ---------------------------------------------------------------------------
# a. The rules call.
# ---------------------------------------------------------------------------
: > "$T/gh/calls.log"
run_validator topcoder1/badtoken
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/badtoken/rules/branches/main failed (HTTP 401)" &&
  has "$T/v.err" "gh: Bad credentials (HTTP 401)" &&
  ! grep -q "jq: error" "$T/v.out" "$T/v.err" && api_error_only; then
  pass "a: a 401 on the rules call exits 3 with the status and gh's message"
else
  fail "a: a 401 on the rules call should exit 3 naming HTTP 401 / Bad credentials (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
if has "$T/gh/calls.log" "api /repos/topcoder1/badtoken/rules/branches/main" &&
  ! grep -q "contents" "$T/gh/calls.log"; then
  pass "a: the 401 reached the validator, which stopped before any contents call"
else
  fail "a: expected exactly the rules call in the shim log"
  show "$T/gh/calls.log"
fi

run_validator topcoder1/gone
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/gone/rules/branches/main failed (HTTP 404)" &&
  has "$T/v.err" "a 404 is also what a private repo answers to a token that cannot see it" &&
  api_error_only; then
  pass "a: a 404 on the rules call exits 3, not 'no rules'"
else
  fail "a: a 404 on the rules call should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

run_validator topcoder1/offline
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/offline/rules/branches/main failed (no HTTP status)" &&
  has "$T/v.err" "error connecting to api.github.com" && api_error_only; then
  pass "a: a rules call with no response exits 3, not 'no branch rules found'"
else
  fail "a: a rules call with no response should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

run_validator topcoder1/norules
if [[ $VRC -eq 0 ]] && has "$T/v.out" "no required_status_checks rule on main"; then
  pass "a: 200 [] (no rule applies) still exits 0"
else
  fail "a: 200 [] should exit 0 with 'no required_status_checks rule on main' (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

for r in oddrules oddrules2; do
  run_validator "topcoder1/$r"
  if [[ $VRC -eq 3 ]] &&
    has "$T/v.err" "API error: GET /repos/topcoder1/$r/rules/branches/main did not answer a valid list of rules" &&
    ! grep -q "jq: error" "$T/v.err" && api_error_only && no_body_bytes; then
    pass "a: a 200 that is not an array of rules ($r) exits 3 and echoes none of it"
  else
    fail "a: $r should exit 3 without running the filter (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# ---------------------------------------------------------------------------
# b. The contents calls, on a private repo.
# ---------------------------------------------------------------------------
run_validator topcoder1/nolisting
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/nolisting/contents/.github/workflows?ref=$SHA_MAIN failed (HTTP 403)" &&
  has "$T/v.err" "gh: Resource not accessible by personal access token (HTTP 403)" &&
  ! has "$T/v.out" "==> FAIL" && api_error_only; then
  pass "b: a 403 listing the workflows exits 3, not a finding"
else
  fail "b: a 403 on the listing should exit 3 with no verdict (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

run_validator topcoder1/nofile
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/nofile/contents/.github/workflows/ci.yml?ref=$SHA_MAIN failed (HTTP 404)" &&
  ! has "$T/v.out" "==> FAIL" && api_error_only; then
  pass "b: a 404 reading one workflow exits 3, not a finding"
else
  fail "b: a 404 on a workflow file should exit 3 with no verdict (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# A file's object, and `{}`: `.[]` over `{}` yields nothing, which would read
# as an empty directory and so as a missing producer.
for r in oddlisting emptylisting; do
  run_validator "topcoder1/$r"
  if [[ $VRC -eq 3 ]] &&
    has "$T/v.err" "API error: GET /repos/topcoder1/$r/contents/.github/workflows?ref=$SHA_MAIN did not answer a directory listing" &&
    api_error_only && no_body_bytes; then
    pass "b: a listing that is not a directory listing ($r) exits 3 and echoes none of it"
  else
    fail "b: a non-listing answer ($r) should exit 3 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# A workflow file's answer must be base64 file content: invalid base64 (stray
# characters, or alphabet characters in no valid shape) and `encoding: none`
# (a file over 1 MB has no inline content) exit 3, and echo none of the answer.
# (An array, a directory under that name, is a non-file: see m7.)
for r in notbase64 badpadding shortb64 bigfile; do
  run_validator "topcoder1/$r"
  if [[ $VRC -eq 3 ]] &&
    has "$T/v.err" "API error: GET /repos/topcoder1/$r/contents/.github/workflows/ci.yml?ref=$SHA_MAIN did not answer base64 file content" &&
    api_error_only && no_body_bytes; then
    pass "b: a workflow file answer that is not base64 content ($r) exits 3 and echoes none of it"
  else
    fail "b: $r should exit 3 without echoing the answer (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# No gh call may pass --jq: a failing filter prints part of the response in
# gh's own error, which api_get would relay to the public digest.
: > "$T/gh/calls.log"
run_validator topcoder1/clean-a
if [[ $VRC -eq 0 ]] && has "$T/gh/calls.log" "api /repos/topcoder1/clean-a/contents/.github/workflows/ci.yml" &&
  ! grep -q -- "--jq" "$T/gh/calls.log"; then
  pass "b: no gh api call uses --jq (the file read is in the log; no filter is)"
else
  fail "b: the validator should read every answer without gh --jq"
  show "$T/gh/calls.log"
fi

# No .github/workflows: the listing answers 404, which a private repo also
# answers to a token that cannot read its contents. The directory counts as
# absent only once the root listing proves this token can read them.
run_validator topcoder1/noworkflows
if [[ $VRC -eq 1 ]] && has "$T/v.out" "topcoder1/noworkflows has no .github/workflows directory" &&
  has "$T/v.out" "✗  test" && ! grep -q "API error" "$T/v.err"; then
  pass "b: no workflows directory (contents readable) is audited: its required check is a finding"
else
  fail "b: an absent workflows directory should exit 1 with a ✗ (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
run_validator topcoder1/nocontents
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/nocontents/contents?ref=$SHA_MAIN failed (HTTP 404)" &&
  api_error_only; then
  pass "b: a 404 listing with an unreadable root exits 3, never a finding"
else
  fail "b: a 404 listing plus an unreadable root should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

echo "contents/.github/workflows none" > "$T/gh/topcoder1/ci-workflows/fail"
run_validator topcoder1/clean-a
rm "$T/gh/topcoder1/ci-workflows/fail"
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/ci-workflows/contents/.github/workflows failed (no HTTP status)" &&
  has "$T/v.err" "error connecting to api.github.com" && api_error_only; then
  pass "b: the central listing failing with no response exits 3"
else
  fail "b: a no-response failure on the central listing should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# ---------------------------------------------------------------------------
# c. A genuine missing producer.
# ---------------------------------------------------------------------------
run_validator topcoder1/phantom
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  plan-proofs / verify" && has "$T/v.out" "✓  test" &&
  has "$T/v.out" "==> FAIL: one or more required contexts will never report on PRs."; then
  pass "c: a required check with no PR producer exits 1"
else
  fail "c: the phantom repo should exit 1 with a ✗ line (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# The fleet wrapper finds the validator on PATH first; pin it to this repo's.
mkdir -p "$T/vbin"
ln -s "$VALIDATOR" "$T/vbin/validate-required-checks.sh"
run_fleet() { # repos -> $FRC, $T/digest.md, $T/f.err
  FRC=0
  PATH="$T/vbin:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$FLEET" --repos "$1" --out "$T/digest.md" \
    > /dev/null 2> "$T/f.err" < /dev/null || FRC=$?
}

run_fleet "topcoder1/phantom"
if [[ $FRC -eq 1 ]] &&
  has "$T/digest.md" "### topcoder1/phantom — FINDING: a required check will never report on PRs" &&
  has "$T/digest.md" "✗  plan-proofs / verify" &&
  has "$T/digest.md" "Fleet: 1 repos audited (0 clean, 1 with findings, 0 with required checks missing, 0 could not be audited)" &&
  ! has "$T/digest.md" "ERROR" &&
  has "$T/f.err" "audit-required-checks-fleet: FINDINGS in 1 repo(s), a required check that will never report on PRs: topcoder1/phantom" &&
  ! has "$T/f.err" "ERRORS"; then
  pass "c: the fleet wrapper files a validator exit 1 as a FINDING and exits 1"
else
  fail "c: a finding should be filed as FINDING, exit 1 (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi

# ---------------------------------------------------------------------------
# d. The Attaxion skip, against a stub validator that logs what it was given.
# ---------------------------------------------------------------------------
mkdir -p "$T/stubbin"
cat > "$T/stubbin/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$STUB_LOG"
echo "==> Validating required status checks for $1 (branch: main)"
exit 0
STUB
chmod +x "$T/stubbin/validate-required-checks.sh"
DRC=0
PATH="$T/stubbin:$PATH" STUB_LOG="$T/stub.log" bash "$FLEET" \
  --repos "topcoder1/clean-a topcoder1/attaxion_made_up topcoder1/Attaxion-Portal whois-api-llc/asm-made-up topcoder1/my-attaxion-tool topcoder1/asmx" \
  --out "$T/digest-d.md" > /dev/null 2> "$T/d.err" < /dev/null || DRC=$?
expected_audited=$'topcoder1/clean-a\ntopcoder1/my-attaxion-tool\ntopcoder1/asmx'
skip_line="Skipped by name (^(asm-|attaxion)): topcoder1/attaxion_made_up, topcoder1/Attaxion-Portal, whois-api-llc/asm-made-up."
if [[ $DRC -eq 0 && "$(cat "$T/stub.log")" == "$expected_audited" ]]; then
  pass "d: attaxion_made_up, Attaxion-Portal and asm-made-up are never validated; look-alikes are"
else
  fail "d: expected exactly clean-a, my-attaxion-tool, asmx validated (exit $DRC)"
  show "$T/stub.log" "$T/d.err"
fi
if has "$T/d.err" "audit-required-checks-fleet: $skip_line" &&
  [[ "$(sed -n 1p "$T/digest-d.md")" == "All 3 repos clean. Last run: "* ]] &&
  [[ "$(sed -n 2p "$T/digest-d.md")" == "$skip_line" ]]; then
  pass "d: the skipped names are on stderr and in the digest, under an all-clean first line"
else
  fail "d: the skip should be logged and noted under 'All 3 repos clean.'"
  show "$T/digest-d.md" "$T/d.err"
fi
DRC=0
PATH="$T/stubbin:$PATH" STUB_LOG="$T/stub-all.log" bash "$FLEET" \
  --repos "topcoder1/attaxion_made_up whois-api-llc/asm-made-up" \
  > /dev/null 2> "$T/d.err" < /dev/null || DRC=$?
if [[ $DRC -eq 2 && ! -e "$T/stub-all.log" ]] && has "$T/d.err" "no repo left to audit"; then
  pass "d: a list that is all Attaxion exits 2, never 'All 0 repos clean'"
else
  fail "d: skipping every repo should exit 2 (got $DRC)"
  show "$T/d.err"
fi

# ---------------------------------------------------------------------------
# e. Nothing but a finding exits 1.
# ---------------------------------------------------------------------------
# The Python block on its own, with its contexts file missing: an uncaught
# exception wherever it happens must exit 4.
awk '/^(lim )?python3 - <<.PY. /{f=1; next} /^PY$/{f=0} f' "$VALIDATOR" > "$T/block.py"
if ! grep -q "for ctx in contexts" "$T/block.py"; then
  fail "e: could not extract the validator's Python block"
else
  PRC=0
  TMP="$T" CONTEXTS_FILE="$T/does-not-exist" STRICT=0 python3 - < "$T/block.py" \
    > /dev/null 2> "$T/p.err" || PRC=$?
  if [[ $PRC -eq 4 ]] && has "$T/p.err" "Traceback" && has "$T/p.err" "FileNotFoundError"; then
    pass "e: an uncaught Python exception exits 4"
  else
    fail "e: an uncaught Python exception should exit 4 (got $PRC)"
    show "$T/p.err"
  fi
fi

mkdir -p "$T/badtmp"
printf '#!/bin/sh\necho "mktemp: cannot create temp dir" >&2\nexit 1\n' > "$T/badtmp/mktemp"
chmod +x "$T/badtmp/mktemp"
VRC=0
PATH="$T/badtmp:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/clean-a \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: a command failed unexpectedly (exit 1, line"; then
  pass "e: a command failing with 1 unexpectedly exits 4"
else
  fail "e: an unexpected failure should exit 4 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

run_validator topcoder1/clean-a --branch
if [[ $VRC -eq 2 ]] && has "$T/v.err" "--branch needs a value"; then
  pass "e: --branch with no value exits 2, not set -u's 1"
else
  fail "e: --branch with no value should exit 2 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# ---------------------------------------------------------------------------
# f. Clean + finding + error through the fleet wrapper, then the workflow's
#    digest step on its output.
# ---------------------------------------------------------------------------
run_fleet "topcoder1/clean-a topcoder1/phantom topcoder1/badtoken"
if [[ $FRC -eq 3 ]] &&
  has "$T/digest.md" "Fleet: 3 repos audited (1 clean, 1 with findings, 0 with required checks missing, 1 could not be audited)" &&
  has "$T/digest.md" "### topcoder1/phantom — FINDING: a required check will never report on PRs" &&
  has "$T/digest.md" "### topcoder1/badtoken — ERROR: not audited (exit 3: GitHub API error)" &&
  has "$T/digest.md" "gh: Bad credentials (HTTP 401)" &&
  ! has "$T/digest.md" "### topcoder1/clean-a" &&
  has "$T/f.err" "audit-required-checks-fleet: FINDINGS in 1 repo(s), a required check that will never report on PRs: topcoder1/phantom" &&
  has "$T/f.err" "audit-required-checks-fleet: ERRORS: 1 repo(s) could not be audited: topcoder1/badtoken (exit 3: GitHub API error)"; then
  pass "f: a finding and an error get distinct headings, and the wrapper exits 3"
else
  fail "f: expected FINDING + ERROR headings, counts, no clean block, exit 3 (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi
cp "$T/digest.md" "$T/mixed.md"

run_fleet "topcoder1/clean-a topcoder1/norules"
if [[ $FRC -eq 0 && "$(sed -n 1p "$T/digest.md")" == "All 2 repos clean. Last run: "* ]] &&
  [[ $(wc -l < "$T/digest.md") -eq 1 ]]; then
  pass "f: clean repos exit 0 and write only the all-clean line"
else
  fail "f: an all-clean run should exit 0 with one 'All 2 repos clean.' line (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi
cp "$T/digest.md" "$T/clean.md"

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
if ! grep -q "needs_issue" "$T/combine.sh"; then
  fail "f: could not extract the workflow's digest step"
else
  needs_issue() { # topcoder1 digest, whois-api-llc digest -> the step's verdict
    local d="$T/combine-run"
    rm -rf "$d" && mkdir -p "$d"
    cp "$1" "$d/per-org-digest-topcoder1.md"
    cp "$2" "$d/per-org-digest-whois-api-llc.md"
    (cd "$d" && GITHUB_OUTPUT="$d/out" bash "$T/combine.sh" > /dev/null)
    sed -n 's/^needs_issue=//p' "$d/out"
  }
  if [[ "$(needs_issue "$T/clean.md" "$T/clean.md")" == no &&
    "$(needs_issue "$T/clean.md" "$T/digest-d.md")" == no &&
    "$(needs_issue "$T/mixed.md" "$T/clean.md")" == yes ]]; then
    pass "f: the digest step opens the issue for a finding, not for clean runs (skip note included)"
  else
    fail "f: needs_issue should be no/no/yes for clean, clean+skip, finding"
  fi
fi

# ---------------------------------------------------------------------------
# g. How the fleet wrapper files each exit code, against stub validators: a 4
#    and a 7 are ERRORs with their own wording (exit 5, REQUIRED CHECKS
#    MISSING, is test_audit_required_checks_missing.sh's); an exit 1 is a
#    FINDING only with the validator's `==> FAIL` verdict (bash exits 1 on an
#    unbound variable under set -u, Python on a SyntaxError); and no byte of
#    a malformed answer reaches the digest, which is treated as public.
# ---------------------------------------------------------------------------
mkdir -p "$T/stubbin2"
cat > "$T/stubbin2/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
case "${1#*/}" in
  ok-*) exit 0 ;;
  find-*)
    echo "    ✗  plan-proofs / verify"
    echo "==> FAIL: one or more required contexts will never report on PRs."
    exit 1 ;;
  crash-*)
    echo "Traceback (most recent call last):" >&2
    echo "ValueError: not enough values to unpack (expected 4, got 3)" >&2
    exit 4 ;;
  weird-*)
    echo "validate-required-checks.sh: an exit code no arm handles" >&2
    exit 7 ;;
  unbound-*)
    echo "validate-required-checks.sh: line 80: BRANCH: unbound variable" >&2
    exit 1 ;;
  syntax-*)
    echo "SyntaxError: invalid syntax" >&2
    exit 1 ;;
esac
echo "stub: no behavior for $1" >&2
exit 99
STUB
chmod +x "$T/stubbin2/validate-required-checks.sh"
run_stub_fleet() { # repos -> $SRC, $T/digest-g.md, $T/g.err
  SRC=0
  PATH="$T/stubbin2:$PATH" bash "$FLEET" --repos "$1" --out "$T/digest-g.md" \
    > /dev/null 2> "$T/g.err" < /dev/null || SRC=$?
}

run_stub_fleet "topcoder1/ok-a topcoder1/crash-b topcoder1/weird-c"
if [[ $SRC -eq 3 ]] &&
  has "$T/digest-g.md" "Fleet: 3 repos audited (1 clean, 0 with findings, 0 with required checks missing, 2 could not be audited)" &&
  has "$T/digest-g.md" "### topcoder1/crash-b — ERROR: not audited (exit 4: validator crashed)" &&
  has "$T/digest-g.md" "### topcoder1/weird-c — ERROR: not audited (exit 7: unexpected exit code)" &&
  ! has "$T/digest-g.md" "### topcoder1/ok-a" &&
  has "$T/g.err" "audit-required-checks-fleet: ERRORS: 2 repo(s) could not be audited: topcoder1/crash-b (exit 4: validator crashed), topcoder1/weird-c (exit 7: unexpected exit code)"; then
  pass "g: validator exits 4 and 7 are ERRORs (validator crashed / unexpected exit code), and the wrapper exits 3"
else
  fail "g: exits 4 and 7 should be filed as ERRORs with exit 3 (got $SRC)"
  show "$T/digest-g.md" "$T/g.err"
fi

run_stub_fleet "topcoder1/unbound-a topcoder1/syntax-b topcoder1/find-c"
if [[ $SRC -eq 3 ]] &&
  has "$T/digest-g.md" "Fleet: 3 repos audited (0 clean, 1 with findings, 0 with required checks missing, 2 could not be audited)" &&
  has "$T/digest-g.md" "### topcoder1/unbound-a — ERROR: not audited (exit 1: no FAIL verdict in the output)" &&
  has "$T/digest-g.md" "### topcoder1/syntax-b — ERROR: not audited (exit 1: no FAIL verdict in the output)" &&
  has "$T/digest-g.md" "### topcoder1/find-c — FINDING: a required check will never report on PRs" &&
  ! has "$T/digest-g.md" "### topcoder1/unbound-a — FINDING" &&
  ! has "$T/digest-g.md" "### topcoder1/syntax-b — FINDING" &&
  has "$T/g.err" "audit-required-checks-fleet: FINDINGS in 1 repo(s), a required check that will never report on PRs: topcoder1/find-c" &&
  has "$T/g.err" "audit-required-checks-fleet: ERRORS: 2 repo(s) could not be audited: topcoder1/unbound-a (exit 1: no FAIL verdict in the output), topcoder1/syntax-b (exit 1: no FAIL verdict in the output)"; then
  pass "g: exit 1 is a FINDING only with the FAIL verdict; an unbound variable or a SyntaxError is an ERROR"
else
  fail "g: exit 1 without '==> FAIL' should be an ERROR, with it a FINDING (got $SRC)"
  show "$T/digest-g.md" "$T/g.err"
fi

run_fleet "topcoder1/oddrules topcoder1/oddlisting topcoder1/notbase64"
if [[ $FRC -eq 3 ]] &&
  [[ $(grep -c "— ERROR: not audited (exit 3: GitHub API error)" "$T/digest.md") -eq 3 ]] &&
  ! grep -q "PRIVATE-BODY-CANARY" "$T/digest.md" "$T/f.err"; then
  pass "g: three malformed answers reach the digest as ERRORs naming the endpoint, with none of their bytes"
else
  fail "g: the digest should hold 3 API errors and no answer bytes (got $FRC)"
  grep -n "PRIVATE-BODY-CANARY" "$T/digest.md" "$T/f.err" || true
fi

# ---------------------------------------------------------------------------
# h. The rules call reads every page. The endpoint pages its answer, 30 rules
#    a page unless per_page asks for up to 100, and the required_status_checks
#    rule can be on any page. Read without --paginate, one past page 1 was
#    never seen, and the branch passed as having no required checks, exit 0,
#    even with a required context that has no producer. Each case runs in
#    both forms --paginate output takes: gh 2.97.0 prints the pages of an
#    array as one array, and gh's help describes an array per page.
# ---------------------------------------------------------------------------
# Rule 31 is past the 30 rules an unpaginated call reads; rule 101 is past
# the first page of 100 that --paginate asks for.
for rule_no in 31 101; do
  for form in one-array array-per-page; do
    r="topcoder1/rule$rule_no-$form"
    fake_repo "$r" "$(rules_after $((rule_no - 1)) test "plan-proofs / verify")" ci.yml
    if [[ $form == array-per-page ]]; then touch "$T/gh/$r/pages_apart"; fi
    run_validator "$r"
    if [[ $VRC -eq 1 ]] && has "$T/v.out" "found 2 required context(s):" &&
      has "$T/v.out" "✓  test" && has "$T/v.out" "✗  plan-proofs / verify"; then
      pass "h: a required check rule as rule $rule_no is read and validated ($form)"
    else
      fail "h: rule $rule_no ($form) should be read and its phantom found, exit 1 (got $VRC)"
      show "$T/v.out" "$T/v.err"
    fi
  done
done

# Printed as an array per page, the answer is several JSON values, and jq
# goes by the last one only, in `jq -e` and in its exit status alike (jq
# 1.7.1, measured 2026-10-17: an error on an earlier input still exits 0).
# Unmerged, a rule that is not an object on page 1 of 2 read as a clean pass;
# it must fail the answer as it does when there is one page.
fake_repo topcoder1/badpage "$(rules_after 100 test | jq -c '.[0] = "PRIVATE-BODY-CANARY-badpage"')" ci.yml
touch "$T/gh/topcoder1/badpage/pages_apart"
run_validator topcoder1/badpage
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/badpage/rules/branches/main did not answer a valid list of rules" &&
  api_error_only && no_body_bytes; then
  pass "h: a bad rule on page 1 of 2 exits 3 and echoes none of the answer"
else
  fail "h: a bad rule on page 1 of 2 should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

rule_pages() { # owner/repo, form, page 1's body, page 2's body or HTTP status
  # GitHub's two pages, which gh --paginate prints in `form`: as one array
  # (gh-2.97.0) or as an array per page.
  local d="$T/gh/$1/rule-pages"
  mkdir -p "$d"
  if [[ $2 == array-per-page ]]; then touch "$T/gh/$1/pages_apart"; fi
  printf '%s' "$3" > "$d/1.json"
  case "$4" in
    [0-9][0-9][0-9]) echo "$4" > "$d/2.fail" ;;
    *) printf '%s' "$4" > "$d/2.json" ;;
  esac
}
page1=$(rules_after 29 "plan-proofs / verify" | sed 's#"o/r"#"PRIVATE-BODY-CANARY-page1"#g')
for form in array-per-page gh-2.97.0; do
  # A null page 2. An array per page prints `[page 1]null`, and jq's `add`
  # takes a null for nothing at all: merged, it is page 1 alone, judged as if
  # it held every rule, and page 1's phantom would exit 1. gh 2.97.0 prints
  # `[page 1's rules null`, which is not JSON at all.
  r="topcoder1/nullpage-$form"
  fake_repo "$r" '[]' ci.yml
  rule_pages "$r" "$form" "$page1" null
  run_validator "$r"
  if [[ $VRC -eq 3 ]] &&
    has "$T/v.err" "API error: GET /repos/$r/rules/branches/main did not answer a valid list of rules" &&
    api_error_only && no_body_bytes; then
    pass "h: a page 2 that is not a list exits 3 and echoes none of the answer ($form)"
  else
    fail "h: a null page 2 ($form) should exit 3 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi

  # A page 2 that fails: gh --paginate exits 1 there, after printing the
  # pages before it, and page 1's rules must never be judged on their own,
  # nor printed.
  r="topcoder1/failpage-$form"
  fake_repo "$r" '[]' ci.yml
  rule_pages "$r" "$form" "$(rules_after 29 test | sed 's#"o/r"#"PRIVATE-BODY-CANARY-page1"#g')" 403
  run_validator "$r"
  if [[ $VRC -eq 3 ]] &&
    has "$T/v.err" "API error: GET /repos/$r/rules/branches/main failed (HTTP 403)" &&
    has "$T/v.err" "gh: Resource not accessible by personal access token (HTTP 403)" &&
    api_error_only && no_body_bytes; then
    pass "h: a page 2 that fails exits 3 naming its status ($form)"
  else
    fail "h: a page 2 that fails ($form) should exit 3 with HTTP 403 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# ---------------------------------------------------------------------------
# i. Values in the URL are percent-encoded. gh parses the endpoint as a URL,
#    so a value spliced in as it is can read something else: `#` starts a
#    fragment gh never sends, `?` starts the query, and a `%` that starts no
#    %XX escape stops gh before it sends anything, while GitHub decodes any
#    %XX that is left. A `/` is sent as it is.
# ---------------------------------------------------------------------------
# Each file is its repo's only producer of the required check. Unencoded,
# `#` and `?` cut the name to `ci`, a file the repo does not have, `%.`
# stopped gh, and gh filled `{repo}` and `:repo` in with the checkout's repo
# name. A space always worked: gh escapes it itself.
n=0
for name in "ci#2.yml" "ci?2.yml" "50%.yml" "{repo}.yml" ":repo.yml" "ci 2.yml"; do
  n=$((n + 1))
  r="topcoder1/filename$n"
  fake_repo "$r" "$(rules_json test)"
  cp "$T/wf/ci.yml" "$T/gh/$r/workflows/$name"
  run_validator "$r"
  # A name with a character outside [A-Za-z0-9_.-] is printed as a fixed phrase.
  shown="(a file with an unusual name)"
  expect="target/$shown (direct match"
  if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && has "$T/v.out" "$expect"; then
    pass "i: a workflow file named '$name' is read as that file"
  else
    fail "i: the file '$name' should be read as the producer of test, exit 0 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# Only the named branch has rules. Unencoded, `#` cut it to `release` and
# GitHub decoded %41 to `A`: branches with no rules, which read as a clean
# pass. Its workflows are read at the same branch, so each has them too.
fake_repo topcoder1/branches '[]' ci.yml
for branch in "release#2" "rel%41se"; do
  mkdir -p "$T/gh/topcoder1/branches/branch-rules/$branch" "$T/gh/topcoder1/branches/refs/$branch/workflows"
  rules_json test "plan-proofs / verify" > "$T/gh/topcoder1/branches/branch-rules/$branch/rules.json"
  cp "$T/wf/ci.yml" "$T/gh/topcoder1/branches/refs/$branch/workflows/"
done
for branch in "release#2" "rel%41se"; do
  run_validator topcoder1/branches --branch "$branch"
  if [[ $VRC -eq 1 ]] && has "$T/v.out" "(branch: $branch)" &&
    has "$T/v.out" "✓  test" && has "$T/v.out" "✗  plan-proofs / verify"; then
    pass "i: --branch '$branch' reads that branch's rules"
  else
    fail "i: --branch '$branch' should read its own rules and find the phantom, exit 1 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# The endpoint is sent percent-encoded, and printed with a workflow file name
# only when the name is plain (a fixed phrase otherwise): a file read that
# fails, a file answer that is not base64 content, and a rules answer that is
# not a list, for a branch whose `/` is sent as it is.
fake_repo topcoder1/sent "$(rules_json test)"
cp "$T/wf/ci.yml" "$T/gh/topcoder1/sent/workflows/ci#2.yml"
echo "contents/.github/workflows/ci%232.yml?ref=$SHA_MAIN 404" > "$T/gh/topcoder1/sent/fail"
run_validator topcoder1/sent
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/sent/contents/.github/workflows/(a file with an unusual name)?ref=$SHA_MAIN failed (HTTP 404)" &&
  api_error_only; then
  pass "i: a failed read of 'ci#2.yml' names its endpoint with the fixed phrase for the name"
else
  fail "i: the 404 on 'ci#2.yml' should name .../(a file with an unusual name)?ref=$SHA_MAIN (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/sent2 "$(rules_json test)"
cp "$T/wf/ci.yml" "$T/gh/topcoder1/sent2/workflows/ci#2.yml"
answer topcoder1/sent2 "ci#2.yml" '{"type":"file","name":"ci#2.yml","encoding":"base64","content":"PRIVATE-BODY-CANARY not base64!"}'
run_validator topcoder1/sent2
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/sent2/contents/.github/workflows/(a file with an unusual name)?ref=$SHA_MAIN did not answer base64 file content" &&
  api_error_only && no_body_bytes; then
  pass "i: a 'ci#2.yml' answer that is not base64 content names its endpoint with the fixed phrase"
else
  fail "i: the bad answer for 'ci#2.yml' should name .../(a file with an unusual name)?ref=$SHA_MAIN (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/sent3 '[]' ci.yml
mkdir -p "$T/gh/topcoder1/sent3/branch-rules/rel/main#x"
echo '{"message":"not a list","leak":"PRIVATE-BODY-CANARY-branch"}' > "$T/gh/topcoder1/sent3/branch-rules/rel/main#x/rules.json"
run_validator topcoder1/sent3 --branch "rel/main#x"
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/sent3/rules/branches/rel/main%23x did not answer a valid list of rules" &&
  api_error_only && no_body_bytes; then
  pass "i: a rules answer for 'rel/main#x' that is not a list names its endpoint as sent"
else
  fail "i: the bad rules answer for 'rel/main#x' should name .../rel/main%23x (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# ---------------------------------------------------------------------------
# j. A rule the filter cannot read is an API error, never "no required checks"
#    (2026-10-17). The shape check asked for an array of objects and no more,
#    and the filter keeps the rules whose type is required_status_checks and
#    reads their checks with `[]?`: a rule with no string type, a
#    required_status_checks rule with no list of checks, or a check with an
#    empty context read as "no required_status_checks rule", exit 0, so the
#    fleet filed the repo as clean and opened no issue, and whatever check
#    the rule required was never validated. A check with no context, or a
#    number for one, read as a phantom named `null` or `5`; a check that is
#    not an object crashed the filter, exit 4; and a context that was an
#    object was printed, the answer's own bytes, into the public digest.
#    The copy in the fleet's private Claude configuration repository has
#    required this shape since one of its earlier pull requests.
# ---------------------------------------------------------------------------
# Each answer is clean-a's with one defect, every ruleset_source in it a
# canary, which an edit can also use as $c. A jq error inside fake_repo's
# arguments would serve an empty answer, which exits 3 with the same message:
# a case that tested nothing would pass. So a broken edit fails here.
malformed() { # owner/repo, a jq edit of clean-a's rules answer
  local answer
  if answer=$(rules_json test |
    jq -c --arg c "PRIVATE-BODY-CANARY-${1#*/}" "map(.ruleset_source = \$c) | $2") &&
    jq -e --arg c "PRIVATE-BODY-CANARY-${1#*/}" 'type == "array" and (tostring | contains($c))' \
      > /dev/null 2>&1 <<< "$answer"; then
    fake_repo "$1" "$answer" ci.yml
  else
    fail "j: the edit '$2' did not build a rules answer for $1"
  fi
}
malformed topcoder1/notype 'del(.[1].type)'
malformed topcoder1/numtype '.[1].type = 7'
malformed topcoder1/nolist '.[1].parameters = {}'
malformed topcoder1/stringlist '.[1].parameters.required_status_checks = "test"'
# `[]?` iterates an object's values as it does a list's elements.
malformed topcoder1/objectlist '.[1].parameters.required_status_checks = {}'
malformed topcoder1/stringcheck '.[1].parameters.required_status_checks = ["test"]'
malformed topcoder1/nocontext '.[1].parameters.required_status_checks = [{integration_id: 15368}]'
malformed topcoder1/emptycontext '.[1].parameters.required_status_checks[0].context = ""'
malformed topcoder1/numcontext '.[1].parameters.required_status_checks[0].context = 5'
# A good rule does not vouch for a bad one beside it: ci.yml produces the good
# rule's `test`, and the bad rule's checks are unknown.
malformed topcoder1/onebadrule '. + [{type: "required_status_checks", parameters: {}}]'
# A bad check beside a good one in the same list, after it and before it.
malformed topcoder1/badsecondcheck '.[1].parameters.required_status_checks += [{context: ""}]'
malformed topcoder1/badfirstcheck '.[1].parameters.required_status_checks = [{integration_id: 15368}] + .[1].parameters.required_status_checks'
# Parameters that are not an object make the check itself fail in jq, whose
# error must reach neither stream.
malformed topcoder1/stringparams '.[1].parameters = "x"'
# A context that is an object, which the old filter printed into the output.
# shellcheck disable=SC2016  # $c is the edit's jq variable, the canary
malformed topcoder1/objectcontext '.[1].parameters.required_status_checks[0].context = {k: $c}'
# The whole output, byte for byte, is the header and the API error: no
# verdict, and no byte of the answer from any field, canary or not. (cmp, as
# $(...) would drop trailing newlines.)
for r in notype numtype nolist stringlist objectlist stringcheck nocontext emptycontext numcontext \
  objectcontext onebadrule badsecondcheck badfirstcheck stringparams; do
  run_validator "topcoder1/$r"
  printf '%s\n' "==> Validating required status checks for topcoder1/$r (branch: main)" > "$T/j.out"
  printf '%s\n' "  API error: GET /repos/topcoder1/$r/rules/branches/main did not answer a valid list of rules" > "$T/j.err"
  if [[ $VRC -eq 3 ]] && cmp -s "$T/j.out" "$T/v.out" && cmp -s "$T/j.err" "$T/v.err"; then
    pass "j: a rules answer with a malformed rule ($r) exits 3 with the endpoint and nothing else"
  else
    fail "j: $r should exit 3 with only the API error for its endpoint (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# Through the fleet: ERRORs that name the endpoint and carry none of the
# answer, so the digest step opens the issue. Before, the run was "All 3
# repos clean." and opened none.
run_fleet "topcoder1/clean-a topcoder1/notype topcoder1/nolist"
if [[ $FRC -eq 3 ]] &&
  has "$T/digest.md" "Fleet: 3 repos audited (1 clean, 0 with findings, 0 with required checks missing, 2 could not be audited)" &&
  has "$T/digest.md" "### topcoder1/notype — ERROR: not audited (exit 3: GitHub API error)" &&
  has "$T/digest.md" "### topcoder1/nolist — ERROR: not audited (exit 3: GitHub API error)" &&
  has "$T/digest.md" "API error: GET /repos/topcoder1/nolist/rules/branches/main did not answer a valid list of rules" &&
  ! grep -q "PRIVATE-BODY-CANARY" "$T/digest.md" "$T/f.err" &&
  [[ "$(needs_issue "$T/digest.md" "$T/clean.md")" == yes ]]; then
  pass "j: the fleet files malformed rules answers as ERRORs, and the digest step opens the issue"
else
  fail "j: malformed rules answers should be fleet ERRORs that open the issue (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi

# Still valid: rules of other types with their own parameters, a check with an
# integration_id beside its context, as GitHub answers, and a
# required_status_checks rule whose list is empty, which requires nothing.
fake_repo topcoder1/fullshape "$(rules_json test | jq -c '
  .[1].parameters.required_status_checks[0].integration_id = 15368
  | . + [{type: "pull_request", parameters: {required_approving_review_count: 1, dismiss_stale_reviews_on_push: true}},
         {type: "non_fast_forward"}]')" ci.yml
run_validator topcoder1/fullshape
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && ! grep -q "API error" "$T/v.err"; then
  pass "j: a full rules answer (other rule types, a check's integration_id) is validated, exit 0"
else
  fail "j: fullshape should pass the shape check and validate test, exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/emptychecks "$(rules_json test | jq -c '.[1].parameters.required_status_checks = []')" ci.yml
run_validator topcoder1/emptychecks
if [[ $VRC -eq 0 ]] && has "$T/v.out" "no required_status_checks rule on main" &&
  ! grep -q "API error" "$T/v.err"; then
  pass "j: a required_status_checks rule with an empty list requires nothing, exit 0"
else
  fail "j: an empty list of checks should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# ---------------------------------------------------------------------------
# Negative controls: the old code, verbatim from origin/main at bd86424
# (scripts/validate-required-checks.sh lines 61-72, 94-95, 97-98), in its own
# bash process under the old script's `set -euo pipefail`, against the same
# shim answers. (A function in this script would run with -e ignored, since
# every call here sits left of a `||`.)
# ---------------------------------------------------------------------------
cat > "$T/old.sh" <<'OLD'
set -euo pipefail
case "$1" in
  rules)
    REPO="$2" BRANCH=main RULESET_NAME_GLOB="main-protection*"
    RULESET_DATA=$(gh api "/repos/$REPO/rules/branches/$BRANCH" 2>/dev/null || true)
    if [[ -z "$RULESET_DATA" || "$RULESET_DATA" == "null" ]]; then
      echo "  no branch rules found for $BRANCH" >&2
      exit 0
    fi
    CONTEXTS=$(echo "$RULESET_DATA" | jq -r \
      --arg glob "$RULESET_NAME_GLOB" \
      '.[]
       | select(.type=="required_status_checks")
       | select((.ruleset_source_type // "") | ascii_downcase == "repository" or true)
       | .parameters.required_status_checks[]?.context' \
      | sort -u)
    echo "$CONTEXTS" ;;
  listing)
    repo="$2"
    listing=$(gh api "/repos/$repo/contents/.github/workflows" 2>/dev/null || echo '[]')
    echo "$listing" | jq -r '.[]? | select(.name | endswith(".yml") or endswith(".yaml")) | .name' | while read -r f; do
      echo "$f"
    done ;;
  file)
    repo="$2" f="$3" out_dir="$4"
    gh api "/repos/$repo/contents/.github/workflows/$f" --jq '.content' 2>/dev/null \
      | base64 -d > "$out_dir/$f" || true ;;
esac
OLD
old() { PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$T/old.sh" "$@" < /dev/null; }

NRC=0
old rules topcoder1/badtoken > /dev/null 2> "$T/n1.err" || NRC=$?
if [[ $NRC -eq 5 ]] && has "$T/n1.err" 'jq: error (at <stdin>:5): Cannot index string with string "type"'; then
  pass "n1: the old rules fetch dies with run 38234284948's jq exit 5 on the same 401"
else
  fail "n1: the old rules fetch should reproduce jq exit 5 (got $NRC)"
  show "$T/n1.err"
fi

NRC=0
old rules topcoder1/offline > /dev/null 2> "$T/n4.err" || NRC=$?
if [[ $NRC -eq 0 ]] && has "$T/n4.err" "no branch rules found for main"; then
  pass "n4: the old rules fetch passed a repo it never reached as 'no branch rules found' (rc 0)"
else
  fail "n4: the old rules fetch should read no response as no rules (got $NRC)"
  show "$T/n4.err"
fi

NRC=0
old listing topcoder1/nolisting > "$T/n2.out" 2> /dev/null || NRC=$?
if [[ $NRC -eq 0 && ! -s "$T/n2.out" ]]; then
  pass "n2: the old listing fetch read the 403 as an empty workflow directory (rc 0)"
else
  fail "n2: the old listing fetch should swallow the 403 (got rc $NRC)"
  show "$T/n2.out"
fi

mkdir -p "$T/old-target"
NRC=0
old file topcoder1/nofile ci.yml "$T/old-target" > /dev/null 2>&1 || NRC=$?
if [[ $NRC -eq 0 && -f "$T/old-target/ci.yml" && ! -s "$T/old-target/ci.yml" ]]; then
  pass "n3: the old per-file fetch turned the 404 into an empty ci.yml (rc 0)"
else
  fail "n3: the old per-file fetch should swallow the 404 (got rc $NRC)"
fi

# ---------------------------------------------------------------------------
# Shim controls. Cases h and i tell the fix from the bug only while the shim
# reads a request the way gh and GitHub do (measured: see the shim). These pin
# it on the requests origin/main at 71322c5 sent, the rules call without
# --paginate and each value as it was given, and on both forms --paginate
# prints.
# ---------------------------------------------------------------------------
shim() { # endpoint [gh args...] -> $SHRC, $T/s.out, $T/s.err
  SHRC=0
  GH_FAKE="$T/gh" "$T/bin/gh" api "$@" > "$T/s.out" 2> "$T/s.err" < /dev/null || SHRC=$?
}

fake_repo topcoder1/rules31 "$(rules_after 30 test)"
shim /repos/topcoder1/rules31/rules/branches/main
s1_first=$(jq -c '[length, any(.[]; .type == "required_status_checks")]' "$T/s.out" 2> /dev/null || true)
shim "/repos/topcoder1/rules31/rules/branches/main?page=2"
s1_second=$(jq -c 'map(.ruleset_id)' "$T/s.out" 2> /dev/null || true)
shim "/repos/topcoder1/rules31/rules/branches/main?per_page=100"
s1_whole=$(jq -c length "$T/s.out" 2> /dev/null || true)
shim "/repos/topcoder1/rules31/rules/branches/main?per_page=1&page=2"
s1_amp=$(jq -c 'map(.ruleset_id)' "$T/s.out" 2> /dev/null || true)
shim "/repos/topcoder1/rules31/rules/branches/main?per_page=1%zz&page=2"
s1_bad="$SHRC $(wc -c < "$T/s.out" | tr -d ' ')"
if [[ $s1_first == "[30,false]" && $s1_second == "[31]" && $s1_whole == 31 &&
  $s1_amp == "[2]" && $s1_bad == "1 0" ]] && has "$T/s.err" "gh: HTTP 400"; then
  pass "s1: the rules answer comes 30 rules a page; per_page and page select, & splits, a bad % in the query gets HTTP 400"
else
  fail "s1: expected [30,false] [31] 31 [2] '1 0', got $s1_first $s1_second $s1_whole $s1_amp '$s1_bad'"
  show "$T/s.err"
fi

fake_repo topcoder1/rules101 "$(rules_after 100 test)"
shim /repos/topcoder1/rules101/rules/branches/main --paginate
s2_one=$(jq -c length "$T/s.out" 2> /dev/null | tr '\n' ' ' || true)
touch "$T/gh/topcoder1/rules101/pages_apart"
shim /repos/topcoder1/rules101/rules/branches/main --paginate
s2_apart=$(jq -c length "$T/s.out" 2> /dev/null | tr '\n' ' ' || true)
if [[ $s2_one == "101 " && $s2_apart == "100 1 " ]]; then
  pass "s2: --paginate asks for 100 rules a page and prints every page, as one array or an array per page"
else
  fail "s2: expected page lengths '101 ' and '100 1 ', got '$s2_one' and '$s2_apart'"
fi

fake_repo topcoder1/pagebytes '[]'
pb="$T/gh/topcoder1/pagebytes/rule-pages"
mkdir -p "$pb"
printf '%s' '[{"type":"deletion"}]' > "$pb/1.json"
printf '%s' '[{"type":"creation"}]' > "$pb/2.json"
shim /repos/topcoder1/pagebytes/rules/branches/main
s3_one="$SHRC $(cat "$T/s.out")"
shim /repos/topcoder1/pagebytes/rules/branches/main --paginate
s3_joined="$SHRC $(cat "$T/s.out")"
touch "$T/gh/topcoder1/pagebytes/pages_apart"
shim /repos/topcoder1/pagebytes/rules/branches/main --paginate
s3_apart="$SHRC $(cat "$T/s.out")"
rm "$T/gh/topcoder1/pagebytes/pages_apart"
printf '%s' '[]' > "$pb/2.json"
shim /repos/topcoder1/pagebytes/rules/branches/main --paginate
s3_empty="$SHRC $(cat "$T/s.out")"
printf '%s' null > "$pb/2.json"
shim /repos/topcoder1/pagebytes/rules/branches/main --paginate
s3_null="$SHRC $(cat "$T/s.out")"
rm "$pb/2.json"
echo 403 > "$pb/2.fail"
shim /repos/topcoder1/pagebytes/rules/branches/main --paginate
s3_fail="$SHRC $(cat "$T/s.out")"
if [[ $s3_one == '0 [{"type":"deletion"}]' &&
  $s3_joined == '0 [{"type":"deletion"},{"type":"creation"}]' &&
  $s3_apart == '0 [{"type":"deletion"}][{"type":"creation"}]' &&
  $s3_empty == '0 [{"type":"deletion"} ]' &&
  $s3_null == '0 [{"type":"deletion"}null' &&
  $s3_fail == '1 [{"type":"deletion"}{"message":"Resource not accessible by personal access token",'* ]] &&
  has "$T/s.err" "gh: Resource not accessible by personal access token (HTTP 403)"; then
  pass "s3: GitHub's pages print as gh prints them: one page alone, joined into one array or an array per page, an empty page 2 as ' ]', a null and a failing page 2 joined in as they came"
else
  fail "s3: unexpected page bytes"
  printf '%s\n' "$s3_one" "$s3_joined" "$s3_apart" "$s3_empty" "$s3_null" "$s3_fail"
fi

fake_repo topcoder1/unencoded '[]' ci.yml
uw="$T/gh/topcoder1/unencoded/workflows"
printf 'cut\n' > "$uw/ci"
for name in "ci#2.yml" "ci?2.yml" "50%.yml" "ci-workflows.yml"; do cp "$T/wf/ci.yml" "$uw/$name"; done
for branch in release relAse main; do
  mkdir -p "$T/gh/topcoder1/unencoded/branch-rules/$branch"
  rules_json "from $branch" > "$T/gh/topcoder1/unencoded/branch-rules/$branch/rules.json"
done
unencoded() { # endpoint after /repos/topcoder1/unencoded/, a jq filter, what it must read
  shim "/repos/topcoder1/unencoded/$1"
  local got
  got=$(jq -r "$2" "$T/s.out" 2> /dev/null || true)
  if [[ $SHRC -eq 0 && $got == "$3" ]]; then
    pass "s4: an unencoded '$1' reads $3"
  else
    fail "s4: '$1' should read $3, got '$got' (rc $SHRC)"
    show "$T/s.err"
  fi
}
unencoded "contents/.github/workflows/ci#2.yml" .name ci
unencoded "contents/.github/workflows/ci?2.yml" .name ci
unencoded "rules/branches/release#2" '.[1].parameters.required_status_checks[0].context' "from release"
unencoded "rules/branches/rel%41se" '.[1].parameters.required_status_checks[0].context' "from relAse"
unencoded "contents/.github/workflows/{repo}.yml" .name ci-workflows.yml
unencoded "contents/.github/workflows/:repo.yml" .name ci-workflows.yml
unencoded "rules/branches/{branch}" '.[1].parameters.required_status_checks[0].context' "from main"
shim "/repos/topcoder1/unencoded/contents/.github/workflows/50%.yml"
if [[ $SHRC -eq 1 && ! -s "$T/s.out" ]] && has "$T/s.err" "invalid URL escape"; then
  pass "s4: an unencoded '50%.yml' fails in gh, an invalid URL escape, before anything is sent"
else
  fail "s4: '50%.yml' should fail in gh with rc 1 and no answer (got rc $SHRC)"
  show "$T/s.out" "$T/s.err"
fi

# ---------------------------------------------------------------------------
# k. The review gate. Fixtures are synthetic (placeholder repos).
# ---------------------------------------------------------------------------
# The review-gate caller template, built from parts so a case can change one:
# gate_yml prints it, and a P_<part> set before the call (in a subshell)
# replaces that part; "" drops it. P_JOBX adds lines to the job, P_SEC
# replaces its `secrets:` line. gate_variant edits the printed file by text.
GT_PRT='  pull_request_target:
    types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]'
GT_RUN='  workflow_run:
    workflows: ["PR Review", "PR Codex Review"]
    types: [completed]'
GT_SCHED="  schedule:
    - cron: '41 */3 * * *'"
GT_TOP='permissions: {}'
GT_CONC='concurrency:
  group: review-gate-${{ github.event.pull_request.head.ref || github.event.workflow_run.head_branch || github.run_id }}
  cancel-in-progress: false'
GT_PERMS='    permissions:
      checks: write
      contents: read
      pull-requests: read
      issues: read
      actions: read'
GT_USES='    uses: topcoder1/ci-workflows/.github/workflows/review-gate.yml@main'
GT_WITH='    with:
      codex_classes: blocked,sensitive,standard'
gate_yml() {
  # shellcheck disable=SC2016 # the ${{ }} expressions are the workflow's, written as they are
  printf '%s\n' "name: Review Gate" "on:" "${P_PRT-$GT_PRT}" "${P_RUN-$GT_RUN}" "${P_SCHED-$GT_SCHED}" \
    "  workflow_dispatch:" "${P_TOP-$GT_TOP}" "${P_CONC-$GT_CONC}" "jobs:" "${P_JOB-  gate:}" "${P_JOBX-}" "${P_PERMS-$GT_PERMS}" \
    "${P_USES-$GT_USES}" "${P_WITH-$GT_WITH}" "${P_SEC-    secrets:}" \
    '      ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}' \
    '      OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}'
}
gate_yml > "$T/wf/gate-caller.yml"
gate_variant() { # case, old text, new text -> $T/wf/g-<case>.yml: the template with the first <old> replaced
  python3 -I -c 'import sys
t = open(sys.argv[1], encoding="utf-8").read()
assert sys.argv[2] in t, sys.argv[2]
sys.stdout.write(t.replace(sys.argv[2], sys.argv[3], 1))' "$T/wf/gate-caller.yml" "$2" "$3" > "$T/wf/g-$1.yml"
}
cat > "$T/wf/gate-push-only.yml" <<'YML'
name: Review gate
on:
  push:
jobs:
  gate:
    if: github.event_name == 'push'
    uses: topcoder1/ci-workflows/.github/workflows/review-gate.yml@main
YML
rules_ids() { # "context:integration_id" ... (id may be empty: no key) -> a rules answer
  local out="" e c i
  for e in "$@"; do
    c="${e%%:*}"
    i="${e#*:}"
    if [[ -n "$i" ]]; then
      out="$out${out:+,}{\"context\":\"$c\",\"integration_id\":$i}"
    else
      out="$out${out:+,}{\"context\":\"$c\"}"
    fi
  done
  printf '[{"type":"required_status_checks","parameters":{"required_status_checks":[%s]},"ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1}]\n' "$out"
}
risk() { # owner/repo, file content -> the repo's base risk-paths.yml
  printf '%s\n' "$2" > "$T/gh/$1/risk-paths.yml"
}
GATE_FAIL_LINE="==> FAIL: review_gate is enforce but review-gate is not required and pinned to GitHub Actions (15368)"

# A required review-gate is credited only to a caller equal to the template
# but for three holes and one pair of lines, only as
# .github/workflows/review-gate.yml, and only
# under review_gate: enforce (k10-k12).
GATE_CREDIT="the audit credits only a file equal to the review-gate caller template, but for its three holes and the pair publish_status: true with statuses: write (both or neither)"
fake_repo acme/gate-ok "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/gate-ok "review_gate: enforce"
fake_repo acme/gate-nocaller "$(rules_ids test: review-gate:15368)" ci.yml
risk acme/gate-nocaller "review_gate: enforce"
fake_repo acme/gate-pushonly "$(rules_ids test: review-gate:15368)" ci.yml gate-push-only.yml
risk acme/gate-pushonly "review_gate: enforce"
run_validator acme/gate-ok
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  review-gate" && ! has "$T/v.out" "FAIL" &&
  has "$T/v.out" "target/review-gate.yml (equals the review-gate caller template but for its holes, review_gate: enforce)"; then
  pass "k1: a required review-gate with a caller equal to the template is no phantom (exit 0)"
else
  fail "k1: review-gate with a template-shaped caller should exit 0 with a ✓ (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
run_validator acme/gate-nocaller
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" && has "$T/v.out" "✓  test" &&
  has "$T/v.out" "no job calls topcoder1/ci-workflows/.github/workflows/review-gate.yml; install the review-gate caller template" &&
  ! has "$T/v.out" "$GATE_FAIL_LINE"; then
  pass "k1: enforce, pinned, no caller: a phantom (exit 1) whose line says to install the template"
else
  fail "k1: acme/gate-nocaller should exit 1 naming the missing caller (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
run_validator acme/gate-pushonly
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" && has "$T/v.out" "✓  test" &&
  has "$T/v.out" "target/review-gate.yml is not the template: name: the template has 'Review Gate'; this file has a string"; then
  pass "k1: a push-only caller is a phantom (exit 1), its line names the first path that differs"
else
  fail "k1: acme/gate-pushonly should exit 1 naming the first path that differs (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# enforce: each way the rules can fail to require the pinned gate. Before the
# FAIL line, one line names the file read and both ways out: during a
# rollback (the rule goes first, then the mode, in a later PR) requiring the
# check again would undo it.
line_of() { awk -v s="$2" 'index($0, s) { print NR; exit }' "$1"; } # file, literal -> first line number
GATE_ADVICE="or, when rolling the gate back, set review_gate to shadow or remove it"
gate_exit6() { # repo, label
  run_validator "acme/$1"
  local advice_at fail_at
  advice_at=$(line_of "$T/v.out" "$GATE_ADVICE")
  fail_at=$(line_of "$T/v.out" "$GATE_FAIL_LINE")
  if [[ $VRC -eq 6 ]] && has "$T/v.out" "$GATE_FAIL_LINE" && ! has "$T/v.out" "==> OK" &&
    ! grep -q "internal error" "$T/v.err" &&
    has "$T/v.out" "review_gate is enforce in main's .github/risk-paths.yml:" &&
    [[ -n "$advice_at" && -n "$fail_at" && $advice_at -lt $fail_at ]]; then
    pass "k2: $2: enforce without the pinned required review-gate exits 6, naming main's file and the rollback"
  else
    fail "k2: $2: should exit 6 with the advice line, then the FAIL line (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
fake_repo acme/e-norule "$(rules_ids test:)" ci.yml gate-caller.yml
risk acme/e-norule "review_gate: enforce"
gate_exit6 e-norule "no review-gate rule"
fake_repo acme/e-nopin "$(rules_ids test: review-gate:)" ci.yml gate-caller.yml
risk acme/e-nopin "review_gate: enforce"
gate_exit6 e-nopin "required, no integration_id"
fake_repo acme/e-otherapp "$(rules_ids test: review-gate:99)" ci.yml gate-caller.yml
risk acme/e-otherapp "review_gate: enforce"
gate_exit6 e-otherapp "pinned to another app"
fake_repo acme/e-strid '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"review-gate","integration_id":"15368"}]}}]' ci.yml gate-caller.yml
risk acme/e-strid "review_gate: enforce"
gate_exit6 e-strid "integration_id as a string"
# Requiring review-gate (shadow) is its own finding (k13 below): no job posts
# it, the gate does while in shadow, and stops at enforce. With enforce and no
# pinned review-gate, the finding outranks 6 and both FAIL lines print.
M4_LINE="never require the shadow check; the gate stops posting it at enforce, and every PR then waits on it"
fake_repo acme/e-shadow "$(rules_ids test: "review-gate (shadow):15368")" ci.yml gate-caller.yml
risk acme/e-shadow "review_gate: enforce"
run_validator acme/e-shadow
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate (shadow)" && has "$T/v.out" "$M4_LINE" &&
  has "$T/v.out" "==> FAIL: one or more required contexts will never report on PRs." &&
  has "$T/v.out" "$GATE_FAIL_LINE" && has "$T/v.out" "$GATE_ADVICE"; then
  pass "k2: only review-gate (shadow) pinned: its own finding outranks 6 (exit 1, both FAIL lines)"
else
  fail "k2: e-shadow should exit 1 with the shadow line and both FAIL lines (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# No required check at all. The caller scan runs first: a repo that runs the
# fleet's CI exits 5 with the MISSING line and the gate's lines. Exit 6 hid
# MISSING there, and its remedy, a rule for review-gate, then switched
# MISSING off for good, since a rule applied. Exit 6 alone means no workflow
# calls a ci-workflows reusable, so no gate caller either.
fake_repo acme/e-norequired '[]' ci.yml gate-caller.yml
risk acme/e-norequired "review_gate: enforce"
run_validator acme/e-norequired
advice_at=$(line_of "$T/v.out" "$GATE_ADVICE")
fail_at=$(line_of "$T/v.out" "$GATE_FAIL_LINE")
if [[ $VRC -eq 5 ]] &&
  has "$T/v.out" "==> MISSING: this repo runs the fleet's CI, but no required status check applies to main." &&
  has "$T/v.out" "workflows that call a topcoder1/ci-workflows reusable: review-gate.yml" &&
  has "$T/v.out" "$GATE_FAIL_LINE" && [[ -n "$advice_at" && -n "$fail_at" && $advice_at -lt $fail_at ]] &&
  ! grep -q "internal error" "$T/v.err"; then
  pass "k2: no required check at all, with a ci-workflows caller: exit 5, with the MISSING and the gate lines"
else
  fail "k2: e-norequired should exit 5 with the MISSING line, the advice and the gate FAIL line (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/e-nocaller '[]' ci.yml
risk acme/e-nocaller "review_gate: enforce"
gate_exit6 e-nocaller "no required check at all and no ci-workflows caller"
if has "$T/v.out" "==> MISSING" || ! has "$T/v.out" "no workflow calls a topcoder1/ci-workflows reusable"; then
  fail "k2: e-nocaller should say no workflow calls a ci-workflows reusable, and print no MISSING line"
  show "$T/v.out"
fi
# The scan reads the workflows first, so a failure there exits 3, never 6.
fake_repo acme/e-nolisting '[]' ci.yml gate-caller.yml
risk acme/e-nolisting "review_gate: enforce"
echo "contents/.github/workflows?ref=$SHA_MAIN 403" > "$T/gh/acme/e-nolisting/fail"
run_validator acme/e-nolisting
if [[ $VRC -eq 3 ]] && api_error_only && ! has "$T/v.out" "==> MISSING" &&
  has "$T/v.err" "API error: GET /repos/acme/e-nolisting/contents/.github/workflows?ref=$SHA_MAIN failed (HTTP 403)"; then
  pass "k2: no required check, enforce, and a 403 on the workflows listing: exit 3"
else
  fail "k2: e-nolisting should exit 3 on the listing's 403 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/e-quoted "$(rules_ids test:)" ci.yml
risk acme/e-quoted "# header
review_gate: \"enforce\"   # comment
other: 1"
gate_exit6 e-quoted "quoted value with a comment"

# enforce with the pinned rule and a caller is clean; the pin may sit beside others.
fake_repo acme/e-ok "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/e-ok "review_gate: enforce"
run_validator acme/e-ok
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  review-gate" && has "$T/v.out" "==> OK"; then
  pass "k3: enforce with review-gate pinned to 15368 and a caller exits 0"
else
  fail "k3: enforce with the pinned rule should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# Shadow, no key and no file add no check.
no_new_check() { # repo, label, file content
  fake_repo "acme/$1" "$(rules_ids test:)" ci.yml
  risk "acme/$1" "$3"
  run_validator "acme/$1"
  if [[ $VRC -eq 0 ]] && has "$T/v.out" "==> OK"; then
    pass "k4: $2 adds no check (exit 0)"
  else
    fail "k4: $2 should exit 0 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
no_new_check s-shadow "review_gate: shadow" "review_gate: shadow"
no_new_check s-none "no review_gate key" "risk:
  blocked: ['**/auth/**']"
no_new_check s-comment "a commented-out key" "# review_gate: enforce"
no_new_check s-nested "a nested review_gate key" "other:
  review_gate: enforce"
no_new_check s-empty "a file of one blank line" ""
# A zero-byte file is a file with no key (the contents API answers ""), never
# an API error.
fake_repo acme/s-zero "$(rules_ids test:)" ci.yml
: > "$T/gh/acme/s-zero/risk-paths.yml"
run_validator acme/s-zero
if [[ $VRC -eq 0 ]] && has "$T/v.out" "==> OK" && ! grep -q "API error" "$T/v.err"; then
  pass "k4: a zero-byte risk-paths.yml is a file with no key (exit 0)"
else
  fail "k4: a zero-byte risk-paths.yml should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/s-nofile "$(rules_ids test:)" ci.yml
run_validator acme/s-nofile
if [[ $VRC -eq 0 ]] && has "$T/gh/calls.log" "contents/.github/risk-paths.yml?ref=$SHA_MAIN"; then
  pass "k4: no risk-paths.yml (404) adds no check, and the base branch's file was asked for"
else
  fail "k4: a repo with no risk-paths.yml should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err" "$T/gh/calls.log"
fi

# k8. review_gate is read exactly as the gate reads it. A key present with any
# value but exactly `shadow` or `enforce` exits 4 (the gate's config check
# refuses each one, so the gate cannot run there): never "not enforce", which
# no digest would show for an otherwise clean repo. So does a key repeated in
# any mapping, which the gate's YAML parser refuses. No value is printed.
bad_mode() { # repo, label, file content, message
  fake_repo "acme/$1" "$(rules_ids test:)" ci.yml
  risk "acme/$1" "$3"
  run_validator "acme/$1"
  if [[ $VRC -eq 4 ]] && has "$T/v.err" "$4" && no_body_bytes && ! grep -qE "==> (FAIL|OK|MISSING)" "$T/v.out"; then
    pass "k8: $2 exits 4"
  else
    fail "k8: $2 should exit 4 naming '$4' (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
NOT_A_MODE="review_gate in main's .github/risk-paths.yml is neither shadow nor enforce"
bad_mode m-blank 'a trailing blank, "enforce "' 'review_gate: "enforce "' "$NOT_A_MODE"
bad_mode m-case "Enforce" "review_gate: Enforce" "$NOT_A_MODE"
bad_mode m-longer "enforced" "review_gate: enforced" "$NOT_A_MODE"
bad_mode m-bare "a bare review_gate: key" "review_gate:" "$NOT_A_MODE"
bad_mode m-list "[enforce]" "review_gate: [enforce]" "$NOT_A_MODE"
bad_mode m-canary "a value that is a canary" "review_gate: PRIVATE-BODY-CANARY-mode" "$NOT_A_MODE"
bad_mode m-repeat "review_gate given twice" "review_gate: enforce
review_gate: shadow" "main's .github/risk-paths.yml repeats a key"
bad_mode m-repeat-nested "a key repeated in a nested mapping" "review_gate: shadow
always_review:
  PRIVATE-BODY-CANARY-key: ['a/**']
  PRIVATE-BODY-CANARY-key: ['b/**']" "main's .github/risk-paths.yml repeats a key"

# k9. A branch with no risk-paths.yml (404) reads the default branch's, as the
# gate does, and the lines name the file read; a branch with its own file is
# judged by that file alone.
on_release() { # owner/repo, rules answer -> release has those rules and ci.yml
  mkdir -p "$T/gh/$1/branch-rules/release" "$T/gh/$1/refs/release/workflows"
  printf '%s\n' "$2" > "$T/gh/$1/branch-rules/release/rules.json"
  cp "$T/wf/ci.yml" "$T/gh/$1/refs/release/workflows/"
}
fake_repo acme/fb-enforce '[]' ci.yml
on_release acme/fb-enforce "$(rules_ids test:)"
risk acme/fb-enforce "review_gate: enforce"
run_validator acme/fb-enforce --branch release
if [[ $VRC -eq 6 ]] && has "$T/v.out" "$GATE_FAIL_LINE" &&
  has "$T/v.out" "review_gate is enforce in main's .github/risk-paths.yml (release has none)"; then
  pass "k9: release has no risk-paths.yml, main's says enforce: exit 6, naming main's file"
else
  fail "k9: fb-enforce should exit 6 naming main's file (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/fb-none '[]' ci.yml
on_release acme/fb-none "$(rules_ids test:)"
: > "$T/gh/calls.log"
run_validator acme/fb-none --branch release
if [[ $VRC -eq 0 ]] && has "$T/v.out" "==> OK" &&
  grep -qxF "api /repos/acme/fb-none/contents/.github/risk-paths.yml?ref=$SHA_RELEASE" "$T/gh/calls.log" &&
  grep -qxF "api /repos/acme/fb-none" "$T/gh/calls.log" &&
  grep -qxF "api /repos/acme/fb-none/contents/.github/risk-paths.yml?ref=$SHA_MAIN" "$T/gh/calls.log"; then
  pass "k9: neither branch has a risk-paths.yml: exit 0, after asking release, the default branch's name, then main"
else
  fail "k9: fb-none should exit 0 having asked for both files (got $VRC)"
  show "$T/v.out" "$T/v.err" "$T/gh/calls.log"
fi
fake_repo acme/fb-own '[]' ci.yml
on_release acme/fb-own "$(rules_ids test:)"
risk acme/fb-own "review_gate: shadow"
printf 'review_gate: enforce\n' > "$T/gh/acme/fb-own/refs/release/risk-paths.yml"
run_validator acme/fb-own --branch release
if [[ $VRC -eq 6 ]] && has "$T/v.out" "review_gate is enforce in release's .github/risk-paths.yml:"; then
  pass "k9: release's own file (enforce) decides over main's (shadow)"
else
  fail "k9: fb-own should be judged by release's file, exit 6 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The default branch's name comes from GET /repos/<owner>/<repo>: an answer
# that names none, or a failure, exits 3, echoing none of the answer.
fake_repo acme/fb-oddrepo '[]' ci.yml
on_release acme/fb-oddrepo "$(rules_ids test:)"
echo '{"name":"fb-oddrepo","leak":"PRIVATE-BODY-CANARY-repo"}' > "$T/gh/acme/fb-oddrepo/repo.json"
run_validator acme/fb-oddrepo --branch release
if [[ $VRC -eq 3 ]] && has "$T/v.err" "API error: GET /repos/acme/fb-oddrepo did not answer a default branch" &&
  api_error_only && no_body_bytes; then
  pass "k9: a repo answer that names no default branch exits 3, echoing none of it"
else
  fail "k9: fb-oddrepo should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/fb-repo403 '[]' ci.yml
on_release acme/fb-repo403 "$(rules_ids test:)"
echo ". 403" > "$T/gh/acme/fb-repo403/fail"
run_validator acme/fb-repo403 --branch release
if [[ $VRC -eq 3 ]] && has "$T/v.err" "API error: GET /repos/acme/fb-repo403 failed (HTTP 403)" && api_error_only; then
  pass "k9: a 403 on the repo itself, asking its default branch, exits 3"
else
  fail "k9: fb-repo403 should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# k10. A caller is credited only when it EQUALS the review-gate caller
# template but for three holes (2026-12-10): the `uses:` ref, one
# `<minute> */3 * * *` schedule, and a `codex_classes` naming exactly blocked,
# sensitive and standard. The template has no `codex_paths_ignore` input, and
# the file must be .github/workflows/review-gate.yml (a copy elsewhere is
# refused, naming the path, a name printed only when plain). One-by-one shape
# checks left a way around each (a `false` trigger, a cron with no date, an
# expression for the classes, another job inheriting secrets); equality has
# none. A refusal names the file and the first path where it differs and what
# the template has there, never a value from the file (the digest is public:
# every case carries a canary). Rules: only review-gate, pinned; mode: enforce.
gate_case() { # case, expected exit, label, expected text (one line of the output)
  fake_repo "acme/g-$1" "$(rules_ids review-gate:15368)" "g-$1.yml"
  risk "acme/g-$1" "review_gate: enforce"
  run_validator "acme/g-$1"
  local mark="✗" extra="$GATE_CREDIT"
  if [[ $2 -eq 0 ]]; then mark="✓" extra="target/review-gate.yml (equals "; fi
  if [[ $VRC -eq $2 ]] && has "$T/v.out" "$mark  review-gate" && has "$T/v.out" "$4" &&
    has "$T/v.out" "$extra" && no_body_bytes && ! has "$T/v.out" "$GATE_FAIL_LINE" && ! grep -q Traceback "$T/v.err"; then
    pass "k10: $3 (exit $2)"
  else
    fail "k10: $3 should exit $2 with '$4' (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
differs() { # case, label, what the line says after "is not the template: "
  gate_case "$1" 1 "$2" "target/review-gate.yml is not the template: $3"
}
same() { # case, label: credited
  gate_case "$1" 0 "$2" "review_gate: enforce)"
}
# The three the last review found past the shape checks.
gate_variant prt-false "  pull_request_target:
    types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]" "  pull_request_target: false"
differs prt-false "pull_request_target: false" "on.pull_request_target: the template has a mapping; this file has false"
gate_variant cron-31-feb "'41 */3 * * *'" "'0 0 31 2 *'"
differs cron-31-feb "a cron with no date to run on" "on.schedule: the template has one entry, {cron: '<minute> */3 * * *'}, the minute 0-59; this file has a list"
gate_variant classes-expr "codex_classes: blocked,sensitive,standard" 'codex_classes: ${{ vars.PRIVATE_BODY_CANARY_CLASSES }}'
differs classes-expr "an expression for codex_classes" "jobs.gate.with.codex_classes: the template has blocked, sensitive and standard, comma-separated, each once, in any order; this file has a string"
# Everything else must equal the template, at every level.
gate_variant extra-top "permissions: {}" "permissions: {}
env:
  PRIVATE_BODY_CANARY: x"
differs extra-top "an extra top-level key" "the document: this file has an extra key, which the template does not have"
{ gate_yml; printf '%s\n' "  other:" "    runs-on: ubuntu-latest" "    steps:" "      - run: echo ok"; } > "$T/wf/g-extra-job.yml"
differs extra-job "an extra job" "jobs: this file has an extra job, which the template does not have"
{ gate_yml; printf '%s\n' "  secret-job:" "    uses: org/repo/.github/workflows/x.yml@main" "    secrets: inherit"; } > "$T/wf/g-inherit.yml"
differs inherit "another job that inherits the secrets" "jobs: this file has an extra job, which the template does not have"
gate_variant extra-with "codex_classes: blocked,sensitive,standard" "codex_classes: blocked,sensitive,standard
      scripts_ref: main"
differs extra-with "an extra with: input" "jobs.gate.with: this file has an extra key, which the template does not have"
gate_variant no-dispatch "  workflow_dispatch:
" ""
differs no-dispatch "no workflow_dispatch" "on.workflow_dispatch: the template has an empty mapping; this file has no such key"
gate_variant conc-group "group: review-gate-" "group: gate-"
differs conc-group "a changed concurrency group" "concurrency.group: the template has 'review-gate-"
gate_variant every-4h "'41 */3 * * *'" "'41 */4 * * *'"
differs every-4h "a schedule every four hours" "on.schedule: the template has one entry"
gate_variant two-crons "    - cron: '41 */3 * * *'" "    - cron: '41 */3 * * *'
    - cron: '11 */3 * * *'"
differs two-crons "two schedule entries" "on.schedule: the template has one entry"
gate_variant two-classes "codex_classes: blocked,sensitive,standard" "codex_classes: blocked,sensitive"
differs two-classes "codex_classes: blocked,sensitive" "jobs.gate.with.codex_classes: the template has blocked, sensitive and standard"
gate_variant dup-class "codex_classes: blocked,sensitive,standard" "codex_classes: blocked,sensitive,standard,blocked"
differs dup-class "a class listed twice" "jobs.gate.with.codex_classes: the template has blocked, sensitive and standard"
# A refusal names only keys the template has. Any other key of the audited
# file (an extra top-level key, job, input or secret name, or one crafted to
# carry a workflow command, a mention or markdown) is "an extra key" (under
# `jobs`, "an extra job"), never its name: the digest is public and the line
# reaches the audit job's log.
leak_case() { # case, label, canary text that must not reach the output, expected line
  gate_case "$1" 1 "$2" "$4"
  if ! grep -qF -- "$3" "$T/v.out" "$T/v.err" && ! grep -q '^::' "$T/v.out" "$T/v.err"; then
    pass "k10: $2: no text of the key reached the output"
  else
    fail "k10: $2: '$3' or a workflow command reached the output"
    show "$T/v.out" "$T/v.err"
  fi
}
EXTRA_KEY="this file has an extra key, which the template does not have"
gate_variant leak-secret '      OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}' '      OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}
      "PROD_X\n::add-mask::a": x'
leak_case leak-secret "a secret name with a newline and a workflow command" "add-mask" "target/review-gate.yml is not the template: jobs.gate.secrets: $EXTRA_KEY"
gate_variant leak-secret2 '      OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}' '      OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}
      PRIVATE_SECRET_CANARY: ${{ secrets.PRIVATE_SECRET_CANARY }}'
leak_case leak-secret2 "an extra secret name" "PRIVATE_SECRET_CANARY" "target/review-gate.yml is not the template: jobs.gate.secrets: $EXTRA_KEY"
gate_variant leak-with "codex_classes: blocked,sensitive,standard" 'codex_classes: blocked,sensitive,standard
      "@someone-[md](http://evil.example)": 1'
leak_case leak-with "a with: input with a mention and markdown" "someone" "target/review-gate.yml is not the template: jobs.gate.with: $EXTRA_KEY"
{ gate_yml; printf '%s\n' "  PRIVATE_JOB_CANARY:" "    runs-on: ubuntu-latest" "    steps:" "      - run: echo ok"; } > "$T/wf/g-leak-job.yml"
leak_case leak-job "an extra job" "PRIVATE_JOB_CANARY" "target/review-gate.yml is not the template: jobs: this file has an extra job, which the template does not have"
gate_variant leak-top "permissions: {}" "permissions: {}
PRIVATE_TOP_CANARY: x"
leak_case leak-top "an extra top-level key" "PRIVATE_TOP_CANARY" "target/review-gate.yml is not the template: the document: $EXTRA_KEY"
fake_repo acme/leak-name "$(rules_ids review-gate:15368)"
cp "$T/wf/gate-caller.yml" "$T/gh/acme/leak-name/workflows/@someone-[x](http:__e).yml"
risk acme/leak-name "review_gate: enforce"
run_validator acme/leak-name
if [[ $VRC -eq 1 ]] && has "$T/v.out" "target/(a file with an unusual name) is not the template: .github/workflows/(a file with an unusual name): the template is the file .github/workflows/review-gate.yml" &&
  ! grep -qF someone "$T/v.out" "$T/v.err"; then
  pass "k10: a file name with a mention and markdown is printed as 'a file'"
else
  fail "k10: acme/leak-name should print no text of the file name (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# Spellings GitHub reads alike are credited.
gate_variant types-reordered "types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]" "types: [edited, converted_to_draft, ready_for_review, reopened, synchronize, opened]"
same types-reordered "a reordered types list is credited"
gate_variant expr-nospace '${{ secrets.OPENAI_API_KEY }}' '${{secrets.OPENAI_API_KEY}}'
same expr-nospace "an expression written without spaces is credited"
gate_variant owner-case "topcoder1/ci-workflows/" "Topcoder1/CI-Workflows/"
same owner-case "owner and repo in another case are credited"
gate_variant dispatch-braces "  workflow_dispatch:
" "  workflow_dispatch: {}
"
same dispatch-braces "workflow_dispatch: {} is credited"
gate_variant quoted-on "
on:
" '
"on":
'
same quoted-on "a quoted \"on\" key is credited"
for cron in "0 */3 * * *" "05 */3 * * *" "59 */3 * * *"; do
  gate_variant "cron-${cron%% *}" "'41 */3 * * *'" "'$cron'"
  same "cron-${cron%% *}" "the sweep at '$cron' is credited"
done
gate_variant classes-reordered "codex_classes: blocked,sensitive,standard" "codex_classes: standard, sensitive,blocked"
same classes-reordered "codex_classes: standard, sensitive,blocked is credited"
gate_variant ref-sha "review-gate.yml@main" "review-gate.yml@0123456789abcdef0123456789abcdef01234567"
same ref-sha "any ref after the @ is credited"
# A spelling PyYAML's default loader reads as the template's, and GitHub does not.
gate_variant true-on "
on:
" "
true:
"
differs true-on "true: for on" "on: the template has a mapping; this file has no such key"
gate_variant yes-on "
on:
" "
yes:
"
differs yes-on "yes: for on" "on: the template has a mapping; this file has no such key"
gate_variant cap-on "
on:
" "
On:
"
differs cap-on "On: for on" "on: the template has a mapping; this file has no such key"
gate_variant no-false "cancel-in-progress: false" "cancel-in-progress: no"
differs no-false "no for false" "concurrency.cancel-in-progress: the template has false; this file has a string"
gate_variant quoted-false "cancel-in-progress: false" "cancel-in-progress: 'false'"
differs quoted-false "'false' for false" "concurrency.cancel-in-progress: the template has false; this file has a string"
gate_variant merge-key "    permissions:
      checks: write
      contents: read
      pull-requests: read
      issues: read
      actions: read" "    permissions:
      <<: {checks: write, contents: read, pull-requests: read, issues: read, actions: read}"
differs merge-key "a merge key for the permissions" "jobs.gate.permissions.checks: the template has 'write'; this file has no such key"
gate_variant tag "cancel-in-progress: false" "cancel-in-progress: !!bool false"
gate_case tag 1 "a YAML tag" "target/review-gate.yml uses YAML tags or directives"
gate_variant ref-expr "review-gate.yml@main" 'review-gate.yml@${{ github.sha }}'
differs ref-expr "an expression for the ref" "jobs.gate.uses: the template has topcoder1/ci-workflows/.github/workflows/review-gate.yml@<ref>"
gate_variant ref-blank "review-gate.yml@main" "review-gate.yml@'main x'"
differs ref-blank "a blank in the ref" "jobs.gate.uses: the template has"
gate_variant minute-60 "'41 */3 * * *'" "'60 */3 * * *'"
differs minute-60 "minute 60" "on.schedule: the template has one entry"
# What the shape checks judged one by one, now equality cases.
gate_variant noprt "  pull_request_target:
    types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]
" ""
differs noprt "no pull_request_target" "on.pull_request_target: the template has a mapping; this file has no such key"
gate_variant norun '  workflow_run:
    workflows: ["PR Review", "PR Codex Review"]
    types: [completed]
' ""
differs norun "no workflow_run" "on.workflow_run: the template has a mapping; this file has no such key"
gate_variant nosched "  schedule:
    - cron: '41 */3 * * *'
" ""
differs nosched "no schedule" "on.schedule: the template has one entry"
for key in branches branches-ignore paths paths-ignore; do
  gate_variant "prt-$key" "types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]" "types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]
    $key: ['PRIVATE-BODY-CANARY-filter']"
  differs "prt-$key" "a pull_request_target $key filter" "on.pull_request_target: this file has an extra key, which the template does not have"
done
for key in branches branches-ignore; do
  gate_variant "run-$key" "types: [completed]" "types: [completed]
    $key: ['PRIVATE-BODY-CANARY-filter']"
  differs "run-$key" "a workflow_run $key filter" "on.workflow_run: this file has an extra key, which the template does not have"
done
gate_variant prt-types "types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]" "types: [opened, reopened]"
differs prt-types "pull_request_target types without synchronize" "on.pull_request_target.types: the template has [converted_to_draft, edited, opened, ready_for_review, reopened, synchronize] (in any order); this file has a list"
gate_variant prt-notypes "    types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, edited]" ""
differs prt-notypes "pull_request_target with no types" "on.pull_request_target.types: the template has [converted_to_draft, edited, opened, ready_for_review, reopened, synchronize] (in any order); this file has no such key"
gate_variant run-lanes '["PR Review", "PR Codex Review"]' '["PR Review"]'
differs run-lanes "workflow_run without PR Codex Review" "on.workflow_run.workflows: the template has [PR Codex Review, PR Review] (in any order)"
gate_variant run-types "types: [completed]" "types: [requested]"
differs run-types "workflow_run types without completed" "on.workflow_run.types: the template has [completed] (in any order)"
gate_variant sched-empty "  schedule:
    - cron: '41 */3 * * *'" "  schedule: []"
differs sched-empty "schedule: []" "on.schedule: the template has one entry"
gate_variant sched-nocron "- cron: '41 */3 * * *'" "- interval: 'PRIVATE-BODY-CANARY-cron'"
differs sched-nocron "a schedule item with no cron" "on.schedule: the template has one entry"
gate_variant sched-tz "- cron: '41 */3 * * *'" "- cron: '41 */3 * * *'
      timezone: UTC"
differs sched-tz "a schedule item with a timezone" "on.schedule: the template has one entry"
# Crons GitHub accepts or refuses, none the template's: each is refused, and
# the line carries no cron text. (The grammar these once went through is gone.)
for cron in "99 99 99 99 99" "60 * * * *" "0 24 * * *" "@daily" "*/0 * * * *" "0 0 L * *" "0 0 * * 7" \
  "0,30 1-5/2 * JAN-MAR mon-fri" "*/15 * * * *" "41 */3 * * 1" "41  */3 * * *" "141 */3 * * *" "PRIVATE-BODY-CANARY * * * *"; do
  id=$(printf '%s' "$cron" | tr -c 'A-Za-z0-9\n' '_')
  gate_variant "cron-$id" "'41 */3 * * *'" "'$cron'"
  differs "cron-$id" "the cron '$cron'" "on.schedule: the template has one entry"
done
gate_variant if-false "  gate:
" "  gate:
    if: false
"
differs if-false "if: false" "jobs.gate: this file has an extra key, which the template does not have"
gate_variant if-expr "  gate:
" "  gate:
    if: contains(github.ref, 'PRIVATE-BODY-CANARY-if')
"
differs if-expr "an if: on the job" "jobs.gate: this file has an extra key, which the template does not have"
gate_variant needs "  gate:
" "  gate:
    needs: [PRIVATE-BODY-CANARY-needs]
"
differs needs "a needs: on the job" "jobs.gate: this file has an extra key, which the template does not have"
for uses in someone/ci-workflows/.github/workflows/review-gate.yml@main \
  topcoder1/ci-workflows/.github/workflows/pr-review.yml@main \
  topcoder1/ci-workflows/.github/workflows/Review-Gate.yml@main ./.github/workflows/review-gate.yml; do
  id=$(printf '%s' "$uses" | tr -c 'A-Za-z0-9\n' '_')
  gate_variant "uses-$id" "topcoder1/ci-workflows/.github/workflows/review-gate.yml@main" "$uses"
  fake_repo "acme/g-uses-$id" "$(rules_ids review-gate:15368)" "g-uses-$id.yml"
  risk "acme/g-uses-$id" "review_gate: enforce"
  run_validator "acme/g-uses-$id"
  if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" &&
    has "$T/v.out" "no job calls topcoder1/ci-workflows/.github/workflows/review-gate.yml; install the review-gate caller template"; then
    pass "k10: another reusable ($uses) calls no review-gate (exit 1)"
  else
    fail "k10: g-uses-$id should exit 1 with no caller (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
gate_variant noref "review-gate.yml@main" "review-gate.yml@"
differs noref "an empty ref" "jobs.gate.uses: the template has"
gate_variant noatref "review-gate.yml@main" "review-gate.yml"
differs noatref "no ref" "jobs.gate.uses: the template has"
gate_variant nameonly "name: Review Gate" "name: Review gate"
differs nameonly "another workflow name" "name: the template has 'Review Gate'; this file has a string"
for value in "''" '"  "' "" "blocked,,sensitive,standard"; do
  id=$(printf '%s' "$value" | tr -c 'A-Za-z0-9\n' '_')
  gate_variant "classes-$id" "codex_classes: blocked,sensitive,standard" "codex_classes: $value"
  differs "classes-$id" "codex_classes: $value" "jobs.gate.with.codex_classes:"
done
gate_variant noclasses "      codex_classes: blocked,sensitive,standard
" ""
differs noclasses "no codex_classes" "jobs.gate.with: the template has a mapping; this file has null"
gate_variant checksread "checks: write" "checks: read"
differs checksread "the job's permissions without checks: write" "jobs.gate.permissions.checks: the template has 'write'; this file has a string"
gate_variant noactions "      actions: read" ""
differs noactions "the job's permissions without actions" "jobs.gate.permissions.actions: the template has 'read'; this file has no such key"
gate_variant morepermission "      actions: read" "      actions: read
      statuses: write"
differs morepermission "a permission the template does not grant" "jobs.gate.permissions: this file has an extra key, which the template does not have"
# publish_status and the permission it needs come together: both are credited, one is not.
gate_publish() { # case, the value of publish_status: a variant that also grants statuses: write
  local calls="    uses: topcoder1/ci-workflows/.github/workflows/review-gate.yml@main
    with:
      codex_classes: blocked,sensitive,standard"
  gate_variant "$1" "      actions: read
$calls" "      actions: read
      statuses: write
$calls
      publish_status: $2"
}
gate_publish publishes true
same publishes "publish_status with statuses: write"
gate_variant publish "codex_classes: blocked,sensitive,standard" "codex_classes: blocked,sensitive,standard
      publish_status: true"
differs publish "publish_status without statuses: write" "jobs.gate.permissions.statuses: the template has 'write'; this file has no such key"
for value in false "'true'" PRIVATE-BODY-CANARY-publish; do
  id=$(printf '%s' "$value" | tr -c 'A-Za-z0-9\n' '_')
  gate_publish "publish-$id" "$value"
  differs "publish-$id" "publish_status: $value with statuses: write" "jobs.gate.permissions: this file has an extra key, which the template does not have"
done
gate_variant writeall "    permissions:
      checks: write
      contents: read
      pull-requests: read
      issues: read
      actions: read" "    permissions: write-all"
differs writeall "write-all job permissions" "jobs.gate.permissions: the template has a mapping; this file has a string"
gate_variant wfperms "permissions: {}" "permissions:
  checks: write"
differs wfperms "workflow-level permissions" "permissions: this file has an extra key, which the template does not have"
gate_variant noperms "permissions: {}
" ""
differs noperms "no workflow permissions" "permissions: the template has an empty mapping; this file has no such key"
gate_variant nosecrets "      OPENAI_API_KEY: \${{ secrets.OPENAI_API_KEY }}" ""
differs nosecrets "a missing secret mapping" "jobs.gate.secrets.OPENAI_API_KEY: the template has"
gate_variant othersecret "secrets.OPENAI_API_KEY }}" "secrets.PRIVATE_BODY_CANARY }}"
differs othersecret "a secret mapped from another name" "jobs.gate.secrets.OPENAI_API_KEY: the template has '\${{ secrets.OPENAI_API_KEY }}'"
# The template has no codex_paths_ignore input: a caller that still passes one differs, and
# the line names the input, whatever its value.
gate_variant ign-empty "codex_classes: blocked,sensitive,standard" 'codex_classes: blocked,sensitive,standard
      codex_paths_ignore: ""'
differs ign-empty "a caller that still passes codex_paths_ignore: empty" "jobs.gate.with.codex_paths_ignore: the template has no such key"
gate_variant ign-lines "codex_classes: blocked,sensitive,standard" 'codex_classes: blocked,sensitive,standard
      codex_paths_ignore: |
        PRIVATE-BODY-CANARY-path'
differs ign-lines "a caller that still passes codex_paths_ignore: some paths" "jobs.gate.with.codex_paths_ignore: the template has no such key"
# The file is .github/workflows/review-gate.yml: equal content under another
# path is not credited, and the line names the path. A copy elsewhere costs
# nothing beside the real file.
for other in gate-caller.yml .review-gate.yml review-gate.yaml a-gate.yml; do
  fake_repo "acme/wp-$other" "$(rules_ids review-gate:15368)"
  cp "$T/wf/gate-caller.yml" "$T/gh/acme/wp-$other/workflows/$other"
  risk "acme/wp-$other" "review_gate: enforce"
  run_validator "acme/wp-$other"
  if [[ $VRC -eq 1 ]] && has "$T/v.out" "target/$other is not the template: .github/workflows/$other: the template is the file .github/workflows/review-gate.yml" &&
    has "$T/v.out" "$GATE_CREDIT" && ! has "$T/v.out" "✓  review-gate"; then
    pass "k10: the template's content at $other is not credited, naming the path (exit 1)"
  else
    fail "k10: acme/wp-$other should exit 1 naming .github/workflows/$other (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
fake_repo acme/wp-beside "$(rules_ids review-gate:15368)" gate-caller.yml
cp "$T/wf/gate-caller.yml" "$T/gh/acme/wp-beside/workflows/copy.yml"
risk acme/wp-beside "review_gate: enforce"
run_validator acme/wp-beside
if [[ $VRC -eq 0 ]] && has "$T/v.out" "target/review-gate.yml (equals "; then
  pass "k10: a copy at another path beside the real file costs nothing (exit 0)"
else
  fail "k10: acme/wp-beside should be credited by review-gate.yml (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The file: a repeated key, one that does not parse, a path in the wrong
# case. Only a file that mentions the reusable is reported.
{ echo "name: PRIVATE-BODY-CANARY-name"; gate_yml; } > "$T/wf/g-dupkey.yml"
gate_case dupkey 1 "a caller that repeats a key" "target/review-gate.yml repeats a key, which GitHub rejects"
{ gate_yml; echo "PRIVATE-BODY-CANARY: [unclosed"; } > "$T/wf/g-badyaml.yml"
gate_case badyaml 1 "a caller that does not parse" "target/review-gate.yml is not valid YAML"
# YAML anchors and aliases anywhere in a caller (found from the token stream,
# before the file is built, so an alias bomb costs nothing); an unrelated
# workflow keeps them.
(P_SEC="    secrets: &gate_secrets" && gate_yml && printf '%s\n' "  other:" "    runs-on: ubuntu-latest" \
  "    env: *gate_secrets" "    steps:" "      - run: echo ok") > "$T/wf/g-alias.yml"
gate_case alias 1 "a caller whose secrets are aliased into another job" "target/review-gate.yml uses YAML anchors or aliases"
{
  gate_yml
  echo "env:"
  echo '  L0: &l0 ["lol", "lol", "lol", "lol", "lol", "lol", "lol", "lol", "lol"]'
  for i in 1 2 3 4 5 6 7 8; do
    p="*l$((i - 1))"
    echo "  L$i: &l$i [$p, $p, $p, $p, $p, $p, $p, $p, $p]"
  done
} > "$T/wf/g-bomb.yml"
bomb_started=$SECONDS
gate_case bomb 1 "a caller with an alias bomb, refused at once" "target/review-gate.yml uses YAML anchors or aliases"
if [[ $((SECONDS - bomb_started)) -lt 60 ]]; then
  pass "k10: the alias bomb took $((SECONDS - bomb_started)) s (under 60)"
else
  fail "k10: the alias bomb took $((SECONDS - bomb_started)) s"
fi
cat > "$T/wf/ci-anchors.yml" <<'YML'
name: CI
on:
  pull_request:
jobs:
  test:
    runs-on: &os ubuntu-latest
    steps:
      - run: echo ok
  lint:
    runs-on: *os
    steps:
      - run: echo ok
YML
fake_repo acme/anchors-other "$(rules_ids test:)" ci-anchors.yml
run_validator acme/anchors-other
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test"; then
  pass "k10: an unrelated workflow with an anchor and an alias still produces its check (exit 0)"
else
  fail "k10: anchors-other should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# Any error while reading a workflow: an unrelated file is skipped (it adds
# no job), a would-be caller is refused with the error's type, and neither
# stops the audit (the first two crashed it, exit 4, until 2026-12-10).
printf '%s\n' "name: Odd" "on: [pull_request]" "jobs:" "  lint:" "    name: [PRIVATE-BODY-CANARY-name]" \
  "    runs-on: ubuntu-latest" "    steps:" "      - run: echo ok" > "$T/wf/odd-name.yml"
printf '%s\n' "name: Odd" "on: [pull_request]" "jobs: [lint, PRIVATE-BODY-CANARY-jobs]" > "$T/wf/odd-jobs.yml"
printf '%s\n' "name: Odd" "on: [pull_request]" "? [PRIVATE-BODY-CANARY-key, b]" ": c" "jobs: {}" > "$T/wf/odd-key.yml"
for odd in odd-name odd-jobs odd-key; do
  fake_repo "acme/$odd" "$(rules_ids test:)" ci.yml "$odd.yml"
  run_validator "acme/$odd"
  if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && ! grep -q "Traceback" "$T/v.err" && no_body_bytes; then
    pass "k10: an unrelated $odd.yml that cannot be read is skipped (exit 0)"
  else
    fail "k10: acme/$odd should exit 0 through ci.yml (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
{ gate_yml; printf '%s\n' "? [PRIVATE-BODY-CANARY-key, b]" ": c"; } > "$T/wf/g-cplxkey.yml"
gate_case cplxkey 1 "a caller with a complex key" "target/review-gate.yml could not be read (TypeError)"
# The path is compared exactly: GitHub finds no Review-Gate.yml. (Covered by
# the another-reusable loop above, whose uses-Review_Gate case is the same.)
# A file that is not UTF-8 text, and one that is only a would-be caller.
printf '\xff\xfe name: x\n# topcoder1/ci-workflows/.github/workflows/review-gate.yml\n' > "$T/wf/g-binary.yml"
gate_case binary 1 "a caller that is not UTF-8 text" "target/review-gate.yml is not UTF-8 text"
# The embedded expected document is the template: the test's copy of the
# template (gate_yml, whose parts the cases above edit one at a time) is
# credited with nothing filled in but the holes, and the credited file's
# line names it.
run_validator acme/gate-ok
if [[ $VRC -eq 0 ]] && has "$T/v.out" "target/review-gate.yml (equals the review-gate caller template but for its holes"; then
  pass "k10: the template itself is credited (exit 0)"
else
  fail "k10: acme/gate-ok should be credited (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# k11. The mode decides first: the gate posts review-gate only at enforce.
gate_mode() { # case, label, risk file ("-": none), expected text
  fake_repo "acme/gm-$1" "$(rules_ids review-gate:15368)" gate-caller.yml
  if [[ $3 != - ]]; then risk "acme/gm-$1" "$3"; fi
  run_validator "acme/gm-$1"
  if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" && has "$T/v.out" "$4" &&
    has "$T/v.out" "rollback order: the rule first, then the mode" && ! has "$T/v.out" "$GATE_FAIL_LINE"; then
    pass "k11: $2: a template-shaped caller is not credited (exit 1)"
  else
    fail "k11: $2 should exit 1 with '$4' (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
gate_mode shadow "review_gate: shadow" "review_gate: shadow" "review_gate in main's .github/risk-paths.yml is shadow: the gate posts no \`review-gate\` check,"
gate_mode nokey "no review_gate key" "other: 1" "review_gate in main's .github/risk-paths.yml is not set (no review_gate key; not enforced): the gate posts no \`review-gate\` check,"
gate_mode nofile "no risk-paths.yml" - "review_gate: .github/risk-paths.yml does not exist on main (not enforced): the gate posts no \`review-gate\` check,"
fake_repo acme/gm-zero "$(rules_ids review-gate:15368)" gate-caller.yml
: > "$T/gh/acme/gm-zero/risk-paths.yml"
run_validator acme/gm-zero
if [[ $VRC -eq 1 ]] && has "$T/v.out" "review_gate in main's .github/risk-paths.yml is not set (no review_gate key; not enforced)"; then
  pass "k11: a zero-byte risk-paths.yml: no key, not credited (exit 1)"
else
  fail "k11: gm-zero should exit 1 naming no key (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# k12. Which callers count: only review-gate.yml (k10 covers the path); and a job whose id is another job's name (the old index, keyed by
# both, lost such a caller).
(P_JOB="  a:" && P_JOBX="    name: b" && gate_yml && printf '%s\n' "  b:" "    name: a" "    runs-on: ubuntu-latest" "    steps:" "      - run: echo ok") \
  > "$T/wf/g-swap.yml"
differs swap "a caller job a named b, beside a job b named a, is refused: no job gate" "jobs.gate: the template has a mapping; this file has no such key"
gate_variant job-id "  gate:
" "  review:
"
differs job-id "a caller job under another id" "jobs.gate: the template has a mapping; this file has no such key"

# k13. Requiring review-gate (shadow) is always a finding, in any mode.
fake_repo acme/shadow-ctx "$(rules_ids "review-gate (shadow):15368")" gate-caller.yml
risk acme/shadow-ctx "review_gate: shadow"
run_validator acme/shadow-ctx
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate (shadow)" && has "$T/v.out" "$M4_LINE" &&
  ! has "$T/v.out" "$GATE_FAIL_LINE"; then
  pass "k13: a required review-gate (shadow), in shadow mode, is a finding with its own line (exit 1)"
else
  fail "k13: shadow-ctx should exit 1 with the shadow line (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# k14. --strict prints the gate line too: a warning fails it, and the exit-6
# verdict still prints below.
fake_repo acme/strict-gate "$(rules_ids test: codeql:)" ci.yml
risk acme/strict-gate "review_gate: enforce"
run_validator acme/strict-gate
if [[ $VRC -eq 6 ]] && has "$T/v.out" "⚠  codeql" && has "$T/v.out" "$GATE_FAIL_LINE"; then
  pass "k14: a warning alone does not hide exit 6"
else
  fail "k14: strict-gate without --strict should exit 6 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
run_validator acme/strict-gate --strict
if [[ $VRC -eq 1 ]] && has "$T/v.out" "==> FAIL (--strict): one or more contexts unverified." &&
  has "$T/v.out" "$GATE_ADVICE" && has "$T/v.out" "$GATE_FAIL_LINE"; then
  pass "k14: --strict with a warning and the gate unpinned exits 1 and prints both FAIL lines"
else
  fail "k14: strict-gate --strict should exit 1 with both FAIL lines (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# k15. A branch that is not the default one: workflow_run and schedule run the
# default branch's copy of the caller, so both branches need one (read at
# each ref: the shim refuses a ref it has no fixture for).
gate_branch() { # case, where the caller is ("release", "main" or "both")
  local r="acme/gb-$1"
  fake_repo "$r" '[]' ci.yml
  on_release "$r" "$(rules_ids review-gate:15368)"
  risk "$r" "review_gate: enforce"
  case "$2" in
    release) cp "$T/wf/gate-caller.yml" "$T/gh/$r/refs/release/workflows/review-gate.yml" ;;
    main) cp "$T/wf/gate-caller.yml" "$T/gh/$r/workflows/review-gate.yml" ;;
    both)
      cp "$T/wf/gate-caller.yml" "$T/gh/$r/refs/release/workflows/review-gate.yml"
      cp "$T/wf/gate-caller.yml" "$T/gh/$r/workflows/review-gate.yml" ;;
  esac
  : > "$T/gh/calls.log"
  run_validator "$r" --branch release
}
gate_branch onrelease release
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" &&
  has "$T/v.out" "release is not the default branch, and workflow_run and schedule run the default branch's copy (main): main has no caller: no job calls topcoder1/ci-workflows/.github/workflows/review-gate.yml; install the review-gate caller template there" &&
  grep -qxF "api /repos/acme/gb-onrelease/contents/.github/workflows?ref=$SHA_MAIN" "$T/gh/calls.log"; then
  pass "k15: --branch release, a caller only on release: not credited, the line names main (exit 1)"
else
  fail "k15: gb-onrelease should exit 1 naming main (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
gate_branch onmain main
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" &&
  has "$T/v.out" "no job calls topcoder1/ci-workflows/.github/workflows/review-gate.yml; install the review-gate caller template"; then
  pass "k15: --branch release, a caller only on main: not credited (exit 1)"
else
  fail "k15: gb-onmain should exit 1 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
gate_branch both both
if [[ $VRC -eq 0 ]] && has "$T/v.out" "target/review-gate.yml (equals the review-gate caller template but for its holes, review_gate: enforce)" &&
  has "$T/v.out" "default/review-gate.yml too (workflow_run and schedule run the default branch's copy)"; then
  pass "k15: --branch release, a caller on both: credited (exit 0)"
else
  fail "k15: gb-both should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# main's copy refused: the line names main's file.
fake_repo acme/gb-mainbad '[]' ci.yml g-if-expr.yml
on_release acme/gb-mainbad "$(rules_ids review-gate:15368)"
risk acme/gb-mainbad "review_gate: enforce"
cp "$T/wf/gate-caller.yml" "$T/gh/acme/gb-mainbad/refs/release/workflows/review-gate.yml"
run_validator acme/gb-mainbad --branch release
if [[ $VRC -eq 1 ]] &&
  has "$T/v.out" "release is not the default branch, and workflow_run and schedule run the default branch's copy (main): default/review-gate.yml is not the template: jobs.gate: this file has an extra key, which the template does not have"; then
  pass "k15: --branch release, main's copy refused: not credited, the line names main's file"
else
  fail "k15: gb-mainbad should exit 1 naming default/review-gate.yml (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# release's own file (enforce) decides over main's (shadow).
gate_branch relmode both
printf 'review_gate: shadow\n' > "$T/gh/acme/gb-relmode/risk-paths.yml"
printf 'review_gate: enforce\n' > "$T/gh/acme/gb-relmode/refs/release/risk-paths.yml"
run_validator acme/gb-relmode --branch release
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  review-gate"; then
  pass "k15: release's file says enforce, main's shadow: judged by release's (exit 0)"
else
  fail "k15: gb-relmode should be credited by release's file (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A failure reading main's copy still exits 3.
gate_branch mainfail both
echo "contents/.github/workflows?ref=$SHA_MAIN 403" > "$T/gh/acme/gb-mainfail/fail"
run_validator acme/gb-mainfail --branch release
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/acme/gb-mainfail/contents/.github/workflows?ref=$SHA_MAIN failed (HTTP 403)" &&
  api_error_only; then
  pass "k15: a 403 on main's listing, read for a release audit, exits 3"
else
  fail "k15: gb-mainfail should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# A risk-paths.yml that cannot be read is never "not enforce".
fake_repo acme/u-403 "$(rules_ids test:)" ci.yml
echo "contents/.github/risk-paths.yml?ref=$SHA_MAIN 403" > "$T/gh/acme/u-403/fail"
run_validator acme/u-403
if [[ $VRC -eq 3 ]] && has "$T/v.err" "API error: GET /repos/acme/u-403/contents/.github/risk-paths.yml?ref=$SHA_MAIN failed (HTTP 403)" &&
  api_error_only; then
  pass "k5: a 403 on risk-paths.yml exits 3"
else
  fail "k5: a 403 on risk-paths.yml should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/u-b64 "$(rules_ids test:)" ci.yml
answer acme/u-b64 risk-paths.yml '{"type":"file","name":"risk-paths.yml","encoding":"base64","content":"PRIVATE-BODY-CANARY not base64!"}'
run_validator acme/u-b64
if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer base64 file content" && no_body_bytes && api_error_only; then
  pass "k5: risk-paths.yml content that is not base64 exits 3, echoing none of it"
else
  fail "k5: non-base64 risk-paths.yml should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/u-yaml "$(rules_ids test:)" ci.yml
risk acme/u-yaml "review_gate: [enforce
  PRIVATE-BODY-CANARY: : :"
run_validator acme/u-yaml
if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: main's .github/risk-paths.yml cannot be read as YAML" &&
  ! has "$T/v.err" "not a YAML mapping" && no_body_bytes; then
  pass "k5: a risk-paths.yml that does not parse exits 4 with its own message, echoing none of it"
else
  fail "k5: an unparseable risk-paths.yml should exit 4 saying it cannot be read as YAML (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/u-list "$(rules_ids test:)" ci.yml
risk acme/u-list "- review_gate
- enforce"
run_validator acme/u-list
if [[ $VRC -eq 0 ]] && ! grep -q "internal error" "$T/v.err"; then
  pass "k5: a risk-paths.yml that is no mapping has no key, as the gate reads it (exit 0)"
else
  fail "k5: a non-mapping risk-paths.yml is a file with no key (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A valid file is read quietly too: nothing in it reaches the output.
fake_repo acme/u-quiet "$(rules_ids test:)" ci.yml
risk acme/u-quiet "review_gate: enforce
always_review:
  - 'PRIVATE-BODY-CANARY-glob/**'"
run_validator acme/u-quiet
if [[ $VRC -eq 6 ]] && has "$T/v.out" "$GATE_FAIL_LINE" && no_body_bytes; then
  pass "k5: a valid enforce file is judged (exit 6) and none of its content is printed"
else
  fail "k5: u-quiet should exit 6 printing no canary (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The risk file is read by node with the gate's own parser: without node (or
# its helper) a risk file cannot be read for its key: exit 2, never "no key".
fake_repo acme/u-nonode "$(rules_ids test:)" ci.yml
risk acme/u-nonode "review_gate: enforce"
VRC=0
PATH="$T/bin:$PATH" GH_FAKE="$T/gh" REVIEW_GATE_MODE_HELPER="$T/no-such-helper.mjs" bash "$VALIDATOR" acme/u-nonode \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 2 ]] && has "$T/v.err" "node and no-such-helper.mjs are required to read main's .github/risk-paths.yml" &&
  ! grep -qE "==> (FAIL|OK|MISSING)" "$T/v.out"; then
  pass "k5: a risk file with node or its helper missing exits 2"
else
  fail "k5: u-nonode should exit 2 naming node (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# Without PyYAML a required review-gate cannot be judged (its caller is read
# with it): exit 2. A yaml.py that raises ImportError, first on PYTHONPATH,
# hides it.
mkdir -p "$T/noyaml"
echo 'raise ImportError("PyYAML hidden by the selftest")' > "$T/noyaml/yaml.py"
fake_repo acme/u-noyaml "$(rules_ids review-gate:15368)" ci.yml
risk acme/u-noyaml "review_gate: enforce"
VRC=0
PATH="$T/bin:$PATH" GH_FAKE="$T/gh" PYTHONPATH="$T/noyaml" bash "$VALIDATOR" acme/u-noyaml \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 2 ]] && has "$T/v.err" "PyYAML is not installed (python3-yaml)" &&
  ! grep -qE "==> (FAIL|OK|MISSING)" "$T/v.out"; then
  pass "k5: a required review-gate with PyYAML missing exits 2"
else
  fail "k5: u-noyaml should exit 2 naming PyYAML (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# Only a file whose size is 0 reads as present with no key. GitHub answers a
# file over 1 MB with `encoding: none` and no content (checked 2026-12-10
# against a public repo: a 12 MB file; a zero-byte one answers size 0,
# base64, ""), and empty content for a size that is not 0, or none at all,
# cannot be read either: each exits 3, never "no key".
for shape in 'big:{"type":"file","name":"risk-paths.yml","size":2000000,"encoding":"none","content":""}' \
  'sized:{"type":"file","name":"risk-paths.yml","size":7,"encoding":"base64","content":""}' \
  'nosize:{"type":"file","name":"risk-paths.yml","encoding":"base64","content":""}'; do
  name="${shape%%:*}"
  fake_repo "acme/u-$name" "$(rules_ids test:)" ci.yml
  answer "acme/u-$name" risk-paths.yml "${shape#*:}"
  run_validator "acme/u-$name"
  # The gate needs `encoding: base64` and a string content, else the content
  # did not come back; a base64 answer with no content for a size that is not 0 says so.
  want="did not answer base64 file content"
  if [[ $name != big ]]; then want="answered content that is not as many bytes as its stated size"; fi
  if [[ $VRC -eq 3 ]] && api_error_only &&
    has "$T/v.err" "API error: GET /repos/acme/u-$name/contents/.github/risk-paths.yml?ref=$SHA_MAIN $want"; then
    pass "k5: a risk-paths.yml answered with no content but no size of 0 ($name) exits 3"
  else
    fail "k5: u-$name should exit 3, a file whose content did not come back (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# size 0 with neither encoding nor content (a submodule answer) is no empty
# file: the gate refuses it, so exit 3.
fake_repo acme/u-submodule "$(rules_ids test:)" ci.yml
answer acme/u-submodule risk-paths.yml '{"type":"submodule","name":"risk-paths.yml","size":0}'
run_validator acme/u-submodule
if [[ $VRC -eq 3 ]] && api_error_only && has "$T/v.err" "did not answer base64 file content"; then
  pass "k5: a submodule answer (size 0, no content) exits 3, never an empty file"
else
  fail "k5: u-submodule should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The gate's own reader decides the mode (one parser for the audit, the gate
# and classify.mjs): what PyYAML read another way is read as the gate reads it.
enc() { printf '%b' "$1" | base64 | tr -d '\n'; }
risk_exact() { # case, risk file content (printf %b), expected exit, expected text on stdout or stderr
  fake_repo "acme/x-$1" "$(rules_ids test:)" ci.yml
  answer "acme/x-$1" risk-paths.yml "{\"type\":\"file\",\"name\":\"risk-paths.yml\",\"size\":$(printf '%b' "$2" | wc -c | tr -d ' '),\"encoding\":\"base64\",\"content\":\"$(enc "$2")\"}"
  run_validator "acme/x-$1"
  if [[ $VRC -eq $3 ]] && { has "$T/v.out" "$4" || has "$T/v.err" "$4"; } && ! grep -q "Traceback" "$T/v.err"; then
    pass "k5: $1: exit $3 ($4)"
  else
    fail "k5: x-$1 should exit $3 with '$4' (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
risk_exact yaml11-merge '%YAML 1.1\n---\n<<: {review_gate: enforce}\n' 6 "review_gate is enforce in main's .github/risk-paths.yml"
risk_exact key-one-hex 'review_gate: shadow\n1: a\n0x1: b\n' 4 "repeats a key"
risk_exact lone-cr '# comment\rreview_gate: enforce\n' 4 "has a carriage return that is not part of a line break, which the gate refuses"
risk_exact u0085 '# comment\xc2\x85review_gate: enforce\n' 0 "==> OK"
risk_exact crlf 'review_gate: enforce\r\nother: 1\r\n' 6 "review_gate is enforce in main's .github/risk-paths.yml"
risk_exact canary-cr 'PRIVATE-BODY-CANARY\rx: 1\n' 4 "carriage return"
if ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err"; then
  pass "k5: the file's text does not reach the output"
else
  fail "k5: canary printed"
fi

# A finding outranks 6; both FAIL lines print.
fake_repo acme/both "$(rules_ids test: "plan-proofs / verify:")" ci.yml
risk acme/both "review_gate: enforce"
run_validator acme/both
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  plan-proofs / verify" && has "$T/v.out" "$GATE_FAIL_LINE" &&
  has "$T/v.out" "==> FAIL: one or more required contexts will never report on PRs."; then
  pass "k6: a finding outranks the review gate (exit 1, both FAIL lines)"
else
  fail "k6: finding + unpinned gate should exit 1 with both FAIL lines (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# The fleet files exit 6 as its own class, and exits 1. Its heading names
# both ways out: requiring the check would undo a rollback, which removes
# the rule first and the mode later.
GATE_HEADING="REVIEW GATE NOT REQUIRED: it enforces the review gate, but its rules do not require review-gate pinned to GitHub Actions (15368); require it, or, when rolling the gate back, set review_gate to shadow or remove it"
run_fleet "acme/gate-ok acme/e-norule"
if [[ $FRC -eq 1 ]] &&
  has "$T/digest.md" "### acme/e-norule — $GATE_HEADING" &&
  has "$T/digest.md" "$GATE_FAIL_LINE" &&
  has "$T/digest.md" "Fleet: 2 repos audited (1 clean, 0 with findings, 0 with required checks missing, 1 with the review gate not required, 0 could not be audited)" &&
  ! has "$T/digest.md" "FINDING" && ! has "$T/digest.md" "ERROR" && ! has "$T/digest.md" "### acme/gate-ok" &&
  has "$T/f.err" "audit-required-checks-fleet: REVIEW GATE NOT REQUIRED in 1 repo(s), which enforce review_gate without a pinned required review-gate: acme/e-norule" &&
  ! has "$T/f.err" "ERRORS"; then
  pass "k7: the fleet files exit 6 as REVIEW GATE NOT REQUIRED, its own class, and exits 1"
else
  fail "k7: the fleet should file acme/e-norule as REVIEW GATE NOT REQUIRED and exit 1 (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi
# Exit 6 without its verdict line is an ERROR, like 1 and 5.
mkdir -p "$T/stubbin6"
cat > "$T/stubbin6/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
exit 6
STUB
chmod +x "$T/stubbin6/validate-required-checks.sh"
SRC=0
PATH="$T/stubbin6:$PATH" bash "$FLEET" --repos "acme/x" --out "$T/digest-k.md" > /dev/null 2> "$T/k.err" < /dev/null || SRC=$?
if [[ $SRC -eq 3 ]] && has "$T/digest-k.md" "### acme/x — ERROR: not audited (exit 6: no review_gate FAIL verdict in the output)"; then
  pass "k7: exit 6 without the review_gate FAIL line is an ERROR"
else
  fail "k7: exit 6 without its verdict line should be an ERROR (got $SRC)"
  show "$T/digest-k.md" "$T/k.err"
fi

# A repo is filed under every class whose verdict line its output carries,
# and the run exits by the fleet's order (3, then 4, then 1). A repo with no
# required check that runs the fleet's CI and enforces the gate is MISSING
# and gate both: exit 4, one block whose heading names both.
run_fleet "acme/e-norequired"
if [[ $FRC -eq 4 ]] &&
  has "$T/digest.md" "### acme/e-norequired — REQUIRED CHECKS MISSING: it runs the fleet's CI, but no required status check applies" &&
  has "$T/digest.md" "Also $GATE_HEADING" &&
  has "$T/digest.md" "Fleet: 1 repos audited (0 clean, 0 with findings, 1 with required checks missing, 1 with the review gate not required, 0 could not be audited)" &&
  has "$T/f.err" "audit-required-checks-fleet: REQUIRED CHECKS MISSING in 1 repo(s), which run the fleet's CI with no required status check: acme/e-norequired" &&
  has "$T/f.err" "audit-required-checks-fleet: REVIEW GATE NOT REQUIRED in 1 repo(s), which enforce review_gate without a pinned required review-gate: acme/e-norequired"; then
  pass "k7: MISSING and the gate together are filed under both classes, and the run exits 4"
else
  fail "k7: e-norequired should be filed as MISSING and gate both, exit 4 (got $FRC)"
  show "$T/digest.md" "$T/f.err"
fi
# Against stub validators: the gate's lines beside another verdict, and the
# allowlist. Only a finding marks an allowlist entry stale; an allowlisted
# exit 5 that carries the gate's line is filed under the gate, never clean.
mkdir -p "$T/stubbin7"
cat > "$T/stubbin7/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
gate() {
  echo "  review_gate is enforce in main's .github/risk-paths.yml: require review-gate in the rules for main, pinned to GitHub Actions (15368), or, when rolling the gate back, set review_gate to shadow or remove it"
  echo "==> FAIL: review_gate is enforce but review-gate is not required and pinned to GitHub Actions (15368)"
}
case "${1#*/}" in
  gate5-*)
    echo "  no required_status_checks rule on main"
    echo "  workflows that call a topcoder1/ci-workflows reusable: review-gate.yml"
    echo
    echo "==> MISSING: this repo runs the fleet's CI, but no required status check applies to main."
    gate
    exit 5 ;;
  gate6-*)
    echo "  no required_status_checks rule on main"
    echo "  no workflow calls a topcoder1/ci-workflows reusable: the repo does not run the fleet's CI"
    echo
    gate
    exit 6 ;;
  gate1-*)
    echo "    ✗  plan-proofs / verify"
    echo
    echo "==> FAIL: one or more required contexts will never report on PRs."
    gate
    exit 1 ;;
  only1-*)
    gate
    exit 1 ;;
esac
echo "stub: no behavior for $1" >&2
exit 99
STUB
chmod +x "$T/stubbin7/validate-required-checks.sh"
run_gate_fleet() { # repos, allowlist -> $SRC, $T/digest-k.md, $T/k.err
  SRC=0
  PATH="$T/stubbin7:$PATH" bash "$FLEET" --repos "$1" --allowlist "$2" --out "$T/digest-k.md" \
    > /dev/null 2> "$T/k.err" < /dev/null || SRC=$?
}
printf '# no entries\n' > "$T/allow-none-k.txt"
printf 'topcoder1/gate5-a  reason a\ntopcoder1/gate6-b  reason b\n' > "$T/allow-gate.txt"
run_gate_fleet "topcoder1/gate5-a" "$T/allow-gate.txt"
if [[ $SRC -eq 1 ]] &&
  has "$T/digest-k.md" "### topcoder1/gate5-a — $GATE_HEADING" &&
  has "$T/digest-k.md" "Fleet: 1 repos audited (0 clean, 0 with findings, 0 with required checks missing, 1 with the review gate not required, 0 could not be audited)" &&
  has "$T/digest-k.md" "Allowed without required checks ($T/allow-gate.txt): topcoder1/gate5-a (reason a)." &&
  ! has "$T/digest-k.md" "Stale allowlist entries" && ! has "$T/k.err" "STALE"; then
  pass "k7: an allowlisted exit 5 with the gate's line is filed under the gate (exit 1), not clean, not stale"
else
  fail "k7: allowlisted gate5-a should be filed under the gate, exit 1 (got $SRC)"
  show "$T/digest-k.md" "$T/k.err"
fi
run_gate_fleet "topcoder1/gate6-b" "$T/allow-gate.txt"
if [[ $SRC -eq 1 ]] &&
  has "$T/digest-k.md" "### topcoder1/gate6-b — $GATE_HEADING" &&
  has "$T/digest-k.md" "Fleet: 1 repos audited (0 clean, 0 with findings, 0 with required checks missing, 1 with the review gate not required, 0 could not be audited)" &&
  ! has "$T/digest-k.md" "Stale allowlist entries" && ! has "$T/k.err" "STALE" &&
  ! has "$T/digest-k.md" "Allowed without required checks"; then
  pass "k7: an allowlisted exit 6 is filed under the gate (exit 1), and its entry is not stale"
else
  fail "k7: allowlisted gate6-b should be filed under the gate only, exit 1 (got $SRC)"
  show "$T/digest-k.md" "$T/k.err"
fi
run_gate_fleet "topcoder1/gate1-c" "$T/allow-none-k.txt"
if [[ $SRC -eq 1 ]] &&
  has "$T/digest-k.md" "### topcoder1/gate1-c — FINDING: a required check will never report on PRs" &&
  has "$T/digest-k.md" "Also $GATE_HEADING" &&
  has "$T/digest-k.md" "Fleet: 1 repos audited (0 clean, 1 with findings, 0 with required checks missing, 1 with the review gate not required, 0 could not be audited)" &&
  has "$T/k.err" "audit-required-checks-fleet: FINDINGS in 1 repo(s), a required check that will never report on PRs: topcoder1/gate1-c" &&
  has "$T/k.err" "audit-required-checks-fleet: REVIEW GATE NOT REQUIRED in 1 repo(s), which enforce review_gate without a pinned required review-gate: topcoder1/gate1-c"; then
  pass "k7: an exit 1 with the gate's line too is filed under both the finding and the gate"
else
  fail "k7: gate1-c should be filed as a finding and under the gate (got $SRC)"
  show "$T/digest-k.md" "$T/k.err"
fi
# The gate's FAIL line is no finding's verdict: an exit 1 with only that line
# is an ERROR, as an exit 1 with no FAIL line is.
run_gate_fleet "topcoder1/only1-d" "$T/allow-none-k.txt"
if [[ $SRC -eq 3 ]] &&
  has "$T/digest-k.md" "### topcoder1/only1-d — ERROR: not audited (exit 1: no FAIL verdict in the output)" &&
  ! has "$T/digest-k.md" "— FINDING"; then
  pass "k7: an exit 1 whose only FAIL line is the gate's is an ERROR"
else
  fail "k7: only1-d should be an ERROR, exit 3 (got $SRC)"
  show "$T/digest-k.md" "$T/k.err"
fi

# ---------------------------------------------------------------------------
# l. The audited branch's workflows, every workflow file, and retries
#    (2026-12-10). The audited repo's workflows were read at its default
#    branch whatever --branch named, so one branch's rules were judged
#    against another branch's producers; a dotfile workflow was downloaded
#    but never indexed; one workflow PyYAML's safe loader rejects crashed the
#    whole repo's audit (exit 4); and one transient 5xx or lost response
#    filed the repo as an ERROR for the week.
# ---------------------------------------------------------------------------
# Every contents call for the audited repo names the branch; the central
# repo's are read at its default branch.
: > "$T/gh/calls.log"
run_validator topcoder1/clean-a
noref=$(grep -E '^api /repos/topcoder1/clean-a/contents' "$T/gh/calls.log" | grep -vF "?ref=$SHA_MAIN" || true)
if [[ $VRC -eq 0 && -z "$noref" ]] &&
  grep -qxF "api /repos/topcoder1/clean-a/contents/.github/workflows?ref=$SHA_MAIN" "$T/gh/calls.log" &&
  grep -qxF "api /repos/topcoder1/clean-a/contents/.github/workflows/ci.yml?ref=$SHA_MAIN" "$T/gh/calls.log" &&
  grep -qxF "api /repos/topcoder1/ci-workflows/contents/.github/workflows" "$T/gh/calls.log"; then
  pass "l1: the audited repo's workflows are read at the branch (?ref=$SHA_MAIN), the central repo's at its default"
else
  fail "l1: every contents call for the audited repo should carry ?ref=$SHA_MAIN, and the central listing none (got $VRC)"
  show "$T/gh/calls.log"
fi
# No .github/workflows on the branch: the root listing that proves the token
# reads contents is asked at the same branch.
: > "$T/gh/calls.log"
run_validator topcoder1/noworkflows
if [[ $VRC -eq 1 ]] && grep -qxF "api /repos/topcoder1/noworkflows/contents?ref=$SHA_MAIN" "$T/gh/calls.log"; then
  pass "l1: with no workflows directory, the root listing is read at the branch too"
else
  fail "l1: the root listing should be asked with ?ref=$SHA_MAIN (got $VRC)"
  show "$T/gh/calls.log"
fi

# release requires `test`, and only one branch has its producer.
for where in release main; do
  r="topcoder1/producer-on-$where"
  fake_repo "$r" '[]'
  mkdir -p "$T/gh/$r/branch-rules/release" "$T/gh/$r/refs/release/workflows"
  rules_json test > "$T/gh/$r/branch-rules/release/rules.json"
  if [[ $where == release ]]; then
    cp "$T/wf/ci.yml" "$T/gh/$r/refs/release/workflows/"
  else
    cp "$T/wf/ci.yml" "$T/gh/$r/workflows/"
  fi
done
run_validator topcoder1/producer-on-release --branch release
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && has "$T/v.out" "target/ci.yml (direct match"; then
  pass "l2: --branch release credits a producer only release has"
else
  fail "l2: release's own ci.yml should produce its test, exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
run_validator topcoder1/producer-on-main --branch release
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  test"; then
  pass "l2: --branch release never credits a producer only the default branch has"
else
  fail "l2: main's ci.yml must not produce release's test, exit 1 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A failure on the branch's own listing still exits 3.
fake_repo topcoder1/relfail '[]'
mkdir -p "$T/gh/topcoder1/relfail/branch-rules/release" "$T/gh/topcoder1/relfail/refs/release/workflows"
rules_json test > "$T/gh/topcoder1/relfail/branch-rules/release/rules.json"
cp "$T/wf/ci.yml" "$T/gh/topcoder1/relfail/refs/release/workflows/"
cp "$T/wf/ci.yml" "$T/gh/topcoder1/relfail/workflows/"
echo "contents/.github/workflows?ref=$SHA_RELEASE 403" > "$T/gh/topcoder1/relfail/fail"
run_validator topcoder1/relfail --branch release
if [[ $VRC -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/relfail/contents/.github/workflows?ref=$SHA_RELEASE failed (HTTP 403)" &&
  api_error_only; then
  pass "l2: a 403 on release's own listing exits 3"
else
  fail "l2: the 403 on ?ref=$SHA_RELEASE should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# A dotfile workflow is a workflow: GitHub runs a .yml in .github/workflows
# whatever its name.
fake_repo topcoder1/dotfile "$(rules_json test)"
cp "$T/wf/ci.yml" "$T/gh/topcoder1/dotfile/workflows/.ci.yml"
run_validator topcoder1/dotfile
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && has "$T/v.out" "target/.ci.yml (direct match"; then
  pass "l3: a required check produced only by .ci.yml, a dotfile, is credited"
else
  fail "l3: .ci.yml should produce test, exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# A workflow the safe loader rejects (YAML 1.1 types `2026-02-30` as a date
# and refuses it; GitHub reads it as a string) beside the real producer.
printf 'name: 2026-02-30\non: [pull_request]\njobs:\n  lint:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n' \
  > "$T/wf/baddate.yml"
fake_repo topcoder1/baddate "$(rules_json test)" ci.yml baddate.yml
run_validator topcoder1/baddate
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && ! grep -q "Traceback" "$T/v.err"; then
  pass "l4: a workflow the safe loader rejects costs nothing but itself (exit 0)"
else
  fail "l4: baddate.yml beside ci.yml should exit 0 without a traceback (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# Retries: a server error (5xx) or no response is tried 3 times, 5 s then
# 10 s apart; a 4xx answers the same again and is never retried.
calls_to() { grep -cxF -- "$1" "$T/gh/calls.log" || true; }
fake_repo topcoder1/flaky "$(rules_json test)" ci.yml
echo "rules/branches/main 502 2" > "$T/gh/topcoder1/flaky/fail"
: > "$T/gh/calls.log"
: > "$T/gh/sleep.log"
run_validator topcoder1/flaky
if [[ $VRC -eq 0 && $(calls_to "api /repos/topcoder1/flaky/rules/branches/main --paginate") -eq 3 ]] &&
  [[ "$(cat "$T/gh/sleep.log")" == $'5\n10' ]] && has "$T/v.out" "✓  test" &&
  has "$T/v.err" "API retry: GET /repos/topcoder1/flaky/rules/branches/main failed (HTTP 502)"; then
  pass "l5: a rules call that answers 502 twice is tried a third time, 5 s and 10 s apart, and passes"
else
  fail "l5: two 502s then an answer should exit 0 after 3 calls (got $VRC, $(calls_to "api /repos/topcoder1/flaky/rules/branches/main --paginate") calls, sleeps '$(tr '\n' ' ' < "$T/gh/sleep.log")')"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/down "$(rules_json test)" ci.yml
echo "contents/.github/workflows/ci.yml?ref=$SHA_MAIN 503" > "$T/gh/topcoder1/down/fail"
: > "$T/gh/calls.log"
run_validator topcoder1/down
if [[ $VRC -eq 3 && $(calls_to "api /repos/topcoder1/down/contents/.github/workflows/ci.yml?ref=$SHA_MAIN") -eq 3 ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/down/contents/.github/workflows/ci.yml?ref=$SHA_MAIN failed (HTTP 503)" &&
  api_error_only; then
  pass "l5: a file read that answers 503 three times exits 3, failing closed after the third try"
else
  fail "l5: three 503s should exit 3 after 3 calls (got $VRC, $(calls_to "api /repos/topcoder1/down/contents/.github/workflows/ci.yml?ref=$SHA_MAIN") calls)"
  show "$T/v.out" "$T/v.err"
fi
: > "$T/gh/calls.log"
run_validator topcoder1/offline
if [[ $VRC -eq 3 && $(calls_to "api /repos/topcoder1/offline/rules/branches/main --paginate") -eq 3 ]]; then
  pass "l5: a rules call with no response is tried 3 times, then exits 3"
else
  fail "l5: no response should be tried 3 times (got $VRC, $(calls_to "api /repos/topcoder1/offline/rules/branches/main --paginate") calls)"
fi
: > "$T/gh/calls.log"
: > "$T/gh/sleep.log"
run_validator topcoder1/nofile
run_nofile=$VRC
run_validator topcoder1/nolisting
if [[ $run_nofile -eq 3 && $VRC -eq 3 && ! -s "$T/gh/sleep.log" ]] &&
  [[ $(calls_to "api /repos/topcoder1/nofile/contents/.github/workflows/ci.yml?ref=$SHA_MAIN") -eq 1 ]] &&
  [[ $(calls_to "api /repos/topcoder1/nolisting/contents/.github/workflows?ref=$SHA_MAIN") -eq 1 ]]; then
  pass "l5: a 404 and a 403 are asked once, never retried"
else
  fail "l5: a 4xx should be one call with no wait (got $run_nofile and $VRC)"
  show "$T/gh/calls.log" "$T/gh/sleep.log"
fi

# l6. A workflow PyYAML cannot load but GitHub can is a producer: the YAML 1.2
# loader reads `name: 2026-02-30` (a timestamp that is no date). One that no
# loader reads adds no job, and when a required check then has no producer the
# audit cannot tell: an error (exit 4) naming the file, never MISSING or a
# finding. A file name is named only when plain.
printf '%s\n' "name: 2026-02-30" "on: [pull_request]" "jobs:" "  test:" "    runs-on: ubuntu-latest" "    steps:" "      - run: echo ok" > "$T/wf/only-baddate.yml"
fake_repo topcoder1/onlybaddate "$(rules_json test)" only-baddate.yml
run_validator topcoder1/onlybaddate
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test" && ! grep -q "Traceback" "$T/v.err"; then
  pass "l6: a workflow whose name is a date no calendar has is the producer of test (exit 0)"
else
  fail "l6: only-baddate.yml should produce test (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
printf '%s\n' "name: !!int PRIVATE-BODY-CANARY-tag" "on: [pull_request]" "jobs:" "  test:" "    runs-on: ubuntu-latest" "    steps:" "      - run: PRIVATE-BODY-CANARY" > "$T/wf/broken.yml"
fake_repo topcoder1/unreadable "$(rules_json test)" broken.yml
run_validator topcoder1/unreadable
if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: broken.yml could not be loaded as YAML, so the audit cannot tell whether every required check has a producer" &&
  ! grep -qE "==> (FAIL|OK|MISSING)|✗" "$T/v.out" && no_body_bytes; then
  pass "l6: a producer-less check beside a workflow no loader reads is an error naming it (exit 4)"
else
  fail "l6: topcoder1/unreadable should exit 4 naming broken.yml (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/unreadable-ok "$(rules_json test)" ci.yml broken.yml
run_validator topcoder1/unreadable-ok
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  test"; then
  pass "l6: an unreadable workflow beside a real producer costs nothing (exit 0)"
else
  fail "l6: unreadable-ok should exit 0 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/unreadable-name "$(rules_json test)"
cp "$T/wf/broken.yml" "$T/gh/topcoder1/unreadable-name/workflows/@someone-[x](http:__e).yml"
run_validator topcoder1/unreadable-name
if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: (a file with an unusual name) could not be loaded as YAML" && ! grep -qF someone "$T/v.out" "$T/v.err"; then
  pass "l6: a file name with a mention and markdown is not printed (exit 4)"
else
  fail "l6: unreadable-name should print no text of the name (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# l7. Retries are bounded: a budget per run (AUDIT_RETRY_BUDGET, default 6)
# and a deadline (AUDIT_DEADLINE, epoch seconds) past which a server error is
# an API error with no wait, so the fleet job finishes inside its timeout.
fake_repo topcoder1/budget "$(rules_json test)" ci.yml
printf '%s\n' "rules/branches/main 502 2" "contents/.github/workflows?ref=$SHA_MAIN 502 2" > "$T/gh/topcoder1/budget/fail"
: > "$T/gh/sleep.log"
VRC=0
AUDIT_RETRY_BUDGET=3 PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/budget > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 3 && "$(cat "$T/gh/sleep.log")" == $'5\n10\n5' ]] &&
  has "$T/v.err" "API error: GET /repos/topcoder1/budget/contents/.github/workflows?ref=$SHA_MAIN failed (HTTP 502)"; then
  pass "l7: a budget of 3 retries is spent across calls, then the next server error exits 3 without waiting"
else
  fail "l7: the budget should stop the second call after one wait (got $VRC, sleeps '$(tr '\n' ' ' < "$T/gh/sleep.log")')"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/deadline "$(rules_json test)" ci.yml
echo "rules/branches/main 502 2" > "$T/gh/topcoder1/deadline/fail"
: > "$T/gh/sleep.log"
VRC=0
AUDIT_DEADLINE=1 PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/deadline > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 3 && ! -s "$T/gh/sleep.log" ]] && has "$T/v.err" "API error: GET /repos/topcoder1/deadline/rules/branches/main not sent: the audit's deadline has passed"; then
  pass "l7: past the deadline a server error exits 3 at once, with no wait"
else
  fail "l7: a past deadline should exit 3 with no sleep (got $VRC, sleeps '$(tr '\n' ' ' < "$T/gh/sleep.log")')"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/deadline-far "$(rules_json test)" ci.yml
echo "rules/branches/main 502 2" > "$T/gh/topcoder1/deadline-far/fail"
: > "$T/gh/sleep.log"
VRC=0
AUDIT_DEADLINE=$(( $(date +%s) + 3600 )) PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/deadline-far > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 0 && "$(cat "$T/gh/sleep.log")" == $'5\n10' ]]; then
  pass "l7: a deadline an hour away changes nothing (exit 0 after the two waits)"
else
  fail "l7: a far deadline should still retry (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The fleet script sets the deadline for every validator it runs (a stub
# validator records what it was given).
mkdir -p "$T/stubbin8"
cat > "$T/stubbin8/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
echo "${AUDIT_DEADLINE:-unset}" > "$STUB_DEADLINE_OUT"
exit 0
STUB
chmod +x "$T/stubbin8/validate-required-checks.sh"
now=$(date +%s)
STUB_DEADLINE_OUT="$T/deadline8.txt" PATH="$T/stubbin8:$PATH" AUDIT_RETRY_WINDOW=120 \
  bash "$FLEET" --repos "acme/one" --out "$T/fleet8.md" < /dev/null > /dev/null 2>&1 || true
fleet_dl=$(cat "$T/deadline8.txt" 2> /dev/null || echo unset)
if [[ $fleet_dl =~ ^[0-9]+$ && $fleet_dl -ge $((now + 100)) && $fleet_dl -le $((now + 140)) ]]; then
  pass "l7: the fleet script gives the validator a deadline AUDIT_RETRY_WINDOW seconds out"
else
  fail "l7: the fleet deadline should be about now+120 (got '$fleet_dl', now $now)"
fi
STUB_DEADLINE_OUT="$T/deadline8b.txt" PATH="$T/stubbin8:$PATH" AUDIT_DEADLINE=4102444800 \
  bash "$FLEET" --repos "acme/one" --out "$T/fleet8b.md" < /dev/null > /dev/null 2>&1 || true
if [[ "$(cat "$T/deadline8b.txt" 2> /dev/null)" == 4102444800 ]]; then
  pass "l7: a deadline the caller already set is kept"
else
  fail "l7: AUDIT_DEADLINE set by the caller should reach the validator unchanged"
fi

# ---------------------------------------------------------------------------
# m. Fix round 5 (Codex round 3, 2026-12-10)
#    m1 a symlink, submodule or directory named review-gate.yml is no caller;
#    m2 an unreadable workflow beside a verdict that rests on "no producer"
#       is an error, wherever it decides;
#    m3 no YAML text reaches any output, the helper's stderr never forwarded;
#    m4 a deadline bounds every request and every repo, the digest is kept;
#    m5 the node minimum;
#    m6 numeric limits.
# ---------------------------------------------------------------------------
# m1. The workflows listing's `type`: the Contents API follows an in-repository
# symlink, GitHub runs none. Only `type: file` is credited; a listing with no
# type fails closed. (The copy of the rule in the fleet's private Claude
# configuration repository gives the same verdicts.)
listing_with() { # owner/repo, type of review-gate.yml ("-": no type key) -> that repo's listing.json
  local d="$T/gh/$1"
  (cd "$d/workflows" && ls -A) | jq -R . | jq -s --arg t "$2" \
    'map({name: ., type: "file"} | if .name == "review-gate.yml" then (if $t == "-" then del(.type) else .type = $t end) else . end)' \
    > "$d/listing.json"
}
for kind in symlink submodule dir -; do
  r="acme/m1-$kind"
  [[ $kind == - ]] && r="acme/m1-notype"
  fake_repo "$r" "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
  risk "$r" "review_gate: enforce"
  listing_with "$r" "$kind"
  run_validator "$r"
  case "$kind" in
    -) says="the listing gives no type" ;;
    *) says="the listing says $kind" ;;
  esac
  if [[ $kind == - ]]; then
    if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer a directory listing"; then
      pass "m1: a listing entry with no type is a malformed answer (exit 3)"
    else
      fail "m1: a listing entry with no type should exit 3 (got $VRC)"
      show "$T/v.out" "$T/v.err"
    fi
  elif [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" &&
    has "$T/v.out" "target/review-gate.yml is not a regular file ($says): .github/workflows/review-gate.yml must be a regular file" &&
    ! has "$T/v.out" "✓  review-gate"; then
    pass "m1: review-gate.yml listed as '$kind' is refused naming the path (exit 1)"
  else
    fail "m1: $r should refuse review-gate.yml, not a regular file (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
fake_repo acme/m1-file "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/m1-file "review_gate: enforce"
listing_with acme/m1-file file
run_validator acme/m1-file
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  review-gate"; then
  pass "m1: review-gate.yml listed as a file is credited (exit 0)"
else
  fail "m1: a listed regular file should be credited (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# An odd type string is never echoed, and still refuses.
fake_repo acme/m1-odd "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/m1-odd "review_gate: enforce"
listing_with acme/m1-odd "PRIVATE-BODY-CANARY-type"
run_validator acme/m1-odd
if [[ $VRC -eq 1 ]] && has "$T/v.out" "is not a regular file (the listing gives another type)" && no_body_bytes; then
  pass "m1: a type the listing makes up is refused and not printed"
else
  fail "m1: an odd type should refuse without printing it (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# On a branch that is not the default one, main's copy is judged the same way.
fake_repo acme/m1-main "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/m1-main "review_gate: enforce"
mkdir -p "$T/gh/acme/m1-main/branch-rules/release" "$T/gh/acme/m1-main/refs/release/workflows"
rules_ids test: review-gate:15368 > "$T/gh/acme/m1-main/branch-rules/release/rules.json"
cp "$T/wf/ci.yml" "$T/wf/gate-caller.yml" "$T/gh/acme/m1-main/refs/release/workflows/"
mv "$T/gh/acme/m1-main/refs/release/workflows/gate-caller.yml" "$T/gh/acme/m1-main/refs/release/workflows/review-gate.yml"
mkdir -p "$T/gh/acme/m1-main/refs/release"
cp "$T/gh/acme/m1-main/risk-paths.yml" "$T/gh/acme/m1-main/refs/release/risk-paths.yml"
listing_with acme/m1-main symlink
run_validator acme/m1-main --branch release
if [[ $VRC -eq 1 ]] && has "$T/v.out" "default/review-gate.yml is not a regular file (the listing says symlink)"; then
  pass "m1: the default branch's copy must be a regular file too"
else
  fail "m1: main's symlinked caller should refuse (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m2. Uncertainty wherever it decides. A required check whose verdict rests on
# "no workflow produces it on pull requests" is an ERROR (exit 4) naming the
# unreadable file when any workflow could not be loaded: not only with no
# match, also a match that runs only on push or whose job skips pull requests.
# A workflow GitHub itself rejects (a repeated key) is known to produce
# nothing, so it is not unreadable; and an external-looking check stays a
# warning.
cat > "$T/wf/push-only-test.yml" <<'YML'
name: Push only
on:
  push:
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
YML
cat > "$T/wf/skips-prs.yml" <<'YML'
name: Skips PRs
on:
  pull_request:
jobs:
  test:
    if: github.event_name == 'push'
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
YML
printf '%s\n' "name: Dup" "name: Dup" "on: [pull_request]" "jobs:" "  lint:" "    runs-on: ubuntu-latest" "    steps:" "      - run: PRIVATE-BODY-CANARY" > "$T/wf/repeated.yml"
for shape in push-only-test.yml skips-prs.yml; do
  r="topcoder1/m2-${shape%.yml}"
  fake_repo "$r" "$(rules_json test)" "$shape" broken.yml
  run_validator "$r"
  if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: broken.yml could not be loaded as YAML, so the audit cannot tell whether every required check has a producer" &&
    ! grep -qE "==> (FAIL|OK|MISSING)|✗" "$T/v.out" && no_body_bytes; then
    pass "m2: $shape matches test but cannot produce it on PRs, beside an unreadable workflow: error naming it (exit 4)"
  else
    fail "m2: $r should be an error naming broken.yml, not a finding (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
  # Control: without the unreadable file the same repo is a plain finding.
  fake_repo "$r-ctl" "$(rules_json test)" "$shape"
  run_validator "$r-ctl"
  if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  test"; then
    pass "m2: control, $shape alone is a finding (exit 1)"
  else
    fail "m2: control $shape alone should be a finding (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
fake_repo topcoder1/m2-repeated "$(rules_json test)" repeated.yml
run_validator topcoder1/m2-repeated
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  test" && has "$T/v.out" "no workflow contains a job named 'test'" &&
  ! grep -q "internal error" "$T/v.err" && no_body_bytes; then
  pass "m2: a workflow with a repeated key, which GitHub rejects, is not unreadable (a finding, exit 1)"
else
  fail "m2: a repeated-key workflow is known to produce nothing, so a finding (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/m2-external "$(rules_json codeql)" ci.yml broken.yml
run_validator topcoder1/m2-external
if [[ $VRC -eq 0 ]] && has "$T/v.out" "⚠  codeql" && has "$T/v.out" "looks external" && ! grep -q "internal error" "$T/v.err"; then
  pass "m2: an external-looking check stays a warning beside an unreadable workflow (exit 0)"
else
  fail "m2: codeql with no producer is a warning even beside broken.yml (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m3. No YAML text on any output. A collection-valued mapping key makes yaml
# warn, quoting the key, through process.emitWarning: the helper refuses a file
# that raises a warning (as classify.mjs does), and the validator never
# forwards the helper's stderr.
fake_repo acme/m3-key "$(rules_ids test:)" ci.yml
risk acme/m3-key "review_gate: enforce
? [PRIVATE-BODY-CANARY-key]
: x"
run_validator acme/m3-key
if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: main's .github/risk-paths.yml makes the YAML parser warn, which classify.mjs refuses, so the audit cannot tell what the gate posts" &&
  ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err" && ! grep -qE "==> (FAIL|OK)" "$T/v.out"; then
  pass "m3: a collection-valued key is refused (exit 4) and its text is printed nowhere"
else
  fail "m3: acme/m3-key should exit 4 with no canary on any output (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/m3-tag "$(rules_ids test:)" ci.yml
risk acme/m3-tag "review_gate: !PRIVATE-BODY-CANARY-tag enforce"
run_validator acme/m3-tag
if [[ $VRC -eq 4 ]] && has "$T/v.err" "makes the YAML parser warn" && no_body_bytes; then
  pass "m3: a warning the parser collects while parsing (an unknown tag) is refused too"
else
  fail "m3: acme/m3-tag should exit 4 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The helper itself exits 4, and prints no YAML text on either stream.
printf '%s' "$(jq -n --arg c "$(printf 'review_gate: enforce\n? [PRIVATE-BODY-CANARY-key]\n: x\n' | base64 | tr -d '\n')" --argjson z "$(printf 'review_gate: enforce\n? [PRIVATE-BODY-CANARY-key]\n: x\n' | wc -c | tr -d ' ')" '{type:"file",encoding:"base64",size:$z,content:$c}')" > "$T/m3-answer.json"
hrc=0
node "$PWD/scripts/review-gate-mode.mjs" "$T/m3-answer.json" "main's .github/risk-paths.yml" /endpoint > "$T/h.out" 2> "$T/h.err" < /dev/null || hrc=$?
if [[ $hrc -eq 4 ]] && ! grep -q "PRIVATE-BODY-CANARY" "$T/h.out" "$T/h.err"; then
  pass "m3: the helper exits 4 on a warning and prints no key text"
else
  fail "m3: the helper should exit 4 without the canary (got $hrc)"
  show "$T/h.out" "$T/h.err"
fi
# Whatever a helper says on stderr never reaches the validator's output.
cat > "$T/stub-helper-loud.mjs" <<'JS'
process.stderr.write('PRIVATE-BODY-CANARY-stderr\n');
console.log('none');
JS
cat > "$T/stub-helper-odd.mjs" <<'JS'
process.stderr.write('PRIVATE-BODY-CANARY-stderr\n');
console.log('PRIVATE-BODY-CANARY-token');
process.exit(4);
JS
for h in loud odd; do
  fake_repo "acme/m3-$h" "$(rules_ids test:)" ci.yml
  risk "acme/m3-$h" "review_gate: enforce"
  VRC=0
  PATH="$T/bin:$PATH" GH_FAKE="$T/gh" REVIEW_GATE_MODE_HELPER="$T/stub-helper-$h.mjs" bash "$VALIDATOR" "acme/m3-$h" \
    > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
  want=0
  [[ $h == odd ]] && want=4
  if [[ $VRC -eq $want ]] && ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err"; then
    pass "m3: a helper that writes to stderr or prints an unknown token reaches no output ($h, exit $want)"
  else
    fail "m3: the helper's stderr must never be forwarded ($h; got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# m4. A deadline bounds everything. Past AUDIT_DEADLINE no request starts (exit
# 3 at the next call) and the fleet starts no repo, naming the ones it did not
# reach; the digest is written as each repo finishes.
mkdir -p "$T/slowbin"
cat > "$T/slowbin/gh" <<STUB
#!/usr/bin/env bash
/bin/sleep 1
exec "$T/bin/gh" "\$@"
STUB
chmod +x "$T/slowbin/gh"
fake_repo topcoder1/m4-slow "$(rules_json test)" ci.yml
: > "$T/gh/calls.log"
VRC=0
start=$(date +%s)
AUDIT_DEADLINE=$((start + 2)) PATH="$T/slowbin:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/m4-slow \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
ncalls=$(wc -l < "$T/gh/calls.log" | tr -d ' ')
# With a 2 s deadline and 1 s calls the deadline can fall between two calls
# ("not sent") or inside one ("not completed"); either is the right outcome.
if [[ $VRC -eq 3 && $ncalls -le 4 && $(( $(date +%s) - start )) -le 6 ]] &&
  { has "$T/v.err" "not sent: the audit's deadline has passed" || has "$T/v.err" "not completed: the audit's deadline has passed"; } &&
  api_error_only; then
  pass "m4: a slow API past the deadline stops the validator at the next call (exit 3, $ncalls calls)"
else
  fail "m4: a validator past its deadline should start no new request (got $VRC after $ncalls calls)"
  show "$T/v.out" "$T/v.err"
fi
mkdir -p "$T/stub9"
cat > "$T/stub9/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$STUB_LOG"
echo "==> Validating required status checks for $1 (branch: main)"
case "$1" in
  */slow-* | */find-*) /bin/sleep "${STUB_SLEEP:-2}" ;;
esac
case "$1" in
  */find-*) echo "    ✗  foo / bar"; echo "==> FAIL: one or more required contexts will never report on PRs."; exit 1 ;;
esac
exit 0
STUB
chmod +x "$T/stub9/validate-required-checks.sh"
: > "$T/stub9.log"
FRC=0
STUB_LOG="$T/stub9.log" PATH="$T/stub9:$PATH" AUDIT_RETRY_WINDOW=3 \
  bash "$FLEET" --repos "acme/find-1 acme/find-2 acme/ok-3 acme/ok-4" --out "$T/fleet9.md" \
  > /dev/null 2> "$T/f9.err" < /dev/null || FRC=$?
if [[ $FRC -eq 3 ]] && [[ $(wc -l < "$T/stub9.log" | tr -d ' ') -le 2 ]] &&
  has "$T/fleet9.md" "### acme/find-1 — FINDING" && has "$T/fleet9.md" "acme/ok-4" &&
  has "$T/fleet9.md" "Not audited, the audit's deadline passed before they were reached:" &&
  ! grep -q "^### acme/ok-4" "$T/fleet9.md" &&
  has "$T/f9.err" "audit-required-checks-fleet: ERRORS:" && ! has "$T/fleet9.md" "All 4 repos clean"; then
  pass "m4: past the deadline the fleet starts no repo, names the ones it did not reach and exits 3, its digest intact"
else
  fail "m4: the fleet should stop at the deadline listing unreached repos (got $FRC; validator ran for: $(tr '\n' ' ' < "$T/stub9.log"))"
  show "$T/fleet9.md" "$T/f9.err"
fi
# The digest is written as each repo finishes: while the second repo is still
# running, the first one's block is already in the file.
: > "$T/stub9.log"
rm -f "$T/fleet9b.md"
STUB_SLEEP=4 STUB_LOG="$T/stub9.log" PATH="$T/stub9:$PATH" \
  bash "$FLEET" --repos "acme/ok-1 acme/find-2 acme/slow-3" --out "$T/fleet9b.md" \
  > /dev/null 2> "$T/f9b.err" < /dev/null &
fpid=$!
seen=no
for _ in $(seq 1 30); do
  if [[ -f "$T/fleet9b.md" ]] && has "$T/fleet9b.md" "### acme/find-2 — FINDING"; then seen=yes; break; fi
  sleep 0.2
done
alive=no
kill -0 "$fpid" 2> /dev/null && alive=yes
partial_first=$(head -1 "$T/fleet9b.md" 2> /dev/null || true)
wait "$fpid" || true
if [[ $seen == yes && $alive == yes && "$partial_first" == "# Required-checks audit digest" ]]; then
  pass "m4: a repo's block is in the digest while the fleet is still running (a run cut short keeps it)"
else
  fail "m4: the digest should hold find-2's block before slow-3 finishes (seen $seen, running $alive, first line '$partial_first')"
  show "$T/fleet9b.md" "$T/f9b.err"
fi
if has "$T/fleet9b.md" "### acme/find-2 — FINDING" && ! has "$T/fleet9b.md" "still running"; then
  pass "m4: the finished digest replaces the partial one"
else
  fail "m4: the finished digest should carry no partial note"
  show "$T/fleet9b.md"
fi
# The workflow: a step timeout below the job's, and the upload after the audit
# step runs even when it fails or times out.
for job in audit-topcoder1 audit-whois-api-llc; do
  verdict=$(python3 -I - "$WORKFLOW" "$job" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
job = wf["jobs"][sys.argv[2]]
steps = job["steps"]
i = next(n for n, s in enumerate(steps) if s.get("name", "").startswith("Run fleet audit"))
step_t = steps[i].get("timeout-minutes")
ok = isinstance(step_t, int) and step_t < job["timeout-minutes"]
for s in steps[i + 1:]:
    ok = ok and "always()" in str(s.get("if", ""))
print("ok" if ok and len(steps) > i + 1 else "bad")
PY
)
  if [[ $verdict == ok ]]; then
    pass "m4: $job: the audit step has a timeout below the job's and every later step runs always()"
  else
    fail "m4: $job needs a step timeout below the job's and if: always() after the audit step"
  fi
done

# m5. The node minimum. The helper needs Object.hasOwn (16.9) and the vendored
# yaml; the audit declares 18 as the oldest it supports (this selftest fakes
# `node --version` to check the declared minimum, and runs on the node in front). Older is exit 2, naming the version found and needed.
real_node=$(command -v node)
mkdir -p "$T/oldnode"
for v in v16.20.0 v17.9.1 v18.0.0 vPRIVATE-BODY-CANARY-version; do
  d="$T/oldnode/$v"
  mkdir -p "$d"
  printf '#!/bin/sh\nif [ "$1" = --version ]; then echo %s; exit 0; fi\nexec "%s" "$@"\n' "$v" "$real_node" > "$d/node"
  chmod +x "$d/node"
done
fake_repo acme/m5-node "$(rules_ids test:)" ci.yml
risk acme/m5-node "review_gate: enforce"
for v in v16.20.0 v17.9.1; do
  VRC=0
  PATH="$T/oldnode/$v:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" acme/m5-node > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
  if [[ $VRC -eq 2 ]] && has "$T/v.err" "node $v is too old to read main's .github/risk-paths.yml: scripts/review-gate-mode.mjs needs node 18 or newer" &&
    ! grep -qE "==> (FAIL|OK|MISSING)" "$T/v.out"; then
    pass "m5: node $v exits 2 naming the version found and needed"
  else
    fail "m5: node $v should exit 2 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
VRC=0
PATH="$T/oldnode/v18.0.0:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" acme/m5-node > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 6 ]]; then
  pass "m5: node 18.0.0, the minimum, reads the file (exit 6)"
else
  fail "m5: node v18.0.0 should work (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
VRC=0
PATH="$T/oldnode/vPRIVATE-BODY-CANARY-version:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" acme/m5-node > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 2 ]] && has "$T/v.err" "could not read node's version" && no_body_bytes; then
  pass "m5: a version string that is no version is refused, not printed (exit 2)"
else
  fail "m5: an odd version string should exit 2 unprinted (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# The workflow's dependency step checks the same minimum.
if [[ $(grep -c "node 18 or newer" "$WORKFLOW") -ge 2 ]]; then
  pass "m5: both audit jobs check node 18 or newer"
else
  fail "m5: each audit job's install step should check the node minimum"
fi

# m6. A non-numeric limit is refused with a message, never broken arithmetic.
for bad in ten 1x; do
  for var in AUDIT_RETRY_BUDGET AUDIT_DEADLINE; do
    VRC=0
    env "$var=$bad" PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/clean-a > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
    if [[ $VRC -eq 2 ]] && has "$T/v.err" "$var must be a whole number" && ! grep -q "✓" "$T/v.out"; then
      pass "m6: validator: $var=$bad is refused (exit 2)"
    else
      fail "m6: validator with $var=$bad should exit 2 (got $VRC)"
      show "$T/v.out" "$T/v.err"
    fi
  done
  for var in AUDIT_RETRY_WINDOW AUDIT_DEADLINE; do
    FRC=0
    env "$var=$bad" PATH="$T/stub9:$PATH" STUB_LOG="$T/stub9.log" bash "$FLEET" --repos "acme/ok-1" --out "$T/fleet6.md" \
      > /dev/null 2> "$T/f6.err" < /dev/null || FRC=$?
    if [[ $FRC -eq 2 ]] && has "$T/f6.err" "$var must be a whole number"; then
      pass "m6: fleet: $var=$bad is refused (exit 2)"
    else
      fail "m6: fleet with $var=$bad should exit 2 (got $FRC)"
      show "$T/f6.err"
    fi
  done
done

# m7. Decide on the type before any content read (ruling R101). A listing entry
# whose type is not `file` is never fetched; the gate caller is then refused
# naming the path (never an API error), any other such entry produces nothing.
# GitHub lists a submodule as `file`, and the read of it answers type
# `submodule` with no content, a directory as an array: those count as non-file
# too. Only a malformed answer for a real file stays exit 3.
: > "$T/gh/calls.log"
run_validator acme/m1-symlink
if [[ $VRC -eq 1 ]] && ! grep -qF "contents/.github/workflows/review-gate.yml" "$T/gh/calls.log"; then
  pass "m7: a listed symlink is never fetched, and the caller is refused (exit 1, not 3)"
else
  fail "m7: a non-file listing entry must not be fetched (got $VRC)"
  show "$T/gh/calls.log" "$T/v.err"
fi
# Answers shaped like GitHub's, for an entry the listing calls `file`.
fake_repo acme/m7-dir "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
answer acme/m7-dir review-gate.yml '[{"name":"x.yml","type":"file","path":".github/workflows/review-gate.yml/x.yml"}]'
fake_repo acme/m7-symlink "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
answer acme/m7-symlink review-gate.yml '{"type":"symlink","name":"review-gate.yml","target":"other.yml","size":9}'
fake_repo acme/m7-submodule "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
answer acme/m7-submodule review-gate.yml '{"type":"submodule","name":"review-gate.yml","size":0,"submodule_git_url":"https://example.invalid/x.git"}'
for k in dir symlink submodule; do
  risk "acme/m7-$k" "review_gate: enforce"
  run_validator "acme/m7-$k"
  if [[ $VRC -eq 1 ]] && has "$T/v.out" "target/review-gate.yml is not a regular file" &&
    has "$T/v.out" ".github/workflows/review-gate.yml must be a regular file" && ! grep -q "API error" "$T/v.err"; then
    pass "m7: an answer shaped like GitHub's for a $k is a non-file, refused naming the path (exit 1)"
  else
    fail "m7: the $k answer should refuse the caller, not exit 3 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
# Any other non-file entry produces nothing, and is never fetched.
fake_repo acme/m7-other "$(rules_json test)" ci.yml
jq -n '[{name:"ci.yml",type:"symlink"}]' > "$T/gh/acme/m7-other/listing.json"
: > "$T/gh/calls.log"
run_validator acme/m7-other
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  test" && ! grep -qF "workflows/ci.yml" "$T/gh/calls.log"; then
  pass "m7: a symlinked ci.yml produces nothing and is not fetched (finding, exit 1)"
else
  fail "m7: a non-file ci.yml should produce nothing (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A malformed answer for a real file stays exit 3.
fake_repo acme/m7-bad "$(rules_json test)" ci.yml
answer acme/m7-bad ci.yml '{"type":"file","name":"ci.yml","encoding":"base64"}'
run_validator acme/m7-bad
if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer base64 file content"; then
  pass "m7: a file answer with no content is still exit 3"
else
  fail "m7: a malformed file answer should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m8. Fix round 6 (Codex round 4, ruling R102).
# m8a. Every review-gate requirement must be one the gate can satisfy.
gate_rules() { # json array of required_status_checks entries (one rule) -> rules answer
  printf '[{"type":"required_status_checks","parameters":{"required_status_checks":%s},"ruleset_source_type":"Repository","ruleset_source":"o/r","ruleset_id":1}]\n' "$1"
}
gate_app_case() { # case, rules answer, expected exit, expected text ("" none)
  fake_repo "acme/m8a-$1" "$2" ci.yml gate-caller.yml
  risk "acme/m8a-$1" "review_gate: enforce"
  run_validator "acme/m8a-$1"
  if [[ $VRC -eq $3 ]] && { [[ -z "$4" ]] || has "$T/v.out" "$4"; }; then
    pass "m8a: $1: exit $3"
  else
    fail "m8a: $1 should exit $3 ${4:+naming '$4'} (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
gate_app_case both-apps "$(gate_rules '[{"context":"test"},{"context":"review-gate","integration_id":15368},{"context":"review-gate","integration_id":99}]')" 6 "also required pinned to another app (id 99)"
gate_app_case pinned-and-unpinned "$(gate_rules '[{"context":"test"},{"context":"review-gate","integration_id":15368},{"context":"review-gate"}]')" 0 ""
gate_app_case other-alone "$(gate_rules '[{"context":"test"},{"context":"review-gate","integration_id":99}]')" 6 "another app (id 99)"
gate_app_case two-rulesets "$(jq -cn '[{type:"required_status_checks",parameters:{required_status_checks:[{context:"test"},{context:"review-gate",integration_id:15368}]},ruleset_source_type:"Repository",ruleset_source:"o/r",ruleset_id:1},{type:"required_status_checks",parameters:{required_status_checks:[{context:"review-gate",integration_id:99}]},ruleset_source_type:"Repository",ruleset_source:"o/r",ruleset_id:2}]')" 6 "another app (id 99)"
if has "$T/v.out" "$GATE_FAIL_LINE"; then
  pass "m8a: the fleet's FAIL line is printed"
else
  fail "m8a: the gate's FAIL line should print"
fi

# m8b. A failed run keeps the last digest: --out is first written once there
# is a repo to audit, and a file this run did not write is never deleted.
printf 'PREVIOUS DIGEST\n' > "$T/keep.md"
cp "$T/keep.md" "$T/keep.orig"
FRC=0
PATH="$T/stub9:$PATH" bash "$FLEET" --repos "topcoder1/attaxion_made_up asm-x/asm-y" --out "$T/keep.md" > /dev/null 2> "$T/f.err" < /dev/null || FRC=$?
if [[ $FRC -eq 2 ]] && cmp -s "$T/keep.md" "$T/keep.orig"; then
  pass "m8b: a run with only excluded repos exits 2 and leaves an existing --out byte for byte"
else
  fail "m8b: the old digest should survive a zero-repo run (got $FRC)"
  show "$T/keep.md" "$T/f.err"
fi

# m8c. Every gh call runs under a timeout of the time left before the
# deadline: a slow request is exit 3 near the deadline, not whenever it ends.
mkdir -p "$T/hangbin"
printf '#!/usr/bin/env bash\nexec /bin/sleep 20\n' > "$T/hangbin/gh"
chmod +x "$T/hangbin/gh"
VRC=0
start=$(date +%s)
AUDIT_DEADLINE=$((start + 2)) PATH="$T/hangbin:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/clean-a \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
took=$(( $(date +%s) - start ))
if [[ $VRC -eq 3 && $took -le 5 ]] && has "$T/v.err" "not completed: the audit's deadline has passed" && api_error_only; then
  pass "m8c: a request that outlasts the deadline is cut at it (exit 3 after ${took} s)"
else
  fail "m8c: a hung gh call should end near the deadline with exit 3 (got $VRC after ${took} s)"
  show "$T/v.out" "$T/v.err"
fi
# The fleet names a repo whose request hit the deadline as not reached.
mkdir -p "$T/stub10"
cat > "$T/stub10/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
echo "==> DEADLINE: the audit's deadline has passed"
echo "  API error: GET /repos/$1/rules/branches/main not completed: the audit's deadline has passed" >&2
exit 3
STUB
chmod +x "$T/stub10/validate-required-checks.sh"
FRC=0
PATH="$T/stub10:$PATH" bash "$FLEET" --repos "acme/hung-1 acme/ok-2" --out "$T/fleet10.md" > /dev/null 2> "$T/f10.err" < /dev/null || FRC=$?
if [[ $FRC -eq 3 ]] && has "$T/fleet10.md" "Not audited, the audit's deadline passed before they were reached: acme/hung-1" &&
  ! has "$T/fleet10.md" "### acme/hung-1 — ERROR"; then
  pass "m8c: a repo cut by the deadline is named as not reached, not as an API error"
else
  fail "m8c: acme/hung-1 should be named as not reached (got $FRC)"
  show "$T/fleet10.md" "$T/f10.err"
fi
# M1: the checkpoint after each repo names the repos not started yet.
: > "$T/stub9.log"
rm -f "$T/fleet11.md"
STUB_SLEEP=4 STUB_LOG="$T/stub9.log" PATH="$T/stub9:$PATH" \
  bash "$FLEET" --repos "acme/find-1 acme/slow-2 acme/ok-3" --out "$T/fleet11.md" > /dev/null 2> "$T/f11.err" < /dev/null &
fpid=$!
seen=no
for _ in $(seq 1 60); do
  if [[ -f "$T/fleet11.md" ]] && has "$T/fleet11.md" "### acme/find-1 — FINDING"; then seen=yes; break; fi
  sleep 0.2
done
if [[ $seen == yes ]] && has "$T/fleet11.md" "Not started yet: acme/slow-2, acme/ok-3"; then
  pass "m8c: a checkpoint names the repos not started yet"
else
  fail "m8c: the checkpoint should list 'Not started yet: acme/slow-2, acme/ok-3' (seen $seen)"
  show "$T/fleet11.md"
fi
wait "$fpid" || true
# M4: the header counts the repos actually audited, the unreached apart.
FRC=0
STUB_LOG="$T/stub9.log" PATH="$T/stub9:$PATH" AUDIT_RETRY_WINDOW=3 \
  bash "$FLEET" --repos "acme/find-1 acme/find-2 acme/ok-3 acme/ok-4" --out "$T/fleet12.md" > /dev/null 2> "$T/f12.err" < /dev/null || FRC=$?
if grep -qE "^Fleet: [12] repos audited \(.*\), [23] not reached" "$T/fleet12.md"; then
  pass "m8c: the digest header counts audited repos and the not reached ones apart"
else
  fail "m8c: the header should say 'N repos audited ..., M not reached'"
  show "$T/fleet12.md"
fi

# m8d. Paths end the options: --out -digest.md.
mkdir -p "$T/cwd"
FRC=0
(cd "$T/cwd" && PATH="$T/stub9:$PATH" STUB_LOG="$T/stub9.log" bash "$FLEET" --repos "acme/ok-1" --out -digest.md > /dev/null 2> "$T/f13.err" < /dev/null) || FRC=$?
if [[ $FRC -eq 0 && -f "$T/cwd/-digest.md" ]] && grep -q "^All 1 repos clean" <<<"$(head -1 "$T/cwd/-digest.md")"; then
  pass "m8d: --out -digest.md is a file name, not an option"
else
  fail "m8d: --out -digest.md should write that file (got $FRC)"
  show "$T/f13.err"
fi

# m8e. R102: GitHub reads a symlink as type `file` and answers the target's
# content under the LINK's blob sha. The gate caller is credited only when the
# git blob hash of its content equals the answer's sha.
gate_text=$(cat "$T/wf/gate-caller.yml")
own_sha=$(git hash-object -- "$T/wf/gate-caller.yml")
gate_answer() { # case, sha ("-": no sha key) -> that repo's review-gate.yml answer
  fake_repo "acme/m8e-$1" "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
  risk "acme/m8e-$1" "review_gate: enforce"
  answer "acme/m8e-$1" review-gate.yml "$(jq -nc --arg c "$(base64 < "$T/wf/gate-caller.yml")" --arg sha "$2" --argjson z "$(wc -c < "$T/wf/gate-caller.yml" | tr -d ' ')" \
    '{type:"file",name:"review-gate.yml",encoding:"base64",content:$c,size:$z} + (if $sha == "-" then {} else {sha:$sha} end)')"
  run_validator "acme/m8e-$1"
}
gate_answer own "$own_sha"
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  review-gate"; then
  pass "m8e: a gate caller whose sha is its content's blob hash is credited (control)"
else
  fail "m8e: the control should be credited (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
for c in followed:513bc0be0000000000000000000000000000dead nosha:-; do
  gate_answer "${c%%:*}" "${c#*:}"
  # Round 10: an answer that is not the tree's blob is inconsistent, exit 3
  # (it used to be refused by name, and a non-caller dropped without a trace).
  if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer the blob the tree lists" && ! has "$T/v.out" "✓"; then
    pass "m8e: ${c%%:*}: content that is not the tree's blob is exit 3, never credited"
  else
    fail "m8e: ${c%%:*} should be exit 3, not credited (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done

# m9. Fix round 7 (Codex round 5, ruling R106).
# m9a. A regular file is decided by git's tree mode at one resolved commit.
tree_for() { # owner/repo, mode of review-gate.yml, its sha in the tree ("-": the file's real one), "-" or "omit"
  local d="$T/gh/$1" real ci
  real=$(git hash-object -- "$d/workflows/review-gate.yml")
  ci=$(git hash-object -- "$d/workflows/ci.yml")
  [[ $3 == - ]] || real="$3"
  jq -n --arg m "$2" --arg s "$real" --arg ci "$ci" --arg omit "${4:--}" \
    '{sha: "t", truncated: false, tree: ([{path: "ci.yml", mode: "100644", type: "blob", sha: $ci}]
      + (if $omit == "omit" then [] else [{path: "review-gate.yml", mode: $m, type: "blob", sha: $s}] end))}' > "$d/tree.json"
}
tree_case() { # case, mode, sha, omit, expected exit, expected text
  local r="acme/m9a-$1"
  fake_repo "$r" "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
  risk "$r" "review_gate: enforce"
  tree_for "$r" "$2" "$3" "$4"
  run_validator "$r"
  if [[ $VRC -eq $5 ]] && { [[ -z "$6" ]] || has "$T/v.out" "$6"; } && ! grep -q "API error" "$T/v.err"; then
    pass "m9a: $1: exit $5"
  else
    fail "m9a: $1 should exit $5 ${6:+with '$6'} (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
REFUSED=".github/workflows/review-gate.yml must be a regular file"
tree_case regular 100644 - - 0 "✓  review-gate"
tree_case executable 100755 - - 0 "✓  review-gate"
tree_case symlink-sha-matches 120000 - - 1 "$REFUSED"
tree_case submodule 160000 - - 1 "$REFUSED"
tree_case directory 040000 - - 1 "$REFUSED"
tree_case missing-entry 100644 - omit 1 "$REFUSED"
# A tree sha that is not the answer's is exit 3 (round 10), checked below.
fake_repo acme/m9a-sha-mismatch "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/m9a-sha-mismatch "review_gate: enforce"
tree_for acme/m9a-sha-mismatch 100644 513bc0be00000000000000000000000000000000 -
run_validator acme/m9a-sha-mismatch
if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer the blob the tree lists"; then
  pass "m9a: sha-mismatch: exit 3"
else
  fail "m9a: sha-mismatch should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A failed or malformed commit or tree read is exit 3, never a pass.
tree_read_fails() { # case, how: fail404 | html | commit404
  local r="acme/m9a-$1"
  fake_repo "$r" "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
  risk "$r" "review_gate: enforce"
  case "$2" in
    fail404) echo 404 > "$T/gh/$r/tree-fail" ;;
    html) printf '<html>PRIVATE-BODY-CANARY</html>\n' > "$T/gh/$r/tree.json" ;;
    commit404) echo "commits/main 404" > "$T/gh/$r/fail" ;;
  esac
  run_validator "$r"
  if [[ $VRC -eq 3 ]] && ! grep -qE "✓|==> OK" "$T/v.out" && no_body_bytes; then
    pass "m9a: $1: exit 3"
  else
    fail "m9a: $1 should exit 3 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
tree_read_fails tree-404 fail404
tree_read_fails tree-not-json html
tree_read_fails commit-404 commit404
# One commit sha for every read of a verdict, though the branch moves.
fake_repo acme/m9a-moves "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/m9a-moves "review_gate: enforce"
touch "$T/gh/acme/m9a-moves/commit-moves"
: > "$T/gh/calls.log"
run_validator acme/m9a-moves
refs=$(grep -E '^api /repos/acme/m9a-moves/(contents|git/trees)' "$T/gh/calls.log" | grep -oE '(ref=|trees/)[0-9a-f]{40}' | sed -E 's/^(ref=|trees\/)//' | sort -u || true)
if [[ $VRC -eq 0 && $(grep -c '^api /repos/acme/m9a-moves/commits/main' "$T/gh/calls.log" || true) -eq 1 && "$refs" == "$(csha main)" ]]; then
  pass "m9a: every read uses the one commit sha the branch resolved to, though the branch moved after"
else
  fail "m9a: the reads should all use $(csha main) (got exit $VRC, refs '$refs')"
  show "$T/gh/calls.log" "$T/v.err"
fi

# m9b. Strict UTF-8: one 0xff byte in a comment makes a workflow unreadable,
# never credited, whatever reads it.
printf 'name: CI\n# \377\non: [pull_request]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n' > "$T/wf/bad-utf8.yml"
fake_repo topcoder1/m9b-producer "$(rules_json test)" bad-utf8.yml
run_validator topcoder1/m9b-producer
if [[ $VRC -eq 4 ]] && has "$T/v.err" "internal error: bad-utf8.yml could not be loaded as YAML"; then
  pass "m9b: a producer with invalid UTF-8 is unreadable, not credited (exit 4)"
else
  fail "m9b: bad-utf8.yml must not be a producer (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
printf 'name: Caller\non: [pull_request]\n# \377\njobs:\n  review:\n    uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main\n' > "$T/wf/bad-utf8-caller.yml"
fake_repo topcoder1/m9b-scan '[]' bad-utf8-caller.yml
run_validator topcoder1/m9b-scan
if [[ $VRC -eq 4 ]] && has "$T/v.err" "bad-utf8-caller.yml"; then
  pass "m9b: the no-required-checks scan reads invalid UTF-8 as unreadable (exit 4), not as a caller (exit 5)"
else
  fail "m9b: the caller scan should treat invalid UTF-8 as unreadable (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/m9b-gate "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
python3 -I -c 'import sys
t = open(sys.argv[1], "rb").read().replace(b"name: Review Gate\n", b"name: Review Gate\n# \xff\n", 1)
open(sys.argv[2], "wb").write(t)' "$T/wf/gate-caller.yml" "$T/gh/acme/m9b-gate/workflows/review-gate.yml"
risk acme/m9b-gate "review_gate: enforce"
run_validator acme/m9b-gate
if [[ $VRC -eq 1 ]] && has "$T/v.out" "is not UTF-8 text" && ! has "$T/v.out" "✓  review-gate"; then
  pass "m9b: the gate caller with one 0xff byte in a comment is refused"
else
  fail "m9b: the 0xff gate caller should be refused (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m9c. The checkpoint goes to a path this run creates: no existing file is
# overwritten or moved.
mkdir -p "$T/d9"
printf 'KEEP ME\n' > "$T/d9/digest.md.partial"
cp "$T/d9/digest.md.partial" "$T/d9/orig.partial"
FRC=0
PATH="$T/stub9:$PATH" STUB_LOG="$T/stub9.log" bash "$FLEET" --repos "acme/ok-1 acme/find-2" --out "$T/d9/digest.md" > /dev/null 2> "$T/f.err" < /dev/null || FRC=$?
if cmp -s "$T/d9/digest.md.partial" "$T/d9/orig.partial" && [[ -f "$T/d9/digest.md" ]] && [[ $(ls -A "$T/d9" | wc -l | tr -d ' ') -eq 3 ]]; then
  pass "m9c: an existing digest.md.partial survives byte for byte, and no stray file is left"
else
  fail "m9c: digest.md.partial must survive (got $FRC)"
  ls -A "$T/d9"
fi

# m9d. A repo cut by the deadline stays in every later checkpoint, and only the
# validator's marker line, never gh's text, files a repo as not reached.
mkdir -p "$T/stub11"
cat > "$T/stub11/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
case "$1" in
  */hung-*)
    echo "==> DEADLINE: the audit's deadline has passed"
    echo "  API error: GET /repos/$1/rules/branches/main not completed: the audit's deadline has passed" >&2
    exit 3 ;;
  */ghtext-*)
    # gh's own stderr, as the validator copies it (indented), saying the phrase
    echo "  API error: GET /repos/$1/rules/branches/main failed (HTTP 500)" >&2
    echo "    the audit's deadline has passed (gh's text)" >&2
    exit 3 ;;
  */slow-*) /bin/sleep 4 ;;
esac
exit 0
STUB
chmod +x "$T/stub11/validate-required-checks.sh"
rm -f "$T/fleet14.md"
PATH="$T/stub11:$PATH" bash "$FLEET" --repos "acme/hung-1 acme/slow-2" --out "$T/fleet14.md" > /dev/null 2> "$T/f14.err" < /dev/null &
fpid=$!
seen=no
for _ in $(seq 1 30); do
  if [[ -f "$T/fleet14.md" ]] && grep -q "Not reached.*acme/hung-1" "$T/fleet14.md"; then seen=yes; break; fi
  sleep 0.2
done
wait "$fpid" || true
if [[ $seen == yes ]]; then
  pass "m9d: a timed-out repo is named in the checkpoint a cut run would leave"
else
  fail "m9d: the checkpoint should name acme/hung-1 as not reached while slow-2 runs"
  show "$T/fleet14.md"
fi
FRC=0
PATH="$T/stub11:$PATH" bash "$FLEET" --repos "acme/ghtext-1" --out "$T/fleet15.md" > /dev/null 2> "$T/f15.err" < /dev/null || FRC=$?
if [[ $FRC -eq 3 ]] && has "$T/fleet15.md" "### acme/ghtext-1 — ERROR" && ! has "$T/fleet15.md" "Not audited, the audit's deadline passed"; then
  pass "m9d: gh's own text saying the phrase does not file a repo as not reached"
else
  fail "m9d: only the validator's marker may file a repo as not reached (got $FRC)"
  show "$T/fleet15.md"
fi

# m9e. An inherited ignored SIGALRM does not disable the per-call bound.
VRC=0
start=$(date +%s)
(trap '' ALRM; AUDIT_DEADLINE=$((start + 2)) PATH="$T/hangbin:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/clean-a \
  > "$T/v.out" 2> "$T/v.err" < /dev/null) || VRC=$?
took=$(( $(date +%s) - start ))
if [[ $VRC -eq 3 && $took -le 6 ]]; then
  pass "m9e: with SIGALRM ignored by the parent, a hung call still ends at the deadline (${took} s)"
else
  fail "m9e: the alarm must work under an ignored SIGALRM (got $VRC after ${took} s)"
fi

# m10. Fix round 8 (Codex round 6).
# m10a. The deadline stops a stalled call even when it ignores SIGALRM, as a Go
# program (gh) does. Stand-ins ignore it before they stall, so a plain alarm
# fails them; the process they leave behind is checked.
mkdir -p "$T/stall"
cat > "$T/stall/gh" <<'STUB'
#!/usr/bin/env bash
trap '' ALRM
echo $$ > "$STALL_PIDS"
/bin/sleep 12 &
echo $! >> "$STALL_PIDS"
wait
STUB
chmod +x "$T/stall/gh"
alive() { while read -r pid; do kill -0 "$pid" 2> /dev/null && return 0; done < "$1"; return 1; }
# The deadline already past before the first call: zero calls, "not sent".
cat > "$T/stall/count-gh" <<'STUB'
#!/usr/bin/env bash
echo called >> "$STALL_PIDS"
exit 1
STUB
chmod +x "$T/stall/count-gh"
mkdir -p "$T/stallbin-count"
cp "$T/stall/count-gh" "$T/stallbin-count/gh"
: > "$T/stall.pids"
VRC=0
STALL_PIDS="$T/stall.pids" AUDIT_DEADLINE=$(( $(date +%s) - 5 )) PATH="$T/stallbin-count:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/clean-a \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 3 && ! -s "$T/stall.pids" ]] && has "$T/v.err" "not sent: the audit's deadline has passed" && has "$T/v.out" "==> DEADLINE: the audit's deadline has passed"; then
  pass "m10a: a deadline already past starts no call (exit 3, none made, not sent)"
else
  fail "m10a: a past deadline should make no call (got $VRC)"
  show "$T/stall.pids" "$T/v.err"
fi
# In flight: a gh that ignores SIGALRM and stalls ends at the deadline.
: > "$T/stall.pids"
VRC=0
start=$(date +%s)
STALL_PIDS="$T/stall.pids" AUDIT_DEADLINE=$((start + 2)) PATH="$T/stall:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/clean-a \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
took=$(( $(date +%s) - start ))
sleep 1
if [[ $VRC -eq 3 && $took -le 6 ]] && has "$T/v.err" "not completed: the audit's deadline has passed" && has "$T/v.out" "==> DEADLINE:" && ! alive "$T/stall.pids"; then
  pass "m10a: a stalled gh that ignores SIGALRM is cut at the deadline (exit 3 after ${took} s) and nothing is left running"
else
  fail "m10a: the stalled gh should be stopped by the deadline (got $VRC after ${took} s)"
  show "$T/v.out" "$T/v.err" "$T/stall.pids"
fi
# The node helper stalled the same way.
cat > "$T/stall-helper.mjs" <<'JS'
process.on('SIGALRM', () => {});
setTimeout(() => {}, 12000);
JS
fake_repo acme/m10-helper "$(rules_ids test:)" ci.yml
risk acme/m10-helper "review_gate: enforce"
VRC=0
start=$(date +%s)
AUDIT_DEADLINE=$((start + 4)) PATH="$T/bin:$PATH" GH_FAKE="$T/gh" REVIEW_GATE_MODE_HELPER="$T/stall-helper.mjs" bash "$VALIDATOR" acme/m10-helper \
  > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
took=$(( $(date +%s) - start ))
if [[ $VRC -eq 3 && $took -le 8 ]] && has "$T/v.out" "==> DEADLINE:" && ! grep -qE "==> (FAIL|OK)" "$T/v.out"; then
  pass "m10a: a stalled node helper is cut at the deadline (exit 3 after ${took} s), never a verdict"
else
  fail "m10a: the stalled helper should end the run at the deadline (got $VRC after ${took} s)"
  show "$T/v.out" "$T/v.err"
fi
# The python steps: a python3 that ignores SIGALRM and stalls (the caller scan
# of a repo with no required checks, and the main step).
mkdir -p "$T/pystall"
real_py=$(command -v python3)
cat > "$T/pystall/python3" <<STUB
#!/usr/bin/env bash
case "\${PY_STALL:-}:\$1" in
  callers:*callers.py | main:-)
    trap '' ALRM
    /bin/sleep 12 &
    wait ;;
esac
exec "$real_py" "\$@"
STUB
chmod +x "$T/pystall/python3"
fake_repo acme/m10-callers '[]'
printf 'name: Caller\non: [pull_request]\njobs:\n  review:\n    uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main\n' > "$T/gh/acme/m10-callers/workflows/caller.yml"
for which in callers main; do
  if [[ $which == callers ]]; then r=acme/m10-callers; else r=topcoder1/clean-a; fi
  VRC=0
  start=$(date +%s)
  PY_STALL=$which AUDIT_DEADLINE=$((start + 4)) PATH="$T/pystall:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" "$r" \
    > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
  took=$(( $(date +%s) - start ))
  if [[ $VRC -eq 3 && $took -le 8 ]] && has "$T/v.out" "==> DEADLINE:"; then
    pass "m10a: a stalled python step ($which) is cut at the deadline (exit 3 after ${took} s)"
  else
    fail "m10a: the stalled python step ($which) should end the run at the deadline (got $VRC after ${took} s)"
    show "$T/v.out" "$T/v.err"
  fi
done

# m10b. The workflow files are the entries of git's tree at the commit.
mkdir -p "$T/wf"
fake_repo acme/m10-link-producer "$(rules_json test)" ci.yml
jq -n --arg ci "$(git hash-object -- "$T/wf/ci.yml")" '{sha:"t",truncated:false,tree:[{path:"ci.yml",mode:"120000",type:"blob",sha:$ci}]}' > "$T/gh/acme/m10-link-producer/tree.json"
run_validator acme/m10-link-producer
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  test" && ! has "$T/v.out" "✓  test"; then
  pass "m10b: a symlinked workflow (tree mode 120000) is no producer, though the listing calls it a file"
else
  fail "m10b: a symlinked ci.yml must not produce test (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# 1,001 entries: past the contents listing's cap of 1000.
fake_repo acme/m10-big "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
risk acme/m10-big "review_gate: enforce"
for i in $(seq 1 1000); do : > "$T/gh/acme/m10-big/workflows/a$(printf '%04d' "$i").md"; done
run_validator acme/m10-big
if [[ $VRC -eq 0 ]] && has "$T/v.out" "✓  review-gate"; then
  pass "m10b: a gate caller past the 1000th entry of the directory is read (the tree has them all)"
else
  fail "m10b: the caller after 1000 files should be found (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
# A truncated tree fails closed.
fake_repo acme/m10-trunc "$(rules_json test)" ci.yml
jq -n --arg ci "$(git hash-object -- "$T/wf/ci.yml")" '{sha:"t",truncated:true,tree:[{path:"ci.yml",mode:"100644",type:"blob",sha:$ci}]}' > "$T/gh/acme/m10-trunc/tree.json"
run_validator acme/m10-trunc
if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer a complete directory tree"; then
  pass "m10b: a truncated tree is exit 3, never 'no workflow produces it'"
else
  fail "m10b: a truncated tree should exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m10c. A required context is compared exactly as GitHub returns it.
fake_repo acme/m10-padded "$(rules_ids test: review-gate:15368 " review-gate :15368")" ci.yml gate-caller.yml
risk acme/m10-padded "review_gate: enforce"
run_validator acme/m10-padded
if [[ $VRC -eq 6 ]] && has "$T/v.out" "$GATE_FAIL_LINE" && has "$T/v.out" "differs from review-gate only in blanks, other characters around it"; then
  pass "m10c: a padded review-gate requirement, which the gate can never satisfy, is exit 6"
else
  fail "m10c: ' review-gate ' beside the pinned one should exit 6 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/m10-padded-test "$(rules_ids " test :")" ci.yml
run_validator topcoder1/m10-padded-test
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗   test "; then
  pass "m10c: a padded ordinary context is not the job named test (exit 1)"
else
  fail "m10c: ' test ' must not be credited by the job test (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m10d. The gate workflow must be active.
wf_state_case() { # case, wf-state, expected exit, expected text
  local r="acme/m10-wf-$1"
  fake_repo "$r" "$(rules_ids test: review-gate:15368)" ci.yml gate-caller.yml
  risk "$r" "review_gate: enforce"
  printf '%s\n' "$2" > "$T/gh/$r/wf-state"
  run_validator "$r"
  if [[ $VRC -eq $3 ]] && { [[ -z "$4" ]] || has "$T/v.out" "$4" || has "$T/v.err" "$4"; }; then
    pass "m10d: $1: exit $3"
  else
    fail "m10d: $1 should exit $3 ${4:+with '$4'} (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
wf_state_case active active 0 "✓  review-gate"
wf_state_case disabled-manually disabled_manually 1 "the workflow's state is disabled_manually"
wf_state_case unknown-state PRIVATE-BODY-CANARY-state 1 "the workflow's state is not active"
wf_state_case unregistered 404 1 "GitHub has not registered review-gate.yml"
wf_state_case forbidden 403 3 "actions/workflows/review-gate.yml failed (HTTP 403)"
wf_state_case malformed malformed 3 "did not answer a workflow"
if ! grep -q "PRIVATE-BODY-CANARY" "$T/v.out" "$T/v.err"; then
  pass "m10d: an unknown state's text is never printed"
else
  fail "m10d: state text leaked"
fi

# m10e. No unusual file name reaches any output.
CANARY_NAME='@private-[CANARY].yml'
caller_yml='name: Caller
on: [pull_request]
jobs:
  review:
    uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main'
fake_repo topcoder1/m10-names-found '[]'
printf '%s\n' "$caller_yml" > "$T/gh/topcoder1/m10-names-found/workflows/$CANARY_NAME"
run_validator topcoder1/m10-names-found
if [[ $VRC -eq 5 ]] && ! grep -q "CANARY" "$T/v.out" "$T/v.err"; then
  pass "m10e: the callers line names no unusual file name (exit 5)"
else
  fail "m10e: the callers line must not print an unusual name (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/m10-names-unread '[]'
printf 'name: x\n# \377\non: [pull_request]\n' > "$T/gh/topcoder1/m10-names-unread/workflows/$CANARY_NAME"
run_validator topcoder1/m10-names-unread
if [[ $VRC -eq 4 ]] && ! grep -q "CANARY" "$T/v.out" "$T/v.err"; then
  pass "m10e: the unreadable-file line names no unusual file name (exit 4)"
else
  fail "m10e: the unread line must not print an unusual name (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo topcoder1/m10-names-producer "$(rules_json test)"
cp "$T/wf/ci.yml" "$T/gh/topcoder1/m10-names-producer/workflows/$CANARY_NAME"
run_validator topcoder1/m10-names-producer
if [[ $VRC -eq 0 ]] && ! grep -q "CANARY" "$T/v.out" "$T/v.err"; then
  pass "m10e: a producer line names no unusual file name (exit 0)"
else
  fail "m10e: the producer line must not print an unusual name (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m10f. Every write of --out is atomic, and no temp file is left behind.
mkdir -p "$T/mvshim" "$T/d10"
cat > "$T/mvshim/mv" <<'STUB'
#!/usr/bin/env bash
n=0
[ -f "$MV_COUNT" ] && n=$(cat "$MV_COUNT")
echo $((n + 1)) > "$MV_COUNT"
if [ "$((n + 1))" -eq "$MV_FAIL_AT" ]; then exit 1; fi
exec /bin/mv "$@"
STUB
chmod +x "$T/mvshim/mv"
rm -f "$T/d10/"* "$T/mv.count"
FRC=0
MV_COUNT="$T/mv.count" MV_FAIL_AT=3 PATH="$T/mvshim:$T/stub9:$PATH" STUB_LOG="$T/stub9.log" bash "$FLEET" --repos "acme/ok-1" --out "$T/d10/digest.md" > /dev/null 2> "$T/f.err" < /dev/null || FRC=$?
if [[ $FRC -ne 0 ]] && has "$T/d10/digest.md" "INCOMPLETE" && [[ $(ls -A "$T/d10" | wc -l | tr -d ' ') -eq 1 ]]; then
  pass "m10f: a final write that fails leaves the last checkpoint intact and no temp file"
else
  fail "m10f: the previous checkpoint should survive a failed final write (got $FRC)"
  ls -A "$T/d10"
  show "$T/d10/digest.md"
fi
rm -f "$T/d10/"* "$T/mv.count"
FRC=0
PATH="$T/stub9:$PATH" STUB_LOG="$T/stub9.log" bash "$FLEET" --repos "acme/ok-1 acme/find-2" --out "$T/d10/digest.md" > /dev/null 2> "$T/f.err" < /dev/null || FRC=$?
if [[ $(ls -A "$T/d10" | wc -l | tr -d ' ') -eq 1 ]]; then
  pass "m10f: a normal run leaves only the digest"
else
  fail "m10f: no temp file may remain"
  ls -A "$T/d10"
fi

# m10g. A configuration refusal is not "validator crashed".
mkdir -p "$T/stub12"
cat > "$T/stub12/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
case "$1" in
  */conf-*)
    echo "==> CONFIG: duplicate"
    echo "  internal error: main's .github/risk-paths.yml repeats a key" >&2
    exit 4 ;;
  */fake-*)
    # A line in gh's copied text (indented) is not the marker.
    echo "    ==> CONFIG: duplicate" >&2
    exit 4 ;;
esac
exit 4
STUB
chmod +x "$T/stub12/validate-required-checks.sh"
FRC=0
PATH="$T/stub12:$PATH" bash "$FLEET" --repos "acme/conf-1 acme/fake-2 acme/crash-3" --out "$T/fleet16.md" > /dev/null 2> "$T/f16.err" < /dev/null || FRC=$?
if [[ $FRC -eq 3 ]] && has "$T/fleet16.md" "### acme/conf-1 — CONFIGURATION: .github/risk-paths.yml cannot be judged (duplicate)" &&
  has "$T/fleet16.md" "### acme/fake-2 — ERROR: not audited (exit 4: validator crashed)" &&
  has "$T/fleet16.md" "### acme/crash-3 — ERROR: not audited (exit 4: validator crashed)"; then
  pass "m10g: a configuration refusal is filed as such; an exit 4 without the marker stays 'validator crashed'"
else
  fail "m10g: expected a CONFIGURATION block and two crashed ones (got $FRC)"
  show "$T/fleet16.md"
fi

# m11. Fix round 9 (Codex round 7, re-review 8).
# m11a. One lookalike rule. A name that is review-gate but for what surrounds
# it, or for letter case, is a requirement the gate cannot satisfy: flagged
# (exit 6) and never dropped silently. Python's strip/lower and jq's trimming
# once disagreed (\x1c-\x1f are blanks to Python only).
lookalike_case() { # case, context as a JSON string body (escapes allowed)
  local r="acme/m11a-$1"
  fake_repo "$r" "$(rules_ids test: review-gate:15368 "$2:")" ci.yml gate-caller.yml
  risk "$r" "review_gate: enforce"
  run_validator "$r"
  if [[ $VRC -eq 6 ]] && has "$T/v.out" "$GATE_FAIL_LINE" && has "$T/v.out" "differs from review-gate only in blanks, other characters around it"; then
    pass "m11a: $1: flagged (exit 6)"
  elif [[ $VRC -eq 1 ]] && has "$T/v.out" "✗"; then
    pass "m11a: $1: kept and reported as a context with no producer (exit 1)"
  else
    fail "m11a: $1 must be flagged or reported, never dropped (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
lookalike_case x1c '\u001creview-gate'
lookalike_case x1f 'review-gate\u001f'
lookalike_case x85 '\u0085review-gate'
lookalike_case xa0 ' review-gate '
lookalike_case ideographic '　review-gate'
lookalike_case turkish-i 'revİew-gate'
lookalike_case kelvin-tail 'review-gateK'
lookalike_case blanks ' review-gate '
lookalike_case caps 'Review-Gate'

# m11b. Context names are JSON from the API's answer to every consumer.
mkdir -p "$T/wf"
cat > "$T/wf/m11-two.yml" <<'YML'
name: Two
on:
  pull_request:
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
  lint:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
YML
cat > "$T/wf/m11-dashn.yml" <<'YML'
name: Dash
on:
  pull_request:
jobs:
  -n:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
YML
for sep in '\n' '\r'; do
  r="acme/m11b-sep${sep#\\}"
  fake_repo "$r" "$(rules_ids "test${sep}lint:")" m11-two.yml
  run_validator "$r"
  if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗" && ! has "$T/v.out" "✓"; then
    pass "m11b: one context 'test${sep}lint' is no job test plus a job lint (exit 1)"
  else
    fail "m11b: 'test${sep}lint' must not be credited by two jobs (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
fake_repo acme/m11b-dash "$(rules_ids -n:)" m11-dashn.yml
run_validator acme/m11b-dash
if [[ $VRC -eq 0 ]] && has "$T/v.out" "found 1 required context(s):" && has "$T/v.out" "    - -n"; then
  pass "m11b: a context named -n is counted and printed"
else
  fail "m11b: a context named -n should be counted and printed (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/m11b-esc "$(rules_ids 'a\u001b[31mred\nforged line:' 'x\n==> FAIL:')" ci.yml
run_validator acme/m11b-esc
if [[ $VRC -eq 1 ]] && ! grep -q $'\x1b' "$T/v.out" "$T/v.err" && ! grep -q '^forged line' "$T/v.out" &&
  ! grep -qx '==> FAIL' "$T/v.out" && has "$T/v.out" '"a\u001b[31mred\u000aforged line"'; then
  pass "m11b: a name with ESC and a newline is printed escaped, on one line, forging no marker"
else
  fail "m11b: a name with control characters must print as an escaped JSON string (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m11c. Every checkpoint carries every finding so far, the stale list included.
mkdir -p "$T/stub12c"
cat > "$T/stub12c/validate-required-checks.sh" <<'STUB'
#!/usr/bin/env bash
echo "==> Validating required status checks for $1 (branch: main)"
case "$1" in
  */stale-*)
    echo "    ✗  foo / bar"
    echo "==> FAIL: one or more required contexts will never report on PRs."
    exit 1 ;;
  */slow-*) /bin/sleep 4 ;;
esac
exit 0
STUB
chmod +x "$T/stub12c/validate-required-checks.sh"
printf 'acme/stale-1 a reason\n' > "$T/allow12c.txt"
rm -f "$T/fleet17.md"
PATH="$T/stub12c:$PATH" bash "$FLEET" --repos "acme/stale-1 acme/slow-2" --allowlist "$T/allow12c.txt" --out "$T/fleet17.md" > /dev/null 2> "$T/f17.err" < /dev/null &
fpid=$!
seen=no
for _ in $(seq 1 30); do
  if [[ -f "$T/fleet17.md" ]] && grep -q "INCOMPLETE" "$T/fleet17.md" && grep -q "^### acme/stale-1" "$T/fleet17.md"; then
    if grep -q "^Stale allowlist entries" "$T/fleet17.md"; then seen=yes; fi
    break
  fi
  sleep 0.2
done
wait "$fpid" || true
if [[ $seen == yes ]]; then
  pass "m11c: a checkpoint names the stale allowlist entry already established"
else
  fail "m11c: the checkpoint should carry the stale-entry line while slow-2 runs"
  show "$T/fleet17.md"
fi

# m11d. A field the verdict depends on is there, with the right type.
treejson() { # repo, truncated JSON ("-": omit)
  local ci
  ci=$(git hash-object -- "$T/gh/$1/workflows/ci.yml")
  jq -n --arg ci "$ci" --arg t "$2" '{sha: "t", tree: [{path: "ci.yml", mode: "100644", type: "blob", sha: $ci}]}
    + (if $t == "-" then {} else {truncated: ($t | fromjson)} end)' > "$T/gh/$1/tree.json"
}
for t in '-' '"false"' 'null' '0'; do
  r="acme/m11d-trunc$(printf '%s' "$t" | tr -dc 'a-z0-9-')"
  fake_repo "$r" "$(rules_json test)" ci.yml
  treejson "$r" "$t"
  run_validator "$r"
  if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer a directory tree"; then
    pass "m11d: a tree answer with truncated = $t is exit 3"
  else
    fail "m11d: truncated = $t must be exit 3 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
fake_repo acme/m11d-notype "$(rules_json test)" ci.yml
answer acme/m11d-notype ci.yml "$(jq -n --arg c "$(base64 < "$T/wf/ci.yml")" --argjson z "$(wc -c < "$T/wf/ci.yml" | tr -d ' ')" --arg s "$(git hash-object -- "$T/wf/ci.yml")" '{name: "ci.yml", encoding: "base64", content: $c, size: $z, sha: $s}')"
run_validator acme/m11d-notype
if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer base64 file content"; then
  pass "m11d: a contents answer with no type is exit 3, never a file"
else
  fail "m11d: an answer with no type must be exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m11e. The decoded bytes are as many as the answer's integer size.
size_case() { # case, content, size (JSON), expected exit
  local r="acme/m11e-$1"
  fake_repo "$r" "$(rules_json test)" ci.yml
  answer "$r" ci.yml "$(jq -n --arg c "$2" --arg s "$(git hash-object -- "$T/wf/ci.yml")" --argjson z "$3" '{type: "file", name: "ci.yml", encoding: "base64", content: $c, size: $z, sha: $s}')"
  run_validator "$r"
  if [[ $VRC -eq $4 ]] && { [[ $4 -eq 0 ]] || { has "$T/v.err" "of its stated size" && has "$T/v.err" "/contents/.github/workflows/ci.yml?ref="; }; }; then
    pass "m11e: $1: exit $4"
  else
    fail "m11e: $1 should exit $4 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
}
size_case empty-content "" 120 3
size_case short-content "$(head -c 119 "$T/wf/ci.yml" | base64)" 120 3
size_case size-missing "$(base64 < "$T/wf/ci.yml")" null 3
size_case size-string "$(base64 < "$T/wf/ci.yml")" '"120"' 3
size_case whole "$(base64 < "$T/wf/ci.yml")" "$(wc -c < "$T/wf/ci.yml" | tr -d ' ')" 0
# A real empty file: size 0, empty content, still reads as empty.
fake_repo acme/m11e-empty-file "$(rules_json test)" ci.yml
: > "$T/gh/acme/m11e-empty-file/workflows/empty.yml"
cp "$T/wf/ci.yml" "$T/gh/acme/m11e-empty-file/workflows/other.yml"
run_validator acme/m11e-empty-file
if [[ $VRC -eq 0 ]]; then
  pass "m11e: a real empty file (size 0, empty content) still reads as empty"
else
  fail "m11e: a real empty file should read as empty (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m11f. No workflow file name in any printed endpoint, encoded or not.
fake_repo acme/m11f-canary "$(rules_json test)" ci.yml
cp "$T/wf/ci.yml" "$T/gh/acme/m11f-canary/workflows/@PRIVATE-CANARY.yml"
touch "$T/gh/acme/m11f-canary/urlerr"
printf 'contents/.github/workflows/%%40PRIVATE-CANARY.yml?ref=%s 502 2\ncontents/.github/workflows/%%40PRIVATE-CANARY.yml?ref=%s 500 1\n' "$SHA_MAIN" "$SHA_MAIN" > "$T/gh/acme/m11f-canary/fail"
rm -f "$T/m11f.md"
PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$FLEET" --repos "acme/m11f-canary" --out "$T/m11f.md" > "$T/m11f.out" 2> "$T/m11f.err" < /dev/null || true
if ! grep -qiE "PRIVATE-CANARY|%40" "$T/m11f.out" "$T/m11f.err" "$T/m11f.md" && grep -q "(a file with an unusual name)" "$T/m11f.md"; then
  pass "m11f: neither a name nor its encoding reaches stdout, stderr or --out (retry and error lines)"
else
  fail "m11f: the canary file name must not appear anywhere"
  show "$T/m11f.md" "$T/m11f.err"
fi
rm -f "$T"/gh/acme/m11f-canary/.failed-*
printf 'contents/.github/workflows/%%40PRIVATE-CANARY.yml?ref=%s 502 1\n' "$SHA_MAIN" > "$T/gh/acme/m11f-canary/fail"
run_validator acme/m11f-canary
if [[ $VRC -eq 0 ]] && ! grep -qiE "PRIVATE-CANARY|%40" "$T/v.out" "$T/v.err" && has "$T/v.err" "API retry: GET /repos/acme/m11f-canary/contents/.github/workflows/(a file with an unusual name)?ref="; then
  pass "m11f: the retry line shows the fixed phrase"
else
  fail "m11f: the retry line must not name the file (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/m11f-plain "$(rules_json test)" ci.yml
printf 'contents/.github/workflows/ci.yml?ref=%s 502 1\n' "$SHA_MAIN" > "$T/gh/acme/m11f-plain/fail"
run_validator acme/m11f-plain
if [[ $VRC -eq 0 ]] && has "$T/v.err" "API retry: GET /repos/acme/m11f-plain/contents/.github/workflows/ci.yml?ref="; then
  pass "m11f: a plain name is still shown"
else
  fail "m11f: a plain name should be shown (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m11g. Nothing sized by the repo goes on a command line or in the environment:
# a shim around jq, node and python3 fails on any argument or environment
# string over 131072 bytes (Linux's per-string limit), so macOS, which has no
# such limit, fails it too.
mkdir -p "$T/limshim"
for tool in jq node python3; do
  real=$(command -v "$tool")
  cat > "$T/limshim/$tool" <<STUB
#!/usr/bin/env bash
export LC_ALL=C
for a in "\$@"; do
  if [ "\${#a}" -gt 131072 ]; then echo "$tool: argument of \${#a} bytes" >> "\$LIMLOG"; exit 99; fi
done
while IFS= read -r line; do
  if [ "\${#line}" -gt 131072 ]; then echo "$tool: environment string of \${#line} bytes" >> "\$LIMLOG"; exit 99; fi
done < <(env)
exec "$real" "\$@"
STUB
  chmod +x "$T/limshim/$tool"
done
fake_repo acme/m11g-big "$(rules_json test)"
for i in $(seq 1 500); do
  nm="$(printf '%03d' "$i")$(printf 'x%.0s' $(seq 1 248)).yml"
  cp "$T/wf/ci.yml" "$T/gh/acme/m11g-big/workflows/$nm"
done
: > "$T/limlog"
VRC=0
LIMLOG="$T/limlog" PATH="$T/limshim:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" acme/m11g-big > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 0 && ! -s "$T/limlog" ]]; then
  pass "m11g: 500 workflow names of 255 bytes: no argument or environment string over 131072 bytes (exit 0)"
else
  fail "m11g: a big listing must reach jq, node and python through files or stdin (got $VRC)"
  show "$T/limlog" "$T/v.err"
fi

# m11h. Cache files carry names the validator makes: two repo names that differ
# by case only (one file on a case-insensitive volume) are judged apart.
fake_repo acme/m11h-case "$(rules_ids test: review-gate:15368)" ci.yml
risk acme/m11h-case "review_gate: enforce"
mkdir -p "$T/gh/acme/m11h-case/answers-h"
caller_body="$T/wf/gate-caller.yml"
other_body="$T/wf/ci.yml"
hans() { # file, name -> the contents answer, under the hashed answer name
  jq -n --arg n "$2" --arg c "$(base64 < "$1")" --arg s "$(git hash-object -- "$1")" --argjson z "$(wc -c < "$1" | tr -d ' ')" \
    '{type: "file", name: $n, encoding: "base64", content: $c, sha: $s, size: $z}' \
    > "$T/gh/acme/m11h-case/answers-h/$(printf '%s' "$2" | shasum | cut -c1-16)"
}
hans "$other_body" review-gate.yml
hans "$caller_body" Review-Gate.yml
hans "$other_body" ci.yml
rm -f "$T/gh/acme/m11h-case/workflows/review-gate.yml" "$T/gh/acme/m11h-case/workflows/Review-Gate.yml"
jq -n --arg o "$(git hash-object -- "$other_body")" --arg g "$(git hash-object -- "$caller_body")" \
  '{sha: "t", truncated: false, tree: [
     {path: "ci.yml", mode: "100644", type: "blob", sha: $o},
     {path: "review-gate.yml", mode: "100644", type: "blob", sha: $o},
     {path: "Review-Gate.yml", mode: "100644", type: "blob", sha: $g}]}' > "$T/gh/acme/m11h-case/tree.json"
printf '[{"name":"ci.yml","type":"file"},{"name":"review-gate.yml","type":"file"},{"name":"Review-Gate.yml","type":"file"}]\n' > "$T/gh/acme/m11h-case/listing.json"
run_validator acme/m11h-case
if [[ $VRC -eq 1 ]] && has "$T/v.out" "✗  review-gate" && ! has "$T/v.out" "✓  review-gate"; then
  pass "m11h: Review-Gate.yml and review-gate.yml are judged apart (not credited)"
else
  fail "m11h: a caller body under Review-Gate.yml must not be credited as review-gate.yml (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m11i. lim passes a stop on to its child, which is in a group of its own.
mkdir -p "$T/stopbin"
cat > "$T/stopbin/gh" <<'STUB'
#!/usr/bin/env bash
trap '' ALRM
echo $$ > "$STALL_PIDS"
/bin/sleep 30 &
echo $! >> "$STALL_PIDS"
wait
STUB
chmod +x "$T/stopbin/gh"
: > "$T/stop.pids"
STALL_PIDS="$T/stop.pids" AUDIT_DEADLINE=$(( $(date +%s) + 60 )) PATH="$T/stopbin:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" topcoder1/clean-a > /dev/null 2> /dev/null < /dev/null &
vpid=$!
for _ in $(seq 1 50); do
  [[ $(wc -l < "$T/stop.pids" | tr -d ' ') -ge 2 ]] && break
  sleep 0.1
done
kill -TERM "$vpid" 2> /dev/null || true
sleep 1.5
if ! alive "$T/stop.pids" && [[ $(wc -l < "$T/stop.pids" | tr -d ' ') -ge 2 ]]; then
  pass "m11i: a TERM to the validator takes its child and grandchild with it within 1.5 s"
else
  fail "m11i: the stalled child must be gone after a TERM to the validator"
  show "$T/stop.pids"
fi
wait "$vpid" 2> /dev/null || true
while read -r pid; do kill -KILL "$pid" 2> /dev/null || true; done < "$T/stop.pids"

# m11j. The gate workflow's state call: permissions, and only when it can matter.
if python3 - "$WORKFLOW" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
want = {"contents": "read", "issues": "write", "actions": "read"}
ok = wf["permissions"] == {"contents": "read", "issues": "write"}
for job in ("audit-topcoder1", "audit-whois-api-llc"):
    ok = ok and wf["jobs"][job].get("permissions") == want
ok = ok and "permissions" not in wf["jobs"]["digest"]
sys.exit(0 if ok else 1)
PY
then
  pass "m11j: the two audit jobs grant actions: read beside the same contents and issues; nothing else changes"
else
  fail "m11j: the audit jobs should grant actions: read (and only that more)"
fi
: > "$T/gh/calls.log"
run_validator acme/gate-nocaller
if grep -q 'actions/workflows' "$T/gh/calls.log"; then
  fail "m11j: a gate that already has a finding should make no state call"
  show "$T/gh/calls.log"
else
  pass "m11j: a gate with another finding makes no state call"
fi
: > "$T/gh/calls.log"
run_validator acme/gate-ok
if [[ $VRC -eq 0 ]] && [[ $(grep -c 'actions/workflows' "$T/gh/calls.log" || true) -eq 1 ]]; then
  pass "m11j: a gate that would be credited asks for the state once"
else
  fail "m11j: a creditable gate should make one state call (got $VRC)"
  show "$T/gh/calls.log" "$T/v.out"
fi

# m12. Fix round 10 (Codex round 8, re-review 9).
# m12a. The gate workflow's state is asked for last, and only when everything
# else credits the caller: no call beside another gate finding, or before the
# default branch's caller is judged.
state_calls() { grep -c 'actions/workflows' "$T/gh/calls.log" || true; }
nocall_case() { # case, rules answer, expected exit
  local r="acme/m12a-$1"
  fake_repo "$r" "$2" ci.yml gate-caller.yml
  risk "$r" "review_gate: enforce"
  : > "$T/gh/calls.log"
  run_validator "$r"
  if [[ $VRC -eq $3 && $(state_calls) -eq 0 ]]; then
    pass "m12a: $1: another gate finding stands, so no state call (exit $3)"
  else
    fail "m12a: $1 should exit $3 with no state call (got $VRC, $(state_calls) calls)"
    show "$T/v.out" "$T/v.err"
  fi
}
nocall_case unpinned "$(rules_ids test: review-gate:)" 6
nocall_case other-app "$(rules_ids test: review-gate:15368 review-gate:42)" 6
nocall_case lookalike "$(rules_ids test: review-gate:15368 'Review-Gate:')" 6
fake_repo acme/m12a-default "$(rules_ids test: review-gate:15368)" ci.yml
risk acme/m12a-default "review_gate: enforce"
mkdir -p "$T/gh/acme/m12a-default/branch-rules/release" "$T/gh/acme/m12a-default/refs/release/workflows"
rules_ids test: review-gate:15368 > "$T/gh/acme/m12a-default/branch-rules/release/rules.json"
cp "$T/wf/ci.yml" "$T/gh/acme/m12a-default/refs/release/workflows/"
cp "$T/wf/gate-caller.yml" "$T/gh/acme/m12a-default/refs/release/workflows/review-gate.yml"
cp "$T/gh/acme/m12a-default/risk-paths.yml" "$T/gh/acme/m12a-default/refs/release/risk-paths.yml"
: > "$T/gh/calls.log"
run_validator acme/m12a-default --branch release
if [[ $VRC -eq 1 && $(state_calls) -eq 0 ]] && has "$T/v.out" "has no caller"; then
  pass "m12a: a default branch with no caller is judged before any state call (exit 1, no call)"
else
  fail "m12a: the default branch's missing caller should come first, with no state call (got $VRC, $(state_calls) calls)"
  show "$T/v.out" "$T/v.err"
fi
: > "$T/gh/calls.log"
run_validator acme/gate-ok
if [[ $VRC -eq 0 && $(state_calls) -eq 1 ]]; then
  pass "m12a: a clean repo makes exactly one state call"
else
  fail "m12a: a clean repo should make exactly one state call (got $VRC, $(state_calls))"
fi

# m12b. Names travel as JSON lists, by index: a name with a newline is one file
# and one request, and no fragment of it reaches any output.
NLNAME=$'a\nci.yml'
fake_repo acme/m12b-newline "$(rules_json test)"
mkdir -p "$T/gh/acme/m12b-newline/answers-h"
jq -n --arg n "$NLNAME" --arg c "$(base64 < "$T/wf/ci.yml")" --arg s "$(git hash-object -- "$T/wf/ci.yml")" --argjson z "$(wc -c < "$T/wf/ci.yml" | tr -d ' ')" \
  '{type: "file", name: $n, encoding: "base64", content: $c, sha: $s, size: $z}' \
  > "$T/gh/acme/m12b-newline/answers-h/$(printf '%s' "$NLNAME" | shasum | cut -c1-16)"
jq -n --arg n "$NLNAME" --arg s "$(git hash-object -- "$T/wf/ci.yml")" \
  '{sha: "t", truncated: false, tree: [{path: $n, mode: "100644", type: "blob", sha: $s}]}' > "$T/gh/acme/m12b-newline/tree.json"
jq -n --arg n "$NLNAME" '[{name: $n, type: "file"}]' > "$T/gh/acme/m12b-newline/listing.json"
: > "$T/gh/calls.log"
rm -f "$T/m12b.md"
PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$FLEET" --repos "acme/m12b-newline" --out "$T/m12b.md" > "$T/m12b.out" 2> "$T/m12b.err" < /dev/null || true
nreq=$(grep -c 'contents/.github/workflows/' "$T/gh/calls.log" || true)
if [[ $nreq -ge 1 ]] && [[ $(grep -c 'workflows/a%0Aci.yml' "$T/gh/calls.log" || true) -eq 1 ]] && ! grep -q 'workflows/a?ref\|workflows/ci.yml' "$T/gh/calls.log" &&
  ! grep -q 'ci\.yml' "$T/m12b.out" "$T/m12b.err" "$T/m12b.md" && grep -q "All 1 repos clean" "$T/m12b.md"; then
  pass "m12b: a file name with a newline is one request and its fragments are printed nowhere"
else
  fail "m12b: a name with a newline must be one file and one request (requests: $nreq)"
  show "$T/gh/calls.log" "$T/m12b.md" "$T/m12b.err"
fi

# m12c. A fetched workflow is never dropped unrecorded: a contents sha that is
# not the tree entry's is an inconsistent answer (exit 3).
fake_repo acme/m12c-caller '[]'
printf 'name: Caller\non: [pull_request]\njobs:\n  review:\n    uses: topcoder1/ci-workflows/.github/workflows/claude-review.yml@main\n' > "$T/gh/acme/m12c-caller/workflows/caller.yml"
jq -n '{sha: "t", truncated: false, tree: [{path: "caller.yml", mode: "100644", type: "blob", sha: "1111111111111111111111111111111111111111"}]}' > "$T/gh/acme/m12c-caller/tree.json"
run_validator acme/m12c-caller
if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer the blob the tree lists" && has "$T/v.err" "workflows/caller.yml?ref=" && ! has "$T/v.out" "does not run the fleet"; then
  pass "m12c: the only caller with a mismatched sha is exit 3, not 'no workflow calls'"
else
  fail "m12c: a mismatched caller must exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi
fake_repo acme/m12c-producer "$(rules_json test)" ci.yml
jq -n '{sha: "t", truncated: false, tree: [{path: "ci.yml", mode: "100644", type: "blob", sha: "2222222222222222222222222222222222222222"}]}' > "$T/gh/acme/m12c-producer/tree.json"
run_validator acme/m12c-producer
if [[ $VRC -eq 3 ]] && ! has "$T/v.out" "✗"; then
  pass "m12c: the only producer with a mismatched sha is exit 3, not a missing-producer finding"
else
  fail "m12c: a mismatched producer must exit 3 (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m12d. lim returns as soon as its child exits (20 calls took 3 s at a042340:
# a 0.1 s poll each). Timed with 3x margin each way: about 0.4 s now.
awk '/^lim\(\) \{/ { f = 1 } f { print } /^}$/ { if (f) exit }' "$VALIDATOR" > "$T/lim.sh"
python3 - "$T/lim.sh" > "$T/lim.time" <<'PY'
import subprocess, sys, time
t = time.perf_counter()
subprocess.run(["bash", "-c", "source \"$1\"; unset AUDIT_DEADLINE; for i in $(seq 1 20); do lim true; done", "x", sys.argv[1]], check=True, stdin=subprocess.DEVNULL)
print(int((time.perf_counter() - t) * 1000))
PY
ms=$(cat "$T/lim.time")
if [[ $ms -lt 1500 ]]; then
  pass "m12d: 20 wrapped calls of a child that exits at once took ${ms} ms (under 1500)"
else
  fail "m12d: the wrapper must return promptly, 20 calls took ${ms} ms"
fi

# m12e. One escape rule: Cc (C0, DEL, C1), Cf (bidi controls among them), Zl
# and Zp print as \uXXXX, in stdout and in --out.
fake_repo acme/m12e-esc "$(rules_ids 'a\u007fb:' 'b\u0085:' 'c\u009b:' 'd\u2028:' 'e\u2066:' 'f\u202e:' 'g\u200b:')" ci.yml
rm -f "$T/m12e.md"
PATH="$T/bin:$PATH" GH_FAKE="$T/gh" bash "$FLEET" --repos "acme/m12e-esc" --out "$T/m12e.md" > "$T/m12e.out" 2> "$T/m12e.err" < /dev/null || true
run_validator acme/m12e-esc
rawbad=$(python3 - "$T/v.out" "$T/m12e.md" <<'PY'
import sys, unicodedata
bad = 0
for path in sys.argv[1:]:
    text = open(path, encoding="utf-8").read()
    bad += sum(1 for ch in text if unicodedata.category(ch) in ("Cf", "Zl", "Zp") or (unicodedata.category(ch) == "Cc" and ch not in "\n"))
print(bad)
PY
)
if [[ $rawbad -eq 0 ]] && has "$T/v.out" '"a\u007fb"' && has "$T/v.out" '"b\u0085"' && has "$T/v.out" '"c\u009b"' && has "$T/v.out" '"d\u2028"' &&
  has "$T/v.out" '"e\u2066"' && has "$T/v.out" '"f\u202e"' && has "$T/v.out" '"g\u200b"' && has "$T/m12e.md" '"f\u202e"'; then
  pass "m12e: DEL, C1, line separator, format and bidi characters print as \\uXXXX in stdout and --out"
else
  fail "m12e: control, format and separator characters must print escaped (raw: $rawbad)"
  show "$T/v.out"
fi

# m12f. The risk file's answer is read as the gate's readRules reads it:
# it needs `encoding: base64` and a string `content`, and no more (no `type`
# check), so a symlink or directory answer without content is exit 3, and one
# that does carry base64 content is read as the gate reads it.
for shape in 'symlink:{"type":"symlink","name":"risk-paths.yml","target":"x.yml","size":9}' \
  'dir:[{"name":"risk-paths.yml","type":"file"}]'; do
  name="${shape%%:*}"
  fake_repo "acme/m12f-$name" "$(rules_ids test:)" ci.yml
  answer "acme/m12f-$name" risk-paths.yml "${shape#*:}"
  run_validator "acme/m12f-$name"
  if [[ $VRC -eq 3 ]] && has "$T/v.err" "did not answer base64 file content"; then
    pass "m12f: a risk file answered as $name, with no content, is exit 3 (as the gate throws)"
  else
    fail "m12f: a $name answer should be exit 3 (got $VRC)"
    show "$T/v.out" "$T/v.err"
  fi
done
fake_repo acme/m12f-linkcontent "$(rules_ids test:)" ci.yml
answer acme/m12f-linkcontent risk-paths.yml "$(jq -n --arg c "$(printf 'review_gate: enforce\n' | base64)" '{type: "symlink", name: "risk-paths.yml", encoding: "base64", size: 21, content: $c}')"
run_validator acme/m12f-linkcontent
if [[ $VRC -eq 6 ]]; then
  pass "m12f: an answer of another type that carries base64 content is read as the gate reads it (enforce, exit 6)"
else
  fail "m12f: content under another type should be read as the gate does (got $VRC)"
  show "$T/v.out" "$T/v.err"
fi

# m12g. A replacement digest keeps the mode --out has, or the one a plain > gives.
mkdir -p "$T/d12"
rm -f "$T/d12/"*
printf 'old\n' > "$T/d12/keep.md"
chmod 600 "$T/d12/keep.md"
PATH="$T/stub9:$PATH" STUB_LOG="$T/stub9.log" bash "$FLEET" --repos "acme/ok-1" --out "$T/d12/keep.md" > /dev/null 2> /dev/null < /dev/null || true
modeof() { perl -e 'printf "%o", (stat shift)[2] & 07777' "$1"; }
if [[ $(modeof "$T/d12/keep.md") == 600 ]]; then
  pass "m12g: an existing 0600 --out stays 0600"
else
  fail "m12g: an existing 0600 --out should stay 0600 (is $(modeof "$T/d12/keep.md"))"
fi
for um in 077 022; do
  rm -f "$T/d12/new-$um.md"
  (umask "$um"; PATH="$T/stub9:$PATH" STUB_LOG="$T/stub9.log" bash "$FLEET" --repos "acme/ok-1" --out "$T/d12/new-$um.md" > /dev/null 2> /dev/null < /dev/null) || true
  want=600; [[ $um == 022 ]] && want=644
  if [[ $(modeof "$T/d12/new-$um.md") == "$want" ]]; then
    pass "m12g: a new --out under umask $um is $want"
  else
    fail "m12g: a new --out under umask $um should be $want (is $(modeof "$T/d12/new-$um.md"))"
  fi
done

# m12h. Nothing sized by an API answer goes in the environment: 20,000 distinct
# other apps' ids make a note over 131072 bytes, which is judged (exit 6).
fake_repo acme/m12h-apps '[]' ci.yml gate-caller.yml
jq -n '[{type: "required_status_checks", parameters: {required_status_checks:
    ([{context: "test"}, {context: "review-gate", integration_id: 15368}]
     + [range(10000; 30000) | {context: "review-gate", integration_id: .}])},
   ruleset_source_type: "Repository", ruleset_source: "o/r", ruleset_id: 1}]' > "$T/gh/acme/m12h-apps/rules.json"
risk acme/m12h-apps "review_gate: enforce"
: > "$T/limlog"
VRC=0
LIMLOG="$T/limlog" PATH="$T/limshim:$T/bin:$PATH" GH_FAKE="$T/gh" bash "$VALIDATOR" acme/m12h-apps > "$T/v.out" 2> "$T/v.err" < /dev/null || VRC=$?
if [[ $VRC -eq 6 && ! -s "$T/limlog" ]] && has "$T/v.out" "also required pinned to another app"; then
  pass "m12h: 20,000 other apps' ids are judged (exit 6), none reaching an environment string over 131072 bytes"
else
  fail "m12h: a huge list of app ids must be judged, not crash (got $VRC)"
  show "$T/limlog"
  head -c 600 "$T/v.err"
fi

echo
if [[ $failed -ne 0 ]]; then
  echo "FAILED"
  exit 1
fi
echo "all audit exit-code cases pass"
