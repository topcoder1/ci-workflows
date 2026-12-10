#!/usr/bin/env bash
# Behavioral test: README.md's rollout audit, the loop that flags open armed
# PRs whose approval the person rule would not accept, must order a
# same-second tie by event id and must give no verdict on a partial read
# (Codex round 2, 2026-12-08), must read every open PR (Codex round 4,
# 2026-12-08), and must check every armed PR whatever its labels, judging
# each history exactly as the workflows do (Codex round 5, 2026-12-08), and
# must give no verdict on a timeline the workflows refuse to read (Codex
# round 8, 2026-12-09).
#
# The loop is how an operator finds arms placed on a bot's approval before
# the person rule shipped, and each line it prints is read as the verdict for
# that PR. Two ways it misled: it sorted the adds by time, login and account
# type, so in a same-second tie `topcoder1 User` sorted after
# `claude-builder[bot] Bot` and a bot's later re-add read as a person's; and
# it piped a `--paginate` read straight into `sort | tail`, so a failed later
# page still printed the earlier pages' newest add (a person's, while the
# bot's re-add sat on the page that failed), and the loop exited 0. And it
# listed the PRs with `gh pr list --label auto-merge-approved -L 1000`, which
# stops at 1000 labeled open PRs, before the filter for armed ones, and says
# nothing: an armed PR past the first 1000 got no line at all. And it listed
# only PRs that carry the label now, so an arm placed on a bot's approval
# whose label was removed later got no line; and it broke a same-second tie
# of adds with no event ids by `sort`, so a person's add and a bot's re-add
# read as the person's, which the workflows reject. It now runs the
# workflows' own jq (newest_label_touch, copied unchanged; the drift guard
# in selftest/test_automerge_bypass_label_actor.sh compares the copies).
#
# The loop is EXTRACTED from README.md and run against a stub `gh` that
# answers the PR list and the timeline reads the way gh does: it applies the
# loop's own --jq filter to each fixture page in turn (only the first without
# --paginate), or, with no --jq, prints the pages as one array, as gh 2.97
# does; when a page fails, it has printed the earlier pages and then prints
# the error body to stdout and exits 1. It answers `gh pr list` too, cut at
# its -L as gh cuts it, so a capped list fails pin 6. Every expected line is
# hardcoded. Pins:
#
#   1. A same-second tie goes to the higher event id: a bot's re-add whose id
#      is higher, though its login sorts first, is the newest add (flagged).
#   2. Event ids compare as numbers: id 1000 is newer than id 999.
#   3. A timeline page that fails gives that PR no verdict line, an UNREAD
#      note instead, and the loop exits 1 after the other PRs' verdicts.
#   4. A PR list that cannot be read in full (its second page fails, after
#      the first printed PRs) gives no verdicts and exits 1.
#   5. A PR that carries the label with no touch of it on its timeline is
#      flagged; a person's add after a bot's is accepted, with its time
#      (control).
#   6. Every open PR is read: an armed PR listed after 1006 labeled ones
#      still gets its line.
#   7. Every armed PR is checked, whatever labels it carries now: one whose
#      bot-added label was removed later is flagged (Codex round 5). Controls:
#      an armed PR whose timeline never carried the label, and a labeled PR
#      that is not armed, get no line.
#   8. A same-second tie of a person's add and a bot's re-add, neither with
#      an event id, cannot be ordered, so it is flagged, as the workflows
#      refuse it (Codex round 5), rather than read as the person's.
#   9. The loop reads the PR list line by line: zsh does not split an
#      unquoted "$prs", so `for pr in $prs` audits only the first PR there.
#  10. Before judging, the loop applies the workflows' own entry check
#      (timeline_entries, its lines compared with their page reads' by the
#      drift guard): an entry with no event name ({}), a bot's label removal
#      with no label name, after a person's add, or a person's add whose time
#      is not a UTC time gives that PR no verdict, an UNREAD note instead, and
#      the loop exits 1, as the workflows refuse to read such a timeline
#      (Codex round 8); before, the first two read as accepted. Controls: a
#      person's add alone is accepted; a person's add, then a bot's removal
#      that names the label, is flagged.
#
# Run from the repo root:
#   bash selftest/test_readme_rollout_audit.sh
set -euo pipefail

failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# The fenced bash block after the sentence that introduces it.
awk '
  index($0, "To find open armed PRs whose approval the new rules would not accept") { found = 1; next }
  found && !inblock && /^ *```bash$/ { inblock = 1; next }
  inblock && /^ *```$/ { exit }
  inblock { sub(/^  /, ""); print }
