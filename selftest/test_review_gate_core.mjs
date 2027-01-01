// The review gate's decisions (.github/scripts/review-gate-core.mjs), pinned with
// synthetic fixtures only: ci-workflows is public, so no real review text appears here.
// Run through selftest/test_review_gate_node.py, so the required "Tests (Python)" check
// runs this file.

import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import test from 'node:test';
import {
  LEDGER_MARKER,
  REVIEWS_MARKER,
  applyRecheck,
  claudePrio,
  codexBlocking,
  codexFindings,
  codexReported,
  cutDetail,
  decide,
  escapeSummary,
  isDue,
  mergeLedgers,
  parseCodexItems,
  readLedger,
  readReviews,
  reopenDropped,
  rulesKind,
  writeLedger,
  writeReviews,
} from '../.github/scripts/review-gate-core.mjs';
import { parseDocument } from '../.github/scripts/classifier-deps.mjs';

const A = 'a'.repeat(40); // an earlier head
const B = 'b'.repeat(40); // the head being judged
const C = 'c'.repeat(40); // a later head

function finding(over = {}) {
  return {
    id: 'claude:101',
    lane: 'claude',
    prio: null,
    blocking: true,
    where: 'src/app.py:12',
    text: 'The retry loop never stops on a 4xx reply.',
    detail: '',
    first_head: A,
    state: 'open',
    rechecks: 0,
    last_rechecked_head: null,
    split: false,
    disputed: false,
    closed_head: null,
    evidence: null,
    ...over,
  };
}

function codexFinding(over = {}) {
  return finding({
    id: 'codex:902.1:0',
    lane: 'codex',
    prio: 1,
    where: 'src/app.py:40-42',
    text: 'Stop retrying on a 4xx reply — src/app.py:40-42',
    ...over,
  });
}

function ledger(findings = [], over = {}) {
  return { v: 1, pr: 7, updated_at: '2026-12-05T20:00:00Z', findings, ...over };
}

function laneResult(lane, over) {
  return {
    schema: 1,
    lane,
    repo: 'example/app',
    pr: 7,
    head_sha: B,
    run_id: lane === 'claude' ? 901 : 902,
    run_attempt: 1,
    outcome: 'reviewed',
    skip_reason: null,
    model: lane === 'claude' ? 'claude-sonnet-4-6' : 'gpt-5.6-sol',
    ...over,
  };
}

function claudeReviewed(claimed = 0, found = [], head = B) {
  const result = laneResult('claude', { claimed_count: claimed, head_sha: head });
  return { state: 'done', runId: 901, runAttempt: 1, result, found };
}

function codexReviewed(verdict = 'No regressions found.\nVERDICT: CLEAN', runId = 902, runAttempt = 1) {
  return {
    state: 'done',
    runId,
    runAttempt,
    result: laneResult('codex', { verdict_text: verdict, run_id: runId, run_attempt: runAttempt }),
  };
}

// A Codex answer with one P1 finding and the trailer codex-verdict.mjs reads.
const P1_VERDICT = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\nVERDICT: REGRESSION';

// The findings of a `### Codex review` comment carrying run 902's marker for `head`, as
// review-gate.mjs reads them (postedFindings): its whole body is the review.
function markedComment(review, head = B) {
  const body = `### Codex review\n\n${review}\n\n<sub>Model: \`example-model\`</sub>\n<!-- review-gate run=902 attempt=1 head=${head} -->`;
  return codexFindings(parseCodexItems(body), 'codex:902.1', head, body);
}

// The next head, C: Claude done there, Codex still running, the ledger and comments as given.
function atC(over = {}) {
  return input({ headSha: C, lanes: { claude: claudeReviewed(0, [], C), codex: { state: 'running' } }, ...over });
}

function skipped(lane, reason) {
  return {
    state: 'done',
    runId: lane === 'claude' ? 901 : 902,
    runAttempt: 1,
    result: laneResult(lane, { outcome: 'skipped', skip_reason: reason }),
    found: [],
  };
}

function input(over = {}) {
  return {
    mode: 'enforce',
    draft: false,
    headSha: B,
    riskClass: 'standard',
    callerFilesChanged: [],
    workflowFilesChanged: [],
    depBotOnly: false,
    codexExpected: { expected: true, reason: 'class standard is reviewed by Codex' },
    alwaysReviewHit: [],
    posted: [],
    lanes: { claude: claudeReviewed(), codex: codexReviewed() },
    rechecks: {},
    ledger: ledger(),
    ...over,
  };
}

function recheck(lane, head, results) {
  return { schema: 1, pr: 7, lane, head_sha: head, results };
}

function run(status, evidence = '') {
  return { status, remedy_asked: 'return before the retry on a 4xx reply', evidence };
}

function verdict(out) {
  return { conclusion: out.conclusion, title: out.title };
}

const NO_DUE = { claude: [], codex: [] };

// ---------------------------------------------------------------- parseCodexItems

test('parseCodexItems reads an item on its bullet line and splits off where', () => {
  const text = [
    '### Codex review',
    '',
    'Review comment:',
    '',
    '- [P1] Stop retrying on a 4xx reply — /home/runner/work/example/example/src/app.py:40-42',
    '  The loop retries every status, so a rejected request goes out five times.',
  ].join('\n');
  assert.deepEqual(parseCodexItems(text), {
    items: [
      {
        prio: 1,
        title: 'Stop retrying on a 4xx reply',
        where: '/home/runner/work/example/example/src/app.py:40-42',
        raw: 'Stop retrying on a 4xx reply — /home/runner/work/example/example/src/app.py:40-42',
        detail: 'The loop retries every status, so a rejected request goes out five times.',
      },
    ],
    regression: [],
    verdict_regression: false,
    verdict_line: '',
  });
});

test('parseCodexItems reads `*` and `+` bullets, indented or not', () => {
  const text = ['* [P0] Free the lock on the error path — src/lock.py:9-9', '  + [P2] Count the skipped rows'].join(
    '\n'
  );
  assert.deepEqual(parseCodexItems(text).items, [
    {
      prio: 0,
      title: 'Free the lock on the error path',
      where: 'src/lock.py:9-9',
      raw: 'Free the lock on the error path — src/lock.py:9-9',
      detail: '',
    },
    { prio: 2, title: 'Count the skipped rows', where: '', raw: 'Count the skipped rows', detail: '' },
  ]);
});

test('parseCodexItems reads an item whose text is on the indented next line, past blank lines', () => {
  assert.deepEqual(parseCodexItems('- [P2]\n  Check the exit status of the copy').items, [
    { prio: 2, title: 'Check the exit status of the copy', where: '', raw: 'Check the exit status of the copy', detail: '' },
  ]);
  assert.deepEqual(parseCodexItems('  - [P1]\n\n\n    Validate the signature first').items, [
    { prio: 1, title: 'Validate the signature first', where: '', raw: 'Validate the signature first', detail: '' },
  ]);
});

test('parseCodexItems reads an item whose text is on the unindented next line', () => {
  assert.deepEqual(parseCodexItems('+ [P3]\nRename the helper to match its use').items, [
    { prio: 3, title: 'Rename the helper to match its use', where: '', raw: 'Rename the helper to match its use', detail: '' },
  ]);
});

test('parseCodexItems never takes another item, a numbered step or a heading as an item text', () => {
  const text = ['- [P1]', '- [P2] Second item', '- [P0]', '1. a numbered step', '- [P1]', '## A heading'].join('\n');
  assert.deepEqual(parseCodexItems(text).items, [
    { prio: 2, title: 'Second item', where: '', raw: 'Second item', detail: '' },
  ]);
});

test('parseCodexItems drops "None found"-style buckets and bare items', () => {
  const text = [
    '- [P0] None found',
    '- [P1] No issues found.',
    '- [P2] nothing to report',
    '- [P1] N/A',
    '- [P2] 0 findings',
    '- [P3] Zero issues remain!',
    '- [P1]',
  ].join('\n');
  assert.deepEqual(parseCodexItems(text), { items: [], regression: [], verdict_regression: false, verdict_line: '' });
  // The whole item must say there is nothing: this one is a finding.
  assert.deepEqual(parseCodexItems('- [P1] Nothing checks the exit status').items, [
    { prio: 1, title: 'Nothing checks the exit status', where: '', raw: 'Nothing checks the exit status', detail: '' },
  ]);
});

test('a lone [P3] item blocks nothing', () => {
  const parsed = parseCodexItems('- [P3] Rename the helper — src/util.py:3-3\n\nVERDICT: CLEAN');
  assert.deepEqual(parsed.items, [
    { prio: 3, title: 'Rename the helper', where: 'src/util.py:3-3', raw: 'Rename the helper — src/util.py:3-3', detail: '' },
  ]);
  assert.equal(parsed.verdict_regression, false);
  assert.equal(codexBlocking(parsed), 0);
});

test('a review the lane printed twice gives each item and regression finding once', () => {
  const once = [
    'The change adds an input check.',
    '',
    'Review comment:',
    '',
    '- [P2] Add a guard for the empty input — src/a.py:5-6',
    '  Nothing exercises the new branch.',
    'regression: src/a.py:5 - the empty input is not covered',
  ].join('\n');
  const parsed = parseCodexItems(`${once}\n${once}\n\nVERDICT: REGRESSION`);
  assert.deepEqual(parsed, {
    items: [
      {
        prio: 2,
        title: 'Add a guard for the empty input',
        where: 'src/a.py:5-6',
        raw: 'Add a guard for the empty input — src/a.py:5-6',
        detail: 'Nothing exercises the new branch.',
      },
    ],
    regression: ['regression: src/a.py:5 - the empty input is not covered'],
    verdict_regression: false,
    verdict_line: 'VERDICT: REGRESSION',
  });
  assert.equal(codexBlocking(parsed), 2);
});

// ---------------------------------------------------------------- an item's explanation

// Codex prints a finding as `- <title> — <place>`, then each line of its body two blanks in;
// the lane's prompt asks for `regression:` lines and a `VERDICT:` trailer around the items.

test("parseCodexItems keeps an item's explanation: the lines indented under its bullet, dedented, joined with LF", () => {
  const text = [
    'The change adds a retry.',
    '',
    'Full review comments:',
    '',
    '- [P1] Stop retrying on a 4xx reply — ./src/app.py:40-42',
    '  The loop retries every status, so a rejected request',
    '  goes out five times.',
    '  ',
    '  For example:',
    '',
    '      retry(fetch, times=5)',
    '',
    '- [P3] Rename the helper — ./src/util.py:3-3',
    '  It returns a list now.',
  ].join('\n');
  assert.deepEqual(parseCodexItems(text).items, [
    {
      prio: 1,
      title: 'Stop retrying on a 4xx reply',
      where: './src/app.py:40-42',
      raw: 'Stop retrying on a 4xx reply — ./src/app.py:40-42',
      detail: 'The loop retries every status, so a rejected request\ngoes out five times.\n\nFor example:\n\n    retry(fetch, times=5)',
    },
    {
      prio: 3,
      title: 'Rename the helper',
      where: './src/util.py:3-3',
      raw: 'Rename the helper — ./src/util.py:3-3',
      detail: 'It returns a list now.',
    },
  ]);
});

test("parseCodexItems reads an item's explanation in each form an item takes", () => {
  const read = (text) => parseCodexItems(text).items.map((item) => [item.raw, item.detail]);
  // past blank lines after the bullet
  assert.deepEqual(read('- [P2] Check the copy — a.sh:3\n\n\n  The copy can fail.'), [['Check the copy — a.sh:3', 'The copy can fail.']]);
  // under an indented bullet: a deeper line keeps what it has past the common indent
  assert.deepEqual(read('  * [P0] Free the lock — src/lock.py:9-9\n      It leaks on the error path:\n    every early return skips it.'), [
    ['Free the lock — src/lock.py:9-9', '  It leaks on the error path:\nevery early return skips it.'],
  ]);
  // a tab in
  assert.deepEqual(read('+ [P2] Count the rows\n\tThe count skips the header.'), [['Count the rows', 'The count skips the header.']]);
  // the item's text on the indented next line, then its explanation
  assert.deepEqual(read('- [P2]\n  Check the exit status of the copy\n  The copy can fail silently.'), [
    ['Check the exit status of the copy', 'The copy can fail silently.'],
  ]);
  // the item's text on the unindented next line, then its explanation
  assert.deepEqual(read('+ [P3]\nRename the helper to match its use\n  It returns a list now.'), [
    ['Rename the helper to match its use', 'It returns a list now.'],
  ]);
  // CRLF line ends
  assert.deepEqual(read('- [P1] Validate first — a.py:1\r\n  The signature is read\r\n  before it is checked.\r\n'), [
    ['Validate first — a.py:1', 'The signature is read\nbefore it is checked.'],
  ]);
});

test('parseCodexItems gives an item with no explanation an empty detail', () => {
  const read = (text) => parseCodexItems(text).items.map((item) => item.detail);
  assert.deepEqual(read('- [P1] Nothing checks the exit status'), ['']);
  assert.deepEqual(read('- [P1] Nothing checks the exit status — a.py:1\n  \n\n'), ['']);
  assert.deepEqual(read('- [P1] Nothing checks the exit status — a.py:1\n\nThe rest of the change is fine.\n  Indented under it.'), ['']);
});

test("an item's explanation ends before the next item, a heading, a regression line, the VERDICT trailer and the summary", () => {
  const head = ['- [P1] Stop retrying on a 4xx reply — src/app.py:40-42', '  The loop retries every status.'];
  const why = 'The loop retries every status.';
  const read = (...after) => parseCodexItems([...head, ...after].join('\n')).items[0].detail;
  // another item, however indented
  assert.equal(read('  - [P2] Count the rows — src/rows.py:3', '    The count skips the header.'), why);
  assert.equal(read('', '- [P2] Count the rows — src/rows.py:3'), why);
  // a heading, however indented
  assert.equal(read('  ## Notes', '  More text.'), why);
  assert.equal(read('### Codex review'), why);
  // a regression line, however indented, one that says there is none too
  assert.equal(read('  regression: src/b.py:2 - drops the header', '  More text.'), why);
  assert.equal(read('  - **regression:** none', '  More text.'), why);
  assert.equal(read('regression: src/b.py:2 - drops the header'), why);
  // the VERDICT trailer, however indented, in emphasis too
  assert.equal(read('  VERDICT: REGRESSION', '  More text.'), why);
  assert.equal(read('  **VERDICT: CLEAN**', '  More text.'), why);
  assert.equal(read('', 'VERDICT: REGRESSION'), why);
  // the summary after the last item, and what follows it
  assert.equal(read('', 'The rest of the change is fine.', '  Indented under it.'), why);
  // the next item's explanation ends the same way
  const two = [...head, '  - [P2] Count the rows — src/rows.py:3', '    The count skips the header.', 'VERDICT: REGRESSION'];
  assert.deepEqual(
    parseCodexItems(two.join('\n')).items.map((item) => item.detail),
    [why, 'The count skips the header.']
  );
});

test("an item's explanation keeps lines that only mention a regression, a verdict, a number sign or a bullet", () => {
  const text = [
    '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42',
    '  The old code had a regression: it dropped the header.',
    '  Verdict: worth a test.',
    '  #1 is the first case; [P2] items wait.',
    '  - a plain bullet',
  ].join('\n');
  assert.equal(
    parseCodexItems(text).items[0].detail,
    'The old code had a regression: it dropped the header.\nVerdict: worth a test.\n#1 is the first case; [P2] items wait.\n- a plain bullet'
  );
});

test("quoted code keeps an item's explanation whole: inside a fence only the indentation test applies", () => {
  const read = (lines) => parseCodexItems(lines.join('\n')).items.map((item) => item.detail);
  // a `# ` comment in a fenced shell snippet
  assert.deepEqual(
    read([
      '- [P1] The retry wrapper swallows the exit status — scripts/sync.sh:12-14',
      '  The loop ends on `|| true`, so a failed copy still reports success:',
      '  ```bash',
      '  # copy every shard, then verify',
      '  for f in shards/*; do cp "$f" "$dst" || true; done',
      '  ```',
      '  Drop `|| true` and check `$?` after the loop; the verify step never sees the failure.',
    ]),
    [
      [
        'The loop ends on `|| true`, so a failed copy still reports success:',
        '```bash',
        '# copy every shard, then verify',
        'for f in shards/*; do cp "$f" "$dst" || true; done',
        '```',
        'Drop `|| true` and check `$?` after the loop; the verify step never sees the failure.',
      ].join('\n'),
    ]
  );
  // a tilde fence: a blank line and heading-like lines inside it, and a line of backticks,
  // which closes only a fence of backticks
  assert.deepEqual(
    read([
      '- [P2] The loader applies the override too late — src/config.py:40-44',
      '  The defaults are frozen first:',
      '  ~~~python',
      '  # freeze the defaults',
      '',
      '  ```',
      '  ## then read the override',
      '  ~~~',
      '  Read the override before freezing.',
      '- [P3] Name the constant — src/config.py:3',
    ]),
    [
      'The defaults are frozen first:\n~~~python\n# freeze the defaults\n\n```\n## then read the override\n~~~\nRead the override before freezing.',
      '',
    ]
  );
  // a fence of four backticks closes only on four or more; a fence line with more on it
  // closes none
  assert.deepEqual(
    read(['- [P2] Quote the example — docs/a.md:3', '  ````md', '  ```', '  # Usage', '  ```', '  ````', '  As shown.']),
    ['````md\n```\n# Usage\n```\n````\nAs shown.']
  );
  assert.deepEqual(
    read(['- [P2] Show both snippets — docs/b.md:7', '  ```', '  ```bash', '  # still quoted', '  ```', '  After.']),
    ['```\n```bash\n# still quoted\n```\nAfter.']
  );
  // a fence never closed ends with its item: a line no deeper than the bullet ends it, as outside one
  assert.deepEqual(
    read([
      '- [P1] The cleanup runs before the upload — ci/cleanup.sh:3-5',
      '  The cache is gone by then:',
      '  ```sh',
      '  # remove the build cache',
      '  rm -f cache.tar',
      '- [P2] Keep the log — ci/cleanup.sh:9',
      '  ```yaml',
      '  # the job keeps no log',
      'The rest of the change is fine.',
      '  Indented under the summary.',
    ]),
    ['The cache is gone by then:\n```sh\n# remove the build cache\nrm -f cache.tar', '```yaml\n# the job keeps no log']
  );
  // once the fence closes, a heading ends the explanation again, as it does outside a fence
  assert.deepEqual(
    read(['- [P1] Validate first — a.py:1', '  Quoted:', '  ```', '  # inside', '  ```', '  ## Notes', '  More text.']),
    ['Quoted:\n```\n# inside\n```']
  );
});

test("an item's explanation is cut to 2000 characters (code points), its cut mark inside the limit", () => {
  const read = (body) => parseCodexItems(`- [P1] Stop retrying — src/app.py:40\n  ${body}`).items[0].detail;
  assert.equal(read('x'.repeat(2000)), 'x'.repeat(2000));
  assert.equal(read('x'.repeat(2001)), `${'x'.repeat(1999)}…`);
  // 2500 emoji are 5000 UTF-16 units: the cut counts code points and never splits one.
  const wide = read('\u{1F600}'.repeat(2500));
  assert.equal(wide, `${'\u{1F600}'.repeat(1999)}…`);
  assert.equal([...wide].length, 2000);
  // the LF between lines counts
  assert.equal(read(`${'x'.repeat(1000)}\n  ${'y'.repeat(1000)}`), `${'x'.repeat(1000)}\n${'y'.repeat(998)}…`);
});

test("an item's explanation leaves its finding as it was: id, text, place and the repeat rule", () => {
  const bare = ['- [P1] Stop retrying on a 4xx reply — src/app.py:40-42', '- [P2] Count the rows — src/rows.py:3'];
  const explained = [bare[0], '  The loop retries every status.', bare[1], '  The count skips the header.'];
  const without = ({ detail, ...rest }) => rest;
  const before = codexFindings(parseCodexItems(bare.join('\n')), 'codex:902.1', B);
  const after = codexFindings(parseCodexItems(explained.join('\n')), 'codex:902.1', B);
  assert.deepEqual(after.map(without), before.map(without));
  assert.deepEqual(
    after.map((f) => [f.id, f.text, f.where, f.detail]),
    [
      ['codex:902.1:0', 'Stop retrying on a 4xx reply — src/app.py:40-42', 'src/app.py:40-42', 'The loop retries every status.'],
      ['codex:902.1:1', 'Count the rows — src/rows.py:3', 'src/rows.py:3', 'The count skips the header.'],
    ]
  );
  // An item counts once by its title line, as before: a repeat with another explanation is
  // the same item, and keeps the first.
  const again = [bare[0], '  Another wording of the same finding.'];
  assert.deepEqual(
    parseCodexItems([...explained, '', ...again].join('\n')).items.map((item) => [item.raw, item.detail]),
    [
      ['Stop retrying on a 4xx reply — src/app.py:40-42', 'The loop retries every status.'],
      ['Count the rows — src/rows.py:3', 'The count skips the header.'],
    ]
  );
});

// The regression rule's corpus, shared with the merge guard in the fleet's private Claude configuration repository: every line the
// regression rule lists, with its count, then the lines the guard's own corpus adds, which
// must read the same here.
const COUNTED = [
  ['regression: src/app.py:12 - drops the retry', 1],
  ['- regression: src/app.py:12 - drops the retry', 1],
  ['**regression:** src/app.py:12 - drops the retry', 1],
  ['regression: `src/app.py:12` - drops the retry', 1],
  ['regression: Dockerfile:12 - pins nothing', 1],
  ['regression: src/a.py:1 - one; regression: src/b.py:2 - two', 2],
  ['regression: none; **regression:** src/b.py:2 - two', 1],
  ['regression: none; - regression: src/auth.py:7 - drops authentication', 1],
  ['regression: src/a.py:1 - one; > regression: src/b.py:2 - two', 2],
  ['regression: na/foo.py:3 - a path that opens like a none-word', 1],
  ['regression: no_helpers/util.py:7 - another', 1],
  ['regression: startup is 3 seconds slower', 1],
  ['• regression: src/app.py:12 - drops the retry', 1],
  ['-regression: src/app.py:12 - drops the retry', 1],
  ['"regression: src/app.py:12 - drops the retry"', 1],
  ['(regression: src/app.py:12 - drops the retry)', 1],
  ['“regression: src/app.py:12 - drops the retry”', 1],
  ['regression: no longer checks the token', 1],
  ['regression: none of the callers handle a timeout', 1],
  ['regression: nothing retries the failed upload', 1],
  ['regression: no regression tests exercise the timeout path in src/upload.py:12', 1],
  ['regression: none found in this diff', 1],
  ['regression: not applicable to callers of src/a.py:3', 1],
  ['regression: none_handler.py:12 - drops the retry', 1],
  ['regression: none.py:3 - one', 1],
  ['regression: none/foo.py:3 - one', 1],
  ['regression: nothing.go:12 - one', 1],
  ['regression: nothing_to_do/x.py:3 - one', 1],
  ['regression: none-provider/index.ts:3 - one', 1],
];
const COUNTED_BY_THE_GUARD_TOO = [
  ['regression: no_helpers/x.py:3 - a path that opens like a none-word', 1],
  ['+regression: src/app.py:12 - drops the retry', 1],
  ['1.regression: src/app.py:12 - drops the retry', 1],
  ['– regression: src/app.py:12 - drops the retry', 1],
  ['— regression: src/app.py:12 - drops the retry', 1],
  ['`regression`: src/app.py:12 - drops the retry', 1],
  ['_regression:_ src/app.py:12 - drops the retry', 1],
  ['> 1. [ ] **Regression**: src/app.py:12 - drops the retry', 1],
  ['| `regression:` src/app.py:12 - drops the retry |', 1],
  ['## __regression__: src/app.py:12 - drops the retry', 1],
  ['*regression:* src/app.py:12 - drops the retry', 1],
  ['- [x] REGRESSION: src/app.py:12 - drops the retry', 1],
  ['regression: no regressions in this change', 1],
  ['regression: nothing new in the retry path', 1],
  // A no-break space is whitespace: the part loses it, then its bullet.
  ['regression: none; - regression: src/b.py:2 - two', 1],
];
const NOT_COUNTED = [
  'regression: none',
  '• regression: none',
  'regression: “none”',
  'Regression: None found.',
  'regression: **none**',
  'regression: __none__',
  'regression: (none)',
  'no regressions found',
  'regression: n/a',
  'regression: none — the change is additive',
  'regression: none, the change is additive',
  'regression: no regressions found',
  'regression: nothing to report',
  'regression: None identified.',
  'regression: not applicable',
  'regression: none; - regression: none',
  'regression: none; - fine',
  'regression: no regressions.',
  'regression: No new regressions found.',
  'regression: nothing new — docs only',
  'regression: Nothing identified',
  'VERDICT: CLEAN',
  'No regression: the change is additive',
];
const NOT_COUNTED_BY_THE_GUARD_EITHER = [
  '-regression: none',
  'regression:',
  'regression: no regression detected',
  'regression: none found.',
  'regression: **no regressions found**',
];

const shown = (line) => line.replace(/ /g, '<no-break space>');

for (const [line, count] of [...COUNTED, ...COUNTED_BY_THE_GUARD_TOO]) {
  test(`regression corpus, counted ${count}: ${shown(line)}`, () => {
    const parsed = parseCodexItems(line);
    assert.equal(parsed.regression.length, count);
    assert.equal(parsed.verdict_regression, false);
    assert.equal(codexBlocking(parsed), count);
  });
}

test('regression corpus, counted 1: a lone VERDICT: REGRESSION', () => {
  const parsed = parseCodexItems('VERDICT: REGRESSION');
  assert.deepEqual(parsed, {
    items: [],
    regression: [],
    verdict_regression: true,
    verdict_line: 'VERDICT: REGRESSION',
  });
  assert.equal(codexBlocking(parsed), 1);
});

for (const line of [...NOT_COUNTED, ...NOT_COUNTED_BY_THE_GUARD_EITHER]) {
  test(`regression corpus, not counted: ${shown(line)}`, () => {
    const parsed = parseCodexItems(line);
    assert.deepEqual(parsed.regression, []);
    assert.equal(parsed.verdict_regression, false);
    assert.equal(codexBlocking(parsed), 0);
  });
}

test('the corpus reads the same inside a Codex review comment', () => {
  const comment = (line) => `### Codex review\n\nReview comment:\n\n${line}\n`;
  for (const [line, count] of [...COUNTED, ...COUNTED_BY_THE_GUARD_TOO]) {
    assert.equal(parseCodexItems(comment(line)).regression.length, count, line);
  }
  for (const line of [...NOT_COUNTED, ...NOT_COUNTED_BY_THE_GUARD_EITHER]) {
    assert.equal(codexBlocking(parseCodexItems(comment(line))), 0, line);
  }
});

test('a none-word or none-phrase is none only when what follows it does not go on as words', () => {
  const count = (line) => parseCodexItems(line).regression.length;
  // a none-word token: its closing characters trimmed, alone, or before no letter or digit
  assert.equal(count('regression: NONE'), 0);
  assert.equal(count('regression: N/A.'), 0);
  assert.equal(count('regression: na'), 0);
  assert.equal(count('regression: no'), 0);
  assert.equal(count('regression: none (the change is additive)'), 0);
  assert.equal(count('regression: none: the change is additive'), 0);
  assert.equal(count('regression: none.but the cache leaks'), 1); // one token, `none.but`
  assert.equal(count('regression: none 2 callers break'), 1);
  assert.equal(count('regression: none ünicode callers break'), 1);
  // a none-phrase: alone, or before something that is no letter or digit
  assert.equal(count('regression: none detected!'), 0);
  assert.equal(count('regression: no new regression introduced (docs only)'), 0);
  assert.equal(count('regression:   no    regressions   found'), 0);
  assert.equal(count('regression: none detected in the parser, but the cache leaks'), 1);
  assert.equal(count('regression: nothing to report yet in src/a.py:3'), 1);
  // the token rule skips leading whitespace, so a no-break space after the colon changes nothing
  assert.equal(count('regression: none'), 0);
  assert.equal(count('regression: no longer checks the token'), 1);
});

