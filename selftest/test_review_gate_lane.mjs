// The review lanes' side of the review gate: review-gate-lane.mjs (config, claim, result)
// and codex-gate.mjs's two review-gate inputs. Synthetic fixtures only.
//
// Run: node --test selftest/test_review_gate_lane.mjs
// (selftest/test_review_gate_node.py runs it under pytest.)

import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const SCRIPTS = fileURLToPath(new URL('../.github/scripts/', import.meta.url));
const REPO = 'example/app';
const HEAD = 'a'.repeat(40);

// Imported per test, so the codex-gate tests below still run (and fail for their own
// reason) while the lane script is missing.
const lane = () => import('../.github/scripts/review-gate-lane.mjs');

function fixture(name) {
  return readFileSync(new URL(`./fixtures/review-gate/${name}`, import.meta.url));
}

const scratches = [];
function scratch() {
  const dir = mkdtempSync(join(tmpdir(), 'review-gate-lane-test-'));
  scratches.push(dir);
  return dir;
}
after(() => {
  for (const dir of scratches) rmSync(dir, { recursive: true, force: true });
});

// --- config: the gate's mode, read as the gate reads it -------------------------------------

// A fake `gh`: .github/risk-paths.yml per ref from `files` (a Buffer; a ref that isn't there
// is a 404) as GitHub's contents API answers, its base64 wrapped at 60 characters beside the
// file's size, unless `answer` reshapes that answer; the repository's default branch; and
// `failures` 502s before any answer.
function fakeGh(files, { defaultBranch = 'main', failures = 0, encoding = 'base64', answer = (a) => a, repoAnswer } = {}) {
  const calls = [];
  let failing = failures;
  const gh = (args) => {
    calls.push(args.join(' '));
    if (failing > 0) {
      failing -= 1;
      throw Object.assign(new Error('gh: Bad Gateway (HTTP 502)'), { status: 502 });
    }
    assert.equal(args[0], 'api', `fake gh: unexpected call ${args.join(' ')}`);
    const contents = args.indexOf(`repos/${REPO}/contents/.github/risk-paths.yml`);
    if (contents >= 0) {
      assert.deepEqual(args.slice(1, 3), ['-X', 'GET']);
      const ref = args[args.indexOf('-f') + 1].replace(/^ref=/, '');
      const file = files[ref];
      if (file === undefined) throw Object.assign(new Error('gh: Not Found (HTTP 404)'), { status: 404 });
      const content = file.toString('base64').replace(/.{1,60}/g, '$&\n');
      return JSON.stringify(answer({ encoding, size: file.length, content }));
    }
    if (args[1] === `repos/${REPO}`) return JSON.stringify(repoAnswer ?? { default_branch: defaultBranch });
    throw new Error(`fake gh: unexpected call ${args.join(' ')}`);
  };
  return { gh, calls };
}

async function config(files, { base = 'main', fallback, ghOptions = {}, extra = [] } = {}) {
  const { main } = await lane();
  const { gh, calls } = fakeGh(files, ghOptions);
  const dir = scratch();
  const out = [];
  const err = [];
  const argv = ['config', '--repo', REPO, '--base', base, ...(fallback === undefined ? [] : ['--default', fallback])];
  const code = main([...argv, ...extra], {
    gh,
    env: { RUNNER_TEMP: dir },
    stdout: (s) => out.push(s),
    stderr: (s) => err.push(s),
  });
  const written = join(dir, 'review-gate', 'risk-paths.yml');
  return {
    code,
    stdout: out.join(''),
    stderr: err.join(''),
    calls,
    file: existsSync(written) ? readFileSync(written) : null,
  };
}

test('config: review_gate enforce or shadow prints that mode and keeps the base file byte for byte', async () => {
  for (const mode of ['enforce', 'shadow']) {
    const raw = fixture(`risk-paths-${mode}.yml`);
    const r = await config({ main: raw });
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stdout, `mode=${mode}\n`);
    assert.deepEqual(r.file, raw);
  }
});

test('config: no review_gate key, no file, or a file that is not a mapping is off: an empty mode and no file', async () => {
  for (const files of [
    { main: fixture('risk-paths-no-key.yml') },
    {},
    { main: Buffer.from('- a\n- b\n') },
    { main: Buffer.from('') },
  ]) {
    const r = await config(files);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stdout, 'mode=\n');
    assert.equal(r.file, null);
  }
});

test('config: a file the gate calls a config error keeps the lanes publishing, under the enforce name', async () => {
  const cases = {
    'a parse error': fixture('risk-paths-broken.yml'),
    'a lone carriage return': Buffer.from('review_gate: shadow\ralways_review:\n  - src/**\n'),
    'a tag yaml warns about': Buffer.from('review_gate: shadow\nalways_review:\n  - !src/**\n'),
    'a key yaml turns into a string': Buffer.from('review_gate: shadow\n? [a, b]\n: x\n'),
    'a misspelt mode': Buffer.from('review_gate: Shadow\n'),
    'a mode that is not a string': Buffer.from('review_gate: [shadow]\n'),
    'an empty mode': Buffer.from('review_gate:\n'),
  };
  for (const [why, raw] of Object.entries(cases)) {
    const r = await config({ main: raw });
    assert.equal(r.code, 0, `${why}: ${r.stderr}`);
    assert.equal(r.stdout, 'mode=enforce\n', why);
    assert.deepEqual(r.file, raw, why);
  }
});

test('config: a CRLF file is not broken (control for the lone carriage return)', async () => {
  const r = await config({ main: Buffer.from('review_gate: shadow\r\nalways_review:\r\n  - src/**\r\n') });
  assert.equal(r.stdout, 'mode=shadow\n');
});

test("config: no file on the base branch reads the default branch's, as the gate does", async () => {
  const r = await config({ main: fixture('risk-paths-shadow.yml') }, { base: 'release', fallback: 'main' });
  assert.equal(r.stdout, 'mode=shadow\n');
  assert.deepEqual(r.file, fixture('risk-paths-shadow.yml'));
  assert.ok(r.calls.some((c) => c.includes('ref=release')));
  assert.ok(r.calls.some((c) => c.includes('ref=main')));
  assert.ok(!r.calls.some((c) => c === `api repos/${REPO}`), 'the default branch came from --default');
});

