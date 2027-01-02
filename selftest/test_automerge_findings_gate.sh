#!/usr/bin/env bash
# Behavioral test for the quiet-period + unaddressed-findings gate in
# claude-author-automerge.yml.
#
# Incident context: review bots post findings continuously and nothing holds
# the door between the last review and the merge — four PRs merged 3m18s to
# 16m17s after a finding posted, with no commit in response (four fleet
# pull requests; two of them carried P1s). The gate holds the ARM (not
# the merge) until the conversation has been quiet for findings_quiet_minutes,
# then runs the unaddressed-findings detector; findings decline the arm and
# disarm any stale arm, never touching the manual merge button.
#
# Cases:
#   S1. structural: error-revoke counts steps.quiet_findings.outcome == 'failure'
#   S2. structural: Enable auto-merge requires quiet_findings.outputs.clear == '1'
#   S3. structural: extracted run block is ${{ }}-interpolation-free
#   S4. structural: all three anchor reads paginate
#   B1. findings_quiet_minutes=0 ⇒ clear=1 reason=disabled, ZERO gh calls
#   B2. quiet satisfied + detector clean ⇒ clear=1 reason=quiet+clean
#   B3. quiet satisfied + detector findings ⇒ clear=0 reason=findings,
#       --disable-auto called, sticky comment posted
#   B3c. findings + an auto-merge state that does not read OFF after the disarm
#       (unreadable, or still ON) ⇒ nonzero exit, so the error revoke retries
#   B4. detector invocation error (rc=2) ⇒ nonzero exit (fail closed)
#   B5. young activity ⇒ sleeps the remaining window, then proceeds
#   B6. no anchor resolvable (empty commits+comments) ⇒ nonzero exit
#   B7. our own marker comment does NOT reset the clock (no sleep)
#   B8. chronic chatter ⇒ quiet-cap: clear=0 reason=quiet-cap + disarm
#   B8b. quiet-cap + an auto-merge state that does not read OFF after the
#       disarm ⇒ nonzero exit, as B3c
#   B9. anchor read fails 3x ⇒ nonzero exit (fail closed)
#   V1. vendored detector, --fixture: late bot P1 comment ⇒ rc=1
#   V2. vendored detector, --fixture: clean PR ⇒ rc=0
#   V3. vendored detector: backticked, line-less `regression:` path ⇒ rc=1
#       (a fleet pull request — this gate armed over it)
#   V4. vendored detector: "regression:" in prose ⇒ rc=0 (over-correction guard)
#   V5. vendored detector: root-level extensionless `Dockerfile:12` ⇒ rc=1
#       (the shape the OLD marker caught — the fix must not trade one for the
#       other)
#   V6. vendored detector: every markdown prefix in label position ⇒ rc=1
#       (bullet, `1.`, `1)`, `###`, `>`, nested and combined; the four the
#       V3-V5 anchor dropped)
#   V7. vendored detector: negated prose and empty buckets ⇒ rc=0, bare and
#       behind those same prefixes (the anchor's whole job)
#   V8. neither the normalizer nor the marker backtracks catastrophically —
#       400-char runs of `>` `#` `*` `-` `|` `_` `` ` `` `1.` must not abort
#       the regex engine (an abort is an error until a newer commit; before V34
#       it read as CLEAN and ARMED auto-merge)
#   V9. SUPERSET INVARIANT, differential: every shape the ORIGINAL marker
#       matched must still match, over the cross product of block prefix ×
#       marker spelling × path wrapping × with/without `:LINE` (2688 shapes).
#       V9b: negations and empty buckets still rejected across the same matrix
#  V10. the P-label clause and the marker share ONE definition of "label
#       prefix" — a `[P2]` under a heading / in a list / quote / checkbox /
#       table row overrides a CLEAN phrase, disclaimers still do not
#  V11. the wrappers and prefixes round 3 lost outright, end-to-end: bold,
#       backtick-in-bold, markdown link, quoted, parenthesized paths; checkbox
#       and table-row items; colon-outside-bold and code-span marker spellings
#  V14. follow-up hint: a LATER PR cross-referencing this one is printed, and
#       rc STAYS 1 (advisory, never clears the gate)
#  V15. follow-up hint: a fixture with no timeline.json still reports the
#       finding (the timeline read is a hint, never a dependency)
#  V16. vendored detector: a cross-repo cross-reference is printed OWNER/REPO#N,
#       never as a bare #N that points at an unrelated local PR
#  V17. vendored detector: a same-repo cross-reference stays terse #N even when
#       the event carries repository.full_name (over-correction guard)
#  V18. vendored detector: a cross-repo xref whose event omits the repository
#       object recovers the slug from html_url
#  V19. vendored detector: slug comparison is case-insensitive, so `Owner/Repo`
#       against owner/repo stays terse (second over-correction guard)
#  V20. vendored detector: the gate's own notice, newer than the fix commit and
#       quoting findings older than it, is not a finding (the 2026-12-11 incident);
#       its marker is this version's `<!-- claude-author-automerge:<name>:v2 -->`
#  V21. vendored detector: every marker this workflow writes, opening a
#       github-actions[bot] comment, is left out; the same text with the
#       marker further down is still flagged (positive control)
#  V22. structural: every notice step writes its marker as the comment's
#       first line, the one place the detector looks for it
#  V23. vendored detector: a real finding beside the notice still flags, and
#       the report names it rather than the notice (negative control)
#  V24. vendored detector: another bot opening with the marker, an unlisted
#       marker name, a lookalike opener, or a review lane's comment that
#       opens with the marker (it ends in the lane's `<sub>` footer) leaves
#       out nothing
#  V25. structural: the two lanes that post the model's text FIRST (Claude
#       Review's summary, Claude Adversarial Review's verdict) append a
#       `<sub>` footer LAST, and no gate notice writes a `<sub>` line: the
#       footer is what V24's review-lane case relies on
#  V26. the four notice steps update only their OWN notice: the sticky
#       lookup must not pick a review that quotes the marker, or the gate
#       overwrites it and the detector then leaves its finding out; it finds
#       the notice by the detector's own test, CRLF line ends included, and
#       never takes over a notice an older version wrote (no `:v2`)
#  V27. a notice an OLDER version of this workflow wrote (its marker has no
#       `:v2`) still counts: that version's loose lookup could PATCH a review
#       into exactly that shape, and the stored body cannot say which it was;
#       this workflow writes no marker without `:v2`
#
# Run from the repo root:
#   bash selftest/test_automerge_findings_gate.sh
set -euo pipefail

WF=.github/workflows/claude-author-automerge.yml
CHECKER=.github/scripts/unaddressed-findings.sh
failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# ---------------------------------------------------------------------------
# S1-S2. Structural pins.
# ---------------------------------------------------------------------------
if grep -q "steps.quiet_findings.outcome == 'failure'" "$WF"; then
  echo "✓ S1 error-revoke counts a failed quiet/findings read as a gate error"
else
  echo "✗ S1 error-revoke does not include steps.quiet_findings.outcome == 'failure' — a crashed gate leaves a stale arm alive"
  failed=1
fi
if grep -q "steps.quiet_findings.outputs.clear == '1'" <<<"$(awk '/^      - name: Enable auto-merge$/,/^        env:/' "$WF")"; then
  echo "✓ S2 Enable auto-merge requires quiet_findings clear=1"
else
  echo "✗ S2 Enable auto-merge does not require steps.quiet_findings.outputs.clear == '1' — the gate is decorative"
  failed=1
fi

# ---------------------------------------------------------------------------
# Extract the gate's run block — the shipped bash, not a mirrored copy.
# ---------------------------------------------------------------------------
awk '
  /^      - name: Quiet period \+ unaddressed findings$/ { in_step=1 }
  in_step && /^        run: \|/ { in_run=1; next }
  in_run {
    if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print }
    else { exit }
  }
' "$WF" > "$T/qf.sh"

if ! grep -q 'QUIET_MINUTES' "$T/qf.sh" || ! grep -q 'GITHUB_OUTPUT' "$T/qf.sh"; then
  echo "✗ could not extract the quiet/findings run block from $WF"
  exit 1
fi
echo "✓ extracted quiet/findings step ($(wc -l < "$T/qf.sh" | tr -d ' ') lines)"

# S3. Interpolation-free (extraction-safe AND injection-safe).
if grep -q '${{' "$T/qf.sh"; then
  echo "✗ S3 run block contains \${{ }} interpolation — untestable standalone and an injection risk; use env vars"
  failed=1
else
  echo "✓ S3 run block is interpolation-free (env vars only)"
fi

# S4. All FOUR anchor reads paginate. The timeline read is the review-trigger
# anchor (a fleet pull request, 2026-08-14); its behaviour is pinned in test_automerge_quiet_anchor.sh,
# but it belongs in this loop because the loop's claim is "every anchor read
# paginates" — a list that enumerates three of four silently stops being that.
for ep in 'pulls/${PR}/commits?per_page=100' 'pulls/${PR}/comments?per_page=100' \
          'issues/${PR}/comments?per_page=100' 'issues/${PR}/timeline?per_page=100'; do
  if grep -q -- '--paginate' <<<"$(grep -F "$ep" "$T/qf.sh")"; then
    echo "✓ S4 anchor read paginates: $ep"
  else
    echo "✗ S4 anchor read does not paginate: $ep — activity past page 1 resets no clock"
    failed=1
  fi
done

# ---------------------------------------------------------------------------
# Stub environment. Fake gh / date / sleep on PATH; per-case fixtures.
#
# Fake clock: NOW lives in $T_NOW; `date -u +%s` reads it, `sleep N`
# advances it by N (and logs the call). `date -u -d <ts> +%s` maps the
# fixture timestamps:
#   OLD    2026-01-01T00:00:00Z -> 1000000   (age >= quiet at start)
#   YOUNG  2026-01-01T02:00:00Z -> 1006800   (age 200s at start NOW=1007000)
#   CHATTY 2026-01-01T09:09:09Z -> NOW-100   (always 100s ago: livelock)
# ---------------------------------------------------------------------------
mkdir -p "$T/bin"

cat > "$T/bin/date" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-u" ] && [ "$2" = "+%s" ]; then cat "$T_NOW"; exit 0; fi
if [ "$1" = "-u" ] && [ "$2" = "-d" ]; then
  case "$3" in
    2026-01-01T00:00:00Z) echo 1000000 ;;
    2026-01-01T01:00:00Z) echo 1003000 ;;
    2026-01-01T02:00:00Z) echo 1006800 ;;
    2026-01-01T09:09:09Z) echo $(( $(cat "$T_NOW") - 100 )) ;;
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

