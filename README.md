# ci-workflows

Reusable GitHub Actions workflows for solo-dev fleet management.

## Workflows

### `claude-review.yml`

Runs Anthropic's [`claude-code-action@v1`](https://github.com/anthropics/claude-code-action) on PRs to post inline review comments. Caller passes `ANTHROPIC_API_KEY` as a secret.

**Inputs:**

- `review_focus` (string, optional) — appended to the base review prompt for project-specific guidance
- `checkout_depth` (number, default `0`) — git fetch-depth (0 = full history)
- `max_turns` (number, default `100`) — cap on agentic turns. Anything under 100 counts as 100: the action fails a finished review whose turns are over the cap, and it counts tool calls made side by side. `max_budget_usd` is the bound that stops a long review
- `max_budget_usd` (number, default `3`) — hard per-run spend ceiling (`--max-budget-usd`, counts subagent spend). Fleet baseline per review: median $0.61 / p90 $1.06 / max $2.68. A budget stop **fails** the check with a message naming this input; raise it per-repo only for legitimately huge diffs.

**Required secret:** `ANTHROPIC_API_KEY`

**With the review gate (`review-gate.yml`):** both review lanes, `claude-review.yml` and `codex-review.yml`, read the gate's mode on every run in every caller, gate or no gate: each run fetches the gate's scripts from this repository (in the Claude lane, its mode step fetches `review-gate-lane.mjs`, `review-gate-core.mjs` and `classifier-deps.mjs`, which its result step reuses; in the Codex lane, its mode step fetches the first two, and its result step, which runs only with the gate on, all three) and reads the base branch's `.github/risk-paths.yml` (the default branch's when the base has none), and a fetch that fails prints a warning. With the gate on, the Claude review is asked to open each comment with a severity: the gate holds the pull request for `[P0]`, `[P1]` and a comment with none, and only lists `[P2]` and `[P3]`. The repositories' owner can accept one finding with a comment of his own: the `/accept-finding` line that ends the finding's row in the gate's summary (`review-gate.yml`'s known limits say what it takes, and who else could post as him). A Codex `[P2]` lets go once its author answers it in a comment on the pull request: why it is wrong, or a link to the tracked issue that takes it up. Under `review_gate: shadow` the Codex lane also writes one log line, `codex saved-review record:`, with the review as Codex saved it as data beside its printed text; nothing acts on it. A base-branch `risk-paths.yml` that doesn't parse is a config error to the gate; the lanes then act as under `review_gate: enforce`, so Codex runs on every PR. In a repository with the gate on, keep `codex-review.yml`'s `fail_on_regression` false: with it on, a regression fails the Codex lane, and the gate reports a lane error that a re-run won't clear. Call each lane from a workflow that has no other job: a re-run that skips the lane's job leaves an earlier attempt's result, which the gate refuses. In a repository that requires `review-gate`, set `publish_status: true` and grant the calling job `statuses: write`, both or neither (`scripts/validate-required-checks.sh` credits no caller with only one of them), in a caller whose `uses:` ref already has that input (move a pinned commit first: GitHub refuses to start a workflow that passes an input the called one doesn't define): the gate then writes each result as a commit status too. Without it a passed check can stop counting, and the pull request stays blocked until its next commit: GitHub files the gate's check with the commit's first workflow run, and stops reading that run's checks once the same workflow runs again on the commit.

**Keeping files from Codex (`withheld_paths`):** Codex reviews with a shell and the repository's whole history, so asking it not to read a file holds nothing back. A caller that has such files lists them, one literal path per line, in `codex-review.yml`'s `withheld_paths`. A step then takes every version of them out of the checkout and its history before Codex starts, with copies and edited copies elsewhere, and stops the job if it can't or if a path matches nothing. After a move, list both places: the history still has the old one. Codex sees one line in place of each. With the review gate on, at the same commit or later, there is nothing more to set: the gate's Codex re-check, which sends the pull request's diff straight to OpenAI, reads the list from the same file on the base branch, so write it out there, never as an expression. The re-check goes by paths alone. Neither finds a passage quoted in another file, a commit message or a comment, or a copy changed by more than half. A symlink can't be listed, and what one inside a listed folder points to is not withheld: list that too. A pull request that edits the caller's own workflow can change the list, and one that adds a copy of its own code to a withheld folder hides that code from Codex, so keep both on the risk paths. Move a pinned `uses:` commit first: GitHub refuses to start a workflow that passes an input the called one doesn't define.

**Spend guardrails (added after the 2026-08-14..16 incident, when a Claude Code CLI behavior change reached this REQUIRED lane through an unpinned install and ran $3–7 per review for two days, pushing the org over its monthly cap and pausing the API for CI _and_ production):**

