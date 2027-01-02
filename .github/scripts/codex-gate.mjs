// Codex cost gate. Decides whether the reusable codex-review.yml workflow
// should actually invoke `codex review`, or skip to save API spend.
//
// Inputs (from env):
//   CHANGED_FILES_FILE path to a file listing the PR's paths, one per line.
//                      codex-review.yml passes the list this way: Linux will
//                      not start a process with a single environment string
//                      over 128 KiB, and a large PR's list exceeds that.
//                      Each path is taken exactly as given: empty lines are
//                      skipped, and a path that starts or ends with
//                      whitespace stops the gate (exit 1, fail closed).
//   CHANGED_FILES      newline-separated list of files in the PR diff; read
//                      only when CHANGED_FILES_FILE is unset or empty
//                      (workflow YAML from before the file handoff still
//                      passes this)
//   DIFF_LINES         total +/- lines in the PR diff
//   SIZE_THRESHOLD     skip if lines < threshold (default 30)
//   GITHUB_OUTPUT      (optional) — write KEY=VALUE here for downstream steps
//   GITHUB_STEP_SUMMARY (optional) — append markdown summary
//
// With a review gate mode (review-gate.yml), codex-review.yml also passes:
//   RISK_PATHS_FILE    the base branch's .github/risk-paths.yml (review-gate-lane.mjs
//                      config wrote it), read with the review gate's own reader
//                      (review-gate-core.mjs, rulesKind): always_review comes
//                      from it, never from the checkout, and a file the gate
//                      calls broken, or none, runs Codex.
//   CODEX_COMMENTS_FILE the PR's comments as `gh api --paginate --slurp` lists
//                      them. A Codex review comment there with a blocking
//                      finding, counted as the gate counts one, runs Codex, so
//                      the gate has a review of this head to re-check it
//                      against; a listing the gate would refuse (no pages, a
//                      page that is no list, a comment of a shape it doesn't
//                      read) runs Codex, and so does one that doesn't read.
//   With either set, it also writes skip_kind: cost_gate_small or
//   cost_gate_docs_tests for a skip, empty when Codex runs. It then needs
//   review-gate-core.mjs beside it; without it, it runs Codex.
//
// Reads: .github/risk-paths.yml (caller's checkout) for `always_review:`,
// unless RISK_PATHS_FILE is set
//
// Decision priority (highest wins):
//   0. ANY changed path starts or ends with whitespace → exit 1, no decision
//   1. ANY changed file matches always_review → RUN (bypass all escapes)
//   2. a review gate input can't be read      → RUN
//   3. an earlier Codex review on this PR holds a blocking finding → RUN
//   4. lines < SIZE_THRESHOLD                 → SKIP "small diff"
//   5. ALL changed files are docs/tests       → SKIP "docs/tests only"
//   6. otherwise                              → RUN

import { readFileSync, existsSync, appendFileSync } from 'node:fs';

// Vendored, version-pinned deps fetched alongside this script — see
// .github/scripts/classify.mjs and scripts/build-classifier-deps.sh for why the
// run-time `npm install` was removed. The node_modules fallback is the same
// rollout shim classify.mjs carries; a corrupt bundle still throws.
let parse, parseDocument, minimatch;
try {
  ({ parse, parseDocument, minimatch } = await import('./classifier-deps.mjs'));
} catch (e) {
  if (e?.code !== 'ERR_MODULE_NOT_FOUND') throw e;
  process.stderr.write(
    'codex-gate.mjs: classifier-deps.mjs not found beside this script — falling back to ' +
      'node_modules. The workflow running this should fetch it alongside the gate scripts.\n'
  );
  ({ parse, parseDocument } = await import('yaml'));
  ({ minimatch } = await import('minimatch'));
}

