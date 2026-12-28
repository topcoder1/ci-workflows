// The review lanes' side of the review gate (review-gate.yml). claude-review.yml and
// codex-review.yml fetch it at run time from this repository, beside review-gate-core.mjs
// and classifier-deps.mjs, which it imports, as they fetch their other scripts.
//
//   node review-gate-lane.mjs config --repo <owner/repo> --base <branch> [--default <branch>]
//     The gate's mode for a pull request into <branch>, read as review-gate.mjs reads it,
//     through the same reader (review-gate-core.mjs, rulesKind): the base branch's
//     .github/risk-paths.yml, or with no file there the default branch's
//     (--default, else the repository's). Prints `mode=shadow`, `mode=enforce` or `mode=`
//     (off: no file, or no `review_gate:` key) for GITHUB_OUTPUT. A file the gate calls a
//     config error (it doesn't parse, yaml warns, or the mode is neither shadow nor enforce)
//     prints `mode=enforce`, the name the gate posts that error under, so the lanes keep
//     publishing. With a mode, the file goes byte for byte to
//     $RUNNER_TEMP/review-gate/risk-paths.yml, where codex-gate.mjs reads it. A read that
//     fails exits 1 with nothing printed or written.
//   node review-gate-lane.mjs claim --summary-file <path>
//     What Claude's final message says, as one line: `reviewed <count>`, `skipped docs_only`
//     or `error` (any other message, or none).
//   node review-gate-lane.mjs result --out <path> --lane claude|codex --repo <owner/repo>
//     --pr <n> --head-sha <sha> --run-id <n> --run-attempt <n> --outcome reviewed|skipped|error
//     [--base-ref <branch>] [--skip-reason <reason>] [--claimed-count <n>] [--transcript-file <path>]
//     [--verdict-file <path>] [--model <name> | --model-file <path>]
//     Writes one LaneResult, the file review-gate.mjs reads from the lane's artifact
//     (`review-gate-lane-<lane>`): {schema: 1, lane, repo, pr, head_sha, run_id, run_attempt,
//     outcome, skip_reason, model}, with Claude's claimed_count on a Claude review and the
//     whole verdict as verdict_text on a Codex review; pr, run_id, run_attempt and
//     claimed_count are JSON integers. With --base-ref, it has base_ref too, the branch the
//     review was made against: the gate carries no review without it to a later head. With
//     --transcript-file, a Claude review also has wrote_blocking: whether an inline comment it
//     tried to post, landed or not, holds a finding that blocks. It refuses anything the gate
//     would not read as this lane's: a missing or malformed id, an unknown outcome, a skip the
//     lane may not report, a field of the other lane or of another outcome, a Codex verdict the
//     gate reads as none (review-gate-core.mjs's hasVerdictTrailer, the gate's own reader).
//
// Exit 2 on a bad command line or a refused result, before any call and with nothing written.

import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

import { parseDocument } from './classifier-deps.mjs';
import { blocks, claudePrio, hasVerdictTrailer, rulesKind, wholeFile } from './review-gate-core.mjs';

const RULES_PATH = '.github/risk-paths.yml';
const OUTCOMES = ['reviewed', 'skipped', 'error'];
// As review-gate-core.mjs allows them (rule 8).
const SKIP_REASONS = { claude: ['docs_only', 'bot_pr'], codex: ['cost_gate_small', 'cost_gate_docs_tests'] };
const REPO = /^[\w.-]+\/[\w.-]+$/;
const SHA = /^[0-9a-f]{40}$/;
const ID = /^[1-9][0-9]*$/;
const COUNT = /^(?:0|[1-9][0-9]*)$/;
// A model name is shown in the gate's summary: plain text only, else left empty.
const MODEL_NAME = /^[A-Za-z0-9][\w.:/@+-]{0,199}$/;
// The tool Claude posts each finding with (claude-review.yml), as its transcript names it.
const INLINE_TOOL = 'mcp__github_inline_comment__create_inline_comment';
// The lost-findings guard's claim (claude-review.yml), as the opening of the summary.
const CLAIM = /^flagged +([0-9]+) +(?:issues?|bugs?|findings?|problems?)/i;
// The same with what kind of issue it is before the noun ("Flagged 2 low-severity issues"), or
// with "comments". Only words like those real reviews use there: any word at all would take "1
// critical and two minor issues" for one. Never a count of zero, which says nothing of the rest,
// nor "high-severity" there: a comment tagged as minor would let the finding it speaks of through.
const KIND_CLAIM =
  /^flagged +([1-9][0-9]*)(?: +(?:inline|minor|(?:low|medium|moderate)-(?:severity|impact)|(?:low|medium|moderate|high)-confidence))* +(?:issues?|bugs?|findings?|problems?|comments?)\b/i;
