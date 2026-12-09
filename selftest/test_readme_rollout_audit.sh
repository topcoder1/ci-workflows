#!/usr/bin/env bash
# Behavioral test: README.md's rollout audit, the loop that lists open armed
# PRs whose newest add of the bypass label is a bot's, must order a
# same-second tie by event id and must give no verdict on a partial read
# (Codex round 2, 2026-12-08), and must read every open PR (Codex round 4,
# 2026-12-08).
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
# nothing: an armed PR past the first 1000 got no line at all.
#
# The loop is EXTRACTED from README.md and run against a stub `gh` that
# answers the PR list and the timeline reads the way gh does: it applies the
# loop's own --jq filter to each fixture page in turn (only the first without
# --paginate) and, when a page fails, has printed the earlier pages and then
# prints the error body to stdout and exits 1. It answers `gh pr list` too,
# cut at its -L as gh cuts it, so a capped list fails pin 6. Every expected
# line is hardcoded. Pins:
#
#   1. A same-second tie goes to the higher event id: a bot's re-add whose id
#      is higher, though its login sorts first, is the newest add.
#   2. Event ids compare as numbers: id 1000 is newer than id 999.
#   3. A timeline page that fails gives that PR no verdict line, an UNREAD
#      note instead, and the loop exits 1 after the other PRs' verdicts.
#   4. A PR list that cannot be read in full (its second page fails, after
#      the first printed PRs) gives no verdicts and exits 1.
#   5. A PR with no add of the label says so rather than printing a bare
#      number; a person's add reads as a person's (control).
#   6. Every open PR is read: an armed PR listed after 1006 labeled ones
#      still gets its line.
#   7. Only armed PRs that carry the label are checked (controls: an armed
#      PR without it, and a labeled PR that is not armed, get no line).
#
# Run from the repo root:
#   bash selftest/test_readme_rollout_audit.sh
set -euo pipefail

failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# The fenced bash block after the sentence that introduces it.
awk '
  index($0, "To find open PRs armed on an approval that a bot added") { found = 1; next }
  found && !inblock && /^ *```bash$/ { inblock = 1; next }
  inblock && /^ *```$/ { exit }
  inblock { sub(/^  /, ""); print }
' README.md > "$T/loop.sh"
if ! grep -qE 'state[= ]open' "$T/loop.sh" || ! grep -q 'timeline' "$T/loop.sh"; then
  echo "✗ could not extract the rollout audit loop from README.md"
  exit 1
fi
echo "✓ extracted the rollout audit loop ($(wc -l < "$T/loop.sh" | tr -d ' ') lines)"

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
  local page=0 body
  while IFS= read -r body; do
    page=$((page + 1))
    if [ "$page" -gt 1 ] && [ "$paginate" -eq 0 ]; then
      return 0
    fi
    if [ "$page" -eq "$2" ]; then
      echo '{"message":"Server Error","status":"502"}'
      echo "gh: Server Error (HTTP 502)" >&2
      exit 1
    fi
    printf '%s\n' "$body" | jq -r "$filter"
  done < "$1"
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

# add <login> <type> <HH:MM:SS> <id> — one add of the label
add() {
  jq -cn --arg a "$1" --arg ty "$2" --arg t "2026-12-01T${3}Z" --argjson id "$4" \
    '{event: "labeled", label: {name: "auto-merge-approved"}, created_at: $t, id: $id,
      actor: {login: $a, type: $ty}}'
}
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
# PR 14 (pin 5): no add of the label at all.
page '{"event":"commented","created_at":"2026-12-01T09:00:00Z","id":7}' > "$T/pages-14.json"
# PR 15 (pin 5, control): a person's add after a bot's.
page "$(add "$APP" Bot 08:00:00 100)" "$(add "$PERSON" User 09:00:00 500)" > "$T/pages-15.json"
# PR 16 (pin 6): a bot's add, on a PR listed after 1006 labeled open PRs.
page "$(add "$APP" Bot 11:00:00 1600)" > "$T/pages-16.json"
# The open PRs: 11 to 15 armed and labeled; 17 armed without the label and 18
# labeled but not armed (pin 7); 1000 more labeled, not armed; then 16.
# pr <number> <armed: 0 or 1> <labeled: 0 or 1>
pr() {
  jq -cn --argjson n "$1" --argjson a "$2" --argjson l "$3" \
    '{number: $n, auto_merge: (if $a == 1 then {merge_method: "squash"} else null end),
      labels: [if $l == 1 then {name: "auto-merge-approved"} else {name: "docs"} end]}'
}
{
  for n in 11 12 13 14 15; do pr "$n" 1 1; done
  pr 17 1 0
  pr 18 0 1
  jq -cn 'range(2000; 3000) | {number: ., auto_merge: null, labels: [{name: "auto-merge-approved"}]}'
  pr 16 1 1
} | jq -cs '. as $all | range(0; length; 100) | $all[.:. + 100]' > "$T/pulls.json"

run_loop() {
  set +e
  (cd "$T" && PATH="$T/bin:$PATH" STUB_DIR="$T" bash "$T/loop.sh" > "$T/out" 2> "$T/err")
  rc=$?
  set -e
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
  "#11 2026-12-01T09:00:00Z 900 claude-builder[bot] Bot"
expect_line "event ids compare as numbers (1000 is newer than 999)" \
  "#12 2026-12-01T09:00:00Z 1000 claude-builder[bot] Bot"
expect_line "a PR with no add of the label says so" \
  "#14 no add of the label on the timeline: check this PR by hand"
expect_line "a person's add after a bot's reads as a person's (control)" \
  "#15 2026-12-01T09:00:00Z 500 topcoder1 User"
expect_line "every open PR is read: an armed PR after 1006 labeled ones gets its line" \
  "#16 2026-12-01T11:00:00Z 1600 claude-builder[bot] Bot"
if grep -qE '^#1[78] ' "$T/out" "$T/err"; then
  echo "✗ a PR not both armed and labeled was checked:"
  grep -hE '^#1[78] ' "$T/out" "$T/err" | sed 's/^/    /'
  failed=1
else
  echo "✓ only armed PRs carrying the label are checked (controls #17, #18)"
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
