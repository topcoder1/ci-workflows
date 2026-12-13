#!/usr/bin/env bash
# Guards classify.mjs's handling of the top-level `review_gate:` key.
#
# The review gate reads `review_gate: shadow|enforce` from a repo's
# .github/risk-paths.yml. classify.mjs must accept both values, ignore the key
# when classifying, and reject any other value (or shape) naming the valid ones.
#
# The class each path must get is hardcoded. Read back from classify.mjs, a
# wrong class (or a typo in a rule) would agree with itself and pass; the
# negative control below shows the rules, not the paths, decide the class.
#
# Run from the repo root:
#   bash selftest/test_classify_review_gate_key.sh
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cp .github/scripts/classify.mjs .github/scripts/classifier-deps.mjs "$tmp/"
mkdir -p "$tmp/repo/.github"
failed=0

write() { printf '%s' "$1" > "$tmp/repo/.github/risk-paths.yml"; }

# The class classify.mjs gives the paths; when it exits non-zero, "exit <rc>: " and
# its first line on stderr, so the case fails naming why rather than ending the script.
classify() {
  local out rc
  set +e
  out=$(printf '%s\n' "$@" | (cd "$tmp/repo" && node "$tmp/classify.mjs" 2> "$tmp/stderr"))
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$out"
  else
    printf 'exit %s: %s' "$rc" "$(grep -m 1 . "$tmp/stderr" || true)"
  fi
}

expect() { # expect <want> <got> <description>
  if [ "$2" = "$1" ]; then
    echo "✓ $3"
  else
    echo "✗ $3: want '$1', got '$2'"
    failed=1
  fi
}

expect_fail() { # expect_fail <review_gate line> <description> [<text the message must also hold>]
  write "blocked: []
$1
"
  set +e
  out=$(cd "$tmp/repo" && echo "README.md" | node "$tmp/classify.mjs" 2>&1)
  rc=$?
  set -e
  if [ "$rc" -eq 1 ] && grep -q "review_gate must be shadow or enforce" <<<"$out" && grep -qF -- "${3:-}" <<<"$out"; then
    echo "✓ $2"
  else
    echo "✗ $2: expected exit 1 + 'review_gate must be shadow or enforce'${3:+ + '$3'}, got rc=$rc:"
    echo "$out" | sed 's/^/    /'
    failed=1
  fi
}

base="blocked: []
sensitive:
  - 'cmd/svc/**'
safe_test:
  - '**/*_test.go'
"

# The same class with and without the key, for a path in each class.
for case in "cmd/svc/main.go sensitive" "foo_test.go safe_test" "README.md standard"; do
  path=${case% *}
  want=${case#* }
  write "$base"
  expect "$want" "$(classify "$path")" "without the key, $path is $want"
  for mode in shadow enforce; do
    write "${base}review_gate: $mode
"
    expect "$want" "$(classify "$path")" "review_gate: $mode leaves $path as $want"
  done
done

# Negative control: a typo'd glob still parses and classifies every path. If
# this ever reads 'sensitive', the checks above stopped discriminating.
write "blocked: []
sensitive:
  - 'cmd/scv/**'
review_gate: enforce
"
expect standard "$(classify cmd/svc/main.go)" "a typo'd glob ('cmd/scv/**') leaves cmd/svc/main.go standard"

expect_fail "review_gate: on" "on is rejected"
expect_fail "review_gate: Enforce" "Enforce (case) is rejected"
expect_fail "review_gate: [shadow]" "a list is rejected"
expect_fail "review_gate: {mode: shadow}" "a mapping is rejected"
expect_fail "review_gate:" "an empty value is rejected"
expect_fail "review_gate: ''" "an empty string is rejected"
expect_fail "review_gate: &mode [*mode]" "a value that refers to itself is named, not a crash" "got a value that refers to itself."

exit "$failed"
