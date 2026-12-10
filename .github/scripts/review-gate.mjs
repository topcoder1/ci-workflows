// The review gate's GitHub reads and writes. For each pull request an event names, it
// reads the PR's state through one `gh`, has review-gate-core.mjs decide, and posts the
// result as one check run: `review-gate` (enforce) or `review-gate (shadow)` (shadow).
//
//   node review-gate.mjs gate --repo <owner/repo> --event <event JSON path> --run-url <url>
//     --scripts-sha <sha> --config <json> [--due-out <dir>] [--rechecks <dir>]
//
// --config: {gate_workflow, claude_workflow, codex_workflow, codex_classes: string[],
//   codex_paths_ignore: string[]}; the three workflows as repo paths
//   (`.github/workflows/pr-review.yml`), compared with a run's `path`, never its name.
// --event: the event payload, told apart by its shape: a `workflow_run` key → the run's
//   PRs (else the PRs of its head commit); a `pull_request` key (pull_request_target) →
//   that PR; anything else (schedule, workflow_dispatch) → every open PR, at most 100.
//   Every event computes in full: on a new head no lane has run, so it posts pending.
// --due-out <dir>: always writes due-claude.json and due-codex.json (Array<{pr, head_sha,
//   findings}>, at most 20 findings per lane across the run's PRs) and prints
//   recheck_claude=true|false and recheck_codex=true|false for GITHUB_OUTPUT, a failed
//   run included. Nothing else goes to stdout; the log goes to stderr.
// --rechecks <dir>: recheck-<lane>.json (RecheckResult[]) or a recheck-<lane>.failed marker.
//
// Off by default: with no `review_gate:` key in the base branch's .github/risk-paths.yml,
// the gate makes no check-runs call. Fail closed: a read that fails once the head's gate
// checks are known holds the check pending, keeping every ledger it carries, and nothing
// unreadable passes. Exit 1 when a PR could not be computed and posted; the next gate run
// retries.

import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

import { minimatch, parseDocument } from './classifier-deps.mjs';
import {
  codexFindings,
  decide,
  mergeLedgers,
  parseCodexItems,
  readLedger,
  reopenDropped,
  writeLedger,
} from './review-gate-core.mjs';

