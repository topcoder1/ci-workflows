#!/usr/bin/env bash
# Behavioral test: the risk bypass label (`risk_bypass_label`, default
# auto-merge-approved) counts only when a PERSON applied it, in
# claude-author-automerge.yml's Option A step and in its risk-tier revoke.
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
# The steps' bash is EXTRACTED from the workflow YAML (the shipped script,
# not a mirrored copy) and run against a stubbed `gh`. LABELS_JSON is the
# event payload's label list, which Option A used to read; the cases pass
# it so they show the payload no longer decides.
#
#   Option A (bypass_label):
#    1. applied by a person ⇒ bypass=1, also when the event payload
#       predates the label.
#    2. applied by a GitHub App or github-actions[bot] (type Bot), or with
#       no actor ⇒ bypass=0, also when the label is in the payload.
#    3. re-added by a bot after a person's add ⇒ bypass=0; re-added by a
#       person after a bot's add ⇒ bypass=1.
#    4. the deciding event on page 2 of the timeline, both ways round.
#    5. a bot's removal and a person's re-add in the same (whole) second ⇒
#       bypass=0 (their order is unknown).
#    6. only the configured name, matched exactly, counts; a CONTROL that
#       loosens the match to contains() must fail the case.
#    7. labels or timeline unreadable after 3 attempts, or a timeline jq
#       cannot read ⇒ bypass=0 and exit 0 (the risk scan then decides; the
#       step never fails the job); a read that recovers on a retry counts.
#    8. label not on the PR ⇒ bypass=0 without a timeline read; input empty
#       ⇒ bypass=0 without any call.
#
#   Risk-tier revoke (risk_revoke), for a label that landed after Option A
#   read the labels:
#    9. applied by a person ⇒ the revoke stands down.
#   10. applied or re-added by a bot, the deciding bot event on page 2, or
#       an unreadable timeline ⇒ the arm is disarmed.
#
#   Drift guard: every copy of the `newest_label_touch` jq program (three in
#   claude-author-automerge.yml, one in safe-paths-automerge.yml) is the
#   same text, with a negative control that edits one copy.
#
# Structural pins: Option A no longer reads the event payload's labels, and
# the always() error revoke counts a failed Option A step.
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
# 0a. Extract the two steps' run blocks — the shipped bash.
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
for f in optiona revoke; do
  if ! grep -q 'BYPASS_LABEL' "$T/$f.sh" || ! grep -q 'GITHUB_OUTPUT' "$T/$f.sh"; then
    echo "✗ could not extract the $f run block from $WF"
    exit 1
  fi
  if grep -q '${{' "$T/$f.sh"; then
    echo "✗ the $f run block contains \${{ }} interpolation — untestable standalone and an injection-risk pattern"
    failed=1
  fi
done
echo "✓ extracted Option A ($(wc -l < "$T/optiona.sh" | tr -d ' ') lines) and the risk-tier revoke ($(wc -l < "$T/revoke.sh" | tr -d ' ') lines)"

# ---------------------------------------------------------------------------
# 0b. Structural pins.
# ---------------------------------------------------------------------------
if awk '/^      - name: Check risk bypass label \(Option A\)$/ { f = 1; next } f && /^      - name:/ { exit } f' "$WF" \
    | grep -q 'github.event.pull_request.labels'; then
  echo "✗ Option A still reads the event payload's labels — the payload neither says who applied a label nor shows one applied after the event"
  failed=1
else
  echo "✓ Option A reads the live labels, not the event payload"
fi
if awk '/^      - name: Revoke auto-merge if gates errored$/ { f = 1 } f && /^        env:/ { exit } f' "$WF" \
    | grep -qF "steps.bypass_label.outcome == 'failure'"; then
  echo "✓ the error revoke counts a failed Option A step (it would skip the risk scan and the risk-tier revoke)"
else
  echo "✗ the error revoke does not count steps.bypass_label.outcome == 'failure' — a failed Option A step leaves a standing arm"
  failed=1
fi

