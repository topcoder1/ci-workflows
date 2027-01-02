// The review gate's GitHub reads and writes. For each pull request an event names, it
// reads the PR's state through one `gh`, has review-gate-core.mjs decide, and posts the
// result as one check run: `review-gate` (enforce) or `review-gate (shadow)` (shadow).
//
//   node review-gate.mjs gate --repo <owner/repo> --event <event JSON path> --run-url <url>
//     --scripts-sha <sha> --config <json> [--due-out <dir>] [--rechecks <dir>]
//
// --config: {gate_workflow, claude_workflow, codex_workflow, codex_classes: string[],
//   publish_status?: boolean}; the
//   three workflows as repo paths (`.github/workflows/pr-review.yml`), compared with a run's
//   `path`, never its name; codex_classes, the classes the Codex caller reviews, each one of
//   classify.mjs's. The Codex caller's path filter is read from codex_workflow itself, on
//   the PR's base branch. publish_status: in enforce mode, write each result as a commit
//   status beside the check run too (finish says why).
// --event: the event payload, told apart by its shape: a `workflow_run` key → the run's
//   PRs (else the PRs of its head commit); a `pull_request` key (pull_request_target) →
//   that PR; anything else (schedule, workflow_dispatch) → the newest 100 open PRs, at most 40 a
//   run, the start moving every three hours (see SWEEP_MAX_PRS).
//   Every event computes in full: on a new head no lane has ended, so it posts pending, unless
//   the reviews of an earlier head with the same patch count there (carriedLanes).
// --due-out <dir>: always writes due-claude.json and due-codex.json (Array<{pr, head_sha,
//   findings}>, for Codex with base_ref and maybe withheld_paths, at most 20 findings per lane across the run's PRs) and prints
//   recheck_claude=true|false and recheck_codex=true|false for GITHUB_OUTPUT, a failed
//   run included. Nothing else goes to stdout; the log goes to stderr.
// --rechecks <dir>: recheck-<lane>.json (RecheckResult[]) or a recheck-<lane>.failed marker.
//
// Off by default: with no `review_gate:` key in the base branch's .github/risk-paths.yml,
// the gate makes no check-runs call. Fail closed: a read that fails (an error, or an answer
// not of the shape the gate reads) once the head's gate checks are known, and before the
// gate writes, holds the check pending, keeping every ledger it carries (four reads
// differ: see review-gate.yml's known limits), and nothing unreadable passes but the ledger
// on a push's `before` that GitHub no longer resolves, when the head holds its own, and,
// where the gate doesn't expect Codex, a Codex result it can't read, which passes as
// skipped by design but for one the lane never writes (both in those known limits).
// GitHub's required check reads the newest check run created on the head with the name, so
// a result that is not a success goes on a new run, which no gate run that listed the runs
// before can write; a success goes on the newest run, and is not written when another gate
// run wrote the head while this one read it (see finish). A check run holding the ledger of
// a PR closed or moved off the head (read again just before a success) shows this PR's
// result when it is the newest, and keeps that ledger. Two open PRs on one head commit both
// fail, as their checks can't be told apart: in enforce mode a PR that finds its head shared
// marks the other PRs' check runs there of its own check's name that show no failure yet,
// each keeping its own ledger (a shadow result is a success: it marks no run failure), and
// the run gates each of them that no budget stop or sweep's cap cuts; a check run of another
// open PR is never written otherwise. Each gating writes only runs of its own check's name,
// so where their bases set different modes, a cut can leave a PR's check as an earlier
// gating under that name left it, a pass included (review-gate.yml's known limits). A
// ledger another gate run posts meanwhile sends the PR back to fresh reads. Exit 1 when a PR
// could not be computed and posted; the next gate run retries.
// A request-budget stop leaves the rest to later runs and exits 0. A sweep, and a run a
// budget stop cut, ends with one `request budget:` log line.

import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

import { isAlias, isMap, isScalar, isSeq, minimatch, parseDocument } from './classifier-deps.mjs';
import {
  CLASSES,
  DETAIL_LIMIT,
  OWNER,
  claudePrio,
  codexFindings,
  cutDetail,
  decide,
  escapeSummary,
  isComment,
  isIssueComment,
  mergeLedgers,
  parseCodexItems,
  readLedger,
  reopenDropped,
  rulesKind,
  untouched,
  wholeFile,
  writeLedger,
} from './review-gate-core.mjs';