const CHECK_NAME = { enforce: 'review-gate', shadow: 'review-gate (shadow)' };
const GATE_NAMES = Object.values(CHECK_NAME);
// GitHub Actions: the app a GITHUB_TOKEN writes check runs as.
const ACTIONS_APP = 15368;
const RULES_PATH = '.github/risk-paths.yml';
const CLASSIFY = fileURLToPath(new URL('./classify.mjs', import.meta.url));
const CLASSES = ['blocked', 'sensitive', 'standard', 'safe_test', 'safe_deps', 'safe_config', 'trivial'];
const LANES = ['claude', 'codex'];
// The Checks API documents at most 65,535 characters for output.summary and output.text,
// counted here in UTF-8 bytes, never fewer than characters. It documents no maximum for
// output.title; its one documented title limit, an annotation's, is 255. A cut title
// stays whole as the summary's first line.
const OUTPUT_LIMIT = 65535;
const TITLE_LIMIT = 255;
const DUE_LIMIT = 20;
// File listings as claude-author-automerge.yml step classifier_verdict reads them.
const FILES_CAP = 3000;
const CONTROL = /[\u0000-\u001f\u007f]/;
const CONTROL_MARKER = '/CONTROL-CHARACTER-IN-PATH';
// A dependency-bot PR as claude-review.yml step bot_check tells one.
const BOTS = ['dependabot[bot]', 'renovate[bot]'];
const COMMITS_CAP = 250;
// What the lanes post: Claude's inline review comments and lost-findings comment, and
// Codex's review comment, marked on its last line by the run that posted it.
const CLAUDE_AUTHORS = ['claude[bot]', 'github-actions[bot]'];
const CODEX_AUTHOR = 'github-actions[bot]';
const CODEX_HEADER = '### Codex review';
const CODEX_MARKER = /<!-- review-gate run=([1-9]\d*) attempt=([1-9]\d*) head=([0-9a-f]{40}) -->$/;
const LOST_MARKER = '<!-- claude-review:lost-findings';
const LOST_RUN = /^<!-- claude-review:lost-findings run=([1-9]\d*|\?) -->/;
const LOST_ITEM = /^- (`[^`\n]+`[ \t]+-[ \t]+\S.*)$/gm;
// A Claude run found the comments it made on its head from its start to 2 minutes past its end.
const FOUND_GRACE_MS = 2 * 60 * 1000;
const FRESH = '1970-01-01T00:00:00.000Z';
// Tries at posting when another gate run updates the ledger meanwhile.
const TRIES = 3;
const SHA = /^[0-9a-f]{40}$/;
const FORCE_PUSHES = `query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      timelineItems(first: 100, after: $endCursor, itemTypes: [HEAD_REF_FORCE_PUSHED_EVENT]) {
        nodes { ... on HeadRefForcePushedEvent { beforeCommit { oid } } }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
}`;
const USAGE =
  'usage: review-gate.mjs gate --repo <owner/repo> --event <event JSON path> --run-url <url> ' +
  '--scripts-sha <sha> --config <json> [--due-out <dir>] [--rechecks <dir>]';
const FLAGS = ['repo', 'event', 'run-url', 'scripts-sha', 'config', 'due-out', 'rechecks'];

// A ledger that doesn't read: "needs Jonathan", never a fresh start.
class Unreadable extends Error {}

export function main(argv, deps = {}) {
  const stderr = deps.stderr ?? ((text) => process.stderr.write(text));
  let args;
  try {
    args = parseArgs(argv);
  } catch (e) {
    stderr(`review-gate.mjs: ${e.message}\n${USAGE}\n`);
    return 2;
  }
  try {
    const tmpRoot = deps.tmpRoot || process.env.RUNNER_TEMP || tmpdir();
    return runGate({
      ...args,
      gh: deps.gh ?? makeGh({ tmpRoot }),
      now: deps.now ?? (() => new Date().toISOString()),
      log: (line) => stderr(`${line}\n`),
      out: deps.stdout ?? ((text) => process.stdout.write(text)),
      tmpRoot,
      rules: new Map(),
      runHeads: new Map(),
    });
  } catch (e) {
    stderr(`review-gate.mjs: ${e.message}\n`);
    return 1;
  }
}

function parseArgs(argv) {
  const [command, ...rest] = argv;
  if (command !== 'gate') throw new Error(`unknown command ${JSON.stringify(command ?? '')}`);
  const flags = {};
  for (let i = 0; i < rest.length; i += 2) {
    const name = rest[i]?.startsWith('--') ? rest[i].slice(2) : '';
    if (!FLAGS.includes(name) || name in flags || rest[i + 1] === undefined) {
      throw new Error(`bad argument ${JSON.stringify(rest[i])}`);
    }
    flags[name] = rest[i + 1];
  }
  for (const name of FLAGS.slice(0, 5)) if (!flags[name]) throw new Error(`--${name} is required`);
  if (!/^[\w.-]+\/[\w.-]+$/.test(flags.repo)) throw new Error('--repo must be owner/repo');
  if (!/^[0-9a-f]{7,40}$/.test(flags['scripts-sha'])) throw new Error('--scripts-sha must be a commit');
  // The check run's details_url: GitHub wants a full URL there.
  if (!/^https:\/\/\S+$/.test(flags['run-url'])) throw new Error('--run-url must be an https URL');
  let config = null;
  try {
    config = JSON.parse(flags.config);
  } catch {
    // reported below
  }
  const workflows = ['gate_workflow', 'claude_workflow', 'codex_workflow'];
  const lists = ['codex_classes', 'codex_paths_ignore'];
  const valid =
    !!config &&
    typeof config === 'object' &&
    workflows.every((k) => typeof config[k] === 'string' && config[k] !== '') &&
    lists.every((k) => Array.isArray(config[k]) && config[k].every((x) => typeof x === 'string'));
  if (!valid)
    throw new Error(`--config must be {${workflows.join(', ')}, ${lists.map((k) => `${k}: string[]`).join(', ')}}`);
  return {
    repo: flags.repo,
    eventPath: flags.event,
    runUrl: flags['run-url'],
    scriptsSha: flags['scripts-sha'],
    config,
    dueOut: flags['due-out'],
    rechecks: flags.rechecks,
  };
}

// The real `gh`: three tries, 5 s then 10 s apart, as the repo's workflows retry. A 404
// or 422 is GitHub's answer, not a failure, so it isn't retried; the error carries its
// HTTP status. stdin is never read: a request body goes through a file (--input).
export function makeGh({ run = execFileSync, sleep = sleepMs, tmpRoot = tmpdir() } = {}) {
  return (args, opts = {}) => {
    const argv = [...args];
    let dir = null;
    if (opts.body !== undefined) {
      dir = mkdtempSync(join(tmpRoot, 'review-gate-body-'));
      writeFileSync(join(dir, 'body.json'), JSON.stringify(opts.body));
      argv.push('--input', join(dir, 'body.json'));
    }
    try {
      for (let attempt = 1; ; attempt += 1) {
        try {
          return run('gh', argv, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 1 << 30 });
        } catch (e) {
          const said = String(e.stderr ?? '').trim();
          const status = Number(said.match(/HTTP (\d{3})/)?.[1]) || null;
          if (status === 404 || status === 422 || attempt === 3) {
            const why = said.split('\n')[0] || e.message;
            throw Object.assign(new Error(`gh ${args.slice(0, 4).join(' ')}: ${why}`), { status });
          }
          sleep(attempt * 5000);
        }
      }
    } finally {
      if (dir) rmSync(dir, { recursive: true, force: true });
    }
  };
}

function sleepMs(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

// Changed files that match the base branch's `always_review:`, matched as codex-gate.mjs
// matches them (minimatch, `dot: true`).
export function alwaysReviewHits(rules, paths) {
  const globs = Array.isArray(rules?.always_review) ? rules.always_review : [];
  return paths.filter((p) => globs.some((g) => minimatch(p, g, { dot: true })));
}

// --due-out's two files and two lines are written whatever happens, a failed run included.
function runGate(ctx) {
  const due = { claude: [], codex: [] };
  let ok = true;
  try {
    ctx.event = JSON.parse(readFileSync(ctx.eventPath, 'utf8'));
    for (const number of pullRequests(ctx)) {
      try {
        const out = gatePullRequest(ctx, number);
        if (!out.ok) ok = false;
        for (const lane of LANES) {
          const room = DUE_LIMIT - due[lane].reduce((n, d) => n + d.findings.length, 0);
          const findings = (out.due?.[lane] ?? []).slice(0, Math.max(room, 0));
          if (findings.length > 0) due[lane].push({ pr: number, head_sha: out.head, findings });
        }
      } catch (e) {
        ok = false;
        ctx.log(`PR #${number}: ${e.message}`);
      }
    }
  } catch (e) {
    ok = false;
    ctx.log(`could not tell which pull requests to gate: ${e.message}`);
  }
  if (ctx.dueOut) {
    mkdirSync(ctx.dueOut, { recursive: true });
    for (const lane of LANES) writeFileSync(join(ctx.dueOut, `due-${lane}.json`), `${JSON.stringify(due[lane])}\n`);
    ctx.out(LANES.map((lane) => `recheck_${lane}=${due[lane].length > 0}\n`).join(''));
  }
  return ok ? 0 : 1;
}

