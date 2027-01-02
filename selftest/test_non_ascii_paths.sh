#!/usr/bin/env bash
# A path must be judged as the folder a disk puts it in, not only as it is
# spelled.
#
# Why. Some disks give several spellings one file: on a Mac, `SCRIPTS`,
# `scripts` and `scripts` with a long s (U+017F) are the same folder. The
# classifier matched names as spelled, folding only A-Z, so a pull request that
# ADDS a file under such a look-alike of a gated folder classified `standard`,
# and a checkout on such a disk wrote the file into the gated folder itself.
#
# The rule: a path holding any character outside ASCII is `blocked`, in every
# repo, whatever its risk-paths.yml says. Not a fold: which characters a disk
# treats alike differs by disk and by Unicode version, and a fold that misses
# one fails open, while names outside ASCII are rare enough that a person can
# look at each.
#
# Pins:
#   1. classify.mjs: a long s, a Kelvin sign, a ligature, a decomposed and a
#      composed accent and a zero-width character are `blocked`, in a gated
#      folder's look-alike and anywhere else, with no blocked: list, under an
#      exclude:, and beside other files. The reason is on stderr, with the
#      character escaped.
#   2. codex-gate.mjs: where a caller lists always_review paths, such a path, or
#      an entry's upper-case spelling, runs Codex on a small diff.
#   3. claude-author-automerge.yml's risk step and safe-paths-automerge.yml's
#      classify step, run as shipped, hold such a path.
#   4. Controls: a misspelt ASCII name one letter away from each gated folder
#      is NOT held, so the verdicts come from the rule and not from a pattern
#      that takes anything; and with the rule cut out of a copy of each script
#      the look-alikes read as they did before it, so the fixtures reproduce
#      the gap.
#
# Every path and verdict is HARDCODED, never read back from the files tested.
#
# Run from the repo root:
#   bash selftest/test_non_ascii_paths.sh
set -euo pipefail

failed=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# Built from bytes: bash 3.2 has no \u escapes.
LONG_S=$(printf '\305\277')      # U+017F LATIN SMALL LETTER LONG S
KELVIN=$(printf '\342\204\252')  # U+212A KELVIN SIGN
ST=$(printf '\357\254\206')      # U+FB06 LATIN SMALL LIGATURE ST
ACUTE=$(printf '\314\201')       # U+0301 COMBINING ACUTE ACCENT
E_ACUTE=$(printf '\303\251')     # U+00E9 LATIN SMALL LETTER E WITH ACUTE
ZWNJ=$(printf '\342\200\214')    # U+200C ZERO WIDTH NON-JOINER

ok() { echo "✓ $1"; }
bad() {
  echo "✗ $1"
  failed=1
}

# --- 1. classify.mjs ---------------------------------------------------------
mkdir -p "$T/repo/.github" "$T/scripts"
cp .github/scripts/classify.mjs .github/scripts/codex-gate.mjs .github/scripts/classifier-deps.mjs "$T/scripts/"

rules() { cat > "$T/repo/.github/risk-paths.yml"; }

# expect_class <script> <class> <description> <path>...
expect_class() {
  local script=$1 want=$2 desc=$3 got
  shift 3
  got=$(cd "$T/repo" && printf '%s\n' "$@" | node "$T/scripts/$script" 2> "$T/stderr") || got="exit $?"
  if [ "$got" = "$want" ]; then ok "$desc"; else bad "$desc — want '$want', got '$got'"; fi
}

rules <<'YAML'
sensitive:
  - 'src/keeper/**'
  - 'keys/**'
  - 'infra/state/**'
  - 'clé/**'
trivial:
  - 'docs/**'
YAML

expect_class classify.mjs blocked "a long s in a gated folder's name" "${LONG_S}rc/keeper/new.py"
expect_class classify.mjs blocked "a Kelvin sign in a gated folder's name" "${KELVIN}eys/new.py"
expect_class classify.mjs blocked "an st ligature in a gated folder's name" "infra/${ST}ate/new.py"
expect_class classify.mjs blocked "a decomposed accent in a gated folder's name" "cle${ACUTE}/new.py"
expect_class classify.mjs blocked "the gated folder spelled as its own pattern" "cl${E_ACUTE}/new.py"
expect_class classify.mjs blocked "a zero-width character in a gated folder's name" "src/kee${ZWNJ}per/new.py"
expect_class classify.mjs blocked "an accent in a file of no gated folder" "docs/r${E_ACUTE}sum${E_ACUTE}.md"
expect_class classify.mjs blocked "one such path among plain ones" "docs/guide.md" "docs/r${E_ACUTE}sum${E_ACUTE}.md" "src/app.py"