const CHECK_NAME = { enforce: 'review-gate', shadow: 'review-gate (shadow)' };
const GATE_NAMES = Object.values(CHECK_NAME);
// GitHub Actions: the app a GITHUB_TOKEN writes check runs as.
const ACTIONS_APP = 15368;
const RULES_PATH = '.github/risk-paths.yml';
const CLASSIFY = fileURLToPath(new URL('./classify.mjs', import.meta.url));
// Where GitHub reads workflows, and actions a workflow may run from the repository. A changed
// path inside either counts, and so does the folder's own path: a file or link put in its place.
const WORKFLOW_DIRS = ['.github/workflows', '.github/actions'];
const LANES = ['claude', 'codex'];
// The Checks API documents at most 65,535 characters for output.summary and output.text,
// counted here in UTF-8 bytes, never fewer than characters. It documents no maximum for
// output.title; its one documented title limit, an annotation's, is 255. A cut title
// stays whole as the summary's first line, where each `\` and `<` in it is escaped
// (escapeSummary, in the core's summaries and the gate's own).
const OUTPUT_LIMIT = 65535;
const TITLE_LIMIT = 255;
// The most characters GitHub takes in a commit status's description.
const STATUS_LIMIT = 140;
const DUE_LIMIT = 20;
// File listings as claude-author-automerge.yml step classifier_verdict reads them.
// Exported, with the Codex comment's marks below: review-gate-recheck.mjs repeats them, and
// a test pins its copies equal to these.
export const FILES_CAP = 3000;
export const CONTROL = /[\u0000-\u001f\u007f]/;
export const CONTROL_MARKER = '/CONTROL-CHARACTER-IN-PATH';
// A dependency-bot PR as claude-review.yml step bot_check tells one.
const BOTS = ['dependabot[bot]', 'renovate[bot]'];
// The most files GitHub's comparison of two commits lists.
const COMPARE_FILES_CAP = 300;
const COMMITS_CAP = 250;
// What the lanes post: Claude's inline review comments and lost-findings comment, and
// Codex's review comment, marked on its last line by the run that posted it.
const CLAUDE_AUTHORS = ['claude[bot]', 'github-actions[bot]'];
export const CODEX_AUTHOR = 'github-actions[bot]';
export const CODEX_HEADER = '### Codex review';
export const CODEX_MARKER = /<!-- review-gate run=([1-9]\d*) attempt=([1-9]\d*) head=([0-9a-f]{40}) -->$/;
const LOST_MARKER = '<!-- claude-review:lost-findings';
const LOST_RUN = /^<!-- claude-review:lost-findings run=([1-9]\d*|\?) -->/;
const LOST_SECTION = '#### Findings recovered';
const LOST_ITEM = /^- (`[^`]+`[ \t]+-(?:[ \t].*)?)$/;
// What the guard step writes after that section: the headings of its next parts, each a
// whole line, and the starts of its closing lines.
const LOST_NEXT = ['#### Subagent / skill report (verbatim, truncated)', '#### Final message'];
const LOST_CLOSING = [
  'Re-run `review / Claude Review` to get these inline',
  '**Nothing beyond the summary was recoverable',
  '_Posted by the lost-findings guard',
];
// A Claude run found the comments it made on its head from its start to 2 minutes past its end.
const FOUND_GRACE_MS = 2 * 60 * 1000;
// The owner's comment that accepts one finding: this line first, with the finding's id and
// fingerprint as the gate's summary gives them, then any reason.
const ACCEPT = /^\/accept-finding (\S+) ([0-9a-f]{12})(?:\s+([\s\S]*))?$/;
// One try of a gh call, at most (makeGh). A page answers in well under a second, and a listing of
// 3,000 changed files, the most GitHub lists, is 30 pages; three tries and the 15 s of waits
// between them come to about 6 minutes for one call. The job's 20 minutes (review-gate.yml)
// bound the whole run, which this doesn't (see makeGh).
const GH_TIMEOUT_MS = 2 * 60 * 1000;
const FRESH = '1970-01-01T00:00:00.000Z';
// Tries at gating a PR when another gate run posts a ledger meanwhile.
const TRIES = 3;
const AGAIN = Symbol('again');
const READ_FAILED = 'waiting: a GitHub read failed; the next gate run retries';
// What a completed run shows once a pending result supersedes it (finish).
const SUPERSEDED = "superseded: the gate's newest run on this commit has the current result";
const SUPERSEDED_WHY =
  "This run held an earlier result. It shows failure so that a copy of it, which a review lane's re-run makes, " +
  'never shows an old success; the gate runs again when the re-run finishes.';
// What the run a success creates shows until the gate has looked for a run created meanwhile
// (finish), and what it keeps showing when there was one.
const CHECKING = 'waiting: checking that no other gate run wrote this commit meanwhile';
const CHECKING_WHY = 'This gate run read a pass, and shows it here once no other gate run has created a run on this commit meanwhile.';
const CROSSED = 'waiting: another gate run wrote this commit meanwhile; the next gate run decides';
const CROSSED_WHY =
  'This gate run read a pass, but another gate run created a run on this commit after this one last listed them ' +
  'and before it created its own; that run may hold a newer result, so the pass is not shown.';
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
// A lane's output the gate can't read: a lane error, posted with no new ledger.
class LaneError extends Error {}
// An earlier commit of the PR that GitHub no longer resolves: one whose check runs answer 404 or
// 422, as a commit force-pushed away can become, or a head a force-push dropped that the PR's
// timeline names with no commit (`sha` null). Its ledger can't be read, by this run or any later
// one.
class Gone extends Error {
  constructor(sha, cause) {
    super(cause.message);
    this.sha = sha;
  }
}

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
    const requests = { n: 0 };
    return runGate({
      ...args,
      gh: counted(deps.gh ?? makeGh({ tmpRoot }), requests),
      requests,
      requestBudget: deps.requestBudget ?? RUN_BUDGET,
      now: deps.now ?? (() => new Date().toISOString()),
      log: (line) => stderr(`${line}\n`),
      out: deps.stdout ?? ((text) => process.stdout.write(text)),
      tmpRoot,
      rules: new Map(),
      codexCallers: new Map(),
      codexFilters: new Map(),
      bases: new Map(), // each PR's base branch, as last read
      runHeads: new Map(),
    });
  } catch (e) {
    stderr(`review-gate.mjs: ${e.message}\n`);
    return 1;
  }
}

// One run stays inside GITHUB_TOKEN's request limit for the repository, shared by every gate run
// and every other workflow of the repo. In a trial, rate_limit reported 5,000 an hour, and gating
// one pull request took about 17 requests; since then finish lists the head's runs once more
// after its writes, and a success reads the pull request once more before them, about 19. Add 2
// for a head's first success (finish checks that no other gate run created a run meanwhile), and
// up to 3 where the caller asks for a commit status (publish_status): the status, the listing
// before a success, and taking one back. A
// head of 50 gate runs costs as many as a head of one, as finish writes few runs: the listing
// after its writes leads to a mark only for a run that shows a pass there, as a rule one another
// gate run or a lane re-run wrote meanwhile, or whose mark before it failed, one each; and the
// gate's own marks leave few such runs (a head that stays short of a success gains a run per
// gate write, and GitHub keeps at most 1,000 runs of a name in a check suite, deleting the
// oldest; the listings then read more pages). A sweep gates at most SWEEP_MAX_PRS pull requests.
// Before each further pull request the run reads the hour's remaining requests (one try; that read
// costs none and isn't counted) and stops once fewer than half of the limit it reports are left, so
// one run never drains what the lanes and the event-driven gate runs need; when it can't read them,
// it stops past RUN_BUDGET requests of its own (a lower bound: a read counts once, whatever its
// pages and tries). A pull request's gating is never cut midway, and a head that gathers ledgers
// (startingLedger) reads the check runs on each of the pull request's commits, up to 250, and on
// each head a force-push dropped, one paginated read each: the floor at half the hour's limit
// leaves room for that. A head where a lane has not ended, or an earlier finding is open, also
// reads its own patch and that of each earlier head it asks about (samePatch: one comparison
// each, one more where the base branch moved between them, and two after a push back to an older
// base), and, on each earlier head whose patch is the same, the missing lane's runs and the
// result it left. Such a head took up to about 30 `gh` calls in the tests' world, and 36 with six
// open findings raised on other heads, where a head that asks about no other took 14. GitHub
// documents a limit of 1,000 requests an hour for a repository's GITHUB_TOKEN (15,000 under an
// Enterprise Cloud account), and an event's run never holds back its own pull request: a push to
// the base branch that is merged into 40 open pull requests costs about 1,000 for the merges' own
// gate runs, and up to three times that with the runs that each lane's cancelled run starts, less
// those the caller's queue replaces. The floor is fixed at half the limit, so in an hour already
// below it each sweep gates only its first pull request, which is never held back: a repo whose
// other workflows keep the hour below half is swept one pull request at a time. A pull request
// that shares a head with one already gated is queued as a follow-up, a whole gating: the floor
// is read before it, and the stop and a sweep's cap cut it like any other. Where the two have one
// check name, that costs nothing on that head: in enforce mode the gated pull request's
// shared-head failure is the newest run of the check there, and finish marked failure every other
// run of the name there that showed none; in shadow mode the check passes everything anyway.
// Where their bases set different modes, the two checks differ, and the cut one's shows what an
// earlier gating under its name left there, a pass included, until a later gate run
// (review-gate.yml's known limits). A budget stop is a clean stop: nothing was held, the due
// files are written, the run exits 0, and later sweeps gate the rest.
//
// Where a sweep starts: the open list is one page of GitHub's 100 newest, so older open pull
// requests past that page are never swept. Each sweep (a 3-hour slot) starts SWEEP_STEP(n) places
// further along the list, wrapping, where SWEEP_STEP(n) is the largest step of 1 to 8 that shares no
// factor with n, so the starts visit every place. Bounds, for a list that stays the same from sweep
// to sweep, all pinned by a test over consecutive slots: a repository of 40 or fewer open pull
// requests is gated whole every sweep unless a stop cuts it; with a stop leaving at least `s` pull
// requests gated each time, every one is gated within about n/s sweeps (n/step above the cap); with
// a stop after only one, as in such a busy hour, within n sweeps. When pull requests open or close
// between sweeps, n and every place change and the start lands nowhere in particular: no pull
// request is skipped by design, but none of these bounds holds.
const SWEEP_MAX_PRS = 40;
const SWEEP_SLOT_MS = 3 * 60 * 60 * 1000;
const RUN_BUDGET = 350;

const gcd = (a, b) => (b === 0 ? a : gcd(b, a % b));

export function sweepOrder(list, slot) {
  const n = list.length;
  if (n < 2) return [...list];
  let step = 1;
  for (let s = 8; s > 1; s -= 1) {
    if (gcd(s, n) === 1) {
      step = s;
      break;
    }
  }
  const start = (slot * step) % n;
  return [...list.slice(start), ...list.slice(0, start)];
}

// Every request but the probe counts toward the run's own budget.
function counted(gh, requests) {
  return (args, opts) => {
    if (!opts?.once) requests.n += 1;
    return gh(args, opts);
  };
}

// The hour's remaining requests and limit, as GitHub reports them (one try; the read costs none
// and isn't counted), kept in ctx.budget as the last read; null when they can't be read.
function readBudget(ctx) {
  try {
    const core = JSON.parse(ctx.gh(['api', 'rate_limit'], { once: true })).resources?.core;
    if (Number.isInteger(core?.remaining) && Number.isInteger(core?.limit) && core.limit > 0) {
      ctx.budget = { remaining: core.remaining, limit: core.limit };
      return ctx.budget;
    }
  } catch {
    // unreadable
  }
  return null;
}

// Why the run should not start another pull request, or null.
function budgetLow(ctx) {
  const core = readBudget(ctx);
  if (core) {
    return core.remaining < core.limit / 2 ? `${core.remaining} of ${core.limit} requests left this hour` : null;
  }
  // unreadable: count this run's own requests instead
  return ctx.requests.n >= ctx.requestBudget ? `this run has made ${ctx.requests.n} requests` : null;
}

// The run's budget line: the hour's requests left as last read (read once more here), or
// `unread`; the run's own requests; the pull requests it gated, of those open (a sweep) or
// of those it set out to gate (an event's).
function budgetLine(ctx, gated, of) {
  readBudget(ctx);
  const n = (x) => x.toLocaleString('en-US');
  const left = ctx.budget ? `${n(ctx.budget.remaining)} of ${n(ctx.budget.limit)} left` : 'unread';
  return `request budget: ${left}; this run ${ctx.requests.n} requests; gated ${gated} of ${of}`;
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
  // The gate run's link, in each check run's summary.
  if (!/^https:\/\/\S+$/.test(flags['run-url'])) throw new Error('--run-url must be an https URL');
  let config = null;
  try {
    config = JSON.parse(flags.config);
  } catch {
    // reported below
  }
  const workflows = ['gate_workflow', 'claude_workflow', 'codex_workflow'];
  const valid =
    !!config &&
    typeof config === 'object' &&
    workflows.every((k) => typeof config[k] === 'string' && config[k] !== '') &&
    Array.isArray(config.codex_classes) &&
    config.codex_classes.every((x) => typeof x === 'string') &&
    ['undefined', 'boolean'].includes(typeof config.publish_status);
  if (!valid) {
    throw new Error(`--config must be {${workflows.join(', ')}, codex_classes: string[], publish_status?: boolean}`);
  }
  // A class misspelt here would pass that class without waiting for Codex.
  const unknown = config.codex_classes.filter((c) => !CLASSES.includes(c));
  if (unknown.length > 0) {
    throw new Error(`--config codex_classes holds ${JSON.stringify(unknown)}; the classes are ${CLASSES.join(', ')}`);
  }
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
// HTTP status; `once` makes it one try, no waits. Each try is stopped after `timeoutMs`
// (GH_TIMEOUT_MS, two minutes), a failure like any other, so a request or a download that
// stalls fails as one that errs does. That bounds one call, at about 6 minutes, not the run:
// a call that stalls late in a run, or a few that stall, can still run the job out of its
// 20 minutes, where the runner's stop skips the hold (review-gate.yml's known limits). stdin
// is never read: a request body goes through a file (--input).
export function makeGh({ run = execFileSync, sleep = sleepMs, tmpRoot = tmpdir(), timeoutMs = GH_TIMEOUT_MS } = {}) {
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
          return run('gh', argv, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 1 << 30, timeout: timeoutMs });
        } catch (e) {
          const said = String(e.stderr ?? '').trim();
          const status = Number(said.match(/HTTP (\d{3})/)?.[1]) || null;
          if (status === 404 || status === 422 || attempt === 3 || opts.once) {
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
// matches them: minimatch, `dot: true`, any letter case; and a path holding a character outside
// ASCII matches any entry, so a list with no entry still matches nothing.
export function alwaysReviewHits(rules, paths) {
  const globs = Array.isArray(rules?.always_review) ? rules.always_review : [];
  return paths.filter((p) => globs.some((g) => /[^\x00-\x7f]/.test(p) || minimatch(p, g, { dot: true, nocase: true })));
}

// --due-out's two files and two lines are written whatever happens, a failed run included.
// A PR that finds its head shared queues the other open PRs on that head to be gated in this run
// too, one gated here before the share showed included, once more at most; a budget stop or a
// sweep's cap can cut them, and a stop's log line names one gated once already as such.
// Findings come due from each PR's last gating.
function runGate(ctx) {
  const due = { claude: [], codex: [] };
  const last = new Map();
  const gated = new Set();
  let queue = [];
  let stopped = false;
  let ok = true;
  try {
    ctx.event = JSON.parse(readFileSync(ctx.eventPath, 'utf8'));
    queue = pullRequests(ctx);
    for (let i = 0; i < queue.length; i += 1) {
      const number = queue[i];
      const low = i === 0 ? null : budgetLow(ctx);
      if (low) {
        // A clean stop: nothing is held, so `ok` stays. Nothing more is gated, the follow-ups
        // queued for shared heads included.
        stopped = true;
        const left = [...new Set(queue.slice(i))].map((n) => (gated.has(n) ? `#${n} again` : `#${n}`));
        ctx.log(`request budget low: ${low}; not gating ${left.join(', ')} in this run`);
        break;
      }
      let out;
      try {
        out = gatePullRequest(ctx, number);
      } catch (e) {
        ok = false;
        ctx.log(`PR #${number}: ${e.message}`);
        continue;
      }
      // Gated once a result is written for it: not when its gating threw, nor when it was
      // found closed or with the gate off (no head).
      if (out.head) gated.add(number);
      if (!out.ok) ok = false;
      last.set(number, out);
      // A shared head names the other open PRs on it. Each joins the end of the queue as a
      // follow-up, a whole gating like any other entry: the floor is read before it, and a
      // budget stop cuts it. It isn't queued when one of four things holds:
      // - it comes later in the queue anyway;
      // - it is in the queue twice already, so no PR is gated more than twice and the loop ends;
      // - its own last gating found the head shared, and wrote the same failure;
      // - this run is a sweep whose queue already holds SWEEP_MAX_PRS pull requests.
      // A sharing PR left ungated so costs nothing here when it has this PR's check name: in
      // enforce mode this gating's shared-head failure is the newest run of its check on the
      // head, and finish marked failure every other run of the name there that showed none; in
      // shadow mode the check passes everything anyway. Under the other mode's name, its check
      // shows what an earlier gating under that name left (see the budget comment).
      for (const other of out.shares ?? []) {
        const comesLater = queue.indexOf(other, i + 1) >= 0;
        const queuedTwice = queue.filter((n) => n === other).length >= 2;
        const sawShare = Boolean(last.get(other)?.shares);
        const full = Boolean(ctx.sweep) && queue.length >= SWEEP_MAX_PRS;
        if (!comesLater && !queuedTwice && !sawShare && !full) queue.push(other);
      }
    }
  } catch (e) {
    ok = false;
    ctx.log(`could not tell which pull requests to gate: ${e.message}`);
  }
  if (ctx.sweep || stopped) {
    ctx.log(budgetLine(ctx, gated.size, ctx.sweep ? (ctx.sweep.open ?? 'unread') : new Set(queue).size));
  }
  for (const [number, out] of last) {
    for (const lane of LANES) {
      const room = DUE_LIMIT - due[lane].reduce((n, d) => n + d.findings.length, 0);
      const findings = (out.due?.[lane] ?? []).slice(0, Math.max(room, 0));
      if (findings.length === 0) continue;
      const entry = { pr: number, head_sha: out.head, findings };
      if (lane === 'codex') {
        // The re-check sends Codex the diff: without the list, it isn't asked.
        try {
          entry.base_ref = ctx.bases.get(number);
          const withheld = codexWithheld(ctx, entry.base_ref);
          if (withheld !== '') entry.withheld_paths = withheld;
        } catch (e) {
          ok = false;
          ctx.log(`PR #${number}: could not tell which files its Codex caller withholds: ${e.message}; its re-check waits for the next run`);
          continue;
        }
      }
      due[lane].push(entry);
    }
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
    return [...new Set(pullsOf(ctx, sha).map((p) => p.number))];
  }
  if (event.pull_request) {
    if (!Number.isInteger(event.pull_request.number)) throw new Error('the pull_request event names no number');
    return [event.pull_request.number];
  }
  ctx.sweep = { open: null };
  const listing = api(ctx, `repos/${ctx.repo}/pulls?state=open&per_page=100`);
  if (!Array.isArray(listing) || !listing.every(isPull)) throw new Error('the open pull requests came back unread');
  const open = listing.map((p) => p.number);
  ctx.sweep.open = open.length;
  const slot = Math.floor(Date.parse(ctx.now()) / SWEEP_SLOT_MS);
  const turn = sweepOrder(open, slot).slice(0, SWEEP_MAX_PRS);
  if (open.length > SWEEP_MAX_PRS) {
    ctx.log(
      `sweep: ${open.length} open pull requests; gating ${turn.length} this run, ` +
        `the other ${open.length - turn.length} on the next sweeps`
    );
  }
  return turn;
}