// A second count after the claim ("Flagged 1 issue and 2 high-severity issues"), so its first
// number may not be how many there are: a number after "and", "plus", a comma, a semicolon or
// a bracket, or "a" after "and" or "plus", then up to two words and a word for a finding. A
// breakdown of the same issues ("3 issues: 1 medium-severity and 2 low-severity issues") looks
// the same and matches too: that costs a re-run, a wrong pass a review.
const FINDING = 'issues?|bugs?|findings?|problems?|comments?|ones?';
const COUNTS_MORE = new RegExp(
  `\\b(?:and|plus) +an? +(?:[\\w-]+ +){0,2}(?:${FINDING})\\b|` +
    '(?:\\b(?:and|plus) +|[,;(] *)(?:[0-9]+|one|two|three|four|five|another) +' +
    `(?:[\\w-]+ +){0,2}(?:${FINDING}|more|others?)\\b`,
  'i'
);

const COMMANDS = {
  config: { flags: ['repo', 'base', 'default'], required: ['repo', 'base'] },
  claim: { flags: ['summary-file'], required: ['summary-file'] },
  result: {
    flags: [
      'out',
      'lane',
      'repo',
      'pr',
      'head-sha',
      'base-ref',
      'run-id',
      'run-attempt',
      'outcome',
      'skip-reason',
      'claimed-count',
      'transcript-file',
      'verdict-file',
      'model',
      'model-file',
    ],
    required: ['out', 'lane', 'repo', 'pr', 'head-sha', 'run-id', 'run-attempt', 'outcome'],
  },
};
const USAGE =
  'usage: review-gate-lane.mjs config --repo <owner/repo> --base <branch> [--default <branch>]\n' +
  '       review-gate-lane.mjs claim --summary-file <path>\n' +
  '       review-gate-lane.mjs result --out <path> --lane claude|codex --repo <owner/repo> --pr <n> ' +
  '--head-sha <sha> --run-id <n> --run-attempt <n> --outcome reviewed|skipped|error [--base-ref <branch>] [--skip-reason <reason>] ' +
  '[--claimed-count <n>] [--transcript-file <path>] [--verdict-file <path>] [--model <name> | --model-file <path>]';

class Usage extends Error {}

export function main(argv, deps = {}) {
  const stdout = deps.stdout ?? ((text) => process.stdout.write(text));
  const stderr = deps.stderr ?? ((text) => process.stderr.write(text));
  const env = deps.env ?? process.env;
  let command, flags, result;
  try {
    ({ command, flags } = parseArgs(argv));
    if (command === 'config' && !env.RUNNER_TEMP) throw new Usage('RUNNER_TEMP is not set');
    if (command === 'result') result = laneResult(flags);
  } catch (e) {
    if (!(e instanceof Usage)) throw e;
    stderr(`review-gate-lane.mjs: ${e.message}\n${USAGE}\n`);
    return 2;
  }
  try {
    if (command === 'config') {
      const gh = deps.gh ?? makeGh();
      const rules = rulesFor(gh, flags.repo, flags.base, flags.default || '');
      const mode = rules.kind === 'off' ? '' : (rules.mode ?? 'enforce');
      if (mode) {
        const file = join(env.RUNNER_TEMP, 'review-gate', 'risk-paths.yml');
        mkdirSync(dirname(file), { recursive: true });
        writeFileSync(file, rules.raw);
      }
      stderr(`review-gate-lane.mjs: ${RULES_PATH}: ${rules.kind}${rules.ref ? ` (on ${rules.ref})` : ''}\n`);
      stdout(`mode=${mode}\n`);
    } else if (command === 'claim') {
      let text = '';
      try {
        text = readFileSync(flags['summary-file'], 'utf8');
      } catch {
        // No summary reads as no claim: an error.
      }
      const claim = claudeClaim(text);
      stdout(
        `${claim.outcome === 'error' ? 'error' : `${claim.outcome} ${claim.claimed_count ?? claim.skip_reason}`}\n`
      );
    } else {
      mkdirSync(dirname(flags.out), { recursive: true });
      writeFileSync(flags.out, `${JSON.stringify(result, null, 2)}\n`);
    }
    return 0;
  } catch (e) {
    stderr(`review-gate-lane.mjs: could not ${command === 'config' ? `read ${RULES_PATH}` : command}: ${e.message}\n`);
    return 1;
  }
}