test('a regression finding is the part as written, its marker rewritten', () => {
  assert.deepEqual(parseCodexItems('**regression:** src/app.py:12 - drops the retry').regression, [
    'regression: src/app.py:12 - drops the retry',
  ]);
  assert.deepEqual(parseCodexItems('“regression: src/app.py:12 - drops the retry”').regression, [
    'regression: src/app.py:12 - drops the retry”',
  ]);
  assert.deepEqual(parseCodexItems('regression: src/a.py:1 - one; regression: src/b.py:2 - two').regression, [
    'regression: src/a.py:1 - one',
    'regression: src/b.py:2 - two',
  ]);
  assert.deepEqual(parseCodexItems('regression: none; **regression:** src/b.py:2 - two').regression, [
    'regression: src/b.py:2 - two',
  ]);
  assert.deepEqual(parseCodexItems('regression: none; - regression: src/auth.py:7 - drops authentication').regression, [
    'regression: src/auth.py:7 - drops authentication',
  ]);
  assert.deepEqual(parseCodexItems('regression: src/a.py:1 - one;\u00a0> 2. regression: src/b.py:2 - two').regression, [
    'regression: src/a.py:1 - one',
    'regression: src/b.py:2 - two',
  ]);
});

test('the regression rule stays linear on a long run of closing characters', () => {
  const start = performance.now();
  const parsed = parseCodexItems(`regression: ${'.'.repeat(200000)}x`);
  const ms = performance.now() - start;
  assert.equal(parsed.regression.length, 1);
  assert.ok(ms < 1000, `took ${Math.round(ms)} ms`);
});

test('leading block markers in any combination come off before the marker', () => {
  const text = [
    '> 1. [x] **Regression:** src/x.py:3 - loses the header',
    '| regression: src/x.py:4 - drops the row | P2 |',
    '### regression: src/x.py:5 - skips the check',
    '  * [ ] `regression:` src/x.py:6 - leaks the handle',
    '2) __regression__: src/x.py:7 - reads a stale value',
  ].join('\n');
  assert.deepEqual(parseCodexItems(text).regression, [
    'regression: src/x.py:3 - loses the header',
    'regression: src/x.py:4 - drops the row | P2 |',
    'regression: src/x.py:5 - skips the check',
    'regression: src/x.py:6 - leaks the handle',
    'regression: src/x.py:7 - reads a stale value',
  ]);
});

test('a VERDICT: REGRESSION ending a prose line is the verdict line', () => {
  const line = 'The cache key ignores the tenant, and no test covers it. VERDICT: REGRESSION';
  const parsed = parseCodexItems(`Summary first.\n\n${line}`);
  assert.deepEqual(parsed, { items: [], regression: [], verdict_regression: true, verdict_line: line });
  assert.equal(codexBlocking(parsed), 1);
});

test('VERDICT: REGRESSION counts alone only when nothing else blocks', () => {
  const withP3 = parseCodexItems('- [P3] Rename the flag — src/f.py:1-1\nVERDICT: REGRESSION');
  assert.equal(withP3.verdict_regression, true);
  assert.equal(codexBlocking(withP3), 1);
  const withP2 = parseCodexItems('- [P2] Guard the new branch — src/f.py:2-2\nVERDICT: REGRESSION');
  assert.equal(withP2.verdict_regression, false);
  assert.equal(codexBlocking(withP2), 1);
  const withLine = parseCodexItems('regression: src/f.py:3 - drops the flag\nVERDICT: REGRESSION');
  assert.equal(withLine.verdict_regression, false);
  assert.equal(codexBlocking(withLine), 1);
});

// The REGRESSION trailer marked up in each way the trailer check (rule 6) and codex-verdict.mjs
// read through: backticks, asterisks and underscores.
const MARKED_REGRESSION = ['VERDICT: **REGRESSION**', 'VERDICT: `REGRESSION`', 'VERDICT: _REGRESSION_', '**VERDICT:** REGRESSION'];

test('a marked-up VERDICT: REGRESSION is the verdict, its line kept as written; a marked-up CLEAN is none', () => {
  for (const line of MARKED_REGRESSION) {
    const parsed = parseCodexItems(`The cache key ignores the tenant.\n${line}`);
    assert.deepEqual(parsed, { items: [], regression: [], verdict_regression: true, verdict_line: line }, line);
    assert.equal(codexBlocking(parsed), 1, line);
    // counted once beside another blocking item, as the plain form is
    const withP2 = parseCodexItems(`- [P2] Guard the new branch — src/f.py:2-2\n${line}`);
    assert.equal(withP2.verdict_regression, false, line);
    assert.equal(codexBlocking(withP2), 1, line);
  }
  const clean = parseCodexItems('The cache key is per tenant now.\n**VERDICT:** CLEAN');
  assert.deepEqual(clean, { items: [], regression: [], verdict_regression: false, verdict_line: '' });
  assert.equal(codexBlocking(clean), 0);
});

// ---------------------------------------------------------------- test requests

// Written out, never built from the rule's own words: a rule that narrowed or widened would
// otherwise take its test with it.
// Codex explains every item. One written here without an explanation gets the usual one of a test
// request, so that its title alone decides.
const explained = (item) => item.replace(/^([ \t]*[-*+][ \t]*\[P\d\].*)$(?!\n[ \t])/gm, '$1\n  No test covers it.');
const TEST_REQUESTS = [
  '- [P2] Add a test for the retry path — src/retry.py:12-20',
  '- [P2] Test the new branch — `src/a.py:3`',
  '- [P2] Add tests that reach the new branch — src/b.py:4',
  '- [P2] Add tests asserting the cached state — src/b.py:4-9',
  '- [P2] Add a test pinning the old format — src/d.py:1-1',
  '- [P2] Add a regression test covering the retry — src/d.py:1',
  '- [P2] Add an end-to-end regression test for the rollback — ./src/b.py:4-9',
  '- [P2] Add coverage of the fallback — src/e.py:5-6',
  '- [P2] Add slow integration tests for the parser — src/e.py:5-6',
  '- [P2] Assert the post-state of the cache — src/f.py:7',
  '- [P2] Add the test – src/g.py:7-8',
  '- [P2] Add the missing regression test for the rollback — src/b.py:4',
  '- [P2] Add an Android login test for the app — src/b.py:4',
  '* [P2] ADD A TEST — src/h.py:1',
  // marks inside a word, letters of any alphabet, and a title as long as they get
  '- [P2] Test src/a.py on python3.12 — src/a.py:3',
  "- [P2] Test the caller's token — src/a.py:3",
  '- [P2] Test the caller\u2019s token — src/a.py:3',
  '- [P2] Add новый test for the run — src/a.py:3',
  '- [P2] Test tenant ownership before the delete — src/a.py:3',
  '- [P2] Assert the accessor and the beforehand hook — src/a.py:3',
  `- [P2] Test ${'a'.repeat(95)} — src/a.py:3`,
  `- [P2] Test  \`${'a'.repeat(95)}\` — src/a.py:3`,
  // what is joined is another thing to test
  '- [P2] Add a test for the fix and the retry — src/a.py:3',
  '- [P2] Test the lock and release paths — src/a.py:3',
  // however the explanation says test, and wherever
  '- [P2] Assert the exit code — src/a.py:3\n  The path is untested.',
  '- [P2] Assert the exit code — src/a.py:3\n  It is new.\n\n    TESTS pass without it.',
  '- [P2] Assert the exit code — src/a.py:3\n  `test_exit` never reads it.',
  // Test and Assert are the verb here, whatever verb comes later
  '- [P2] Test that expired tokens are refused — src/a.py:3',
  '- [P2] Test the case where the queue is empty — src/a.py:3',
  '- [P2] Test when retries are due — src/a.py:3',
  '- [P2] Test whether it is idempotent — src/a.py:3',
  '- [P2] Test how retries are counted — src/a.py:3',
  '- [P2] Test the queue is drained — src/a.py:3',
  '- [P2] Test an order is refused — src/a.py:3',
  '- [P2] Test where rows are kept — src/a.py:3',
  '- [P2] Test if tokens are refused — src/a.py:3',
  '- [P2] Test which rows are kept — src/a.py:3',
  '- [P2] Assert a cookie is secure — src/a.py:3',
  '- [P2] Test rollback after partial writes is atomic — src/a.py:3',
  '- [P2] Assert what is logged — src/a.py:3',
  '- [P2] Add missing coverage for the fallback — src/a.py:3',
  '- [P2] Add regression coverage — src/a.py:3',
  // neither a code mark nor a second blank changes a word
  '- [P2] Add a `retry` test for `load_all` — src/a.py:3',
  '- [P2] Add  a test for the empty input — src/a.py:3',
  // a mark or a fixing word that joins nothing
  '- [P2] Test the pre-set values and obj.update calls — src/a.py:3',
].map(explained);
const NOT_TEST_REQUESTS = [
  // the explanation says no test: a check in the code, or a plain defect
  '- [P2] Assert the row is locked — src/a.py:3\n  Two workers write it.',
  // an assertion about access, or before something, is a check the code lacks
  '- [P2] Assert tenant ownership before the delete — src/a.py:3',
  ...[
    'access', 'auth', 'authn', 'authz', 'authenticated', 'authentication', 'authorized', 'authorization',
    'owns', 'owner', 'owners', 'ownership', 'permission', 'permissions', 'role', 'roles', 'tenant', 'tenants',
  ].map((word) => `- [P2] Assert the ${word} in the handler — src/a.py:3`),
  '- [P2] Assert the row is locked before the write — src/a.py:3',
  '- [P2] Assert the row is locked prior to the write — src/a.py:3',
  '- [P2] Assert that the caller owns the row — src/a.py:3',
  '- [P2] Assert authorization in the handler — src/a.py:3',
  "- [P2] Assert the caller's permissions in the handler — src/a.py:3",
  '- [P2] Add a null test for the handler — src/a.py:3\n  A null row ends the worker.',
  '- [P2] Test accounts bypass MFA — src/auth.ts:12\n  They sign in with a password alone.',
  '- [P2] Add a test for the retry — src/a.py:3\n  The retry never ends in the latest contest.',
  '- [P2] Add a test for the retry — src/a.py:3\n  The retry never ends.\nNo test covers it.',
  // a mark that could join a second problem, whatever it joins
  '- [P2] Add a test for the 10:30 run — src/a.py:3',
  '- [P2] Add a test for python:3.12 — src/a.py:3',
  '- [P2] **Add a test for the empty input** — src/a.py:3',
  '- [P2] Test that `parse()` is called — src/a.py:3',
  '- [P2] Test the -O flag — src/a.py:3',
  "- [P2] Test the callers' tokens — src/a.py:3",
  '- [P2] Add missing authorization check tests for the login — src/a.ts:3',
  '- [P2] Add a test for the run also fix the token — src/a.py:3',
  '- [P2] Add a test for the null row and a guard for empty files — src/a.py:3',
  // a name in backticks is not the word it looks like
  '- [P2] `test` job skips pull requests from forks — ci.yml:3',
  '- [P2] Add `test` for the release branch — ci.yml:3',
  '- [P2] `assert` guards the tenant delete — src/a.py:3',
  '- [P2] Test `the` credentials are accepted in production — src/a.py:3',
  '- [P2] Add validation and/or tests for expired tokens — src/a.py:3',
  '- [P2] Add validation/unit tests for expired tokens — src/a.py:3',
  '- [P2] Add validation alongside tests for expired tokens — src/a.py:3',
  '- [P2] Add a missing\ttest for the loop — src/a.py:3',
  '- [P2] Add a test for the retry, which never ends — src/a.py:3',
  '- [P2] Add a test for the retry; utf8:3 leaks the token — src/a.py:3',
  '- [P2] Test open and close — src/a.py:3',
  `- [P2] Test ${'a'.repeat(96)} — src/a.py:3`,
  '- [P2] Add a null test to the handler — src/a.py:3',
  '- [P2] Add a test for the run and always reject missing tokens — src/a.py:3',
  // markup or an odd blank hides no word
  '- [P2] Test tokens **are** accepted in production — src/auth.ts:12',
  '- [P2] Test tokens _are_ accepted in production — src/auth.ts:12',
  '- [P2] Test `tokens` `are` accepted in production — src/auth.ts:12',
  '- [P2] **Test** tokens ~~are~~ accepted in production — src/auth.ts:12',
  '- [P2] Test tokens\u00a0are accepted in production — src/auth.ts:12',
  '- [P2] Add a **check** _to_ test for expired tokens — src/auth.ts:12',
  '- [P2] Add a test for the run; `src/b.py`:4 leaks the token — src/a.py:3',
  // a mark or a joining word before the test: code comes first
  '- [P2] Test — the retry never ends — src/a.py:3',
  '- [P2] Add validation — tests for the flag — src/a.ts:3',
  '- [P2] Add validation: tests for the flag — src/a.ts:3',
  '- [P2] Add validation; test for the flag — src/a.ts:3',
  '- [P2] Add validation. Test for the flag — src/a.ts:3',
  '- [P2] Add a check to test for expired tokens — src/a.ts:3',
  '- [P2] Add cleanup between tests — tests/conftest.py:12',
  '- [P2] Add RLS coverage for the invoices table — db/a.sql:3',
  // a fix joined to the request
  '- [P2] Add a test for the run and **reject missing tokens** — src/a.py:3',
  '- [P2] Add a test for the run and reject missing tokens — src/a.py:3',
  '- [P2] Add a test for the run—fix the parser — src/a.py:3',
  '- [P2] Add a test for the run -- fix the parser — src/a.py:3',
  '- [P2] Add a test for the run,fix the parser — src/a.py:3',
  '- [P2] Add a test for the run (fix the parser) — src/a.py:3',
  '- [P2] Add a test for the run (and fix the parser) — src/a.py:3',
  '- [P2] Add a test for the run and/or fix the parser — src/a.py:3',
  '- [P2] Add a test for the run and fix: the parser — src/a.py:3',
  '- [P2] Add a test for the run; regressions: it never ends — src/a.py:3',
  // Test or Assert opens a statement here
  '- [P2] Test credentials are accepted in production — src/auth.ts:12',
  '- [P2] Assert statements are stripped under -O, skipping validation — src/v.py:9',
  '- [P2] Test never runs in CI — tests/test_a.py:12',
  "- [P2] Test doesn't reach the error path — tests/test_a.py:12",
  '- [P2] Assert is stripped under -O — src/v.py:9',
  '- [P2] Test accounts can bypass MFA — src/auth.ts:12',
  '- [P2] Test tenant admin accounts have write access — src/auth.ts:12',
  '- [P2] Test tokens is revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens are revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens was revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens were revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens has revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens have revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens had revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens do revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens does revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens did revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens can revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens could revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens may revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens might revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens must revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens should revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens will revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens would revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens cannot revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens never revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens still revoked at logout — src/auth.ts:12',
  '- [P2] Test tokens not revoked at logout — src/auth.ts:12',
  "- [P2] Test tokens isn't revoked at logout — src/auth.ts:12",
  "- [P2] Test tokens can't revoked at logout — src/auth.ts:12",
  "- [P2] Test tokens won't revoked at logout — src/auth.ts:12",
  // a backtick inside a word splits it
  '- [P2] Test tokens won`t expire — src/auth.ts:12',
  '- [P2] Test tokens don`t expire — src/auth.ts:12',
  '- [P2] Test tokens won``t expire — src/auth.ts:12',
  '- [P2] Test tokens can\u2019t be revoked — src/auth.ts:12',
  // a place in the title can be a second problem's
  '- [P2] Add a test for the run; app.py:4 leaks the token — src/a.py:3',
  '- [P2] Add a test for the run; bin/run:4 leaks the token — src/a.py:3',
  '- [P2] Add a test for the run — Makefile:3 leaks the token — src/a.py:3',
  '- [P2] Add a test for the run; Makefile:3 leaks the token — src/a.py:3',
  '- [P2] Add a test for the run; .dockerignore:4 ships the key — src/a.py:3',
  '- [P2] Add a test for the run; lib/utf8:4 leaks the token — src/a.py:3',
  '- [P2] Add a test for the run; song.mp3:4 leaks the token — src/a.py:3',
  '- [P2] Add a test for the run — step2:4 leaks the token — src/a.py:3',
  '- [P2] Add a test for the run, [P1] the retry never ends — src/a.py:3',
  '- [P2] Add a test for the run, regression: the retry never ends — src/a.py:3',
  '- [P2] Add a test for the run, verdict: regression in the retry — src/a.py:3',
  // a title that opens like a request can still report a defect, so only a [P2] is advice
  '- [P1] Test credentials are accepted in production — src/auth.ts:12',
  '- [P1] Add a test for the retry path — src/retry.py:12-20',
  '- [P0] Cover the untested rollback — ./src/b.py:4-9',
  // the word after the test names something else
  '- [P2] Add the missing authorization check to the test endpoint — src/api.ts:10',
  '- [P2] Add a null check before the call in the coverage report — src/a.py:3',
  '- [P2] Add a guard that keeps test routes off in production — src/auth.ts:12',
  '- [P2] Add rate limiting against test accounts — src/auth.ts:12',
  '- [P2] Add a null check into the test hook — src/auth.ts:12',
  '- [P2] Add validation at the test endpoint — src/auth.ts:12',
  '- [P2] Cover the login bypass for test accounts — src/auth.ts:12',
  '- [P2] Exercise the login bypass with test accounts — src/auth.ts:12',
  '- [P2] Add test endpoint authorization — src/auth.ts:12',
  '- [P2] Add a test-mode check to the login route — src/auth.ts:12',
  '- [P2] Add an early return if the test flag is set — src/auth.ts:12',
  // a fix as well as a test, or more words than a request has
  '- [P2] Add the missing authorization check to the admin route and tests for it — src/a.ts:3',
  '- [P2] Add rate limiting to /login, and a test for it — src/auth.ts:12',
  '- [P2] Add validation and tests for it — src/a.ts:3',
  '- [P2] Add validation with tests — src/a.ts:3',
  '- [P2] Add validation plus tests — src/a.ts:3',
  '- [P2] Add validation & tests — src/a.ts:3',
  '- [P2] Add validation, tests for it — src/a.ts:3',
  '- [P2] Add a guard against real tests — src/a.ts:3',
  '- [P2] Add validation + tests for it — src/a.ts:3',
  '- [P2] Cover the login test for expired tokens — src/a.ts:3',
  '- [P2] Exercise the login test for expired tokens — src/a.ts:3',
  // worded another way: a finding, whatever it asks for
  '- [P2] Cover the rollback with a test — ./src/b.py:4-9',
  '- [P2] Exercise the counter in a test — src/g.py:7-8',
  '- [P2] Cover the untested rollback — ./src/b.py:4-9',
  '- [P2] Add testing for the old flag — src/d.py:1-1',
  '- [P2] Cover what the tests skip — src/d.py:1',
  '- [P2] Add a contest for new users — src/a.py:1',
  '- [P2] Add a guard against test tokens — src/auth.ts:12',
  '- [P2] Verify the login test for expired tokens — src/auth.ts:12',
  '- [P2] Add a load_test for the run — src/a.py:1',
  // a word about tests that doesn't make the title ask for one
  '- [P2] Verify test credentials are refused in production — src/auth.ts:12',
  '- [P2] Update the tests that delete live rows — src/a.py:3',
  '- [P2] Fix the test that deletes live rows — src/a.py:3',
  '- [P2] Restore coverage of the fallback — src/e.py:5-6',
  '- [P2] Keep testing the old flag — src/d.py:1-1',
  '- [P2] SAML assertion signature is never verified — src/login.ts:40',
  '- [P2] JWT claims are asserted from a client header — src/auth.ts:12',
  '- [P2] Verify the SAML assertion signature — src/login.ts:40',
  '- [P2] Add SAML assertion audience validation — src/login.ts:40',
  '- [P2] Reject test credentials in production — src/auth.ts:12',
  '- [P2] Test-only login route is reachable in production — src/auth.ts:12',
  '- [P2] Add a guard that keeps test-only routes off in production — src/auth.ts:12',
  '- [P2] Tests never reach the new branch — src/a.py:3',
  '- [P2] The error path is not tested — src/c.py:8',
  '- [P2] Coverage amount is billed in the wrong currency — src/e.py:5-6',
  // only the place is about tests: a defect in a test file is still a defect
  '- [P2] Close the temporary file — tests/test_app.py:12-20',
  '- [P2] Stop leaking the token — test/coverage/assert.py:3',
  // a word that only holds one
  '- [P2] Use the latest contest entry — src/a.py:1',
  '- [P2] Rename test_mode before it ships — src/a.py:1',
  '- [P2] Check the attestation signature — src/a.py:1',
  '- [P2] Add the latest contest entry — src/a.py:1',
  '- [P2] Add test_mode before it ships — src/a.py:1',
  '- [P2] Add the attestation check — src/a.py:1',
  // no place the gate can read, so the title can't be told from a path
  '- [P2] Add a test for the retry path',
  '- [P2] Close the file — tests/my app.py:3',
  // two items on one line are read as one, so the second must not go with the first
  '- [P2] Add a test for the retry path — src/a.py:1 - [P1] Close the file — src/b.py:2',
  '- [P2] Add a test for the retry path, [p1] close the file — src/b.py:2',
  '- [P2] Close the file — tests/a.py:3 — src/b.py:3',
  // the explanation is not the title
  '- [P2] Validate the signature first — src/a.py:1-2\n  No test covers this, so add one.',
].map(explained);

test('a Codex [P2] item whose title asks for tests is advisory; its record keeps the priority', () => {
  for (const line of TEST_REQUESTS) {
    const parsed = parseCodexItems(line);
    assert.equal(parsed.items.length, 1, line);
    assert.equal(codexBlocking(parsed), 0, line);
    assert.equal(codexReported(parsed), 1, line);
    const [f] = codexFindings(parsed, 'codex:902.1', B, line);
    assert.equal(f.blocking, false, line);
    assert.equal(f.prio, Number(line.match(/\[P(\d)\]/)[1]), line);
  }
});

test('any other [P0]-[P2] item still blocks', () => {
  for (const line of NOT_TEST_REQUESTS) {
    const parsed = parseCodexItems(line);
    assert.equal(codexBlocking(parsed), 1, line);
    assert.equal(codexReported(parsed), 1, line);
    assert.equal(codexFindings(parsed, 'codex:902.1', B, line)[0].blocking, true, line);
  }
});

test('a test request hides nothing beside it: another item, a regression line', () => {
  const ask = TEST_REQUESTS[0];
  const item = parseCodexItems(`${ask}\n- [P2] Close the file — src/a.py:1\n\nVERDICT: REGRESSION`);
  assert.equal(codexBlocking(item), 1);
  assert.deepEqual(codexFindings(item, 'codex:902.1', B).map((f) => f.blocking), [false, true]);
  const line = parseCodexItems(`${ask}\nregression: src/a.py:3 - no test exercises the new error path\n\nVERDICT: REGRESSION`);
  assert.equal(codexBlocking(line), 1);
  assert.deepEqual(codexFindings(line, 'codex:902.1', B).map((f) => f.blocking), [false, true]);
});

// A review that lists one finding and tells of a second problem on a line of its own, untagged.
const UNLISTED = '- The session token is never revoked at logout — src/auth.py:40\n  Anyone holding an old token stays signed in.';

test('a problem a review tells beside the findings it lists is a finding of its own, whatever holds the listed ones', () => {
  for (const listed of [
    '- [P2] Add a test for the retry path — src/retry.py:12-20\n  Nothing exercises the new loop, so a break there goes unseen.',
    TEST_REQUESTS[0],
    '- [P0] Close the file — src/a.py:1\n  It stays open.',
    '- [P1] Close the file — src/a.py:1',
    '- [P2] Close the file — src/a.py:1',
    '- [P2]\n  Close the file — src/a.py:1',
    '- [P1]\nClose the file — src/a.py:1\n\n- [P1]\nClose the file — src/a.py:1',
    'regression: src/a.py:3 - drops the flag',
    '- regression: src/a.py:3 - drops the flag; regression: src/a.py:9 - drops the other',
  ]) {
    for (const end of ['VERDICT: REGRESSION', 'VERDICT: CLEAN']) {
      const alone = parseCodexItems(`Codex read the change.\n\n${listed}\n\n${end}`);
      assert.equal(alone.verdict_regression, false, `alone: ${listed} ${end}`);
      const both = parseCodexItems(`Codex read the change.\n\n${listed}\n\n${UNLISTED}\n\n${end}`);
      assert.equal(both.verdict_regression, true, `${listed} ${end}`);
      assert.equal(codexBlocking(both), codexBlocking(alone) + 1, `${listed} ${end}`);
      assert.equal(codexFindings(both, 'codex:902.1', B).at(-1).id, 'codex:902.1:v');
    }
  }
});

test('the rest of a line that holds a regression finding is read for another problem too', () => {
  for (const [line, other] of [
    ['regression: src/a.py:3 - drops the flag; callers break', false],
    ['regression: src/a.py:3 - drops the flag; [P1] the token is never revoked', true],
    ['- The token is never revoked; regression: src/a.py:3 - drops the flag', true],
    ['regression: src/a.py:3 - drops the flag\nregression: none; [P1] the token is never revoked', true],
  ]) {
    const parsed = parseCodexItems(`${line}\n\nVERDICT: REGRESSION`);
    assert.equal(parsed.regression.length, 1, line);
    assert.equal(parsed.verdict_regression, other, line);
  }
  // a part after a `;` that parseCodexItems records no finding for stays, however it is marked
  for (const mark of ['-\u00a0', '- ', '\u00a0- ']) {
    const parsed = parseCodexItems(`${TEST_REQUESTS[0]}\n\nThe loop is new; ${mark}regression: src/a.py:3 drops the flag\n\nVERDICT: REGRESSION`);
    assert.equal(codexBlocking(parsed), 1, JSON.stringify(mark));
  }
  // a line that only says there is none still counts as a sign beside a test request
  assert.equal(parseCodexItems(`${TEST_REQUESTS[0]}\nregression: none`).verdict_regression, true);
});

test('VERDICT: REGRESSION over test requests alone is theirs, and blocks nothing; over a [P3] or nothing it blocks', () => {
  const asks = parseCodexItems(`${TEST_REQUESTS[0]}\n${TEST_REQUESTS[1]}\n\nVERDICT: REGRESSION`);
  assert.equal(asks.verdict_regression, false);
  assert.equal(codexBlocking(asks), 0);
  assert.equal(codexReported(asks), 2);
  const p3 = parseCodexItems('- [P3] Add a test for the retry path — src/retry.py:12\n\nVERDICT: REGRESSION');
  assert.equal(p3.verdict_regression, true);
  assert.equal(codexBlocking(p3), 1);
  assert.equal(codexReported(p3), 1);
});