# ---------------------------------------------------------------------------
# 0c. Stubs. `gh` dispatches on argv and logs every call; `sleep` no-ops the
#     retry backoffs. Knobs (env):
#       STUB_LABELS              — newline-separated live label names
#       STUB_LABELS_FAIL_TIMES   — first N label reads fail (HTTP-500 shape)
#       STUB_TIMELINE_FILE       — raw bytes the timeline read prints: one
#                                  JSON array per page, as `gh api
#                                  --paginate` prints them, or garbage
#       STUB_TIMELINE_FAIL_TIMES — first N timeline reads fail
#       STUB_HEAD                — the live head the revoke's ownership
#                                  check reads (this run's head: proceed)
# ---------------------------------------------------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
echo "$args" >> "$CALLS_LOG"
bump() { local f="$1" n; n=$(cat "$f" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$f"; echo "$n"; }
case "$args" in
  *issues/*/labels*)
    n=$(bump "$STUB_DIR/labels-attempts")
    if [ "$n" -le "${STUB_LABELS_FAIL_TIMES:-0}" ]; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    printf '%s\n' "${STUB_LABELS:-}"
    ;;
  *issues/*/timeline*)
    n=$(bump "$STUB_DIR/timeline-attempts")
    if [ "$n" -le "${STUB_TIMELINE_FAIL_TIMES:-0}" ]; then
      echo "gh: Internal Server Error (HTTP 500)" >&2
      exit 1
    fi
    cat "$STUB_TIMELINE_FILE"
    ;;
  "api repos/"*"/pulls/"*) printf '%s\n' "$STUB_HEAD" ;;
  "pr merge --disable-auto "*) echo disarm >> "$STUB_DIR/disarms" ;;
  "pr view "*) echo OFF ;;
  *)
    echo "gh-stub: unexpected call: $args" >&2
    exit 64
    ;;
esac
STUB
chmod +x "$T/bin/gh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/sleep"

# ev <labeled|unlabeled> <label> <actor login, or - for none> <actor type> <HH:MM:SS>
ev() {
  if [ "$3" = "-" ]; then
    jq -cn --arg e "$1" --arg l "$2" --arg t "2026-12-01T${5}Z" \
      '{event: $e, label: {name: $l}, actor: null, created_at: $t}'
  else
    jq -cn --arg e "$1" --arg l "$2" --arg a "$3" --arg ty "$4" --arg t "2026-12-01T${5}Z" \
      '{event: $e, label: {name: $l}, actor: {login: $a, type: $ty}, created_at: $t}'
  fi
}
# page <event JSON>... — one page of the timeline, as one JSON array
page() { printf '%s\n' "$@" | jq -cs .; }

L=auto-merge-approved
APP='claude-builder[bot]'
GHA='github-actions[bot]'
PERSON=topcoder1
HEAD=0123456789abcdef0123456789abcdef01234567

reset_case() {
  STUB_LABELS=""; STUB_LABELS_FAIL_TIMES=0; STUB_TIMELINE_FAIL_TIMES=0
  CASE_BYPASS_LABEL="$L"; CASE_EVENT_LABELS_JSON='[]'
  echo '[]' > "$T/timeline.json"
}

