# selftest/

Self-test fixtures for the reusable workflows in this repo.

These are **not** production tests — they verify that the reusables in
`.github/workflows/` boot, accept their declared inputs, and produce
expected outputs. The fixtures here are deliberately minimal.

## Why `selftest/` not `tests/`

Keep this directory scoped to "verify reusables on this repo." A `tests/`
directory would imply a general test suite for a library — which this repo
isn't. Future contributors should resist expanding `selftest/` to cover
arbitrary helper scripts; that's a different kind of repo.

## What lives here

- `test_smoke.py` — trivial passing test invoked by `tests-runner.yml`'s
  self-test path. Verifies pytest discovery, pyproject.toml plumbing, and
  the `uv run pytest` invocation end-to-end.
- `test_automerge_risk_patterns.sh` / `test_bb_automerge_risk_patterns.sh`
  — risk-tier regex behavior, driven by the shared corpus in
  `risk_patterns_corpus.txt`. The GH script runs the corpus against its own
  hardcoded copy of the patterns, so it also fails when that copy drifts
  from the shipped `patterns=` block in `claude-author-automerge.yml`.
- `test_automerge_body_gate.sh` — the PR-body closing-keyword gate in
  `claude-author-automerge.yml`. `closes #N <qualifier>` closes N in FULL on
  merge (GitHub reads the keyword and the number, nothing after them);
  a fleet issue was closed that way on 2026-09-04 by "closes #<that issue>
  follow-up (b)". The gate abstains (declines to arm, revokes a stale arm,
  leaves a sticky comment, publishes `automerge:refused-body`) when a
  closing reference is followed by a qualifier; bare references and lists
  ("closes #1 and #2", "fixes #1, #2, #3.") clear. Runs the extracted step
  against 14 bodies and pins the wiring into the arm, quiet-period and
  error-revoke conditions.
- `test_automerge_body_rebind.sh` — the arm step's re-read of the PR body
  must return the exact text the gate hashed. A body edit fires no event a
  caller subscribes to, so "Enable auto-merge" re-reads the live body and
  stands down on any change. It read through `gh api --jq`, and gh's JSON
  sanitizer rewrites control characters into caret notation, and with them
  the literal `\u0000` a description quotes (read back as `\^@`, gh 2.89).
  The gate hashed the event payload's exact text, so a fleet pull request
  stood down as "changed" on 2026-11-22 with nobody editing it. Runs the
  shipped gate and arm steps against a local API server, handing any `.body`
  read through gh to the real gh CLI. Pins: an unchanged body arms whatever
  it quotes (`\u0000`, an ESC colour sequence, a C1 character, an empty
  description); an edit stands down and disarms, including one gh's
  sanitizer would hide; a failed re-read fails closed; the token is sent,
  never on a command line. A negative control plants the old gh read back
  and shows it standing down through the real gh, while that gh still
  rewrites control characters (probed first, so a gh upgrade that stops
  rewriting them moves the expectation instead of failing the suite).
- `test_classify_nocase.sh` — `classify.mjs` case-folds pattern matching for
  `blocked`/`sensitive` **only**. minimatch defaults to case-sensitive, so a
  lowercase `**/secrets*` missed `docs/SECRETS.md` and a production secrets
  rotation runbook classified `risk:trivial` (two fleet pull requests). Pins
  the fix _and_ the asymmetry that makes it safe — folding may only ever add
  gating, never remove it — so folding the safe/trivial classes is rejected:
  it would demote an unmatched path from the strict `standard` fallback into
  an auto-merge-eligible class (a PR adding `Tests/release.py` under
  `safe_test: ['tests/**']`).