' README.md > "$T/loop.sh"
if ! grep -qE 'state[= ]open' "$T/loop.sh" || ! grep -q 'timeline' "$T/loop.sh" \
    || ! grep -q "newest_label_touch='" "$T/loop.sh"; then
  echo "✗ could not extract the rollout audit loop from README.md"
  exit 1
fi
echo "✓ extracted the rollout audit loop ($(wc -l < "$T/loop.sh" | tr -d ' ') lines)"
# zsh, macOS's default shell, does not split an unquoted "$prs", so a loop
# over `for pr in $prs` audits only the first PR there and exits 0 (checked
# by hand; CI has no zsh). The loop must read the list line by line.
if grep -qF 'done <<<"$prs"' "$T/loop.sh" && ! grep -qE 'for [a-z_]+ in \$prs' "$T/loop.sh"; then
  echo "✓ the loop reads the PR list line by line, as zsh needs"
else
  echo "✗ the loop does not read the PR list line by line: under zsh it would audit only the first PR"
  failed=1
fi

# Fixture pages: $T/pages-<PR>.json holds one JSON array per line, page 1
# first; $T/fail-<PR> holds the number of the first page that fails.
# $T/pulls.json holds the open PRs the same way, 100 to a page, and
# $T/list-fails makes its second page fail.
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
filter=""
label=""
limit=30
paginate=0
prev=""
for a in "$@"; do
  case "$prev" in
    --jq) filter="$a" ;;
    --label) label="$a" ;;
    -L | --limit) limit="$a" ;;
  esac
  [ "$a" = "--paginate" ] && paginate=1
  prev="$a"
done
pages() { # <file> <first page that fails, or 0>
  local page=0 body seen=""
  while IFS= read -r body; do
    page=$((page + 1))
    if [ "$page" -gt 1 ] && [ "$paginate" -eq 0 ]; then
      break
    fi
    if [ "$page" -eq "$2" ]; then
      if [ -z "$filter" ] && [ -n "$seen" ]; then printf '%s' "$seen" | jq -cs add; fi
      echo '{"message":"Server Error","status":"502"}'
      echo "gh: Server Error (HTTP 502)" >&2
      exit 1
    fi
    if [ -n "$filter" ]; then
      printf '%s\n' "$body" | jq -r "$filter"
    else
      seen="$seen$body"$'\n'
    fi
  done < "$1"
  # With no --jq, gh prints the pages of an array as one array.
  if [ -z "$filter" ]; then printf '%s' "$seen" | jq -cs 'add // []'; fi
}
if [ "$1 $2" = "pr list" ]; then
  # The open PRs carrying the label, in list order, cut at -L as gh cuts them.
  [ -e "$STUB_DIR/list-fails" ] && { echo '{"message":"Bad Gateway"}'; exit 1; }
  jq -cs --arg l "$label" --argjson n "$limit" 'add
    | map(select($l == "" or any(.labels[]; (.name | ascii_downcase) == ($l | ascii_downcase))))
    | .[:$n] | map({number, autoMergeRequest: .auto_merge})' "$STUB_DIR/pulls.json" | jq -r "$filter"
  exit 0
fi
case "$2" in
  */pulls\?*)
    fail_at=0
    [ -e "$STUB_DIR/list-fails" ] && fail_at=2
    pages "$STUB_DIR/pulls.json" "$fail_at"
    exit 0 ;;
esac
n=$(printf '%s\n' "$*" | sed -n 's|.*/issues/\([0-9][0-9]*\)/timeline.*|\1|p')
[ -n "$n" ] || { echo "gh-stub: unexpected call: $*" >&2; exit 64; }
pages "$STUB_DIR/pages-$n.json" "$(cat "$STUB_DIR/fail-$n" 2>/dev/null || echo 0)"
STUB
chmod +x "$T/bin/gh"

# touch <labeled|unlabeled> <login> <type> <HH:MM:SS> [id] — one add or
# removal of the label; with no id, the event has none.
touch_label() {
  jq -cn --arg e "$1" --arg a "$2" --arg ty "$3" --arg t "2026-12-01T${4}Z" --argjson id "${5:-null}" \
    '{event: $e, label: {name: "auto-merge-approved"}, created_at: $t, actor: {login: $a, type: $ty}}
      + (if $id == null then {} else {id: $id} end)'
}
add() { touch_label labeled "$@"; }
page() { printf '%s\n' "$@" | jq -cs .; }

APP='claude-builder[bot]'
PERSON=topcoder1

