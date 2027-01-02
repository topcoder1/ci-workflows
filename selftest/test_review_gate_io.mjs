// review-gate.mjs: the gate's GitHub reads and writes, each test through a fake `gh`
// that serves one synthetic pull request (or two) from an in-memory GitHub.
//
// Run: node --test selftest/test_review_gate_io.mjs
// (selftest/test_review_gate_node.py runs it under pytest.)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isDeepStrictEqual } from 'node:util';

import { alwaysReviewHits, main, makeGh, sweepOrder } from '../.github/scripts/review-gate.mjs';
import { LEDGER_MARKER, REVIEWS_MARKER, readLedger, readReviews, writeLedger, writeReviews } from '../.github/scripts/review-gate-core.mjs';
import { main as laneMain } from '../.github/scripts/review-gate-lane.mjs';
import { main as recheckMain } from '../.github/scripts/review-gate-recheck.mjs';

const REPO = 'example/app';
const A = 'a'.repeat(40);
const B = 'b'.repeat(40);
const C = 'c'.repeat(40);
const D = 'd'.repeat(40);
const F = 'f'.repeat(40);
const SCRIPTS_SHA = '1234abc' + '0'.repeat(33);
const RUN_URL = 'https://github.com/example/app/actions/runs/990';
const NOW = '2026-12-10T18:00:00.000Z';
const CONFIG = {
  gate_workflow: '.github/workflows/review-gate.yml',
  claude_workflow: '.github/workflows/pr-review.yml',
  codex_workflow: '.github/workflows/pr-codex-review.yml',
  codex_classes: ['blocked', 'sensitive', 'standard'],
};
const SCRIPTS = fileURLToPath(new URL('../.github/scripts/', import.meta.url));

function fixture(name, vars = {}) {
  let text = readFileSync(new URL(`./fixtures/review-gate/${name}`, import.meta.url), 'utf8');
  for (const [key, value] of Object.entries(vars)) text = text.replaceAll(key, value);
  return text;
}

// --- the in-memory GitHub --------------------------------------------------------------

function pr(number, head, over = {}) {
  return {
    number,
    state: 'open',
    draft: false,
    head: { sha: head, ref: `feature-${number}` },
    base: { ref: 'main' },
    user: { login: 'someone' },
    ...over,
  };
}

function commit(sha, over = {}) {
  return { sha, author: { login: 'someone' }, committer: { login: 'someone' }, commit: { verification: { verified: false } }, ...over };
}

const LANE_RUN = {
  claude: { id: 901, name: 'PR Review', path: '.github/workflows/pr-review.yml' },
  codex: { id: 902, name: 'PR Codex Review', path: '.github/workflows/pr-codex-review.yml' },
};

function laneRun(lane, head, over = {}) {
  return {
    ...LANE_RUN[lane],
    event: 'pull_request',
    head_sha: head,
    status: 'completed',
    conclusion: 'success',
    run_attempt: 1,
    created_at: '2026-12-10T17:00:00Z',
    run_started_at: '2026-12-10T17:00:00Z',
    updated_at: '2026-12-10T17:10:00Z',
    ...over,
  };
}

function laneResult(lane, head, over = {}) {
  return { ...JSON.parse(fixture(`lane-result-${lane}.json`, { HEAD_SHA: head })), ...over };
}

// A check run as GitHub lists one: started_at and completed_at are always sent, each a string or
// null (the REST reference's check-run).
function checkRun(id, name, sha, text, over = {}) {
  return {
    id,
    name,
    head_sha: sha,
    app: { id: 15368 },
    status: 'completed',
    conclusion: 'failure',
    output: { title: 'earlier result', summary: 'earlier result', text },
    started_at: null,
    completed_at: null,
    ...over,
  };
}

function finding(id, over = {}) {
  return {
    id,
    lane: id.startsWith('codex') ? 'codex' : 'claude',
    prio: null,
    blocking: true,
    where: 'src/app.py:12',
    text: 'The retry loop never stops on a 4xx reply.',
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

function ledgerText(findings, updatedAt = '2026-12-10T17:00:00.000Z', number = 7) {
  return writeLedger({ v: 1, pr: number, updated_at: updatedAt, findings });
}

// A contents answer as GitHub gives one for a file: its bytes in base64, a line break after every
// 60 characters, and its size in bytes. A cut one (cutAnswer) brings only the first `n` bytes,
// beside the whole file's size.
const base64Lines = (bytes) => bytes.toString('base64').replace(/.{60}/g, '$&\n');

function fileAnswer(text) {
  const bytes = Buffer.from(text);
  return { type: 'file', encoding: 'base64', content: base64Lines(bytes), size: bytes.length };
}

function cutAnswer(text, n) {
  return { ...fileAnswer(text), content: base64Lines(Buffer.from(text).subarray(0, n)) };
}

function comment(id, login, body, over = {}) {
  const created_at = over.created_at ?? '2026-12-10T17:05:00Z';
  return { id, user: { login }, body, created_at, updated_at: created_at, ...over };
}

function reviewComment(id, over = {}) {
  return {
    id,
    user: { login: 'claude[bot]' },
    body: 'The timeout is read but never applied.',
    path: 'src/app.py',
    line: 30,
    original_line: 30,
    start_line: null,
    original_start_line: null,
    commit_id: B,
    original_commit_id: B,
    in_reply_to_id: undefined,
    created_at: '2026-12-10T17:05:00Z',
    ...over,
  };
}

// One open PR (#7) at head B, changing src/app.py, under enforce rules.
function world(over = {}) {
  return {
    defaultBranch: 'main',
    prs: { 7: pr(7, B) },
    open: [7],
    rules: { main: fixture('risk-paths-enforce.yml') },
    codex: {},
    files: {},
    commits: {},
    forcePushed: {},
    checkRuns: {},
    runs: {},
    artifacts: {},
    issueComments: {},
    reviewComments: {},
    compare: {},
    // `<base>...<commit>`: GitHub's comparison of the two, for the gate's reading of a patch
    patches: {},
    commitPulls: {},
    fail: [],
    gone: [],
    // [matcher, body]: a call whose line the matcher matches gets `body` as GitHub's answer
    raw: [],
    onList: null,
    // called once per check-run write, before it applies: another gate run can write meanwhile
    onWrite: null,
    // commit statuses by commit, oldest first; and, for `counts`, the workflow of each run on a
    // commit in the order GitHub created them
    statuses: {},
    workflows: {},
    // called with the number of each call a gate run makes, before GitHub answers it
    onCall: null,
    ...over,
  };
}

// Both lanes reviewed head B and found nothing.
function cleanWorld(over = {}) {
  const w = world(over);
  w.runs[B] = [laneRun('claude', B), laneRun('codex', B)];
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B);
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B);
  return w;
}

function fakeGh(w) {
  const calls = [];
  const listed = new Map();
  // ids stay unique when several gate runs post to one world. GitHub numbers check runs in the
  // order it creates them (its required check reads the highest), and records no time a check
  // run was created or last changed: a check run carries only started_at and completed_at (the
  // trial's saved responses; the REST reference). The fake sets those two from its own clock,
  // one second a write, and keeps completed_at once set.
  const nextId = () => Math.max(7000, ...Object.values(w.checkRuns).flat().map((r) => r.id + 1));
  const tick = () => new Date(Date.parse(NOW) + 1000 * (w.ticks = (w.ticks ?? 0) + 1)).toISOString().replace('.000Z', 'Z');
  const pages = (value) => JSON.stringify([value]);
  const notFound = (what) => Object.assign(new Error(`gh: Not Found (HTTP 404): ${what}`), { status: 404 });
  const gh = (args, opts = {}) => {
    calls.push({ args: [...args], body: opts.body === undefined ? undefined : structuredClone(opts.body) });
    w.onCall?.(calls.length);
    const line = args.join(' ');
    for (const re of w.fail) if (re.test(line)) throw Object.assign(new Error(`gh: Bad Gateway (HTTP 502): ${line}`), { status: 502 });
    for (const re of w.gone) if (re.test(line)) throw Object.assign(new Error(`gh: No commit found for SHA (HTTP 422): ${line}`), { status: 422 });
    for (const [re, body] of w.raw) if (re.test(line)) return body;
    if (args[0] === 'run' && args[1] === 'download') {
      const name = args[args.indexOf('-n') + 1];
      const content = w.artifacts[`${args[2]}/${name}`];
      if (content === undefined) throw new Error(`no artifact matches ${name}`);
      writeFileSync(join(args[args.indexOf('-D') + 1], 'lane-result.json'), typeof content === 'string' ? content : JSON.stringify(content));
      return '';
    }
    if (args[0] === 'api' && args[1] === 'rate_limit') {
      if (w.rateBody !== undefined) return w.rateBody;
      // read once a call, so a getter can serve each call its own answer
      const remaining = w.rateRemaining;
      if (remaining === undefined) throw notFound('rate_limit');
      return JSON.stringify({ resources: { core: { remaining, limit: w.rateLimit ?? 1000 } } });
    }
    assert.equal(args[0], 'api', `fake gh: unexpected call ${line}`);
    const method = args.includes('-X') ? args[args.indexOf('-X') + 1] : 'GET';
    const endpoint = args.find((a) => a.startsWith('repos/') || a === 'graphql');
    let m;
    if (endpoint === 'graphql') {
      const number = Number(args.find((a) => a.startsWith('number=')).slice('number='.length));
      // a string is a dropped head's oid; anything else is the timeline node as GitHub gives it
      const nodes = (w.forcePushed[number] ?? []).map((x) => (typeof x === 'string' ? { beforeCommit: { oid: x } } : x));
      return pages({ data: { repository: { pullRequest: { timelineItems: { nodes, pageInfo: { hasNextPage: false, endCursor: null } } } } } });
    }
    const path = endpoint.slice(`repos/${REPO}`.length);
    if (method === 'POST' && path === '/check-runs') {
      w.onWrite?.();
      const at = tick();
      // As GitHub answers a created run: its conclusion null when the body names none, and its
      // output's text null when the body's output has none (the REST reference's check-run).
      const run = { id: nextId(), name: opts.body.name, head_sha: opts.body.head_sha, app: { id: 15368 }, conclusion: null, ...opts.body };
      run.output = { text: null, ...run.output };
      Object.assign(run, { started_at: at, completed_at: run.status === 'completed' ? at : null });
      (w.checkRuns[opts.body.head_sha] ??= []).push(run);
      return JSON.stringify(run);
    }
    if (method === 'PATCH' && (m = path.match(/^\/check-runs\/(\d+)$/))) {
      w.onWrite?.();
      const run = Object.values(w.checkRuns).flat().find((r) => r.id === Number(m[1]));
      if (!run) throw notFound(path);
      // As GitHub answers (the trial): `in_progress` or `queued` sent to a completed run
      // returns 200 and leaves it completed, its conclusion too; the rest of the body applies.
      const { status, ...rest } = opts.body;
      Object.assign(run, run.status === 'completed' && ['in_progress', 'queued'].includes(status) ? rest : opts.body);
      // an output sent without text reads text null after, as on a create
      if (opts.body.output) run.output = { text: null, ...opts.body.output };
      if (run.status === 'completed') run.completed_at ??= tick();
      return JSON.stringify(run);
    }
    if (method === 'POST' && (m = path.match(/^\/statuses\/([0-9a-f]{40})$/))) {
      // GitHub refuses both (the trial of 2026-12-31): over 140 characters, or one of 4 bytes.
      if (opts.body.description.length > 140 || /[\u{10000}-\u{10ffff}]/u.test(opts.body.description)) {
        throw Object.assign(new Error(`gh: Validation Failed (HTTP 422): ${line}`), { status: 422 });
      }
      (w.statuses[m[1]] ??= []).push(structuredClone(opts.body));
      return JSON.stringify(opts.body);
    }
    assert.equal(method, 'GET', `fake gh: unexpected call ${line}`);
    if (path === '') return JSON.stringify({ default_branch: w.defaultBranch });
    if ((m = path.match(/^\/contents\/(.+)$/))) {
      const byRef = { '.github/risk-paths.yml': w.rules, [CONFIG.codex_workflow]: w.codex }[m[1]];
      const ref = args[args.indexOf('-f') + 1].slice('ref='.length);
      const file = byRef?.[ref];
      if (file === undefined) throw notFound(path);
      // an answer given as such (cutAnswer) goes out as it is; a file's text as GitHub answers it
      return JSON.stringify(typeof file === 'string' ? fileAnswer(file) : file);
    }
    if (path === '/pulls?state=open&per_page=100') return JSON.stringify(w.open.map((n) => w.prs[n]));
    if ((m = path.match(/^\/commits\/([0-9a-f]{40})\/pulls\?per_page=100$/))) {
      // GitHub's pages of 100: every page under --paginate (--slurp), else the first one alone
      const listing = (w.commitPulls[m[1]] ?? []).map((number) => w.prs[number] ?? { number });
      if (!args.includes('--paginate')) return JSON.stringify(listing.slice(0, 100));
      const all = [];
      for (let at = 0; at === 0 || at < listing.length; at += 100) all.push(listing.slice(at, at + 100));
      return JSON.stringify(all);
    }
    if ((m = path.match(/^\/pulls\/(\d+)$/))) {
      if (!w.prs[m[1]]) throw notFound(path);
      return JSON.stringify(w.prs[m[1]]);
    }
    if ((m = path.match(/^\/pulls\/(\d+)\/files\?per_page=100$/))) {
      return pages(w.files[m[1]] ?? [{ filename: 'src/app.py', status: 'modified' }]);
    }
    if ((m = path.match(/^\/pulls\/(\d+)\/commits\?per_page=100$/))) {
      return pages(w.commits[m[1]] ?? [commit(w.prs[m[1]].head.sha)]);
    }
    if ((m = path.match(/^\/issues\/(\d+)\/comments\?per_page=100$/))) return pages(w.issueComments[m[1]] ?? []);
    if ((m = path.match(/^\/pulls\/(\d+)\/comments\?per_page=100$/))) return pages(w.reviewComments[m[1]] ?? []);
    if ((m = path.match(/^\/commits\/([0-9a-f]{40})\/check-runs\?filter=all&app_id=15368&per_page=100$/))) {
      const count = (listed.get(m[1]) ?? 0) + 1;
      listed.set(m[1], count);
      w.onList?.(m[1], count);
      const runs = w.checkRuns[m[1]] ?? [];
      return pages({ total_count: runs.length, check_runs: runs });
    }
    if ((m = path.match(/^\/actions\/runs\?head_sha=([0-9a-f]{40})&event=pull_request&per_page=100$/))) {
      const runs = w.runs[m[1]] ?? [];
      return pages({ total_count: runs.length, workflow_runs: runs });
    }
    if ((m = path.match(/^\/actions\/runs\/(\d+)\/artifacts\?name=([\w-]+)&per_page=100$/))) {
      const there = w.artifacts[`${m[1]}/${m[2]}`] !== undefined;
      return JSON.stringify({ total_count: there ? 1 : 0, artifacts: there ? [{ id: Number(m[1]) * 10, name: m[2], expired: false }] : [] });
    }
    if ((m = path.match(/^\/actions\/runs\/(\d+)$/))) {
      const run = Object.values(w.runs).flat().find((r) => r.id === Number(m[1]));
      if (!run) throw notFound(path);
      return JSON.stringify(run);
    }
    if ((m = path.match(/^\/compare\/([^?]+\.\.\.[0-9a-f]{40})\?per_page=1$/))) {
      if (w.patches[decodeURIComponent(m[1])] === undefined) throw notFound(path);
      return JSON.stringify(w.patches[decodeURIComponent(m[1])]);
    }
    if ((m = path.match(/^\/compare\/([0-9a-f]{40})\.\.\.([0-9a-f]{40})$/))) {
      const status = w.compare[`${m[1]}...${m[2]}`];
      if (status === undefined) throw notFound(path);
      assert.deepEqual(args.slice(-2), ['--jq', '.status']);
      return `${status}\n`;
    }
    throw new Error(`fake gh: unexpected call ${line}`);
  };
  return { gh, calls };
}

// --- running the gate -------------------------------------------------------------------

const syncEvent = (before, after, number = 7) => JSON.parse(fixture('event-synchronize.json', { BEFORE_SHA: before, AFTER_SHA: after }).replaceAll('"number": 7', `"number": ${number}`));
const runEvent = (run, numbers = [7]) => ({ action: 'completed', workflow_run: { ...run, pull_requests: numbers.map((number) => ({ number })) }, repository: { full_name: REPO, default_branch: 'main' } });
const sweepEvent = () => ({ schedule: '41 */3 * * *', repository: { full_name: REPO, default_branch: 'main' } });

// A new folder, removed with the rest when the tests end: they make about two thousand.
const SCRATCH = mkdtempSync(join(tmpdir(), 'review-gate-io-'));
process.on('exit', () => rmSync(SCRATCH, { recursive: true, force: true }));
function scratch() {
  return mkdtempSync(join(SCRATCH, 'w-'));
}

// `now`: the gate run's own clock, which stamps the ledgers it writes.
function gate(w, { event = syncEvent(A, B), config = CONFIG, dueOut, rechecks, requestBudget, now = NOW } = {}) {
  const { gh, calls } = fakeGh(w);
  const eventPath = join(scratch(), 'event.json');
  writeFileSync(eventPath, JSON.stringify(event));
  const argv = ['gate', '--repo', REPO, '--event', eventPath, '--run-url', RUN_URL, '--scripts-sha', SCRIPTS_SHA, '--config', JSON.stringify(config)];
  if (dueOut) argv.push('--due-out', dueOut);
  if (rechecks) argv.push('--rechecks', rechecks);
  const out = [];
  const err = [];
  const code = main(argv, { gh, requestBudget, now: () => now, stdout: (s) => out.push(s), stderr: (s) => err.push(s), tmpRoot: scratch() });
  return { code, calls, stdout: out.join(''), stderr: err.join('') };
}

// The check-run writes, in order.
function writes(r) {
  return r.calls
    .filter((c) => c.args[0] === 'api' && c.args[1] === '-X' && ['POST', 'PATCH'].includes(c.args[2]))
    .map((c) => ({ method: c.args[2], id: Number(c.args[3].match(/check-runs\/(\d+)$/)?.[1] ?? NaN), body: c.body }));
}

// The one result written: a single write; or a success with no run of its own on the head,
// whose run is created in progress and then passed (finish checks for a run created
// meanwhile), as one post.
function onlyWrite(r) {
  const all = writes(r);
  const [made, passed] = all;
  if (all.length === 2 && made.method === 'POST' && made.body.output?.title === CHECKING && passed.method === 'PATCH' && passed.body.conclusion === 'success') {
    return { method: 'POST', id: NaN, body: { ...made.body, ...passed.body } };
  }
  assert.equal(all.length, 1, `one check-run write, got ${JSON.stringify(all.map((x) => [x.method, x.body?.output?.title]))}\n${r.stderr}`);
  return all[0];
}

// The check GitHub requires on a commit: the newest created run of the name there, whatever
// its status and whichever run completed last (the trial).
function required(w, sha, name = 'review-gate') {
  const runs = (w.checkRuns[sha] ?? []).filter((r) => r.name === name && r.app?.id === 15368);
  const newest = runs.reduce((n, r) => (n === null || r.id > n.id ? r : n), null);
  return newest && { status: newest.status, conclusion: newest.conclusion ?? null, title: newest.output?.title };
}

// What a completed run says once a pending result supersedes it.
const SUPERSEDED = "superseded: the gate's newest run on this commit has the current result";
// A success that creates its run: in progress while the gate checks for a run another gate run
// created meanwhile, and what it says when there was one.
const CHECKING = 'waiting: checking that no other gate run wrote this commit meanwhile';
const CROSSED = 'waiting: another gate run wrote this commit meanwhile; the next gate run decides';

// A pending result over a run that has completed: a new run in progress, then the earlier
// run marked failure, superseded, so a copy of it never shows an old result. The two writes.
function overCompleted(r, id) {
  const all = writes(r);
  assert.deepEqual(all.map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', id]], r.stderr);
  assert.equal(all[0].body.status, 'in_progress');
  assert.deepEqual(verdict(all[1].body), done('failure', SUPERSEDED));
  return all;
}

const verdict = (body) => ({ status: body.status, conclusion: body.conclusion ?? null, title: body.output.title });
const pending = (title) => ({ status: 'in_progress', conclusion: null, title });
const done = (conclusion, title) => ({ status: 'completed', conclusion, title });
const ids = (body) => readLedger(body.output.text).findings.map((f) => f.id);
const entry = (body, id) => readLedger(body.output.text).findings.find((f) => f.id === id);
const touched = (r, what) => r.calls.some((c) => c.args.some((a) => a.includes(what)));

// --- the brief's cases (a)-(p) ----------------------------------------------------------

test('(a) a lane that finished on an older head while the PR moved on leaves the new head pending', () => {
  const w = world();
  w.runs[A] = [laneRun('claude', A), laneRun('codex', A)];
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', A);
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A);
  const r = gate(w, { event: runEvent(laneRun('codex', A)) });
  const write = onlyWrite(r);
  assert.equal(write.method, 'POST');
  assert.equal(write.body.head_sha, B);
  assert.equal(write.body.name, 'review-gate');
  assert.deepEqual(verdict(write.body), pending('waiting: Claude review'));
  assert.equal(r.code, 0);
  // A workflow_run event that lists no pull request finds them by its head commit.
  const lookup = world({ commitPulls: { [A]: [7] } });
  lookup.runs[A] = w.runs[A];
  const found = gate(lookup, { event: runEvent(laneRun('codex', A), []) });
  assert.equal(onlyWrite(found).body.head_sha, B);
  assert.ok(touched(found, `commits/${A}/pulls`));
});

test('(b) a push carries the ledger of the head before it onto the new head, pending', () => {
  const w = world();
  w.checkRuns[A] = [checkRun(301, 'review-gate', A, ledgerText([finding('claude:11')]))];
  const r = gate(w, { event: syncEvent(A, B) });
  const write = onlyWrite(r);
  assert.equal(write.method, 'POST');
  assert.equal(write.body.head_sha, B);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 1 earlier finding(s)'));
  const ledger = readLedger(write.body.output.text);
  assert.deepEqual(ledger.findings.map((f) => [f.id, f.state]), [['claude:11', 'open']]);
  assert.equal(ledger.updated_at, NOW);
  assert.equal(ledger.pr, 7);
  // the head before the push was enough: no walk over the PR's commits or force-pushes
  assert.ok(!touched(r, 'pulls/7/commits'));
  assert.ok(!r.calls.some((c) => c.args.includes('graphql')));
});

test('(c) with no check on the head before the push, the ledger is merged from the commits and a force-pushed-away head', () => {
  const w = world({ prs: { 7: pr(7, C) } });
  w.commits[7] = [commit(D), commit(C)];
  w.forcePushed[7] = [F];
  w.checkRuns[D] = [checkRun(311, 'review-gate', D, ledgerText([finding('claude:21', { first_head: D })]))];
  w.checkRuns[F] = [checkRun(312, 'review-gate (shadow)', F, ledgerText([finding('codex:c41:0', { prio: 1, first_head: null })]))];
  // another PR's ledger on the same commit is not this PR's
  w.checkRuns[D].push(checkRun(313, 'review-gate', D, ledgerText([finding('claude:99')], '2026-12-10T17:00:00.000Z', 8)));
  const r = gate(w, { event: syncEvent(A, C) });
  const write = onlyWrite(r);
  assert.equal(write.body.head_sha, C);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 2 earlier finding(s)'));
  assert.deepEqual(ids(write.body).sort(), ['claude:21', 'codex:c41:0']);
});

test('(d) a risk-paths.yml that does not parse fails `review-gate` with a config error', () => {
  const title = "config error: .github/risk-paths.yml on main doesn't parse";
  const w = world({ rules: { main: fixture('risk-paths-broken.yml') } });
  const r = gate(w);
  const write = onlyWrite(r);
  assert.equal(write.body.name, 'review-gate');
  assert.deepEqual(verdict(write.body), done('failure', title));
  assert.ok(write.body.output.summary.endsWith(`gate scripts: 1234abc; gate run: ${RUN_URL}`));
  // the base branch has no file: the default branch's is read, and named
  const release = world({ prs: { 7: pr(7, B, { base: { ref: 'release-1' } }) }, rules: { main: fixture('risk-paths-broken.yml') } });
  assert.deepEqual(verdict(onlyWrite(gate(release)).body), done('failure', title));
  // an existing shadow check is not where a config error goes: the mode is unknown
  const shadowed = world({ rules: { main: fixture('risk-paths-broken.yml') } });
  shadowed.checkRuns[B] = [checkRun(321, 'review-gate (shadow)', B, ledgerText([]))];
  const post = onlyWrite(gate(shadowed));
  assert.equal(post.method, 'POST');
  assert.equal(post.body.name, 'review-gate');
});

test('a risk-paths.yml with a carriage return outside a CRLF line ending fails with a config error quoting none of it', () => {
  // yaml 2 reads a lone CR as text, so here the comment swallows the key and the gate reads as
  // off, while other readers see review_gate: enforce
  const lone = cleanWorld({ rules: { main: fixture('risk-paths-enforce.yml').replace('\nreview_gate:', '\rreview_gate:') } });
  const write = onlyWrite(gate(lone));
  assert.equal(write.body.name, 'review-gate');
  assert.deepEqual(verdict(write.body), done('failure', "config error: .github/risk-paths.yml on main doesn't parse"));
  const { summary } = write.body.output;
  assert.match(summary, /\.github\/risk-paths\.yml on main holds a carriage return outside a CRLF line ending/);
  assert.ok(!/Synthetic|blocked|src\/auth/.test(summary), summary);
  // CRLF line endings read as they always did
  const crlf = cleanWorld({ rules: { main: fixture('risk-paths-enforce.yml').replaceAll('\n', '\r\n') } });
  assert.deepEqual(verdict(onlyWrite(gate(crlf)).body), done('success', 'clean: both reviews cleared bbbbbbb'));
});

test('a risk-paths.yml the YAML parser warns on fails with a config error, as classify.mjs refuses it, and nothing the gate writes or logs quotes it', () => {
  const canary = 'zq-canary-41';
  const files = {
    // yaml turns a key written as a list into a string, and says so only through process warnings
    'a key written as a list': `${fixture('risk-paths-enforce.yml')}[${canary}]: x\n`,
    // an unquoted entry starting with '!' is a tag yaml can't resolve: it warns and keeps ''
    'an unquoted entry starting with !': fixture('risk-paths-enforce.yml').replace("- 'docs/**'", `- !${canary}/**`),
  };
  const emitWarning = process.emitWarning;
  const warned = [];
  process.emitWarning = (w) => warned.push(String(w?.message ?? w));
  try {
    for (const [name, text] of Object.entries(files)) {
      warned.length = 0;
      const r = gate(cleanWorld({ rules: { main: text } }));
      const write = onlyWrite(r);
      assert.equal(write.body.name, 'review-gate', name);
      assert.deepEqual(verdict(write.body), done('failure', "config error: .github/risk-paths.yml on main doesn't parse"), name);
      assert.match(write.body.output.summary, /\.github\/risk-paths\.yml on main: the YAML parser warned/, name);
      const outputs = { stdout: r.stdout, log: r.stderr, 'check run': JSON.stringify(writes(r)), 'process warnings': warned.join('\n') };
      for (const [where, out] of Object.entries(outputs)) assert.ok(!out.includes(canary), `${name}: the ${where} quotes the file: ${out}`);
      // classify.mjs refuses the same file
      const dir = scratch();
      mkdirSync(join(dir, '.github'));
      writeFileSync(join(dir, '.github', 'risk-paths.yml'), text);
      const classify = () =>
        execFileSync(process.execPath, [join(SCRIPTS, 'classify.mjs')], { cwd: dir, input: 'src/app.py\n', stdio: ['pipe', 'pipe', 'pipe'] });
      assert.throws(classify, (e) => e.status === 1, name);
    }
  } finally {
    process.emitWarning = emitWarning;
  }
});

test("a risk-paths.yml that doesn't parse fails with a config error naming the parser's error and where, quoting none of the file", () => {
  const canary = 'zq-canary-42';
  const files = {
    'a list item indented past the others': [
      `review_gate: enforce\nblocked:\n  - 'a/**'\n   - '${canary}/**'\n`,
      'the YAML parser failed (BAD_INDENT at line 4, column 4)',
    ],
    'a key given twice': [`review_gate: enforce\nblocked: []\nblocked: ['${canary}/**']\n`, 'the YAML parser failed (DUPLICATE_KEY at line 3, column 1)'],
    'a tab as indentation': [`review_gate: enforce\nblocked:\n\t- '${canary}/**'\n`, 'the YAML parser failed (TAB_AS_INDENT at line 3, column 1)'],
    // this one parses, and fails as the document is built
    'an alias with no anchor': [`review_gate: enforce\nblocked: *${canary}\n`, 'the YAML parser failed while converting it (ReferenceError)'],
  };
  for (const [name, [text, said]] of Object.entries(files)) {
    const r = gate(cleanWorld({ rules: { main: text } }));
    const write = onlyWrite(r);
    assert.equal(write.body.name, 'review-gate', name);
    assert.deepEqual(verdict(write.body), done('failure', "config error: .github/risk-paths.yml on main doesn't parse"), name);
    assert.ok(write.body.output.summary.includes(`\n\n.github/risk-paths.yml on main: ${said}.`), `${name}: ${write.body.output.summary}`);
    const outputs = { stdout: r.stdout, log: r.stderr, 'check run': JSON.stringify(writes(r)) };
    for (const [where, out] of Object.entries(outputs)) assert.ok(!out.includes(canary), `${name}: the ${where} quotes the file: ${out}`);
  }
  // the fixture test (d) reads: a flow list that never closes
  const broken = onlyWrite(gate(world({ rules: { main: fixture('risk-paths-broken.yml') } })));
  assert.ok(broken.body.output.summary.includes('the YAML parser failed (BAD_INDENT at line 4, column 1).'), broken.body.output.summary);
  assert.ok(!broken.body.output.summary.includes('src/auth'), broken.body.output.summary);
});

test('a review_gate value other than shadow or enforce fails `review-gate`, naming the value and the two allowed', () => {
  const values = [
    ['review_gate:', 'null'],
    ['review_gate: Enforce', '"Enforce"'],
    ['review_gate: on', '"on"'],
    ['review_gate: [enforce]', '["enforce"]'],
  ];
  for (const [line, shown] of values) {
    const rules = fixture('risk-paths-shadow.yml').replace('review_gate: shadow', line);
    const w = world({ rules: { main: rules } });
    w.checkRuns[B] = [checkRun(331, 'review-gate (shadow)', B, ledgerText([]))];
    const r = gate(w);
    const write = onlyWrite(r);
    assert.equal(write.method, 'POST', line);
    assert.equal(write.body.name, 'review-gate', line);
    assert.deepEqual(
      verdict(write.body),
      done('failure', `config error: .github/risk-paths.yml on main: review_gate must be shadow or enforce, got ${shown}`),
      line
    );
  }
});

test('a review_gate value that refers to itself is a config error posted over an earlier pass, never a run that writes nothing', () => {
  const title = (got) => `config error: .github/risk-paths.yml on main: review_gate must be shadow or enforce, got ${got}`;
  // both lanes clean on B, where an earlier gate run (501) passed with a ledger of no findings
  const passed = () => {
    const w = cleanWorld();
    const text = ledgerText([], '2026-12-10T16:00:00.000Z');
    const output = { title: 'clean: both reviews cleared bbbbbbb', summary: 'clean', text };
    w.checkRuns[B] = [checkRun(501, 'review-gate', B, text, { conclusion: 'success', output })];
    return w;
  };
  // an alias inside its own anchor: a list, or a mapping, that holds itself
  for (const rules of ['review_gate: &cycle [*cycle]\n', 'review_gate: &m {a: *m}\n']) {
    const w = passed();
    w.rules.main = rules;
    const r = gate(w, { event: runEvent(laneRun('codex', B)) });
    assert.equal(r.code, 0, `${rules}${r.stderr}`);
    assert.deepEqual(required(w, B), done('failure', title('a value that refers to itself')), rules);
    assert.equal(w.checkRuns[B].find((run) => run.id === 501).conclusion, 'failure', rules);
  }
  // control: a value with a JSON form is quoted
  const w = passed();
  w.rules.main = 'review_gate: sometimes\n';
  const r = gate(w, { event: runEvent(laneRun('codex', B)) });
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(required(w, B), done('failure', title('"sometimes"')));
});

// A `<` that Markdown reads raw: after an even run of backslashes, none included.
const RAW_LT = /(?<!\\)(?:\\\\)*</;
// A decided summary less its reviews marker line, which it holds once: that line, an HTML
// comment whole on its line, is the one raw `<` the gate writes itself, so any other came from
// text the summary quotes.
const lessMarker = (summary) => {
  assert.equal(summary.split(`\n\n${REVIEWS_MARKER}\n`).length, 2, summary);
  return summary.replace(`\n\n${REVIEWS_MARKER}\n`, '\n\n');
};

test("a summary the gate writes itself escapes `<` in what it quotes, so quoted text can't hide the rest; its title stays as written", () => {
  const cases = {
    'the rules value': {
      w: world({ rules: { main: 'review_gate: "<!-- x"\n' } }),
      title: 'config error: .github/risk-paths.yml on main: review_gate must be shadow or enforce, got "<!-- x"',
      quoted: 'got "\\<!-- x"',
    },
    // rules that don't parse, on a base branch whose name holds `<`
    'the base branch': {
      w: world({ prs: { 7: pr(7, B, { base: { ref: 'rel<!--x' } }) }, rules: { 'rel<!--x': 'review_gate: [\n' } }),
      title: "config error: .github/risk-paths.yml on rel<!--x doesn't parse",
      quoted: '.github/risk-paths.yml on rel\\<!--x: the YAML parser failed',
    },
    // in shadow mode, the problem of a ledger whose finding id holds `<`
    "a ledger's problem": {
      w: world({ rules: { main: fixture('risk-paths-shadow.yml') } }),
      ledger: ledgerText([finding('<!-- x', { lane: 'other' })]),
      title: 'shadow, would be failure: needs Jonathan: ledger unreadable',
      quoted: 'finding "\\<!-- x" has a bad lane',
    },
    // a path classify.mjs refuses (it ends with a space) and quotes whole
    "classify.mjs's error": {
      w: world({ files: { 7: [{ filename: 'src/<!-- x ', status: 'added' }] } }),
      title: 'config error: classify.mjs failed on .github/risk-paths.yml from main',
      quoted: '"src/\\<!-- x "',
    },
  };
  for (const [name, { w, ledger, title, quoted }] of Object.entries(cases)) {
    if (ledger) w.checkRuns[B] = [checkRun(361, 'review-gate (shadow)', B, ledger)];
    const { output } = onlyWrite(gate(w)).body;
    assert.equal(output.title, title, name);
    assert.equal(output.summary.split('\n')[0], title.replaceAll('<', '\\<'), name);
    assert.ok(output.summary.includes(quoted), `${name}: ${output.summary}`);
    assert.doesNotMatch(output.summary, RAW_LT, name);
  }
});

test('a summary the gate writes itself escapes each backslash as it escapes `<`, so what it quotes keeps its backslashes and opens no tag', () => {
  const BS = String.fromCharCode(92);
  // a base-rules pattern, which classify.mjs's bracket message quotes as written
  const rules = cleanWorld({ rules: { main: `review_gate: enforce\nblocked:\n  - 'x${BS}<details>[y]'\n` } });
  const a = onlyWrite(gate(rules)).body.output;
  assert.equal(a.title, 'config error: classify.mjs failed on .github/risk-paths.yml from main');
  assert.ok(a.summary.includes(`pattern 'x${BS.repeat(3)}<details>[y]'`), a.summary);
  assert.doesNotMatch(a.summary, RAW_LT);
  // a ledger whose JSON doesn't parse, its snippet as the JSON parser quotes it
  const w = cleanWorld();
  w.checkRuns[B] = [checkRun(361, 'review-gate', B, `${LEDGER_MARKER}\n\`\`\`json\n[1, 2, ${BS}<details>x]\n\`\`\`\n`)];
  const b = onlyWrite(gate(w)).body.output;
  assert.equal(b.title, 'needs Jonathan: ledger unreadable');
  assert.ok(b.summary.includes(`${BS.repeat(3)}<details>x]`), b.summary);
  assert.doesNotMatch(b.summary, RAW_LT);
});

test("a finding's text in the core's summary is escaped once: one backslash before each `\\` and `<`", () => {
  const BS = String.fromCharCode(92);
  const w = cleanWorld();
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 1 });
  w.reviewComments[7] = [reviewComment(41, { body: `The path C:${BS}tmp is read where a<b fails.` })];
  const { output } = onlyWrite(gate(w)).body;
  assert.equal(output.title, 'open findings: 1');
  assert.ok(output.summary.includes(`The path C:${BS}${BS}tmp is read where a${BS}<b fails.`), output.summary);
  assert.doesNotMatch(output.summary, /\\{3}/);
});

test('(e) with no review_gate key, no rules file or a closed PR, the gate makes no check-runs call', () => {
  const cases = {
    'no key': world({ rules: { main: fixture('risk-paths-no-key.yml') } }),
    'no file on the base or the default branch': world({ rules: {} }),
    'a closed PR': world({ prs: { 7: pr(7, B, { state: 'closed' }) } }),
  };
  for (const [name, w] of Object.entries(cases)) {
    const r = gate(w);
    assert.equal(r.code, 0, name);
    assert.ok(!touched(r, 'check-runs'), name);
    assert.deepEqual(writes(r), [], name);
  }
});

// One corpus of .github/risk-paths.yml texts, each with what it means: off, broken (a config
// error: the file doesn't parse), bad mode (a config error naming the value), or the mode.
// The gate reads it here through review-gate.mjs, the lanes through review-gate-lane.mjs
// config, which publish a lane result only where the gate wants one. Written out by hand,
// never taken from either reader: a reader that changes on its own fails here.
const RULES_CORPUS = [
  ['enforce', 'review_gate: enforce\n', 'enforce'],
  ['shadow, with always_review', "review_gate: shadow\nalways_review:\n  - 'src/auth/**'\n", 'shadow'],
  ['a quoted mode', "review_gate: 'enforce'\n", 'enforce'],
  ['a comment after the mode', 'review_gate: shadow # a trial\n', 'shadow'],
  ['CRLF line endings', 'review_gate: shadow\r\nalways_review: []\r\n', 'shadow'],
  ['no review_gate key', "always_review:\n  - 'src/auth/**'\n", 'off'],
  ['an empty file', '', 'off'],
  ['a list, not a mapping', '- review_gate: enforce\n', 'off'],
  ['the key one level down', 'gate:\n  review_gate: enforce\n', 'off'],
  // A misspelled key is no key: the gate is off, and so are the lanes.
  ['a misspelled key', 'review_gat: enforce\n', 'off'],
  ['the key with a hyphen', 'review-gate: enforce\n', 'off'],
  ['the key capitalized', 'Review_Gate: enforce\n', 'off'],
  // A misspelled mode is a config error, which the lanes publish for under the enforce name.
  ['a misspelled mode', 'review_gate: enforc\n', 'bad mode'],
  ['the mode capitalized', 'review_gate: Shadow\n', 'bad mode'],
  ['the mode with a space', 'review_gate: "shadow "\n', 'bad mode'],
  ['no mode', 'review_gate:\n', 'bad mode'],
  ['a boolean', 'review_gate: true\n', 'bad mode'],
  ['a list of modes', 'review_gate: [enforce]\n', 'bad mode'],
  ['a duplicate key', 'review_gate: shadow\nreview_gate: enforce\n', 'broken'],
  ['an unclosed list', 'review_gate: [shadow\nalways_review: []\n', 'broken'],
  ['two documents', '---\nreview_gate: shadow\n---\nreview_gate: enforce\n', 'broken'],
  ['a carriage return outside a CRLF line ending', 'review_gate: shadow\ralways_review: []\n', 'broken'],
  ["an unquoted entry starting with '!'", 'review_gate: enforce\nalways_review:\n  - !src/**\n', 'broken'],
  ['a key written as a list', 'review_gate: enforce\n[a, b]: x\n', 'broken'],
];

// What the gate makes of the file: no check-runs call (off), its config errors, or the check
// its mode writes.
function gateMeaning(text) {
  const r = gate(cleanWorld({ rules: { main: text } }));
  if (!touched(r, 'check-runs')) return 'off';
  const { body } = onlyWrite(r);
  if (body.output.title === "config error: .github/risk-paths.yml on main doesn't parse") return 'broken';
  if (body.output.title.startsWith('config error: .github/risk-paths.yml on main: review_gate must be shadow or enforce'))
    return 'bad mode';
  return { 'review-gate': 'enforce', 'review-gate (shadow)': 'shadow' }[body.name] ?? `a check named ${body.name}`;
}

// What the lanes' config says of the same file, from the same GitHub, and the mode it prints.
function laneMeaning(text) {
  const { gh } = fakeGh(world({ rules: { main: text } }));
  const out = [];
  const err = [];
  const code = laneMain(['config', '--repo', REPO, '--base', 'main'], {
    gh,
    env: { RUNNER_TEMP: scratch() },
    stdout: (s) => out.push(s),
    stderr: (s) => err.push(s),
  });
  assert.equal(code, 0, err.join(''));
  const kind = err.join('').match(/^review-gate-lane\.mjs: \.github\/risk-paths\.yml: (.+) \(on main\)\n$/)?.[1];
  const printed = out.join('');
  return { meaning: kind === 'on' ? printed.slice('mode='.length, -1) : kind, printed };
}

// The mode a lane prints for each meaning: a config error publishes under the enforce name.
const PRINTED = {
  off: 'mode=\n',
  broken: 'mode=enforce\n',
  'bad mode': 'mode=enforce\n',
  shadow: 'mode=shadow\n',
  enforce: 'mode=enforce\n',
};

test('one corpus of risk-paths.yml texts means the same to the gate and to the lanes, typos included', () => {
  for (const [name, text, meaning] of RULES_CORPUS) {
    assert.equal(gateMeaning(text), meaning, `the gate on ${name}`);
    assert.deepEqual(laneMeaning(text), { meaning, printed: PRINTED[meaning] }, `the lanes on ${name}`);
  }
});

test('(f) a lane run with the right name but another path is ignored', () => {
  const w = cleanWorld();
  w.runs[B][0] = laneRun('claude', B, { path: '.github/workflows/other-review.yml' });
  const r = gate(w, { event: runEvent(w.runs[B][0]) });
  assert.deepEqual(verdict(onlyWrite(r).body), pending('waiting: Claude review'));
  assert.ok(!touched(r, 'runs/901/artifacts'));
  assert.ok(!r.calls.some((c) => c.args[0] === 'run' && c.args[2] === '901'));
});

test('(g) a success is written on the newest check run with the mode\'s name, never one of another name or app; with none, one is posted', () => {
  const w = cleanWorld();
  w.checkRuns[B] = [
    checkRun(501, 'review-gate', B, ledgerText([])),
    checkRun(502, 'review-gate', B, ledgerText([])),
    checkRun(503, 'review-gate (shadow)', B, ledgerText([])),
    checkRun(504, 'build', B, 'no ledger'),
    checkRun(505, 'review-gate', B, 'another app', { app: { id: 999 } }),
  ];
  const r = gate(w);
  const all = writes(r);
  // the newest is the run GitHub's required check reads; 501 keeps its failure, which it doesn't
  assert.deepEqual(all.map((x) => [x.method, x.id]), [['PATCH', 502]]);
  for (const x of all) assert.deepEqual(verdict(x.body), done('success', 'clean: both reviews cleared bbbbbbb'));
  const fresh = gate(cleanWorld());
  const post = onlyWrite(fresh);
  assert.equal(post.method, 'POST');
  assert.equal(post.body.name, 'review-gate');
  assert.equal(post.body.head_sha, B);
  // shadow mode writes only the shadow name, always success
  const shadow = cleanWorld({ rules: { main: fixture('risk-paths-shadow.yml') } });
  shadow.checkRuns[B] = [checkRun(511, 'review-gate', B, ledgerText([])), checkRun(512, 'review-gate (shadow)', B, ledgerText([]))];
  const s = writes(gate(shadow));
  assert.deepEqual(s.map((x) => [x.method, x.id]), [['PATCH', 512]]);
  assert.deepEqual(verdict(s[0].body), done('success', 'shadow, would be success: clean: both reviews cleared bbbbbbb'));
});

test('(h) a ledger over 65,535 characters fails with "needs Jonathan: ledger too large" and keeps the old ledger', () => {
  const w = cleanWorld();
  w.reviewComments[7] = Array.from({ length: 50 }, (_, i) =>
    reviewComment(600 + i, { body: `Finding ${i}: ${'the handler drops the error. '.repeat(50)}`, original_commit_id: A, commit_id: A })
  );
  const old = ledgerText([finding('claude:11')]);
  w.checkRuns[B] = [checkRun(601, 'review-gate', B, old)];
  const r = gate(w);
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), done('failure', 'needs Jonathan: ledger too large'));
  // the old ledger, as it reads: an entry written before findings kept a detail has an empty one
  assert.deepEqual(readLedger(write.body.output.text), readLedger(old));
  assert.deepEqual(readLedger(old).findings.map((f) => f.detail), ['']);
  // with no check run to keep, the new one carries only its PR's name, never a cut ledger
  const bare = cleanWorld();
  bare.reviewComments[7] = w.reviewComments[7];
  const post = onlyWrite(gate(bare));
  assert.equal(post.method, 'POST');
  assert.deepEqual(verdict(post.body), done('failure', 'needs Jonathan: ledger too large'));
  assert.deepEqual(readLedger(post.body.output.text), { v: 1, pr: 7, updated_at: '1970-01-01T00:00:00.000Z', findings: [] });
});

test("(i) a lost-findings comment's items count toward what Claude found", () => {
  const w = cleanWorld();
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 2 });
  w.issueComments[7] = [comment(71, 'github-actions[bot]', fixture('lost-findings.md', { RUN_ID: '901' }))];
  const write = onlyWrite(gate(w));
  assert.deepEqual(verdict(write.body), done('failure', 'open findings: 2'));
  assert.deepEqual(
    readLedger(write.body.output.text).findings.map((f) => [f.id, f.lane, f.where, f.first_head, f.blocking]),
    [
      ['claude:71:0', 'claude', 'src/app.py:12', B, true],
      ['claude:71:1', 'claude', 'src/app.py:30-34', B, true],
    ]
  );
  // a lost-findings comment with no item is itself one finding, so it is never dropped
  const bare = cleanWorld();
  bare.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 2 });
  const heading = '### Claude Review flagged 2 issue(s) inline, but 0 inline comments were posted';
  const nothing = `<!-- claude-review:lost-findings run=901 -->\n${heading}\n\nNothing beyond the summary was recoverable.\n`;
  bare.issueComments[7] = [comment(73, 'github-actions[bot]', nothing)];
  const lost = onlyWrite(gate(bare));
  assert.deepEqual(verdict(lost.body), done('failure', 'lane error: Claude claimed 2 findings, found 1'));
  assert.deepEqual(
    readLedger(lost.body.output.text).findings.map((f) => [f.id, f.where, f.text, f.first_head, f.blocking]),
    [['claude:73:0', '', `${heading}\n\nNothing beyond the summary was recoverable.`, B, true]]
  );
  // the same comment from an earlier run on this head counts as findings, not as this run's
  const other = cleanWorld();
  other.runs[B].push(laneRun('claude', B, { id: 777, created_at: '2026-12-10T16:00:00Z' }));
  other.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 2 });
  other.issueComments[7] = [comment(72, 'github-actions[bot]', fixture('lost-findings.md', { RUN_ID: '777' }))];
  assert.deepEqual(verdict(onlyWrite(gate(other)).body), done('failure', 'lane error: Claude claimed 2 findings, found 0'));
});

test("a Claude comment's severity is the one it opens with: [P2] is listed only, [P1] and none block, and an edited comment has none", () => {
  const posted = '2026-12-10T17:05:00Z';
  const cases = [
    ['[P2] No test covers the empty input.', posted, 2],
    // GitHub can stamp the two times a second apart on a comment nobody touched
    ['**[P2]** No test covers the empty input.', '2026-12-10T17:05:01Z', 2],
    // read from the whole comment, though the ledger keeps its first 1,500 characters
    [`[P2] ${'a'.repeat(1600)} [P1] b`, posted, 1],
    ['[P1] The timeout is read but never applied.', posted, 1],
    ['The timeout is read but never applied.', posted, null],
    // an edit can lower a severity the review gave, so an edited comment's is not read
    ['[P2] The timeout is read but never applied.', '2026-12-10T17:05:02Z', null],
    ['[P2] The timeout is read but never applied.', '2026-12-10T17:06:00Z', null],
    ['[P2] The timeout is read but never applied.', undefined, null],
  ];
  for (const [body, updated_at, prio] of cases) {
    const w = cleanWorld();
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 1 });
    w.reviewComments[7] = [reviewComment(61, { body, updated_at })];
    const write = onlyWrite(gate(w));
    const name = `${body.slice(0, 80)} ${updated_at}`;
    const f = entry(write.body, 'claude:61');
    assert.deepEqual([f.prio, f.blocking, f.text.slice(0, 80)], [prio, prio !== 2, body.slice(0, 80)], name);
    assert.deepEqual(
      verdict(write.body),
      prio === 2 ? done('success', 'clean: both reviews cleared bbbbbbb') : done('failure', 'open findings: 1'),
      name
    );
  }
});

test("only claude[bot]'s own comment gives a severity: any workflow can post as github-actions[bot]", () => {
  // A workflow's [P2] posted while Claude ran would count as one of the findings Claude claims,
  // in place of a [P1] that was lost, and hold nothing.
  for (const [login, prio, title] of [
    ['claude[bot]', 2, null],
    ['github-actions[bot]', null, 'open findings: 1'],
  ]) {
    const w = cleanWorld();
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 1 });
    const at = '2026-12-10T17:05:00Z';
    w.reviewComments[7] = [reviewComment(61, { user: { login }, body: '[P2] No test covers it.', updated_at: at })];
    const write = onlyWrite(gate(w));
    assert.equal(entry(write.body, 'claude:61').prio, prio, login);
    assert.deepEqual(verdict(write.body), title ? done('failure', title) : done('success', 'clean: both reviews cleared bbbbbbb'), login);
  }
});

test('a recovered finding has no severity, whatever its text says: it lost its line breaks, and any workflow can post one', () => {
  const at = '2026-12-10T17:05:00Z';
  const body = fixture('lost-findings.md', { RUN_ID: '901' })
    .replace('- The retry loop', '- [P2] The retry loop')
    .replace('- The timeout is', '- [P3] The timeout is');
  const w = cleanWorld();
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 2 });
  w.issueComments[7] = [comment(71, 'github-actions[bot]', body, { created_at: at, updated_at: at })];
  const write = onlyWrite(gate(w));
  assert.deepEqual(readLedger(write.body.output.text).findings.map((f) => [f.prio, f.blocking]), [[null, true], [null, true]]);
  assert.deepEqual(verdict(write.body), done('failure', 'open findings: 2'));
});

const OWN = { performed_via_github_app: null, updated_at: '2026-12-10T17:05:00Z' };

// A pull request with one Claude finding, claude:61, and the line its gate's summary gives to accept it.
function heldWorld() {
  const w = cleanWorld();
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 1 });
  w.reviewComments[7] = [reviewComment(61)];
  return w;
}
const acceptLine = (w) => onlyWrite(gate(w)).body.output.summary.match(/`(\/accept-finding claude:61 [0-9a-f]{12})`/)[1];
const LET_GO = done('success', 'clean: both reviews cleared bbbbbbb; 1 finding accepted by topcoder1');

test("the owner's own comment, the line copied from the summary, accepts one finding in his words, and the check passes", () => {
  const line = acceptLine(heldWorld());
  for (const [body, reason] of [
    [line, ''],
    [`${line} a known limit | see the docs`, 'a known limit | see the docs'],
    [`${line}\r\n\r\nA known limit.\r\n`, 'A known limit.'],
    [`${line} ${'x'.repeat(600)}`, 'x'.repeat(500)],
  ]) {
    const w = heldWorld();
    w.issueComments[7] = [comment(81, 'topcoder1', body, OWN)];
    const write = onlyWrite(gate(w));
    assert.deepEqual(verdict(write.body), LET_GO, body);
    assert.deepEqual(entry(write.body, 'claude:61').accepted, { by: 'topcoder1', at: '2026-12-10T17:05:00Z', comment: 81, reason }, body);
  }
});

test('no other comment accepts a finding: another author, one an app posted, an edited one, or other words', () => {
  const line = acceptLine(heldWorld());
  const said = line.split(' ')[2];
  for (const [name, c] of [
    ['another person', comment(81, 'someone', line, OWN)],
    ['a bot', comment(81, 'github-actions[bot]', line, OWN)],
    ['the login in another case', comment(81, 'TopCoder1', line, OWN)],
    ['an app acting for him', comment(81, 'topcoder1', line, { ...OWN, performed_via_github_app: { slug: 'claude' } })],
    ['no word on an app', comment(81, 'topcoder1', line, { updated_at: OWN.updated_at })],
    ['edited, or hidden, which GitHub dates alike', comment(81, 'topcoder1', line, { ...OWN, updated_at: '2026-12-10T17:09:00Z' })],
    ['edited within a second', comment(81, 'topcoder1', line, { ...OWN, updated_at: '2026-12-10T17:05:01Z' })],
    ['no time of a last change', comment(81, 'topcoder1', line, { ...OWN, updated_at: undefined })],
    ['a deleted account', { ...comment(81, 'x', line, OWN), user: null }],
    ['text before it', comment(81, 'topcoder1', `Fine: ${line}`, OWN)],
    ['a blank before it', comment(81, 'topcoder1', ` ${line}`, OWN)],
    ['a quote', comment(81, 'topcoder1', `> ${line}`, OWN)],
    ['on a later line', comment(81, 'topcoder1', `ok\n${line}`, OWN)],
    ['another finding', comment(81, 'topcoder1', `/accept-finding claude:62 ${said}`, OWN)],
    ['part of an id', comment(81, 'topcoder1', `/accept-finding claude:6 ${said}`, OWN)],
    ['a list', comment(81, 'topcoder1', `/accept-finding claude:61,claude:62 ${said}`, OWN)],
    ['the id alone', comment(81, 'topcoder1', '/accept-finding claude:61', OWN)],
    ['the id and a reason', comment(81, 'topcoder1', '/accept-finding claude:61 a known limit', OWN)],
    ['part of the fingerprint', comment(81, 'topcoder1', line.slice(0, -1), OWN)],
    ['more than the fingerprint', comment(81, 'topcoder1', `${line}0`, OWN)],
    ["another finding's fingerprint", comment(81, 'topcoder1', `/accept-finding claude:61 ${'0'.repeat(12)}`, OWN)],
    ['no id', comment(81, 'topcoder1', '/accept-finding', OWN)],
    ['no blank', comment(81, 'topcoder1', line.replace('finding', 'findings'), OWN)],
  ]) {
    const w = heldWorld();
    w.issueComments[7] = [c];
    const write = onlyWrite(gate(w));
    assert.deepEqual(verdict(write.body), done('failure', 'open findings: 1'), name);
    assert.equal('accepted' in entry(write.body, 'claude:61'), false, name);
  }
});

test('a review comment or a reply never accepts a finding, though it is his', () => {
  const w = heldWorld();
  const his = { user: { login: 'topcoder1' }, body: acceptLine(w), ...OWN };
  w.reviewComments[7] = [reviewComment(61), reviewComment(62, his), reviewComment(63, { ...his, in_reply_to_id: 61 })];
  assert.deepEqual(verdict(onlyWrite(gate(w)).body), done('failure', 'open findings: 1'));
});

// A pull request whose Codex run 902 raised one minor finding at the head, and `replies` after it.
const MINOR = '- [P2] Stop retrying on a 4xx reply — src/app.py:40-42\n  A rejected request goes out five times.';
function minorWorld(replies = []) {
  const w = cleanWorld();
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B, { verdict_text: `${MINOR}\nVERDICT: REGRESSION` });
  const review = `### Codex review\n\n${MINOR}\n\n<!-- review-gate run=902 attempt=1 head=${B} -->`;
  w.issueComments[7] = [comment(70, 'someone', 'A first look.', { created_at: '2026-12-10T17:01:00Z' }), comment(71, 'github-actions[bot]', review), ...replies];
  return w;
}
const reply = (id, login = 'someone', over = {}) => comment(id, login, 'A 4xx is retried on purpose: the server sends 429 for a rate limit.', { created_at: '2026-12-10T17:06:00Z', ...over });

test("a person's reply to a minor Codex finding sends it to a re-check at the same head, which reads the reply once", () => {
  const w = minorWorld([reply(81), reply(82)]);
  const dueOut = scratch();
  const first = onlyWrite(gate(w, { dueOut }));
  assert.deepEqual(verdict(first.body), pending('waiting: re-check of 1 earlier finding(s)'));
  const [due] = JSON.parse(readFileSync(join(dueOut, 'due-codex.json'), 'utf8'));
  assert.deepEqual([due.pr, due.head_sha, due.findings.map((f) => [f.id, f.reply])], [7, B, [['codex:902.1:0', 82]]]);
  const rechecks = scratch();
  const runs = ['disputed', 'not_fixed'].map((status) => ({ status, remedy_asked: 'stop', evidence: '' }));
  writeFileSync(join(rechecks, 'recheck-codex.json'), JSON.stringify([{ schema: 1, pr: 7, lane: 'codex', head_sha: B, results: [{ id: 'codex:902.1:0', finding: due.findings[0], runs }] }]));
  const second = onlyWrite(gate(w, { rechecks }));
  assert.deepEqual(verdict(second.body), done('success', 'clean: both reviews cleared bbbbbbb; 1 minor finding answered'));
  assert.deepEqual([entry(second.body, 'codex:902.1:0').reply_read, entry(second.body, 'codex:902.1:0').rechecks], [82, 0]);
});

test("a reply to a minor finding counts from its Codex run's first review comment on, as the re-check reads it, though a copy came later", () => {
  const w = minorWorld([reply(81)]);
  const copy = comment(83, 'github-actions[bot]', w.issueComments[7][1].body, { created_at: '2026-12-10T17:07:00Z' });
  w.issueComments[7].push(copy);
  assert.deepEqual(verdict(onlyWrite(gate(w)).body), pending('waiting: re-check of 1 earlier finding(s)'));
});

// What the Codex caller keeps from Codex goes to its re-check, which sends Codex the diff.
test("the due Codex findings carry the files their base branch's Codex caller withholds, and wait where the gate can't tell", () => {
  const caller = (...lists) =>
    `on: pull_request\njobs:\n${lists
      .map((list, i) => `  job${i}:\n    uses: topcoder1/ci-workflows/.github/workflows/codex-review.yml@main\n${list}`)
      .join('')}`;
  const withheld = (...lines) => `    with:\n      withheld_paths: |\n${lines.map((l) => `        ${l}\n`).join('')}`;
  const dueOf = (file, over = {}) => {
    const w = Object.assign(minorWorld([reply(81)]), over);
    if (file === undefined) delete w.codex.main;
    else w.codex.main = file;
    const dueOut = scratch();
    const r = gate(w, { dueOut });
    return { r, due: JSON.parse(readFileSync(join(dueOut, 'due-codex.json'), 'utf8')) };
  };
  const listed = dueOf(caller('', withheld('mail/voice', 'notes.md'), withheld('other')));
  assert.equal(listed.r.code, 0, listed.r.stderr);
  assert.deepEqual(listed.due.map((d) => [d.pr, d.findings.length, d.base_ref, d.withheld_paths]), [[7, 1, 'main', 'mail/voice\nnotes.md\n\nother\n']]);
  const otherCase = dueOf(caller('    with:\n      Withheld_Paths: mail/voice\n'));
  assert.deepEqual(otherCase.due.map((d) => d.withheld_paths), ['mail/voice']);
  // None, and no caller at all: the file says nothing of it, as before.
  for (const file of [caller(''), caller("    with:\n      withheld_paths: ''\n"), undefined]) {
    const { r, due } = dueOf(file);
    assert.equal(r.code, 0, r.stderr);
    assert.deepEqual(due.map((d) => [d.findings.length, Object.keys(d)]), [[1, ['pr', 'head_sha', 'findings', 'base_ref']]]);
  }
  // A name the address would otherwise cut short, and so read as no caller.
  const odd = gate(minorWorld([reply(81)]), { dueOut: scratch(), config: { ...CONFIG, codex_workflow: '.github/workflows/codex #1.yml' } });
  assert.ok(odd.calls.some((c) => c.args.some((a) => a.endsWith('/contents/.github/workflows/codex%20%231.yml'))), odd.stderr);
  // It can't tell: nothing goes to Codex, and the run is red so the next one retries.
  const unread = [
    [caller('    with:\n      withheld_paths: ${{ vars.PRIVATE }}\n')],
    [caller('    with:\n      withheld_paths: [mail]\n')],
    [caller('    with:\n      withheld_paths:\n')],
    ['jobs: {\n'],
    [caller('    with:\n      withheld_paths: !list mail\n')],
    // GitHub ends the comment at the carriage return; the gate's parser reads the list as part of it
    [caller('    # a note\r    with: {withheld_paths: mail}\n')],
    [caller(withheld('mail')), { fail: [/pr-codex-review\.yml/] }],
  ];
  for (const [file, over] of unread) {
    const { r, due } = dueOf(file, over);
    assert.equal(r.code, 1, file);
    assert.deepEqual(due, [], file);
    assert.match(r.stderr, /PR #7: could not tell which files its Codex caller withholds: /);
    assert.match(r.stdout, /^recheck_codex=false$/m);
    // a failed read is not tried again for the same branch in the same run
    const reads = r.calls.filter((c) => c.args.some((a) => a.endsWith('/contents/.github/workflows/pr-codex-review.yml')));
    assert.equal(reads.length, 1, file);
  }
});

// The re-check's own run on `findings` at head B: what the model is shown of each, and its results.
async function recheckOn(w, findings, status) {
  const dir = scratch();
  const [dueFile, out] = [join(dir, 'due-codex.json'), join(dir, 'recheck-codex.json')];
  writeFileSync(dueFile, JSON.stringify([{ pr: 7, head_sha: B, findings }]));
  const shown = [];
  const said = [];
  const fetch = async (url, init) => {
    const body = JSON.parse(init.body);
    shown.push(body.input);
    const text = JSON.stringify({ id: body.text.format.schema.properties.id.enum[0], status, remedy_asked: 'stop', evidence: '' });
    return new Response(JSON.stringify({ status: 'completed', output: [{ type: 'message', content: [{ type: 'output_text', text }] }] }), { status: 200 });
  };
  const code = await recheckMain(['--repo', REPO, '--lane', 'codex', '--due', dueFile, '--model', 'gpt-5.6-sol', '--out', out], {
    gh: fakeGh(w).gh,
    fetch,
    env: { OPENAI_API_KEY: 'stand-in-key' },
    sleep: async () => assert.fail('the re-check waited'),
    abortAfter: () => new AbortController().signal,
    stdout: (s) => said.push(s),
    stderr: (s) => said.push(s),
  });
  assert.equal(code, 0, said.join(''));
  return { shown, rechecks: dir };
}

test('the gate and the re-check read the same comments as replies to a minor finding', async () => {
  const early = { created_at: '2026-12-10T17:04:59Z' };
  const mixed = [
    reply(81, 'someone', { body: 'note-81', ...early }),
    reply(82, 'someone', { body: 'note-82', created_at: '2026-12-10T17:05:00Z' }), // the review's own second
    reply(83, 'someone', { body: 'note-83' }),
    reply(84, 'helper[bot]', { body: 'note-84', user: { login: 'helper[bot]', type: 'User' } }),
    reply(85, 'helper', { body: 'note-85', user: { login: 'helper', type: 'Bot' } }),
    reply(86, 'x', { body: 'note-86', user: null }),
  ];
  for (const [name, replies, read, marked = true, copy = false] of [
    ['each kind', mixed, [83]],
    ['a second person', [...mixed, reply(87, 'other', { body: 'note-87' })], [83, 87]],
    ['none that counts', mixed.filter((c) => c.id !== 83), []],
    ['a later copy of the review', mixed, [83], true, true],
    ['a review with no mark of its run', mixed, [83], false],
    ['one with none, and a later one like it', mixed, [83], false, true],
  ]) {
    const w = minorWorld(replies);
    w.raw.push([/\/contents\/src\/app\.py -f ref=/, 'def fetch(url):\n    return get(url)\n']);
    const review = w.issueComments[7][1];
    if (!marked) {
      review.body = `### Codex review\n\n${MINOR}`;
      // its run left no list, so the comment is all the gate has
      w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B, { verdict_text: 'VERDICT: CLEAN' });
    }
    if (copy) w.issueComments[7].push(comment(88, 'github-actions[bot]', review.body, { created_at: '2026-12-10T17:07:00Z' }));
    const id = marked ? 'codex:902.1:0' : 'codex:c71:0';
    const dueOut = scratch();
    const first = onlyWrite(gate(w, { dueOut }));
    const dueAt = JSON.parse(readFileSync(join(dueOut, 'due-codex.json'), 'utf8')).flatMap((d) => d.findings);
    const newest = read.at(-1);
    // An unmarked review names no commit, so its finding is due anyway.
    const mine = dueAt.find((f) => f.id === id) ?? entry(first.body, id);
    assert.equal(mine.reply, newest, `${name}: the gate`);
    const { shown, rechecks } = await recheckOn(w, [mine], 'disputed');
    assert.equal(shown.length, 2, name);
    for (const input of shown) {
      const seen = replies.filter((c) => input.includes(c.body)).map((c) => c.id);
      assert.deepEqual(seen, read, `${name}: the re-check`);
    }
    if (newest === undefined) continue;
    gate(w, { rechecks });
    const after = entry(w.checkRuns[B].at(-1), id);
    assert.deepEqual([after.disputed, after.reply_read], [true, newest], name);
  }
});

test('an answer posted while the re-check runs is read by the next one', async () => {
  const w = minorWorld([reply(81, 'someone', { body: 'Rebased.' })]);
  w.raw.push([/\/contents\/src\/app\.py -f ref=/, 'def fetch(url):\n    return get(url)\n']);
  const send = (over = {}) => {
    const dueOut = scratch();
    gate(w, { dueOut, ...over });
    return { now: required(w, B), findings: JSON.parse(readFileSync(join(dueOut, 'due-codex.json'), 'utf8')).flatMap((d) => d.findings) };
  };
  const one = await recheckOn(w, send().findings, 'not_fixed');
  w.issueComments[7].push(reply(82, 'someone', { created_at: '2026-12-10T17:08:00Z' }));
  const during = send({ rechecks: one.rechecks });
  assert.deepEqual(during.now, pending('waiting: re-check of 1 earlier finding(s)'));
  assert.deepEqual(during.findings.map((f) => f.reply), [82]);
  const two = await recheckOn(w, during.findings, 'disputed');
  assert.deepEqual(send({ rechecks: two.rechecks }).now, done('success', 'clean: both reviews cleared bbbbbbb; 1 minor finding answered'));
});

test('no other comment sends a minor finding to a re-check: a bot, one before the review, a review comment, or none', () => {
  for (const [name, replies, over = {}] of [
    ['none', []],
    ['a bot by its name', [reply(81, 'github-actions[bot]')]],
    ['a bot by its type', [reply(81, 'helper', { user: { login: 'helper', type: 'Bot' } })]],
    ['a deleted account', [reply(81, 'x', { user: null })]],
    ['before the review', [reply(81, 'someone', { created_at: '2026-12-10T17:04:59Z' })]],
    ['in the same second', [reply(81, 'someone', { created_at: '2026-12-10T17:05:00Z' })]],
    ['on a line of the code', [], { reviewComments: { 7: [reviewComment(81, { user: { login: 'someone' }, created_at: '2026-12-10T17:06:00Z' })] } }],
  ]) {
    const w = Object.assign(minorWorld(replies), over);
    assert.deepEqual(verdict(onlyWrite(gate(w)).body), done('failure', 'open findings: 1'), name);
  }
});

test('a finding accepted at one head stays accepted at the next, and is never sent to a re-check', () => {
  const next = () => {
    const w = cleanWorld();
    w.checkRuns[A] = [checkRun(501, 'review-gate', A, ledgerText([finding('claude:61')]))];
    w.commits[7] = [commit(A), commit(B)];
    return w;
  };
  const w = next();
  w.issueComments[7] = [comment(81, 'topcoder1', acceptLine(next()), OWN)];
  const write = onlyWrite(gate(w));
  assert.deepEqual(verdict(write.body), LET_GO);
  const f = entry(write.body, 'claude:61');
  assert.deepEqual([f.state, f.rechecks, f.accepted.comment], ['open', 0, 81]);
});

test("(j) an unmarked Codex [P1] comment on a PR with no ledger stays open, so a clean review alone doesn't pass it", () => {
  const w = cleanWorld();
  w.issueComments[7] = [comment(81, 'github-actions[bot]', fixture('codex-review-p1.md'))];
  const dueOut = scratch();
  const r = gate(w, { dueOut });
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.deepEqual(
    readLedger(write.body.output.text).findings.map((f) => [f.id, f.prio, f.state, f.first_head, f.blocking]),
    [
      ['codex:c81:0', 1, 'open', null, true],
      ['codex:c81:1', 3, 'open', null, false],
    ]
  );
  const due = JSON.parse(readFileSync(join(dueOut, 'due-codex.json'), 'utf8'));
  assert.deepEqual(due.map((d) => [d.pr, d.head_sha, d.findings.map((f) => f.id)]), [[7, B, ['codex:c81:0']]]);
  assert.match(r.stdout, /^recheck_codex=true$/m);
});

test('only the full marker, as the last line of a Codex review comment by github-actions[bot], marks it', () => {
  const body = fixture('codex-review-p1.md');
  const w = cleanWorld();
  w.issueComments[7] = [
    comment(82, 'github-actions[bot]', `${body}\n<!-- review-gate run=802 head=${A} -->`), // no attempt
    comment(83, 'github-actions[bot]', `${body}\n<!-- review-gate run=802 attempt=1 head=${A} -->\nmore text`), // not last
    comment(84, 'someone', `${body}\n<!-- review-gate run=803 attempt=1 head=${A} -->`), // not the lane
    comment(85, 'github-actions[bot]', body.replace('### Codex review', '### Codex review provenance')), // a variant
    comment(86, 'github-actions[bot]', `${body}\n<!-- review-gate run=802 attempt=1 head=${A} -->\n`),
  ];
  const write = onlyWrite(gate(w));
  assert.deepEqual(ids(write.body), ['codex:c82:0', 'codex:c82:1', 'codex:c83:0', 'codex:c83:1', 'codex:802.1:0', 'codex:802.1:1']);
  assert.equal(entry(write.body, 'codex:802.1:0').first_head, A);
  assert.equal(entry(write.body, 'codex:c82:0').first_head, null);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 3 earlier finding(s)'));
});

test("(k) the summary ends with the gate scripts commit and the gate run's link; nothing rests on details_url, which GitHub ignores on these runs", () => {
  const write = onlyWrite(gate(cleanWorld()));
  assert.ok(write.body.output.summary.endsWith(`\n\ngate scripts: 1234abc; gate run: ${RUN_URL}`), write.body.output.summary);
  assert.ok(write.body.output.summary.startsWith('` clean: both reviews cleared bbbbbbb `\n'));
  assert.equal('details_url' in write.body, false);
});

test('a decided result carries the reviews record in its summary, for this pull request and head; a hold the gate makes itself carries none', () => {
  const { summary } = onlyWrite(gate(cleanWorld())).body.output;
  const r = readReviews(summary);
  assert.deepEqual([r.pr, r.head_sha, r.mode, r.verdict, r.open_blocking], [7, B, 'enforce', 'success', 0]);
  for (const lane of ['claude', 'codex']) assert.deepEqual([r.lanes[lane].status, r.lanes[lane].head_sha], ['reviewed', B], lane);
  assert.doesNotMatch(lessMarker(summary), RAW_LT);
  // a hold: pending, written by the gate itself, with no record a reader could take for a review
  const closed = finding('claude:31', { state: 'closed', rechecks: 1, last_rechecked_head: F, closed_head: F, evidence: 'fixed' });
  const held = cleanWorld({ fail: [/\/compare\//] });
  held.checkRuns[B] = [checkRun(705, 'review-gate', B, ledgerText([closed]))];
  const hold = onlyWrite(gate(held));
  assert.deepEqual(verdict(hold.body), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.equal(readReviews(hold.body.output.summary), null);
});

test('a config error that quotes a record makes none: no summary the gate writes itself carries a record a reader could take', () => {
  const forged = writeReviews(readReviews(onlyWrite(gate(cleanWorld())).body.output.summary));
  // a class under exclude: that classify.mjs doesn't know, which its error quotes with its line
  // breaks, each later line behind a `| `
  for (const mode of ['enforce', 'shadow']) {
    const rules = `review_gate: ${mode}\nexclude:\n  ${JSON.stringify(`x\n${forged}\n`)}:\n    - 'src/**'\n`;
    const { output } = onlyWrite(gate(cleanWorld({ rules: { main: rules } }))).body;
    assert.ok(output.title.endsWith('config error: classify.mjs failed on .github/risk-paths.yml from main'), `${mode}: ${output.title}`);
    // the record reached the summary, its marker escaped and its JSON line whole
    const quoted = ['', `\\${REVIEWS_MARKER}`, '```json', forged.split('\n')[2], ''].join('\n    | ');
    assert.ok(output.summary.includes(quoted), `${mode}: ${output.summary}`);
    assert.equal(readReviews(output.summary), null, mode);
    // and the escaping alone is enough, without the `| `
    assert.equal(readReviews(output.summary.replaceAll('\n    | ', '\n')), null, mode);
  }
});

test('(l) a Codex comment posted for head A after head B was pushed is an open finding on B', () => {
  const w = cleanWorld();
  w.issueComments[7] = [
    comment(91, 'github-actions[bot]', `${fixture('codex-review-p1.md')}\n<!-- review-gate run=802 attempt=1 head=${A} -->`, {
      created_at: '2026-12-10T17:30:00Z',
    }),
  ];
  const write = onlyWrite(gate(w));
  assert.equal(write.body.head_sha ?? B, B);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 1 earlier finding(s)'));
  const f = entry(write.body, 'codex:802.1:0');
  assert.deepEqual([f.state, f.first_head, f.blocking], ['open', A, true]);
});

test('(m) a finding closed at a force-pushed-away commit reopens and is due', () => {
  const closed = finding('claude:31', { state: 'closed', rechecks: 1, last_rechecked_head: F, closed_head: F, evidence: 'fixed upstream' });
  const w = cleanWorld();
  w.checkRuns[B] = [checkRun(701, 'review-gate', B, ledgerText([closed]))];
  w.compare[`${F}...${B}`] = 'diverged';
  const dueOut = scratch();
  // a new run in progress; 701 shows a failure already and is left as it is
  const write = onlyWrite(gate(w, { dueOut }));
  assert.equal(write.method, 'POST');
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.deepEqual(required(w, B), pending('waiting: re-check of 1 earlier finding(s)'));
  const f = entry(write.body, 'claude:31');
  assert.deepEqual([f.state, f.closed_head, f.evidence, f.rechecks], ['open', null, null, 1]);
  const due = JSON.parse(readFileSync(join(dueOut, 'due-claude.json'), 'utf8'));
  assert.deepEqual(due.map((d) => d.findings.map((x) => x.id)), [['claude:31']]);
  // control: closed at a commit the head descends from, it stays closed
  const kept = cleanWorld();
  kept.checkRuns[B] = [checkRun(702, 'review-gate', B, ledgerText([closed]))];
  kept.compare[`${F}...${B}`] = 'ahead';
  const ok = onlyWrite(gate(kept));
  assert.deepEqual(verdict(ok.body), done('success', 'clean: both reviews cleared bbbbbbb'));
  assert.equal(entry(ok.body, 'claude:31').state, 'closed');
  // closed at the head itself: identical, no compare call needed
  const here = cleanWorld();
  here.checkRuns[B] = [checkRun(703, 'review-gate', B, ledgerText([{ ...closed, closed_head: B, last_rechecked_head: B }]))];
  const same = gate(here);
  assert.deepEqual(verdict(onlyWrite(same).body), done('success', 'clean: both reviews cleared bbbbbbb'));
  // a commit GitHub can't find (404) counts as not descending
  const lost = cleanWorld();
  lost.checkRuns[B] = [checkRun(704, 'review-gate', B, ledgerText([closed]))];
  assert.deepEqual(verdict(onlyWrite(gate(lost)).body), pending('waiting: re-check of 1 earlier finding(s)'));
  // and so does one it can't compare (422): no read failed, so nothing is held
  const unrelated = cleanWorld({ gone: [/\/compare\//] });
  unrelated.checkRuns[B] = [checkRun(706, 'review-gate', B, ledgerText([closed]))];
  const u = gate(unrelated);
  assert.equal(u.code, 0, u.stderr);
  const reopened = onlyWrite(u);
  assert.deepEqual(verdict(reopened.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.equal(entry(reopened.body, 'claude:31').state, 'open');
});

test("a compare that fails holds the head and writes no reopen: a finding closed at its fifth re-check stays closed, and passes once the compare answers", () => {
  const closed = finding('claude:31', { state: 'closed', rechecks: 5, last_rechecked_head: F, closed_head: F, evidence: 'fixed upstream' });
  const w = cleanWorld({ fail: [/\/compare\//] });
  w.checkRuns[B] = [checkRun(705, 'review-gate', B, ledgerText([closed]))];
  const held = gate(w);
  const write = onlyWrite(held);
  assert.equal(write.method, 'POST');
  assert.deepEqual(verdict(write.body), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.equal(held.code, 1);
  const kept = entry(write.body, 'claude:31');
  assert.deepEqual([kept.state, kept.closed_head, kept.evidence, kept.rechecks], ['closed', F, 'fixed upstream', 5]);
  // the compare answers: the head descends from F, so the finding stays closed and the head passes
  w.fail = [];
  w.compare[`${F}...${B}`] = 'ahead';
  const again = gate(w);
  assert.equal(again.code, 0, again.stderr);
  const passed = onlyWrite(again);
  assert.deepEqual(verdict(passed.body), done('success', 'clean: both reviews cleared bbbbbbb'));
  assert.equal(entry(passed.body, 'claude:31').state, 'closed');
  assert.deepEqual(required(w, B), done('success', 'clean: both reviews cleared bbbbbbb'));
});

// review-gate.yml's compute and apply jobs end on this script's exit: 1 when it held a pull
// request (left its check pending: a read that failed, as here, the ledger changing under it, an
// earlier commit GitHub no longer resolves, a result it could not compute) or could not gate one;
// 0 for every decision it posts, a pending or a failing one too. Those hold the pull request
// through the check, and the job stays green.
test('the exit compute and apply end on: 0 for every decision posted, pending and failure too; 1 for a hold', () => {
  const open = cleanWorld();
  open.checkRuns[B] = [checkRun(4521, 'review-gate', B, ledgerText([finding('claude:11', { first_head: B })]))];
  for (const [name, w, want] of [
    ['pending', world(), pending('waiting: Claude review')],
    ['failure', open, done('failure', 'open findings: 1')],
    ['success', cleanWorld(), done('success', 'clean: both reviews cleared bbbbbbb')],
  ]) {
    const r = gate(w);
    assert.deepEqual(verdict(onlyWrite(r).body), want, name);
    assert.equal(r.code, 0, `${name}: ${r.stderr}`);
  }
  const closed = finding('claude:31', { state: 'closed', rechecks: 1, last_rechecked_head: F, closed_head: F, evidence: 'fixed' });
  const held = cleanWorld({ fail: [/\/compare\//] });
  held.checkRuns[B] = [checkRun(705, 'review-gate', B, ledgerText([closed]))];
  const r = gate(held);
  assert.deepEqual(verdict(onlyWrite(r).body), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.equal(r.code, 1);
});

test('an answer not of the shape the gate reads is a failed read where it is read: the run ends as a 502 there ends, and writes no success', () => {
  // A world's `fail` or `raw` entry for the calls `re` matches, from the n-th on. `seen` counts
  // them, so a case whose call never comes fails instead of passing unread.
  const fromCall = (re, n) => {
    const m = { seen: 0, test: (line) => re.test(line) && ++m.seen >= n };
    return m;
  };
  const make = (setup = () => {}) => () => {
    const w = cleanWorld();
    setup(w);
    return w;
  };
  const openOn = (sha, firstHead) => [checkRun(4801, 'review-gate', sha, ledgerText([finding('claude:48', { first_head: firstHead })]))];
  const closedAtF = (rechecks) =>
    make((w) => {
      const closed = finding('claude:48', { state: 'closed', rechecks, last_rechecked_head: F, closed_head: F, evidence: 'fixed upstream' });
      w.checkRuns[B] = [checkRun(4802, 'review-gate', B, ledgerText([closed]))];
    });
  // PR 8 has left head B (closed), and a check run there holds its ledger
  const departed = make((w) => {
    w.prs[8] = pr(8, B, { state: 'closed' });
    w.checkRuns[B] = [checkRun(4803, 'review-gate', B, ledgerText([], '2026-12-10T17:00:00.000Z', 8))];
  });
  // a dependency bot's PR, its head holding its ledger, no lane run on it
  const fromBot = make((w) => {
    w.prs[7] = pr(7, B, { user: { login: 'dependabot[bot]' } });
    w.runs[B] = [];
    w.checkRuns[B] = [checkRun(4804, 'review-gate', B, ledgerText([]))];
  });
  const botCommit = { author: { login: 'dependabot[bot]' }, committer: { login: 'web-flow' }, commit: { verification: { verified: true } } };
  const lostFindings = make((w) => {
    w.runs[A] = [laneRun('claude', A, { id: 556 })];
    w.issueComments[7] = [comment(76, 'github-actions[bot]', fixture('lost-findings.md', { RUN_ID: '556' }))];
  });
  const noId = ({ id, ...rest }) => rest;
  const codexItem = (n) => codexComment(70 + n, `- [P1] Close the handle on path ${n} — src/io.py:${n}`);
  const json = (value) => JSON.stringify(value);
  const event = runEvent(laneRun('codex', B));
  // An object without one of its keys.
  const less = (o, key) => Object.fromEntries(Object.entries(o).filter(([k]) => k !== key));
  // Zero pages, then a listing of the run with one field the gate reads gone or of another type.
  // GitHub sends each field, typed as its REST reference's check-run says; app may be null.
  const runShapes = (run) => {
    const output = (over) => ({ ...run, output: { ...run.output, ...over } });
    const shapes = [
      less(run, 'id'),
      { ...run, id: '4801' },
      less(run, 'name'),
      { ...run, name: 7 },
      less(run, 'app'),
      { ...run, app: 15368 },
      { ...run, app: {} },
      { ...run, app: { id: '15368' } },
      less(run, 'status'),
      { ...run, status: 7 },
      less(run, 'conclusion'),
      { ...run, conclusion: 7 },
      less(run, 'started_at'),
      { ...run, started_at: 7 },
      less(run, 'completed_at'),
      { ...run, completed_at: 7 },
      less(run, 'output'),
      { ...run, output: null },
      { ...run, output: less(run.output, 'title') },
      output({ title: 7 }),
      { ...run, output: less(run.output, 'summary') },
      output({ summary: 7 }),
      { ...run, output: less(run.output, 'text') },
      output({ text: 7 }),
    ];
    return ['[]', ...shapes.map((r) => json([{ total_count: 1, check_runs: [r] }]))];
  };
  // a Claude finding raised at A, and a Codex [P1], each as its comment listing gives it
  const raised = reviewComment(41, { original_commit_id: A, commit_id: A });
  const item = codexItem(1);
  const claudeRun = laneRun('claude', B);
  const codexRun = laneRun('codex', B);
  const laneRuns = (claude, codex) => json([{ total_count: 2, workflow_runs: [claude, codex] }]);
  const artifact = { id: 9020, name: 'review-gate-lane-codex', expired: false };
  const cases = [
    {
      name: 'the check runs on the head',
      world: make((w) => (w.checkRuns[B] = openOn(B, A))),
      call: [new RegExp(`commits/${B}/check-runs`), 1],
      bodies: [
        '[{}]',
        '[{"total_count":1}]',
        '[{"check_runs":[null]}]',
        '[{"check_runs":[{"id":4801}]}]',
        '[{"check_runs":[{"name":"review-gate"}]}]',
        ...runShapes(openOn(B, A)[0]),
      ],
    },
    {
      name: 'the check runs on a commit the walk reads',
      world: make((w) => {
        w.commits[7] = [commit(E), commit(B)];
        w.checkRuns[E] = openOn(E, E);
      }),
      call: [new RegExp(`commits/${E}/check-runs`), 1],
      bodies: ['[{}]', '[{"check_runs":[null]}]', ...runShapes(openOn(E, E)[0])],
    },
    {
      name: "the check runs on a push's before",
      world: make((w) => {
        w.checkRuns[B] = [checkRun(4805, 'review-gate', B, ledgerText([]))];
        w.checkRuns[A] = openOn(A, A);
      }),
      call: [new RegExp(`commits/${A}/check-runs`), 1],
      bodies: ['[{}]', '[{"check_runs":[null]}]', ...runShapes(openOn(A, A)[0])],
      event: syncEvent(A, B),
    },
    {
      // Codex still runs, so the result is pending: its run is posted, then the head's runs are
      // listed a third time, where a pass would be marked superseded
      name: "the check runs on the head, listed again after a pending result's writes",
      world: make((w) => {
        w.runs[B][1] = laneRun('codex', B, { status: 'in_progress', conclusion: null });
        w.checkRuns[B] = [checkRun(4807, 'review-gate', B, ledgerText([]))];
      }),
      call: [new RegExp(`commits/${B}/check-runs`), 3],
      bodies: runShapes(passedRun(4808)),
    },
    {
      name: 'the force-push timeline, in the walk',
      world: make((w) => {
        w.forcePushed[7] = [E];
        w.checkRuns[E] = openOn(E, E);
      }),
      call: [/^api graphql /, 1],
      bodies: ['[]'],
    },
    ...[2, 5].map((rechecks) => ({
      name: `a compare, the finding closed at re-check ${rechecks}`,
      world: closedAtF(rechecks),
      call: [/\/compare\//, 1],
      bodies: ['\n', 'null\n', 'weird\n'],
      closed: rechecks,
    })),
    {
      name: "the pull request's commits, in the walk",
      world: make((w) => (w.checkRuns[E] = openOn(E, E))),
      call: [/pulls\/7\/commits/, 1],
      bodies: [json([[{}, commit(B)]]), json([[null, commit(B)]]), json([[commit(E.slice(0, 7)), commit(B)]]), '[]'],
    },
    {
      name: "the pull request's commits, for the dependency-bot check",
      world: fromBot,
      call: [/pulls\/7\/commits/, 1],
      bodies: [json([[botCommit]]), json([[{ ...botCommit, sha: 'abc1234' }]])],
    },
    {
      name: "the pull request's files",
      world: make(),
      call: [/pulls\/7\/files/, 1],
      bodies: [
        json([[{ status: 'modified' }]]),
        json([[{ filename: '', status: 'modified' }]]),
        json([[{ filename: 7, status: 'modified' }]]),
        json([[null]]),
        json([[{ filename: 'src/app.py', status: 'renamed', previous_filename: 7 }]]),
        json([[{ filename: 'src/app.py', status: 'renamed', previous_filename: '' }]]),
        '[]',
      ],
    },
    {
      name: 'the pull request, first read',
      world: make((w) => (w.checkRuns[B] = [passedRun(4806)])),
      call: [/pulls\/7$/, 1],
      bodies: [
        '{}',
        json({ ...pr(7, B), state: undefined }),
        json({ ...pr(7, B), state: 'merged' }),
        json({ ...pr(7, B), number: '7' }),
        json(pr(7, B, { draft: 'true' })),
        json(pr(7, B, { base: {} })),
        json(pr(7, B, { base: { ref: '' } })),
      ],
    },
    {
      name: 'the pull request, read again before a pass',
      world: make(),
      call: [/pulls\/7$/, 2],
      bodies: ['{}', json({ ...pr(7, B), state: undefined }), json(pr(7, B, { draft: 'true' })), json(pr(7, B, { base: {} })), json(pr(7, B, { base: { ref: '' } }))],
    },
    {
      name: 'a pull request that left the head, read again before a pass',
      world: departed,
      call: [/pulls\/8$/, 2],
      bodies: ['{}', json(pr(8, B, { state: 'closed', draft: 'true' })), json(pr(8, B, { state: 'closed', base: {} }))],
    },
    { name: "a pull request a check run on the head names, read", world: departed, call: [/pulls\/8$/, 1], bodies: ['{}', json(pr(8, B, { state: 'closed', draft: 'true' }))] },
    {
      name: "the head's pull requests",
      world: make(),
      call: [new RegExp(`commits/${B}/pulls`), 1],
      bodies: [
        json([[pr(7, B), { number: 8 }]]),
        json([[pr(7, B), null]]),
        '[]',
        // PR 8 as GitHub lists it but for its head commit: read, it would be passed over
        json([[pr(7, B), pr(8, B, { head: { ref: 'feature-8' } })]]),
        json([[pr(7, B), pr(8, B, { draft: 'true' })]]),
        json([[pr(7, B), pr(8, B, { base: {} })]]),
      ],
    },
    {
      name: "the head's pull requests, for a lane run that names none",
      world: make(),
      call: [new RegExp(`commits/${B}/pulls`), 1],
      bodies: [json([[{ number: 7 }]]), '[]'],
      event: runEvent(laneRun('codex', B), []),
    },
    {
      name: 'the review comments',
      world: make(),
      call: [/pulls\/7\/comments/, 1],
      bodies: [
        json([[noId(reviewComment(41))]]),
        json([[null]]),
        '[]',
        ...[
          less(raised, 'user'),
          { ...raised, user: 'claude[bot]' },
          { ...raised, user: {} },
          { ...raised, user: { login: 7 } },
          less(raised, 'body'),
          { ...raised, body: 7 },
          less(raised, 'created_at'),
          { ...raised, created_at: 7 },
          less(raised, 'original_commit_id'),
          { ...raised, original_commit_id: 7 },
          { ...raised, in_reply_to_id: '40' },
        ].map((c) => json([[c]])),
      ],
    },
    {
      name: 'the issue comments',
      world: make(),
      call: [/issues\/7\/comments/, 1],
      bodies: [
        json([[noId(codexItem(1)), noId(codexItem(2))]]),
        json([[null]]),
        '[]',
        ...[
          less(item, 'user'),
          { ...item, user: 'github-actions[bot]' },
          { ...item, user: {} },
          { ...item, user: { login: 7 } },
          { ...item, body: { text: item.body } },
          { ...item, body: 7 },
          less(item, 'created_at'),
          { ...item, created_at: 7 },
        ].map((c) => json([[c]])),
      ],
    },
    { name: 'the run that posted lost findings', world: lostFindings, call: [/actions\/runs\/556$/, 1], bodies: ['{}', json({ id: 556, head_sha: 'abc1234' })] },
    {
      name: 'the lane runs on the head',
      world: make(),
      call: [/actions\/runs\?head_sha/, 1],
      bodies: [
        '[{}]',
        '[{"workflow_runs":[null]}]',
        json([{ workflow_runs: [{ ...laneRun('claude', B, { status: 'in_progress' }), id: 'x' }] }]),
        '[]',
        laneRuns(less(claudeRun, 'path'), codexRun),
        laneRuns({ ...claudeRun, path: 7 }, codexRun),
        laneRuns(less(claudeRun, 'event'), codexRun),
        laneRuns({ ...claudeRun, event: 7 }, codexRun),
        laneRuns(less(claudeRun, 'head_sha'), codexRun),
        laneRuns({ ...claudeRun, head_sha: 7 }, codexRun),
        laneRuns(less(claudeRun, 'updated_at'), codexRun),
        laneRuns({ ...claudeRun, updated_at: 7 }, codexRun),
        laneRuns({ ...claudeRun, run_started_at: 7 }, codexRun),
        laneRuns(claudeRun, less(codexRun, 'status')),
        laneRuns(claudeRun, { ...codexRun, status: 7 }),
        laneRuns(claudeRun, less(codexRun, 'conclusion')),
        laneRuns(claudeRun, { ...codexRun, conclusion: 7 }),
        laneRuns(claudeRun, { ...codexRun, run_attempt: '1' }),
      ],
    },
    {
      name: "a lane run's artifacts",
      world: make(),
      call: [/actions\/runs\/902\/artifacts/, 1],
      bodies: [
        '{}',
        '{"total_count":1}',
        ...[less(artifact, 'name'), { ...artifact, name: 7 }, null, less(artifact, 'expired'), { ...artifact, expired: 'false' }].map((a) =>
          json({ total_count: 1, artifacts: [a] })
        ),
      ],
    },
    {
      name: "the repository's default branch",
      world: make((w) => (w.prs[7] = pr(7, B, { base: { ref: 'release-1' } }))),
      call: [/^api repos\/example\/app$/, 1],
      bodies: ['{}', '{"default_branch":""}'],
      event: { ...event, repository: { full_name: REPO } },
    },
    {
      name: "the sweep's list of open pull requests",
      world: make(),
      call: [/pulls\?state=open/, 1],
      bodies: [
        json([pr(7, B, { number: '7' })]),
        json([pr(7, B, { state: 'merged' })]),
        json([pr(7, B, { head: { ref: 'feature-7' } })]),
        json([pr(7, B, { draft: 'true' })]),
        json([pr(7, B, { base: {} })]),
      ],
      event: sweepEvent(),
    },
  ];
  const outcome = (w, r) => ({
    code: r.code,
    writes: writes(r).map((x) => [x.method, x.body.status, x.body.conclusion ?? null, x.body.output?.title]),
    required: required(w, B),
  });
  const misses = [];
  for (const c of cases) {
    const [re, n] = c.call;
    const run = (w) => gate(w, { event: c.event ?? event });
    const failed = c.world();
    const fail = fromCall(re, n);
    failed.fail = [fail];
    const expected = outcome(failed, run(failed));
    assert.ok(fail.seen >= n, `${c.name}: the call never came`);
    for (const body of c.bodies) {
      const w = c.world();
      const answer = fromCall(re, n);
      w.raw = [[answer, body]];
      const r = run(w);
      assert.ok(answer.seen >= n, `${c.name}: the call never came`);
      const got = outcome(w, r);
      const passed = writes(r).some((x) => x.body.conclusion === 'success');
      if (!isDeepStrictEqual(got, expected) || passed) {
        misses.push(`${c.name}, answered ${json(body)}: ${json(got)}; a 502 gives ${json(expected)}`);
      }
      // a closed finding stays closed, its re-check count as it was: never reopened, nor capped
      if (c.closed !== undefined) {
        const kept = readLedger(writes(r)[0].body.output.text).findings[0];
        if (kept.state !== 'closed' || kept.rechecks !== c.closed) {
          misses.push(`${c.name}, answered ${json(body)}: the finding reads ${kept.state} at re-check ${kept.rechecks}`);
        }
      }
    }
  }
  assert.deepEqual(misses, []);
  // control: a status GitHub gives is an answer; a head behind the commit doesn't descend from it
  const behind = closedAtF(2)();
  behind.compare[`${F}...${B}`] = 'behind';
  const reopened = onlyWrite(gate(behind, { event }));
  assert.deepEqual(verdict(reopened.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.equal(entry(reopened.body, 'claude:48').state, 'open');
  // control: a comment with no user (null, as GitHub's reference allows) is read, and passed
  // over; so is an issue comment without a body, which GitHub's reference makes optional
  const userless = make((w) => {
    w.issueComments[7] = [{ ...comment(77, 'someone', 'Thanks!'), user: null }, less(comment(79, 'someone', ''), 'body')];
    w.reviewComments[7] = [{ ...reviewComment(78), user: null }];
  })();
  assert.deepEqual(verdict(onlyWrite(gate(userless, { event })).body), CLEAN);
  // Controls: answers GitHub gives, each read as itself, never as a failed read.
  // - A check run of no app GitHub names (app null) is another app's, skipped: its ledger with
  //   an open finding is not this gate's.
  const appless = make((w) => (w.checkRuns[B] = [{ ...openOn(B, A)[0], app: null }]))();
  assert.deepEqual(verdict(onlyWrite(gate(appless, { event })).body), CLEAN);
  // - One empty page is an empty list: no comment.
  const emptyPage = make((w) => (w.raw = [[/issues\/7\/comments/, '[[]]']]))();
  assert.deepEqual(verdict(onlyWrite(gate(emptyPage, { event })).body), CLEAN);
  // - A timeline page with no node is no force-push.
  const timeline = { data: { repository: { pullRequest: { timelineItems: { nodes: [], pageInfo: { hasNextPage: false, endCursor: null } } } } } };
  const unpushed = make((w) => (w.raw = [[/^api graphql /, json([timeline])]]))();
  const walked = gate(unpushed, { event });
  assert.ok(touched(walked, 'graphql'), 'the timeline was read');
  assert.deepEqual(verdict(onlyWrite(walked).body), CLEAN);
  // - A pull request without a draft flag is not a draft.
  const flagless = make((w) => (w.raw = [[/pulls\/7$/, json(less(pr(7, B), 'draft'))]]))();
  assert.deepEqual(verdict(onlyWrite(gate(flagless, { event })).body), CLEAN);
  // - Actions job runs beside the gate's own, as GitHub lists them among a commit's check runs:
  //   output title, summary and text null, and one still in progress with no conclusion or
  //   completed_at. Each of the four listings of check runs above reads them as another
  //   check's, and the run ends as the same world without them ends.
  const actionsJob = (id, sha, over = {}) => ({
    id,
    name: 'test / unit',
    head_sha: sha,
    app: { id: 15368 },
    status: 'completed',
    conclusion: 'success',
    started_at: '2026-12-10T17:01:00Z',
    completed_at: '2026-12-10T17:03:00Z',
    output: { title: null, summary: null, text: null, annotations_count: 0 },
    ...over,
  });
  const jobRuns = (sha) => [actionsJob(5101, sha), actionsJob(5102, sha, { name: 'lint', status: 'in_progress', conclusion: null, completed_at: null })];
  const postedPending = (title) => ({ code: 0, writes: [['POST', 'in_progress', null, title]], required: pending(title) });
  const listings = [
    ["the head's first listing", (w, more) => (w.checkRuns[B] = [...openOn(B, A), ...more(B)]), event, postedPending('waiting: re-check of 1 earlier finding(s)')],
    [
      'a commit the walk reads',
      (w, more) => {
        w.commits[7] = [commit(E), commit(B)];
        w.checkRuns[E] = [...openOn(E, E), ...more(E)];
      },
      event,
      postedPending('waiting: re-check of 1 earlier finding(s)'),
    ],
    [
      "a push's before",
      (w, more) => {
        w.checkRuns[B] = [checkRun(4805, 'review-gate', B, ledgerText([]))];
        w.checkRuns[A] = [...openOn(A, A), ...more(A)];
      },
      syncEvent(A, B),
      postedPending('waiting: re-check of 1 earlier finding(s)'),
    ],
    [
      // listed from the first write on, so only the head's listing after the writes reads them
      "the head's listing after a pending result's writes",
      (w, more) => {
        w.runs[B][1] = laneRun('codex', B, { status: 'in_progress', conclusion: null });
        w.checkRuns[B] = [checkRun(4807, 'review-gate', B, ledgerText([]))];
        w.onWrite = () => {
          w.onWrite = null;
          w.checkRuns[B].push(...more(B));
        };
      },
      event,
      postedPending('waiting: Codex review'),
    ],
  ];
  for (const [name, setup, at, expected] of listings) {
    for (const more of [() => [], jobRuns]) {
      const w = make((x) => setup(x, more))();
      assert.deepEqual(outcome(w, gate(w, { event: at })), expected, `${name}, ${more === jobRuns ? 'with' : 'without'} the job runs`);
    }
  }
  // - Workflow runs as GitHub's reference types them: status a string or null, run_attempt and
  //   run_started_at optional. Each reads as an answer: a Claude run whose status is null hasn't
  //   finished; a Codex run without run_attempt matches no attempt's result, a lane error; and a
  //   Claude run without run_started_at, here with no comment of its own to find, passes.
  const statusless = make((w) => (w.runs[B][0] = laneRun('claude', B, { status: null, conclusion: null })))();
  assert.deepEqual(verdict(onlyWrite(gate(statusless, { event })).body), pending('waiting: Claude review'));
  const attemptless = make((w) => (w.runs[B][1] = less(laneRun('codex', B), 'run_attempt')))();
  assert.deepEqual(verdict(onlyWrite(gate(attemptless, { event })).body), done('failure', 'lane error: Codex left no readable result; re-run it'));
  const startless = make((w) => (w.runs[B][0] = less(laneRun('claude', B), 'run_started_at')))();
  assert.deepEqual(verdict(onlyWrite(gate(startless, { event })).body), CLEAN);
});

test('(n) a marked Codex comment and its run\'s artifact give the same ids', () => {
  const body = fixture('codex-review-p1.md');
  const review = body
    .split('\n')
    .filter((line) => !line.startsWith('### ') && !line.startsWith('<sub>'))
    .join('\n')
    .trim();
  const w = cleanWorld();
  w.runs[B][1] = laneRun('codex', B, { run_attempt: 2 });
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B, { run_attempt: 2, verdict_text: review });
  w.issueComments[7] = [comment(95, 'github-actions[bot]', `${body}\n<!-- review-gate run=902 attempt=2 head=${B} -->`)];
  const write = onlyWrite(gate(w));
  assert.deepEqual(ids(write.body), ['codex:902.2:0', 'codex:902.2:1']);
  assert.deepEqual(verdict(write.body), done('failure', 'open findings: 1'));
});

test("a comment carrying a Codex run's marker, posted before the run's own, can't hide the run's findings: the run's result replaces it, read with it or after a gate run recorded it", () => {
  // Every workflow's job token posts as github-actions[bot]: this comment puts a [P3] under run
  // 902's marker before the run's own comment, whose [P1] the run's result holds too.
  const marked = (id, review, at) =>
    comment(
      id,
      'github-actions[bot]',
      `### Codex review\n\n${review}\n\n<sub>Model: \`example-model\`</sub>\n<!-- review-gate run=902 attempt=1 head=${B} -->`,
      { created_at: at }
    );
  const own = '- [P1] Stop retrying on a 4xx reply — src/app.py:40-42\nVERDICT: REGRESSION';
  const forged = marked(50, '- [P3] Tidy a name — src/x.py:1\nVERDICT: CLEAN', '2026-12-10T17:01:00Z');
  const posted = (r) => writes(r).find((x) => x.method === 'POST').body;
  const p1 = (body) => {
    const f = entry(body, 'codex:902.1:0');
    assert.deepEqual([f.prio, f.blocking, f.text, f.first_head], [1, true, 'Stop retrying on a 4xx reply — src/app.py:40-42', B]);
  };
  // both comments and the run's result, read in one gate run
  const w = cleanWorld();
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B, { verdict_text: own });
  w.issueComments[7] = [forged, marked(51, own, '2026-12-10T17:09:00Z')];
  const r = gate(w, { event: runEvent(laneRun('codex', B)) });
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(required(w, B), done('failure', 'open findings: 1'));
  p1(posted(r));
  // a gate run reads the comment while the Codex run is still going, and records its [P3]; the
  // next one reads the run's own comment and result
  const v = cleanWorld();
  v.runs[B][1] = laneRun('codex', B, { status: 'in_progress', conclusion: null });
  v.issueComments[7] = [forged];
  const first = gate(v, { event: runEvent(laneRun('claude', B)) });
  assert.deepEqual(required(v, B), pending('waiting: Codex review'));
  assert.equal(entry(posted(first), 'codex:902.1:0').prio, 3);
  v.runs[B][1] = laneRun('codex', B);
  v.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B, { verdict_text: own });
  v.issueComments[7].push(marked(51, own, '2026-12-10T17:09:00Z'));
  const next = gate(v, { event: runEvent(laneRun('codex', B)) });
  assert.equal(next.code, 0, next.stderr);
  assert.deepEqual(required(v, B), done('failure', 'open findings: 1'));
  p1(posted(next));
});

test('(o) an artifact from an earlier attempt of the run, or otherwise not this run\'s, is a lane error', () => {
  const title = done('failure', 'lane error: Codex left no readable result; re-run it');
  const variants = {
    'an earlier attempt': { run_attempt: 1 },
    'another head': { head_sha: A },
    'another PR': { pr: 8 },
    'another run': { run_id: 999 },
    'a string PR number': { pr: '7' },
    'another schema': { schema: 2 },
    'another lane': { lane: 'claude' },
    'an error outcome': { outcome: 'error' },
  };
  for (const [name, over] of Object.entries(variants)) {
    const w = cleanWorld();
    w.runs[B][1] = laneRun('codex', B, { run_attempt: 2 });
    w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B, { run_attempt: 2, ...over });
    assert.deepEqual(verdict(onlyWrite(gate(w)).body), title, name);
  }
  // Claude's too: the core checks no run or attempt on a Claude result, so the gate must
  const stale = cleanWorld();
  stale.runs[B][0] = laneRun('claude', B, { run_attempt: 2 });
  stale.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { run_attempt: 1 });
  assert.deepEqual(
    verdict(onlyWrite(gate(stale)).body),
    done('failure', 'lane error: Claude left no readable result; re-run it'),
    "an earlier attempt's Claude result"
  );
  const broken = cleanWorld();
  broken.artifacts['902/review-gate-lane-codex'] = '{"schema": 1, "lane":';
  assert.deepEqual(verdict(onlyWrite(gate(broken)).body), title, 'unreadable JSON');
  const missing = cleanWorld();
  delete missing.artifacts['902/review-gate-lane-codex'];
  assert.deepEqual(verdict(onlyWrite(gate(missing)).body), title, 'no artifact');
  // a run that did not conclude success: a re-run repeats one that failed on its own findings
  const ranOut = (lane) => done('failure', `lane error: ${lane} run failed; re-run it if it crashed, or push a fix if it posted findings`);
  const failed = cleanWorld();
  failed.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  assert.deepEqual(verdict(onlyWrite(gate(failed)).body), ranOut('Codex'), 'a failed run');
  const cancelled = cleanWorld();
  cancelled.runs[B][0] = laneRun('claude', B, { conclusion: 'cancelled' });
  assert.deepEqual(verdict(onlyWrite(gate(cancelled)).body), ranOut('Claude'), 'a cancelled run');
  for (const conclusion of ['timed_out', 'startup_failure']) {
    const ended = cleanWorld();
    ended.runs[B][1] = laneRun('codex', B, { conclusion });
    assert.deepEqual(verdict(onlyWrite(gate(ended)).body), ranOut('Codex'), conclusion);
  }
  // any other conclusion but success is named: nothing failed, and no result came
  for (const conclusion of ['skipped', 'neutral', 'action_required', 'stale']) {
    const ended = cleanWorld();
    ended.runs[B][0] = laneRun('claude', B, { conclusion });
    const title = `lane error: Claude run concluded ${conclusion}, not success; see the run`;
    assert.deepEqual(verdict(onlyWrite(gate(ended)).body), done('failure', title), conclusion);
  }
  const running = cleanWorld();
  running.runs[B][1] = laneRun('codex', B, { status: 'in_progress', conclusion: null });
  assert.deepEqual(verdict(onlyWrite(gate(running)).body), pending('waiting: Codex review'), 'a running lane');
});

test('(o2) a newer run whose every job skipped reviewed nothing: the lane reads its newest run that did not', () => {
  // a fleet pull request taken from draft to ready got the ready_for_review run (902,
  // success) and, in the same second, a run whose payload still read draft (903): every job
  // skipped there, and its id is the higher
  const clean = done('success', 'clean: both reviews cleared bbbbbbb');
  const noop = cleanWorld();
  noop.runs[B].push(laneRun('codex', B, { id: 903, conclusion: 'skipped' }));
  assert.deepEqual(verdict(onlyWrite(gate(noop)).body), clean, 'a skipped run after a success');
  const claudeNoop = cleanWorld();
  claudeNoop.runs[B].push(laneRun('claude', B, { id: 904, conclusion: 'skipped' }));
  assert.deepEqual(verdict(onlyWrite(gate(claudeNoop)).body), clean, "Claude's too");
  // the run that did review still decides: a failure, or a run still going, stays what it is
  const failed = cleanWorld();
  failed.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  failed.runs[B].push(laneRun('codex', B, { id: 903, conclusion: 'skipped' }));
  assert.deepEqual(
    verdict(onlyWrite(gate(failed)).body),
    done('failure', 'lane error: Codex run failed; re-run it if it crashed, or push a fix if it posted findings'),
    'a skipped run after a failure'
  );
  const running = cleanWorld();
  running.runs[B][1] = laneRun('codex', B, { status: 'in_progress', conclusion: null });
  running.runs[B].push(laneRun('codex', B, { id: 903, conclusion: 'skipped' }));
  assert.deepEqual(verdict(onlyWrite(gate(running)).body), pending('waiting: Codex review'), 'a skipped run after a running one');
  // with no other run, a skipped one is still the lane's run, and still a lane error
  const only = cleanWorld();
  only.runs[B][1] = laneRun('codex', B, { conclusion: 'skipped' });
  only.runs[B].push(laneRun('codex', B, { id: 903, conclusion: 'skipped' }));
  assert.deepEqual(
    verdict(onlyWrite(gate(only)).body),
    done('failure', 'lane error: Codex run concluded skipped, not success; see the run'),
    'only skipped runs'
  );
});

test('(p) --due-out writes at most 20 findings per lane across the run\'s PRs', () => {
  const w = world({ prs: { 7: pr(7, B), 8: pr(8, C) }, open: [7, 8] });
  const many = (offset) => Array.from({ length: 15 }, (_, i) => finding(`claude:${offset + i}`));
  w.checkRuns[B] = [checkRun(801, 'review-gate', B, ledgerText(many(100)))];
  w.checkRuns[C] = [checkRun(802, 'review-gate', C, ledgerText(many(200), '2026-12-10T17:00:00.000Z', 8))];
  const dueOut = scratch();
  const r = gate(w, { event: sweepEvent(), dueOut });
  assert.equal(r.code, 0, r.stderr);
  const claude = JSON.parse(readFileSync(join(dueOut, 'due-claude.json'), 'utf8'));
  assert.deepEqual(claude.map((d) => [d.pr, d.head_sha, d.findings.length]), [[7, B, 15], [8, C, 5]]);
  assert.deepEqual(claude[1].findings.map((f) => f.id), ['claude:200', 'claude:201', 'claude:202', 'claude:203', 'claude:204']);
  assert.deepEqual(JSON.parse(readFileSync(join(dueOut, 'due-codex.json'), 'utf8')), []);
  assert.equal(r.stdout, 'recheck_claude=true\nrecheck_codex=false\n');
  // pending over runs that show a failure already: each head gets a run in progress, and the
  // failures are left as they are
  const waiting = 'waiting: re-check of 15 earlier finding(s)';
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null, x.body.output.title]), [
    ['POST', null, waiting],
    ['POST', null, waiting],
  ]);
  assert.deepEqual([required(w, B), required(w, C)], [pending(waiting), pending(waiting)]);
});

// --- what the required check shows ------------------------------------------------------

const passedText = ledgerText([], '2026-12-10T17:10:00.000Z');
const passedRun = (id) =>
  checkRun(id, 'review-gate', B, passedText, { conclusion: 'success', output: { title: 'clean: both reviews cleared bbbbbbb', summary: 'clean', text: passedText } });

// A review lane's re-run copies the gate's runs on the head into its own check suite, conclusion
// and output included, each under a new id, so a copy is the newest run, the one GitHub reads
// (the trial saw one 8 s after a re-run started). This copies one run as it stands now.
function laneCopy(w, id, sha = B) {
  const run = w.checkRuns[sha].find((r) => r.id === id);
  const copy = { ...structuredClone(run), id: Math.max(7000, ...Object.values(w.checkRuns).flat().map((r) => r.id + 1)) };
  w.checkRuns[sha].push(copy);
  return copy.id;
}

// The runs on the head that show a pass: a lane re-run's copy of any of them would be the newest.
const passing = (w, sha = B) => (w.checkRuns[sha] ?? []).filter((r) => r.status === 'completed' && r.conclusion === 'success').map((r) => r.id);

// A gh call that fails once, as the real gh fails after its three tries in an outage (makeGh).
function failOnce(w, re) {
  let failed = false;
  w.fail.push({ test: (line) => !failed && re.test(line) && (failed = true) });
}

// A gh call that fails from its n-th time on, as the real gh fails in an outage that lasts.
function failFrom(w, re, n) {
  let seen = 0;
  w.fail.push({ test: (line) => re.test(line) && ++seen >= n });
}

// What a success logs when it finds a newer run on its listing after its writes, and withdraws.
const WITHDRAWN =
  /^PR #7 at bbbbbbb: review-gate: success withdrawn: a newer run appeared on this commit while this gate run wrote it; the next gate run decides$/m;

test('a pending result over a completed run posts a new in_progress run, so the required check reads pending', () => {
  // a pass, then the PR turns draft
  const w = cleanWorld({ prs: { 7: pr(7, B, { draft: true }) } });
  w.checkRuns[B] = [passedRun(4501)];
  const r = gate(w);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 4501]]);
  assert.deepEqual(required(w, B), pending('waiting: draft'));
  // the older run shows failure, superseded, and both carry the new ledger
  assert.deepEqual([w.checkRuns[B][0].status, w.checkRuns[B][0].conclusion, w.checkRuns[B][0].output.title], ['completed', 'failure', SUPERSEDED]);
  assert.equal(w.checkRuns[B][1].output.text, w.checkRuns[B][0].output.text);
  assert.equal(readLedger(w.checkRuns[B][1].output.text).pr, 7);
  // the same through a hold, after a read fails: the new run carries the ledger the hold keeps
  const held = cleanWorld({ fail: [/issues\/7\/comments/] });
  held.checkRuns[B] = [passedRun(4502)];
  const h = gate(held);
  assert.equal(h.code, 1);
  assert.deepEqual(required(held, B), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.deepEqual(readLedger(held.checkRuns[B][1].output.text), readLedger(passedText));
  assert.equal(held.checkRuns[B][0].output.text, passedText);
  // a run already in progress is not written over: the result comes on a new run, and the
  // run in progress is superseded, so no gate run that listed it can pass the head through it
  const running = cleanWorld({ prs: { 7: pr(7, B, { draft: true }) } });
  running.checkRuns[B] = [checkRun(4503, 'review-gate', B, passedText, { status: 'in_progress', conclusion: null })];
  overCompleted(gate(running), 4503);
  assert.deepEqual(required(running, B), pending('waiting: draft'));
  // two pending results in a row add a run each, the earlier one superseded
  const twice = cleanWorld({ prs: { 7: pr(7, B, { draft: true }) } });
  twice.checkRuns[B] = [passedRun(4504)];
  gate(twice);
  overCompleted(gate(twice), 7000);
  assert.equal(twice.checkRuns[B].length, 3);
  assert.deepEqual(required(twice, B), pending('waiting: draft'));
  // then a pass is written on the newest run; the older ones keep the failure GitHub doesn't read
  twice.prs[7] = pr(7, B);
  assert.deepEqual(writes(gate(twice)).map((x) => [x.method, x.id]), [['PATCH', 7001]]);
  assert.deepEqual(twice.checkRuns[B].map((x) => x.conclusion), ['failure', 'failure', 'success']);
  assert.deepEqual(required(twice, B), done('success', 'clean: both reviews cleared bbbbbbb'));
});

test('a run in progress older than a completed one is no help: the newest is what GitHub reads, so a new one is posted', () => {
  const w = cleanWorld({ prs: { 7: pr(7, B, { draft: true }) } });
  w.checkRuns[B] = [checkRun(4511, 'review-gate', B, passedText, { status: 'in_progress', conclusion: null }), passedRun(4512)];
  const r = gate(w);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 4511], ['PATCH', 4512]]);
  assert.deepEqual(required(w, B), pending('waiting: draft'));
});

test('a pending result marks every older run that passed failure, superseded, so a lane re-run copying one never copies an old success', () => {
  // PR 7 passed at B twice, beside a passing run of PR 8, closed since; then PR 7 turns draft
  const w = cleanWorld({ prs: { 7: pr(7, B, { draft: true }), 8: pr(8, B, { state: 'closed' }) }, commitPulls: { [B]: [7, 8] } });
  w.checkRuns[B] = [checkRun(4530, 'review-gate', B, L8, { conclusion: 'success' }), passedRun(4531), passedRun(4532)];
  const r = gate(w);
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 4531], ['PATCH', 4532], ['PATCH', 4530]]);
  const shown = () => w.checkRuns[B].map((x) => [x.id, x.status, x.conclusion ?? null, x.output.title]);
  assert.deepEqual(shown(), [
    [4530, 'completed', 'failure', SUPERSEDED],
    [4531, 'completed', 'failure', SUPERSEDED],
    [4532, 'completed', 'failure', SUPERSEDED],
    [7000, 'in_progress', null, 'waiting: draft'],
  ]);
  assert.equal(w.checkRuns[B].some((x) => x.status === 'completed' && x.conclusion === 'success'), false);
  assert.deepEqual(required(w, B), pending('waiting: draft'));
  // each keeps its ledger: PR 8's run its own, PR 7's runs the new one
  assert.equal(w.checkRuns[B][0].output.text, L8);
  for (const x of w.checkRuns[B].slice(1)) assert.equal(readLedger(x.output.text).pr, 7);
  // a lane re-run copies the gate's completed runs into its own check suite, so a copy becomes
  // the newest run, the one GitHub reads: a failure now, never the old success
  w.checkRuns[B].push(...w.checkRuns[B].filter((x) => x.status === 'completed').map((x, i) => ({ ...x, id: 7001 + i })));
  assert.deepEqual(required(w, B), done('failure', SUPERSEDED));
  // a success is written on the newest run, a copy now, and on the run left in progress; the
  // older runs keep showing failure, which GitHub doesn't read
  w.prs[7] = pr(7, B);
  const passed = gate(w);
  assert.equal(passed.code, 0, passed.stderr);
  assert.deepEqual(writes(passed).map((x) => [x.method, x.id]), [['PATCH', 7000], ['PATCH', 7003]]);
  assert.deepEqual(w.checkRuns[B].map((x) => [x.id, x.conclusion]), [
    [4530, 'failure'],
    [4531, 'failure'],
    [4532, 'failure'],
    [7000, 'success'],
    [7001, 'failure'],
    [7002, 'failure'],
    [7003, 'success'],
  ]);
  assert.deepEqual(required(w, B), done('success', 'clean: both reviews cleared bbbbbbb'));
});

test('a failure over a newest run that completed with another conclusion posts a new run, so a gate run writing a success from an older listing reaches only older runs, and withdraws it on its listing after', () => {
  const lost = 'lane error: Codex run failed; re-run it if it crashed, or push a fix if it posted findings';
  const clean = done('success', 'clean: both reviews cleared bbbbbbb');
  const superseded = done('failure', SUPERSEDED);
  // PR 7 passed at B. A gate run that read both lanes clean writes success again; just before
  // its write lands, another gate run, which read the Codex run failed, writes its failure.
  // `copy`: a lane re-run copies run 4601 once the stale success has landed on it, before the
  // stale run lists the head's runs again (its third listing).
  const race = (copy) => {
    const w = cleanWorld();
    w.checkRuns[B] = [passedRun(4601)];
    let fresher = null;
    w.onWrite = () => {
      w.onWrite = null;
      w.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
      fresher = gate(w, { event: runEvent(w.runs[B][1]) });
      if (!copy) return;
      w.onList = (sha, count) => {
        if (sha === B && count === 3) {
          w.onList = null;
          laneCopy(w, 4601);
        }
      };
    };
    const stale = gate(w, { event: runEvent(laneRun('claude', B)) });
    return { w, fresher, stale };
  };
  const { w, fresher, stale } = race(false);
  assert.deepEqual(writes(fresher).map((x) => [x.method, x.id || null, x.body.conclusion]), [
    ['POST', null, 'failure'],
    ['PATCH', 4601, 'failure'],
  ]);
  // The stale success lands on the older run after the fresher run marked it. Listing the runs
  // again after it writes, the stale run finds the fresher run's, newer than any it listed
  // before, and marks the run it passed failure, superseded: no run shows a pass, so a lane
  // re-run's copy of any of them shows none.
  assert.deepEqual(writes(stale).map((x) => [x.method, x.id, verdict(x.body)]), [
    ['PATCH', 4601, clean],
    ['PATCH', 4601, superseded],
  ]);
  assert.match(stale.stderr, WITHDRAWN);
  assert.equal(stale.code, 0, stale.stderr);
  assert.deepEqual(required(w, B), done('failure', lost));
  assert.deepEqual(passing(w), []);
  // A lane re-run copies the stale pass after it lands and before that listing: the copy, the
  // newest run, is marked too.
  const copied = race(true);
  assert.deepEqual(writes(copied.stale).map((x) => [x.method, x.id, verdict(x.body)]), [
    ['PATCH', 4601, clean],
    ['PATCH', 4601, superseded],
    ['PATCH', 7001, superseded],
  ]);
  assert.deepEqual(required(copied.w, B), superseded);
  assert.deepEqual(passing(copied.w), []);
  // The other way round stays fail closed: a failure written from an older listing comes on a
  // new run, the newest, and shows until the next gate run.
  const back = cleanWorld();
  back.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  back.checkRuns[B] = [checkRun(4611, 'review-gate', B, passedText)];
  back.onWrite = () => {
    back.onWrite = null;
    back.runs[B][1] = laneRun('codex', B);
    const newer = gate(back, { event: runEvent(back.runs[B][1]) });
    assert.deepEqual(writes(newer).map((x) => [x.method, x.id, x.body.conclusion]), [['PATCH', 4611, 'success']]);
  };
  gate(back, { event: runEvent(laneRun('claude', B)) });
  assert.deepEqual(required(back, B), done('failure', lost));
});

// --- a stale success never covers a fresher result ------------------------------------------
//
// Two gate runs on head B: a stale one that read PR 7 passing, and a fresher one that read it
// failing, waiting or unreadable after something changed. B's newest run shows a pass, a run in
// progress or the fresher run's own result beforehand. The fresher run writes either between the
// stale run's first and last listing of B's runs, or between that last listing and the stale
// run's own write.

const CLEAN = done('success', 'clean: both reviews cleared bbbbbbb');
const LOST = 'lane error: Codex run failed; re-run it if it crashed, or push a fix if it posted findings';
const READ_FAILED = 'waiting: a GitHub read failed; the next gate run retries';
const STOOD_DOWN =
  /^PR #7 at bbbbbbb: review-gate: success not written: another gate run wrote this commit while this one read it; the next gate run decides$/m;
// A ledger stamped at the fake's own time: every gate run here stamps its ledger with it, so the
// ledger check can't tell which of two gate runs read later; only the runs' own record can.
const atNow = ledgerText([], NOW);
const showing = (id, v, text = atNow) =>
  checkRun(id, 'review-gate', B, text, { status: v.status, conclusion: v.conclusion, output: { title: v.title, summary: v.title, text } });

const FRESHER = {
  failure: { change: (w) => (w.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' })), shows: done('failure', LOST) },
  pending: { change: (w) => (w.prs[7] = pr(7, B, { draft: true })), shows: pending('waiting: draft') },
  hold: { change: (w) => w.fail.push(/issues\/7\/comments/), shows: pending(READ_FAILED) },
};
const STARTS = {
  'a pass': () => CLEAN,
  'a run in progress': () => pending('waiting: Codex review'),
  "the fresher run's own result": (kind) => FRESHER[kind].shows,
};
const WHEN = ['before its last listing', 'after its last listing'];

function race(kind, start, when) {
  const w = cleanWorld();
  w.checkRuns[B] = [showing(4700, start)];
  const out = { w, fresher: null };
  const fresher = () => {
    FRESHER[kind].change(w);
    out.fresher = gate(w, { event: runEvent(laneRun('codex', B)) });
    if (kind === 'hold') w.fail.pop();
  };
  if (when === WHEN[0]) {
    w.onList = (sha, count) => {
      if (sha === B && count === 2) {
        w.onList = null;
        fresher();
      }
    };
  } else {
    w.onWrite = () => {
      w.onWrite = null;
      fresher();
    };
  }
  out.stale = gate(w, { event: runEvent(laneRun('claude', B)) });
  return out;
}

for (const kind of Object.keys(FRESHER)) {
  for (const [name, startOf] of Object.entries(STARTS)) {
    for (const when of WHEN) {
      test(`a stale success never covers a fresher ${kind}: B's newest run shows ${name}, and the fresher run writes ${when} of the stale one`, () => {
        const start = startOf(kind);
        const { w, stale, fresher } = race(kind, start, when);
        // the fresher result comes on a new run; the run before it shows failure, unless it did
        const marked =
          start.status === 'completed' && start.conclusion === 'failure'
            ? []
            : [['PATCH', 4700, done('failure', kind === 'failure' && start.status === 'completed' ? LOST : SUPERSEDED)]];
        assert.deepEqual(writes(fresher).map((x) => [x.method, x.id || null, verdict(x.body)]), [['POST', null, FRESHER[kind].shows], ...marked]);
        if (when === WHEN[0]) {
          // the stale run's last listing shows the fresher run: it writes nothing
          assert.deepEqual(writes(stale), [], stale.stderr);
          assert.match(stale.stderr, STOOD_DOWN);
          assert.equal(stale.code, 0, stale.stderr);
        } else {
          // it listed B before the fresher run existed, so its success reaches only the run it
          // listed; its listing after the write shows the fresher run, and it withdraws the pass
          assert.deepEqual(writes(stale).map((x) => [x.method, x.id, verdict(x.body)]), [
            ['PATCH', 4700, CLEAN],
            ['PATCH', 4700, done('failure', SUPERSEDED)],
          ]);
          assert.match(stale.stderr, WITHDRAWN);
          assert.equal(stale.code, 0, stale.stderr);
        }
        assert.deepEqual(required(w, B), FRESHER[kind].shows);
        // no run shows a pass, so a lane re-run's copy of any of them shows none
        assert.deepEqual(passing(w), []);
        // a success read after that passes again, on the newest run (the failing read is undone)
        if (kind === 'failure') w.runs[B][1] = laneRun('codex', B);
        if (kind === 'pending') w.prs[7] = pr(7, B);
        assert.deepEqual(writes(gate(w)).map((x) => [x.method, x.id]), [['PATCH', 7000]]);
        assert.deepEqual(required(w, B), CLEAN);
      });
    }
  }
}

test("which gate run wrote last is read from GitHub's record of the runs, never a runner's clock: a fresher run whose clock is behind still stops a stale success", () => {
  const w = cleanWorld();
  w.checkRuns[B] = [passedRun(4720)];
  w.onList = (sha, count) => {
    if (sha === B && count === 2) {
      w.onList = null;
      w.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
      // its ledger says 17:05, earlier than the 17:10 of the one the stale run started from
      gate(w, { event: runEvent(w.runs[B][1]), now: '2026-12-10T17:05:00.000Z' });
    }
  };
  const stale = gate(w, { event: runEvent(laneRun('claude', B)) });
  assert.deepEqual(writes(stale), [], stale.stderr);
  assert.match(stale.stderr, STOOD_DOWN);
  assert.deepEqual(required(w, B), done('failure', LOST));
});

test('a success stands down also when the newest run changed without a new one: GitHub keeps no time a check run last changed, so what the listings show of it is compared', () => {
  const w = cleanWorld();
  w.checkRuns[B] = [showing(4750, pending('waiting: Codex review'))];
  w.onList = (sha, count) => {
    if (sha === B && count === 2) {
      w.onList = null;
      Object.assign(w.checkRuns[B][0], { status: 'completed', conclusion: 'failure', output: { title: LOST, summary: LOST, text: atNow } });
    }
  };
  const r = gate(w);
  assert.deepEqual(writes(r), [], r.stderr);
  assert.match(r.stderr, STOOD_DOWN);
  assert.deepEqual(required(w, B), done('failure', LOST));
  // the control: nothing changed, and the success is written
  const quiet = cleanWorld();
  quiet.checkRuns[B] = [showing(4751, pending('waiting: Codex review'))];
  assert.deepEqual(writes(gate(quiet)).map((x) => [x.method, x.id]), [['PATCH', 4751]]);
});

test('a success with no run of its own on the head creates one in progress, and passes it only if no other gate run created one meanwhile', () => {
  const w = cleanWorld();
  const r = gate(w);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null, verdict(x.body)]), [
    ['POST', null, pending(CHECKING)],
    ['PATCH', 7000, CLEAN],
  ]);
  // the run in progress names its PR, as every run the gate creates does
  assert.equal(readLedger(writes(r)[0].body.output.text).pr, 7);
  assert.deepEqual(required(w, B), CLEAN);
  // A fresher gate run posts its failure after this one last listed B and before this one creates
  // its run: this one's run is the newer, so it stays in progress and says why.
  const raced = cleanWorld();
  let fresher = null;
  raced.onWrite = () => {
    raced.onWrite = null;
    raced.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
    fresher = gate(raced, { event: runEvent(raced.runs[B][1]) });
  };
  const stale = gate(raced, { event: runEvent(laneRun('claude', B)) });
  assert.deepEqual(writes(fresher).map((x) => [x.method, verdict(x.body)]), [['POST', done('failure', LOST)]]);
  assert.deepEqual(writes(stale).map((x) => [x.method, x.id || null, verdict(x.body)]), [
    ['POST', null, pending(CHECKING)],
    ['PATCH', 7001, pending(CROSSED)],
  ]);
  assert.match(stale.stderr, /^PR #7 at bbbbbbb: review-gate: pending: waiting: another gate run wrote this commit meanwhile; the next gate run decides$/m);
  assert.equal(stale.code, 0, stale.stderr);
  assert.deepEqual(required(raced, B), pending(CROSSED));
  // A run created after this one's is newer than it: the success goes on this one's own run,
  // which GitHub no longer reads, and this run's listing after its writes shows the newer run,
  // so it withdraws that pass too.
  const later = cleanWorld();
  later.onList = (sha, count) => {
    if (sha === B && count === 3) {
      later.onList = null;
      later.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
      gate(later, { event: runEvent(later.runs[B][1]) });
    }
  };
  const s = gate(later, { event: runEvent(laneRun('claude', B)) });
  assert.deepEqual(writes(s).map((x) => [x.method, x.id || null, verdict(x.body)]), [
    ['POST', null, pending(CHECKING)],
    ['PATCH', 7000, CLEAN],
    ['PATCH', 7000, done('failure', SUPERSEDED)],
  ]);
  assert.match(s.stderr, WITHDRAWN);
  assert.deepEqual(required(later, B), done('failure', LOST));
  assert.deepEqual(passing(later), []);
  // This one lists B after creating its run and before a fresher gate run posts its failure,
  // which marks this one's run, still in progress, superseded; this one's pass then lands on it.
  // Its listing after the write shows the newer run, and it withdraws the pass.
  const crossed = cleanWorld();
  let writesSeen = 0;
  let newer = null;
  crossed.onWrite = () => {
    writesSeen += 1;
    if (writesSeen === 2) {
      crossed.onWrite = null;
      crossed.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
      newer = gate(crossed, { event: runEvent(crossed.runs[B][1]) });
    }
  };
  const c = gate(crossed, { event: runEvent(laneRun('claude', B)) });
  assert.deepEqual(writes(newer).map((x) => [x.method, x.id || null, verdict(x.body)]), [
    ['POST', null, done('failure', LOST)],
    ['PATCH', 7000, done('failure', SUPERSEDED)],
  ]);
  assert.deepEqual(writes(c).map((x) => [x.method, x.id || null, verdict(x.body)]), [
    ['POST', null, pending(CHECKING)],
    ['PATCH', 7000, CLEAN],
    ['PATCH', 7000, done('failure', SUPERSEDED)],
  ]);
  assert.match(c.stderr, WITHDRAWN);
  assert.deepEqual(required(crossed, B), done('failure', LOST));
  assert.deepEqual(passing(crossed), []);
});

test('a success that creates its run checks the whole range again after its writes: a run created before its own that no earlier listing showed withdraws the pass', () => {
  // GitHub numbered run 6999 before this gate run's own (7000), and the listing after the create
  // missed it (a listing that misses a just-created run); the one after the writes shows it.
  // When 6999 shows a pass, it is marked too.
  for (const [what, late, alsoMarked] of [
    ["another gate run's failure", () => showing(6999, done('failure', LOST)), []],
    ["a lane re-run's copy of an old pass", () => passedRun(6999), [['PATCH', 6999, done('failure', SUPERSEDED)]]],
  ]) {
    const w = cleanWorld();
    w.onList = (sha, count) => {
      if (sha === B && count === 4) {
        w.onList = null;
        w.checkRuns[B].push(late());
      }
    };
    const r = gate(w, { event: runEvent(laneRun('claude', B)) });
    assert.equal(r.code, 0, r.stderr);
    assert.deepEqual(
      writes(r).map((x) => [x.method, x.id || null, verdict(x.body)]),
      [['POST', null, pending(CHECKING)], ['PATCH', 7000, CLEAN], ['PATCH', 7000, done('failure', SUPERSEDED)], ...alsoMarked],
      what
    );
    assert.match(r.stderr, WITHDRAWN, what);
    assert.deepEqual(passing(w), [], what);
    assert.deepEqual(required(w, B), done('failure', SUPERSEDED), what);
  }
});

test('the reverse order stays fail closed: a failure read before a fresher success was written shows until the next gate run', () => {
  for (const when of WHEN) {
    const w = cleanWorld();
    w.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
    w.checkRuns[B] = [showing(4740, done('failure', LOST))];
    let fresher = null;
    const write = () => {
      w.runs[B][1] = laneRun('codex', B);
      fresher = gate(w, { event: runEvent(w.runs[B][1]) });
    };
    if (when === WHEN[0]) {
      w.onList = (sha, count) => {
        if (sha === B && count === 2) {
          w.onList = null;
          write();
        }
      };
    } else {
      w.onWrite = () => {
        w.onWrite = null;
        write();
      };
    }
    const stale = gate(w, { event: runEvent(laneRun('claude', B)) });
    assert.deepEqual(writes(fresher).map((x) => [x.method, x.id, verdict(x.body)]), [['PATCH', 4740, CLEAN]], when);
    assert.equal(writes(stale)[0].method, 'POST', when);
    assert.deepEqual(required(w, B), done('failure', LOST), when);
  }
});

test('a result that is not a success always comes on a new run; it marks the older runs not showing failure yet, and leaves none in progress', () => {
  const runs = () => [showing(4801, done('failure', LOST)), showing(4802, CLEAN), showing(4803, pending('waiting: Codex review'))];
  // a failure: the run that passed shows the failure; the run in progress is superseded
  const failed = cleanWorld();
  failed.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  failed.checkRuns[B] = runs();
  assert.deepEqual(writes(gate(failed)).map((x) => [x.method, x.id || null, verdict(x.body)]), [
    ['POST', null, done('failure', LOST)],
    ['PATCH', 4802, done('failure', LOST)],
    ['PATCH', 4803, done('failure', SUPERSEDED)],
  ]);
  // pending, and a hold: both superseded
  for (const [name, change, shows] of [
    ['pending', (w) => (w.prs[7] = pr(7, B, { draft: true })), pending('waiting: draft')],
    ['a hold', (w) => w.fail.push(/issues\/7\/comments/), pending(READ_FAILED)],
  ]) {
    const w = cleanWorld();
    change(w);
    w.checkRuns[B] = runs();
    assert.deepEqual(
      writes(gate(w)).map((x) => [x.method, x.id || null, verdict(x.body)]),
      [
        ['POST', null, shows],
        ['PATCH', 4802, done('failure', SUPERSEDED)],
        ['PATCH', 4803, done('failure', SUPERSEDED)],
      ],
      name
    );
    assert.deepEqual(w.checkRuns[B].filter((x) => x.status !== 'completed').map((x) => x.id), [7000], name);
  }
  // the newest run shows that very failure already: a new run all the same
  const same = cleanWorld();
  same.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  same.checkRuns[B] = [showing(4811, done('failure', LOST))];
  assert.deepEqual(writes(gate(same)).map((x) => [x.method, x.id || null]), [['POST', null]]);
  assert.deepEqual(required(same, B), done('failure', LOST));
});

test('over a head with 50 gate runs a success writes only the newest; a result that is not one posts its run and marks only the runs not showing failure yet', () => {
  const head = (newest) => {
    const w = cleanWorld();
    w.checkRuns[B] = [...Array.from({ length: 49 }, (_, i) => showing(5001 + i, done('failure', SUPERSEDED))), showing(5050, newest)];
    return w;
  };
  // a success: one write, and as many requests as over a head with one run
  const one = cleanWorld();
  one.checkRuns[B] = [showing(5050, done('failure', LOST))];
  const r1 = gate(one);
  const w = head(done('failure', LOST));
  const r = gate(w);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id]), [['PATCH', 5050]]);
  assert.equal(r.calls.length, r1.calls.length);
  assert.deepEqual(required(w, B), CLEAN);
  // pending: its own run, and the pass before it marked
  w.prs[7] = pr(7, B, { draft: true });
  assert.deepEqual(writes(gate(w)).map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 5050]]);
  // a failure: its own run, and the run in progress marked
  w.prs[7] = pr(7, B);
  w.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  assert.deepEqual(writes(gate(w)).map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 7000]]);
  // the same failure again: its own run only
  assert.deepEqual(writes(gate(w)).map((x) => [x.method, x.id || null]), [['POST', null]]);
  assert.deepEqual(required(w, B), done('failure', LOST));
  // 50 passes, as heads were left before such results marked the runs before them: a success
  // writes the newest; the first result that is not one marks all 50, once
  const passes = cleanWorld();
  passes.checkRuns[B] = Array.from({ length: 50 }, (_, i) => showing(5101 + i, CLEAN));
  assert.deepEqual(writes(gate(passes)).map((x) => [x.method, x.id]), [['PATCH', 5150]]);
  passes.prs[7] = pr(7, B, { draft: true });
  assert.equal(writes(gate(passes)).length, 51);
  assert.equal(writes(gate(passes)).length, 2);
});

// --- each writer lists the head's runs again after it writes -------------------------------
//
// PR 7 passed at B (run 4601); a gate run reads the Codex run failed. A lane re-run's copy of the
// old pass, made while that run writes, would be newer than its failure, the run GitHub reads.

function failedCodex() {
  const w = cleanWorld();
  w.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  w.checkRuns[B] = [passedRun(4601)];
  return w;
}
const MARK_4601 = /^api -X PATCH repos\/example\/app\/check-runs\/4601$/;

test('a result that is not a success lists the runs again after its writes and marks every other run still showing a pass, a copy a lane re-run made meanwhile included', () => {
  // the copy lands after the failure is posted and before 4601 is marked
  const w = failedCodex();
  let n = 0;
  w.onWrite = () => {
    n += 1;
    if (n === 2) {
      w.onWrite = null;
      laneCopy(w, 4601);
    }
  };
  const r = gate(w, { event: runEvent(w.runs[B][1]) });
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null, verdict(x.body)]), [
    ['POST', null, done('failure', LOST)],
    ['PATCH', 4601, done('failure', LOST)],
    ['PATCH', 7001, done('failure', SUPERSEDED)],
  ]);
  assert.deepEqual(passing(w), []);
  assert.deepEqual(required(w, B), done('failure', SUPERSEDED));
  // the copy keeps the ledger it was copied with: a mark never writes this run's ledger over another's
  assert.equal(w.checkRuns[B].find((x) => x.id === 7001).output.text, passedText);
  // its own run is never marked, whatever it shows by then
  const own = failedCodex();
  own.onList = (sha, count) => {
    if (sha === B && count === 3) {
      own.onList = null;
      Object.assign(own.checkRuns[B].find((x) => x.id === 7000), { conclusion: 'success' });
    }
  };
  assert.deepEqual(writes(gate(own, { event: runEvent(own.runs[B][1]) })).map((x) => [x.method, x.id || null]), [
    ['POST', null],
    ['PATCH', 4601],
  ]);
});

test('a mark that fails is tried again after that listing, so a lane re-run copies no pass; a mark that keeps failing fails the gate run and leaves the old pass', () => {
  const marks = (r) => writes(r).map((x) => [x.method, x.id || null, verdict(x.body)]);
  // the mark fails once (the real gh's three tries): the listing still shows 4601 passing
  const once = failedCodex();
  failOnce(once, MARK_4601);
  const r = gate(once, { event: runEvent(once.runs[B][1]) });
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(marks(r), [
    ['POST', null, done('failure', LOST)],
    ['PATCH', 4601, done('failure', LOST)],
    ['PATCH', 4601, done('failure', SUPERSEDED)],
  ]);
  assert.match(r.stderr, /^PR #7: check run 4601 could not be marked: gh: Bad Gateway \(HTTP 502\): api -X PATCH repos\/example\/app\/check-runs\/4601; it is tried again after the runs are listed again$/m);
  assert.deepEqual(passing(once), []);
  // a lane re-run that copies 4601 later copies the failure
  laneCopy(once, 4601);
  assert.deepEqual(required(once, B), done('failure', SUPERSEDED));
  // a copy made after the failed mark and before that listing is marked as well
  const early = failedCodex();
  failOnce(early, MARK_4601);
  early.onList = (sha, count) => {
    if (sha === B && count === 3) {
      early.onList = null;
      laneCopy(early, 4601);
    }
  };
  const e = gate(early, { event: runEvent(early.runs[B][1]) });
  assert.equal(e.code, 0, e.stderr);
  assert.deepEqual(marks(e), [
    ['POST', null, done('failure', LOST)],
    ['PATCH', 4601, done('failure', LOST)],
    ['PATCH', 4601, done('failure', SUPERSEDED)],
    ['PATCH', 7001, done('failure', SUPERSEDED)],
  ]);
  assert.deepEqual(passing(early), []);
  assert.deepEqual(required(early, B), done('failure', SUPERSEDED));
  // a failed mark of a run in progress is tried again too, so none is left spinning
  const spinning = failedCodex();
  spinning.checkRuns[B].push(showing(4602, pending('waiting: Codex review')));
  failOnce(spinning, /^api -X PATCH repos\/example\/app\/check-runs\/4602$/);
  const sp = gate(spinning, { event: runEvent(spinning.runs[B][1]) });
  assert.equal(sp.code, 0, sp.stderr);
  assert.deepEqual(marks(sp), [
    ['POST', null, done('failure', LOST)],
    ['PATCH', 4601, done('failure', LOST)],
    ['PATCH', 4602, done('failure', SUPERSEDED)],
    ['PATCH', 4602, done('failure', SUPERSEDED)],
  ]);
  assert.deepEqual(spinning.checkRuns[B].filter((x) => x.status !== 'completed').map((x) => x.id), []);
  // A mark that keeps failing: the gate run fails (exit 1, logged), and the old pass stays for a
  // lane re-run's copy to show until the gate's next run, as the header says.
  const stuck = failedCodex();
  stuck.fail.push(MARK_4601);
  const k = gate(stuck, { event: runEvent(stuck.runs[B][1]) });
  assert.equal(k.code, 1);
  assert.deepEqual(marks(k).map(([method, id]) => [method, id]), [
    ['POST', null],
    ['PATCH', 4601],
    ['PATCH', 4601],
  ]);
  assert.match(k.stderr, /^PR #7: gh: Bad Gateway \(HTTP 502\): api -X PATCH repos\/example\/app\/check-runs\/4601$/m);
  assert.deepEqual(passing(stuck), [4601]);
  assert.deepEqual(required(stuck, B), done('failure', LOST));
  // A mark that keeps failing stops no other: a copy made before that listing, the newest run,
  // the one GitHub reads, is marked all the same, and the gate run still fails.
  const both = failedCodex();
  both.fail.push(MARK_4601);
  both.onList = (sha, count) => {
    if (sha === B && count === 3) {
      both.onList = null;
      laneCopy(both, 4601);
    }
  };
  const bt = gate(both, { event: runEvent(both.runs[B][1]) });
  assert.equal(bt.code, 1);
  assert.deepEqual(marks(bt), [
    ['POST', null, done('failure', LOST)],
    ['PATCH', 4601, done('failure', LOST)],
    ['PATCH', 4601, done('failure', SUPERSEDED)],
    ['PATCH', 7001, done('failure', SUPERSEDED)],
  ]);
  assert.match(bt.stderr, /^PR #7: gh: Bad Gateway \(HTTP 502\): api -X PATCH repos\/example\/app\/check-runs\/4601$/m);
  assert.deepEqual(passing(both), [4601]);
  assert.deepEqual(required(both, B), done('failure', SUPERSEDED));
});

test('a result that is not a success keeps its due re-checks when its listing after the writes, or a mark after that listing, keeps failing; the gate run still fails', () => {
  // PR 7 waits on the re-check of an unmarked Codex [P1] comment's finding, as in (j).
  const waiting = () => {
    const w = cleanWorld();
    w.issueComments[7] = [comment(81, 'github-actions[bot]', fixture('codex-review-p1.md'))];
    return w;
  };
  // the head's listings fail from the third on, the one after this run's writes
  const listing = waiting();
  failFrom(listing, new RegExp(`commits/${B}/check-runs`), 3);
  // 4601, an old pass, can't be marked, before that listing or after it
  const mark = waiting();
  mark.checkRuns[B] = [passedRun(4601)];
  mark.fail.push(MARK_4601);
  for (const [what, w, failed] of [
    ['the listing', listing, /^PR #7: gh: Bad Gateway \(HTTP 502\): api --paginate --slurp repos\/example\/app\/commits\/b{40}\/check-runs\?/m],
    ['a mark', mark, /^PR #7: gh: Bad Gateway \(HTTP 502\): api -X PATCH repos\/example\/app\/check-runs\/4601$/m],
  ]) {
    const dueOut = scratch();
    const r = gate(w, { dueOut });
    assert.equal(r.code, 1, what);
    assert.match(r.stderr, failed, what);
    // the result is written all the same
    assert.deepEqual(required(w, B), pending('waiting: re-check of 1 earlier finding(s)'), what);
    // and the re-check it waits on goes out in this run
    const due = JSON.parse(readFileSync(join(dueOut, 'due-codex.json'), 'utf8'));
    assert.deepEqual(due.map((d) => [d.pr, d.head_sha, d.findings.map((f) => f.id)]), [[7, B, ['codex:c81:0']]], what);
    assert.match(r.stdout, /^recheck_codex=true$/m, what);
  }
});

test('a success that withdraws tries every mark, so a mark that keeps failing leaves no newer pass for GitHub to read', () => {
  // PR 7's success lands on 4601 again; a lane re-run copies 4601 before this run lists the
  // head's runs after its write, so it withdraws both passes, and the mark of 4601 keeps failing.
  const w = cleanWorld();
  w.checkRuns[B] = [passedRun(4601)];
  let patched = 0;
  w.fail.push({ test: (line) => MARK_4601.test(line) && ++patched > 1 });
  w.onList = (sha, count) => {
    if (sha === B && count === 3) {
      w.onList = null;
      laneCopy(w, 4601);
    }
  };
  const r = gate(w, { event: runEvent(laneRun('claude', B)) });
  assert.equal(r.code, 1);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id, verdict(x.body)]), [
    ['PATCH', 4601, CLEAN],
    ['PATCH', 4601, done('failure', SUPERSEDED)],
    ['PATCH', 7000, done('failure', SUPERSEDED)],
  ]);
  assert.match(r.stderr, /^PR #7: gh: Bad Gateway \(HTTP 502\): api -X PATCH repos\/example\/app\/check-runs\/4601$/m);
  assert.deepEqual(passing(w), [4601]);
  assert.deepEqual(required(w, B), done('failure', SUPERSEDED));
});

const PR_CHANGED =
  /^PR #7 at bbbbbbb: review-gate: success not written: the pull request's head, draft flag or base changed while this gate run read it; the next gate run decides$/m;

test('a success reads the pull request again after its last listing and stands down when its head, draft flag or base changed: a gate run that did all its work in between read fresher', () => {
  for (const [what, change] of [
    ['turned draft', (w) => (w.prs[7] = pr(7, B, { draft: true }))],
    ['retargeted', (w) => (w.prs[7] = pr(7, B, { base: { ref: 'release' } }))],
    ['pushed', (w) => (w.prs[7] = pr(7, C))],
  ]) {
    const w = cleanWorld();
    w.rules.release = w.rules.main;
    w.checkRuns[B] = [passedRun(4901)];
    // after this gate run reads the PR and before it first lists B's runs, the PR changes and
    // another gate run does all its work
    w.onList = (sha, count) => {
      if (sha === B && count === 1) {
        w.onList = null;
        change(w);
        gate(w, { event: runEvent(laneRun('codex', B)) });
      }
    };
    const stale = gate(w, { event: runEvent(laneRun('claude', B)) });
    assert.deepEqual(writes(stale), [], `${what}\n${stale.stderr}`);
    assert.match(stale.stderr, PR_CHANGED, what);
    assert.equal(stale.code, 0, what);
    if (what === 'turned draft') {
      // the fresher run's result stays the newest, and no run shows a pass
      assert.deepEqual(required(w, B), pending('waiting: draft'));
      assert.deepEqual(passing(w), []);
    }
  }
  // nothing changed: the success is written, the PR read twice; a failure reads it once
  const prReads = (r) => r.calls.filter((c) => c.args.includes(`repos/${REPO}/pulls/7`)).length;
  const quiet = cleanWorld();
  quiet.checkRuns[B] = [passedRun(4902)];
  const q = gate(quiet);
  assert.deepEqual(writes(q).map((x) => [x.method, x.id]), [['PATCH', 4902]]);
  assert.equal(prReads(q), 2);
  assert.equal(prReads(gate(failedCodex(), { event: runEvent(laneRun('codex', B, { conclusion: 'failure' })) })), 1);
});

test('a success in shadow mode lists the runs no more after its writes: that check passes everything, and a mark would show it failing', () => {
  const w = cleanWorld({ rules: { main: fixture('risk-paths-shadow.yml') } });
  w.checkRuns[B] = [checkRun(4950, 'review-gate (shadow)', B, ledgerText([]))];
  // a lane re-run's copy of the run, were the runs listed a third time, would be newer than any
  // the success was decided on
  w.onList = (sha, count) => {
    if (sha === B && count === 3) {
      w.onList = null;
      laneCopy(w, 4950);
    }
  };
  const r = gate(w);
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id, x.body.conclusion]), [['PATCH', 4950, 'success']]);
  assert.equal(r.calls.filter((c) => c.args.some((a) => a.includes(`commits/${B}/check-runs`))).length, 2);
  assert.equal(w.checkRuns[B].some((x) => x.conclusion === 'failure'), false);
});

test('a PR that changes other workflow or action files never passes: a would-be success needs Jonathan, naming them', () => {
  const judged = (files, over = {}) => {
    const w = cleanWorld(over);
    w.files[7] = files;
    return verdict(onlyWrite(gate(w)).body);
  };
  const needs = (shown) => done('failure', `needs Jonathan: changes workflow files (${shown}); clean: both reviews cleared bbbbbbb`);
  const clean = done('success', 'clean: both reviews cleared bbbbbbb');
  assert.deepEqual(judged([{ filename: '.github/workflows/new.yml', status: 'added' }]), needs('".github/workflows/new.yml"'));
  assert.deepEqual(judged([{ filename: '.github/actions/x/action.yml', status: 'added' }]), needs('".github/actions/x/action.yml"'));
  assert.deepEqual(judged([{ filename: 'ci/a.yml', status: 'renamed', previous_filename: '.github/workflows/a.yml' }]), needs('".github/workflows/a.yml"'));
  const three = ['.github/workflows/a.yml', 'src/app.py', '.github/actions/x/action.yml', '.github/workflows/b.yml'];
  assert.deepEqual(judged(three.map((filename) => ({ filename, status: 'modified' }))), needs('".github/workflows/a.yml", +2 more'));
  // a removed file and a mode-only change count like any other
  assert.deepEqual(judged([{ filename: '.github/workflows/old.yml', status: 'removed' }]), needs('".github/workflows/old.yml"'));
  const modeOnly = { filename: '.github/actions/x/run.sh', status: 'changed', additions: 0, deletions: 0, changes: 0 };
  assert.deepEqual(judged([modeOnly]), needs('".github/actions/x/run.sh"'));
  // so does a file or link put in place of either folder
  assert.deepEqual(judged([{ filename: '.github/workflows', status: 'added' }]), needs('".github/workflows"'));
  assert.deepEqual(judged([{ filename: '.github/actions', status: 'added' }]), needs('".github/actions"'));
  // a name that only begins like them is not one
  assert.deepEqual(judged([{ filename: '.github/workflows-old/x.yml', status: 'added' }]), clean);
  assert.deepEqual(judged([{ filename: '.github/actions.md', status: 'added' }]), clean);
  // with an open finding the failure is the one it was
  const open = cleanWorld();
  open.files[7] = [{ filename: '.github/workflows/new.yml', status: 'added' }];
  open.checkRuns[B] = [checkRun(4521, 'review-gate', B, ledgerText([finding('claude:11', { first_head: B })]))];
  assert.deepEqual(verdict(onlyWrite(gate(open)).body), done('failure', 'open findings: 1'));
  // only a path that starts with them: a folder of the same name elsewhere is no workflow file
  assert.deepEqual(judged([{ filename: 'docs/.github/workflows/x.yml', status: 'added' }]), clean);
  // the review workflows themselves keep their own rule
  assert.deepEqual(
    judged([{ filename: CONFIG.claude_workflow, status: 'modified' }]),
    done('failure', `needs Jonathan: changes review workflow files (${CONFIG.claude_workflow})`)
  );
});

test("Claude's docs_only skip passes only on a PR classify.mjs puts in class trivial", () => {
  const judged = (filename) => {
    const w = cleanWorld();
    w.files[7] = [{ filename, status: 'modified' }];
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { outcome: 'skipped', skip_reason: 'docs_only' });
    return verdict(onlyWrite(gate(w)).body);
  };
  assert.deepEqual(judged('src/app.py'), done('failure', 'needs Jonathan: Claude skipped review as docs only, but the change is class standard'));
  assert.deepEqual(judged('docs/guide.md'), done('success', 'skipped by design: Claude: docs_only'));
});

// --- the rest of the contract -----------------------------------------------------------

test('a title with a long path list is cut to 255 characters; the summary keeps it whole', () => {
  const long = (name) => `.github/workflows/${'very-long-directory-name/'.repeat(6)}${name}.yml`;
  const config = { ...CONFIG, gate_workflow: long('gate'), claude_workflow: long('claude'), codex_workflow: long('codex') };
  const w = world();
  w.files[7] = [
    { filename: config.gate_workflow, status: 'modified' },
    { filename: config.codex_workflow, status: 'renamed', previous_filename: config.claude_workflow },
  ];
  const write = onlyWrite(gate(w, { config }));
  const full = `needs Jonathan: changes review workflow files (${config.gate_workflow}, ${config.claude_workflow}, ${config.codex_workflow})`;
  assert.ok(full.length > 255);
  const { title, summary } = write.body.output;
  assert.ok(Buffer.byteLength(title) <= 255, `${Buffer.byteLength(title)} bytes`);
  assert.ok(title.endsWith('…'));
  assert.ok(full.startsWith(title.slice(0, -1)));
  assert.equal(summary.split('\n')[0], `\` ${full} \``);
  assert.equal(write.body.conclusion, 'failure');
});

test("a summary over 65,535 characters is cut and still ends with the scripts commit and the run's link", () => {
  const w = cleanWorld();
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { outcome: 'skipped', skip_reason: 'é'.repeat(40000) });
  const { title, summary } = onlyWrite(gate(w)).body.output;
  assert.ok(title.startsWith('lane error: Claude skipped (éé'));
  assert.ok(Buffer.byteLength(title) <= 255);
  assert.ok(Buffer.byteLength(summary) <= 65535, `${Buffer.byteLength(summary)} bytes`);
  assert.ok(summary.endsWith(`…\n\ngate scripts: 1234abc; gate run: ${RUN_URL}`));
});

test('a summary cut to fit ends at a whole row, so no code span in it is left open', () => {
  for (const size of [154, 156, 158, 160]) {
    const w = cleanWorld();
    const wide = '€'.repeat(size);
    const open = Array.from({ length: 50 }, (_, i) => finding(`codex:902.1:${i}`, { lane: 'codex', where: wide, text: wide, detail: wide, first_head: B }));
    w.checkRuns[B] = [checkRun(861, 'review-gate', B, ledgerText(open))];
    const { summary } = onlyWrite(gate(w)).body.output;
    assert.ok(Buffer.byteLength(summary) <= 65535, `${size}: ${Buffer.byteLength(summary)} bytes`);
    const rows = summary.split('\n').filter((line) => line.startsWith('| open'));
    assert.ok(rows.length > 30, `${size}: ${rows.length} rows`);
    for (const row of rows) assert.match(row, /^(?:\| [^|]* ){6}\|$/, `${size}`);
    assert.ok(summary.endsWith(`|\n…\n\ngate scripts: 1234abc; gate run: ${RUN_URL}`), `${size}: ${summary.slice(-200)}`);
  }
});

test('Claude found: its own run\'s comments on this head, from its start to two minutes past its end', () => {
  const claimingOne = (comments, ledger = []) => {
    const w = cleanWorld();
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 1 });
    w.reviewComments[7] = comments;
    if (ledger.length > 0) w.checkRuns[B] = [checkRun(861, 'review-gate', B, ledgerText(ledger))];
    return onlyWrite(gate(w)).body;
  };
  const cases = [
    ['2026-12-10T17:05:00Z', 'open findings: 1'],
    ['2026-12-10T17:11:30Z', 'open findings: 1'],
    ['2026-12-10T16:59:00Z', 'lane error: Claude claimed 1 findings, found 0'],
    ['2026-12-10T17:12:30Z', 'lane error: Claude claimed 1 findings, found 0'],
  ];
  for (const [at, title] of cases) {
    const body = claimingOne([
      reviewComment(41, { created_at: at }),
      reviewComment(42, { created_at: at, in_reply_to_id: 41, body: 'A reply is not a finding.' }),
    ]);
    assert.equal(body.output.title, title, at);
    assert.deepEqual(ids(body), ['claude:41']);
    assert.equal(entry(body, 'claude:41').where, 'src/app.py:30');
  }
  // a comment made on another head is not this run's, even inside the window (here one
  // already re-checked at this head, so it isn't due again)
  const elsewhere = claimingOne(
    [reviewComment(43, { original_commit_id: A, commit_id: A })],
    [finding('claude:43', { where: 'src/app.py:30', last_rechecked_head: B, rechecks: 1 })]
  );
  assert.equal(elsewhere.output.title, 'lane error: Claude claimed 1 findings, found 0');
  // a range comment names its first and last line
  const range = claimingOne([reviewComment(44, { original_start_line: 28, start_line: 28 })]);
  assert.equal(entry(range, 'claude:44').where, 'src/app.py:28-30');
});

test('a newer ledger posted at the head while the gate ran is read, with everything else, before posting', () => {
  const w = cleanWorld();
  w.checkRuns[B] = [checkRun(811, 'review-gate', B, ledgerText([]))];
  w.onList = (sha, count) => {
    if (sha === B && count === 2) w.checkRuns[B].push(checkRun(812, 'review-gate', B, ledgerText([finding('claude:55')], '2026-12-10T17:30:00.000Z')));
  };
  // the result comes on a new run, carrying the newer ledger; 811 and 812 show failure already
  const post = onlyWrite(gate(w));
  assert.equal(post.method, 'POST');
  assert.deepEqual(verdict(post.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.deepEqual(ids(post.body), ['claude:55']);
  assert.deepEqual(required(w, B), pending('waiting: re-check of 1 earlier finding(s)'));
});

test('a ledger that keeps changing under the gate is held pending after three tries', () => {
  const w = cleanWorld();
  const newer = (count) => ledgerText([finding(`claude:${count}`)], `2026-12-10T17:3${count}:00.000Z`);
  w.checkRuns[B] = [checkRun(821, 'review-gate', B, ledgerText([]))];
  w.onList = (sha, count) => {
    if (sha === B && count >= 2) w.checkRuns[B][0].output = { ...w.checkRuns[B][0].output, text: newer(count) };
  };
  const r = gate(w);
  const post = onlyWrite(r);
  assert.equal(post.method, 'POST');
  assert.deepEqual(verdict(post.body), pending('waiting: the ledger changed while the gate ran; the next gate run retries'));
  // the first listing, three re-reads, the hold's own and the one after its writes; 821 shows a
  // failure already, so the hold leaves it, and the ledger the last listing showed there, as
  // they are
  assert.equal(r.calls.filter((c) => c.args.some((a) => a.includes(`commits/${B}/check-runs`))).length, 6);
  assert.equal(w.checkRuns[B][0].output.text, newer(6));
  // the new run carries the ledger the last try read; ledgers merge by age, so it hides nothing newer
  assert.deepEqual(ids(post.body), ['claude:3']);
  assert.equal(r.code, 1);
});

test('a newer ledger posted while the gate ran sends it back to fresh reads, so a stale result never replaces a newer one', () => {
  const clean = done('success', 'clean: both reviews cleared bbbbbbb');
  // This run reads Codex still running; meanwhile another gate run, reading Codex done,
  // posts success with a newer ledger.
  const w = cleanWorld();
  w.runs[B][1] = laneRun('codex', B, { status: 'in_progress', conclusion: null });
  w.checkRuns[B] = [checkRun(4001, 'review-gate', B, ledgerText([]), { status: 'in_progress', conclusion: null })];
  w.onList = (sha, count) => {
    if (sha === B && count === 2) {
      w.runs[B][1] = laneRun('codex', B);
      const output = { title: clean.title, summary: clean.title, text: ledgerText([], '2026-12-10T17:59:00.000Z') };
      Object.assign(w.checkRuns[B][0], { status: 'completed', conclusion: 'success', output });
    }
  };
  const r = gate(w);
  const write = onlyWrite(r);
  assert.equal(write.id, 4001);
  assert.deepEqual(verdict(write.body), clean);
  // the lanes, the comments and the files were read again, not only the ledger
  for (const read of [`actions/runs?head_sha=${B}`, 'issues/7/comments', 'pulls/7/files']) {
    assert.equal(r.calls.filter((c) => c.args.some((a) => a.includes(read))).length, 2, read);
  }
  // The other way round: this run reads both lanes done; meanwhile Codex runs again on the
  // head and another gate run posts pending with a newer ledger.
  const back = cleanWorld();
  back.checkRuns[B] = [checkRun(4002, 'review-gate', B, ledgerText([]), { conclusion: 'success' })];
  back.onList = (sha, count) => {
    if (sha === B && count === 2) {
      back.runs[B].push(laneRun('codex', B, { id: 903, status: 'in_progress', conclusion: null }));
      const output = { title: 'waiting: Codex review', summary: 'waiting', text: ledgerText([], '2026-12-10T17:59:00.000Z') };
      Object.assign(back.checkRuns[B][0], { status: 'in_progress', conclusion: null, output });
    }
  };
  const [post] = overCompleted(gate(back), 4002);
  assert.deepEqual(verdict(post.body), pending('waiting: Codex review'));
});

test('a try that starts over reads the PR again: its draft flag, its head, or a read that fails', () => {
  const newer = ledgerText([], '2026-12-10T17:59:00.000Z');
  const racing = (change) => {
    const w = cleanWorld();
    w.checkRuns[B] = [checkRun(4101, 'review-gate', B, ledgerText([]), { conclusion: 'success' })];
    w.onList = (sha, count) => {
      if (sha === B && count === 2) {
        w.checkRuns[B][0].output = { ...w.checkRuns[B][0].output, text: newer };
        change(w);
      }
    };
    return w;
  };
  // the PR became a draft meanwhile
  const drafted = racing((w) => (w.prs[7] = pr(7, B, { draft: true })));
  assert.deepEqual(verdict(overCompleted(gate(drafted), 4101)[0].body), pending('waiting: draft'));
  assert.deepEqual(required(drafted, B), pending('waiting: draft'));
  // the PR moved on to C meanwhile: the next try gates C, and B is left as the other run left it
  const moved = racing((w) => (w.prs[7] = pr(7, C)));
  const write = onlyWrite(gate(moved));
  assert.equal(write.method, 'POST');
  assert.equal(write.body.head_sha, C);
  assert.deepEqual(verdict(write.body), pending('waiting: Claude review'));
  assert.equal(moved.checkRuns[B][0].output.text, newer);
  // the PR can't be read again: held pending, with the newer ledger kept
  const lost = racing((w) => w.fail.push(/pulls\/7$/));
  const r = gate(lost);
  const [held, kept] = overCompleted(r, 4101);
  assert.deepEqual(verdict(held.body), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.equal(kept.body.output.text, newer);
  assert.equal(r.code, 1);
});

// --- two open PRs on one head commit ---------------------------------------------------

const SHARED = "needs Jonathan: 2 open pull requests share this commit; the gate can't judge them apart";
// PR 8's gate check on head B: PR 8's ledger, with an open finding raised at B, and a failure.
const L8 = ledgerText([finding('claude:88', { first_head: B })], '2026-12-10T17:20:00.000Z', 8);
const run8 = (id = 3001) => checkRun(id, 'review-gate', B, L8, { output: { title: 'open findings: 1', summary: 'open findings: 1', text: L8 } });
const freshLedger = (number) => ({ v: 1, pr: number, updated_at: '1970-01-01T00:00:00.000Z', findings: [] });

test("two open PRs on one head: another PR's failing check never turns to success, and both fail closed", () => {
  // The review's reproduction: PR 7 gated at B, where PR 8's failing check sits.
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) }, open: [7, 8] });
  w.checkRuns[B] = [run8()];
  const r = gate(w, { event: runEvent(laneRun('codex', B), [7]) });
  // PR 7's gate: the failure on a new run; PR 8's check shows a failure already and keeps it.
  // Then PR 8's gate, which this run makes too, as PR 8 shares the head: a new run of its own.
  const all = writes(r);
  assert.deepEqual(all.map((x) => [x.method, x.id || null]), [['POST', null], ['POST', null]]);
  for (const x of all) assert.deepEqual(verdict(x.body), done('failure', SHARED));
  const [write, eight] = all;
  assert.deepEqual([write.body.name, write.body.head_sha], ['review-gate', B]);
  assert.match(write.body.output.summary, /#7, #8/);
  // with no earlier ledger, the empty one it started from, so the check names its PR
  assert.deepEqual(readLedger(write.body.output.text), freshLedger(7));
  assert.deepEqual(readLedger(eight.body.output.text), readLedger(L8));
  assert.deepEqual([w.checkRuns[B][0].conclusion, w.checkRuns[B][0].output.text], ['failure', L8]);
  assert.deepEqual(required(w, B), done('failure', SHARED));
  // PR 8 is read twice: by PR 7's gate, as GitHub listed no PR for the commit, then to gate it
  assert.equal(r.calls.filter((c) => c.args.some((a) => a.endsWith('/pulls/8'))).length, 2);
  // Both PRs in one event: each fails closed on a run of its own, keeping its own ledger.
  const both = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) }, open: [7, 8] });
  both.checkRuns[B] = [run8()];
  const both7and8 = writes(gate(both, { event: runEvent(laneRun('codex', B), [7, 8]) }));
  assert.deepEqual(both7and8.map((x) => [x.method, x.id || null]), [['POST', null], ['POST', null]]);
  for (const x of both7and8) assert.deepEqual(verdict(x.body), done('failure', SHARED));
  assert.equal(both.checkRuns[B][0].output.text, L8);
  assert.deepEqual(both.checkRuns[B].slice(1).map((x) => readLedger(x.output.text).pr), [7, 8]);
});

test("a PR GitHub lists for the head shares it with no gate check there yet; the shared-head failure keeps this PR's ledger", () => {
  const l7 = ledgerText([finding('claude:77', { first_head: B })]);
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) }, open: [7, 8], commitPulls: { [B]: [7, 8] } });
  w.checkRuns[B] = [checkRun(3003, 'review-gate', B, l7)];
  const r = gate(w);
  // PR 7's failure on a new run, carrying PR 7's ledger; PR 8, gated in the same run, posts its
  // own, naming PR 8. 3003 shows a failure already and keeps it.
  const [write, eight] = writes(r);
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null]), [['POST', null], ['POST', null]]);
  for (const x of writes(r)) assert.deepEqual(verdict(x.body), done('failure', SHARED));
  assert.deepEqual(readLedger(write.body.output.text), readLedger(l7));
  assert.equal(w.checkRuns[B][0].output.text, l7);
  assert.deepEqual(readLedger(eight.body.output.text), freshLedger(8));
  // PR 8 is read once, to gate it: listed for the commit, it needs no second read to share it
  assert.equal(r.calls.filter((c) => c.args.some((a) => a.endsWith('/pulls/8'))).length, 1);
});

test("the pull requests GitHub lists for a commit are read on every page, not GitHub's first 100 alone", () => {
  // 100 closed PRs that once had head B, listed before the open ones
  const closed = Array.from({ length: 100 }, (_, i) => 1001 + i);
  const listedFirst = (over) => {
    const w = cleanWorld(over);
    for (const n of closed) w.prs[n] = pr(n, B, { state: 'closed' });
    return w;
  };
  // PR 8, open on head B, is the 101st PR GitHub lists for it: the head is shared
  const shared = listedFirst({ prs: { 7: pr(7, B), 8: pr(8, B) }, commitPulls: { [B]: [...closed, 8] } });
  const r = gate(shared);
  assert.deepEqual(required(shared, B), done('failure', SHARED));
  assert.deepEqual(verdict(writes(r)[0].body), done('failure', SHARED));
  // a workflow_run event that names no PR: PR 7 is the 101st PR GitHub lists for its head commit
  const named = listedFirst({ commitPulls: { [B]: [...closed, 7] } });
  const e = gate(named, { event: runEvent(laneRun('codex', B), []) });
  assert.deepEqual(required(named, B), done('success', 'clean: both reviews cleared bbbbbbb'));
  assert.match(e.stderr, /PR #1100 is closed: not gated/);
});

test("a check run holding the ledger of a PR closed, moved off the head or unknown to GitHub keeps that ledger, and shows this PR's result when it is the newest", () => {
  // PR 8 moved on to C, or closed; GitHub still lists it for B as a commit it holds
  for (const eight of [pr(8, C), pr(8, B, { state: 'closed' })]) {
    const w = cleanWorld({ prs: { 7: pr(7, B), 8: eight }, commitPulls: { [B]: [7, 8] } });
    w.checkRuns[B] = [run8()];
    // PR 7 has no run of its own there: its success comes on a new run, the newest, and PR 8's
    // run keeps the failure it shows, which GitHub doesn't read
    const write = onlyWrite(gate(w));
    assert.equal(write.method, 'POST', eight.state);
    assert.deepEqual(verdict(write.body), done('success', 'clean: both reviews cleared bbbbbbb'));
    assert.equal(readLedger(write.body.output.text).pr, 7);
    assert.deepEqual([w.checkRuns[B][0].conclusion, w.checkRuns[B][0].output.text], ['failure', L8]);
    assert.deepEqual(required(w, B), done('success', 'clean: both reviews cleared bbbbbbb'));
    // PR 8's run the newest, over one of PR 7's: both show the success, each keeping its ledger
    const newer = cleanWorld({ prs: { 7: pr(7, B), 8: eight }, commitPulls: { [B]: [7, 8] } });
    const l7 = ledgerText([], '2026-12-10T17:10:00.000Z');
    newer.checkRuns[B] = [checkRun(2001, 'review-gate', B, l7), run8(3001)];
    const both = writes(gate(newer));
    assert.deepEqual(both.map((x) => [x.method, x.id]), [['PATCH', 2001], ['PATCH', 3001]], eight.state);
    for (const x of both) assert.deepEqual(verdict(x.body), done('success', 'clean: both reviews cleared bbbbbbb'));
    assert.equal(readLedger(both[0].body.output.text).pr, 7);
    assert.equal(both[1].body.output.text, L8);
    assert.deepEqual(required(newer, B), done('success', 'clean: both reviews cleared bbbbbbb'));
  }
  // a PR the ledger names that GitHub doesn't know (404) shares nothing either; one it can't
  // read holds, and its check is left as it was
  const l9 = ledgerText([], '2026-12-10T17:20:00.000Z', 9);
  const unknown = cleanWorld();
  unknown.checkRuns[B] = [checkRun(3009, 'review-gate', B, l9)];
  const u = onlyWrite(gate(unknown));
  assert.equal(u.method, 'POST');
  assert.deepEqual(verdict(u.body), done('success', 'clean: both reviews cleared bbbbbbb'));
  assert.equal(unknown.checkRuns[B][0].output.text, l9);
  const flaky = cleanWorld({ prs: { 7: pr(7, B), 9: pr(9, B) }, fail: [/pulls\/9$/] });
  flaky.checkRuns[B] = [checkRun(3009, 'review-gate', B, l9)];
  const r = gate(flaky);
  const held = onlyWrite(r);
  assert.equal(held.method, 'POST');
  assert.deepEqual(verdict(held.body), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.deepEqual([flaky.checkRuns[B][0].conclusion, flaky.checkRuns[B][0].output.text], ['failure', l9]);
  assert.equal(r.code, 1);
});

test("PRs 7 and 8 share a head and 8 closes: PR 7's next run replaces 8's failure with its own result; 8 reopening brings the shared-head failure back", () => {
  const l7 = ledgerText([], '2026-12-10T17:10:00.000Z');
  const failed = (id, text) => checkRun(id, 'review-gate', B, text, { output: { title: SHARED, summary: SHARED, text } });
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B, { state: 'closed' }) }, commitPulls: { [B]: [7, 8] } });
  w.checkRuns[B] = [failed(7001, l7), failed(3001, L8)];
  const next = writes(gate(w, { event: runEvent(laneRun('codex', B), [7]) }));
  // the success goes on the newest run, PR 7's own; PR 8's older run keeps the shared-head
  // failure, which GitHub doesn't read
  assert.deepEqual(next.map((x) => [x.method, x.id]), [['PATCH', 7001]]);
  assert.deepEqual(verdict(next[0].body), done('success', 'clean: both reviews cleared bbbbbbb'));
  assert.deepEqual([readLedger(w.checkRuns[B][0].output.text).pr, readLedger(w.checkRuns[B][0].output.text).updated_at], [7, NOW]);
  assert.deepEqual(required(w, B), done('success', 'clean: both reviews cleared bbbbbbb'));
  // PR 8's ledger stays on its check, for PR 8 to read if it comes back
  assert.deepEqual([w.checkRuns[B][1].conclusion, w.checkRuns[B][1].output.text], ['failure', L8]);
  // 8 reopens on B: its gate fails on the shared head on a new run, keeping its ledger, and
  // turns PR 7's success to the failure; then it gates PR 7, which fails too, on a new run
  // keeping its own ledger. The runs already showing a failure are left as they are.
  w.prs[8] = pr(8, B);
  const { before: _before, after: _after, ...reopened } = { ...syncEvent(A, B, 8), action: 'reopened' };
  const back = writes(gate(w, { event: reopened }));
  assert.deepEqual(back.map((x) => [x.method, x.id || null]), [
    ['POST', null],
    ['PATCH', 7001],
    ['POST', null],
  ]);
  for (const x of back) assert.deepEqual(verdict(x.body), done('failure', SHARED));
  assert.equal(w.checkRuns[B][1].output.text, L8);
  assert.deepEqual(w.checkRuns[B].map((x) => [x.id, readLedger(x.output.text).pr]), [[7001, 7], [3001, 8], [7002, 8], [7003, 7]]);
  assert.deepEqual(required(w, B), done('failure', SHARED));
});

test("PR 8 finds PR 7 on its head and writes the shared-head failure on 7's runs too, so a re-gate of 7 that can't read it leaves no success standing", () => {
  // PR 7 passed at B after PR 8's run there: 7's success is the newer run, the one GitHub reads
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) }, commitPulls: { [B]: [7, 8] }, fail: [/pulls\/7$/] });
  w.checkRuns[B] = [run8(3001), passedRun(7001)];
  const { before: _before, after: _after, ...opened } = { ...syncEvent(A, B, 8), action: 'opened' };
  const r = gate(w, { event: opened });
  assert.equal(r.code, 1, "PR 7's re-gate could not read it");
  assert.match(r.stderr, /PR #7: .*HTTP 502/);
  // 8's failure comes on a new run: a gate of 7 that listed the runs before these writes and
  // writes its success after them reaches only 7001. 7's success turns to the failure too;
  // 3001 shows a failure already and is left as it is.
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 7001]]);
  assert.deepEqual(required(w, B), done('failure', SHARED));
  // each run keeps its own PR's ledger; the new one is PR 8's
  assert.deepEqual(w.checkRuns[B].map((x) => [x.id, x.conclusion, x.output.title, x.output.text]), [
    [3001, 'failure', 'open findings: 1', L8],
    [7001, 'failure', SHARED, passedText],
    [7002, 'failure', SHARED, w.checkRuns[B][2].output.text],
  ]);
  assert.equal(readLedger(w.checkRuns[B][2].output.text).pr, 8);
});

test("PR 8 reopens on the head after PR 7's gate read it closed: 7 reads it again before writing, and both PRs fail on the shared head", () => {
  const l7 = ledgerText([], '2026-12-10T17:10:00.000Z');
  const failed = (id, text) => checkRun(id, 'review-gate', B, text, { output: { title: SHARED, summary: SHARED, text } });
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B, { state: 'closed' }) }, commitPulls: { [B]: [7, 8] } });
  w.checkRuns[B] = [failed(7001, l7), failed(3001, L8)];
  // PR 8 reopens on B while PR 7's gate computes: after the check that PR 8 was closed
  w.onList = (sha, count) => {
    if (sha === B && count === 2) w.prs[8] = pr(8, B);
  };
  const r = gate(w, { event: runEvent(laneRun('codex', B), [7]) });
  assert.equal(r.code, 0, r.stderr);
  // each PR's failure on a new run of its own; the older runs show it already
  assert.deepEqual(w.checkRuns[B].map((x) => [x.id, x.conclusion, x.output.title, readLedger(x.output.text).pr]), [
    [7001, 'failure', SHARED, 7],
    [3001, 'failure', SHARED, 8],
    [7002, 'failure', SHARED, 7],
    [7003, 'failure', SHARED, 8],
  ]);
  assert.equal(w.checkRuns[B][1].output.text, L8);
  assert.deepEqual(required(w, B), done('failure', SHARED));
  // no write ever turned PR 8's run to success
  assert.ok(writes(r).every((x) => x.body.conclusion === 'failure'), JSON.stringify(writes(r).map((x) => [x.id, x.body.conclusion])));
  // PR 8 was read again right before PR 7's result would have been written on its run
  assert.ok(r.calls.filter((c) => c.args.some((a) => a.endsWith('/pulls/8'))).length >= 1);
});

test('a PR that left the head is read again only before a success: a failure or a pending result is written without that read', () => {
  // PR 8 left head B (closed), and a read of it now fails
  const left = (prs = {}) => {
    const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B, { state: 'closed' }), ...prs }, commitPulls: { [B]: [7, 8] } });
    w.checkRuns[B] = [run8(3201)];
    w.fail.push(/pulls\/8$/);
    return w;
  };
  const reads8 = (r) => r.calls.filter((c) => c.args.some((a) => a.endsWith('/pulls/8'))).length;
  const failed = left();
  failed.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
  const f = gate(failed);
  assert.equal(reads8(f), 0, 'a failure');
  assert.deepEqual(required(failed, B), done('failure', 'lane error: Codex run failed; re-run it if it crashed, or push a fix if it posted findings'));
  const drafted = left({ 7: pr(7, B, { draft: true }) });
  assert.equal(reads8(gate(drafted)), 0, 'a pending result');
  assert.deepEqual(required(drafted, B), pending('waiting: draft'));
  // a success reads it again, and a read that fails holds
  const clean = left();
  const c = gate(clean);
  assert.equal(reads8(c), 1, 'a success');
  assert.deepEqual(required(clean, B), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.equal(c.code, 1);
});

test("a result that is not a success marks every other run of its name still showing a pass, whoever's ledger it holds, also when its try ended before it read which PRs left the head", () => {
  // PR 9 shared head B with PR 7 and closed. PR 7's success passed its own run 4601 and PR 9's
  // 4700, the newest. PR 7's next result is not a success and comes before the read of the PRs
  // on the head: a config error, or a hold when that read fails. A lane re-run's copy of 4700
  // would otherwise bring the old pass back over it.
  const L9 = ledgerText([], '2026-12-10T17:20:00.000Z', 9);
  const passedBoth = () => {
    const w = cleanWorld({ prs: { 7: pr(7, B), 9: pr(9, B, { state: 'closed' }) } });
    w.checkRuns[B] = [checkRun(4601, 'review-gate', B, ledgerText([])), checkRun(4700, 'review-gate', B, L9)];
    const s = gate(w, { event: runEvent(laneRun('claude', B)) });
    assert.deepEqual(writes(s).map((x) => [x.method, x.id]), [['PATCH', 4601], ['PATCH', 4700]], s.stderr);
    assert.deepEqual(passing(w), [4601, 4700]);
    return w;
  };
  const BROKEN = "config error: .github/risk-paths.yml on main doesn't parse";
  const broken = passedBoth();
  broken.rules.main = fixture('risk-paths-broken.yml');
  const held = passedBoth();
  held.fail.push(new RegExp(`commits/${B}/pulls`));
  for (const [what, w, code, shown, own4601] of [
    ['a config error', broken, 0, done('failure', BROKEN), done('failure', BROKEN)],
    ['a hold', held, 1, pending(READ_FAILED), done('failure', SUPERSEDED)],
  ]) {
    const r = gate(w, { event: runEvent(laneRun('codex', B)) });
    assert.equal(r.code, code, what);
    assert.deepEqual(required(w, B), shown, what);
    assert.deepEqual(passing(w), [], what);
    // 4700 is marked after the listing that follows this run's writes, and keeps PR 9's ledger
    assert.deepEqual(
      writes(r).map((x) => [x.method, x.id || null, verdict(x.body)]),
      [['POST', null, shown], ['PATCH', 4601, own4601], ['PATCH', 4700, done('failure', SUPERSEDED)]],
      what
    );
    assert.equal(w.checkRuns[B].find((x) => x.id === 4700).output.text, L9, what);
    // a lane re-run's copy of 4700 now copies a failure
    laneCopy(w, 4700);
    assert.deepEqual(required(w, B), done('failure', SUPERSEDED), what);
  }
});

test("another open PR's check landing on the head while the gate ran sends it back, so it sees the shared head", () => {
  const w = cleanWorld();
  const l7 = ledgerText([]);
  w.checkRuns[B] = [checkRun(3101, 'review-gate', B, l7, { conclusion: 'success' })];
  w.onList = (sha, count) => {
    if (sha === B && count === 2) {
      w.prs[8] = pr(8, B);
      w.checkRuns[B].push(run8(3102));
    }
  };
  const all = writes(gate(w));
  // PR 7's gate posts its failure and turns its success to it; then PR 8's, gated in the same
  // run, posts its own. Each keeps its ledger; PR 8's run shows a failure already.
  assert.deepEqual(all.map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 3101], ['POST', null]]);
  for (const x of all) assert.deepEqual(verdict(x.body), done('failure', SHARED));
  assert.deepEqual(readLedger(all[0].body.output.text), readLedger(l7));
  assert.equal(all[1].body.output.text, l7);
  assert.deepEqual(readLedger(all[2].body.output.text), readLedger(L8));
  assert.deepEqual([w.checkRuns[B][1].conclusion, w.checkRuns[B][1].output.text], ['failure', L8]);
  assert.deepEqual(required(w, B), done('failure', SHARED));
});

test('a PR that finds its head shared gates the other open PRs on it in the same run, so an older success there turns to the shared-head failure', () => {
  // PR 8 opens on PR 7's head, which had passed: only PR 8's event comes
  const passed = ledgerText([], '2026-12-10T17:10:00.000Z');
  const clean = { title: 'clean: both reviews cleared bbbbbbb', summary: 'clean', text: passed };
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) }, commitPulls: { [B]: [7, 8] } });
  w.checkRuns[B] = [checkRun(7101, 'review-gate', B, passed, { conclusion: 'success', output: clean })];
  const { before: _before, after: _after, ...opened } = { ...syncEvent(A, B, 8), action: 'opened' };
  const all = writes(gate(w, { event: opened }));
  // PR 8's gate posts its failure and turns PR 7's success to it; then PR 7's gate posts its own
  assert.deepEqual(all.map((x) => [x.method, x.id || null]), [['POST', null], ['PATCH', 7101], ['POST', null]]);
  for (const x of all) assert.deepEqual(verdict(x.body), done('failure', SHARED));
  assert.equal(readLedger(all[0].body.output.text).pr, 8);
  assert.equal(readLedger(all[2].body.output.text).pr, 7);
  assert.equal(w.checkRuns[B][0].output.text, passed);
  assert.deepEqual(required(w, B), done('failure', SHARED));
  // One event for both, PR 7 gated first, before GitHub lists the commit's PRs: PR 7 passes on
  // a run it creates, then PR 8 finds the share and PR 7 is gated again.
  const lag = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) } });
  const r = gate(lag, { event: runEvent(laneRun('codex', B), [7, 8]) });
  assert.deepEqual(
    writes(r).map((x) => [x.method, verdict(x.body).conclusion]),
    [['POST', null], ['PATCH', 'success'], ['POST', 'failure'], ['PATCH', 'failure'], ['POST', 'failure']]
  );
  assert.deepEqual(
    lag.checkRuns[B].map((x) => [readLedger(x.output.text).pr, x.conclusion, x.output.title]),
    [[7, 'failure', SHARED], [8, 'failure', SHARED], [7, 'failure', SHARED]]
  );
  // A PR is gated again once at most: PR 8 can't be read, and both PRs sharing its head name it
  const three = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B), 9: pr(9, B) }, commitPulls: { [B]: [7, 8, 9] }, fail: [/pulls\/8$/] });
  const t = gate(three, { event: runEvent(laneRun('codex', B), [8, 7]) });
  assert.equal(t.calls.filter((c) => c.args.some((a) => a.endsWith('/pulls/8'))).length, 2);
  assert.deepEqual(three.checkRuns[B].map((x) => readLedger(x.output.text).pr), [7, 9]);
  assert.equal(t.code, 1);
  // Findings come due from a PR's last gating: PR 7's first gating has a re-check due, its
  // second the shared-head failure, which has none.
  const due = world({ prs: { 7: pr(7, C), 8: pr(8, C) } });
  due.commits[7] = [commit(B), commit(C)];
  due.checkRuns[B] = [checkRun(331, 'review-gate', B, ledgerText([finding('claude:21', { first_head: B })]))];
  const dueOut = scratch();
  const d = gate(due, { event: runEvent(laneRun('codex', C), [7, 8]), dueOut });
  // PR 7's run in progress is superseded when PR 8 posts the shared-head failure
  assert.deepEqual(
    writes(d).map((x) => [x.method, x.body.output.title]),
    [['POST', 'waiting: re-check of 1 earlier finding(s)'], ['POST', SHARED], ['PATCH', SUPERSEDED], ['POST', SHARED]]
  );
  assert.deepEqual(JSON.parse(readFileSync(join(dueOut, 'due-claude.json'), 'utf8')), []);
  assert.match(d.stdout, /^recheck_claude=false$/m);
});

test('a PR sharing the head that comes later in the queue is gated there, once; a budget stop that cuts it leaves the shared-head failure showing', () => {
  // GitHub lists both PRs on B, so PR 7's gating finds PR 8, which the event names next
  const both = () => cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) }, commitPulls: { [B]: [7, 8] } });
  const w = both();
  const r = gate(w, { event: runEvent(laneRun('codex', B), [7, 8]) });
  assert.equal(r.code, 0, r.stderr);
  // PR 7 posts its run; PR 8 posts its own, and 7's shows the failure already; 8 is not gated
  // again as a follow-up
  assert.deepEqual(writes(r).map((x) => [x.method, x.id || null]), [['POST', null], ['POST', null]]);
  assert.deepEqual(
    w.checkRuns[B].map((x) => [readLedger(x.output.text).pr, x.conclusion, x.output.title]),
    [[7, 'failure', SHARED], [8, 'failure', SHARED]]
  );
  // a budget stop before PR 8 cuts it, and the head it shares with PR 7 reads the failure all the same
  const cut = both();
  cut.rateRemaining = 0;
  const c = gate(cut, { event: runEvent(laneRun('codex', B), [7, 8]) });
  assert.equal(c.code, 0, c.stderr);
  assert.match(c.stderr, /request budget low: .*not gating #8 in this run/);
  assert.equal(writes(c).length, 1);
  assert.deepEqual(required(cut, B), { status: 'completed', conclusion: 'failure', title: SHARED });
});

test('every check run the gate posts names its PR, so another PR on the head never takes it for its own; the name hides no earlier ledger', () => {
  // a config error, posted before any ledger is read
  const broken = world({ rules: { main: fixture('risk-paths-broken.yml') } });
  assert.deepEqual(readLedger(onlyWrite(gate(broken)).body.output.text), freshLedger(7));
  // PR 8's base branch has rules that don't parse, and GitHub doesn't list PR 8 for the commit
  // yet: PR 8's config error names PR 8, so PR 7's gate finds the shared head instead of
  // turning PR 8's failure to success.
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B, { base: { ref: 'release-1' } }) } });
  w.rules['release-1'] = fixture('risk-paths-broken.yml');
  gate(w, { event: runEvent(laneRun('codex', B), [8]) });
  gate(w, { event: runEvent(laneRun('codex', B), [7]) });
  // PR 7's gate gates PR 8 too, which posts its config error again on a new run
  assert.deepEqual(
    w.checkRuns[B].map((x) => [readLedger(x.output.text)?.pr ?? null, x.conclusion, x.output.title]),
    [
      [8, 'failure', "config error: .github/risk-paths.yml on release-1 doesn't parse"],
      [7, 'failure', SHARED],
      [8, 'failure', "config error: .github/risk-paths.yml on release-1 doesn't parse"],
    ]
  );
  // A run that only names its PR stands in for no ledger: the one on an earlier commit is
  // still carried to the head.
  const moved = world({ prs: { 7: pr(7, C) } });
  moved.commits[7] = [commit(B), commit(C)];
  moved.checkRuns[B] = [checkRun(321, 'review-gate', B, ledgerText([finding('claude:21', { first_head: B })]))];
  moved.checkRuns[C] = [checkRun(322, 'review-gate', C, writeLedger(freshLedger(7)), { status: 'in_progress', conclusion: null })];
  // the pending result on a new run; the run in progress is superseded
  const [write] = overCompleted(gate(moved, { event: runEvent(laneRun('codex', C)) }), 322);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.deepEqual(ids(write.body), ['claude:21']);
});

test('a re-check result applies only to its own PR; a failed or doubled one fails the lane', () => {
  const setup = (files) => {
    const w = cleanWorld();
    w.checkRuns[B] = [checkRun(831, 'review-gate', B, ledgerText([finding('claude:61')]))];
    const dir = scratch();
    for (const [name, content] of Object.entries(files)) writeFileSync(join(dir, name), content);
    return { w, dir };
  };
  const run = (status, evidence) => ({ status, remedy_asked: 'stop retrying', evidence });
  const result = (number, status) => ({
    schema: 1,
    pr: number,
    lane: 'claude',
    head_sha: B,
    results: [{ id: 'claude:61', runs: [run(status, 'the loop now stops'), run(status, 'retry ends on 4xx')] }],
  });
  const ok = setup({ 'recheck-claude.json': JSON.stringify([result(8, 'not_fixed'), result(7, 'fixed')]) });
  const write = onlyWrite(gate(ok.w, { rechecks: ok.dir }));
  assert.deepEqual(verdict(write.body), done('success', 'clean: both reviews cleared bbbbbbb'));
  const f = entry(write.body, 'claude:61');
  assert.deepEqual([f.state, f.closed_head, f.evidence], ['closed', B, 'the loop now stops | retry ends on 4xx']);
  const failedTitle = done('failure', 'lane error: Claude re-check failed; the next gate run retries');
  const marker = setup({ 'recheck-claude.failed': '' });
  assert.deepEqual(verdict(onlyWrite(gate(marker.w, { rechecks: marker.dir })).body), failedTitle);
  const doubled = setup({ 'recheck-claude.json': JSON.stringify([result(7, 'fixed'), result(7, 'fixed')]) });
  assert.deepEqual(verdict(onlyWrite(gate(doubled.w, { rechecks: doubled.dir })).body), failedTitle);
  const garbled = setup({ 'recheck-claude.json': '{"pr": 7' });
  assert.deepEqual(verdict(onlyWrite(gate(garbled.w, { rechecks: garbled.dir })).body), failedTitle);
});

test('a dependency-bot PR passes at once only when every commit is the bot\'s own', () => {
  const bot = (sha, over = {}) =>
    commit(sha, { author: { login: 'dependabot[bot]' }, committer: { login: 'web-flow' }, commit: { verification: { verified: true } }, ...over });
  const cases = [
    ['all verified bot commits', [bot(B)], done('success', 'skipped by design: dependency bot')],
    ['a renovate committer', [bot(B, { committer: { login: 'renovate[bot]' } })], done('success', 'skipped by design: dependency bot')],
    ['an unverified commit', [bot(A), bot(B, { commit: { verification: { verified: false } } })], pending('waiting: Claude review')],
    ['a person committing', [bot(B, { committer: { login: 'someone' } })], pending('waiting: Claude review')],
    ['an unmapped author', [bot(B, { author: null })], pending('waiting: Claude review')],
    ['no commits listed', [], pending('waiting: Claude review')],
  ];
  for (const [name, commits, expected] of cases) {
    const w = world({ prs: { 7: pr(7, B, { user: { login: 'dependabot[bot]' } }) } });
    w.commits[7] = commits;
    assert.deepEqual(verdict(onlyWrite(gate(w)).body), expected, name);
  }
  const person = world();
  person.commits[7] = [bot(B)];
  assert.deepEqual(verdict(onlyWrite(gate(person)).body), pending('waiting: Claude review'), 'opened by a person');
});

// A Codex caller whose pull_request trigger ends with `filter`; `preamble` goes above `on:`.
function codexCaller(filter, preamble = '') {
  return (
    `name: PR Codex Review\n${preamble}on:\n  pull_request:\n    types: [opened, synchronize, reopened, ready_for_review]\n` +
    `${filter}jobs:\n  review:\n    uses: ./.github/workflows/codex-review.yml\n`
  );
}

test("Codex is expected for its classes, never on a draft, and as its caller's path filter on the base branch lets the paths through", () => {
  const claudeOnly = (files, { config = CONFIG, caller, over = {}, fail = [] } = {}) => {
    const w = world({ prs: { 7: pr(7, B, over) }, fail });
    if (caller !== undefined) w.codex.main = caller;
    w.files[7] = files.map((filename) => ({ filename, status: 'modified' }));
    w.runs[B] = [laneRun('claude', B)];
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B);
    const r = gate(w, { config });
    return { r, verdict: verdict(onlyWrite(r).body) };
  };
  const skipped = (why) => done('success', `skipped by design: Codex: ${why}`);
  const waiting = pending('waiting: Codex review');
  const srcIgnored = '    paths-ignore:\n      - "src/**"\n      - "!src/lib/**"\n';
  // the class decides first, with no read of the caller
  const trivial = claudeOnly(['docs/guide.md'], { caller: codexCaller(srcIgnored) });
  assert.deepEqual(trivial.verdict, skipped('not run for class trivial'));
  assert.ok(!touched(trivial.r, 'pr-codex-review.yml'));
  assert.deepEqual(claudeOnly(['src/app.py'], { caller: codexCaller(srcIgnored), over: { draft: true } }).verdict, pending('waiting: draft'));
  // paths-ignore skips Codex when it covers every path, the last matching pattern deciding
  assert.deepEqual(claudeOnly(['src/app.py'], { caller: codexCaller(srcIgnored) }).verdict, skipped('paths-ignore covers every changed path'));
  assert.deepEqual(claudeOnly(['src/app.py', 'src/lib/util.py'], { caller: codexCaller(srcIgnored) }).verdict, waiting);
  // ... matching a dotfile, as codex-gate.mjs matches (dot: true)
  const allSrc = codexCaller('    paths-ignore: ["src/**"]\n');
  assert.deepEqual(claudeOnly(['src/.eslintrc'], { caller: allSrc }).verdict, skipped('paths-ignore covers every changed path'));
  // paths skips Codex when it matches no path
  const libOnly = codexCaller('    paths:\n      - "src/lib/**"\n');
  assert.deepEqual(claudeOnly(['src/app.py'], { caller: libOnly }).verdict, skipped('paths matches no changed path'));
  assert.deepEqual(claudeOnly(['src/app.py', 'src/lib/util.py'], { caller: libOnly }).verdict, waiting);
  const notApp = codexCaller('    paths: ["src/**", "!src/app.py"]\n');
  assert.deepEqual(claudeOnly(['src/app.py'], { caller: notApp }).verdict, skipped('paths matches no changed path'));
  // no filter, as Codex is then expected as its class says: no caller, one that can't be
  // read or parsed, a trigger with no filter, both filters at once, or a caller that isn't
  // plain YAML on the way to its filter
  const noFilter = {
    'no caller on the base branch': undefined,
    'a trigger named without settings': 'name: PR Codex Review\non: [pull_request]\njobs: {}\n',
    'a trigger with no filter': 'name: PR Codex Review\non:\n  pull_request:\njobs: {}\n',
    'YAML that does not parse': codexCaller('    paths-ignore: ["src/**"\n'),
    'both filters': codexCaller('    paths-ignore: ["src/**"]\n    paths: ["docs/**"]\n'),
    'an empty paths list': codexCaller('    paths: []\n'),
    'an anchor on the list': codexCaller('    paths-ignore: &ignored\n      - "src/**"\n'),
    'an alias for the list': codexCaller('    paths-ignore: *ignored\n', 'x-ignored: &ignored ["src/**"]\n'),
    'a merge key': codexCaller('    <<: *filter\n    paths-ignore: ["src/**"]\n', 'x-filter: &filter {paths: ["docs/**"]}\n'),
    'an expression in the list': codexCaller('    paths-ignore:\n      - "${{ vars.IGNORED }}"\n      - "src/**"\n'),
    'a pattern that is not a string': codexCaller('    paths-ignore: ["src/**", 12]\n'),
    // yaml 2 reads this list as docs/** alone; a reader that breaks the line at the CR sees src/** too
    'a carriage return outside a CRLF line ending': codexCaller("    paths:\n      - 'docs/**' # note\r      - 'src/**'\n"),
  };
  for (const [name, caller] of Object.entries(noFilter)) assert.deepEqual(claudeOnly(['src/app.py'], { caller }).verdict, waiting, name);
  // CRLF line endings read as they always did
  assert.deepEqual(claudeOnly(['src/app.py'], { caller: libOnly.replaceAll('\n', '\r\n') }).verdict, skipped('paths matches no changed path'));
  const unread = claudeOnly(['src/app.py'], { caller: allSrc, fail: [/pr-codex-review\.yml/] });
  assert.deepEqual(unread.verdict, waiting, 'a caller that cannot be read');
  // the caller is read from the PR's base branch, never another
  const release = world({ prs: { 7: pr(7, B, { base: { ref: 'release-1' } }) } });
  release.rules['release-1'] = fixture('risk-paths-enforce.yml');
  release.codex.main = allSrc;
  release.runs[B] = [laneRun('claude', B)];
  release.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B);
  const r = gate(release);
  assert.deepEqual(verdict(onlyWrite(r).body), waiting);
  const reads = r.calls.filter((c) => c.args.some((a) => a.endsWith('/contents/.github/workflows/pr-codex-review.yml')));
  assert.deepEqual(reads.map((c) => c.args.at(-1)), ['ref=release-1']);
  release.codex['release-1'] = allSrc;
  assert.deepEqual(verdict(onlyWrite(gate(release)).body), skipped('paths-ignore covers every changed path'));
  // a skip by design never passes an always-review path, the filter's skip included
  assert.deepEqual(
    claudeOnly(['config/.env.local'], { config: { ...CONFIG, codex_classes: ['blocked'] } }).verdict,
    done('failure', 'needs Jonathan: Codex skips this pull request (not run for class standard) but "config/.env.local" is always-review')
  );
  assert.deepEqual(
    claudeOnly(['config/.env.local'], { caller: codexCaller('    paths-ignore: ["config/**"]\n') }).verdict,
    done('failure', 'needs Jonathan: Codex skips this pull request (paths-ignore covers every changed path) but "config/.env.local" is always-review')
  );
});

test("a Codex path filter GitHub may read otherwise, or may run Codex past, counts as no filter, so the gate waits for Codex", () => {
  const verdictFor = (filter, files = ['src/app.py']) => {
    const w = world();
    w.codex.main = codexCaller(filter);
    w.files[7] = files.map((filename) => ({ filename, status: 'modified' }));
    w.runs[B] = [laneRun('claude', B)];
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B);
    return verdict(onlyWrite(gate(w)).body);
  };
  // each would make this gate skip Codex on src/app.py, where GitHub runs it (or the other way)
  const unlike = {
    // GitHub: ** anywhere crosses folders; minimatch reads **.py as *.py
    '** inside a name': '    paths: ["**.py"]\n',
    // GitHub: ? and + repeat the character before them; minimatch: any one character, a plain +
    'a ?': '    paths: ["src/app.py?"]\n',
    'a +': '    paths: ["src/ap+.py"]\n',
    // minimatch only: braces, extglobs and [!...], and it folds // and ..
    'braces': '    paths-ignore: ["src/{app,lib}.py"]\n',
    'an extglob': '    paths-ignore: ["src/@(app).py"]\n',
    'a negated class': '    paths-ignore: ["src/[!b]pp.py"]\n',
    'an empty folder name': '    paths-ignore: ["src//app.py"]\n',
    'a ..': '    paths-ignore: ["lib/../src/app.py"]\n',
    // an unquoted ! starts a tag: yaml keeps an empty pattern
    'a tag': '    paths:\n      - !src/**\n',
    // a tag yaml can't resolve: it warns and reads on past it, where GitHub may not
    'a tag on a pattern': '    paths:\n      - !foo lib/**\n',
    'a tag on the key': '    !foo paths: ["lib/**"]\n',
    // GitHub runs the caller on pull_request_target too, past the pull_request filter
    'pull_request_target beside it': '    paths: ["lib/**"]\n  pull_request_target:\n',
  };
  for (const [name, filter] of Object.entries(unlike)) assert.deepEqual(verdictFor(filter), pending('waiting: Codex review'), name);
  // plain patterns still read: ** as a whole folder name, * in a name, a leading !
  assert.deepEqual(
    verdictFor('    paths-ignore: ["**/*.md", "!docs/keep.md"]\n', ['src/README.md', 'notes/a.md']),
    done('success', 'skipped by design: Codex: paths-ignore covers every changed path')
  );
});

test('a contents answer counts only when whole, base64 that decodes to exactly its size: a cut rules answer is a failed read, a cut Codex caller no filter', () => {
  const rulesText = fixture('risk-paths-enforce.yml');
  const config = { ...CONFIG, codex_classes: ['blocked', 'sensitive'] };
  // PR 7 changes an always-review path in a class Codex doesn't review; Claude is clean
  const configChange = (rules) => {
    const w = world({ rules: { main: rules } });
    w.files[7] = [{ filename: 'config/app.yml', status: 'modified' }];
    w.runs[B] = [laneRun('claude', B)];
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B);
    return w;
  };
  // rules cut before their always_review: lines would pass the change; the cut answer writes nothing
  const cut = gate(configChange(cutAnswer(rulesText, rulesText.indexOf('always_review:'))), { config });
  assert.deepEqual(writes(cut), []);
  assert.equal(cut.code, 1);
  assert.match(cut.stderr, /^PR #7: \.github\/risk-paths\.yml on main came back without its whole content$/m);
  // control: the whole answer's always_review: holds the change
  assert.deepEqual(
    verdict(onlyWrite(gate(configChange(rulesText), { config })).body),
    done('failure', 'needs Jonathan: Codex skips this pull request (not run for class standard) but "config/app.yml" is always-review')
  );
  // an answer with no content beside a nonzero size reads as no file at all: the gate off
  const empty = gate(cleanWorld({ rules: { main: { type: 'file', encoding: 'base64', content: '', size: 180 } } }));
  assert.equal(empty.code, 1);
  assert.deepEqual(writes(empty), []);
  assert.ok(!empty.stderr.includes('the gate is off'), empty.stderr);
  // content that isn't whole base64, though it decodes to as many bytes as its size says
  const enforce = fileAnswer('review_gate: enforce\n');
  const garbled = gate(cleanWorld({ rules: { main: { ...enforce, content: `${enforce.content}!` } } }));
  assert.deepEqual([garbled.code, writes(garbled)], [1, []]);
  // an empty file is whole: no key, the gate off
  const none = gate(cleanWorld({ rules: { main: '' } }));
  assert.deepEqual([none.code, writes(none)], [0, []]);
  assert.match(none.stderr, /no review_gate key in \.github\/risk-paths\.yml: the gate is off/);
  // a Codex caller cut inside its paths: list would leave src/app.py out of the filter and skip
  // Codex; the cut answer is no filter, so Codex is expected as its classes say
  const caller = codexCaller('    paths:\n      - "docs/**"\n      - "src/**"\n');
  const cutCaller = world();
  cutCaller.codex.main = cutAnswer(caller, caller.indexOf('      - "src/**"'));
  cutCaller.runs[B] = [laneRun('claude', B)];
  cutCaller.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B);
  const c = gate(cutCaller);
  assert.deepEqual(verdict(onlyWrite(c).body), pending('waiting: Codex review'));
  assert.match(c.stderr, /pr-codex-review\.yml on main: the answer did not bring the whole file; Codex is expected as its classes say/);
  // control: that cut text, answered whole, does skip Codex
  const shortCaller = world();
  shortCaller.codex.main = caller.slice(0, caller.indexOf('      - "src/**"'));
  shortCaller.runs[B] = [laneRun('claude', B)];
  shortCaller.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B);
  assert.deepEqual(verdict(onlyWrite(gate(shortCaller)).body), done('success', 'skipped by design: Codex: paths matches no changed path'));
});

test('always_review hits match codex-gate.mjs: dotfiles, any letter case, a name outside ASCII', () => {
  const rulesText = fixture('risk-paths-enforce.yml');
  const rules = { always_review: ['src/auth/**', 'config/**'] };
  // U+017F, a long s, which some disks read as an s; then its look-alike in plain ASCII
  const paths = ['config/.env.local', 'src/auth/login.py', 'src/app.py', 'SRC/Auth/new.py', '\u017frc/auth/new.py', 'frc/auth/new.py'];
  assert.deepEqual(paths.map((p) => alwaysReviewHits(rules, [p]).length > 0), [true, true, false, true, true, false]);
  // no list, nothing always-review
  assert.deepEqual(alwaysReviewHits({}, ['\u017frc/auth/new.py']), []);
  const dir = scratch();
  mkdirSync(join(dir, '.github'));
  writeFileSync(join(dir, '.github', 'risk-paths.yml'), rulesText);
  for (const p of paths) {
    const out = execFileSync(process.execPath, [join(SCRIPTS, 'codex-gate.mjs')], {
      cwd: dir,
      env: { ...process.env, CHANGED_FILES: p, CHANGED_FILES_FILE: '', DIFF_LINES: '0', GITHUB_OUTPUT: '', GITHUB_STEP_SUMMARY: '' },
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    assert.equal(out.includes('should_run=true'), alwaysReviewHits(rules, [p]).length > 0, p);
  }
});

test('a changed path with a control character, or 3000 changed files, fails closed', () => {
  const control = world();
  control.files[7] = [{ filename: 'src/a\nb.py', status: 'added' }];
  assert.deepEqual(verdict(onlyWrite(gate(control)).body), done('failure', 'needs Jonathan: a changed path holds a control character'));
  const source = world();
  source.files[7] = [{ filename: 'src/b.py', status: 'renamed', previous_filename: 'src/a\tb.py' }];
  assert.deepEqual(verdict(onlyWrite(gate(source)).body), done('failure', 'needs Jonathan: a changed path holds a control character'));
  const big = world();
  big.files[7] = Array.from({ length: 3000 }, (_, i) => ({ filename: `src/f${i}.py`, status: 'added' }));
  assert.deepEqual(
    verdict(onlyWrite(gate(big)).body),
    done('failure', 'needs Jonathan: the pull request changes 3000 or more files, more than GitHub lists')
  );
});

test('a read that fails once the checks are known holds the check pending and keeps its ledger', () => {
  const w = cleanWorld({ fail: [/issues\/7\/comments/] });
  const old = ledgerText([finding('claude:11')]);
  w.checkRuns[B] = [checkRun(841, 'review-gate', B, old)];
  const r = gate(w);
  // a new run in progress, carrying the ledger; 841 shows a failure already and keeps its text
  const write = onlyWrite(r);
  assert.equal(write.method, 'POST');
  assert.deepEqual(verdict(write.body), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.deepEqual(required(w, B), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.deepEqual(readLedger(write.body.output.text), readLedger(old));
  assert.equal(w.checkRuns[B][0].output.text, old);
  assert.equal(r.code, 1);
  // before the checks are known, nothing is written
  const early = cleanWorld({ fail: [/check-runs/] });
  const e = gate(early);
  assert.deepEqual(writes(e), []);
  assert.equal(e.code, 1);
});

test('a ledger that does not read fails with "needs Jonathan: ledger unreadable" and is left as it was', () => {
  const w = cleanWorld();
  const bad = `${LEDGER_MARKER}\n\`\`\`json\n{"v": 1, "pr": 7,\n\`\`\`\n`;
  w.checkRuns[B] = [checkRun(851, 'review-gate', B, bad)];
  // the failure on a new run, which names only its PR; 851 shows a failure already and keeps
  // the ledger that does not read, so every gate run fails here until a person steps in
  const write = onlyWrite(gate(w));
  assert.equal(write.method, 'POST');
  assert.deepEqual(verdict(write.body), done('failure', 'needs Jonathan: ledger unreadable'));
  assert.deepEqual(readLedger(write.body.output.text), freshLedger(7));
  assert.equal(w.checkRuns[B][0].output.text, bad);
  assert.deepEqual(verdict(onlyWrite(gate(w)).body), done('failure', 'needs Jonathan: ledger unreadable'));
});

test('lost-findings items are read only from their own section, an item with no text on its line included', () => {
  const body = fixture('lost-findings.md', { RUN_ID: '901' })
    .replace('applied.\n', 'applied.\n- `src/app.py:40` - \nThe body starts on the next line.\n')
    .replace('\nRe-run `review', '\n#### Final message\n\n- `src/app.py:99` - Model text quoted in the report.\n\nRe-run `review');
  // CRLF line endings read the same
  for (const text of [body, body.replaceAll('\n', '\r\n')]) {
    const w = cleanWorld();
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 3 });
    w.issueComments[7] = [comment(74, 'github-actions[bot]', text)];
    const write = onlyWrite(gate(w));
    assert.deepEqual(
      readLedger(write.body.output.text).findings.map((f) => [f.id, f.where]),
      [
        ['claude:74:0', 'src/app.py:12'],
        ['claude:74:1', 'src/app.py:30-34'],
        ['claude:74:2', 'src/app.py:40'],
      ]
    );
    assert.deepEqual(verdict(write.body), done('failure', 'open findings: 3'));
  }
});

test("a lost-findings item is read whole, every line of its body, so a heading in a body ends neither the item nor the section", () => {
  const recovered = [
    '- `src/app.py:12` - The retry loop never stops on a 4xx reply.',
    '#### Why it matters',
    'A client that sees a 400 keeps calling until it is rate-limited.',
    '- `src/app.py:30-34` - The timeout is read but never applied.',
    '- `src/app.py:40` - The cache key ignores the tenant.',
  ].join('\n');
  const body = fixture('lost-findings.md', { RUN_ID: '901' })
    .replace(/- `src\/app\.py:12`.*\n- `src\/app\.py:30-34`.*\n/, `${recovered}\n`)
    .replace('\nRe-run `review', '\n#### Final message\n\n- `src/app.py:99` - Model text quoted in the report.\n\nRe-run `review');
  const three = [
    ['claude:77:0', 'src/app.py:12', '`src/app.py:12` - The retry loop never stops on a 4xx reply. #### Why it matters A client that sees a 400 keeps calling until it is rate-limited.'],
    ['claude:77:1', 'src/app.py:30-34', '`src/app.py:30-34` - The timeout is read but never applied.'],
    ['claude:77:2', 'src/app.py:40', '`src/app.py:40` - The cache key ignores the tenant.'],
  ];
  // CRLF line endings read the same; a comment the guard cut inside the section, with none of its
  // closing lines, is read to its end
  const cut = body.slice(0, body.indexOf('tenant.') + 'tenant.'.length);
  for (const text of [body, body.replaceAll('\n', '\r\n'), cut]) {
    const w = cleanWorld();
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 3 });
    w.issueComments[7] = [comment(77, 'github-actions[bot]', text)];
    const write = onlyWrite(gate(w));
    assert.deepEqual(readLedger(write.body.output.text).findings.map((f) => [f.id, f.where, f.text]), three);
    assert.deepEqual(verdict(write.body), done('failure', 'open findings: 3'));
  }
});

test('a lost-findings section ends at each line the guard step writes after it, and at no near miss', () => {
  // The guard's lines, written out here and never taken from the gate's constants: a test built
  // from those would follow the gate when it narrows.
  const start = '#### Findings recovered';
  const headings = ['#### Subagent / skill report (verbatim, truncated)', '#### Final message'];
  const closings = [
    'Re-run `review / Claude Review` to get these inline',
    '**Nothing beyond the summary was recoverable',
    '_Posted by the lost-findings guard',
  ];
  // The other side: the guard step in claude-review.yml writes them with `echo "…"`, where a
  // backtick, a quote, a backslash or a dollar sign is escaped.
  const lines = readFileSync(new URL('../.github/workflows/claude-review.yml', import.meta.url), 'utf8').split('\n');
  const from = lines.indexOf('      - name: Lost-findings guard (summary claim vs inline comments posted)');
  assert.ok(from >= 0, 'the guard step is in claude-review.yml');
  const to = lines.findIndex((line, i) => i > from && /^\s*- name:/.test(line));
  const step = lines.slice(from, to < 0 ? undefined : to).join('\n');
  const echoed = [...step.matchAll(/\becho "((?:[^"\\]|\\.)*)"/g)].map((m) => m[1].replace(/\\([`"\\$])/g, '$1'));
  for (const heading of headings) assert.ok(echoed.includes(heading), `the guard writes ${heading} as a whole line`);
  for (const text of [start, ...closings]) assert.ok(echoed.some((e) => e.startsWith(text)), `the guard writes a line starting ${text}`);
  // A section of one item, then the end line, then a line in an item's form.
  const read = (end) => {
    const body = [
      '<!-- claude-review:lost-findings run=901 -->',
      '### ⚠️ Claude Review flagged 1 issue(s) inline, but 0 inline comments were posted',
      '',
      `${start} from the transcript (inline-comment calls that never landed)`,
      '- `src/app.py:12` - The retry loop never stops on a 4xx reply.',
      end,
      '- `x.py:1` - A line in the form of an item, after the section.',
      '',
    ].join('\n');
    const w = cleanWorld();
    w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { claimed_count: 1 });
    w.issueComments[7] = [comment(78, 'github-actions[bot]', body)];
    return readLedger(onlyWrite(gate(w)).body.output.text).findings.map((f) => [f.id, f.where, f.text]);
  };
  const one = [['claude:78:0', 'src/app.py:12', '`src/app.py:12` - The retry loop never stops on a 4xx reply.']];
  for (const end of [...headings, ...closings.map((text) => `${text}, and the rest of its line.`)]) {
    assert.deepEqual(read(end), one, end);
  }
  // control: a near miss ends nothing, so the line after it is a second item
  assert.deepEqual(
    read('#### Final message, continued').map(([id, where]) => [id, where]),
    [
      ['claude:78:0', 'src/app.py:12'],
      ['claude:78:1', 'x.py:1'],
    ]
  );
});

test("a lost-findings comment's run that is gone has no head; one GitHub can't read is a lane error", () => {
  const gone = cleanWorld();
  gone.issueComments[7] = [comment(75, 'github-actions[bot]', fixture('lost-findings.md', { RUN_ID: '555' }))];
  const g = onlyWrite(gate(gone));
  assert.deepEqual(readLedger(g.body.output.text).findings.map((f) => [f.id, f.first_head]), [
    ['claude:75:0', null],
    ['claude:75:1', null],
  ]);
  // unread after the three tries: never a null head kept for good
  const old = ledgerText([finding('claude:11')]);
  const flaky = cleanWorld({ fail: [/actions\/runs\/556$/] });
  flaky.checkRuns[B] = [checkRun(4401, 'review-gate', B, old)];
  flaky.issueComments[7] = [comment(76, 'github-actions[bot]', fixture('lost-findings.md', { RUN_ID: '556' }))];
  const write = onlyWrite(gate(flaky));
  assert.deepEqual(
    verdict(write.body),
    done('failure', 'lane error: Claude run 556, which posted lost findings, could not be read; the next gate run retries')
  );
  assert.deepEqual(readLedger(write.body.output.text), readLedger(old));
});

test('a pull_request_target event that leaves the head as it was computes in full, so a final result stays final', () => {
  for (const action of ['labeled', 'edited']) {
    const w = cleanWorld();
    const text = ledgerText([]);
    const output = { title: 'clean: both reviews cleared bbbbbbb', summary: 'clean', text };
    w.checkRuns[B] = [checkRun(4201, 'review-gate', B, text, { conclusion: 'success', output })];
    const { before: _before, after: _after, ...event } = { ...syncEvent(A, B), action };
    const write = onlyWrite(gate(w, { event }));
    assert.deepEqual([write.method, write.id], ['PATCH', 4201], action);
    assert.deepEqual(verdict(write.body), done('success', 'clean: both reviews cleared bbbbbbb'), action);
  }
});

test("a synchronize event's head before the push is read only while the event's head is still the PR's", () => {
  const before = ledgerText([finding('claude:11')]);
  const stale = world();
  stale.checkRuns[A] = [checkRun(4301, 'review-gate', A, before)];
  const r = gate(stale, { event: syncEvent(A, C) });
  assert.deepEqual(ids(onlyWrite(r).body), []);
  assert.ok(!touched(r, `commits/${A}/check-runs`));
  // control: the event naming the PR's head carries the ledger on
  const current = world();
  current.checkRuns[A] = [checkRun(4302, 'review-gate', A, before)];
  assert.deepEqual(ids(onlyWrite(gate(current, { event: syncEvent(A, B) })).body), ['claude:11']);
});

// A push back: PR 7 is back at A, both lanes clean there; A holds its own ledger, E (the push's
// `before`) the one the push left.
const E = 'e'.repeat(40);
const once = finding('claude:11', { first_head: C, rechecks: 1, last_rechecked_head: C });
const capped = finding('claude:11', { first_head: C, rechecks: 5, state: 'capped', last_rechecked_head: E });
const pushedBack = (atA, atE) => {
  const w = world({ prs: { 7: pr(7, A) } });
  w.runs[A] = [laneRun('claude', A), laneRun('codex', A)];
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', A);
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A);
  w.checkRuns[A] = [checkRun(4511, 'review-gate', A, atA)];
  w.checkRuns[E] = [checkRun(4512, 'review-gate', E, atE)];
  return w;
};
const listedE = (r) => r.calls.filter((c) => c.args.some((a) => a.includes(`commits/${E}/check-runs`))).length;

test("a push back to a commit the gate wrote merges that commit's ledger with the one on the push's `before`, the newer copy of each finding winning", () => {
  // E's copy is the newer: the finding stays capped
  const w = pushedBack(ledgerText([once], '2026-12-10T10:00:00.000Z'), ledgerText([capped], '2026-12-10T16:00:00.000Z'));
  const r = gate(w, { event: syncEvent(E, A) });
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), done('failure', 'needs Jonathan: 1 finding(s) disputed or re-checked 5 times'));
  assert.deepEqual([entry(write.body, 'claude:11').state, entry(write.body, 'claude:11').rechecks], ['capped', 5]);
  assert.equal(listedE(r), 1);
  // control: A's copy is the newer, and it wins
  const newer = pushedBack(ledgerText([once], '2026-12-10T16:00:00.000Z'), ledgerText([capped], '2026-12-10T10:00:00.000Z'));
  const n = gate(newer, { event: syncEvent(E, A) });
  const kept = onlyWrite(n);
  assert.deepEqual(verdict(kept.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.deepEqual([entry(kept.body, 'claude:11').state, entry(kept.body, 'claude:11').rechecks], ['open', 1]);
  assert.equal(listedE(n), 1);
  // another event on A reads A's own ledger alone
  const other = pushedBack(ledgerText([once], '2026-12-10T10:00:00.000Z'), ledgerText([capped], '2026-12-10T16:00:00.000Z'));
  const o = gate(other, { event: runEvent(laneRun('codex', A)) });
  assert.deepEqual(verdict(onlyWrite(o).body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.equal(listedE(o), 0);
});

test("a push back whose `before` GitHub no longer resolves goes on from the head's own ledger, as every later run on the head does", () => {
  const w = pushedBack(ledgerText([once], '2026-12-10T10:00:00.000Z'), ledgerText([capped], '2026-12-10T16:00:00.000Z'));
  w.gone = [new RegExp(`commits/${E}/check-runs`)];
  const r = gate(w, { event: syncEvent(E, A) });
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual([entry(write.body, 'claude:11').state, entry(write.body, 'claude:11').rechecks], ['open', 1]);
  assert.equal(listedE(r), 1);
  // control: a head with no ledger of its own still holds, as gathering meets that commit on every run
  const bare = cleanWorld({ gone: [new RegExp(`commits/${F}/check-runs`)] });
  const held = gate(bare, { event: syncEvent(F, B) });
  assert.deepEqual(
    verdict(onlyWrite(held).body),
    pending("waiting: earlier commit fffffff no longer resolves on GitHub, so its findings can't be read; every gate run holds here until a person steps in")
  );
  assert.equal(held.code, 1);
});

test("a push back whose `before` read fails another way holds, carrying the head's own ledger", () => {
  const w = pushedBack(ledgerText([once], '2026-12-10T10:00:00.000Z'), ledgerText([capped], '2026-12-10T16:00:00.000Z'));
  w.fail = [new RegExp(`commits/${E}/check-runs`)];
  const r = gate(w, { event: syncEvent(E, A) });
  const held = onlyWrite(r);
  assert.deepEqual(verdict(held.body), pending('waiting: a GitHub read failed; the next gate run retries'));
  assert.equal(r.code, 1);
  assert.deepEqual(readLedger(held.body.output.text).findings.map((f) => [f.id, f.state, f.rechecks]), [['claude:11', 'open', 1]]);
});

test('a dependency-bot PR with 250 commits, the most GitHub lists, is no proof', () => {
  const bot = (i) => commit(i.toString(16).padStart(40, '0'), {
    author: { login: 'dependabot[bot]' },
    committer: { login: 'web-flow' },
    commit: { verification: { verified: true } },
  });
  const verdictFor = (count) => {
    const w = world({ prs: { 7: pr(7, B, { user: { login: 'dependabot[bot]' } }) } });
    // a whole list names the head, as GitHub's does, so only the count decides here
    w.commits[7] = Array.from({ length: count }, (_, i) => (i === count - 1 ? { ...bot(i + 1), sha: B } : bot(i + 1)));
    return verdict(onlyWrite(gate(w)).body);
  };
  assert.deepEqual(verdictFor(249), done('success', 'skipped by design: dependency bot'));
  assert.deepEqual(verdictFor(250), pending('waiting: Claude review'));
});

test("a ledger walk that meets a commit GitHub no longer resolves holds the check pending, naming the commit", () => {
  const gone = pending(
    "waiting: earlier commit fffffff no longer resolves on GitHub, so its findings can't be read; every gate run holds here until a person steps in"
  );
  // a commit force-pushed away, met in the walk
  const w = cleanWorld({ gone: [new RegExp(`commits/${F}/check-runs`)] });
  w.forcePushed[7] = [F];
  const r = gate(w);
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), gone);
  // its summary names the ways out, then the error
  assert.deepEqual(write.body.output.summary.split('\n\n').slice(0, 2), [
    gone.title,
    'Ways out: open a new pull request for this branch (the findings recorded on this one start over there), or merge as an admin.',
  ]);
  // the new check names its PR and nothing more: the next run walks the commits again
  assert.deepEqual(readLedger(write.body.output.text), freshLedger(7));
  assert.equal(r.code, 1);
  // the commit a push event came from
  const pushed = cleanWorld({ gone: [new RegExp(`commits/${F}/check-runs`)] });
  assert.deepEqual(verdict(onlyWrite(gate(pushed, { event: syncEvent(F, B) })).body), gone);
  // a read of that commit that fails another way is a read failure, retried
  const flaky = cleanWorld({ fail: [new RegExp(`commits/${F}/check-runs`)] });
  flaky.forcePushed[7] = [F];
  assert.deepEqual(verdict(onlyWrite(gate(flaky)).body), pending('waiting: a GitHub read failed; the next gate run retries'));
});

test('a head a force-push dropped that the timeline names with no commit holds as a gone commit does; a node of another shape is a failed read', () => {
  // B holds no ledger of its own, so its gate run gathers the ledgers on the PR's commits and on
  // the heads force-pushes dropped; E, one of those heads, holds an open finding
  const dropped = (...nodes) => {
    const w = cleanWorld();
    w.checkRuns[E] = [checkRun(4701, 'review-gate', E, ledgerText([finding('claude:47', { first_head: E })]))];
    w.forcePushed[7] = nodes;
    return w;
  };
  const event = runEvent(laneRun('codex', B));
  // control: the timeline names E by its commit, and E's finding comes due
  const named = gate(dropped(E), { event });
  assert.equal(named.code, 0, named.stderr);
  assert.deepEqual(verdict(onlyWrite(named).body), pending('waiting: re-check of 1 earlier finding(s)'));
  // GitHub's schema types beforeCommit as a nullable Commit: null is GitHub giving no commit for
  // that head, which the gate can't tell from one that holds a finding
  const gone = pending(
    "waiting: an earlier head a force-push dropped no longer resolves on GitHub, so its findings can't be read; every gate run holds here until a person steps in"
  );
  const w = dropped({ beforeCommit: null });
  const r = gate(w, { event });
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), gone);
  assert.deepEqual(write.body.output.summary.split('\n\n').slice(0, 2), [
    gone.title,
    'Ways out: open a new pull request for this branch (the findings recorded on this one start over there), or merge as an admin.',
  ]);
  assert.deepEqual(readLedger(write.body.output.text), freshLedger(7));
  assert.deepEqual(required(w, B), gone);
  assert.equal(r.code, 1);
  // a node GitHub's schema doesn't give (none, or a commit without a full oid) is no answer at all
  for (const node of [null, {}, { beforeCommit: {} }, { beforeCommit: { oid: E.slice(0, 7) } }]) {
    const o = gate(dropped(node), { event });
    assert.deepEqual(verdict(onlyWrite(o).body), pending(READ_FAILED), JSON.stringify(node));
    assert.equal(o.code, 1, JSON.stringify(node));
  }
  // every node is read before one counts as gone: a null beforeCommit beside a node of another
  // shape, in either order, is a failed read that the next gate run retries, not a hold until a
  // person steps in
  for (const nodes of [[{ beforeCommit: null }, {}], [{}, { beforeCommit: null }]]) {
    const o = gate(dropped(...nodes), { event });
    assert.deepEqual(verdict(onlyWrite(o).body), pending(READ_FAILED), JSON.stringify(nodes));
    assert.equal(o.code, 1, JSON.stringify(nodes));
  }
});

test('--due-out writes both files and both lines even when the event or the PR list cannot be read', () => {
  const none = 'recheck_claude=false\nrecheck_codex=false\n';
  const dueFiles = (dir) => ['due-claude.json', 'due-codex.json'].map((f) => JSON.parse(readFileSync(join(dir, f), 'utf8')));

  const dueOut = scratch();
  const out = [];
  const argv = ['gate', '--repo', REPO, '--event', join(scratch(), 'missing.json'), '--run-url', RUN_URL, '--scripts-sha', SCRIPTS_SHA];
  const code = main([...argv, '--config', JSON.stringify(CONFIG), '--due-out', dueOut], {
    gh: () => assert.fail('no GitHub call without an event'),
    stdout: (s) => out.push(s),
    stderr: () => {},
  });
  assert.equal(code, 1);
  assert.equal(out.join(''), none);
  assert.deepEqual(dueFiles(dueOut), [[], []]);

  const sweep = scratch();
  const r = gate(cleanWorld({ fail: [/pulls\?state=open/] }), { event: sweepEvent(), dueOut: sweep });
  assert.equal(r.code, 1);
  assert.equal(r.stdout, none);
  assert.deepEqual(dueFiles(sweep), [[], []]);
  assert.deepEqual(writes(r), []);
});

// The workflow fails a run that exits 0 without its due files, as one that never started: so
// every run that exits 0 writes them, one that gates nothing included.
test('--due-out writes both files and both lines on every run that exits 0, one that gates nothing included', () => {
  const none = 'recheck_claude=false\nrecheck_codex=false\n';
  const dueFiles = (dir) => ['due-claude.json', 'due-codex.json'].map((f) => JSON.parse(readFileSync(join(dir, f), 'utf8')));
  const runs = [
    // a lane run naming no pull request, on a commit GitHub lists none for (a fork's head)
    ['a lane run naming no pull request', world(), runEvent(laneRun('codex', B), []), 0],
    ['a sweep with no open pull request', world({ open: [] }), sweepEvent(), 0],
    ['the gate off on the base', world({ rules: { main: fixture('risk-paths-no-key.yml') } }), syncEvent(A, B), 0],
    ['the pull request found closed', world({ prs: { 7: pr(7, B, { state: 'closed' }) } }), syncEvent(A, B), 0],
    ['a config error', world({ rules: { main: fixture('risk-paths-broken.yml') } }), syncEvent(A, B), 1],
  ];
  for (const [name, w, event, written] of runs) {
    const dueOut = scratch();
    const r = gate(w, { event, dueOut });
    assert.equal(r.code, 0, `${name}: ${r.stderr}`);
    assert.equal(writes(r).length, written, name);
    assert.equal(r.stdout, none, name);
    assert.deepEqual(dueFiles(dueOut), [[], []], name);
  }
});

test('a bad command line exits 2 before any GitHub call', () => {
  const eventPath = join(scratch(), 'event.json');
  writeFileSync(eventPath, JSON.stringify(syncEvent(A, B)));
  const good = ['--repo', REPO, '--event', eventPath, '--run-url', RUN_URL, '--scripts-sha', SCRIPTS_SHA, '--config', JSON.stringify(CONFIG)];
  const without = (flag) => good.filter((_, i) => good[i] !== flag && good[i - 1] !== flag);
  const replaced = (flag, value) => good.map((x, i) => (good[i - 1] === flag ? value : x));
  const cases = {
    'another command': ['check', ...good],
    'no --config': ['gate', ...without('--config')],
    'an unknown flag': ['gate', ...good, '--mode', 'enforce'],
    'a flag twice': ['gate', ...good, '--repo', REPO],
    'a config missing a key': ['gate', ...replaced('--config', JSON.stringify({ ...CONFIG, codex_classes: undefined }))],
    'a Codex class that is not a class': ['gate', ...replaced('--config', JSON.stringify({ ...CONFIG, codex_classes: ['standard', 'standrad'] }))],
    'a publish_status that is no boolean': ['gate', ...replaced('--config', JSON.stringify({ ...CONFIG, publish_status: 'true' }))],
    'a config that is not JSON': ['gate', ...replaced('--config', '{gate_workflow:')],
    'a run URL that is not one': ['gate', ...replaced('--run-url', 'runs/990')],
    'a scripts commit that is not one': ['gate', ...replaced('--scripts-sha', 'main')],
  };
  for (const [name, argv] of Object.entries(cases)) {
    const calls = [];
    const err = [];
    const code = main(argv, { gh: (args) => calls.push(args), stderr: (s) => err.push(s), stdout: () => {} });
    assert.equal(code, 2, name);
    assert.deepEqual(calls, [], name);
    assert.match(err.join(''), /usage: review-gate\.mjs gate/, name);
  }
});

test('the real gh is retried three times, 5 s then 10 s apart, with stdin ignored; a 404 is not retried', () => {
  const calls = [];
  const sleeps = [];
  const flaky = (failures, stderr = 'gh: Bad Gateway (HTTP 502)') => (cmd, args, opts) => {
    calls.push({ cmd, args, opts, input: args.includes('--input') ? readFileSync(args[args.indexOf('--input') + 1], 'utf8') : null });
    if (calls.length <= failures) throw Object.assign(new Error('gh failed'), { stderr });
    return 'ok';
  };
  const gh = (run) => makeGh({ run, sleep: (ms) => sleeps.push(ms), tmpRoot: scratch() });
  assert.equal(gh(flaky(2))(['api', 'repos/example/app']), 'ok');
  assert.equal(calls.length, 3);
  assert.deepEqual(sleeps, [5000, 10000]);
  assert.equal(calls[0].cmd, 'gh');
  assert.equal(calls[0].opts.stdio[0], 'ignore');
  calls.length = 0;
  sleeps.length = 0;
  assert.throws(() => gh(flaky(3))(['api', 'repos/example/app']), /HTTP 502/);
  assert.equal(calls.length, 3);
  calls.length = 0;
  sleeps.length = 0;
  assert.throws(() => gh(flaky(1, 'gh: Not Found (HTTP 404)'))(['api', 'repos/example/app']), (e) => e.status === 404);
  assert.equal(calls.length, 1);
  assert.deepEqual(sleeps, []);
  calls.length = 0;
  gh(flaky(0))(['api', '-X', 'POST', 'repos/example/app/check-runs'], { body: { name: 'review-gate' } });
  assert.deepEqual(calls[0].args.slice(0, 4), ['api', '-X', 'POST', 'repos/example/app/check-runs']);
  assert.equal(calls[0].args[4], '--input');
  assert.deepEqual(JSON.parse(calls[0].input), { name: 'review-gate' });
  assert.equal(existsSync(calls[0].args[5]), false, 'the body file is removed');
});

test('a gh call that stalls is stopped at its time limit, a failure retried like any other; the real gh has two minutes a try', () => {
  const sleeps = [];
  // a real child that waits 20 s, given the options makeGh gives gh
  const stall = (cmd, args, opts) => execFileSync(process.execPath, ['-e', 'setTimeout(() => {}, 20000)'], opts);
  const gh = makeGh({ run: stall, sleep: (ms) => sleeps.push(ms), tmpRoot: scratch(), timeoutMs: 300 });
  const started = Date.now();
  assert.throws(() => gh(['api', 'repos/example/app/pulls/7']), (e) => /ETIMEDOUT/.test(e.message) && e.status === null);
  assert.deepEqual(sleeps, [5000, 10000]);
  assert.ok(Date.now() - started < 10000, `three tries took ${Date.now() - started} ms`);
  // `once` is still one try, with no waits
  sleeps.length = 0;
  assert.throws(() => gh(['api', 'rate_limit'], { once: true }), /ETIMEDOUT/);
  assert.deepEqual(sleeps, []);
  // the limit when none is given
  let seen = null;
  const record = (cmd, args, opts) => {
    seen = opts;
    return 'ok';
  };
  assert.equal(makeGh({ run: record, tmpRoot: scratch() })(['api', 'repos/example/app']), 'ok');
  assert.equal(seen.timeout, 120000);
});

// --- one run stays inside GITHUB_TOKEN's hourly request limit ---------------------------------

// n open pull requests, numbered 101.., each at its own head, all under enforce rules.
function crowd(n, over = {}) {
  const w = world({ prs: {}, open: [], ...over });
  for (let i = 0; i < n; i += 1) {
    const number = 101 + i;
    w.prs[number] = pr(number, headOf(i));
    w.open.push(number);
  }
  return w;
}
function headOf(i) {
  return (0x10000 + i).toString(16).padStart(40, '0');
}
const dueFiles = (dir) => ['due-claude.json', 'due-codex.json'].map((f) => JSON.parse(readFileSync(join(dir, f), 'utf8')));
const gatedHeads = (r) => writes(r).map((x) => x.body.head_sha);

test('a sweep gates at most 40 pull requests and says so', () => {
  const r = gate(crowd(45, { rateRemaining: 1000 }), { event: sweepEvent() });
  assert.equal(r.code, 0, r.stderr);
  // 2026-12-10 18:00 UTC is 3-hour slot 166382; 45 PRs step by 8 (coprime with 45): start (166382 * 8) mod 45 = 1.
  const list = Array.from({ length: 45 }, (_, i) => headOf(i));
  assert.deepEqual(gatedHeads(r), [...list.slice(1), ...list.slice(0, 1)].slice(0, 40));
  assert.match(r.stderr, /sweep: 45 open pull requests; gating 40 this run, the other 5 on the next sweeps/);
});

test('a sweep under the cap gates every open pull request and does not mention a cap', () => {
  const r = gate(crowd(3), { event: sweepEvent() });
  assert.equal(r.code, 0, r.stderr);
  assert.equal(writes(r).length, 3);
  assert.doesNotMatch(r.stderr, /sweep:/);
});

// The most consecutive sweeps any pull request goes ungated, over four laps of the list, when each sweep
// gates at most `gates` of them (the cap, or fewer when the request budget stops it early).
function longestWait(open, gates, slot0 = 166382) {
  const numbers = Array.from({ length: open }, (_, i) => 101 + i);
  const last = new Map(numbers.map((n) => [n, -1]));
  let worst = 0;
  for (let t = 0; t < 4 * open; t += 1) {
    const hit = new Set(sweepOrder(numbers, slot0 + t).slice(0, Math.min(40, gates)));
    for (const n of numbers) {
      if (hit.has(n)) last.set(n, t);
      else worst = Math.max(worst, t - last.get(n));
    }
  }
  return worst;
}

test('the sweep start moves so that no pull request waits long, with or without an early stop', () => {
  // No stop: at 40 or fewer every PR is gated every sweep; above 40 the start advances several PRs a sweep.
  assert.deepEqual([10, 40, 41, 100].map((n) => longestWait(n, Infinity)), [0, 0, 1, 9]);
  // A stop after 10 PRs each sweep.
  assert.deepEqual([40, 41, 100].map((n) => longestWait(n, 10)), [5, 4, 13]);
  // A stop after 3: slow, but bounded by the length of the list.
  assert.deepEqual([10, 40, 41, 100].map((n) => longestWait(n, 3)), [3, 16, 30, 42]);
  // The pull requests only rotate; none is lost or repeated.
  for (const n of [1, 2, 10, 40, 41, 100]) {
    const numbers = Array.from({ length: n }, (_, i) => i);
    for (const slot of [0, 1, 166382]) assert.deepEqual([...sweepOrder(numbers, slot)].sort((a, b) => a - b), numbers);
  }
});

test("the run stops starting pull requests below half of the hour's limit, writes its due files and exits 0", () => {
  const dueOut = scratch();
  const r = gate(crowd(3, { rateRemaining: 499, rateLimit: 1000 }), { event: sweepEvent(), dueOut });
  assert.equal(r.code, 0, 'a budget stop is a clean stop, not a hold');
  assert.equal(writes(r).length, 1, 'the first pull request is always gated');
  assert.match(r.stderr, /request budget low: 499 of 1000 requests left this hour; not gating #\d+, #\d+ in this run/);
  assert.deepEqual(dueFiles(dueOut), [[], []]);
  assert.equal(r.stdout, 'recheck_claude=false\nrecheck_codex=false\n');
  const fine = gate(crowd(3, { rateRemaining: 500, rateLimit: 1000 }), { event: sweepEvent() });
  assert.equal(fine.code, 0, fine.stderr);
  assert.equal(writes(fine).length, 3);
  const big = gate(crowd(3, { rateRemaining: 4000, rateLimit: 15000 }), { event: sweepEvent() });
  assert.equal(writes(big).length, 1, 'half of a 15,000 limit is 7,500');
});

test('a hold still exits 1, whether or not a budget stop follows it', () => {
  const w = crowd(2, { rateRemaining: 10, fail: [/pulls\/\d+\/files/] });
  const r = gate(w, { event: sweepEvent() });
  assert.equal(r.code, 1, 'the first pull request could not be computed');
  assert.match(r.stderr, /request budget low/);
});

test("when the rate limit can't be read, the run counts its own requests against a budget of 350", () => {
  const probes = (r) => r.calls.filter((c) => c.args[1] === 'rate_limit').length;
  const stopped = gate(crowd(3), { event: sweepEvent(), requestBudget: 1 });
  assert.equal(stopped.code, 0);
  assert.equal(writes(stopped).length, 1);
  assert.match(stopped.stderr, /request budget low: this run has made \d+ requests; not gating #\d+, #\d+ in this run/);
  // the probe is free: the count is the first PR's own calls, whatever the probe did
  const first = stopped.calls.length - probes(stopped);
  const two = gate(crowd(3), { event: sweepEvent(), requestBudget: first + 1 });
  assert.equal(writes(two).length, 2, 'the failed probe is not counted');
  const free = gate(crowd(3), { event: sweepEvent() });
  assert.equal(free.code, 0, 'the default budget is far above three pull requests');
  assert.equal(writes(free).length, 3);
});

test('a rate-limit answer without a usable limit counts as unread: the run counts its own requests', () => {
  const answers = {
    'no limit': { resources: { core: { remaining: 4000 } } },
    'a limit of 0': { resources: { core: { remaining: 0, limit: 0 } } },
    'a limit as a string': { resources: { core: { remaining: 4000, limit: '5000' } } },
    'a negative limit': { resources: { core: { remaining: 4000, limit: -5000 } } },
    // an error GitHub sent with exit status 0
    'an error body': { message: 'Bad credentials', status: '401' },
  };
  for (const [name, body] of Object.entries(answers)) {
    const r = gate(crowd(3, { rateBody: JSON.stringify(body) }), { event: sweepEvent(), requestBudget: 1 });
    assert.equal(r.code, 0, `${name}: ${r.stderr}`);
    assert.equal(writes(r).length, 1, `${name}: the run's own count stops it after the first pull request`);
    assert.match(r.stderr, /request budget low: this run has made \d+ requests; not gating #\d+, #\d+ in this run/, name);
    assert.match(r.stderr, /^request budget: unread; /m, name);
  }
  // the control: the same answer with a usable limit is read
  const read = gate(crowd(3, { rateBody: JSON.stringify({ resources: { core: { remaining: 4000, limit: 5000 } } }) }), {
    event: sweepEvent(),
    requestBudget: 1,
  });
  assert.equal(writes(read).length, 3);
  assert.match(read.stderr, /^request budget: 4,000 of 5,000 left; /m);
});

test('a probe that fails once is not retried (one try, no waits)', () => {
  const calls = [];
  const sleeps = [];
  const run = (cmd, args) => {
    calls.push(args);
    throw Object.assign(new Error('gh failed'), { stderr: 'gh: Bad Gateway (HTTP 502)' });
  };
  const gh = makeGh({ run, sleep: (ms) => sleeps.push(ms), tmpRoot: scratch() });
  assert.throws(() => gh(['api', 'rate_limit'], { once: true }), /HTTP 502/);
  assert.equal(calls.length, 1);
  assert.deepEqual(sleeps, []);
  assert.throws(() => gh(['api', 'rate_limit']), /HTTP 502/);
  assert.equal(calls.length, 4, 'without the option the normal three tries apply');
});

test("a sweep logs one budget line at its end: what GitHub last said was left, the run's own requests, PRs gated of PRs open", () => {
  const budgetLines = (r) => r.stderr.split('\n').filter((l) => l.startsWith('request budget'));
  const own = (r) => r.calls.filter((c) => c.args[1] !== 'rate_limit').length;
  const fine = gate(crowd(3, { rateRemaining: 4881, rateLimit: 5000 }), { event: sweepEvent() });
  assert.equal(fine.code, 0, fine.stderr);
  assert.deepEqual(budgetLines(fine), [`request budget: 4,881 of 5,000 left; this run ${own(fine)} requests; gated 3 of 3`]);
  // a probe that can't be read says so
  const blind = gate(crowd(3), { event: sweepEvent() });
  assert.deepEqual(budgetLines(blind), [`request budget: unread; this run ${own(blind)} requests; gated 3 of 3`]);
  // a budget stop gives its reason, then the line
  const low = gate(crowd(3, { rateRemaining: 499, rateLimit: 1000 }), { event: sweepEvent() });
  assert.deepEqual(budgetLines(low).map((l) => l.replace(/#\d+/g, '#n')), [
    'request budget low: 499 of 1000 requests left this hour; not gating #n, #n in this run',
    `request budget: 499 of 1,000 left; this run ${own(low)} requests; gated 1 of 3`,
  ]);
  // over the cap: the PRs open, not the PRs this sweep's turn holds
  const many = gate(crowd(45, { rateRemaining: 4000, rateLimit: 5000 }), { event: sweepEvent() });
  assert.deepEqual(budgetLines(many), [`request budget: 4,000 of 5,000 left; this run ${own(many)} requests; gated 40 of 45`]);
  // a PR whose gating threw is not gated, nor one found closed when read
  const rough = crowd(3, { rateRemaining: 4881, rateLimit: 5000 });
  rough.fail = [/pulls\/102$/];
  rough.prs[103] = pr(103, headOf(2), { state: 'closed' });
  const tried = gate(rough, { event: sweepEvent() });
  assert.equal(tried.code, 1, 'the PR whose gating threw fails the run');
  assert.equal(writes(tried).length, 1);
  assert.deepEqual(budgetLines(tried), [`request budget: 4,881 of 5,000 left; this run ${own(tried)} requests; gated 1 of 3`]);
  // an event run that wasn't stopped logs none
  assert.deepEqual(budgetLines(gate(cleanWorld({ rateRemaining: 4000, rateLimit: 5000 }))), []);
});

test('an event naming one pull request makes no rate-limit call', () => {
  const r = gate(cleanWorld({ rateRemaining: 0 }));
  assert.equal(r.code, 0, r.stderr);
  assert.equal(r.calls.some((c) => c.args[1] === 'rate_limit'), false);
});

// The PRs whose ledgers a gate run's new check runs carry, in the order it posted them.
const postedFor = (r) => writes(r).filter((x) => x.method === 'POST').map((x) => readLedger(x.body.output.text).pr);

test('a budget stop cuts a follow-up too, and the shared head still reads the shared-head failure', () => {
  // PR 7 and PR 8 share B; the event names PR 7 and PR 9, so PR 8 is queued behind PR 9 as a follow-up.
  const w = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B), 9: pr(9, C) }, open: [7, 8, 9], rateRemaining: 0 });
  w.commitPulls = { [B]: [7, 8] };
  const r = gate(w, { event: runEvent(laneRun('codex', B), [7, 9]) });
  assert.equal(r.code, 0, r.stderr);
  // PR 7, the first, is gated and finds PR 8 on its head; the stop then cuts PR 9 and PR 8
  assert.deepEqual(postedFor(r), [7]);
  assert.match(r.stderr, /^request budget low: 0 of 1000 requests left this hour; not gating #9, #8 in this run$/m);
  assert.deepEqual(required(w, B), done('failure', SHARED));
});

test('a budget stop names a pull request gated once already in this run as such', () => {
  // The event names PR 8, then PR 7. PR 8 is gated first, alone on B. While it writes, PR 7 is
  // pushed to B, so PR 7's gating finds the head shared and queues PR 8 again; the hour's budget
  // is plenty at the first read and spent from the second on.
  const w = cleanWorld({ prs: { 7: pr(7, C), 8: pr(8, B) }, open: [7, 8], commitPulls: { [B]: [8] } });
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', B, { pr: 8 });
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', B, { pr: 8 });
  w.onWrite = () => {
    w.onWrite = null;
    w.prs[7] = pr(7, B);
    w.commitPulls[B] = [7, 8];
  };
  let reads = 0;
  Object.defineProperty(w, 'rateRemaining', { get: () => ((reads += 1) === 1 ? 1000 : 0) });
  const r = gate(w, { event: runEvent(laneRun('codex', B), [8, 7]) });
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(postedFor(r), [8, 7]);
  assert.match(r.stderr, /^request budget low: 0 of 1000 requests left this hour; not gating #8 again in this run$/m);
  assert.deepEqual(required(w, B), done('failure', SHARED));
});

test("a sweep's follow-ups count against its cap: one past 40 is left, and the head it shares reads the shared-head failure", () => {
  // 41 open PRs: the one outside this sweep's turn shares the head of the turn's first
  const w = crowd(41, { rateRemaining: 1000 });
  const order = sweepOrder(w.open, Math.floor(Date.parse(NOW) / (3 * 60 * 60 * 1000)));
  const [first, out] = [order[0], order[40]];
  const shared = w.prs[first].head.sha;
  w.prs[out] = pr(out, shared);
  w.commitPulls = { [shared]: [first, out] };
  const r = gate(w, { event: sweepEvent() });
  assert.equal(r.code, 0, r.stderr);
  const posted = postedFor(r);
  assert.equal(new Set(posted).size, 40);
  assert.equal(posted.includes(out), false, `#${out} was gated`);
  assert.deepEqual(required(w, shared), done('failure', SHARED));
  assert.match(r.stderr, /^request budget: 1,000 of 1,000 left; this run \d+ requests; gated 40 of 41$/m);
});

// --- an empty class list ----------------------------------------------------------------

test('an empty codex_classes is a configuration error posted as a failure, never every class passing', () => {
  for (const mode of ['enforce', 'shadow']) {
    const w = cleanWorld({ rules: { main: fixture(`risk-paths-${mode}.yml`) } });
    const r = gate(w, { config: { ...CONFIG, codex_classes: [] } });
    assert.equal(r.code, 0, r.stderr);
    const write = onlyWrite(r);
    assert.equal(write.body.name, mode === 'shadow' ? 'review-gate (shadow)' : 'review-gate');
    // shadow mode never fails a pull request: its config errors read success with the error in the title
    assert.equal(write.body.conclusion, mode === 'shadow' ? 'success' : 'failure');
    assert.match(write.body.output.title, /config error: codex_classes is empty/);
  }
  const off = world({ rules: { main: fixture('risk-paths-no-key.yml') } });
  assert.deepEqual(writes(gate(off, { config: { ...CONFIG, codex_classes: [] } })), [], 'the gate is off: nothing is posted');
});

// --- a Codex item's explanation ---------------------------------------------------------

// A Codex review comment as the lane posts one, unmarked: the review, then the trailer.
function codexComment(id, review) {
  return comment(id, 'github-actions[bot]', `### Codex review\n\n${review}\n\nVERDICT: REGRESSION\n`);
}

test("the due file carries each due finding's detail, a string on every one: a Codex item's explanation, else empty", () => {
  const w = cleanWorld();
  // an earlier Claude finding, in a ledger written before findings had a detail
  w.checkRuns[B] = [checkRun(801, 'review-gate', B, ledgerText([finding('claude:31')]))];
  w.issueComments[7] = [
    codexComment(
      81,
      [
        '- [P1] Stop retrying on a 4xx reply — ./src/app.py:40-42',
        '  The loop retries every status,',
        '  so a rejected request goes out five times.',
        '- [P2] Count the skipped rows — ./src/rows.py:3',
      ].join('\n')
    ),
  ];
  const dueOut = scratch();
  const r = gate(w, { dueOut });
  assert.equal(r.code, 0, r.stderr);
  const [claude, codex] = dueFiles(dueOut);
  assert.deepEqual(claude.map((d) => d.findings.map((f) => [f.id, f.detail])), [[['claude:31', '']]]);
  const explained = 'The loop retries every status,\nso a rejected request goes out five times.';
  assert.deepEqual(codex.map((d) => d.findings.map((f) => [f.id, f.text, f.where, f.detail])), [
    [
      ['codex:c81:0', 'Stop retrying on a 4xx reply — ./src/app.py:40-42', './src/app.py:40-42', explained],
      ['codex:c81:1', 'Count the skipped rows — ./src/rows.py:3', './src/rows.py:3', ''],
    ],
  ]);
  // the ledger keeps them too, and nothing was cut to fit
  const made = onlyWrite(r);
  assert.deepEqual(verdict(made.body), pending('waiting: re-check of 3 earlier finding(s)'));
  assert.ok(made.body.output.text.startsWith('<!-- review-gate-ledger v1 -->\n'), made.body.output.text.slice(0, 80));
  assert.deepEqual(readLedger(made.body.output.text).findings.map((f) => [f.id, f.detail]), [
    ['claude:31', ''],
    ['codex:c81:0', explained],
    ['codex:c81:1', ''],
  ]);
});

test("a due Codex finding's detail is at most 2000 characters (code points), its cut mark the last of them", () => {
  const prose = 'The loop retries every status. '.repeat(100);
  const w = cleanWorld();
  w.issueComments[7] = [
    codexComment(
      81,
      [
        '- [P1] Stop retrying on a 4xx reply — ./src/app.py:40-42',
        `  ${prose}`,
        '- [P1] Free the lock on the error path — ./src/lock.py:9',
        `  ${'\u{1F600}'.repeat(2500)}`,
      ].join('\n')
    ),
  ];
  const dueOut = scratch();
  assert.equal(gate(w, { dueOut }).code, 0);
  const [, codex] = dueFiles(dueOut);
  const [long, wide] = codex[0].findings.map((f) => f.detail);
  assert.equal([...long].length, 2000);
  assert.equal(long, `${prose.slice(0, 1999)}…`);
  // 2000 code points, 3999 UTF-16 units: the limit counts code points, and no emoji is split
  assert.equal([...wide].length, 2000);
  assert.equal(wide.length, 3999);
  assert.equal(wide, `${'\u{1F600}'.repeat(1999)}…`);
});

test('a ledger too large for its check run cuts explanations, the longest first, never a finding, and its text says so', () => {
  const item = (i, why) => [`- [P1] Finding ${i} — ./src/f${i}.py:${i}`, `  ${why}`];
  const long = (i) => `Finding ${i} explained. ${'The loop retries every status. '.repeat(70)}`;
  const items = (from, to) => Array.from({ length: to - from }, (_, k) => item(from + k, long(from + k))).flat();
  const w = cleanWorld();
  // two comments of 20 long items each, and two short ones
  w.issueComments[7] = [
    codexComment(81, [...items(0, 20), ...item(20, 'A short explanation.'), ...item(21, 'x'.repeat(500))].join('\n')),
    codexComment(82, items(22, 42).join('\n')),
  ];
  const dueOut = scratch();
  const r = gate(w, { dueOut });
  assert.equal(r.code, 0, r.stderr);
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 42 earlier finding(s)'));
  const text = write.body.output.text;
  const size = Buffer.byteLength(text, 'utf8');
  assert.ok(size <= 65535, `${size} bytes`);
  const said = text.match(
    /^Cut to fit: a check run's text holds at most 65535 bytes, so the explanations of 40 finding\(s\) were cut to (\d+) characters each, the longest first; no finding was dropped\.\n\n<!-- review-gate-ledger v1 -->\n/
  );
  assert.ok(said, text.slice(0, 300));
  const cap = Number(said[1]);
  assert.ok(cap > 500 && cap < 2000, `cut to ${cap}`);
  // as long as fits: one character more on each of the 40 would not
  assert.ok(size + 40 > 65535, `${size} bytes`);
  const ids = [...Array.from({ length: 22 }, (_, i) => `codex:c81:${i}`), ...Array.from({ length: 20 }, (_, i) => `codex:c82:${i}`)];
  const findings = readLedger(text).findings;
  assert.deepEqual(findings.map((f) => f.id), ids);
  for (const f of findings) {
    const i = Number(f.text.match(/^Finding (\d+) /)[1]);
    if (i === 20) assert.equal(f.detail, 'A short explanation.');
    else if (i === 21) assert.equal(f.detail, 'x'.repeat(500));
    else assert.equal(f.detail, `${long(i).slice(0, cap - 1)}…`, f.id);
  }
  // the ledger flags exactly the explanations it cut: the 40 long ones
  const flagged = (list) => list.filter((f) => f.cut === true).map((f) => f.id);
  assert.deepEqual(flagged(findings), ids.filter((id) => !['codex:c81:20', 'codex:c81:21'].includes(id)));
  // the due file is no check run's text: its details are cut only to 2000 characters
  const [, codex] = dueFiles(dueOut);
  assert.deepEqual(codex.map((d) => d.findings.length), [20]);
  for (const f of codex[0].findings) assert.ok([...f.detail].length <= 2000, f.id);
  // The next run reads that ledger back, its explanations cut, and the same reviews: each
  // finding it already holds takes its explanation from the review again, so the due file
  // carries it whole (to 2000 characters); its identity and state are as recorded.
  const nextOut = scratch();
  const next = gate(w, { dueOut: nextOut });
  assert.equal(next.code, 0, next.stderr);
  const [, again] = dueFiles(nextOut);
  assert.deepEqual(again.map((d) => d.findings.map((f) => f.id)), [ids.slice(0, 20)]);
  for (const f of again[0].findings) {
    const i = Number(f.text.match(/^Finding (\d+) /)[1]);
    assert.equal(f.detail, `${long(i).slice(0, 1999)}…`, f.id);
  }
  const without = ({ detail, ...rest }) => rest;
  const posted = writes(next).find((x) => x.method === 'POST');
  const reposted = readLedger(posted.body.output.text).findings;
  assert.deepEqual(reposted.map(without), findings.map(without));
  // restored whole, the same 40 are cut and flagged again
  assert.deepEqual(flagged(reposted), flagged(findings));
});

// A Codex finding whose explanation an earlier ledger cut to 15 characters, flagged so; its
// comment is gone, so no review restores it.
const cutEarlier = finding('codex:c55:0', { prio: 1, detail: 'The loop retri…', cut: true });

test('a ledger that fits whole keeps the cut flag on an explanation no review restores', () => {
  const w = cleanWorld();
  w.checkRuns[B] = [checkRun(4801, 'review-gate', B, ledgerText([cutEarlier]))];
  const made = onlyWrite(gate(w));
  assert.deepEqual(verdict(made.body), pending('waiting: re-check of 1 earlier finding(s)'));
  assert.ok(made.body.output.text.startsWith('<!-- review-gate-ledger v1 -->\n'), made.body.output.text.slice(0, 80));
  assert.deepEqual(readLedger(made.body.output.text).findings, [cutEarlier]);
});

test('a ledger cut to fit keeps the cut flag on an explanation already shorter than the cut, which it leaves as it is', () => {
  const item = (i, why) => [`- [P1] Finding ${i} — ./src/f${i}.py:${i}`, `  ${why}`];
  const long = (i) => `Finding ${i} explained. ${'The loop retries every status. '.repeat(70)}`;
  const items = (from, to) => Array.from({ length: to - from }, (_, k) => item(from + k, long(from + k))).flat();
  const w = cleanWorld();
  w.checkRuns[B] = [checkRun(4801, 'review-gate', B, ledgerText([cutEarlier]))];
  // two comments of 20 long items each: the ledger no longer fits whole
  w.issueComments[7] = [codexComment(81, items(0, 20).join('\n')), codexComment(82, items(20, 40).join('\n'))];
  const r = gate(w);
  assert.equal(r.code, 0, r.stderr);
  const write = onlyWrite(r);
  assert.deepEqual(verdict(write.body), pending('waiting: re-check of 41 earlier finding(s)'));
  const text = write.body.output.text;
  const said = text.match(/^Cut to fit: .* so the explanations of 40 finding\(s\) were cut to (\d+) characters each/);
  assert.ok(said, text.slice(0, 300));
  assert.ok(Number(said[1]) > 15, `cut to ${said[1]}`);
  assert.deepEqual(readLedger(text).findings.find((f) => f.id === cutEarlier.id), cutEarlier);
});

test('a ledger a run carries over, merged from two check runs, is cut to fit the same way, every finding kept', () => {
  // each fits on its own; together they hold 40 explanations of 2000 characters
  const many = (from) =>
    Array.from({ length: 20 }, (_, i) => finding(`codex:c${from + i}:0`, { prio: 1, detail: 'x'.repeat(2000) }));
  const ids = [...many(100), ...many(200)].map((f) => f.id);
  const runs = () => [checkRun(4401, 'review-gate', B, ledgerText(many(100))), checkRun(4402, 'review-gate', B, ledgerText(many(200)))];
  const fitted = (text) => {
    const size = Buffer.byteLength(text, 'utf8');
    assert.ok(size <= 65535, `${size} bytes`);
    assert.match(
      text,
      /^Cut to fit: a check run's text holds at most 65535 bytes, so the explanations of 40 finding\(s\) were cut to \d+ characters each, the longest first; no finding was dropped\.\n\n/
    );
    assert.deepEqual(readLedger(text).findings.map((f) => f.id), ids);
  };
  // a lane error keeps the ledger the run started from
  const flaky = cleanWorld({ fail: [/actions\/runs\/556$/] });
  flaky.checkRuns[B] = runs();
  flaky.issueComments[7] = [comment(76, 'github-actions[bot]', fixture('lost-findings.md', { RUN_ID: '556' }))];
  const write = onlyWrite(gate(flaky));
  assert.match(write.body.output.title, /^lane error: Claude run 556, which posted lost findings, could not be read/);
  fitted(write.body.output.text);
  // so does a head another open pull request shares
  const shared = cleanWorld({ prs: { 7: pr(7, B), 8: pr(8, B) }, open: [7, 8], commitPulls: { [B]: [7, 8] } });
  shared.checkRuns[B] = runs();
  const [seven] = writes(gate(shared));
  assert.deepEqual(verdict(seven.body), done('failure', SHARED));
  fitted(seven.body.output.text);
});

// --- the due file, as the re-check reads it ----------------------------------------------

// The re-check job (review-gate.yml recheck-codex) hands review-gate-recheck.mjs the due file
// compute wrote, as it is. Here that file comes from a gate run: an explanation an earlier
// ledger cut and flagged (cutEarlier), one a review gives whole, and an item with none.
test('the re-check reads the due file the gate writes: each finding with its detail, a cut one as the ledger kept it', async () => {
  const w = cleanWorld();
  w.checkRuns[B] = [checkRun(4801, 'review-gate', B, ledgerText([cutEarlier]))];
  w.issueComments[7] = [
    codexComment(
      81,
      [
        '- [P1] Stop retrying on a 4xx reply — ./src/app.py:40-42',
        '  The loop retries every status,',
        '  so a rejected request goes out five times.',
        '- [P2] Count the skipped rows — ./src/rows.py:3',
      ].join('\n')
    ),
  ];
  const dueOut = scratch();
  const r = gate(w, { dueOut });
  assert.equal(r.code, 0, r.stderr);
  // The earlier finding as the ledger held it, its explanation cut and flagged; the review's
  // two as new findings of an unmarked comment, which names no head.
  const fromReview = {
    lane: 'codex',
    blocking: true,
    first_head: null,
    state: 'open',
    rechecks: 0,
    last_rechecked_head: null,
    split: false,
    disputed: false,
    closed_head: null,
    evidence: null,
  };
  const explained = 'The loop retries every status,\nso a rejected request goes out five times.';
  const dueFile = join(dueOut, 'due-codex.json');
  assert.deepEqual(JSON.parse(readFileSync(dueFile, 'utf8')), [
    {
      pr: 7,
      head_sha: B,
      base_ref: 'main',
      findings: [
        {
          id: 'codex:c55:0',
          lane: 'codex',
          prio: 1,
          blocking: true,
          where: 'src/app.py:12',
          text: 'The retry loop never stops on a 4xx reply.',
          detail: 'The loop retri…',
          cut: true,
          first_head: A,
          state: 'open',
          rechecks: 0,
          last_rechecked_head: null,
          split: false,
          disputed: false,
          closed_head: null,
          evidence: null,
        },
        {
          ...fromReview,
          id: 'codex:c81:0',
          prio: 1,
          where: './src/app.py:40-42',
          text: 'Stop retrying on a 4xx reply — ./src/app.py:40-42',
          detail: explained,
        },
        {
          ...fromReview,
          id: 'codex:c81:1',
          prio: 2,
          where: './src/rows.py:3',
          text: 'Count the skipped rows — ./src/rows.py:3',
          detail: '',
        },
      ],
    },
  ]);

  // The re-check's run on that file, against the same GitHub: the flagged files at the due
  // head, served raw as the contents API serves them to it; a model that answers each call
  // for the finding the call names.
  const app = 'def fetch(url):\n    for attempt in range(5):\n        reply = get(url)\n        if reply.status < 500:\n            return reply\n';
  const rows = 'def count(rows):\n    return len(rows)\n';
  w.raw.push([new RegExp(`/contents/src/app\\.py -f ref=${B} `), app], [new RegExp(`/contents/src/rows\\.py -f ref=${B} `), rows]);
  const requests = [];
  const run = { status: 'not_fixed', remedy_asked: 'stop on a 4xx reply', evidence: 'src/app.py:2 for attempt in range(5):' };
  const fetch = async (url, init) => {
    const body = JSON.parse(init.body);
    requests.push({ url, body });
    const text = JSON.stringify({ id: body.text.format.schema.properties.id.enum[0], ...run });
    const answer = { status: 'completed', output: [{ type: 'message', content: [{ type: 'output_text', text }] }] };
    return new Response(JSON.stringify(answer), { status: 200, headers: { 'content-type': 'application/json' } });
  };
  const out = join(scratch(), 'recheck-codex.json');
  const said = [];
  const code = await recheckMain(['--repo', REPO, '--lane', 'codex', '--due', dueFile, '--model', 'gpt-5.6-sol', '--out', out], {
    gh: fakeGh(w).gh,
    fetch,
    env: { OPENAI_API_KEY: 'stand-in-key' },
    sleep: async () => assert.fail('the re-check waited'),
    abortAfter: () => new AbortController().signal,
    stdout: (s) => said.push(s),
    stderr: (s) => said.push(s),
  });
  assert.equal(code, 0, said.join(''));
  // Two runs a finding, in the due file's order, each reading the finding's text and then its
  // detail in one block: the cut explanation as the ledger kept it, its cut mark last, and
  // after the block a note that it was cut; the item with none, its text alone. Only the cut
  // one has the note.
  const earlier = (request) => request.body.input.split('\n\nCODE\n')[0];
  const cut = [
    'EARLIER FINDINGS',
    'Finding codex:c55:0, at "src/app.py:12":',
    '```',
    'The retry loop never stops on a 4xx reply.',
    '',
    'The loop retri…',
    '```',
    "[DETAIL CUT: the explanation was cut when the gate's record was full; only its start is shown.]",
  ].join('\n');
  const whole = [
    'EARLIER FINDINGS',
    'Finding codex:c81:0, at "./src/app.py:40-42":',
    '```',
    'Stop retrying on a 4xx reply — ./src/app.py:40-42',
    '',
    'The loop retries every status,',
    'so a rejected request goes out five times.',
    '```',
  ].join('\n');
  const none = ['EARLIER FINDINGS', 'Finding codex:c81:1, at "./src/rows.py:3":', '```', 'Count the skipped rows — ./src/rows.py:3', '```'].join('\n');
  assert.deepEqual(requests.map(earlier), [cut, cut, whole, whole, none, none]);
  // each beside its file at the due head
  for (const [i, path, text] of [
    [0, 'src/app.py', app],
    [2, 'src/app.py', app],
    [4, 'src/rows.py', rows],
  ]) {
    assert.ok(requests[i].body.input.includes(`\nThe flagged file, "${path}", at that commit:\n\`\`\`\n${text}\`\`\`\n`), `call ${i + 1}`);
  }
  // and every one re-checked, the cut one too, and handed back as it was sent
  const [{ findings: sent }] = JSON.parse(readFileSync(dueFile, 'utf8'));
  assert.deepEqual(JSON.parse(readFileSync(out, 'utf8')), [
    {
      schema: 1,
      pr: 7,
      lane: 'codex',
      head_sha: B,
      results: [
        { id: 'codex:c55:0', finding: sent[0], runs: [run, run] },
        { id: 'codex:c81:0', finding: sent[1], runs: [run, run] },
        { id: 'codex:c81:1', finding: sent[2], runs: [run, run] },
      ],
    },
  ]);
});

const depBot = (sha) =>
  commit(sha, { author: { login: 'dependabot[bot]' }, committer: { login: 'web-flow' }, commit: { verification: { verified: true } } });
const depBotVerdict = (commits) => {
  const w = world({ prs: { 7: pr(7, B, { user: { login: 'dependabot[bot]' } }) } });
  w.commits[7] = commits;
  return verdict(onlyWrite(gate(w)).body);
};

test("a dependency bot's commit list without the head being judged is no proof", () => {
  // a list GitHub gave while the head was another commit, every commit on it the bot's
  assert.deepEqual(depBotVerdict([depBot(C)]), pending('waiting: Claude review'), 'a later head');
  assert.deepEqual(depBotVerdict([depBot(A)]), pending('waiting: Claude review'), 'an earlier head');
});

test("a dependency bot's whole commit list passes wherever the head stands in it", () => {
  // GitHub documents no order for the list
  assert.deepEqual(depBotVerdict([depBot(A), depBot(B)]), done('success', 'skipped by design: dependency bot'), 'head last');
  assert.deepEqual(depBotVerdict([depBot(B), depBot(A)]), done('success', 'skipped by design: dependency bot'), 'head first');
});

// --- results carried to a head with the same patch ------------------------------------------

const hex = (n) => n.toString(16).padStart(40, '0');
// main as each merge found it, and the head each merge made
const MAIN = [1, 2, 3, 4, 5, 6, 7].map((n) => hex(0x100 + n));
const MERGE = [1, 2, 3, 4, 5, 6].map((n) => hex(0x200 + n));

// What GitHub's comparison says of a changed file: its blob at the later commit, and the hunks.
const changed = (filename, patch, over = {}) => ({
  filename,
  status: 'modified',
  sha: hex(0x900),
  additions: (patch.match(/^\+/gm) ?? []).length,
  deletions: (patch.match(/^-/gm) ?? []).length,
  patch,
  ...over,
});
const compared = (base, files, status = 'diverged') => ({ status, merge_base_commit: { sha: base }, files });
const OWN_CHANGE = changed('src/app.py', '@@ -10,3 +10,4 @@ def run():\n a\n+b\n c\n d');
const ELSEWHERE = changed('docs/x.md', '@@ -1 +1 @@\n-x\n+y', { sha: hex(0x901) });

// PR #7, reviewed by both lanes at head A, then main merged into it once for each head of `heads`.
// The gate ran at A, where the pull request's changes are `first`; each new head's own lane runs
// have only started.
function mergedWorld({ heads = MERGE, first = [OWN_CHANGE], own = () => [OWN_CHANGE], moved = [ELSEWHERE], ledger = [] } = {}) {
  const w = world({ prs: { 7: pr(7, A) } });
  w.runs[A] = [laneRun('claude', A), laneRun('codex', A)];
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', A);
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A);
  w.patches[`main...${A}`] = compared(MAIN[0], first);
  w.files[7] = first;
  w.commits[7] = [commit(A)];
  if (ledger.length > 0) w.checkRuns[A] = [checkRun(4000, 'review-gate', A, ledgerText(ledger))];
  heads.forEach((head, i) => {
    w.runs[head] = ['claude', 'codex'].map((lane, k) => laneRun(lane, head, { id: 1000 + 10 * i + k, status: 'in_progress', conclusion: null }));
    w.patches[`main...${head}`] = compared(MAIN[i + 1], own(i));
    w.patches[`${MAIN[0]}...${MAIN[i + 1]}`] = compared(MAIN[0], moved, 'ahead');
    for (let k = 1; k <= i; k += 1) w.patches[`${MAIN[k]}...${MAIN[i + 1]}`] = compared(MAIN[k], moved, 'ahead');
    w.compare[`${A}...${head}`] = 'ahead';
    w.commits[7].push(commit(head));
  });
  return w;
}

// The gate's run on the push that made `head`, where the pull request changes the files that
// GitHub's comparison there lists.
function push(w, before, head, opts = {}) {
  w.prs[7] = pr(7, head);
  w.files[7] = w.patches[`main...${head}`]?.files?.filter((f) => f.filename) ?? w.files[7];
  return gate(w, { event: syncEvent(before, head), ...opts });
}
const atHead = (w, sha) => w.checkRuns[sha].at(-1);
// What the gate says at the first merge when both reviews of A carry over and nothing is open.
const BOTH_CARRIED = done('success', 'clean: both reviews cleared this patch (Claude at aaaaaaa, Codex at aaaaaaa)');

test('merges from main carry both reviews, use up no re-check, and a push that changes the patch does', () => {
  // The finding was raised at D and has been re-checked twice, last at A. Five re-checks cap it.
  const open = finding('claude:41', { first_head: D, rechecks: 2, last_rechecked_head: A });
  const w = mergedWorld({ ledger: [open] });
  gate(w, { event: syncEvent(D, A) });
  let before = A;
  for (const head of MERGE) {
    const dueOut = scratch();
    const r = push(w, before, head, { dueOut });
    assert.deepEqual(verdict(atHead(w, head)), done('failure', 'open findings: 1'), r.stderr);
    assert.deepEqual([entry(atHead(w, head), 'claude:41').rechecks, r.stdout], [2, 'recheck_claude=false\nrecheck_codex=false\n']);
    assert.match(atHead(w, head).output.summary, /carried over from aaaaaaa/);
    before = head;
  }
  // The author's own push: the patch is another one, so both lanes must review it, and the finding is due.
  w.runs[C] = [laneRun('claude', C, { id: 1100 }), laneRun('codex', C, { id: 1101 })];
  w.patches[`main...${C}`] = compared(MAIN[6], [changed('src/app.py', '@@ -10,3 +10,4 @@ def run():\n a\n+B\n c\n d', { sha: hex(0x902) })]);
  const r = push(w, before, C, { dueOut: scratch() });
  assert.deepEqual(verdict(atHead(w, C)), pending('waiting: re-check of 1 earlier finding(s)'), r.stderr);
  assert.match(r.stdout, /recheck_claude=true/);
});

test('a clean pull request stays passed through merges from main, until a run of its own there says otherwise', () => {
  const w = mergedWorld();
  gate(w, { event: syncEvent(D, A) });
  assert.deepEqual(verdict(atHead(w, A)), done('success', 'clean: both reviews cleared aaaaaaa'));
  for (const [i, head] of MERGE.entries()) push(w, i ? MERGE[i - 1] : A, head);
  assert.equal(required(w, MERGE[5]).conclusion, 'success', 'the first review still carries at the sixth merge');
  const onA = { claude: { head: A, run: 901 }, codex: { head: A, run: 902 } };
  assert.deepEqual(readLedger(atHead(w, MERGE[5]).output.text).lanes, onA);
  // Codex's own run on the last head ends with a finding: that run counts there, not the carried one.
  w.runs[MERGE[5]][1] = laneRun('codex', MERGE[5], { id: 1051 });
  w.artifacts['1051/review-gate-lane-codex'] = laneResult('codex', MERGE[5], {
    run_id: 1051,
    verdict_text: '- [P1] Stop the retry — src/app.py:11\n\nVERDICT: REGRESSION',
  });
  gate(w, { event: runEvent(w.runs[MERGE[5]][1]) });
  assert.deepEqual(required(w, MERGE[5]), done('failure', 'open findings: 1'));
  assert.deepEqual(readLedger(atHead(w, MERGE[5]).output.text).lanes, { ...onA, codex: { head: MERGE[5], run: 1051 } });
});

test('a carried review is never recorded as one of the new head: the record keeps what each lane did there, and the title and a line name the head it is from', () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  gate(w, { event: syncEvent(D, A) });
  // Codex has reviewed the merged head itself; Claude's run there has only started
  w.runs[MERGE[0]][1] = laneRun('codex', MERGE[0], { id: 1001 });
  w.artifacts['1001/review-gate-lane-codex'] = laneResult('codex', MERGE[0], { run_id: 1001 });
  push(w, A, MERGE[0]);
  const { title, summary } = atHead(w, MERGE[0]).output;
  assert.equal(title, `clean: both reviews cleared this patch (Claude at aaaaaaa, Codex at ${MERGE[0].slice(0, 7)})`);
  const { lanes, head_sha: head, verdict: said } = readReviews(summary);
  assert.deepEqual([head, said], [MERGE[0], 'success']);
  assert.deepEqual([lanes.claude.status, lanes.claude.reason, lanes.claude.run_id, lanes.claude.head_sha], ['pending', 'running', null, null]);
  assert.deepEqual([lanes.codex.status, lanes.codex.run_id, lanes.codex.head_sha], ['reviewed', 1001, MERGE[0]]);
  const lines = summary.split('\n');
  assert.equal(lines[2], `Reviews on ${MERGE[0].slice(0, 7)}: Claude running; Codex reviewed.`);
  assert.equal(lines[4], "Claude's review is carried over from aaaaaaa: this pull request's own changes are the same there.");
});

test('a finding he accepted stays accepted over a merge from main', () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A, { verdict_text: '- [P1] Stop the retry — src/app.py:11\n\nVERDICT: REGRESSION' });
  gate(w, { event: syncEvent(D, A) });
  const line = atHead(w, A).output.summary.match(/`(\/accept-finding codex:902\.1:0 [0-9a-f]{12})`/)[1];
  push(w, A, MERGE[0]);
  assert.deepEqual(verdict(atHead(w, MERGE[0])), done('failure', 'open findings: 1'));
  assert.ok(atHead(w, MERGE[0]).output.summary.includes(`\`${line}\``), 'the line stays the same on the merged head');
  w.issueComments[7] = [comment(81, 'topcoder1', line, OWN)];
  push(w, A, MERGE[0]);
  assert.equal(atHead(w, MERGE[0]).conclusion, 'success');
  assert.match(atHead(w, MERGE[0]).output.title, /; 1 finding accepted by topcoder1/);
});

// A lane's own run on `head`, and how it ended.
const ended = (w, head, lane, conclusion, over = null) => {
  const k = lane === 'claude' ? 0 : 1;
  const run = laneRun(lane, head, { id: w.runs[head][k].id, conclusion });
  w.runs[head][k] = run;
  if (over !== null) w.artifacts[`${run.id}/review-gate-lane-${lane}`] = laneResult(lane, head, { run_id: run.id, ...over });
  return run;
};

test('a run of its own that was cancelled on the new head, or skipped every job, leaves the carried review standing', () => {
  for (const conclusion of ['cancelled', 'skipped']) {
    const w = mergedWorld({ heads: MERGE.slice(0, 2) });
    gate(w, { event: syncEvent(D, A) });
    for (const lane of ['claude', 'codex']) ended(w, MERGE[0], lane, conclusion);
    push(w, A, MERGE[0]);
    assert.deepEqual(required(w, MERGE[0]), BOTH_CARRIED, conclusion);
    push(w, MERGE[0], MERGE[1]);
    assert.deepEqual(required(w, MERGE[1]), BOTH_CARRIED, conclusion);
  }
});

test('a run of its own that ended any other way without a result counts on the new head, and no older review carries past it', () => {
  // A lane that finds something it can't post fails on purpose, or leaves no result.
  const failed = 'lane error: Codex run failed; re-run it if it crashed, or push a fix if it posted findings';
  const nothing = 'lane error: Codex left no readable result; re-run it';
  for (const [conclusion, over, title] of [
    ['failure', null, failed],
    ['timed_out', null, failed],
    ['success', null, nothing],
    ['success', { outcome: 'error', verdict_text: undefined }, nothing],
  ]) {
    const name = `${conclusion} ${JSON.stringify(over)}`;
    const w = mergedWorld({ heads: MERGE.slice(0, 3) });
    gate(w, { event: syncEvent(D, A) });
    push(w, A, MERGE[0]);
    const run = ended(w, MERGE[0], 'codex', conclusion, over);
    // the caller's queue replaced the gate run this run's end started: the ledgers still name A
    push(w, MERGE[0], MERGE[1]);
    assert.deepEqual(required(w, MERGE[1]), pending('waiting: Codex review'), `${name}: the next merge, no gate run between`);
    push(w, MERGE[1], MERGE[2]);
    assert.deepEqual(required(w, MERGE[2]), pending('waiting: Codex review'), `${name}: the merge after it`);
    // Codex's run on A reports late: it is older than the one that ended this way
    gate(w, { event: runEvent(w.runs[A][1]) });
    assert.deepEqual(required(w, MERGE[2]), pending('waiting: Codex review'), `${name}: after an older run's report`);
    // re-run where it ended this way, it leaves a review of the same patch
    ended(w, MERGE[0], 'codex', 'success', {});
    gate(w, { event: sweepEvent() });
    assert.equal(required(w, MERGE[2]).conclusion, 'success', `${name}: once re-run there`);

    const seen = mergedWorld({ heads: MERGE.slice(0, 2) });
    gate(seen, { event: syncEvent(D, A) });
    push(seen, A, MERGE[0]);
    ended(seen, MERGE[0], 'codex', conclusion, over);
    gate(seen, { event: runEvent(run) });
    assert.deepEqual(required(seen, MERGE[0]), done('failure', title), `${name}: on the head itself`);
    gate(seen, { event: sweepEvent() });
    assert.deepEqual(required(seen, MERGE[0]), done('failure', title), `${name}: at the next sweep`);
    push(seen, MERGE[0], MERGE[1]);
    gate(seen, { event: sweepEvent() });
    assert.deepEqual(required(seen, MERGE[1]), pending('waiting: Codex review'), `${name}: at the next merge`);
  }
});

test('no review older than a run the gate saw fail is carried, whatever that run or a later one does next', () => {
  const again = (w, head, lane, status, conclusion) => {
    const run = w.runs[head].find((r) => r.id === { claude: 1000, codex: 1001 }[lane]);
    Object.assign(run, { status, conclusion, run_attempt: 2 });
    return run;
  };
  const waits = pending('waiting: Codex review');
  for (const [name, next] of [
    ['re-run, and a sweep before it ends', (w) => {
      again(w, MERGE[0], 'codex', 'in_progress', null);
      gate(w, { event: sweepEvent() });
      return [MERGE[0], waits];
    }],
    ['re-run, and the next merge cancels that', (w) => {
      again(w, MERGE[0], 'codex', 'completed', 'cancelled');
      push(w, MERGE[0], MERGE[1]);
      push(w, MERGE[1], MERGE[2]);
      return [MERGE[2], waits];
    }],
    ['a second run on that head, still going', (w) => {
      w.runs[MERGE[0]].push(laneRun('codex', MERGE[0], { id: 1005, status: 'in_progress', conclusion: null }));
      gate(w, { event: sweepEvent() });
      return [MERGE[0], waits];
    }],
    ['Claude ended there too, and a run on the first head reports late', (w) => {
      ended(w, MERGE[0], 'claude', 'success', {});
      again(w, MERGE[0], 'codex', 'completed', 'cancelled');
      push(w, MERGE[0], MERGE[1]);
      gate(w, { event: runEvent(w.runs[A][0]) });
      return [MERGE[1], waits];
    }],
    ['another patch between, taken back', (w) => {
      w.runs[B] = [laneRun('claude', B, { id: 1100, status: 'completed', conclusion: 'cancelled' }), laneRun('codex', B, { id: 1101, conclusion: 'success' })];
      w.artifacts['1101/review-gate-lane-codex'] = laneResult('codex', B, { run_id: 1101 });
      w.patches[`main...${B}`] = compared(MAIN[1], [changed('src/app.py', '@@ -10,3 +10,4 @@ def run():\n a\n+B\n c\n d', { sha: hex(0x902) })]);
      w.compare[`${MERGE[0]}...${B}`] = 'ahead';
      push(w, MERGE[0], B);
      push(w, B, MERGE[1]);
      return [MERGE[1], waits];
    }],
    ['the comparison with that head fails', (w) => {
      w.fail.push(new RegExp(`compare/main\\.\\.\\.${MERGE[0]}`));
      push(w, MERGE[0], MERGE[1]);
      return [MERGE[1], pending('waiting: Claude review')];
    }],
  ]) {
    const w = mergedWorld({ heads: MERGE.slice(0, 3) });
    gate(w, { event: syncEvent(D, A) });
    push(w, A, MERGE[0]);
    gate(w, { event: runEvent(ended(w, MERGE[0], 'codex', 'failure')) });
    assert.equal(required(w, MERGE[0]).conclusion, 'failure', name);
    const [head, title] = next(w);
    assert.deepEqual(required(w, head), title, name);
  }
});

test('a run on its second attempt has ended once, though no gate run saw that', () => {
  // Codex failed on the merged head, its gate run was replaced in the queue, and it runs again
  for (const again of [{ status: 'in_progress', conclusion: null }, { status: 'completed', conclusion: 'cancelled' }]) {
    const w = mergedWorld({ heads: MERGE.slice(0, 2) });
    gate(w, { event: syncEvent(D, A) });
    push(w, A, MERGE[0]);
    assert.deepEqual(required(w, MERGE[0]), BOTH_CARRIED);
    Object.assign(w.runs[MERGE[0]][1], again, { run_attempt: 2 });
    gate(w, { event: sweepEvent() });
    assert.notEqual(required(w, MERGE[0]).conclusion, 'success', again.status);
    push(w, MERGE[0], MERGE[1]);
    assert.deepEqual(required(w, MERGE[1]), pending('waiting: Codex review'), again.status);
  }
});

test('a newer run on the same head hides none that ended without a result', () => {
  // Codex failed on the merged head; the gate run that started was replaced by the one of a
  // reopening, which starts a second Codex run
  const w = mergedWorld({ heads: MERGE.slice(0, 2) });
  gate(w, { event: syncEvent(D, A) });
  ended(w, MERGE[0], 'codex', 'failure');
  w.runs[MERGE[0]].push(laneRun('codex', MERGE[0], { id: 1005, status: 'in_progress', conclusion: null }));
  push(w, A, MERGE[0]);
  assert.deepEqual(required(w, MERGE[0]), pending('waiting: Codex review'));
  // the next merge, whose push cancels the second run, and no gate run saw the head between
  for (const seen of [true, false]) {
    if (!seen) w.checkRuns = { [A]: w.checkRuns[A] };
    w.runs[MERGE[0]].at(-1).status = 'completed';
    w.runs[MERGE[0]].at(-1).conclusion = 'cancelled';
    push(w, MERGE[0], MERGE[1]);
    assert.deepEqual(required(w, MERGE[1]), pending('waiting: Codex review'), `the gate saw it: ${seen}`);
  }
});

test('where the comparison with one earlier head fails, no review is carried from another', () => {
  // Codex failed on the first merge, and no gate run saw it
  const w = mergedWorld({ heads: MERGE.slice(0, 2) });
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  ended(w, MERGE[0], 'codex', 'failure');
  w.fail.push(new RegExp(`compare/main\\.\\.\\.${MERGE[0]}`));
  push(w, MERGE[0], MERGE[1]);
  assert.deepEqual(required(w, MERGE[1]), pending('waiting: Claude review'));
});

test('a run found to have failed is kept in the ledger, though a comparison with another head fails', () => {
  // Codex failed on the first merge, which only the next push names, and the ledger's head can't be compared then
  const w = mergedWorld({ heads: MERGE.slice(0, 3) });
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  ended(w, MERGE[0], 'codex', 'failure');
  w.fail.push(new RegExp(`compare/main\\.\\.\\.${A}`));
  push(w, MERGE[0], MERGE[1]);
  assert.deepEqual(required(w, MERGE[1]), pending('waiting: Claude review'));
  w.fail = [];
  push(w, MERGE[1], MERGE[2]);
  assert.deepEqual(required(w, MERGE[2]), pending('waiting: Codex review'));
});

test('a push back to an earlier head forgets no later run that failed', () => {
  const w = mergedWorld({ heads: MERGE.slice(0, 2) });
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  gate(w, { event: runEvent(ended(w, MERGE[0], 'codex', 'failure')) });
  push(w, MERGE[0], A);
  // that push's own runs, which the next merge cancels
  w.runs[A].push(...['claude', 'codex'].map((lane, i) => laneRun(lane, A, { id: 1200 + i, status: 'completed', conclusion: 'cancelled' })));
  push(w, A, MERGE[1]);
  assert.deepEqual(required(w, MERGE[1]), pending('waiting: Codex review'));
});

test('ledgers gathered where a dropped head has none carry no review: one under it may have named a newer run', () => {
  // A is rebased to R1, where Codex fails; main is merged in, and that push's gate run is
  // replaced by the one of a second rebase, R2, which drops the merge and R1 with it
  const [R1, M, R2] = MERGE;
  const w = mergedWorld({ heads: [R1, M, R2] });
  gate(w, { event: syncEvent(D, A) });
  w.compare[`${A}...${R1}`] = 'diverged';
  w.commits[7] = [commit(R1)];
  w.forcePushed[7] = [A];
  push(w, A, R1);
  gate(w, { event: runEvent(ended(w, R1, 'codex', 'failure')) });
  for (const lane of ['claude', 'codex']) ended(w, M, lane, 'cancelled');
  w.commits[7] = [commit(R2)];
  w.forcePushed[7] = [A, M];
  push(w, M, R2);
  assert.deepEqual(required(w, R2), pending('waiting: Claude review'));
});

test('ledgers gathered after an old force-push still name a run that failed', () => {
  // Claude still reviews A, in a run no push cancels, when main is merged in twice and Codex fails
  // on the first merge; the report of Claude's run then replaces the second merge's gate run
  const OLDER = hex(0x5a0);
  for (const ledgers of [[checkRun(3900, 'review-gate', OLDER, ledgerText([]))], []]) {
    const w = mergedWorld({ heads: MERGE.slice(0, 2) });
    w.forcePushed[7] = [OLDER];
    w.checkRuns[OLDER] = ledgers;
    Object.assign(w.runs[A][0], { status: 'in_progress', conclusion: null });
    gate(w, { event: syncEvent(OLDER, A) });
    push(w, A, MERGE[0]);
    gate(w, { event: runEvent(ended(w, MERGE[0], 'codex', 'failure')) });
    ended(w, MERGE[0], 'claude', 'cancelled');
    w.prs[7] = pr(7, MERGE[1]);
    gate(w, { event: runEvent(Object.assign(w.runs[A][0], { status: 'completed', conclusion: 'success' })) });
    assert.deepEqual(required(w, MERGE[1]), pending('waiting: Codex review'), `the dropped head's ledgers: ${ledgers.length}`);
  }
});

test('an old force-push whose head has its ledger costs later merges no review', () => {
  const OLDER = hex(0x5a0);
  const w = mergedWorld({ heads: MERGE.slice(0, 3) });
  w.forcePushed[7] = [OLDER];
  w.checkRuns[OLDER] = [checkRun(3900, 'review-gate', OLDER, ledgerText([]))];
  gate(w, { event: syncEvent(OLDER, A) });
  push(w, A, MERGE[0]);
  // the report of the first merge's cancelled run replaces the second merge's gate run
  w.prs[7] = pr(7, MERGE[1]);
  gate(w, { event: runEvent(ended(w, MERGE[0], 'codex', 'cancelled')) });
  assert.deepEqual(required(w, MERGE[1]), BOTH_CARRIED);
  push(w, MERGE[1], MERGE[2]);
  assert.deepEqual(required(w, MERGE[2]), BOTH_CARRIED);
});

test('a push back to an older base reads the newer head for what it is: the same patch', () => {
  const back = (w) => {
    for (let i = 0; i < 3; i += 1) for (let j = 0; j < i; j += 1) w.patches[`${MAIN[i]}...${MAIN[j]}`] = compared(MAIN[j], [], 'behind');
  };
  // Codex failed on the second merge, and the gate run that started was replaced by the push's
  const w = mergedWorld({ heads: MERGE.slice(0, 2) });
  back(w);
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  push(w, MERGE[0], MERGE[1]);
  ended(w, MERGE[1], 'codex', 'failure');
  push(w, MERGE[1], MERGE[0]);
  assert.deepEqual(required(w, MERGE[0]), pending('waiting: Codex review'));
  // and a finding closed on a merge stays closed where the merge is undone
  const closed = finding('claude:41', { first_head: D, state: 'closed', closed_head: MERGE[0], rechecks: 5, last_rechecked_head: MERGE[0], evidence: 'it stops now' });
  const v = mergedWorld({ heads: MERGE.slice(0, 1) });
  back(v);
  gate(v, { event: syncEvent(D, A) });
  push(v, A, MERGE[0]);
  const last = atHead(v, MERGE[0]);
  last.output.text = writeLedger({ ...readLedger(last.output.text), findings: [closed] });
  v.compare[`${MERGE[0]}...${A}`] = 'behind';
  push(v, MERGE[0], A);
  assert.equal(entry(atHead(v, A), 'claude:41').state, 'closed');
});

test('a comparison that fails is asked once a gate run, however many commits it is held against', () => {
  const open = [41, 42, 43, 44].map((n, i) => finding(`claude:${n}`, { first_head: hex(0x300 + i), last_rechecked_head: hex(0x310 + i), rechecks: 1 }));
  const w = mergedWorld({ heads: MERGE.slice(0, 1), ledger: open });
  gate(w, { event: syncEvent(D, A) });
  for (const f of open) w.patches[`main...${f.first_head}`] = compared(MAIN[0], [OWN_CHANGE]);
  // the head's own, then the one of the two bases
  for (const pair of [`main...${MERGE[0]}`, `${MAIN[0]}...${MAIN[1]}`]) {
    w.fail = [{ test: (line) => line.includes(`compare/${pair}`) }];
    w.checkRuns[MERGE[0]] = [];
    const r = push(w, A, MERGE[0]);
    assert.equal(r.calls.filter((c) => c.args.join(' ').includes(`compare/${pair}`)).length, 1, pair);
  }
});

test('a comparison that fails holds a closed finding closed, and the next run goes on', () => {
  // closed at its fifth re-check on the first merge: opened again, it would need Jonathan for good
  const closed = finding('claude:41', { first_head: D, state: 'closed', closed_head: MERGE[0], rechecks: 5, last_rechecked_head: MERGE[0], evidence: 'it stops now' });
  const w = mergedWorld({ heads: MERGE.slice(0, 2) });
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  const last = atHead(w, MERGE[0]);
  last.output.text = writeLedger({ ...readLedger(last.output.text), findings: [closed] });
  w.compare[`${MERGE[0]}...${A}`] = 'behind';
  w.compare[`${MERGE[0]}...${MERGE[1]}`] = 'diverged';
  const broken = new RegExp(`compare/main\\.\\.\\.${MERGE[0]}`);
  w.fail.push(broken);
  assert.equal(push(w, MERGE[0], MERGE[1]).code, 1);
  assert.deepEqual(required(w, MERGE[1]), pending(READ_FAILED));
  w.fail = [];
  gate(w, { event: sweepEvent() });
  assert.deepEqual(required(w, MERGE[1]), BOTH_CARRIED);
  assert.equal(entry(atHead(w, MERGE[1]), 'claude:41').state, 'closed');
});

test("a comparison whose answer can't be read holds the head, and opens no closed finding", () => {
  const closed = finding('claude:41', { first_head: D, state: 'closed', closed_head: D, rechecks: 5, last_rechecked_head: D, evidence: 'it stops now' });
  const w = mergedWorld({ heads: [], ledger: [closed] });
  w.compare[`${D}...${A}`] = 'sideways';
  assert.equal(gate(w, { event: syncEvent(D, A) }).code, 1);
  assert.deepEqual(required(w, A), pending(READ_FAILED));
  w.compare[`${D}...${A}`] = 'ahead';
  gate(w, { event: sweepEvent() });
  assert.equal(required(w, A).conclusion, 'success');
});

test('a fix that is taken back brings the finding back with it', () => {
  const FIXED = changed('src/app.py', '@@ -10,3 +10,5 @@ def run():\n a\n+b\n+fixed\n c\n d', { sha: hex(0x911) });
  const fixed = { status: 'fixed', evidence: 'src/app.py:12 stops' };
  for (const [name, spoil, ledger, id] of [
    ['raised at the head the fix is taken back to', (w) => (w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A, { verdict_text: P1_REVIEW })), [], 'codex:902.1:0'],
    ['older, and still open there', () => {}, [finding('claude:41', { first_head: D, last_rechecked_head: A, rechecks: 1 })], 'claude:41'],
  ]) {
    const w = mergedWorld({ heads: [], ledger });
    spoil(w);
    gate(w, { event: syncEvent(D, A) });
    assert.deepEqual(required(w, A), done('failure', 'open findings: 1'), name);
    // B fixes it: a re-check closes it while B's own reviews still run
    const lanesOn = (head, from) => ['claude', 'codex'].map((lane, k) => laneRun(lane, head, { id: from + k, status: 'in_progress', conclusion: null }));
    w.runs[B] = lanesOn(B, 1000);
    w.patches[`main...${B}`] = compared(MAIN[0], [FIXED], 'ahead');
    w.compare[`${A}...${B}`] = 'ahead';
    w.commits[7].push(commit(B));
    const rechecks = scratch();
    const lane = id.split(':')[0];
    const judged = entry(atHead(w, A), id);
    writeFileSync(join(rechecks, `recheck-${lane}.json`), JSON.stringify([{ schema: 1, pr: 7, lane, head_sha: B, results: [{ id, finding: judged, runs: [fixed, fixed] }] }]));
    push(w, A, B, { rechecks });
    assert.equal(entry(atHead(w, B), id).state, 'closed', name);
    // C takes the fix back: its patch is A's again
    w.runs[B] = w.runs[B].map((r) => ({ ...r, status: 'completed', conclusion: 'cancelled' }));
    w.runs[C] = lanesOn(C, 1010);
    w.patches[`main...${C}`] = compared(MAIN[0], [OWN_CHANGE], 'ahead');
    w.compare[`${B}...${C}`] = 'ahead';
    w.compare[`${A}...${C}`] = 'ahead';
    w.compare[`${B}...${A}`] = 'behind';
    w.commits[7].push(commit(C));
    const r = push(w, B, C, { dueOut: scratch() });
    assert.deepEqual(required(w, C), pending('waiting: re-check of 1 earlier finding(s)'), `${name}: A's reviews never saw the fix`);
    assert.match(r.stdout, new RegExp(`recheck_${lane}=true`), name);
    // that re-check finds it unfixed, and a merge from main after it uses up no other
    const still = { status: 'not_fixed', evidence: 'src/app.py:12 loops' };
    const answer = (head, runs) => writeFileSync(join(rechecks, `recheck-${lane}.json`), JSON.stringify([{ schema: 1, pr: 7, lane, head_sha: head, results: [{ id, finding: judged, runs }] }]));
    answer(C, [still, still]);
    gate(w, { event: syncEvent(B, C), rechecks });
    const { rechecks: used } = entry(atHead(w, C), id);
    const F = MERGE[3];
    w.runs[F] = lanesOn(F, 1015);
    w.patches[`main...${F}`] = compared(MAIN[0], [OWN_CHANGE], 'ahead');
    for (const sha of [A, B, C]) w.compare[`${sha}...${F}`] = 'ahead';
    w.commits[7].push(commit(F));
    push(w, C, F, { dueOut: scratch() });
    assert.deepEqual([required(w, F), entry(atHead(w, F), id).rechecks], [done('failure', 'open findings: 1'), used], name);
    // the next head puts it back, with B's patch: one more re-check closes the finding again
    const E = MERGE[4];
    for (const sha of [C, F]) w.runs[sha] = w.runs[sha].map((run) => ({ ...run, status: 'completed', conclusion: 'cancelled' }));
    w.runs[E] = lanesOn(E, 1020);
    w.patches[`main...${E}`] = compared(MAIN[0], [FIXED], 'ahead');
    for (const sha of [A, B, C, F]) w.compare[`${sha}...${E}`] = 'ahead';
    w.commits[7].push(commit(E));
    answer(E, [fixed, fixed]);
    push(w, F, E, { rechecks });
    assert.equal(entry(atHead(w, E), id).state, 'closed', name);
    for (const each of ['claude', 'codex']) gate(w, { event: runEvent(ended(w, E, each, 'success', {})) });
    assert.deepEqual(required(w, E), done('success', `clean: both reviews cleared ${E.slice(0, 7)}`), name);
  }
});

test('a rebase that changes nothing reopens no finding closed before the head it carries its reviews from', () => {
  const Z = hex(0x777);
  const closed = finding('claude:41', { first_head: D, state: 'closed', closed_head: Z, rechecks: 5, last_rechecked_head: Z, evidence: 'it stops now' });
  const w = mergedWorld({ heads: [MERGE[0]], ledger: [closed] });
  // Z had another patch; A came after it, so A keeps it closed
  w.patches[`main...${Z}`] = compared(MAIN[0], [changed('src/app.py', '@@ -10,3 +10,4 @@ def run():\n a\n+earlier\n c\n d', { sha: hex(0x9bb) })]);
  w.compare[`${Z}...${A}`] = 'ahead';
  gate(w, { event: syncEvent(D, A) });
  assert.equal(required(w, A).conclusion, 'success');
  w.compare[`${A}...${MERGE[0]}`] = 'diverged';
  w.compare[`${Z}...${MERGE[0]}`] = 'diverged';
  push(w, A, MERGE[0]);
  assert.deepEqual(required(w, MERGE[0]), BOTH_CARRIED);
  // until the reviews are the head's own, as on any head that dropped Z (review-gate.yml's known limits)
  for (const lane of ['claude', 'codex']) gate(w, { event: runEvent(ended(w, MERGE[0], lane, 'success', {})) });
  assert.deepEqual(required(w, MERGE[0]), done('failure', 'needs Jonathan: 1 finding(s) disputed or re-checked 5 times'));
});

test('a review made against another base branch, or one that names none, is not carried', () => {
  for (const base of ['feature', undefined, null]) {
    const w = mergedWorld({ heads: [MERGE[0]] });
    // reviewed while the pull request went into a branch that already held some of its changes
    w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A, { base_ref: base });
    gate(w, { event: syncEvent(D, A) });
    assert.equal(required(w, A).conclusion, 'success', 'on its own head it counts as before');
    push(w, A, MERGE[0]);
    assert.deepEqual(required(w, MERGE[0]), pending('waiting: Codex review'), String(base));
  }
});

test("a skip is not carried: the lane's own run on the new head says whether it still skips", () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A, { outcome: 'skipped', skip_reason: 'cost_gate_small', verdict_text: undefined });
  gate(w, { event: syncEvent(D, A) });
  assert.deepEqual(required(w, A), done('success', 'skipped by design: Codex: cost_gate_small'));
  push(w, A, MERGE[0]);
  assert.deepEqual(required(w, MERGE[0]), pending('waiting: Codex review'));
  // the pass on Codex's own skip says where Claude's review is from
  ended(w, MERGE[0], 'codex', 'success', { outcome: 'skipped', skip_reason: 'cost_gate_small', verdict_text: undefined });
  gate(w, { event: runEvent(w.runs[MERGE[0]][1]) });
  assert.deepEqual(required(w, MERGE[0]), done('success', "skipped by design: Codex: cost_gate_small; Claude's review is of this patch at aaaaaaa"));
});

test("a comparison that doesn't list the pull request's own files counts as changed", () => {
  // alike at both heads, so nothing else tells: cut short, or not a comparison with the base branch
  for (const [name, both] of [
    ['a file short', [OWN_CHANGE]],
    ['no file', []],
    ['another file', [OWN_CHANGE, { ...ELSEWHERE, filename: 'docs/z.md' }]],
  ]) {
    const w = mergedWorld({ heads: [MERGE[0]], first: both, own: () => both, moved: [] });
    const listed = [OWN_CHANGE, ELSEWHERE];
    w.files[7] = listed;
    gate(w, { event: syncEvent(D, A) });
    w.prs[7] = pr(7, MERGE[0]);
    gate(w, { event: syncEvent(A, MERGE[0]) });
    assert.deepEqual(required(w, MERGE[0]), pending('waiting: Claude review'), name);
  }
});

test('a pull request of 300 files counts as changed: GitHub may have cut the earlier list', () => {
  for (const [n, title] of [
    [299, BOTH_CARRIED],
    [300, pending('waiting: Claude review')],
  ]) {
    const files = Array.from({ length: n }, (_, i) => ({ ...OWN_CHANGE, filename: `src/f${i}.py` }));
    const w = mergedWorld({ heads: [MERGE[0]], first: files, own: () => files });
    gate(w, { event: syncEvent(D, A) });
    push(w, A, MERGE[0]);
    assert.deepEqual(required(w, MERGE[0]), title, `${n} files`);
  }
});

// main's own change to the file of the pull request, five lines longer and above its hunk
const ABOVE = changed('src/app.py', '@@ -1,2 +1,7 @@\n a\n+1\n+2\n+3\n+4\n+5\n b', { sha: hex(0x903) });
const shifted = (by, over = {}) => ({ ...OWN_CHANGE, sha: hex(0x904), patch: OWN_CHANGE.patch.replace('-10,3 +10,4', `-${10 + by},3 +${10 + by},4`), ...over });

test('the same patch where main changed the same file too is told by its lines, each hunk moved as main moved it', () => {
  for (const [name, own, moved, same, line = '+b'] of [
    ['main grew above the hunk', [shifted(5)], [ABOVE], true],
    ['main changed only below it', [shifted(0)], [changed('src/app.py', '@@ -40,2 +40,3 @@\n a\n+1\n b')], true],
    ['the hunk moved further than main moved it', [shifted(9)], [ABOVE], false],
    ['the hunk stayed where main moved it', [shifted(0)], [ABOVE], false],
    ['main changed lines the hunk shows', [shifted(1)], [changed('src/app.py', '@@ -8,3 +8,4 @@\n a\n+1\n b\n c')], false],
    ['main changed lines the hunk shows, and others above it', [shifted(6)], [changed('src/app.py', `${ABOVE.patch}\n@@ -8,3 +13,4 @@\n a\n+1\n b\n c`)], false],
    ['other words in the hunk', [shifted(5, { patch: '@@ -15,3 +15,4 @@ def run():\n a\n+B\n c\n d' })], [ABOVE], false],
    ['GitHub gives no patch', [shifted(5, { patch: undefined })], [ABOVE], false],
    ['GitHub gives a cut patch', [shifted(5, { additions: 2 })], [ABOVE], false],
    ["GitHub cuts main's patch", [shifted(5)], [{ ...ABOVE, patch: ABOVE.patch.slice(0, -3) }], false],
    ['GitHub cuts a hunk that only deletes', [shifted(5, { deletions: 1 })], [ABOVE], false],
    ['text gh shows alike for a control character', [shifted(5, { patch: shifted(5).patch.replace('+b', '+^A') })], [ABOVE], false, '+^A'],
    ['text GitHub shows alike for bytes that are no UTF-8', [shifted(5, { patch: shifted(5).patch.replace('+b', '+\uFFFD') })], [ABOVE], false, '+\uFFFD'],
    ['a caret before a small letter', [shifted(5, { patch: shifted(5).patch.replace('+b', '+^a') })], [ABOVE], true, '+^a'],
    ["the merge kept the pull request's whole file and dropped what main added to it", [changed('src/app.py', '@@ -1,7 +1,2 @@\n a\n-1\n-2\n-3\n-4\n-5\n b\n@@ -15,3 +10,4 @@ def run():\n a\n+b\n c\n d', { sha: OWN_CHANGE.sha })], [ABOVE], false],
    ['one more hunk, below the first', [shifted(5, { additions: 2, patch: `${shifted(5).patch}\n@@ -40 +41,2 @@\n e\n+f` })], [ABOVE], false],
    ['main went back', [OWN_CHANGE], 'behind', false],
    ['main at the two merges has two histories', [OWN_CHANGE], 'diverged', false],
    ['main renamed the file', [shifted(5)], [{ ...ABOVE, status: 'renamed', filename: 'src/new.py', previous_filename: 'src/app.py' }], false],
    ['main left the file alone and it reads otherwise', [{ ...OWN_CHANGE, sha: hex(0x905) }], [ELSEWHERE], false],
    ['one more file', [OWN_CHANGE, ELSEWHERE], [], false],
    ['a file fewer', [], [], false],
    ['another file', [{ ...OWN_CHANGE, filename: 'src/b.py' }], [], false],
    ['now deleted', [{ ...OWN_CHANGE, status: 'removed' }], [], false],
    ['now said to be another file renamed', [{ ...OWN_CHANGE, previous_filename: 'src/old.py' }], [], false],
    ['more files on main than GitHub lists', [OWN_CHANGE], Array(300).fill(ELSEWHERE), false],
  ]) {
    const first = [{ ...OWN_CHANGE, patch: OWN_CHANGE.patch.replace('+b', line) }];
    const w = mergedWorld({ heads: [MERGE[0]], first, own: () => own, moved: Array.isArray(moved) ? moved : [ELSEWHERE] });
    if (!Array.isArray(moved)) w.patches[`${MAIN[0]}...${MAIN[1]}`].status = moved;
    gate(w, { event: syncEvent(D, A) });
    const r = push(w, A, MERGE[0]);
    assert.deepEqual(verdict(atHead(w, MERGE[0])), same ? BOTH_CARRIED : pending('waiting: Claude review'), `${name}\n${r.stderr}`);
  }
});

test('one file or one hunk that changed among others that did not makes another patch', () => {
  const second = (line, sha) => changed('src/b.py', `@@ -1,2 +1,3 @@\n x\n+${line}\n y`, { sha: hex(sha) });
  const hunksAt = (from, line, sha) =>
    changed('src/app.py', `@@ -${from},3 +${from},4 @@\n a\n+b\n c\n d\n@@ -${from + 50},2 +${from + 51},3 @@\n x\n+${line}\n y`, { sha: hex(sha) });
  const waits = pending('waiting: Claude review');
  for (const [name, first, own, moved, title] of [
    ['the second of two files', [OWN_CHANGE, second('safe()', 0x940)], [OWN_CHANGE, second('unsafe()', 0x941)], ELSEWHERE, waits],
    ['the first of two files', [second('safe()', 0x940), OWN_CHANGE], [second('unsafe()', 0x941), OWN_CHANGE], ELSEWHERE, waits],
    ['neither file', [OWN_CHANGE, second('safe()', 0x940)], [OWN_CHANGE, second('safe()', 0x940)], ELSEWHERE, BOTH_CARRIED],
    ['one of two hunks in a file main changed too', [hunksAt(10, 'safe()', 0x950)], [hunksAt(15, 'unsafe()', 0x951)], ABOVE, waits],
    ['neither hunk', [hunksAt(10, 'safe()', 0x950)], [hunksAt(15, 'safe()', 0x951)], ABOVE, BOTH_CARRIED],
  ]) {
    const w = mergedWorld({ heads: [MERGE[0]], first, own: () => own, moved: [moved] });
    gate(w, { event: syncEvent(D, A) });
    push(w, A, MERGE[0]);
    assert.deepEqual(required(w, MERGE[0]), title, name);
  }
});

test('a file whose changes GitHub gives no way to compare counts as changed, though both readings are alike', () => {
  const renamed = { ...OWN_CHANGE, filename: 'src/new.py', previous_filename: 'src/app.py', status: 'renamed' };
  const onEmpty = changed('src/app.py', '@@ -0,0 +1 @@\n+b');
  for (const [name, first, own, moved] of [
    ['it has no blob', { ...OWN_CHANGE, sha: null }, { ...OWN_CHANGE, sha: null }, ELSEWHERE],
    ['the pull request renamed it, and main changed it', renamed, { ...shifted(5), ...renamed, sha: hex(0x904), patch: shifted(5).patch }, ABOVE],
    ['it was empty before, and main wrote to it too', onEmpty, { ...onEmpty, sha: hex(0x904) }, changed('src/app.py', '@@ -0,0 +1,2 @@\n+1\n+2')],
  ]) {
    const w = mergedWorld({ heads: [MERGE[0]], first: [first], own: () => [own], moved: [moved] });
    gate(w, { event: syncEvent(D, A) });
    push(w, A, MERGE[0]);
    assert.deepEqual(verdict(atHead(w, MERGE[0])), pending('waiting: Claude review'), name);
  }
});

test('a patch that cannot be compared counts as changed, and holds nothing else up', () => {
  for (const [name, spoil] of [
    ['the comparison fails', (w) => w.fail.push(/compare\/main\.\.\./)],
    ['the comparison of main fails', (w) => w.fail.push(new RegExp(`compare/${MAIN[0]}`))],
    ['no files in it', (w) => delete w.patches[`main...${A}`].files],
    ['a file with no name', (w) => delete w.patches[`main...${MERGE[0]}`].files[0].filename],
    ['no merge base', (w) => (w.patches[`main...${MERGE[0]}`].merge_base_commit = null)],
    ['no merge base at either head', (w) => [A, MERGE[0]].forEach((sha) => (w.patches[`main...${sha}`].merge_base_commit = null))],
    ['a file that says nothing of its blob, at either head', (w) => [A, MERGE[0]].forEach((sha) => (w.patches[`main...${sha}`].files = [{ ...OWN_CHANGE, sha: undefined }]))],
  ]) {
    const w = mergedWorld({ heads: [MERGE[0]], own: () => [{ ...OWN_CHANGE }], ledger: [finding('claude:41', { first_head: A })] });
    gate(w, { event: syncEvent(D, A) });
    w.patches[`main...${A}`] = { ...w.patches[`main...${A}`] };
    spoil(w);
    const r = push(w, A, MERGE[0], { dueOut: scratch() });
    assert.equal(r.code, 0, `${name}\n${r.stderr}`);
    assert.deepEqual(verdict(atHead(w, MERGE[0])), pending('waiting: re-check of 1 earlier finding(s)'), name);
    assert.match(r.stderr, /counts as changed/, name);
  }
});

test('a finding closed on a commit a rebase dropped stays closed while the patch is the same', () => {
  const closed = finding('claude:41', { first_head: D, state: 'closed', closed_head: A, rechecks: 1, last_rechecked_head: A, evidence: 'it stops now' });
  for (const [own, title] of [
    [[OWN_CHANGE], BOTH_CARRIED],
    [[{ ...OWN_CHANGE, sha: hex(0x905) }], pending('waiting: re-check of 1 earlier finding(s)')],
  ]) {
    const w = mergedWorld({ heads: [MERGE[0]], own: () => own, ledger: [closed] });
    w.compare[`${A}...${MERGE[0]}`] = 'diverged';
    push(w, A, MERGE[0], { dueOut: scratch() });
    assert.deepEqual(verdict(atHead(w, MERGE[0])), title);
  }
});

test('a re-check that ran on the head before a merge from main counts at the head after it', () => {
  const w = mergedWorld({ heads: MERGE.slice(0, 2), ledger: [finding('claude:41', { first_head: D })] });
  const rechecks = scratch();
  const fixed = { status: 'fixed', evidence: 'src/app.py:11 stops' };
  writeFileSync(join(rechecks, 'recheck-claude.json'), JSON.stringify([{ schema: 1, pr: 7, lane: 'claude', head_sha: MERGE[0], results: [{ id: 'claude:41', runs: [fixed, fixed] }] }]));
  push(w, MERGE[0], MERGE[1], { rechecks });
  const got = entry(atHead(w, MERGE[1]), 'claude:41');
  assert.deepEqual([got.state, got.closed_head, got.rechecks], ['closed', MERGE[1], 1]);
});

test("a finding posted on the head before the merge, which no gate run had recorded, isn't due after it", () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  gate(w, { event: syncEvent(D, A) });
  w.reviewComments[7] = [reviewComment(55, { original_commit_id: A, commit_id: A, body: '[P1] The timeout is never applied.' })];
  push(w, A, MERGE[0], { dueOut: scratch() });
  assert.deepEqual(verdict(atHead(w, MERGE[0])), done('failure', 'open findings: 1'));
});

test("Claude's claimed findings are looked for on the head its carried review ran on", () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  w.artifacts['901/review-gate-lane-claude'] = laneResult('claude', A, { claimed_count: 1 });
  w.reviewComments[7] = [reviewComment(55, { original_commit_id: A, commit_id: A, body: '[P2] Name it better.', updated_at: '2026-12-10T17:05:00Z' })];
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  assert.deepEqual(verdict(atHead(w, MERGE[0])), BOTH_CARRIED);
});

test('a head with reviews and re-checks of its own reads no patch', () => {
  const w = cleanWorld();
  const r = gate(w);
  assert.equal(required(w, B).conclusion, 'success');
  assert.ok(!touched(r, '/compare/'), 'no comparison');
});

test('only the review that is missing is read on the earlier head', () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  gate(w, { event: syncEvent(D, A) });
  ended(w, MERGE[0], 'claude', 'success', {});
  const r = push(w, A, MERGE[0]);
  assert.equal(required(w, MERGE[0]).conclusion, 'success');
  assert.ok(touched(r, 'runs/902/') && !touched(r, 'runs/901/'), "Codex's run on A, not Claude's");
});

test('a pull request into another branch is compared with that branch', () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  w.rules['release/1.x'] = w.rules.main;
  for (const [lane, id] of [['claude', 901], ['codex', 902]]) w.artifacts[`${id}/review-gate-lane-${lane}`].base_ref = 'release/1.x';
  for (const sha of [A, MERGE[0]]) {
    w.patches[`release/1.x...${sha}`] = w.patches[`main...${sha}`];
    delete w.patches[`main...${sha}`];
  }
  const into = (sha) => pr(7, sha, { base: { ref: 'release/1.x' } });
  w.prs[7] = into(A);
  gate(w, { event: syncEvent(D, A) });
  w.prs[7] = into(MERGE[0]);
  gate(w, { event: syncEvent(A, MERGE[0]) });
  assert.deepEqual(required(w, MERGE[0]), BOTH_CARRIED);
});

test('a commit a ledger names by something else than its id is never compared', () => {
  const closed = finding('claude:41', { first_head: D, state: 'closed', closed_head: '../main', rechecks: 1, last_rechecked_head: A, evidence: 'it stops now' });
  const w = mergedWorld({ heads: [MERGE[0]], ledger: [closed] });
  const r = push(w, A, MERGE[0]);
  assert.equal(entry(atHead(w, MERGE[0]), 'claude:41').state, 'open');
  assert.ok(!touched(r, '../main'));
});

test('reviews that finish on the earlier head after the merge count at the new one', () => {
  // The gate saw neither lane end at A: it ran there while both did.
  const w = mergedWorld({ heads: [MERGE[0]] });
  const finished = w.runs[A];
  w.runs[A] = finished.map((r) => ({ ...r, status: 'in_progress', conclusion: null }));
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  assert.deepEqual(verdict(atHead(w, MERGE[0])), pending('waiting: Claude review'));
  w.runs[A] = finished;
  gate(w, { event: runEvent(finished[1]) });
  assert.deepEqual(verdict(atHead(w, MERGE[0])), BOTH_CARRIED);
  // and a sweep, which names no head, finds them by the ledger
  gate(w, { event: sweepEvent() });
  assert.deepEqual(required(w, MERGE[0]), BOTH_CARRIED);
});

test('a lane that ends on the head itself has the gate compare no patch', () => {
  const w = cleanWorld();
  w.runs[B][1] = laneRun('codex', B, { status: 'in_progress', conclusion: null });
  const r = gate(w, { event: runEvent(w.runs[B][0]) });
  assert.deepEqual(required(w, B), pending('waiting: Codex review'));
  assert.ok(!touched(r, '/compare/'));
});

test('a finding a re-check closed on a merged head stays closed at the next merge, though the carried reviews are older', () => {
  const w = mergedWorld({ heads: MERGE.slice(0, 2), ledger: [finding('claude:41', { first_head: D })] });
  gate(w, { event: syncEvent(D, A) });
  const rechecks = scratch();
  const fixed = { status: 'fixed', evidence: 'src/app.py:11 stops' };
  writeFileSync(join(rechecks, 'recheck-claude.json'), JSON.stringify([{ schema: 1, pr: 7, lane: 'claude', head_sha: MERGE[0], results: [{ id: 'claude:41', runs: [fixed, fixed] }] }]));
  push(w, A, MERGE[0], { rechecks });
  assert.deepEqual(required(w, MERGE[0]), BOTH_CARRIED);
  w.compare[`${MERGE[0]}...${A}`] = 'behind';
  w.compare[`${MERGE[0]}...${MERGE[1]}`] = 'ahead';
  push(w, MERGE[0], MERGE[1]);
  assert.deepEqual(required(w, MERGE[1]), BOTH_CARRIED);
});

test('two reviews carried from two heads keep closed only what was closed before both', () => {
  // A finding closed at Z, with another patch, before both reviews, or between them.
  const Z = hex(0x777);
  for (const [name, fromA, state] of [
    ['before both', 'ahead', 'closed'],
    ['after the first', 'behind', 'open'],
  ]) {
    const w = mergedWorld({ heads: MERGE.slice(0, 2) });
    w.patches[`main...${Z}`] = compared(MAIN[0], [changed('src/app.py', '@@ -10,3 +10,4 @@ def run():\n a\n+earlier\n c\n d', { sha: hex(0x9bb) })]);
    gate(w, { event: syncEvent(D, A) });
    // no gate run saw the first merge, where Codex ended
    ended(w, MERGE[0], 'codex', 'success', {});
    const closed = finding('claude:41', { first_head: D, state: 'closed', closed_head: Z, rechecks: 1, last_rechecked_head: Z, evidence: 'it stops now' });
    const last = atHead(w, A);
    last.output.text = writeLedger({ ...readLedger(last.output.text), findings: [closed] });
    w.compare[`${Z}...${A}`] = fromA;
    w.compare[`${Z}...${MERGE[0]}`] = 'ahead';
    w.compare[`${Z}...${MERGE[1]}`] = 'diverged';
    w.checkRuns[MERGE[0]] = [];
    w.prs[7] = pr(7, MERGE[1]);
    gate(w, { event: syncEvent(MERGE[0], MERGE[1]), dueOut: scratch() });
    assert.equal(entry(atHead(w, MERGE[1]), 'claude:41').state, state, name);
    assert.equal(required(w, MERGE[1]).conclusion === 'success', state === 'closed', name);
    if (state === 'closed') assert.match(required(w, MERGE[1]).title, new RegExp(`Claude at aaaaaaa, Codex at ${MERGE[0].slice(0, 7)}`));
  }
});

test("a dependency bot's pass names no carried review, as it rests on none", () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  w.commits[7] = [depBot(A), depBot(MERGE[0])];
  const byBot = (sha) => pr(7, sha, { user: { login: 'dependabot[bot]' } });
  w.prs[7] = byBot(A);
  gate(w, { event: syncEvent(D, A) });
  w.prs[7] = byBot(MERGE[0]);
  gate(w, { event: syncEvent(A, MERGE[0]) });
  assert.deepEqual(required(w, MERGE[0]), done('success', 'skipped by design: dependency bot'));
});

const P1_REVIEW = '- [P1] Stop the loop — src/app.py:12\n\nVERDICT: REGRESSION';

test("a newer review on the push's earlier head counts over the one the ledger names", () => {
  const w = mergedWorld({ heads: MERGE.slice(0, 2) });
  gate(w, { event: syncEvent(D, A) });
  push(w, A, MERGE[0]);
  // Codex ends on the first merge with a finding just before the next push, and the gate run its end started never ran
  ended(w, MERGE[0], 'codex', 'success', { verdict_text: P1_REVIEW });
  push(w, MERGE[0], MERGE[1]);
  assert.deepEqual(required(w, MERGE[1]), done('failure', 'open findings: 1'));
});

test('of two earlier heads with the same patch, the newest review counts', () => {
  const w = mergedWorld({ heads: MERGE.slice(0, 2) });
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A, { verdict_text: P1_REVIEW });
  // Codex's own run on the first merge found nothing, and the ledger names that head.
  w.runs[MERGE[0]][1] = { ...w.runs[MERGE[0]][1], status: 'completed', conclusion: 'success' };
  w.artifacts['1001/review-gate-lane-codex'] = laneResult('codex', MERGE[0], { run_id: 1001 });
  push(w, D, MERGE[0]);
  push(w, MERGE[0], MERGE[1]);
  assert.equal(readLedger(atHead(w, MERGE[1]).output.text).lanes.codex.head, MERGE[0]);
  // The older run's own event names the older head.
  gate(w, { event: runEvent(w.runs[A][1]) });
  assert.equal(readLedger(atHead(w, MERGE[1]).output.text).lanes.codex.head, MERGE[0]);
  assert.equal(readLedger(atHead(w, MERGE[1]).output.text).findings.some((f) => f.lane === 'codex' && f.state === 'open'), false);
});

test('a finding first read from a carried review is recorded at the head that review was of', () => {
  const w = mergedWorld({ heads: [MERGE[0]] });
  w.artifacts['902/review-gate-lane-codex'] = laneResult('codex', A, { verdict_text: P1_REVIEW });
  push(w, A, MERGE[0]);
  const found = readLedger(atHead(w, MERGE[0]).output.text).findings.filter((f) => f.lane === 'codex');
  assert.deepEqual(found.map((f) => [f.first_head, f.prio, f.state]), [[A, 1, 'open']]);
  assert.equal(atHead(w, MERGE[0]).conclusion, 'failure');
});

// --- the commit status beside the check run (publish_status) ------------------------------------

const PUBLISH = { ...CONFIG, publish_status: true };
// The workflow runs of a head, oldest first, by workflow. GitHub files every check run the gate
// posts in the check suite of the head's first run, and reads no suite whose workflow has a newer
// run on the head.
const HIDDEN = ['Review Gate', 'Gitleaks', 'Review Gate'];
const SHOWN = ['Gitleaks', 'Review Gate', 'Review Gate'];

// Whether a pull request at this head could merge on a required `review-gate`, as GitHub judged
// each case in a private trial repository on 2026-12-31: it reads the newest check run unless its
// suite is hidden, and the newest commit status of the name; it needs one of the two, and each
// one it reads to be a success.
function counts(w, sha, name = 'review-gate') {
  const [first, ...later] = w.workflows[sha] ?? ['Review Gate'];
  const check = later.includes(first) ? null : required(w, sha, name);
  const status = (w.statuses[sha] ?? []).filter((x) => x.context === name).at(-1) ?? null;
  const read = [];
  if (check) read.push(check.conclusion === 'success');
  if (status) read.push(status.state === 'success');
  return read.length > 0 && read.every(Boolean);
}

test('`counts` answers as GitHub did in the trial of 2026-12-31', () => {
  const seen = [
    // the runs on the head, the check's conclusion, the newest status, could it merge
    [SHOWN, 'success', null, true],
    [HIDDEN, 'success', null, false],
    [HIDDEN, 'success', 'success', true],
    [HIDDEN, 'success', 'failure', false],
    [HIDDEN, 'success', 'pending', false],
    [SHOWN, 'success', 'failure', false],
    [SHOWN, 'failure', 'success', false],
  ];
  for (const [workflows, conclusion, state, merges] of seen) {
    const w = world({ workflows: { [B]: workflows } });
    w.checkRuns[B] = [checkRun(401, 'review-gate', B, null, { conclusion })];
    if (state) w.statuses[B] = [{ context: 'review-gate', state }];
    assert.equal(counts(w, B), merges, JSON.stringify([workflows, conclusion, state]));
  }
});

const statuses = (r) => r.calls.filter((c) => c.args.some((a) => a.includes('/statuses/')));
const blocker = () => reviewComment(55, { body: '[P1] The timeout is read but never applied.' });

test("a pass counts though GitHub hides the check suite it filed the gate's check run in", () => {
  const w = cleanWorld({ workflows: { [B]: HIDDEN } });
  const r = gate(w, { config: PUBLISH });
  assert.equal(r.code, 0, r.stderr);
  assert.equal(required(w, B).conclusion, 'success');
  assert.equal(counts(w, B), true);
  assert.deepEqual(w.statuses[B], [
    { context: 'review-gate', state: 'success', description: required(w, B).title, target_url: RUN_URL },
  ]);
});

test('a result that is not a success is on the status too, so an earlier pass there never counts for it', () => {
  const later = {
    'open findings': [(w) => (w.reviewComments[7] = [blocker()]), 'failure', 0],
    'a lane that runs again': [(w) => (w.runs[B][0].status = 'in_progress'), 'pending', 0],
    'a config error': [(w) => (w.rules.main = 'review_gate: [enforce\n'), 'failure', 0],
    'a hold on a failed read': [(w) => (w.fail = [/issues\/7\/comments/]), 'pending', 1],
  };
  for (const workflows of [HIDDEN, SHOWN]) {
    for (const [name, [change, state, code]] of Object.entries(later)) {
      const w = cleanWorld({ workflows: { [B]: workflows } });
      gate(w, { config: PUBLISH });
      assert.equal(counts(w, B), true, name);
      change(w);
      const r = gate(w, { config: PUBLISH });
      assert.equal(r.code, code, `${name}: ${r.stderr}`);
      assert.equal(w.statuses[B].at(-1).state, state, name);
      assert.equal(w.statuses[B].at(-1).description, required(w, B).title, name);
      assert.equal(counts(w, B), false, name);
      // Written before the check run, a success of another gate run could land between the two,
      // list no newer run, and be the newest status until the gate's next run.
      const made = r.calls.findIndex((c) => c.args.includes('POST') && c.args.at(-1).endsWith('/check-runs'));
      assert.ok(made >= 0 && r.calls[made + 1].args.at(-1).includes('/statuses/'), `${name}: the status comes right after the check run`);
    }
  }
});

test('a gate run that read a finding, whole inside another that read none, leaves no pass at any call of it', () => {
  const calls = gate(cleanWorld(), { config: PUBLISH }).calls.length;
  for (const workflows of [HIDDEN, SHOWN]) {
    for (let at = 1; at <= calls; at += 1) {
      const w = cleanWorld({ workflows: { [B]: workflows } });
      w.onCall = (n) => {
        if (n !== at) return;
        w.onCall = null;
        w.reviewComments[7] = [blocker()];
        gate(w, { config: PUBLISH });
      };
      gate(w, { config: PUBLISH });
      assert.equal(counts(w, B), false, `${workflows[0]} first, at call ${at} of ${calls}`);
    }
  }
});

test("another gate run's failure leaves no pass wherever its check run and its status fall among a success's writes", () => {
  // The other run posts its check run before its status, as `finish` does; here each lands before a
  // call of this run's, from its first write on, or after its last.
  const plain = gate(cleanWorld(), { config: PUBLISH });
  const first = plain.calls.findIndex((c) => c.args.includes('POST')) + 1;
  const last = plain.calls.length + 1;
  assert.ok(first > 0 && last - first >= 4, `calls ${first} to ${last}`);
  for (const workflows of [HIDDEN, SHOWN]) {
    for (let check = first; check <= last; check += 1) {
      for (let status = check; status <= last; status += 1) {
        const w = cleanWorld({ workflows: { [B]: workflows } });
        const land = (n) => {
          if (n === check) {
            const id = Math.max(7000, ...(w.checkRuns[B] ?? []).map((r) => r.id + 1));
            (w.checkRuns[B] ??= []).push(checkRun(id, 'review-gate', B, ledgerText([finding('claude:55')])));
          }
          if (n === status) (w.statuses[B] ??= []).push({ context: 'review-gate', state: 'failure' });
        };
        w.onCall = land;
        gate(w, { config: PUBLISH });
        w.onCall = null;
        land(last);
        assert.equal(counts(w, B), false, `${workflows[0]} first, check at ${check}, status at ${status}, of ${last}`);
      }
    }
  }
});

// The head's earlier results: none, or one of this pull request's own that each gate run writes over.
const earlier = {
  'a head with no result yet': () => cleanWorld({ workflows: { [B]: HIDDEN } }),
  'a head with an earlier result': () => {
    const w = cleanWorld({ workflows: { [B]: HIDDEN } });
    w.checkRuns[B] = [checkRun(401, 'review-gate', B, ledgerText([]))];
    return w;
  },
};
const failingRun = (w, id) => w.checkRuns[B].push(checkRun(id, 'review-gate', B, ledgerText([finding('claude:55')])));

test("a success is not on the status, not even for a moment, once another gate run's failure is on a check run", () => {
  for (const [name, make] of Object.entries(earlier)) {
    const plain = gate(make(), { config: PUBLISH });
    const first = plain.calls.findIndex((c) => ['POST', 'PATCH'].some((m) => c.args.includes(m))) + 1;
    const told = plain.calls.findIndex((c) => c.args.at(-1).includes('/statuses/')) + 1;
    assert.ok(first > 0 && told > first, `${name}: calls ${first} to ${told}`);
    for (let at = first; at < told; at += 1) {
      const w = make();
      w.onCall = (n) => {
        if (n === at) failingRun(((w.checkRuns[B] ??= []), w), Math.max(7000, ...w.checkRuns[B].map((r) => r.id + 1)));
      };
      gate(w, { config: PUBLISH });
      const states = (w.statuses[B] ?? []).map((x) => x.state);
      assert.ok(states.length > 0 && !states.includes('success'), `${name}, at call ${at} of ${told}: ${states}`);
    }
  }
});

test('a success is not on the status when the listing just before it fails', () => {
  for (const [name, make] of Object.entries(earlier)) {
    const told = gate(make(), { config: PUBLISH }).calls.findIndex((c) => c.args.at(-1).includes('/statuses/')) + 1;
    const w = make();
    w.onCall = (n) => {
      if (n === told - 1) w.fail = [/check-runs\?/];
    };
    const r = gate(w, { config: PUBLISH });
    assert.equal(r.code, 1, name);
    assert.deepEqual(w.statuses[B] ?? [], [], name);
    assert.equal(counts(w, B), false, name);
  }
});

test('a success taken back is off the status even when the check run that shows it cannot be marked', () => {
  const make = earlier['a head with no result yet'];
  const last = gate(make(), { config: PUBLISH }).calls.findLastIndex((c) => c.args.some((x) => x.includes(`${B}/check-runs?`))) + 1;
  const w = make();
  w.onCall = (n) => {
    if (n !== last) return;
    failingRun(w, 7005);
    w.fail = [/^api -X PATCH repos\/example\/app\/check-runs\/7000$/];
  };
  const r = gate(w, { config: PUBLISH });
  assert.equal(r.code, 1);
  assert.deepEqual(w.statuses[B].map((x) => [x.state, x.description]), [
    ['success', CLEAN.title],
    ['failure', SUPERSEDED],
  ]);
  assert.equal(counts(w, B), false);
});

test('a gate run that another one crossed says so on the status too, and fails when it cannot', () => {
  for (const refused of [false, true]) {
    const w = earlier['a head with no result yet']();
    w.onWrite = () => {
      w.onWrite = null;
      w.runs[B][1] = laneRun('codex', B, { conclusion: 'failure' });
      gate(w, { event: runEvent(w.runs[B][1]), config: PUBLISH });
      if (refused) w.fail = [/statuses/];
    };
    const r = gate(w, { event: runEvent(laneRun('claude', B)), config: PUBLISH });
    assert.deepEqual(required(w, B), pending(CROSSED));
    assert.equal(r.code, refused ? 1 : 0, r.stderr);
    assert.deepEqual([w.statuses[B].at(-1).state, w.statuses[B].at(-1).description], refused ? ['failure', LOST] : ['pending', CROSSED]);
    assert.equal(counts(w, B), false);
  }
});

test('a status GitHub refuses fails the gate run, and the rest is still written', () => {
  const w = cleanWorld({ fail: [/statuses/] });
  const r = gate(w, { config: PUBLISH });
  assert.equal(r.code, 1);
  assert.equal(required(w, B).conclusion, 'success');
  assert.match(r.stderr, /^PR #7: the commit status could not be written: gh: Bad Gateway/m);
  // A result that is not a success still marks the older pass, and its re-checks still go out.
  const later = cleanWorld({ fail: [/statuses/] });
  later.checkRuns[B] = [checkRun(401, 'review-gate', B, ledgerText([finding('claude:11')]), { conclusion: 'success' })];
  const dueOut = scratch();
  const f = gate(later, { config: PUBLISH, dueOut });
  assert.equal(f.code, 1);
  assert.equal(later.checkRuns[B][0].conclusion, 'failure');
  assert.equal(required(later, B).status, 'in_progress');
  assert.match(f.stdout, /recheck_claude=true/);
});

test('no status in shadow mode, nor where the caller asks for none', () => {
  const shadow = cleanWorld({ rules: { main: fixture('risk-paths-enforce.yml').replace('review_gate: enforce', 'review_gate: shadow') } });
  const r = gate(shadow, { config: PUBLISH });
  assert.equal(required(shadow, B, 'review-gate (shadow)').conclusion, 'success');
  assert.deepEqual(statuses(r), []);
  assert.deepEqual(statuses(gate(cleanWorld())), []);
  assert.deepEqual(statuses(gate(cleanWorld(), { config: { ...CONFIG, publish_status: false } })), []);
});

test('a result that names a file with an emoji takes an earlier pass off the status', () => {
  const w = cleanWorld({ workflows: { [B]: HIDDEN } });
  gate(w, { config: PUBLISH });
  assert.equal(counts(w, B), true);
  w.files[7] = [{ filename: '.github/workflows/ship-🚀.yml', status: 'modified' }];
  const config = { ...PUBLISH, claude_workflow: '.github/workflows/ship-🚀.yml' };
  const r = gate(w, { config });
  assert.equal(r.code, 0, r.stderr);
  assert.match(required(w, B).title, /ship-🚀\.yml/);
  assert.deepEqual([w.statuses[B].at(-1).state, w.statuses[B].at(-1).description], ['failure', required(w, B).title.replace('🚀', '?')]);
  assert.equal(counts(w, B), false);
});

test("a status's description is cut to the 140 characters GitHub takes", () => {
  const config = { ...PUBLISH, gate_workflow: `.github/workflows/${'very-long-directory-name/'.repeat(6)}gate.yml` };
  const w = world();
  w.files[7] = [{ filename: config.gate_workflow, status: 'modified' }];
  gate(w, { config });
  const { description } = w.statuses[B].at(-1);
  assert.ok(required(w, B).title.length > 140);
  assert.ok(description.length <= 140 && description.endsWith('…'), description);
});