test('VERDICT: REGRESSION over test requests blocks when the review shows any other problem', () => {
  const said = (beside) => `The retry is new.\n\n${TEST_REQUESTS[0]}\n${beside}\n\nVERDICT: REGRESSION`;
  for (const beside of [
    'I found one regression: the retry loop never stops.',
    'I found one **regression**: the retry loop never stops.',
    'One regression\n: the retry loop never stops.',
    'Flagged 2 confirmed issues.',
    '- **P1** The retry loop never stops.',
    'P0: the retry loop never stops.',
    '__P0__ The retry loop never stops.',
    '__P1__ The retry loop never stops.',
    '_P2_ The retry loop never stops.',
    'Two P1s: the retry loop never stops.',
    'P1-high: the retry loop never stops.',
    'P1\uFE0F\u20E3 The retry loop never stops.',
    '- Close the file on the error path — src/b.py:3-4',
    '- The retry loop never stops.',
    '\u2022 The retry loop never stops.',
    '--- The retry loop never stops.',
    '(iii) The retry loop never stops.',
    '**1.** The retry loop never stops.',
    '**1**. The retry loop never stops.',
    'xviii. The retry loop never stops.',
    '1.2. The retry loop never stops.',
    '(#2) The retry loop never stops.',
    '4: The retry loop never stops.',
    '(1). The retry loop never stops.',
    '1a) The retry loop never stops.',
    '1234567890. The retry loop never stops.',
    '(**1**) The retry loop never stops.',
    '(**a**) The retry loop never stops.',
    '[__2__] The retry loop never stops.',
    '**(**3**)** The retry loop never stops.',
    '`(4)`. The retry loop never stops.',
    '(_iv_). The retry loop never stops.',
    'aa) The retry loop never stops.',
    '(ab) The retry loop never stops.',
    'ac. The retry loop never stops.',
    '(first) The retry loop never stops.',
    '[first] The retry loop never stops.',
    '(**first**) The retry loop never stops.',
    '(1): The retry loop never stops.',
    '**1** The retry loop never stops.',
    '__12__ The retry loop never stops.',
    '**A** The retry loop never stops.',
    '1\uFE0F\u20E3 The retry loop never stops.',
    '**2\u20E3** The retry loop never stops.',
    'one) The retry loop never stops.',
    'dccclxxxviii. The retry loop never stops.',
    '-> The retry loop never stops.',
    '=> The retry loop never stops.',
    '**•** The retry loop never stops.',
    '`-` The retry loop never stops.',
    '### 1. The retry loop never stops.',
    'regression : the retry loop never stops.',
    'Regressions: the retry loop never stops.',
    '  `src/b.py:3` leaks the token.',
    '  **`src/b.py:3`** leaks the token.',
    '  `src/b.py`:3 leaks the token.',
    '  (src/b.py:34) leaks the token.',
    '  * The retry loop never stops.',
    '\t+\tThe retry loop never stops.',
    '1. The retry loop never stops.',
    '  12) The retry loop never stops.',
    '• The retry loop never stops.',
    '> - The retry loop never stops.',
    '- [P3] Rename the helper',
    '- [P2]\n  Add a rollback test — src/c.py:4\n  No test covers it.',
    'The file opened at src/b.py:3 is never closed.',
    'x:12 never closes the file.',
    '- [P3] One regression: the retry loop never stops — src/a.py:3',
    '- [P3] VERDICT: REGRESSION — src/a.py:3',
    '**Verdict:** regression, the retry loop never stops',
    '**Verdict**: regression, the retry loop never stops',
    'Verdict:\nregression, the retry loop never stops',
  ]) {
    const parsed = parseCodexItems(said(beside));
    assert.equal(codexBlocking(parsed), 1, beside);
    // the finding carries the whole review, as a lone verdict's does
    const held = codexFindings(parsed, 'codex:902.1', B, said(beside)).filter((f) => f.blocking);
    assert.deepEqual(held.map((f) => f.id), ['codex:902.1:v'], beside);
    assert.ok(held[0].text.includes(beside), beside);
  }
  for (const beside of [
    '- [P3] Rename the helper — src/u.py:1',
    '  The loop at src/retry.py:14 runs three times.',
    '  Nothing reads p1_count, max_p2, p2sh or STAGE_P0_END.',
    '  Now: the loop runs three times.',
    '  **Now** the loop runs three times.',
    '  **A loop** runs three times.',
    '  3 loops run.',
    '  `n` loops run.',
    '  (implementation) The loop runs three times.',
    '> The retry loop is new.',
    'The retry looks right, but it has no regression test.',
    '**Verdict**: **regression**',
  ]) {
    assert.equal(codexBlocking(parseCodexItems(said(beside))), 0, beside);
  }
});

test("a review's own verdict clears nothing beside a test request", () => {
  for (const verdict of ['VERDICT: CLEAN', '']) {
    const said = (beside) => `${TEST_REQUESTS[0]}\n${beside}\n\n${verdict}`.trim();
    assert.equal(codexBlocking(parseCodexItems(said('The retry is new.'))), 0, verdict);
    const review = said('- The retry loop never stops.');
    const parsed = parseCodexItems(review);
    assert.equal(codexBlocking(parsed), 1, verdict);
    // the finding is the review, with no verdict it did not give
    const held = codexFindings(parsed, 'codex:902.1', B, review).filter((f) => f.blocking);
    assert.deepEqual(held.map((f) => [f.id, f.text]), [['codex:902.1:v', review]], verdict);
  }
});

test('decide passes a pull request whose only Codex findings are test requests, and lists them as advisory', () => {
  const review = `${TEST_REQUESTS[0]}\n  No test reaches the last retry.\n\nVERDICT: REGRESSION`;
  const lanes = { claude: claudeReviewed(), codex: codexReviewed(review) };
  // from the lane's result, and from the comment it posted: decide records both
  for (const posted of [[], codexFindings(parseCodexItems(review), 'codex:902.1', B, review)]) {
    const out = decide(input({ lanes, posted }));
    assert.equal(out.conclusion, 'success', out.title);
    assert.deepEqual(out.due, { claude: [], codex: [] });
    assert.equal(out.ledger.findings.length, 1);
    assert.equal(out.ledger.findings[0].blocking, false);
    assert.match(out.summary, /\| advisory \| Codex \| P2 \| ` src\/retry\.py:12-20 ` \|/);
  }
  const real = review.replace('Add a test for the retry path', 'Stop the retry loop');
  assert.equal(decide(input({ lanes: { ...lanes, codex: codexReviewed(real) } })).conclusion, 'failure');
});

// ---------------------------------------------------------------- codexFindings

test('codexFindings makes one finding per item, then per regression finding', () => {
  const parsed = parseCodexItems(
    [
      '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42',
      '- [P3] Rename the helper — src/util.py:3-3',
      'regression: src/b.py:2 - drops the header',
    ].join('\n')
  );
  assert.deepEqual(codexFindings(parsed, 'codex:902.1', B), [
    codexFinding({ first_head: B }),
    codexFinding({
      id: 'codex:902.1:1',
      prio: 3,
      blocking: false,
      where: 'src/util.py:3-3',
      text: 'Rename the helper — src/util.py:3-3',
      first_head: B,
    }),
    codexFinding({
      id: 'codex:902.1:r0',
      prio: null,
      where: 'src/b.py:2',
      text: 'regression: src/b.py:2 - drops the header',
      first_head: B,
    }),
  ]);
});

test('a regression finding takes its place from the path it opens with', () => {
  const parsed = parseCodexItems(
    [
      'regression: src/b.py:2 - drops the header',
      'regression: `src/c.py:3-5` - drops the footer',
      'regression: (/home/runner/work/example/example/src/d.py:4), drops the body',
      'regression: startup is 3 seconds slower',
      'regression: Dockerfile:12 - pins nothing',
      'regression: src/e.py - no line given',
    ].join('\n')
  );
  assert.deepEqual(
    codexFindings(parsed, 'codex:902.1', B).map((f) => f.where),
    ['src/b.py:2', 'src/c.py:3-5', '/home/runner/work/example/example/src/d.py:4', '', 'Dockerfile:12', '']
  );
});

test('codexFindings makes a lone VERDICT: REGRESSION one blocking finding: the verdict line, then the review', () => {
  const body = '### Codex review\r\n\r\nThe cache key ignores the tenant.\r\n\r\nVERDICT: REGRESSION\r\n';
  const parsed = parseCodexItems(body);
  assert.deepEqual(codexFindings(parsed, 'codex:c55', null, body), [
    codexFinding({
      id: 'codex:c55:v',
      prio: null,
      where: '',
      text: 'VERDICT: REGRESSION\n\n### Codex review\n\nThe cache key ignores the tenant.\n\nVERDICT: REGRESSION',
      first_head: null,
    }),
  ]);
  // no review given: the verdict line alone
  assert.equal(codexFindings(parsed, 'codex:c55', null)[0].text, 'VERDICT: REGRESSION');
  // the verdict line first, so the cut keeps it
  const long = `${'The cache key ignores the tenant. '.repeat(60)}\nVERDICT: REGRESSION`;
  const [f] = codexFindings(parseCodexItems(long), 'codex:902.1', B, long);
  assert.equal(f.text.length, 1500);
  assert.ok(f.text.startsWith('VERDICT: REGRESSION\n\nThe cache key ignores the tenant. The cache'), f.text.slice(0, 80));
  assert.ok(f.text.endsWith('…'));
});

test('a finding text is cut to 1500 characters', () => {
  const long = 'x'.repeat(2000);
  const [f] = codexFindings(parseCodexItems(`- [P1] ${long}`), 'codex:902.1', B);
  assert.equal(f.text.length, 1500);
  assert.equal(f.text, `${'x'.repeat(1499)}…`);
  // 1000 emoji are 2000 UTF-16 units: the cut counts `length` and never splits a pair.
  const wide = '\u{1F600}'.repeat(1000);
  const [g] = codexFindings(parseCodexItems(`- [P1] ${wide}`), 'codex:902.1', B);
  assert.equal(g.text, `${'\u{1F600}'.repeat(749)}…`);
  assert.equal(g.text.length, 1499);
});

// ---------------------------------------------------------------- the ledger

test('the ledger marker is fixed', () => {
  assert.equal(LEDGER_MARKER, '<!-- review-gate-ledger v1 -->');
});

test('writeLedger and readLedger round-trip a ledger behind the marker', () => {
  const l = ledger([
    finding(),
    codexFinding({ text: 'A ``` fence, a | pipe and a <!-- comment', state: 'closed', closed_head: B, evidence: 'ok' }),
  ]);
  const text = writeLedger(l);
  assert.ok(text.startsWith('<!-- review-gate-ledger v1 -->\n```json\n'), text);
  assert.deepEqual(readLedger(`A summary first.\n\n${text}`), l);
});

test('readLedger reads a ledger whose lines end in CRLF', () => {
  const l = ledger([finding({ text: 'First line.\nSecond line.' })]);
  assert.deepEqual(readLedger(writeLedger(l).replace(/\n/g, '\r\n')), l);
});

test('readLedger returns null without the marker and throws on a marker followed by bad JSON', () => {
  assert.equal(readLedger('no ledger in this output'), null);
  assert.equal(readLedger(''), null);
  assert.throws(() => readLedger('<!-- review-gate-ledger v1 -->\n```json\n{"v": 1,\n```\n'), /JSON/);
  assert.throws(() => readLedger('<!-- review-gate-ledger v1 -->\nno block follows'), /json block/);
});

test('readLedger throws on JSON that is not a ledger, which would otherwise read as nothing open', () => {
  const { state, ...noState } = finding();
  assert.equal(state, 'open');
  assert.throws(() => readLedger(writeLedger(ledger([noState]))), /state/);
  assert.throws(() => readLedger(writeLedger(ledger([finding(), finding()]))), /twice/);
  assert.throws(() => readLedger(writeLedger({ ...ledger(), v: 2 })), /version/);
  assert.throws(() => readLedger(writeLedger({ ...ledger(), findings: {} })), /findings/);
});

test("codexFindings keeps each item's explanation as detail beside its text; a regression or verdict finding has none", () => {
  const review = [
    '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42',
    '  The loop retries every status.',
    'regression: src/b.py:2 - drops the header',
    '',
    'VERDICT: REGRESSION',
  ].join('\n');
  assert.deepEqual(codexFindings(parseCodexItems(review), 'codex:902.1', B, review), [
    codexFinding({ first_head: B, detail: 'The loop retries every status.' }),
    codexFinding({ id: 'codex:902.1:r0', prio: null, where: 'src/b.py:2', text: 'regression: src/b.py:2 - drops the header', first_head: B }),
  ]);
  const lone = 'The cache key ignores the tenant.\n\nVERDICT: REGRESSION';
  assert.equal(codexFindings(parseCodexItems(lone), 'codex:902.1', B, lone)[0].detail, '');
});

test("the ledger keeps a finding's detail, and an entry written without one reads with an empty one", () => {
  const explained = codexFinding({ detail: 'The loop retries every status.\n\n    retry(fetch, times=5)' });
  assert.deepEqual(readLedger(writeLedger(ledger([explained]))), ledger([explained]));
  const { detail, ...older } = codexFinding();
  assert.equal(detail, '');
  assert.equal('detail' in older, false);
  assert.deepEqual(readLedger(writeLedger(ledger([older]))), ledger([codexFinding()]));
});

test('readLedger refuses a detail that is not text of at most 2000 characters (code points), as the re-check refuses one', () => {
  for (const detail of [null, 7, false, ['why'], 'x'.repeat(2001), '\u{1F600}'.repeat(2001)]) {
    assert.throws(() => readLedger(writeLedger(ledger([codexFinding({ detail })]))), /has a bad detail/, String(detail).slice(0, 9));
  }
  // 2000 emoji are 4000 UTF-16 units and 2000 characters: they read.
  for (const detail of ['x'.repeat(2000), '\u{1F600}'.repeat(2000)]) {
    assert.equal(readLedger(writeLedger(ledger([codexFinding({ detail })]))).findings[0].detail, detail);
  }
});

test("decide keeps a finding's detail in the ledger and in its due entry; one posted without a detail has an empty one", () => {
  const { detail, ...bare } = finding({ id: 'claude:301' });
  assert.equal(detail, '');
  const posted = [bare, codexFinding({ id: 'codex:c55:0', first_head: null, detail: 'The loop retries every status.' })];
  const review = '- [P2] Add a guard for the empty input — src/a.py:5-6\n  Nothing exercises the new branch.\nVERDICT: REGRESSION';
  const out = decide(input({ posted, lanes: { claude: claudeReviewed(), codex: codexReviewed(review, 903) } }));
  assert.deepEqual(
    out.ledger.findings.map((f) => [f.id, f.detail]),
    [
      ['claude:301', ''],
      ['codex:c55:0', 'The loop retries every status.'],
      ['codex:903.1:0', 'Nothing exercises the new branch.'],
    ]
  );
  assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 2 earlier finding(s)' });
  assert.deepEqual(
    [...out.due.claude, ...out.due.codex].map((f) => [f.id, f.detail]),
    [
      ['claude:301', ''],
      ['codex:c55:0', 'The loop retries every status.'],
    ]
  );
});

// A ledger entry without the flag the ledger sets on an explanation it cut to fit.
const uncut = ({ cut, ...f }) => f;

test("a finding already recorded takes only its explanation from this run's reading; its identity and state stay as recorded", () => {
  // The ledger's copies, their explanations cut to fit a check run (review-gate.mjs), so
  // flagged as cut, one closed and one open; this run reads the review again, whole. The
  // comment was edited since: the same item, its text line unchanged, reads with another
  // priority. Each restored entry comes back without the flag.
  const why = 'The loop retries every status, so a rejected request goes out five times.';
  const closed = codexFinding({
    id: 'codex:c55:0',
    first_head: A,
    state: 'closed',
    closed_head: A,
    evidence: 'fixed',
    rechecks: 1,
    last_rechecked_head: A,
    detail: 'The loop retri…',
    cut: true,
  });
  const open = codexFinding({ id: 'codex:c56:0', first_head: A, detail: 'The loop retri…', cut: true });
  const reread = (id) => codexFinding({ id, first_head: null, prio: 2, detail: why });
  const out = decide(input({ posted: [reread('codex:c55:0'), reread('codex:c56:0')], ledger: ledger([closed, open]) }));
  assert.deepEqual(out.ledger.findings, [
    { ...uncut(closed), detail: why },
    { ...uncut(open), detail: why },
  ]);
  assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' });
  assert.deepEqual(out.due.codex, [{ ...uncut(open), detail: why }]);
});

test("a recorded finding's explanation is refreshed only from an item with its own text line: an edit that reorders a comment's items hands no finding another item's explanation", () => {
  // A finding's id is its item's place in the comment (codexFindings), so after an edit that
  // swaps the first two items, id :0 reads the other item. Each keeps the explanation recorded
  // for it, and its flag; the third item, in its place with its text line unchanged, takes its
  // whole explanation again and comes back without the flag.
  const items = [
    ['[P1] Stop retrying on a 4xx reply — src/app.py:40-42', 'The loop retries every status, so a rejected request goes out five times.'],
    ['[P2] Add a guard for the empty input — src/a.py:5-6', 'Nothing exercises the new branch, so a break there goes unseen.'],
    ['[P2] Close the file on the error path — src/io.py:9', 'The handle leaks when the parse fails, one for each bad upload.'],
  ];
  const review = (order) => [...order.map((i) => `- ${items[i][0]}\n  ${items[i][1]}`), 'VERDICT: REGRESSION'].join('\n');
  const first = review([0, 1, 2]);
  // the ledger's copies, their explanations cut to fit a check run, so flagged
  const recorded = codexFindings(parseCodexItems(first), 'codex:c55', null, first).map((f) => ({ ...f, detail: cutDetail(f.detail, 15), cut: true }));
  assert.deepEqual(recorded.map((f) => f.detail), ['The loop retri…', 'Nothing exerci…', 'The handle lea…']);
  const edited = review([1, 0, 2]);
  const out = decide(input({ posted: codexFindings(parseCodexItems(edited), 'codex:c55', null, edited), ledger: ledger(recorded) }));
  const expected = [recorded[0], recorded[1], { ...uncut(recorded[2]), detail: items[2][1] }];
  assert.deepEqual(out.ledger.findings, expected);
  assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 3 earlier finding(s)' });
  assert.deepEqual(out.due.codex, expected);
});

test("a later comment with a recorded finding's item line never rewrites its whole explanation: the ledger and the due entry keep it", () => {
  // Recorded at B from the run's comment and result; at C a later comment carries the run's
  // marker and the same item line, with no explanation or with another.
  const review = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n  The loop sends a rejected request again, five times over.\nVERDICT: REGRESSION';
  const atB = decide(input({ posted: markedComment(review), lanes: { claude: claudeReviewed(), codex: codexReviewed(review) } }));
  const recorded = atB.ledger.findings[0];
  assert.equal(recorded.detail, 'The loop sends a rejected request again, five times over.');
  const later = {
    'no explanation': '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\nVERDICT: REGRESSION',
    'another explanation': '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n  Only the log line is wrong; the retries are by design.\nVERDICT: REGRESSION',
  };
  for (const [name, text] of Object.entries(later)) {
    const out = decide(atC({ ledger: atB.ledger, posted: [...markedComment(review), ...markedComment(text)] }));
    assert.deepEqual(out.ledger.findings, [recorded], name);
    assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' }, name);
    assert.deepEqual(out.due.codex, [recorded], name);
  }
});

test("an explanation the ledger cut to nothing comes back from the comment's item, without the flag", () => {
  const review = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n  The loop sends a rejected request again, five times over.\nVERDICT: REGRESSION';
  const atB = decide(input({ posted: markedComment(review), lanes: { claude: claudeReviewed(), codex: codexReviewed(review) } }));
  const recorded = atB.ledger.findings[0];
  const emptied = { ...atB.ledger, findings: [{ ...recorded, detail: '', cut: true }] };
  const out = decide(atC({ ledger: emptied, posted: markedComment(review) }));
  assert.deepEqual(out.ledger.findings, [recorded]);
  assert.deepEqual(out.due.codex, [recorded]);
});

test('an explanation recorded empty and not flagged, as a ledger written before findings kept one holds it, stays empty whatever a comment says', () => {
  const review = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n  The loop sends a rejected request again, five times over.\nVERDICT: REGRESSION';
  const atB = decide(input({ posted: markedComment(review), lanes: { claude: claudeReviewed(), codex: codexReviewed(review) } }));
  const emptied = { ...atB.ledger, findings: [{ ...atB.ledger.findings[0], detail: '' }] };
  const out = decide(atC({ ledger: emptied, posted: markedComment(review) }));
  assert.deepEqual(out.ledger.findings, emptied.findings);
  assert.deepEqual(out.due.codex, emptied.findings);
});

// A Codex review of one [P1] item: its explanation, when given, on the indented line below.
const P1_ITEM = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42';
const p1Review = (why) => [P1_ITEM, ...(why === undefined ? [] : [`  ${why}`]), 'VERDICT: REGRESSION'].join('\n');

// The item recorded at B from the run's comment and its result, both carrying `why`.
function recordedAtB(why) {
  const review = p1Review(why);
  return decide(input({ posted: markedComment(review), lanes: { claude: claudeReviewed(), codex: codexReviewed(review) } })).ledger;
}

test("an explanation recorded whole that ends in … is no cut: a later comment with a longer one that begins with it never replaces it", () => {
  // The reviewer's own explanation ends in an ellipsis. At C a later comment carries the run's
  // marker and the item's line, and goes on from the part before the ellipsis.
  const why = 'The loop sends the request again…';
  const atB = recordedAtB(why);
  const recorded = atB.findings[0];
  assert.equal(recorded.detail, why);
  const later = p1Review('The loop sends the request again, five times over, on every rejected reply.');
  const out = decide(atC({ ledger: atB, posted: [...markedComment(p1Review(why)), ...markedComment(later)] }));
  assert.deepEqual(out.ledger.findings, [recorded]);
  assert.deepEqual(out.due.codex, [recorded]);
});

test('an item recorded with no explanation stays without one: a later comment that gives it one restores nothing', () => {
  const atB = recordedAtB(undefined);
  const recorded = atB.findings[0];
  assert.equal(recorded.detail, '');
  const later = p1Review('The loop sends a rejected request again, five times over.');
  const out = decide(atC({ ledger: atB, posted: [...markedComment(p1Review(undefined)), ...markedComment(later)] }));
  assert.deepEqual(out.ledger.findings, [recorded]);
  assert.deepEqual(out.due.codex, [recorded]);
});

test('a flagged explanation comes back only from a longer one: a comment giving the part kept, as many characters, or the cut itself leaves it flagged', () => {
  const why = 'The loop sends a rejected request again, five times over.';
  const atB = recordedAtB(why);
  const flagged = { ...atB.findings[0], detail: cutDetail(why, 20), cut: true };
  assert.equal(flagged.detail, 'The loop sends a re…');
  for (const short of ['The loop sends a re', 'The loop sends a rej', 'The loop sends a re…']) {
    const out = decide(atC({ ledger: { ...atB, findings: [flagged] }, posted: markedComment(p1Review(short)) }));
    assert.deepEqual(out.ledger.findings, [flagged], short);
    assert.deepEqual(out.due.codex, [flagged], short);
  }
});

test('a flagged explanation never comes back from a longer one that does not begin with the part kept: it stays as recorded, flagged', () => {
  // At C a comment carrying the run's marker has the finding's own item line, and a longer
  // explanation that goes another way from the first character.
  const why = 'The loop sends a rejected request again, five times over.';
  const atB = recordedAtB(why);
  const flagged = { ...atB.findings[0], detail: cutDetail(why, 15), cut: true };
  assert.equal(flagged.detail, 'The loop sends…');
  const posted = markedComment(p1Review('A rejected request is logged once and dropped, so nothing is sent twice.'));
  assert.equal(posted[0].text, flagged.text);
  assert.ok([...posted[0].detail].length > 15);
  assert.notEqual(cutDetail(posted[0].detail, 15), flagged.detail);
  const out = decide(atC({ ledger: { ...atB, findings: [flagged] }, posted }));
  assert.deepEqual(out.ledger.findings, [flagged]);
  assert.deepEqual(out.due.codex, [flagged]);
});

test('a flagged explanation never comes back from an item with another text line, even one whose longer explanation begins with the part kept', () => {
  // An edit put another item first in the comment, so the finding's id names it now: another
  // priority, title and place, its explanation going on from the part the ledger kept.
  const why = 'The loop sends a rejected request again, five times over.';
  const atB = recordedAtB(why);
  const flagged = { ...atB.findings[0], detail: cutDetail(why, 15), cut: true };
  const edited = '- [P2] Count the retries in the log — src/app.py:44\n  The loop sends each retry unlogged, so nobody sees how often.\nVERDICT: REGRESSION';
  const posted = markedComment(edited);
  assert.equal(posted[0].id, flagged.id);
  assert.notEqual(posted[0].text, flagged.text);
  assert.ok([...posted[0].detail].length > 15);
  assert.equal(cutDetail(posted[0].detail, 15), flagged.detail);
  const out = decide(atC({ ledger: { ...atB, findings: [flagged] }, posted }));
  assert.deepEqual(out.ledger.findings, [flagged]);
  assert.deepEqual(out.due.codex, [flagged]);
});

test('a flagged explanation is measured in characters, never UTF-16 units: one whose part kept holds emoji comes back whole', () => {
  const face = String.fromCodePoint(0x1f600);
  const why = `${face.repeat(10)} The loop sends a rejected request again, five times over.`;
  const atB = recordedAtB(why);
  const whole = atB.findings[0];
  assert.equal(whole.detail, why);
  // cut at 20 characters, code points as cutDetail counts them: 30 UTF-16 units, each emoji
  // taking two
  const flagged = { ...whole, detail: cutDetail(why, 20), cut: true };
  assert.equal([...flagged.detail].length, 20);
  assert.equal(flagged.detail.length, 30);
  const out = decide(atC({ ledger: { ...atB, findings: [flagged] }, posted: markedComment(p1Review(why)) }));
  assert.deepEqual(out.ledger.findings, [whole]);
  assert.deepEqual(out.due.codex, [whole]);
});

test('once a comment restores a flagged explanation, a later comment with a longer one that begins with the part kept never rewrites it', () => {
  // Read in the comments' order: the run's own comment restores the explanation, then a later
  // one goes on otherwise from the part the ledger kept, or from the whole explanation when
  // that ends in an ellipsis of its own.
  const cases = [
    ['The loop sends a rejected request again, five times over.', 'The loop sends a request only once, so nothing here is wrong.'],
    ['The loop sends a rejected request again…', 'The loop sends a rejected request again, but only once, so nothing here is wrong.'],
  ];
  for (const [why, otherwise] of cases) {
    const atB = recordedAtB(why);
    const whole = atB.findings[0];
    const flagged = { ...whole, detail: cutDetail(why, 20), cut: true };
    const posted = [...markedComment(p1Review(why)), ...markedComment(p1Review(otherwise))];
    const out = decide(atC({ ledger: { ...atB, findings: [flagged] }, posted }));
    assert.deepEqual(out.ledger.findings, [whole], why);
    assert.deepEqual(out.due.codex, [whole], why);
  }
});

test('an explanation the ledger cut to nothing comes back from the first comment that gives one: an item without one before it restores nothing', () => {
  const why = 'The loop sends a rejected request again, five times over.';
  const atB = recordedAtB(why);
  const whole = atB.findings[0];
  const flagged = { ...whole, detail: '', cut: true };
  const posted = [...markedComment(p1Review(undefined)), ...markedComment(p1Review(why))];
  const out = decide(atC({ ledger: { ...atB, findings: [flagged] }, posted }));
  assert.deepEqual(out.ledger.findings, [whole]);
  assert.deepEqual(out.due.codex, [whole]);
});