- `test_non_ascii_paths.sh` — a path holding any character outside ASCII is
  `blocked`, whatever the caller's `risk-paths.yml` says, because a disk that
  ignores letter case and accent form (a Mac's by default) can write a file
  added under a look-alike of a gated folder (`scripts` with a long s, U+017F)
  into the folder itself. Runs `classify.mjs`, `codex-gate.mjs` (where it
  counts as an `always_review` match, as an entry's other letter cases do) and
  the shipped path steps of `claude-author-automerge.yml` and
  `safe-paths-automerge.yml` on a long s, the Kelvin sign, the `st` ligature,
  accents and a zero-width character. Controls: a plain ASCII name one letter
  off each gated folder is not held, and each script with the rule cut out
  reads the look-alike as it used to.
- `test_classify_dead_entry_guard.sh` — `classify.mjs` fails closed on the
  `risk-paths.yml` entries known to leave a pattern no changed path can match.
  An unquoted `- !scripts/deploy.sh` is a YAML tag, not text: the parser only
  warns and keeps an empty string, which the negation guard never sees, so the
  gate (or, under `always_review`, the forced Codex review) silently
  disappears and the classifier still exits 0. Every warning yaml reports,
  while parsing or converting, now fails closed, and so does an entry that is
  empty, whitespace-only, padded (a `|` block scalar keeps a trailing
  newline), holding a line break (a `|` block of several lines), `#`-leading
  (a minimatch comment) or not a string, in every class, `exclude:` list and
  `always_review`. Positive controls: a quoted `'!x'` still gets the negation
  guard's own message, and ordinary entries still load.
- `test_classify_padded_paths.sh` / `test_codex_gate_padded_paths.sh` —
  `classify.mjs` and `codex-gate.mjs` judge each changed path exactly as
  named, and stop (a nonzero exit naming the path) on one that starts or ends
  with whitespace. Both used to trim every path, so a real name was judged as
  another: with `exclude: {sensitive: ['docs/customer/public.md']}`,
  `docs/customer/public.md ` (a trailing space) classified `trivial` as the
  excluded file; a file named ` ` in `docs/customer/` read as
  `docs/customer/`, missing `sensitive:` and `always_review:` entries
  `docs/customer/*`, so a 100-line diff skipped Codex as docs-only; and a
  whitespace-only name was dropped unjudged. JavaScript's `trim()` also strips
  a no-break space, U+2028, U+3000, a BOM, a tab and a CR, so all of them stop
  too, and the message shows the padding escaped. Only empty lines are still
  dropped, and whitespace at the end of a directory inside the path
  (`docs/customer /x.md`) is a different path, judged by its own name. Every
  caller fails closed on the stop in its existing shape, and
  the classify test runs three of them end to end against a stub `gh`:
  pr-classify's compute step and the automerge classifier lane exit nonzero
  with no verdict, and safe-paths' tier 3 holds with `classifier-error`.
  Controls: plain names with interior spaces; the
  excluded file itself; blank lines; each script with its stop's test
  replaced by `false`, which judges the padded names by their real names; and
  each padded name's trimmed reading, which shows the escape.
- `test_classify_rules_shape_guard.sh` — `classify.mjs` fails closed on the
  `risk-paths.yml` shapes that silently drop a gate while it exits 0. A top
  level that is not a plain mapping (`- blocked: […]` makes the whole file one
  list; a `!!set` or `!!omap` becomes a JS Set or Map) drops every gate at
  once, and an empty or comment-only file crashed with a TypeError instead of
  a message. An unknown top-level key (`sensitve:`, `SENSITIVE:`,
  `blocked_paths:`) is a gate that does not exist: keys are held to a strict
  allowlist of the nine the fleet uses (the eight `classify.mjs` reads, plus
  `sensitive_deploy_gated`, which the `/babysit-prs` tooling in the fleet's private Claude configuration repository reads). An
  entry that ends with `/` (`infra/`, a CODEOWNERS habit) or starts with `./`
  or `/` matches no changed path, in any brace alternative too. A pattern
  wrapped over lines (`- cmd/**` with `internal/**` indented on the next line,
  a two-line `>-` block, a flow list missing a comma) is ONE pattern with a
  space in it; since the value cannot be told from a real interior space, the
  guard reads each entry's source through yaml's node predicates, which the
  vendored bundle now exports. It follows alias keys (`? *cls`) as `toJS()`
  does, and refuses a `<<` merge key, which would copy a class list in from
  elsewhere in the file. A carriage return outside a CRLF line ending fails
  closed too: YAML 1.2 and most parsers read a lone CR as a line break, and
  classify's parser reads it as text. Positive controls: all nine keys together, and
  every spelling that folds nothing (an escaped `\` line join, a one-line `>-`
  block, a flow list across lines with its comma), in LF and CRLF files.
- `test_classifier_deps_vendored.sh` — the classifier's deps are a committed,
  version-pinned esbuild bundle (`.github/scripts/classifier-deps.mjs`) instead
  of a run-time `npm install`. The install used to run inside the caller's
  checkout, where a root `package.json` pulled that repo's whole dependency tree
  into every classify run (~1000 packages instead of 4 in one fleet repo; 32s /
  7m03s / 5m20s across three consecutive runs, the slowest of which wedged a PR
  by blowing the auto-merge gate's poll budget). Pins that the bundle is not
  stale, that every consumer workflow fetches it, and that no run-time
  yaml/minimatch install has crept back. Its central case CALLS every export
  rather than merely importing them: yaml's exports map has no `import`
  condition, so esbuild bundles its CommonJS build, whose `require('process')`
  becomes a shim that throws — the first bundle built here imported cleanly and
  died inside `parse()`, which would have hard-failed the classifier in all 45
  caller repos.
- `test_codex_verdict_gate.sh` — `codex-verdict.mjs` classification and its
  opt-in enforcement. Codex's verdict used to be a comment only: the job
  exited 0 whatever it said, so two fleet pull requests (both 2026-07-27) each
  merged with a reported missing-test regression unaddressed. Replays both
  verdicts verbatim. Pins the two properties that keep the gate safe for the
  other 26 consumers — enforcement happens only on the literal
  `FAIL_ON_REGRESSION=true`, and under enforcement it fails on evidence of a
  finding (a `regression:` line or a `VERDICT: REGRESSION` trailer) plus on no
  output at all. Requiring the trailer was tried and failed the first real PR
  it ran on (in the repo of those two): the model ignores the instruction and a clean
  review went red. Requiring a recognizable CLEAN phrase failed the same way.
  The accepted cost — asserted explicitly — is that a finding phrased outside
  both forms is missed. A finding it prints reaches the log with the
  runner's legacy `##[` command prefix broken: the comment job that runs it
  holds the write token, and the finding is the model's text.
- `test_codex_gate_priority.sh` — `codex-gate.mjs`'s rule order. An
  `always_review` match must run Codex even on a diff under `SIZE_THRESHOLD`
  and even when every changed file is docs/tests; hoisting either skip above
  it would silently stop every caller's `always_review` from forcing a read.
  Each run case has a control that differs only in the match and must skip.
  The first selftest to execute `codex-gate.mjs` at all (gap raised on
  a fleet pull request).
- `test_pr_classify_rename_sources.sh` / `test_codex_review_rename_sources.sh`
  — the files API lists a rename under its new path only, with the old one
  in `.previous_filename`. `pr-classify.yml`'s compute step and
  `codex-review.yml`'s diff step now pass both paths to their classifier,
  like the automerge lanes. Each test runs the shipped step against a stub
  `gh` that applies the step's own `--jq` filter to gh-shaped JSON, then the
  real `classify.mjs` or `codex-gate.mjs`. Pins: a rename out of a gated or
  `always_review` path keeps that verdict; old paths are added to the list,
  not swapped in for it; the docs/tests-only skip covers the old path too;
  an unreadable rename listing fails closed; the 3000-entry cap counts the
  listing only; a rename on page 2 is still read; a path list over 128 KiB
  reaches the classifier whole. That last one is why `codex-review.yml` hands
  the list to the gate as a file in the runner's temp dir
  (`CHANGED_FILES_FILE`): Linux will not start a process with a single
  environment string that long, and the test pins that wiring. Controls: a
  rename with neither end gated stays benign, and the step with its rename
  read cut out, or unpaginated, reverts to the benign verdict.
- `test_classify_control_char_paths.sh` — every step that hands a PR's
  changed-file names to a one-name-per-line check (`pr-classify.yml`'s
  compute step, both automerge lanes in `claude-author-automerge.yml`, and
  `safe-paths-automerge.yml`'s classify and tier-3 steps) fails closed when a
  name or a rename source holds a C0 control character or DEL. Git allows a
  line break in a file name, and such a name was read as two, each judged
  alone: `docs/customer/terms<LF>docs/guide.md` matches
  `docs/customer/**/*.md` whole, but its halves match only `docs/**`, so a
  `sensitive:` doc classified `trivial` and safe-paths would arm it; likewise
  `docs/deploy<LF>docs/x.sh` escaped the fleet regex
  `(^|/)deploy.*\.(sh|ya?ml)$`. Each listing prints such a name as a marker no
  real path can equal, and the step stops on the marker in its own
  fail-closed shape: a nonzero exit in pr-classify and the automerge lanes, a
  revoking verdict (`control-character-path`) in the two safe-paths steps.
  The test runs each shipped step against a stub `gh` that applies the step's
  own `--jq` with real jq, then the real `classify.mjs`, on both line-break
  names, a tab and U+001F in rename sources, and DEL; and on a marked listing
  followed by a failing rename listing, which must still leave safe-paths'
  revoking verdict. Controls: plain names with spaces,
  a plain gated path, each step with its guard's test replaced by `false`
  (which reproduces the escape), checks that each whole name is gated and
  neither half is, hardcoded counts of guarded files-API calls however their
  `--jq` is quoted, with two negative controls, and the revoke step's trigger.
- `test_codex_review_control_char_paths.sh` — the same guard in
  `codex-review.yml`'s diff step, which hands the PR's paths to
  `codex-gate.mjs` one per line. There a line-break name could skip a Codex
  review the caller requires: `docs/customer/terms<LF>docs/guide.md` matches
  an `always_review:` entry `docs/customer/**/*.md` whole, but its halves are
  docs paths, so a 100-line diff skipped as docs-only, and a skipped review
  still concludes the job `success`. The step now stops with an `::error::`
  and a nonzero exit, writing no line count and no path list, on a changed
  name or rename source holding a C0 control character or DEL. The test runs
  the shipped step against a stub `gh` that applies the step's own `--jq`
  with real jq, then the real `codex-gate.mjs`, on a line-break name, a tab
  and U+001F in rename sources, DEL, and listings that fail partway, with or
  without the marker. Controls: plain names with spaces, accents, an emoji
  and the marker's own text reach the gate byte for byte and still run Codex
  on an `always_review` match; a plain docs-only diff still skips; the step
  with its guard's test replaced
  by `false` reproduces the escape; the whole name is shown to match the glob
  and neither half; a hardcoded count of guarded files-API calls, with two
  negative controls.
- `test_automerge_base_gate.sh` — auto-merge may only target the ref a
  branch ruleset actually protects. Rulesets are conventionally scoped to
  the default branch (`ref_name: ~DEFAULT_BRANCH`), so a feature-branch base
  has no required checks and `--auto` merges on the spot; every other
  protection in that lane is latency-shaped and assumes a wait to lose.
  A fleet pull request merged into another open PR's head 68s after opening and
  grew that PR's reviewed diff from 6 files to 8. Pins: default base is free
  (no API calls), another open PR's head refuses unconditionally, other
  non-default bases need the opt-in label, and every unreadable input
  refuses. Its "every pre-arm rejection disarms" scan now ends at the arm
  command rather than at a comment quoting it — the old anchor read 47 lines
  of comments and no rejection path — with a line-count floor and planted
  bare-exit negative controls on both sides of the attribution-gate helper.
- `test_automerge_pat_attribution_gate.sh` — neither arming reusable may
  arm unless the caller's `automerge_pat` arrived AND is a user credential
  (`GET /user` answers `type: User`). GitHub deletes a merged head branch
  (`delete_branch_on_merge`) only for a USER-attributed merge; after a
  GITHUB_TOKEN arm the merge is github-actions[bot]'s, the branch survives,
  and a later push to it never reaches main (seen on a fleet pull request). Measured
  2026-09-18: 0/97 bot-attributed fleet merges auto-deleted vs 1746/1746
  user-attributed; a scratch-repo repeat matched (4/4 vs 5/5). Runs both
  extracted arm steps against a stub that models the PR's arm state
  (re-arming keeps the ORIGINAL enabler, as measured) and answers `pr view`
  / `api user` by running the SHIPPED `--jq` filters over gh-shaped JSON.
  Pins: no PAT or a non-user credential refuses (claude-author publishes
  `automerge:refused-no-pat`); a bot's existing arm is replaced and a user's
  is never touched; the enabler is read back after the arm; the slow probe
  precedes every live-state read; safe-paths decides a refusal before its
  pre-arm head read, so an API error at that read cannot pre-empt one; the
  safe-paths arm is head-bound, and its pre-arm head read (3 attempts, no
  sleep between a good read and the arm) and a failed arm's re-read stand
  down only on a read that succeeds with a different SHA (an HTTP error's
  JSON body, which `gh api --jq` prints to stdout, or an empty read fails
  the step); Dependabot's own PRs keep the old path by exact login match (in
  safe-paths the step's `if:` keeps them out before the script runs).
  Each arm also binds to the heads its gates LISTED: the listing steps
  (safe-paths' classify step and tier 3, claude-author's classifier and
  risk-tier steps) record the head they read just before listing, and the
  arm stands down when one differs from the event's head, since a head
  that went A → B before a listing and back to A passes
  `--match-head-commit` A. It fails closed when a listing carries no head.
  Negative controls neutralize each refusal and the bot-arm removal,
  misspell the enabler path (a typo that would be silent in production),
  plant back each old head read and each read's reset alone (an error
  body, or a failed read's SHA, then reads as a moved head), and replace
  one listed-head comparison per workflow with `false` (its
  mismatched-head case then arms); structural pins hold one arm call site
  per workflow, wire each listed head from its listing step's own output,
  keep `automerge_pat` `required: false`, and keep `BOT_TOKEN`
  github.token in both arm steps. Every disarm in an arm step (the bot-arm
  removal, claude-author's pre-arm stand-downs) runs as github-actions[bot],
  the PAT only after three bot attempts: claude-author's manual hold reads
  a disable by any other actor as a human's durable hold.
- `test_automerge_bypass_label_actor.sh` — the risk bypass label
  (`auto-merge-approved`) counts only when a person applied it, and only
  for the head that person saw: any account with issues write can apply a
  label, the unattended builder's GitHub App (account type Bot) included,
  so a label the PR's own author can apply approves nothing (CI security
  review and Codex rounds 1 to 5, 2026-12-08). Runs claude-author's extracted
  Option A step, risk-tier revoke and arm step against a stubbed `gh`: the
  newest timeline event that added or removed the label, read 100 events a
  page from page to page by GitHub's Link header and at most 30 pages,
  must be an add by an account of type User,
  newer than the head's push (the head branch's activity log) and every
  force push, restore and deletion of the head branch the timeline shows.
  Only these server times count: a commit's own date is its maker's, so a
  commit dated after the add makes no approval stale; but the arm step
  reads the API's clock right before its full timeline read, and a commit
  dated at or after it (2030 included) or with a date that is not a UTC
  time arms nothing (Codex round 6): 197 such commits hide, before them,
  an app's removal and re-add of the approval that make up for two deleted
  comments, and one dated a second before the clock still arms. A
  bot or app, a missing actor, a bot's re-add after a person's (in any
  case), a same-second tie that ids cannot order, a deciding event on page
  2, a push after the add, a timeline past 30 pages, a time that is empty
  or not in GitHub's `YYYY-MM-DDTHH:MM:SSZ` form (the push time's, a label
  event's, a head change's), and an unreadable or wrong-shaped label set,
  timeline or push time, and (Codex round 6) a timeline entry that names
  no event or a label event that names no label (since round 7, an empty
  name too), all count as no bypass
  (Option A still exits 0) and do not stop the revoke, and the arm step's
  read of such an entry fails; ids order a same-second tie. When the
  label's own add started the run, the newest change the timeline shows
  must be that add, by that type of account: a timeline that does not show
  it yet counts as no bypass. The arm step reads the hold and the bypass
  again after its quiet wait, and then (Codex round 4) judges every gate
  once more in one last read after its last slow read, with nothing slow
  before the arm call: the PR once (base, body and labels) and the
  timeline's newest pages. An approval a person withdraws, a hold label a
  workflow token adds, or one it adds and an app removes, an approval an
  app removes and adds again, or a person's disable, while the step reads
  the base or the push time arms nothing (a comment still arms); a retarget
  or a body edit while it reads the body stands down and disarms; a last
  read that fails, an event on a new page that the last read follows, or a
  timeline entry the step had read that moved or was deleted (as commits
  dated in the future or a deleted comment move them) exits 1 without
  arming. The last read starts at the last page the first read saw entries
  on (Codex round 5): on exactly 200 events whose page 2 names a third
  page that comes back empty, two comments deleted and the approval removed
  and re-added by an app exit 1 without arming, and so does an app's
  removal and re-add on a page 1 of 60 entries that names a page 2 its
  entries, invisible to the token, leave empty (each with a control that
  reads the empty page and arms); a timeline that was empty and gains an
  entry does too. Every read ends only on a page whose Link header names
  no next page (Codex round 7): an app's re-add past a short page counts in
  Option A and in the arm step's full and last reads; a short 30th page, or a last
  read's third page, that still has a next page, a page after the first
  with no Link header, and a header that does not parse, skips a page,
  names another PR's timeline or has another page size fail the read;
  exactly 100 events with no Link header are one page. A
  CONTROL
  loosens the name match; structural pins keep the steps' timeouts, the
  error revoke's count of a failed arm, the trigger env of every step
  that holds `newest_label_touch` (with a negative control), and, in both
  workflows' arm steps, no retry, sleep, paginated, push-time or full
  timeline read between the last read and the arm call (with a positive
  and a negative control); a drift guard keeps every copy of the shared
  definitions (`newest_label_touch`, in the README's rollout audit too,
  `timeline_page`, whose entry check the audit's `timeline_entries` copies,
  `read_timeline`, `head_pushed_at`, `bypass_verdict`, `read_timeline_tail`,
  the `timeline_changes` jq, and the hold step's human-disable jq beside the
  arm step's) identical, with negative controls. Its siblings:
  `test_automerge_hold_gate.sh` (a `manual-merge` hold a bot removed stays
  held, in any case, and so does one whose run a hold-label event started
  that the timeline does not show yet; a wrong-shaped reply, a timeline
  past 30 pages, an auto-merge event whose time cannot be read, and since
  Codex round 6 a person's removal at a time that cannot be read, an entry
  that names no event (`[{}]` read as no hold before) or a label event
  that names no label, fails closed; since round 7 a bot's removal past a
  short page holds, and an empty label name, a short 30th page with a next
  page, or a Link header missing after page 1 or that does not parse fails
  closed) and
  `test_safe_paths_risk_tier_hold.sh` (safe-paths' tier-2 release, bound
  to the head and the run's own trigger, and read by the Link header, the
  same way);
  `test_safe_paths_standing_arm_revoke.py` runs safe-paths' whole job, whose
  bypass re-read step reads the label again before the enable step, which
  reads it once more right before its arm call, ending in one fast read
  after its slow ones (an approval withdrawn, or removed and re-added by a
  bot, while it reads the push time arms nothing, on a 200-event timeline
  whose comments are deleted under it too, its page 2 naming an empty page
  3, and before a last page left empty because its entries are invisible
  to the token; since Codex round 6 a commit
  dated at or after the API's clock, a clock that cannot be read, or a
  timeline entry that cannot be read arms nothing either, and since round
  7 neither does an app's re-add past a short page, a third fast-read page
  that still has a next page, a Link header that is missing or cannot be
  read, or an empty label name, while a short page before the last still
  arms, its fast read starting at the last page that held an entry; a head
  that moves
  during that read keeps the arm placed for it, as the revoke step leaves
  it), and
  whose revoke, now after the enable step, disarms a standing arm when the
  classify step or the enable step fails or times out once it has picked
  the docs/tests-only route, or once classify has picked the standing-arm
  route, before its arm-state read (Codex round 5), except on a Dependabot
  PR, whose arm is dependabot-auto-merge's;
  `test_automerge_standing_arm_revoke.py` runs
  claude-author's, in which every step that disarms is retried by the
  always() error revoke when its own attempt fails.
- `test_readme_rollout_audit.sh` — the README's rollout audit (the loop
  that flags open armed PRs whose approval the person rule would not
  accept), its fenced bash block extracted from the README and run against
  a stub `gh` that applies the loop's own `--jq` filter to fixture pages of
  open PRs, and answers timeline reads with one array as gh does (Codex
  rounds 2, 4 and 5, 2026-12-08). The loop judges each history with the
  workflows' own `newest_label_touch` jq (the drift guard above compares
  the copies). A same-second tie goes to the higher numeric event id, as
  the workflows order it, across a change in digit count too (1000 after
  999), and one with no ids that a bot is in is flagged; a timeline page
  that fails mid-pagination gives that PR no verdict, only an `UNREAD`
  line, and the loop exits 1 (a partial read can miss a bot's later
  re-add); a PR listing that fails on its second page exits 1 with no
  verdicts; a PR that carries the label with no touch of it on its
  timeline is flagged; every open PR is read (an armed PR after 1006
  labeled ones still gets its line, where `gh pr list -L 1000` stopped
  silently); every armed PR is checked whatever its labels, so one whose
  bot-added label was removed later is flagged; and the loop reads the PR
  list line by line, since zsh does not split an unquoted list. Before
  judging, it applies the workflows' own entry check (`timeline_entries`,
  its lines compared with `timeline_page`'s by the drift guard; Codex round
  8, 2026-12-09): a person's add followed by an entry with no event name
  (`{}`), or by a bot's removal that names no label, read as accepted, and
  now gives that PR no verdict, an `UNREAD` line, and exit 1, as does an
  add whose time is not a UTC time; a person's add alone is accepted and a
  person's add then a bot's named removal is flagged (controls).
- `test_dependabot_pat_warning.sh` — `dependabot-auto-merge.yml` still arms
  without the PAT, since Dependabot deletes its own branch and refusing would
  stall every unprovisioned caller, but never silently. A GITHUB_TOKEN arm
  makes the merge github-actions[bot]'s, and GitHub runs no push workflow for
  it: one fleet repo's deploy.yml skipped 42 Dependabot bumps
  (2026-07-23..09-25). Runs the extracted arm step against a stub `gh` that
  models arm state (re-arming keeps the original enabler) and answers
  through the SHIPPED `--jq` filter; a misspelled enabler path is a negative
  control. Pins: no PAT gives a `::warning::` (plus a step-summary line)
  naming the `pull_request_target` caller fix and never the Dependabot
  store, and the PR is still armed exactly once, head-bound; a PAT arms
  silently with no `GET /user` probe; a failed arm still fails the step.
  Structural pins: the run block is `${{ }}`-free, there is one arm call
  site, `automerge_pat` stays `required: false`, and the only actions are
  `dependabot/fetch-metadata` and `actions/create-github-app-token`, both
  SHA-pinned, so nothing checks out PR code for
  callers on `pull_request_target`. With a PAT, a GitHub Actions arm that
  came first (safe-paths-automerge armed docs/tests-only Dependabot PRs with
  GITHUB_TOKEN until it stopped arming Dependabot) is replaced with the PAT
  user's, and the non-atomic read/disarm gap is a documented residual, as in
  revoke-stale-arm. The replacement's guarantees:
  - the head is re-read before every disarm, so a newer head's arm is never
    touched;
  - only a positively read Actions arm is disarmed again, never a user's or
    another App's;
  - after a disarm, the PR is re-armed head-bound with retries, or the run
    warns that it could not be re-armed;
  - an immediate merge, a failed read and an Actions merge each end in an
    explicit verdict, never silence;
  - the step never fails over this.
- `test_dependabot_revoke_disarm_as_bot.py` — `dependabot-auto-merge.yml`'s
  revoke-stale-arm disarms as github-actions[bot], the PAT only after three
  verified bot attempts. claude-author-automerge's manual hold reads a
  disable by any other actor as a human's durable hold, and that workflow
  judges a Dependabot PR once a Claude session's fix (its
  `Co-Authored-By: Claude` trailer) lands on it: disarmed under the PAT, the
  revoke held that PR on every later run, silently, though no human disabled
  anything. Runs the SHIPPED jobs for one event (authorship's step, the job
  `if:`s on its output, the revoke with its SHIPPED env) against a stub PR
  that records each auto-merge event under its token's actor, then
  claude-author's SHIPPED detection step (in a real checkout) and
  manual-hold step on the same PR. Pins: no hold after the revoke (a human's
  disable still holds); the PAT only after three refused bot attempts, its
  disarm still read as a hold and the run's warning saying so, and without
  a PAT the step fails; an arm still ON or unreadable after every attempt
  fails the step and posts no explanation; a head pushed mid-revoke ends the
  revoke before its next attempt, so that head's arm survives and the PAT
  never runs. Negative control: `BOT_TOKEN` wired to the PAT reads as a
  human's hold.