function pullRequests(ctx) {
  const { event } = ctx;
  if (event.workflow_run) {
    const numbers = (event.workflow_run.pull_requests ?? []).map((p) => p?.number).filter(Number.isInteger);
    if (numbers.length > 0) return [...new Set(numbers)];
    const sha = event.workflow_run.head_sha;
    if (!SHA.test(sha ?? '')) throw new Error('the workflow_run event names no head commit');
    return [...new Set(api(ctx, `repos/${ctx.repo}/commits/${sha}/pulls?per_page=100`).map((p) => p.number))];
  }
  if (event.pull_request) {
    if (!Number.isInteger(event.pull_request.number)) throw new Error('the pull_request event names no number');
    return [event.pull_request.number];
  }
  return api(ctx, `repos/${ctx.repo}/pulls?state=open&per_page=100`).map((p) => p.number);
}

// One PR, re-read and gated at its current head. Until the head's gate checks are
// known nothing is written; from then on every outcome is posted.
function gatePullRequest(ctx, number) {
  const pr = api(ctx, `repos/${ctx.repo}/pulls/${number}`);
  if (pr.state !== 'open') {
    ctx.log(`PR #${number} is ${pr.state}: not gated`);
    return { ok: true };
  }
  const head = pr.head?.sha;
  if (!SHA.test(head ?? '')) throw new Error('the PR names no head commit');
  const rules = rulesFor(ctx, pr.base?.ref);
  if (rules.kind === 'off') {
    ctx.log(`PR #${number}: no review_gate key in ${RULES_PATH}: the gate is off`);
    return { ok: true };
  }
  // A config error is the enforce name's: the mode it would name is unknown.
  const mode = rules.mode ?? 'enforce';
  const s = { ctx, pr, number, head, rules, mode, name: CHECK_NAME[mode], headRuns: gateRuns(ctx, head) };
  if (rules.kind === 'broken') {
    return finish(
      s,
      own(s, 'failure', `config error: ${RULES_PATH} on ${rules.ref} doesn't parse`, rules.message),
      true
    );
  }
  if (rules.kind === 'bad mode') {
    const got = JSON.stringify(rules.value);
    return finish(
      s,
      own(
        s,
        'failure',
        `config error: ${RULES_PATH} on ${rules.ref}: review_gate must be shadow or enforce, got ${got}`
      ),
      true
    );
  }
  return gateHead(s);
}