test("on its head, the Codex run's own result sets a flagged explanation whole and drops the flag", () => {
  // no comment is read: it was deleted since
  const why = 'The loop sends a rejected request again, five times over.';
  const atB = recordedAtB(why);
  const whole = atB.findings[0];
  const flagged = { ...whole, detail: cutDetail(why, 20), cut: true };
  const out = decide(input({ ledger: { ...atB, findings: [flagged] }, lanes: { claude: claudeReviewed(), codex: codexReviewed(p1Review(why)) } }));
  assert.deepEqual(out.ledger.findings, [whole]);
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test('readLedger refuses a cut flag other than true: the ledger reads as unreadable', () => {
  for (const cut of [false, 'yes', 1, null]) {
    assert.throws(() => readLedger(writeLedger(ledger([codexFinding({ detail: 'The loop retri…', cut })]))), /has a bad cut/, String(cut));
  }
  // flagged, it reads as written; with no flag, as before
  const flagged = codexFinding({ detail: 'The loop retri…', cut: true });
  assert.deepEqual(readLedger(writeLedger(ledger([flagged]))), ledger([flagged]));
  assert.deepEqual(readLedger(writeLedger(ledger([uncut(flagged)]))), ledger([uncut(flagged)]));
});

test("mergeLedgers takes a finding's cut flag from its newest copy, and the flag's absence too", () => {
  const at = (time, over) => ledger([codexFinding(over)], { updated_at: time });
  const flagged = { detail: 'The loop retri…', cut: true };
  const whole = { detail: 'The loop retries every status.' };
  for (const [older, newer] of [
    [flagged, whole],
    [whole, flagged],
  ]) {
    const merged = mergeLedgers([at('2026-12-05T19:00:00Z', newer), at('2026-12-05T17:00:00Z', older)]);
    assert.deepEqual(merged.findings, [codexFinding(newer)], JSON.stringify(newer));
  }
});

test('mergeLedgers keeps an id present only in an older ledger', () => {
  const older = ledger([finding({ id: 'claude:1' }), finding({ id: 'claude:2' })], {
    updated_at: '2026-12-05T18:00:00Z',
  });
  const newer = ledger([finding({ id: 'claude:2', state: 'closed', closed_head: B, evidence: 'fixed' })], {
    updated_at: '2026-12-05T19:00:00Z',
  });
  assert.deepEqual(
    mergeLedgers([newer, older]),
    ledger([finding({ id: 'claude:1' }), finding({ id: 'claude:2', state: 'closed', closed_head: B, evidence: 'fixed' })], {
      updated_at: '2026-12-05T19:00:00Z',
    })
  );
});

test('mergeLedgers takes an id found in several ledgers from the latest one, whatever the order given', () => {
  const at = (time, over) => ledger([finding(over)], { updated_at: time });
  const early = at('2026-12-05T17:00:00Z', { rechecks: 1, last_rechecked_head: A });
  const late = at('2026-12-05T21:00:00Z', { rechecks: 3, last_rechecked_head: C });
  const middle = at('2026-12-05T19:00:00Z', { rechecks: 2, last_rechecked_head: B });
  const expected = at('2026-12-05T21:00:00Z', { rechecks: 3, last_rechecked_head: C });
  assert.deepEqual(mergeLedgers([early, late, middle]), expected);
  assert.deepEqual(mergeLedgers([late, middle, early]), expected);
});

test('mergeLedgers refuses ledgers of different PRs, and an empty list', () => {
  assert.throws(() => mergeLedgers([ledger(), ledger([], { pr: 8 })]), /different PRs/);
  assert.throws(() => mergeLedgers([]), /no ledgers/);
});

// ---------------------------------------------------------------- isDue, applyRecheck, reopenDropped

test('a finding raised at the current head is never due', () => {
  assert.equal(isDue(finding({ first_head: B }), B), false);
  assert.equal(isDue(finding({ first_head: A }), B), true);
  assert.equal(isDue(finding({ first_head: null }), B), true);
});

test('only open blocking findings not yet re-checked at this head are due', () => {
  assert.equal(isDue(finding({ last_rechecked_head: B, rechecks: 1 }), B), false);
  assert.equal(isDue(finding({ last_rechecked_head: A, rechecks: 1 }), B), true);
  assert.equal(isDue(finding({ state: 'closed', closed_head: A }), B), false);
  assert.equal(isDue(finding({ state: 'capped', rechecks: 5 }), B), false);
  assert.equal(isDue(codexFinding({ prio: 3, blocking: false }), B), false);
});

test('two closing runs close a finding at this head, with their evidence', () => {
  const f = finding();
  const out = applyRecheck(f, [run('fixed', 'returns on a 4xx reply'), run('obsolete', 'the loop is gone')], B);
  assert.deepEqual(
    out,
    finding({
      state: 'closed',
      closed_head: B,
      evidence: 'returns on a 4xx reply | the loop is gone',
      rechecks: 1,
      last_rechecked_head: B,
    })
  );
  assert.deepEqual(f, finding());
});

test('a split re-check stays open and is marked split', () => {
  assert.deepEqual(
    applyRecheck(finding(), [run('fixed'), run('not_fixed')], B),
    finding({ split: true, rechecks: 1, last_rechecked_head: B })
  );
});

test('a disputed re-check stays open and is marked disputed', () => {
  assert.deepEqual(
    applyRecheck(finding(), [run('disputed'), run('not_fixed')], B),
    finding({ disputed: true, rechecks: 1, last_rechecked_head: B })
  );
  assert.deepEqual(
    applyRecheck(finding(), [run('fixed'), run('disputed')], B),
    finding({ split: true, disputed: true, rechecks: 1, last_rechecked_head: B })
  );
});

test('a missing run, invalid or not_fixed never closes a finding', () => {
  assert.deepEqual(
    applyRecheck(finding(), [run('fixed')], B),
    finding({ split: true, rechecks: 1, last_rechecked_head: B })
  );
  assert.deepEqual(
    applyRecheck(finding(), [run('obsolete'), run('invalid')], B),
    finding({ split: true, rechecks: 1, last_rechecked_head: B })
  );
  assert.deepEqual(applyRecheck(finding(), [], B), finding({ rechecks: 1, last_rechecked_head: B }));
});

test('applyRecheck reads only the first two runs', () => {
  assert.deepEqual(
    applyRecheck(finding(), [run('fixed'), run('not_fixed'), run('fixed')], B),
    finding({ split: true, rechecks: 1, last_rechecked_head: B })
  );
  assert.deepEqual(
    applyRecheck(finding(), [run('fixed', 'a'), run('obsolete', 'b'), run('disputed')], B),
    finding({ state: 'closed', closed_head: B, evidence: 'a | b', rechecks: 1, last_rechecked_head: B })
  );
});

test('the fifth re-check that leaves a finding open caps it; one that closes it closes it', () => {
  const fourth = finding({ rechecks: 4, last_rechecked_head: A });
  assert.deepEqual(
    applyRecheck(fourth, [run('not_fixed'), run('fixed')], B),
    finding({ state: 'capped', split: true, rechecks: 5, last_rechecked_head: B })
  );
  assert.deepEqual(
    applyRecheck(fourth, [run('fixed', 'guarded'), run('fixed', 'guarded')], B),
    finding({ state: 'closed', closed_head: B, evidence: 'guarded', rechecks: 5, last_rechecked_head: B })
  );
});

test('applyRecheck gives back a finding that is not due unchanged', () => {
  const atHead = finding({ first_head: B });
  assert.equal(applyRecheck(atHead, [run('fixed'), run('fixed')], B), atHead);
  const capped = finding({ state: 'capped', rechecks: 5 });
  assert.equal(applyRecheck(capped, [run('fixed'), run('fixed')], B), capped);
});

test('re-check evidence is cut to 500 characters', () => {
  const out = applyRecheck(finding(), [run('fixed', 'e'.repeat(400)), run('fixed', 'f'.repeat(400))], B);
  assert.equal(out.evidence.length, 500);
  assert.equal(out.evidence, `${'e'.repeat(400)} | ${'f'.repeat(96)}…`);
});

test('reopenDropped reopens a finding closed at a non-ancestor and keeps one closed at an ancestor', () => {
  const kept = finding({ id: 'claude:1', state: 'closed', closed_head: A, evidence: 'ok', rechecks: 2, last_rechecked_head: A });
  const dropped = finding({ id: 'claude:2', state: 'closed', closed_head: C, evidence: 'ok', rechecks: 3, last_rechecked_head: C });
  const asked = [];
  const out = reopenDropped(ledger([kept, dropped]), (sha) => {
    asked.push(sha);
    return sha === A;
  });
  assert.deepEqual(out, ledger([kept, finding({ id: 'claude:2', rechecks: 3, last_rechecked_head: null })]));
  assert.deepEqual(asked, [A, C]);
  assert.equal(isDue(out.findings[1], B), true);
  // due even where the patch is the one it was last re-checked on: what closed it there is gone
  assert.equal(isDue(out.findings[1], B, (sha) => sha === C), true);
});

test('reopenDropped reopens a closed finding with no closing commit, without asking about it', () => {
  const noHead = finding({ state: 'closed', closed_head: null, evidence: 'ok', rechecks: 1, last_rechecked_head: A });
  const asked = [];
  const out = reopenDropped(ledger([noHead]), (sha) => {
    asked.push(sha);
    return true;
  });
  assert.deepEqual(out, ledger([finding({ rechecks: 1, last_rechecked_head: null })]));
  assert.deepEqual(asked, []);
});

test('a finding closed at its fifth re-check, then dropped by a force-push, comes back capped', () => {
  const closedAtFifth = finding({ state: 'closed', closed_head: C, evidence: 'ok', rechecks: 5, last_rechecked_head: C });
  const out = reopenDropped(ledger([closedAtFifth]), () => false);
  assert.deepEqual(out, ledger([finding({ state: 'capped', rechecks: 5, last_rechecked_head: null })]));
  assert.equal(isDue(out.findings[0], B), false);
  assert.deepEqual(verdict(decide(input({ ledger: out }))), {
    conclusion: 'failure',
    title: 'needs Jonathan: 1 finding(s) disputed or re-checked 5 times',
  });
});

// ---------------------------------------------------------------- decide: one test per rule

test('rule 1: a draft waits', () => {
  const out = decide(
    input({
      draft: true,
      callerFilesChanged: ['.github/workflows/review-gate.yml'],
      ledger: ledger([finding()]),
    })
  );
  assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: draft' });
  assert.deepEqual(out.due, NO_DUE);
});

test('rule 2: a PR that changes review workflow files needs Jonathan', () => {
  const out = decide(
    input({
      callerFilesChanged: ['.github/workflows/review-gate.yml', '.github/workflows/codex-review.yml'],
      depBotOnly: true,
    })
  );
  assert.deepEqual(verdict(out), {
    conclusion: 'failure',
    title: 'needs Jonathan: changes review workflow files (.github/workflows/review-gate.yml, .github/workflows/codex-review.yml)',
  });
});

test('rule 3: a dependency-bot PR with no always-review path and nothing open is skipped by design', () => {
  const lanes = { claude: skipped('claude', 'bot_pr'), codex: { state: 'none' } };
  const out = decide(input({ depBotOnly: true, lanes }));
  assert.deepEqual(verdict(out), { conclusion: 'success', title: 'skipped by design: dependency bot' });
  // a closed finding and an advisory [P3] are not open
  const closed = finding({ state: 'closed', closed_head: A, evidence: 'ok', rechecks: 1, last_rechecked_head: A });
  const p3 = codexFinding({ id: 'codex:902.1:1', prio: 3, blocking: false, first_head: A });
  assert.deepEqual(verdict(decide(input({ depBotOnly: true, lanes, ledger: ledger([closed, p3]) }))), {
    conclusion: 'success',
    title: 'skipped by design: dependency bot',
  });
});

test('rule 3: a dependency-bot PR on an always-review path or with a finding open goes on to the other rules', () => {
  const bot = (over) =>
    verdict(decide(input({ depBotOnly: true, lanes: { claude: skipped('claude', 'bot_pr'), codex: { state: 'none' } }, ...over })));
  assert.deepEqual(bot({ alwaysReviewHit: ['src/auth/login.py'] }), {
    conclusion: 'failure',
    title: 'needs Jonathan: Claude skips this pull request (bot_pr) but "src/auth/login.py" is always-review',
  });
  assert.deepEqual(bot({ ledger: ledger([finding()]) }), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' });
  const capped = finding({ state: 'capped', rechecks: 5, last_rechecked_head: A });
  assert.deepEqual(bot({ ledger: ledger([capped]), lanes: { claude: skipped('claude', 'bot_pr'), codex: codexReviewed() } }), {
    conclusion: 'failure',
    title: 'needs Jonathan: 1 finding(s) disputed or re-checked 5 times',
  });
});

test('rule 3b: a lane that skips by design while a changed path is always-review needs Jonathan, at once', () => {
  const hit = { alwaysReviewHit: ['src/auth/login.py', 'src/auth/token.py'] };
  const needs = (lane, reason) => ({
    conclusion: 'failure',
    title: `needs Jonathan: ${lane} skips this pull request (${reason}) but "src/auth/login.py" is always-review`,
  });
  const classSkip = { expected: false, reason: 'class trivial is not reviewed by Codex' };
  // Codex not expected (its caller skips the class or ignores every path): decided at once,
  // never pending, while Claude still runs or an earlier finding waits for its re-check
  const claudeRunning = decide(input({ ...hit, codexExpected: classSkip, lanes: { claude: { state: 'running' }, codex: { state: 'none' } } }));
  assert.deepEqual(verdict(claudeRunning), needs('Codex', 'class trivial is not reviewed by Codex'));
  const recheckDue = decide(
    input({ ...hit, codexExpected: classSkip, ledger: ledger([finding()]), lanes: { claude: claudeReviewed(), codex: { state: 'none' } } })
  );
  assert.deepEqual(verdict(recheckDue), needs('Codex', 'class trivial is not reviewed by Codex'));
  assert.deepEqual(recheckDue.due, NO_DUE);
  const ignored = { expected: false, reason: 'every path is ignored by Codex' };
  assert.deepEqual(
    verdict(decide(input({ ...hit, codexExpected: ignored, lanes: { claude: claudeReviewed(), codex: { state: 'none' } } }))),
    needs('Codex', 'every path is ignored by Codex')
  );
  const noReason = { expected: false };
  assert.deepEqual(
    verdict(decide(input({ ...hit, codexExpected: noReason, lanes: { claude: claudeReviewed(), codex: { state: 'error' } } }))),
    needs('Codex', 'no reason')
  );
  // a skip the lane reports, the dependency-bot one included
  const docs = { ...hit, riskClass: 'trivial' };
  assert.deepEqual(verdict(decide(input({ ...docs, lanes: { claude: skipped('claude', 'docs_only'), codex: { state: 'running' } } }))), needs('Claude', 'docs_only'));
  assert.deepEqual(verdict(decide(input({ ...hit, lanes: { claude: claudeReviewed(), codex: skipped('codex', 'cost_gate_small') } }))), needs('Codex', 'cost_gate_small'));
  assert.deepEqual(
    verdict(decide(input({ ...hit, lanes: { claude: claudeReviewed(), codex: skipped('codex', 'cost_gate_docs_tests') } }))),
    needs('Codex', 'cost_gate_docs_tests')
  );
  assert.deepEqual(
    verdict(decide(input({ ...hit, depBotOnly: true, lanes: { claude: skipped('claude', 'bot_pr'), codex: { state: 'running' } } }))),
    needs('Claude', 'bot_pr')
  );
  // shadow mode names it
  assert.deepEqual(verdict(decide(input({ ...docs, mode: 'shadow', lanes: { claude: skipped('claude', 'docs_only'), codex: codexReviewed() } }))), {
    conclusion: 'success',
    title: 'shadow, would be failure: needs Jonathan: Claude skips this pull request (docs_only) but "src/auth/login.py" is always-review',
  });
  // the path comes from the pull request, so it is JSON-quoted: one written as markdown stays one quoted string
  const odd = { alwaysReviewHit: ['config/a "b" `c`.yml'] };
  assert.deepEqual(verdict(decide(input({ ...odd, lanes: { claude: claudeReviewed(), codex: skipped('codex', 'cost_gate_small') } }))), {
    conclusion: 'failure',
    title: 'needs Jonathan: Codex skips this pull request (cost_gate_small) but "config/a \\"b\\" `c`.yml" is always-review',
  });
});

test('rule 3b: a lane that reviewed this head did not skip it, expected or not', () => {
  const hit = { alwaysReviewHit: ['src/auth/login.py'] };
  const notExpected = { expected: false, reason: 'class trivial is not reviewed by Codex' };
  assert.deepEqual(verdict(decide(input({ ...hit, codexExpected: notExpected }))), {
    conclusion: 'success',
    title: 'clean: both reviews cleared bbbbbbb',
  });
  assert.deepEqual(verdict(decide(input({ ...hit }))), { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb' });
});

test('rule 3b: a Codex lane that is done but left no readable result is no skip, so rule 6 names it', () => {
  const hit = { alwaysReviewHit: ['src/auth/login.py'] };
  const notExpected = { expected: false, reason: 'class trivial is not reviewed by Codex' };
  const judged = (codex) => verdict(decide(input({ ...hit, codexExpected: notExpected, lanes: { claude: claudeReviewed(), codex } })));
  const noResult = { conclusion: 'failure', title: 'lane error: Codex left no readable result; re-run it' };
  assert.deepEqual(judged(codexReviewed('')), noResult);
  assert.deepEqual(judged({ state: 'done', runId: 902, runAttempt: 1 }), noResult);
  // a Codex that is not expected and has not run, or ran and failed or left nothing, still skips by design
  const skips = {
    conclusion: 'failure',
    title: 'needs Jonathan: Codex skips this pull request (class trivial is not reviewed by Codex) but "src/auth/login.py" is always-review',
  };
  for (const state of ['none', 'error', 'unreadable']) assert.deepEqual(judged({ state }), skips, state);
  assert.deepEqual(judged(skipped('codex', 'cost_gate_small')), skips);
});

test('rule 4: a due finding whose lane re-check failed is a lane error', () => {
  const due = finding();
  const out = decide(input({ ledger: ledger([due]), rechecks: { claude: 'failed' } }));
  assert.deepEqual(verdict(out), {
    conclusion: 'failure',
    title: 'lane error: Claude re-check failed; the next gate run retries',
  });
  assert.deepEqual(out.due, { claude: [due], codex: [] });
});

test('rule 4: a re-check result that is not one counts as failed', () => {
  const out = decide(input({ ledger: ledger([codexFinding()]), rechecks: { codex: { schema: 2 } } }));
  assert.deepEqual(verdict(out), {
    conclusion: 'failure',
    title: 'lane error: Codex re-check failed; the next gate run retries',
  });
});

test('rule 4: a re-check result whose runs are not two runs with a status counts as failed, costing nothing', () => {
  const due = finding();
  const malformed = [null, [], [run('fixed')], [run('fixed'), null], [run('fixed'), { evidence: 'no status' }], [{ status: 3 }, run('fixed')]];
  for (const runs of malformed) {
    const out = decide(input({ ledger: ledger([due]), rechecks: { claude: recheck('claude', B, [{ id: 'claude:101', runs }]) } }));
    assert.deepEqual(
      verdict(out),
      { conclusion: 'failure', title: 'lane error: Claude re-check failed; the next gate run retries' },
      JSON.stringify(runs)
    );
    assert.deepEqual(out.ledger.findings, [due]);
  }
});

test('rule 4: due earlier findings wait for their re-check, oldest first', () => {
  const c1 = finding({ id: 'claude:1' });
  const x1 = codexFinding({ first_head: null });
  const c2 = finding({ id: 'claude:2', first_head: null });
  const fresh = finding({ id: 'claude:3', first_head: B });
  // Codex still running: the re-check comes first
  const lanes = { claude: claudeReviewed(), codex: { state: 'running' } };
  const out = decide(input({ ledger: ledger([c1, x1, c2, fresh]), lanes }));
  assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 3 earlier finding(s)' });
  assert.deepEqual(out.due, { claude: [c1, c2], codex: [x1] });
  // a lane whose re-check failed, with nothing due in that lane, changes nothing
  const otherLane = decide(input({ ledger: ledger([c1]), rechecks: { codex: 'failed' } }));
  assert.deepEqual(verdict(otherLane), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' });
  assert.deepEqual(otherLane.due, { claude: [c1], codex: [] });
});

test('rule 5: an expected lane not started or still running waits', () => {
  const codexRunning = decide(input({ lanes: { claude: claudeReviewed(), codex: { state: 'running' } } }));
  assert.deepEqual(verdict(codexRunning), { conclusion: null, title: 'waiting: Codex review' });
  assert.deepEqual(codexRunning.due, NO_DUE);
  const claudeNone = decide(input({ lanes: { claude: { state: 'none' }, codex: { state: 'error' } } }));
  assert.deepEqual(verdict(claudeNone), { conclusion: null, title: 'waiting: Claude review' });
  // Codex not expected: its lane is not waited for
  const notExpected = decide(
    input({
      codexExpected: { expected: false, reason: 'class trivial is not reviewed by Codex' },
      lanes: { claude: claudeReviewed(), codex: { state: 'none' } },
    })
  );
  assert.deepEqual(verdict(notExpected), {
    conclusion: 'success',
    title: 'skipped by design: Codex: class trivial is not reviewed by Codex',
  });
});

test('rule 6: an expected lane whose run failed, or that left no readable result, is a lane error', () => {
  const title = (lane) => ({ conclusion: 'failure', title: `lane error: ${lane} left no readable result; re-run it` });
  const failed = (lane) => ({
    conclusion: 'failure',
    title: `lane error: ${lane} run failed; re-run it if it crashed, or push a fix if it posted findings`,
  });
  const lanes = (claude, codex) => input({ lanes: { claude, codex } });
  // a run that did not conclude success: a re-run repeats a run that failed on its own findings
  assert.deepEqual(verdict(decide(lanes(claudeReviewed(), { state: 'error' }))), failed('Codex'));
  assert.deepEqual(verdict(decide(lanes({ state: 'error' }, codexReviewed()))), failed('Claude'));
  for (const conclusion of ['failure', 'timed_out', 'cancelled', 'startup_failure']) {
    assert.deepEqual(verdict(decide(lanes(claudeReviewed(), { state: 'error', conclusion }))), failed('Codex'), conclusion);
  }
  // any other conclusion is named: nothing failed, and no result came
  for (const conclusion of ['skipped', 'neutral', 'action_required', 'stale']) {
    assert.deepEqual(
      verdict(decide(lanes({ state: 'error', conclusion }, codexReviewed()))),
      { conclusion: 'failure', title: `lane error: Claude run concluded ${conclusion}, not success; see the run` },
      conclusion
    );
  }
  // a run that concluded success but left nothing the gate can read, or a state the gate doesn't know
  assert.deepEqual(verdict(decide(lanes(claudeReviewed(), { state: 'unreadable' }))), title('Codex'));
  assert.deepEqual(verdict(decide(lanes({ state: 'queued' }, codexReviewed()))), title('Claude'));
  assert.deepEqual(verdict(decide(lanes({ state: 'done', runId: 901, found: [] }, codexReviewed()))), title('Claude'));
  const noCount = { ...claudeReviewed(), result: laneResult('claude', { claimed_count: '2' }) };
  assert.deepEqual(verdict(decide(lanes(noCount, codexReviewed()))), title('Claude'));
  const missingCount = { ...claudeReviewed(), result: laneResult('claude', {}) };
  assert.deepEqual(verdict(decide(lanes(missingCount, codexReviewed()))), title('Claude'));
  assert.deepEqual(verdict(decide(lanes(claudeReviewed(), codexReviewed('')))), title('Codex'));
  assert.deepEqual(verdict(decide(lanes(claudeReviewed(), codexReviewed(' \n ')))), title('Codex'));
  // Codex not expected: a failed or unreadable run doesn't matter, but a done lane with no result still does
  const notExpected = { expected: false, reason: 'class trivial is not reviewed by Codex' };
  for (const state of ['error', 'unreadable']) {
    assert.deepEqual(
      verdict(decide(input({ codexExpected: notExpected, lanes: { claude: claudeReviewed(), codex: { state } } }))),
      { conclusion: 'success', title: 'skipped by design: Codex: class trivial is not reviewed by Codex' },
      state
    );
  }
  assert.deepEqual(
    verdict(decide(input({ codexExpected: notExpected, lanes: { claude: claudeReviewed(), codex: { state: 'done', runId: 902 } } }))),
    title('Codex')
  );
});

test('rule 6: a done Codex lane without its run id or attempt, or with another run\'s result, is a lane error', () => {
  const laneError = { conclusion: 'failure', title: 'lane error: Codex left no readable result; re-run it' };
  const p1 = P1_VERDICT;
  const reviewed = codexReviewed(p1, 902, 1);
  const cases = [
    { ...reviewed, runId: undefined },
    { ...reviewed, runAttempt: undefined },
    { ...reviewed, runAttempt: 0 },
    { ...reviewed, runId: '902' },
    { ...reviewed, runAttempt: 2 }, // the result is attempt 1's
    { ...reviewed, runId: 903 }, // the result is run 902's
    { ...skipped('codex', 'cost_gate_small'), runAttempt: undefined },
  ];
  for (const codex of cases) {
    const out = decide(input({ lanes: { claude: claudeReviewed(), codex } }));
    assert.deepEqual(verdict(out), laneError, JSON.stringify(codex));
    assert.deepEqual(out.ledger.findings, []);
  }
});

test("rule 6: a Codex review that doesn't end in the VERDICT trailer codex-verdict.mjs reads is no readable result", () => {
  const laneError = { conclusion: 'failure', title: 'lane error: Codex left no readable result; re-run it' };
  const judged = (text) => decide(input({ lanes: { claude: claudeReviewed(), codex: codexReviewed(text) } }));
  const refused = {
    "the lane's sentinel for an answer it could not extract": '(Codex produced no parseable verdict — see workflow logs)',
    'an empty answer': '',
    'prose with no trailer': 'No regressions found.',
    'a trailer that is not the last line': 'VERDICT: CLEAN\nMore prose after it.',
    'a trailer with more on its line': 'Looks fine.\nVERDICT: CLEAN, nothing found',
    'a [P1] item with no trailer': '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42',
  };
  for (const [name, text] of Object.entries(refused)) {
    const out = judged(text);
    assert.deepEqual(verdict(out), laneError, name);
    assert.deepEqual(out.ledger.findings, [], name);
  }
  // a [P1] item with its trailer is read and recorded
  const p1 = judged(P1_VERDICT);
  assert.deepEqual(verdict(p1), { conclusion: 'failure', title: 'open findings: 1' });
  assert.deepEqual(p1.ledger.findings, [codexFinding({ first_head: B })]);
  // the trailer forms codex-verdict.mjs reads: any case, marked up, padded, a final period,
  // blank lines and lone markup after it, CRLF line ends
  const clean = { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb' };
  const forms = ['VERDICT: CLEAN', 'verdict: clean', '**VERDICT: CLEAN**', '`VERDICT: CLEAN`', '__VERDICT:CLEAN__', '  VERDICT:   CLEAN   ', 'VERDICT: CLEAN.', 'VERDICT: CLEAN\n\n```\n  \n'];
  for (const trailer of forms) assert.deepEqual(verdict(judged(`Looks fine.\n${trailer}`)), clean, JSON.stringify(trailer));
  assert.deepEqual(verdict(judged('Looks fine.\r\nVERDICT: CLEAN\r\n')), clean, 'CRLF');
  assert.deepEqual(verdict(judged('Looks fine.\nVerdict: Regression')), { conclusion: 'failure', title: 'open findings: 1' });
});

test("rule 6: a CLEAN trailer is no readable result beside the lane's sentinel or a line of Codex's no-review text, unless a regression finding outranks them", () => {
  const laneError = { conclusion: 'failure', title: 'lane error: Codex left no readable result; re-run it' };
  const judged = (text) => decide(input({ lanes: { claude: claudeReviewed(), codex: codexReviewed(text) } }));
  // Codex's two fixed texts in place of a review, as codex-verdict.mjs names them
  const interrupted = 'Review was interrupted. Please re-run /review and wait for it to complete.';
  const failed = 'Reviewer failed to output a response.';
  const refused = {
    'a notice on its own line': `The tool printed a line first.\n${failed}\nVERDICT: CLEAN`,
    'the sentinel': '(Codex produced no parseable verdict — see workflow logs)\nVERDICT: CLEAN',
    'a notice and a [P1] item': `${interrupted}\n- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\nVERDICT: CLEAN`,
    // matched as codex-verdict.mjs matches a line: marks blanked, trimmed, spaces made one, any case
    'a notice in capitals, spaced and bolded': `Some text.\n  **REVIEW  WAS INTERRUPTED.  Please re-run /review and wait for it to complete.**\nVERDICT: CLEAN`,
  };
  for (const [name, text] of Object.entries(refused)) {
    const out = judged(text);
    assert.deepEqual(verdict(out), laneError, name);
    assert.deepEqual(out.ledger.findings, [], name);
  }
  // read as before: a REGRESSION trailer, a regression finding before a CLEAN one, and a notice
  // quoted inside a sentence, which is no line of its own
  assert.deepEqual(verdict(judged(`${failed}\nVERDICT: REGRESSION`)), { conclusion: 'failure', title: 'open findings: 1' });
  const outranked = judged(`${failed}\nregression: src/app.py:3 - drops the retry\nVERDICT: CLEAN`);
  assert.deepEqual(verdict(outranked), { conclusion: 'failure', title: 'open findings: 1' });
  assert.deepEqual(outranked.ledger.findings.map((f) => f.text), ['regression: src/app.py:3 - drops the retry']);
  assert.deepEqual(verdict(judged(`The log said "${failed}" once, then the review ran.\nVERDICT: CLEAN`)), {
    conclusion: 'success',
    title: 'clean: both reviews cleared bbbbbbb',
  });
});

test('decide reads a marked-up VERDICT: REGRESSION trailer as one open finding, never a pass', () => {
  for (const line of MARKED_REGRESSION) {
    const out = decide(input({ lanes: { claude: claudeReviewed(), codex: codexReviewed(`The cache key ignores the tenant.\n${line}`, 904) } }));
    assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' }, line);
    assert.deepEqual(out.ledger.findings.map((f) => [f.id, f.text.split('\n')[0]]), [['codex:904.1:v', line]], line);
  }
});

test('rule 6: a lane result for another head, pull request or lane is a lane error', () => {
  const laneError = (lane) => ({ conclusion: 'failure', title: `lane error: ${lane} left no readable result; re-run it` });
  const claudeWith = (over) => ({ ...claudeReviewed(), result: laneResult('claude', { claimed_count: 0, ...over }) });
  const codexWith = (over) => ({
    ...codexReviewed(),
    result: laneResult('codex', { verdict_text: 'VERDICT: CLEAN', run_id: 902, run_attempt: 1, ...over }),
  });
  const judged = (claude, codex) => decide(input({ lanes: { claude, codex } }));
  assert.deepEqual(verdict(judged(claudeReviewed(), codexWith({ head_sha: A }))), laneError('Codex'));
  assert.deepEqual(verdict(judged(claudeWith({ pr: 8 }), codexReviewed())), laneError('Claude'));
  assert.deepEqual(verdict(judged(claudeReviewed(), codexWith({ lane: 'claude' }))), laneError('Codex'));
  assert.deepEqual(verdict(judged(claudeWith({ schema: 2 }), codexReviewed())), laneError('Claude'));
  // a skip of another head is no skip of this one, on an always-review path too
  const oldSkip = { ...skipped('claude', 'docs_only'), result: laneResult('claude', { outcome: 'skipped', skip_reason: 'docs_only', head_sha: A }) };
  assert.deepEqual(verdict(decide(input({ alwaysReviewHit: ['src/auth/login.py'], lanes: { claude: oldSkip, codex: codexReviewed() } }))), laneError('Claude'));
  // a Codex review of another head records no findings
  const old = judged(claudeReviewed(), codexWith({ head_sha: A, verdict_text: P1_VERDICT }));
  assert.deepEqual(old.ledger.findings, []);
});

test('Codex finding ids carry the run and its attempt', () => {
  const p1 = P1_VERDICT;
  const out = decide(input({ lanes: { claude: claudeReviewed(), codex: codexReviewed(p1, 903, 2) } }));
  assert.deepEqual(out.ledger.findings, [codexFinding({ id: 'codex:903.2:0', first_head: B })]);
});

test('a re-run attempt of a Codex review records its own findings, never skipped as already recorded', () => {
  const firstAttempt = codexFinding({
    id: 'codex:903.1:0',
    prio: 3,
    blocking: false,
    where: '',
    text: 'Rename the helper',
    first_head: B,
  });
  const p1 = P1_VERDICT;
  const out = decide(input({ ledger: ledger([firstAttempt]), lanes: { claude: claudeReviewed(), codex: codexReviewed(p1, 903, 2) } }));
  assert.deepEqual(out.ledger.findings, [firstAttempt, codexFinding({ id: 'codex:903.2:0', first_head: B })]);
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test('rule 7: Claude claiming more findings than were found is a lane error', () => {
  const posted = [finding({ id: 'claude:1', first_head: B })];
  const out = decide(input({ posted, lanes: { claude: claudeReviewed(3, ['claude:1', 'claude:1']), codex: codexReviewed() } }));
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'lane error: Claude claimed 3 findings, found 1' });
});

test('rule 7: only found ids recorded as Claude findings count', () => {
  const posted = [finding({ id: 'claude:1', first_head: B })];
  const codex = codexReviewed(P1_VERDICT);
  const out = decide(input({ posted, lanes: { claude: claudeReviewed(2, ['claude:1', 'claude:5', 'codex:902.1:0']), codex } }));
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'lane error: Claude claimed 2 findings, found 1' });
  const nonePosted = decide(input({ lanes: { claude: claudeReviewed(1, ['claude:5']), codex: codexReviewed() } }));
  assert.deepEqual(verdict(nonePosted), { conclusion: 'failure', title: 'lane error: Claude claimed 1 findings, found 0' });
});

// A run that wrote a finding that blocks (`wrote_blocking`, review-gate-lane.mjs) has one on the
// pull request, whatever its count says: the count can add up with minor ones in its place.
const LOST_BLOCKING = 'lane error: Claude wrote a finding that blocks, but this run posted none; re-run it';

function claudeWrote(wrote, claimed, found) {
  const lane = claudeReviewed(claimed, found);
  return { ...lane, result: { ...lane.result, wrote_blocking: wrote } };
}

test('rule 7: minor findings never stand in for a blocking one that Claude wrote and that is not on the pull request', () => {
  const minor = (id, prio = 2) => finding({ id, prio, text: 'A finding.', first_head: B });
  const run = (claude, posted) => decide(input({ posted, lanes: { claude, codex: codexReviewed() } }));
  for (const [claude, posted] of [
    [claudeWrote(true, 1, ['claude:1', 'claude:2']), [minor('claude:1'), minor('claude:2', 3)]], // the count adds up
    [claudeWrote(true, 2, ['claude:1', 'claude:2']), [minor('claude:1'), minor('claude:2')]], // it counts what landed
    [claudeWrote(true, 0, []), []], // "No issues found", after the one comment failed
  ]) {
    const out = run(claude, posted);
    assert.deepEqual(verdict(out), { conclusion: 'failure', title: LOST_BLOCKING });
    assert.deepEqual(
      out.reviews.lanes.claude,
      laneEntry('error', 'claimed_not_found', { state: 'done', run_id: 901, run_attempt: 1, head_sha: B })
    );
  }
  // it is there: an open finding, not a lane error
  const there = [minor('claude:1'), minor('claude:2', 1)];
  assert.deepEqual(verdict(run(claudeWrote(true, 2, ['claude:1', 'claude:2']), there)), {
    conclusion: 'failure',
    title: 'open findings: 1',
  });
  // one with no severity, or one closed since, is there too
  assert.deepEqual(verdict(run(claudeWrote(true, 1, ['claude:1']), [minor('claude:1', null)])), {
    conclusion: 'failure',
    title: 'open findings: 1',
  });
  const closed = finding({ id: 'claude:1', prio: 1, first_head: B, state: 'closed', closed_head: B, evidence: 'ok' });
  const lanes = { claude: claudeWrote(true, 1, ['claude:1']), codex: codexReviewed() };
  assert.equal(decide(input({ ledger: ledger([closed]), lanes })).conclusion, 'success');
  // there, but not this run's: another run's finding doesn't stand in for it either
  assert.deepEqual(verdict(run(claudeWrote(true, 1, ['claude:1']), there)), { conclusion: 'failure', title: LOST_BLOCKING });
  // it wrote minor ones only, or comes from a workflow that doesn't say (one older than the severities)
  for (const claude of [claudeWrote(false, 1, ['claude:1']), claudeReviewed(1, ['claude:1'])]) {
    assert.deepEqual(verdict(run(claude, [minor('claude:1')])), {
      conclusion: 'success',
      title: 'clean: both reviews cleared bbbbbbb',
    });
  }
});

test('rule 7: a Claude result whose wrote_blocking is no boolean is no readable result', () => {
  for (const wrote of [null, 'true', 1, {}]) {
    const out = decide(input({ lanes: { claude: claudeWrote(wrote, 0, []), codex: codexReviewed() } }));
    assert.deepEqual(
      verdict(out),
      { conclusion: 'failure', title: 'lane error: Claude left no readable result; re-run it' },
      JSON.stringify(wrote)
    );
  }
});

test('rule 6 comes before rule 7: an unreadable lane is named before a short Claude count', () => {
  const out = decide(input({ lanes: { claude: claudeReviewed(2, []), codex: codexReviewed('') } }));
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'lane error: Codex left no readable result; re-run it' });
});

test('rule 6: a Codex expectation that is not a boolean is a lane error, never a pass without Codex', () => {
  const unreadable = { conclusion: 'failure', title: 'lane error: Codex expectation unreadable' };
  const unknowns = [
    { reason: 'class standard is reviewed by Codex' }, // no expected at all
    { expected: 'true', reason: 'class standard is reviewed by Codex' },
    { expected: 1, reason: 'class standard is reviewed by Codex' },
    { expected: null, reason: 'class standard is reviewed by Codex' },
    undefined, // no codexExpected at all
  ];
  for (const codexExpected of unknowns) {
    const shown = JSON.stringify(codexExpected) ?? 'undefined';
    // both lanes reviewed this head clean
    assert.deepEqual(verdict(decide(input({ codexExpected }))), unreadable, shown);
    // Codex not started or still running: not waited for as if expected, nor passed as not expected
    for (const codex of [{ state: 'none' }, { state: 'running' }]) {
      assert.deepEqual(verdict(decide(input({ codexExpected, lanes: { claude: claudeReviewed(), codex } }))), unreadable, shown);
    }
    // on an always-review path it is the same lane error, not a skip by design
    const hit = { alwaysReviewHit: ['src/auth/login.py'], codexExpected, lanes: { claude: claudeReviewed(), codex: { state: 'none' } } };
    assert.deepEqual(verdict(decide(input(hit))), unreadable, shown);
    assert.deepEqual(verdict(decide(input({ ...hit, mode: 'shadow' }))), {
      conclusion: 'success',
      title: 'shadow, would be failure: lane error: Codex expectation unreadable',
    });
  }
  // the rules before rule 6 still come first: a draft waits, and a due re-check waits
  assert.deepEqual(verdict(decide(input({ draft: true, codexExpected: {} }))), { conclusion: null, title: 'waiting: draft' });
  const due = decide(input({ codexExpected: {}, ledger: ledger([finding()]) }));
  assert.deepEqual(verdict(due), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' });
  // a boolean on either side still reads as before
  assert.deepEqual(verdict(decide(input({ codexExpected: { expected: true, reason: 'class standard is reviewed by Codex' } }))), {
    conclusion: 'success',
    title: 'clean: both reviews cleared bbbbbbb',
  });
});

test('rule 8: a skip that is not allowed is a lane error', () => {
  const title = (text) => ({ conclusion: 'failure', title: `lane error: ${text}` });
  const lanes = (claude, codex, over = {}) => verdict(decide(input({ lanes: { claude, codex }, ...over })));
  assert.deepEqual(lanes(skipped('claude', 'bot_pr'), codexReviewed()), title('Claude skipped (bot_pr)'));
  assert.deepEqual(lanes(skipped('claude', 'cost_gate_small'), codexReviewed()), title('Claude skipped (cost_gate_small)'));
  assert.deepEqual(lanes(claudeReviewed(), skipped('codex', 'docs_only')), title('Codex skipped (docs_only)'));
  assert.deepEqual(lanes(claudeReviewed(), skipped('codex', null)), title('Codex skipped (no reason)'));
  // a skip outside its lane's list is no skip by design: a lane error on an always-review path too
  assert.deepEqual(
    lanes(skipped('claude', 'cost_gate_small'), codexReviewed(), { alwaysReviewHit: ['src/auth/login.py'] }),
    title('Claude skipped (cost_gate_small)')
  );
});

test('rule 8: a bot_pr skip on a dependency-bot PR passes, and the open findings still count', () => {
  const out = decide(
    input({
      depBotOnly: true,
      ledger: ledger([finding({ first_head: B })]),
      lanes: { claude: skipped('claude', 'bot_pr'), codex: codexReviewed() },
    })
  );
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test("rule 8: Claude's docs_only skip passes only when the gate's own class for the PR is trivial", () => {
  const docsOnly = (over) => verdict(decide(input({ lanes: { claude: skipped('claude', 'docs_only'), codex: codexReviewed() }, ...over })));
  const needs = (cls) => ({ conclusion: 'failure', title: `needs Jonathan: Claude skipped review as docs only, but the change is class ${cls}` });
  // src/app.py is class standard: the lane's word can't make it docs only, and a re-run repeats the skip
  assert.deepEqual(docsOnly({ riskClass: 'standard' }), needs('standard'));
  assert.deepEqual(docsOnly({ riskClass: 'safe_test' }), needs('safe_test'));
  assert.deepEqual(docsOnly({ riskClass: 'trivial' }), { conclusion: 'success', title: 'skipped by design: Claude: docs_only' });
  // a class that is missing, or not one of classify.mjs's, refuses the skip
  for (const riskClass of [undefined, null, '', 'Trivial', 'docs', 7]) assert.deepEqual(docsOnly({ riskClass }), needs('unknown'), String(riskClass));
  // before open findings, as every refused skip (rules 9 and 10)
  assert.deepEqual(docsOnly({ riskClass: 'standard', ledger: ledger([finding({ first_head: B })]) }), needs('standard'));
  // the class decides docs_only alone: bot_pr still turns on the dependency-bot check
  const botPr = { lanes: { claude: skipped('claude', 'bot_pr'), codex: codexReviewed() }, depBotOnly: true, ledger: ledger([finding({ first_head: B })]) };
  assert.deepEqual(verdict(decide(input({ ...botPr, riskClass: undefined }))), { conclusion: 'failure', title: 'open findings: 1' });
});

test('rule 8 comes before rules 9 and 10: a refused skip with findings open is a lane error', () => {
  const open = finding({ first_head: B });
  const capped = finding({ id: 'claude:2', state: 'capped', rechecks: 5, last_rechecked_head: B });
  const out = decide(input({ ledger: ledger([open, capped]), lanes: { claude: skipped('claude', 'cost_gate_small'), codex: codexReviewed() } }));
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'lane error: Claude skipped (cost_gate_small)' });
});

test('rule 9: a disputed or capped finding needs Jonathan', () => {
  const disputed = finding({ id: 'claude:1', disputed: true, rechecks: 1, last_rechecked_head: B });
  const capped = codexFinding({ state: 'capped', rechecks: 5, last_rechecked_head: B });
  const open = finding({ id: 'claude:3', first_head: B });
  const out = decide(input({ ledger: ledger([disputed, capped, open]) }));
  assert.deepEqual(verdict(out), {
    conclusion: 'failure',
    title: 'needs Jonathan: 2 finding(s) disputed or re-checked 5 times',
  });
});

test('rule 10: an open blocking finding fails, marked when its re-check split', () => {
  const fresh = finding({ id: 'claude:1', first_head: B });
  assert.deepEqual(verdict(decide(input({ ledger: ledger([fresh]) }))), {
    conclusion: 'failure',
    title: 'open findings: 1',
  });
  const split = codexFinding({ split: true, rechecks: 1, last_rechecked_head: B });
  assert.deepEqual(verdict(decide(input({ ledger: ledger([fresh, split]) }))), {
    conclusion: 'failure',
    title: 'open findings: 2 (re-check split)',
  });
});

test('rule 11: both reviews clean pass, naming the head', () => {
  const out = decide(input({ ledger: ledger([codexFinding({ prio: 3, blocking: false, first_head: B })]) }));
  assert.deepEqual(verdict(out), { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb' });
  assert.deepEqual(out.due, NO_DUE);
});

test('rule 11: an allowed skip passes, skipped by design, with its reason', () => {
  const pass = (claude, codex, over = {}) => verdict(decide(input({ lanes: { claude, codex }, ...over })));
  const docs = { riskClass: 'trivial' };
  assert.deepEqual(pass(skipped('claude', 'docs_only'), codexReviewed(), docs), {
    conclusion: 'success',
    title: 'skipped by design: Claude: docs_only',
  });
  assert.deepEqual(pass(claudeReviewed(), skipped('codex', 'cost_gate_small')), {
    conclusion: 'success',
    title: 'skipped by design: Codex: cost_gate_small',
  });
  assert.deepEqual(pass(skipped('claude', 'docs_only'), skipped('codex', 'cost_gate_docs_tests'), docs), {
    conclusion: 'success',
    title: 'skipped by design: Claude: docs_only; Codex: cost_gate_docs_tests',
  });
  assert.deepEqual(
    pass(claudeReviewed(), { state: 'none' }, { codexExpected: { expected: false, reason: 'every path is ignored by Codex' } }),
    { conclusion: 'success', title: 'skipped by design: Codex: every path is ignored by Codex' }
  );
});

test('rule 11: a Codex that was not expected but reviewed this head passes clean', () => {
  const notExpected = { expected: false, reason: 'class trivial is not reviewed by Codex' };
  assert.deepEqual(verdict(decide(input({ codexExpected: notExpected }))), {
    conclusion: 'success',
    title: 'clean: both reviews cleared bbbbbbb',
  });
  assert.deepEqual(
    verdict(decide(input({ codexExpected: { expected: false }, lanes: { claude: claudeReviewed(), codex: { state: 'none' } } }))),
    { conclusion: 'success', title: 'skipped by design: Codex: no reason' }
  );
});

test('shadow mode passes and names the result it would have had', () => {
  const shadow = (over) => verdict(decide(input({ mode: 'shadow', ...over })));
  assert.deepEqual(shadow({ draft: true }), { conclusion: 'success', title: 'shadow, would be pending: waiting: draft' });
  assert.deepEqual(shadow({ ledger: ledger([finding({ first_head: B })]) }), {
    conclusion: 'success',
    title: 'shadow, would be failure: open findings: 1',
  });
  assert.deepEqual(shadow({}), {
    conclusion: 'success',
    title: 'shadow, would be success: clean: both reviews cleared bbbbbbb',
  });
  const due = decide(input({ mode: 'shadow', ledger: ledger([finding()]) }));
  assert.deepEqual(due.due, { claude: [finding()], codex: [] });
});

test('a PR that changes other workflow or action files never passes: a would-be success needs Jonathan, naming them', () => {
  const judged = (over) => decide(input({ workflowFilesChanged: ['.github/workflows/new.yml'], ...over }));
  const out = judged({});
  assert.deepEqual(verdict(out), {
    conclusion: 'failure',
    title: 'needs Jonathan: changes workflow files (".github/workflows/new.yml"); clean: both reviews cleared bbbbbbb',
  });
  assert.ok(out.summary.startsWith(`\` ${out.title} \`\n`), out.summary);
  // the path comes from the pull request, so it is JSON-quoted
  assert.deepEqual(verdict(judged({ workflowFilesChanged: ['.github/actions/a "b"/*x*.yml'] })), {
    conclusion: 'failure',
    title: 'needs Jonathan: changes workflow files (".github/actions/a \\"b\\"/*x*.yml"); clean: both reviews cleared bbbbbbb',
  });
  const three = ['.github/workflows/a.yml', '.github/actions/x/action.yml', '.github/workflows/b.yml'];
  assert.deepEqual(verdict(judged({ workflowFilesChanged: three })), {
    conclusion: 'failure',
    title: 'needs Jonathan: changes workflow files (".github/workflows/a.yml", +2 more); clean: both reviews cleared bbbbbbb',
  });
  // every success: a skip by design, the dependency-bot pass
  assert.deepEqual(verdict(judged({ codexExpected: { expected: false, reason: 'not run for class trivial' }, lanes: { claude: claudeReviewed(), codex: { state: 'none' } } })), {
    conclusion: 'failure',
    title: 'needs Jonathan: changes workflow files (".github/workflows/new.yml"); skipped by design: Codex: not run for class trivial',
  });
  assert.deepEqual(verdict(judged({ depBotOnly: true, lanes: {} })), {
    conclusion: 'failure',
    title: 'needs Jonathan: changes workflow files (".github/workflows/new.yml"); skipped by design: dependency bot',
  });
  // pending and failure stay as they are
  assert.deepEqual(verdict(judged({ draft: true })), { conclusion: null, title: 'waiting: draft' });
  assert.deepEqual(verdict(judged({ ledger: ledger([finding({ first_head: B })]) })), { conclusion: 'failure', title: 'open findings: 1' });
  // shadow mode names the failure it would be
  assert.deepEqual(verdict(judged({ mode: 'shadow' })), {
    conclusion: 'success',
    title: 'shadow, would be failure: needs Jonathan: changes workflow files (".github/workflows/new.yml"); clean: both reviews cleared bbbbbbb',
  });
  // a list the caller didn't give fails the run (held), never a pass
  assert.throws(() => decide(input({ workflowFilesChanged: undefined })), /workflowFilesChanged/);
});

// ---------------------------------------------------------------- decide: the ledger

test('decide adds posted findings, then the current Codex verdict, keeping recorded ids as they are', () => {
  const recorded = finding({ id: 'claude:101', first_head: B });
  const posted = [
    finding({ id: 'claude:101', first_head: B, text: 'An edited copy of the comment.' }),
    finding({ id: 'claude:202', first_head: B, text: 'Second finding.' }),
  ];
  const verdictText = [
    '- [P2] Add a guard for the empty input — src/a.py:5-6',
    '- [P3] Rename the helper — src/u.py:1-1',
    'regression: src/b.py:2 - drops the header',
    'VERDICT: REGRESSION',
  ].join('\n');
  const given = input({
    ledger: ledger([recorded], { updated_at: '2026-12-05T19:00:00Z' }),
    posted,
    lanes: { claude: claudeReviewed(2, ['claude:101', 'claude:202']), codex: codexReviewed(verdictText, 903) },
  });
  const before = structuredClone(given);
  const out = decide(given);
  assert.deepEqual(out.ledger, {
    lanes: {},
    v: 1,
    pr: 7,
    updated_at: '2026-12-05T19:00:00Z',
    findings: [
      recorded,
      finding({ id: 'claude:202', first_head: B, text: 'Second finding.' }),
      codexFinding({
        id: 'codex:903.1:0',
        prio: 2,
        where: 'src/a.py:5-6',
        text: 'Add a guard for the empty input — src/a.py:5-6',
        first_head: B,
      }),
      codexFinding({
        id: 'codex:903.1:1',
        prio: 3,
        blocking: false,
        where: 'src/u.py:1-1',
        text: 'Rename the helper — src/u.py:1-1',
        first_head: B,
      }),
      codexFinding({ id: 'codex:903.1:r0', prio: null, where: 'src/b.py:2', text: 'regression: src/b.py:2 - drops the header', first_head: B }),
    ],
  });
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 4' });
  assert.deepEqual(given, before);
});

test("a Codex run's own result replaces an entry at one of its ids that isn't the same finding, whether this run's comments or the ledger hold it", () => {
  // Every workflow's job token posts as github-actions[bot], so a comment carrying run 902's
  // marker can be another workflow's: posted before the run's own, it puts a [P3] at the place
  // where the run's result holds its [P1]. The result is the run's own; its finding stands.
  const tidy = codexFinding({ prio: 3, blocking: false, where: 'src/x.py:1', text: 'Tidy a name — src/x.py:1', first_head: B });
  const lanes = { claude: claudeReviewed(), codex: codexReviewed(P1_VERDICT) };
  const cases = { 'posted, read in this gate run': { posted: [tidy] }, 'recorded by an earlier gate run': { ledger: ledger([tidy]) } };
  for (const [name, over] of Object.entries(cases)) {
    const out = decide(input({ ...over, lanes }));
    assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' }, name);
    assert.deepEqual(out.ledger.findings, [codexFinding({ first_head: B })], name);
  }
});

test("a comment that copies the run's item line at another priority is another finding: the run's result replaces it", () => {
  // posted before the run's own comment, with run 902's marker; the result holds the [P1]
  const copy = P1_VERDICT.replace('[P1]', '[P3]').replace('REGRESSION', 'CLEAN');
  const out = decide(input({ posted: markedComment(copy), lanes: { claude: claudeReviewed(), codex: codexReviewed(P1_VERDICT) } }));
  assert.deepEqual(out.ledger.findings, [codexFinding({ first_head: B })]);
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test("a comment that copies the run's item line with a marker naming another head is another finding: the run's result replaces it", () => {
  // the marker names head A, so the comment's finding was first seen there; the result is B's
  const out = decide(input({ posted: markedComment(P1_VERDICT, A), lanes: { claude: claudeReviewed(), codex: codexReviewed(P1_VERDICT) } }));
  assert.deepEqual(out.ledger.findings, [codexFinding({ first_head: B })]);
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test("the same finding, read from a Codex comment and from its run's own result, stays one finding with its state and re-check count, a lone verdict included", () => {
  // Each was recorded from the run's comment at B, re-checked at a later head C, and the pull
  // request was pushed back to B, where the gate reads the run's result again.
  const item = codexFinding({ first_head: B, rechecks: 2, last_rechecked_head: C, split: true });
  const items = decide(input({ ledger: ledger([item]), lanes: { claude: claudeReviewed(), codex: codexReviewed(P1_VERDICT) } }));
  assert.deepEqual(items.ledger.findings, [item]);
  assert.deepEqual(verdict(items), { conclusion: 'failure', title: 'open findings: 1 (re-check split)' });
  // A lone verdict's finding is its verdict line, then the review it was read from: the
  // comment's body here, the run's verdict_text in its result. Only the first line is the same,
  // so the result's text replaces the comment's, and the state and re-check count stay.
  const review = 'The change breaks the retry contract for every caller.\nVERDICT: REGRESSION';
  const body = `### Codex review\n\n${review}\n\n<sub>Model: \`example-model\`</sub>`;
  const [fromComment] = codexFindings(parseCodexItems(body), 'codex:902.1', B, body);
  assert.equal(fromComment.id, 'codex:902.1:v');
  const lone = { ...fromComment, rechecks: 1, last_rechecked_head: C };
  const verdicts = decide(input({ ledger: ledger([lone]), lanes: { claude: claudeReviewed(), codex: codexReviewed(review) } }));
  assert.deepEqual(verdicts.ledger.findings, [{ ...lone, text: `VERDICT: REGRESSION\n\n${review}` }]);
});

test("a lone verdict's reasoning is the run's own result's, whatever a comment with its marker says: at its head and in the re-check at the next", () => {
  const review = 'The change drops the cap on retries, so a caller loops on every 5xx reply.\nVERDICT: REGRESSION';
  const fromResult = `VERDICT: REGRESSION\n\n${review}`;
  const cases = {
    // another workflow's comment with run 902's marker, posted before the run's own
    'a comment posted before the run': [
      ...markedComment('Only a word in the docs changed; the finding is fixed once the docs say so.\nVERDICT: REGRESSION'),
      ...markedComment(review),
    ],
    // the run's own comment, edited before any gate run read it
    "the run's comment, edited": markedComment('Nothing but the docs changed.\nVERDICT: REGRESSION'),
  };
  for (const [name, posted] of Object.entries(cases)) {
    const atB = decide(input({ posted, lanes: { claude: claudeReviewed(), codex: codexReviewed(review) } }));
    const lone = atB.ledger.findings.find((f) => f.id === 'codex:902.1:v');
    assert.equal(lone.text, fromResult, name);
    assert.deepEqual(verdict(atB), { conclusion: 'failure', title: 'open findings: 1' }, name);
    const next = decide(atC({ ledger: atB.ledger, posted }));
    assert.deepEqual(next.due.codex.map((f) => [f.id, f.text]), [['codex:902.1:v', fromResult]], name);
  }
});

test("a Codex item's explanation is the run's own result's, whatever a comment with its marker says: at its head and in the re-check at the next", () => {
  const review = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n  The loop sends a rejected request again, five times over.\nVERDICT: REGRESSION';
  const other = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n  Only the log line is wrong; the retries are by design.\nVERDICT: REGRESSION';
  const fromResult = 'The loop sends a rejected request again, five times over.';
  const cases = {
    // another workflow's comment with run 902's marker, posted before the run's own
    'a comment posted before the run': [...markedComment(other), ...markedComment(review)],
    // the run's own comment, edited before any gate run read it
    "the run's comment, edited": markedComment(other),
  };
  for (const [name, posted] of Object.entries(cases)) {
    const atB = decide(input({ posted, lanes: { claude: claudeReviewed(), codex: codexReviewed(review) } }));
    assert.deepEqual(atB.ledger.findings.map((f) => [f.id, f.detail]), [['codex:902.1:0', fromResult]], name);
    assert.deepEqual(verdict(atB), { conclusion: 'failure', title: 'open findings: 1' }, name);
    const next = decide(atC({ ledger: atB.ledger, posted }));
    assert.deepEqual(next.due.codex.map((f) => [f.id, f.detail]), [['codex:902.1:0', fromResult]], name);
  }
});

test("whether a [P2] blocks is the run's own result's to say, whatever explanation a comment with its marker gives it, or an earlier gate run recorded", () => {
  // the explanation decides it: one that says test makes this title a test request
  const review = (why) => `- [P2] Assert the row is locked — src/app.py:40-42\n  ${why}\nVERDICT: REGRESSION`;
  const problem = review('Two workers write it at once.');
  const request = review('Two workers write it at once, and no test covers it.');
  const lanes = (codex) => ({ claude: claudeReviewed(), codex });
  for (const [own, other, blocking] of [
    [problem, request, true],
    [request, problem, false],
  ]) {
    const early = decide(input({ posted: markedComment(other), lanes: lanes({ state: 'running' }) }));
    assert.deepEqual(early.ledger.findings.map((f) => [f.id, f.blocking]), [['codex:902.1:0', !blocking]]);
    const cases = {
      'a comment posted before the run': { posted: [...markedComment(other), ...markedComment(own)] },
      "the run's comment, edited": { posted: markedComment(other) },
      'recorded before the run ended': { posted: markedComment(other), ledger: early.ledger },
    };
    for (const [name, over] of Object.entries(cases)) {
      const out = decide(input({ ...over, lanes: lanes(codexReviewed(own)) }));
      assert.deepEqual(out.ledger.findings.map((f) => [f.id, f.blocking]), [['codex:902.1:0', blocking]], name);
      assert.equal(out.conclusion, blocking ? 'failure' : 'success', name);
    }
  }
});

test('decide makes a lone VERDICT: REGRESSION on the current head an open finding carrying the review', () => {
  const out = decide(input({ lanes: { claude: claudeReviewed(), codex: codexReviewed('Some prose.\nVERDICT: REGRESSION', 904) } }));
  assert.deepEqual(out.ledger.findings, [
    codexFinding({
      id: 'codex:904.1:v',
      prio: null,
      where: '',
      text: 'VERDICT: REGRESSION\n\nSome prose.\nVERDICT: REGRESSION',
      first_head: B,
    }),
  ]);
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
  // the summary row shows the verdict line
  assert.ok(
    out.summary.includes(
      '| open | Codex | — |  | ` VERDICT: REGRESSION — why: its review may tell of a problem that no other row names, so read it whole before accepting this ` | `/accept-finding codex:904.1:v 3355dc6f964b` |'
    ),
    out.summary
  );
});

test('decide refuses a posted finding it cannot record, rather than return a ledger it cannot read back', () => {
  assert.throws(() => decide(input({ posted: [{ lane: 'claude', text: 'x', first_head: B }] })), /has a bad id/);
  assert.throws(() => decide(input({ posted: [finding({ lane: 'other' })] })), /has a bad lane/);
  assert.throws(() => decide(input({ posted: [finding({ prio: 7 })] })), /has a bad prio/);
  assert.throws(() => decide(input({ posted: [finding({ text: 42 })] })), /has a bad text/);
  assert.throws(() => decide(input({ posted: [finding({ first_head: 7 })] })), /has a bad first_head/);
  // the caller stamps updated_at after decide, so a ledger not stamped yet is no problem
  assert.deepEqual(verdict(decide(input({ ledger: ledger([], { updated_at: null }) }))), {
    conclusion: 'success',
    title: `clean: both reviews cleared ${B.slice(0, 7)}`,
  });
});

test("a recorded finding missing from this run's comments stays open", () => {
  const recorded = finding({ rechecks: 1, last_rechecked_head: B });
  const out = decide(input({ ledger: ledger([recorded]), posted: [] }));
  assert.deepEqual(out.ledger.findings, [recorded]);
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test('Codex no longer expected with a Codex finding open: due at each new head, open until two closing runs', () => {
  const notExpected = { expected: false, reason: 'class trivial is not reviewed by Codex' };
  const base = { codexExpected: notExpected, lanes: { claude: claudeReviewed(), codex: { state: 'none' } } };
  const open = codexFinding({ first_head: A });
  const first = decide(input({ ...base, ledger: ledger([open]) }));
  assert.deepEqual(verdict(first), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' });
  assert.deepEqual(first.due, { claude: [], codex: [open] });
  const split = decide(
    input({
      ...base,
      ledger: first.ledger,
      rechecks: { codex: recheck('codex', B, [{ id: open.id, finding: open, runs: [run('fixed'), run('not_fixed')] }]) },
    })
  );
  assert.deepEqual(verdict(split), { conclusion: 'failure', title: 'open findings: 1 (re-check split)' });
  const baseAtC = { ...base, headSha: C, lanes: { claude: claudeReviewed(0, [], C), codex: { state: 'none' } } };
  const atC = decide(input({ ...baseAtC, ledger: split.ledger }));
  assert.deepEqual(verdict(atC), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' });
  const closed = decide(
    input({
      ...baseAtC,
      ledger: split.ledger,
      rechecks: {
        codex: recheck('codex', C, [{ id: open.id, finding: open, runs: [run('fixed', 'returns on 4xx'), run('fixed', 'returns on 4xx')] }]),
      },
    })
  );
  assert.deepEqual(verdict(closed), {
    conclusion: 'success',
    title: 'skipped by design: Codex: class trivial is not reviewed by Codex',
  });
  assert.deepEqual(closed.ledger.findings, [
    codexFinding({
      first_head: A,
      state: 'closed',
      closed_head: C,
      evidence: 'returns on 4xx',
      rechecks: 2,
      last_rechecked_head: C,
    }),
  ]);
});

test('the same RecheckResult applied twice changes nothing the second time', () => {
  const rechecks = { claude: recheck('claude', B, [{ id: 'claude:101', runs: [run('fixed'), run('not_fixed')] }]) };
  const once = decide(input({ ledger: ledger([finding()]), rechecks }));
  assert.deepEqual(once.ledger.findings, [finding({ split: true, rechecks: 1, last_rechecked_head: B })]);
  const twice = decide(input({ ledger: once.ledger, rechecks }));
  assert.deepEqual(twice, once);
});

test('a re-check result for another head, lane or finding changes nothing', () => {
  const l = ledger([finding(), codexFinding()]);
  const closing = [run('fixed'), run('fixed')];
  const out = decide(
    input({
      ledger: l,
      rechecks: {
        claude: recheck('claude', C, [{ id: 'claude:101', runs: closing }]),
        codex: recheck('codex', B, [
          { id: 'claude:101', finding: finding(), runs: closing },
          { id: 'codex:999:0', finding: codexFinding({ id: 'codex:999:0' }), runs: closing },
        ]),
      },
    })
  );
  assert.deepEqual(out.ledger, { ...l, lanes: {} });
  assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 2 earlier finding(s)' });
});

// What the summary says while a finding is held.
const LET_GO =
  "To let one finding go, topcoder1 posts the line that ends its row as a comment on the pull request, with nothing before it and, if wanted, a reason after it. An edited or hidden comment, or one an app posts for him, doesn't count. The gate's next run reads it: as a rule within three hours, or at once after an edit to the pull request's description. Deleting the comment takes it back from the gate's next run on; a pass stands until then.";

test('the summary lists every finding: open, advisory P3 and closed with its commit and evidence', () => {
  const l = ledger([
    finding({ id: 'claude:303', state: 'closed', closed_head: B, evidence: 'returns on a 4xx reply', rechecks: 1, last_rechecked_head: B }),
    codexFinding({ id: 'codex:902.1:1', prio: 3, blocking: false, where: 'src/u.py:1-1', text: 'Rename the helper | <b>now</b>', first_head: B }),
    finding({ id: 'claude:101', first_head: B, text: 'First line.\nSecond line.' }),
    codexFinding({ rechecks: 2, split: true, last_rechecked_head: B }),
  ]);
  const listed = decide(input({ ledger: l }));
  assert.equal(
    listed.summary,
    [
      '` open findings: 2 (re-check split) `',
      '',
      'Reviews on bbbbbbb: Claude reviewed; Codex reviewed.',
      '',
      'Findings by severity: 0 P0, 1 P1, 0 P2, 1 P3, 2 with none.',
      '',
      '| State | Lane | Priority | Where | Finding | Evidence |',
      '| --- | --- | --- | --- | --- | --- |',
      '| open | Claude | — | ` src/app.py:12 ` | ` First line. ` | `/accept-finding claude:101 9932452e3ccf` |',
      '| open, re-checked 2, split | Codex | P1 | ` src/app.py:40-42 ` | ` Stop retrying on a 4xx reply — src/app.py:40-42 ` | `/accept-finding codex:902.1:0 8ab5293fe903` |',
      '| advisory | Codex | P3 | ` src/u.py:1-1 ` | ` Rename the helper \\| \\<b>now\\</b> ` |  |',
      '| closed at bbbbbbb | Claude | — | ` src/app.py:12 ` | ` The retry loop never stops on a 4xx reply. ` | ` returns on a 4xx reply ` |',
      '',
      LET_GO,
      '',
      writeReviews(listed.reviews),
    ].join('\n')
  );
  const clean = decide(input());
  assert.equal(
    clean.summary,
    `\` clean: both reviews cleared bbbbbbb \`\n\nReviews on bbbbbbb: Claude reviewed; Codex reviewed.\n\nNo findings recorded on this PR.\n\n${writeReviews(clean.reviews)}`
  );
});

// ---------------------------------------------------------------- severity

test('claudePrio reads the severity a Claude finding opens with, past emphasis', () => {
  for (const [text, prio] of [
    ['[P0] The migration drops the table.', 0],
    ['[P1] The retry never stops.', 1],
    ['[P2] No test covers the empty input.', 2],
    ['[P3] The docstring is stale.', 3],
    ['**[P1]** The retry never stops.', 1],
    ['**[P2] No test covers the empty input.**\n\nIt would fail.', 2],
    ['\n  __[P2]__: no test covers the empty input.', 2],
  ]) {
    assert.equal(claudePrio(text), prio, text);
  }
});

test('claudePrio takes the most severe tag anywhere in a comment that opens with one: it can hold several findings', () => {
  for (const [text, prio] of [
    ['[P2] No test covers the empty input.\n\n[P0] The migration drops the table.', 0],
    ['[P2] The cache is stale.\n\n**Also [P1]:** the retry never stops.', 1],
    ['[P2] Two problems:\n(1) [P3] a\n(2) [P1] b', 1],
    ['[P2] Two problems:\nb) [P1] the retry never stops', 1],
    ['[P2] and [P1] The retry never stops.', 1],
    ['[P2] – [P1] The retry never stops.', 1],
    ['[P2] (likely [P1]) The retry never stops.', 1],
    ['[P2] a\r> `[P1]` b', 1],
    [`[P2] ${'a'.repeat(60000)} [P1] b`, 1],
    // one only named in a sentence counts too: text alone can't tell the two apart
    ['[P2] The docs promise that a [P0] is paged, and it is not.', 0],
    // a tag that is no worse changes nothing
    ['[P2] No test covers the empty input. [P3] The docstring is stale.', 2],
    ['[P2] a [P4] [P10] P1 [P 1] b', 2],
    // code is no tag
    ['[P3] `swap(points[p1], points[p2])` does nothing when the two are equal.', 3],
  ]) {
    assert.equal(claudePrio(text), prio, text.slice(0, 60));
  }
});

test('claudePrio reads the longest comment GitHub takes in well under a second, whatever it is made of', () => {
  const started = process.hrtime.bigint();
  for (const piece of ['*', '_ ', '[P2]', '[P2] ', '[P', '[', ' ', '\n']) {
    claudePrio(`[P2] a\n${piece.repeat(Math.floor(65000 / piece.length))}`);
    claudePrio(piece.repeat(Math.floor(65000 / piece.length)));
  }
  assert.ok(Number(process.hrtime.bigint() - started) / 1e6 < 2000);
});

test('claudePrio reads no severity where the finding does not open with one', () => {
  for (const text of [
    '',
    'The retry never stops.',
    'The retry never stops. [P3]',
    'The retry never stops.\n\n[P3] Also, the docstring is stale.',
    'P2: no test covers the empty input.',
    '[P4] The retry never stops.',
    '[P12] The retry never stops.',
    '[P1/P2] The retry never stops.',
    '[p2] The retry never stops.',
    '[Medium] The retry never stops.',
    '(P2) The retry never stops.',
    // a tag the comment quotes, or sets as code, a heading or a list item, may not be its own
    '> [P3] Add a test for the retry path.\n\nThat test would hide it: the retry never stops.',
    '`[P3]` is the wrong severity: the retry never stops.',
    '### [P2] The retry never stops.',
    '- [P2] The retry never stops.',
  ]) {
    assert.equal(claudePrio(text), null, text);
  }
});

test('a Claude finding blocks at [P0], at [P1] and with no severity; at [P2] and [P3] it is listed only', () => {
  for (const [prio, blocks] of [[0, true], [1, true], [2, false], [3, false], [null, true]]) {
    const posted = [{ id: 'claude:1', lane: 'claude', prio, where: 'src/app.py:12', text: 'A finding.', first_head: B }];
    const out = decide(input({ posted }));
    assert.equal(out.ledger.findings[0].blocking, blocks, String(prio));
    assert.equal(out.reviews.open_blocking, blocks ? 1 : 0, String(prio));
    assert.deepEqual(
      verdict(out),
      blocks
        ? { conclusion: 'failure', title: 'open findings: 1' }
        : { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb' },
      String(prio)
    );
  }
});

test("a Claude finding's severity changes nothing for Codex: a [P2] defect still blocks, and only Codex's test requests are read as such", () => {
  const make = (lane, text, detail) => [{ id: `${lane}:1`, lane, prio: 2, where: 'src/a.py:3', text, detail, first_head: B }];
  for (const [lane, text, detail, blocks] of [
    ['codex', 'Close the file — src/a.py:3', 'Nothing tests it.', true],
    ['codex', 'Add a test for the retry path — src/a.py:3', 'Nothing tests it.', false],
    // an explanation that never says test, or none, makes it a finding
    ['codex', 'Add a test for the retry path — src/a.py:3', 'It loops for ever.', true],
    ['codex', 'Add a test for the retry path — src/a.py:3', undefined, true],
    ['claude', '[P2] Close the file.', undefined, false],
  ]) {
    assert.equal(decide(input({ posted: make(lane, text, detail) })).ledger.findings[0].blocking, blocks, `${lane} ${text}`);
  }
  // a [P1] title that reads as a test request blocks in either lane
  for (const lane of ['claude', 'codex']) {
    const posted = [{ id: `${lane}:1`, lane, prio: 1, where: 'src/a.py:3', text: 'Add a test for the retry path — src/a.py:3', detail: 'Nothing tests it.', first_head: B }];
    assert.equal(decide(input({ posted })).ledger.findings[0].blocking, true, lane);
  }
});

test("a finding recorded with no severity still blocks when its comment is read later with one", () => {
  const recorded = finding({ prio: null, first_head: B });
  const later = { id: 'claude:101', lane: 'claude', prio: 3, where: recorded.where, text: recorded.text, first_head: B };
  const out = decide(input({ ledger: ledger([recorded]), posted: [later] }));
  assert.deepEqual(out.ledger.findings, [recorded]);
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test('a Claude finding that is listed only is never re-checked', () => {
  const p2 = finding({ prio: 2, blocking: false, first_head: A });
  const out = decide(input({ ledger: ledger([p2]) }));
  assert.deepEqual(out.due, NO_DUE);
  assert.deepEqual(verdict(out), { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb' });
});

test('the summary counts the findings by severity, those with none too', () => {
  const at = { first_head: B };
  const l = ledger([
    finding({ id: 'claude:1', prio: 2, blocking: false, ...at }),
    finding({ id: 'claude:2', prio: 0, ...at }),
    finding({ id: 'claude:3', prio: null, ...at }),
    codexFinding({ id: 'codex:1', prio: 2, state: 'closed', closed_head: B, rechecks: 1, last_rechecked_head: B, ...at }),
    codexFinding({ id: 'codex:2', prio: 3, blocking: false, ...at }),
  ]);
  const lines = decide(input({ ledger: l })).summary.split('\n');
  assert.deepEqual(lines.slice(0, 6), [
    '` open findings: 2 `',
    '',
    'Reviews on bbbbbbb: Claude reviewed; Codex reviewed.',
    '',
    'Findings by severity: 1 P0, 0 P1, 2 P2, 1 P3, 1 with none.',
    '',
  ]);
  assert.deepEqual(lines.slice(8, 13).map((line) => line.split(' | ').slice(0, 3).join(' | ')), [
    '| open | Claude | P0',
    '| open | Claude | —',
    '| advisory | Claude | P2',
    '| advisory | Codex | P3',
    '| closed at bbbbbbb | Codex | P2',
  ]);
});

// --- the reviews record: what each lane did on the head, beside the gate's own result ----------
// For a reader holding a merge to a stricter rule than the gate's (an actual review by both
// lanes on the head): the record is `reviewed` for a lane only where the rules read its review
// of this head, and the verdict is the gate's own, never shadow mode's pass.

const RUN_OF = { claude: 901, codex: 902 };
// A lane that reviewed `head`, as the record shows it.
function reviewedEntry(lane, head = B) {
  return { status: 'reviewed', by_design: false, reason: null, state: 'done', run_id: RUN_OF[lane], run_attempt: 1, head_sha: head };
}
// A lane entry of another status; by default one with no run.
function laneEntry(status, reason, over = {}) {
  return { status, by_design: false, reason, state: 'none', run_id: null, run_attempt: null, head_sha: null, ...over };
}
const reviewsFor = (over) => decide(input(over)).reviews;
// A `<` that Markdown reads raw: after an even run of backslashes, none included.
const RAW_LT = /(?<!\\)(?:\\\\)*</;
// A decided summary less its reviews marker line, which it holds once: that line, an HTML
// comment whole on its line, is the one raw `<` the gate writes itself, so any other came from
// text the summary quotes.
const lessMarker = (summary) => {
  assert.equal(summary.split(`\n\n${REVIEWS_MARKER}\n`).length, 2, summary);
  return summary.replace(`\n\n${REVIEWS_MARKER}\n`, '\n\n');
};

test("the record: both lanes reviewed this head, each from its run and attempt, beside the gate's own verdict", () => {
  const out = decide(input());
  assert.deepEqual(out.reviews, {
    v: 1,
    pr: 7,
    head_sha: B,
    mode: 'enforce',
    verdict: 'success',
    risk_class: 'standard',
    open_blocking: 0,
    lanes: { claude: reviewedEntry('claude'), codex: reviewedEntry('codex') },
  });
  assert.deepEqual(readReviews(out.summary), out.reviews);
});

test('the record: a skip the rules pass is skipped by design, with its reason, never reviewed; so is the dependency-bot pass', () => {
  const docs = reviewsFor({ riskClass: 'trivial', lanes: { claude: skipped('claude', 'docs_only'), codex: codexReviewed() } });
  assert.equal(docs.verdict, 'success');
  assert.deepEqual(docs.lanes.claude, laneEntry('skipped', 'docs_only', { by_design: true, state: 'done', run_id: 901, run_attempt: 1, head_sha: B }));
  assert.deepEqual(docs.lanes.codex, reviewedEntry('codex'));
  const cost = reviewsFor({ lanes: { claude: claudeReviewed(), codex: skipped('codex', 'cost_gate_small') } });
  assert.equal(cost.verdict, 'success');
  assert.deepEqual(cost.lanes.codex, laneEntry('skipped', 'cost_gate_small', { by_design: true, state: 'done', run_id: 902, run_attempt: 1, head_sha: B }));
  // a Codex the gate doesn't expect: not started, running, or its run failed (review-gate.yml's known limits)
  const notExpected = { expected: false, reason: 'not run for class trivial' };
  for (const codex of [{ state: 'none' }, { state: 'running' }, { state: 'error', conclusion: 'failure' }]) {
    const r = reviewsFor({ codexExpected: notExpected, lanes: { claude: claudeReviewed(), codex } });
    assert.equal(r.verdict, 'success', codex.state);
    assert.deepEqual(r.lanes.codex, laneEntry('skipped', 'not run for class trivial', { by_design: true, state: codex.state }), codex.state);
  }
  // the dependency-bot pass waits for no lane: the gate's success, with no review behind it
  const bot = reviewsFor({ depBotOnly: true, lanes: { claude: { state: 'none' }, codex: { state: 'none' } } });
  assert.equal(bot.verdict, 'success');
  assert.deepEqual(bot.lanes, { claude: laneEntry('pending', 'not_started'), codex: laneEntry('pending', 'not_started') });
});

test('the record: a lane the rules wait for is pending; one that failed, or left no result for this head, is an error', () => {
  const withLanes = (claude, codex = codexReviewed()) => reviewsFor({ lanes: { claude, codex } });
  const notStarted = withLanes({ state: 'none' });
  assert.equal(notStarted.verdict, 'pending');
  assert.deepEqual(notStarted.lanes.claude, laneEntry('pending', 'not_started'));
  assert.deepEqual(withLanes(claudeReviewed(), { state: 'running' }).lanes.codex, laneEntry('pending', 'running', { state: 'running' }));
  // how the run ended, as GitHub names a conclusion other than success; anything else reads as failed
  const endings = [
    ['failure', 'run_failure'],
    ['cancelled', 'run_cancelled'],
    ['neutral', 'run_neutral'],
    [undefined, 'run_failed'],
    ['success', 'run_failed'],
    ['<b>', 'run_failed'],
  ];
  for (const [conclusion, reason] of endings) {
    const r = withLanes({ state: 'error', conclusion });
    assert.equal(r.verdict, 'failure', String(conclusion));
    assert.deepEqual(r.lanes.claude, laneEntry('error', reason, { state: 'error' }), String(conclusion));
  }
  // a result for another head: the run is named, the head is not
  const elsewhere = withLanes(claudeReviewed(0, [], A));
  assert.equal(elsewhere.verdict, 'failure');
  assert.deepEqual(elsewhere.lanes.claude, laneEntry('error', 'no_readable_result', { state: 'done', run_id: 901, run_attempt: 1 }));
  assert.deepEqual(withLanes({ state: 'unreadable' }).lanes.claude, laneEntry('error', 'no_readable_result', { state: 'unreadable' }));
  assert.deepEqual(withLanes({ state: 'paused' }).lanes.claude, laneEntry('error', 'unknown_state', { state: 'other' }));
  // a Codex result of another run
  const otherRun = withLanes(claudeReviewed(), { ...codexReviewed(), runId: 903 });
  assert.deepEqual(otherRun.lanes.codex, laneEntry('error', 'no_readable_result', { state: 'done', run_id: 903, run_attempt: 1 }));
});

test('the record: a skip the rules refuse is skipped, not by design; a reason outside the lane\'s list is `other`, so no text a lane wrote reaches the record', () => {
  const docs = reviewsFor({ lanes: { claude: skipped('claude', 'docs_only'), codex: codexReviewed() } });
  assert.equal(docs.verdict, 'failure');
  assert.deepEqual(docs.lanes.claude, laneEntry('skipped', 'docs_only', { state: 'done', run_id: 901, run_attempt: 1, head_sha: B }));
  const crafted = decide(input({ lanes: { claude: claudeReviewed(), codex: skipped('codex', 'x"}<!-- y') } }));
  assert.equal(crafted.reviews.verdict, 'failure');
  assert.deepEqual(crafted.reviews.lanes.codex, laneEntry('skipped', 'other', { state: 'done', run_id: 902, run_attempt: 1, head_sha: B }));
  assert.ok(crafted.summary.includes('\nReviews on bbbbbbb: Claude reviewed; Codex skipped, not allowed (other).\n'), crafted.summary);
  assert.doesNotMatch(lessMarker(crafted.summary), RAW_LT);
  assert.deepEqual(readReviews(crafted.summary), crafted.reviews);
});

test("the record: a Codex skip the rules refuse is not by design where Codex isn't expected either; one they pass still is", () => {
  const notExpected = { expected: false, reason: 'not run for class trivial' };
  const refused = decide(input({ codexExpected: notExpected, lanes: { claude: claudeReviewed(), codex: skipped('codex', 'foo') } }));
  // the gate's own result, as before: it refuses the skip
  assert.equal(refused.conclusion, 'failure');
  assert.match(refused.title, /^lane error: Codex skipped \(/);
  assert.deepEqual(refused.reviews.lanes.codex, laneEntry('skipped', 'other', { state: 'done', run_id: 902, run_attempt: 1, head_sha: B }));
  assert.ok(refused.summary.includes('; Codex skipped, not allowed (other).\n'), refused.summary);
  // a skip in Codex's list, where Codex isn't expected, is by design, for the expectation's reason
  const passed = decide(input({ codexExpected: notExpected, lanes: { claude: claudeReviewed(), codex: skipped('codex', 'cost_gate_small') } }));
  assert.deepEqual(
    passed.reviews.lanes.codex,
    { ...laneEntry('skipped', 'not run for class trivial', { state: 'done', run_id: 902, run_attempt: 1, head_sha: B }), by_design: true }
  );
});

test("the record: a Codex whose expectation can't be read is an error unless it reviewed this head; the verdict fails either way", () => {
  const unknown = { reason: 'class standard is reviewed by Codex' };
  const running = reviewsFor({ codexExpected: unknown, lanes: { claude: claudeReviewed(), codex: { state: 'running' } } });
  assert.equal(running.verdict, 'failure');
  assert.deepEqual(running.lanes.codex, laneEntry('error', 'expectation_unreadable', { state: 'running' }));
  const reviewed = reviewsFor({ codexExpected: unknown });
  assert.equal(reviewed.verdict, 'failure');
  assert.deepEqual(reviewed.lanes.codex, reviewedEntry('codex'));
});

test("the record keeps the gate's own verdict: before shadow mode makes it a pass, after the workflow-files rule fails it", () => {
  const shadowOpen = decide(input({ mode: 'shadow', ledger: ledger([finding({ first_head: B })]) }));
  assert.deepEqual(verdict(shadowOpen), { conclusion: 'success', title: 'shadow, would be failure: open findings: 1' });
  assert.deepEqual([shadowOpen.reviews.mode, shadowOpen.reviews.verdict, shadowOpen.reviews.open_blocking], ['shadow', 'failure', 1]);
  const shadowClean = reviewsFor({ mode: 'shadow' });
  assert.deepEqual([shadowClean.mode, shadowClean.verdict], ['shadow', 'success']);
  for (const mode of ['enforce', 'shadow']) {
    const r = reviewsFor({ mode, workflowFilesChanged: ['.github/workflows/new.yml'] });
    assert.equal(r.verdict, 'failure', mode);
    assert.deepEqual(r.lanes, { claude: reviewedEntry('claude'), codex: reviewedEntry('codex') }, mode);
  }
  assert.equal(reviewsFor({ draft: true }).verdict, 'pending');
});

test('the record counts the blocking findings still open or capped, never closed or advisory ones', () => {
  const l = ledger([
    finding({ id: 'claude:1', first_head: B }),
    finding({ id: 'claude:2', state: 'capped', rechecks: 5, last_rechecked_head: B }),
    finding({ id: 'claude:3', state: 'closed', closed_head: B, rechecks: 1, last_rechecked_head: B }),
    codexFinding({ id: 'codex:902.1:9', prio: 3, blocking: false, first_head: B }),
  ]);
  const r = reviewsFor({ ledger: l });
  assert.equal(r.open_blocking, 2);
  assert.equal(r.verdict, 'failure');
});

test("the record names no review it can't bind to its run, attempt and head: that lane is an error, even where the gate passes", () => {
  const unbound = { state: 'done', result: laneResult('claude', { claimed_count: 0 }), found: [] };
  const out = decide(input({ lanes: { claude: unbound, codex: codexReviewed() } }));
  assert.deepEqual(verdict(out), { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb' });
  assert.deepEqual(out.reviews.lanes.claude, laneEntry('error', 'no_run_binding', { state: 'done' }));
  // a head that is no commit id
  const H = 'B'.repeat(40);
  const codex = { ...codexReviewed(), result: laneResult('codex', { verdict_text: 'No regressions found.\nVERDICT: CLEAN', head_sha: H }) };
  const odd = decide(input({ headSha: H, lanes: { claude: claudeReviewed(0, [], H), codex } }));
  assert.equal(odd.reviews.head_sha, null);
  assert.deepEqual(odd.reviews.lanes.claude, laneEntry('error', 'no_run_binding', { state: 'done', run_id: 901, run_attempt: 1 }));
  assert.deepEqual(readReviews(odd.summary), odd.reviews);
});

// Rule 7's count in the record: a Claude review that found fewer findings than it claims is
// never `reviewed`, whichever rule decided. The gate's own result stays as it was.

test('the record: on the dependency-bot pass, a Claude review that found fewer findings than it claims is an error, though the gate passes before rule 7 counts them', () => {
  const out = decide(input({ depBotOnly: true, lanes: { claude: claudeReviewed(2, []), codex: codexReviewed() } }));
  assert.deepEqual(verdict(out), { conclusion: 'success', title: 'skipped by design: dependency bot' });
  assert.deepEqual([out.reviews.verdict, out.reviews.open_blocking], ['success', 0]);
  assert.deepEqual(out.reviews.lanes, {
    claude: laneEntry('error', 'claimed_not_found', { state: 'done', run_id: 901, run_attempt: 1, head_sha: B }),
    codex: reviewedEntry('codex'),
  });
  assert.ok(out.summary.includes('\nReviews on bbbbbbb: Claude error (claimed_not_found); Codex reviewed.\n'), out.summary);
  assert.deepEqual(readReviews(out.summary), out.reviews);
});

test('the record: on the dependency-bot pass, a Claude review that found every finding it claims stays reviewed', () => {
  const bot = (claude, l = ledger()) => decide(input({ depBotOnly: true, ledger: l, lanes: { claude, codex: codexReviewed() } }));
  // none claimed, the usual shape: a finding it found would be open, and rule 3 would not pass
  const none = bot(claudeReviewed(0, []));
  assert.deepEqual(verdict(none), { conclusion: 'success', title: 'skipped by design: dependency bot' });
  assert.deepEqual(none.reviews.lanes, { claude: reviewedEntry('claude'), codex: reviewedEntry('codex') });
  // one claimed and found, recorded as a Claude finding that has since closed
  const closed = finding({ id: 'claude:1', state: 'closed', closed_head: A, evidence: 'ok', rechecks: 1, last_rechecked_head: A });
  const one = bot(claudeReviewed(1, ['claude:1']), ledger([closed]));
  assert.deepEqual(verdict(one), { conclusion: 'success', title: 'skipped by design: dependency bot' });
  assert.deepEqual(one.reviews.lanes.claude, reviewedEntry('claude'));
});

test("the record: where rule 7 fails a Claude review, the record holds the same count's error; only found ids recorded as Claude findings count", () => {
  const posted = [finding({ id: 'claude:1', first_head: B })];
  const lanes = { claude: claudeReviewed(2, ['claude:1', 'claude:5', 'codex:902.1:0']), codex: codexReviewed(P1_VERDICT) };
  const out = decide(input({ posted, lanes }));
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'lane error: Claude claimed 2 findings, found 1' });
  assert.equal(out.reviews.verdict, 'failure');
  assert.deepEqual(out.reviews.lanes, {
    claude: laneEntry('error', 'claimed_not_found', { state: 'done', run_id: 901, run_attempt: 1, head_sha: B }),
    codex: reviewedEntry('codex'),
  });
  assert.deepEqual(readReviews(out.summary), out.reviews);
});

test('the summary says the record in words under the title and ends with it whole, behind its marker line', () => {
  const out = decide(input());
  const json = JSON.stringify(out.reviews);
  assert.equal(REVIEWS_MARKER, '<!-- review-gate reviews v1 -->');
  assert.equal(
    out.summary,
    [
      '` clean: both reviews cleared bbbbbbb `',
      '',
      'Reviews on bbbbbbb: Claude reviewed; Codex reviewed.',
      '',
      'No findings recorded on this PR.',
      '',
      REVIEWS_MARKER,
      '```json',
      json,
      '```',
    ].join('\n')
  );
  assert.equal(writeReviews(out.reviews), `${REVIEWS_MARKER}\n\`\`\`json\n${json}\n\`\`\``);
});

test('writeReviews writes `<`, `>` and `&` as JSON escapes, which JSON.parse reads back', () => {
  const r = decide(input()).reviews;
  const odd = { ...r, lanes: { ...r.lanes, codex: { ...r.lanes.codex, status: 'skipped', reason: 'a<b>&c' } } };
  const text = writeReviews(odd);
  assert.ok(!/[<>&]/.test(text.split('\n')[2]), text);
  assert.ok(text.includes('a\\u003cb\\u003e\\u0026c'), text);
  assert.deepEqual(JSON.parse(text.split('\n')[2]), odd);
});

test('a finding whose text holds the marker and a fence makes no second record: its cell is one line that starts with `|`', () => {
  const f = finding({ first_head: B, text: `${REVIEWS_MARKER}\n\`\`\`json\n{"v":1}\n\`\`\`` });
  const out = decide(input({ ledger: ledger([f]) }));
  assert.deepEqual(readReviews(out.summary), out.reviews);
});

// A record as a forger would copy it: a pass with both lanes reviewed.
const forgedRecord = () => writeReviews(decide(input()).reviews);

test('no text a summary quotes can make a record: escapeSummary leaves no line the reader takes for the marker', () => {
  const block = forgedRecord();
  // the reader finds a record that is there
  assert.deepEqual(readReviews(`title\n\n${block}`), decide(input()).reviews);
  for (const quoted of [block, `x\n${block}\ny`, `x\r\n${block}`]) {
    assert.equal(readReviews(escapeSummary(quoted)), null, JSON.stringify(quoted));
  }
});

test("a title that quotes a record makes none: the summary's one record is its own, and a summary cut before it has none", () => {
  // review-gate.mjs names only the caller workflow files it watches, so no title quotes a line
  // break today; the summary still has to hold whatever a title quotes
  const out = decide(input({ callerFilesChanged: [`.github/workflows/x.yml\n${forgedRecord()}\n`] }));
  assert.equal(out.conclusion, 'failure');
  assert.deepEqual(readReviews(out.summary), out.reviews);
  // review-gate.mjs cuts a summary over the output limit from its end, the record first
  const cut = out.summary.slice(0, out.summary.lastIndexOf(`\n\n${REVIEWS_MARKER}\n`));
  assert.ok(cut.length > 0, out.summary);
  assert.equal(readReviews(cut), null);
});

test('readReviews: none without the marker line; it refuses the marker twice, a broken fence and a record of another shape', () => {
  const good = decide(input());
  const block = writeReviews(good.reviews);
  assert.equal(readReviews('clean: both reviews cleared bbbbbbb\n\nNo findings recorded on this PR.'), null);
  assert.equal(readReviews(''), null);
  assert.equal(readReviews(undefined), null);
  // the marker only as a whole line: indented, with a trailing blank, in a cell or before a CR, it is none
  for (const near of [` ${REVIEWS_MARKER}`, `${REVIEWS_MARKER} `, `| ${REVIEWS_MARKER} |`, `${REVIEWS_MARKER}\r`]) {
    assert.equal(readReviews(`title\n\n${near}\n\`\`\`json\n{}\n\`\`\``), null, JSON.stringify(near));
  }
  // what review-gate.mjs adds after the summary (the scripts commit and the run's link) is not read
  assert.deepEqual(readReviews(`${good.summary}\n\ngate scripts: 1234abc; gate run: https://example.invalid/runs/1`), good.reviews);
  const refuses = (summary, pattern) => assert.throws(() => readReviews(summary), pattern, summary);
  refuses(`${block}\n\n${block}`, /appears more than once/);
  const [marker, open, json, close] = block.split('\n');
  refuses([marker, json, close].join('\n'), /json fence/);
  refuses([marker, open, json].join('\n'), /json fence/);
  refuses([marker, open, json, json, close].join('\n'), /json fence/);
  refuses([marker, open, `${json.slice(0, 40)}…`, close].join('\n'), /does not parse/);
  const changed = (change) => {
    const r = structuredClone(good.reviews);
    change(r);
    return writeReviews(r);
  };
  const cases = [
    [(r) => (r.v = 2), /unknown record version 2/],
    [(r) => (r.extra = true), /fields of version 1/],
    [(r) => delete r.open_blocking, /fields of version 1/],
    [(r) => (r.verdict = 'passed'), /verdict/],
    [(r) => (r.mode = 'off'), /mode/],
    [(r) => (r.head_sha = 'B'.repeat(40)), /head_sha/],
    [(r) => (r.lanes = { claude: r.lanes.claude }), /lanes/],
    [(r) => (r.lanes.codex.status = 'approved'), /codex: status/],
    [(r) => (r.lanes.claude.by_design = true), /claude: by_design/],
    [(r) => (r.lanes.claude.reason = 'clean'), /claude: reason/],
    [(r) => (r.lanes.claude.head_sha = A), /claude: head_sha/],
    [(r) => (r.lanes.claude.run_id = null), /claude: run_id and run_attempt/],
    [(r) => Object.assign(r.lanes.claude, { run_id: null, run_attempt: null }), /claude: a review without its run or head/],
    [(r) => (r.lanes.codex.head_sha = null), /codex: a review without its run or head/],
    [(r) => (r.lanes.codex.state = 'running'), /codex: run_id$/],
  ];
  for (const [change, pattern] of cases) refuses(changed(change), pattern);
});

// ------------------------------------------------------- a minor Codex finding its author answered

// A Codex [P2] a re-check left open, one run saying its author disputes it.
const answeredMinor = (over = {}) => codexFinding({ prio: 2, disputed: true, rechecks: 1, last_rechecked_head: B, ...over });
const ANSWERED = { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb; 1 minor finding answered' };

test("a minor Codex finding its author answered holds nothing, whatever its other re-check run said, and isn't re-checked again", () => {
  for (const f of [
    answeredMinor(),
    answeredMinor({ split: true }), // the other run says it is fixed
    answeredMinor({ last_rechecked_head: A }), // answered at an earlier head, the patch changed since
    answeredMinor({ state: 'capped', rechecks: 5 }),
  ]) {
    const out = decide(input({ ledger: ledger([f]) }));
    const name = JSON.stringify([f.state, f.split, f.last_rechecked_head]);
    assert.deepEqual(verdict(out), ANSWERED, name);
    assert.deepEqual(out.due, NO_DUE, name);
    assert.deepEqual(out.ledger.findings, [f], name);
    assert.equal(out.reviews.open_blocking, 0, name);
  }
});

test('any other finding holds as before: one not answered, one Codex calls serious, one with no severity, and any of Claude', () => {
  const again = { disputed: true, rechecks: 1, last_rechecked_head: B };
  for (const [f, title] of [
    [codexFinding({ prio: 2, first_head: B }), 'open findings: 1'],
    [codexFinding({ prio: 2, rechecks: 1, last_rechecked_head: B }), 'open findings: 1'],
    [codexFinding({ prio: 2, split: true, rechecks: 1, last_rechecked_head: B }), 'open findings: 1 (re-check split)'],
    [codexFinding({ prio: 2, state: 'capped', rechecks: 5, last_rechecked_head: B }), 'open findings: 1'], // its author's answer clears it
    [codexFinding({ prio: 1, state: 'capped', rechecks: 5, last_rechecked_head: B }), 'needs Jonathan: 1 finding(s) disputed or re-checked 5 times'],
    ...[0, 1, null].map((prio) => [codexFinding({ prio, ...again }), 'needs Jonathan: 1 finding(s) disputed or re-checked 5 times']),
    ...[0, 1, 2, null].map((prio) => [finding({ prio, ...again }), 'needs Jonathan: 1 finding(s) disputed or re-checked 5 times']),
  ]) {
    const out = decide(input({ ledger: ledger([f]) }));
    const name = JSON.stringify([f.lane, f.prio, f.state, f.disputed]);
    assert.deepEqual(verdict(out), { conclusion: 'failure', title }, name);
    assert.equal(out.reviews.open_blocking, 1, name);
    // and beside an answered one, which the title of a failure leaves out
    assert.deepEqual(verdict(decide(input({ ledger: ledger([f, answeredMinor({ id: 'codex:902.1:9' })]) }))), { conclusion: 'failure', title }, name);
  }
});

test('the re-check that finds the answer lets the finding go at once; one that finds none does not', () => {
  const due = codexFinding({ prio: 2 });
  const at = (rechecks) => verdict(decide(input({ ledger: ledger([due]), ...(rechecks && { rechecks }) })));
  assert.deepEqual(at(), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' });
  for (const pair of [['disputed', 'disputed'], ['disputed', 'not_fixed'], ['fixed', 'disputed']]) assert.deepEqual(at(looked(due, ...pair)), ANSWERED, pair.join());
  assert.deepEqual(at(looked(due, 'not_fixed', 'not_fixed')), HELD);
  assert.deepEqual(at(looked(due, 'not_fixed', 'invalid')), HELD);
});

test('a pass says how many minor findings were answered, beside those accepted; a closed one is not counted', () => {
  const [one, two] = [answeredMinor({ id: 'codex:902.1:0' }), answeredMinor({ id: 'codex:902.1:1' })];
  const closed = answeredMinor({ id: 'codex:902.1:2', disputed: false, state: 'closed', closed_head: B, evidence: 'fixed' });
  const both = decide(input({ ledger: ledger([one, two, closed]) }));
  assert.deepEqual(verdict(both), { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb; 2 minor findings answered' });
  const accepted = decide(input({ ledger: ledger([one, two]), accepted: [accept(two)] }));
  assert.deepEqual(verdict(accepted), {
    conclusion: 'success',
    title: 'clean: both reviews cleared bbbbbbb; 1 finding accepted by topcoder1; 1 minor finding answered',
  });
  const small = { claude: claudeReviewed(), codex: skipped('codex', 'cost_gate_small') };
  assert.deepEqual(verdict(decide(input({ ledger: ledger([one]), lanes: small }))), {
    conclusion: 'success',
    title: 'skipped by design: Codex: cost_gate_small; 1 minor finding answered',
  });
});

test('the summary shows an answered finding below those still held, with no line to accept it', () => {
  const held = codexFinding({ id: 'codex:902.1:1', first_head: B });
  const answered = answeredMinor({ rechecks: 2, detail: 'A 4xx reply is final.' });
  const advisory = codexFinding({ id: 'codex:902.1:3', prio: 3, blocking: false, first_head: B });
  const out = decide(input({ ledger: ledger([advisory, answered, held]) }));
  const rows = out.summary.split('\n').filter((line) => line.startsWith('| ')).slice(2).map((line) => line.slice(2, -2).split(' | '));
  assert.deepEqual(rows.map((cells) => [cells[0], cells[2], cells[5]]), [
    ['open', 'P1', `\`/accept-finding codex:902.1:1 ${fingerprint(held)}\``],
    ['answered, re-checked 2', 'P2', ''],
    ['advisory', 'P3', ''],
  ]);
  assert.doesNotMatch(rows[1].join(), /why:/);
  // one answered with no push has used up no re-check
  const unpushed = decide(input({ ledger: ledger([answeredMinor({ rechecks: 0 })]) }));
  assert.match(unpushed.summary, /^\| answered \| /m);
});

// `replied` as review-gate.mjs gives it: a finding's id to the newest reply to it, or undefined.
const minor = (over = {}) => codexFinding({ prio: 2, first_head: B, ...over });
const repliedAt = (id, reply) => ({ replied: (of) => (of === id ? reply : undefined) });
// Codex's re-check of `f`, which read the replies up to `reply`: it hands back what it was asked of.
const asked = (f, reply) => (reply === undefined ? f : { ...f, reply });
const looked = (f, one, two, reply) => ({ codex: recheck('codex', B, [{ id: f.id, finding: asked(f, reply), runs: [run(one), run(two)] }]) });
const HELD = { conclusion: 'failure', title: 'open findings: 1' };

test('a reply makes a held minor finding due at a head that would not re-check it, and the answer found lets it go', () => {
  for (const f of [
    minor(), // raised at this head
    minor({ first_head: A, rechecks: 1, last_rechecked_head: B }), // re-checked at this head
    minor({ first_head: A, rechecks: 1, last_rechecked_head: B, reply_read: 80 }), // after an earlier reply
    minor({ first_head: A, state: 'capped', rechecks: 5, last_rechecked_head: A, reply_read: 80 }), // no push would
  ]) {
    const name = JSON.stringify([f.state, f.rechecks, f.reply_read]);
    const world = { ledger: ledger([f]), ...repliedAt(f.id, 81) };
    const out = decide(input(world));
    assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' }, name);
    assert.deepEqual(out.due, { claude: [], codex: [asked(f, 81)] }, name);
    const after = decide(input({ ...world, rechecks: looked(f, 'disputed', 'not_fixed', 81) }));
    assert.deepEqual(verdict(after), ANSWERED, name);
    // it uses up none of the five re-checks a finding has
    assert.deepEqual(after.ledger.findings, [{ ...f, disputed: true, last_rechecked_head: B, reply_read: 81 }], name);
    assert.deepEqual(readLedger(writeLedger(after.ledger)), after.ledger, name);
  }
});

test('a reply is looked at once: with no answer in it the finding holds, until a newer reply or another patch', () => {
  let f = minor();
  for (const reply of [81, 82, 83, 84, 85, 86]) {
    const world = { ledger: ledger([f]), ...repliedAt(f.id, reply) };
    const out = decide(input({ ...world, rechecks: looked(f, 'not_fixed', 'not_fixed', reply) }));
    assert.deepEqual(verdict(out), HELD, String(reply));
    [f] = out.ledger.findings;
    assert.deepEqual([f.state, f.rechecks, f.reply_read], ['open', 0, reply]);
    const again = decide(input({ ledger: out.ledger, ...repliedAt(f.id, reply) }));
    assert.deepEqual([verdict(again), again.due], [HELD, NO_DUE], String(reply));
    // the comment deleted since
    assert.deepEqual(decide(input({ ledger: out.ledger, ...repliedAt(f.id, undefined) })).due, NO_DUE);
  }
  assert.equal(isDue(f, C, () => false, 86), true);
});

test('a re-check of a new patch reads the replies there are, and counts', () => {
  const f = minor({ first_head: A });
  const world = { ledger: ledger([f]), ...repliedAt(f.id, 81) };
  const out = decide(input({ ...world, rechecks: looked(f, 'not_fixed', 'not_fixed', 81) }));
  assert.deepEqual(out.ledger.findings, [{ ...f, rechecks: 1, last_rechecked_head: B, reply_read: 81 }]);
  assert.deepEqual([verdict(out), out.due], [HELD, NO_DUE]);
  // both runs finding it fixed close it, on a reply alone too
  for (const one of [f, minor()]) {
    const [closed] = decide(input({ ledger: ledger([one]), ...repliedAt(one.id, 81), rechecks: looked(one, 'fixed', 'fixed', 81) })).ledger.findings;
    assert.deepEqual([closed.state, closed.closed_head, closed.reply_read], ['closed', B, 81]);
  }
  // a serious one keeps no such mark: a reply is nothing to it
  const serious = codexFinding();
  const asIs = { ledger: ledger([serious]), ...repliedAt(serious.id, 81) };
  assert.deepEqual(decide(input(asIs)).due.codex, [serious]);
  const [kept] = decide(input({ ...asIs, rechecks: looked(serious, 'not_fixed', 'not_fixed') })).ledger.findings;
  assert.deepEqual(kept, { ...serious, rechecks: 1, last_rechecked_head: B });
});

test('a reply brings no other finding back: a serious one, one of Claude, one that holds nothing, or one with no reply', () => {
  const at = { first_head: A, rechecks: 1, last_rechecked_head: B };
  for (const f of [
    ...[0, 1, null].map((prio) => codexFinding({ prio, first_head: B })),
    codexFinding({ first_head: A, state: 'capped', rechecks: 5, last_rechecked_head: B }),
    ...[0, 1, 2, null].map((prio) => finding({ prio, first_head: B })),
    minor({ blocking: false }),
    minor({ prio: 3, blocking: false }),
    minor({ ...at, disputed: true }),
    minor({ ...at, state: 'closed', closed_head: B }),
  ]) {
    const out = decide(input({ ledger: ledger([f]), ...repliedAt(f.id, 81) }));
    assert.deepEqual(out.due, NO_DUE, JSON.stringify([f.lane, f.prio, f.state, f.blocking, f.disputed]));
  }
  const f = minor();
  assert.deepEqual(decide(input({ ledger: ledger([f]), ...repliedAt('codex:902.1:9', 81) })).due, NO_DUE);
  assert.deepEqual(decide(input({ ledger: ledger([f]), accepted: [accept(f)], ...repliedAt(f.id, 81) })).due, NO_DUE);
});

test('a reply posted while a re-check runs is read by the next one, whatever that re-check found', () => {
  // `before`: the newest reply the re-check was sent; 82 came while its models ran.
  for (const [f, before] of [[minor({ first_head: A }), undefined], [minor({ first_head: A }), 81], [minor(), 81]]) {
    const name = JSON.stringify([f.first_head, before]);
    const now = { ledger: ledger([f]), ...repliedAt(f.id, 82) };
    const out = decide(input({ ...now, rechecks: looked(f, 'not_fixed', 'not_fixed', before) }));
    const [kept] = out.ledger.findings;
    assert.deepEqual([kept.last_rechecked_head, kept.reply_read, kept.disputed], [B, before, false], name);
    assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' }, name);
    assert.deepEqual(out.due.codex, [asked(kept, 82)], name);
    // the same result once more, from a run that overlapped, changes nothing
    const twice = decide(input({ ledger: out.ledger, ...repliedAt(f.id, 82), rechecks: looked(f, 'fixed', 'fixed', before) }));
    assert.deepEqual(twice.ledger.findings, [kept], name);
    const after = decide(input({ ledger: out.ledger, ...repliedAt(f.id, 82), rechecks: looked(kept, 'disputed', 'not_fixed', 82) }));
    assert.deepEqual(verdict(after), ANSWERED, name);
  }
});

test("a re-check speaks only of the finding it was asked of: another one that took its id since is not let go, and has its own", () => {
  // A comment gave the id to one finding while the Codex run still went; its result gives it to another.
  const judged = minor({ first_head: A, text: 'Name the constant' });
  for (const [f, other] of [
    [minor({ first_head: A }), judged],
    [codexFinding({ first_head: A }), { ...judged, prio: 1 }],
    [minor({ first_head: A }), codexFinding({ first_head: A })], // the same words, another priority
    [minor({ first_head: A }), minor({ first_head: C })], // and another commit
  ]) {
    for (const status of ['disputed', 'fixed']) {
      const name = JSON.stringify([f.prio, other.text, other.prio, status]);
      const out = decide(input({ ledger: ledger([f]), ...repliedAt(f.id, 81), rechecks: { codex: recheck('codex', B, [{ id: f.id, finding: asked(other, 81), runs: [run(status), run(status)] }]) } }));
      assert.deepEqual(out.ledger.findings, [f], name);
      assert.deepEqual(verdict(out), { conclusion: null, title: 'waiting: re-check of 1 earlier finding(s)' }, name);
      assert.equal(out.due.codex.length, 1, name);
    }
  }
  // Its text told more fully since, as a run's own result tells it, is the same finding.
  const f = codexFinding({ first_head: A });
  const out = decide(input({ ledger: ledger([f]), rechecks: looked({ ...f, text: `${f.text}\nmore`, detail: 'cut' }, 'fixed', 'fixed') }));
  assert.equal(out.ledger.findings[0].state, 'closed');
});

test("a Codex re-check that doesn't say which finding it judged is a failed one", () => {
  const f = minor({ first_head: A });
  for (const finding of [undefined, null, 'codex:902.1:0', {}, { ...f, text: undefined }]) {
    const out = decide(input({ ledger: ledger([f]), rechecks: { codex: recheck('codex', B, [{ id: f.id, ...(finding !== undefined && { finding }), runs: [run('disputed'), run('disputed')] }]) } }));
    assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'lane error: Codex re-check failed; the next gate run retries' }, JSON.stringify(finding));
    assert.deepEqual(out.ledger.findings, [f]);
  }
});

test('a ledger whose finding names a reply that is no comment id is refused', () => {
  for (const reply_read of ['81', 0, -1, 1.5, null]) {
    assert.throws(() => readLedger(writeLedger(ledger([minor({ reply_read })]))), /bad reply_read/, String(reply_read));
  }
});

test('the summary tells the author how to let a minor finding go, only while one holds', () => {
  const says = (findings) => /answers it in a comment/.test(decide(input({ ledger: ledger(findings) })).summary);
  // only what the re-check takes for an answer (review-gate-recheck-prompt.md, `disputed`)
  assert.match(decide(input({ ledger: ledger([minor()]) })).summary, /in a comment on the pull request: why it is wrong, or a link to the tracked issue that takes it up\. Agreeing with it but leaving it as it is does not\./);
  assert.equal(says([minor()]), true);
  assert.equal(says([minor({ state: 'capped', rechecks: 5, last_rechecked_head: B })]), true);
  for (const f of [answeredMinor(), codexFinding({ first_head: B }), finding({ prio: 2, first_head: B }), minor({ blocking: false })]) assert.equal(says([f]), false, f.lane);
});

// ---------------------------------------------------------------- accepting one finding

// What a finding's fingerprint is made of, written out here so the gate's own can't narrow unseen.
const fingerprint = (f) =>
  createHash('sha256').update(JSON.stringify([f.prio, f.where, f.first_head, f.text, f.detail ?? ''])).digest('hex').slice(0, 12);
const accept = (f, over = {}) => ({
  id: f.id,
  fingerprint: fingerprint(f),
  by: 'topcoder1',
  at: '2026-12-10T17:30:00Z',
  comment: 5001,
  reason: 'a known limit',
  ...over,
});
const recorded = ({ id, fingerprint: said, ...who }) => who;
const CLEARED = { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb; 1 finding accepted by topcoder1' };
const acceptLines = (summary) => summary.match(/`\/accept-finding [^`]*`/g) ?? [];

test('an accepted finding holds nothing: open, disputed, capped, or due for a re-check; the ledger keeps who, when, which comment and why', () => {
  for (const f of [
    finding({ first_head: B }),
    finding({ first_head: B, disputed: true }),
    finding({ state: 'capped', rechecks: 5, last_rechecked_head: A }),
    finding(), // raised at an earlier head: due
    codexFinding({ first_head: B }),
    codexFinding({ first_head: B, detail: 'A 4xx reply is final, and the loop asks again.' }),
  ]) {
    const yes = accept(f);
    const out = decide(input({ ledger: ledger([f]), accepted: [yes] }));
    const name = JSON.stringify([f.id, f.state, f.disputed]);
    assert.deepEqual(verdict(out), CLEARED, name);
    assert.deepEqual(out.due, NO_DUE, name);
    assert.deepEqual(out.ledger.findings, [{ ...f, accepted: recorded(yes) }], name);
    // what the gate wrote, it reads back
    assert.deepEqual(readLedger(writeLedger(out.ledger)), out.ledger, name);
  }
});

test('an acceptance clears its own finding only', () => {
  const two = [finding({ id: 'claude:1', first_head: B }), finding({ id: 'claude:12', first_head: B })];
  const one = decide(input({ ledger: ledger(two), accepted: [accept(two[0])] }));
  assert.deepEqual(verdict(one), { conclusion: 'failure', title: 'open findings: 1' });
  assert.deepEqual(one.ledger.findings.map((f) => 'accepted' in f), [true, false]);
  for (const id of ['claude:2', 'claude:', 'claude:1 ', 'CLAUDE:1', '']) {
    const none = decide(input({ ledger: ledger(two), accepted: [accept(two[0], { id })] }));
    assert.deepEqual(verdict(none), { conclusion: 'failure', title: 'open findings: 2' }, id);
  }
});

test('an acceptance names what the finding says beside its id: with any part of that changed, or none given, it accepts nothing', () => {
  const f = codexFinding({ first_head: B, detail: 'A 4xx reply is final.' });
  assert.equal(accept(f).fingerprint, 'ef5794e3d368');
  for (const over of [
    { prio: 0 },
    { where: 'src/app.py:41' },
    { first_head: A },
    { text: `${f.text}.` },
    { text: `${f.text}\nA later line.` },
    { detail: 'Every token is accepted.' },
  ]) {
    const now = { ...f, ...over };
    const out = decide(input({ ledger: ledger([now]), accepted: [accept(f)] }));
    assert.equal('accepted' in out.ledger.findings[0], false, JSON.stringify(over));
    assert.equal(out.reviews.open_blocking, 1, JSON.stringify(over));
  }
  for (const said of [undefined, null, '', fingerprint(f).slice(0, 11), fingerprint(f).toUpperCase()]) {
    const out = decide(input({ ledger: ledger([f]), accepted: [accept(f, { fingerprint: said })] }));
    assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' }, String(said));
  }
});

test("an accepted finding whose id the Codex run's own result gives to another one accepts nothing there, on that head or a later one", () => {
  // Any workflow's job token posts as github-actions[bot], so a comment with run 902's marker can put
  // a harmless item at the place where the run's own result then holds a worse one.
  const decoy = codexFinding({ prio: 1, where: 'src/x.py:1', text: 'Tidy a name — src/x.py:1', first_head: B });
  const yes = [accept(decoy)];
  const before = decide(input({ ledger: ledger([decoy]), accepted: yes }));
  assert.equal('accepted' in before.ledger.findings[0], true);
  const lanes = { claude: claudeReviewed(), codex: codexReviewed(P1_VERDICT) };
  const after = decide(input({ ledger: before.ledger, posted: [decoy], accepted: yes, lanes }));
  assert.deepEqual(verdict(after), { conclusion: 'failure', title: 'open findings: 1' });
  assert.deepEqual(after.ledger.findings, [codexFinding({ first_head: B })]);
  // a lone verdict's first line is always the same, so the rest of its text has to count
  const lone = (body) => codexFindings(parseCodexItems(body), 'codex:902.1', B, body)[0];
  const mild = lone('One name is unclear.\nVERDICT: REGRESSION');
  const worse = 'Any token is accepted now.\nVERDICT: REGRESSION';
  const out = decide(input({ ledger: ledger([mild]), accepted: [accept(mild)], lanes: { claude: claudeReviewed(), codex: codexReviewed(worse) } }));
  assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
});

test('an acceptance lasts as long as its comment: one the ledger recorded and the pull request no longer has holds again', () => {
  const f = finding({ first_head: B, accepted: recorded(accept(finding({ first_head: B }))) });
  for (const accepted of [[], undefined]) {
    const out = decide(input({ ledger: ledger([f]), accepted }));
    assert.deepEqual(verdict(out), { conclusion: 'failure', title: 'open findings: 1' });
    assert.equal('accepted' in out.ledger.findings[0], false);
  }
});

test('the first acceptance of a finding is the one recorded', () => {
  const f = finding({ first_head: B });
  const out = decide(input({ ledger: ledger([f]), accepted: [accept(f), accept(f, { comment: 5002, reason: 'again' })] }));
  assert.equal(out.ledger.findings[0].accepted.comment, 5001);
});

test('an acceptance never clears a lane error, a claimed finding nobody can find, or a change to the workflow files', () => {
  const f = finding({ first_head: B });
  const base = { ledger: ledger([f]), accepted: [accept(f)] };
  const crashed = { state: 'error', runId: 901, runAttempt: 1, conclusion: 'failure' };
  for (const [over, title] of [
    [{ lanes: { claude: crashed, codex: codexReviewed() } }, /^lane error: Claude run failed/],
    [{ lanes: { claude: claudeReviewed(2, [f.id]), codex: codexReviewed() } }, /^lane error: Claude claimed 2 findings, found 1/],
    [{ callerFilesChanged: ['.github/workflows/review-gate.yml'] }, /^needs Jonathan: changes review workflow files/],
    [{ workflowFilesChanged: ['.github/workflows/ci.yml'] }, /^needs Jonathan: changes workflow files/],
  ]) {
    const out = decide(input({ ...base, ...over }));
    assert.equal(out.conclusion, 'failure', String(title));
    assert.match(out.title, title);
  }
});

test('a re-check result that comes in for an accepted finding changes nothing; with the comment gone, it counts again', () => {
  const f = finding();
  const still = { status: 'still_present', evidence: 'it still loops' };
  const over = { ledger: ledger([f]), rechecks: { claude: recheck('claude', B, [{ id: f.id, runs: [still, still] }]) } };
  const yes = accept(f);
  const out = decide(input({ ...over, accepted: [yes] }));
  assert.deepEqual(verdict(out), CLEARED);
  assert.deepEqual(out.ledger.findings, [{ ...f, accepted: recorded(yes) }]);
  const gone = decide(input({ ...over, ledger: out.ledger }));
  assert.deepEqual(verdict(gone), { conclusion: 'failure', title: 'open findings: 1' });
  assert.deepEqual([gone.ledger.findings[0].rechecks, gone.ledger.findings[0].last_rechecked_head], [1, B]);
});

test('a pass that rests on an acceptance says so in its title; one that would pass without it does not', () => {
  const [one, two] = [finding({ id: 'claude:1', first_head: B }), finding({ id: 'claude:2', first_head: B })];
  const both = decide(input({ ledger: ledger([one, two]), accepted: [accept(one), accept(two)] }));
  assert.deepEqual(verdict(both), { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb; 2 findings accepted by topcoder1' });
  const small = { claude: claudeReviewed(), codex: skipped('codex', 'cost_gate_small') };
  const out = decide(input({ ledger: ledger([one]), accepted: [accept(one)], lanes: small }));
  assert.deepEqual(verdict(out), { conclusion: 'success', title: 'skipped by design: Codex: cost_gate_small; 1 finding accepted by topcoder1' });
  const bot = { claude: skipped('claude', 'bot_pr'), codex: { state: 'none' } };
  const dep = decide(input({ depBotOnly: true, ledger: ledger([one]), accepted: [accept(one)], lanes: bot }));
  assert.deepEqual(verdict(dep), { conclusion: 'success', title: 'skipped by design: dependency bot; 1 finding accepted by topcoder1' });
  for (const f of [
    finding({ prio: 2, blocking: false, first_head: B }),
    finding({ state: 'closed', closed_head: B, evidence: 'fixed', rechecks: 1, last_rechecked_head: B }),
  ]) {
    const out = decide(input({ ledger: ledger([f]), accepted: [accept(f)] }));
    assert.deepEqual(verdict(out), { conclusion: 'success', title: 'clean: both reviews cleared bbbbbbb' }, f.state);
  }
});

test('the reviews record counts no accepted finding as open, and stays whole', () => {
  const [one, two] = [finding({ id: 'claude:1', first_head: B }), finding({ id: 'claude:2', state: 'capped', rechecks: 5, last_rechecked_head: A })];
  for (const [yes, open, verdictOf] of [
    [[], 2, 'failure'],
    [[two], 1, 'failure'],
    [[one, two], 0, 'success'],
  ]) {
    const out = decide(input({ ledger: ledger([one, two]), accepted: yes.map((f) => accept(f)) }));
    assert.deepEqual([out.reviews.open_blocking, out.reviews.verdict], [open, verdictOf], String(yes.length));
    assert.deepEqual(readReviews(out.summary), out.reviews, String(yes.length));
  }
});

test('an accepted finding still counts as the one its review wrote and claimed', () => {
  const f = finding({ prio: 0, first_head: B });
  const claude = claudeReviewed(1, [f.id]);
  claude.result.wrote_blocking = true;
  const out = decide(input({ ledger: ledger([f]), accepted: [accept(f)], lanes: { claude, codex: codexReviewed() } }));
  assert.deepEqual(verdict(out), CLEARED);
});

test('accepting the one finding a review lists leaves the check red while the review tells of another problem', () => {
  const body = `- [P2] Add a test for the retry path — src/retry.py:12-20\n  Nothing exercises the new loop, so a break there goes unseen.\n\n${UNLISTED}\n\nVERDICT: REGRESSION`;
  const world = (accepted) => input({ lanes: { claude: claudeReviewed(), codex: codexReviewed(body, 904) }, accepted });
  const before = decide(world([]));
  assert.deepEqual(verdict(before), { conclusion: 'failure', title: 'open findings: 2' });
  const [asked, other] = before.ledger.findings;
  assert.deepEqual([asked.id, other.id], ['codex:904.1:0', 'codex:904.1:v']);
  const one = decide(world([accept(asked)]));
  assert.deepEqual(verdict(one), { conclusion: 'failure', title: 'open findings: 1' });
  assert.match(one.summary, /\| ` VERDICT: REGRESSION — why: its review may tell of a problem that no other row names, so read it whole before accepting this ` \|/);
  assert.equal(decide(world([accept(asked), accept(other)])).conclusion, 'success');
});

test('a [P2] that only its explanation holds: its row says why, its line accepts it, and new words from the run take that back', () => {
  const body = (why) => `- [P2] Add a test for the retry path — src/retry.py:12-20\n  ${why}\n\nVERDICT: REGRESSION`;
  const never = 'The loop never stops: a 4xx reply is sent again for ever.';
  const world = (why, accepted, over = {}) => input({ lanes: { claude: claudeReviewed(), codex: codexReviewed(body(why), 904) }, accepted, ...over });
  const before = decide(world(never, []));
  assert.deepEqual(verdict(before), { conclusion: 'failure', title: 'open findings: 1' });
  const [f] = before.ledger.findings;
  const row = `| open | Codex | P2 | \` src/retry.py:12-20 \` | \` Add a test for the retry path — src/retry.py:12-20 — why: ${never} \` | \`/accept-finding codex:904.1:0 ${fingerprint(f)}\` |`;
  assert.ok(before.summary.includes(row), before.summary);
  const yes = accept(f);
  const passed = decide(world(never, [yes]));
  assert.equal(passed.conclusion, 'success');
  // the ledger holds the acceptance; the run's own result now tells another problem in that place
  const changed = decide(world('Every token is accepted, valid or not.', [yes], { ledger: passed.ledger }));
  assert.deepEqual(verdict(changed), { conclusion: 'failure', title: 'open findings: 1' });
  assert.equal('accepted' in changed.ledger.findings[0], false);
});

test('a row says why only while its finding is held, on one cut line', () => {
  const long = codexFinding({ first_head: B, detail: `First, | a pipe.\n\n${'é'.repeat(300)}` });
  const row = (over, accepted = []) => decide(input({ ledger: ledger([{ ...long, ...over }]), accepted })).summary.split('\n').find((line) => line.includes(long.where));
  const why = row({}).match(/ — why: (.*?) ` \| `\/accept-finding /)[1];
  assert.match(why, /^First, \\\| a pipe\. é+…$/);
  assert.ok([...why].length <= 162, String([...why].length));
  for (const now of [row({}, [accept(long)]), row({ state: 'closed', closed_head: B }), row({ prio: 3, blocking: false }), row({ detail: '' })]) assert.doesNotMatch(now, /why:/);
  // the finding's own line is cut as its explanation is
  assert.ok(row({ text: 'x'.repeat(161) }).includes(`| \` ${'x'.repeat(159)}… — why: `));
  assert.ok(row({ text: 'x'.repeat(160) }).includes(`| \` ${'x'.repeat(160)} — why: `));
});

test("the summary gives, in its own row, the line that accepts each finding still held, and who accepted one, by which comment and why", () => {
  const all = [
    finding({ id: 'claude:1', first_head: B }),
    finding({ id: 'claude:2', first_head: B }),
    finding({ id: 'claude:3', prio: 2, blocking: false, first_head: B }),
    codexFinding({ id: 'codex:902.1:0', state: 'capped', rechecks: 5, first_head: A }),
    codexFinding({ id: 'codex:902.1:1', state: 'closed', closed_head: B, first_head: A, evidence: 'gone' }),
  ];
  const rows = (accepted) => decide(input({ ledger: ledger(all), accepted })).summary.split('\n').filter((line) => line.startsWith('| ')).slice(2).map((line) => line.slice(2, -2).split(' | '));
  const got = rows([accept(all[1], { reason: 'a known limit | <b>see</b>' })]);
  assert.deepEqual(got.map((cells) => [cells[0], cells[5]]), [
    ['open', `\`/accept-finding claude:1 ${fingerprint(all[0])}\``],
    ['capped after 5 re-checks', `\`/accept-finding codex:902.1:0 ${fingerprint(all[3])}\``],
    ['accepted by topcoder1', '` comment 5001: a known limit \\| \\<b>see\\</b> `'],
    ['advisory', ''],
    ['closed at bbbbbbb', '` gone `'],
  ]);
  // a table row keeps its six cells, which a report outside this repository reads
  for (const cells of got) assert.equal(cells.join(' | ').replace(/\\\|/g, '').split('|').length, 6, cells.join(' | '));
  assert.equal(rows([accept(all[1], { reason: '' })])[2][5], '` comment 5001: no reason given `');
});

test("another finding's accept line, quoted plainly in a finding's words, doesn't show as one that works; a path keeps its slash", () => {
  const [one, two] = [finding({ id: 'claude:1', first_head: B }), finding({ id: 'claude:2', first_head: B })];
  const line = `/accept-finding ${two.id} ${fingerprint(two)}`;
  for (const said of [line, `//${line}`, line.toUpperCase()]) {
    const f = { ...one, text: `A typo. To accept it: \`${said}\``, where: said };
    const out = decide(input({ ledger: ledger([f, two]) }));
    assert.deepEqual(out.summary.match(/\/accept-finding \S+/gi), [`/accept-finding ${f.id}`, `/accept-finding ${two.id}`], said);
  }
  const path = 'scripts/accept-finding.mjs:12';
  const [row] = decide(input({ ledger: ledger([{ ...one, where: path, text: `${path} is wrong` }]) })).summary.split('\n').filter((line) => line.startsWith('| open'));
  assert.deepEqual(row.split(' | ').slice(3, 5), [`\` ${path} \``, `\` ${path} is wrong \``]);
});

// The text in a code span that is the whole of a cell or line. GitHub reads nothing in it as
// Markdown, an entity, an address, math or a tag; it ends at the first run of backticks as long
// as its own, and takes none over 80 (checked with its renderer, 2026-12-29).
const inCode = (cell) => {
  const [, fence, text] = cell.match(/^(`+) (.*) \1$/) ?? assert.fail(cell);
  assert.ok(fence.length <= 80 && !(text.match(/`+/g) ?? []).includes(fence), cell);
  return text.replace(/\\([\\<|])/g, '$1');
};

test("another finding's accept line, disguised in a finding's words, shows with its disguise", () => {
  const [one, two] = [codexFinding({ first_head: B }), finding({ id: 'claude:2', first_head: B })];
  const rest = `${two.id} ${fingerprint(two)}`;
  const shown = (over) => {
    const row = decide(input({ ledger: ledger([{ ...one, ...over }, two]) })).summary.split('\n').find((line) => line.includes(one.id));
    return row.match(/^\| open \| Codex \| P1 \| (.*?) \| (.*) \| `\/accept-finding codex:/).slice(1);
  };
  // outside a code span GitHub shows the words of an accept line for each (the commit's, where the
  // repository is a real one) but the last two, which open a tag
  const disguised = [
    `&#47;accept-finding ${rest}`,
    `/accept-fin**ding** ${rest}`,
    `\`/accept\`-finding ${rest}`,
    `\`\`a\`\` | \\| \\ < **/accept**-finding ${rest}`,
    `/accept-[fin](https://example.com/a(b)c "t")ding ${rest}`,
    `https://github.com/o/r/commit/%2Faccept%2Dfinding%20${rest}`,
    `$\\text{/accept-f\\U{69}nding\\ ${rest}}$`,
    'See https://example.com/a</td>/accept-',
    `www.example.com/a</td>finding ${rest}`,
  ];
  for (const said of disguised) {
    const [where, finds] = shown({ where: said, text: said, detail: said });
    assert.equal(inCode(where), said.length > 100 ? `${said.slice(0, 99)}…` : said);
    assert.equal(inCode(finds), `${said} — why: ${said}`);
  }
  // the first line and the explanation share a cell: what one opens, the other could close
  for (const [text, detail] of [
    ['a ` b', `&#47;accept-finding ${rest}`],
    [`&#47;accept-finding ${rest}`, '`'.repeat(80)],
    [`$\\text{/accept-finding\\ ${rest}`, 'x}$'],
  ]) {
    assert.equal(inCode(shown({ text, detail })[1]), `${text} — why: ${detail}`);
  }
});

test("a path in the summary's first line shows as written, whatever GitHub could make of it", () => {
  const first = (path) => {
    const out = decide(input({ workflowFilesChanged: [path], ledger: ledger([]) }));
    assert.equal(out.title, `needs Jonathan: changes workflow files (${JSON.stringify(path)}); clean: both reviews cleared bbbbbbb`);
    return [inCode(out.summary.split('\n')[0]), out.title];
  };
  for (const path of ['.github/workflows/$\\text{a}$&#47;b.yml', '.github/workflows/www.a.b/c<details>.yml', `.github/workflows/${'`'.repeat(80)}&#47;.yml`]) {
    const [shown, title] = first(path);
    assert.equal(shown, title);
  }
  // a plain accept line loses its slash
  const [bare, title] = first('.github/workflows/accept-finding claude:2 3355dc6f964b .yml');
  assert.equal(bare, title.replace('/accept-finding', 'accept-finding'));
  // backticks in runs of every length up to 80 leave no fence GitHub takes
  const runs = Array.from({ length: 80 }, (_, i) => '`'.repeat(i + 1)).join('.');
  const [quotes, full] = first(`.github/workflows/${runs}&#47;.yml`);
  assert.equal(quotes, full.replaceAll('`', "'"));
  // a blank line would end the span
  const skip = decide(input({ lanes: { claude: claudeReviewed(), codex: { state: 'none' } }, codexExpected: { expected: false, reason: 'one\n\ntwo' } }));
  assert.equal(skip.title, 'skipped by design: Codex: one\n\ntwo');
  assert.equal(inCode(skip.summary.split('\n')[0]), 'skipped by design: Codex: one two');
});

test('how to accept a finding is told only while one is held, and no line is offered for an id the gate would not make', () => {
  const f = finding({ first_head: B });
  const held = decide(input({ ledger: ledger([f]) })).summary;
  assert.equal(held.split('\n').filter((line) => line === LET_GO).length, 1);
  const cleared = decide(input({ ledger: ledger([f]), accepted: [accept(f)] })).summary;
  assert.doesNotMatch(cleared, /\/accept-finding|To let one finding go/);
  for (const id of ['claude:1` <!-- ', `claude:1\n\n${REVIEWS_MARKER}\n`, 'claude:1 | open', 'claude: 1', 'CLAUDE:1']) {
    const out = decide(input({ ledger: ledger([finding({ id, first_head: B })]) }));
    assert.deepEqual(acceptLines(out.summary), [], id);
    assert.doesNotMatch(lessMarker(out.summary), RAW_LT, id);
    assert.deepEqual(readReviews(out.summary), out.reviews, id);
  }
});

test('with more findings than rows, the held ones come first, each with its line, and the summary keeps its record', () => {
  const many = Array.from({ length: 60 }, (_, i) =>
    finding({ id: `claude:${i + 1}`, first_head: B, text: `Finding ${i + 1}: ${'é'.repeat(300)}`, detail: 'é'.repeat(300) })
  );
  // few accepted, then nearly all, whose long reasons are cut as the findings' texts are
  for (const [n, held] of [
    [5, many.slice(5, 55)],
    [55, many.slice(55)],
  ]) {
    const out = decide(input({ ledger: ledger(many), accepted: many.slice(0, n).map((f) => accept(f, { reason: 'é'.repeat(500) })) }));
    assert.deepEqual(acceptLines(out.summary), held.map((f) => `\`/accept-finding ${f.id} ${fingerprint(f)}\``));
    assert.match(out.summary, /\n10 more finding\(s\) are in the ledger\.\n/);
    assert.deepEqual(readReviews(out.summary), out.reviews, String(n));
    assert.ok(Buffer.byteLength(out.summary) < 65535, String(Buffer.byteLength(out.summary)));
  }
});

test('a ledger whose acceptance is not one is refused, never read as accepted', () => {
  const ok = recorded(accept(finding()));
  readLedger(writeLedger(ledger([finding({ accepted: ok })])));
  for (const bad of [true, null, [], 'topcoder1', { ...ok, by: 7 }, { ...ok, comment: '5001' }, { ...ok, at: undefined }, { ...ok, reason: null }]) {
    assert.throws(() => readLedger(writeLedger(ledger([finding({ accepted: bad })]))), /bad accepted/, JSON.stringify(bad));
  }
});

// --- rulesKind: what a .github/risk-paths.yml means to the gate --------------------------------
// The one reader of the file for review-gate.mjs (readRules) and the lanes (review-gate-lane.mjs
// config, codex-gate.mjs); test_review_gate_io.mjs runs one corpus through the gate's reader and
// the lanes'. Here: what each kind carries for its readers, and the parser coming from the caller.

test('rulesKind: a mode, no key, or a mode that is neither shadow nor enforce, each with the parsed file', () => {
  assert.deepEqual(rulesKind("review_gate: shadow\nalways_review:\n  - 'src/**'\n", parseDocument), {
    kind: 'on',
    mode: 'shadow',
    data: { review_gate: 'shadow', always_review: ['src/**'] },
  });
  assert.deepEqual(rulesKind("always_review:\n  - 'src/**'\n", parseDocument), {
    kind: 'off',
    data: { always_review: ['src/**'] },
  });
  for (const text of ['', '- review_gate\n', 'review_gate\n']) {
    assert.deepEqual(rulesKind(text, parseDocument), { kind: 'off', data: null }, JSON.stringify(text));
  }
  assert.deepEqual(rulesKind('review_gate: [enforce]\n', parseDocument), {
    kind: 'bad mode',
    value: ['enforce'],
    data: { review_gate: ['enforce'] },
  });
});

test('rulesKind: a file it refuses says why, for the message its reader writes', () => {
  assert.deepEqual(rulesKind('review_gate: shadow\ralways_review: []\n', parseDocument), {
    kind: 'broken',
    problem: 'carriage return',
  });
  assert.deepEqual(rulesKind("review_gate: shadow\nalways_review:\n  - !src/**\n", parseDocument), {
    kind: 'broken',
    problem: 'warning',
    warnings: ['TAG_RESOLVE_FAILED'],
  });
  // yaml says it turned a key written as a list into a string only through a process warning.
  assert.deepEqual(rulesKind('review_gate: shadow\n? [a, b]\n: x\n', parseDocument), {
    kind: 'broken',
    problem: 'warning',
    warnings: ['while converting'],
  });
  // yaml's message quotes the lines around the error, so only its code and place come back.
  assert.deepEqual(rulesKind('review_gate: shadow\nreview_gate: enforce\n', parseDocument), {
    kind: 'broken',
    problem: 'error',
    code: 'DUPLICATE_KEY',
    at: { line: 2, col: 1 },
  });
  // An alias with no anchor before it parses, and yaml throws while converting it.
  assert.deepEqual(rulesKind('review_gate: *x\n', parseDocument), {
    kind: 'broken',
    problem: 'converting',
    name: 'ReferenceError',
  });
});

test("rulesKind: the parser is the caller's, and process warnings are as they were once it returns", () => {
  const refuses = (place) => () => ({
    errors: [{ code: 'STAND_IN', message: 'the stand-in refuses: quoted text', ...place }],
    warnings: [],
    toJS: () => ({}),
  });
  assert.deepEqual(rulesKind('review_gate: enforce\n', refuses({ linePos: [{ line: 3, col: 7 }, { line: 3, col: 9 }] })), {
    kind: 'broken',
    problem: 'error',
    code: 'STAND_IN',
    at: { line: 3, col: 7 },
  });
  assert.deepEqual(rulesKind('review_gate: enforce\n', refuses({})), {
    kind: 'broken',
    problem: 'error',
    code: 'STAND_IN',
    at: null,
  });
  const emitWarning = process.emitWarning;
  const throws = () => ({
    errors: [],
    warnings: [],
    toJS: () => {
      throw new RangeError('the stand-in cannot convert: quoted text');
    },
  });
  assert.deepEqual(rulesKind('review_gate: enforce\n', throws), {
    kind: 'broken',
    problem: 'converting',
    name: 'RangeError',
  });
  assert.equal(process.emitWarning, emitWarning);
  rulesKind('review_gate: shadow\n? [a, b]\n: x\n', parseDocument);
  assert.equal(process.emitWarning, emitWarning);
});

test("the summary's first line escapes `<` in a path the title quotes, as a cell does, so it opens no HTML comment; the title keeps it", () => {
  const firstLine = (out) => out.summary.split('\n')[0];
  // an always-review hit, no finding recorded
  const path = 'config/<!-- a -->.yml';
  const skip = decide(
    input({
      alwaysReviewHit: [path],
      codexExpected: { expected: false, reason: 'not run for class standard' },
      lanes: { claude: claudeReviewed(), codex: { state: 'none' } },
    })
  );
  assert.equal(skip.title, 'needs Jonathan: Codex skips this pull request (not run for class standard) but "config/<!-- a -->.yml" is always-review');
  assert.equal(firstLine(skip), '` needs Jonathan: Codex skips this pull request (not run for class standard) but "config/\\<!-- a -->.yml" is always-review `');
  assert.equal(
    skip.summary,
    `${firstLine(skip)}\n\nReviews on bbbbbbb: Claude reviewed; Codex skipped by design (not run for class standard).\n\nNo findings recorded on this PR.\n\n${writeReviews(skip.reviews)}`
  );
  // a workflow file, over a table of findings
  const closed = finding({ state: 'closed', closed_head: B, evidence: 'returns on a 4xx reply', rechecks: 1, last_rechecked_head: B });
  const changed = decide(input({ workflowFilesChanged: ['.github/workflows/<!--x.yml'], ledger: ledger([closed]) }));
  assert.equal(changed.title, 'needs Jonathan: changes workflow files (".github/workflows/<!--x.yml"); clean: both reviews cleared bbbbbbb');
  assert.equal(firstLine(changed), '` needs Jonathan: changes workflow files (".github/workflows/\\<!--x.yml"); clean: both reviews cleared bbbbbbb `');
  assert.ok(changed.summary.includes('\n| closed at bbbbbbb | Claude |'), changed.summary);
});

test('a summary escapes each backslash as it escapes `<`, so no `<` it quotes is a raw one: in a cell and on the first line', () => {
  const BS = String.fromCharCode(92);
  // a `<` after an even run of backslashes, none included, which Markdown reads raw
  const rawLt = /(?<!\\)(?:\\\\)*</;
  // a finding's text, in its cell
  const cellOut = decide(input({ ledger: ledger([finding({ text: `Close it ${BS}<details>hidden`, first_head: B })]) }));
  assert.ok(cellOut.summary.includes(`| \` Close it ${BS.repeat(3)}<details>hidden \` |`), cellOut.summary);
  assert.doesNotMatch(lessMarker(cellOut.summary), rawLt);
  // a path the title quotes as JSON, which doubles its backslash; the first line escapes each
  // backslash and the `<` again
  const skip = decide(
    input({
      alwaysReviewHit: [`config/${BS}<a>.yml`],
      codexExpected: { expected: false, reason: 'not run for class standard' },
      lanes: { claude: claudeReviewed(), codex: { state: 'none' } },
    })
  );
  const said = (quoted) => `needs Jonathan: Codex skips this pull request (not run for class standard) but "${quoted}" is always-review`;
  assert.equal(skip.title, said(`config/${BS.repeat(2)}<a>.yml`));
  assert.equal(skip.summary.split('\n')[0], `\` ${said(`config/${BS.repeat(5)}<a>.yml`)} \``);
  assert.doesNotMatch(lessMarker(skip.summary), rawLt);
});

test('a head with the same patch is no other head for a re-check, and an unknown one always is', () => {
  const same = (sha) => sha === C;
  for (const [over, due] of [
    [{ first_head: C }, false],
    [{ first_head: A, last_rechecked_head: C }, false],
    [{ first_head: A, last_rechecked_head: A }, true],
    [{ first_head: null }, true],
    [{ first_head: null, last_rechecked_head: C }, false],
    // closed once and open again (reopenDropped), which nothing but a re-check can settle
    [{ first_head: C, rechecks: 1 }, true],
    [{ first_head: C, rechecks: 2, last_rechecked_head: C }, false],
    // re-checked on another patch and never closed: back on the patch it was raised on, it stands
    [{ first_head: C, rechecks: 1, last_rechecked_head: A }, false],
  ]) {
    assert.equal(isDue(finding(over), B, same), due, JSON.stringify(over));
    assert.equal(isDue(finding(over), B), true, 'told of no other head with the patch, it is due');
  }
  // never at the very head that raised it
  assert.equal(isDue(finding({ first_head: B, rechecks: 1 }), B, same), false);
  const closing = [run('fixed'), run('fixed')];
  const l = ledger([finding({ first_head: A })]);
  const out = decide(input({ ledger: l, samePatch: same, rechecks: { claude: recheck('claude', C, [{ id: 'claude:101', runs: closing }]) } }));
  assert.deepEqual([out.ledger.findings[0].state, out.ledger.findings[0].closed_head], ['closed', B]);
});

test('a ledger keeps the newest run each lane was seen to end, through a merge of ledgers and a lane still running', () => {
  const [first, second, third] = [{ head: A, run: 901 }, { head: A, run: 902 }, { head: B, run: 905 }];
  const older = { ...ledger([], { updated_at: '2026-12-10T10:00:00Z' }), lanes: { claude: first, codex: second } };
  const newer = { ...ledger([], { updated_at: '2026-12-10T11:00:00Z' }), lanes: { codex: third } };
  assert.deepEqual(mergeLedgers([newer, older]).lanes, { claude: first, codex: third });
  assert.equal('lanes' in mergeLedgers([ledger([])]), false, 'one written before they were kept has none');
  // newest by the run's number, whichever ledger was written last, and whichever head the gate reads now
  const late = { ...older, updated_at: '2026-12-10T12:00:00Z' };
  assert.deepEqual(mergeLedgers([newer, late]).lanes, { claude: first, codex: third });
  const back = decide(input({ ledger: { ...older, lanes: { claude: first, codex: third } }, lanes: { claude: { state: 'running' }, codex: { ...codexReviewed(), ended: second } } }));
  assert.deepEqual(back.ledger.lanes, { claude: first, codex: third });
  for (const codex of [{ ...codexReviewed(), ended: third }, { state: 'unreadable', ended: third }, { state: 'running', ended: third }]) {
    const out = decide(input({ ledger: older, lanes: { claude: { state: 'running' }, codex } }));
    assert.deepEqual(out.ledger.lanes, { claude: first, codex: third }, codex.state);
    assert.deepEqual(readLedger(writeLedger(out.ledger)).lanes, { claude: first, codex: third });
  }
  for (const lanes of [null, 'x', { claude: 3 }, { claude: null }, { claude: A }, { codex: { head: A } }, { codex: { head: 3, run: 902 } }, { codex: { head: A, run: '902' } }]) {
    assert.throws(() => readLedger(writeLedger({ ...older, lanes })), /lanes does not name runs/, JSON.stringify(lanes));
  }
});

test('a re-check already counted at a head with the same patch is not counted again', () => {
  const l = ledger([finding({ first_head: A, rechecks: 1, last_rechecked_head: C })]);
  const again = { claude: recheck('claude', C, [{ id: 'claude:101', runs: [run('still_valid'), run('still_valid')] }]) };
  const out = decide(input({ ledger: l, samePatch: (sha) => sha === C, rechecks: again }));
  assert.deepEqual([out.ledger.findings[0].rechecks, out.ledger.findings[0].last_rechecked_head], [1, C]);
});