# PR 11 (pin 1): a person's add, then a bot's re-add in the same second.
page "$(add "$PERSON" User 09:00:00 500)" "$(add "$APP" Bot 09:00:00 900)" > "$T/pages-11.json"
# PR 12 (pin 2): ids 999 and 1000 in one second; lexical order would pick 999.
page "$(add "$PERSON" User 09:00:00 999)" "$(add "$APP" Bot 09:00:00 1000)" > "$T/pages-12.json"
# PR 13 (pin 3): the person's add on page 1; page 2, with the bot's later
# re-add, fails.
{ page "$(add "$PERSON" User 09:00:00 500)"; page "$(add "$APP" Bot 10:00:00 900)"; } > "$T/pages-13.json"
echo 2 > "$T/fail-13"
# PR 14 (pin 5): the label on the PR, no touch of it on the timeline.
page '{"event":"commented","created_at":"2026-12-01T09:00:00Z","id":7}' > "$T/pages-14.json"
# PR 15 (pin 5, control): a person's add after a bot's.
page "$(add "$APP" Bot 08:00:00 100)" "$(add "$PERSON" User 09:00:00 500)" > "$T/pages-15.json"
# PR 16 (pin 6): a bot's add, on a PR listed after 1006 labeled open PRs.
page "$(add "$APP" Bot 11:00:00 1600)" > "$T/pages-16.json"
# PR 17 (pin 7): a bot's add, removed later; armed, without the label now.
page "$(add "$APP" Bot 08:00:00 100)" "$(touch_label unlabeled "$APP" Bot 09:00:00 200)" > "$T/pages-17.json"
# PR 19 (pin 8): a person's add and a bot's re-add in one second, no ids.
page "$(add "$APP" Bot 09:00:00)" "$(add "$PERSON" User 09:00:00)" > "$T/pages-19.json"
# PR 20 (pin 7, control): armed; its timeline never carried the label.
page '{"event":"commented","created_at":"2026-12-01T09:00:00Z","id":8}' > "$T/pages-20.json"
# PR 21 (pin 10, Codex's case): a person's add, then an entry with no event.
page "$(add "$PERSON" User 09:00:00 500)" '{}' > "$T/pages-21.json"
# PR 22 (pin 10, Codex's case): a person's add, then a bot's removal that
# names no label.
page "$(add "$PERSON" User 09:00:00 500)" \
  '{"event":"unlabeled","created_at":"2026-12-01T10:00:00Z","id":600,"actor":{"login":"claude-builder[bot]","type":"Bot"}}' \
  > "$T/pages-22.json"
# PR 23 (pin 10, control): a person's add alone.
page "$(add "$PERSON" User 09:00:00 500)" > "$T/pages-23.json"
# PR 24 (pin 10, control): a person's add, then a bot's removal that names
# the label.
page "$(add "$PERSON" User 09:00:00 500)" "$(touch_label unlabeled "$APP" Bot 10:00:00 600)" > "$T/pages-24.json"
# PR 25 (pin 10): a person's add whose time is not a UTC time.
add "$PERSON" User 09:00:00 500 | jq -c '.created_at = "2026-12-01 09:00:00" | [.]' > "$T/pages-25.json"
# The open PRs: 11 to 15, 19 and 21 to 25 armed and labeled; 17 and 20 armed
# without the label; 18 labeled but not armed (pin 7); 1000 more labeled, not
# armed; then 16.
# pr <number> <armed: 0 or 1> <labeled: 0 or 1>
pr() {
  jq -cn --argjson n "$1" --argjson a "$2" --argjson l "$3" \
    '{number: $n, auto_merge: (if $a == 1 then {merge_method: "squash"} else null end),
      labels: [if $l == 1 then {name: "auto-merge-approved"} else {name: "docs"} end]}'
}
{
  for n in 11 12 13 14 15 19 21 22 23 24 25; do pr "$n" 1 1; done
  pr 17 1 0
  pr 18 0 1
  pr 20 1 0
  jq -cn 'range(2000; 3000) | {number: ., auto_merge: null, labels: [{name: "auto-merge-approved"}]}'
  pr 16 1 1
} | jq -cs '. as $all | range(0; length; 100) | $all[.:. + 100]' > "$T/pulls.json"

run_loop() {
  set +e
  (cd "$T" && PATH="$T/bin:$PATH" STUB_DIR="$T" bash "$T/loop.sh" > "$T/out" 2> "$T/err")
  rc=$?
  set -e
}
expect_unread() { # <description> <PR number>
  if grep -q "^#$2 " "$T/out"; then
    echo "✗ $1 — want no verdict for #$2, got:"
    grep "^#$2 " "$T/out" | sed 's/^/    /'
    failed=1
  elif grep -qxF "#$2 UNREAD: its timeline holds an entry the workflows refuse to read, so no verdict; judge that PR by hand" "$T/err"; then
    echo "✓ $1"
  else
    echo "✗ $1 — want an UNREAD note for #$2. stderr:"
    sed 's/^/    /' "$T/err"
    failed=1
  fi
}
expect_line() { # <description> <line>
  if grep -qxF -- "$2" "$T/out"; then
    echo "✓ $1"
  else
    echo "✗ $1 — want the line '$2'. stdout:"
    sed 's/^/    /' "$T/out"
    echo "  stderr:"
    sed 's/^/    /' "$T/err"
    failed=1
  fi
}