# gh stub: dispatches on the call shape; logs every call. Steered by files
# in $T_DIR: commits.json / inline.json / issue.json fixtures, checker_rc
# (detector exit code), fail_commits (make the commits read fail), arm_state
# (what `gh pr view` answers about auto-merge: OFF, ON, or UNREADABLE for a
# read that fails, which leaves gh's stdout empty).
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$T_DIR/gh.log"
case "$*" in
  "api repos/o/r/contents/.github/workflows/claude-author-automerge.yml?ref=main")
    cat "$T_DIR/base-blob"; exit $? ;;
  "api repos/o/r/contents/.github/workflows/claude-author-automerge.yml?ref=abcdef")
    cat "$T_DIR/head-blob"; exit $? ;;
  "label create automerge:blocked-recheck "*) exit 1 ;; # already present
  "api -X POST repos/o/r/issues/1/labels -f labels[]=automerge:blocked-recheck")
    [ ! -f "$T_DIR/post-failed" ] || exit 1
    cat "$T_DIR/post-result"; exit $? ;;
  "api repos/o/r/pulls/1")
    cat "$T_DIR/live.json"; exit $? ;;
  *pulls/*/commits*)
    [ -f "$T_DIR/fail_commits" ] && exit 1
    cat "$T_DIR/commits.json"; exit 0 ;;
  *pulls/*/comments*)
    cat "$T_DIR/inline.json"; exit 0 ;;
  *issues/*/timeline*)
    # The review-trigger anchor. Empty here on purpose: the
    # cases in THIS file are about the quiet/findings decision, and an empty
    # timeline is the pre-fix anchor set exactly. Its own behaviour — a recent
    # ready_for_review must anchor, an old one must not, unrelated events must
    # not, an unreadable read must fail closed — is pinned in
    # selftest/test_automerge_quiet_anchor.sh.
    echo '[]'; exit 0 ;;
  *contents/.github/scripts/unaddressed-findings.sh*)
    printf '{"type":"file","encoding":"base64","size":%s,"content":"%s"}' "$(wc -c < "$T_DIR/checker_stub.sh" | tr -d ' ')" "$(base64 < "$T_DIR/checker_stub.sh" | tr -d '\n')"; exit 0 ;;
  *issues/*/comments*--jq*)
    # sticky-comment lookup: report no existing comment
    exit 0 ;;
  *issues/*/comments*)
    cat "$T_DIR/issue.json"; exit 0 ;;
  "pr merge --disable-auto"*)
    echo "disable-auto" >> "$T_DIR/calls.log"; exit 0 ;;
  "pr view"*)
    if [ "$(cat "$T_DIR/arm_state")" = UNREADABLE ]; then echo "HTTP 502" >&2; exit 1; fi
    cat "$T_DIR/arm_state"; exit 0 ;;
  "pr comment"*)
    echo "comment-posted" >> "$T_DIR/calls.log"; exit 0 ;;
  "api -X PATCH"*)
    echo "comment-patched" >> "$T_DIR/calls.log"; exit 0 ;;
  *)
    echo "gh-stub: unmatched: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/date" "$T/bin/sleep" "$T/bin/gh"

OLD_COMMITS='[{"parents":[{"sha":"x"}],"commit":{"committer":{"date":"2026-01-01T00:00:00Z"}}}]'
YOUNG_INLINE='[{"created_at":"2026-01-01T02:00:00Z","user":{"login":"github-actions[bot]"},"body":"[P2] something"}]'

# new_case — fresh fixture dir with empty defaults; cases overwrite fixtures
# BEFORE exec_gate. exec_gate <minutes> — run the extracted block once.
new_case() {
  CASE=$(mktemp -d "$T/case.XXXXXX")
  cat > "$CASE/checker_stub.sh" <<'EOF'
#!/usr/bin/env bash
echo "stub findings report line"
exit "$(cat "$T_DIR/checker_rc")"
EOF
  echo 1007000 > "$CASE/now"
  : > "$CASE/gh.log"; : > "$CASE/sleep.log"; : > "$CASE/calls.log"; : > "$CASE/output"
  echo '[]' > "$CASE/commits.json"
  echo '[]' > "$CASE/inline.json"
  echo '[]' > "$CASE/issue.json"
  echo 0 > "$CASE/checker_rc"
  echo OFF > "$CASE/arm_state"
}
exec_gate() {
  set +e
  # PR_CREATED_AT pinned empty: the c5 anchor belongs to
  # test_automerge_quiet_anchor.sh; an ambient value exported in a
  # developer's shell would otherwise activate it here and fail the
  # zero-sleep cases nondeterministically.
  PATH="$T/bin:$PATH" T_DIR="$CASE" T_NOW="$CASE/now" \
    GITHUB_OUTPUT="$CASE/output" GITHUB_REPOSITORY="o/r" \
    PR=1 PR_URL="https://example.invalid/pr/1" QUIET_MINUTES="$1" \
    PR_CREATED_AT="" RECHECK_HEARTBEAT="${2:-}" EVENT_UPDATED_AT="${3:-}" \
    GITHUB_RUN_ATTEMPT="${4:-1}" HEAD_SHA="abcdef" \
    bash "${QF_SH:-$T/qf.sh}" > "$CASE/stdout" 2>&1
  RC=$?
  set -e
}

# B1. Gate disabled: minutes=0 ⇒ clear=1 reason=disabled, ZERO gh calls.
new_case
exec_gate 0
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && grep -q '^reason=disabled$' "$CASE/output" \
   && [ ! -s "$CASE/gh.log" ]; then
  echo "✓ B1 minutes=0 disables the gate without touching the API"
else
  echo "✗ B1 minutes=0: rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] gh-calls=$(wc -l < "$CASE/gh.log" | tr -d ' ')"
  failed=1
fi

# B2. Quiet + clean ⇒ clear=1.
new_case
printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
exec_gate 20
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && grep -q '^reason=quiet+clean$' "$CASE/output"; then
  echo "✓ B2 quiet + clean detector arms (clear=1)"
else
  echo "✗ B2: rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] stdout: $(tail -3 "$CASE/stdout" | tr '\n' ' ')"
  failed=1
fi

# B3. Quiet + findings ⇒ clear=0, disarm, sticky comment.
new_case
printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
echo 1 > "$CASE/checker_rc"
exec_gate 20
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=findings$' "$CASE/output" \
   && grep -q 'disable-auto' "$CASE/calls.log" && grep -q 'comment-posted' "$CASE/calls.log"; then
  echo "✓ B3 findings decline the arm, disarm stale arms, and post the sticky comment"
else
  echo "✗ B3: rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] calls=[$(tr '\n' ' ' < "$CASE/calls.log")] stdout: $(tail -3 "$CASE/stdout" | tr '\n' ' ')"
  failed=1
fi

# B3b. Quiet + a LARGE findings report ⇒ the same clear=0 and sticky comment.
#      The comment quotes the report's first 40 lines. `printf '%s\n'
#      "$report" | head -40` under pipefail + errexit lost a race once the
#      report took more than one write(): head exits after 40 lines, printf's
#      next write takes EPIPE, and the step ABORTED before the comment posted —
#      a race first seen in the fleet's private Claude configuration
#      repository. A ~340 KB report makes it
#      deterministic (measurements in test_regression_convention_bullet_cap.sh);
#      the control rebuilds the step with the old pipe and must abort, or the
#      fixture no longer exercises the race.
big_report_case() {  # big_report_case <step script>
  new_case
  printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
  echo 1 > "$CASE/checker_rc"
  cat > "$CASE/checker_stub.sh" <<'EOF'
#!/usr/bin/env bash
awk 'BEGIN { for (i = 1; i <= 4000; i++) print "finding " i ": a report line the detector printed for one unaddressed review comment" }'
exit "$(cat "$T_DIR/checker_rc")"
EOF
  rm -f /tmp/automerge-findings.md
  QF_SH="$1" exec_gate 20
}
big_report_case "$T/qf.sh"
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q 'comment-posted' "$CASE/calls.log" \
   && [ "$(grep -c '^finding ' /tmp/automerge-findings.md 2>/dev/null)" = 40 ]; then
  echo "✓ B3b a ~340 KB findings report still posts the sticky comment, quoting its first 40 lines"
else
  echo "✗ B3b: rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] calls=[$(tr '\n' ' ' < "$CASE/calls.log")] stdout: $(tail -3 "$CASE/stdout" | tr '\n' ' ' | head -c 300)"
  failed=1
fi
# shellcheck disable=SC2016  # the step's own text, matched literally
if SHIPPED='head -40 <<<"$report"' PIPED='printf '"'%s\n'"' "$report" | head -40' awk '
     (i = index($0, ENVIRON["SHIPPED"])) > 0 {
       $0 = substr($0, 1, i - 1) ENVIRON["PIPED"] substr($0, i + length(ENVIRON["SHIPPED"]))
       n++
     }
     { print }
     END { exit n != 1 }
   ' "$T/qf.sh" > "$T/qf_pipe.sh"; then
  big_report_case "$T/qf_pipe.sh"
  if [ "$RC" -ne 0 ] && ! grep -q 'comment-posted' "$CASE/calls.log"; then
    echo "✓ B3b CONTROL: the old printf | head -40 form aborts the step before the comment posts (rc=$RC)"
  else
    echo "✗ B3b CONTROL no longer reproduces the race (rc=$RC) — grow the fixture"
    failed=1
  fi
else
  echo "✗ B3b CONTROL could not be built: the step no longer has exactly one \`head -40 <<<\"\$report\"\`"
  failed=1
fi

# B3c. The findings revoke counts only a read of OFF. Its one --disable-auto is
#      best-effort, so an arm state that cannot be read (or still reads ON) may
#      be a standing arm, and only a failed step makes the error revoke (S1)
#      try again. It used to fail on ON alone: an unreadable state passed with
#      reason=findings, and the arm could merge the PR over those findings.
for arm_state in UNREADABLE ON; do
  new_case
  printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
  echo 1 > "$CASE/checker_rc"
  echo "$arm_state" > "$CASE/arm_state"
  exec_gate 20
  if [ "$RC" -ne 0 ] && grep -q 'disable-auto' "$CASE/calls.log" && [ ! -s "$CASE/output" ] \
     && grep -q 'after findings revoke' "$CASE/stdout"; then
    echo "✓ B3c findings + arm state $arm_state after the disarm fails the step (error-revoke retries)"
  else
    echo "✗ B3c findings + arm state $arm_state: rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] — a standing arm may survive the findings"
    failed=1
  fi
done

# B4. Detector invocation error (rc=2) ⇒ nonzero exit (fail closed).
new_case
printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
echo 2 > "$CASE/checker_rc"
exec_gate 20
if [ "$RC" -ne 0 ]; then
  echo "✓ B4 detector error fails the step (fail closed; error-revoke disarms)"
else
  echo "✗ B4 detector rc=2 produced step rc=0 — an unreadable detector must never arm"
  failed=1
fi

# B5. Young activity ⇒ sleeps the remaining window, then proceeds.
new_case
printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
printf '%s' "$YOUNG_INLINE" > "$CASE/inline.json"
exec_gate 20
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && grep -q '^1000$' "$CASE/sleep.log"; then
  echo "✓ B5 young inline comment: slept the 1000s remainder, then armed"
else
  echo "✗ B5: rc=$RC sleeps=[$(tr '\n' ' ' < "$CASE/sleep.log")] output=[$(tr '\n' ' ' < "$CASE/output")]"
  failed=1
fi

# The worker defers only a live, unarmed PR. Check both the marker and
# the verdict: the arm step can never run on the deferred result.
grep -A1 '^      - name: Quiet gate deferred for recheck$' "$WF" |
  grep -F "if: steps.quiet_findings.outputs.reason == 'deferred'" >/dev/null
live='{"state":"open","base":{"ref":"main"},"draft":false,"head":{"repo":{"full_name":"o/r"},"sha":"abcdef"},"auto_merge":null}'
for variant in healthy stale future invalid unknown armed moved old recovery failing older-caller caller-unavailable caller-cut base-cut empty-files retargeted label-absent label-failed; do
  new_case
  printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
  printf '%s' "$YOUNG_INLINE" > "$CASE/inline.json"
  printf '%s' "$live" > "$CASE/live.json"
  echo '{"type":"file","size":3,"encoding":"base64","content":"YWJj"}' > "$CASE/base-blob"
  cp "$CASE/base-blob" "$CASE/head-blob"
  echo '[{"name":"risk:standard"},{"name":"automerge:blocked-recheck"}]' > "$CASE/post-result"
  beat=1006900
  event=2026-01-01T02:00:00Z
  attempt=1
  case "$variant" in
    label-absent) echo '[{"name":"risk:standard"}]' > "$CASE/post-result" ;;
    label-failed) touch "$CASE/post-failed" ;;
    older-caller) sed 's/YWJj/ZGVm/' "$CASE/base-blob" > "$CASE/head-blob" ;;
    caller-cut) sed 's/"size":3/"size":4/' "$CASE/base-blob" > "$CASE/head-blob" ;;
    base-cut) sed 's/"size":3/"size":4/' "$CASE/head-blob" > "$CASE/base-blob" ;;
    empty-files)
      echo '{"type":"file","size":0,"encoding":"base64","content":""}' > "$CASE/base-blob"
      cp "$CASE/base-blob" "$CASE/head-blob" ;;
    caller-unavailable) rm "$CASE/head-blob" ;;
    retargeted) echo "${live/main/other}" > "$CASE/live.json" ;;
    stale) beat=1006099 ;;
    future) beat=1007001 ;;
    invalid) beat=oops ;;
    unknown) echo '{}' > "$CASE/live.json" ;;
    armed) echo "${live/null/true}" > "$CASE/live.json" ;;
    moved) echo "${live/abcdef/abcdef2}" > "$CASE/live.json" ;;
    old) attempt=3; event=2026-01-01T01:00:00Z ;;
    recovery) attempt=4; event=2026-01-01T00:00:00Z ;;
    failing) touch "$CASE/fail_commits" ;;
  esac
  exec_gate 20 "$beat" "$event" "$attempt"
  case "$variant" in
    healthy)
      [ "$RC" -eq 0 ] && [ ! -s "$CASE/sleep.log" ] &&
        grep -qx 'clear=0' "$CASE/output" && grep -qx 'reason=deferred' "$CASE/output" &&
        grep -qF 'labels[]=automerge:blocked-recheck' "$CASE/gh.log" &&
        ! grep -q 'unaddressed-findings.sh' "$CASE/gh.log" || failed=1 ;;
    old)
      [ "$RC" -eq 0 ] && grep -qx 'reason=quiet-cap' "$CASE/output" &&
        grep -qx 'disable-auto' "$CASE/calls.log" || failed=1 ;;
    failing) [ "$RC" -ne 0 ] || failed=1 ;;
    *)
      [ "$RC" -eq 0 ] && grep -qx '1000' "$CASE/sleep.log" &&
        grep -qx 'reason=quiet+clean' "$CASE/output" || failed=1 ;;
  esac
  case "$variant" in
    healthy|label-absent|label-failed) ;;
    *) if grep -qF 'labels[]=automerge:blocked-recheck' "$CASE/gh.log"; then failed=1; fi ;;
  esac
  echo "B5 worker $variant: rc=$RC $(tr '\n' ' ' < "$CASE/output")"
done
new_case
printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
echo 1 > "$CASE/checker_rc"
exec_gate 20 1006900 2026-01-01T02:00:00Z 2
[ "$RC" -eq 0 ] && grep -qx 'reason=findings' "$CASE/output" &&
  grep -qx 'disable-auto' "$CASE/calls.log" || failed=1

# B6. No anchor resolvable ⇒ nonzero exit (an absence is not a timestamp).
new_case
exec_gate 20
if [ "$RC" -ne 0 ]; then
  echo "✓ B6 empty commits+comments fail closed (no anchor, no arm)"
else
  echo "✗ B6 empty fixtures produced rc=0 — a PR with no readable activity must not arm"
  failed=1
fi

# B7. Our own marker comment does NOT reset the clock.
new_case
printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
printf '%s' '[{"created_at":"2026-01-01T02:00:00Z","user":{"login":"github-actions[bot]"},"body":"<!-- claude-author-automerge:findings-gate -->\nAuto-merge withheld"}]' > "$CASE/issue.json"
exec_gate 20
if [ "$RC" -eq 0 ] && grep -q '^clear=1$' "$CASE/output" && [ ! -s "$CASE/sleep.log" ]; then
  echo "✓ B7 the gate's own sticky comment does not reset its clock"
else
  echo "✗ B7: rc=$RC sleeps=[$(tr '\n' ' ' < "$CASE/sleep.log")] output=[$(tr '\n' ' ' < "$CASE/output")] — the gate holds itself shut"
  failed=1
fi

# B8. Chronic chatter ⇒ quiet-cap: clear=0 reason=quiet-cap + disarm.
new_case
printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
printf '%s' '[{"created_at":"2026-01-01T09:09:09Z","user":{"login":"somebot[bot]"},"body":"chatter"}]' > "$CASE/issue.json"
exec_gate 20
if [ "$RC" -eq 0 ] && grep -q '^clear=0$' "$CASE/output" && grep -q '^reason=quiet-cap$' "$CASE/output" \
   && grep -q 'disable-auto' "$CASE/calls.log"; then
  echo "✓ B8 chronic chatter hits the cap: declined + disarmed, not livelocked"
else
  echo "✗ B8: rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] calls=[$(tr '\n' ' ' < "$CASE/calls.log")]"
  failed=1
fi

# B8b. The quiet-cap revoke counts only a read of OFF too (see B3c).
for arm_state in UNREADABLE ON; do
  new_case
  printf '%s' "$OLD_COMMITS" > "$CASE/commits.json"
  printf '%s' '[{"created_at":"2026-01-01T09:09:09Z","user":{"login":"somebot[bot]"},"body":"chatter"}]' > "$CASE/issue.json"
  echo "$arm_state" > "$CASE/arm_state"
  exec_gate 20
  if [ "$RC" -ne 0 ] && grep -q 'disable-auto' "$CASE/calls.log" && [ ! -s "$CASE/output" ] \
     && grep -q 'after quiet-cap revoke' "$CASE/stdout"; then
    echo "✓ B8b quiet-cap + arm state $arm_state after the disarm fails the step (error-revoke retries)"
  else
    echo "✗ B8b quiet-cap + arm state $arm_state: rc=$RC output=[$(tr '\n' ' ' < "$CASE/output")] — a standing arm may survive the cap"
    failed=1
  fi
done

# B9. Anchor read fails 3x ⇒ nonzero exit (fail closed).
new_case
touch "$CASE/fail_commits"
exec_gate 20
if [ "$RC" -ne 0 ]; then
  echo "✓ B9 unreadable commits fail closed after retries"
else
  echo "✗ B9 commits read failing 3x produced rc=0 — blind arming"
  failed=1
fi

# ---------------------------------------------------------------------------
# V1-V2. Vendored detector twin, via its own --fixture seam.
# ---------------------------------------------------------------------------
FX="$T/fixture"
mkdir -p "$FX"
printf '%s' '{"merged_at": null, "last_commit": "2026-01-01T00:00:00Z"}' > "$FX/meta.json"
echo '[]' > "$FX/inline.json"
printf '%s' '[{"created_at":"2026-01-01T01:00:00Z","user":{"login":"github-actions[bot]"},"body":"- [P1] token validation bypassed — auth.py:41"}]' > "$FX/issue.json"
set +e
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1; v1=$?
echo '[]' > "$FX/issue.json"
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1; v2=$?
set -e
if [ "$v1" -eq 1 ]; then
  echo "✓ V1 vendored detector flags a late bot P1 (rc=1)"
else
  echo "✗ V1 vendored detector rc=$v1 on a late P1 — expected 1"
  failed=1
fi
if [ "$v2" -eq 0 ]; then
  echo "✓ V2 vendored detector passes a clean PR (rc=0)"
else
  echo "✗ V2 vendored detector rc=$v2 on a clean PR — expected 0"
  failed=1
fi

# ---------------------------------------------------------------------------
# V3-V4. `regression:` findings whose path carries no `:LINE`, or is backticked.
#
# A fleet pull request: claude[bot] posted, 3m41s after the last commit,
#   regression: `tests/ci/prod-model-health-author-scope.test.ts` — no test pins
#   the cron schedule value ...
# and the detector reported "no unaddressed findings". FINDING_RE's marker was
# `regression: \S+:[0-9]+`, which demands a line number the finding did not have
# and cannot skip the backtick the path is wrapped in. Nothing matched, so the
# comment was never examined — and this gate armed auto-merge on a PR carrying a
# live finding. A second instance (2026-08-13) merged the same way a week later.
#
# V4 is the over-correction guard, and it matters more than V3: this marker is
# the gate's sole admission test, so one that accepted any prose after
# `regression:` would decline every arm and get the whole gate switched off.
# Its NEGATED case ("No regression: package.json is unchanged") and its `n/a`
# case are both ones codex raised against the widening itself. CLEAN_RE knows
# only the plural "No regressions found", and the marker also sits in
# SEVERITY_RE, so each would have declined the arm on a clean review: the first
# without the label-position anchor, the second because `n/a` carries a slash
# that satisfies the path-shape test.
# ---------------------------------------------------------------------------
printf '%s' '[{"created_at":"2026-01-01T01:00:00Z","user":{"login":"claude[bot]"},"body":"regression: `tests/ci/prod-model-health-author-scope.test.ts` — no test pins the cron schedule value `7,22,37,52 * * * *`."}]' > "$FX/issue.json"
set +e
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1; v3=$?
printf '%s' '[{"created_at":"2026-01-01T01:00:00Z","user":{"login":"github-actions[bot]"},"body":"### Codex review\n\nregression: none\n\nregression: n/a\n\nNo regression: package.json is unchanged.\n\nThis introduced no regression: everything is covered."}]' > "$FX/issue.json"
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1; v4=$?
printf '%s' '[{"created_at":"2026-01-01T01:00:00Z","user":{"login":"github-actions[bot]"},"body":"### Codex review\n\nregression: Dockerfile:12 - the base image is stale"}]' > "$FX/issue.json"
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1; v5=$?
set -e
if [ "$v3" -eq 1 ]; then
  echo "✓ V3 vendored detector flags a backticked, line-less regression: path (rc=1)"
else
  echo "✗ V3 vendored detector rc=$v3 on the original finding's body — expected 1; the gate would arm over a live finding"
  failed=1
fi
if [ "$v4" -eq 0 ]; then
  echo "✓ V4 vendored detector ignores 'regression:' in prose (rc=0)"
else
  echo "✗ V4 vendored detector rc=$v4 on prose containing 'regression:' — expected 0; a marker that matches everything gates nothing"
  failed=1
fi
if [ "$v5" -eq 1 ]; then
  echo "✓ V5 vendored detector still flags a root-level extensionless file:line (rc=1)"
else
  echo "✗ V5 vendored detector rc=$v5 on 'regression: Dockerfile:12' — expected 1; the widening traded one blind spot for another"
  failed=1
fi

# ---------------------------------------------------------------------------
# V6-V8. Markdown list, heading and blockquote prefixes in LABEL POSITION.
#
# The V3-V5 fix widened the path shape and, to reject negated prose, anchored
# the marker to the start of its line. That anchor allowed only a `-`/`*`/`+`
# bullet and `**` bold — and silently dropped four prefixes the ORIGINAL
# unanchored marker matched, all of which real bot findings use: `1.` and `1)`
# numbered lists, `###` headings, and `>` blockquotes. A narrower version of the
# same blind spot, in the gate's sole admission test.
#
# V6 pins the shapes that must be admitted, V7 the prose that must not — the
# anchor's whole job, re-checked with the wider prefix alphabet, including the
# negations wearing those same prefixes ("> No regression:", "1. No
# regression:"). The mechanism is that block markers are not WORDS: every
# negation phrasing puts a word between line start and marker.
#
# V8 pins the loop SHAPE. `([[:space:]]*(>+|#{1,6}|...))*` — a repeated group
# whose body also repeats — is the classic `(a+)+`: a run of N markers has
# 2^(N-1) partitions and Oniguruma walks them all. With `>+`/`#{1,6}` in place,
# 20 `>` then `regression: none` aborts jq with "Regex failure:
# retry-limit-in-match over". Before V34 that abort emptied the finding list and
# the gate read CLEAN — it would have armed auto-merge on hostile input. Now the
# detector ends in an error until a newer commit. jq is driven directly here so
# that a failure names the pattern.
# ---------------------------------------------------------------------------
mk_issue() {  # $1 = body, $2 = login (default claude[bot])
  jq -n --arg b "$1" --arg u "${2:-claude[bot]}" \
    '[{created_at:"2026-01-01T01:00:00Z",user:{login:$u},body:$b}]' > "$FX/issue.json"
}
expect_rc() {  # $1 = expected rc, $2 = case name, $3 = body, $4 = login
  mk_issue "$3" "${4:-claude[bot]}"
  set +e
  bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1; local got=$?
  set -e
  if [ "$got" -eq "$1" ]; then
    echo "✓ $2"
  else
    echo "✗ $2 — rc=$got, expected $1"
    failed=1
  fi
}

# V6. MUST ACCEPT: every markdown prefix a bot may put in front of the marker.
expect_rc 1 "V6a  bare                     regression: src/foo.ts:12"        'regression: src/foo.ts:12'
expect_rc 1 "V6b  dash bullet              - regression: ..."               '- regression: src/foo.ts:12'
expect_rc 1 "V6c  star bullet + bold       * **regression:** ..."           '* **regression:** src/foo.ts:12'
expect_rc 1 "V6d  numbered list            1. regression: ..."              '1. regression: src/foo.ts:12'
expect_rc 1 "V6e  paren-numbered list      1) regression: ..."              '1) regression: src/foo.ts:12'
expect_rc 1 "V6f  heading                  ### regression: ..."             '### regression: src/foo.ts:12'
expect_rc 1 "V6g  blockquote               > regression: ..."               '> regression: src/foo.ts:12'
expect_rc 1 "V6h  nested blockquote        >> regression: ..."              '>> regression: src/foo.ts:12'
expect_rc 1 "V6i  spaced nested quote      > > regression: ..."             '> > regression: src/foo.ts:12'
expect_rc 1 "V6j  quote+number+bold        > 1. **regression:** ..."        '> 1. **regression:** src/foo.ts:12'
expect_rc 1 "V6k  indented bullet          '  - regression: ...'"           '  - regression: src/foo.ts:12'
expect_rc 1 "V6l  h1                       # regression: ..."               '# regression: src/foo.ts:12'
expect_rc 1 "V6m  h6                       ###### regression: ..."          '###### regression: src/foo.ts:12'
expect_rc 1 "V6n  prefix mid-body          header\n\n### regression: ..."   '**Second pass**

### regression: src/foo.ts:12'
expect_rc 1 "V6o  original backticked pathless" 'regression: `tests/ci/prod-model-health-author-scope.test.ts` — no test pins the cron value'
expect_rc 1 "V6p  root extensionless       regression: Dockerfile:12"       'regression: Dockerfile:12 - the base image is stale'
expect_rc 1 "V6q  root extensionless       regression: Makefile:8"          'regression: Makefile:8 - the target is no longer built'

# V7. MUST REJECT: negated prose and empty buckets, bare and behind the new
# prefixes. Bot login, since these ride the issue-comment path.
expect_rc 0 "V7a  negation                 No regression: package.json ..."  'No regression: package.json is unchanged' 'github-actions[bot]'
expect_rc 0 "V7b  negation                 Not a regression: main.go:267 ..." 'Not a regression: main.go:267 is covered' 'github-actions[bot]'
expect_rc 0 "V7c  mid-sentence negation    ...shows no regression: main.go:267" 'the diff shows no regression: main.go:267 is covered' 'github-actions[bot]'
expect_rc 0 "V7d  quoted negation          > No regression: ..."            '> No regression: package.json is unchanged' 'github-actions[bot]'
expect_rc 0 "V7e  numbered negation        1. No regression: ..."           '1. No regression: package.json is unchanged' 'github-actions[bot]'
expect_rc 0 "V7f  heading negation         ### Not a regression: ..."       '### Not a regression: main.go:267 is covered' 'github-actions[bot]'
expect_rc 0 "V7g  empty bucket             regression: none"                'regression: none' 'github-actions[bot]'
expect_rc 0 "V7h  empty bucket             regression: n/a"                 'regression: n/a' 'github-actions[bot]'
expect_rc 0 "V7i  empty bucket             regression: nothing to report"   'regression: nothing to report' 'github-actions[bot]'
expect_rc 0 "V7j  not a path               regression: 3.2 seconds slower"  'regression: 3.2 seconds slower' 'github-actions[bot]'
expect_rc 0 "V7k  time of day              regression: 12:30 elapsed"       'regression: 12:30 elapsed' 'github-actions[bot]'
expect_rc 0 "V7l  quoted empty bucket      > regression: none"              '> regression: none' 'github-actions[bot]'
expect_rc 0 "V7m  heading empty bucket     ### regression: n/a"             '### regression: n/a' 'github-actions[bot]'

# ---------------------------------------------------------------------------
# V8-V10 (round 4). The detector now NORMALIZES the body and then applies a
# simple marker to the residue, instead of enumerating markdown's formatting
# space inside one expression. Read all three pieces out of the detector rather
# than restating them — a copy here would pass forever while the real one rots.
# ---------------------------------------------------------------------------
blk=$(sed -n "s/^_BLOCK_PREFIX='\(.*\)'\$/\1/p" "$CHECKER")
mark=$(sed -n "s/^_MARKER_CANON='\(.*\)'\$/\1/p" "$CHECKER")
marker=$(sed -n "s/^_REGRESSION_MARKER='\(.*\)'\$/\1/p" "$CHECKER")
canon=$(sed -n 's/^ *\(def canon:.*\)$/\1/p' "$CHECKER")
if [ -z "$blk" ] || [ -z "$mark" ] || [ -z "$marker" ] || [ -z "$canon" ]; then
  echo "✗ V8-V10 could not extract the normalizer + marker from $CHECKER"
  failed=1
else

# V8. Nothing in the pipeline may backtrack catastrophically. An Oniguruma
# retry-limit abort exits jq non-zero with an empty result, and the detector
# then ends in an error that holds the PR until a newer commit (before V34
# it read CLEAN and ARMED AUTO-MERGE). jq is driven directly here so that a
# failure names the pattern. Runs like these are ordinary in bot comments:
# quoted replies nest, and a pasted conflict marker is seven `>`.
#
# The property being pinned is that every repetition consumes a FIXED number of
# characters per iteration. _BLOCK_PREFIX is stronger still — `^`-anchored with
# nothing after it, so it always succeeds and can never be made to retry.
bt_failed=0
# shellcheck disable=SC1111  # the “ is a hostile INPUT character, not a
# shell quote: models autocorrect quotes and the normalizer must survive
# a 400-long run of them without a retry-limit abort.
for spec in "400:>" "400:#" "400:*" "400:-" "400:|" "400:_" "400:\`" "400:1." \
            "400:•" "400:–" "400:—" "400:\"" "400:'" "400:(" "400:[" "400:<" "400:“"; do
  n=${spec%%:*}; ch=${spec#*:}
  run=$(awk -v n="$n" -v c="$ch" 'BEGIN{s="";for(i=0;i<n;i++)s=s c;print s}')
  for tail in "" "regression: none" "regression: src/foo.ts:12"; do
    set +e
    err=$(jq -rn --arg blk "$blk" --arg mark "$mark" --arg re "$marker" \
            --arg b "${run}${tail}" "$canon"' ($b|canon|test($re;"i"))' 2>&1 >/dev/null); rc=$?
    set -e
    if [ "$rc" -ne 0 ] || [ -n "$err" ]; then
      echo "✗ V8 regex failed on ${n}x'${ch}' + '${tail}': ${err:-rc=$rc}"
      bt_failed=1
    fi
  done
done
if [ "$bt_failed" -eq 0 ]; then
  echo "✓ V8 normalizer + marker survive 400-char hostile runs (no retry-limit abort)"
else
  echo "  ↳ something backtracks: every repetition must consume a FIXED count"
  failed=1
fi

# V9. THE SUPERSET INVARIANT, differentially, over a cross product.
#
# Rounds 2, 3 and 4 each fixed the shape they were looking at and silently
# stopped matching shapes the ORIGINAL marker (`regression: \S+:[0-9]+`, still
# on origin/main) did match. None was caught by a test, because each round
# tested only what it had just fixed, and — the deeper failure — each round's
# corpus could only express the shapes its own composition allowed.
#
# ROUND 5 WIDENED THE AXES for exactly that reason. Round 4 composed bodies as
# `prefix + spelling + " " + wrap(path) + tail`, and EVERY prefix in the axis
# ENDED WITH A SPACE, so two whole families were unreachable by construction no
# matter how many entries the axes grew:
#
#   * a TIGHT bullet — `-regression: src/foo.ts:12` — which round 4 stopped
#     matching and rounds 1 AND 3 both matched (~99 shapes, a two-way loss);
#   * punctuation wrapping the WHOLE marker — `"regression: main.go:267"`,
#     `(regression: main.go)`, `[regression: main.go]` — which round 1 matched
#     (its `\S+` never looked left) and rounds 2, 3 and 4 all dropped.
#
# So the space between prefix and marker is an AXIS now, and so is the wrapping
# around the marker as a whole, and the unicode bullets and dashes models
# actually paste are in the prefix alphabet. Measured over these widened axes:
# round 3 loses 3686 shapes vs the original (2686 undeclared), round 4 loses
# 3430 (2430 undeclared), round 5 loses 1000 which — OVER THIS ALPHABET — are
# all negations, the single narrowing the label-position anchor exists to make.
#
# ROUND 6 SCOPES THAT CLAIM, because it was read as a universal one and is not.
# The invariant holds over the ENUMERATED corpus below, not over markdown:
# independent corpora put the out-of-alphabet residual at roughly 10,200 bodies
# the original matched and the shipped marker misses, none of them negations —
# unicode leads beyond the three listed, paren-wrapped ordered items, HTML tags,
# strikethrough, leading colon/caret/tilde, zero-width space, BOM. That residual
# is ACCEPTED: none is attested in real bot traffic, and each addition widens
# FINDING_RE, which is the sole admission gate. See the detector's own
# SUPERSET INVARIANT note for the full argument.
#
# `lost` = matched by the original, not by the shipped marker — a regression.
# `missed` = not matched at all, which also covers the shapes the original was
# itself blind to (a pathless `main.go`, `**regression:**` with no space after
# the colon), so a pure superset check could not have caught them.
ORIGINAL='regression: \S+:[0-9]+'
v9=$(jq -n --arg blk "$blk" --arg mark "$mark" --arg new "$marker" --arg orig "$ORIGINAL" "$canon"'
  ["", "  ", "-", "*", "+", "- [ ]", "- [x]", "- [X]", "1.", "1)", "10.",
   "#", "###", "######", ">", ">>", "> >", "> -", "|", "| -", "  > 1.",
   "> - [ ]", "\u2022", "\u2013", "\u2014"] as $pfx
  | ["", " "] as $sp
  | ["regression:", "**regression:**", "**regression**:", "*regression:*",
     "*regression*:", "__regression:__", "__regression__:", "`regression:`"] as $spl
  | ["WHOLE", "\"WHOLE\"", "\u0027WHOLE\u0027", "(WHOLE)", "[WHOLE]"] as $whl
  | ["PATH", "`PATH`", "**PATH**", "**`PATH`**", "[PATH](https://example.com/x)",
     "\"PATH\"", "\u0027PATH\u0027", "(PATH)",
     "\u201cPATH\u201d", "\u2018PATH\u2019", "<PATH>"] as $wrp
  | ["src/lib/main.go", "src/lib/main.go:267"] as $pth
  | [ $pfx[] as $p | $sp[] as $x | $spl[] as $s | $whl[] as $h | $wrp[] as $w | $pth[] as $t
      | $p + $x + ($h | sub("WHOLE"; $s + " " + ($w | sub("PATH"; $t))))
        + " — no test covers the new branch" ]
  | (length - (unique | length)) as $dupes
  | map({b: ., orig: test($orig; "i"), new: (canon | test($new; "i"))})
  | {total: length, dupes: $dupes,
     lost:   [.[] | select(.orig and (.new | not)) | .b],
     missed: [.[] | select(.new | not) | .b]}')
v9_total=$(printf '%s' "$v9" | jq -r '.total')
v9_lost=$(printf '%s' "$v9" | jq -r '.lost | length')
v9_missed=$(printf '%s' "$v9" | jq -r '.missed | length')
# The corpus must hold DISTINCT BODIES. Round 4 checked distinct AXIS ENTRIES,
# which is strictly weaker — two different axis values can still compose into
# the same body. This is not pedantry either way. The single-quoted path wrapper
# was first written with literal apostrophes inside this single-quoted jq
# program, where the shell ate them and collapsed that entry into a duplicate of
# the bare wrapper — so the single-quoted shape went untested while `total`
# stayed at its expected value and every case still passed. A linter caught it
# (SC2026); a stable case count never would. Every quote and unicode character
# is spelled \uXXXX for that reason, and this guard is the backstop: a corpus
# that cannot detect its own collapse proves nothing.
v9_dupes=$(printf '%s' "$v9" | jq -r '.dupes')
if [ "$v9_dupes" -ne 0 ]; then
  echo "✗ V9 corpus has $v9_dupes duplicate BODIES — those shapes are silently untested"
  failed=1
elif [ "$v9_lost" -eq 0 ] && [ "$v9_missed" -eq 0 ]; then
  echo "✓ V9 superset invariant holds over $v9_total cross-product shapes (0 lost, 0 missed)"
else
  echo "✗ V9 superset invariant BROKEN: $v9_lost lost vs the original, $v9_missed unmatched of $v9_total"
  printf '%s' "$v9" | jq -r '(.lost + .missed) | unique | .[0:8][] | "    " + .'
  failed=1
fi

# V9b. The reject side, over the SAME widened axes — spacing, whole-marker
# wrapping and the unicode prefixes included. The path-SHAPE test is the sole
# admission gate: a marker that accepts prose flags every comment containing the
# word, and a sweeper that cries wolf gets ignored. Running the reject corpus
# over every axis the accept corpus gained is what keeps a widening honest.
v9b=$(jq -n --arg blk "$blk" --arg mark "$mark" --arg new "$marker" "$canon"'
  ["", "  ", "-", "- [ ]", "1.", "###", ">", ">>", "|", "> - [ ]",
   "\u2022", "\u2014"] as $pfx
  | ["", " "] as $sp
  | ["regression:", "**regression:**", "**regression**:", "`regression:`"] as $spl
  | ["WHOLE", "\"WHOLE\"", "\u0027WHOLE\u0027", "(WHOLE)", "[WHOLE]"] as $whl
  | ["none", "nothing to report", "n/a", "N/A", "not applicable",
     "3.2 seconds slower", "12:30 elapsed"] as $empty
  | ["No regression: package.json is unchanged",
     "Not a regression: main.go:267 is covered",
     "the diff shows no regression: main.go:267 is covered",
     "See regression: main.go:267 for the earlier discussion"] as $neg
  | [ $pfx[] as $p | $sp[] as $x | $whl[] as $h
      | ( ($spl[] as $s | $empty[] as $e
           | $p + $x + ($h | sub("WHOLE"; $s + " " + $e))),
          ($neg[] as $n | $p + $x + ($h | sub("WHOLE"; $n))) ) ]
  | {total: length, fired: [.[] | select(canon | test($new; "i"))]}')
v9b_total=$(printf '%s' "$v9b" | jq -r '.total')
v9b_fired=$(printf '%s' "$v9b" | jq -r '.fired | length')
if [ "$v9b_fired" -eq 0 ]; then
  echo "✓ V9b negations and empty buckets still rejected across $v9b_total shapes"
else
  echo "✗ V9b the widened marker fired on $v9b_fired of $v9b_total prose shapes"
  printf '%s' "$v9b" | jq -r '.fired[0:8][] | "    " + .'
  failed=1
fi

fi  # normalizer extraction guard

# V10. TWO definitions of "label prefix", and that is the DESIGN — not the drift
# round 4 read it as.
#
# Round 4 deleted SEVERITY_RE's own bullet prefix and routed the P-label clause
# through the normalizer, reasoning that widening an ASSERTION test can only
# ever flag more. That reasoning holds for FINDING_RE, which decides whether a
# comment is examined at all. It is exactly backwards for SEVERITY_RE, which
# admits nothing: it CANCELS CLEAN_RE. Widening a suppressor loses findings;
# widening the thing that overrides a suppressor MANUFACTURES FALSE POSITIVES.
#
# Measured, 8 shapes out of 8 (V10f-V10m): a re-review that quotes, tabulates or
# checks off the previous round's finding and then passes returned rc=0 under
# round 3 and rc=1 under round 4. For the automerge gate that is worse than for
# the operator sweep — a false finding DECLINES THE ARM on a clean PR, and a
# gate that blocks passing PRs gets switched off, at which point it protects
# nothing at all.
#
# So SEVERITY_RE reads the RAW body and allows a bullet and nothing else, while
# the regression marker reads the NORMALIZED body and allows the full block
# alphabet. They are allowed to disagree because they are not the same kind of
# test: the marker carries its own admission gate — a path-shaped token — so it
# cannot fire on quoted prose, and a bare `[P1]` is quoted constantly.
V10_CLEAN='### Codex review

No regressions found on the coverage axis.

'
# MUST override: the bullet position codex actually emits, tight and spaced.
expect_rc 1 "V10a bare P-label overrides CLEAN"      "${V10_CLEAN}[P1] Token check is skippable — auth.py:31" 'github-actions[bot]'
expect_rc 1 "V10b bullet P-label overrides CLEAN"    "${V10_CLEAN}- [P2] Contract drift — send_request.go:462" 'github-actions[bot]'
expect_rc 1 "V10c bullet bold P overrides CLEAN"     "${V10_CLEAN}- **P2** Contract drift — send_request.go:462" 'github-actions[bot]'
expect_rc 1 "V10d bare bold P overrides CLEAN"       "${V10_CLEAN}**P1** unscoped token reaches push — auth.py:31" 'github-actions[bot]'
expect_rc 1 "V10e bare P0-dash overrides CLEAN"      "${V10_CLEAN}P0 — credentials are logged in plaintext" 'github-actions[bot]'

# MUST NOT override: the eight shapes round 4 flipped. Each body is a PASS that
# recites an earlier finding and stamps a clean verdict.
V10_QUOTED='### Codex review

Re-reviewed after the fix. The previous round said:

'
V10_TAIL='

All of that is now addressed. No issues found. VERDICT: CLEAN'
expect_rc 0 "V10f quoted [P1] stays CLEAN"           "${V10_QUOTED}> [P1] Token check is skippable — auth.py:31${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10g quoted **P1** stays CLEAN"         "${V10_QUOTED}> **P1** Token check is skippable — auth.py:31${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10h quoted P1-dash stays CLEAN"        "${V10_QUOTED}> P1 — credentials are logged in plaintext${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10i numbered [P2] stays CLEAN"         "${V10_QUOTED}1. [P2] Contract drift — send_request.go:462${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10j heading bold P1 stays CLEAN"       "${V10_QUOTED}### **P1** Token check is skippable — auth.py:31${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10k table-row [P1] stays CLEAN"        "${V10_QUOTED}| [P1] Token check is skippable — auth.py:31 |${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10l checked-checkbox [P1] stays CLEAN" "${V10_QUOTED}- [x] [P1] Token check is skippable — auth.py:31${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10m nested-quote [P0] stays CLEAN"     "${V10_QUOTED}>> [P0] Credentials logged in plaintext — auth.py:88${V10_TAIL}" 'github-actions[bot]'

# The disclaimer and empty-bucket cases, unchanged: a word before the label and
# a bucket with nothing in it are rejected regardless of which body is read.
expect_rc 0 "V10n quoted disclaimer stays CLEAN"     '### Codex review

> No [P1] or [P2] issues found. VERDICT: CLEAN' 'github-actions[bot]'
expect_rc 0 "V10o checkbox empty bucket stays CLEAN" '### Codex review

- [ ] P1: none
- [x] P2: none

VERDICT: CLEAN' 'github-actions[bot]'

# ROUND 6: the regression marker overrides CLEAN with ROUND 3'S prefix alphabet
# and no more, applied to the RAW body like every other severity signal.
#
# Round 5 left this one term reading canon's output, to keep round 3's
# `- regression: ...` override alive. It kept that and bought the whole block
# alphabet with it — 76 of 484 measured suppressor-side shapes flipped to a
# false decline, 66 of them on one 9-prefix × 8-wrapping grid. The term now uses
# `_REGRESSION_MARKER_RAW`, which is round 3's marker verbatim, so the override
# set is round 3's exactly: V13 below measures both directions and requires
# zero. V10p is the shape round 5 was protecting and it still passes.
expect_rc 1 "V10p bullet regression overrides CLEAN" "${V10_CLEAN}- regression: src/foo.ts:12 — no test covers X" 'github-actions[bot]'
expect_rc 1 "V10q star bullet regression overrides CLEAN" "${V10_CLEAN}* regression: src/foo.ts:12 — no test covers X" 'github-actions[bot]'
expect_rc 1 "V10r quote regression overrides CLEAN" "${V10_CLEAN}> regression: src/foo.ts:12 — no test covers X" 'github-actions[bot]'
expect_rc 1 "V10s numbered regression overrides CLEAN" "${V10_CLEAN}1. regression: src/foo.ts:12 — no test covers X" 'github-actions[bot]'
expect_rc 1 "V10t backticked path overrides CLEAN" "${V10_CLEAN}regression: \`src/foo.ts\` — no test covers X" 'github-actions[bot]'

# THE ROUND-5 FALSE POSITIVE, pinned so it cannot come back. Every one of these
# is a PASS: a re-review that recites the previous round's regression line and
# stamps a clean verdict. Each returned rc=0 under round 3, rc=1 under round 5.
#
# V10u is the sharpest of them and the reason this round exists. A CHECKED
# checkbox is the universal notation for an ADDRESSED finding, so round 5
# declined the merge precisely when the evidence said the finding was resolved.
# For the automerge gate that is worse than for the operator sweep: a false
# finding declines the arm on a clean PR, and a gate that blocks passing PRs
# gets switched off, at which point it protects nothing at all.
V10_QUOTED_REG='### Codex review

Re-reviewed after the fix. The previous round said:

'
expect_rc 0 "V10u checked checkbox regression stays CLEAN" '- [x] regression: src/foo.ts:12 - fixed in 2a5937e
No issues found. VERDICT: CLEAN' 'github-actions[bot]'
expect_rc 0 "V10v open checkbox regression stays CLEAN"  "${V10_QUOTED_REG}- [ ] regression: src/foo.ts:12 — no test covers X${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10w table-row regression stays CLEAN"      "${V10_QUOTED_REG}| regression: src/foo.ts:12 — no test covers X |${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10x quoted-whole regression stays CLEAN"   "${V10_QUOTED_REG}\"regression: src/foo.ts:12 — no test covers X\"${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10y paren-whole regression stays CLEAN"    "${V10_QUOTED_REG}(regression: src/foo.ts:12 — no test covers X)${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10z unicode-bullet regression stays CLEAN" "${V10_QUOTED_REG}• regression: src/foo.ts:12 — no test covers X${V10_TAIL}" 'github-actions[bot]'
expect_rc 0 "V10aa bold path regression stays CLEAN"     "${V10_QUOTED_REG}regression: **src/foo.ts:12** — no test covers X${V10_TAIL}" 'github-actions[bot]'

# V11. The path WRAPPERS and the two block prefixes round 3 lost outright,
# driven end-to-end through the detector rather than through jq.
expect_rc 1 "V11a bold path                  regression: **src/foo.ts**"       'regression: **src/foo.ts:12** — no test'
expect_rc 1 'V11b backtick-in-bold path      regression: **`src/foo.ts`**'     'regression: **`src/foo.ts`** — no test'
expect_rc 1 "V11c markdown-link path         regression: [src/foo.ts:12](...)" 'regression: [src/foo.ts:12](https://example.com/x) — no test'
expect_rc 1 "V11d double-quoted path         regression: \"src/foo.ts\""       'regression: "src/foo.ts" — no test'
expect_rc 1 "V11e single-quoted path         regression: (single-quoted)"      "regression: 'src/foo.ts' — no test"
expect_rc 1 "V11f parenthesized path         regression: (src/foo.ts:12)"      'regression: (src/foo.ts:12) — no test'
expect_rc 1 "V11g checkbox item              - [ ] regression: ..."            '- [ ] regression: src/foo.ts:12 — no test'
expect_rc 1 "V11h checked checkbox item      - [x] regression: ..."            '- [x] regression: src/foo.ts:12 — no test'
expect_rc 1 "V11i table row                  | regression: ... |"              '| regression: src/foo.ts:12 — no test |'
expect_rc 1 "V11j colon outside the bold     **regression**: src/foo.ts"       '**regression**: src/foo.ts — no test'
expect_rc 1 "V11k single-asterisk emphasis   *regression:* src/foo.ts"         '*regression:* src/foo.ts — no test'
expect_rc 1 "V11l double-underscore          __regression__: src/foo.ts"       '__regression__: src/foo.ts — no test'
expect_rc 1 "V11m marker in a code span      \`regression:\` src/foo.ts"       '`regression:` src/foo.ts — no test'
expect_rc 0 "V11n checkbox negation          - [ ] No regression: main.go:267" '- [ ] No regression: main.go:267 is covered' 'github-actions[bot]'
expect_rc 0 "V11o table-row empty bucket     | regression: n/a |"              '| regression: n/a |' 'github-actions[bot]'

# V12 (round 5). The two shape families round 4's corpus could not express,
# driven end-to-end through the detector. Tight bullets were matched by BOTH
# round 1 and round 3 and lost in round 4; whole-marker wrapping was matched by
# round 1 and lost in rounds 2, 3 and 4. The unicode prefixes were matched by
# nobody until now.
expect_rc 1 "V12a tight dash bullet         -regression: ..."          '-regression: src/foo.ts:12 — no test'
expect_rc 1 "V12b tight plus bullet         +regression: ..."          '+regression: src/foo.ts:12 — no test'
expect_rc 1 "V12c tight star bullet         *regression: ..."          '*regression: src/foo.ts:12 — no test'
expect_rc 1 "V12d tight blockquote          >regression: ..."          '>regression: src/foo.ts:12 — no test'
expect_rc 1 "V12e unicode bullet            • regression: ..."         '• regression: src/foo.ts:12 — no test'
expect_rc 1 "V12f unicode bullet tight      •regression: ..."          '•regression: src/foo.ts:12 — no test'
expect_rc 1 "V12g en dash prefix            – regression: ..."         '– regression: src/foo.ts:12 — no test'
expect_rc 1 "V12h em dash prefix            — regression: ..."         '— regression: src/foo.ts:12 — no test'
expect_rc 1 "V12i whole marker double-quoted" '"regression: src/foo.ts:12" — no test'
expect_rc 1 "V12j whole marker single-quoted" "'regression: src/foo.ts:12' — no test"
expect_rc 1 "V12k whole marker parenthesized" '(regression: src/foo.ts:12) — no test'
expect_rc 1 "V12l whole marker bracketed"      '[regression: src/foo.ts:12] — no test'
expect_rc 1 "V12m whole marker smart-quoted"   '“regression: src/foo.ts:12” — no test'
expect_rc 1 "V12n angle-bracketed path"        'regression: <src/foo.ts:12> — no test'
expect_rc 1 "V12o smart-quoted path"           'regression: “src/foo.ts:12” — no test'

# ...and the same widening against the reject side. Every axis added in round 5
# is exercised on prose and empty buckets too.
expect_rc 0 "V12p tight dash negation        -No regression: ..."      '-No regression: main.go:267 is covered' 'github-actions[bot]'
expect_rc 0 "V12q unicode bullet negation    •No regression: ..."      '•No regression: main.go:267 is covered' 'github-actions[bot]'
expect_rc 0 "V12r quoted whole negation"     '"No regression: main.go:267 is covered"' 'github-actions[bot]'
expect_rc 0 "V12s paren whole negation"      '(the diff shows no regression: main.go:267)' 'github-actions[bot]'
expect_rc 0 "V12t tight dash empty bucket    -regression: none"        '-regression: none' 'github-actions[bot]'
expect_rc 0 "V12u quoted whole n/a"          '"regression: n/a"' 'github-actions[bot]'
expect_rc 0 "V12v paren whole empty bucket"  '(regression: nothing to report)' 'github-actions[bot]'
expect_rc 0 "V12w bracket whole time-of-day" '[regression: 12:30 elapsed]' 'github-actions[bot]'
expect_rc 0 "V12x em dash seconds"           '— regression: 3.2 seconds slower' 'github-actions[bot]'

# ---------------------------------------------------------------------------
# V13 (round 6). THE SUPPRESSOR-SIDE DIFFERENTIAL, measured rather than argued.
#
# The V10 cases above pin named shapes. This pins the PROPERTY: on the
# suppressor side — "does a finding marker override a clean verdict" — the
# shipped override must behave exactly as round 3 did, in BOTH directions.
#
#   new flags       shapes round 6 declines that round 3 armed  → false positives
#   lost overrides  shapes round 3 declined that round 6 arms   → lost coverage
#
# Over the exact 20,240-shape grid below, round 5 — canon plus its normalized
# marker, which is how it actually ran — scores 14,624 new flags and 0 lost. The
# requirement here is ZERO on both counts. Round 3's marker is read out of the
# detector's own `_REGRESSION_MARKER_RAW`, so this measures the shipped
# expression rather than a copy that would rot.
#
# (An earlier draft of this comment said 27,968, a figure carried over from a
# larger grid than the one below — larger than this grid's total, in fact. Round
# 6 is the round about not shipping unmeasured claims, so it was re-measured.)
#
# Every body carries a clean verdict, which is what makes it a SUPPRESSOR-side
# measurement: CLEAN_RE always fires, so the only question left is whether the
# override cancels it.
raw_marker=$(sed -n "s/^_REGRESSION_MARKER_RAW='\(.*\)'\$/\1/p" "$CHECKER")
if [ -z "$raw_marker" ]; then
  echo "✗ V13 could not extract _REGRESSION_MARKER_RAW from $CHECKER"
  failed=1
else
# ROUND 3's marker, verbatim from commit 5bcc1ca — the historical baseline this
# round is pinned against. It is restated here ON PURPOSE, unlike every other
# expression in this file: a baseline read out of the shipped file would move
# whenever the shipped file moves, and then it would measure nothing at all.
R3_MARKER='(^|\n)([[:space:]]*(>|[-*+]|[0-9]+[.)]|#))*[[:space:]]*\**regression:\**[[:space:]]*`?(?!n/a\b)(?=[^[:space:]`]*(/|\.[A-Za-z])|[A-Za-z_][A-Za-z0-9_.@+-]*:[0-9])[A-Za-z0-9_./@+-]+(:[0-9]+)?'
if [ "$raw_marker" != "$R3_MARKER" ]; then
  echo "✗ V13 _REGRESSION_MARKER_RAW is no longer round 3's marker verbatim —"
  echo "  the parity this round ships is by REUSE, not by rederivation"
  failed=1
fi
# Every quote and unicode character below is spelled \uXXXX, for the reason V9
# records: written literally, the apostrophes get eaten by THIS single-quoted
# shell string, the single-quoted entries collapse into duplicates of the bare
# ones, and the corpus silently shrinks while its count stays put. Writing this
# block the wrong way once, in this round, is how that note earned its keep.
v13=$(jq -n --arg m6 "$raw_marker" --arg m3 "$R3_MARKER" '
  ["", "-", "* ", "+ ", "- [ ] ", "- [x] ", "- [X] ", "1. ", "1) ", "  ",
   "# ", "### ", "> ", ">> ", "> - ", "| ", "| - ", "> - [ ] ", "> - [x] ",
   "\u2022 ", "\u2022", "\u2013 ", "\u2014 "] as $pfx
  | ["regression:", "**regression:**", "**regression**:", "`regression:`",
     "~~regression:~~"] as $spl
  | ["WHOLE", "\"WHOLE\"", "\u0027WHOLE\u0027", "(WHOLE)", "[WHOLE]",
     "\u201cWHOLE\u201d", "\u2018WHOLE\u2019", "<WHOLE>"] as $whl
  | ["PATH", "`PATH`", "**PATH**", "**`PATH`**", "[PATH](https://example.com/x)",
     "\"PATH\"", "\u0027PATH\u0027", "(PATH)", "\u201cPATH\u201d", "<PATH>",
     "~~PATH~~"] as $wrp
  | ["src/foo.ts", "src/foo.ts:12"] as $pth
  | "### Codex review\n\nPrevious round:\n\n" as $head
  | "\n\nAll of that is now addressed. No issues found. VERDICT: CLEAN" as $tail
  | [ $pfx[] as $p | $spl[] as $s | $whl[] as $h | $wrp[] as $w | $pth[] as $t
      | $head + $p
        + ($h | sub("WHOLE"; $s + " " + ($w | sub("PATH"; $t)))) + $tail ]
  | map({r3: test($m3; "i"), r6: test($m6; "i")})
  | {total: length,
     new:  [.[] | select(.r6 and (.r3 | not))] | length,
     lost: [.[] | select(.r3 and (.r6 | not))] | length}')
v13_total=$(printf '%s' "$v13" | jq -r '.total')
v13_new=$(printf '%s' "$v13" | jq -r '.new')
v13_lost=$(printf '%s' "$v13" | jq -r '.lost')
if [ "$v13_new" -eq 0 ] && [ "$v13_lost" -eq 0 ]; then
  echo "✓ V13 suppressor-side parity with round 3 over $v13_total shapes (0 new, 0 lost)"
else
  echo "✗ V13 suppressor-side parity BROKEN: $v13_new new false positives, $v13_lost lost overrides, of $v13_total"
  failed=1
fi

# V13b. The override marker carries its own prefix loop now, so it needs its own
# backtracking guard — the V8 loop above drives the NORMALIZED pipeline and
# would not see this expression at all. Same stakes: a retry-limit abort is an
# error until a newer commit.
#
# The property: each alternative in `([[:space:]]*(>|[-*+]|[0-9]+[.)]|#))*`
# either consumes exactly one character or is a digit run TERMINATED by `[.)]`,
# which a digit cannot be — so no iteration has a choice to make. The loop round
# 3 was measured dying on was the earlier `(>+|#{1,6}|...)` shape, not this one.
bt6_failed=0
# shellcheck disable=SC1111  # hostile INPUT characters, not shell quotes.
for spec in "400:>" "400:#" "400:*" "400:-" "400:+" "400:|" "400:1." "400: " \
            "400:\`" "400:_" "400:•" "400:—" "400:\"" "400:(" "400:[" "400:“" \
            "133: > 1." "200:> " "200: 1"; do
  n=${spec%%:*}; ch=${spec#*:}
  run=$(awk -v n="$n" -v c="$ch" 'BEGIN{s="";for(i=0;i<n;i++)s=s c;print s}')
  for tail in "" "regression: none" "regression: src/foo.ts:12"; do
    set +e
    err=$(jq -rn --arg re "$raw_marker" --arg b "${run}${tail}" \
            '($b|test($re;"i"))' 2>&1 >/dev/null); rc=$?
    set -e
    if [ "$rc" -ne 0 ] || [ -n "$err" ]; then
      echo "✗ V13b raw override marker failed on ${n}x'${ch}' + '${tail}': ${err:-rc=$rc}"
      bt6_failed=1
    fi
  done
done
if [ "$bt6_failed" -eq 0 ]; then
  echo "✓ V13b raw override marker survives 400-char hostile runs (no retry-limit abort)"
else
  failed=1
fi

# V13c. The ROUTING, asserted structurally. The behavioural cases above would
# also pass if someone re-normalized this term and then re-narrowed it some
# other way; this pins which body each test actually reads.
if grep -q '($raw | test($rmark; "i"))' "$CHECKER" \
   && grep -q '($body | test($find; "i"))' "$CHECKER" \
   && grep -q '($raw | test($sev; "i"))' "$CHECKER" \
   && grep -q '($raw | test($clean; "i"))' "$CHECKER"; then
  echo "✓ V13c routing: marker+severity+clean read RAW, FINDING_RE reads the normalized body"
else
  echo "✗ V13c routing changed — the override term or the admission gate moved bodies"
  failed=1
fi

fi  # raw-marker extraction guard

# ---------------------------------------------------------------------------
# V14-V15. Follow-up cross-reference hint (first written in the copy in
# the fleet's private Claude configuration repository, ported here so the
# twins' code stays the same).
#
# The detector's whole signal is "no commit on THIS PR answered the finding",
# and that stays true forever once the fix lands in a LATER PR — so the report
# never expires and every sweep re-dispatches finished work. A fleet pull
# request cost three sessions that way. The hint reads the timeline for PRs that
# cross-reference this one and prints them.
#
# What these two cases pin is the SAFETY shape of that hint, because it runs
# inside the auto-merge arming path:
#
#   V14 — rc STAYS 1 while the hint prints. A cross-reference proves a later PR
#         mentioned this one, NOT that the finding was fixed; if it cleared the
#         report, the gate would arm on the exact class it exists to catch, and
#         this file's whole B3 path would go quiet. The fixture also carries an
#         xref that PREDATES the finding — the `since` guard must suppress it,
#         or every long-lived PR grows a permanent false hint.
#   V15 — the timeline read is NON-FATAL. It is the one fetch in the script
#         guarded by `|| echo '[]'` rather than a fail-closed `exit 2`, because
#         it decorates a report that already stands on its own. A fixture with
#         no timeline.json (every fixture above) must still report the finding.
#         Inside the gate the same property means a timeline 403 or outage
#         degrades to "no hint", never to a detector error — which the gate
#         treats as rc!=1 and fails closed on.
#
# Cost note: the clean path returns BEFORE this block, so a PR with no findings
# makes zero timeline calls — the read is on the decline path only.
# ---------------------------------------------------------------------------
printf '%s' '[{"created_at":"2026-01-01T01:00:00Z","user":{"login":"github-actions[bot]"},"body":"- [P1] token validation bypassed — auth.py:41"}]' > "$FX/issue.json"
printf '%s' '[
  {"event":"cross-referenced","created_at":"2025-12-01T00:00:00Z",
   "source":{"issue":{"number":99,"state":"open","title":"predates the finding",
             "pull_request":{"merged_at":null}}}},
  {"event":"cross-referenced","created_at":"2026-01-02T00:00:00Z",
   "source":{"issue":{"number":213,"state":"closed","title":"test: pin the auth check",
             "pull_request":{"merged_at":"2026-01-02T01:00:00Z"}}}}
]' > "$FX/timeline.json"
set +e
out14=$(bash "$CHECKER" --fixture "$FX" o/r 1 2>&1); v14=$?
rm -f "$FX/timeline.json"
out15=$(bash "$CHECKER" --fixture "$FX" o/r 1 2>&1); v15=$?
set -e
if [ "$v14" -eq 1 ] && grep -q 'possible follow-up' <<<"$out14" \
   && grep -q '#213' <<<"$out14" && grep -q 'MERGED' <<<"$out14" \
   && ! grep -q '#99' <<<"$out14"; then
  echo "✓ V14 follow-up hint names the later PR, suppresses the earlier xref, and rc stays 1"
else
  echo "✗ V14 rc=$v14 — expected rc=1 with a '#213 MERGED' hint and no '#99'; got: $(tr '\n' ' ' <<<"$out14" | head -c 200)"
  failed=1
fi
if [ "$v15" -eq 1 ] && grep -q 'UNADDRESSED FINDINGS' <<<"$out15" \
   && ! grep -q 'possible follow-up' <<<"$out15"; then
  echo "✓ V15 a fixture with no timeline.json still reports the finding (hint is non-fatal)"
else
  echo "✗ V15 rc=$v15 — a missing timeline must degrade to 'no hint', not change the verdict; got: $(tr '\n' ' ' <<<"$out15" | head -c 200)"
  failed=1
fi

# ---------------------------------------------------------------------------
# V16-V19. The follow-up hint must say WHICH REPO the follow-up lives in.
#
# A `cross-referenced` timeline event can originate in ANOTHER repository, and
# .source.issue.number is local to THAT repo. Printing a bare "#213" therefore
# reads as a PR in the repo being scanned — so an operator chasing the hint
# lands on an unrelated local #213, which is worse than no hint at all: this
# block exists to STOP redundant dispatch, and a wrong pointer causes it.
#
# The slug is resolved repository.full_name -> html_url -> scanned repo, and
# each of those three branches gets a case; the two that must stay TERSE are
# guards, and they matter more than the two that qualify.
#
#  V16 — the disambiguation itself. Note the negative assertion is anchored to
#        the printed line shape, not to the substring "#213": "other/x#213"
#        contains "#213", so a plain `! grep '#213'` would pass even against
#        the unfixed script and pin nothing.
#  V17 — the over-correction guard, and as with V4 it matters more than the
#        case it guards. Nearly every real follow-up is same-repo; qualifying
#        those too would push a slug onto every line of an already-dense hint.
#        The fixture carries repository.full_name EQUAL to the scanned repo,
#        which is the shape a real same-repo event has — a fix that qualifies
#        whenever the field is merely present, rather than when it differs,
#        passes V16 and fails here.
#  V18 — the html_url fallback. repository is the documented field but not a
#        guaranteed one, and an event that omits it is exactly where a bare
#        number misleads most, so the slug is recovered from the URL before
#        giving up and assuming same-repo.
#  V19 — the second over-correction guard. GitHub slugs are case-insensitive,
#        so an operator who types `Owner/Repo` must not get every local
#        follow-up needlessly qualified.
#
# V18/V19 close a Codex P2 on the first cut of this change: V16/V17 alone
# exercised only full_name at exact casing, leaving both other branches of the
# resolution chain documented but unpinned.
# ---------------------------------------------------------------------------
printf '%s' '[
  {"event":"cross-referenced","created_at":"2026-01-02T00:00:00Z",
   "source":{"issue":{"number":213,"state":"closed","title":"fix landed in a sibling repo",
             "repository":{"full_name":"other/elsewhere"},
             "pull_request":{"merged_at":"2026-01-02T01:00:00Z"}}}},
  {"event":"cross-referenced","created_at":"2026-01-02T00:00:00Z",
   "source":{"issue":{"number":7,"state":"open","title":"local follow-up",
             "repository":{"full_name":"o/r"},
             "pull_request":{"merged_at":null}}}}
]' > "$FX/timeline.json"
set +e
out16=$(bash "$CHECKER" --fixture "$FX" o/r 1 2>&1); v16=$?
set -e
if [ "$v16" -eq 1 ] && grep -q 'other/elsewhere#213' <<<"$out16" \
   && ! grep -qE '^[[:space:]]+#213[[:space:]]' <<<"$out16"; then
  echo "✓ V16 a cross-repo follow-up prints owner/repo#213, not a bare #213"
else
  echo "✗ V16 rc=$v16 — a cross-repo xref must be qualified; got: $(tr '\n' ' ' <<<"$out16" | head -c 200)"
  failed=1
fi
if [ "$v16" -eq 1 ] && grep -qE '^[[:space:]]+#7[[:space:]]' <<<"$out16" \
   && ! grep -q 'o/r#7' <<<"$out16"; then
  echo "✓ V17 a same-repo follow-up stays terse #7 even with repository.full_name set"
else
  echo "✗ V17 rc=$v16 — same-repo xrefs must not be qualified; got: $(tr '\n' ' ' <<<"$out16" | head -c 200)"
  failed=1
fi

# V18-V19. The other two branches of the slug-resolution chain: html_url when
# the repository object is absent, and a case-differing same-repo slug.
printf '%s' '[
  {"event":"cross-referenced","created_at":"2026-01-02T00:00:00Z",
   "source":{"issue":{"number":41,"state":"open","title":"fix in a third repo",
             "html_url":"https://github.com/third/party/pull/41",
             "pull_request":{"merged_at":null}}}},
  {"event":"cross-referenced","created_at":"2026-01-02T00:00:00Z",
   "source":{"issue":{"number":9,"state":"open","title":"local, slug typed differently",
             "repository":{"full_name":"O/R"},
             "pull_request":{"merged_at":null}}}}
]' > "$FX/timeline.json"
set +e
out18=$(bash "$CHECKER" --fixture "$FX" o/r 1 2>&1); v18=$?
set -e
if [ "$v18" -eq 1 ] && grep -q 'third/party#41' <<<"$out18" \
   && ! grep -qE '^[[:space:]]+#41[[:space:]]' <<<"$out18"; then
  echo "✓ V18 a cross-repo xref with no repository object recovers its slug from html_url"
else
  echo "✗ V18 rc=$v18 — html_url must back-stop a missing repository object; got: $(tr '\n' ' ' <<<"$out18" | head -c 200)"
  failed=1
fi
if [ "$v18" -eq 1 ] && grep -qE '^[[:space:]]+#9[[:space:]]' <<<"$out18" \
   && ! grep -q 'O/R#9' <<<"$out18"; then
  echo "✓ V19 a case-differing same-repo slug stays terse (comparison is case-insensitive)"
else
  echo "✗ V19 rc=$v18 — GitHub slugs are case-insensitive; \`Owner/Repo\` must not qualify; got: $(tr '\n' ' ' <<<"$out18" | head -c 200)"
  failed=1
fi

# ---------------------------------------------------------------------------
# V20-V24. The gate's own notices are not review findings.
#
# A pull request in the fleet's private Claude configuration repository,
# 2026-12-11: the findings gate posted its sticky
# notice at 10:14:53Z, on the OLD head, while the author's fix commit
# (committed 10:14:11Z) sat in bb-preflight before its push. Every real
# finding now predated the fix commit; the notice did not. It is a
# github-actions[bot] comment newer than the last commit, it quotes the
# findings it withheld on, and the quoted "Flagged 1 moderate-confidence
# issue" trips SEVERITY_RE, which cancels CLEAN_RE's `claude-author-automerge`
# entry. So the gate's run on the fix head flagged nothing but its own notice
# and declined to arm; a comment edit fires no run, so the PR stayed unarmed
# until an empty commit forced one.
#
# The detector now leaves out a top-level comment when the author is
# github-actions[bot] (every notice step posts with github.token), the body's
# first line is exactly `<!-- claude-author-automerge:<name>:v2 -->`, and its
# last line is not a review lane's `<sub>` footer. The review lanes post as
# github-actions[bot] too, so the author alone proves nothing; a review that
# quotes the marker lower down, or another bot opening with it, still counts.
# Older versions of this workflow wrote the marker without `:v2` and could
# overwrite a review with a notice, so their markers leave nothing out (V27).
#
# V21 reads the marker values out of this workflow rather than restating
# them, so a respelled marker fails here instead of quietly bringing the
# false flag back. The four names are also listed by hand, so a marker that
# disappears from the workflow cannot shrink the loop to nothing.
# ---------------------------------------------------------------------------
FXN="$T/fixture-notice"
mkdir -p "$FXN"
printf '%s' '{"merged_at": null, "last_commit": "2026-12-11T10:14:11Z"}' > "$FXN/meta.json"
echo '[]' > "$FXN/inline.json"
# notice_fixture <comment>... — write issue.json from {at, login, body} triples
# passed as three arguments each.
notice_fixture() {
  local json='[]'
  while [ "$#" -ge 3 ]; do
    json=$(jq -c --arg at "$1" --arg who "$2" --arg b "$3" \
      '. + [{created_at: $at, user: {login: $who}, body: $b}]' <<<"$json")
    shift 3
  done
  printf '%s' "$json" > "$FXN/issue.json"
}
run_notice() {  # sets NRC and NOUT
  set +e
  NOUT=$(bash "$CHECKER" --fixture "$FXN" o/r 1 2>&1); NRC=$?
  set -e
}

# The 2026-12-11 notice, verbatim but for its repository line.
STICKY_1021='<!-- claude-author-automerge:findings-gate -->
**Auto-merge withheld — review findings arrived after the last authored commit.**

The quiet-period gate ran the unaddressed-findings check and it flagged:

```
topcoder1/example-repo#12 — UNADDRESSED FINDINGS — do not merge yet
  last commit: 2026-12-11T09:51:08Z — findings below arrived after it, with no commit in response
  2026-12-11T09:54:43Z  claude[bot]  bin/model-pins
    SKIP_DIRS matches a directory name at any depth, so real source under a folder called `res
  2026-12-11T09:54:45Z  github-actions[bot]  -
    Flagged 1 moderate-confidence issue inline: the skip-folder, catalog and doc-name rules ca
```

- Push a commit addressing them — the push re-runs this gate and re-arms
  automatically when the check comes back clean.
- If a finding is wrong, merge manually — this gate only withholds the
  automatic arm; it never blocks the merge button and is not a required check.
'
# The same notice as this version of the workflow writes it.
STICKY_V2="<!-- claude-author-automerge:findings-gate:v2 -->${STICKY_1021#*-->}"
EARLY_FINDING='Flagged 1 moderate-confidence issue inline: the skip-folder, catalog and doc-name rules can silently hide real pins.'

# V20. The 2026-12-11 conversation: the review finding (09:54:45Z) predates the
# fix commit (10:14:11Z); the only newer comment is the notice (10:14:53Z).
notice_fixture \
  2026-12-11T09:54:45Z 'github-actions[bot]' "$EARLY_FINDING" \
  2026-12-11T10:14:53Z 'github-actions[bot]' "$STICKY_V2"
run_notice
if [ "$NRC" -eq 0 ]; then
  echo "✓ V20 the gate's own notice, newer than the fix commit, is not a finding (2026-12-11)"
else
  echo "✗ V20 rc=$NRC — the gate flagged its own notice and would never re-arm: $(tr '\n' ' ' <<<"$NOUT" | head -c 300)"
  failed=1
fi

# V21. Every marker the workflow writes.
markers=$(grep -oE 'marker="<!-- claude-author-automerge:[^"]*"' "$WF" \
  | sed -e 's/^marker="//' -e 's/"$//' | sort -u)
for want in body-gate classifier-blocked findings-gate risk-tier; do
  if grep -qxF "<!-- claude-author-automerge:${want}:v2 -->" <<<"$markers"; then
    echo "✓ V21 the workflow writes the ${want} marker in the spelling the detector leaves out"
  else
    echo "✗ V21 no \`marker=\"<!-- claude-author-automerge:${want}:v2 -->\"\` in $WF — respelled or removed; the detector would count that notice as a finding"
    failed=1
  fi
done
QUOTED='- [P1] token validation bypassed — auth.py:41'
while IFS= read -r m; do
  [ -z "$m" ] && continue
  notice_fixture 2026-12-11T10:14:53Z 'github-actions[bot]' "$m
**Auto-merge withheld.**

$QUOTED"
  run_notice; own=$NRC
  notice_fixture 2026-12-11T10:14:53Z 'github-actions[bot]' "**Auto-merge withheld.**

$QUOTED
$m"
  run_notice; moved=$NRC
  if [ "$own" -eq 0 ] && [ "$moved" -eq 1 ]; then
    echo "✓ V21 ${m}: left out as the first line (rc=0), counted when lower down (rc=1)"
  else
    echo "✗ V21 ${m}: first line rc=$own (want 0), lower down rc=$moved (want 1)"
    failed=1
  fi
done <<<"$markers"

# V22. Each notice step writes `echo "$marker"` as the first line of its
# comment: the line after the `{` that opens the block it writes the body from.
bad_steps=$(awk '
  /marker="<!-- claude-author-automerge:/ { want=1; name=$0; next }
  want && /^[[:space:]]*\{[[:space:]]*$/ { getline nxt
    if (nxt !~ /^[[:space:]]*echo "\$marker"[[:space:]]*$/) print name
    want=0 }
' "$WF")
n_steps=$(grep -cE 'marker="<!-- claude-author-automerge:' "$WF")
if [ -z "$bad_steps" ] && [ "$n_steps" -ge 4 ]; then
  echo "✓ V22 all ${n_steps} notice steps write the marker as the comment's first line"
else
  echo "✗ V22 notice steps whose first line is not the marker (of ${n_steps}): $(tr '\n' ' ' <<<"$bad_steps")"
  failed=1
fi

# V23. Negative control: a real finding newer than the fix commit, beside the
# notice, still flags; the report names the finding, not the notice.
notice_fixture \
  2026-12-11T09:54:45Z 'github-actions[bot]' "$EARLY_FINDING" \
  2026-12-11T10:14:53Z 'github-actions[bot]' "$STICKY_V2" \
  2026-12-11T10:20:00Z 'github-actions[bot]' 'Flagged 1 issue inline: the fix does not cover nested folders.'
run_notice
if [ "$NRC" -eq 1 ] && grep -q 'does not cover nested folders' <<<"$NOUT" \
   && ! grep -q 'claude-author-automerge' <<<"$NOUT"; then
  echo "✓ V23 a real finding beside the notice still flags, and the report names only it"
else
  echo "✗ V23 rc=$NRC — want rc=1 naming the late finding and not the notice: $(tr '\n' ' ' <<<"$NOUT" | head -c 300)"
  failed=1
fi

# V24. Only the gate's own comment is left out: another bot opening with the
# marker, and lookalike openers, still count.
v24_fail=0
for who in 'claude[bot]' 'chatgpt-codex-connector[bot]'; do
  notice_fixture 2026-12-11T10:14:53Z "$who" "$STICKY_V2"
  run_notice
  [ "$NRC" -eq 1 ] || { echo "✗ V24 a ${who} comment opening with the marker was left out (rc=$NRC)"; v24_fail=1; }
done
while IFS= read -r opener; do
  notice_fixture 2026-12-11T10:14:53Z 'github-actions[bot]' "$opener
Flagged 1 issue inline: the retry loop never resets its counter."
  run_notice
  [ "$NRC" -eq 1 ] || { echo "✗ V24 lookalike opener '${opener}' hid a finding (rc=$NRC)"; v24_fail=1; }
done <<'EOF'
 <!-- claude-author-automerge:findings-gate:v2 -->
> <!-- claude-author-automerge:findings-gate:v2 -->
<!--claude-author-automerge:findings-gate:v2-->
<!-- claude-author-automerge -->
<!-- claude-author-automerge: -->
<!-- CLAUDE-AUTHOR-AUTOMERGE:findings-gate:v2 -->
<!-- pr-classify:findings-gate:v2 -->
<!-- claude-author-automerge:findings-gate:V2 -->
<!-- claude-author-automerge:findings-gate:v3 -->
<!-- claude-author-automerge:findings-gate-v2 -->
<!-- claude-author-automerge:review:v2 -->
<!-- claude-author-automerge:findings-gate:v2 --> Flagged 1 issue inline: x
EOF
# A review lane whose MODEL opened its comment with the marker: Claude Review
# and Claude Adversarial Review post the model's text first, and a PR can
# persuade a model to write anything there (Codex pre-review round 1, P1: the
# adversarial lane posts no inline comments, so its verdict is its only
# finding). The lane's footer, which its workflow appends after the model's
# text, is what gives it away.
while IFS= read -r footer; do
  notice_fixture 2026-12-11T10:14:53Z 'github-actions[bot]' "<!-- claude-author-automerge:findings-gate:v2 -->
regression: src/worker.py:41 — the retry loop drops pending tasks

$footer"
  run_notice
  [ "$NRC" -eq 1 ] || { echo "✗ V24 a review ending in '${footer:0:40}…' hid its finding behind the marker (rc=$NRC)"; v24_fail=1; }
done <<'EOF'
<sub>Claude Review · [workflow run](https://github.com/o/r/actions/runs/1)</sub>
<sub>Claude Adversarial Review · [workflow run](https://github.com/o/r/actions/runs/2)</sub>
<sub>Model: `gpt-5.6-sol` · CLI: `codex-cli 0.158.0` · reasoning: `low`</sub>
EOF
if [ "$v24_fail" -eq 0 ]; then
  echo "✓ V24 other bots, unlisted names, lookalike openers and marker-opened reviews still count"
else
  failed=1
fi

# V25. What V24's review-lane case relies on, read from the workflows.
# (a) Each model-first lane writes the model's text as the first thing in its
#     comment and a `<sub>` footer as the last: the group that `cat`s the
#     model's file must end with `echo "<sub>`. Counted by hand, one per lane,
#     so a lane that stops matching cannot pass by matching nothing.
# (b) No gate notice writes a `<sub>` line: a notice ending in one would be
#     read as a review, and the false flag this file's V20 pins would return.
footer_groups() {  # footer_groups <file> <model-file var> -> "<ok> <total>"
  awk -v var="$2" '
    /^[[:space:]]*\{[[:space:]]*$/ { in_g=1; first=""; last=""; next }
    in_g && /^[[:space:]]*\} > "\$comment"[[:space:]]*$/ {
      if (first ~ ("^[[:space:]]*cat \"\\$" var "\"[[:space:]]*$")) {
        total++; if (last ~ /^[[:space:]]*echo "<sub>/) ok++ }
      in_g=0; next }
    in_g { if (first == "") first=$0; last=$0 }
    END { printf "%d %d\n", ok, total }
  ' "$1"
}
v25_fail=0
for spec in ".github/workflows/claude-review.yml summary" \
            ".github/workflows/claude-adversarial-review.yml verdict"; do
  read -r lane_wf lane_var <<<"$spec"
  read -r ok total <<<"$(footer_groups "$lane_wf" "$lane_var")"
  if [ "$total" -eq 1 ] && [ "$ok" -eq 1 ]; then
    echo "✓ V25 $lane_wf posts the model's \$$lane_var first and a <sub> footer last"
  else
    echo "✗ V25 $lane_wf: ${ok} of ${total} groups that open with \$$lane_var end with a <sub> footer (want 1 of 1) — a model could open with the gate's marker and hide its findings"
    v25_fail=1
  fi
done
sub_in_notices=$(awk '
  /marker="<!-- claude-author-automerge:/ { want=1; next }
  want && /^[[:space:]]*\{[[:space:]]*$/ { in_g=1; next }
  in_g && /^[[:space:]]*\} > / { in_g=0; want=0; next }
  in_g && /<sub>/ { print FNR": "$0 }
' "$WF")
if [ -z "$sub_in_notices" ]; then
  echo "✓ V25 no gate notice writes a <sub> line"
else
  echo "✗ V25 a gate notice writes a <sub> line, so the detector would read it as a review: $(tr '\n' ' ' <<<"$sub_in_notices")"
  v25_fail=1
fi
[ "$v25_fail" -eq 0 ] || failed=1

# V26. The sticky lookup in each notice step. A loose `contains(marker)`
# matched ANY comment holding the marker, so a review that quoted it (or a
# model persuaded to open with it) was PATCHed into this gate's notice: its
# footer gone, its text replaced by a 90-character excerpt, and from then on
# a body the detector leaves out, so the next run on the same head could arm
# over its finding (Codex pre-review round 2, P1). The filter is written out
# here by hand, so the workflow cannot drift from it unnoticed, and then run
# the way bash runs it. Its first-line test is the detector's GATE_NOTICE_RE
# for one name, so a notice with CRLF line ends (an edit in the browser) is
# still found and updated rather than duplicated (Codex pre-review round 3).
# A notice an older version wrote (no `:v2`) may be a review that version
# overwrote, so it is never taken over: updating it would give it the `:v2`
# that the detector leaves out (Codex pre-review round 4). A fresh notice is
# posted beside it instead.
cat > "$T/lookup.pat" <<'EOF'
--jq '.[] | select(.user.login == "github-actions[bot]" and ((.body // "") | test("^'"$marker"'(\r?\n|$)") and (test("(^|\n)<sub>[^\n]*</sub>[[:space:]]*$") | not))) | .id'
EOF
n_strict=$(grep -cF -f "$T/lookup.pat" "$WF" || true)
n_loose=$(grep -cF 'contains(\"$marker\")' "$WF" || true)
if [ "$n_strict" -eq 4 ] && [ "$n_loose" -eq 0 ]; then
  echo "✓ V26 all 4 notice lookups use the strict own-notice filter, none the loose contains(marker)"
else
  echo "✗ V26 strict lookups: $n_strict (want 4); loose contains(marker) lookups left: $n_loose (want 0)"
  failed=1
fi
# Every lookup reads every page. On a PR with an old notice in its first 30
# comments, the :v2 notice posted beside it lands on a later page, and a
# lookup of the first page alone would miss it and post again on every run
# (Codex pre-review round 4 on this change). A paginated read piped into
# `head` must end in `|| true`: under pipefail, head exiting at the first id
# kills gh mid-page (SIGPIPE) and fails the step.
read -r pag_ok pag_n <<<"$(PAT="$(cat "$T/lookup.pat")" awk '
  index($0, ENVIRON["PAT"]) {
    n++
    if (prev ~ /comments\?per_page=100" --paginate \\$/ && ($0 !~ /\| head/ || $0 ~ /\|\| true\)$/)) ok++
  }
  { prev = $0 }
  END { printf "%d %d\n", ok, n }' "$WF")"
if [ "$pag_n" -eq 4 ] && [ "$pag_ok" -eq 4 ]; then
  echo "✓ V26 all 4 notice lookups read every page, none can fail the step on SIGPIPE"
else
  echo "✗ V26 notice lookups reading every page safely: $pag_ok of $pag_n (want 4 of 4) — a :v2 notice past the first page would be posted again on every run"
  failed=1
fi
lookup_arg=$(sed -n 's/^--jq //p' "$T/lookup.pat")
v26_fail=0
while IFS= read -r marker; do
  [ -z "$marker" ] && continue
  eval "lookup_jq=$lookup_arg"
  old="${marker%:v2 -->} -->"
  picked=$(jq -n --arg m "$marker" --arg old "$old" '[
    {id: 1, user: {login: "github-actions[bot]"},
     body: "Flagged 1 issue inline: the notice reads \($m) here.\n\n<sub>Claude Review · [workflow run](u)</sub>\n"},
    {id: 2, user: {login: "github-actions[bot]"},
     body: "\($m)\nregression: src/w.py:41 - x\n\n<sub>Claude Adversarial Review · [workflow run](u)</sub>"},
    {id: 3, user: {login: "topcoder1"}, body: "\($m)\nhand-written"},
    {id: 4, user: {login: "claude[bot]"}, body: "\($m)\n- [P1] x"},
    {id: 5, user: {login: "github-actions[bot]"}, body: "\($m) trailing\nx"},
    {id: 6, user: null, body: "\($m)\nx"},
    {id: 7, user: {login: "github-actions[bot]"},
     body: "\($m)\n**Auto-merge withheld.**\n```\n    Flagged 1 issue inline: x <sub>Claude Review</sub>\n```\n- If a finding is wrong, merge manually."},
    {id: 8, user: {login: "github-actions[bot]"}, body: null},
    {id: 10, user: {login: "github-actions[bot]"}, body: "\($old)\n**Auto-merge withheld.**\n- [P1] x"},
    {id: 11, user: {login: "github-actions[bot]"}, body: "\($old)\r\n**Auto-merge withheld.**"}
  ]' | jq -r "$lookup_jq" | tr '\n' ' ')
  if [ "$picked" != "7 " ]; then
    echo "✗ V26 ${marker}: the lookup picked [${picked}] — want only 7, the gate's own notice"
    v26_fail=1
  fi
  for own in '\($m)\r\n**Auto-merge withheld.**\r\n' '\($m)'; do
    picked=$(jq -n --arg m "$marker" "[{id: 9, user: {login: \"github-actions[bot]\"}, body: \"$own\"}]" \
      | jq -r "$lookup_jq" | tr '\n' ' ')
    if [ "$picked" != "9 " ]; then
      echo "✗ V26 ${marker}: the lookup missed the gate's own notice written as [${own}] (picked [${picked}])"
      v26_fail=1
    fi
  done
done <<<"$markers"
if [ "$v26_fail" -eq 0 ]; then
  echo "✓ V26 the lookup picks only the gate's own notice for every marker (not a quoting review, a marker-opened review, a person, another bot, a same-line suffix, a null user or body, or an older version's notice), CRLF and marker-only notices included"
else
  failed=1
fi

# V27. Older versions of this workflow found their notice by a loose
# `contains(marker)`, any author and any line, so a review that quoted the
# marker could be PATCHed into a notice: marker first, the lane's footer gone.
# Such a comment stays on its PR after this ships, and a re-run of an older
# run can still write one. Its body cannot say which it was, so a marker
# without `:v2` leaves nothing out, whichever version runs the detector
# (Codex pre-review round 4). Checked with the verbatim 2026-12-11 notice in
# the 2026-12-11 conversation, and every name, LF and CRLF.
v27_fail=0
notice_fixture \
  2026-12-11T09:54:45Z 'github-actions[bot]' "$EARLY_FINDING" \
  2026-12-11T10:14:53Z 'github-actions[bot]' "$STICKY_1021"
run_notice
if [ "$NRC" -ne 1 ]; then
  echo "✗ V27 the verbatim 2026-12-11 notice, as an older version wrote it, was left out (rc=$NRC)"
  v27_fail=1
fi
for name in body-gate classifier-blocked findings-gate risk-tier; do
  for nl in $'\n' $'\r\n'; do
    notice_fixture 2026-12-11T10:14:53Z 'github-actions[bot]' \
      "<!-- claude-author-automerge:${name} -->${nl}**Auto-merge withheld.**${nl}${nl}${QUOTED}"
    run_notice
    if [ "$NRC" -ne 1 ]; then
      echo "✗ V27 an older ${name} notice ($( [ "$nl" = $'\n' ] && echo LF || echo CRLF )) was left out (rc=$NRC)"
      v27_fail=1
    fi
  done
done
n_old=$(grep -cE 'marker="<!-- claude-author-automerge:[a-z-]+ -->"' "$WF" || true)
if [ "$n_old" -ne 0 ]; then
  echo "✗ V27 $WF still writes $n_old marker(s) without :v2, which the detector counts"
  v27_fail=1
fi
if [ "$v27_fail" -eq 0 ]; then
  echo "✓ V27 an older version's notice (no :v2) counts, LF and CRLF, every name; this workflow writes no such marker"
else
  failed=1
fi

# ---------------------------------------------------------------------------
# V28-V34. A Codex comment that only asks for tests is advice.
#
# The review gate reads a [P2] item whose title asks for tests as advisory
# (review-gate-core.mjs, isTestRequest). This check holds the merge in every
# repo where that gate only reports, so the two must agree: V30, V32 and V35 run both
# on one corpus. The corpus is written out here, never built from either rule.
# ---------------------------------------------------------------------------
ACTIONS='github-actions[bot]'
FOOT='<sub>Model: `gpt-5.6-sol` · CLI: `codex-cli 0.158.0` · reasoning: `medium`</sub>
<!-- review-gate run=902 attempt=1 head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb -->'
codex_says() { printf '### Codex review\n\n%s\n\n%s' "$1" "$FOOT"; }
ASK='- [P2] Add a test for the retry path — ./src/retry.py:12-20
  No test reaches the last retry.'

expect_rc 0 "V28a one test request, the lane's REGRESSION line" "$(codex_says "$ASK

VERDICT: REGRESSION")" "$ACTIONS"
expect_rc 0 "V28b two of them" "$(codex_says "$ASK
- [P2] Assert the post-state of the cache — ./src/cache.py:7
  The test stops at the write.

VERDICT: REGRESSION")" "$ACTIONS"
expect_rc 0 "V28c the comment with CRLF line ends" "$(codex_says "$ASK

VERDICT: REGRESSION" | sed $'s/$/\r/')" "$ACTIONS"
expect_rc 0 "V28d a clean phrase beside a test request" "$(codex_says "No issues found on the other axes.

$ASK

VERDICT: REGRESSION")" "$ACTIONS"
expect_rc 0 "V28e the footer alone, from a caller without the review gate" "### Codex review

$ASK

VERDICT: REGRESSION

${FOOT%%$'\n'*}" "$ACTIONS"
expect_rc 1 "V29a a defect beside a test request" "$(codex_says "$ASK
- [P2] Close the file — ./src/a.py:1

VERDICT: REGRESSION")" "$ACTIONS"
expect_rc 1 "V29b a regression: line beside one" "$(codex_says "regression: ./src/a.py:3 - no test exercises the new error path
$ASK")" "$ACTIONS"
expect_rc 1 "V29c a defect in a test file" "$(codex_says "- [P2] Close the temporary file — ./tests/test_app.py:12-20")" "$ACTIONS"
expect_rc 1 "V29d a severity named in a test request's explanation" "$(codex_says "$ASK
  This hides a P1 token leak.")" "$ACTIONS"
expect_rc 1 "V29e the REGRESSION verdict with no item" "$(codex_says "The cache key ignores the tenant.

VERDICT: REGRESSION")" "$ACTIONS"
expect_rc 1 "V29f the same words from another bot" "$(codex_says "$ASK")" "claude[bot]"
expect_rc 1 "V29g the same words under another header" "### Another review

$ASK

$FOOT" "$ACTIONS"
expect_rc 1 "V29l a [P3] about tests under the REGRESSION verdict" "$(codex_says "- [P3] Add a test for the retry path — ./src/retry.py:12

VERDICT: REGRESSION")" "$ACTIONS"

# A clean phrase cancels a severity named mid-line or in prose, so what is left beside a
# test request must not be judged with the item's own tag already taken off.
expect_rc 1 "V29h a [P1] on a test request's line, under a clean phrase" "$(codex_says "No issues found on the other axes.

- [P2] Add a test for the retry path — ./src/a.py:1 - [P1] Close the file — ./src/b.py:2

VERDICT: REGRESSION")" "$ACTIONS"
expect_rc 1 "V29i a severity in its explanation, under a clean phrase" "$(codex_says "No issues found on the other axes.

$ASK
  This hides a P1 token leak.

VERDICT: REGRESSION")" "$ACTIONS"
# Claude Adversarial Review posts its model's text first, as the same bot: only the line
# its workflow adds last tells the two apart.
ADV='<sub>Claude Adversarial Review · [workflow run](https://github.com/o/r/actions/runs/1)</sub>'
expect_rc 1 "V29j another lane's answer under Codex's header" "### Codex review

$ASK

$ADV" "$ACTIONS"
expect_rc 1 "V29k the same, with a copy of Codex's footer above its own" "$(codex_says "$ASK")

$ADV" "$ACTIONS"
expect_rc 1 "V29m Codex's header below another text" "The retry loop never stops.

$(codex_says "$ASK")" "$ACTIONS"
expect_rc 1 "V29n more words in Codex's header" "### Codex review of the retry loop

$ASK

$FOOT" "$ACTIONS"
expect_rc 1 "V29o a second marker below Codex's footer" "$(codex_says "$ASK")
${FOOT#*$'\n'}" "$ACTIONS"

# both_read <a Codex review>: this check's exit code in $got, how many findings the
# review gate blocks on in $gate.
both_read() {
  mk_issue "$(codex_says "$1")" "$ACTIONS"
  set +e
  bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1 < /dev/null; got=$?
  set -e
  gate=$(node --input-type=module -e '
    const core = await import(process.argv[1]);
    process.stdout.write(String(core.codexBlocking(core.parseCodexItems(process.argv[2]))));
  ' "file://$PWD/.github/scripts/review-gate-core.mjs" "$1" < /dev/null)
}

# V30. The gate and this check read each title alike, over an explanation that says test.
v30_fail=0
while IFS='|' read -r blocks item; do
  [ -n "$item" ] || continue
  both_read "$item
    No test covers it."
  if [ "$got" != "$blocks" ] || [ "$gate" != "$blocks" ]; then
    echo "✗ V30 [$item]: expected $blocks, this check says $got, the review gate $gate"
    v30_fail=1
  fi
done <<'ITEMS'
0|- [P2] Add tests that reach the new branch — src/b.py:4
0|- [P2] Add tests asserting the cached state — src/b.py:4-9
0|- [P2] Add a test pinning the old format — src/d.py:1-1
0|- [P2] Add a regression test covering the retry — src/d.py:1
0|- [P2] Add an end-to-end regression test for the rollback — ./src/b.py:4-9
0|- [P2] Assert that a denied login writes no session — `src/c.py:8`
0|- [P2] Add coverage of the fallback — src/e.py:5-6
1|- [P2] Add slow integration tests to the parser — src/e.py:5-6
0|- [P2] Add the test – src/g.py:7-8
0|- [P2] Add the missing regression test for the rollback — src/b.py:4
0|- [P2] Add an Android login test for the app — src/b.py:4
0|- [P2] Add missing coverage for the fallback — src/a.py:3
1|- [P2] **Add a test for the empty input** — src/a.py:3
0|- [P2] Add a `retry` test for `load_all` — src/a.py:3
1|- [P2] Add a retry test for _the_ loop — src/a.py:3
1|- [P2] Test that `parse()` is called — src/a.py:3
1|- [P2] Add a test for the retry; utf8:3 leaks the token — src/a.py:3
1|- [P2] Add a test for the retry, which never ends — src/a.py:3
1|- [P2] Add a null test to the handler — src/a.py:3
1|- [P2] Add validation and/or tests for expired tokens — src/a.py:3
1|- [P2] Add a test for the null row and a guard for empty files — src/a.py:3
1|- [P2] `test` job skips pull requests from forks — ci.yml:3
1|- [P2] Add `test` for the release branch — ci.yml:3
1|- [P2] Test `the` credentials are accepted in production — src/a.py:3
0|- [P2] Test `the run` and `the retry` — src/a.py:3
1|- [P2] Test`load` for the empty file — src/a.py:3
0|- [P2] Test `a b c d e` on the empty file — src/a.py:3
1|- [P2] Add validation/unit tests for expired tokens — src/a.py:3
1|- [P2] Assert tenant ownership before the delete — src/a.py:3
1|- [P2] Assert the row is locked before the write — src/a.py:3
1|- [P2] Assert the row is locked prior to the write — src/a.py:3
1|- [P2] Assert that the caller owns the row — src/a.py:3
1|- [P2] Assert authorization in the handler — src/a.py:3
0|- [P2] Test tenant ownership before the delete — src/a.py:3
0|- [P2] Assert the accessor and the beforehand hook — src/a.py:3
1|- [P2] Add a test for the run and always reject missing tokens — src/a.py:3
0|- [P2] Add a test for the fix and the retry — src/a.py:3
0|- [P2] Test src/a.py on python3.12 — src/a.py:3
0|- [P2] Test the caller’s token — src/a.py:3
0|- [P2] Add  a test for the empty input — src/a.py:3
0|- [P2] Test the pre-set values and obj.update calls — src/a.py:3
1|- [P2] Test tokens **are** accepted in production — src/auth.ts:12
1|- [P2] Test tokens _are_ accepted in production — src/auth.ts:12
1|- [P2] **Test** tokens ~~are~~ accepted in production — src/auth.ts:12
1|- [P2] Test tokens are accepted in production — src/auth.ts:12
1|- [P2] Test — the retry never ends — src/a.py:3
1|- [P2] Add validation: tests for the flag — src/a.ts:3
1|- [P2] Add validation. Test for the flag — src/a.ts:3
1|- [P2] Add a check to test for expired tokens — src/a.ts:3
1|- [P2] Add cleanup between tests — tests/conftest.py:12
1|- [P2] Add RLS coverage for the invoices table — db/a.sql:3
1|- [P2] Add a test for the run and **reject missing tokens** — src/a.py:3
1|- [P2] Add a test for the run—fix the parser — src/a.py:3
1|- [P2] Add a test for the run (and fix the parser) — src/a.py:3
1|- [P2] Add a test for the run and/or fix the parser — src/a.py:3
1|- [P0] Cover the untested rollback — ./src/b.py:4-9
1|- [P1] Add a test for the retry path — src/a.py:3
1|- [P2] Add the missing authorization check to the test endpoint — src/api.ts:10
1|- [P2] Add a null check before the call in the coverage report — src/a.py:3
1|- [P2] Add a guard that keeps test routes off in production — src/auth.ts:12
1|- [P2] Add rate limiting against test accounts — src/auth.ts:12
1|- [P2] Add a null check into the test hook — src/auth.ts:12
1|- [P2] Add validation at the test endpoint — src/auth.ts:12
1|- [P2] Cover the login bypass for test accounts — src/auth.ts:12
1|- [P2] Exercise the login bypass with test accounts — src/auth.ts:12
1|- [P2] Add test endpoint authorization — src/auth.ts:12
1|- [P2] Add a test-mode check to the login route — src/auth.ts:12
1|- [P2] Add an early return if the test flag is set — src/auth.ts:12
1|- [P2] Add the missing authorization check to the admin route and tests for it — src/a.ts:3
1|- [P2] Add rate limiting to /login, and a test for it — src/auth.ts:12
1|- [P2] Add validation and tests for it — src/a.ts:3
1|- [P2] Add validation with tests — src/a.ts:3
1|- [P2] Add validation plus tests — src/a.ts:3
1|- [P2] Add validation & tests — src/a.ts:3
1|- [P2] Add validation, tests for it — src/a.ts:3
1|- [P2] Add a guard against real tests — src/a.ts:3
1|- [P2] Add validation + tests for it — src/a.ts:3
1|- [P2] Cover the login test for expired tokens — src/a.ts:3
1|- [P2] Exercise the login test for expired tokens — src/a.ts:3
1|- [P2] Cover the rollback with a test — ./src/b.py:4-9
1|- [P2] Exercise the counter in a test — src/g.py:7-8
1|- [P2] Cover the untested rollback — ./src/b.py:4-9
1|- [P2] Add testing for the old flag — src/d.py:1-1
1|- [P2] Cover what the tests skip — src/d.py:1
1|- [P2] Add a contest for new users — src/a.py:1
1|- [P2] Add a guard against test tokens — src/auth.ts:12
1|- [P2] Verify the login test for expired tokens — src/auth.ts:12
1|- [P2] Add a load_test for the run — src/a.py:1
1|- [P1] Test credentials are accepted in production — src/auth.ts:12
1|- [P2] Verify test credentials are refused in production — src/auth.ts:12
1|- [P2] Update the tests that delete live rows — src/a.py:3
1|- [P2] Fix the test that deletes live rows — src/a.py:3
1|- [P2] Restore coverage of the fallback — src/e.py:5-6
1|- [P2] Keep testing the old flag — src/d.py:1-1
1|- [P2] Add the latest contest entry — src/a.py:1
1|- [P2] Add test_mode before it ships — src/a.py:1
1|- [P2] Add the attestation check — src/a.py:1
1|- [P2] SAML assertion signature is never verified — src/login.ts:40
1|- [P2] JWT claims are asserted from a client header — src/auth.ts:12
1|- [P2] Verify the SAML assertion signature — src/login.ts:40
1|- [P2] Add SAML assertion audience validation — src/login.ts:40
1|- [P2] Reject test credentials in production — src/auth.ts:12
1|- [P2] Test-only login route is reachable in production — src/auth.ts:12
1|- [P2] Add a guard that keeps test-only routes off in production — src/auth.ts:12
1|- [P2] Assertion failures end the worker — src/a.py:3
1|- [P2] Address tests that delete live rows — src/a.py:3
1|- [P2] Tests never reach the new branch — src/a.py:3
1|- [P2] The error path is not tested — src/c.py:8
1|- [P2] Coverage amount is billed in the wrong currency — src/e.py:5-6
1|- [P2] Add a тестtest for the run — src/a.py:1
1|- [P2] Add a testтест for the run — src/a.py:1
0|* [P2] ADD A TEST — src/h.py:1
0|  - [P2] Test the fallback - src/i.py:1
0|+ [P2] Add a test — src/j.py:1
0|- [P2] Add a test for p1_count — src/k.py:1
1|- [P2] Stop leaking the token — test/coverage/assert.py:3
1|- [P2] Use the latest contest entry — src/a.py:1
1|- [P2] Rename test_mode before it ships — src/a.py:1
1|- [P2] Check the attestation signature — src/a.py:1
1|- [P2] Fix the тестtest defect — src/a.py:1
1|- [P2] Fix the testтест defect — src/a.py:1
1|- [P2] Проверка: add a test — src/a.py:1
1|- [P2] Add проверка: a test — src/a.py:1
0|- [P2] Add новый test — src/a.py:1
1|- [P2] Add a test for the run—исправить, fix the parser — src/a.py:1
1|- [P2] Add a test for the retry path
1|- [P2] Close the file — tests/my app.py:3
1|- [P2] Add a test for the retry path — src/a.py:3 and stop the loop
1|- [P2] Add a test for the 10:30 run — src/a.py:3
1|- [P2] Add a test for python:3.12 — src/a.py:3
1|- [P2] Test the switch at 02:00 — src/a.py:3
0|- [P2] Test that expired tokens are refused — src/a.py:3
0|- [P2] Test the case where the queue is empty — src/a.py:3
0|- [P2] Test when retries are due — src/a.py:3
0|- [P2] Test whether it is idempotent — src/a.py:3
0|- [P2] Test how retries are counted — src/a.py:3
0|- [P2] Test the queue is drained — src/a.py:3
0|- [P2] Test an order is refused — src/a.py:3
0|- [P2] Test where rows are kept — src/a.py:3
0|- [P2] Test if tokens are refused — src/a.py:3
0|- [P2] Test which rows are kept — src/a.py:3
0|- [P2] Assert a cookie is secure — src/a.py:3
0|- [P2] Test rollback after partial writes is atomic — src/a.py:3
0|- [P2] Assert what is logged — src/a.py:3
1|- [P2] Test credentials are accepted in production — src/auth.ts:12
1|- [P2] Assert statements are stripped under -O, skipping validation — src/v.py:9
1|- [P2] Test never runs in CI — tests/test_a.py:12
1|- [P2] Test doesn't reach the error path — tests/test_a.py:12
1|- [P2] Assert is stripped under -O — src/v.py:9
1|- [P2] Test accounts can bypass MFA — src/auth.ts:12
1|- [P2] Test tenant admin accounts have write access — src/auth.ts:12
1|- [P2] Add a test for the run; app.py:4 leaks the token — src/a.py:3
1|- [P2] Add a test for the run; bin/run:4 leaks the token — src/a.py:3
1|- [P2] Add a test for the run — Makefile:3 leaks the token — src/a.py:3
1|- [P2] Add a test for the run; Makefile:3 leaks the token — src/a.py:3
1|- [P2] Add a test for the run; .dockerignore:4 ships the key — src/a.py:3
1|- [P2] Add a test for the run; lib/utf8:4 leaks the token — src/a.py:3
1|- [P2] Add a test for the run; song.mp3:4 leaks the token — src/a.py:3
1|- [P2] Add a test for the run — step2:4 leaks the token — src/a.py:3
1|- [P2] Add a test for the run, [P1] the retry never ends — src/a.py:3
1|- [P2] Add a test for the run, regression: the retry never ends — src/a.py:3
1|- [P2] Add a test for the run, verdict: regression in the retry — src/a.py:3
1|- [P2] Test tokens is revoked at logout — src/auth.ts:12
1|- [P2] Test tokens are revoked at logout — src/auth.ts:12
1|- [P2] Test tokens was revoked at logout — src/auth.ts:12
1|- [P2] Test tokens were revoked at logout — src/auth.ts:12
1|- [P2] Test tokens has revoked at logout — src/auth.ts:12
1|- [P2] Test tokens have revoked at logout — src/auth.ts:12
1|- [P2] Test tokens had revoked at logout — src/auth.ts:12
1|- [P2] Test tokens do revoked at logout — src/auth.ts:12
1|- [P2] Test tokens does revoked at logout — src/auth.ts:12
1|- [P2] Test tokens did revoked at logout — src/auth.ts:12
1|- [P2] Test tokens can revoked at logout — src/auth.ts:12
1|- [P2] Test tokens could revoked at logout — src/auth.ts:12
1|- [P2] Test tokens may revoked at logout — src/auth.ts:12
1|- [P2] Test tokens might revoked at logout — src/auth.ts:12
1|- [P2] Test tokens must revoked at logout — src/auth.ts:12
1|- [P2] Test tokens should revoked at logout — src/auth.ts:12
1|- [P2] Test tokens will revoked at logout — src/auth.ts:12
1|- [P2] Test tokens would revoked at logout — src/auth.ts:12
1|- [P2] Test tokens cannot revoked at logout — src/auth.ts:12
1|- [P2] Test tokens never revoked at logout — src/auth.ts:12
1|- [P2] Test tokens still revoked at logout — src/auth.ts:12
1|- [P2] Test tokens not revoked at logout — src/auth.ts:12
1|- [P2] Test tokens isn't revoked at logout — src/auth.ts:12
1|- [P2] Test tokens can't revoked at logout — src/auth.ts:12
1|- [P2] Test tokens won't revoked at logout — src/auth.ts:12
1|- [P2] Test tokens won`t expire — src/auth.ts:12
1|- [P2] Test tokens can’t be revoked — src/auth.ts:12
1|- [P2] Add a test for the retry path — src/a.py:1 - [P1] Close the file — src/b.py:2
1|- [P2] Add a test for the retry path — src/a.py:1 - [p1] Close the file — src/b.py:2
1|- [P2] Close the file — tests/test_a.py:3-9 - [P3] Rename the helper — src/u.py:1
1|- [P2] Close the file — tests/a.py:3 — src/b.py:3
1|- [P2] regression: src/a.py:3 - no test covers it — src/a.py:3
ITEMS
if [ "$v30_fail" -eq 0 ]; then
  echo "✓ V30 this check and the review gate read the same titles as test requests"
else
  failed=1
fi

# V35. They read each explanation alike too.
v35_fail=0
while IFS='|' read -r blocks why; do
  [ -n "$why" ] || continue
  both_read "$(printf '%b' "- [P2] Assert the row is gone after the delete — src/a.py:3$why")"
  if [ "$got" != "$blocks" ] || [ "$gate" != "$blocks" ]; then
    echo "✗ V35 [$why]: expected $blocks, this check says $got, the review gate $gate"
    v35_fail=1
  fi
done <<'WHY'
1|\n
1|\n  Any tenant can delete the rows of another.
1|\n  The latest contest and the attestation still pass.
1|\n  The testimonial page ends the worker.
1|\n  Any tenant can delete the rows.\nNo test covers it.
0|\n  No test covers it.
0|\n  The check is untested.
0|\n  It is new.\n\n    TESTS pass without it.
0|\n  `test_delete` never reads the owner.
0|\n\tNo test covers it.
WHY
# But for a long one, on purpose: the gate keeps 2,000 characters of an explanation, and a word
# for a test further on is not among them, so it blocks what this check, which reads on, passes.
for long in "0 1900" "1 2000"; do
  both_read "- [P2] Assert the row is gone after the delete — src/a.py:3
  $(printf '%*s' "${long#* }" '' | tr ' ' x)
  No test covers it."
  if [ "$got" != 0 ] || [ "$gate" != "${long% *}" ]; then
    echo "✗ V35 test after ${long#* } characters: expected 0 here and ${long% *} at the review gate, got $got and $gate"
    v35_fail=1
  fi
done
if [ "$v35_fail" -eq 0 ]; then
  echo "✓ V35 this check and the review gate read an explanation alike"
else
  failed=1
fi

# V32. They read what stands beside a test request alike too: each holds on any sign
# of another problem, however Codex wrote it, as each did before test requests became
# advice. Every line goes between a test request and VERDICT: REGRESSION.
v32_fail=0
while IFS='|' read -r blocks beside; do
  [ -n "$beside" ] || continue
  both_read "$ASK
$(printf '%b' "$beside")

VERDICT: REGRESSION"
  if [ "$got" != "$blocks" ] || [ "$gate" != "$blocks" ]; then
    echo "✗ V32 [$beside]: expected $blocks, this check says $got, the review gate $gate"
    v32_fail=1
  fi
done <<'BESIDE'
1|I found one regression: the retry loop never stops when the server answers 429.
1|I found one **regression**: the retry loop never stops when the server answers 429.
1|Regressions: the retry loop never stops when the server answers 429.
1|--- The retry loop never stops.
1|(iii) The retry loop never stops.
1|**1.** The retry loop never stops.
1|**1**. The retry loop never stops.
1|xviii. The retry loop never stops.
1|1.2. The retry loop never stops.
1|(#2) The retry loop never stops.
1|4: The retry loop never stops.
1|(1). The retry loop never stops.
1|1a) The retry loop never stops.
1|1234567890. The retry loop never stops.
1|(**1**) The retry loop never stops.
1|(**a**) The retry loop never stops.
1|[__2__] The retry loop never stops.
1|**(**3**)** The retry loop never stops.
1|`(4)`. The retry loop never stops.
1|(_iv_). The retry loop never stops.
1|aa) The retry loop never stops.
1|(ab) The retry loop never stops.
1|ac. The retry loop never stops.
1|(first) The retry loop never stops.
1|one) The retry loop never stops.
1|dccclxxxviii. The retry loop never stops.
1|-> The retry loop never stops.
1|=> The retry loop never stops.
1|**•** The retry loop never stops.
1|  _-_ The retry loop never stops.
1|`-` The retry loop never stops.
1|### • The retry loop never stops.
1|### 1. The retry loop never stops.
1|  `src/b.py:3` leaks the token.
1|  **`src/b.py:3`** leaks the token.
1|  `src/b.py`:3 leaks the token.
0|  The run at 10:30 on python:3.12 is slow.
1|One regression: src/b.py:3 - the retry never stops
1|One regression\n: the retry loop never stops when the server answers 429.
1|Two problems; regression: src/b.py:3 - drops the auth header
1|regression: the retry loop never stops when the server answers 429
1|regression: `fetchAll()` now returns None on a timeout
1|> **Regression:** drops the auth header
1|Verdict:\nregression: src/b.py:3 - drops the auth header
1|VERDICT: REGRESSION - the retry loop never stops
1|**Verdict:** regression, the retry loop never stops
1|**Verdict**: regression, the retry loop never stops
1|Verdict:\nregression, the retry loop never stops
1|Flagged 2 confirmed issues.
1|P0: the retry loop never stops when the server answers 429.
1|__P0__ The retry loop never stops when the server answers 429.
1|__P1__ The retry loop never stops when the server answers 429.
1|_P2_ The retry loop never stops when the server answers 429.
1|Two P1s: the retry loop never stops when the server answers 429.
1|P1-high: the retry loop never stops when the server answers 429.
1|P1\xef\xb8\x8f\xe2\x83\xa3 The retry loop never stops when the server answers 429.
1|- **P1** The retry loop never stops when the server answers 429.
1|- **P1** Close the file on the error path — src/b.py:3-4
1|1. [P1] Close the file on the error path — src/b.py:3-4
1|[P1] Close the file on the error path — src/b.py:3-4
1|+ [P2] Close the file on the error path — src/b.py:3-4
1|- Close the file on the error path — src/b.py:3-4
1|- Close the file on the error path\n  src/b.py:3-4
1|- The retry loop never stops when the server answers 429.
1|  * The retry loop never stops when the server answers 429.
1|\t+\tThe retry loop never stops when the server answers 429.
1|1. The retry loop never stops when the server answers 429.
1|  12) The retry loop never stops when the server answers 429.
1|• The retry loop never stops when the server answers 429.
1|> - The retry loop never stops when the server answers 429.
1|- [P3] Rename the helper
1|- [P2]\n  Add a rollback test — src/c.py:4
1|The file opened at src/b.py:3 is never closed.
1|x:12 never closes the file.
1|- [P3] regression: src/a.py:3 - drops the header — src/a.py:3
1|- [P3] VERDICT: REGRESSION — src/a.py:3
1|- [P2] Add a test — src/a.py:1\r  No test covers it.\rregression: src/b.py:3 - drops the auth header — src/b.py:3
1|  No test reaches it.\r- Close the file on the error path — src/b.py:3
0|- [P2] Add a rollback test — src/c.py:4\n  No test covers it.
0|-[P2] Add a rollback test — src/c.py:4\n  No test covers it.
0|- [P3] Rename the helper — src/u.py:1
0|  The loop at src/retry.py:14 runs three times.
0|  Nothing reads p1_count, max_p2, p2sh or STAGE_P0_END.
0|> The retry loop is new.
0|The retry looks right, but it has no regression test.
0|No issues found on the other axes.
0|**verdict: regression**.
0|**Verdict**: **regression**
BESIDE
if [ "$v32_fail" -eq 0 ]; then
  echo "✓ V32 this check and the review gate read what stands beside a test request alike"
else
  failed=1
fi

# V33. The verdict a review gives itself changes neither: a clean one, or none, clears
# nothing that stands beside a test request.
v33_fail=0
for verdict in 'VERDICT: CLEAN' ''; do
  for beside in '0|The retry is new.' '1|- The retry loop never stops when the server answers 429.'; do
    both_read "$ASK
${beside#*|}

$verdict"
    if [ "$got" != "${beside%%|*}" ] || [ "$gate" != "${beside%%|*}" ]; then
      echo "✗ V33 [$beside] under [$verdict]: this check says $got, the review gate $gate"
      v33_fail=1
    fi
  done
done
if [ "$v33_fail" -eq 0 ]; then
  echo "✓ V33 a review's own verdict clears nothing beside a test request"
else
  failed=1
fi

# V31. The new patterns stay linear. jq's regex engine gives up on a pattern that
# backtracks too far, and the check then judges nothing: a finding under hostile
# text must still count (see V8). A [P1] would settle it before they run, and so would
# more than 20,000 characters.
for filler in "$(printf '%*s' 19000 '')" "$(printf 'a — %.0s' {1..4500})" "$(printf 'a:1%.0s' {1..6000})" "$(printf ':%019000d' 0)" \
  "regression$(printf '%*s' 19000 '' | tr ' ' '*')" "verdict:$(printf '%*s' 19000 '')" "$(printf 'verdict: regression %.0s' {1..900})"; do
  expect_rc 1 "V31 a defect after a hostile item line of ${#filler} characters" "$(codex_says "- [P2] test ${filler}x
- [P2] Close the file — src/a.py:1")" "$ACTIONS"
done
expect_rc 1 "V31 a defect after an item that opens like a request, with 4000 words" "$(codex_says "- [P2] Add $(printf 'x %.0s' {1..4000})x — src/b.py:1
- [P2] Close the file — src/a.py:1")" "$ACTIONS"
expect_rc 1 "V31 a defect after an item with 19000 blanks before its title" "$(codex_says "- [P2]$(printf '%*s' 19000 '')x
- [P2] Close the file — src/a.py:1")" "$ACTIONS"
for tail in "<sub>Model: $(printf '</sub> %.0s' {1..2700})x" "<sub>Model: x</sub>$(printf '%*s' 19000 '')x" \
  "$(printf '<sub>Model: x</sub>\n%.0s' {1..900})x" "<sub>Model: x</sub>
$(printf '<!-- review-gate -->\n%.0s' {1..900})x" \
  "<sub>Model: $(printf '</sub><!-- review-gate %.0s' {1..400})$(printf '%*s' 9000 '' | tr ' ' '-')"; do
  expect_rc 1 "V31 a defect above a hostile footer of ${#tail} characters" "### Codex review

$ASK
- [P2] Close the file — src/a.py:1

$tail" "$ACTIONS"
done
# And if jq does give up, the check says so: silence would read as clean. An older pattern, the
# `regression:` marker's, still gives up on a line like this one, with a finding below it.
mk_issue "No issues found on the other axes.
$(printf '%*s' 6000 '' | tr ' ' '*')$(printf '**regression:**%.0s' {1..200})
regression: src/a.py:3 - the retry loop never stops" "$ACTIONS"
set +e
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1 < /dev/null; got=$?
set -e
if [ "$got" -ne 0 ]; then
  echo "✓ V34 a finding below a line that stops jq is never clean"
else
  echo "✗ V34 a finding below a line that stops jq reads as clean"
  failed=1
fi
# The same for a comment no pattern can read.
jq -n '[{created_at:"2026-01-01T01:00:00Z",user:{login:"claude[bot]"},body:"**P1** Close the file"},
  {created_at:"2026-01-01T01:00:00Z",user:{login:"claude[bot]"},body:5}]' > "$FX/issue.json"
set +e
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1 < /dev/null; got=$?
set -e
if [ "$got" -eq 2 ]; then
  echo "✓ V34 comments jq cannot judge are an error, never clean"
else
  echo "✗ V34 comments jq cannot judge: expected exit 2, got $got"
  failed=1
fi
# Until a newer commit: it leaves the comment behind, as it does any finding.
cp "$FX/meta.json" "$T/meta.was"
echo '{"merged_at": null, "last_commit": "2026-01-01T02:00:00Z"}' > "$FX/meta.json"
set +e
bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1 < /dev/null; got=$?
set -e
cp "$T/meta.was" "$FX/meta.json"
if [ "$got" -eq 0 ]; then
  echo "✓ V34 a newer commit clears that error"
else
  echo "✗ V34 the same comments before a newer commit: expected exit 0, got $got"
  failed=1
fi

# V36. Codex reviews of more than 20,000 characters in all since the last commit hold unread,
# those on every page of comments counted together. Each review here only asks for a test.
# $1 = expected rc, $2 = case name, then one page of comments per argument: the lengths of its
# reviews, `old:` before one posted before the last commit.
expect_long() {
  local want="$1" why="$2" got page
  shift 2
  for page in "$@"; do
    jq -n --arg body "$(codex_says "$ASK@fill@")" --arg sizes "$page" --arg login "$ACTIONS" '
      ($body | split("@fill@")) as [$top, $foot]
      | [$sizes | split(" ")[] | ltrimstr("old:") as $n
         | {created_at: (if $n == . then "2026-01-01T01:00:00Z" else "2020-01-01T00:00:00Z" end), user: {login: $login},
            body: ($top + " " * (($n | tonumber) - ($top + $foot | length)) + $foot)}]'
  done > "$FX/issue.json"
  set +e
  bash "$CHECKER" --fixture "$FX" o/r 1 >/dev/null 2>&1 < /dev/null; got=$?
  set -e
  if [ "$got" -eq "$want" ]; then
    echo "✓ V36 $why"
  else
    echo "✗ V36 $why: expected exit $want, got $got"
    failed=1
  fi
}
expect_long 0 "20,000 characters in one review are read" 20000
expect_long 1 "one more, and it holds" 20001
expect_long 0 "20,000 characters on two pages are read" 10000 10000
expect_long 1 "one more on the second page, and they hold" 10000 10001
expect_long 1 "one more on the first page, and they hold" "5000 5001" 10000
expect_long 0 "a review from before the last commit does not count" "old:15000 10000" 10000

echo
if [ "$failed" -ne 0 ]; then
  echo "FAILED — see ✗ lines above"
  exit 1
fi
echo "all findings-gate cases passed"