test('config: with no --default the default branch comes from the repository', async () => {
  const r = await config(
    { trunk: fixture('risk-paths-enforce.yml') },
    { base: 'release', ghOptions: { defaultBranch: 'trunk' } }
  );
  assert.equal(r.stdout, 'mode=enforce\n');
  assert.ok(r.calls.includes(`api repos/${REPO}`));
  assert.ok(r.calls.some((c) => c.includes('ref=trunk')));
});

// The gate refuses a repository answer without its default branch; so does the lane.
test('config: a repository answer without a default branch fails the read', async () => {
  for (const repoAnswer of [{}, { default_branch: '' }, { default_branch: 7 }, []]) {
    const r = await config({}, { base: 'feature', ghOptions: { repoAnswer } });
    assert.equal(r.code, 1, JSON.stringify(repoAnswer));
    assert.equal(r.stdout, '');
    assert.equal(r.file, null);
  }
});

test('config: a base branch that is the default branch is read once', async () => {
  const r = await config({}, { base: 'main', fallback: 'main' });
  assert.equal(r.stdout, 'mode=\n');
  assert.equal(r.calls.filter((c) => c.includes('contents/')).length, 1);
});

test('config: a file on the base branch wins over the default branch', async () => {
  const r = await config(
    { release: fixture('risk-paths-no-key.yml'), main: fixture('risk-paths-enforce.yml') },
    { base: 'release', fallback: 'main' }
  );
  assert.equal(r.stdout, 'mode=\n');
  assert.ok(!r.calls.some((c) => c.includes('ref=main')));
});

test('config: a read that fails is exit 1 with nothing printed and nothing written', async () => {
  const r = await config({ main: fixture('risk-paths-enforce.yml') }, { ghOptions: { failures: 99 } });
  assert.equal(r.code, 1);
  assert.equal(r.stdout, '');
  assert.equal(r.file, null);
  assert.match(r.stderr, /risk-paths\.yml/);
});

test('config: an answer without base64 content is exit 1', async () => {
  const r = await config({ main: fixture('risk-paths-enforce.yml') }, { ghOptions: { encoding: 'none' } });
  assert.equal(r.code, 1);
  assert.equal(r.stdout, '');
});

// The contents API can answer with part of a file, or none, beside its full size. The lane takes
// only a whole answer, as the gate does (review-gate-core.mjs, wholeFile): a mode read from part
// of the rules could differ from the one the gate reads.
test('config: an answer that does not bring the whole file is exit 1, as the gate reads it', async () => {
  const raw = fixture('risk-paths-enforce.yml');
  const packed = raw.toString('base64');
  for (const [name, answer] of [
    ['a short content', (a) => ({ ...a, content: raw.subarray(0, 20).toString('base64') })],
    ['an empty content', (a) => ({ ...a, content: '' })],
    ['no size', ({ size, ...a }) => a],
    ['a size in a string', (a) => ({ ...a, size: String(a.size) })],
    ['a size one byte short', (a) => ({ ...a, size: a.size - 1 })],
    ['content that is not base64', (a) => ({ ...a, content: `${packed.slice(0, -4)}!!!!` })],
    ['base64 cut inside a group', (a) => ({ ...a, content: packed.slice(0, -1) })],
  ]) {
    const r = await config({ main: raw }, { ghOptions: { answer } });
    assert.equal(r.code, 1, name);
    assert.equal(r.stdout, '', name);
    assert.equal(r.file, null, name);
    assert.match(r.stderr, /risk-paths\.yml on main came back without its whole content/, name);
  }
  // unwrapped, as well as wrapped as GitHub sends it, the whole file reads
  const unwrapped = await config({ main: raw }, { ghOptions: { answer: (a) => ({ ...a, content: packed }) } });
  assert.equal(unwrapped.code, 0, unwrapped.stderr);
  assert.equal(unwrapped.stdout, 'mode=enforce\n');
  assert.deepEqual(unwrapped.file, raw);
});

test('config: a bad command line is exit 2 before any call', async () => {
  const { main } = await lane();
  for (const argv of [
    ['config', '--base', 'main'],
    ['config', '--repo', REPO],
    ['config', '--repo', 'not a repo', '--base', 'main'],
    ['config', '--repo', REPO, '--base', 'main', '--bogus', 'x'],
    ['config', '--repo', REPO, '--repo', REPO, '--base', 'main'],
    ['nonsense'],
    [],
  ]) {
    const calls = [];
    const code = main(argv, { gh: (a) => calls.push(a), env: {}, stdout: () => {}, stderr: () => {} });
    assert.equal(code, 2, argv.join(' '));
    assert.deepEqual(calls, []);
  }
});

test('makeGh: three tries 5 s then 10 s apart; a 404 is an answer, tried once', async () => {
  const { makeGh } = await lane();
  const slept = [];
  let n = 0;
  const flaky = makeGh({
    run: () => {
      n += 1;
      if (n < 3) throw Object.assign(new Error('failed'), { stderr: 'gh: Bad Gateway (HTTP 502)' });
      return '{"ok":true}';
    },
    sleep: (ms) => slept.push(ms),
  });
  assert.equal(flaky(['api', 'x']), '{"ok":true}');
  assert.deepEqual(slept, [5000, 10000]);

  let tries = 0;
  const missing = makeGh({
    run: () => {
      tries += 1;
      throw Object.assign(new Error('failed'), { stderr: 'gh: Not Found (HTTP 404)' });
    },
    sleep: () => assert.fail('a 404 is not retried'),
  });
  assert.throws(
    () => missing(['api', 'x']),
    (e) => e.status === 404
  );
  assert.equal(tries, 1);

  let always = 0;
  const down = makeGh({
    run: () => {
      always += 1;
      throw Object.assign(new Error('failed'), { stderr: 'gh: Service Unavailable (HTTP 503)' });
    },
    sleep: () => {},
  });
  assert.throws(
    () => down(['api', 'x']),
    (e) => e.status === 503
  );
  assert.equal(always, 3);
});

// --- claim: Claude's final message -----------------------------------------------------------

test("claim: the prompt's three summary forms", async () => {
  const { claudeClaim } = await lane();
  assert.deepEqual(claudeClaim('No issues found. Diff is small and contained.'), {
    outcome: 'reviewed',
    claimed_count: 0,
  });
  assert.deepEqual(claudeClaim('Flagged 2 issues inline — see comments.'), { outcome: 'reviewed', claimed_count: 2 });
  assert.deepEqual(claudeClaim('Flagged 1 issue inline.'), { outcome: 'reviewed', claimed_count: 1 });
  assert.deepEqual(claudeClaim('Skipped: changes are docs-only / out of review scope.'), {
    outcome: 'skipped',
    skip_reason: 'docs_only',
  });
});