| Guardrail                                                                                                            | Where                                                                                                                    | What it bounds                                                                                                                                                                         |
| -------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Claude Code CLI **pinned** (`CLAUDE_CODE_VERSION`, exact semver ≥ 2.1.217)                                           | `jobs.review.env` in `claude-review.yml`; the pre-install step targets it and **refuses** to review on any other version | The channel all three August incidents came through (default-model flip Aug 4, `/code-review` subagent fan-out Aug 14, tool-output offload Aug 16). The pin is the **rollback lever**. |
| `--max-budget-usd ${{ inputs.max_budget_usd }}`                                                                      | `claude_args`                                                                                                            | Per-run dollars, subagent spend included; name-independent, unlike `--disallowedTools`                                                                                                 |
| `--max-turns ${{ inputs.max_turns>100&&inputs.max_turns\|\|100 }}` + `--disallowedTools "Task,Agent,Skill,Workflow"` | `claude_args`                                                                                                            | Parent turns; the fan-out tools by name                                                                                                                                                |
| review step `timeout-minutes: 30`, job `timeout-minutes: 40`                                                         | `claude-review.yml`                                                                                                      | Wall clock (step-level so a timed-out review still reaches the lost-findings guard)                                                                                                    |
| Guard step: fails on `subtype: error_max_budget_usd`; `::warning::` when `total_cost_usd` > $2                       | `Lost-findings guard` step                                                                                               | Detection in-band, per run, minutes after the fact — no cron, PAT, or Admin API key                                                                                                    |
| `anthropics/claude-code-action` in its **own** dependabot group                                                      | `.github/dependabot.yml`                                                                                                 | A behavior-changing action bump can no longer ride the routine minor/patch batch                                                                                                       |

**Bumping the CLI pin (or merging a `claude-code-action` bump):** change `CLAUDE_CODE_VERSION` (one line) → merge (manual, as always in this repo) → watch the next 5 `review / Claude Review` runs across the fleet: `total_cost_usd` in the run log should stay ≤ ~$1.50 and duration ≤ ~10 min; the guard warns on any run over the soft threshold. Anything else → revert the pin; when the model moved with it, revert that whole commit: `--model`, the re-check's model in `review-gate.yml` and their tests go back too, and with the switch of 2027-01 so do Codex's model and CLI, which moved in the same commit (`claude-sonnet-5-6` was measured on 2.1.355 only). Note that re-running only the failed jobs, or one job, replays the reusable at the SHA the original run resolved, so a fix merged to `main` reaches existing PRs only through a **fresh event** (push / close-reopen) or "Re-run all jobs".

Selftests: `selftest/test_claude_review_cost_guardrails.sh` (static contract), `selftest/test_claude_review_lost_findings_guard.sh` S19–S21 (guard verdicts), `selftest/test_claude_review_max_turns_type.sh`.

### `prettier-autofix.yml`

Runs `prettier --write` on PR-changed files matching `markdown_glob` (markdown, YAML and JSON by default) and pushes the fix back to the branch as a single commit. Pairs with `lint.yml`'s `prettier --check`: when a markdown PR lands with formatting drift, autofix lands a `style: prettier auto-fix` commit so the lint check goes green on the next CI run instead of blocking the PR.

**Inputs:**

- `markdown_glob` (string, default `**/*.{md,yml,yaml,json}`) — keep in sync with `lint.yml`'s same input
- `install_node_deps` (bool, default `true`) — **DEPRECATED / no-op** (kept so existing callers don't error). Autofix no longer installs the PR head's dependencies — see the hardening note below.
- `changed_only` (bool, default `true`) — write only PR-touched files; mirrors `lint.yml`'s `prettier_changed_only`
- `commit_message` (string, default `style: prettier auto-fix`)

**Required secret:** `automerge_pat` — fine-grained PAT (or classic with `repo` scope). Same secret as `claude-author-automerge.yml`, so a repo that already has auto-merge wired needs no extra provisioning. This workflow uses only the PAT's `Contents: read and write` scope, to push the fix; keep its `Pull-requests: read and write` scope too, because `claude-author-automerge.yml` needs it. Map it explicitly in the caller (`automerge_pat: ${{ secrets.AUTOMERGE_PAT }}` under the job's `secrets:`); `secrets: inherit` passes nothing to a reusable owned by another account. Why a PAT: pushes by the default `GITHUB_TOKEN` do not retrigger downstream `pull_request` workflows, so the lint check would stay red against the previous SHA. A PAT push triggers `lint.yml` on the new commit and the check turns green.

