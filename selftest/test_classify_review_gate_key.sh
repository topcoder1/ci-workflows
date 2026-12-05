#!/usr/bin/env bash
# Guards classify.mjs's handling of the top-level `review_gate:` key.
#
# The review gate reads `review_gate: shadow|enforce` from a repo's
# .github/risk-paths.yml. classify.mjs must accept both values, ignore the key
# when classifying, and reject any other value (or shape) naming the valid ones.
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

classify() { printf '%s\n' "$@" | (cd "$tmp/repo" && node "$tmp/classify.mjs"); }

expect() { # expect <want> <got> <description>
  if [ "$2" = "$1" ]; then
    echo "✓ $3"
  else
    echo "✗ $3: want '$1', got '$2'"
    failed=1
  fi
}

expect_fail() { # expect_fail <review_gate line> <description>
  write "blocked: []
$1
"
  set +e
  out=$(cd "$tmp/repo" && echo "README.md" | node "$tmp/classify.mjs" 2>&1)
  rc=$?
  set -e
  if [ "$rc" -eq 1 ] && echo "$out" | grep -q "review_gate must be shadow or enforce"; then
    echo "✓ $2"
  else
    echo "✗ $2: expected exit 1 + 'review_gate must be shadow or enforce', got rc=$rc:"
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

# Same class with and without the key, for a path in each class.
for path in cmd/svc/main.go foo_test.go README.md; do
  write "$base"
  want=$(classify "$path")
  for mode in shadow enforce; do
    write "${base}review_gate: $mode
"
    expect "$want" "$(classify "$path")" "review_gate: $mode leaves $path as $want"
  done
done

expect_fail "review_gate: on" "on is rejected"
expect_fail "review_gate: Enforce" "Enforce (case) is rejected"
expect_fail "review_gate: [shadow]" "a list is rejected"
expect_fail "review_gate: {mode: shadow}" "a mapping is rejected"
expect_fail "review_gate:" "an empty value is rejected"
expect_fail "review_gate: ''" "an empty string is rejected"

exit "$failed"