// Each path is judged exactly as named; only EMPTY lines are dropped. A path
// that starts or ends with whitespace stops the gate instead of being trimmed:
// trimmed, a file named ` ` in docs/customer/ read as `docs/customer/`, missed
// an always_review entry `docs/customer/*`, and the diff skipped as docs-only.
// Anything else that trims names would misread such a name the same way, so
// the gate does not decide at all (fail closed): the job fails at this step,
// as it does at the diff step past the listing cap. The same rule as
// classify.mjs, which says more. Pinned by
// selftest/test_codex_gate_padded_paths.sh.
const files = (
  process.env.CHANGED_FILES_FILE
    ? readFileSync(process.env.CHANGED_FILES_FILE, 'utf8')
    : process.env.CHANGED_FILES || ''
)
  .split('\n')
  .filter((s) => s !== '');
for (const f of files) {
  if (f !== f.trim()) {
    // JSON-quoted, with every whitespace character but the plain space as a
    // \u escape: JSON.stringify prints a no-break space, U+2028 or a BOM as
    // itself, which reads as a space or as nothing in a log.
    const shown = JSON.stringify(f).replace(/(?! )\s/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`);
    console.log(
      `::error::codex-gate.mjs: changed path ${shown} starts or ends with whitespace, which anything ` +
        `that trims names would read as another path, so the gate does not decide whether Codex runs ` +
        `(fail closed). Give the file a name without that whitespace, or review manually; a PR that ` +
        `renames or deletes such a file stops too.`
    );
    process.exit(1);
  }
}
const lines = parseInt(process.env.DIFF_LINES || '0', 10);
const threshold = parseInt(process.env.SIZE_THRESHOLD || '30', 10);

// The review gate's inputs. Each one that can't be read runs Codex: a skip the
// gate can't account for would hold the pull request.
const rulesFile = process.env.RISK_PATHS_FILE || '';
const commentsFile = process.env.CODEX_COMMENTS_FILE || '';
const gateOn = rulesFile !== '' || commentsFile !== '';
let gate = null;
let problem = null;
if (gateOn) {
  try {
    gate = await import('./review-gate-core.mjs');
  } catch (e) {
    process.stderr.write(`codex-gate.mjs: the review gate's scripts did not load: ${e.message}\n`);
    problem = "the review gate's scripts are missing beside codex-gate.mjs — running Codex";
  }
}

let alwaysReview = [];
if (rulesFile) {
  // As review-gate.mjs reads it: a file it calls broken holds no always_review
  // this gate could trust.
  let text = null;
  try {
    text = readFileSync(rulesFile, 'utf8');
  } catch {
    problem ??= "the base branch's .github/risk-paths.yml could not be read — running Codex";
  }
  const rules = text !== null && gate ? gate.rulesKind(text, parseDocument) : null;
  if (rules?.kind === 'broken') problem ??= "the base branch's .github/risk-paths.yml does not parse — running Codex";
  else if (Array.isArray(rules?.data?.always_review)) alwaysReview = rules.data.always_review;
} else if (existsSync('.github/risk-paths.yml')) {
  try {
    // logLevel 'error': yaml would print its warnings, which quote the PR's
    // file, and the runner obeys a workflow command in a log line. Errors
    // still throw ('silent' would drop them).
    const rules = parse(readFileSync('.github/risk-paths.yml', 'utf8'), { logLevel: 'error' }) || {};
    if (Array.isArray(rules.always_review)) alwaysReview = rules.always_review;
  } catch {
    // Tolerate parse errors — gate stays permissive (no always_review match).
  }
}

// Blocking findings in the PR's Codex review comments, read as review-gate.mjs
// reads them: comments by github-actions[bot] whose first line is the header,
// every page of the listing. A listing the gate would refuse fails (pages,
// listed and commentsOf in review-gate.mjs): zero pages, since gh opens a page
// before each answer it writes, an empty list's too; a page that is no list;
// or a comment of a shape the gate doesn't read (review-gate-core.mjs,
// isComment and isIssueComment).
let earlier = 0;
if (commentsFile && gate) {
  try {
    const listing = JSON.parse(readFileSync(commentsFile, 'utf8'));
    if (!Array.isArray(listing) || listing.length === 0) throw new Error('no pages');
    if (!listing.every(Array.isArray)) throw new Error('not a list of pages');
    const comments = listing.flat();
    if (!comments.every((c) => gate.isComment(c) && gate.isIssueComment(c))) {
      throw new Error('a comment of a shape the review gate does not read');
    }
    for (const c of comments) {
      const body = String(c?.body ?? '').replace(/\r\n?/g, '\n');
      const first = body.trimStart().split('\n', 1)[0].trimEnd();
      if (c?.user?.login !== 'github-actions[bot]' || first !== '### Codex review') continue;
      earlier += gate.codexBlocking(gate.parseCodexItems(body));
    }
  } catch (e) {
    process.stderr.write(`codex-gate.mjs: the PR's comments did not read: ${e.message}\n`);
    problem ??= "the PR's earlier Codex reviews could not be read — running Codex";
  }
}

const matchOpts = { dot: true };
const matched = (globs) => (f) => globs.some((p) => minimatch(f, p, matchOpts));
// always_review also takes the spellings a disk can read as an entry's: another
// letter case, and any path holding a character outside ASCII, which classify.mjs
// calls blocked (it says why). Both only ever add a Codex run.
// review-gate.mjs's alwaysReviewHits matches the same way.
const NON_ASCII = /[^\x00-\x7f]/;
const alwaysHits = files.filter((f) =>
  alwaysReview.some((p) => NON_ASCII.test(f) || minimatch(f, p, { ...matchOpts, nocase: true }))
);

// Docs/tests heuristic — files where Codex's three-axis prompt rarely earns
// its cost. Conservative: only patterns that almost never carry runtime risk.
const docTestGlobs = [
  '**/*.md',
  '**/*.mdx',
  'docs/**',
  '**/docs/**',
  'tests/**',
  '**/tests/**',
  '**/__tests__/**',
  '**/*.test.*',
  '**/*.spec.*',
  '**/*_test.go',
  '**/test_*.py',
  '**/*_test.py',
  'LICENSE',
  '**/LICENSE',
  'CHANGELOG*',
  '**/CHANGELOG*',
  '.github/ISSUE_TEMPLATE/**',
  '.github/PULL_REQUEST_TEMPLATE*'
];
const allDocsOrTests = files.length > 0 && files.every(matched(docTestGlobs));

let shouldRun = true;
let reason;
// The lane result's skip_reason for a skip (review-gate-lane.mjs result).
let skipKind = '';
if (alwaysHits.length > 0) {
  reason = `always_review match (${alwaysHits.slice(0, 3).join(', ')}${alwaysHits.length > 3 ? ', …' : ''}) — running Codex`;
} else if (problem) {
  reason = problem;
} else if (earlier > 0) {
  reason = 'earlier finding on this PR — running Codex';
} else if (lines < threshold) {
  shouldRun = false;
  skipKind = 'cost_gate_small';
  reason = `small diff (${lines} lines < ${threshold}) — skipping Codex`;
} else if (allDocsOrTests) {
  shouldRun = false;
  skipKind = 'cost_gate_docs_tests';
  reason = `all ${files.length} changed file(s) are docs/tests — skipping Codex`;
} else {
  reason = `${lines} lines across ${files.length} file(s), mixed content — running Codex`;
}

const out = `should_run=${shouldRun}\nskip_reason=${reason}\n${gateOn ? `skip_kind=${skipKind}\n` : ''}`;
if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, out);
if (process.env.GITHUB_STEP_SUMMARY) {
  appendFileSync(
    process.env.GITHUB_STEP_SUMMARY,
    `### Codex cost gate\n\n- Decision: \`${shouldRun ? 'RUN' : 'SKIP'}\`\n- Reason: ${reason}\n- Files: ${files.length}\n- Lines changed: ${lines}\n`
  );
}
// The reason can name changed paths, and the runner obeys a legacy `##[name]`
// command anywhere in a log line, so that prefix is broken.
console.log(`Gate: should_run=${shouldRun}; ${reason.replace(/##\[/g, '#?[')}`);