**Skipped automatically on:** fork PRs (cross-repo push impossible), closed PRs, PRs opened by Dependabot or Renovate (Dependabot-triggered runs get no Actions secrets, so the PAT is empty, and dependency bumps don't need autofix), and, with `changed_only: true` (the default), PRs that change no file matching `markdown_glob`. In that mode bash expands the glob without `dotglob`, so the default glob never matches dotfiles or anything under a dot-directory (such as `.github/` or `.claude/`): autofix never formats them, and `lint.yml`'s changed-files check never flags them. A glob that names them explicitly does match them: for autofix's default types plus `.github/`, use `{**/*.{md,yml,yaml,json},.github/**/*.{md,yml,yaml,json}}` (writes under `.github/workflows/` are still reverted, never pushed), and for `lint.yml`'s default `**/*.md`, use `{**/*.md,.github/**/*.md}`. This is one place not to keep the two globs in sync: given the autofix form, `lint.yml` would flag drift in `.github/workflows/*.yml` that autofix can never push.

**Untrusted-head hardening (defense in depth).** This workflow checks out the PR **head** — attacker- or model-writable — with the push PAT in reach, and fires the moment the PR opens (draft or not). Prettier's default behavior loads config and plugins as **code** (`prettier.config.js`, `.prettierrc.cjs`, a `package.json` `"prettier"` module ref, and any plugin they name), so an unhardened run executes head-authored Node on the runner. The central lane closes this so callers don't have to:

- **Config comes from the BASE branch only.** Prettier always runs `--config <file>` where `<file>` is materialized off-checkout into `$RUNNER_TEMP`: the base branch's config (`git show <base>:<config>`) when it declares one, else an empty `{}`. `--config` suppresses prettier's head-config search, so a head `prettier.config.js` / `.prettierrc.cjs` / `package.json "prettier"` ref is never executed. The empty-`{}` default is used instead of `--no-config` because `--config` still honors the repo's `.editorconfig` (data-only INI — no code execution), keeping output byte-identical to `lint.yml`'s `prettier --check` and to prettier's pre-hardening default search. A base config that is itself JS/TS, or that names plugins, degrades to the empty `{}` with a `::warning::` — **no config or plugin JS is loaded, from head or base.** (Consequence: a base config's per-file `overrides` globs, resolved relative to the materialized copy in `$RUNNER_TEMP`, do not apply, and prettier plugins declared even in a base config are not loaded. No current fleet repo keeps a base prettier config; add one as a data file — `.prettierrc.json`/`.yaml`/`.toml` — to have autofix honor it, and prefer plain options over plugins.)
- **The prettier CLI is installed outside the checkout** (`$RUNNER_TEMP`) with a pinned `--registry`, `--ignore-scripts`, and a neutralized npm user-config, so the head's `.npmrc` cannot redirect the registry and the head's `package.json` cannot run install scripts. There is no `npm ci` in the checkout.
- **`persist-credentials: false`** on checkout; the PAT is supplied only to the single `git push` via an inline `http.extraheader`, never written to `.git/config`.
- **Read-only `GITHUB_TOKEN`.** The job requests only `contents: read` and `pull-requests: read`, so only the PAT can write, and only in the push. Callers that still grant `contents: write` keep working, because the caller's grant is only the ceiling.
- The changed-file list is passed after `--`.

Pinned by `selftest/test_prettier_untrusted_head_config.sh`. `lint.yml`'s read-only `prettier --check` still loads head config (no PAT there, lower severity) and is tracked separately.

### `openapi-types-drift.yml`

Detects drift between a committed generated-types file (e.g. `src/api/types.gen.ts`) and what `openapi-typescript` would produce from the contracts spec today. Prevents the "types.gen.ts hand-edit drift" class of bug where contract changes in one repo never propagate to the consumer repo's generated file.

**Topology:** designed for a dual-repo layout where a "contracts" repo owns the OpenAPI spec + codegen script and a separate "consumer" repo commits the generated file. The consumer repo installs this caller.

**Inputs:**

- `contracts_repo` (string, required) — GitHub slug of the contracts repo (`owner/repo`)
- `contracts_rev_source` (string, default `head`) — how to pin the contracts revision: `head` (no pin), `contracts-rev` (`.contracts-rev` file), `go-mod`, or `package-json`
- `contracts_rev_file` (string, default `.contracts-rev`) — pin file path when `contracts_rev_source=contracts-rev`
- `contracts_gen_cmd` (string, default `npm run gen-ts --`) — command run inside contracts repo; must accept a positional output-file argument
- `contracts_spec_path` (string, default `openapi/v2.yaml`) — spec path for display in error messages
- `generated_types_path` (string, default `src/api/types.gen.ts`) — repo-root-relative path to the committed generated file in the caller
- `node_version` (string, default `20`) — Node.js version for codegen

**Secrets:**

- `contracts_read_token` — PAT required for ANY private contracts repo (the built-in `GITHUB_TOKEN` is scoped to the caller repo only; it cannot read other private repos, even in the same org). Not needed for public contracts repos.

**On drift:** fails the check and posts a sticky PR comment with the first 50 lines of the diff and regen instructions. Removes the comment automatically when the PR is updated and drift is gone.

**Advisory soak:** install with `contracts_rev_source: head` first. Do NOT add to required-status-checks until after ~1 week of advisory runs. See the caller PR body for the gating plan.

**Known limitation:** without a `.contracts-rev` pin file, the gate evaluates drift against contracts HEAD at CI time. If contracts HEAD advances between CI runs, the gate may report different results for the same PR. The permanent fix is Path C: add `.contracts-rev` and switch to `contracts_rev_source: contracts-rev`.

**Caller template:** `~/.claude/templates/ci-workflows/callers/openapi-types-drift.yml`

### `dependabot-auto-merge.yml`

Auto-merges Dependabot PRs for patch (and optionally minor) version bumps once required checks pass.