- `test_automerge_revoke_guard.sh` — a revoke's ownership guard (stand down
  when the head moved since the event) counts only a well-formed read, so
  an API error can never pass for a move. `gh api … --jq` prints an HTTP
  error's JSON body to STDOUT and exits 1 (measured 2026-09-30, gh 2.89.0);
  the guards' `|| echo ""` kept that body, took it for a moved head, and
  skipped the revoke, so the arm stayed standing. Runs claude-author's
  body-gate and gates-errored revokes, its arm step's failure branch, and
  dependabot's revoke-stale-arm against a stub that answers each read
  through the step's own `--jq` filter. Pins: a 404, 403 or 502 error body
  still disarms, as do a stderr-only failure and an unchanged head; a
  well-formed different head keeps the arm; a failed arm with an unreadable
  head fails the step, which fires the gates-errored revoke; dependabot's
  revoke re-reads the head right before its disarm. The base-gate revoke,
  which stands down when the base changed, is held to the same cases. A
  negative control plants the old read back and shows the error-body case
  catching it.
- `test_automerge_error_revoke_retry.sh` — claude-author-automerge's
  gates-errored revoke, the always() step every gate failure in that
  workflow relies on to remove a standing arm, retries its disarm. It tried
  once (`|| true`, then a verify): one transient API error left the arm
  standing, and the PR merged once its required checks passed, a revision no
  gate had cleared (Codex pre-review round 3 of ci-workflows#312). Runs the
  SHIPPED step against a stub PR that records each auto-merge event under
  its token's actor, then the SHIPPED manual-hold step on the same PR. Pins:
  a transient failure is retried as github-actions[bot] and leaves no hold;
  a bot refused three times falls back to the caller's automerge_pat, whose
  disarm the next run reads as a human's hold (accepted: a stranded PR costs
  a click, a surviving arm an unchecked merge), with a warning saying so;
  every disarm refused, or no PAT, fails the step; an unreadable state is
  retried and never counts as OFF; a head pushed before or during the
  retries stands the revoke down, the PAT included. Negative controls: the
  pre-fix block keeps the arm, and mutants without the bot's retries,
  without the fallback, rejecting only ON, or checking the head once are
  each caught by their case.
