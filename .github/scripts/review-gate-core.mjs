// The review gate's decisions, as pure functions: no I/O, no clock, no globals.
//
// review-gate.mjs reads GitHub, builds a GateInput and calls decide(); the result's
// conclusion and title become the `review-gate` check run (`review-gate (shadow)` in
// shadow mode), its summary the check's summary, and writeLedger(result.ledger) the
// check's text. The ledger is the gate's record of every finding the review lanes have
// posted on a PR, kept in its own check-run output; review-gate.mjs reads it back with
// readLedger, merges ledgers from earlier heads with mergeLedgers, and stamps
// `updated_at` before writing (decide leaves it as given).
//
// What blocks: Codex [P0]-[P2] items, Codex `regression:` findings, a Codex
// `VERDICT: REGRESSION` with nothing else blocking, and every Claude finding. [P3] never
// blocks; the summary lists it. An earlier blocking finding is re-checked once per new
// head (never at the head that raised it) and closes only when both re-check runs say
// `fixed` or `obsolete`.
//
// Fail closed: a lane result, re-check result or ledger the gate can't read yields
// pending or failure, never success.
//
// rulesKind is what a .github/risk-paths.yml means to the gate, for every reader of it:
// review-gate.mjs, the lanes' review-gate-lane.mjs and codex-gate.mjs. It and wholeFile
// alone touch globals: rulesKind holds back the process warning yaml gives while it converts
// the file, and puts process.emitWarning back before it returns; wholeFile decodes with
// Node's Buffer.

export const LEDGER_MARKER = '<!-- review-gate-ledger v1 -->';
// classify.mjs's classes.
export const CLASSES = ['blocked', 'sensitive', 'standard', 'safe_test', 'safe_deps', 'safe_config', 'trivial'];

const TEXT_LIMIT = 1500;
const EVIDENCE_LIMIT = 500;
const RECHECK_CAP = 5;
const SUMMARY_ROWS = 50;

const LANES = ['claude', 'codex'];
const LANE_NAME = { claude: 'Claude', codex: 'Codex' };
// The skips each lane may report; any other skip is a lane error.
const SKIP_REASONS = { claude: ['docs_only', 'bot_pr'], codex: ['cost_gate_small', 'cost_gate_docs_tests'] };
// The conclusions of a lane run that failed; any other but success is named in rule 6's title.
const RUN_FAILED = ['failure', 'timed_out', 'cancelled', 'startup_failure'];