**Inputs:**

- `merge_method` (string, default `squash`) — `merge` | `squash` | `rebase`
- `allow_minor` (bool, default `true`) — also merge minor bumps

**Secret:** `automerge_pat` — optional, but without it the arm runs on `GITHUB_TOKEN`, GitHub attributes the merge to github-actions[bot], and no push workflow (CI, deploys) runs for it; the arm step then emits a `::warning::`. Map it explicitly in the caller (`secrets: inherit` passes nothing across accounts), and trigger the caller on `pull_request_target`, so a Dependabot run reads the Actions secrets (this reusable never checks out or runs PR code). Never copy the PAT into the **Dependabot** secret store: every Dependabot-triggered job that references it would hold it while running the bumped code.

**A GitHub App instead of the PAT (optional):** `app_client_id` (input, not a secret) and `app_private_key` (secret). With both set, the job mints a one-hour token of that App, limited to the caller repository and to Contents and Pull requests write, and arms with it instead of `automerge_pat`; the revoke uses it as its fallback. GitHub attributes the merge to the App's bot, and an App's merge still fires push workflows, so no user's token needs to reach the job. The App must be installed on the caller repository with those two permissions. One setting without the other fails the arm job, which then arms nothing rather than arming with another token; a mint that fails does the same. Map the key from the Actions store, like the PAT, never from the Dependabot store. Pinned by `selftest/test_dependabot_app_token.py`.

### `claude-author-automerge.yml` quiet timer

The default wait stays on the runner. An external timer can opt in by updating the caller repository variable `AUTOMERGE_RECHECK_HEARTBEAT` with its Unix timestamp. Only set this variable at repository scope after the timer is installed. The caller must use the standard file name and match the copy on main. A heartbeat at most 15 minutes old lets the workflow defer an unarmed, open, same-repository PR while review is pending. Missing or stale heartbeats and existing arms keep the inline wait. Keep `findings_quiet_minutes` enabled.

Before releasing the runner, the workflow confirms the temporary `automerge:blocked-recheck` label so merge helpers keep waiting. A failed or unconfirmed label write keeps the inline wait. The next terminal decision reconciles the hold. A deferred run reports `clear=0` and a successful **Quiet gate deferred for recheck** step. Its timer must re-run only the latest matching attempt on the same live head. Each new attempt repeats all checks, including the findings detector once reviews are quiet. The timer has no authority to clear a gate. If the timer stops after a deferral, manually re-run that pending workflow after the heartbeat expires.

### `coverage-floor.yml`

Measures test coverage on pull requests and pushes, and fails a pull request whose coverage falls below the floor recorded in the caller's `.coverage-floor` file. On a push to `main` while no floor exists, it opens a PR that seeds one. The required check is `<caller job> / Measure coverage and enforce floor`.

**Jobs.** A pull request's code runs only in a job whose token can only read and that names no secret. The jobs that write check out and run none of it. Every step can read the runner's memory, which holds each secret its job names plus the job's token, so this split is what keeps a pull request away from the write token and the PATs.

- `measure` (**Run tests and measure coverage**) checks out the pull request, installs its dependencies and runs its tests, with `contents: read` and no secrets. It hands its numbers to `enforce` as job outputs.
- `measure-git-deps` (**Run tests and measure coverage with the git-deps credential**) runs the same steps, plus one that writes a scoped git credential for cross-org clones. It takes `measure`'s place on a push to the default branch and on every run with `use_pat_for_git_deps: true`, for Python (and `auto`) repos that do not pass `pre_measured_coverage_artifact`. Exactly one of the two runs; the other shows as skipped.
- `enforce` (**Measure coverage and enforce floor**, the required check) checks out nothing. It admits each handed-over value only when it has the shape it should (a number, a commit SHA, `seed` or `enforce`), compares the measurement with the floor, fails when the tests failed, and posts the sticky PR comment, with `contents: read` and `pull-requests: write`. It runs on every run (`if: always()`) and fails unless exactly one measuring job succeeded, so a failed, cancelled or skipped measurement can never pass as a skipped required check.
- `seed` (**Open the seed PR**) runs on a push to `main` while no floor exists. It checks out the commit of `main` that was measured, writes the floor file and opens the seed PR with `AUTOMERGE_PAT`, running only git, jq and gh.
- `alert` (**Alert when main is below the floor**) opens an issue when `main` measures below its floor, only with `alert_on_main_below_floor: true`.

**Re-running.** A coverage drop, or a failing test under the default test runner, fails `enforce` while the measuring job succeeds, because that job only records the test run. "Re-run failed jobs" therefore runs `enforce` again on the measurement it already has (GitHub keeps the outputs of the jobs it does not re-run), so to run the tests again use "Re-run all jobs". A measuring job that failed outright, on an install error say, is re-run either way.