function gateHead(s) {
  const { ctx } = s;
  const unreadable = (e) => finish(s, own(s, 'failure', 'needs Jonathan: ledger unreadable', e.message), true);
  const readFailed = 'waiting: a GitHub read failed; the next gate run retries';
  let start;
  let input;
  try {
    start = startingLedger(s);
    input = gateInput(s);
  } catch (e) {
    return e instanceof Unreadable ? unreadable(e) : hold(s, readFailed, e);
  }
  if (input.result) return finish(s, input.result, true);
  const checked = new Map();
  s.descends = (sha) => descends(s, checked, sha);
  for (let attempt = 1; attempt <= TRIES; attempt += 1) {
    let computed;
    try {
      computed = compute(s, input, start);
    } catch (e) {
      return hold(s, 'waiting: the gate could not compute a result; see its run', e);
    }
    // Before posting, the head's gate checks again: a newer ledger posted meanwhile (by a
    // sweep or another event) is folded in, never overwritten.
    let newer;
    try {
      s.headRuns = gateRuns(ctx, s.head);
      newer = ledgersOn(s.headRuns, s.number).filter((l) => stamp(l) > stamp(start));
    } catch (e) {
      return e instanceof Unreadable ? unreadable(e) : hold(s, readFailed, e);
    }
    if (newer.length === 0) return finish(s, computed.result, computed.keep, computed.due);
    start = mergeLedgers([start, ...newer]);
  }
  return hold(s, 'waiting: the ledger changed while the gate ran; the next gate run retries');
}

function compute(s, input, start) {
  const out = decide({ ...input, ledger: reopenDropped(start, s.descends) });
  const text = writeLedger({ ...out.ledger, updated_at: s.ctx.now() });
  if (bytes(text) > OUTPUT_LIMIT) {
    const why = `The ledger came to ${bytes(text)} bytes; a check run's text holds at most ${OUTPUT_LIMIT}.`;
    return { result: own(s, 'failure', 'needs Jonathan: ledger too large', why), keep: true };
  }
  return {
    result: { conclusion: out.conclusion, title: out.title, summary: out.summary, text },
    keep: false,
    due: out.due,
  };
}

// The core's GateInput, less the ledger; or `result`, a failure that needs no lanes.
function gateInput(s) {
  const { ctx, pr, number, head } = s;
  const files = changedFiles(ctx, number);
  if (files.problem) return { result: own(s, 'failure', files.problem) };
  const paths = [...files.paths, ...files.sources];
  const cls = classify(ctx, s.rules, paths);
  if (cls.problem) {
    return {
      result: own(s, 'failure', `config error: classify.mjs failed on ${RULES_PATH} from ${s.rules.ref}`, cls.problem),
    };
  }
  const watched = [...new Set([ctx.config.gate_workflow, ctx.config.claude_workflow, ctx.config.codex_workflow])];
  const lanes = laneStates(s);
  const posted = postedFindings(s);
  const { run: _claudeRun, ...claude } = withFound(lanes.claude, posted, head);
  const { run: _codexRun, ...codex } = lanes.codex;
  return {
    mode: s.mode,
    draft: pr.draft === true,
    headSha: head,
    callerFilesChanged: watched.filter((f) => paths.includes(f)),
    depBotOnly: depBotOnly(s),
    codexExpected: codexExpected(ctx, pr, cls.name, paths),
    alwaysReviewHit: alwaysReviewHits(s.rules.data, paths),
    posted: posted.map((p) => p.finding),
    lanes: { claude, codex },
    rechecks: { claude: recheckFor(ctx, 'claude', number), codex: recheckFor(ctx, 'codex', number) },
  };
}

// --- the base branch's rules ------------------------------------------------------------

// The base branch's .github/risk-paths.yml; absent there, the default branch's, as step
// classifier_verdict reads it.
function rulesFor(ctx, baseRef) {
  if (typeof baseRef !== 'string' || baseRef === '') throw new Error('the PR names no base branch');
  let rules = rulesAt(ctx, baseRef);
  if (rules === null) {
    ctx.defaultBranch ??= ctx.event.repository?.default_branch || api(ctx, `repos/${ctx.repo}`).default_branch || '';
    if (ctx.defaultBranch && ctx.defaultBranch !== baseRef) rules = rulesAt(ctx, ctx.defaultBranch);
  }
  return rules ?? { kind: 'off' };
}

function rulesAt(ctx, ref) {
  if (!ctx.rules.has(ref)) ctx.rules.set(ref, readRules(ctx, ref));
  return ctx.rules.get(ref);
}

