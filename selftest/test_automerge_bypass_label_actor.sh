#!/usr/bin/env bash
# Behavioral test: the risk bypass label (`risk_bypass_label`, default
# auto-merge-approved) counts only when a PERSON applied it, and only for
# the head that person saw, in claude-author-automerge.yml's Option A step,
# its risk-tier revoke, and the label re-check its arm step runs right
# before arming.
#
# Why (CI security review, 2026-12-08): the label is a person's "I read
# it", but any account with issues or pull-requests write can apply it,
# the unattended builder's GitHub App (account type Bot) and any workflow
# token among them. Option A read it from the event payload and counted it
# whoever applied it, so the builder could release the risk tier on its
# own PR; the risk-tier revoke re-read the live labels and stood down on
# the label alone, so a bot's label also kept a standing arm alive. Both
# now read the PR's timeline, every page, and count the label only when
# the newest event that added or removed it is an add by an account of
# type User.
#
# Codex round 1 (2026-12-08) tightened that: the add must postdate the
# push of the PR's head (read from the head branch's activity log, server
# time) and every head change the timeline shows; label names match in any
# case; same-second ties go by event id; the timeline is read 100 events a
# page, at most 30 pages; the steps have timeouts; and the arm step reads
# the hold and the bypass again after the quiet wait, since a label a
# workflow token changes during that wait starts no new run.
#
# The steps' bash is EXTRACTED from the workflow YAML (the shipped script,
# not a mirrored copy) and run against a stubbed `gh`. LABELS_JSON is the
# event payload's label list, which Option A used to read; the cases pass
# it so they show the payload no longer decides. Unless a case says
# otherwise, the head was pushed at 08:00, before every label event.
#
#   Option A (bypass_label):
#    1. applied by a person ⇒ bypass=1, also when the event payload
#       predates the label.
#    2. applied by a GitHub App or github-actions[bot] (type Bot), or with
#       no actor ⇒ bypass=0, also when the label is in the payload.
#    3. re-added by a bot after a person's add ⇒ bypass=0; re-added by a
#       person after a bot's add ⇒ bypass=1.
#    4. the deciding event on page 2 of the timeline, both ways round.
#    5. same-second ties: a bot's removal and a person's re-add with no ids
#       ⇒ 0 (order unknown); ordered by ids ⇒ the later decides; a person's
#       removal and re-add with no ids ⇒ 1 (persons only: by position).
#    6. only the configured name counts, in any case: a bot's re-add under
#       another case ⇒ 0; near-miss names do not vouch for a bot's label,
#       with a CONTROL that loosens the match to contains(); near-miss
#       names on the PR (a case variant included: the presence check stays
#       exact, the safe side for a bypass) ⇒ 0 without a timeline read.
#    7. labels or timeline unreadable after 3 attempts, a timeline jq
#       cannot read, or a reply of the wrong shape ⇒ bypass=0 and exit 0
#       (the risk scan then decides; the step never fails the job); a read
#       that recovers on a retry counts.
#    8. label not on the PR ⇒ bypass=0 without a timeline read; input empty
#       ⇒ bypass=0 without any call.
#    9. bound to the head: an add older than the head's push, a later
#       force push, restored branch or commit date ⇒ 0; an older commit ⇒
#       1; a push time unreadable after 3 attempts, or an activity entry
#       naming another commit ⇒ 0; a read that recovers ⇒ 1.
#   10. a timeline past 30 pages of 100 ⇒ 0; 30 pages ⇒ read.
#
#   Risk-tier revoke (risk_revoke), for a label that landed after Option A
#   read the labels:
#   11. applied by a person after the push ⇒ the revoke stands down, also
#       when ids order a same-second bot removal before the re-add.
#   12. applied or re-added by a bot (under any case), the deciding bot
#       event on page 2, an add older than the head's push, an unreadable
#       timeline or push time ⇒ the arm is disarmed.
#
#   Arm step (arm), the re-check after the quiet wait:
#   13. nothing changed ⇒ arms.
#   14. the hold label landed (in any case), a bot removed it, or a person
#       turned auto-merge off ⇒ exits 1 without arming (the always() error
#       revoke disarms); a github-actions[bot] disable does not stop it.
#   15. an arm resting on the bypass label: the label gone, re-added by a
#       bot, or older than the head's push ⇒ exits 1 without arming; an arm
#       that does not rest on it is not re-judged by it.
#   16. labels, timeline or push time unreadable ⇒ exits 1 without arming.
#   17. a bot's earlier arm that only the automerge_pat could remove: that
#       disarm is recorded as the PAT's user, so the re-read comes before it
#       (read after, it would take this run's own disable for a person's)
#       ⇒ arms.
#
#   Codex round 3 (2026-12-08):
#   18. the run's own trigger (Option A and the arm step): started by a
#       bot's add of the label (in any case) while the timeline shows only a
#       person's earlier add ⇒ 0, not armed (a timeline that does not show
#       the event that started the run is stale); started by a person's add
#       it shows, or by a bot's add of another label ⇒ 1.
#   19. the arm step reads the labels again after every other read: an
#       approval a person withdraws, a hold label a workflow token adds (in
#       any case), or one a workflow token adds and an app removes, while it
#       reads the base ⇒ exits 1 without arming.
#
#   Codex round 4 (2026-12-08): every gate a person, an app or a workflow
#   token can change while the arm step runs is judged once more in one
#   last read, after the step's last slow read, with nothing slow between
#   it and the arm call.
#   20. while the step reads the head's push time (the bypass verdict's
#       activity-log read, which before round 4 ran after the step's "last"
#       labels and timeline read): an approval a person withdraws, a hold
#       label a workflow token adds, an approval an app removes and adds
#       again, a hold label a workflow token adds and an app removes, or a
#       person's disable ⇒ exits 1 without arming; a comment ⇒ arms
#       (control).
#   21. a person's disable while the step reads the base, for an arm that
#       does not rest on the bypass ⇒ exits 1 without arming.
#   22. a retarget, or a body edit, while the step reads the body (after
#       its base and body checks) ⇒ stands down and disarms; the body the
#       gates judged on the same base ⇒ arms (control).
#   23. the last read fails (the PR read, a PR with no base or no label
#       list, the timeline read) ⇒ exits 1 without arming; on a two-page
#       timeline: nothing changed ⇒ arms (control); a disable that lands on
#       a new third page ⇒ not armed, two comments ⇒ arms (control); an
#       entry inserted on page 1, or one deleted there (entries move across
#       the page the last read starts at) ⇒ exits 1 without arming.
#
#   Codex round 5 (2026-12-08): the last read starts at the last page the
#   first read saw entries on, not at an empty last page.
#   24. exactly 200 events whose page 2 names a page 3 that comes back
#       empty: nothing changed ⇒ arms (control); two comments deleted from
#       page 1 and the approval removed and re-added by an app, which keeps
#       the total at 200 and page 3 empty ⇒ exits 1 without arming. Both
#       read page 3. 24b. 60 entries on page 1, which names a page 2 that
#       comes back empty (its entries invisible to the token): nothing
#       changed ⇒ arms (control); an app's removal and re-add of the
#       approval served on page 1 ⇒ exits 1 without arming.
#   25. a timeline with no entry when the step first read it, which gains
#       one ⇒ exits 1 without arming; one that stays empty ⇒ arms
#       (control).
#
#   Codex round 6 (2026-12-08): the last read cannot see an event that sorts
#   before a commit dated in the future, and an entry the jq programs cannot
#   read was skipped.
#   26. 200 events with 197 commits dated in 2030: two comments deleted and
#       an app's removal and re-add of the approval placed before the
#       commits, which leaves the page the last read starts at unchanged ⇒
#       exits 1 without arming; so does the same timeline with nothing
#       changed, a commit dated in 2030 for an arm that does not rest on the
#       bypass, a commit dated the second the step read the API's clock, and
#       a clock that cannot be read. Controls: commits dated before the
#       clock, one second before it ⇒ arms. The clock is read right before
#       the full read, with no call between them.
#   27. an entry that is not a timeline event ({}), a label event with no
#       label name or with a time that is not a UTC time, in the full read or
#       landing before the last read ⇒ exits 1 without arming; a label event
#       with no actor reads, and counts as not a person's.
#
#   Codex round 7 (2026-12-09): the readers stopped at the first page of
#   fewer than 100 entries, but a short page can have a page after it. A
#   read now ends only on a page whose Link header names no next page.
#   28. a short page 1 with a next page that holds an app's removal and
#       re-add ⇒ no bypass, and not armed; with a comment there ⇒ arms
#       (control). A short page 30 that still has a next page ⇒ no bypass
#       (the read fails at its cap). An app's removal and re-add on a new
#       page after the full read's short page 1 ⇒ exits 1 without arming;
#       three new pages, the last read's third with a next page ⇒ exits 1
#       without arming (the read fails at its cap). A full page 2 with no
#       Link header, a Link header that does not parse, or a next page that
#       skips one, names another PR's timeline or has another page size ⇒
#       no bypass (control: a next link to page 2 of this PR's timeline, 100
#       a page ⇒ counts). Exactly 100 events with no Link header ⇒ one
#       page read (control). A label event with an empty label name, or an
#       entry with an empty event name ⇒ exits 1 without arming.
#
#   Drift guard: every copy of the shared definitions is the same text (the
#   newest_label_touch jq program, timeline_page, read_timeline, head_pushed_at,
#   bypass_verdict, in claude-author-automerge.yml's steps and in
#   safe-paths-automerge.yml, and newest_label_touch in README.md's rollout
#   audit; timeline_page's entry check beside the audit's timeline_entries
#   (Codex round 8, 2026-12-09); the hold step's human-disable jq beside the
#   arm step's;
#   read_timeline_tail, the timeline_changes jq program and server_time in
#   both arm steps), with negative controls that edit one copy.
#
# Structural pins: Option A no longer reads the event payload's labels; the
# always() error revoke counts a failed Option A step and a failed arm
# step; the steps that read the timeline have timeouts; every step that
# holds newest_label_touch maps the three trigger variables, with a
# negative control; and (round 4) in both workflows' arm steps, nothing
# slow sits between the last read and the arm call, with a positive control
# (the probe finds the slow reads before it) and a negative one (a retry
# planted after it).
#
# The hold label's person-only removal is pinned by
# selftest/test_automerge_hold_gate.sh, safe-paths' bypass check by
# selftest/test_safe_paths_risk_tier_hold.sh.
#
# Run from the repo root:
#   bash selftest/test_automerge_bypass_label_actor.sh
set -euo pipefail

WF=.github/workflows/claude-author-automerge.yml
SP=.github/workflows/safe-paths-automerge.yml
failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# ---------------------------------------------------------------------------
# 0a. Extract the three steps' run blocks — the shipped bash.
# ---------------------------------------------------------------------------
extract_run() { # <step name> <output file>
  awk -v name="      - name: $1" '
    $0 == name { in_step=1; next }
    in_step && /^        run: \|/ { in_run=1; next }
    in_run {
      if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print }
      else { exit }
    }
  ' "$WF" > "$2"
}
extract_run "Check risk bypass label (Option A)" "$T/optiona.sh"
extract_run "Revoke auto-merge if risk-tier blocked" "$T/revoke.sh"
extract_run "Enable auto-merge" "$T/arm.sh"
for f in optiona revoke arm; do
  if ! grep -q 'BYPASS_LABEL' "$T/$f.sh" || ! grep -q 'GITHUB_OUTPUT' "$T/$f.sh"; then
    echo "✗ could not extract the $f run block from $WF"
    exit 1
  fi
  if grep -q '${{' "$T/$f.sh"; then
    echo "✗ the $f run block contains \${{ }} interpolation — untestable standalone and an injection-risk pattern"
    failed=1
  fi
done
echo "✓ extracted Option A ($(wc -l < "$T/optiona.sh" | tr -d ' ') lines), the risk-tier revoke ($(wc -l < "$T/revoke.sh" | tr -d ' ')) and the arm step ($(wc -l < "$T/arm.sh" | tr -d ' '))"