test('claim: "flagged N" claims only where the first line that is not blank opens with it, as the other two forms are read', async () => {
  const { claudeClaim } = await lane();
  // A "flagged N" later in the line claims nothing: the line opens with "No issues found".
  assert.deepEqual(claudeClaim('No issues found; an earlier pass flagged 2 issues inline.'), {
    outcome: 'reviewed',
    claimed_count: 0,
  });
  // ...or later in the message.
  assert.deepEqual(claudeClaim('Flagged 2 bugs inline.\nFLAGGED 12 problems inline. Flagged 3 findings inline.'), {
    outcome: 'reviewed',
    claimed_count: 2,
  });
  assert.deepEqual(claudeClaim('No issues found.\n\nFlagged 3 issues inline — see comments.'), {
    outcome: 'reviewed',
    claimed_count: 0,
  });
  assert.deepEqual(claudeClaim('Skipped: docs only. Flagged 1 issue inline.'), {
    outcome: 'skipped',
    skip_reason: 'docs_only',
  });
  // A line that opens with anything else is no summary the prompt asks for.
  assert.deepEqual(claudeClaim('Reviewed the diff and flagged 2 issues inline.'), { outcome: 'error' });
  // Stricter than the guard, which needs the word "inline" before it reads a claim.
  assert.deepEqual(claudeClaim('Flagged 2 issues — see comments.'), { outcome: 'reviewed', claimed_count: 2 });
});

test('claim: the first line may carry markdown emphasis, a quote mark or a CRLF', async () => {
  const { claudeClaim } = await lane();
  assert.deepEqual(claudeClaim('**No issues found.** Diff is small.'), { outcome: 'reviewed', claimed_count: 0 });
  assert.deepEqual(claudeClaim('\n\n> Flagged 3 issues inline — see comments.\r\n'), {
    outcome: 'reviewed',
    claimed_count: 3,
  });
  assert.deepEqual(claudeClaim('**Skipped:** changes are docs-only.'), {
    outcome: 'skipped',
    skip_reason: 'docs_only',
  });
});

// Claude at times says what it checked first and gives its one-line summary after it. Read from
// there, one of the five real reviews that read as clean had said it skipped most of the change.
// So a summary after the first line stays an error: that costs a re-run, a wrong pass a review.
test('claim: a summary after the first line is an error, whether or not it reads as clean', async () => {
  const { claudeClaim } = await lane();
  for (const text of [
    'The fix is correct and I found no bugs in it. I did not run the tests.\n\nNo issues found.',
    'I read about half of the diff.\n\nNo issues found in the portion reviewed; review incomplete for the rest.',
    'One bug: `a.py:12` drops the error.\n\nNo issues found other than the one above.',
    '### Logic\n\n`retry()` in `a.py` drops the error.\n\n### SQL safety\n\nNo issues found.',
    'I traced both callers.\n\nFlagged 2 issues inline — see comments.',
    'The diff changes only docs.\n\nSkipped: changes are docs-only / out of review scope.',
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'error' }, JSON.stringify(text));
  }
});

test('claim: "flagged N" may say what kind of issue, in the words real reviews use', async () => {
  const { claudeClaim } = await lane();
  for (const [text, count] of [
    ['Flagged 2 low-severity issues inline: the new rule contradicts another.', 2],
    ['Flagged 1 low-impact issue inline: a second take-back gets no comment.', 1],
    ['Flagged 1 moderate-confidence issue inline: a redirect may be recorded.', 1],
    ['Flagged 2 minor issues inline in `a.py`.', 2],
    ['Flagged 2 inline issues. I read the test code but did not run it.', 2],
    ['Flagged 2 inline comments on `tests/test_a.py`.', 2],
    ['Flagged 3 minor inline findings.', 3],
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'reviewed', claimed_count: count }, text);
  }
  for (const text of [
    // zero of one kind says nothing of the other kinds
    'Flagged 0 low-severity issues inline.',
    // the number is not how many findings there are
    'Flagged 1 of 3 issues inline; the other two comments were refused.',
    'Flagged 1 of three inline issues.',
    'Flagged 1 critical and two minor issues inline.',
    'Flagged 1 minor and 2 low-severity issues inline.',
    'Flagged 2 dozen issues inline.',
    'Flagged 1 file with three issues inline.',
    'Flagged 2 files that I could not read, so there may be other issues.',
    // the noun belongs to another clause or sentence, or is another word
    'Flagged 2. The other issues are style.',
    'Flagged 2 minor, and no other issues.',
    'Flagged 2 minor issuers that the change adds.',
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'error' }, text);
  }
});

// Two minor findings no longer hold a pull request, so a count that leaves out a serious one, or
// a summary that calls serious what its comment tags as minor, can't be read as a whole review.
test('claim: a summary that counts more issues further on, or calls one high-severity, is an error', async () => {
  const { claudeClaim } = await lane();
  for (const text of [
    'Flagged 1 minor issue and 2 high-severity issues inline.',
    'Flagged 1 issue and 2 high-severity issues inline.',
    'Flagged 2 minor issues inline, plus one serious bug outside the diff.',
    'Flagged 1 low-severity issue inline and another in the summary: and another high-severity issue.',
    'Flagged 1 issue inline (and a serious problem that has no line in the diff).',
    'Flagged 0 issues and 2 bugs.',
    'Flagged 1 high-severity issue inline.',
    'Flagged 1 high-impact issue inline.',
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'error' }, text);
  }
  for (const text of [
    'Flagged 2 issues inline: a race and a leak in the retry.',
    'Flagged 2 issues inline, and I ran no tests.',
    'Flagged 2 high-confidence issues inline.',
    'Flagged 2 medium-severity issues inline.',
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'reviewed', claimed_count: 2 }, text);
  }
});