// One PR, re-read and gated at its current head. Until the head's gate checks are first
// known nothing is written; from then on every outcome is posted. When another gate run
// posts a ledger meanwhile, the PR is gated again from fresh reads, three tries at most.
function gatePullRequest(ctx, number) {
  let s = null;
  for (let attempt = 1; attempt <= TRIES; attempt += 1) {
    let next;
    try {
      next = pullRequestState(ctx, number, s);
    } catch (e) {
      if (s === null) throw e;
      return hold(s, READ_FAILED, e);
    }
    if (next === null) return { ok: true };
    s = next;
    const out = gateHead(s);
    if (out !== AGAIN) return out;
  }
  return hold(s, 'waiting: the ledger changed while the gate ran; the next gate run retries');
}

// The PR, its base branch's rules and its head's gate checks, for one try; null when the
// PR isn't gated. A try on the head the last try listed again starts from that listing.
function pullRequestState(ctx, number, last) {
  const pr = readPull(ctx, number);
  if (pr.state !== 'open') {
    ctx.log(`PR #${number} is ${pr.state}: not gated`);
    return null;
  }
  const head = pr.head?.sha;
  if (!SHA.test(head ?? '')) throw new Error('the PR names no head commit');
  ctx.bases.set(number, pr.base?.ref);
  const rules = rulesFor(ctx, pr.base?.ref);
  if (rules.kind === 'off') {
    ctx.log(`PR #${number}: no review_gate key in ${RULES_PATH}: the gate is off`);
    return null;
  }
  // A config error is the enforce name's: the mode it would name is unknown.
  const mode = rules.mode ?? 'enforce';
  const headRuns = last?.head === head ? last.headRuns : gateRuns(ctx, head);
  // What a new check run carries until a ledger is read: an empty one, naming the PR.
  const carried = writeLedger(blankLedger(number));
  return { ctx, pr, number, head, rules, mode, name: CHECK_NAME[mode], headRuns, carried, uncompared: new Map() };
}

// One try at the head: the ledger to start from, whether another open PR shares the head,
// the GateInput and the result; then the head's gate checks once more. AGAIN when they show
// this PR's ledger newer than the start, or another PR's ledger that wasn't there: the try
// read stale state. A shared head names the other open PRs on it (`shares`), for this run
// to gate them too.
function gateHead(s) {
  const { ctx, rules } = s;
  if (rules.kind === 'broken') {
    return finish(
      s,
      own(s, 'failure', `config error: ${RULES_PATH} on ${rules.ref} doesn't parse`, rules.message),
      true
    );
  }
  if (rules.kind === 'bad mode') {
    let got;
    try {
      got = JSON.stringify(rules.value);
    } catch {
      // It throws only on a cycle (an alias inside its own anchor): the vendored yaml makes no BigInt.
      got = 'a value that refers to itself';
    }
    const title = `config error: ${RULES_PATH} on ${rules.ref}: review_gate must be shadow or enforce, got ${got}`;
    return finish(s, own(s, 'failure', title), true);
  }
  if (ctx.config.codex_classes.length === 0) {
    // Every class would pass without waiting for Codex: a caller that names none is wrong.
    const title = 'config error: codex_classes is empty; the caller must name the classes its Codex review runs for';
    return finish(s, own(s, 'failure', title), true);
  }
  const unreadable = (e) => finish(s, own(s, 'failure', 'needs Jonathan: ledger unreadable', e.message), true);
  let start;
  let others;
  let input;
  try {
    start = startingLedger(s);
    others = otherPrs(s.headRuns, s.number);
    const open = openOnHead(s, others);
    // The other PRs whose ledgers are on the head but which are closed or have moved off it:
    // their check runs here show this PR's result where finish writes them.
    s.departed = others.filter((n) => !open.includes(n));
    if (open.length > 1) {
      // The ledger it started from goes on unchanged; an empty one too, so that a check run
      // this posts names its PR to the other PR's gate. The other PRs' check runs here that
      // show no failure yet are marked with it: the newest run on the head, whichever PR's, is
      // the one GitHub reads, and a review lane's re-run can copy any of them to the newest.
      s.carried = ledgerText(start);
      s.sharing = open.filter((n) => n !== s.number);
      const title = `needs Jonathan: ${open.length} open pull requests share this commit; the gate can't judge them apart`;
      const detail = `Pull requests ${open.map((n) => `#${n}`).join(', ')} all have head ${s.head}.`;
      return { ...finish(s, own(s, 'failure', title, detail), true), shares: s.sharing };
    }
    input = gateInput(s, start);
  } catch (e) {
    if (e instanceof Unreadable) return unreadable(e);
    if (e instanceof LaneError) return finish(s, own(s, 'failure', e.message, e.cause?.message ?? ''), true);
    if (e instanceof Gone) {
      // Still a hold: findings recorded on that commit may be open. No retry brings it back,
      // and the walk meets it again on every later head of this PR.
      const which = e.sha ? `earlier commit ${e.sha.slice(0, 7)}` : 'an earlier head a force-push dropped';
      const what = `${which} no longer resolves on GitHub, so its findings can't be read`;
      const out =
        'Ways out: open a new pull request for this branch (the findings recorded on this one start over there), ' +
        'or merge as an admin.';
      return hold(s, `waiting: ${what}; every gate run holds here until a person steps in`, e, out);
    }
    return hold(s, READ_FAILED, e);
  }
  if (input.result) return finish(s, input.result, true);
  // A finding stays closed where the reviews the gate goes by came after what closed it: on each
  // head a review is carried from, else on the head itself. So a push that takes a fix back, and
  // with it gets the reviews from before the fix, opens the finding again. It also stays closed
  // where it was closed on the head's own patch. A compare that fails holds the head instead:
  // read as not descending, it would reopen a closed finding, and reopening one closed at its
  // fifth re-check caps it.
  const from = [...new Set(LANES.flatMap((lane) => input.lanes[lane].head ?? []))];
  const reviewed = from.length > 0 ? from : [s.head];
  let ledger;
  try {
    ledger = reopenDropped(start, (sha) => {
      if (reviewed.every((head) => descends(s, head, sha)) || samePatch(s, sha)) return true;
      const e = s.uncompared.get(sha);
      if (e !== undefined && e.status !== 404 && e.status !== 422) throw e;
      return false;
    });
  } catch (e) {
    return hold(s, READ_FAILED, e);
  }
  let computed;
  try {
    computed = compute(s, input, ledger);
  } catch (e) {
    return hold(s, 'waiting: the gate could not compute a result; see its run', e);
  }
  // Before posting, the head's gate checks once more. A ledger another gate run posted
  // meanwhile (a sweep, another event, another PR's gate) means this try's reads are stale:
  // fresh reads. And a success is not written when the head's newest run was created or
  // changed since this try's first listing: another gate run wrote this commit while this one
  // read it, maybe from newer reads, and the next gate run decides. A check run records no
  // time it was created or last changed, and a runner's clock is no measure, so the two
  // listings are compared by the newest run's id (GitHub numbers check runs in the order it
  // creates them, the order its required check reads) and by what they show of that run.
  // A success not written, here or below, sends no re-check either: in enforce mode a success
  // has none due, and in shadow mode, where every result is a success, its due findings come
  // due again at the next gate run.
  try {
    const first = s.headRuns;
    s.headRuns = gateRuns(ctx, s.head);
    const stale = ledgersIn(s.headRuns).some((l) =>
      l.pr === s.number ? stamp(l) > stamp(start) : !others.includes(l.pr)
    );
    if (stale) return AGAIN;
    if (computed.result.conclusion === 'success' && newestShown(first, s.name) !== newestShown(s.headRuns, s.name)) {
      const why = 'another gate run wrote this commit while this one read it; the next gate run decides';
      ctx.log(`PR #${s.number} at ${s.head.slice(0, 7)}: ${s.name}: success not written: ${why}`);
      return { ok: true };
    }
  } catch (e) {
    return e instanceof Unreadable ? unreadable(e) : hold(s, READ_FAILED, e);
  }
  // Before a success, the one result that can pass, two more reads; a failure or a pending
  // result passes nothing, so it is written without them.
  // - The PR itself, read again and compared with this try's read of it: a gate run that read
  //   it after a push, a draft flag or a new base, and did all its work before this try's
  //   first listing, is one the listings can't tell from an older one. When the second read
  //   shows another head, draft flag or base, the success is not written; that change's own
  //   gate run decides. A change undone between the two reads goes unseen (review-gate.yml's
  //   known limits).
  // - A PR found closed or moved off the head may be back on it by now (reopened, or pushed
  //   back), which makes the head shared, and its newest check run here may be about to show
  //   this PR's result. One back on the head sends the PR to fresh reads, which find the head
  //   shared.
  try {
    if (computed.result.conclusion === 'success') {
      if (pullRequestChanged(s)) {
        const why = "the pull request's head, draft flag or base changed while this gate run read it; the next gate run decides";
        ctx.log(`PR #${s.number} at ${s.head.slice(0, 7)}: ${s.name}: success not written: ${why}`);
        return { ok: true };
      }
      if (s.departed.some((n) => backOnHead(s, n))) return AGAIN;
    }
  } catch (e) {
    return hold(s, READ_FAILED, e);
  }
  return finish(s, computed.result, computed.keep, computed.due);
}

// A pull request as the gate reads one, alone, in a commit's listing or in the sweep's list of
// open ones: its number, its state (open or closed), its head commit, its base branch (a name,
// not empty) and its draft flag (a boolean, or absent: not a draft). An answer of another shape
// is a failed read.
function isPull(p) {
  return (
    Number.isInteger(p?.number) &&
    ['open', 'closed'].includes(p.state) &&
    SHA.test(p.head?.sha ?? '') &&
    typeof p.base?.ref === 'string' &&
    p.base.ref !== '' &&
    (p.draft === undefined || typeof p.draft === 'boolean')
  );
}

function readPull(ctx, number) {
  const p = api(ctx, `repos/${ctx.repo}/pulls/${number}`);
  if (!isPull(p)) throw new Error(`pull request #${number} came back unread`);
  return p;
}

function pullsOf(ctx, sha) {
  const listing = listed(ctx, `repos/${ctx.repo}/commits/${sha}/pulls?per_page=100`);
  if (!listing.every(isPull)) throw new Error(`the pull requests of ${sha.slice(0, 7)} came back unread`);
  return listing;
}

function pullRequestChanged(s) {
  const p = readPull(s.ctx, s.number);
  return p.head?.sha !== s.head || (p.draft === true) !== (s.pr.draft === true) || p.base?.ref !== s.pr.base?.ref;
}

function backOnHead(s, number) {
  let p = null;
  try {
    p = readPull(s.ctx, number);
  } catch (e) {
    if (e.status !== 404) throw e;
  }
  return p?.state === 'open' && p.head?.sha === s.head;
}

// The open PRs whose head is this commit, this one included: those GitHub lists for the
// commit, on every page, and another PR a gate check on it holds a ledger for, read again
// when GitHub didn't list it.
function openOnHead(s, others) {
  const { ctx, number, head } = s;
  const atHead = (p) => p?.state === 'open' && p.head?.sha === head && Number.isInteger(p.number);
  const listing = pullsOf(ctx, head);
  const open = new Set([number, ...listing.filter(atHead).map((p) => p.number)]);
  const seen = new Set(listing.map((p) => p?.number));
  for (const other of others.filter((n) => !seen.has(n))) {
    let p = null;
    try {
      p = readPull(ctx, other);
    } catch (e) {
      if (e.status !== 404) throw e;
    }
    if (atHead(p)) open.add(other);
  }
  return [...open].sort((x, y) => x - y);
}