# ---------------------------------------------------------------------------
# 0b. Structural pins.
# ---------------------------------------------------------------------------
step_header() { # <workflow> <step name> → the step's lines before its run block
  awk -v name="      - name: $2" '$0 == name { f = 1; next } f && /^        run: \|/ { exit } f' "$1"
}
if grep -q 'github.event.pull_request.labels' \
    <<<"$(awk '/^      - name: Check risk bypass label \(Option A\)$/ { f = 1; next } f && /^      - name:/ { exit } f' "$WF")"; then
  echo "✗ Option A still reads the event payload's labels — the payload neither says who applied a label nor shows one applied after the event"
  failed=1
else
  echo "✓ Option A reads the live labels, not the event payload"
fi
error_revoke=$(awk '/^      - name: Revoke auto-merge if gates errored$/ { f = 1 } f && /^        env:/ { exit } f' "$WF")
for s in bypass_label arm; do
  if grep -qF "steps.$s.outcome == 'failure'" <<<"$error_revoke"; then
    echo "✓ the error revoke counts a failed $s step"
  else
    echo "✗ the error revoke does not count steps.$s.outcome == 'failure' — a failed $s step leaves a standing arm"
    failed=1
  fi
done
for pair in "$WF|Check manual hold" "$WF|Check risk bypass label (Option A)" \
  "$WF|Revoke auto-merge if risk-tier blocked" "$WF|Enable auto-merge" \
  "$SP|Check if every changed file is in a safe path" "$SP|Re-read the bypass label before the arm" \
  "$SP|Enable auto-merge"; do
  wf=${pair%%|*}; step=${pair#*|}
  if grep -qE '^        timeout-minutes: [0-9]+$' <<<"$(step_header "$wf" "$step")"; then
    echo "✓ '$step' has a timeout (a hung timeline read fails it, leaving the revoke its time)"
  else
    echo "✗ '$step' in $wf has no timeout-minutes — a hung timeline read runs to the 6-hour job default"
    failed=1
  fi
done
# newest_label_touch checks the timeline against the event that started the
# run (Codex round 3), read from three env mappings. A step that holds the
# program without them judges every timeline as if no label event started
# the run, so a stale one passes. Prints each such step, and the count of
# steps that hold the program.
trigger_env_gaps() { # <workflow>...
  awk '
    function check() {
      if (holds) { n++; if (!(a && l && t)) print where ": " name }
    }
    FNR == 1 { check(); holds = 0 }
    /^      - name: / { check(); where = FILENAME; name = substr($0, 15); holds = a = l = t = 0; next }
    index($0, "newest_label_touch='"'"'") { holds = 1 }
    $0 == "          TRIGGER_ACTION: ${{ github.event.action }}" { a = 1 }
    $0 == "          TRIGGER_LABEL: ${{ github.event.label.name }}" { l = 1 }
    $0 == "          TRIGGER_SENDER_TYPE: ${{ github.event.sender.type }}" { t = 1 }
    END { check(); print "holders=" n }
  ' "$@"
}
gaps=$(trigger_env_gaps "$WF" "$SP")
if [ "$gaps" = "holders=7" ]; then
  echo "✓ all 7 steps that hold newest_label_touch map the run's trigger"
else
  echo "✗ trigger env mappings: want every one of 7 steps to map them, got:"
  printf '%s\n' "$gaps" | sed 's/^/    /'
  failed=1
fi
# Codex round 4: the last read before the arm comes after the step's last
# slow read, and nothing slow sits between it and the arm call: no retry,
# no sleep, no paginated read, no full timeline read, no push-time read.
# Each workflow's region runs from its last read to its arm call, and must
# hold that read (the timeline's newest pages, and the PR); the same probe
# over the lines before it must find the slow reads (a positive control in
# the same step: a probe that finds nothing anywhere proves nothing).
awk -v name="      - name: Enable auto-merge" '
  $0 == name { in_step=1; next }
  in_step && /^        run: \|/ { in_run=1; next }
  in_run { if ($0 ~ /^          / || $0 == "") { sub(/^          /, ""); print } else { exit } }
' "$SP" > "$T/sp-arm.sh"
slow='(^|[^_[:alnum:]])(retry|sleep|bypass_verdict|head_pushed_at) |read_timeline "|--paginate'
last_read_check() { # <script> <the line that starts the last read> <its PR read>; prints why it fails
  local region before
  region=$(awk -v start="$2" 'index($0, start) { f = 1 } f { print } f && index($0, "gh pr merge --auto") { exit }' "$1")
  before=$(awk -v start="$2" 'index($0, start) { exit } { print }' "$1")
  if [ -z "$region" ] || ! grep -qF 'gh pr merge --auto' <<<"$region"; then
    echo "no last read before the arm (the line '$2' followed by the arm call)"
  elif ! grep -qF 'read_timeline_tail "' <<<"$region" || ! grep -qF -- "$3" <<<"$region"; then
    echo "the last read before the arm does not read the timeline's newest pages and the PR"
  elif grep -qE "$slow" <<<"$region"; then
    echo "something slow sits between the last read and the arm call: $(grep -E "$slow" <<<"$region" | tr -s ' ' | head -3 | tr '\n' ' ')"
  elif [ "$(grep -oE "$slow" <<<"$before" | sed 's/^[^a-z-]*//' | sort -u | wc -l | tr -d ' ')" -lt 2 ]; then
    echo "the probe found too few slow reads before the last read — it may find nothing at all (positive control)"
  fi
}
for pair in "arm.sh|pr_now=\$(|curl -fsSL" "sp-arm.sh|# The fast read, after every slow one.|--jq '.labels[].name'"; do
  script=${pair%%|*}; rest=${pair#*|}; start=${rest%%|*}; pr_read=${rest#*|}
  why=$(last_read_check "$T/$script" "$start" "$pr_read")
  if [ -n "$why" ]; then
    echo "✗ $script: $why"
    failed=1
  else
    echo "✓ $script: nothing slow between the last read and the arm call (the probe finds the slow reads before it)"
  fi
done
sed 's/newest=$(read_timeline_tail /newest=$(retry read_timeline_tail /' "$T/arm.sh" > "$T/arm-slow.sh"
if cmp -s "$T/arm.sh" "$T/arm-slow.sh"; then
  echo "✗ negative control: could not plant a retry in the arm step's last read"
  failed=1
elif [ -z "$(last_read_check "$T/arm-slow.sh" 'pr_now=$(' 'curl -fsSL')" ]; then
  echo "✗ negative control: a retry planted in the arm step's last read passed the pin"
  failed=1
else
  echo "✓ negative control: a retry planted in the arm step's last read fails the pin"
fi
grep -vxF '          TRIGGER_SENDER_TYPE: ${{ github.event.sender.type }}' "$SP" > "$T/sp-no-trigger.yml" || true
if [ "$(trigger_env_gaps "$WF" "$T/sp-no-trigger.yml" | grep -c ': ' || true)" -eq 3 ]; then
  echo "✓ negative control: safe-paths without its TRIGGER_SENDER_TYPE mappings fails the pin (3 steps)"
else
  echo "✗ negative control: the trigger env pin did not name safe-paths' 3 steps without TRIGGER_SENDER_TYPE"
  failed=1
fi

# ---------------------------------------------------------------------------
# 0c. Stubs. `gh` dispatches on argv and logs every call; `sleep` no-ops the
#     retry backoffs; `curl` answers the arm step's PR reads (its body
#     re-read and its last read before the arm): the base, the description
#     and the labels, from the same state as `gh`. Knobs (env):
#       STUB_LABELS              — newline-separated live label names
#       STUB_LABELS_FAIL_TIMES   — first N label reads fail (HTTP-500 shape)
#       STUB_TIMELINE_FILE       — the timeline's pages, one JSON array
#                                  each, or garbage. A `page=N` call gets
#                                  the Nth value (`[]` past the last; page
#                                  1 of a file jq cannot read gets its raw
#                                  bytes, of an empty file nothing); a call
#                                  with no page gets the whole file, as the
#                                  `--paginate` read before round 1 did.
#       STUB_TIMELINE_FAIL_TIMES — first N timeline reads fail
#       STUB_ACTIVITY_TIME       — when the head branch's newest activity
#                                  entry says it moved (default 08:00; an
#                                  empty value is served as "timestamp": "")
#       STUB_ACTIVITY_AFTER      — the commit that entry names (default
#                                  this run's head)
#       STUB_ACTIVITY_FAIL_TIMES — first N activity reads fail
#       STUB_HEAD                — the live head the revoke's ownership
#                                  check reads (this run's head: proceed)
#       STUB_CLOCK               — the Date header of the rate-limit read
#                                  the arm step takes the API's clock from
#                                  (default Tue, 01 Dec 2026 10:00:00 GMT,
#                                  after every fixture event)
#       STUB_CLOCK_FAIL          — non-empty: that read fails
#     and files in $STUB_DIR:
#       bot_arm          — present: a bot armed the PR earlier;
#                          github-actions[bot]'s disable leaves it on, the
#                          automerge_pat's removes it and adds that user's
#                          auto_merge_disabled event to the timeline
#       hook-<point>     — actions, one a line, that land while the stub
#                          serves the first read at <point>, after its
#                          answer: base (the base read), activity (the
#                          push-time read) or curl (a PR read with curl).
#                          withdraw: a person removes the bypass label.
#                          hold: a workflow token adds the hold label, as
#                          Manual-Merge. hold_cycled: a workflow token adds
#                          it and an app removes it. readd: an app removes
#                          the bypass label and adds it again. disable: a
#                          person turns auto-merge off. comment: a person
#                          comments. insert_early: a person's disable lands
#                          at the top of the timeline (as commits dated in
#                          the future put a new event before them).
#                          delete_early: the timeline's first entry is
#                          deleted. delete_comments: its first two comments
#                          are deleted. readd_early: an app removes the
#                          bypass label and adds it again, both events
#                          placed before the first commit (as commits dated
#                          in the future put new events before them).
#                          malformed: an entry that is not a timeline event
#                          ({}) lands. retarget: the base becomes release/x.
#                          edit_body: the description changes. The timeline
#                          is re-paged 100 to a page after every change, as
#                          GitHub pages it.
#       timeline-fail-at, curl-fail-at — read numbers (one a line) of the
#                          timeline or curl reads that fail
#       curl-drop-at     — "<read number> <field>" lines: that curl read
#                          answers without the field
# ---------------------------------------------------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/hooks.sh" <<'STUB'
bump() { local f="$1" n; n=$(cat "$f" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$f"; echo "$n"; }
# The live labels: STUB_LABELS, less a withdrawn bypass label, plus a hold
# label a workflow token added.
current_labels() {
  if [ -e "$STUB_DIR/withdrawn" ]; then
    printf '%s\n' "${STUB_LABELS:-}" | grep -vxF -- "$RISK_BYPASS_LABEL" || true
  else
    printf '%s\n' "${STUB_LABELS:-}"
  fi
  if [ -e "$STUB_DIR/held" ]; then echo Manual-Merge; fi
}
# repage: the timeline's events on stdin, written back 100 to a page.
repage() {
  jq -cs '. as $all | if length == 0 then [] else range(0; length; 100) | $all[.:. + 100] end' \
    > "$STUB_TIMELINE_FILE.next"
  mv "$STUB_TIMELINE_FILE.next" "$STUB_TIMELINE_FILE"
}
tl_add() { { jq -c '.[]' "$STUB_TIMELINE_FILE"; printf '%s\n' "$@"; } | repage; }
# lev <labeled|unlabeled> <label> <login> <type> <HH:MM:SS> <id>
lev() {
  jq -cn --arg e "$1" --arg l "$2" --arg a "$3" --arg ty "$4" --arg t "2026-12-01T${5}Z" --argjson id "$6" \
    '{event: $e, label: {name: $l}, actor: {login: $a, type: $ty}, created_at: $t, id: $id}'
}
fire() { # <point>: the actions listed for it land, once
  local f="$STUB_DIR/hook-$1" action n
  [ -e "$f" ] || return 0
  mv "$f" "$f.fired"
  while IFS= read -r action; do
    case "$action" in
      withdraw)
        : > "$STUB_DIR/withdrawn"
        tl_add "$(lev unlabeled "$RISK_BYPASS_LABEL" topcoder1 User 09:45:00 45)" ;;
      hold)
        : > "$STUB_DIR/held"
        tl_add "$(lev labeled Manual-Merge 'github-actions[bot]' Bot 09:46:00 46)" ;;
      hold_cycled)
        tl_add "$(lev labeled Manual-Merge 'github-actions[bot]' Bot 09:46:00 46)" \
          "$(lev unlabeled Manual-Merge 'claude-builder[bot]' Bot 09:47:00 47)" ;;
      readd)
        tl_add "$(lev unlabeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:48:00 48)" \
          "$(lev labeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:49:00 49)" ;;
      disable)
        tl_add '{"event":"auto_merge_disabled","created_at":"2026-12-01T09:50:00Z","id":50,"actor":{"login":"topcoder1","type":"User"}}' ;;
      comment)
        n=$(jq -s 'map(length) | add // 0' "$STUB_TIMELINE_FILE")
        tl_add "$(jq -cn --argjson id $((1000 + n)) \
          '{event: "commented", created_at: "2026-12-01T09:51:00Z", id: $id, actor: {login: "reviewer", type: "User"}}')" ;;
      insert_early)
        { echo '{"event":"auto_merge_disabled","created_at":"2026-12-01T09:52:00Z","id":52,"actor":{"login":"topcoder1","type":"User"}}'
          jq -c '.[]' "$STUB_TIMELINE_FILE"; } | repage ;;
      delete_early)
        jq -c '.[]' "$STUB_TIMELINE_FILE" | tail -n +2 | repage ;;
      delete_comments)
        jq -c '.[]' "$STUB_TIMELINE_FILE" | awk '!/"event":"commented"/ || ++n > 2' | repage ;;
      readd_early)
        jq -c '.[]' "$STUB_TIMELINE_FILE" \
          | awk -v a="$(lev unlabeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:48:00 48)" \
              -v b="$(lev labeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:49:00 49)" \
              '!done && /"event":"committed"/ { print a; print b; done = 1 } { print }' \
          | repage ;;
      malformed) tl_add '{}' ;;
      # New pages after the last, each short, as GitHub can serve them:
      # an app's removal and re-add of the approval; or that and a comment,
      # one to a page.
      new_page)
        { lev unlabeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:48:00 48
          lev labeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:49:00 49; } \
          | jq -cs . >> "$STUB_TIMELINE_FILE" ;;
      three_pages)
        lev unlabeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:48:00 48 | jq -cs . >> "$STUB_TIMELINE_FILE"
        lev labeled "$RISK_BYPASS_LABEL" 'claude-builder[bot]' Bot 09:49:00 49 | jq -cs . >> "$STUB_TIMELINE_FILE"
        jq -cn '[{event: "commented", created_at: "2026-12-01T09:50:00Z", id: 50,
          actor: {login: "reviewer", type: "User"}}]' >> "$STUB_TIMELINE_FILE" ;;
      retarget) echo release/x > "$STUB_DIR/base" ;;
      edit_body) echo 'Fixes a typo. Closes #1 follow-up.' > "$STUB_DIR/body" ;;
      *) echo "stub: unknown hook action '$action'" >&2; exit 64 ;;
    esac
  done < "$f.fired"
}
STUB
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
echo "$args" >> "$CALLS_LOG"
. "$(dirname "$0")/hooks.sh"
case "$args" in
  *issues/*/labels*)
    n=$(bump "$STUB_DIR/labels-attempts")
    if [ "$n" -le "${STUB_LABELS_FAIL_TIMES:-0}" ]; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    current_labels
    ;;
  *issues/*/timeline*)
    n=$(bump "$STUB_DIR/timeline-attempts")
    if [ "$n" -le "${STUB_TIMELINE_FAIL_TIMES:-0}" ] || grep -qx "$n" "$STUB_DIR/timeline-fail-at" 2>/dev/null; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    p=$(printf '%s\n' "$args" | sed -n 's/.*[?&]page=\([0-9][0-9]*\).*/\1/p')
    if [ -z "$p" ]; then
      cat "$STUB_TIMELINE_FILE"
      exit 0
    fi
    # The file holds one JSON array per page; page p is the pth.
    if pages=$(jq -c . "$STUB_TIMELINE_FILE" 2>/dev/null); then
      last=$(printf '%s\n' "$pages" | grep -c .)
      body=$(printf '%s\n' "$pages" | sed -n "${p}p")
      if [ -z "$body" ] && [ "$p" -gt 1 ]; then body='[]'; fi
    else
      last=1 body=""
      if [ "$p" -eq 1 ]; then body=$(cat "$STUB_TIMELINE_FILE"); fi
    fi
    if [[ " $args " != *" --include "* ]]; then
      [ -z "$body" ] || printf '%s\n' "$body"
      exit 0
    fi
    # GitHub's reply with its headers: a Link header on every page of a list
    # that spans pages, naming the next page while there is one, and none on
    # a list of one page. $STUB_DIR/link-<page> replaces it (empty: none).
    i=$(printf '%s\n' "$args" | sed -n 's|.*issues/\([0-9][0-9]*\)/timeline.*|\1|p')
    u="https://api.github.com/repositories/1/issues/$i/timeline?per_page=100&page"
    link=""
    if [ "$p" -lt "$last" ]; then link="<$u=$((p + 1))>; rel=\"next\", <$u=$last>; rel=\"last\""; fi
    if [ "$p" -gt 1 ]; then link="${link:+$link, }<$u=$((p - 1))>; rel=\"prev\", <$u=1>; rel=\"first\""; fi
    if [ -f "$STUB_DIR/link-$p" ]; then link=$(cat "$STUB_DIR/link-$p"); fi
    printf 'HTTP/2.0 200 OK\nContent-Type: application/json; charset=utf-8\r\n'
    if [ -n "$link" ]; then printf 'Link: %s\r\n' "$link"; fi
    printf '\r\n%s' "$body"
    ;;
  *"/activity?"*)
    n=$(bump "$STUB_DIR/activity-attempts")
    if [ "$n" -le "${STUB_ACTIVITY_FAIL_TIMES:-0}" ]; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    jq -cn --arg a "${STUB_ACTIVITY_AFTER:-$HEAD_SHA}" --arg t "${STUB_ACTIVITY_TIME-2026-12-01T08:00:00Z}" \
      '[{id: 1, before: "1111111111111111111111111111111111111111", after: $a,
         ref: "refs/heads/claude/fix", timestamp: $t, activity_type: "push",
         actor: {login: "claude-builder[bot]", type: "Bot"}}]'
    fire activity
    ;;
  # The API's clock (server_time): the Date header of a rate-limit read.
  "api --include rate_limit")
    if [ -n "${STUB_CLOCK_FAIL:-}" ]; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nDate: %s\r\n\r\n{"resources":{}}\n' "$STUB_CLOCK"
    ;;
  "api user "*) echo topcoder1 ;;
  "api repos/"*"/pulls/"*"--jq .base.ref"*)
    base=$(cat "$STUB_DIR/base" 2>/dev/null || echo main)
    fire base
    printf '%s\n' "$base"
    ;;
  "api repos/"*"/pulls/"*) printf '%s\n' "$STUB_HEAD" ;;
  # The open PRs listed for a base that is not the default branch: none.
  "api /repos/"*"/pulls?state=open"*) ;;
  "pr merge --disable-auto "*)
    echo disarm >> "$STUB_DIR/disarms"
    if [ -e "$STUB_DIR/bot_arm" ] && [ "$GH_TOKEN" = "pat-stub" ]; then
      rm -f "$STUB_DIR/bot_arm"
      tl_add '{"event":"auto_merge_disabled","created_at":"2026-12-01T09:40:00Z","actor":{"login":"topcoder1","type":"User"}}'
    fi
    ;;
  "pr merge --auto "*) echo armed >> "$STUB_DIR/arms" ;;
  "pr view "*'"OFF"'*) if [ -e "$STUB_DIR/bot_arm" ]; then echo ON; else echo OFF; fi ;;
  "pr view "*'"bot"'*)
    if [ -e "$STUB_DIR/bot_arm" ]; then echo bot
    elif [ -s "$STUB_DIR/arms" ]; then echo user
    else echo none; fi
    ;;
  *)
    echo "gh-stub: unexpected call: $args" >&2
    exit 64
    ;;