- `test_audit_required_checks.sh` — the required-checks audit's exit codes:
  `validate-required-checks.sh` exits 1 for a finding and for nothing else
  (3 = GitHub API error, 4 = internal error, 2 = usage, 5 = required checks
  missing, the next entry's, 6 = review gate not required), and
  `audit-required-checks-fleet.sh` files 1 as FINDING, 5 as REQUIRED CHECKS
  MISSING, 6 as REVIEW GATE NOT REQUIRED and every other non-zero code as
  ERROR, and files a repo under every class whose verdict line its output
  carries. On 2026-10-12 (run 38234284948) a dead token's 401
  body reached the rules filter on stdout and jq died with exit 5 on every
  topcoder1 repo; the contents calls' `|| echo '[]'` / `|| true` would have
  read the same failure as "no workflows", a false phantom-check finding;
  and the wrapper headed every real finding "script error". Runs both scripts
  against a PATH-shim `gh` that answers in gh's measured error shape (JSON
  body on stdout, `gh: … (HTTP n)` on stderr, rc=1). Pins: a 401, a 404 or
  no response on the rules call exits 3 naming the status (a 404 is not "no
  rules": a private repo answers 404 to a token that cannot see it), while
  200 `[]` exits 0 for a repo that does not run the fleet's CI; a failed or
  malformed contents call exits 3 with no
  verdict, except that a repo with no `.github/workflows` is audited (its
  checks have no producer) once its root listing proves the token can read
  it; a workflow file answer must be base64 file content (invalid base64, a
  directory, `encoding: none` all exit 3); a missing producer exits 1 and is
  filed as FINDING; a Python crash, an unexpected command failure and a flag
  missing its value never exit 1; the fleet wrapper files exits 4 and 7 as
  ERRORs worded "validator crashed" / "unexpected exit code", and an exit 1
  as a FINDING only beside the `==> FAIL` verdict (an unbound variable or a
  SyntaxError also exits 1); Attaxion repos are skipped by the
  `^(asm-|attaxion)` rule of the fleet's private Claude configuration repository, and named on stderr and in the digest; the workflow's
  digest step opens the issue for a finding and not for a clean run. The
  validator treats the digest as public, so every malformed answer carries a canary that
  must reach neither its output nor the digest, and no gh call
  may use `--jq` (gh's own filter error quotes the response; the shim
  reproduces that). Negative controls run the old fetches verbatim against
  the same answers: jq exit 5, a silent "no branch rules found" exit 0, an
  empty listing, an empty workflow file. Two more gaps, closed 2026-10-17,
  each a silent pass. The rules call read one page of the branch's rules,
  30 a page, so a `required_status_checks` rule past page 1 read as no
  required checks, exit 0: a rule at 31 or at 101 is now validated, in both
  forms `gh api --paginate` prints (one array, gh 2.97.0; an array per page,
  gh's help), and a bad rule on page 1, a `null` page 2 and a page 2 that
  fails all exit 3. And `--branch` and workflow file names went into the URL
  unencoded, so `#` (a fragment gh never sends), `?`, a bad `%` and gh's
  `{repo}` / `:repo` placeholders (filled from the checkout gh runs in) read
  another branch or file, or failed in gh: they are now percent-encoded,
  `/` kept, and an API error names the endpoint as sent. The shim reads an
  endpoint the way gh and GitHub were measured to, and shim controls pin
  that on the unpaginated, unencoded requests. A third gap, closed the same
  day, was a silent pass too: the rules answer was checked only for being an
  array of objects, so a rule with no string `type`, a
  `required_status_checks` rule whose checks were missing, a string or an
  empty object, or a check with an empty `context` read as no required
  checks, exit 0, and the fleet filed the repo as clean and opened no issue;
  a `context` that was an object was printed, the answer's own bytes, into
  the public digest. Every rule now needs a string `type`, and
  every `required_status_checks` rule a list of objects with a non-empty
  string `context`, as the copy in the fleet's private Claude configuration repository has required since one of its earlier pull requests; any
  other answer exits 3 naming the endpoint and none of the answer, and the
  fleet files it as an ERROR. The review gate (2026-12-05; reworked
  2026-12-10): where the audited branch's `.github/risk-paths.yml`, or the
  default branch's when it has none, has `review_gate` exactly `enforce`,
  the rules must require `review-gate` pinned to GitHub Actions (15368),
  else exit 6 with a fixed FAIL line after a line naming both ways out
  (require it, or, rolling the gate back, set the mode to shadow or remove
  it). A finding outranks 6 (exit 1), and so does MISSING: with no required
  check the caller scan runs first, so a repo that runs the fleet's CI exits
  5 with both verdicts, where exit 6 had hidden MISSING and its remedy
  would have switched MISSING off. A risk file the audit cannot judge is
  never "not enforce": a 403, content that is not base64, `encoding` other
  than base64, or no content for a size that is not 0 exits 3; a YAML error, a
  repeated key (`1` and `0x1` too), a carriage return that is not part of a
  line break or a `review_gate` that is not exactly `shadow` or `enforce`
  exits 4; node missing exits 2; none of the file is printed. The file is
  read by `scripts/review-gate-mode.mjs`, with the gate's own parser, so the
  audit, the gate and classify.mjs read it alike. A required `review-gate`
  is credited only under enforce, to a file that equals the review-gate
  caller template but for three holes (the `uses:` ref, one
  `<minute> */3 * * *` schedule, a `codex_classes` of blocked, sensitive and
  standard) and one pair it may add, both or neither (`publish_status: true`
  and the job's `statuses: write`), and is
  `.github/workflows/review-gate.yml`: any other difference
  (an extra or missing key at any level, a `false` trigger, a cron with no
  date, an expression for the classes, another job, a `codex_paths_ignore`
  input, YAML 1.1 spellings, anchors, aliases, a repeated key, a file that
  fails to parse) is refused naming the file and the first path that differs
  and what the template has there, never the file's values or any key it has
  that the template does not ("an extra key"); a non-default branch needs
  such a caller on the default branch too. A workflow PyYAML cannot load but
  YAML 1.2 can is a producer; one no loader reads, beside a required check
  with no producer, is an error (exit 4) naming it. Retries are bounded by a
  budget per run and a deadline the fleet sets. A required `review-gate (shadow)` is its
  own finding. Through the fleet, MISSING and the gate exit 4, a finding and
  the gate exit 1, an exit 1 whose only FAIL line is the gate's is an
  ERROR, and only a finding marks an allowlist entry stale. And the audited
  repo's workflows are read at the audited branch (the shim keeps fixtures
  per ref and refuses a ref it has none for), dotfile workflows count, a
  workflow the safe loader rejects costs only itself, and a 5xx or no
  response is tried 3 times, 5 s then 10 s apart, a 4xx once. Fix round 8
  (Codex round 6): every child that can run long (each `gh` call, the node
  helper, the python steps) runs under a fork-and-terminate wrapper, because
  gh is a Go program that catches SIGALRM, so a plain alarm never stopped a
  stalled call; the stand-ins here ignore SIGALRM the way Go does. The
  workflow files are the entries of git's tree at the commit (mode 100644 or
  100755: a symlinked workflow produces nothing, a directory past the 1000
  entries of the contents listing is read, a truncated tree is exit 3);
  required context names are compared exactly (a padded `review-gate` is a
  requirement the gate cannot satisfy, exit 6); the gate caller is credited
  only while `actions/workflows/review-gate.yml` answers `state: active`
  (the fleet tokens need Actions: read); no unusual file name reaches public
  output; every write of `--out` goes through a temp file and one `mv`; and a
  refusal of the audited repo's configuration is filed as `CONFIGURATION`,
  not as a crash.
- `test_audit_required_checks_missing.sh` — the REQUIRED CHECKS MISSING
  class (2026-12-01). The validator exited 0 whenever no
  `required_status_checks` rule applied to the branch, so a fleet repo whose
  ruleset lost that rule (a manual edit of the ruleset, or an installer bug)
  read as clean every week while its PRs merged ungated. Now the validator
  exits 5, with a `==> MISSING` line, when no required check applies and a
  workflow calls a `topcoder1/ci-workflows` reusable; with no such workflow
  it still exits 0. It reads each workflow as YAML with PyYAML's BaseLoader
  (every value a string, as GitHub reads `name: 2026-02-30`, which the safe
  loader's YAML 1.1 typing rejects), and by its `uses:` lines when the file
  is no workflow mapping, does not parse, or PyYAML is missing. A file that
  does not parse with no caller line, when no file shows a caller, exits 4;
  without PyYAML, finding no caller exits 2. Neither is ever 0, since a call
  no line shows could be there. Pins, against a PATH-shim `gh`: a ruleset
  with no required-checks rule, or one that lists no check, is MISSING too;
  quoted, mixed-case, SHA-pinned, `.yaml`, dotfile, flow-mapping, quoted-key
  and folded callers count, while a comment, another owner or repo, a local
  reusable, an action, a run step's text and a `uses:` line inside a run
  script do not; the line fallback finds the line-form callers without
  PyYAML, and in a file that does not parse, and reads 50,000 blank lines in
  linear time (`^\s*` across lines made it quadratic); a bad date beside a
  flow-mapping caller still counts, and an `!!int <text>` value is printed
  neither by the scan nor by the required-context check, whose safe loader
  raises ValueError quoting it; workflows that cannot be read, or a root
  listing that answers no listing after a 404 on `.github/workflows`, exit
  3, and a caller scan that fails exits 4, never 0. The fleet wrapper files
  exit 5 under its own heading and count, exits 4, and the workflow's digest
  step opens the issue. `scripts/required-checks-missing-allowlist.txt`
  names the repos allowed to have no required checks, each with a reason:
  an allowlisted repo counts as clean and the digest names it; an entry for
  a repo whose checks are not missing, or that has a finding (so it has
  required checks), is a STALE ALLOWLIST ENTRY, failing the run and named
  in the summary, so it cannot hide a later loss; an allowlisted repo's
  finding or error is still filed, and so is its review gate (an
  allowlisted MISSING beside the gate's line is filed under the gate, never
  clean); a malformed or missing allowlist exits 2
  before any repo is audited. Exit 5
  counts only beside its `==> MISSING` line (5 is jq's runtime-error code
  too), and exit 3 outranks 4, which outranks 1.
- `test_pr_files_listing.sh` — no reusable may fetch changed files via
  `gh pr diff` (HTTP 406 past 20k diff lines); pins the paginated
  files-API idiom instead.
- `test_verifier_changed_paths_renames.py` — runs
  `verifier-on-high-risk.yml`'s shipped "Compute PR diff" step in a fixture
  PR checkout where the PR renames a file: the path list the high-risk
  classifier reads must name the old path as well as the new one. `git diff`
  detects renames by default, and `--name-only` then prints only the new
  path, so the step passes `--no-renames`. The classifier, fed the central
  high-risk list by the shipped `extract-high-risk-globs` action, must then
  match the old path. Negative control: the step without the flag lists only
  the new path, and nothing matches. The verifier's per-file diff of that old
  path shows only a deletion, so the test also renders the shipped prompt and
  runs the commands it gives the model to list the PR's renames and read both
  paths together; they must show the rename and the edit. git also applies a
  submodule's `ignore` setting from the checkout's `.gitmodules` (the PR's
  own copy) to diffs between commits, so the step and every prompt command
  pass `--ignore-submodules=none`: a submodule change the PR's `.gitmodules`
  ignores must be listed, matched and shown to the model, and a submodule
  the PR moves must be followed to its new path (negative controls: each
  command without the flag). A move that rewrites most of a file falls under
  git's default 50% similarity: the prompt's rename listing, at 10%, must
  pair a move that kept two of ten functions (negative control: the default
  threshold). For a matched file the PR removes, the prompt's changed-paths
  listing must name where its code went: a new file after a move that kept
  nothing, or a file that already existed, which git never pairs as a rename
  (negative control: the listing limited to added files).
- `test_prettier_symlink_filter.sh` — extracts the symlink filter from
  `lint.yml` / `prettier-autofix.yml`, runs it against a fixture tree,
  and asserts the two copies haven't drifted.
- `test_regression_convention_bullet_cap.sh` — once a `## Lessons` bullet
  cites a paired regression test, that test is the control and the prose is a
  second copy, so `regression-convention.yml` caps the bullet and pushes the
  narrative to the archive. Pins the ways the gate could wrongly fail a PR:
  bullets the PR did not touch, and bullets with no test citation, must both
  pass — adopting the cap must not tax a repo's existing backlog. Also pins
  that it stays opt-in (`default: 0`), since a default-on cap would fail PRs
  fleet-wide the day it lands, and that an untouched bullet still reads as
  untouched in a 256 KiB section: a pull request in the fleet's private Claude configuration repository failed on one
  because `printf | grep -q` under pipefail lost a pipe race. A control
  rebuilds the step with that pipe and must fail on the same fixture.
- `test_prettier_scope_failsafe.sh` — a failed changed-file listing must
  SKIP the prettier run (mode=none), never fall open to the full-tree
  glob; and prettier-autofix must revert writes under
  `.github/workflows/` before committing (automerge_pat has no workflow
  scope, so such pushes are always rejected, as on a fleet pull request). Extracts
  and executes the shipped bash; drift-checks the listing block between
  the two workflows.
- `test_prettier_untrusted_head_config.sh` — prettier-autofix.yml checks out
  the attacker-/model-writable PR head with the push PAT in reach, and
  prettier's default search LOADS config and plugins as code
  (`prettier.config.js`, `.prettierrc.cjs`, a `package.json` `"prettier"` ref).
  Pins that the hardened workflow never executes head-reachable code: the write
  step is extracted and run against a canary `prettier.config.cjs` (its marker
  must stay absent) under an empty `--config` and under a base `--config`, plus
  an editorconfig-parity case (the empty-`{}` default must still honor
  `.editorconfig`, unlike `--no-config`); the base-config resolver is run in
  fixture repos and must materialize the BASE bytes (and degrade JS / plugin /
  `package.json`-string configs to the empty `{}` with a warning); and
  structurally the checkout is `persist-credentials: false` **and passes no
  `token:`** (the guard reads the comment-stripped checkout step, so a flip to
  `true` or a revert to the old `token:` form both fail — not the raw-file grep
  that the repo's own lesson warns against), the prettier CLI installs
  off-checkout with a pinned registry + `--ignore-scripts` + neutralized npm
  user-config, the push auth rides an inline `http.extraheader`, the job's
  `GITHUB_TOKEN` is read-only (every job-level scope `read` or `none`, with
  `contents: read`; an inline value such as `write-all` fails), and the target
  list follows `--`. The canary and the credential/editorconfig guards are all
  mutation-proven. Its sibling `test_lint_prettier_check_untrusted_head.sh`
  carries the same hardening for `lint.yml`'s read-only `prettier --check`.
- `test_lint_prettier_check_untrusted_head.sh` — `lint.yml`'s `prettier
--check` has the same head-config-execution vector as the autofix write lane
  (the pull_request merge ref carries head content), minus the push PAT. Pins
  that the check never executes a head `prettier.config.cjs` (extracts and runs
  the check step against a canary; asserts the marker stays absent, that a base
  `--config` actually applies via a `--check` exit-code differential, and that
  the empty-`{}` default still honors `.editorconfig`), and structurally that
  the prettier job's checkout is `persist-credentials: false` with no `token:`,
  the prettier CLI installs off-checkout, and the target list follows `--`. Its
  load-bearing check is a **drift guard**: the "Resolve base prettier config"
  and "Install prettier" step bodies must be BYTE-IDENTICAL to
  `prettier-autofix.yml`'s, so the check lane and the write lane resolve config
  the same way (else autofix fixes a file the check rejects). All guards are
  mutation-proven.
- `test_ruff_ruleset_warning.sh` — #139 pinned ruff's version, which stops a
  release from reddening the fleet on release day; it does not make any
  repo's rule set explicit. A repo with no `select` still inherits ruff's
  built-in defaults, so the deliberate pin bump re-scopes what it enforces
  and the new findings land on whoever opens the next unrelated PR there
  (a pull request in the fleet's private Claude configuration repository is that shape: unchanged tree, clean → 25 errors, purely
  because 0.16 widened the defaults). Extracts and executes the shipped
  detection bash. Pins that the warning fires only when nothing is declared,
  that it reads **only** `[tool.ruff*]` tables — a `select` under another
  tool must not suppress it — and that it can never fail the job, since a
  hard failure would redden every currently-green consumer on merge. The
  version pin itself is covered by `test_lint_ruff_version_is_pinned`.
- `test_claude_review_lost_findings_guard.sh` — `claude-review.yml` must
  keep the reviewer single-pass and must not let findings vanish. On
  a fleet pull request (run 31925279662, 2026-08-16) the lane ran 52 min, posted
  "Flagged 6 issues inline", created zero inline comments and concluded
  SUCCESS; the log named no denied tool and four findings were lost. Cause:
  since the action's 1.0.190 bump (Claude Code 2.1.227) the reviewer's first
  call is the CLI's bundled `Skill(code-review)`, a background subagent with
  its own finder/verifier fan-out that `--max-turns` never sees — the whole
  fleet went from 1-8 min to 20-134 min per review at the bump. Pins (1)
  `--disallowedTools Task,Agent,Skill,Workflow` in `claude_args`, and (2)
  the guard: extracts the shipped bash and runs it, after the shipped "Post
  review summary" step, against a stubbed `gh` — the summary's "Flagged N
  issues inline" claim (the model's final message, which that step posts
  and writes to a file) vs the inline comments the
  bot actually created since the job's anchor; denials printed with tool
  names; denied/errored inline bodies and subagent reports recovered into
  one fallback comment phrased for bb-unaddressed-findings; job fails only
  when nothing was recoverable or the fallback could not be posted; every
  guard-side read error (API failure, missing/malformed transcript,
  unrecognized phrasing) is a warning and exit 0.
- `test_claude_review_ran_check.sh` — `review / Claude Review` must never
  pass with nothing reviewed. claude-code-action's App-token exchange
  refuses a run whose calling workflow differs from the default branch's
  copy, and the action then exits 0 without reviewing, so every install PR
  and caller edit went green unreviewed. Pins (1) the caller check: run as
  shipped against a real git checkout and a stubbed contents API, it writes
  `changed=false` only when the caller's HEAD blob matches the default
  branch's (a shallow checkout too); a 404 "Not Found" is an install, and
  every read failure, odd `workflow_ref` or missing default branch is
  `changed=true`; (2) the review step's `github_token` and the guard's
  `REVIEW_BOT`, EVALUATED by a small GitHub-expression evaluator for
  `changed` = true/false/empty/unset (the job token and github-actions[bot]
  unless a match is proven; the `&& '' ||` falsy-middle mutant is a
  control), plus the step `if:`s on the bot-skip, failed-review and
  cancelled paths; (3) the review-ran check: success with no `conclusion`
  writes `reviewed=false` before any API call (a control moves it later and
  must be caught), posts or PATCHes ONE sticky comment that starts with
  `<!-- claude-review:not-reviewed -->` and ends with
  `<!-- claude-review:not-reviewed:end -->` (only a github-actions[bot]
  comment with both; never a review summary, whose footer always comes
  last, nor a human or another bot quoting them), names the cause, and
  fails the job; a failed post retries 3x and logs the body with `::` and
  `##[` broken, and an unlistable comment thread posts nothing rather than
  a duplicate; (4) the shipped guard on a job-token run counts only
  github-actions[bot] inline comments at a path#line the review's own
  calls named, so another workflow's job-token comments cannot hide lost
  findings (a control with the filter off shows them hiding it), with the
  old fixed `claude[bot]` as a second control. Also pinned: the default
  merge-ref checkout the caller check reads HEAD from, and the
  claude-code-action SHA whose token and skip behaviour both checks rely
  on, so a bump re-reads it.
- `test_codex_model_pin.py` — pins `codex-review.yml`'s Codex model
  (`CODEX_MODEL`: hardcoded expectation plus typo/drop-flag/drop-anchor/
  defang negative controls), and executes the step's shipped provenance +
  refusal bash against synthetic `codex.out` fixtures: a different model
  reds the run; a re-cased or CRLF banner still matches the pin; a missing
  or out-of-region banner only warns.
  Background: the 2026-09-04 `@openai/codex@latest` bump silently flipped
  the bundled default to gpt-6-astra, which then reported zero regressions
  in 88 fleet reviews against a 16% baseline on gpt-5.6-sol. Since
  2027-01-01 the pin is gpt-6.2-sol (measured first; see the pin's comment).
- `test_claude_review_model_pin.py` — pins `claude-review.yml`'s review
  model (`--model claude-sonnet-5-6`, hardcoded, read from `claude_args` as
  the action reads it, with comment lines dropped) together with the prompt
  paragraph it was measured with ("Report every issue that is more likely
  than not a real bug ..."), and refuses any mention of `ANTHROPIC_MODEL`,
  which claude-code-action hands the SDK ahead of `--model`. Negative
  controls: the old model, a typo, no flag, the flag commented out, a second
  flag, the old 80%+ paragraph back, the paragraph dropped or reworded,
  and `ANTHROPIC_MODEL` set on the review step each fail for what they broke.
  Background: a 2026-12-10 replay of 40 merged PRs through six model/prompt
  setups chose this pair (same catch rate within noise, no comments on 30
  clean PRs, 40% cheaper on 30+ line PRs); a change to either needs a new
  replay. One on 2026-12-31 (76 merged PRs) moved the model from
  claude-sonnet-5-5, the paragraph unchanged.
- `test_codex_cli_install.py` — executes `codex-review.yml`'s shipped
  "Install Codex CLI" bash against stubbed `npm`/`codex`/`sleep`:
  `codex --version`, never npm's exit code, decides success; a platform
  binary the registry lists late is retried up to 4 times, waiting
  60/120/240/300 s (doubling, capped at the 300 s packument max-age), with
  `--prefer-online` (within max-age the npm stub replays its cached
  packument without it, as npm 10.9.8 measurably does); a binary that never
  lands fails the step closed with an `::error::`. Negative controls: the
  pre-fix one-liner plus verify/retry/cache-bypass/backoff/cap/fail-closed
  mutations. The CLI version is pinned (`CODEX_CLI_VERSION`, hardcoded as
  `PINNED_CLI`): the step installs exactly that version, and a CLI reporting
  any other version fails the step closed without a retry (negative
  controls: floating to `@latest`, the version check dropped, a mismatch
  retried). The version decides which project files Codex reads, and the
  base-config step covers the paths that version reads.
  Background: on 2026-09-22 (PT) a fleet pull request's Codex job installed
  0.156.1 257 s after its linux-x64 binary was published, from a packument
  that did not list it yet; npm skipped the optional dependency silently
  ("added 1 package") and the next step died on
  `Missing optional dependency @openai/codex-linux-x64`.
- `test_unsandboxed_model_credentials.py` — no model run with its sandbox
  off can reach a credential that writes. `codex-review.yml` runs Codex
  with `--dangerously-bypass-approvals-and-sandbox`; until 2026-12-03 it
  did so in a job whose token could write to pull requests, saved for git
  by the checkout, so a diff carrying instructions could have had Codex
  edit any PR's labels (drop `manual-merge`, add `auto-merge-approved`).
  Deleting the saved credential would not have been enough: steps on
  GitHub-hosted runners have passwordless sudo, and the runner process
  holds the job token in memory. So the lane is two jobs. The model job
  (`model / Codex Review`) can only read, checks out with
  `persist-credentials: false`, and fetches the base branch in a step of
  its own, its token handed to that one git command. The comment job
  (`Codex Review`, the name the merge gates read) holds the write, runs no
  model, checks out nothing, and takes the verdict as base64 job outputs:
  four parts that each fit one environment string (Linux starts no process
  with one over 128 KiB), and the verdict's length, capped so that all of
  them fit the 1 MB GitHub allows a job's outputs, which it counts in UTF-16.
  Pins, over every workflow: a job that runs a model with a sandbox or
  permission bypass (`--dangerously-bypass-approvals-and-sandbox`,
  `--yolo`, `danger-full-access`, `--dangerously-skip-permissions`,
  `bypassPermissions`) saves no checkout credential, declares permissions
  with nothing above read (`id-token: write` included), and is handed no
  secret but the model's own key; a flag or a secret in the workflow's own
  `env` reaches every job and counts for each. Positive controls: the
  detector finds the shipped Codex job and reads each way to switch a
  sandbox off (decoys included, and a flag set in the workflow's `env`).
  Negative controls: main's one-job shape from before the fix fails, and so
  does putting back each part of it (a saved credential,
  `pull-requests: write`, `id-token: write`, `write-all`, no permissions
  block, another secret, every secret, a secret in the workflow's `env`, one
  job again). Also pinned: the comment job's name, `needs`, permissions and
  step order; when it runs, as a decision table (whenever the model job did
  not succeed, cancelled run or not, so the check fails rather than skips;
  not once a cancel overtakes a successful review), with controls for the
  `!cancelled()` and `always()` drafts; the quiet gate still waits for the
  model job while the Option B bypass can never trust it; Codex itself
  fetches nothing. Run as shipped: a verdict crosses byte for byte
  (non-ASCII, CRLF, lines that look like `GITHUB_OUTPUT` syntax, no final
  newline); a failed, cancelled or missing model job, a cost-gate decision
  that did not arrive, a malformed or empty value, a missing or
  non-canonical length, or a part the runner withheld, fails the comment job
  with nothing posted (a lost cost-gate decision says to re-run all jobs,
  since re-running only the failed one reads the same missing output); a
  cost-gate skip passes with nothing posted; a 330 KB
  verdict crosses whole with every environment string under the limit; the
  largest verdict the hand-over accepts fits the job-output budget, and one
  byte more fails the hand-over; a failed take prints no value the model job
  chose (control: printing the declared length lets a planted workflow
  command into the log); the base fetch sends the token only as that git
  command's header and writes nothing to `GITHUB_ENV` or `GITHUB_OUTPUT`;
  the comment job's fetch of the verdict script keeps trying for longer
  than the 2026-08-17 API outage lasted (six attempts over two and a half
  minutes) and then fails closed; a model or CLI version the runner
  withheld reads `unknown` in the comment, not an empty pair of backticks;
  and Option B (claude-author-automerge.yml's Codex bypass, run as shipped)
  trusts no `Codex Review` success while any model stage on the same commit
  runs or has finished with no comment job from its own run started since
  (another run's comment check does not count, nor an earlier attempt's), or
  while any comment check still runs (its empty conclusion used to drop out
  and let an earlier run's success through). Then the newest run decides, as
  the one job's newest check did: with two runs on one commit the newer
  run's comment check can hold the lower id, so an older run's pass does not
  cover a newer run's failure (and a newer pass still covers an older
  failure), and a draft run after a review reads `skipped`, as the one job's
  skipped check did. While this rolls out, a check of that name from a run
  with no model stage (the one job's) counts as a run of its own, so a newer
  one-job failure or skip still withholds the bypass (controls: a newer
  one-job pass, and an older one-job failure under a newer two-job pass). A
  `codex_check_name` naming a model stage switches the bypass off, so the
  risk-tier comment says to fix that name instead of offering the bypass or
  opening with one (controls: a well-named check keeps its bypass line, and
  a bypass label beside a misnamed check is still offered). It reads every
  page of check runs, and a read that fails part way grants nothing.
  Controls: a finished review is still trusted, so is one whose comment job
  alone was re-run (GitHub copies the finished model check with a new,
  higher id, even onto another page) and one whose comment job started the
  second its model finished, and a skipped draft run before a review holds
  nothing.
  Since 2026-12-03 it covers the three Claude review lanes too, whose model
  could read a token that writes to pull requests: without a `github_token`
  input, claude-code-action exchanges the job's OIDC token for the Claude
  App's, which can write to pull requests no matter what the job's
  `permissions:` say. Every job that runs an action of the
  claude-code-action repository (in any letter case) takes one of two
  shapes. Split (`claude-adversarial-review.yml`,
  `verifier-on-high-risk.yml`): the model job can only read, has no
  `id-token: write` and no saved checkout credential, and hands the action
  its own token; a second job that runs no model and checks out nothing
  posts. Locked (`claude-review.yml`, whose inline-comment tool posts while
  the model runs): no shell, nothing inside `.git` or `/proc` readable, the
  inline-comment tool the only one allowed, the default permission mode,
  and none of the flags that widen what the model may reach. Negative
  controls put back each part of each lane's old shape. Also pinned: both
  split lanes' check names, permissions, `needs` and step order; the
  hand-overs byte for byte; that each posting job runs in a cancelled run (a
  decision table, with codex-review.yml's condition as the control); that
  the adversarial post reads the PR's head right before each attempt and
  posts nothing once the PR has moved on or while the head cannot be read
  (control: the read-once shape posts after a push); and that comment job's
  10-minute limit.
- `test_review_lanes_comment_no_shell.py` — the Claude review lanes never
  put the model's comment text through a shell. Both lanes used to have the
  model post with `gh pr comment <N> --body "..."` through an allowed
  `Bash(gh pr comment:*)` rule; inside the double quotes a markdown code
  span in its prose ran as a command, and on 2026-10-09 a review summary
  carried 1,162 lines of `find` output that way. Now the model ends with
  the comment as its final message and a workflow step posts it from the
  action's transcript with `--body-file`. Pins: a positive control (the old
  command shape, run through bash, substitutes a harmless span); no
  claude-code-action step allows a Bash rule that reaches a gh command that
  writes to a PR or issue, and the two lanes' prompts do not ask the model
  to post (the checker has hardcoded positive and negative cases); each
  lane's posting step follows the model step, reads its `execution_file`,
  takes no `${{ }}` into its script and uses `--body-file`; run as shipped
  against a stub `gh`, it posts a final message full of shell syntax byte
  for byte without running it, posts nothing for a run that did not finish,
  and logs a message it could not post only with the runner's
  workflow-command prefixes broken (`::` at a line start, `##[` anywhere, a
  carriage return). Negative controls: an `eval` mutant runs the canary,
  and dropping either log break is caught.
- `test_review_lanes_secret_redaction.py` — the review lanes redact
  credentials from the model's text before it leaves the job. On 2026-10-22
  `claude-review.yml` quoted all four WhoisXML API keys that three scrub PRs
  removed (three of them live) verbatim in PR comments, and so in every
  watcher's notification email; an edit or delete afterwards takes nothing
  back. Each lane (review, adversarial, Codex) installs one redactor before
  its model step, from one identical script, under the model step's own
  condition. Pins: every shape (WhoisXML `at_` + 29, AWS, GitHub classic and
  fine-grained, Slack tokens and webhooks, Anthropic, OpenAI, Google,
  Stripe, JWTs, private-key blocks whole, cut short or JSON-escaped, URL
  passwords, Authorization values, values given to apiKey/token/password/
  secret names, quoted and bare), planted from random characters at run
  time in prose, code, URLs, JSON and YAML, comes out with no run of the
  value left; ordinary code, identifiers, digests, the lanes' protocol lines
  and the three lane workflows pass byte for byte; output is idempotent; the
  filter streams line by line (a key block is held until it ends) and agrees
  with the in-place and check modes; no placeholder matches a marker the
  merge gates read (`unaddressed-findings.sh`'s regexes, `codex-verdict.mjs`).
  The inline-comment hook: `claude-review.yml` passes the settings file the
  install step writes with `--settings`, never the action's `settings` input
  (user settings, which a base branch's `disableAllHooks: true` overrides;
  measured on CLI 2.1.233 and 2.1.355), and that file also holds the model's
  effort, lists the inline-comment tool, keeps a refused review from
  another model and a PR's subfolder AGENTS.md out of the instructions; run as the CLI runs it, it rewrites only the
  body, returns no permission decision, prints nothing for a clean call, and
  exits 2 (blocking the call) on bad input, a missing redactor or no
  python3. Run as shipped against a stub `gh`: the review summary, the
  lost-findings guard (fallback comment, denial log lines, the final message
  cut after redaction), the adversarial verdict and the Codex review +
  comment steps never post, log or summarize a planted value, with the
  comment API healthy or down; without the redactor each posts nothing and
  fails. "Check what the review posted for credentials" fails on a planted
  value either bot posted since the review started, naming the comment and
  kind, never the value; older comments, other authors and clean comments
  pass; a failed read warns. Negative controls: a dropped pattern, each
  posting step's redaction removed, the hook's `|| exit 2`,
  `disableAllHooks: false`, the matcher and `--settings` mutated, a key
  or a variable added to the settings file beyond the ones it holds, its
  effort, tool-search, refusal or plugin key dropped or changed, and the check's
  time filter removed are each caught.
- `test_review_lanes_log_commands.py` — no text from a pull request, a model
  or a tool runs as a workflow command in the review workflows. The runner
  obeys a command in any line a step prints: `::` at a line start (leading
  whitespace ignored, and a carriage return starts a line too), or the legacy
  `##[` anywhere in a line. On 2026-12-24 a test in
  a fleet pull request held the legacy masking command, Codex printed
  the diff, the runner masked every "0" and withheld the verdict's outputs,
  and the review was lost. The test models the runner's reading (from
  actions/runner's `ActionCommand.cs`), runs each step or script as shipped
  on hostile text and checks which commands the runner would obey: Codex's
  transcript in both steps that run it, whether Codex succeeds or fails;
  submodule names (three lanes); git's own warnings, which quote the PR's
  `.gitattributes` and `.gitmodules`; changed file names in `pr-classify.yml`
  and in `codex-gate.mjs`'s reason; the yaml library's warnings about the
  rules file; what `classify.mjs` refuses; and the paths, verdict and
  evidence file names the verifier prints. Also pins that
  the kept transcript is byte for byte what Codex printed, that the log stays
  live, that the steps' own errors and the fetch step's credential mask still
  work, and that a failed fetch still fails. Negative controls: each Codex
  step with its filter taken out, and git's raw output, are obeyed. Every
  command in the file is built from two pieces, since a review of the file
  prints it into a log. An action's log can't be filtered, so two pins keep
  actions away from the PR's files instead: no review job sets up Node after a
  checkout (`actions/setup-node` prints what npm and yarn say after reading
  the PR's `.npmrc` and `.yarnrc`), and `pr-classify.yml` checks nothing out,
  since a masked class is a withheld `risk_class`, and the reviews that run
  only on that class would be skipped with nothing red. Its later steps then
  name the repository to `gh` themselves. Left open, in the lanes that need
  the PR's tree: `actions/checkout` still prints git's warnings about the PR's
  `.gitattributes` and `.gitmodules` (those lanes' posting jobs refuse a value
  that did not arrive, so the review goes red, never missing in silence).
  `anthropics/claude-code-action` escapes what it prints through `console`, but
  Bun, which runs it among the PR's files, itself prints a line of the PR's
  `package.json` it can't use, and a command there can set the action's outputs
  on a run that ends early, as a fork's does. So the Claude, adversarial and
  verifier lanes believe an output only beside the transcript the action
  writes, read at its own path in `RUNNER_TEMP`.
- `test_merge_lanes_log_commands.py` — the same rule for the workflows that
  are not review workflows: no text from a pull request runs as a workflow
  command in `safe-paths-automerge.yml`, `claude-author-automerge.yml`,
  `lint.yml`, `prettier-autofix.yml`, `regression-convention.yml`,
  `openapi-types-drift.yml` or the step of `coverage-floor.yml` that reads the
  floor file. On 2026-12-25 a file name holding a command was
  obeyed in both automerge gates. It could not arm a merge, since each gate
  writes its decision to `$GITHUB_OUTPUT`, which the runner applies after the
  log, but it could mask text, fail the step or set an output the step leaves
  unset. Runs each step as shipped on hostile text: changed names on every
  path of both gates that prints them, the findings report, what Prettier,
  actionlint, shellcheck and ruff print, git's own messages in the auto-fix
  push and in the convention check, the floor file's values and the types diff. The steps' own
  annotations and exit statuses must be unchanged. An annotation that quotes
  the PR (a closing keyword, a lessons bullet, a contracts revision, the
  classifier's error, a draft-gate finding) must hold all it quotes, so a line
  break in the text can't end it. Negative controls: each step with its filter
  taken out, and each annotation with the line break left in, are obeyed.
  Actions' logs can't be filtered, so pins keep actions away from the PR's
  files: `claude-author-automerge.yml` checks out the default branch and reads
  the PR's commits by SHA (a head no branch has is fetched, and a fetch that
  fails three times fails the step, never reads as "not Claude's"; a fork's PR
  under `pull_request_target`, which the old checkout refused, is refused by
  that step), `safe-paths-automerge.yml` checks nothing out, the two Prettier
  jobs set up Node before their checkout, and the types check never hands
  `actions/checkout` a ref that can hold a command. Left as they are,
  because only the PR author's own check can turn red: `actions/checkout`'s log
  in the lanes that need the PR's tree, and the steps that run the PR's own code
  (`tests-runner.yml`, `tty-tests.yml` and the rest of `coverage-floor.yml`),
  which can print any command anyway.
- `test_claude_lanes_base_instructions.py` — the three lanes that run Claude
  Code in the PR checkout (the review, the adversarial pass, the verifier)
  review with the base branch's instruction files at any depth, as the Codex
  lane does with its own. Runs the shipped step in fixture merge checkouts:
  files the PR adds, changes or deletes under `CLAUDE.md`, `CLAUDE.local.md`,
  `AGENTS.md` and `.claude/` end as the base has them, and so do files of any
  name that the base's instructions import (`@path`) or link to; names close to
  those, and files only the PR's own text imports, stay the PR's. Symlinks,
  folders and submodules under those names or on the way to an import, odd file
  names and a `.gitattributes` change are covered. The diff the review is given
  keeps the PR's changes, and so does git's view of the checkout below its root.
  The log names what was put back, and each lane's prompt says which files on
  disk are not the PR's version; a checkout that has all of it already has
  nothing touched and its prompt unchanged; each git call that fails stops the
  job.
  `claude-code-action`'s own restore still works after the step and writes with
  the base's attributes. Its docstring lists what the CLI was measured to read.
  Codex's own step is pinned by `test_codex_review_base_project_config.py`.
- `test_review_lanes_base_attributes.py` — every review lane whose model
  runs git in the PR checkout (the verifier, the adversarial pass, Codex)
  must give that model `GIT_ATTR_SOURCE=<base sha>`, so `.gitattributes`
  comes from the base: a path the PR itself marks `binary` or `-diff` still
  reaches the model in full, and the base's own `-diff` keeps working.
  Matches the claude-code-action steps whose allowlist grants git or a shell
  (or that have none) and the steps running `codex review`/`exec` against a
  hardcoded lane list; runs `git diff`, `git log -p` and `git show` in a
  fixture merge checkout under each lane's model-step environment (negative
  controls: the variable dropped, misspelled, or set to the head sha or the
  base branch name); renders the verifier prompt and runs its diff command;
  runs the Codex review step against a stub `codex`. Background: #244 closes the same gap in
  `claude-review.yml`'s context step. GitHub's own diff (`gh pr diff`, the
  files API) ignores `.gitattributes`, so a lane reading only that diff
  needs nothing.
- `test_job_images_off_docker_hub.py` — no job in `.github/workflows/`
  sends a default or bare image name to Docker Hub. Every image a job pulls
  (each service's image, the job container, each `docker://` step) is
  resolved by evaluating its expression with `inputs` empty (this repo's own
  runs), with the declared defaults, and with bare names a caller might
  pass; any result Docker would fetch from Docker Hub fails. Literals alone
  prove nothing: `inputs.postgres_image || 'mirror.gcr.io/library/postgres:16'`
  holds only mirrored literals and still sends a caller's `postgres:16` to
  Docker Hub. The evaluator models only the expression subset image fields
  use and raises on anything else, so an expression it cannot read fails
  rather than passing unread. Hardcoded expectations pin
  `coverage-floor.yml`'s two services, in `measure` and, through a YAML
  alias, in `measure-git-deps`: a bare name, the default or a
  caller's, goes to `mirror.gcr.io/library/`; a reference with a `/` is
  pulled as given, so a caller passing a Docker Hub `<namespace>/<name>`
  image is still exposed until it passes the mirror form. Negative controls,
  each asserting the failure it should cause: the pre-fix bare default; a
  mirrored default (declared and fallback) that still lets a caller's bare
  name through; every reference prefixed (a pgvector ref mangled); a typo in
  the mirror path; the postgres service renamed out of the scan. Fixtures
  cover every slot kind (literal, string-form service, pass-through,
  container string and mapping, `docker://` step), a re-cased input name,
  and a clean set.
  Background: on 2026-10-09 two fleet pull requests (one was run 37991904725)
  failed before their first step on `docker pull postgres:16` -> `toomanyrequests`:
  Docker Hub rate-limits anonymous pulls per IP, and GitHub-hosted runners
  share egress IPs.
- `test_workflow_run_length.py` — no run step in `.github/workflows/` that
  holds a `${{ }}` expression makes GitHub build an expression longer than
  20,000 characters. GitHub rewrites such a run as one expression,
  `format('<literal>', expr0, ...)`, the run's text with every `'`, `{` and
  `}` doubled and each expression replaced by `{N}` and passed after it, and
  refuses one longer than 21,000 characters, and with it the whole workflow
  file: every caller's run fails before any step starts (measured
  2026-12-09, Codex round 8: one `${{ github.sha }}` in a run of 19,977
  characters ran, in one of 22,109 the file was refused; plain runs of
  55,044 and 110,066 characters ran). Several steps here are far past the
  cap with no expression (claude-author's arm step, safe-paths' classify
  and arm steps). The length is that expression's, built from the run's
  parsed value (without the block scalar's indentation) and counted in
  UTF-16 code units, as .NET counts; the limit sits 1,000 under the cap for
  what the computation may miss. Controls: origin/main's claude-author arm
  step at 05fd263, kept in `run_length_claude_author_arm_step_05fd263.txt`,
  with one expression added is 20,980 characters but 21,155 in that form,
  pinned by hand and caught; synthetic runs pin the boundary (20,000 in
  that form pass, 20,001 fail), one quote more fails, a run of 18,000
  characters full of quotes and braces fails, a plain run of 110,066
  passes, and a run whose YAML text is over the limit but whose parsed
  value is not passes; one expression added to the longest real run step's
  YAML text is the one offender.
- `test_concurrency_draft_split.py` — a draft-gated workflow's concurrency
  group must split by the payload's draft flag. Behind a `draft == false`
  gate a draft-payload run is a no-op, but in a group it shares with live
  runs it can cancel the ready run, or replace it while it waits, and then
  skip. A fleet pull request (2026-10-16) was never armed that way:
  `safe-paths-automerge.yml` declared its own unsplit group under callers
  that split theirs. Pins that reusable's group as a hardcoded string, with
  `cancel-in-progress: true` (live runs still supersede each other). Renders
  the pinned string for draft and live payloads and compares the names
  case-insensitively, as GitHub does: split, per PR, and never a group its
  callers hold (`-reusable-` keeps it apart from their
  `safe-paths-automerge-<N>-<draft|live>`). Sweeps every workflow the
  draft-gate lint counts as gated (a job `if:` containing `draft == false`,
  or a job calling a reusable that has one): each group, workflow- or
  job-level, must render split and stay out of its callers' groups. Other
  spellings of a draft gate go undetected, as in the lint. Negative
  controls: the pre-fix unsplit group, the callers' own group,
  cancel-in-progress off, a group shared across PRs, the callers' group
  re-spaced or re-cased, unmodeled expressions (`github.run_id`, the head
  SHA), a `draft == false` gate added to `verifier-on-high-risk.yml` (whose
  per-PR group stays unsplit only because no job there gates on draft),
  `pr-review.yml` reverted to one group, and a job-level group, unsplit or
  the callers' own.
- `test_coverage_floor_main_alert.py` — `coverage-floor.yml`'s opt-in
  alert (`alert_on_main_below_floor`) for a `main` below its coverage
  floor. Background: on 2026-12-02 the `main` of the fleet's private Claude configuration repository measured
  85.3%, then 85.4%, against an 86.0% floor for about six hours. Push runs
  on `main` only logged the comparison, so nobody was told while four PRs
  merged red. Pins:
  - permissions:
    - no workflow-level block;
    - every job but `alert` declares a block inside the fleet caller's grant
      (`contents: write`, `pull-requests: write`), so none holds an
      opted-in caller's `issues: write` (`test_coverage_floor_split.py`
      pins which of them may write);
    - the `alert` job with no block, so it inherits the caller's grant.
      Asking for `issues: write`, which no caller grants, would fail every
      caller's run at startup;
    - seven layout mutants must each be caught.
  - wiring:
    - when the `alert` job runs, EVALUATED against a hardcoded truth table
      over opt-in, event, ref, mode, the `enforce` result and cancellation,
      with a skipped measuring job upstream as on every run; four
      condition mutants must each be caught;
    - the inputs, off by default;
    - the outputs the job reads from `enforce`, and the commits it reports:
      coverage from the one the checkout took, or the pushed one when it
      comes from a caller's artifact; the floor always from the checkout;
    - the `main` step's verdict at the boundaries; it never fails the run.
  - the alert step's shipped bash, under `/bin/bash -eo pipefail` against a
    stub `gh` with an issue store:
    - the open, refresh, close and reopen cycle;
    - only an open issue with the label and the exact title counts: closed,
      retitled, other-label and pull-request near misses are ignored;
    - every page of the REST listing is read, whether gh merges the pages
      into one array (2.92.0 does) or prints one array per page, and a
      listing that is not JSON arrays files nothing;
    - duplicates: the oldest is refreshed, and recovery closes them all;
    - a failed listing files nothing and parses nothing;
    - a failed create is not retried;
    - bad values, mentions and floor paths fail before any call: coverage
      or a floor over 100% (100% itself is read), and a path whose title
      would pass GitHub's 256 characters, or that holds a backtick, a `|`
      or a control character (a title of exactly 256 is used);
    - coverage and floor from different commits change nothing;
    - mentions default to the pusher (also for a blank `alert_mention`),
      skip a pusher that is an app, accept an Enterprise Managed User's
      underscore, and refuse team names, a named app and a bare `@`. They
      are split in the shell, so a failing `tr` cannot drop them;
    - every login `alert_mention` names is looked up and must be a GitHub
      user: a typo or an organization fails before any issue is read; the
      pusher is not looked up.
  - negative controls: seven script mutants must each be caught. They are a
    prefix title match, pull requests counted, closed issues listed, one
    page only, a parser that reads only the first page's array, the label
    created without `--force`, and `create || create`.
- `test_coverage_floor_checkout_ref.py` — `coverage-floor.yml` checks out the
  commit its pull request event names. Background: the measuring jobs checked
  out the branch by name. A fleet pull request merged on 2026-12-26 while its
  coverage job, not a required check there, was still queued. GitHub deleted
  the branch, and the checkout failed. Pins, with the shipped `ref`
  checked out from a real repository by the git commands `actions/checkout`
  runs:
  - both measuring jobs check out the event's commit when nothing has changed,
    after a merge that deletes the branch, after a later push or a force-push,
    and for a fork's branch named like one here;
  - a push still checks out the tip of its branch, which the seed and alert
    jobs rely on;
  - negative controls: by name, the merged pull request fails with the
    message seen that day, and the other three check out another commit.
- `test_coverage_floor_script_inputs.py` — `coverage-floor.yml` pastes no
  input or job output into a script. Background: the 2026-12-08 review
  found `${{ inputs.pre_measured_coverage_artifact }}` inside the bash of
  "Read coverage from pre-measured artifact", in the job holding
  `contents: write` and `pull-requests: write`. GitHub writes a `${{ }}`
  value into the script's text before bash reads it, and
  one fleet caller passes a name its pull-request job sets after
  running the pull request's code, so an artifact named `x$(cmd)` ran cmd.
  The artifact was also unpacked into the checkout, where a `.git/config`
  it carried would run on the next git command. Pins:
  - no `run:` script in a job with a write scope (a `write` grant,
    `write-all`, or no block, which holds the caller's grant) holds
    `${{ inputs.` or `${{ needs.`; and, over every job in the file, a script
    holds no expression but `${{ github.token }}`: values arrive through
    `env:`;
  - the artifact is unpacked under `RUNNER_TEMP`, and the step reads
    `coverage-percent.txt` from there, not from the checkout;
  - hardcoded expectations: the jobs holding a write scope (`enforce`,
    `seed` and `alert` since the split below) and the scripts the scan must
    see, so a scan that finds nothing fails;
  - negative controls: the old step as a fixture fails both rules; every
    kind of write scope counts; a read-only job answers to the stricter
    rule only; the old step, rendered as GitHub rendered it, runs a hostile
    artifact name and reads the checkout's `coverage-percent.txt`, where the
    shipped step prints the name as text and reads the artifact's file.
- `test_coverage_floor_split.py` — `coverage-floor.yml` runs a pull
  request's code where it can steal nothing. Background: until 2026-12-08
  one job checked out the pull request, ran its tests, posted the PR comment
  and pushed the seed branch. It held `contents: write`,
  `pull-requests: write`, `AUTOMERGE_PAT` and `GIT_DEPS_PAT` on every run,
  and any step can read the runner's memory, which holds every secret its
  job names. The
  pull request's code now runs in `measure` (read-only, no secret) or in
  `measure-git-deps` (the same plus the git-deps credential, on a push to
  the default branch or with `use_pat_for_git_deps`), and `enforce`, which
  checks out nothing, judges it. Pins, against hardcoded expectations:
  - the measuring jobs hold exactly `contents: read`; `measure` names no
    secret, and `measure-git-deps` names only `GIT_DEPS_PAT` and
    `AUTOMERGE_PAT`, only in its credential step;
  - routing, EVALUATED over language, event, ref, the opt-in and the
    pre-measured input: exactly one measuring job runs, and a pull request
    takes the one without secrets unless the caller opts in;
  - the two measuring jobs are the same job but for the credential steps;
  - only `enforce`, `seed` and `alert` hold a write scope, and none checks
    out pull request code: `seed` checks out the commit the floor was read
    from, on a push to `main` only; `enforce` asks for exactly
    `contents: read` and `pull-requests: write`, `seed` for exactly
    `contents: write` and `pull-requests: write`;
  - `enforce` keeps the required check's name and starts under `always()`.
    Its first step, run as shipped under `/bin/bash -eo pipefail` for every
    pair of measuring-job results, passes only when one succeeded and the
    other skipped, and admits a value only in its expected shape: 21
    malformed values each fail the check and reach no output;
  - `seed` starts only after a passing verdict on a push to `main` in seed
    mode, EVALUATED with a skipped measuring job upstream;
  - negative controls: the pre-split job as a fixture, and eleven mutants of
    the pull-request-code guard, five of the routing, four of the drift
    check, three of the writer guard, five of the writers' exact scopes,
    four verdict conditions that can
    skip, five take-step script mutants and four seed conditions must each
    be caught.
- `test_claude_review_live_draft_gate.py` — `claude-review.yml` skips the
  review only while the PR is still a draft. GitHub judges a required check
  by the newest-created run of the caller on the head commit, and a
  `skipped` check satisfies it. A push to a draft PR then `gh pr ready` can
  leave a draft-payload run as the head's newest run (created after the
  `ready_for_review` run, or the only run on the head when the ready event
  carried the previous head), and that run used to publish a skipped
  `review / Claude Review`. A run whose payload says draft now reads the
  PR's draft flag live (the `live_draft` job), reads a `true` again 15 s
  later, and skips only when both reads say draft. Pins (1) both jobs'
  `if:` conditions, EVALUATED by a small GitHub-expression evaluator (an
  `if:` without a status function carries an implicit `success()`, which a
  skipped `needs` fails) against a hardcoded truth table over the payload
  (draft, ready, none), the gate's ending (skipped; `true`, `false` or
  `unknown`; died or timed out, with or without a `true` written) and
  cancellation; the shipped review `if:` skipping nothing the old
  payload-only gate reviewed, over a wider grid of gate results and outputs
  (with a control that must be caught); every job's permissions inside the
  fleet caller's grant (a job asking for more fails every run at startup and
  publishes no check), the gate holding `pull-requests: read` only; and the
  `draft == false` literal the draft-gate lint's registry keys on; (2) the
  read step's shipped bash, under `/bin/bash -eo pipefail` against a stubbed
  `gh`: only an exit-0 bare `true` or `false` counts, and an error body on
  stdout, null, empty, `True`, `"true"`, two lines, or `true` on a failed
  call is retried twice (5 s, 10 s), then written as `unknown`, which
  reviews; a `true` is read again after 15 s and the second read decides
  (readied in between, or failing, reviews); a missing or non-numeric PR
  number reads nothing; (3) negative controls: ten workflow mutants (the
  payload-only gate, no status function, `== 'false'`, `always()`, an
  inverted gate, an extra permission, an unwired output, two renames, no
  `needs`) and seven script mutants (a failed read or a missing PR number
  read as draft, the exit status ignored, no shape check, no retry, no PR
  number check, no confirmation read) must each fail.
- `test_selftests_no_pipe_into_grep_q.py` — no selftest pipes text into a
  grep that stops reading at a match (`-q`, `-m`, `-l`, `-L`). Under
  `set -o pipefail`, which every selftest turns on, the writer can still be
  writing when grep exits; it dies of SIGPIPE and the check fails though the
  text is there. That turned the required `Tests (Python)` red on #315
  (`test_bot_skip_commit_authorship.sh`: a 9,330-byte job text, matched at
  byte 489): on CI's Ubuntu image the line failed 11 times in 12,000 runs,
  and it was not seen in 2,000 runs on macOS. Such a grep reads a
  here-string instead: `grep -q PAT <<<"$x"`, or `<<<"$(cmd)"` for a
  command's output. The scan reads shell, not lines: quoted text and comments
  are blanked, so the CONTROL fixtures that hold the old piped form as data
  pass, while a `"$(...)"` inside double quotes and here-document bodies (the
  stubs) are read as code. Controls: snippets it must flag and must leave
  alone, a pipe appended to each script that it must report on that script's
  last line, a file it cannot parse failing rather than passing, and a floor
  on the number of scripts read.
- `test_contents_reads_whole.py` — every file a workflow reads through
  the contents API is taken whole or not at all, as `review-gate.yml` took
  its scripts from the start: `encoding` base64 and a string `content` that
  decodes to exactly `size` bytes, a whole number. The other workflows took
  `.content` through gh's `--jq` and decoded whatever came, so a file over
  1 MB (encoding "none", no content) or a cut answer could still run as a
  script, or parse as a rules file with its last entries gone. Static: no
  workflow takes `.content` through `--jq`; every contents read is a
  `take_whole` call, a `whole_answer` read, the gate's inline form, or
  claude-review's caller check (blob sha only); every copy of the helper is
  the same text. Run in bash: a whole answer is written byte for byte
  (non-ASCII across base64 lines, binary, past 128 KiB, empty); thirteen
  answers that are not whole, and a failing `gh`, fail and leave no file.
  The automerge lanes' rules file is pinned where its step runs:
  `STUB_RISK_CUT` in `test_automerge_riskfile_gate.sh` and
  `test_safe_paths_classifier_hold.sh` serves its first half beside the
  whole file's size, and each lane must fail closed or hold.
- `test_workflow_guards.py` — pytest wrapper that runs the `.sh`
  selftests above, so `tests-runner.yml`'s self-test path enforces them
  in CI.
- Future: one self-test fixture per reusable (`.coverage-floor` JSON for
  `coverage-floor.yml`, lessons-section markdown for
  `regression-convention.yml`, pty fixture for `tty-tests.yml`).