function parseArgs(argv) {
  const [command, ...rest] = argv;
  const spec = Object.hasOwn(COMMANDS, command ?? '') ? COMMANDS[command] : null;
  if (!spec) throw new Usage(`unknown command ${JSON.stringify(command ?? '')}`);
  const flags = {};
  for (let i = 0; i < rest.length; i += 2) {
    const name = rest[i]?.startsWith('--') ? rest[i].slice(2) : '';
    if (!spec.flags.includes(name) || Object.hasOwn(flags, name) || rest[i + 1] === undefined) {
      throw new Usage(`bad argument ${JSON.stringify(rest[i])}`);
    }
    flags[name] = rest[i + 1];
  }
  for (const name of spec.required) if (!flags[name]) throw new Usage(`--${name} is required`);
  if (Object.hasOwn(flags, 'repo') && !REPO.test(flags.repo)) throw new Usage('--repo must be owner/repo');
  return { command, flags };
}

// --- config ----------------------------------------------------------------------------------

// The real `gh`, as review-gate.mjs runs it: three tries, 5 s then 10 s apart. A 404 or 422 is
// GitHub's answer, not a failure, so it isn't retried; the error carries its HTTP status.
// A copy of review-gate.mjs's, without its request bodies: core, where the rules reader is
// shared, holds no I/O, and importing review-gate.mjs would add it to every lane run's fetch.
export function makeGh({ run = execFileSync, sleep = sleepMs } = {}) {
  return (args) => {
    for (let attempt = 1; ; attempt += 1) {
      try {
        return run('gh', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 1 << 30 });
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
  };
}

function sleepMs(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

// The base branch's .github/risk-paths.yml; absent there, the default branch's (review-gate.mjs,
// rulesFor).
function rulesFor(gh, repo, base, defaultBranch) {
  let rules = readRules(gh, repo, base);
  if (rules === null) {
    // A repository answer without its default branch is a failed read, as the gate reads it.
    const branch = defaultBranch || JSON.parse(gh(['api', `repos/${repo}`]))?.default_branch;
    if (typeof branch !== 'string' || branch === '') throw new Error(`repos/${repo} came back without a default branch`);
    if (branch !== base) rules = readRules(gh, repo, branch);
  }
  return rules ?? { kind: 'off' };
}

function readRules(gh, repo, ref) {
  let file;
  try {
    file = JSON.parse(gh(['api', '-X', 'GET', `repos/${repo}/contents/${RULES_PATH}`, '-f', `ref=${ref}`]));
  } catch (e) {
    if (e.status === 404) return null;
    throw e;
  }
  // Only a whole answer, as the gate takes one (review-gate-core.mjs, wholeFile): a mode read
  // from part of the file could differ from the gate's.
  const raw = wholeFile(file);
  if (raw === null) throw new Error(`${RULES_PATH} on ${ref} came back without its whole content`);
  // What the file means to the gate: review-gate.mjs's readRules reads it with the same function.
  return { ...rulesKind(raw.toString('utf8'), parseDocument), ref, raw };
}

// --- claim -----------------------------------------------------------------------------------

// Claude's final message, which claude-review.yml's prompt asks to be one of "Flagged N issues
// inline — see comments.", "No issues found. ..." or "Skipped: ...". The first line that isn't
// blank, past any markdown it opens with, decides, whichever of the three it opens with: a
// "flagged N <issues>" there is a claim of N (without the lost-findings guard's need for the
// word "inline": a claim the gate counts must be found), unless what follows it may count more
// (COUNTS_MORE), and one anywhere else claims nothing. Anything else is an error, never a guess.
export function claudeClaim(text) {
  const summary = String(text ?? '').replace(/\r\n?/g, '\n');
  const first = summary.split('\n').find((line) => line.trim() !== '') ?? '';
  const opening = first.replace(/^[\s>*_#"'`]+/, '');
  const claim = opening.match(CLAIM) ?? opening.match(KIND_CLAIM);
  if (claim) {
    const count = Number(claim[1]);
    const whole = Number.isSafeInteger(count) && !COUNTS_MORE.test(opening.slice(claim[0].length));
    return whole ? { outcome: 'reviewed', claimed_count: count } : { outcome: 'error' };
  }
  if (/^no issues found\b/i.test(opening)) return { outcome: 'reviewed', claimed_count: 0 };
  if (/^skipped:/i.test(opening)) return { outcome: 'skipped', skip_reason: 'docs_only' };
  return { outcome: 'error' };
}

// --- result ----------------------------------------------------------------------------------

function laneResult(f) {
  const lane = f.lane;
  if (!Object.hasOwn(SKIP_REASONS, lane)) throw new Usage('--lane must be claude or codex');
  const result = {
    schema: 1,
    lane,
    repo: f.repo,
    pr: id(f.pr, 'pr'),
    head_sha: f['head-sha'],
    run_id: id(f['run-id'], 'run-id'),
    run_attempt: id(f['run-attempt'], 'run-attempt'),
    outcome: f.outcome,
    skip_reason: null,
    model: '',
  };
  if (Object.hasOwn(f, 'base-ref')) result.base_ref = f['base-ref'];
  if (!SHA.test(result.head_sha)) throw new Usage('--head-sha must be a full commit sha');
  if (!OUTCOMES.includes(f.outcome)) throw new Usage(`--outcome must be ${OUTCOMES.join(', ')}`);
  const has = (name) => Object.hasOwn(f, name);
  if (has('model') && has('model-file')) throw new Usage('--model and --model-file exclude each other');
  // The one field each outcome carries: a skip's reason, a review's count (Claude) or verdict (Codex).
  const field = { skipped: 'skip-reason', reviewed: lane === 'claude' ? 'claimed-count' : 'verdict-file' }[f.outcome];
  for (const name of ['skip-reason', 'claimed-count', 'verdict-file']) {
    if (has(name) && name !== field) throw new Usage(`--${name} does not go with a ${lane} ${f.outcome} result`);
  }
  if (field && !has(field)) throw new Usage(`a ${lane} ${f.outcome} result needs --${field}`);
  if (has('transcript-file') && field !== 'claimed-count') {
    throw new Usage(`--transcript-file does not go with a ${lane} ${f.outcome} result`);
  }
  if (f.outcome === 'skipped') {
    if (!SKIP_REASONS[lane].includes(f['skip-reason'])) {
      throw new Usage(`--skip-reason for ${lane} must be ${SKIP_REASONS[lane].join(' or ')}`);
    }
    result.skip_reason = f['skip-reason'];
  } else if (field === 'claimed-count') {
    const count = Number(f['claimed-count']);
    if (!COUNT.test(f['claimed-count']) || !Number.isSafeInteger(count))
      throw new Usage('--claimed-count must be a count');
    result.claimed_count = count;
    if (has('transcript-file')) result.wrote_blocking = wroteBlocking(f['transcript-file']);
  } else if (field === 'verdict-file') {
    let text;
    try {
      text = readFileSync(f['verdict-file'], 'utf8');
    } catch (e) {
      throw new Usage(`--verdict-file could not be read: ${e.message}`);
    }
    if (text.trim() === '') throw new Usage('--verdict-file is blank: a review leaves a verdict');
    if (!hasVerdictTrailer(text)) {
      throw new Usage(
        '--verdict-file holds no verdict the review gate reads: its last line that is not blank must be the ' +
          'VERDICT trailer, with no notice of a review that never ran in place of one'
      );
    }
    result.verdict_text = text;
  }
  let model = f.model ?? '';
  if (has('model-file')) {
    try {
      model = readFileSync(f['model-file'], 'utf8');
    } catch {
      model = ''; // a model the hand-over withheld: unknown, as the comment shows it
    }
  }
  model = model.trim();
  result.model = MODEL_NAME.test(model) ? model : '';
  return result;
}

// Whether a Claude review's transcript holds an inline comment that blocks, by the severity the
// gate would read in it, whatever became of it: posted, failed, or denied. The gate holds the
// pull request when one is and it found none (rule 7).
function wroteBlocking(path) {
  let entries;
  try {
    entries = JSON.parse(readFileSync(path, 'utf8'));
  } catch (e) {
    throw new Usage(`--transcript-file could not be read: ${e.message}`);
  }
  if (!Array.isArray(entries)) throw new Usage('--transcript-file holds no transcript');
  const list = (value) => (Array.isArray(value) ? value : []);
  const bodies = entries.flatMap((entry) => [
    ...list(entry?.message?.content)
      .filter((part) => part?.type === 'tool_use' && part.name === INLINE_TOOL)
      .map((part) => part.input?.body),
    ...list(entry?.permission_denials)
      .filter((denial) => denial?.tool_name === INLINE_TOOL)
      .map((denial) => denial.tool_input?.body),
  ]);
  return bodies.some((body) => typeof body === 'string' && body.trim() !== '' && blocks('claude', claudePrio(body), body));
}

function id(value, name) {
  const n = Number(value);
  if (!ID.test(value) || !Number.isSafeInteger(n)) throw new Usage(`--${name} must be a positive integer`);
  return n;
}

let invoked = false;
try {
  invoked = !!process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
} catch {
  invoked = false;
}
if (invoked) process.exitCode = main(process.argv.slice(2));