run_loop
expect_line "a same-second tie goes to the higher event id, not the login that sorts last" \
  "#11 FLAGGED: the label's newest touch is not a person's labeled event"
expect_line "event ids compare as numbers (1000 is newer than 999)" \
  "#12 FLAGGED: the label's newest touch is not a person's labeled event"
expect_line "a PR that carries the label with no touch of it on its timeline is flagged" \
  "#14 FLAGGED: the label is on the PR, but its timeline shows no touch of it"
expect_line "a person's add after a bot's is accepted, with its time (control)" \
  "#15 accepted: the label's newest touch is a person's labeled event, at 2026-12-01T09:00:00Z"
expect_line "every open PR is read: an armed PR after 1006 labeled ones gets its line" \
  "#16 FLAGGED: the label's newest touch is not a person's labeled event"
expect_line "an armed PR whose bot-added label was removed later is flagged, though it lacks the label now" \
  "#17 FLAGGED: the label's newest touch is not a person's labeled event"
expect_line "a same-second tie with no event ids cannot be ordered, so it is flagged, not read as the person's" \
  "#19 FLAGGED: the label's newest touch is not a person's labeled event"
expect_unread "a person's add, then an entry with no event: no verdict, as the workflows refuse it (Codex's case)" 21
expect_unread "a person's add, then a bot's removal that names no label: no verdict (Codex's case)" 22
expect_line "a person's add alone is accepted (control)" \
  "#23 accepted: the label's newest touch is a person's labeled event, at 2026-12-01T09:00:00Z"
expect_line "a person's add, then a bot's removal that names the label, is flagged (control)" \
  "#24 FLAGGED: the label's newest touch is not a person's labeled event"
expect_unread "a person's add whose time is not a UTC time: no verdict" 25
if grep -qE '^#(18|20) ' "$T/out" "$T/err"; then
  echo "✗ a PR that is not armed, or whose timeline never carried the label, got a line:"
  grep -hE '^#(18|20) ' "$T/out" "$T/err" | sed 's/^/    /'
  failed=1
else
  echo "✓ no line for a labeled PR that is not armed, or an armed one that never carried the label (controls #18, #20)"
fi
if grep -q '^#13 ' "$T/out"; then
  echo "✗ a failed timeline page still printed a verdict for #13:"
  grep '^#13 ' "$T/out" | sed 's/^/    /'
  failed=1
elif ! grep -q '^#13 UNREAD' "$T/err"; then
  echo "✗ a failed timeline page gave #13 no verdict but no UNREAD note either. stderr:"
  sed 's/^/    /' "$T/err"
  failed=1
else
  echo "✓ a failed timeline page gives that PR no verdict, only an UNREAD note"
fi
if [ "$rc" -ne 0 ]; then
  echo "✓ … and the loop exits nonzero (rc=$rc) after the other PRs' verdicts"
else
  echo "✗ the loop exited 0 although a timeline read failed"
  failed=1
fi

# Pin 10's exit status on its own: with #13's page served, the entries the
# workflows refuse still make the loop exit 1.
rm -f "$T/fail-13"
run_loop
if [ "$rc" -ne 0 ] && grep -q '^#13 FLAGGED' "$T/out" && ! grep -q '^#13 UNREAD' "$T/err"; then
  echo "✓ with every page read, the entries the workflows refuse still make the loop exit nonzero (rc=$rc)"
else
  echo "✗ with every page read: rc=$rc (want nonzero, from #21, #22 and #25), stdout:"
  sed 's/^/    /' "$T/out"
  failed=1
fi

: > "$T/list-fails"
run_loop
if [ "$rc" -ne 0 ] && ! grep -q '^#' "$T/out"; then
  echo "✓ a PR list that cannot be read in full gives no verdicts and exits nonzero (rc=$rc)"
else
  echo "✗ a PR list that cannot be read in full: rc=$rc, stdout:"
  sed 's/^/    /' "$T/out"
  failed=1
fi

echo ""
if [ "$failed" -gt 0 ]; then
  echo "FAIL: README rollout audit case(s) regressed."
  exit 1
fi
echo "OK: README rollout audit cases pass."