function compute(s, input, ledger) {
  const out = decide({ ...input, ledger });
  const text = ledgerText({ ...out.ledger, updated_at: s.ctx.now() });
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

// A ledger as the gate stores it: in its check run's output.text, the ledger marker and a JSON
// block (writeLedger), which a check run holds at most OUTPUT_LIMIT of. When the ledger doesn't
// fit, the Codex explanations (each finding's `detail`) are cut to one length that lets it fit,
// so the longest are cut first and no finding is dropped to make room; a line above the ledger
// says so. A binary search finds that length, and it is not always the longest that fits: a
// cut explanation, with its `…` and its flag, can take more bytes than the whole one, so the
// ledger's size can drop as the length rises to one that many explanations share. Each finding
// whose explanation is cut is flagged `cut: true` (one flagged already keeps its flag), and the
// flags' bytes count in the fit. Too large even with every explanation empty, the ledger comes
// back whole, and compute fails the run as too large. The due files take their findings from
// the core's result, not from this text, and on every run the core restores only a flagged
// explanation from the reviews (decide): from the first item with the recorded text line whose
// explanation is longer and, cut at the recorded one's length, is the recorded one, or from the
// Codex run's own result on its head. So a re-check reads each explanation up to DETAIL_LIMIT
// after a ledger was cut too, while its review is still there.
function ledgerText(l) {
  const whole = writeLedger(l);
  if (bytes(whole) <= OUTPUT_LIMIT) return whole;
  const cutTo = (cap) => {
    const cut = l.findings.filter((f) => [...f.detail].length > cap).length;
    const findings = l.findings.map((f) => ([...f.detail].length > cap ? { ...f, detail: cutDetail(f.detail, cap), cut: true } : f));
    const note =
      `Cut to fit: a check run's text holds at most ${OUTPUT_LIMIT} bytes, so the explanations of ${cut} ` +
      `finding(s) were cut to ${cap} characters each, the longest first; no finding was dropped.`;
    return `${note}\n\n${writeLedger({ ...l, findings })}`;
  };
  if (bytes(cutTo(0)) > OUTPUT_LIMIT) return whole;
  // cutTo(fits) fits and cutTo(over) doesn't: at DETAIL_LIMIT nothing is cut, and `whole` didn't fit
  let fits = 0;
  let over = DETAIL_LIMIT;
  while (over - fits > 1) {
    const cap = Math.floor((fits + over) / 2);
    if (bytes(cutTo(cap)) <= OUTPUT_LIMIT) fits = cap;
    else over = cap;
  }
  return cutTo(fits);
}

// The core's GateInput, less the ledger; or `result`, a failure that needs no lanes.
function gateInput(s, start) {
  const { ctx, pr, number, head } = s;
  const files = changedFiles(ctx, number);
  if (files.problem) return { result: own(s, 'failure', files.problem) };
  s.changed = new Set(files.paths);
  const paths = [...files.paths, ...files.sources];
  const cls = classify(ctx, s.rules, paths);
  if (cls.problem) {
    return {
      result: own(s, 'failure', `config error: classify.mjs failed on ${RULES_PATH} from ${s.rules.ref}`, cls.problem),
    };
  }
  const watched = [...new Set([ctx.config.gate_workflow, ctx.config.claude_workflow, ctx.config.codex_workflow])];
  // Any other workflow or action file the PR adds, changes, deletes or renames away.
  const inWorkflowDir = (p) => WORKFLOW_DIRS.some((dir) => p === dir || p.startsWith(`${dir}/`));
  const workflowFiles = paths.filter((p) => inWorkflowDir(p) && !watched.includes(p));
  const lanes = carriedLanes(s, laneStates(s, head), start);
  const { posted, comments, replied } = postedFindings(s);
  const { run: _claudeRun, ...claude } = withFound(lanes.claude, posted, lanes.claude.head ?? head);
  const { run: _codexRun, ...codex } = lanes.codex;
  return {
    mode: s.mode,
    draft: pr.draft === true,
    headSha: head,
    riskClass: cls.name,
    callerFilesChanged: watched.filter((f) => paths.includes(f)),
    workflowFilesChanged: [...new Set(workflowFiles)],
    depBotOnly: depBotOnly(s),
    codexExpected: codexExpected(ctx, pr, cls.name, paths),
    alwaysReviewHit: alwaysReviewHits(s.rules.data, paths),
    posted: posted.map((p) => p.finding),
    accepted: acceptances(comments),
    replied: (id) => replied.get(id.slice(0, id.lastIndexOf(':'))),
    lanes: { claude, codex },
    samePatch: (sha) => samePatch(s, sha),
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
    ctx.defaultBranch ??= ctx.event.repository?.default_branch || defaultBranchOf(ctx);
    if (ctx.defaultBranch && ctx.defaultBranch !== baseRef) rules = rulesAt(ctx, ctx.defaultBranch);
  }
  return rules ?? { kind: 'off' };
}

// The repository's default branch, as GitHub gives it: an answer without one is a failed read.
function defaultBranchOf(ctx) {
  const branch = api(ctx, `repos/${ctx.repo}`)?.default_branch;
  if (typeof branch !== 'string' || branch === '') throw new Error("the repository's default branch came back unread");
  return branch;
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
  const raw = wholeFile(file);
  if (raw === null) throw new Error(`${RULES_PATH} on ${ref} came back without its whole content`);
  // The file means to the gate what review-gate-core.mjs's rulesKind says, as it means to the
  // lanes (review-gate-lane.mjs config) and codex-gate.mjs; the messages are the gate's.
  const rules = rulesKind(raw.toString('utf8'), parseDocument);
  if (rules.kind === 'broken') return { kind: 'broken', ref, message: brokenRules(rules, ref) };
  if (rules.kind === 'off') return { kind: 'off' };
  if (rules.kind === 'bad mode') return { kind: 'bad mode', ref, value: rules.value };
  return { kind: 'on', ref, raw, data: rules.data, mode: rules.mode };
}

// Why the gate refuses a rules file, as classify.mjs refuses it. No message quotes the file.
function brokenRules(rules, ref) {
  // yaml 2 reads a carriage return outside a CRLF line ending as text, where other readers
  // break the line, so the file means different rules to each.
  if (rules.problem === 'carriage return')
    return (
      `${RULES_PATH} on ${ref} holds a carriage return outside a CRLF line ending, which this ` +
      'parser reads as text and other readers as a line break. Save it with LF or CRLF line endings.'
    );
  // yaml's own messages quote the lines around the error: these name the error and where.
  if (rules.problem === 'error') {
    const where = rules.at ? ` at line ${rules.at.line}, column ${rules.at.col}` : '';
    return `${RULES_PATH} on ${ref}: the YAML parser failed (${rules.code}${where}).`;
  }
  // an alias with no anchor before it, for one
  if (rules.problem === 'converting')
    return `${RULES_PATH} on ${ref}: the YAML parser failed while converting it (${rules.name}).`;
  // A warning is yaml carrying on with its best guess.
  return (
    `${RULES_PATH} on ${ref}: the YAML parser warned (${rules.warnings.join('; ')}) and carried on with its best ` +
    "guess, so classify.mjs refuses the file: an unquoted entry starting with '!' is read as a tag and kept " +
    'empty, and a key written as a list or mapping is turned into a string. Quote every pattern and write ' +
    'each key as a plain name.'
  );
}

// The PR's changed paths and rename sources; a control character or a listing GitHub
// cuts at 3000 files fails closed. A file without a name, or with a rename source that isn't
// one, is a listing of another shape: a failed read.
function changedFiles(ctx, number) {
  const files = listed(ctx, `repos/${ctx.repo}/pulls/${number}/files?per_page=100`);
  const named = (name) => typeof name === 'string' && name !== '';
  if (!files.every((f) => named(f?.filename) && (f.previous_filename == null || named(f.previous_filename)))) {
    throw new Error(`the files of #${number} came back unread`);
  }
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

// Codex runs for the classes its caller reviews, never on a draft, and only when the
// caller's path filter on the base branch lets the changed paths through, as GitHub applies
// it: paths-ignore skips the run when it covers every path, paths when it matches none.
function codexExpected(ctx, pr, cls, paths) {
  if (pr.draft === true) return { expected: false, reason: 'draft' };
  if (!ctx.config.codex_classes.includes(cls)) return { expected: false, reason: `not run for class ${cls}` };
  const filter = codexFilter(ctx, pr.base.ref);
  if (filter !== null && paths.length > 0) {
    const hit = (p) => inFilter(p, filter.patterns);
    if (filter.key === 'paths-ignore' && paths.every(hit)) {
      return { expected: false, reason: 'paths-ignore covers every changed path' };
    }
    if (filter.key === 'paths' && !paths.some(hit)) return { expected: false, reason: 'paths matches no changed path' };
  }
  return { expected: true, reason: `runs for class ${cls}` };
}

// A filter pattern GitHub and minimatch read alike: after one optional leading `!`, names of
// letters, digits, `.`, `_`, `-` and `*` between single slashes, none of them `.` or `..`,
// with `**` only as a whole name. GitHub reads `?`, `+` and a `**` inside a name otherwise;
// minimatch reads braces, brackets, parentheses, `#` and `\` otherwise, and folds `//` and `..`.
function plainPattern(p) {
  return (p.startsWith('!') ? p.slice(1) : p)
    .split('/')
    .every((name) => /^[\w.*-]+$/.test(name) && !['.', '..'].includes(name) && (name === '**' || !name.includes('**')));
}

// As GitHub reads a path filter: the last pattern matching a path decides, a `!` pattern
// taking it back; matched as codex-gate.mjs matches (minimatch, `dot: true`).
function inFilter(path, patterns) {
  let hit = false;
  for (const p of patterns) {
    const negated = p.startsWith('!');
    if (minimatch(path, negated ? p.slice(1) : p, { dot: true })) hit = !negated;
  }
  return hit;
}

// GitHub's answer for the Codex caller's file on a branch, read once per run, a failed read too.
function codexCaller(ctx, ref) {
  if (!ctx.codexCallers.has(ref)) {
    const path = ctx.config.codex_workflow.split('/').map(encodeURIComponent).join('/');
    const read = {};
    try {
      read.answer = ctx.gh(['api', '-X', 'GET', `repos/${ctx.repo}/contents/${path}`, '-f', `ref=${ref}`]);
    } catch (e) {
      read.error = e;
    }
    ctx.codexCallers.set(ref, read);
  }
  const { answer, error } = ctx.codexCallers.get(ref);
  if (error) throw error;
  return answer;
}

// What the Codex caller on a branch gives codex-review.yml's `withheld_paths`, every job's list
// joined, a path per line; '' for none, or no caller there. Throws where it can't tell: an unread
// or unparseable file, one with a carriage return outside a CRLF line ending (as in readRules), or
// a list GitHub would fill in as it runs.
function codexWithheld(ctx, ref) {
  let answer;
  try {
    answer = codexCaller(ctx, ref);
  } catch (e) {
    if (e.status === 404) return '';
    throw e;
  }
  const bytes = wholeFile(JSON.parse(answer));
  if (bytes === null) throw new Error('the answer did not bring the whole file');
  const text = bytes.toString('utf8');
  if (/\r(?!\n)/.test(text)) throw new Error('a carriage return outside a CRLF line ending');
  const doc = parseDocument(text);
  if (doc.errors.length > 0) throw new Error(`unparseable: ${doc.errors[0].message}`);
  if (doc.warnings.length > 0) throw new Error(`not plain YAML: ${doc.warnings[0].message}`);
  // GitHub reads an input's name in any letter case.
  const lists = Object.values(doc.toJS()?.jobs ?? {})
    .flatMap((job) => Object.entries(job?.with ?? {}))
    .filter(([name, list]) => name.toLowerCase() === 'withheld_paths' && list !== '')
    .map(([, list]) => list);
  if (lists.some((list) => typeof list !== 'string' || list.includes('${{'))) {
    throw new Error('withheld_paths is not plain text there');
  }
  return lists.join('\n');
}

// The Codex caller's pull_request path filter on a branch, read once per run:
// {key: 'paths-ignore' | 'paths', patterns}, or null for none.
function codexFilter(ctx, ref) {
  if (!ctx.codexFilters.has(ref)) ctx.codexFilters.set(ref, readCodexFilter(ctx, ref));
  return ctx.codexFilters.get(ref);
}

// A caller that is missing, unreadable (an answer that didn't bring the whole file among
// them, wholeFile) or unparseable, or isn't plain on the way to its filter (a carriage
// return outside a CRLF line ending, as in readRules; an anchor, an alias, a tag or a merge
// key; a pull_request_target trigger beside pull_request; both filters, which GitHub
// refuses; an empty list; a pattern that isn't a string, or that GitHub and minimatch read
// differently, plainPattern), counts as no filter: Codex is then expected as its classes
// say.
function readCodexFilter(ctx, ref) {
  const path = ctx.config.codex_workflow;
  const none = (why) => {
    ctx.log(`${path} on ${ref}: ${why}; Codex is expected as its classes say`);
    return null;
  };
  let doc;
  try {
    const bytes = wholeFile(JSON.parse(codexCaller(ctx, ref)));
    if (bytes === null) return none('the answer did not bring the whole file');
    const text = bytes.toString('utf8');
    if (/\r(?!\n)/.test(text)) return none('a carriage return outside a CRLF line ending');
    doc = parseDocument(text);
  } catch (e) {
    return none(e.status === 404 ? 'missing' : `unread: ${e.message}`);
  }
  if (doc.errors.length > 0) return none(`unparseable: ${doc.errors[0].message}`);
  const plain = (n) => !isAlias(n) && !n?.anchor && !n?.tag;
  const plainMap = (n) => plain(n) && n.items.every((p) => isScalar(p.key) && plain(p.key) && p.key.value !== '<<');
  const field = (map, key) => map.items.find((p) => p.key.value === key)?.value;
  const notPlain = 'an anchor, alias, tag or merge key on the way to its path filter';
  if (!isMap(doc.contents)) return none('not a workflow');
  if (!plainMap(doc.contents)) return none(notPlain);
  const on = field(doc.contents, 'on');
  if (!plain(on)) return none(notPlain);
  if (!isMap(on)) return null;
  if (!plainMap(on)) return none(notPlain);
  // GitHub runs the caller on that event too, which this filter doesn't hold back.
  if (field(on, 'pull_request_target') !== undefined) return none('a pull_request_target trigger beside it');
  const trigger = field(on, 'pull_request');
  if (!plain(trigger)) return none(notPlain);
  if (!isMap(trigger)) return null;
  if (!plainMap(trigger)) return none(notPlain);
  const keys = ['paths-ignore', 'paths'].filter((k) => trigger.items.some((p) => p.key.value === k));
  if (keys.length === 0) return null;
  if (keys.length > 1) return none('both paths and paths-ignore');
  const list = field(trigger, keys[0]);
  const pattern = (n) => isScalar(n) && plain(n) && typeof n.value === 'string' && plainPattern(n.value);
  if (!isSeq(list) || !plain(list) || list.items.length === 0 || !list.items.every(pattern)) {
    return none(`${keys[0]} is not a plain list of patterns`);
  }
  return { key: keys[0], patterns: list.items.map((n) => n.value) };
}

// The Claude lane's bot_check test: opened by a dependency bot, and every commit authored
// by one, committed by one or by web-flow, and signed; an unreadable, empty or capped
// commit list is no proof. The gate adds a check the lane lacks: a list that doesn't name
// the head being judged (one GitHub gave while the head was another commit) is no proof
// either. So after the lane skips as bot_pr, such a list reads as a lane error, until a
// gate run gets the head's own list.
function depBotOnly(s) {
  if (!BOTS.includes(s.pr.user?.login)) return false;
  let commits;
  try {
    commits = commitsOf(s);
  } catch {
    return false;
  }
  if (commits.length === 0 || commits.length >= COMMITS_CAP) return false;
  if (!commits.some((c) => c.sha === s.head)) return false;
  return commits.every(
    (c) =>
      BOTS.includes(c?.author?.login) &&
      (BOTS.includes(c.committer?.login) || c.committer?.login === 'web-flow') &&
      c.commit?.verification?.verified === true
  );
}

// The PR's commits, each with its full sha: a listing of another shape is a failed read, which
// would otherwise leave a commit's ledger out of the walk.
function commitsOf(s) {
  if (s.commits === undefined) {
    const commits = listed(s.ctx, `repos/${s.ctx.repo}/pulls/${s.number}/commits?per_page=100`);
    if (!commits.every((c) => SHA.test(c?.sha ?? ''))) throw new Error(`the commits of #${s.number} came back unread`);
    s.commits = commits;
  }
  return s.commits;
}

// --- the lanes ---------------------------------------------------------------------------

// Whether a run has ended and said something. One that was cancelled, or whose every job skipped,
// has not. One that ended any other way has, whatever it left: a lane that found something it
// could not post fails on purpose, or leaves no result. So has one on a later attempt, whatever
// that does: an earlier attempt ended, and GitHub's listing no longer says how.
const spoke = (run) => run.run_attempt > 1 || (run.status === 'completed' && !['cancelled', 'skipped'].includes(run.conclusion));

// Each lane's runs of its configured workflow file on this head. Each page is an object with a
// list of runs, each a workflow run as the gate reads one (isWorkflowRun); zero pages (see pages)
// or an answer of another shape is a failed read.
function laneRuns(s, head) {
  const { ctx } = s;
  const runs = pages(ctx, `repos/${ctx.repo}/actions/runs?head_sha=${head}&event=pull_request&per_page=100`).flatMap(
    (p) => {
      const page = p?.workflow_runs;
      if (!Array.isArray(page) || !page.every(isWorkflowRun)) {
        throw new Error(`the workflow runs on ${head.slice(0, 7)} came back unread`);
      }
      return page;
    }
  );
  const of = (lane) => runs.filter((r) => r.path === ctx.config[`${lane}_workflow`] && r.event === 'pull_request' && r.head_sha === head);
  return Object.fromEntries(LANES.map((lane) => [lane, of(lane)]));
}

// Each lane's newest run on this head that did not end skipped, or its newest run when every one
// did (the comment in the loop says why). `ended` names the newest run on the head that said
// something (spoke), which can be an earlier one than the run it reads.
function laneStates(s, head) {
  const runs = laneRuns(s, head);
  const lanes = {};
  for (const lane of LANES) {
    // A run whose every job skipped reviewed nothing. A pull request taken from draft to ready
    // gets one beside the ready_for_review run when an event's payload still read draft (the
    // callers keep draft-payload runs in a concurrency group of their own, so neither cancels
    // the other), and it can take the higher id (seen on a fleet pull request). The lane reads its
    // newest run that did not end skipped, and its newest run only when every one did.
    const run = newestRun(runs[lane].filter((r) => r.conclusion !== 'skipped')) ?? newestRun(runs[lane]);
    if (run === null) {
      lanes[lane] = { state: 'none' };
      continue;
    }
    const last = newestRun(runs[lane].filter(spoke));
    lanes[lane] = { ...laneState(s, lane, run, head), ...(last && { ended: { head, run: last.id } }) };
  }
  return lanes;
}

// A workflow run with every field the gate reads typed as GitHub's reference types it: an
// integer id; a string path, event, head_sha and updated_at; status and conclusion each a string
// or null; run_attempt absent or an integer; run_started_at absent or a string.
function isWorkflowRun(r) {
  return (
    Number.isInteger(r?.id) &&
    typeof r.path === 'string' &&
    typeof r.event === 'string' &&
    typeof r.head_sha === 'string' &&
    typeof r.updated_at === 'string' &&
    stringOrNull(r.status) &&
    stringOrNull(r.conclusion) &&
    (r.run_attempt === undefined || Number.isInteger(r.run_attempt)) &&
    (r.run_started_at === undefined || typeof r.run_started_at === 'string')
  );
}

// A finished run is `done` only with its lane result: this lane's, for this PR, head,
// run and attempt, and not an error. A run that did not conclude success is in `error`, with
// its conclusion; one that did, with no such result, is `unreadable`. A listing of its
// artifacts is read only when each artifact has a string name and a boolean `expired`.
function laneState(s, lane, run, head) {
  if (run.status !== 'completed') return { state: 'running' };
  if (run.conclusion !== 'success') return { state: 'error', conclusion: run.conclusion };
  const { ctx } = s;
  const name = `review-gate-lane-${lane}`;
  const listing = api(ctx, `repos/${ctx.repo}/actions/runs/${run.id}/artifacts?name=${name}&per_page=100`);
  const isArtifact = (a) => typeof a?.name === 'string' && typeof a.expired === 'boolean';
  if (!Array.isArray(listing?.artifacts) || !listing.artifacts.every(isArtifact)) {
    throw new Error(`the artifacts of run ${run.id} came back unread`);
  }
  if (!listing.artifacts.some((a) => a?.name === name && a.expired !== true)) return { state: 'unreadable' };
  const dir = mkdtempSync(join(ctx.tmpRoot, 'review-gate-lane-'));
  try {
    ctx.gh(['run', 'download', String(run.id), '-R', ctx.repo, '-n', name, '-D', dir]);
    let result;
    try {
      result = JSON.parse(readFileSync(join(dir, 'lane-result.json'), 'utf8'));
    } catch {
      return { state: 'unreadable' };
    }
    const theirs =
      !!result &&
      result.schema === 1 &&
      result.lane === lane &&
      result.pr === s.number &&
      result.head_sha === head &&
      result.run_id === run.id &&
      result.run_attempt === run.run_attempt &&
      result.outcome !== 'error';
    if (!theirs) return { state: 'unreadable' };
    return { state: 'done', runId: run.id, runAttempt: run.run_attempt, result, run };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

// The head's lanes, where one with no run there that has said something (spoke) takes the review
// it left on an earlier head with the same patch: after a merge from the base branch, or a
// rebase, the review of the pull request's own changes still stands. Only the newest run of the
// lane known to have said something counts: where it left no review, or that head's patch is
// another, or it now runs again, nothing older is carried in its place. The gate knows of such a
// run from the earlier heads it looks at and from the ledger, which keeps the newest it saw
// (`ended`: its head and its number). The earlier heads are the one the event names (a push's
// `before`, a finished run's) and those the ledger names, so a run that ended on another head,
// which no gate run saw, goes unseen; where the comparison with one of them fails, that head may
// hold a newer run, and nothing is carried. Only a review is: a skip speaks of the commits or the
// rules, and the lane's own run is quick to say it again. And only one made against the base
// branch the pull request goes into now: one retargeted since was reviewed on another diff.
// `head` names where a carried review was made, `here` what the lane has done on the head itself,
// which the reviews record gives.
function carriedLanes(s, lanes, start) {
  const missing = LANES.filter((lane) => lanes[lane].ended === undefined);
  const last = { ...start.lanes };
  const heads = new Set([s.ctx.event.before, s.ctx.event.workflow_run?.head_sha, ...missing.map((lane) => last[lane]?.head)]);
  const found = {};
  for (const head of heads) {
    if (missing.length === 0 || head === s.head || !samePatch(s, head)) continue;
    const runs = laneRuns(s, head);
    for (const lane of missing) {
      const run = newestRun(runs[lane].filter(spoke));
      if (run === null || run.id < last[lane]?.run) continue;
      last[lane] = { head, run: run.id };
      found[lane] = run;
    }
  }
  const now = (lane) => {
    const here = lanes[lane];
    if (found[lane] === undefined) return here;
    const ended = last[lane];
    const there = laneState(s, lane, found[lane], ended.head);
    const review = there.state === 'done' && there.result.outcome === 'reviewed' && there.result.base_ref === s.pr.base.ref;
    return review && s.uncompared.size === 0 ? { ...there, head: ended.head, ended, here } : { ...here, ended };
  };
  return Object.fromEntries(LANES.map((lane) => [lane, now(lane)]));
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

// A PR's comments of one kind, each of the shape `shaped` reads: an object with an integer id (a
// finding's id is made from its comment's), its user null, as GitHub's reference allows, or an
// object with a string login (a deleted account's comments name the `ghost` user), as
// review-gate-core.mjs's isComment reads it, and its other fields as isReviewComment or
// isIssueComment (review-gate-core.mjs, which codex-gate.mjs reads the comments with too) says.
// Zero pages (see pages) or a listing of another shape is a failed read.
function commentsOf(ctx, number, kind, endpoint, shaped) {
  const comments = listed(ctx, endpoint);
  const read = (c) => isComment(c) && shaped(c);
  if (!comments.every(read)) throw new Error(`the ${kind} of #${number} came back unread`);
  return comments;
}

// A review comment's other fields as GitHub's reference types them: a string body, created_at
// and original_commit_id, and in_reply_to_id absent, null (read as absent) or an integer.
function isReviewComment(c) {
  return (
    typeof c.body === 'string' &&
    typeof c.created_at === 'string' &&
    typeof c.original_commit_id === 'string' &&
    (c.in_reply_to_id == null || Number.isInteger(c.in_reply_to_id))
  );
}

// The findings the owner accepted, oldest comment first, each by a comment of his own on the pull
// request: written by his account, neither edited nor hidden since, and not posted for him by a
// GitHub app, which is how a Claude session in the cloud comments. A session on his computer
// posts with his own token, which GitHub shows as him: a guard on the computer refuses that one,
// not the gate. A comment's two times must be the same: none of 217 of his had the second
// between them that `untouched` allows a review's. GitHub's reference doesn't say that hiding a
// comment moves the later one; it had for each of 14 hidden, unedited ones looked at (2026-12-29).
function acceptances(comments) {
  return comments
    .filter((c) => c.user?.login === OWNER && c.performed_via_github_app === null && c.updated_at === c.created_at)
    .flatMap((c) => {
      const [, id, fingerprint, reason] = String(c.body ?? '').match(ACCEPT) ?? [];
      return id ? [{ id, fingerprint, by: OWNER, at: c.created_at, comment: c.id, reason: (reason ?? '').trim().slice(0, 500) }] : [];
    })
    .sort((a, b) => a.comment - b.comment);
}

// Every finding the lanes ever posted on the PR, oldest comment first, the PR's comments, and by
// each Codex review, named as its findings' ids begin, the newest reply to it (newestReply).
function postedFindings(s) {
  const { ctx, number } = s;
  const entries = [];
  const add = (c, kind, findings, run = null) => {
    for (const finding of findings) entries.push({ at: Date.parse(c.created_at) || 0, kind, cid: c.id, run, finding });
  };
  const reviewComments = `repos/${ctx.repo}/pulls/${number}/comments?per_page=100`;
  for (const c of commentsOf(ctx, number, 'review comments', reviewComments, isReviewComment)) {
    if (!CLAUDE_AUTHORS.includes(c?.user?.login) || c.in_reply_to_id != null) continue;
    const text = String(c.body ?? '');
    add(c, 'review', [
      {
        id: `claude:${c.id}`,
        lane: 'claude',
        // Read only from Claude's own app: every workflow's job token posts as github-actions[bot],
        // so a comment by that one can count toward Claude's findings, but always blocks.
        prio: c.user.login === CLAUDE_AUTHORS[0] && untouched(c) ? claudePrio(text) : null,
        where: place(c),
        text,
        first_head: c.original_commit_id ?? null,
      },
    ]);
  }
  const issueComments = `repos/${ctx.repo}/issues/${number}/comments?per_page=100`;
  const comments = commentsOf(ctx, number, 'comments', issueComments, isIssueComment);
  const replied = new Map();
  for (const c of comments) {
    const body = String(c?.body ?? '').replace(/\r\n?/g, '\n');
    const opening = body.trimStart();
    if (c?.user?.login === CODEX_AUTHOR && opening.split('\n', 1)[0].trimEnd() === CODEX_HEADER) {
      const mark = body.trimEnd().match(CODEX_MARKER);
      const prefix = mark ? `codex:${mark[1]}.${mark[2]}` : `codex:c${c.id}`;
      add(c, 'codex', codexFindings(parseCodexItems(body), prefix, mark ? mark[3] : null, body));
      if (!replied.has(prefix)) replied.set(prefix, newestReply(comments, c));
    } else if (CLAUDE_AUTHORS.includes(c?.user?.login) && opening.startsWith(LOST_MARKER)) {
      const run = opening.match(LOST_RUN)?.[1] ?? null;
      add(c, 'lost', lostFindings(s, c, opening, run), run);
    }
  }
  const kinds = ['review', 'codex', 'lost'];
  const posted = entries.sort((x, y) => x.at - y.at || kinds.indexOf(x.kind) - kinds.indexOf(y.kind) || x.cid - y.cid);
  return { posted, comments, replied };
}

// The id of the newest comment a re-check reads as a reply to the Codex review in comment `c`
// (review-gate-recheck.mjs, repliesTo): a top-level one by a person, posted after it; undefined for
// none. Which of the review's findings it answers, if any, is for the re-check to say.
function newestReply(comments, c) {
  const byPerson = ({ user }) => !!user?.login && user.type !== 'Bot' && !user.login.endsWith('[bot]');
  const ids = comments.filter((r) => byPerson(r) && Date.parse(r.created_at) > Date.parse(c.created_at)).map((r) => r.id);
  return ids.length > 0 ? Math.max(...ids) : undefined;
}

// A review comment's place: `path:line`, `path:first-last`, or the path alone.
function place(c) {
  const end = c.original_line ?? c.line ?? null;
  const start = c.original_start_line ?? c.start_line ?? null;
  if (!Number.isInteger(end)) return String(c.path ?? '');
  return Number.isInteger(start) && start !== end ? `${c.path}:${start}-${end}` : `${c.path}:${end}`;
}

// The findings of a lost-findings comment: its items (lostItems), from the head its run
// reviewed; with no item, the comment itself is one finding. None has a severity, whatever its
// text opens with: an item has lost its line breaks (lostItems), so a second, more severe tag
// can't be told from words, and the comment is by github-actions[bot] (postedFindings).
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
  const items = lostItems(body);
  if (items.length === 0) return [make(0, '', body.split('\n').slice(1).join('\n').trim() || 'lost findings')];
  return items.map((text, i) => make(i, text.match(/^`([^`]+)`/)[1], text));
}

// The items of a lost-findings comment, read only from its "Findings recovered" section,
// each once. The section ends where the guard step (claude-review.yml) writes its next part: a
// line that is its subagent-report or final-message heading, or one of its closing lines;
// with none, as in a comment cut at the step's size cap, at the comment's end. An item
// starts at a line in the step's "- `path:lines` - body" form (the body possibly empty) and
// runs to the next such line, as a body can span lines, headings among them; it is read
// without the "- ", its whitespace collapsed. The lost-findings guard's selftest (S24) reads
// the comments it posts with this function.
export function lostItems(body) {
  const lines = body.split('\n');
  const from = lines.findIndex((line) => line.startsWith(LOST_SECTION));
  const ends = (line) => LOST_NEXT.includes(line) || LOST_CLOSING.some((start) => line.startsWith(start));
  const to = lines.findIndex((line, i) => i > from && ends(line));
  const section = from < 0 ? [] : lines.slice(from + 1, to < 0 ? undefined : to);
  const found = [];
  for (const line of section) {
    const item = line.match(LOST_ITEM)?.[1];
    if (item !== undefined) found.push(item);
    else if (found.length > 0) found[found.length - 1] += `\n${line}`;
  }
  return [...new Set(found.map((text) => text.split(/\s+/).filter(Boolean).join(' ')))];
}

// The head the run that posted a lost-findings comment reviewed; null for a run that is gone
// (404). Any other failure, after the three tries, is a lane error, and so is an answer
// without the run's full head commit: a null head would stay in the ledger for good.
function runHead(ctx, id) {
  if (!ctx.runHeads.has(id)) {
    let head = null;
    try {
      head = api(ctx, `repos/${ctx.repo}/actions/runs/${id}`)?.head_sha;
      if (!SHA.test(head ?? '')) throw new Error(`run ${id} came back unread`);
    } catch (e) {
      head = null;
      if (e.status !== 404) {
        const title = `lane error: Claude run ${id}, which posted lost findings, could not be read; the next gate run retries`;
        throw new LaneError(title, { cause: e });
      }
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

// The gate's check runs on a commit, both names, written by GitHub Actions. Each page is an
// object with a list of runs, each a check run as the gate reads one (isCheckRun); zero pages
// (see pages) or an answer of another shape is a failed read, never a commit with no gate
// history. A run whose app is null, a run of no app GitHub names, is another app's: skipped.
function gateRuns(ctx, sha) {
  return pages(ctx, `repos/${ctx.repo}/commits/${sha}/check-runs?filter=all&app_id=${ACTIONS_APP}&per_page=100`)
    .flatMap((p) => {
      const runs = p?.check_runs;
      if (!Array.isArray(runs) || !runs.every(isCheckRun)) {
        throw new Error(`the check runs on ${sha.slice(0, 7)} came back unread`);
      }
      return runs;
    })
    .filter((r) => r.app?.id === ACTIONS_APP && GATE_NAMES.includes(r.name));
}

// A check run with every field the gate reads typed as GitHub's reference types it: an integer
// id; a string name and status; app null, or an object whose id is an integer; conclusion,
// started_at and completed_at each a string or null; and output an object whose title, summary
// and text are each a string or null. Types only: GitHub sends words its schema lacks (a
// conclusion of `stale`).
function isCheckRun(r) {
  return (
    Number.isInteger(r?.id) &&
    typeof r.name === 'string' &&
    (r.app === null || Number.isInteger(r.app?.id)) &&
    typeof r.status === 'string' &&
    stringOrNull(r.conclusion) &&
    stringOrNull(r.started_at) &&
    stringOrNull(r.completed_at) &&
    stringOrNull(r.output?.title) &&
    stringOrNull(r.output?.summary) &&
    stringOrNull(r.output?.text)
  );
}

function stringOrNull(value) {
  return value === null || typeof value === 'string';
}

// The ledgers the check runs hold, every PR's; one that doesn't read is "needs Jonathan".
function ledgersIn(runs) {
  const ledgers = [];
  for (const run of runs) {
    let l;
    try {
      l = readLedger(run.output?.text);
    } catch (e) {
      throw new Unreadable(`check run ${run.id}: ${e.message}`);
    }
    if (l !== null) ledgers.push(l);
  }
  return ledgers;
}

// One PR's ledgers in the check runs, less the empty ones that only name the PR (blankLedger):
// those stand in for no history.
function ledgersOn(runs, number) {
  return ledgersIn(runs).filter((l) => l.pr === number && !(l.updated_at === FRESH && l.findings.length === 0));
}

// The ledger of a PR with no history yet; on a check run posted before the PR's ledger is
// known, it names the PR to another PR's gate.
function blankLedger(number) {
  return { v: 1, pr: number, updated_at: FRESH, findings: [] };
}

// The other PRs whose ledgers the check runs hold.
function otherPrs(runs, number) {
  return [...new Set(ledgersIn(runs).map((l) => l.pr))].filter((n) => n !== number);
}

// The run of the list that GitHub created last: the one with the highest id; null for none.
function newestRun(runs) {
  return runs.reduce((n, r) => (n === null || r.id > n.id ? r : n), null);
}

// The head's newest run with the name, as a listing shows it: its id, state, times and output.
function newestShown(runs, name) {
  const n = newestRun(runs.filter((r) => r.name === name));
  if (n === null) return null;
  const { status, conclusion = null, started_at = null, completed_at = null, output } = n;
  return JSON.stringify([n.id, status, conclusion, started_at, completed_at, output?.title, output?.summary, output?.text]);
}

// The PR whose ledger a check run holds; null for none, and for text that doesn't read.
function ledgerOwner(run) {
  try {
    return readLedger(run.output?.text)?.pr ?? null;
  } catch {
    return null;
  }
}

// The ledger to start from: the head's own, merged on a push (a synchronize event) with the
// one on the push's `before`, the newer copy of each finding winning, as a push back to a
// commit the gate wrote finds there a ledger older than the one the push left; when neither
// holds one, every ledger on the PR's commits and on heads a force-push dropped; else a
// fresh one. One read from a check run is carried to the head when this run writes no
// ledger itself; while `before` is read, the head's own. An earlier commit GitHub no
// longer resolves throws Gone, but for a push's `before` when the head holds its own ledger:
// that head goes on from its own, as every later gate run on it does, none reading `before`.
function startingLedger(s) {
  const { ctx, number, head } = s;
  const pick = (ledgers) => {
    const l = mergeLedgers(ledgers);
    s.carried = ledgerText(l);
    return l;
  };
  const runsOn = (sha) => {
    try {
      return gateRuns(ctx, sha);
    } catch (e) {
      throw e.status === 404 || e.status === 422 ? new Gone(sha, e) : e;
    }
  };
  const here = ledgersOn(s.headRuns, number);
  const ev = ctx.event;
  if (
    ev.pull_request?.number === number &&
    ev.action === 'synchronize' &&
    ev.after === head &&
    SHA.test(ev.before ?? '')
  ) {
    if (here.length > 0) pick(here);
    let before = [];
    try {
      before = ledgersOn(runsOn(ev.before), number);
    } catch (e) {
      if (!(e instanceof Gone && here.length > 0)) throw e;
    }
    if (here.length > 0 || before.length > 0) return pick([...here, ...before]);
  } else if (here.length > 0) {
    return pick(here);
  }
  const dropped = forcePushedAway(ctx, number);
  const shas = new Set([...commitsOf(s).map((c) => c?.sha), ...dropped]);
  shas.delete(head);
  const on = new Map([...shas].filter((sha) => SHA.test(sha ?? '')).map((sha) => [sha, ledgersOn(runsOn(sha), number)]));
  const all = [...on.values()].flat();
  if (all.length === 0) return blankLedger(number);
  // A dropped head with no ledger may have had commits under it, which none of these are, whose
  // ledger names a newer run of a lane than any here. So the runs named keep their numbers, which
  // nothing older is carried past, and lose their heads: none of their reviews is carried.
  const headless = (lanes) => Object.fromEntries(Object.entries(lanes ?? {}).map(([lane, { run }]) => [lane, { head: '', run }]));
  const unsure = dropped.some((sha) => on.get(sha)?.length === 0);
  return pick(unsure ? all.map((l) => ({ ...l, lanes: headless(l.lanes) })) : all);
}

// The heads force-pushes dropped, as the PR's timeline names them. GitHub's schema gives each
// event's beforeCommit as a commit or null. A node naming a commit by its full id gives that head;
// a null beforeCommit is GitHub giving no commit for a head that may hold findings, so it throws
// Gone; any other node is an answer of another shape, a failed read, and so are zero pages (see
// pages); a page with no node is no force-push. Every node is checked before one is taken as
// gone, so an answer of another shape is retried, never held for good.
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
  if (!Array.isArray(pagesRead) || pagesRead.length === 0) throw new Error('the force-push timeline came back unread');
  const nodes = pagesRead.flatMap((page) => {
    const nodes = page?.data?.repository?.pullRequest?.timelineItems?.nodes;
    if (!Array.isArray(nodes)) throw new Error('the force-push timeline came back unread');
    return nodes;
  });
  const noCommit = (n) => n?.beforeCommit === null;
  if (!nodes.every((n) => noCommit(n) || SHA.test(n?.beforeCommit?.oid ?? ''))) {
    throw new Error('the force-push timeline came back unread');
  }
  if (nodes.some(noCommit)) throw new Gone(null, new Error('the force-push timeline gives no commit for a dropped head'));
  return nodes.map((n) => n.beforeCommit.oid);
}

// Whether commit `head` descends from `sha`: `sha` itself does; else GitHub's compare says
// `ahead` or `identical`, where `behind` and `diverged` say it doesn't and any other answer is a
// failed read. A commit GitHub can't find or compare (404, 422) counts as not descending; any
// other failure throws, and nothing is kept of it for a later call.
function descends(s, head, sha) {
  if (sha === head) return true;
  if (!SHA.test(sha ?? '')) return false;
  s.descents ??= new Map();
  const pair = `${sha}...${head}`;
  if (!s.descents.has(pair)) {
    let status = null;
    try {
      status = s.ctx.gh(['api', `repos/${s.ctx.repo}/compare/${pair}`, '--jq', '.status']).trim();
    } catch (e) {
      if (e.status !== 404 && e.status !== 422) throw e;
    }
    if (status !== null && !['ahead', 'identical', 'behind', 'diverged'].includes(status)) {
      throw new Error(`the comparison of ${sha.slice(0, 7)} with ${head.slice(0, 7)} came back unread`);
    }
    s.descents.set(pair, status === 'ahead' || status === 'identical');
  }
  return s.descents.get(pair);
}

// --- the pull request's own patch ---------------------------------------------------------

// Whether the pull request's own changes at commit `sha` are the head's: each commit is compared
// with the base branch from where it left it, so what a merge from the base branch brings in is in
// neither. Any doubt is a no, an answer that can't be read included: the head then counts as
// changed, both lanes review it, and open findings are re-checked. So is a comparison of the head
// that lists other files than GitHub's own list of the pull request's (s.changed): one GitHub cut,
// or made with a tag of the base branch's name. A comparison that fails is kept (s.uncompared) for
// the two askers a wrong no would mislead: a carry (carriedLanes) and a closed finding, which it
// would open (gateHead).
function samePatch(s, sha) {
  if (!SHA.test(sha ?? '')) return false;
  s.patches ??= new Map();
  if (!s.patches.has(sha)) {
    let same = false;
    try {
      const own = patchAt(s, s.head);
      const whole = own.files?.length === s.changed.size && own.files.every((f) => s.changed.has(f.filename));
      same = whole && equalPatches(s, patchAt(s, sha), own);
    } catch (e) {
      s.uncompared.set(sha, e);
      const heads = `${sha.slice(0, 7)} and ${s.head.slice(0, 7)}`;
      s.ctx.log(`PR #${s.number}: could not compare its changes at ${heads}, so the head counts as changed: ${e.message}`);
    }
    s.patches.set(sha, same);
  }
  return s.patches.get(sha);
}

// The pull request's changes at a commit.
const patchAt = (s, sha) => compareOnce(s, s.pr.base.ref, sha);

// A comparison, asked once a gating: the head's own, and that of two bases, are needed for each
// commit the head is held against. One that failed fails again.
function compareOnce(s, from, to) {
  s.compared ??= new Map();
  const pair = `${from}...${to}`;
  if (!s.compared.has(pair)) {
    let got;
    try {
      got = { answer: comparison(s.ctx, from, to) };
    } catch (error) {
      got = { error };
    }
    s.compared.set(pair, got);
  }
  const { answer, error } = s.compared.get(pair);
  if (error !== undefined) throw error;
  return answer;
}

// GitHub's comparison of two commits, from their merge base: its `status`, the merge base, and the
// files, each with its blob at the later commit and its hunks. An answer of another shape is a
// failed read. GitHub lists 300 files at most, so a list that long may be cut: null.
function comparison(ctx, from, to) {
  const got = api(ctx, `repos/${ctx.repo}/compare/${encodeURIComponent(from)}...${to}?per_page=1`);
  const isFile = (f) => typeof f?.filename === 'string' && typeof f.status === 'string' && (f.sha === null || typeof f.sha === 'string');
  const base = got?.merge_base_commit?.sha;
  if (typeof got?.status !== 'string' || !SHA.test(base ?? '') || !Array.isArray(got.files) || !got.files.every(isFile)) {
    throw new Error(`the comparison of ${from.slice(0, 40)} with ${to.slice(0, 7)} came back unread`);
  }
  return { status: got.status, base, files: got.files.length < COMPARE_FILES_CAP ? got.files : null };
}

// Whether two readings of the pull request's patch, one on an older base than the other or both on
// the same, are one patch: the same files changed the same way. A file the base branch left alone in
// between must read the same, byte for byte (its blob is the same). One it changed too can't, so
// there the hunks must be the same, each moved by exactly what the base branch added or removed
// above it, none where the base branch changed lines, and none with text that may stand for other
// bytes (ALIKE).
function equalPatches(s, a, b) {
  if (a.files === null || b.files === null || a.files.length !== b.files.length) return false;
  let moved = [];
  if (a.base !== b.base) {
    const between = compareOnce(s, a.base, b.base);
    if (between.status === 'behind') return equalPatches(s, b, a);
    if (between.status !== 'ahead' || between.files === null) return false;
    moved = between.files;
  }
  const later = new Map(b.files.map((f) => [f.filename, f]));
  return a.files.every((f) => {
    const g = later.get(f.filename);
    if (g === undefined || g.status !== f.status || (g.previous_filename ?? null) !== (f.previous_filename ?? null)) return false;
    const names = [f.filename, f.previous_filename ?? f.filename];
    const main = moved.filter((m) => names.includes(m.filename) || names.includes(m.previous_filename));
    if (main.length === 0) return f.sha !== null && g.sha === f.sha;
    if (f.status !== 'modified' || main.length > 1 || main[0].status !== 'modified') return false;
    return equalHunks(hunks(f), hunks(g), hunks(main[0]));
  });
}

// What two different bytes can both read as: gh writes a control character in caret notation, the
// text `^A` for the byte 1, and GitHub's JSON can hold no byte that isn't UTF-8.
const ALIKE = /\^[@-_?]|\uFFFD/;

function equalHunks(a, b, main) {
  if (a === null || b === null || main === null || a.length !== b.length) return false;
  return a.every((h, i) => {
    if (ALIKE.test(h.body)) return false;
    if (main.some((m) => m.from < h.from + h.lines && h.from < m.from + m.lines)) return false;
    const shift = main.filter((m) => m.from < h.from).reduce((n, m) => n + m.grew, 0);
    return b[i].from === h.from + shift && b[i].body === h.body;
  });
}

// A file's hunks: the line each starts at before (`from`), its `lines` before, how many it `grew`
// by, and its text. null when GitHub gave no patch, or one that doesn't hold what
// its own counts say (a cut one), or a hunk on an empty file, which has no line to start at.
function hunks(file) {
  if (typeof file.patch !== 'string') return null;
  const [before, ...parts] = file.patch.split(/^@@ -(\d+)(?:,(\d+))? \+\d+(?:,(\d+))? @@.*$/m);
  const found = [];
  for (let i = 0; i < parts.length; i += 4) {
    const [from, lines, after] = [parts[i], parts[i + 1] ?? 1, parts[i + 2] ?? 1].map(Number);
    const body = parts[i + 3].replace(/^\n|\n$/g, '');
    const count = (marks) => body.split('\n').filter((line) => marks.includes(line[0])).length;
    if (lines === 0 || count(' -') !== lines || count(' +') !== after) return null;
    found.push({ from, lines, grew: after - lines, body, added: count('+'), removed: count('-') });
  }
  const total = (key) => found.reduce((n, h) => n + h[key], 0);
  return before === '' && total('added') === file.additions && total('removed') === file.deletions ? found : null;
}

function stamp(l) {
  const t = Date.parse(l.updated_at);
  return Number.isNaN(t) ? -Infinity : t;
}

// --- posting -------------------------------------------------------------------------------

// A result the gate makes itself, in the mode's form: shadow mode posts success with the
// would-be result in its title, as the core does. Its summary, the first line and the detail
// alike, escapes each `\` and `<` (escapeSummary), as the core's summaries do, so what it
// quotes (a base branch's name, its rules' value, classify.mjs's and GitHub's error text, a
// ledger's problem) loses no backslash and opens no HTML tag or comment that hides the rest of
// it, but for a `<` in a bare web address (escapeSummary). The title (output.title) is plain
// text, as written.
function own(s, conclusion, title, detail = '') {
  const shadow = s.mode === 'shadow';
  const shown = shadow ? `shadow, would be ${conclusion ?? 'pending'}: ${title}` : title;
  const summary = detail ? `${shown}\n\n${detail}` : shown;
  return {
    conclusion: shadow ? 'success' : conclusion,
    title: shown,
    summary: escapeSummary(summary),
  };
}

// Pending, and nothing new in the ledger: the next gate run retries. `next`, when given, is
// what a person can do, shown before the error.
function hold(s, title, error, next = '') {
  if (error) s.ctx.log(`PR #${s.number}: ${error.message}`);
  const detail = [next, error?.message ?? ''].filter((part) => part !== '').join('\n\n');
  return { ...finish(s, own(s, null, title, detail), true), ok: false };
}

// The check runs with the mode's name on the head show this result: this PR's runs, any run
// naming no PR, and the runs of PRs this try found closed or moved off the head (departed) or
// sharing it, which keep their ledgers; never another open PR's run otherwise, or one not
// looked up, but for the marks after the last listing (below). GitHub's required check reads
// the newest run created on the head with the name, whatever an older one shows, and keeps a
// completed run completed, whatever a PATCH says. A review lane's re-run copies the gate's
// runs on the head into its own check suite, conclusions included, and a copy is the newest
// run until the gate runs again, when the re-run finishes; so no run is to be left showing an
// old success for a copy to bring back.
// - A result that is not a success (pending, a failure, a hold) goes on a new run, the newest:
//   no gate run that listed the head's runs before it was created can write a pass on it. The
//   older runs not showing a completed failure yet are marked one: on a pending result, and any
//   run not completed yet, "superseded"; any other, this failure.
// - A success goes on the newest run, the one GitHub reads; on this PR's own newest, which
//   carries its ledger; and on any run not completed yet, so none is left spinning. The older
//   runs keep what they show, as a rule the failure the marking above left: GitHub's required
//   check never reads them. So a success over a head of 50 gate runs is one write (two when
//   the newest is another PR's), not 50, and the next result that is not one marks only what
//   that success wrote. gateHead writes no success when the head's newest run was created or
//   changed since its try's first listing, or when the PR, read again, shows another head,
//   draft flag or base than its try's read (a change undone in between goes unseen). With no
//   run of this PR to write, a success creates one in progress, lists the runs again, and
//   passes it only if no other run was created between its last listing and its own run; else
//   that run stays in progress, saying so, and the next gate run decides. The run it creates
//   is the newest, so a listed run is written only when not completed; a run created after it
//   is the newer, and GitHub reads that one.
// - Then each lists the head's runs once more, so that of two gate runs writing the head at
//   once, at least one sees the other's write. A result that is not a success marks every
//   other run of its name that shows a pass now failure, "superseded", whoever's ledger it
//   holds: a success another gate run wrote from older reads after this one listed, a lane
//   re-run's copy of an old pass, a pass an earlier success left on the run of a PR that has
//   left the head, which a try that ended early (a config error, a read that failed) never
//   looked up. No PR on this commit may show a pass under this check's name beside this
//   result: a second open PR on it shares the commit, which fails both. It also tries once
//   more a mark that failed above; when that listing or a mark after it keeps failing, its
//   due re-checks still go out. A success that finds a run newer than the newest it was
//   decided on, other than one it created, withdraws: the runs it passed, and any newer run
//   that shows a pass, are marked failure, "superseded", and the next gate run decides.
//   Neither can tell a fresh pass from a stale one or a copy, so a fresh pass caught in that
//   moment is marked too, failing closed. A mark keeps the run's own text, which may hold a
//   newer ledger than this run's. Each of these marks is tried even when one before it
//   fails, so the newest run is marked whatever the order of the listing; then the gate run
//   fails. A success in shadow mode lists nothing more: that check passes everything anyway,
//   and a mark would show it failing. What stays open is in review-gate.yml's header.
// The reverse stays, failing closed: a result that is not a success, read before a newer
// success was written, comes on a new run and shows until the next gate run; and the ledger
// it writes on this PR's runs (write, below) can replace the one that success wrote, so a
// finding that success recorded closed is re-checked again, its re-check count as the older
// ledger had it.
// The commit status (publish_status, enforce mode only) says the same as the check run, for
// GitHub stops reading that one. It files a check run made through the API in the check suite of
// the commit's first workflow run, whichever workflow that is, takes no say in it, and leaves a
// whole suite out of the required checks once its workflow has a newer run on the commit: a pull
// request marked ready or edited then waits for `review-gate` for good, passed or not, as every
// later result lands in the same suite. A status is in no suite. Where GitHub reads both, it
// needs both to pass, so neither passes over the other's failure (a trial, 2026-12-31); where the
// check run is hidden, the status alone decides, so once two gate runs that wrote the head at once
// have ended, it may not hold a pass the check runs have lost. GitHub reads the newest status, so:
// - a result that is not a success is written right after its check run is created;
// - a success is written between two listings of the runs: not at all when the first shows a newer
//   run, and taken back when the second does.
// So a success either sees the other's check run, or has its status replaced by the other's. The
// first listing only keeps short the moment in which a pass is up that the second takes back.
// A status that can't be written fails the gate run; the rest is still written.
// `keep`: no new ledger, so each run keeps its own text, listed again just before (another
// gate run may have posted a newer one), and a new run carries the one this run read. The
// summary ends with the gate run's link: GitHub ignores the details_url of a run a
// GITHUB_TOKEN writes, so none is sent.
function finish(s, result, keep, due) {
  const { ctx } = s;
  if (keep) {
    try {
      s.headRuns = gateRuns(ctx, s.head);
    } catch (e) {
      ctx.log(`PR #${s.number}: the head's gate checks could not be listed again: ${e.message}`);
    }
  }
  const tail = `\n\ngate scripts: ${ctx.scriptsSha.slice(0, 7)}; gate run: ${ctx.runUrl}`;
  const shown = (title, summary) => ({ title: cut(title, TITLE_LIMIT), summary: cutLines(summary, OUTPUT_LIMIT - bytes(tail)) + tail });
  const output = shown(result.title, result.summary);
  const superseded = shown(SUPERSEDED, `${SUPERSEDED}\n\n${SUPERSEDED_WHY}`);
  const pending = result.conclusion === null;
  const success = result.conclusion === 'success';
  const state = pending ? { status: 'in_progress' } : { status: 'completed', conclusion: result.conclusion };
  const withText = (text, out = output) => (typeof text === 'string' && bytes(text) <= OUTPUT_LIMIT ? { ...out, text } : out);
  const post = (body) => ctx.gh(['api', '-X', 'POST', `repos/${ctx.repo}/check-runs`], { body: { name: s.name, head_sha: s.head, ...body } });
  const patch = (id, body) => ctx.gh(['api', '-X', 'PATCH', `repos/${ctx.repo}/check-runs/${id}`], { body });
  const say = (what) => ctx.log(`PR #${s.number} at ${s.head.slice(0, 7)}: ${s.name}: ${what}`);
  const publishes = ctx.config.publish_status === true && s.mode !== 'shadow';
  let told = true;
  const tell = (conclusion, title) => {
    if (!publishes) return;
    // GitHub refuses a description with a character of 4 bytes, an emoji in a file's name for one.
    const description = cut(title.replace(/[^\x20-\ud7ff\ue000-\uffff]/gu, '?'), STATUS_LIMIT);
    const body = { context: s.name, state: conclusion ?? 'pending', description, target_url: ctx.runUrl };
    try {
      ctx.gh(['api', '-X', 'POST', `repos/${ctx.repo}/statuses/${s.head}`], { body });
    } catch (e) {
      told = false;
      ctx.log(`PR #${s.number}: the commit status could not be written: ${e.message}`);
    }
  };
  // The runs this PR's gate writes: its own and those naming no PR (mine), and those of PRs
  // found departed or sharing the head (kept), in any listing.
  const isMine = (r) => r.name === s.name && [null, s.number].includes(ledgerOwner(r));
  const isKept = (r) => r.name === s.name && [...(s.departed ?? []), ...(s.sharing ?? [])].includes(ledgerOwner(r));
  const named = s.headRuns.filter((r) => r.name === s.name);
  const mine = s.headRuns.filter(isMine);
  const others = s.headRuns.filter(isKept);
  const text = keep ? s.carried : result.text;
  const completed = (r) => r.status === 'completed';
  const failed = (r) => completed(r) && r.conclusion === 'failure';
  const passes = (r) => completed(r) && r.conclusion === 'success';
  const write = (run) => {
    const runText = keep || !isMine(run) ? run.output?.text : result.text;
    return patch(
      run.id,
      success || (!pending && completed(run))
        ? { ...state, output: withText(runText) }
        : { status: 'completed', conclusion: 'failure', output: withText(runText, superseded) }
    );
  };
  // Marks each run failure, "superseded", trying every one even when a mark before it fails
  // (the newest, the one GitHub reads, may come last); then throws the first failure, each
  // further one logged here, as the gate logs the thrown one.
  const supersedeAll = (runs) => {
    let first = null;
    for (const run of runs) {
      try {
        patch(run.id, { status: 'completed', conclusion: 'failure', output: withText(run.output?.text, superseded) });
      } catch (e) {
        if (first) ctx.log(`PR #${s.number}: ${e.message}`);
        first ??= e;
      }
    }
    if (first) throw first;
  };
  if (!success) {
    const posted = JSON.parse(post({ ...state, output: withText(text) }));
    tell(result.conclusion, output.title);
    const missed = new Set();
    for (const run of [...mine, ...others].filter((r) => !failed(r))) {
      try {
        write(run);
      } catch (e) {
        missed.add(run.id);
        ctx.log(`PR #${s.number}: check run ${run.id} could not be marked: ${e.message}; it is tried again after the runs are listed again`);
      }
    }
    say(`${result.conclusion ?? 'pending'}: ${output.title}`);
    let again;
    try {
      again = gateRuns(ctx, s.head).filter(
        (r) => r.name === s.name && r.id !== posted?.id && (passes(r) || (missed.has(r.id) && !failed(r)))
      );
      supersedeAll(again);
    } catch (e) {
      // The result is written, so the re-checks it waits on still go out; the gate run fails.
      ctx.log(`PR #${s.number}: ${e.message}`);
      return { ok: false, head: s.head, due };
    }
    if (again.length > 0) say(`${again.length} more run(s) marked failure, superseded: listed after this run's writes, each showed a pass or had its mark fail`);
    return { ok: told, head: s.head, due };
  }
  // The newest run, which GitHub reads: a run this creates, else the newest of those listed.
  // `decided`: the newest run with the name this success was decided on, listed before any
  // run it creates.
  let newest = newestRun([...mine, ...others]);
  const decided = newestRun(named)?.id ?? 0;
  let made = null;
  if (mine.length === 0) {
    made = JSON.parse(post({ status: 'in_progress', output: withText(text, shown(CHECKING, `${CHECKING}\n\n${CHECKING_WHY}`)) }));
    if (!Number.isInteger(made?.id)) throw new Error('the check run the gate created came back without an id');
    if (gateRuns(ctx, s.head).some((r) => r.name === s.name && r.id > decided && r.id < made.id)) {
      patch(made.id, { status: 'in_progress', output: withText(text, shown(CROSSED, `${CROSSED}\n\n${CROSSED_WHY}`)) });
      tell(null, CROSSED);
      say(`pending: ${CROSSED}`);
      return { ok: told, head: s.head, due };
    }
    patch(made.id, { ...state, output: withText(text) });
    newest = made;
  }
  const ownNewest = newestRun(mine);
  const passed = [...mine, ...others].filter((r) => r === newest || r === ownNewest || !completed(r));
  for (const run of passed) write(run);
  // Any run newer than `decided` but the one this created: on the create path, one from the
  // range its check above found empty counts too, as a listing may show a just-created run late.
  const overtaken = (runs) => runs.some((r) => r.name === s.name && r.id > decided && r.id !== made?.id);
  let after = publishes ? gateRuns(ctx, s.head) : null;
  if (!after || !overtaken(after)) {
    tell('success', output.title);
    after = null;
  }
  say(`success: ${output.title}`);
  if (s.mode === 'shadow') return { ok: true, head: s.head, due };
  after ??= gateRuns(ctx, s.head);
  if (overtaken(after)) {
    const wrote = new Set([made?.id, ...passed.map((r) => r.id)]);
    tell('failure', SUPERSEDED);
    supersedeAll(after.filter((r) => (isMine(r) || isKept(r)) && passes(r) && (wrote.has(r.id) || r.id > decided)));
    say('success withdrawn: a newer run appeared on this commit while this gate run wrote it; the next gate run decides');
  }
  return { ok: told, head: s.head, due };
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

// The same, ending at a whole line: a code span the cut left open would let GitHub read the text
// in it as Markdown. A first line too long by itself goes; the title has its start.
function cutLines(text, limit) {
  const kept = cut(text, limit);
  return kept === text ? text : `${kept.slice(0, kept.lastIndexOf('\n') + 1)}…`;
}

function bytes(text) {
  return Buffer.byteLength(text, 'utf8');
}

// --- gh helpers ----------------------------------------------------------------------------

function api(ctx, endpoint) {
  return JSON.parse(ctx.gh(['api', endpoint]));
}

// Zero pages is no answer: gh opens a page before each answer it writes, an empty list's too.
function pages(ctx, endpoint) {
  const all = JSON.parse(ctx.gh(['api', '--paginate', '--slurp', endpoint]));
  if (!Array.isArray(all) || all.length === 0) throw new Error(`${endpoint} came back without pages`);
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