esac
STUB
chmod +x "$T/bin/gh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/sleep"
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
. "$(dirname "$0")/hooks.sh"
n=$(bump "$STUB_DIR/curl-attempts")
if grep -qx "$n" "$STUB_DIR/curl-fail-at" 2>/dev/null; then
  echo "curl: (22) The requested URL returned error: 502" >&2
  exit 22
fi
drop=$(sed -n "s/^$n //p" "$STUB_DIR/curl-drop-at" 2>/dev/null)
answer=$(jq -cn --arg b "$(cat "$STUB_DIR/body" 2>/dev/null || echo 'Fixes a typo.')" \
  --arg r "$(cat "$STUB_DIR/base" 2>/dev/null || echo main)" --arg l "$(current_labels)" --arg drop "$drop" \
  '{body: $b, base: {ref: $r}, labels: [$l | splits("\n") | select(length > 0) | {name: .}]}
   | if $drop == "" then . else del(.[$drop]) end')
fire curl
printf '%s\n' "$answer"
STUB
chmod +x "$T/bin/curl"

# ev <labeled|unlabeled> <label> <actor login, or - for none> <actor type> <HH:MM:SS> [id]
ev() {
  local id="${6:-null}"
  if [ "$3" = "-" ]; then
    jq -cn --arg e "$1" --arg l "$2" --arg t "2026-12-01T${5}Z" --argjson id "$id" \
      '{event: $e, label: {name: $l}, actor: null, created_at: $t} + (if $id == null then {} else {id: $id} end)'
  else
    jq -cn --arg e "$1" --arg l "$2" --arg a "$3" --arg ty "$4" --arg t "2026-12-01T${5}Z" --argjson id "$id" \
      '{event: $e, label: {name: $l}, actor: {login: $a, type: $ty}, created_at: $t}
       + (if $id == null then {} else {id: $id} end)'
  fi
}
# other <event> <HH:MM:SS> [actor login] — a timeline event that is not a label's
other() {
  jq -cn --arg e "$1" --arg t "2026-12-01T${2}Z" --arg a "${3:-claude-builder[bot]}" \
    '{event: $e, created_at: $t, actor: {login: $a, type: (if ($a | endswith("[bot]")) then "Bot" else "User" end)}}'
}
# commit <HH:MM:SS, or YYYY-MM-DDTHH:MM:SS> — a committed event, dated by
# its committer, as GitHub places it (it has no created_at, id or actor)
commit() {
  local t="2026-12-01T${1}Z"
  case "$1" in *T*) t="${1}Z" ;; esac
  jq -cn --arg t "$t" \
    '{event: "committed", sha: "2222222222222222222222222222222222222222", author: {date: $t}, committer: {date: $t}}'
}
# page <event JSON>... — one page of the timeline, as one JSON array
page() { printf '%s\n' "$@" | jq -cs .; }
# pad_pages <file>: fill every page but the last to 100 events with older
# comment events, as GitHub fills them for a token that sees every entry
# (the reader follows the Link header past a short page too).
pad_pages() {
  jq -c -s '(length - 1) as $last | to_entries[]
    | if .key < $last
      then [range(100 - (.value | length))
            | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]
           + .value
      else .value end' "$1" > "$1.padded"
  mv "$1.padded" "$1"
}
# filler_pages <count>: that many full pages of comment events.
filler_pages() {
  jq -cn --argjson n "$1" 'range($n)
    | [range(100) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]'
}

L=auto-merge-approved
H=manual-merge
APP='claude-builder[bot]'
GHA='github-actions[bot]'
PERSON=topcoder1
HEAD=0123456789abcdef0123456789abcdef01234567