**Caller (unchanged by the split):** grant `contents: write` and `pull-requests: write` on the calling job, plus `issues: write` with `alert_on_main_below_floor`. The caller's grant is only the ceiling; each job above asks for less. Map secrets explicitly, because `secrets: inherit` passes nothing to a reusable owned by another account: `AUTOMERGE_PAT`, so the seed PR's own checks start (a PR opened with `GITHUB_TOKEN` triggers no workflows), and `GIT_DEPS_PAT` only with the opt-in below. Each pull request shows both measuring checks, one of them skipped.

**`use_pat_for_git_deps` is a narrow opt-in.** Set it only when `uv sync` must clone a private or cross-org git dependency that the `extras` input cannot leave out. It moves every run, pull requests included, into `measure-git-deps`, whose runner holds the forwarded `GIT_DEPS_PAT` and `AUTOMERGE_PAT` while the pull request's build hooks, lockfile and tests run, so that code can read both. If you opt in, forward a read-only `GIT_DEPS_PAT` scoped to the dependency; the credential step uses `AUTOMERGE_PAT` only when `GIT_DEPS_PAT` is missing. Once the floor is seeded, nothing else uses `AUTOMERGE_PAT`, so an opted-in caller that forwards `GIT_DEPS_PAT` can stop forwarding it.

**`pre_measured_coverage_artifact`** names an artifact that an earlier job of the caller uploaded. `measure` downloads it into `$RUNNER_TEMP`, outside the checkout, and reads only `coverage-percent.txt` from it, as data.

Pinned by `selftest/test_coverage_floor_split.py` (the split, the routing between the two measuring jobs, the checks on handed-over values, and a verdict that cannot skip), `selftest/test_coverage_floor_script_inputs.py` (no `${{ inputs.* }}` or `${{ needs.* }}` pasted into a writing job's script, and the artifact unpacked outside the checkout), `selftest/test_coverage_floor_checkout_ref.py` (a pull request's run checks out the commit of its event, even after the branch is deleted or has moved on), `selftest/test_coverage_floor_main_alert.py`, and the coverage-floor tests in `selftest/test_workflow_guards.py`.

**Caller template:** `~/.claude/templates/ci-workflows/callers/coverage-floor.yml`

## Per-project caller stubs