run_step() { # <extracted script>
  OUT_FILE="$T/gh-output.txt"
  CALLS_LOG="$T/calls.log"
  : > "$OUT_FILE"
  : > "$CALLS_LOG"
  rm -f "$T/labels-attempts" "$T/timeline-attempts" "$T/disarms"
  set +e
  STEP_LOG=$(cd "$T" && \
    PATH="$T/bin:$PATH" GH_TOKEN=stub \
    GITHUB_REPOSITORY="acme/fixture" PR=123 PR_URL="https://github.com/acme/fixture/pull/123" \
    HEAD_SHA="$HEAD" STUB_HEAD="$HEAD" \
    BYPASS_LABEL="$CASE_BYPASS_LABEL" LABELS_JSON="$CASE_EVENT_LABELS_JSON" \
    GITHUB_OUTPUT="$OUT_FILE" STUB_DIR="$T" CALLS_LOG="$CALLS_LOG" \
    STUB_LABELS="$STUB_LABELS" STUB_LABELS_FAIL_TIMES="$STUB_LABELS_FAIL_TIMES" \
    STUB_TIMELINE_FILE="$T/timeline.json" STUB_TIMELINE_FAIL_TIMES="$STUB_TIMELINE_FAIL_TIMES" \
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

# 4. The deciding event on page 2 of the per-page arrays.
reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
{ page "$(ev labeled "$L" "$PERSON" User 09:00:00)"
  page "$(ev unlabeled "$L" "$APP" Bot 10:00:00)" "$(ev labeled "$L" "$APP" Bot 11:00:00)"; } > "$T/timeline.json"
run_step optiona.sh
expect_bypass "multi-page timeline: a bot's re-add on page 2 ⇒ does not count" 0

reset_case
STUB_LABELS="$L"
{ page "$(ev labeled "$L" "$APP" Bot 09:00:00)"
  page "$(ev unlabeled "$L" "$PERSON" User 10:00:00)" "$(ev labeled "$L" "$PERSON" User 11:00:00)"; } > "$T/timeline.json"
run_step optiona.sh
expect_bypass "multi-page timeline: a person's re-add on page 2 ⇒ counts" 1

# 5. Same second, unknown order ⇒ does not count.
reset_case
STUB_LABELS="$L"; CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" "$(ev unlabeled "$L" "$APP" Bot 10:00:00)" \
  "$(ev labeled "$L" "$PERSON" User 10:00:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "a bot's removal and a person's re-add in the same second ⇒ does not count (fail-safe)" 0

# 6. Only the configured name, exactly: a person's newer adds of near-miss
#    names do not vouch for a bot's add of the label itself. The CONTROL
#    loosens the name match to `contains` and must then count it, or the
#    case cannot catch a loose match.
reset_case
STUB_LABELS=$(printf '%s\n' "$L" 'auto-merge-approved-later'); CASE_EVENT_LABELS_JSON='[{"name":"auto-merge-approved"}]'
page "$(ev labeled "$L" "$APP" Bot 09:00:00)" \
  "$(ev labeled 'Auto-Merge-Approved' "$PERSON" User 09:30:00)" \
  "$(ev labeled 'auto-merge-approved-later' "$PERSON" User 10:00:00)" > "$T/timeline.json"
cp "$T/timeline.json" "$T/near-miss.json"
run_step optiona.sh
expect_bypass "a person's near-miss names do not vouch for a bot's label" 0
# shellcheck disable=SC2016  # the step's own jq text, matched literally
if SHIPPED='and .label.name == $label)' LOOSE='and (.label.name | contains($label)))' awk '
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
  echo "✗ CONTROL could not be built: Option A no longer has exactly one exact label-name match"
  failed=1
fi

reset_case
STUB_LABELS=$(printf '%s\n' 'auto-merge-approved-later' 'Auto-Merge-Approved')
page "$(ev labeled 'auto-merge-approved-later' "$PERSON" User 09:00:00)" \
  "$(ev labeled 'Auto-Merge-Approved' "$PERSON" User 09:30:00)" > "$T/timeline.json"
run_step optiona.sh
expect_bypass "near-miss label names on the PR ⇒ no bypass" 0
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

echo ""
echo "— risk-tier revoke (risk_revoke): a label that landed after Option A read the labels —"

# 9. A person's label ⇒ the revoke stands down.
reset_case
STUB_LABELS="$L"
page "$(ev labeled "$L" "$PERSON" User 09:00:00)" > "$T/timeline.json"
run_step revoke.sh
expect_revoke "applied by a person ⇒ the revoke stands down" skip

# 10. Anything else ⇒ disarm.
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
{ page "$(ev labeled "$L" "$PERSON" User 09:00:00)"
  page "$(ev unlabeled "$L" "$APP" Bot 10:00:00)" "$(ev labeled "$L" "$APP" Bot 11:00:00)"; } > "$T/timeline.json"
run_step revoke.sh
expect_revoke "multi-page timeline: a bot's re-add on page 2 ⇒ disarmed" disarm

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
echo "— drift guard —"
cat > "$T/drift.py" <<'PY'
import re, sys
want = {sys.argv[1]: 3, sys.argv[2]: 1}
copies = []
ok = True
for path, n in want.items():
    found = re.findall(r"^ *newest_label_touch='(.*?)'\n", open(path).read(), re.S | re.M)
    if len(found) != n:
        print(f"✗ {path} has {len(found)} copies of newest_label_touch, want {n}")
        ok = False
    copies += [[l.strip() for l in c.splitlines() if l.strip()] for c in found]
if ok and any(c != copies[0] for c in copies):
    print("✗ the newest_label_touch copies differ — the hold, the bypass checks and safe-paths would disagree about who touched a label")
    ok = False
if ok:
    print(f"✓ all {len(copies)} newest_label_touch copies are the same text")
sys.exit(0 if ok else 1)
PY
python3 "$T/drift.py" "$WF" "$SP" || failed=1
# Negative control: one copy edited must fail the guard, or it guards nothing.
sed 's/\.actor\.type == "User"/.actor.type != "Bot"/' "$SP" > "$T/sp-mutant.yml"
if [ "$(diff "$SP" "$T/sp-mutant.yml" | grep -c '^[<>]' || true)" -ne 2 ]; then
  echo "✗ negative control: could not edit exactly one line of safe-paths' copy"
  failed=1
elif python3 "$T/drift.py" "$WF" "$T/sp-mutant.yml" > /dev/null; then
  echo "✗ negative control: the guard passed with safe-paths' copy edited — it cannot catch drift"
  failed=1
else
  echo "✓ negative control: an edit to one copy fails the guard"
fi

echo ""
if [ "$failed" -gt 0 ]; then
  echo "FAIL: bypass-label actor case(s) regressed."
  exit 1
fi
echo "OK: all bypass-label actor cases pass."