reset_case() {
  STUB_LABELS=""; STUB_LABELS_FAIL_TIMES=0; STUB_TIMELINE_FAIL_TIMES=0
  STUB_ACTIVITY_TIME=2026-12-01T08:00:00Z; STUB_ACTIVITY_AFTER="$HEAD"; STUB_ACTIVITY_FAIL_TIMES=0
  CASE_BYPASS_LABEL="$L"; CASE_EVENT_LABELS_JSON='[]'
  CASE_BYPASS=1; CASE_RISKY=""; CASE_RISK_HEAD=""; CASE_BOT_ARM=0
  # "<action>@<point>" words (see the stubs) and stub read failures.
  CASE_HOOKS=""; CASE_TIMELINE_FAIL_AT=""; CASE_CURL_FAIL_AT=""; CASE_CURL_DROP_AT=""
  # The body hash the gates judged; empty skips the arm step's body checks.
  CASE_GATE_BODY_SHA=""
  # The event that started the run: by default a push, not a label event.
  CASE_TRIGGER_ACTION=synchronize; CASE_TRIGGER_LABEL=""; CASE_TRIGGER_TYPE=Bot
  # The API's clock when the arm step reads it, right before its full read.
  CASE_CLOCK="Tue, 01 Dec 2026 10:00:00 GMT"; CASE_CLOCK_FAIL=""
  echo '[]' > "$T/timeline.json"  # A Link header for one page of the timeline, replacing GitHub's (see the
  # stub): link-<page>, its value, empty for none.
  rm -f "$T"/link-*
}

run_step() { # <extracted script>
  OUT_FILE="$T/gh-output.txt"
  CALLS_LOG="$T/calls.log"
  : > "$OUT_FILE"
  : > "$CALLS_LOG"
  rm -f "$T/labels-attempts" "$T/timeline-attempts" "$T/activity-attempts" "$T/curl-attempts" "$T/disarms" \
    "$T/arms" "$T/bot_arm" "$T/withdrawn" "$T/held" "$T/base" "$T/body" "$T"/hook-* \
    "$T/timeline-fail-at" "$T/curl-fail-at" "$T/curl-drop-at"
  if [ "$CASE_BOT_ARM" = "1" ]; then : > "$T/bot_arm"; fi
  local hook
  for hook in $CASE_HOOKS; do echo "${hook%@*}" >> "$T/hook-${hook#*@}"; done
  if [ -n "$CASE_TIMELINE_FAIL_AT" ]; then printf '%s\n' $CASE_TIMELINE_FAIL_AT > "$T/timeline-fail-at"; fi
  if [ -n "$CASE_CURL_FAIL_AT" ]; then printf '%s\n' $CASE_CURL_FAIL_AT > "$T/curl-fail-at"; fi
  if [ -n "$CASE_CURL_DROP_AT" ]; then printf '%s\n' "$CASE_CURL_DROP_AT" > "$T/curl-drop-at"; fi
  # BYPASS_LABEL is the label's name in Option A and the revoke, and the
  # Option A verdict in the arm step, whose name for the label is
  # RISK_BYPASS_LABEL (as in the workflow's env blocks).
  local bypass_env="$CASE_BYPASS_LABEL"
  [ "$1" = "arm.sh" ] && bypass_env="$CASE_BYPASS"
  set +e
  STEP_LOG=$(cd "$T" && \
    PATH="$T/bin:$PATH" GH_TOKEN=pat-stub BOT_TOKEN=bot-stub \
    GITHUB_REPOSITORY="acme/fixture" PR=123 PR_URL="https://github.com/acme/fixture/pull/123" \
    HEAD_SHA="$HEAD" STUB_HEAD="$HEAD" HEAD_REPO="acme/fixture" HEAD_REF="claude/fix" \
    BYPASS_LABEL="$bypass_env" RISK_BYPASS_LABEL="$CASE_BYPASS_LABEL" HOLD_LABEL="$H" \
    LABELS_JSON="$CASE_EVENT_LABELS_JSON" \
    TRIGGER_ACTION="$CASE_TRIGGER_ACTION" TRIGGER_LABEL="$CASE_TRIGGER_LABEL" \
    TRIGGER_SENDER_TYPE="$CASE_TRIGGER_TYPE" \
    METHOD=squash REASON="claude-authored" RISKY="$CASE_RISKY" RISK_HEAD="$CASE_RISK_HEAD" \
    CLASSIFIER_HEAD="" BYPASS_CODEX="" USING_PAT=1 PR_AUTHOR="$APP" \
    GATE_BASE_REF=main GATE_BODY_SHA="$CASE_GATE_BODY_SHA" DEFAULT_BRANCH=main OPTIN_LABEL=auto-merge-nonmain \
    GITHUB_OUTPUT="$OUT_FILE" STUB_DIR="$T" CALLS_LOG="$CALLS_LOG" \
    STUB_LABELS="$STUB_LABELS" STUB_LABELS_FAIL_TIMES="$STUB_LABELS_FAIL_TIMES" \
    STUB_TIMELINE_FILE="$T/timeline.json" STUB_TIMELINE_FAIL_TIMES="$STUB_TIMELINE_FAIL_TIMES" \
    STUB_ACTIVITY_TIME="$STUB_ACTIVITY_TIME" STUB_ACTIVITY_AFTER="$STUB_ACTIVITY_AFTER" \
    STUB_ACTIVITY_FAIL_TIMES="$STUB_ACTIVITY_FAIL_TIMES" \
    STUB_CLOCK="$CASE_CLOCK" STUB_CLOCK_FAIL="$CASE_CLOCK_FAIL" \
    bash "$1" 2>&1)
  STEP_RC=$?
  set -e
}

# expect_bypass <desc> <0|1>
expect_bypass() {
  local desc="$1" want="$2" got
  if [ "$STEP_RC" != "0" ]; then
    echo "✗ $desc — step exited rc=$STEP_RC (want 0: Option A never fails the job). Output:"
    echo "$STEP_LOG" | sed 's/^/    /'
    failed=1
    return
  fi
  got=$(grep '^bypass=' "$OUT_FILE" | tail -1 | cut -d= -f2- || true)
  if [ "$got" = "$want" ]; then
    echo "✓ $desc"
  else
    echo "✗ $desc — got bypass='$got' (want '$want'). Output:"
    echo "$STEP_LOG" | sed 's/^/    /'
    failed=1
  fi
}

# expect_revoke <desc> <disarm|skip>
expect_revoke() {
  local desc="$1" want="$2" got="skip" arm_off
  [ -s "$T/disarms" ] && got="disarm"
  arm_off=$(grep '^arm_off=' "$OUT_FILE" | tail -1 | cut -d= -f2- || true)
  if [ "$STEP_RC" = "0" ] && [ "$got" = "$want" ] && { [ "$want" = "skip" ] || [ "$arm_off" = "1" ]; }; then
    echo "✓ $desc"
  else
    echo "✗ $desc — got $got rc=$STEP_RC arm_off='$arm_off' (want $want, rc 0). Output:"
    echo "$STEP_LOG" | sed 's/^/    /'
    failed=1
  fi
}

# expect_arm <desc> <armed|refused> [needle]: refused means exit 1, no arm,
# and no disarm here (the always() error revoke owns it).
expect_arm() {
  local desc="$1" want="$2" needle="${3:-}" armed=no disarmed=no armed_out
  [ -s "$T/arms" ] && armed=yes
  [ -s "$T/disarms" ] && disarmed=yes
  armed_out=$(grep '^armed=' "$OUT_FILE" | tail -1 | cut -d= -f2- || true)
  if [ "$want" = "armed" ]; then
    if [ "$STEP_RC" = "0" ] && [ "$armed" = "yes" ] && [ "$armed_out" = "1" ] && [ "$disarmed" = "no" ]; then
      echo "✓ $desc"
      return
    fi
  elif [ "$STEP_RC" = "1" ] && [ "$armed" = "no" ] && [ "$disarmed" = "no" ] \
      && { [ -z "$needle" ] || grep -qF -- "$needle" <<<"$STEP_LOG"; }; then
    echo "✓ $desc"
    return
  fi
  echo "✗ $desc — rc=$STEP_RC armed=$armed armed_out='$armed_out' disarmed=$disarmed (want $want${needle:+, '$needle'}). Output:"
  echo "$STEP_LOG" | sed 's/^/    /'
  failed=1
}

# expect_standdown <desc> <needle> <stood_down>: exit 0, no arm, a disarm
# here (the base and body stand-downs disarm in the step), the notice, and
# the stood_down output the decision-label reconciler reads.
expect_standdown() {
  local desc="$1" needle="$2" want_sd="$3" armed=no disarmed=no sd
  [ -s "$T/arms" ] && armed=yes
  [ -s "$T/disarms" ] && disarmed=yes
  sd=$(grep '^stood_down=' "$OUT_FILE" | tail -1 | cut -d= -f2- || true)
  if [ "$STEP_RC" = "0" ] && [ "$armed" = "no" ] && [ "$disarmed" = "yes" ] && [ "$sd" = "$want_sd" ] \
      && grep -qF -- "$needle" <<<"$STEP_LOG"; then
    echo "✓ $desc"
    return
  fi
  echo "✗ $desc — rc=$STEP_RC armed=$armed disarmed=$disarmed stood_down='$sd' (want rc 0, not armed, disarmed, stood_down=$want_sd, '$needle'). Output:"
  echo "$STEP_LOG" | sed 's/^/    /'
  failed=1
}

# expect_count <desc> <file> <want>
expect_count() {
  local desc="$1" file="$2" want="$3" got
  got=$(cat "$file" 2>/dev/null || echo 0)
  if [ "$got" = "$want" ]; then
    echo "✓ $desc"
  else
    echo "✗ $desc — got $got, want $want. Calls:"
    sed 's/^/    /' "$CALLS_LOG"
    failed=1
  fi
}

echo ""
echo "— Option A (bypass_label) —"

# 1. A person applied it ⇒ counts, though the event payload predates it.
reset_case
STUB_LABELS=$(printf '%s\n' 'risk:standard' "$L")
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "applied by a person (type User) ⇒ counts, though the event payload predates the label" 1

# 2. A bot applied it ⇒ does not count, though it is in the event payload.
reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$APP" Bot 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "applied by a GitHub App (type Bot) ⇒ does not count, though it is in the event payload" 0

reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$GHA" Bot 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "applied by github-actions[bot] ⇒ does not count" 0

reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" - - 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "applied with no actor reported ⇒ does not count" 0