See [`callers/pr-review.yml`](https://github.com/topcoder1/ci-workflows/blob/main/callers/pr-review.yml) and [`callers/dependabot-auto-merge.yml`](https://github.com/topcoder1/ci-workflows/blob/main/callers/dependabot-auto-merge.yml) in the templates dir at `~/.claude/templates/ci-workflows/`.

## Bootstrap a target repo

```bash
~/.claude/templates/ci-workflows/scripts/install-pr-review.sh whois-api-llc/example-repo
```

The script reads `ANTHROPIC_API_KEY` from env, falling back to 1Password (`op://Private/ANTHROPIC_PR_REVIEW_KEY/credential`).

It installs both `pr-review.yml` and `dependabot-auto-merge.yml` callers, sets workflow perms to write, enables auto-merge on the repo, and creates a branch ruleset.

## Bootstrap a `dependabot.yml` across the fleet

The auto-merge workflow only fires on Dependabot PRs — and Dependabot only opens PRs when a `.github/dependabot.yml` exists in the target repo. Use this script to add a baseline config (ecosystems auto-detected) to repos that don't have one yet:

```bash
# Dry-run (default): print what would be added per repo
~/.claude/templates/ci-workflows/scripts/bootstrap-dependabot-config.sh \
  topcoder1/foo whois-api-llc/bar

# Apply: open a PR per repo with auto-merge armed
~/.claude/templates/ci-workflows/scripts/bootstrap-dependabot-config.sh --apply \
  --from-list repos.txt
```

Detection (any matching marker file → ecosystem enabled): `package.json` → npm; `pyproject.toml` / `requirements*.txt` / `setup.py` / `Pipfile` → pip; `go.mod` → gomod; `Cargo.toml` → cargo; `Gemfile` → bundler; `composer.json` → composer; `Dockerfile*` → docker; any `.github/workflows/*.yml` → github-actions. Cadence is weekly; minor + patch updates are grouped per ecosystem; PR cap is 5 per ecosystem.

## Rotate the API key fleet-wide

```bash
~/.claude/templates/ci-workflows/scripts/rotate-anthropic-key.sh --apply
```

## Classifier dependencies are vendored

`.github/scripts/classify.mjs` and `codex-gate.mjs` need `yaml` and `minimatch`.
Rather than installing them at run time, both import
`.github/scripts/classifier-deps.mjs` — a committed, version-pinned esbuild
bundle that every consumer fetches alongside the script itself.

The pins live in `scripts/classifier-deps/package.json`, with
`package-lock.json` beside it pinning the transitives too — `minimatch` pulls in
`brace-expansion` and `balanced-match`, and both end up in the bundle, so
without a lockfile a compatible transitive release would make `--check` report
a stale bundle with no pin change of ours. To change a version:

```bash
$EDITOR scripts/classifier-deps/package.json
(cd scripts/classifier-deps && npm install --package-lock-only)
scripts/build-classifier-deps.sh          # regenerate
scripts/build-classifier-deps.sh --check  # verify the committed copy is current
```

Commit the manifest, the lockfile and the regenerated bundle together.

`selftest/test_classifier_deps_vendored.sh` runs `--check` in CI, so a bumped pin
with a stale bundle fails there. Nothing else needs regenerating — editing
`classify.mjs` does **not** require rebuilding the bundle.

Why it is vendored rather than installed: the classifier used to run
`npm install --no-save yaml@2 minimatch@10` inside the **caller's** checkout,
where a root `package.json` made npm install that repo's entire dependency tree
on every PR — ~1000 packages instead of 4 in one fleet repo, with a measured 7m03s
worst case that blew the auto-merge gate's poll budget and wedged the PR. The
classifier is a fail-closed gate in every caller repo, so npm in its critical
path was a fleet-wide wedge vector; it now depends only on the GitHub API, which
it already required. The pins are exact, so for a caller at `@main`
`pr-classify.yml` and `claude-author-automerge.yml` match with identical bytes
instead of independently resolved floating majors.

## Caveats

- **Target repo workflow permissions:** must be "Read and write" (Settings → Actions → General). `install-pr-review.sh` auto-flips this; if you wire callers manually, flip it yourself.
- **`gh pr merge --auto` only waits if there are required status checks.** Without a ruleset, it merges immediately. `install-pr-review.sh` creates a ruleset by default (`--no-ruleset` to skip).
- **The approval and hold labels count only when a person sets them.** Any account that can write labels can set one, the unattended builder's GitHub App included, so `claude-author-automerge.yml` and `safe-paths-automerge.yml` read the PR's timeline when they decide, and read it again right before they arm (a label that a workflow token changes in between starts no new run): `claude-author-automerge.yml` reads the hold, and the bypass label when the arm rests on it, after its quiet wait; `safe-paths-automerge.yml` reads the bypass label after its caller-policy check and again in its arm step. Those reads are slow (every page of the timeline, the push time, retries), so each workflow then reads the PR once more, after its last slow read and with no other call before the arm call: the labels and the timeline's newest events, and in `claude-author-automerge.yml` the base branch and the description too. A hold or approval label added or removed since the slow read, a person turning auto-merge off (claude-author), a force push of the head branch when the arm rests on the approval, or a new base or description does not arm, and disarms; so does that read failing, or `safe-paths-automerge.yml`'s arm step failing or timing out. That last read takes only the timeline's newest pages, at most 3, from the last page that held an entry when the step read it all, and it fails closed when an entry it had read moves or is deleted. Every read goes from page to page by GitHub's Link header and ends only on a page that names no next page: a page of fewer than 100 entries can have pages after it, since GitHub can leave out, after paging, entries the token cannot see. The timeline places a commit by the date its maker set, so an event added while the step reads can sort before a commit dated later, onto a page the last read does not read again; so each step reads the API's clock right before it reads the whole timeline, and a timeline holding a commit dated at or after that moment, or with a date that is not a UTC time, does not arm, and disarms. Such a PR arms only once the API's clock passes that date, or by hand. One gap remains: an entry deleted from a page the step has already read moves the next page's first entry onto that page, so neither read sees that entry. Reading the pages from last to first, then page 1 again, would close it; a candidate for later. A change that lands during that last read's own round trip to the arm call is not seen either. Removing the bypass label after the arm disarms nothing, since the caller templates start no run on `unlabeled`: to withdraw an approval from an armed PR, turn auto-merge off as well (`gh pr merge --disable-auto`). The risk bypass label (`risk_bypass_label`, default `auto-merge-approved`) releases the risk tier only when the newest event that added or removed it is an add by an account of type User. A removed hold label (`hold_label`, default `manual-merge`; claude-author only) lifts the hold only when the newest such event is a person's removal. In the timeline, label names match in any case, as GitHub's do, and so does the hold label on the PR. The bypass label on the PR must carry its exact name, the safe side for a release: `Auto-Merge-Approved` releases nothing. When the label's own add or removal started the run, the newest change the timeline shows must be that event, by the same type of account; a timeline that does not show it yet counts as not set by a person, so a person who adds the hold label and removes it again before the run their add started reads the timeline stays held until the next run. A run started any other way (a push, the PR opened or marked ready) has no such event to check the timeline against, so a timeline that does not show a bot's newest change yet can still let a person's earlier add release the bypass, or a person's earlier removal lift the hold, in that run. Events in the same second are ordered by event id; a same-second tie without ids goes by the timeline's order only when every event in it is a person's, and otherwise counts as not set by a person. A label set or removed by a GitHub App, by `github-actions[bot]` or by an actor GitHub does not name counts as not set by a person: the bypass releases nothing, and the hold stays, with `automerge:hold-removed-by-bot` on the PR. To lift that hold, add the label and remove it again yourself. A timeline that cannot be read (3 failed attempts, a reply that is not a list of events, an entry that names no event, a label's add or removal that names no label or carries no server time in GitHub's `YYYY-MM-DDTHH:MM:SSZ` form, where an empty name counts as none; a page after the first with no Link header, a Link header that does not parse or whose next page is not the page after; more than 30 pages, or a last read whose third page still has a next page) releases no bypass either, but it does not hold the PR that way: the hold step, or the arm step's re-read, fails, the run goes red, and the error revoke disarms the PR. Re-run it when the API recovers. A session acting with your own token counts as you.
- **An approval covers only the head it saw.** The bypass label counts only when the person's add is newer than the push of the PR's current head, as GitHub's "dismiss stale approvals" treats a review: after a push, a person removes the label and adds it again. Only server times count: the push time comes from the head branch's activity log, and every force push, restore or deletion of the head branch the timeline records counts too (`head_ref_force_pushed`, `head_ref_restored`, `head_ref_deleted`). A commit's own date is whatever its maker set, so it counts for nothing here: a commit dated in the future cannot make an approval stale. It stops the arm instead: an arm step does not arm while the timeline holds a commit dated at or after the API's clock (see the label bullet above). A push time the log cannot give (an older push than it keeps, a head branch in a repository the workflow's token cannot read, or a time that is not in GitHub's `YYYY-MM-DDTHH:MM:SSZ` form) counts as a push after the approval. This changes behaviour: before, an approval stayed valid across later pushes. The hold label is not bound this way: a person's removal stays valid across pushes.
- **`safe-paths-automerge.yml` reads the timeline and the API's clock once per decision.** `claude-author-automerge.yml` retries its slow reads; safe-paths makes one attempt at each of these two, and retries only its read of the push time. A transient API error there fails closed: a person's valid approval releases nothing in that run, nothing is armed, and an arm already standing is revoked (a failed re-read of the bypass label sets `hold=1`, which runs the revoke step). Its callers start no run on label events, so no later label change runs it again: re-run the workflow by hand once the API recovers. A candidate for later: retry safe-paths' slow reads as claude-author does, keeping its last read without retries.
- **Rolling out the person and head rules.** They apply to runs that start after the change reaches `@main`. A PR armed before then stays armed, and a run already in flight finishes on the old rules. Re-running an old run's failed jobs, or one job, keeps its first attempt's reusable-workflow SHA, so it applies the old rules again; "Re-run all jobs" resolves `@main` afresh ([GitHub's reusable-workflow reference](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations)). A push, or a label you add yourself, also starts a run on the new rules. To find open armed PRs whose approval the new rules would not accept, in one repo:

  ```bash
  R=owner/repo
  # The workflows' own judgement of a label's history, copied from them
  # unchanged (a selftest compares the copies).
  newest_label_touch='
    if length == 0 or any(.[]; type != "array") or any(.[][]; type != "object")
    then error("the timeline reply is not a list of pages of event objects")
    else add end
    | . as $events
    | ($label | ascii_downcase) as $want
    | "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$" as $utc
    | (if ($ENV.TRIGGER_ACTION == "labeled" or $ENV.TRIGGER_ACTION == "unlabeled")
          and (($ENV.TRIGGER_LABEL // "") | ascii_downcase) == $want
       then {event: $ENV.TRIGGER_ACTION, type: ($ENV.TRIGGER_SENDER_TYPE // "")}
       else null end) as $trigger
    | [ .[] | select((.event == "labeled" or .event == "unlabeled")
          and ((.label.name | type) == "string")
          and (.label.name | ascii_downcase) == $want) ] as $touches
    | if ($touches | length) == 0 then (if $trigger == null then "none" else "not-person" end)
      elif any($touches[]; (.created_at | type) != "string" or (.created_at | test($utc) | not))
      then "not-person"
      else ($touches | map(.created_at) | max) as $t
        | [ $touches[] | select(.created_at == $t) ] as $tie
        | (if ($tie | length) == 1 then $tie[0]
           elif all($tie[]; (.id | type) == "number") then ($tie | max_by(.id))
           elif all($tie[]; .actor.type == "User") then $tie[-1]
           else null end) as $last
        | if $last == null or $last.event != $ev or $last.actor.type != "User"
            or ($trigger != null
                and ($last.event != $trigger.event or $last.actor.type != $trigger.type))
          then "not-person"
          elif $pushed_at == null then "person"
          else ([ $pushed_at ]
                + [ $events[] | select(.event == "head_ref_force_pushed"
                      or .event == "head_ref_restored" or .event == "head_ref_deleted")
                    | .created_at ]) as $heads
            | if any($heads[]; type != "string" or (test($utc) | not)) then "stale"
              elif ($last.created_at | fromdateiso8601) > ($heads | map(fromdateiso8601) | max)
              then "person" else "stale" end
          end
      end'
  # The workflows' own check of each timeline entry, its lines copied from
  # their page reads (a selftest compares them): a timeline they refuse to
  # read gets no verdict here either.
  timeline_entries='
    add as $body
    | if ($body | type) == "array" and all($body[]; type == "object"
          and (.event | type) == "string" and .event != ""
          and (if .event == "labeled" or .event == "unlabeled"
            then (.label.name | type) == "string" and .label.name != ""
              and (.created_at | type) == "string"
              and (.created_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
            else true end))
      then . else error("not a page of timeline events") end'
  (
    export L=auto-merge-approved EV=labeled
    unset TRIGGER_ACTION TRIGGER_LABEL TRIGGER_SENDER_TYPE
    prs=$(gh api "repos/$R/pulls?state=open&per_page=100" --paginate --jq '.[] | select(.auto_merge != null)
        | "\(.number):\(any(.labels[]; (.name | ascii_downcase) == (env.L | ascii_downcase)))"') \
      || { echo "could not list the repo's open PRs: no verdicts" >&2; exit 1; }
    rc=0
    while IFS= read -r pr; do
      [ -n "$pr" ] || continue
      n=${pr%%:*}
      if ! events=$(gh api "repos/$R/issues/$n/timeline?per_page=100" --paginate < /dev/null); then
        echo "#$n UNREAD: its timeline could not be read in full, so no verdict; run the loop again" >&2
        rc=1
      elif ! printf '%s\n' "$events" | jq -s "$timeline_entries" > /dev/null \
        || ! who=$(printf '%s\n' "$events" | jq -rs --arg label "$L" --arg ev "$EV" \
          --argjson pushed_at null "$newest_label_touch"); then
        echo "#$n UNREAD: its timeline holds an entry the workflows refuse to read, so no verdict; judge that PR by hand" >&2
        rc=1
      elif [ "$who" = person ]; then
        echo "#$n accepted: the label's newest touch is a person's $EV event, at $(printf '%s\n' "$events" | jq -rs 'add
          | map(select(.event == env.EV and ((.label.name // "") | ascii_downcase) == (env.L | ascii_downcase))
            | .created_at) | max')"
      elif [ "$who" != none ]; then
        echo "#$n FLAGGED: the label's newest touch is not a person's $EV event"
      elif [ "${pr#*:}" = true ]; then
        echo "#$n FLAGGED: the label is on the PR, but its timeline shows no touch of it"
      fi
    done <<<"$prs"
    exit "$rc"
  )
  ```

  It reads every open PR, page by page, so no count caps the list, and a list that cannot be read in full gives no verdicts. It checks every armed PR, whatever labels it carries now, so an arm placed on a bot's approval whose label was removed later still shows. Each timeline that ever carried the label is judged by the workflows' own jq, `newest_label_touch`, copied here unchanged: of the label's adds and removals the newest decides, ordered by time, then by event id, then, for a same-second tie among persons only, by position. Only a person's add is `accepted`. Anything else is `FLAGGED`: an add by a bot or an app, a removal, an add with no actor, a same-second tie with a bot that event ids cannot order, or a label on the PR with no add or removal of it on the timeline. A PR whose timeline could not be read in full gets no verdict, only an `UNREAD` line, and the loop exits 1: a partial read can miss a bot's later re-add, so run it again. A PR whose timeline holds an entry the workflows refuse to read gets an `UNREAD` line too, and the loop exits 1: an entry with no event name, or a label add or removal with no label name or with a time not in the `YYYY-MM-DDTHH:MM:SSZ` form, found first by the workflows' own check, `timeline_entries`, its lines copied from their page reads. The workflows fail closed on such a timeline, while a judgement that skipped the entry would read a person's add followed by an unnamed removal, perhaps a bot's, as accepted; judge that PR by hand. Disarm each flagged PR with `gh pr merge -R "$R" <number> --disable-auto`; your disable is a person's, so it holds the PR until a person enables auto-merge again. An accepted add older than the PR's last push is stale under the new rules: disarm that PR too. With `L=manual-merge EV=unlabeled`, the same loop finds armed PRs whose hold a bot lifted, or that are armed while held.

- **A renamed, deleted or recreated label can change the label history the timeline reports.** History matches in any case, so a rename that only changes case keeps the label's history; the bypass label on the PR must still carry its exact name, so after such a rename it releases nothing until the name is restored. A rename to another name, or a label deleted and recreated, stays a residual risk: GitHub lets an app rename or delete a label with the same `issues: write` or `pull_requests: write` that applies one, so the builder's App can, though it changes the label on every issue and PR in the repo. A repository transfer needs admin rights. Pull requests cannot be transferred.
- **PRs that add or change the calling workflow are reviewed with the job token.** claude-code-action's App-token exchange refuses any run whose calling workflow (`pr-review.yml`) differs from the default branch's copy ("workflow validation"), and the action then exits 0 without reviewing. So `claude-review.yml` first compares the caller with the default branch's copy. When they differ (an install PR or a caller edit), or the comparison fails, it passes the action `github_token: ${{ github.token }}`, which skips the exchange: the PR gets a real review, with inline comments from `github-actions[bot]` instead of `claude[bot]`. If the action still ends without reviewing (no `conclusion` output), the job fails and posts one sticky "Not reviewed" comment, so a required `review / Claude Review` cannot pass unreviewed. Re-run it; if it fails the same way again, read the whole diff yourself before merging with admin bypass.
- **This repo is public** — required for cross-account reusable-workflow calls (e.g. `topcoder1/ci-workflows` → `whois-api-llc/*`). The workflows contain no secrets.