expect_class classify.mjs sensitive "control: the gated folder itself" "src/keeper/new.py"
expect_class classify.mjs sensitive "control: its upper-case spelling" "SRC/KEEPER/new.py"
expect_class classify.mjs standard "typo control: frc is not src" "frc/keeper/new.py"
expect_class classify.mjs standard "typo control: heys is not keys" "heys/new.py"
expect_class classify.mjs standard "typo control: infra/ftate is not infra/state" "infra/ftate/new.py"
expect_class classify.mjs trivial "control: every printable ASCII character stays plain" \
  "docs/ !\"#\$%&'()*+,-.0:;<=>?@AZ[\\]^_\`az{|}~.md"

# The reason: one line for each such path, in ASCII, and nothing for the rest.
expect_class classify.mjs blocked "two such paths and a plain one" "docs/guide.md" "${LONG_S}rc/keeper/new.py" "${KELVIN}eys/new.py"
# shellcheck disable=SC1003  # a literal backslash
want='classify.mjs: "\u017frc/keeper/new.py" holds a character outside ASCII, so it is blocked: a disk can read such a name as another folder.
classify.mjs: "\u212aeys/new.py" holds a character outside ASCII, so it is blocked: a disk can read such a name as another folder.'
if [ "$(cat "$T/stderr")" = "$want" ]; then
  ok "stderr names each such path, its character escaped"
else
  bad "stderr should name each such path, its character escaped; got:"
  sed 's/^/    | /' "$T/stderr"
fi

# The line goes to an Actions log, which reads `##[` anywhere in one as a command.
expect_class classify.mjs blocked "such a path holding a log command" "docs/r${E_ACUTE}sum ##[add-mask]x.md"
if [ "$(cat "$T/stderr")" = 'classify.mjs: "docs/r\u00e9sum #?[add-mask]x.md" holds a character outside ASCII, so it is blocked: a disk can read such a name as another folder.' ]; then
  ok "stderr breaks a log command in the path"
else
  bad "stderr should break a log command in the path; got:"
  sed 's/^/    | /' "$T/stderr"
fi

# review-gate.mjs reads that stderr through a 1 MiB buffer, so a PR of thousands
# of such names gets 20 lines and a count.
many=()
for i in $(seq 1 23); do many+=("docs/r${E_ACUTE}sum${E_ACUTE}-$i.md"); done
expect_class classify.mjs blocked "23 such paths" "${many[@]}"
if [ "$(grep -c 'holds a character outside ASCII' "$T/stderr")" = 20 ] \
  && [ "$(tail -n 1 "$T/stderr")" = 'classify.mjs: and 3 more such paths.' ]; then
  ok "stderr names 20 of them and counts the rest"
else
  bad "stderr should name 20 of 23 such paths and count the rest; got $(wc -l < "$T/stderr") lines, the last: $(tail -n 1 "$T/stderr")"
fi

# No blocked: list to match against, and an exclude: that would take it out.
rules <<'YAML'
sensitive:
  - 'src/**'
exclude:
  sensitive:
    - '**'
trivial:
  - '**'
YAML
expect_class classify.mjs blocked "no exclude: or trivial: releases it" "${LONG_S}rc/keeper/new.py"
expect_class classify.mjs trivial "control: that exclude: does release a plain path" "src/keeper/new.py"

# --- 2. codex-gate.mjs -------------------------------------------------------
# expect_gate <script> <true|false> <description> <path>...: a 5-line diff,
# which skips Codex unless always_review forces it.
expect_gate() {
  local script=$1 want=$2 desc=$3 got
  shift 3
  printf '%s\n' "$@" > "$T/paths.txt"
  : > "$T/gateout"
  (cd "$T/repo" && CHANGED_FILES_FILE="$T/paths.txt" DIFF_LINES=5 SIZE_THRESHOLD=30 \
    GITHUB_OUTPUT="$T/gateout" GITHUB_STEP_SUMMARY="$T/summary" \
    node "$T/scripts/$script" > /dev/null 2>&1 < /dev/null) || true
  got=$(sed -n 's/^should_run=//p' "$T/gateout")
  if [ "$got" = "$want" ]; then ok "$desc"; else bad "$desc — want should_run=$want, got '$got'"; fi
}

rules <<'YAML'
always_review:
  - 'src/keeper/**'
YAML
expect_gate codex-gate.mjs true "always_review: a long s in the folder's name runs Codex" "${LONG_S}rc/keeper/new.py"
expect_gate codex-gate.mjs true "always_review: the folder's upper-case spelling runs Codex" "SRC/keeper/new.py"
expect_gate codex-gate.mjs true "control: the folder itself runs Codex" "src/keeper/new.py"
expect_gate codex-gate.mjs false "typo control: frc is not src" "frc/keeper/new.py"
rules <<'YAML'
trivial:
  - 'docs/**'
YAML
expect_gate codex-gate.mjs false "control: with no always_review list nothing is forced" "${LONG_S}rc/keeper/new.py"

# --- 3. the two automerge lanes, as shipped ----------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    .head.sha) echo "c0ffee0000000000000000000000000000000001"; exit 0 ;;
    *previous_filename*|*labels*) exit 0 ;;
    *auto_merge*) echo none; exit 0 ;;
  esac
