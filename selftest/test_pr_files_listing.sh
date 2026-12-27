#!/usr/bin/env bash
# Guards against reintroducing `gh pr diff` as the changed-file source in
# the reusable workflows.
#
# `gh pr diff` HTTP-406s once a PR's diff exceeds 20k lines ("Sorry, the
# diff exceeded the maximum number of lines"), which killed the automerge
# risk scan, safe-paths classify, pr-classify, and the codex cost gate on
# large PRs (a pull request in the fleet's private Claude configuration repository,
# 23k insertions / 161 files; earlier a fleet pull request, 261k lines). The paginated files API
# (`gh api repos/{o}/{r}/pulls/{n}/files --paginate`) lists names at any
# diff size; past its 3000-file listing cap the gating workflows fail
# closed instead of silently under-classifying.
#
# Run from the repo root:
#   bash selftest/test_pr_files_listing.sh
set -euo pipefail

failed=0

# 1. No reusable may EXECUTE `gh pr diff`. Mentions in comments and in
#    --allowedTools strings handed to review agents are fine.
viol=$(grep -rn 'gh pr diff' .github/workflows/*.yml \
  | grep -v 'allowedTools' \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
if [ -n "$viol" ]; then
  echo "✗ executable 'gh pr diff' found in reusables (use the paginated files API):"
  echo "$viol" | sed 's/^/    /'
  failed=1
else
  echo "✓ no executable 'gh pr diff' in .github/workflows/"
fi

# 2. Every changed-file consumer pins the paginated files API idiom.
for wf in claude-author-automerge safe-paths-automerge pr-classify codex-review lint prettier-autofix; do
  f=".github/workflows/${wf}.yml"
  if grep -q -- '--paginate' "$f" && grep -q 'pulls/' "$f" && grep -q '/files' "$f"; then
    echo "✓ ${wf}.yml lists changed files via the paginated files API"
  else
    echo "✗ ${wf}.yml is missing the paginated files API changed-file listing"
    failed=1
  fi
done

# 3. The merge gates must keep RENAME coverage: a rename's OLD path
#    (.previous_filename) must feed the classification, or moving a risky
#    file out of a gated tree reads as no-change. Same fail-open class as
#    the caller-side changes-classifier holes fixed fleet-wide 2026-08-06
#    (Codex pre-review of a fleet repo's quality-tests classifier).
#    pr-classify and codex-review's cost gate classify the same listing to
#    decide whether a review runs, so they are held to it too; their
#    behavior is pinned by test_pr_classify_rename_sources.sh and
#    test_codex_review_rename_sources.sh.
#    Match the FUNCTIONAL jq invocation, not the bare field name, and in code
#    only — these workflows carry doc-comments mentioning previous_filename,
#    and a comment must not satisfy this check after the real call is removed.
for wf in claude-author-automerge safe-paths-automerge pr-classify codex-review; do
  f=".github/workflows/${wf}.yml"
  code=$(grep -vE '^[[:space:]]*#' "$f" || true)
  if grep -qE 'select\(\.previous_filename\)' <<<"$code"; then
    echo "✓ ${wf}.yml classifies renames via previous_filename"
  else
    echo "✗ ${wf}.yml lost rename coverage — the select(.previous_filename) jq call must feed the classification"
    failed=1
  fi
done

# 4. Gating consumers of the listing must keep failing CLOSED at the files
#    API's 3,000-entry truncation cap (a truncated listing can hide risky
#    paths past the cap; under-classifying there is fail-open).
for wf in claude-author-automerge safe-paths-automerge pr-classify codex-review; do
  f=".github/workflows/${wf}.yml"
  if grep -qE -- '-ge 3000' "$f"; then
    echo "✓ ${wf}.yml fails closed at the 3000-file listing cap"
  else
    echo "✗ ${wf}.yml lost the 3000-file truncation guard (-ge 3000, fail closed)"
    failed=1
  fi
done

exit "$failed"