function readRules(ctx, ref) {
  let file;
  try {
    file = JSON.parse(ctx.gh(['api', '-X', 'GET', `repos/${ctx.repo}/contents/${RULES_PATH}`, '-f', `ref=${ref}`]));
  } catch (e) {
    if (e.status === 404) return null;
    throw e;
  }
  if (file?.encoding !== 'base64' || typeof file.content !== 'string')
    throw new Error(`${RULES_PATH} on ${ref} came without its content`);
  const raw = Buffer.from(file.content, 'base64');
  const doc = parseDocument(raw.toString('utf8'));
  if (doc.errors.length > 0) return { kind: 'broken', ref, message: doc.errors[0].message };
  let data;
  try {
    data = doc.toJS();
  } catch (e) {
    return { kind: 'broken', ref, message: e.message };
  }
  if (!data || typeof data !== 'object' || Array.isArray(data) || !Object.hasOwn(data, 'review_gate'))
    return { kind: 'off' };
  if (data.review_gate !== 'shadow' && data.review_gate !== 'enforce')
    return { kind: 'bad mode', ref, value: data.review_gate };
  return { kind: 'on', ref, raw, data, mode: data.review_gate };
}

// The PR's changed paths and rename sources; a control character or a listing GitHub
// cuts at 3000 files fails closed.
function changedFiles(ctx, number) {
  const files = listed(ctx, `repos/${ctx.repo}/pulls/${number}/files?per_page=100`);
  const shown = (p) => (CONTROL.test(p) ? CONTROL_MARKER : p);
  const paths = files.map((f) => shown(String(f?.filename ?? '')));
  if (paths.length >= FILES_CAP) {
    return { problem: `needs Jonathan: the pull request changes ${FILES_CAP} or more files, more than GitHub lists` };
  }
  const sources = files.filter((f) => f?.previous_filename).map((f) => shown(String(f.previous_filename)));
  if ([...paths, ...sources].includes(CONTROL_MARKER))
    return { problem: 'needs Jonathan: a changed path holds a control character' };
  return { paths, sources };
}