// Every word the check for a second count knows, one by one, so none can drop out unseen.
test('claim: a second count is seen in each of its wordings', async () => {
  const { claudeClaim } = await lane();
  const error = (text) => assert.deepEqual(claudeClaim(text), { outcome: 'error' }, text);
  for (const lead of [' and ', ' plus ', ', ', '; ', ' (']) {
    for (const number of ['2', '12', 'one', 'two', 'three', 'four', 'five', 'another']) {
      error(`Flagged 1 issue inline${lead}${number} high-severity problem.`);
    }
  }
  const nouns = ['issue', 'issues', 'bug', 'bugs', 'finding', 'findings', 'problem', 'problems'];
  for (const noun of [...nouns, 'comment', 'comments', 'one', 'ones', 'more', 'other', 'others']) {
    error(`Flagged 1 issue inline and 2 ${noun}.`);
    error(`Flagged 2 minor comments and 1 very serious ${noun} inline.`);
  }
  for (const article of ['a', 'an']) {
    for (const noun of ['issue', 'bug', 'finding', 'problem', 'comment', 'one']) {
      error(`Flagged 1 issue inline and ${article} ${noun}.`);
      error(`Flagged 1 issue inline, plus ${article} urgent data-loss ${noun}.`);
    }
  }
  error('Flagged 1 issue inline AND 2 High-Severity Bugs.');
});

// One line can't tell these from a second count, so they cost a re-run, never a wrong pass.
test('claim: a breakdown of the same issues, or a list that ends in a counted noun, is an error too', async () => {
  const { claudeClaim } = await lane();
  for (const text of [
    'Flagged 3 issues inline: 1 medium-severity and 2 low-severity issues.',
    'Flagged 2 issues inline: a missing test and a docstring problem.',
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'error' }, text);
  }
});

test('claim: prose after the count that counts nothing leaves the claim as it is', async () => {
  const { claudeClaim } = await lane();
  for (const text of [
    // three words before the noun
    'Flagged 2 issues inline: a race and a lock hiding the bug.',
    'Flagged 2 issues inline: a leak and one lock hiding the bug.',
    'Flagged 2 issues inline: a race and a more subtle leak.',
    'Flagged 2 issues inline in 2 comments.', // no "and" or comma before the number
    'Flagged 2 issues inline (moderate confidence), and the comments say how to fix them.',
    'Flagged 2 issues inline: `a.py` drops the error, `b.py` retries 3 times.',
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'reviewed', claimed_count: 2 }, text);
  }
});

test('claim: any other summary, or none, is an error', async () => {
  const { claudeClaim } = await lane();
  for (const text of [
    '',
    '  \n\t\n',
    'LGTM',
    'Reviewed the diff.',
    'No blocking issues found.',
    'Skipping: docs only.',
    'Flagged some issues inline.',
    'Flagged 99999999999999999999 issues inline.',
    'I found nothing. Flagged 0',
  ]) {
    assert.deepEqual(claudeClaim(text), { outcome: 'error' }, JSON.stringify(text));
  }
});

test('claim: the command prints one line for the result step, and `error` for a file it cannot read', async () => {
  const { main } = await lane();
  const dir = scratch();
  const run = (path) => {
    const out = [];
    const code = main(['claim', '--summary-file', path], { stdout: (s) => out.push(s), stderr: () => {} });
    return { code, out: out.join('') };
  };
  for (const [text, want] of [
    ['Flagged 2 issues inline — see comments.\n', 'reviewed 2\n'],
    ['No issues found.\n', 'reviewed 0\n'],
    ['Skipped: changes are docs-only / out of review scope.\n', 'skipped docs_only\n'],
    ['LGTM\n', 'error\n'],
  ]) {
    writeFileSync(join(dir, 'summary.md'), text);
    assert.deepEqual(run(join(dir, 'summary.md')), { code: 0, out: want });
  }
  assert.deepEqual(run(join(dir, 'missing.md')), { code: 0, out: 'error\n' });
});

// --- result: one LaneResult ------------------------------------------------------------------

const BASE_ARGS = ['--repo', REPO, '--pr', '7', '--head-sha', HEAD, '--run-id', '901', '--run-attempt', '2'];

async function result(args, { omit = [] } = {}) {
  const { main } = await lane();
  const dir = scratch();
  const out = join(dir, 'nested', 'lane-result.json');
  let argv = ['result', '--out', out, ...BASE_ARGS, ...args];
  for (const flag of omit) {
    const at = argv.indexOf(flag);
    argv = [...argv.slice(0, at), ...argv.slice(at + 2)];
  }
  const err = [];
  const code = main(argv, { stdout: () => {}, stderr: (s) => err.push(s) });
  return { code, dir, json: existsSync(out) ? JSON.parse(readFileSync(out, 'utf8')) : null, stderr: err.join('') };
}

test('result: a Claude review, with integers where the gate compares integers', async () => {
  const r = await result([
    '--lane',
    'claude',
    '--outcome',
    'reviewed',
    '--claimed-count',
    '2',
    '--model',
    'claude-sonnet-4-6',
  ]);
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(r.json, {
    schema: 1,
    lane: 'claude',
    repo: REPO,
    pr: 7,
    head_sha: HEAD,
    run_id: 901,
    run_attempt: 2,
    outcome: 'reviewed',
    skip_reason: null,
    model: 'claude-sonnet-4-6',
    claimed_count: 2,
  });
  for (const key of ['pr', 'run_id', 'run_attempt', 'claimed_count']) assert.equal(typeof r.json[key], 'number', key);
});