# 3. Removed and re-added: the newest add decides.
reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(ev unlabeled "$L" "$PERSON" User 10:00:00)" \
  "$(ev labeled "$L" "$APP" Bot 11:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "re-added by a bot after a person's add ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$APP" Bot 09:00:00)" "$(ev unlabeled "$L" "$PERSON" User 10:00:00)" \
  "$(ev labeled "$L" "$PERSON" User 11:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "re-added by a person after a bot's add ⇒ counts" 1

# 4. The deciding event on page 2 (page 1 full, as GitHub serves it).
reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
{ page "$(ev labeled "$L" "$PERSON" User 09:00:00)"
  page "$(ev unlabeled "$L" "$APP" Bot 10:00:00)" "$(ev labeled "$L" "$APP" Bot 11:00:00)"; } > "$T/timeline.json"
pad_pages "$T/timeline.json"
run_step optiona.sh
expect_bypass "multi-page timeline: a bot's re-add on page 2 ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
{ page "$(ev labeled "$L" "$APP" Bot 09:00:00)"
  page "$(ev unlabeled "$L" "$PERSON" User 10:00:00)" "$(ev labeled "$L" "$PERSON" User 11:00:00)"; } > "$T/timeline.json"
pad_pages "$T/timeline.json"
run_step optiona.sh
expect_bypass "multi-page timeline: a person's re-add on page 2 ⇒ counts" 1

# 5. Same-second ties. Label event ids rise with time (no inversion in 5097
#    adjacent label events on 340 kubernetes PRs, measured 2026-12-08), so
#    ids order a tie; with no ids, a tie among persons only goes by
#    position, and one with a non-person stays unknown.
reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(ev unlabeled "$L" "$APP" Bot 10:00:00)" \
  "$(ev labeled "$L" "$PERSON" User 10:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a bot's removal and a person's re-add in one second, no ids ⇒ does not count (order unknown)" 0

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(ev unlabeled "$L" "$APP" Bot 10:00:00 2)" \
  "$(ev labeled "$L" "$PERSON" User 10:00:00 3)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a bot's removal and a person's re-add in one second, the re-add's id last ⇒ counts" 1

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(ev labeled "$L" "$APP" Bot 10:00:00 9)" \
  "$(ev labeled "$L" "$PERSON" User 10:00:00 8)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "ids outrank position: a bot's add with the higher id, listed before a person's ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(ev unlabeled "$L" "$PERSON" User 10:00:00)" \
  "$(ev labeled "$L" "$PERSON" User 10:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a person's removal and re-add in one second, no ids ⇒ counts (persons only: by position)" 1

# 6. Names. GitHub label names are case-insensitive, so a bot's re-add under
#    another case is a re-add of this label. Near-miss names (prefix,
#    suffix) are other labels: a person's newer adds of them do not vouch
#    for a bot's add of this one. The CONTROL loosens the name match to
#    `contains` and must then count it, or the case cannot catch a loose
#    match.
reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(ev unlabeled 'AUTO-MERGE-APPROVED' "$APP" Bot 09:10:00)" \
  "$(ev labeled 'Auto-Merge-Approved' "$APP" Bot 09:20:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a bot removed and re-added the label under another case after a person's add ⇒ does not count" 0

reset_case
STUB_LABELS=$(printf '%s\n' "$L" 'auto-merge-approved-later'); CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$APP" Bot 09:00:00)" \
  "$(ev labeled 'pre-auto-merge-approved' "$PERSON" User 09:30:00)" \
  "$(ev labeled 'auto-merge-approved-later' "$PERSON" User 10:00:00)" > "$T/timeline.json"
cp "$T/timeline.json" "$T/near-miss.json"
run_step optiona.sh
expect_bypass "a person's near-miss names do not vouch for a bot's label" 0
# shellcheck disable=SC2016  # the step's own jq text, matched literally
if SHIPPED='and (.label.name | ascii_downcase) == $want)' \
   LOOSE='and (.label.name | ascii_downcase | contains($want)))' awk '
     (i = index($0, ENVIRON["SHIPPED"])) > 0 {
       $0 = substr($0, 1, i - 1) ENVIRON["LOOSE"] substr($0, i + length(ENVIRON["SHIPPED"]))
       n++
     }
     { print }
     END { exit n != 1 }
   ' "$T/optiona.sh" > "$T/optiona_loose.sh"; then
  reset_case
  STUB_LABELS=$(printf '%s\n' "$L" 'auto-merge-approved-later'); CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
  cp "$T/near-miss.json" "$T/timeline.json"
  run_step optiona_loose.sh
  expect_bypass "CONTROL: a name match by contains() counts that bot's label" 1
else
  echo "✗ CONTROL could not be built: Option A no longer has exactly one label-name match"
  failed=1
fi

reset_case
STUB_LABELS=$(printf '%s\n' 'auto-merge-approved-later' 'Auto-Merge-Approved')
page "$(ev labeled 'auto-merge-approved-later' "$PERSON" User 09:00:00)" \
  "$(ev labeled 'Auto-Merge-Approved' "$PERSON" User 09:30:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "near-miss label names on the PR, a case variant included (presence stays exact) ⇒ no bypass" 0
expect_count "  … and the timeline is not read" "$T/timeline-attempts" 0

# 7. Unreadable answers ⇒ no bypass, and the step still exits 0.
reset_case
STUB_LABELS="$L"; STUB_LABELS_FAIL_TIMES=3; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "labels unreadable (HTTP 500 ×3) ⇒ does not count" 0
expect_count "  … after exactly 3 label reads" "$T/labels-attempts" 3

reset_case
STUB_LABELS="$L"; STUB_TIMELINE_FAIL_TIMES=3; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "timeline unreadable (HTTP 500 ×3) ⇒ does not count" 0
expect_count "  … after exactly 3 timeline reads" "$T/timeline-attempts" 3

reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
printf 'upstream gateway error (text/html)\n' > "$T/timeline.json"
run_step optiona.sh
expect_bypass "timeline body jq cannot read ⇒ does not count" 0

for shape in null '{}' '' '[1,2]'; do
  reset_case
  STUB_LABELS="$L"
  printf '%s' "$shape" > "$T/timeline.json"
  run_step optiona.sh
  expect_bypass "timeline reply '${shape:-<empty body>}' (HTTP 200, wrong shape) ⇒ does not count" 0
done

reset_case
STUB_LABELS="$L"; STUB_TIMELINE_FAIL_TIMES=2
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "timeline read fails ×2 then succeeds ⇒ the person's label counts" 1

# 8. Nothing to check.
reset_case
STUB_LABELS='risk:standard'
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "label not on the PR ⇒ no bypass" 0
expect_count "  … and the timeline is not read" "$T/timeline-attempts" 0

reset_case
CASE_BYPASS_LABEL=""; STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "risk_bypass_label input empty ⇒ no bypass" 0
if [ -s "$CALLS_LOG" ]; then
  echo "✗   … but gh was called:"; sed 's/^/    /' "$CALLS_LOG"; failed=1
else
  echo "✓   … and gh is never called"
fi

# 9. Bound to the head the person saw, as "dismiss stale approvals" binds a
#    review: a push after the add needs a fresh add. Only server times
#    count: the push time from the head branch's activity log, and the
#    timeline's force pushes, restores and deletions of the head branch. A
#    commit's date is set by whoever made it and the timeline places
#    commits by it, so it counts for nothing (Codex round 2): a backdated
#    commit cannot make an approval fresh (the first case), and one dated
#    after the add, the future included, cannot make it stale.
reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_TIME=2026-12-01T09:30:00Z
page "$(commit 08:30:00)" "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a person's add, then a push of the head (a backdated commit) ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(other head_ref_force_pushed 09:10:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a person's add, then a force push the timeline shows ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(other head_ref_restored 09:10:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a person's add, then a restored head branch ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(commit 09:05:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a commit dated after the person's add, pushed before it ⇒ counts (a commit's date is its maker's)" 1

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(commit 2030-01-01T00:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a commit dated in 2030, pushed before the person's add ⇒ counts (a future date cannot make an approval stale)" 1

reset_case
STUB_LABELS="$L"
page "$(commit 08:30:00)" "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a commit dated before the person's add, pushed before it ⇒ counts" 1

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_FAIL_TIMES=3
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "the head's push time unreadable (HTTP 500 ×3) ⇒ does not count" 0
expect_count "  … after exactly 3 activity reads" "$T/activity-attempts" 3

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_AFTER=3333333333333333333333333333333333333333
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "the branch's newest activity names another commit ⇒ does not count" 0

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_FAIL_TIMES=2
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "the push-time read fails ×2 then succeeds ⇒ counts" 1

# Every time these steps read must be a UTC time in GitHub's form
# (YYYY-MM-DDTHH:MM:SSZ; Codex round 2): an empty or malformed one releases
# nothing, and an empty push time is never "no time, so no check".
reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_TIME=""
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "the head's push time empty (\"timestamp\": \"\") ⇒ does not count" 0
expect_count "  … read as no answer, 3 times" "$T/activity-attempts" 3

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_TIME="2026-12-01 08:00:00"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "the head's push time not a UTC time ⇒ does not count" 0
expect_count "  … read as no answer, 3 times" "$T/activity-attempts" 3

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1 | jq -c '.created_at = ""')" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a person's add with an empty time ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(other head_ref_force_pushed 09:10:00 | jq -c '.created_at = ""')" \
  > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a force push with an empty time beside a person's add ⇒ does not count" 0

# 10. The timeline read is bounded: 30 pages of 100 at most.
reset_case
STUB_LABELS="$L"
{ filler_pages 30; page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)"; } > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a timeline past 30 pages of 100, the person's add on page 31 ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
{ filler_pages 29; page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)"; } > "$T/timeline.json"
run_step optiona.sh
expect_bypass "30 pages, the person's add on page 30 ⇒ counts (the cap is not off by one)" 1

echo ""
echo "— risk-tier revoke (risk_revoke): a label that landed after Option A read the labels —"

# 11. A person's label, after the push ⇒ the revoke stands down.
reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "applied by a person ⇒ the revoke stands down" skip

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$(ev unlabeled "$L" "$APP" Bot 10:00:00 2)" \
  "$(ev labeled "$L" "$PERSON" User 10:00:00 3)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "a bot's removal and a person's re-add in one second, the re-add's id last ⇒ stands down" skip

# 12. Anything else ⇒ disarm.
reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$APP" Bot 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "applied by a GitHub App ⇒ disarmed" disarm

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$GHA" Bot 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "applied by github-actions[bot] ⇒ disarmed" disarm

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(ev unlabeled "$L" "$PERSON" User 10:00:00)" \
  "$(ev labeled "$L" "$APP" Bot 11:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "re-added by a bot after a person's add ⇒ disarmed" disarm

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(ev labeled 'Auto-Merge-Approved' "$APP" Bot 11:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "re-added by a bot under another case ⇒ disarmed" disarm

reset_case
STUB_LABELS="$L"
{ page "$(ev labeled "$L" "$PERSON" User 09:00:00)"
  page "$(ev unlabeled "$L" "$APP" Bot 10:00:00)" "$(ev labeled "$L" "$APP" Bot 11:00:00)"; } > "$T/timeline.json"
pad_pages "$T/timeline.json"
run_step revoke.sh
expect_revoke "multi-page timeline: a bot's re-add on page 2 ⇒ disarmed" disarm

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_TIME=2026-12-01T09:30:00Z
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "a person's add older than the head's push ⇒ disarmed" disarm

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_FAIL_TIMES=3
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "the head's push time unreadable ⇒ disarmed" disarm

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_TIME=""
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "the head's push time empty ⇒ disarmed (an empty time is no time, never a pass)" disarm

reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(commit 2030-01-01T00:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "a commit dated in 2030 beside a person's add after the push ⇒ the revoke stands down" skip

reset_case
STUB_LABELS="$L"; STUB_TIMELINE_FAIL_TIMES=1
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "timeline unreadable ⇒ disarmed (only a positive read stands down)" disarm

reset_case
STUB_LABELS='risk:standard'
run_step revoke.sh
expect_revoke "label not on the PR ⇒ disarmed" disarm

echo ""
echo "— arm step (arm): the hold and the bypass re-read after the quiet wait —"

# 13. Nothing changed since the hold and Option A steps read ⇒ arms. The
#     approval was added at 09:00, after the 08:00 push.
approval() { page "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" "$@"; }
reset_case
STUB_LABELS="$L"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "nothing changed during the wait ⇒ arms" armed

# 14. The hold changed during the wait.
reset_case
STUB_LABELS=$(printf '%s\n' "$L" "$H")
approval "$(ev labeled "$H" "$PERSON" User 09:30:00 2)" > "$T/timeline.json"
run_step arm.sh
expect_arm "the hold label landed during the wait ⇒ not armed" refused "is on the PR now"

reset_case
STUB_LABELS=$(printf '%s\n' "$L" 'Manual-Merge')
approval "$(ev labeled 'Manual-Merge' "$PERSON" User 09:30:00 2)" > "$T/timeline.json"
run_step arm.sh
expect_arm "the hold label landed in another case (Manual-Merge) ⇒ not armed" refused "is on the PR now"

reset_case
STUB_LABELS="$L"
approval "$(ev labeled "$H" "$PERSON" User 09:10:00 2)" "$(ev unlabeled "$H" "$APP" Bot 09:30:00 3)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a bot removed the hold label during the wait ⇒ not armed" refused "not by a person"

reset_case
STUB_LABELS="$L"
approval "$(other auto_merge_enabled 09:05:00 "$PERSON")" "$(other auto_merge_disabled 09:30:00 "$PERSON")" > "$T/timeline.json"
run_step arm.sh
expect_arm "a person turned auto-merge off during the wait ⇒ not armed (2026-07-02)" refused "turned auto-merge off"

reset_case
STUB_LABELS="$L"
approval "$(other auto_merge_enabled 09:05:00 "$PERSON")" "$(other auto_merge_disabled 09:30:00 "$GHA")" > "$T/timeline.json"
run_step arm.sh
expect_arm "github-actions[bot]'s own disable newest ⇒ arms (only a person's disable holds)" armed

# A disable whose time cannot be read cannot be placed (Codex round 2):
# before, an empty time sorted below every real one and the run armed.
reset_case
STUB_LABELS="$L"
approval "$(other auto_merge_enabled 09:05:00 "$PERSON")" "$(other auto_merge_disabled 09:30:00 "$PERSON" | jq -c '.created_at = ""')" \
  > "$T/timeline.json"
run_step arm.sh
expect_arm "a person's disable with an empty time during the wait ⇒ not armed (fail closed)" refused "could not be read"

reset_case
STUB_LABELS="$L"
approval "$(ev labeled "$H" "$PERSON" User 09:10:00 2)" "$(ev unlabeled "$H" "$PERSON" User 09:30:00 3)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a person added and removed the hold label during the wait ⇒ arms" armed

# 15. The bypass changed during the wait, for an arm that rests on it.
reset_case
STUB_LABELS="$L"
approval "$(ev unlabeled "$L" "$GHA" Bot 09:30:00 2)" "$(ev labeled "$L" "$GHA" Bot 09:31:00 3)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a workflow token removed and re-added the approval during the wait ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS='risk:standard'
approval "$(ev unlabeled "$L" "$PERSON" User 09:30:00 2)" > "$T/timeline.json"
run_step arm.sh
expect_arm "the approval was removed during the wait ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_TIME=2026-12-01T09:30:00Z
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the head was pushed after the approval ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS="$L"; CASE_BYPASS=0; CASE_RISKY=0; CASE_RISK_HEAD="$HEAD"
page "$(ev labeled "$L" "$APP" Bot 09:00:00 1)" > "$T/timeline.json"
run_step arm.sh
expect_arm "an arm that does not rest on the bypass (not risky) ignores a bot's approval label ⇒ arms" armed
expect_count "  … and reads no push time" "$T/activity-attempts" 0

# 16. A re-read that fails ⇒ not armed.
reset_case
STUB_LABELS="$L"; STUB_LABELS_FAIL_TIMES=3
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "labels unreadable before the arm ⇒ not armed" refused "could not re-read the PR's labels"

reset_case
STUB_LABELS="$L"; STUB_TIMELINE_FAIL_TIMES=3
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "timeline unreadable before the arm ⇒ not armed" refused "could not re-read the PR timeline"

reset_case
STUB_LABELS="$L"
printf 'null' > "$T/timeline.json"
run_step arm.sh
expect_arm "a wrong-shaped timeline reply before the arm ⇒ not armed" refused "could not re-read the PR timeline"

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_FAIL_TIMES=3
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the head's push time unreadable before an arm resting on the bypass ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS="$L"; STUB_ACTIVITY_TIME=""
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the head's push time empty before an arm resting on the bypass ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS="$L"
approval "$(commit 2030-01-01T00:00:00)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a commit dated in 2030 beside the approval ⇒ not armed: it does not make the approval stale (Option A, case 9), but a new event would sort before it, where the last read may not look (Codex round 6)" refused "a commit dated 2030-01-01T00:00:00Z, not before 2026-12-01T10:00:00Z"

# 17. A bot's earlier arm, which github-actions[bot] cannot remove and the
#     automerge_pat then does: GitHub records that disable as the PAT's user,
#     the same as a person's. The re-read must come before that removal, or
#     it takes this run's own disable for a person's and never arms.
reset_case
STUB_LABELS="$L"; CASE_BOT_ARM=1
approval "$(other auto_merge_enabled 09:05:00 "$GHA")" > "$T/timeline.json"
run_step arm.sh
armed_out=$(grep '^armed=' "$OUT_FILE" | tail -1 | cut -d= -f2- || true)
if [ "$STEP_RC" = "0" ] && [ -s "$T/arms" ] && [ "$armed_out" = "1" ] && [ ! -e "$T/bot_arm" ] \
    && grep -q 'auto_merge_disabled' "$T/timeline.json"; then
  echo "✓ a bot's arm that only the automerge_pat removed is not read back as a person's disable ⇒ arms"
else
  echo "✗ a bot's arm that only the automerge_pat removed: rc=$STEP_RC armed_out='$armed_out' (want 0 and armed; the re-read must come before the removal). Output:"
  echo "$STEP_LOG" | sed 's/^/    /'
  failed=1
fi

echo ""
echo "— Codex round 3: the run's own trigger, and the labels read last —"

# 18. The event that started the run is a labeled event for the bypass
#     label: the newest touch the timeline shows must be that event, by that
#     type of account. A timeline that shows only a person's earlier add is
#     stale, and fails closed.
reset_case
STUB_LABELS="$L"; CASE_TRIGGER_ACTION=labeled; CASE_TRIGGER_LABEL="$L"; CASE_TRIGGER_TYPE=Bot
approval > "$T/timeline.json"
run_step optiona.sh
expect_bypass "started by a bot's add of the approval the timeline does not show yet ⇒ 0" 0

reset_case
STUB_LABELS="$L"; CASE_TRIGGER_ACTION=labeled; CASE_TRIGGER_LABEL='Auto-Merge-Approved'; CASE_TRIGGER_TYPE=Bot
approval > "$T/timeline.json"
run_step optiona.sh
expect_bypass "  … the trigger naming the label in another case ⇒ 0" 0

reset_case
STUB_LABELS="$L"; CASE_TRIGGER_ACTION=labeled; CASE_TRIGGER_LABEL="$L"; CASE_TRIGGER_TYPE=User
approval > "$T/timeline.json"
run_step optiona.sh
expect_bypass "started by a person's add the timeline shows ⇒ 1" 1

reset_case
STUB_LABELS="$L"; CASE_TRIGGER_ACTION=labeled; CASE_TRIGGER_LABEL='risk:standard'; CASE_TRIGGER_TYPE=Bot
approval > "$T/timeline.json"
run_step optiona.sh
expect_bypass "started by a bot's add of another label ⇒ the person's add counts (1)" 1

reset_case
STUB_LABELS="$L"; CASE_TRIGGER_ACTION=labeled; CASE_TRIGGER_LABEL="$L"; CASE_TRIGGER_TYPE=Bot
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the arm step, started by a bot's add of the approval the timeline does not show yet ⇒ not armed" refused "no longer holds"

# 19. The arm step reads the labels again after its other reads, which can
#     stall: a person who withdraws the approval, or a workflow token that
#     adds the hold label, while it reads the base starts no run, and must
#     not see the PR armed.
reset_case
STUB_LABELS="$L"; CASE_HOOKS="withdraw@base"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a person withdrew the approval while the arm step read the base ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="hold@base"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a workflow token added the hold label (Manual-Merge) while the arm step read the base ⇒ not armed" refused "landed while this step read"

reset_case
STUB_LABELS="$L"; CASE_BYPASS=0; CASE_RISKY=0; CASE_RISK_HEAD="$HEAD"; CASE_HOOKS="hold@base"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "  … also for an arm that does not rest on the bypass label" refused "landed while this step read"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="hold_cycled@base"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a workflow token added the hold label and an app removed it while the arm step read the base ⇒ not armed" refused "Manual-Merge labeled by github-actions[bot]"

reset_case
STUB_LABELS="$L"; CASE_BYPASS=0; CASE_RISKY=0; CASE_RISK_HEAD="$HEAD"; CASE_HOOKS="hold_cycled@base"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "  … also for an arm that does not rest on the bypass label" refused "Manual-Merge labeled by github-actions[bot]"

echo ""
echo "— Codex round 4: the last read before the arm, after every slow read —"

# 20. The bypass verdict's push-time read (the head branch's activity log,
#     three attempts) is the step's slowest read. Before round 4 it ran after
#     the step's "last" labels and timeline read, so anything that landed
#     while it ran went unseen; now the last read comes after it.
reset_case
STUB_LABELS="$L"; CASE_HOOKS="withdraw@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a person withdrew the approval while the step read the push time ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="hold@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a workflow token added the hold label while the step read the push time ⇒ not armed" refused "landed while this step read"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="readd@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "an app removed the approval and added it again while the step read the push time ⇒ not armed" refused "auto-merge-approved labeled by claude-builder[bot]"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="hold_cycled@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a workflow token added the hold label and an app removed it while the step read the push time ⇒ not armed" refused "Manual-Merge labeled by github-actions[bot]"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="disable@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a person turned auto-merge off while the step read the push time ⇒ not armed" refused "auto-merge turned off by topcoder1"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="comment@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a comment while the step read the push time ⇒ arms (control: only a hold, an approval or a disable counts)" armed

# 21. A person's disable after the step's first read, for an arm that does
#     not rest on the bypass: before round 4 only that first read looked for
#     one.
reset_case
STUB_LABELS="$L"; CASE_BYPASS=0; CASE_RISKY=0; CASE_RISK_HEAD="$HEAD"; CASE_HOOKS="disable@base"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a person turned auto-merge off while the step read the base (no bypass) ⇒ not armed" refused "auto-merge turned off by topcoder1"

# 22. The base and the description, re-checked in the last read: a retarget
#     or an edit after the step's base and body checks starts no run, and
#     --match-head-commit binds only the head.
BODY_SHA=$(printf '%s' 'Fixes a typo.' | sha256sum | cut -c1-16)
reset_case
STUB_LABELS="$L"; CASE_HOOKS="retarget@curl"
approval > "$T/timeline.json"
run_step arm.sh
expect_standdown "a retarget while the step read the body ⇒ stands down and disarms" "base changed ('main' → 'release/x') while this step read the PR" base

reset_case
STUB_LABELS="$L"; CASE_GATE_BODY_SHA="$BODY_SHA"; CASE_HOOKS="edit_body@curl"
approval > "$T/timeline.json"
run_step arm.sh
expect_standdown "a body edit while the step read the body ⇒ stands down and disarms" "PR body changed while this step read the PR" body

reset_case
STUB_LABELS="$L"; CASE_GATE_BODY_SHA="$BODY_SHA"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the body the gates judged, the same base ⇒ arms (control)" armed

# 23. The last read itself: one try of each read, failing closed.
reset_case
STUB_LABELS="$L"; CASE_CURL_FAIL_AT=2
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the last PR read fails ⇒ not armed" refused "could not read the PR one last time"

reset_case
STUB_LABELS="$L"; CASE_CURL_DROP_AT="2 base"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the last PR read holds no base ⇒ not armed" refused "held no base branch"

reset_case
STUB_LABELS="$L"; CASE_CURL_DROP_AT="2 labels"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the last PR read holds no label list ⇒ not armed" refused "held no list of label names"

reset_case
STUB_LABELS="$L"; CASE_TIMELINE_FAIL_AT=2
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the last timeline read fails (no retry) ⇒ not armed" refused "could not read the PR timeline's newest events"

# Two pages: 100 older comments, then the approval and 98 more (page 2 is
# short, so the first read stops there and the last read starts there).
two_pages() {
  filler_pages 1
  jq -cn --argjson a "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" \
    '[$a] + [range(98) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]'
}
reset_case
STUB_LABELS="$L"
two_pages > "$T/timeline.json"
run_step arm.sh
expect_arm "a two-page timeline, nothing changed ⇒ arms (control)" armed

reset_case
STUB_LABELS="$L"; CASE_HOOKS="comment@activity disable@activity"
two_pages > "$T/timeline.json"
run_step arm.sh
expect_arm "a person's disable that lands on a new third page ⇒ not armed (the last read follows a full page)" refused "auto-merge turned off by topcoder1"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="comment@activity comment@activity"
two_pages > "$T/timeline.json"
run_step arm.sh
expect_arm "two comments, the second on a new third page ⇒ arms (control)" armed

reset_case
STUB_LABELS="$L"; CASE_HOOKS="insert_early@activity"
two_pages > "$T/timeline.json"
run_step arm.sh
expect_arm "an event that lands on page 1, before the page the last read starts at ⇒ not armed" refused "this step had read was deleted or moved"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="delete_early@activity"
two_pages > "$T/timeline.json"
run_step arm.sh
expect_arm "an entry on page 1 deleted (entries move across the page start) ⇒ not armed (fail closed)" refused "this step had read was deleted or moved"

echo ""
echo "— Codex round 5: the last read starts at a page the first read saw entries on —"

# 24. Exactly 200 events, and page 2 names a page 3 that comes back empty:
#     GitHub's Link header counts entries this token cannot see, and entries
#     deleted after page 2 was read leave page 3 empty too. (A read ends where
#     the Link header says, since round 7, so a full read reaches an empty
#     page only when the page before names it.) Before round 5 the last read
#     started at that empty page, which anchors nothing: two comments deleted
#     from page 1 and an app's removal and re-add of the approval keep the
#     total at 200, page 3 stays empty, and the step armed on a bot's add
#     (Codex's case). It now starts at page 2, the last page that held an
#     entry.
two_full_pages() {
  jq -cn --argjson a "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" \
    '[$a] + [range(99) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]'
  filler_pages 1
}
TL="https://api.github.com/repositories/1/issues/123/timeline?per_page=100&page"
expect_read_page() { # <description> <page>: a timeline read of that page was made
  if grep -qF "timeline?per_page=100&page=$2 " "$T/calls.log"; then
    echo "✓ $1"
  else
    echo "✗ $1 — no read of page $2. Calls:"
    sed 's/^/    /' "$T/calls.log"
    failed=1
  fi
}
reset_case
STUB_LABELS="$L"
two_full_pages > "$T/timeline.json"
echo "<$TL=3>; rel=\"next\", <$TL=3>; rel=\"last\", <$TL=1>; rel=\"prev\", <$TL=1>; rel=\"first\"" > "$T/link-2"
run_step arm.sh
expect_arm "exactly 200 events, page 2 naming an empty page 3, nothing changed ⇒ arms (control)" armed
expect_read_page "  … after reading the empty page 3" 3

reset_case
STUB_LABELS="$L"; CASE_HOOKS="delete_comments@activity readd@activity"
two_full_pages > "$T/timeline.json"
echo "<$TL=3>; rel=\"next\", <$TL=3>; rel=\"last\", <$TL=1>; rel=\"prev\", <$TL=1>; rel=\"first\"" > "$T/link-2"
run_step arm.sh
expect_arm "exactly 200 events, page 2 naming an empty page 3: two comments deleted and the approval removed and re-added by an app ⇒ not armed" refused "this step had read was deleted or moved"
expect_read_page "  … after reading the empty page 3" 3

# 24b. The last page is empty because its entries are invisible to this
#      token: page 1 comes back with 60 entries and names a page 2 that
#      comes back empty. The last read starts at page 1, the last page that
#      held an entry, so an app's removal and re-add of the approval, served
#      on page 1 after the entries the token sees, are read there; a last
#      read that started at the empty page 2 would read neither.
sixty_and_an_empty_page() {
  jq -cn --argjson a "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" \
    '[$a] + [range(59) | {event: "commented", created_at: "2026-01-01T00:00:00Z", actor: {login: "reviewer", type: "User"}}]'
}
reset_case
STUB_LABELS="$L"
sixty_and_an_empty_page > "$T/timeline.json"
echo "<$TL=2>; rel=\"next\", <$TL=2>; rel=\"last\"" > "$T/link-1"
run_step arm.sh
expect_arm "60 entries on page 1, which names a page 2 that comes back empty (its entries invisible to the token), nothing changed ⇒ arms (control)" armed
expect_read_page "  … after reading the empty page 2" 2

reset_case
STUB_LABELS="$L"; CASE_HOOKS="readd@activity"
sixty_and_an_empty_page > "$T/timeline.json"
echo "<$TL=2>; rel=\"next\", <$TL=2>; rel=\"last\"" > "$T/link-1"
run_step arm.sh
expect_arm "60 entries on page 1, which names an empty page 2: the approval removed and re-added by an app on page 1 ⇒ not armed" refused "auto-merge-approved labeled by claude-builder[bot]"

# 25. A first read with no entry at all has no anchor: any entry the last
#     read finds counts as a change.
reset_case
CASE_BYPASS=0; CASE_RISKY=0; CASE_RISK_HEAD="$HEAD"; CASE_HOOKS="comment@base"
run_step arm.sh
expect_arm "an empty timeline that gains an entry while the step reads the base ⇒ not armed" refused "the timeline held no entry when this step read it"

reset_case
CASE_BYPASS=0; CASE_RISKY=0; CASE_RISK_HEAD="$HEAD"
run_step arm.sh
expect_arm "an empty timeline that stays empty ⇒ arms (control)" armed

echo ""
echo "— Codex round 6: commits dated in the future, and entries that are not timeline events —"

# 26. The timeline places a commit by the date its maker set, so an event
#     added after the step's full read sorts before a commit dated later than
#     it. Codex's case: two bot comments, the person's approval and 197
#     commits dated in 2030 make 200 events. While the step reads the push
#     time, the comments are deleted and an app removes the approval and adds
#     it again, both events before the commits: page 1 takes them, page 2
#     (the anchor) stays the same, and before round 6 the step armed on the
#     person's superseded add. A full read that holds a commit dated at or
#     after the API's clock, read right before it, now arms nothing.
future_200() { # <commit date, as commit takes it>
  jq -cn --argjson a "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" --argjson c "$(commit "$1")" '
    [{event: "commented", created_at: "2026-12-01T08:30:00Z", id: 901, actor: {login: "claude-builder[bot]", type: "Bot"}},
     {event: "commented", created_at: "2026-12-01T08:31:00Z", id: 902, actor: {login: "claude-builder[bot]", type: "Bot"}},
     $a] + [range(197) | $c]
    | range(0; length; 100) as $i | .[$i:$i + 100]'
}
reset_case
STUB_LABELS="$L"; CASE_HOOKS="delete_comments@activity readd_early@activity"
future_200 2030-01-01T00:00:00 > "$T/timeline.json"
run_step arm.sh
expect_arm "200 events, 197 commits dated in 2030: two comments deleted and the approval removed and re-added by an app before the commits ⇒ not armed" refused "a commit dated 2030-01-01T00:00:00Z, not before 2026-12-01T10:00:00Z"

reset_case
STUB_LABELS="$L"
future_200 2030-01-01T00:00:00 > "$T/timeline.json"
run_step arm.sh
expect_arm "  … and with nothing changed, which the last read cannot tell ⇒ not armed" refused "not before 2026-12-01T10:00:00Z"

reset_case
STUB_LABELS="$L"
future_200 08:45:00 > "$T/timeline.json"
run_step arm.sh
expect_arm "200 events, 197 commits dated before the API's clock, nothing changed ⇒ arms (control)" armed

reset_case
STUB_LABELS="$L"; CASE_BYPASS=0; CASE_RISKY=0; CASE_RISK_HEAD="$HEAD"
approval "$(commit 2030-01-01T00:00:00)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a commit dated in 2030, for an arm that does not rest on the bypass label (a person's disable sorts before it too) ⇒ not armed" refused "not before 2026-12-01T10:00:00Z"

reset_case
STUB_LABELS="$L"
approval "$(commit 10:00:00)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a commit dated the second the step read the API's clock ⇒ not armed (at or after counts)" refused "a commit dated 2026-12-01T10:00:00Z, not before"

reset_case
STUB_LABELS="$L"
approval "$(commit 09:59:59)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a commit dated one second before it ⇒ arms (control)" armed

reset_case
STUB_LABELS="$L"; CASE_CLOCK_FAIL=1
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "the API's clock unreadable ⇒ not armed" refused "could not read the API's clock"

reset_case
STUB_LABELS="$L"; CASE_CLOCK="Tue, 01 Foo 2026 10:00:00 GMT"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "a Date header that names no month ⇒ not armed" refused "could not read the API's clock"

# The clock must be read right before the full read: a call between them
# could take long enough for a commit dated after the clock to land unseen.
reset_case
STUB_LABELS="$L"
approval > "$T/timeline.json"
run_step arm.sh
next_call=$(awk 'prev == "api --include rate_limit" { print; exit } { prev = $0 }' "$CALLS_LOG")
if [[ "$next_call" == *"issues/123/timeline?per_page=100&page=1 --include" ]] && [ -s "$T/arms" ]; then
  echo "✓ the arm step reads the API's clock right before its full read of the timeline"
else
  echo "✗ the call after the arm step's clock read is '$next_call', not the timeline's page 1. Calls:"
  sed 's/^/    /' "$CALLS_LOG"
  failed=1
fi

# 27. An entry that is not a timeline event fails the read (Codex round 6):
#     the jq programs skipped an entry they could not read, so a malformed
#     newest change left the change before it deciding. A label event with
#     no actor still reads, and counts as not a person's.
reset_case
STUB_LABELS="$L"
approval '{}' > "$T/timeline.json"
run_step arm.sh
expect_arm "the full read holds an entry that is not a timeline event ({}) after the approval ⇒ not armed" refused "could not re-read the PR timeline"

reset_case
STUB_LABELS="$L"
approval '{"event":"unlabeled","created_at":"2026-12-01T09:30:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}' > "$T/timeline.json"
run_step arm.sh
expect_arm "  … a label event with no label name ⇒ not armed" refused "could not re-read the PR timeline"

reset_case
STUB_LABELS="$L"
approval '{"event":"unlabeled","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01 09:30:00","actor":{"login":"claude-builder[bot]","type":"Bot"}}' > "$T/timeline.json"
run_step arm.sh
expect_arm "  … a label event whose time is not a UTC time ⇒ not armed" refused "could not re-read the PR timeline"

reset_case
STUB_LABELS="$L"
approval "$(ev labeled "$L" - - 09:30:00 2)" > "$T/timeline.json"
run_step arm.sh
expect_arm "a label event with no actor reads, and counts as not a person's ⇒ not armed on that approval" refused "no longer holds"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="malformed@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "an entry that is not a timeline event lands while the step reads the push time ⇒ not armed (the last read fails)" refused "could not read the PR timeline's newest events"

echo ""
echo "— Codex round 7 (2026-12-09) —"

# 28. A read ends only where GitHub says the list ends (Codex round 7): the
#     readers stopped at the first page of fewer than 100 entries, but a
#     short page can have a page after it (GitHub can drop, after paging,
#     entries the token cannot see), so a bot's newer change there went
#     unread. They now follow the Link header's next page, at most 30 pages
#     in a full read and 3 in the last read, and fail closed when the last
#     page allowed still has a next page, when a page after the first has no
#     Link header, when the header does not parse, or when its next page is
#     not the page after. An empty label name is no name (the read fails).
BOT_READD="$(ev unlabeled "$L" 'claude-builder[bot]' Bot 09:30:00 2) $(ev labeled "$L" 'claude-builder[bot]' Bot 09:31:00 3)"
reset_case
STUB_LABELS="$L"
{ approval; page $BOT_READD; } > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a short page 1 whose next page holds an app's removal and re-add ⇒ does not count" 0
run_step arm.sh
expect_arm "  … and the arm step's full read follows it too ⇒ not armed" refused "no longer holds"

reset_case
STUB_LABELS="$L"
{ approval; page "$(other commented 09:30:00 reviewer)"; } > "$T/timeline.json"
run_step arm.sh
expect_arm "  … a short page 1 whose next page holds only a comment ⇒ arms (a short page is no end, and no failure)" armed

reset_case
STUB_LABELS="$L"
{ filler_pages 29; approval; page $BOT_READD; } > "$T/timeline.json"
run_step optiona.sh
expect_bypass "page 30 is short and has a next page (an app's re-add on page 31) ⇒ does not count" 0
if grep -qF "longer than 30 pages" <<<"$STEP_LOG"; then
  echo "✓   … the read failed at its cap"
else
  echo "✗   … the read did not fail at its cap. Output:"
  echo "$STEP_LOG" | sed 's/^/    /'
  failed=1
fi

reset_case
STUB_LABELS="$L"; CASE_HOOKS="new_page@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "an app's removal and re-add land on a new page after the full read's short page 1 ⇒ not armed" refused "while this step read it"

reset_case
STUB_LABELS="$L"; CASE_HOOKS="three_pages@activity"
approval > "$T/timeline.json"
run_step arm.sh
expect_arm "three new pages land after the full read, the last read's third with a next page ⇒ not armed (fails at its cap)" refused "could not read the PR timeline's newest events"

reset_case
STUB_LABELS="$L"
{ filler_pages 2; approval; } > "$T/timeline.json"
: > "$T/link-2"
run_step optiona.sh
expect_bypass "page 2 is full and has no Link header ⇒ does not count (the read fails closed)" 0

reset_case
STUB_LABELS="$L"
{ filler_pages 1; approval; } > "$T/timeline.json"
echo 'garbage' > "$T/link-1"
run_step optiona.sh
expect_bypass "page 1 is full and its Link header does not parse ⇒ does not count (the read fails closed)" 0

reset_case
STUB_LABELS="$L"
{ filler_pages 1; approval; } > "$T/timeline.json"
echo '<https://api.github.com/repositories/1/issues/123/timeline?per_page=100&page=3>; rel="next"' > "$T/link-1"
run_step optiona.sh
expect_bypass "page 1's next page is page 3 ⇒ does not count (the read fails closed)" 0

# The next page must be this PR's timeline, 100 entries a page: the readers
# read on by page number, so a next link to another PR's timeline, or to
# pages of another size, does not name the page they read.
reset_case
STUB_LABELS="$L"
{ filler_pages 1; approval; } > "$T/timeline.json"
echo '<https://api.github.com/repositories/1/issues/123/timeline?per_page=100&page=2>; rel="next"' > "$T/link-1"
run_step optiona.sh
expect_bypass "page 1's next page is page 2 of this PR's timeline, 100 a page ⇒ counts (control)" 1

reset_case
STUB_LABELS="$L"
{ filler_pages 1; approval; } > "$T/timeline.json"
echo '<https://api.github.com/repositories/1/issues/999/timeline?per_page=100&page=2>; rel="next"' > "$T/link-1"
run_step optiona.sh
expect_bypass "page 1's next page is another PR's timeline (issues/999) ⇒ does not count (the read fails closed)" 0

reset_case
STUB_LABELS="$L"
{ filler_pages 1; approval; } > "$T/timeline.json"
echo '<https://api.github.com/repositories/1/issues/123/timeline?per_page=50&page=2>; rel="next"' > "$T/link-1"
run_step optiona.sh
expect_bypass "page 1's next page has 50 entries a page (per_page=50) ⇒ does not count (the read fails closed)" 0

reset_case
STUB_LABELS="$L"
jq -cn --argjson a "$(ev labeled "$L" "$PERSON" User 09:00:00 1)" \
  '[range(99) | {event: "commented", created_at: "2026-12-01T08:30:00Z", actor: {login: "reviewer", type: "User"}}] + [$a]' \
  > "$T/timeline.json"
run_step optiona.sh
expect_bypass "exactly 100 events on one page with no Link header (a list of one page) ⇒ counts" 1
expect_count "  … after one page read: the read ends where GitHub says, not on the next, empty page" "$T/timeline-attempts" 1

reset_case
STUB_LABELS="$L"
approval '{"event":"unlabeled","label":{"name":""},"created_at":"2026-12-01T09:30:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}' > "$T/timeline.json"
run_step arm.sh
expect_arm "a label event with an empty label name after the approval ⇒ not armed (the read fails)" refused "could not re-read the PR timeline"
run_step optiona.sh
expect_bypass "  … and Option A releases nothing on it" 0

reset_case
STUB_LABELS="$L"
approval '{"event":"","label":{"name":"auto-merge-approved"},"created_at":"2026-12-01T09:30:00Z","actor":{"login":"claude-builder[bot]","type":"Bot"}}' > "$T/timeline.json"
run_step arm.sh
expect_arm "an entry with an empty event name after the approval ⇒ not armed (the read fails)" refused "could not re-read the PR timeline"

echo ""
echo "— drift guard —"
cat > "$T/drift.py" <<'PY'
import re, sys
ca, sp, readme = sys.argv[1], sys.argv[2], sys.argv[3]
src = {ca: open(ca).read(), sp: open(sp).read(), readme: open(readme).read()}
def norm(t):
    return [l.strip() for l in t.splitlines() if l.strip()]
def quoted(name):
    return lambda s: re.findall(r"^ *" + name + r"='(.*?)'\n", s, re.S | re.M)
def function(name):
    return lambda s: [m[1] for m in re.findall(r"^( *)" + name + r"\(\) \{(.*?)\n\1\}$", s, re.S | re.M)]
def human_disable(s):
    return re.findall(r"human_disable=\$\(printf '%s' \"\$timeline\" \| jq -rs '(.*?)'\)", s, re.S)
# The entry check inside timeline_page, and its copy in the README audit's
# timeline_entries: from its first line to its error.
def entry_check(s):
    return re.findall(r'^ *(\| if \(\$body \| type\) == "array" and all\(\$body\[\]; type == "object"\n.*?'
                      r'\n *then \. else error\("not a page of timeline events"\) end)', s, re.S | re.M)
checks = [
    ("newest_label_touch", quoted("newest_label_touch"), {ca: 4, sp: 3, readme: 1}),
    ("timeline_page", function("timeline_page"), {ca: 4, sp: 3}),
    ("the timeline entry check", entry_check, {ca: 4, sp: 3, readme: 1}),
    ("read_timeline", function("read_timeline"), {ca: 4, sp: 3}),
    ("head_pushed_at", function("head_pushed_at"), {ca: 3, sp: 3}),
    ("bypass_verdict", function("bypass_verdict"), {ca: 3, sp: 3}),
    ("the human-disable jq", human_disable, {ca: 2, sp: 0}),
    ("read_timeline_tail", function("read_timeline_tail"), {ca: 1, sp: 1}),
    ("timeline_changes", quoted("timeline_changes"), {ca: 1, sp: 1}),
    ("server_time", function("server_time"), {ca: 1, sp: 1}),
]
ok = True
for name, find, want in checks:
    copies = []
    for path, n in want.items():
        found = find(src[path])
        if len(found) != n:
            print(f"✗ {path} has {len(found)} copies of {name}, want {n}")
            ok = False
        copies += [norm(c) for c in found]
    if copies and any(c != copies[0] for c in copies):
        print(f"✗ the copies of {name} differ — the steps would disagree about who touched a label or when the head moved")
        ok = False
    elif copies:
        print(f"✓ all {len(copies)} copies of {name} are the same text")
sys.exit(0 if ok else 1)
PY
python3 "$T/drift.py" "$WF" "$SP" README.md || failed=1
# Negative controls: one copy edited must fail the guard, or it guards
# nothing — in each of safe-paths' three copies, in an arm-step copy, in the
# README audit's copy, and in the arm step's human-disable jq. mutate edits one line only: the Nth that
# holds the text, by plain string match (awk index, no regex).
mutate() { # <file> <text> <replacement> <which occurrence> <description>
  awk -v from="$2" -v to="$3" -v want="$4" '
    !done && index($0, from) {
      n++
      if (n == want) {
        i = index($0, from)
        $0 = substr($0, 1, i - 1) to substr($0, i + length(from))
        done = 1
      }
    }
    { print }' "$1" > "$T/mutant.yml"
  if [ "$(diff "$1" "$T/mutant.yml" | grep -c '^[<>]' || true)" -ne 2 ]; then
    echo "✗ negative control: could not edit exactly one line ($5)"
    failed=1
  elif { [ "$1" = "$SP" ] && python3 "$T/drift.py" "$WF" "$T/mutant.yml" README.md > /dev/null; } \
      || { [ "$1" = "$WF" ] && python3 "$T/drift.py" "$T/mutant.yml" "$SP" README.md > /dev/null; } \
      || { [ "$1" = README.md ] && python3 "$T/drift.py" "$WF" "$SP" "$T/mutant.yml" > /dev/null; }; then
    echo "✗ negative control: the guard passed with $5 — it cannot catch drift"
    failed=1
  else
    echo "✓ negative control: $5 fails the guard"
  fi
}
mutate "$SP" '$last.actor.type != "User"' '$last.actor.type == "Bot"' 1 "safe-paths' classify jq program edited"
mutate "$SP" '$last.actor.type != "User"' '$last.actor.type == "Bot"' 2 "safe-paths' bypass re-read jq program edited"
mutate "$SP" 'for page in $(seq 1 30); do' 'for page in $(seq 1 300); do' 1 "safe-paths' classify page cap raised"
mutate "$SP" 'for page in $(seq 1 30); do' 'for page in $(seq 1 300); do' 2 "safe-paths' bypass re-read page cap raised"
mutate "$SP" '$last.actor.type != "User"' '$last.actor.type == "Bot"' 3 "safe-paths' enable step jq program edited"
mutate "$SP" 'for page in $(seq 1 30); do' 'for page in $(seq 1 300); do' 3 "safe-paths' enable step page cap raised"
mutate "$WF" 'and (.[0].timestamp | test(' 'and (.[0].timestamp | ascii_downcase | test(' 3 "the arm step's push-time check edited"
mutate "$SP" 'select($seen[key] | not)' 'select($seen[key] | not | not)' 1 "safe-paths' timeline_changes edited"
mutate "$WF" 'select($seen[key] | not)' 'select($seen[key] | not | not)' 1 "the arm step's timeline_changes edited"
mutate "$SP" 'for page in $(seq "$first" "$((first + 2))"); do' 'for page in $(seq "$first" "$((first + 9))"); do' 1 "safe-paths' read_timeline_tail page cap raised"
mutate "$WF" 'select(.value > 0)' 'select(.value >= 0)' 1 "the arm step's read_timeline_tail anchored on an empty page"
mutate "$WF" 'and (.event | type) == "string" and .event != ""' 'and (.event | type) == "string"' 1 "the hold step's timeline_page entry check loosened"
mutate "$WF" 'then (.label.name | type) == "string" and .label.name != ""' 'then (.label.name | type) == "string"' 2 "Option A's timeline_page takes an empty label name"
mutate "$SP" 'if $page > 1 then error("a page after the first with no Link header") else [] end' '[]' 1 "safe-paths' classify timeline_page takes a later page with no Link header"
mutate "$SP" 'or (.[0] | test("[?&]per_page=100(&|$)") | not)' 'or false' 3 "safe-paths' enable step timeline_page follows a next page of any size"
mutate "$WF" '!= next ]; then' '!= next ] && false; then' 5 "the arm step's read_timeline_tail reads on past a last page"
mutate "$SP" 'Jul: "07"' 'Jul: "08"' 1 "safe-paths' server_time edited"
mutate "$WF" '. >= $read_at' '. > $read_at' 1 "the arm step's timeline_changes loosened to commits dated after the clock"
mutate README.md '$last.actor.type != "User"' '$last.actor.type == "Bot"' 1 "the README audit's newest_label_touch edited"
mutate README.md 'then (.label.name | type) == "string" and .label.name != ""' 'then (.label.name | type) == "string"' 1 "the README audit's entry check takes an empty label name"
# The arm step's copy is the second human-disable jq in the file.
awk '/and \(\(\.actor\.login \/\/ ""\) != "github-actions\[bot\]"\)\)/ { n++; if (n == 2) sub(/!= "github-actions\[bot\]"/, "== \"x\"") } { print }' "$WF" > "$T/wf-mutant.yml"
if [ "$(diff "$WF" "$T/wf-mutant.yml" | grep -c '^[<>]' || true)" -ne 2 ]; then
  echo "✗ negative control: could not edit the arm step's human-disable jq"
  failed=1
elif python3 "$T/drift.py" "$T/wf-mutant.yml" "$SP" README.md > /dev/null; then
  echo "✗ negative control: the guard passed with the arm step's human-disable jq edited"
  failed=1
else
  echo "✓ negative control: the arm step's human-disable jq edited fails the guard"
fi

echo ""
if [ "$failed" -gt 0 ]; then
  echo "FAIL: bypass-label actor case(s) regressed."
  exit 1
fi
echo "OK: all bypass-label actor cases pass."