// classify.mjs on the base rules and these paths, run as step classifier_verdict runs it:
// from a scratch directory holding only the rules, the paths one per line on stdin.
function classify(ctx, rules, paths) {
  const dir = mkdtempSync(join(ctx.tmpRoot, 'review-gate-classify-'));
  try {
    mkdirSync(join(dir, '.github'));
    writeFileSync(join(dir, RULES_PATH), rules.raw);
    let out;
    try {
      out = execFileSync(process.execPath, [CLASSIFY], {
        cwd: dir,
        input: paths.map((p) => `${p}\n`).join(''),
        encoding: 'utf8',
        stdio: ['pipe', 'pipe', 'pipe'],
      });
    } catch (e) {
      return { problem: String(e.stderr || e.message).trim() };
    }
    const name = out.trim();
    return CLASSES.includes(name) ? { name } : { problem: `classify.mjs printed ${JSON.stringify(name)}, not a class` };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

// Codex runs for the classes its caller reviews, unless paths-ignore covers every
// changed path; never on a draft.
function codexExpected(ctx, pr, cls, paths) {
  if (pr.draft === true) return { expected: false, reason: 'draft' };
  if (!ctx.config.codex_classes.includes(cls)) return { expected: false, reason: `not run for class ${cls}` };
  if (paths.length > 0 && paths.every((p) => ignoredByCodex(p, ctx.config.codex_paths_ignore))) {
    return { expected: false, reason: 'paths-ignore covers every changed path' };
  }
  return { expected: true, reason: `runs for class ${cls}` };
}

// As GitHub reads paths-ignore: the last pattern matching a path decides, a `!` pattern
// taking it back.
function ignoredByCodex(path, patterns) {
  let ignored = false;
  for (const p of patterns) {
    const negated = p.startsWith('!');
    if (minimatch(path, negated ? p.slice(1) : p, { dot: true })) ignored = !negated;
  }
  return ignored;
}

// The Claude lane's bot_check test: opened by a dependency bot, and every commit authored
// by one, committed by one or by web-flow, and signed; an unreadable, empty or capped
// commit list is no proof.
function depBotOnly(s) {
  if (!BOTS.includes(s.pr.user?.login)) return false;
  let commits;
  try {
    commits = commitsOf(s);
  } catch {
    return false;
  }
  if (commits.length === 0 || commits.length >= COMMITS_CAP) return false;
  return commits.every(
    (c) =>
      BOTS.includes(c?.author?.login) &&
      (BOTS.includes(c.committer?.login) || c.committer?.login === 'web-flow') &&
      c.commit?.verification?.verified === true
  );
}

function commitsOf(s) {
  s.commits ??= listed(s.ctx, `repos/${s.ctx.repo}/pulls/${s.number}/commits?per_page=100`);
  return s.commits;
}

// --- the lanes ---------------------------------------------------------------------------

// Each lane's newest run of its configured workflow file on this head.
function laneStates(s) {
  const { ctx, head } = s;
  const runs = pages(ctx, `repos/${ctx.repo}/actions/runs?head_sha=${head}&event=pull_request&per_page=100`).flatMap(
    (p) => p?.workflow_runs ?? []
  );
  const lanes = {};
  for (const lane of LANES) {
    const path = ctx.config[`${lane}_workflow`];
    const run = runs
      .filter((r) => r?.path === path && r.event === 'pull_request' && r.head_sha === head)
      .reduce((newest, r) => (newest === null || r.id > newest.id ? r : newest), null);
    lanes[lane] = run === null ? { state: 'none' } : laneState(s, lane, run);
  }
  return lanes;
}

// A finished run is `done` only with its lane result: this lane's, for this PR, head,
// run and attempt, and not an error.
function laneState(s, lane, run) {
  if (run.status !== 'completed') return { state: 'running' };
  if (run.conclusion !== 'success') return { state: 'error' };
  const { ctx } = s;
  const name = `review-gate-lane-${lane}`;
  const listing = api(ctx, `repos/${ctx.repo}/actions/runs/${run.id}/artifacts?name=${name}&per_page=100`);
  if (!(listing.artifacts ?? []).some((a) => a?.name === name && a.expired !== true)) return { state: 'error' };
  const dir = mkdtempSync(join(ctx.tmpRoot, 'review-gate-lane-'));
  try {
    ctx.gh(['run', 'download', String(run.id), '-R', ctx.repo, '-n', name, '-D', dir]);
    let result;
    try {
      result = JSON.parse(readFileSync(join(dir, 'lane-result.json'), 'utf8'));
    } catch {
      return { state: 'error' };
    }
    const theirs =
      !!result &&
      result.schema === 1 &&
      result.lane === lane &&
      result.pr === s.number &&
      result.head_sha === s.head &&
      result.run_id === run.id &&
      result.run_attempt === run.run_attempt &&
      result.outcome !== 'error';
    return theirs ? { state: 'done', runId: run.id, runAttempt: run.run_attempt, result, run } : { state: 'error' };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

// What the done Claude run found: its review comments on this head made while it ran (to
// 2 minutes past its end), and the items of its lost-findings comment.
function withFound(lane, posted, head) {
  if (lane.state !== 'done') return lane;
  const from = Date.parse(lane.run.run_started_at);
  const to = Date.parse(lane.run.updated_at) + FOUND_GRACE_MS;
  const found = posted
    .filter((p) =>
      p.kind === 'review'
        ? p.finding.first_head === head && p.at >= from && p.at <= to
        : p.kind === 'lost' && p.run === String(lane.run.id)
    )
    .map((p) => p.finding.id);
  return { ...lane, found };
}

// Every finding the lanes ever posted on the PR, oldest comment first.
function postedFindings(s) {
  const { ctx, number } = s;
  const entries = [];
  const add = (c, kind, findings, run = null) => {
    for (const finding of findings) entries.push({ at: Date.parse(c.created_at) || 0, kind, cid: c.id, run, finding });
  };
  for (const c of listed(ctx, `repos/${ctx.repo}/pulls/${number}/comments?per_page=100`)) {
    if (!CLAUDE_AUTHORS.includes(c?.user?.login) || c.in_reply_to_id != null) continue;
    const text = String(c.body ?? '');
    add(c, 'review', [
      {
        id: `claude:${c.id}`,
        lane: 'claude',
        prio: null,
        where: place(c),
        text,
        first_head: c.original_commit_id ?? null,
      },
    ]);
  }
  for (const c of listed(ctx, `repos/${ctx.repo}/issues/${number}/comments?per_page=100`)) {
    const body = String(c?.body ?? '').replace(/\r\n?/g, '\n');
    const opening = body.trimStart();
    if (c?.user?.login === CODEX_AUTHOR && opening.split('\n', 1)[0].trimEnd() === CODEX_HEADER) {
      const mark = body.trimEnd().match(CODEX_MARKER);
      const prefix = mark ? `codex:${mark[1]}.${mark[2]}` : `codex:c${c.id}`;
      add(c, 'codex', codexFindings(parseCodexItems(body), prefix, mark ? mark[3] : null, body));
    } else if (CLAUDE_AUTHORS.includes(c?.user?.login) && opening.startsWith(LOST_MARKER)) {
      const run = opening.match(LOST_RUN)?.[1] ?? null;
      add(c, 'lost', lostFindings(s, c, opening, run), run);
    }
  }
  const kinds = ['review', 'codex', 'lost'];
  return entries.sort((x, y) => x.at - y.at || kinds.indexOf(x.kind) - kinds.indexOf(y.kind) || x.cid - y.cid);
}

// A review comment's place: `path:line`, `path:first-last`, or the path alone.
function place(c) {
  const end = c.original_line ?? c.line ?? null;
  const start = c.original_start_line ?? c.start_line ?? null;
  if (!Number.isInteger(end)) return String(c.path ?? '');
  return Number.isInteger(start) && start !== end ? `${c.path}:${start}-${end}` : `${c.path}:${end}`;
}

// The items of a lost-findings comment, each once (an item's first line, in the guard
// step's "- `path:lines` - body" form), from the head its run reviewed; with no item,
// the comment itself is one finding.
function lostFindings(s, c, body, run) {
  const firstHead = run && run !== '?' ? runHead(s.ctx, run) : null;
  const make = (i, where, text) => ({
    id: `claude:${c.id}:${i}`,
    lane: 'claude',
    prio: null,
    where,
    text,
    first_head: firstHead,
  });
  const items = [...new Set([...body.matchAll(LOST_ITEM)].map((m) => m[1].split(/\s+/).filter(Boolean).join(' ')))];
  if (items.length === 0) return [make(0, '', body.split('\n').slice(1).join('\n').trim() || 'lost findings')];
  return items.map((text, i) => make(i, text.match(/^`([^`]+)`/)[1], text));
}

function runHead(ctx, id) {
  if (!ctx.runHeads.has(id)) {
    let head = null;
    try {
      head = api(ctx, `repos/${ctx.repo}/actions/runs/${id}`).head_sha ?? null;
    } catch {
      head = null;
    }
    ctx.runHeads.set(id, SHA.test(head ?? '') ? head : null);
  }
  return ctx.runHeads.get(id);
}

// This lane's RecheckResult for this PR: `failed` on the job's marker, an unreadable file,
// or two results for one PR; none for a PR the file doesn't name.
function recheckFor(ctx, lane, number) {
  if (!ctx.rechecks) return undefined;
  if (existsSync(join(ctx.rechecks, `recheck-${lane}.failed`))) return 'failed';
  const file = join(ctx.rechecks, `recheck-${lane}.json`);
  if (!existsSync(file)) return undefined;
  let results;
  try {
    results = JSON.parse(readFileSync(file, 'utf8'));
  } catch {
    return 'failed';
  }
  if (!Array.isArray(results)) return 'failed';
  const mine = results.filter((r) => r?.pr === number);
  if (mine.length === 0) return undefined;
  return mine.length === 1 ? mine[0] : 'failed';
}

// --- the ledger ---------------------------------------------------------------------------

// The gate's check runs on a commit, both names, written by GitHub Actions.
function gateRuns(ctx, sha) {
  return pages(ctx, `repos/${ctx.repo}/commits/${sha}/check-runs?filter=all&app_id=${ACTIONS_APP}&per_page=100`)
    .flatMap((p) => p?.check_runs ?? [])
    .filter((r) => r?.app?.id === ACTIONS_APP && GATE_NAMES.includes(r.name));
}

function ledgersOn(runs, number) {
  const ledgers = [];
  for (const run of runs) {
    let l;
    try {
      l = readLedger(run.output?.text);
    } catch (e) {
      throw new Unreadable(`check run ${run.id}: ${e.message}`);
    }
    if (l !== null && l.pr === number) ledgers.push(l);
  }
  return ledgers;
}

// The ledger to start from: the head's own; else the head's before a push; else every
// ledger on the PR's commits and on heads a force-push dropped; else a fresh one. One
// read from a check run is carried to the head when this run writes no ledger itself.
function startingLedger(s) {
  const { ctx, number, head } = s;
  const pick = (ledgers) => {
    const l = mergeLedgers(ledgers);
    s.carried = writeLedger(l);
    return l;
  };
  const here = ledgersOn(s.headRuns, number);
  if (here.length > 0) return pick(here);
  const ev = ctx.event;
  if (
    ev.pull_request?.number === number &&
    ev.action === 'synchronize' &&
    ev.after === head &&
    SHA.test(ev.before ?? '')
  ) {
    const before = ledgersOn(gateRuns(ctx, ev.before), number);
    if (before.length > 0) return pick(before);
  }
  const shas = new Set([...commitsOf(s).map((c) => c?.sha), ...forcePushedAway(ctx, number)]);
  shas.delete(head);
  const all = [...shas].filter((sha) => SHA.test(sha ?? '')).flatMap((sha) => ledgersOn(gateRuns(ctx, sha), number));
  return all.length > 0 ? pick(all) : { v: 1, pr: number, updated_at: FRESH, findings: [] };
}

function forcePushedAway(ctx, number) {
  const [owner, name] = ctx.repo.split('/');
  const args = [
    'api',
    'graphql',
    '--paginate',
    '--slurp',
    '-f',
    `query=${FORCE_PUSHES}`,
    '-f',
    `owner=${owner}`,
    '-f',
    `name=${name}`,
  ];
  const pagesRead = JSON.parse(ctx.gh([...args, '-F', `number=${number}`]));
  if (!Array.isArray(pagesRead)) throw new Error('the force-push timeline came back unread');
  return pagesRead.flatMap((page) => {
    const nodes = page?.data?.repository?.pullRequest?.timelineItems?.nodes;
    if (!Array.isArray(nodes)) throw new Error('the force-push timeline came back unread');
    return nodes.map((n) => n?.beforeCommit?.oid).filter((oid) => SHA.test(oid ?? ''));
  });
}

// Whether the head descends from `sha`: the head itself does; else GitHub's compare says
// `ahead` or `identical`. A compare that fails counts as not descending.
function descends(s, checked, sha) {
  if (sha === s.head) return true;
  if (!SHA.test(sha ?? '')) return false;
  if (!checked.has(sha)) {
    let status = '';
    try {
      status = s.ctx.gh(['api', `repos/${s.ctx.repo}/compare/${sha}...${s.head}`, '--jq', '.status']).trim();
    } catch {
      status = '';
    }
    checked.set(sha, status === 'ahead' || status === 'identical');
  }
  return checked.get(sha);
}

function stamp(l) {
  const t = Date.parse(l.updated_at);
  return Number.isNaN(t) ? -Infinity : t;
}

// --- posting -------------------------------------------------------------------------------

// A result the gate makes itself, in the mode's form: shadow mode posts success with the
// would-be result in its title, as the core does.
function own(s, conclusion, title, detail = '') {
  const shadow = s.mode === 'shadow';
  const shown = shadow ? `shadow, would be ${conclusion ?? 'pending'}: ${title}` : title;
  return {
    conclusion: shadow ? 'success' : conclusion,
    title: shown,
    summary: detail ? `${shown}\n\n${detail}` : shown,
  };
}

// Pending, and nothing new in the ledger: the next gate run retries.
function hold(s, title, error) {
  if (error) s.ctx.log(`PR #${s.number}: ${error.message}`);
  return { ...finish(s, own(s, null, title, error?.message ?? ''), true), ok: false };
}

// Every check run with the mode's name on the head is updated; with none, one is created.
// `keep`: no new ledger, so each run keeps its own text and a new run carries the one read.
function finish(s, result, keep, due) {
  const { ctx } = s;
  const tail = `\n\ngate scripts: ${ctx.scriptsSha.slice(0, 7)}`;
  const output = {
    title: cut(result.title, TITLE_LIMIT),
    summary: cut(result.summary, OUTPUT_LIMIT - bytes(tail)) + tail,
  };
  const state =
    result.conclusion === null ? { status: 'in_progress' } : { status: 'completed', conclusion: result.conclusion };
  const withText = (text) => (typeof text === 'string' && bytes(text) <= OUTPUT_LIMIT ? { ...output, text } : output);
  const mine = s.headRuns.filter((r) => r.name === s.name);
  if (mine.length === 0) {
    const body = {
      name: s.name,
      head_sha: s.head,
      details_url: ctx.runUrl,
      ...state,
      output: withText(keep ? s.carried : result.text),
    };
    ctx.gh(['api', '-X', 'POST', `repos/${ctx.repo}/check-runs`], { body });
  }
  for (const run of mine) {
    const body = { details_url: ctx.runUrl, ...state, output: withText(keep ? run.output?.text : result.text) };
    ctx.gh(['api', '-X', 'PATCH', `repos/${ctx.repo}/check-runs/${run.id}`], { body });
  }
  ctx.log(`PR #${s.number} at ${s.head.slice(0, 7)}: ${s.name}: ${result.conclusion ?? 'pending'}: ${output.title}`);
  return { ok: true, head: s.head, due };
}

// At most `limit` UTF-8 bytes, ending in `…` when cut; a character is never split.
function cut(text, limit) {
  if (bytes(text) <= limit) return text;
  let out = '';
  let used = bytes('…');
  for (const ch of text) {
    used += bytes(ch);
    if (used > limit) break;
    out += ch;
  }
  return `${out}…`;
}

function bytes(text) {
  return Buffer.byteLength(text, 'utf8');
}

// --- gh helpers ----------------------------------------------------------------------------

function api(ctx, endpoint) {
  return JSON.parse(ctx.gh(['api', endpoint]));
}

function pages(ctx, endpoint) {
  const all = JSON.parse(ctx.gh(['api', '--paginate', '--slurp', endpoint]));
  if (!Array.isArray(all)) throw new Error(`${endpoint} came back without pages`);
  return all;
}

function listed(ctx, endpoint) {
  const all = pages(ctx, endpoint);
  if (!all.every(Array.isArray)) throw new Error(`${endpoint} came back without a list`);
  return all.flat();
}

let invoked = false;
try {
  invoked = !!process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
} catch {
  invoked = false;
}
if (invoked) process.exitCode = main(process.argv.slice(2));