// A Codex item as the dotclaude merge guard reads one (hooks/guard_merge_findings.py,
// _CODEX_ITEM), widened to [P0]-[P3]: a `-`, `*` or `+` bullet holding `[Pn]`, with its
// text on the same line, on a line indented under the bullet (past blank lines), or on
// the very next line unindented, unless that line starts another item or a heading.
const CODEX_ITEM =
  /^([ \t]*)[-*+][ \t]*\[P([0-3])\](?:[ \t]*(\S.*)|[ \t]*\n(?:[ \t]*\n)*\1[ \t]+(\S.*)|[ \t]*\n[ \t]*(?![-*+](?:[ \t]|$)|\d+[.)](?:[ \t]|$)|#{1,6}(?:[ \t]|$))(\S.*))?$/gm;
// An item that says only that there is nothing (`- [P1] None found`) is an empty
// bucket, also as the guard reads it (_EMPTY_BUCKET). The whole item must say so:
// `- [P1] Nothing checks the exit status` is a finding.
const EMPTY_BUCKET =
  /^(?:none|nothing|n\/a|not applicable|no (?:findings|issues)|(?:0|zero) (?:findings?|issues?))(?: (?:found|identified|noted|reported|flagged|remain|to report|to flag))?[.!]?$/i;
// Codex's review format ends an item's title with its place: `<title> — <path>:<lines>`.
const LOCATION = /^(.*\S)\s+[—–-]\s+`?([^\s`]+:\d+(?:-\d+)?)`?$/;
// An item's explanation (`detail`), as Codex prints a finding (codex-rs review_format.rs):
// the bullet `- <title> — <place>`, then each line of the finding's body two blanks in. The
// lines after the item's text that sit indented under its bullet, and the blank lines among
// them, are its explanation. It ends at the first line that is neither blank nor indented
// under the bullet: the summary after the last item, a second copy of the review, a log
// line, the lane's footer. However indented, it ends before a line that starts
// another item, a heading, a `regression:` line or the `VERDICT:` trailer, the closing parts
// the lane's prompt asks for (codex-review.yml), except inside a fenced code block: there
// only the indentation ends it, so quoted code keeps its `# ` comments, and a fence left open
// still ends with the item. A fence opens on a line that starts with three or more backticks
// or tildes, and closes on a line of the same character, at least as many and nothing else,
// as in CommonMark. Common indentation removed, joined with LF, cut to DETAIL_LIMIT; '' when
// there is none.
const ITEM_START = /^[ \t]*[-*+][ \t]*\[P[0-3]\]/;
const HEADING = /^[ \t]*#{1,6}(?:[ \t]|$)/;
const FENCE = /^(`{3,}|~{3,})/;
// The trailer as codex-verdict.mjs reads one: the line with its `*`, `_` and `` ` `` blanked, trimmed.
const TRAILER = /^verdict:\s*(?:clean|regression)\s*\.?$/i;
// More of codex-verdict.mjs's words, matched as it matches them (hasVerdictTrailer): its
// sentinel for an answer the lane could not extract, Codex's two texts in place of a review,
// and the start of a `regression:` description that says there is none.
const NO_VERDICT_SENTINEL = /codex produced no parseable verdict/;
const NO_REVIEW_NOTICES = new Set([
  'review was interrupted. please re-run /review and wait for it to complete.',
  'reviewer failed to output a response.',
]);
const SCRIPT_SAYS_NONE = /^(none|nothing|n\/a|na|no)\b/;
// An explanation's length in characters (code points), its cut mark included. The re-check
// (review-gate-recheck.mjs) refuses a due file holding a longer one.
export const DETAIL_LIMIT = 2000;

// The regression rule, one rule with the dotclaude merge guard, which reads findings
// through dotclaude's detector (bb-unaddressed-findings.sh); both repos pin the same
// corpus. Per line: strip the leading block markers as the detector's _BLOCK_PREFIX
// does, then split on `;`. In each part: trim the leading whitespace, strip the block
// markers again (a `;` part may open with a bullet), and rewrite the marker as the
// detector's _MARKER_CANON does. A part that then starts with `regression:` is a finding
// unless its description says there is none (saysNone).
//
// Block markers, in any combination, each with or without blanks after it: `>`, `|`,
// `#`, `•`, `–`, `—`, `-`, `*`, `+`, a `[ ]`/`[x]`/`[X]` checkbox, `N.`/`N)`.
const BLOCK_PREFIX = /^[ \t]*(?:(?:[>|#•–—]|[-*+]|\[[ xX]\]|[0-9]{1,9}[.)])[ \t]*)*/;
// The marker: wrapping before the word (`*` `_` `` ` `` `"` `'` `(` `[` `<` and the four
// smart quotes), emphasis before its colon, and blanks and wrapping after it. It takes
// every blank and wrapper after the colon, so the description it leaves opens with
// neither: the rule's strip of the description's leading wrappers has nothing left to do.
const MARKER_CANON = /^[*_`"'(\[<“”‘’]*regression[*_`]*:(?:[ \t]|[*_`"'(\[<“”‘’])*/i;
// A description that says there is none opens with one of these phrases, or its first
// token is a none-word (saysNone). Every phrase holds a blank, so no path opens with one:
// a bare `none` or `nothing` is the token test's.
const PARTICIPLES = ['found', 'identified', 'detected', 'noted', 'observed', 'introduced'];
const NONE_PHRASES = [
  ...['none', 'nothing'].flatMap((word) => PARTICIPLES.map((p) => `${word} ${p}`)),
  ...['no regression', 'no regressions', 'no new regression', 'no new regressions'].flatMap((stem) => [
    stem,
    ...PARTICIPLES.map((p) => `${stem} ${p}`),
  ]),
  'nothing new',
  'nothing to report',
  'not applicable',
];
const NONE_WORDS = new Set(['none', 'nothing', 'n/a', 'na', 'no']);
// The characters trimmed off the end of the first token before it is compared.
const TOKEN_CLOSING = new Set('`*_"\'.,:;!)]>”’');
const STARTS_WORD = /^[\p{L}\p{N}]/u;
const VERDICT_REGRESSION = /verdict:\s*regression/i;
// A place as a finding names it: `<path>:<line>` or `<path>:<first>-<last>`.
const PLACE = /^[^\s`]+:\d+(?:-\d+)?$/;

// Codex's output read into items ([P0]-[P3]), regression findings and the verdict.
// `verdict_regression` is true when `VERDICT: REGRESSION` appears, its backticks, asterisks
// and underscores read as blanks as the trailer check reads them, and no [P0]-[P2] item or
// regression finding does; `verdict_line` is the line holding the verdict, as written (''
// when there is none). The lane prints its review twice over, so a repeated item or
// regression finding counts once. An item is named by its text line (`raw`); its
// explanation (`detail`) rides along and never changes which item it is.
export function parseCodexItems(text) {
  const body = String(text ?? '').replace(/\r\n?/g, '\n');
  const items = [];
  const seenItems = new Set();
  for (const m of body.matchAll(CODEX_ITEM)) {
    const raw = (m[3] || m[4] || m[5] || '').trim();
    const words = raw.split(/\s+/).join(' ');
    if (!raw || EMPTY_BUCKET.test(words) || seenItems.has(`${m[2]} ${words}`)) continue;
    seenItems.add(`${m[2]} ${words}`);
    const at = raw.match(LOCATION);
    items.push({ prio: Number(m[2]), title: at ? at[1] : raw, where: at ? at[2] : '', raw, detail: itemDetail(body, m) });
  }
  const regression = [];
  const seenLines = new Set();
  for (const line of body.split('\n')) {
    for (const part of markedParts(line)) {
      if (saysNone(part.slice('regression:'.length))) continue;
      const words = part.split(/\s+/).join(' ');
      if (seenLines.has(words)) continue;
      seenLines.add(words);
      regression.push(part);
    }
  }
  // one blank for each mark, so the match's place is the same in the body
  const verdict = body.replace(/[`*_]/g, ' ').match(VERDICT_REGRESSION);
  const blocks = items.some((item) => item.prio <= 2) || regression.length > 0;
  return {
    items,
    regression,
    verdict_regression: verdict !== null && !blocks,
    verdict_line: verdict ? lineAround(body, verdict.index, verdict[0].length) : '',
  };
}

// The explanation of the item `m` matched in `body` (see ITEM_START above). It takes the lines
// after the match one at a time, so a review of many items is read through once.
function itemDetail(body, m) {
  const lines = [];
  // the open fence's marker, null outside one
  let fence = null;
  for (let end = m.index + m[0].length; end < body.length; ) {
    const next = body.indexOf('\n', end + 1);
    const line = body.slice(end + 1, next < 0 ? body.length : next);
    end = next < 0 ? body.length : next;
    if (line.trim() === '') {
      lines.push('');
      continue;
    }
    const under = line.startsWith(m[1]) && /^[ \t]/.test(line.slice(m[1].length));
    if (!under) break;
    const marker = line.trim().match(FENCE)?.[1] ?? null;
    if (fence !== null) {
      if (marker && marker[0] === fence[0] && marker.length >= fence.length && line.trim() === marker) fence = null;
    } else {
      const trailer = TRAILER.test(line.replace(/[`*_]/g, ' ').trim());
      if (ITEM_START.test(line) || HEADING.test(line) || markedParts(line).length > 0 || trailer) break;
      fence = marker;
    }
    lines.push(line);
  }
  const first = lines.findIndex((line) => line !== '');
  if (first < 0) return '';
  const kept = lines.slice(first, lines.findLastIndex((line) => line !== '') + 1);
  const indent = kept
    .filter((line) => line !== '')
    .map((line) => line.match(/^[ \t]*/)[0])
    .reduce((a, b) => {
      let i = 0;
      while (i < a.length && a[i] === b[i]) i += 1;
      return a.slice(0, i);
    });
  return cutDetail(kept.map((line) => line.slice(indent.length)).join('\n'), DETAIL_LIMIT);
}

// At most `limit` characters (code points), ending in `…` when cut, the mark counted in the
// limit; a code point is never split.
export function cutDetail(text, limit) {
  const chars = [...text];
  if (chars.length <= limit) return text;
  return limit < 1 ? '' : `${chars.slice(0, limit - 1).join('')}…`;
}

// The parts of a line that open with the regression marker as the regression rule reads
// them (see BLOCK_PREFIX above), one that says there is none among them.
function markedParts(line) {
  return line
    .replace(BLOCK_PREFIX, '')
    .split(';')
    .map((piece) => piece.trimStart().replace(BLOCK_PREFIX, '').replace(MARKER_CANON, 'regression: ').trimEnd())
    .filter((part) => part.startsWith('regression:'));
}

// A regression finding's description says there is none: it is empty; or, lowercased
// with its runs of whitespace made one blank, it opens with a none-phrase followed by
// nothing or by something that is no letter or digit (`no regressions.`, `nothing new
// — docs only`); or its first token, its closing characters trimmed, is a none-word, and
// the trim took something (`**none**`), nothing follows it, or what follows opens with no
// letter or digit (`none, the change is additive`). So `none of the callers handle a
// timeout`, `no regression tests exercise src/a.py:3` and the paths `none_handler.py:12`
// and `no_helpers/util.py:7` are findings.
function saysNone(description) {
  const words = description.toLowerCase().split(/\s+/).filter(Boolean);
  if (words.length === 0) return true;
  const low = words.join(' ');
  const endsClean = (phrase) => !STARTS_WORD.test(low.slice(phrase.length).trimStart());
  if (NONE_PHRASES.some((phrase) => low.startsWith(phrase) && endsClean(phrase))) return true;
  const token = trimClosing(words[0]);
  return NONE_WORDS.has(token) && (token.length < words[0].length || words.length === 1 || !STARTS_WORD.test(words[1]));
}

// `token` without its closing characters, trimmed from the end in one pass.
function trimClosing(token) {
  let end = token.length;
  while (end > 0 && TOKEN_CLOSING.has(token[end - 1])) end -= 1;
  return token.slice(0, end);
}

// The place a regression finding opens with (`regression: src/app.py:12 - ...`), else ''.
function regressionWhere(line) {
  const place = trimClosing(line.slice('regression:'.length).trimStart().match(/^\S*/)[0]);
  return PLACE.test(place) ? place : '';
}

function lineAround(body, start, length) {
  const end = body.indexOf('\n', start + length);
  return body.slice(body.lastIndexOf('\n', start) + 1, end < 0 ? body.length : end).trim();
}

// How many blocking findings a parsed Codex output holds.
export function codexBlocking(parsed) {
  const items = parsed.items.filter((item) => item.prio <= 2).length;
  return items + parsed.regression.length + (parsed.verdict_regression ? 1 : 0);
}

// One open finding per item (id `<prefix>:<index>`; [P3] non-blocking), then one per
// regression finding (`<prefix>:r<index>`, its place the path it opens with), then one
// for a lone VERDICT: REGRESSION (`<prefix>:v`). The prefix is
// `codex:<run id>.<run attempt>` or `codex:c<comment id>`.
// `review` is the text `parsed` was read from (the comment's body, or the lane's
// verdict_text): a lone verdict's finding is its verdict line, then the review, so the
// summary still shows the verdict and the re-check gets the review's reasoning. An item's
// finding is its text line, as before, with the item's explanation beside it as `detail`
// for the re-check; a regression or verdict finding has none.
export function codexFindings(parsed, prefix, firstHead, review = '') {
  const make = (id, prio, where, text, detail) =>
    newFinding({ id, lane: 'codex', prio, where, text, detail, first_head: firstHead });
  const findings = parsed.items.map((item, i) => make(`${prefix}:${i}`, item.prio, item.where, item.raw, item.detail));
  parsed.regression.forEach((line, i) => findings.push(make(`${prefix}:r${i}`, null, regressionWhere(line), line)));
  if (parsed.verdict_regression) {
    const verdictLine = parsed.verdict_line || 'VERDICT: REGRESSION';
    const reasoning = String(review ?? '').replace(/\r\n?/g, '\n').trim();
    findings.push(make(`${prefix}:v`, null, '', reasoning ? `${verdictLine}\n\n${reasoning}` : verdictLine));
  }
  return findings;
}

// A new open finding. Every Claude finding blocks; a Codex one blocks unless it is [P3].
function newFinding({ id, lane, prio, where, text, detail, first_head }) {
  return {
    id,
    lane,
    prio: prio ?? null,
    blocking: lane === 'claude' || prio == null || prio <= 2,
    where: where ?? '',
    text: typeof text === 'string' ? clip(text, TEXT_LIMIT) : (text ?? ''),
    detail: detail ?? '',
    first_head: first_head ?? null,
    state: 'open',
    rechecks: 0,
    last_rechecked_head: null,
    split: false,
    disputed: false,
    closed_head: null,
    evidence: null,
  };
}

// At most `limit` characters as JavaScript counts them (`length`, UTF-16 units), ending
// in `…` when cut; a surrogate pair is never split.
function clip(text, limit) {
  if (text.length <= limit) return text;
  let end = limit - 1;
  const last = text.charCodeAt(end - 1);
  if (last >= 0xd800 && last <= 0xdbff) end -= 1;
  return `${text.slice(0, end)}…`;
}

export function writeLedger(l) {
  return `${LEDGER_MARKER}\n\`\`\`json\n${JSON.stringify(l)}\n\`\`\`\n`;
}

// The ledger in a check run's text: null without the marker. A marker followed by
// anything but a ledger throws, since a ledger read as empty would forget findings. A
// finding written before findings kept a detail reads with an empty one.
export function readLedger(text) {
  const body = String(text ?? '');
  const at = body.indexOf(LEDGER_MARKER);
  if (at < 0) return null;
  const block = body.slice(at + LEDGER_MARKER.length).match(/^\s*```json\r?\n([\s\S]*?)\r?\n```/);
  if (!block) throw new Error('readLedger: the ledger marker is not followed by a json block');
  let ledger;
  try {
    ledger = JSON.parse(block[1]);
  } catch (e) {
    throw new Error(`readLedger: the ledger's JSON does not parse (${e.message})`);
  }
  const problem = ledgerProblem(ledger);
  if (problem) throw new Error(`readLedger: ${problem}`);
  for (const f of ledger.findings) f.detail ??= '';
  return ledger;
}

function ledgerProblem(l) {
  if (!l || typeof l !== 'object' || Array.isArray(l)) return 'the ledger is not an object';
  if (l.v !== 1) return `unknown ledger version ${JSON.stringify(l.v)}`;
  if (!Number.isInteger(l.pr)) return 'pr is not a number';
  if (typeof l.updated_at !== 'string') return 'updated_at is not a string';
  if (!Array.isArray(l.findings)) return 'findings is not a list';
  return findingsProblem(l.findings);
}

// The first finding a ledger can't hold (a bad field, or an id seen twice), or null.
function findingsProblem(findings) {
  const ids = new Set();
  for (const f of findings) {
    const field = badField(f);
    if (field) return `finding ${JSON.stringify(f?.id)} has a bad ${field}`;
    if (ids.has(f.id)) return `finding ${JSON.stringify(f.id)} appears twice`;
    ids.add(f.id);
  }
  return null;
}

function badField(f) {
  if (!f || typeof f !== 'object' || Array.isArray(f)) return 'shape';
  if (typeof f.id !== 'string' || f.id === '') return 'id';
  if (!LANES.includes(f.lane)) return 'lane';
  if (![0, 1, 2, 3, null].includes(f.prio)) return 'prio';
  if (!['open', 'closed', 'capped'].includes(f.state)) return 'state';
  if (!Number.isInteger(f.rechecks) || f.rechecks < 0) return 'rechecks';
  for (const key of ['blocking', 'split', 'disputed']) if (typeof f[key] !== 'boolean') return key;
  for (const key of ['where', 'text']) if (typeof f[key] !== 'string') return key;
  // absent in a ledger written before findings kept one; else what the re-check reads
  if (f.detail !== undefined && (typeof f.detail !== 'string' || [...f.detail].length > DETAIL_LIMIT)) return 'detail';
  // set only by the ledger on an explanation it cut to fit its check run (review-gate.mjs)
  if (f.cut !== undefined && f.cut !== true) return 'cut';
  for (const key of ['first_head', 'last_rechecked_head', 'closed_head', 'evidence']) {
    if (f[key] !== null && typeof f[key] !== 'string') return key;
  }
  return null;
}

// The union of one PR's ledgers by finding id. An id in several takes its entry from
// the ledger with the latest `updated_at`; no id is ever dropped. Callers pass only
// the ledgers of one PR (a commit can head two PRs).
export function mergeLedgers(ls) {
  if (ls.length === 0) throw new Error('mergeLedgers: no ledgers to merge');
  if (ls.some((l) => l.pr !== ls[0].pr)) throw new Error('mergeLedgers: the ledgers are of different PRs');
  const time = (l) => {
    const t = Date.parse(l.updated_at);
    return Number.isNaN(t) ? -Infinity : t;
  };
  // Oldest first, so a later entry replaces an earlier one and keeps its place.
  const byAge = ls
    .map((l, order) => ({ l, order, t: time(l) }))
    .sort((a, b) => (a.t === b.t ? a.order - b.order : a.t < b.t ? -1 : 1))
    .map(({ l }) => l);
  const findings = [];
  const at = new Map();
  for (const l of byAge) {
    for (const f of l.findings) {
      if (at.has(f.id)) {
        findings[at.get(f.id)] = { ...f };
      } else {
        at.set(f.id, findings.length);
        findings.push({ ...f });
      }
    }
  }
  const latest = byAge[byAge.length - 1];
  return { v: 1, pr: latest.pr, updated_at: latest.updated_at, findings };
}

// Due for a re-check at `head`: open, blocking, raised at another head (an unknown
// head counts as earlier) and not yet re-checked at this one.
export function isDue(f, head) {
  return f.state === 'open' && f.blocking === true && f.first_head !== head && f.last_rechecked_head !== head;
}

// One re-check (two independent runs) of a finding at `head`. A finding not due there
// comes back unchanged, so the same result applied twice counts once. Both runs `fixed`
// or `obsolete` close it; anything else, or a missing run, leaves it open, split when
// exactly one run closed it and disputed when either disputed it. Left open by its
// fifth re-check, it is capped and never re-checked again.
export function applyRecheck(f, runs, head) {
  if (!isDue(f, head)) return f;
  const pair = [runs?.[0], runs?.[1]];
  const closing = pair.filter((r) => r?.status === 'fixed' || r?.status === 'obsolete').length;
  const rechecks = f.rechecks + 1;
  if (closing === 2) {
    const quotes = [...new Set(pair.map((r) => r.evidence).filter((e) => typeof e === 'string' && e.trim() !== ''))];
    return {
      ...f,
      state: 'closed',
      rechecks,
      last_rechecked_head: head,
      split: false,
      disputed: false,
      closed_head: head,
      evidence: quotes.length > 0 ? clip(quotes.join(' | '), EVIDENCE_LIMIT) : null,
    };
  }
  return {
    ...f,
    state: rechecks >= RECHECK_CAP ? 'capped' : 'open',
    rechecks,
    last_rechecked_head: head,
    split: closing === 1,
    disputed: pair.some((r) => r?.status === 'disputed'),
  };
}

// A finding closed at a commit the current head doesn't descend from (a force-push
// dropped it) is open again, its re-check count kept; one that has had its five
// re-checks comes back capped, never re-checked a sixth time.
export function reopenDropped(l, descends) {
  return {
    ...l,
    findings: l.findings.map((f) =>
      f.state === 'closed' && (f.closed_head === null || !descends(f.closed_head))
        ? { ...f, state: f.rechecks >= RECHECK_CAP ? 'capped' : 'open', closed_head: null, evidence: null }
        : f
    ),
  };
}

// A done lane's result the gate can read: this lane's, for this PR and head; a skip,
// whose reason rule 8 judges, or a review carrying Claude's count of findings or Codex's
// verdict in the VERDICT trailer, read as codex-verdict.mjs reads the trailer
// (hasVerdictTrailer). A Codex lane must name its run and attempt, which its finding ids
// carry, and its result must be theirs.
function readableResult(lane, laneState, head, pr) {
  const result = laneState.result;
  if (!result || typeof result !== 'object') return false;
  if (result.schema !== 1 || result.lane !== lane || result.pr !== pr || result.head_sha !== head) return false;
  if (lane === 'codex') {
    const { runId, runAttempt } = laneState;
    if (!isRunNumber(runId) || !isRunNumber(runAttempt)) return false;
    if (result.run_id !== runId || result.run_attempt !== runAttempt) return false;
  }
  if (result.outcome === 'skipped') return true;
  if (result.outcome !== 'reviewed') return false;
  return lane === 'claude'
    ? Number.isInteger(result.claimed_count) && result.claimed_count >= 0
    : typeof result.verdict_text === 'string' && hasVerdictTrailer(result.verdict_text);
}

// Whether Codex ended its answer in the VERDICT trailer, read as codex-verdict.mjs reads
// the trailer; selftest/test_review_gate_codex_trailer.mjs holds the two together. With
// backticks, asterisks and underscores blanked, the last non-empty line must be the
// trailer, `VERDICT: CLEAN` or `VERDICT: REGRESSION`, in any case, with an optional final
// period. Without it the gate reads no verdict and fails closed: an empty answer has none,
// and prose without one could hold a finding in a form nothing here reads.
// codex-verdict.mjs, in its default mode, also reads an empty answer as no verdict, but
// such prose as clean when it finds no finding in its own forms and the prose holds neither
// the lane's sentinel nor a line of Codex's no-review text. A REGRESSION trailer is a
// verdict. A CLEAN one is too, unless the text holds the lane's sentinel for an answer it
// could not extract, or a line that is one of Codex's two texts in place of a review: the
// script reads those as no verdict. A `regression:` finding the script's own scan finds
// outranks both. review-gate-lane.mjs's result refuses a Codex review whose verdict this
// reads as none.
export function hasVerdictTrailer(text) {
  const blanked = text.replace(/[`*_]/g, ' ');
  const lines = blanked
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l !== '');
  const last = lines.at(-1) ?? '';
  if (!TRAILER.test(last)) return false;
  if (/regression/i.test(last)) return true;
  const flat = blanked.replace(/\s+/g, ' ').trim().toLowerCase();
  const finding = [...flat.matchAll(/\bregression\s*:\s*([^;]*)/g)].some((m) => {
    const description = m[1].trim();
    return description !== '' && !SCRIPT_SAYS_NONE.test(description);
  });
  if (finding) return true;
  const notice = lines.some((l) => NO_REVIEW_NOTICES.has(l.replace(/\s+/g, ' ').toLowerCase()));
  return !NO_VERDICT_SENTINEL.test(flat) && !notice;
}

function isRunNumber(n) {
  return Number.isInteger(n) && n > 0;
}

function readableRecheck(result, lane, pr) {
  return (
    !!result &&
    typeof result === 'object' &&
    result.schema === 1 &&
    result.lane === lane &&
    result.pr === pr &&
    typeof result.head_sha === 'string' &&
    Array.isArray(result.results) &&
    result.results.every((r) => !!r && typeof r === 'object' && typeof r.id === 'string' && twoRuns(r.runs))
  );
}

// A re-check's two runs, each with a status (any more are not read).
function twoRuns(runs) {
  return Array.isArray(runs) && runs.length >= 2 && runs.slice(0, 2).every((r) => !!r && typeof r.status === 'string');
}

// Whether a recorded entry and a finding read at its id are the same finding: the same
// priority, first head and first line of text. Only the first line: a lone verdict's finding
// is its verdict line, then the review it was read from (codexFindings), which is a comment's
// body for a comment and the lane's verdict_text for its result, so the rest always differs.
function sameFinding(a, b) {
  const firstLine = (text) => String(text).split('\n', 1)[0];
  return a.prio === b.prio && a.first_head === b.first_head && firstLine(a.text) === firstLine(b.text);
}

// The gate's result for one PR at its current head.
export function decide(input) {
  if (!Array.isArray(input.workflowFilesChanged)) throw new Error('decide: workflowFilesChanged is not a list');
  const head = input.headSha;
  const pr = input.ledger.pr;
  const findings = input.ledger.findings.map((f) => ({ ...f }));
  const at = new Map(findings.map((f, i) => [f.id, i]));
  // A finding already recorded keeps its identity and state. A posted finding never replaces
  // or rewords a recorded one, so an edit neither drops nor rewords a recorded finding. It
  // only restores an explanation the ledger cut to fit its check run, which the ledger flags
  // (`cut`; review-gate.mjs, ledgerText). An item restores it when it has the recorded text
  // line and an explanation longer than the recorded one that, cut at the recorded one's
  // length (cutDetail), is the recorded one; the first such item restores it and drops the
  // flag, so no later item rewrites it. An explanation the ledger didn't cut, an empty one
  // included, stays as recorded whatever an item says. The text line must match: a Codex
  // item's id is its place in its review, so after an edit that reorders or replaces a
  // comment's items, the id may name another item, whose explanation isn't this finding's.
  // A Codex run's own result (`own`) holds the run's findings whole, on the head the run
  // reviewed: at one of its ids it replaces an entry that isn't the same finding
  // (sameFinding), and sets the text and explanation of one that is, which keeps its state,
  // its flag dropped. The gate takes a comment for the Codex lane's by its author,
  // github-actions[bot], as which every workflow's job token posts, so a comment carrying
  // the run's marker may be another workflow's, posted before the run's own, or the run's
  // own edited since; the result is written only by the run. So on the head the run reviewed,
  // once a gate run holds the run's result, a comment can only add findings, never hide or
  // reword the run's; elsewhere a comment's findings can stand in for the run's
  // (review-gate.yml's known limits).
  const record = (f, own = false) => {
    const i = at.get(f.id);
    if (i === undefined) {
      at.set(f.id, findings.length);
      findings.push(f);
      return;
    }
    const { cut, ...entry } = findings[i];
    const kept = [...entry.detail].length;
    if (own) {
      findings[i] = sameFinding(entry, f) ? { ...entry, text: f.text, detail: f.detail } : f;
    } else if (cut === true && entry.text === f.text && [...f.detail].length > kept && cutDetail(f.detail, kept) === entry.detail) {
      findings[i] = { ...entry, detail: f.detail };
    }
  };
  for (const f of input.posted) record(newFinding(f));
  const codex = input.lanes.codex;
  if (codex?.state === 'done' && readableResult('codex', codex, head, pr) && codex.result.outcome === 'reviewed') {
    const review = codex.result.verdict_text;
    const prefix = `codex:${codex.runId}.${codex.runAttempt}`;
    for (const f of codexFindings(parseCodexItems(review), prefix, head, review)) record(f, true);
  }
  const recheckFailed = new Set();
  for (const lane of LANES) {
    const result = input.rechecks?.[lane];
    if (result === undefined) continue;
    if (result === 'failed' || !readableRecheck(result, lane, pr)) {
      recheckFailed.add(lane);
      continue;
    }
    if (result.head_sha !== head) continue; // a re-check of another head
    for (const { id, runs } of result.results) {
      const i = at.get(id);
      if (i !== undefined && findings[i].lane === lane) findings[i] = applyRecheck(findings[i], runs, head);
    }
  }
  // A posted finding it can't record (no id, an unknown lane, ...) throws here, so the run
  // fails without writing a ledger every later run would refuse to read.
  const problem = findingsProblem(findings);
  if (problem) throw new Error(`decide: ${problem}`);
  let { conclusion, title, due } = judge(input, findings, recheckFailed);
  // Every workflow with `checks: write` posts its check runs as GitHub Actions, the app the
  // required check names, so a PR that adds or changes a workflow, or an action one runs, can
  // post a `review-gate` of its own, and a green one can't be told from the gate's. Such a PR
  // is judged as usual, so the title still shows where its reviews stand, but never passes.
  // The path is the PR's, so it is JSON-quoted, as rule 3b's is.
  const workflows = input.workflowFilesChanged;
  if (conclusion === 'success' && workflows.length > 0) {
    const more = workflows.length > 1 ? `, +${workflows.length - 1} more` : '';
    conclusion = 'failure';
    title = `needs Jonathan: changes workflow files (${JSON.stringify(workflows[0])}${more}); ${title}`;
  }
  if (input.mode === 'shadow') {
    title = `shadow, would be ${conclusion ?? 'pending'}: ${title}`;
    conclusion = 'success';
  }
  return { conclusion, title, summary: summarize(title, findings), ledger: { ...input.ledger, findings }, due };
}

// The first rule that matches, in order. `due` lists findings only while the gate
// waits on their re-check (rule 4), oldest first.
function judge(input, findings, recheckFailed) {
  const head = input.headSha;
  const pr = input.ledger.pr;
  const result = (conclusion, title, due = { claude: [], codex: [] }) => ({ conclusion, title, due });
  if (input.draft) return result(null, 'waiting: draft');
  if (input.callerFilesChanged.length > 0) {
    return result('failure', `needs Jonathan: changes review workflow files (${input.callerFilesChanged.join(', ')})`);
  }
  // Rule 3: a dependency-bot PR passes at once, so a clean one doesn't wait on lanes that
  // get no secrets; on an always-review path, or with a finding open, it goes on.
  const blocking = findings.filter((f) => f.blocking === true);
  const hits = input.alwaysReviewHit;
  if (input.depBotOnly && hits.length === 0 && blocking.every((f) => f.state === 'closed')) {
    return result('success', 'skipped by design: dependency bot');
  }

  const lanes = input.lanes;
  // Whether Codex is expected must be a boolean. Anything else is rule 6's lane error
  // below, and until then Codex is neither waited for nor skipped by design: read as
  // "not expected", a missing value would pass the PR without waiting for Codex.
  const codexKnown = typeof input.codexExpected?.expected === 'boolean';
  const expected = { claude: true, codex: input.codexExpected?.expected === true };
  const state = (lane) => lanes[lane]?.state ?? 'none';
  const readable = (lane) => state(lane) === 'done' && readableResult(lane, lanes[lane], head, pr);
  const outcome = (lane) => (readable(lane) ? lanes[lane].result.outcome : null);
  const reason = (lane) => lanes[lane].result.skip_reason;
  // A skip a lane may report: one in its list; `bot_pr` only on a dependency-bot PR, and
  // `docs_only` only when the gate's own class for the PR (classify.mjs on the base rules) is
  // trivial, as the lane's word is its model's, written while reading the PR. A class missing
  // or unknown refuses it.
  const riskClass = CLASSES.includes(input.riskClass) ? input.riskClass : null;
  const allowedSkip = (lane) =>
    SKIP_REASONS[lane].includes(reason(lane)) &&
    (reason(lane) !== 'bot_pr' || input.depBotOnly) &&
    (reason(lane) !== 'docs_only' || riskClass === 'trivial');
  // Why each lane skips this PR by design, or null: Claude's `docs_only`, or `bot_pr` on a
  // dependency-bot PR; Codex not expected (its caller doesn't review the PR's class, or
  // ignores every path) and not reviewing this head, or Codex's cost gate. A Codex that is
  // done but left no readable result is no skip: rule 6 names it.
  const laneSkip = (lane) => (outcome(lane) === 'skipped' && allowedSkip(lane) ? reason(lane) : null);
  const codexNotReviewing = state('codex') !== 'done' || outcome('codex') === 'skipped';
  const byDesign = {
    claude: laneSkip('claude'),
    codex: codexKnown && !expected.codex && codexNotReviewing ? named(input.codexExpected.reason) : laneSkip('codex'),
  };
  // Rule 3b: a skip by design passes only when no changed path is always-review. Decided
  // at once, never pending: a Codex that isn't expected never runs, so waiting for it would
  // wait forever. The path is the PR's, so it is JSON-quoted, as the re-check quotes places:
  // one written as markdown or an instruction stays one quoted string.
  const skipping = LANES.find((lane) => byDesign[lane] !== null);
  if (hits.length > 0 && skipping) {
    const why = `${LANE_NAME[skipping]} skips this pull request (${byDesign[skipping]})`;
    return result('failure', `needs Jonathan: ${why} but ${JSON.stringify(hits[0])} is always-review`);
  }

  const due = {};
  for (const lane of LANES) due[lane] = findings.filter((f) => f.lane === lane && isDue(f, head));
  const failed = LANES.find((lane) => due[lane].length > 0 && recheckFailed.has(lane));
  if (failed) {
    return result('failure', `lane error: ${LANE_NAME[failed]} re-check failed; the next gate run retries`, due);
  }
  const dueCount = due.claude.length + due.codex.length;
  if (dueCount > 0) return result(null, `waiting: re-check of ${dueCount} earlier finding(s)`, due);

  const waiting = LANES.find((lane) => expected[lane] && ['none', 'running'].includes(state(lane)));
  if (waiting) return result(null, `waiting: ${LANE_NAME[waiting]} review`);
  if (!codexKnown) return result('failure', 'lane error: Codex expectation unreadable');
  // Past rule 5, an expected lane that isn't done is in `error` (its run did not conclude
  // success; `conclusion` is GitHub's word for how it ended), `unreadable` (it did, with no
  // result the gate can read) or a state the gate doesn't know; a done lane, expected or not,
  // must have left a readable result.
  const unreadable = LANES.find((lane) => (state(lane) === 'done' ? outcome(lane) === null : expected[lane]));
  if (unreadable && state(unreadable) === 'error') {
    const ended = lanes[unreadable].conclusion;
    // A crash wants a re-run, but a run that failed on findings it posted fails the same way
    // again. A run that ended another way (skipped, neutral, action_required, stale) failed at
    // nothing, so its title names how it ended. No conclusion given reads as failed.
    const title =
      typeof ended !== 'string' || RUN_FAILED.includes(ended)
        ? `lane error: ${LANE_NAME[unreadable]} run failed; re-run it if it crashed, or push a fix if it posted findings`
        : `lane error: ${LANE_NAME[unreadable]} run concluded ${ended}, not success; see the run`;
    return result('failure', title);
  }
  if (unreadable) return result('failure', `lane error: ${LANE_NAME[unreadable]} left no readable result; re-run it`);

  // Rule 7 counts only the found ids recorded as Claude findings.
  const claude = lanes.claude;
  if (outcome('claude') === 'reviewed') {
    const recorded = new Set(findings.filter((f) => f.lane === 'claude').map((f) => f.id));
    const found = new Set((claude.found ?? []).filter((id) => recorded.has(id))).size;
    if (found < claude.result.claimed_count) {
      return result('failure', `lane error: Claude claimed ${claude.result.claimed_count} findings, found ${found}`);
    }
  }

  const refused = LANES.find((lane) => outcome(lane) === 'skipped' && !allowedSkip(lane));
  if (refused === 'claude' && reason('claude') === 'docs_only') {
    // Not "re-run it": a re-run repeats the skip.
    const cls = riskClass ?? 'unknown';
    return result('failure', `needs Jonathan: Claude skipped review as docs only, but the change is class ${cls}`);
  }
  if (refused) return result('failure', `lane error: ${LANE_NAME[refused]} skipped (${named(reason(refused))})`);

  const needsYou = blocking.filter((f) => f.state === 'capped' || (f.state === 'open' && f.disputed)).length;
  if (needsYou > 0) {
    return result('failure', `needs Jonathan: ${needsYou} finding(s) disputed or re-checked ${RECHECK_CAP} times`);
  }
  const open = blocking.filter((f) => f.state === 'open');
  if (open.length > 0) {
    return result('failure', `open findings: ${open.length}${open.some((f) => f.split) ? ' (re-check split)' : ''}`);
  }

  const skips = LANES.filter((lane) => byDesign[lane] !== null).map((lane) => `${LANE_NAME[lane]}: ${byDesign[lane]}`);
  if (skips.length > 0) return result('success', `skipped by design: ${skips.join('; ')}`);
  return result('success', `clean: both reviews cleared ${head.slice(0, 7)}`);
}

// A reason as a title shows it: 'no reason' when there is none.
function named(reason) {
  return typeof reason === 'string' && reason !== '' ? reason : 'no reason';
}

// A contents-API answer's file as its bytes, or null when the answer didn't bring the whole
// file. The rule scripts/review-gate-mode.mjs applies: `encoding: base64` and a string
// `content` that is whole base64, decoding to exactly as many bytes as the answer's own
// integer `size` says; an empty or short `content` beside a larger size didn't bring it.
// review-gate.mjs and review-gate-lane.mjs read the rules, and the gate its other files, with it.
export function wholeFile(file) {
  if (file === null || typeof file !== 'object') return null;
  if (file.encoding !== 'base64' || typeof file.content !== 'string') return null;
  const packed = file.content.replace(/\s/g, '');
  if (!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(packed)) return null;
  const bytes = Buffer.from(packed, 'base64');
  return Number.isSafeInteger(file.size) && file.size >= 0 && bytes.length === file.size ? bytes : null;
}

// A comment in a PR's listing as the gate reads one (review-gate.mjs, commentsOf): an object with
// an integer id (a finding's id is made from its comment's), its user null, as GitHub's reference
// allows, or an object with a string login (a deleted account's comments name the `ghost` user).
// codex-gate.mjs reads the PR's comments with this and isIssueComment, so a listing the gate
// can't read runs Codex.
export function isComment(c) {
  return Number.isInteger(c?.id) && (c.user === null || typeof c.user?.login === 'string');
}

// An issue comment's other fields as GitHub's reference types them: its body absent or a string,
// and a string created_at.
export function isIssueComment(c) {
  return (c.body === undefined || typeof c.body === 'string') && typeof c.created_at === 'string';
}

// Text a check run's summary quotes, with each `\` and `<` escaped by a backslash, in one
// pass. Outside a code span, Markdown reads `\\` as a backslash and `\<` as a `<`, so no
// backslash in the text is lost, and no `<` in it opens an HTML tag or comment that hides
// the rest of the summary. Escaping `<` alone isn't enough: a backslash before it would
// escape the added one instead, leaving the `<` raw. review-gate.mjs escapes the summaries
// it makes itself with it too (own).
export function escapeSummary(text) {
  return text.replace(/[\\<]/g, '\\$&');
}

// The title, then a table of findings: blocking ones still open first, then advisory
// [P3] items, then closed ones with their commit and evidence. At most SUMMARY_ROWS
// rows, each cell cut, so the summary stays far under the check-run output limit. The
// title is escaped as a cell is (escapeSummary): a path it quotes must not open an HTML
// tag or comment that hides the rest of the summary, nor lose a backslash. The title
// itself (output.title) stays as written.
function summarize(title, findings) {
  const heading = escapeSummary(title);
  if (findings.length === 0) return `${heading}\n\nNo findings recorded on this PR.`;
  const rank = (f) => (!f.blocking ? 1 : f.state === 'closed' ? 2 : 0);
  const rows = [...findings].sort((a, b) => rank(a) - rank(b));
  const lines = [
    heading,
    '',
    '| State | Lane | Priority | Where | Finding | Evidence |',
    '| --- | --- | --- | --- | --- | --- |',
  ];
  for (const f of rows.slice(0, SUMMARY_ROWS)) {
    const cells = [
      stateText(f),
      LANE_NAME[f.lane] ?? f.lane,
      f.prio === null ? '—' : `P${f.prio}`,
      cell(f.where, 100),
      cell(f.text.split('\n').map((line) => line.trim()).find(Boolean) ?? '', 160),
      cell(f.evidence ?? '', 160),
    ];
    lines.push(`| ${cells.join(' | ')} |`);
  }
  if (rows.length > SUMMARY_ROWS) lines.push('', `${rows.length - SUMMARY_ROWS} more finding(s) are in the ledger.`);
  return lines.join('\n');
}

function stateText(f) {
  if (!f.blocking) return 'advisory';
  if (f.state === 'closed') return `closed at ${(f.closed_head ?? '').slice(0, 7)}`;
  if (f.state === 'capped') return `capped after ${f.rechecks} re-checks`;
  const notes = [f.rechecks > 0 && `re-checked ${f.rechecks}`, f.split && 'split', f.disputed && 'disputed'];
  return ['open', ...notes.filter(Boolean)].join(', ');
}

// One table cell on one line, cut, with `\` and `<` escaped (escapeSummary), then `|`: a
// finding's text must not split the row, open an HTML tag or comment that hides the rest of
// the summary, or lose a backslash. `|` comes last, so its escape's backslash isn't doubled.
function cell(text, limit) {
  return escapeSummary(clip(text.replace(/\s+/g, ' ').trim(), limit)).replace(/\|/g, '\\|');
}

// --- the rules file ---------------------------------------------------------------------

// What a .github/risk-paths.yml means to the gate, judged as classify.mjs judges the file.
// The caller passes yaml's parseDocument, so this file imports nothing.
//   {kind: 'broken', problem}: a file the gate refuses. problem is 'carriage return' (one
//     outside a CRLF line ending, which yaml reads as text and other readers as a line
//     break, so the file means different rules to each); 'error' with yaml's error `code`
//     and `at`, its {line, col} or null, never yaml's message, which quotes the lines around
//     the error; 'converting' with the `name` of the error yaml threw while converting the
//     file (an alias with no anchor before it, for one); or 'warning' with yaml's warning
//     codes: yaml carried on with its best guess (an unquoted entry starting with '!' is a
//     tag, kept as ''; a key written as a list or mapping is turned into a string, which
//     yaml says only through process warnings, here 'while converting').
//   {kind: 'off', data}: no `review_gate` key; data is null for a file that is no mapping.
//   {kind: 'bad mode', value, data}: a review_gate that is neither shadow nor enforce.
//   {kind: 'on', mode, data}: shadow or enforce.
// data is the parsed file, where codex-gate.mjs reads always_review.
export function rulesKind(text, parseDocument) {
  if (/\r(?!\n)/.test(text)) return { kind: 'broken', problem: 'carriage return' };
  const doc = parseDocument(text);
  if (doc.errors.length > 0) {
    const e = doc.errors[0];
    const at = e.linePos?.[0];
    return { kind: 'broken', problem: 'error', code: e.code, at: at ? { line: at.line, col: at.col } : null };
  }
  // yaml's process warning would print the key it converted, and so part of the file, in
  // the log: it is caught while yaml converts, and only then.
  const warnings = doc.warnings.map((w) => w.code);
  const emitWarning = process.emitWarning;
  process.emitWarning = () => warnings.push('while converting');
  let data;
  try {
    data = doc.toJS();
  } catch (e) {
    return { kind: 'broken', problem: 'converting', name: e.name };
  } finally {
    process.emitWarning = emitWarning;
  }
  if (warnings.length > 0) return { kind: 'broken', problem: 'warning', warnings };
  if (!data || typeof data !== 'object' || Array.isArray(data)) return { kind: 'off', data: null };
  if (!Object.hasOwn(data, 'review_gate')) return { kind: 'off', data };
  if (data.review_gate !== 'shadow' && data.review_gate !== 'enforce')
    return { kind: 'bad mode', value: data.review_gate, data };
  return { kind: 'on', mode: data.review_gate, data };
}