test('result: names the base branch the review was made against, when told it', async () => {
  const args = ['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '0'];
  assert.equal((await result([...args, '--base-ref', 'release/1.x'])).json.base_ref, 'release/1.x');
  assert.equal('base_ref' in (await result(args)).json, false, 'a caller that says none leaves none');
});

test('result: "No issues found" is a review of 0, and the count is never left out', async () => {
  const r = await result(['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '0']);
  assert.equal(r.json.claimed_count, 0);
  const missing = await result(['--lane', 'claude', '--outcome', 'reviewed']);
  assert.equal(missing.code, 2);
  assert.equal(missing.json, null);
});

test('result: a Codex review carries the whole verdict, from a file', async () => {
  const dir = scratch();
  const verdict = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n\nVERDICT: REGRESSION\n';
  writeFileSync(join(dir, 'verdict'), verdict);
  writeFileSync(join(dir, 'model'), 'example-model\n');
  const r = await result([
    '--lane',
    'codex',
    '--outcome',
    'reviewed',
    '--verdict-file',
    join(dir, 'verdict'),
    '--model-file',
    join(dir, 'model'),
  ]);
  assert.equal(r.code, 0, r.stderr);
  assert.equal(r.json.verdict_text, verdict);
  assert.equal(r.json.model, 'example-model');
  assert.equal(r.json.skip_reason, null);
  assert.ok(!('claimed_count' in r.json));
});

// The gate reads a Codex review only when its verdict ends in the VERDICT trailer and holds
// neither the lane's no-verdict sentinel nor a line that is one of Codex's two texts in place of
// a review, unless a `regression:` finding outranks them (review-gate-core.mjs, readableResult).
// result refuses what the gate would not read: such a review would only fail the gate as a lane
// error.
test('result: refuses a Codex verdict the gate would not read, and writes each one it reads', async () => {
  const dir = scratch();
  const item = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\n';
  for (const [name, text] of [
    ['no trailer', 'Looks fine to me.\n'],
    ['an item and no trailer', item],
    ['the trailer before the last line', 'VERDICT: CLEAN\n\nA closing word.\n'],
    ["Codex's interrupted notice", 'Review was interrupted. Please re-run /review and wait for it to complete.\nVERDICT: CLEAN\n'],
    ["Codex's failed notice", 'Reviewer failed to output a response.\n\nVERDICT: CLEAN\n'],
    ["the lane's sentinel", 'Codex produced no parseable verdict.\nVERDICT: CLEAN\n'],
  ]) {
    writeFileSync(join(dir, 'verdict'), text);
    const r = await result(['--lane', 'codex', '--outcome', 'reviewed', '--verdict-file', join(dir, 'verdict')]);
    assert.equal(r.code, 2, name);
    assert.equal(r.json, null, name);
    assert.match(r.stderr, /--verdict-file .*VERDICT/, name);
  }
  for (const [name, text] of [
    ['a clean verdict', 'No regressions found.\nVERDICT: CLEAN\n'],
    ['a regression with its item', `${item}\nVERDICT: REGRESSION\n`],
    ['a marked-up trailer', 'Nothing to report.\n\n**VERDICT: clean.**\n'],
    ['a regression line beside a notice', 'Reviewer failed to output a response.\nregression: src/a.py:1 - drops the retry\nVERDICT: CLEAN\n'],
  ]) {
    writeFileSync(join(dir, 'verdict'), text);
    const r = await result(['--lane', 'codex', '--outcome', 'reviewed', '--verdict-file', join(dir, 'verdict')]);
    assert.equal(r.code, 0, `${name}: ${r.stderr}`);
    assert.equal(r.json.verdict_text, text, name);
  }
});

test("result: each lane's skips, and no other", async () => {
  const allowed = { claude: ['docs_only', 'bot_pr'], codex: ['cost_gate_small', 'cost_gate_docs_tests'] };
  for (const [name, reasons] of Object.entries(allowed)) {
    for (const reason of reasons) {
      const r = await result(['--lane', name, '--outcome', 'skipped', '--skip-reason', reason]);
      assert.equal(r.code, 0, `${name} ${reason}: ${r.stderr}`);
      assert.equal(r.json.outcome, 'skipped');
      assert.equal(r.json.skip_reason, reason);
      assert.ok(!('claimed_count' in r.json) && !('verdict_text' in r.json));
    }
    const other = allowed[name === 'claude' ? 'codex' : 'claude'];
    for (const reason of [...other, 'too_big', '']) {
      const r = await result(['--lane', name, '--outcome', 'skipped', '--skip-reason', reason]);
      assert.equal(r.code, 2, `${name} skipped (${reason}) must be refused`);
      assert.equal(r.json, null);
    }
  }
  const none = await result(['--lane', 'claude', '--outcome', 'skipped']);
  assert.equal(none.code, 2);
  const reviewedWithReason = await result([
    '--lane',
    'claude',
    '--outcome',
    'reviewed',
    '--claimed-count',
    '0',
    '--skip-reason',
    'docs_only',
  ]);
  assert.equal(reviewedWithReason.code, 2);
});

const INLINE = 'mcp__github_inline_comment__create_inline_comment';
const call = (body, name = INLINE) => ({ type: 'assistant', message: { content: [{ type: 'tool_use', id: 'x', name, input: { body } }] } });
const denied = (body, name = INLINE) => ({ type: 'result', permission_denials: [{ tool_name: name, tool_input: { body } }] });

async function wrote(entries, args = ['--outcome', 'reviewed', '--claimed-count', '0']) {
  const file = join(mkdtempSync(join(tmpdir(), 'lane-')), 'transcript.json');
  writeFileSync(file, typeof entries === 'string' ? entries : JSON.stringify(entries));
  return result(['--lane', 'claude', ...args, '--transcript-file', file]);
}

test("result: a Claude review says whether the review wrote a finding that blocks, from its transcript's inline comments, posted or not", async () => {
  const init = { type: 'system', subtype: 'init', model: 'm' };
  // the answer to a call that ran and failed, as one at a line GitHub refuses does
  const failed = { type: 'user', message: { content: [{ type: 'tool_result', is_error: true, tool_use_id: 'x' }] } };
  for (const [entries, want] of [
    [[], false],
    [[init, call('[P2] a'), call('**[P3]** b')], false],
    [[init, call('[P2] a'), call('[P1] b'), failed], true],
    [[call('[P0] a')], true],
    [[call('[P2] a\n\nAlso [P1] b')], true],
    [[call('a finding with no severity')], true],
    [[denied('[P1] a')], true],
    [[denied('[P2] a')], false],
    // no comment of the review's: another tool, a blank body, or none
    [[call('[P1] a', 'Read'), denied('[P1] a', 'Bash'), call(' \n'), call(undefined), call(7)], false],
    // shapes a transcript doesn't have are no comment
    [[null, 7, 'x', { type: 'assistant' }, { type: 'assistant', message: { content: 'text' } }, { type: 'result', permission_denials: 'x' }], false],
  ]) {
    const r = await wrote(entries);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.json.wrote_blocking, want, JSON.stringify(entries));
  }
});

test('result: a transcript that does not read is refused, and it goes with a Claude review only', async () => {
  for (const text of ['', '{', '{}', 'null']) {
    const r = await wrote(text);
    assert.equal(r.code, 2, text);
    assert.equal(r.json, null);
  }
  const gone = await result(['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '0', '--transcript-file', '/nowhere/x']);
  assert.equal(gone.code, 2);
  for (const args of [['--outcome', 'error'], ['--outcome', 'skipped', '--skip-reason', 'docs_only']]) {
    assert.equal((await wrote([], args)).code, 2, args.join(' '));
  }
  // with no transcript given, the result doesn't say
  const none = await result(['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '0']);
  assert.ok(!('wrote_blocking' in none.json));
});

test('result: an error carries no count and no verdict', async () => {
  const r = await result(['--lane', 'codex', '--outcome', 'error']);
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(
    { outcome: r.json.outcome, skip_reason: r.json.skip_reason, model: r.json.model },
    { outcome: 'error', skip_reason: null, model: '' }
  );
  assert.ok(!('claimed_count' in r.json) && !('verdict_text' in r.json));
  assert.equal((await result(['--lane', 'claude', '--outcome', 'error', '--claimed-count', '1'])).code, 2);
});

test('result: refuses a missing head_sha, and writes nothing', async () => {
  const r = await result(['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '0'], {
    omit: ['--head-sha'],
  });
  assert.equal(r.code, 2);
  assert.equal(r.json, null);
  assert.match(r.stderr, /head-sha/);
  for (const sha of ['', 'A'.repeat(40), 'a'.repeat(39), 'a'.repeat(41), `${'a'.repeat(39)}g`]) {
    const bad = await result(['--lane', 'claude', '--outcome', 'error', '--head-sha', sha], { omit: ['--head-sha'] });
    assert.equal(bad.code, 2, JSON.stringify(sha));
  }
});

test('result: refuses an unknown outcome', async () => {
  for (const outcome of ['done', 'finished', 'Reviewed', 'success', '']) {
    const r = await result(['--lane', 'codex', '--outcome', outcome]);
    assert.equal(r.code, 2, outcome);
    assert.equal(r.json, null);
  }
  assert.equal((await result(['--lane', 'codex'])).code, 2, 'no outcome');
});

test('result: refuses ids that are not positive decimal integers', async () => {
  for (const flag of ['--pr', '--run-id', '--run-attempt']) {
    for (const value of ['0', '-1', '7.0', '1e3', ' 7', '07', 'x', '', '99999999999999999999']) {
      const r = await result(['--lane', 'claude', '--outcome', 'error', flag, value], { omit: [flag] });
      assert.equal(r.code, 2, `${flag} ${JSON.stringify(value)}`);
    }
  }
});

test("result: refuses a lane's field on the other lane, and a count or verdict that isn't one", async () => {
  const dir = scratch();
  writeFileSync(join(dir, 'verdict'), 'VERDICT: CLEAN\n');
  writeFileSync(join(dir, 'blank'), ' \n\t\n');
  const refused = [
    ['--lane', 'codex', '--outcome', 'reviewed', '--claimed-count', '0', '--verdict-file', join(dir, 'verdict')],
    ['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '0', '--verdict-file', join(dir, 'verdict')],
    ['--lane', 'codex', '--outcome', 'reviewed'],
    ['--lane', 'codex', '--outcome', 'reviewed', '--verdict-file', join(dir, 'blank')],
    ['--lane', 'codex', '--outcome', 'reviewed', '--verdict-file', join(dir, 'missing')],
    [
      '--lane',
      'codex',
      '--outcome',
      'skipped',
      '--skip-reason',
      'cost_gate_small',
      '--verdict-file',
      join(dir, 'verdict'),
    ],
    ['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '-1'],
    ['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', '1.5'],
    ['--lane', 'claude', '--outcome', 'reviewed', '--claimed-count', 'two'],
    ['--lane', 'gemini', '--outcome', 'error'],
    ['--lane', 'claude', '--outcome', 'error', '--model', 'a', '--model-file', join(dir, 'verdict')],
    ['--lane', 'claude', '--outcome', 'error', '--bogus', 'x'],
    ['--lane', 'claude', '--outcome', 'error', '--outcome', 'error'],
    ['--lane', 'claude', '--outcome', 'error', '--repo', 'no-slash'],
  ];
  for (const args of refused) {
    const r = await result(args);
    assert.equal(r.code, 2, args.join(' '));
    assert.equal(r.json, null, args.join(' '));
  }
});

test('result: a model name that is not plain text is left empty, never refused', async () => {
  const r = await result(['--lane', 'claude', '--outcome', 'error', '--model', 'x\u0007y']);
  assert.equal(r.code, 0, r.stderr);
  assert.equal(r.json.model, '');
});

// --- codex-gate.mjs: the base branch's rules and earlier findings, with a mode ------------------

const P1 = fixture('codex-review-p1.md').toString();
const P3_ONLY =
  '### Codex review\n\nReviewed the change against its base.\n\n' +
  '- [P3] Rename the helper to say what it returns — src/app.py:7\n\nVERDICT: CLEAN\n';
const BOT = 'github-actions[bot]';

// Runs codex-gate.mjs from `scripts` in a checkout of its own. `setup(dir)` returns extra env
// (paths it wrote under dir). Returns what the gate wrote to GITHUB_OUTPUT.
function codexGate({
  files = ['src/app.py'],
  lines = 10,
  checkout = null,
  setup = () => ({}),
  scripts = SCRIPTS,
} = {}) {
  const dir = scratch();
  const cwd = join(dir, 'checkout');
  mkdirSync(join(cwd, '.github'), { recursive: true });
  if (checkout !== null) writeFileSync(join(cwd, '.github', 'risk-paths.yml'), checkout);
  writeFileSync(join(dir, 'paths.txt'), `${files.join('\n')}\n`);
  const output = join(dir, 'output.txt');
  writeFileSync(output, '');
  const proc = spawnSync(process.execPath, [join(scripts, 'codex-gate.mjs')], {
    cwd,
    env: {
      PATH: process.env.PATH,
      CHANGED_FILES_FILE: join(dir, 'paths.txt'),
      DIFF_LINES: String(lines),
      SIZE_THRESHOLD: '30',
      GITHUB_OUTPUT: output,
      ...setup(dir),
    },
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  assert.equal(proc.status, 0, proc.stdout + proc.stderr);
  return readFileSync(output, 'utf8');
}

const write = (dir, name, content) => {
  writeFileSync(join(dir, name), content);
  return join(dir, name);
};
// The PR's comments as `gh api --paginate --slurp` lists them, and the gate reads them: one
// array per page, each comment with the fields the gate reads. `pages` splits the comments into
// pages of that size.
const listing = (list, pages = 100) => {
  const comments = list.map(({ login, body }, i) => ({ id: 500 + i, user: { login }, body, created_at: '2026-12-01T10:00:00Z' }));
  const out = [];
  for (let i = 0; i < comments.length; i += pages) out.push(comments.slice(i, i + pages));
  return out.length > 0 ? out : [[]];
};
const commentsAt = (list, pages) => (dir) => ({
  CODEX_COMMENTS_FILE: write(dir, 'comments.json', JSON.stringify(listing(list, pages))),
});
const rulesAt = (raw) => (dir) => ({ RISK_PATHS_FILE: write(dir, 'risk-paths.yml', raw) });
const both =
  (...parts) =>
  (dir) =>
    Object.assign({}, ...parts.map((p) => p(dir)));

test('codex-gate with no mode writes exactly what it wrote before', () => {
  assert.equal(codexGate(), 'should_run=false\nskip_reason=small diff (10 lines < 30) — skipping Codex\n');
  assert.equal(
    codexGate({ lines: 100 }),
    'should_run=true\nskip_reason=100 lines across 1 file(s), mixed content — running Codex\n'
  );
  assert.equal(
    codexGate({ files: ['docs/guide.md'], lines: 100 }),
    'should_run=false\nskip_reason=all 1 changed file(s) are docs/tests — skipping Codex\n'
  );
  // ...and still reads the checkout's always_review.
  assert.match(
    codexGate({ checkout: "always_review:\n  - 'src/**'\n" }),
    /^should_run=true\nskip_reason=always_review match/
  );
});

test('codex-gate with no mode runs without review-gate-core.mjs beside it, as older workflow YAML fetches it', () => {
  const dir = scratch();
  for (const name of ['codex-gate.mjs', 'classifier-deps.mjs']) copyFileSync(join(SCRIPTS, name), join(dir, name));
  assert.equal(
    codexGate({ scripts: dir }),
    'should_run=false\nskip_reason=small diff (10 lines < 30) — skipping Codex\n'
  );
});

test("codex-gate with RISK_PATHS_FILE reads always_review from the base branch's file, not the checkout's", () => {
  const base = fixture('risk-paths-enforce.yml'); // always_review: src/auth/**, config/**
  const out = codexGate({ files: ['config/app.yml'], checkout: 'always_review: []\n', setup: rulesAt(base) });
  assert.match(out, /^should_run=true\nskip_reason=always_review match \(config\/app\.yml\)/);
  // Control: the checkout's own file alone would skip it.
  assert.match(codexGate({ files: ['config/app.yml'], checkout: 'always_review: []\n' }), /^should_run=false/);
  // ...and a checkout that lists the path is not read once the base file is given.
  const plain = Buffer.from('review_gate: enforce\nalways_review: []\n');
  assert.match(
    codexGate({ files: ['src/app.py'], checkout: "always_review:\n  - 'src/**'\n", setup: rulesAt(plain) }),
    /^should_run=false/
  );
});

test('codex-gate with RISK_PATHS_FILE and a parse error runs Codex', () => {
  const out = codexGate({ setup: rulesAt(fixture('risk-paths-broken.yml')) });
  assert.match(
    out,
    /^should_run=true\nskip_reason=the base branch's \.github\/risk-paths\.yml does not parse — running Codex\n/
  );
});

test('codex-gate with RISK_PATHS_FILE runs Codex on any file the gate calls broken, or none', () => {
  for (const raw of [
    'review_gate: enforce\ralways_review: []\n',
    'review_gate: enforce\nalways_review:\n  - !src/**\n',
    'review_gate: enforce\n? [a, b]\n: x\n',
  ]) {
    assert.match(codexGate({ setup: rulesAt(raw) }), /^should_run=true\n/, JSON.stringify(raw));
  }
  assert.match(codexGate({ setup: () => ({ RISK_PATHS_FILE: '/nonexistent/risk-paths.yml' }) }), /^should_run=true\n/);
});

test('codex-gate with a comments file holding a [P1] item and a 10-line diff runs Codex', () => {
  const out = codexGate({ lines: 10, setup: commentsAt([{ login: BOT, body: P1 }]) });
  assert.equal(out, 'should_run=true\nskip_reason=earlier finding on this PR — running Codex\nskip_kind=\n');
});

test("codex-gate with only [P3] items in earlier reviews keeps today's cost gate", () => {
  assert.equal(
    codexGate({ lines: 10, setup: commentsAt([{ login: BOT, body: P3_ONLY }]) }),
    'should_run=false\nskip_reason=small diff (10 lines < 30) — skipping Codex\nskip_kind=cost_gate_small\n'
  );
  assert.equal(
    codexGate({ files: ['docs/guide.md'], lines: 100, setup: commentsAt([{ login: BOT, body: P3_ONLY }]) }),
    'should_run=false\nskip_reason=all 1 changed file(s) are docs/tests — skipping Codex\nskip_kind=cost_gate_docs_tests\n'
  );
  assert.equal(
    codexGate({ lines: 100, setup: commentsAt([]) }),
    'should_run=true\nskip_reason=100 lines across 1 file(s), mixed content — running Codex\nskip_kind=\n'
  );
});

test('codex-gate counts blocking findings as the gate does: a regression line, a lone REGRESSION verdict, CRLF bodies', () => {
  for (const body of [
    '### Codex review\n\nregression: src/a.py:1 - drops the retry\n\nVERDICT: CLEAN\n',
    '### Codex review\n\nVERDICT: REGRESSION\n',
    '### Codex review\r\n\r\n- [P2] Retries forever — src/a.py:3\r\n',
    '\n  ### Codex review   \n\n- [P0] Deletes the table — db/x.sql:1\n',
  ]) {
    assert.match(
      codexGate({ setup: commentsAt([{ login: BOT, body }]) }),
      /^should_run=true\nskip_reason=earlier finding/,
      JSON.stringify(body)
    );
  }
});

test('codex-gate reads only Codex review comments: its author and its first line', () => {
  for (const comment of [
    { login: 'someone', body: P1 },
    { login: 'claude[bot]', body: P1 },
    { login: BOT, body: P1.replace('### Codex review', '### Codex review provenance') },
    { login: BOT, body: `A note first.\n\n${P1}` },
  ]) {
    assert.match(
      codexGate({ setup: commentsAt([comment]) }),
      /^should_run=false\n/,
      JSON.stringify(comment).slice(0, 80)
    );
  }
});

// review-gate.mjs reads a listing (pages, listed, commentsOf): zero pages is no answer, since gh
// opens a page before each answer it writes, an empty list's too; one empty page is no comments.
// A comment must be an object with an integer id, its user null or an object with a string
// login, its body absent or a string, and a string created_at.
test('codex-gate reads a listing as the gate does: what the gate refuses runs Codex, one empty page is no comments', () => {
  const unread = /^should_run=true\nskip_reason=the PR's earlier Codex reviews could not be read — running Codex\n/;
  const comment = { id: 500, user: { login: BOT }, body: P3_ONLY, created_at: '2026-12-01T10:00:00Z' };
  const { id: _id, ...noId } = comment;
  const { user: _user, ...noUser } = comment;
  const { created_at: _at, ...noTime } = comment;
  for (const [name, listing] of [
    ['no pages', []],
    ['entries that are no comments', [['a comment', null, 7]]],
    ['a comment without an id', [[noId]]],
    ['an id that is no integer', [[{ ...comment, id: '500' }]]],
    ['a comment without a user', [[noUser]]],
    ['a login that is no string', [[{ ...comment, user: { login: 7 } }]]],
    ['a body that is no string', [[{ ...comment, body: 7 }]]],
    ['a comment without created_at', [[noTime]]],
    ['a bad comment on a later page', [[comment], [{ ...comment, id: 501, body: null }]]],
  ]) {
    assert.match(
      codexGate({ setup: (dir) => ({ CODEX_COMMENTS_FILE: write(dir, 'comments.json', JSON.stringify(listing)) }) }),
      unread,
      name
    );
  }
  // What the gate reads keeps the cost gate: one empty page, a null user, no body.
  const { body: _body, ...noBody } = comment;
  for (const [name, listing] of [
    ['one empty page', [[]]],
    ['a null user', [[{ ...comment, user: null }]]],
    ['a comment without a body', [[noBody]]],
    ['the comment as GitHub gives it', [[comment]]],
  ]) {
    assert.equal(
      codexGate({ setup: (dir) => ({ CODEX_COMMENTS_FILE: write(dir, 'comments.json', JSON.stringify(listing)) }) }),
      'should_run=false\nskip_reason=small diff (10 lines < 30) — skipping Codex\nskip_kind=cost_gate_small\n',
      name
    );
  }
});

test('codex-gate reads every page of the listing', () => {
  const others = Array.from({ length: 5 }, (_, i) => ({ login: 'someone', body: `comment ${i}` }));
  assert.match(
    codexGate({ setup: commentsAt([...others, { login: BOT, body: P1 }], 2) }),
    /^should_run=true\nskip_reason=earlier finding on this PR/
  );
  // Control: the same pages without the Codex review keep the cost gate.
  assert.match(codexGate({ setup: commentsAt(others, 2) }), /^should_run=false\n/);
});

test("codex-gate runs Codex when the PR's comments could not be read", () => {
  for (const setup of [
    () => ({ CODEX_COMMENTS_FILE: '/nonexistent/comments.json' }),
    (dir) => ({ CODEX_COMMENTS_FILE: write(dir, 'comments.json', '') }),
    (dir) => ({ CODEX_COMMENTS_FILE: write(dir, 'comments.json', '{not json') }),
    // What `gh api` prints on stdout for an HTTP error.
    (dir) => ({ CODEX_COMMENTS_FILE: write(dir, 'comments.json', '{"message":"Bad credentials"}') }),
    // Comments without their pages, and a page that is no list: as the gate refuses them.
    (dir) => ({
      CODEX_COMMENTS_FILE: write(dir, 'comments.json', JSON.stringify([{ user: { login: BOT }, body: P3_ONLY }])),
    }),
    (dir) => ({ CODEX_COMMENTS_FILE: write(dir, 'comments.json', JSON.stringify([[], { message: 'x' }])) }),
  ]) {
    assert.match(
      codexGate({ setup }),
      /^should_run=true\nskip_reason=the PR's earlier Codex reviews could not be read — running Codex\n/
    );
  }
});

test('codex-gate with a mode but without review-gate-core.mjs beside it runs Codex', () => {
  const dir = scratch();
  for (const name of ['codex-gate.mjs', 'classifier-deps.mjs']) copyFileSync(join(SCRIPTS, name), join(dir, name));
  assert.match(codexGate({ scripts: dir, setup: commentsAt([{ login: BOT, body: P3_ONLY }]) }), /^should_run=true\n/);
});

test('codex-gate with a mode reads the rules with review-gate-core.mjs alone beside it, as the gate does', () => {
  const dir = scratch();
  for (const name of ['codex-gate.mjs', 'classifier-deps.mjs', 'review-gate-core.mjs'])
    copyFileSync(join(SCRIPTS, name), join(dir, name));
  const base = fixture('risk-paths-enforce.yml');
  const setup = both(rulesAt(base), commentsAt([{ login: BOT, body: P3_ONLY }]));
  assert.match(
    codexGate({ scripts: dir, files: ['src/auth/session.py'], setup }),
    /^should_run=true\nskip_reason=always_review match \(src\/auth\/session\.py\) — running Codex\n/
  );
  assert.match(codexGate({ scripts: dir, setup }), /^should_run=false\nskip_reason=small diff/);
});

test('codex-gate: always_review still comes first, and both inputs together', () => {
  const base = fixture('risk-paths-enforce.yml');
  assert.match(
    codexGate({ files: ['src/auth/session.py'], setup: both(rulesAt(base), commentsAt([{ login: BOT, body: P1 }])) }),
    /^should_run=true\nskip_reason=always_review match \(src\/auth\/session\.py\) — running Codex\nskip_kind=\n$/
  );
  assert.match(
    codexGate({ files: ['src/app.py'], setup: both(rulesAt(base), commentsAt([{ login: BOT, body: P1 }])) }),
    /^should_run=true\nskip_reason=earlier finding on this PR/
  );
  assert.match(codexGate({ files: ['src/app.py'], setup: both(rulesAt(base), commentsAt([])) }), /^should_run=false\n/);
});