done
cat "$FAKE_FILES"
STUB
chmod +x "$T/bin/gh"

# step_body <workflow> <step id>: that step's `run: |` body, as shipped.
step_body() {
  awk -v id="$2" '
    $0 ~ "^ +id: " id "$" { in_step = 1 }
    in_step && /^ +run: \|$/ { grab = 1; next }
    grab && /^      - / { exit }
    grab { print }
  ' "$1" | sed -e 's/^          //'
}
step_body .github/workflows/claude-author-automerge.yml risk > "$T/risk.sh"
step_body .github/workflows/safe-paths-automerge.yml classify > "$T/classify.sh"
grep -q 'risky=1' "$T/risk.sh" || bad "could not take the risk step out of claude-author-automerge.yml"
grep -q 'risk_tier_overrides=' "$T/classify.sh" || bad "could not take the classify step out of safe-paths-automerge.yml"

# run_step <script> <key>...: sets GOT to those outputs' values, one blank
# between, for the path in $T/files.txt.
run_step() {
  local script=$1 key
  shift
  : > "$T/out"
  PATH="$T/bin:$PATH" GH_TOKEN=stub GITHUB_REPOSITORY=owner/repo REPO=owner/repo PR=1 \
    RISK_MAIN_GO=true BYPASS_LABEL=auto-merge-approved EXTRA_GLOBS='' PR_AUTHOR=octo-human \
    HEAD_REPO=owner/repo HEAD_REF=claude/x TRIGGER_ACTION=synchronize TRIGGER_LABEL='' TRIGGER_SENDER_TYPE=Bot \
    FAKE_FILES="$T/files.txt" GITHUB_OUTPUT="$T/out" bash "$T/$script" > "$T/log" 2>&1 < /dev/null || {
    GOT="exit $?"
    return 0
  }
  GOT=""
  for key in "$@"; do GOT="$GOT${GOT:+ }$(sed -n "s/^$key=//p" "$T/out")"; done
}

# expect_risky <0|1> <description> <path>: claude-author-automerge's risk step.
expect_risky() {
  printf '%s\n' "$3" > "$T/files.txt"
  run_step risk.sh risky
  if [ "$GOT" = "$1" ]; then ok "risk step: $2"; else bad "risk step: $2 — want risky=$1, got '$GOT'"; fi
}
expect_risky 1 "a long s in secrets/" "src/${LONG_S}ecrets/vault.go"
expect_risky 1 "a Kelvin sign in keychain" "src/${KELVIN}eychain.py"
expect_risky 1 "a name outside ASCII in no gated folder" "docs/r${E_ACUTE}sum${E_ACUTE}.md"
expect_risky 1 "control: secrets/ itself" "src/secrets/vault.go"
expect_risky 0 "typo control: fecrets is not secrets" "src/fecrets/vault.go"
expect_risky 0 "control: every printable ASCII character stays plain" \
  "docs/ !\"#\$%&'()*+,-.0:;<=>?@AZ[\\]^_\`az{|}~.md"

# expect_safe <all_safe> <reason> <description> <path>: safe-paths' classify step.
expect_safe() {
  printf '%s\n' "$4" > "$T/files.txt"
  run_step classify.sh all_safe reason
  if [ "$GOT" = "$1 $2" ]; then
    ok "safe-paths: $3"
  else
    bad "safe-paths: $3 — want all_safe and reason '$1 $2', got '$GOT'"
  fi
}
expect_safe 0 risk-tier-hold "a long s in secrets/ under tests/" "tests/${LONG_S}ecrets/test_vault.py"
expect_safe 0 risk-tier-hold "a name outside ASCII under docs/" "docs/r${E_ACUTE}sum${E_ACUTE}.md"
expect_safe 1 "" "typo control: fecrets is not secrets" "tests/fecrets/test_vault.py"
expect_safe 1 "" "control: an ordinary docs file still arms" "docs/guide.md"

# --- 4. the gap, without the rule --------------------------------------------
# Each script with its test for such a name replaced by `false`. It must differ
# from the shipped one, or the verdicts below would prove nothing.
for s in classify codex-gate; do
  sed 's/NON_ASCII\.test([a-z]*)/false/' "$T/scripts/$s.mjs" > "$T/scripts/$s-without.mjs"
  if cmp -s "$T/scripts/$s.mjs" "$T/scripts/$s-without.mjs"; then
    bad "no test for a name outside ASCII to cut out of $s.mjs"
  fi
done
rules <<'YAML'
sensitive:
  - 'src/keeper/**'
always_review:
  - 'src/keeper/**'
YAML
expect_class classify-without.mjs standard "without the rule, the long s classifies standard" "${LONG_S}rc/keeper/new.py"
expect_gate codex-gate-without.mjs false "without the rule, the long s skips Codex" "${LONG_S}rc/keeper/new.py"

exit "$failed"
