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
// What blocks (blocks, below): in either lane, a [P0], a [P1] and a finding with no severity,
// which a Codex `regression:` finding is, as is a Codex `VERDICT: REGRESSION` that nothing it
// lists accounts for (parseCodexItems); and a Codex [P2] other than a test request
// (isTestRequest). A Claude finding's severity is the one it opens with (claudePrio). A [P3], a
// Claude [P2] and a test request never block; the summary lists them, and counts the findings by
// severity, those with none too. An earlier blocking finding is re-checked once per new head
// (never at the head that raised it, nor at one where the pull request's own patch is the same,
// unless it was closed and has opened since, or is a Codex [P2] with a new reply: isDue) and closes
// only when both re-check runs say `fixed` or `obsolete`. A Codex [P2] its author answered
// (answered) stays open and holds nothing. A finding the repositories' owner accepted
// (review-gate.mjs, acceptances) stays recorded, with who, when, which comment and why, and holds
// nothing while that comment stands.
//
// Fail closed: a lane result, re-check result or ledger the gate can't read yields
// pending or failure, never success.
//
// decide also gives `reviews` (reviewsOf): what each review lane did on the head it judged,
// read as the rules read the lanes (laneFacts), but for a review carried from an earlier head,
// which the rules go by and the record leaves out, and the gate's own result before shadow mode
// makes it a pass. The summary says it in words on its third line and ends with it whole: the
// line REVIEWS_MARKER, then its JSON on one line in a json fence (writeReviews), which
// readReviews reads back, refusing any other shape. The marker is an HTML comment, so it
// starts with `<`, which every text a summary quotes has escaped (escapeSummary): nothing the
// gate quotes, in a decided summary or in one review-gate.mjs makes itself, can make a line the
// reader takes for it. It goes in the summary, not in the text beside the ledger:
// review-gate.mjs keeps a run's text across later writes (a hold, a "superseded" mark),
// while every write sets a run's title, summary and conclusion together,
// so the record goes with the result it came with and never outlives it. A result
// review-gate.mjs makes itself (a hold, a config error) carries none. The gate reads it
// nowhere: it is for a reader that holds a merge to a stricter rule than the gate's, such as
// an unattended merge that takes only an actual review by both lanes on the head, never a skip
// by design. Such a reader can trust it no more than the check it is on: a workflow that can
// write checks can post a `review-gate` of its own (review-gate.yml's known limits), and so
// can any other app that can write checks, so a reader takes the check only from GitHub
// Actions, as review-gate.mjs reads the gate's own runs (gateRuns). The record holds a Claude
// review that lost a finding (rule 7) as an error even where an earlier rule decided, as rule
// 3's dependency-bot pass does.
//
// rulesKind is what a .github/risk-paths.yml means to the gate, for every reader of it:
// review-gate.mjs, the lanes' review-gate-lane.mjs and codex-gate.mjs. It and wholeFile
// alone touch globals: rulesKind holds back the process warning yaml gives while it converts
// the file, and puts process.emitWarning back before it returns; wholeFile decodes with
// Node's Buffer.

import { createHash } from 'node:crypto';

export const LEDGER_MARKER = '<!-- review-gate-ledger v1 -->';
// The line before the reviews record at the end of a decided result's summary (writeReviews):
// an HTML comment, so no line of text a summary quotes can be it (escapeSummary).
export const REVIEWS_MARKER = '<!-- review-gate reviews v1 -->';
// classify.mjs's classes.
export const CLASSES = ['blocked', 'sensitive', 'standard', 'safe_test', 'safe_deps', 'safe_config', 'trivial'];

const TEXT_LIMIT = 1500;
const EVIDENCE_LIMIT = 500;
const RECHECK_CAP = 5;
const SUMMARY_ROWS = 50;

// The one person whose word clears a finding (review-gate.mjs, acceptances).
export const OWNER = 'topcoder1';

const LANES = ['claude', 'codex'];
const LANE_NAME = { claude: 'Claude', codex: 'Codex' };
// The skips each lane may report; any other skip is a lane error.
const SKIP_REASONS = { claude: ['docs_only', 'bot_pr'], codex: ['cost_gate_small', 'cost_gate_docs_tests'] };
// The conclusions of a lane run that failed; any other but success is named in rule 6's title.
const RUN_FAILED = ['failure', 'timed_out', 'cancelled', 'startup_failure'];
// How a lane run in `error` ended, as GitHub names a conclusion other than success; the
// reviews record calls one that ended another way, or with none, failed.
const RUN_ENDINGS = [...RUN_FAILED, 'neutral', 'skipped', 'action_required', 'stale'];
// The lane states review-gate.mjs gives; the reviews record calls any other `other`.
const LANE_STATES = ['none', 'running', 'done', 'error', 'unreadable'];
const REVIEW_STATUSES = ['reviewed', 'skipped', 'error', 'pending'];
// A reason as the reviews record carries one: a skip's from the lanes' lists, the gate's own
// words for a Codex it doesn't expect, or one of the record's own; anything else is `other`.
const REVIEW_REASON = /^[A-Za-z0-9_][\w .:/-]{0,99}$/;
const SHA = /^[0-9a-f]{40}$/;

// A Codex item as the merge guard in the fleet's private Claude configuration repository
// reads one (hooks/guard_merge_findings.py,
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
// A test request: a [P2] item whose title asks for a test and whose explanation says `test`. It
// is advice: posted and listed, never blocking.
//
// The title is at most 100 characters of plain words: letters and digits, with `'`, `.`, `/`, `_`
// or `-` inside a word, read without its backticks and with one blank between words. Any other
// mark could join a second problem or a fix, so it makes the title a finding. The words, none of
// them the name of something in backticks, are Test or Assert, then anything but a statement; or
// `Add`, an article if any, at most two words, then test, tests or coverage, and `for`, `of`,
// `that`, `asserting`, `pinning`, `covering` or nothing after that. A STATEMENT_VERB with at most
// three words before it makes a statement (`Test credentials are accepted in production`, `Test
// never runs in CI`), unless `the`, `that`, `when` or the like is one of them: `Test that expired
// tokens are refused` asks. And `Assert` with `before`, `prior` or an ACCESS_WORD wants a check in
// the code (`Assert tenant ownership in the delete handler`). With a JOINING_WORD or a slash
// before test, `Add` asks for code (`Add validation and tests`, `Add a check to test for expired
// tokens`, `Add validation/unit tests`), and so it does with anything but a TEST_WORD before
// coverage (`Add RLS coverage for the invoices table`). A FIX_VERB at most two words after `and`,
// `then`, `but`, `or`, `plus` or `also` asks for a fix as well (`Add a test for the run and always
// reject missing tokens`), unless `the` stands between (`for the fix and the retry`).
//
// Codex writes an explanation under every item, and 97 in 100 of its test requests say test in it.
// One that doesn't is a finding: `Assert the row is locked` can ask for a check in the code, or
// stand over a plain defect.
//
// This reads words, not their meaning, so with an explanation that says test some pass for a
// request and are none: a statement with another verb (`Test accounts bypass MFA`), with the verb
// further on, or with `the` or the like before it (`Test credentials for the admin are accepted`);
// a fix told with another verb, or further on (`while rejecting missing tokens`); code asked for,
// or a problem told, in a request's words (`Assert the lock is held by the caller`; `Add missing
// coverage for the new workflow`, of CODEOWNERS; `Test the retry because it never ends`). So a
// [P0] or [P1] blocks whatever its title says. A request with another mark, or worded like a
// statement or a fix (`Test expired tokens are refused`, `Test create and delete`), blocks, which
// is the safe way to be wrong.
//
// Measured in December 2026 on saved reviews of 34 changes with a known bug and 40 clean ones, two
// runs each, at medium effort: test requests alone held most of the clean runs that were held, and
// letting them through took held clean runs from 40 of 80 to 8, for 1 of the 18 runs that caught a
// bug. Asking for the same in the prompt lost most of the catches, so the prompt still asks for
// missing tests and the rule is applied afterwards. The place never counts (a defect in a test
// file is a defect), and an item with no place the gate can read still blocks. A `regression:`
// line is no item and always blocks. unaddressed-findings.sh reads all of this the same way, but
// holds Codex reviews of more than 20,000 characters in all unread, to answer in time, and reads
// an explanation whole. This gate keeps DETAIL_LIMIT characters of one, so a request that says
// test only after those blocks here alone; the longest explanation of 3,206 had 493 (V30, V32 and
// V35 in selftest/test_automerge_findings_gate.sh hold the two together).
const STATEMENT_VERB =
  '(?:(?:is|are|was|were|has|have|had|do|does|did|can|could|may|might|must|should|will|would)(?:n?[^a-z \\t]t)?|cannot|won[^a-z \\t]t|never|still|not)';
const FIX_VERB =
  '(?:add|avoid|block|change|clear|close|correct|delete|disable|drop|enable|enforce|escape|fix|guard|handle|keep|limit|log|make|move|preserve|prevent|raise|refuse|reject|remove|rename|replace|require|reset|restore|retry|return|revert|sanitize|set|skip|stop|throw|treat|update|use|validate)';
const JOINING_WORD =
  '(?:about|above|across|after|against|along|alongside|also|although|amid|among|and' +
  '|around|as|at|because|before|below|beneath|beside|besides|between|beyond|but|by' +
  '|despite|during|except|excluding|for|from|if|in|including|inside|into|like|near' +
  '|nor|not|of|off|on|once|onto|or|outside|over|per|plus|since|so|than|that|then' +
  '|though|through|to|together|toward|towards|under|unless|until|upon|using|versus' +
  '|via|when|whenever|where|whereas|wherever|whether|which|while|with|within' +
  '|without|yet)';
const ACCESS_WORD =
  '(?:access|auth|authn|authz|authenticat[a-z]*|authoriz[a-z]*|owns|owner(?:s|ship)?|permissions?|roles?|tenants?)';
const TEST_WORD =
  '(?:automated|behavioral|branch|direct|e2e|end-to-end|integration|missing|regression|test|unit)';
const TEST_REQUEST = new RegExp(
  `^(?:(?:test|assert) (?!(?:(?!(?:an?|the|that|when|where|whether|if|how|what|which) )[^ ]+ ){0,3}${STATEMENT_VERB} )` +
    `|add (?:(?:an?|the) )?(?:(?:(?!${JOINING_WORD} )[^ /]+ ){0,2}tests?|(?:${TEST_WORD} ){0,2}coverage)` +
    '(?: (?:for|of|that|asserting|pinning|covering) |$))',
  'iu'
);
const SAYS_TEST = /(?<![\p{Alphabetic}\p{Nd}])(?:un)?test(?:s|ed|ing)?(?![\p{Alphabetic}\p{Nd}])/iu;
// A sign of another problem: a priority (`__P1__` too, but no name like `p1_count`), `flagged N
// issues`, `regression:`, the verdict, a list item, quoted or not, whatever its mark (`-`, `•`,
// `->`, `1.`, `(a)`, `### iv:`, bold or not) if a blank follows it, or a place in the code at the
// margin or opening an indented line. Codex prints each finding as a list item, and the [Pn] in it
// is the model's to write, so an item without one counts too. In what a review says besides the
// findings it lists, a sign means that they are not all it reports. A problem told with none of
// these goes unseen beside a listed finding, in plain prose, in HTML or with its place further on in
// an indented line: it can't be told from the summary that opens every review, or from the finding's
// own explanation.
const SIGNS = [
  '(?<![\\p{Alphabetic}\\p{Nd}_])_*P[012]s?_*(?![\\p{Alphabetic}\\p{Nd}_])',
  'flagged \\d+[^.!?\\n]{0,60}? issue',
  'regressions?[\\s*_`]*:',
  'verdict[\\s*_`]*:[\\s*_`]*regression',
];
const OTHER_PROBLEM = new RegExp(
  [
    ...SIGNS,
    '^[ \\t>]*(?:#{1,6}[ \\t]+)?(?:[^\\p{Alphabetic}\\p{Nd}\\s>#<][^\\p{Alphabetic}\\p{Nd}\\s#<]{0,8}|[*_`(\\[#]{0,8}(?:(?:\\d[\\p{Alphabetic}\\p{Nd}.-]{0,8}|\\d+|[a-z]{1,2}\\d{0,3}|[ivxlcdm]{2,15})[*_`]*[\\]).:]|[\\p{Alphabetic}\\p{Nd}]{1,9}[*_`]*[\\])])[\\]).:*_`]{0,8}|[*_]{1,8}(?:\\d+|[a-z])[*_]{1,8}|[*_]{0,8}\\d\\uFE0F?\\u20E3[*_]{0,8})[ \\t]',
    '^(?![ \\t]).*\\S:\\d',
    '^[ \\t>]+(?:[*_([]*`)?(?!\\d+:)[^\\s`:>][^\\s`:]*(?:`[*_]*)?:\\d+(?!\\.?\\d)',
  ].join('|'),
  'imu'
);
// What no test request's title holds: a sign, any mark that is not inside a word, or a fix.
const TITLE_PROBLEM = new RegExp(
  [
    ...SIGNS,
    `^assert.*[^\\p{Alphabetic}\\p{Nd}](?:before|prior|${ACCESS_WORD})(?![\\p{Alphabetic}\\p{Nd}])`,
    "[^\\p{Alphabetic}\\p{Nd} '’./_-]",
    '(?:^| )[^\\p{Alphabetic}\\p{Nd}]',
    '[^\\p{Alphabetic}\\p{Nd}](?: |$)',
    ` (?:and(?:/or)?|then|but|or|plus|also) (?:(?!the )[^ ]+ ){0,2}${FIX_VERB}(?: |$)`,
  ].join('|'),
  'iu'
);
const VERDICT_ENDS_LINE = /verdict[ \t*_`]*:[ \t*_`]*regression[ \t*_`.]*$/i;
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

// The regression rule, one rule with that merge guard, which reads findings
// through that repository's detector (bb-unaddressed-findings.sh); both repos pin the same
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
// `verdict_regression` is true when the review reports a problem that nothing listed accounts
// for. A review that lists no regression finding and no [P0]-[P2] item must say `VERDICT:
// REGRESSION`, its backticks, asterisks and underscores read as blanks, as the trailer check reads
// them. One that lists any must show OTHER_PROBLEM besides, whatever its verdict: each listed
// finding can be accepted or closed by itself, so a problem beside them needs an entry of its own,
// or it would go with them unseen. `verdict_line` is the line holding that verdict,
// as written ('' when there is none). The lane prints its review twice over, so a repeated item
// or regression finding counts once. An item is named by its text line (`raw`); its explanation
// (`detail`) rides along and never changes which item it is.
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
      if (!tellsRegression(part)) continue;
      const words = part.split(/\s+/).join(' ');
      if (seenLines.has(words)) continue;
      seenLines.add(words);
      regression.push(part);
    }
  }
  // one blank for each mark, so the match's place is the same in the body
  const verdict = body.replace(/[`*_]/g, ' ').match(VERDICT_REGRESSION);
  const listed = regression.length > 0 || items.some((item) => item.prio <= 2);
  return {
    items,
    regression,
    verdict_regression: listed ? OTHER_PROBLEM.test(besides(body, items)) : verdict !== null,
    verdict_line: verdict ? lineAround(body, verdict.index, verdict[0].length) : '',
  };
}

// What a review says besides the findings it lists: the review without the lines of its [P0]-[P2]
// items and without its regression findings (what else their lines say stays, but for a
// `regression:` part that says there is none), each [P3] item cut to its title, and without
// VERDICT: REGRESSION where that ends a line. Codex prints an item on one line with its place, so
// a [P3] without one, or a [P3] or test request with its text on a line of its own, stays whole;
// one that blocks goes in any form, as it holds by itself.
function besides(body, items) {
  const listed = new Set(items.filter((item) => item.prio <= 2).map((item) => item.raw));
  const blocking = new Set(items.filter((item) => item.prio <= 2 && !isTestRequest(item)).map((item) => item.raw));
  const rest = body.replace(CODEX_ITEM, (item, indent, prio, beside, under, next) =>
    blocking.has((under ?? next ?? '').trim()) ? '' : item
  );
  const lines = rest.split('\n').map((line) => {
    const tag = line.match(ITEM_START)?.[0] ?? '';
    const raw = line.slice(tag.length).trim();
    const prio = Number(tag.at(-2));
    if (prio <= 2 && listed.has(raw)) return '';
    const parts = line.split(';');
    const marked = parts.map((part, i) => markedParts(i ? `;${part}` : part)); // as markedParts(line) reads each
    if (marked.some((found) => found.some(tellsRegression))) {
      const unmarked = parts.filter((_, i) => marked[i].length === 0);
      return unmarked.join(';').replace(VERDICT_ENDS_LINE, '');
    }
    return (prio === 3 && raw.match(LOCATION)?.[1]) || line.replace(VERDICT_ENDS_LINE, '');
  });
  return lines.join('\n');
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

// Whether a marked part is a regression finding: its description doesn't say there is none.
function tellsRegression(part) {
  return !saysNone(part.slice('regression:'.length));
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

// Whether an item is a test request (TEST_REQUEST above).
function isTestRequest({ prio, raw, detail }) {
  const title = raw.match(LOCATION)?.[1];
  if (prio !== 2 || title === undefined || !SAYS_TEST.test(detail)) return false;
  // a backtick inside a word splits it: `won` and `t` round one are no verb any more
  if (/[\p{Alphabetic}\p{Nd}]`+[\p{Alphabetic}\p{Nd}]/u.test(title)) return false;
  const asWords = (parts) => parts.join('').split(' ').filter(Boolean).join(' ');
  const parts = title.split('`');
  const words = asWords(parts.map((part) => `${part} `));
  if ([...words].length > 100 || !TEST_REQUEST.test(words) || TITLE_PROBLEM.test(words)) return false;
  // again with each name in backticks as an x: `test` may be a job, no request
  return TEST_REQUEST.test(asWords(parts.map((part, i) => (i % 2 ? 'x' : part))));
}

// How many problems a parsed Codex output reports: its [P0]-[P2] items, test requests among
// them, its regression findings, and a lone VERDICT: REGRESSION.
export function codexReported(parsed) {
  const items = parsed.items.filter((item) => item.prio <= 2).length;
  return items + parsed.regression.length + (parsed.verdict_regression ? 1 : 0);
}

// How many of them block.
export function codexBlocking(parsed) {
  return codexReported(parsed) - parsed.items.filter(isTestRequest).length;
}

// One open finding per item (id `<prefix>:<index>`; [P3] and test requests non-blocking), then one per
// regression finding (`<prefix>:r<index>`, its place the path it opens with), then one
// for a lone VERDICT: REGRESSION (`<prefix>:v`). The prefix is
// `codex:<run id>.<run attempt>` or `codex:c<comment id>`.
// `review` is the text `parsed` was read from (the comment's body, or the lane's
// verdict_text): a lone verdict's finding is its verdict line, then the review, so the
// summary still shows the verdict and the re-check gets the review's reasoning. An item's
// finding is its text line, as before, with the item's explanation beside it as `detail`,
// for isTestRequest and the re-check; a regression or verdict finding has none.
export function codexFindings(parsed, prefix, firstHead, review = '') {
  const make = (id, prio, where, text, detail) =>
    newFinding({ id, lane: 'codex', prio, where, text, detail, first_head: firstHead });
  const findings = parsed.items.map((item, i) => make(`${prefix}:${i}`, item.prio, item.where, item.raw, item.detail));
  parsed.regression.forEach((line, i) => findings.push(make(`${prefix}:r${i}`, null, regressionWhere(line), line)));
  if (parsed.verdict_regression) {
    const reasoning = String(review ?? '').replace(/\r\n?/g, '\n').trim();
    findings.push(make(`${prefix}:v`, null, '', [parsed.verdict_line, reasoning].filter(Boolean).join('\n\n')));
  }
  return findings;
}

// How long after a comment was made GitHub can stamp its last change without anyone editing it.
// Of 294 of the Claude lane's review comments, 258 had one time for both, and 36 a second later.
// GitHub gives whole seconds, so an edit made less than two seconds after can't be told from none.
const UNTOUCHED_MS = 1000;

// Whether nobody changed comment `c` after it was posted. Anyone who can write to the repository
// can edit a comment, and an edit could lower the severity the review gave, so a changed one, or
// one with no time to tell it by, gives none, and a finding with none blocks.
export function untouched(c) {
  return Date.parse(c.updated_at) - Date.parse(c.created_at) <= UNTOUCHED_MS;
}

// The severity of a Claude finding, 0 to 3: the `[P0]` to `[P3]` its text opens with, as
// claude-review.yml's prompt asks, past emphasis only: one it quotes or sets as code may not be
// its own. A worse one anywhere in the text wins, as a comment can hold several findings; one
// that is only named there counts too, since text alone can't tell the two apart. null when the
// text doesn't open with one, whatever it says further on.
export function claudePrio(text) {
  const body = String(text ?? '');
  if (!/^[\s*_]*\[P[0-3]\]/.test(body)) return null;
  return Math.min(...Array.from(body.matchAll(/\[P([0-3])\]/g), (tag) => Number(tag[1])));
}

// Whether a finding of `lane`, severity `prio`, text `text` and, from Codex, the lines under it
// (`detail`) blocks. One with no severity (null) does, as nothing says how bad it is.
export function blocks(lane, prio, text, detail = '') {
  if (prio == null || prio <= 1) return true;
  return lane === 'codex' && prio === 2 && !isTestRequest({ prio, raw: text, detail });
}

// A new open finding.
function newFinding({ id, lane, prio, where, text, detail, first_head }) {
  return {
    id,
    lane,
    prio: prio ?? null,
    blocking: blocks(lane, prio, String(text ?? ''), detail ?? ''),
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
  // absent in a ledger written before results were carried to a head with the same patch
  const runs = l.lanes === undefined ? {} : l.lanes;
  const isRun = (r) => typeof r?.head === 'string' && isRunNumber(r.run);
  if (!runs || typeof runs !== 'object' || !LANES.every((lane) => runs[lane] === undefined || isRun(runs[lane]))) {
    return 'lanes does not name runs';
  }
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
  // set only on a minor finding a re-check read with replies to it (applyRecheck)
  if (f.reply_read !== undefined && !isRunNumber(f.reply_read)) return 'reply_read';
  // set only on a finding its owner accepted (decide)
  if (f.accepted !== undefined && !isAcceptance(f.accepted)) return 'accepted';
  return null;
}

function isAcceptance(a) {
  return Number.isInteger(a?.comment) && ['by', 'at', 'reason'].every((key) => typeof a[key] === 'string');
}

// The union of one PR's ledgers by finding id. An id in several takes its entry from
// the ledger with the latest `updated_at`; no id is ever dropped. Of each lane's runs the ledgers
// name (`lanes`: the newest one the gate saw end, its number and head), the newest is kept.
// Callers pass only the ledgers of one PR (a commit can head two PRs).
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
  const lanes = newestRuns(byAge.map((l) => l.lanes));
  return { v: 1, pr: latest.pr, updated_at: latest.updated_at, ...(Object.keys(lanes).length > 0 && { lanes }), findings };
}

// Each lane's newest run among those named: the one with the highest number, whichever ledger was
// written last and whichever head the gate reads now (a push can go back to an earlier one).
function newestRuns(named) {
  const lanes = {};
  for (const runs of named) for (const lane of LANES) if (runs?.[lane] && !(lanes[lane]?.run > runs[lane].run)) lanes[lane] = runs[lane];
  return lanes;
}

// Whether a finding can hold the pull request: it blocks, nobody accepted it, and it is no minor
// one its author answered.
function holds(f) {
  return f.blocking === true && f.accepted === undefined && !answered(f);
}

// Whether a finding is one Codex itself calls minor.
function minor(f) {
  return f.lane === 'codex' && f.prio === 2;
}

// Whether a finding is a minor one its author answered: its last re-check left it open, and either
// run found it disputed (review-gate-recheck-prompt.md: a reply argues it is wrong or defers it to
// a tracked issue, or a comment or doc the pull request changed now calls the behavior intended).
// It is not due again (isDue), so the answer stands on later heads, where Codex's own review can
// still raise the problem afresh.
function answered(f) {
  return minor(f) && f.disputed;
}

// A short print of what a finding says. An id can come to name another finding: a Codex one is only
// a place in a review, and the run's own result replaces what a comment put there (decide). So an
// acceptance gives the finding's fingerprint beside its id, and stands only while both match.
function fingerprint(f) {
  const said = [f.prio, f.where, f.first_head, f.text, f.detail ?? ''];
  return createHash('sha256').update(JSON.stringify(said)).digest('hex').slice(0, 12);
}

// Due for a re-check at `head`: open, holding, raised at another head (an unknown
// head counts as earlier) and not yet re-checked at this one. A head where the pull request's
// own patch is the same (`same`, asked only when the answer turns on it) is no other head:
// nothing of the pull request's own has changed since, so a merge from the base branch uses up no
// re-check, even where what it brought in settles the finding (review-gate.yml's known limits).
// One that was closed and is open again (reopenDropped) is due even on the patch it was raised on:
// a re-check has answered since, and no other would come before the patch changes.
// A minor one is due at any head, capped too, when it has a reply no re-check has read (unread), as
// its author's answer is what lets it go.
export function isDue(f, head, same = () => false, reply = undefined) {
  return holds(f) && (onNewPatch(f, head, same) || unread(f, reply));
}

function onNewPatch(f, head, same) {
  const here = (sha) => sha === head || (sha !== null && same(sha));
  const reopened = f.rechecks > 0 && f.last_rechecked_head === null;
  const raisedHere = reopened ? f.first_head === head : here(f.first_head);
  return f.state === 'open' && !raisedHere && !here(f.last_rechecked_head);
}

// Whether `reply`, the newest reply to finding `f` (a comment's id; undefined for none), came after
// the last one a re-check of it was sent to read (`reply_read`), and `f` is minor and not closed.
function unread(f, reply) {
  return minor(f) && f.state !== 'closed' && reply !== undefined && reply > (f.reply_read ?? 0);
}

// One re-check (two independent runs) of a finding at `head`. A finding not due there
// comes back unchanged, so the same result applied twice counts once. Both runs `fixed`
// or `obsolete` close it; anything else, or a missing run, leaves it open, split when
// exactly one run closed it and disputed when either disputed it. Left open by its
// fifth re-check, it is capped and re-checked again only on a new reply (isDue), which uses up none
// of the five: people comment on a pull request about other things too. `reply` is the newest reply
// there was when the re-check was sent, not the newest now: one posted while it ran is still unread.
export function applyRecheck(f, runs, head, same = () => false, reply = undefined) {
  if (!isDue(f, head, same, reply)) return f;
  const pair = [runs?.[0], runs?.[1]];
  const closing = pair.filter((r) => r?.status === 'fixed' || r?.status === 'obsolete').length;
  const rechecks = f.rechecks + (onNewPatch(f, head, same) ? 1 : 0);
  const read = minor(f) && reply !== undefined ? { reply_read: reply } : {};
  if (closing === 2) {
    const quotes = [...new Set(pair.map((r) => r.evidence).filter((e) => typeof e === 'string' && e.trim() !== ''))];
    return {
      ...f,
      ...read,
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
    ...read,
    state: rechecks >= RECHECK_CAP ? 'capped' : 'open',
    rechecks,
    last_rechecked_head: head,
    split: closing === 1,
    disputed: pair.some((r) => r?.status === 'disputed'),
  };
}

// A finding closed at a commit the current head doesn't descend from (a force-push
// dropped it) is open again, its re-check count kept; one that has had its five
// re-checks comes back capped, not due on a new patch. For a head that goes by reviews of
// an earlier one, review-gate.mjs asks of that one (gateHead), and it also takes a commit with
// the head's own patch as one it descends from. It is due again even on the patch it was raised or
// last re-checked on (isDue): what closed it is gone, so nothing else would close it there.
export function reopenDropped(l, descends) {
  return {
    ...l,
    findings: l.findings.map((f) =>
      f.state === 'closed' && (f.closed_head === null || !descends(f.closed_head))
        ? { ...f, state: f.rechecks >= RECHECK_CAP ? 'capped' : 'open', last_rechecked_head: null, closed_head: null, evidence: null }
        : f
    ),
  };
}

// A done lane's result the gate can read: this lane's, for this PR and head, or for the earlier
// head its state names (`head`), where review-gate.mjs found the pull request's patch the same; a
// skip, whose reason rule 8 judges, or a review carrying Claude's count of findings or Codex's
// verdict in the VERDICT trailer, read as codex-verdict.mjs reads the trailer
// (hasVerdictTrailer). A Codex lane must name its run and attempt, which its finding ids
// carry, and its result must be theirs.
function readableResult(lane, laneState, head, pr) {
  const result = laneState.result;
  if (!result || typeof result !== 'object') return false;
  if (result.schema !== 1 || result.lane !== lane || result.pr !== pr || result.head_sha !== (laneState.head ?? head)) return false;
  if (lane === 'codex') {
    const { runId, runAttempt } = laneState;
    if (!isRunNumber(runId) || !isRunNumber(runAttempt)) return false;
    if (result.run_id !== runId || result.run_attempt !== runAttempt) return false;
  }
  if (result.outcome === 'skipped') return true;
  if (result.outcome !== 'reviewed') return false;
  return lane === 'claude'
    ? Number.isInteger(result.claimed_count) &&
        result.claimed_count >= 0 &&
        ['boolean', 'undefined'].includes(typeof result.wrote_blocking)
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
    result.results.every((r) => !!r && typeof r === 'object' && typeof r.id === 'string' && twoRuns(r.runs)) &&
    (lane !== 'codex' || result.results.every((r) => typeof r.finding?.text === 'string'))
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
  const same = input.samePatch ?? (() => false);
  // Whether a finding is accepted is read afresh, never taken from the ledger, so deleting or
  // editing the comment takes the acceptance back.
  const findings = input.ledger.findings.map(({ accepted, ...f }) => f);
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
  // (sameFinding), and sets the text and explanation of one that is, and whether it blocks,
  // which can turn on the explanation (isTestRequest); that one keeps its state, its flag
  // dropped. The gate takes a comment for the Codex lane's by its author,
  // github-actions[bot], as which every workflow's job token posts, so a comment carrying
  // the run's marker may be another workflow's, posted before the run's own, or the run's
  // own edited since; the result is written only by the run. So on a head that goes by the run's
  // review, once a gate run holds the run's result, a comment can only add findings, never hide or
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
      findings[i] = sameFinding(entry, f) ? { ...entry, blocking: f.blocking, text: f.text, detail: f.detail } : f;
    } else if (cut === true && entry.text === f.text && [...f.detail].length > kept && cutDetail(f.detail, kept) === entry.detail) {
      findings[i] = { ...entry, detail: f.detail };
    }
  };
  for (const f of input.posted) record(newFinding(f));
  const codex = input.lanes.codex;
  if (codex?.state === 'done' && readableResult('codex', codex, head, pr) && codex.result.outcome === 'reviewed') {
    const review = codex.result.verdict_text;
    const prefix = `codex:${codex.runId}.${codex.runAttempt}`;
    for (const f of codexFindings(parseCodexItems(review), prefix, codex.head ?? head, review)) record(f, true);
  }
  for (const { id, fingerprint: said, ...acceptance } of input.accepted ?? []) {
    const i = at.get(id);
    if (i === undefined || findings[i].accepted || said !== fingerprint(findings[i])) continue;
    findings[i] = { ...findings[i], accepted: acceptance };
  }
  const recheckFailed = new Set();
  for (const lane of LANES) {
    const result = input.rechecks?.[lane];
    if (result === undefined) continue;
    if (result === 'failed' || !readableRecheck(result, lane, pr)) {
      recheckFailed.add(lane);
      continue;
    }
    if (result.head_sha !== head && !same(result.head_sha)) continue; // a re-check of another head
    for (const { id, finding: judged, runs } of result.results) {
      const i = at.get(id);
      if (i === undefined || findings[i].lane !== lane) continue;
      // A Codex id can have come to name another finding since the re-check was sent (record, above).
      if (lane === 'codex' && !sameFinding(judged, findings[i])) continue;
      findings[i] = applyRecheck(findings[i], runs, head, same, judged?.reply);
    }
  }
  // A posted finding it can't record (no id, an unknown lane, ...) throws here, so the run
  // fails without writing a ledger every later run would refuse to read.
  const problem = findingsProblem(findings);
  if (problem) throw new Error(`decide: ${problem}`);
  const facts = laneFacts(input, findings);
  let { conclusion, title, due } = judge(input, findings, recheckFailed, facts);
  // A pass that rests on an acceptance says so, whichever rule passes it.
  const waived = findings.filter((f) => f.blocking && f.state !== 'closed' && f.accepted).length;
  if (conclusion === 'success' && waived > 0) title += `; ${waived} finding${waived > 1 ? 's' : ''} accepted by ${OWNER}`;
  // So does one with a minor finding its author answered.
  const replied = findings.filter((f) => f.blocking && !f.accepted && answered(f)).length;
  if (conclusion === 'success' && replied > 0) title += `; ${replied} minor finding${replied > 1 ? 's' : ''} answered`;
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
  // The record takes the gate's own result, before shadow mode makes it a pass, and what each lane
  // did on this very head: a review carried from an earlier one (`head`) is none of this one, so
  // the lane is read as it stands here (`here`).
  const onHead = { ...input, lanes: Object.fromEntries(LANES.map((lane) => [lane, input.lanes[lane]?.here ?? input.lanes[lane]])) };
  const reviews = reviewsOf(onHead, laneFacts(onHead, findings), conclusion, findings);
  if (input.mode === 'shadow') {
    title = `shadow, would be ${conclusion ?? 'pending'}: ${title}`;
    conclusion = 'success';
  }
  // Each lane's newest run that ended, whatever it left: a later head with the same patch looks
  // there, and carries nothing older (review-gate.mjs, carriedLanes).
  const ended = Object.fromEntries(LANES.map((lane) => [lane, input.lanes[lane]?.ended]));
  const lanes = newestRuns([input.ledger.lanes, ended]);
  const told = LANES.filter((lane) => input.lanes[lane]?.head !== undefined).map(
    (lane) =>
      `${LANE_NAME[lane]}'s review is carried over from ${input.lanes[lane].head.slice(0, 7)}: this pull request's own changes are the same there.`
  );
  const summary = summarize(title, findings, reviews, told);
  return { conclusion, title, summary, ledger: { ...input.ledger, lanes, findings }, due, reviews };
}

// What each lane did on this PR's head, as the rules read it: judge's rules and the reviews
// record (reviewsOf) read the lanes through this one reading, so the record never says more
// than the rules saw. Where a review is carried from an earlier head, the record reads the lane as
// it stands on this one instead (decide).
function laneFacts(input, findings) {
  const head = input.headSha;
  const pr = input.ledger.pr;
  const lanes = input.lanes ?? {};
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
  // Rule 7's count, read here so the record holds it whichever rule decides (rule 3 passes a
  // dependency-bot PR before rule 7): what a Claude review claims, and how many of the ids it
  // found are recorded as Claude findings, which alone count. `lost` when it found fewer than it
  // claims, or wrote a finding that blocks (`wrote_blocking`, read from its transcript) and found
  // none: the claim alone can add up with minor findings in a blocking one's place. A result
  // without `wrote_blocking` is from a workflow older than the severities, whose findings have
  // none, so each one it found blocks. Null for no Claude review.
  let claudeCount = null;
  if (outcome('claude') === 'reviewed') {
    const ids = new Set(lanes.claude.found ?? []);
    const recorded = findings.filter((f) => f.lane === 'claude' && ids.has(f.id));
    const { claimed_count: claimed, wrote_blocking: wroteBlocking } = lanes.claude.result;
    const found = recorded.length;
    const lost = found < claimed || (wroteBlocking === true && !recorded.some((f) => f.blocking === true));
    claudeCount = { claimed, found, lost };
  }
  return { codexKnown, expected, state, outcome, reason, riskClass, allowedSkip, byDesign, claudeCount };
}

// The first rule that matches, in order. `due` lists findings only while the gate
// waits on their re-check (rule 4), oldest first.
function judge(input, findings, recheckFailed, facts) {
  const head = input.headSha;
  const result = (conclusion, title, due = { claude: [], codex: [] }) => ({ conclusion, title, due });
  if (input.draft) return result(null, 'waiting: draft');
  if (input.callerFilesChanged.length > 0) {
    return result('failure', `needs Jonathan: changes review workflow files (${input.callerFilesChanged.join(', ')})`);
  }
  // Rule 3: a dependency-bot PR passes at once, so a clean one doesn't wait on lanes that
  // get no secrets; on an always-review path, or with a finding open, it goes on.
  const blocking = findings.filter(holds);
  const hits = input.alwaysReviewHit;
  if (input.depBotOnly && hits.length === 0 && blocking.every((f) => f.state === 'closed')) {
    return result('success', 'skipped by design: dependency bot');
  }

  const lanes = input.lanes;
  const { codexKnown, expected, state, outcome, reason, riskClass, allowedSkip, byDesign, claudeCount } = facts;
  // Rule 3b: a skip by design passes only when no changed path is always-review. Decided
  // at once, never pending: a Codex that isn't expected never runs, so waiting for it would
  // wait forever. The path is the PR's, so it is JSON-quoted, as the re-check quotes places:
  // one written as markdown or an instruction stays one quoted string.
  const skipping = LANES.find((lane) => byDesign[lane] !== null);
  if (hits.length > 0 && skipping) {
    const why = `${LANE_NAME[skipping]} skips this pull request (${byDesign[skipping]})`;
    return result('failure', `needs Jonathan: ${why} but ${JSON.stringify(hits[0])} is always-review`);
  }

  // A minor one is sent with the newest reply to it, which its re-check hands back (applyRecheck).
  const due = {};
  for (const lane of LANES) {
    due[lane] = findings.flatMap((f) => {
      const reply = minor(f) ? input.replied?.(f.id) : undefined;
      if (f.lane !== lane || !isDue(f, head, input.samePatch, reply)) return [];
      return [reply === undefined ? f : { ...f, reply }];
    });
  }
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

  // Rule 7: a Claude review found every finding it claims, and one that blocks if it wrote one
  // (laneFacts counts them).
  if (claudeCount?.lost) {
    const { claimed, found } = claudeCount;
    const title =
      found < claimed
        ? `lane error: Claude claimed ${claimed} findings, found ${found}`
        : 'lane error: Claude wrote a finding that blocks, but this run posted none; re-run it';
    return result('failure', title);
  }

  const refused = LANES.find((lane) => outcome(lane) === 'skipped' && !allowedSkip(lane));
  if (refused === 'claude' && reason('claude') === 'docs_only') {
    // Not "re-run it": a re-run repeats the skip.
    const cls = riskClass ?? 'unknown';
    return result('failure', `needs Jonathan: Claude skipped review as docs only, but the change is class ${cls}`);
  }
  if (refused) return result('failure', `lane error: ${LANE_NAME[refused]} skipped (${named(reason(refused))})`);

  // A minor one is its author's to clear, by an answer, also after its fifth re-check.
  const needsYou = blocking.filter((f) => (f.state === 'capped' && !minor(f)) || (f.state === 'open' && f.disputed)).length;
  if (needsYou > 0) {
    return result('failure', `needs Jonathan: ${needsYou} finding(s) disputed or re-checked ${RECHECK_CAP} times`);
  }
  const open = blocking.filter((f) => f.state !== 'closed');
  if (open.length > 0) {
    return result('failure', `open findings: ${open.length}${open.some((f) => f.split) ? ' (re-check split)' : ''}`);
  }

  // A pass that rests on a review of an earlier head with the same patch names that head, and
  // never says the review was of this one.
  const at = (lane) => (lanes[lane].head ?? head).slice(0, 7);
  const carried = LANES.filter((lane) => lanes[lane]?.head !== undefined);
  const skips = LANES.filter((lane) => byDesign[lane] !== null).map((lane) => `${LANE_NAME[lane]}: ${byDesign[lane]}`);
  if (skips.length > 0) {
    const others = carried.map((lane) => `${LANE_NAME[lane]}'s review is of this patch at ${at(lane)}`);
    return result('success', `skipped by design: ${[...skips, ...others].join('; ')}`);
  }
  if (carried.length === 0) return result('success', `clean: both reviews cleared ${head.slice(0, 7)}`);
  return result('success', `clean: both reviews cleared this patch (Claude at ${at('claude')}, Codex at ${at('codex')})`);
}

// A reason as a title shows it: 'no reason' when there is none.
function named(reason) {
  return typeof reason === 'string' && reason !== '' ? reason : 'no reason';
}

// --- the reviews record -----------------------------------------------------------------

// The record a decided result carries (see the header). `conclusion` is the gate's own,
// after the workflow-files rule and before shadow mode. Fail closed: a lane is `reviewed`
// only from a result the rules read as its review of this head, with the run and attempt it
// came from; every other lane is `skipped`, `pending` or `error`, never `reviewed`. Every
// value is one the gate makes or one of a fixed set: a lane's skip reason outside its list is
// `other`.
function reviewsOf(input, facts, conclusion, findings) {
  const head = typeof input.headSha === 'string' && SHA.test(input.headSha) ? input.headSha : null;
  const pr = input.ledger.pr;
  return {
    v: 1,
    pr: Number.isInteger(pr) && pr > 0 ? pr : null,
    head_sha: head,
    mode: input.mode === 'shadow' ? 'shadow' : 'enforce',
    verdict: conclusion === 'success' || conclusion === 'failure' ? conclusion : 'pending',
    risk_class: facts.riskClass,
    // findings that still hold (holds): open, or capped at their fifth re-check
    open_blocking: findings.filter((f) => holds(f) && ['open', 'capped'].includes(f.state)).length,
    lanes: { claude: laneEntry('claude', input, facts, head), codex: laneEntry('codex', input, facts, head) },
  };
}

// One lane in the record, the first of these that fits:
// - error `claimed_not_found`: a Claude review of this head that lost a finding (rule 7's count),
//   whichever rule decided: rule 3's dependency-bot pass comes first;
// - reviewed: a review of this head the rules read (readableResult), from its run and attempt;
// - skipped, not by design: a skip the rules refuse (rule 8, `allowedSkip`), with the lane's
//   reason when its list holds it, else `other`, even where Codex isn't expected, which the
//   gate's own rules count as Codex skipping by design;
// - skipped by design (`by_design`): a skip the rules pass, with its reason;
// - error `expectation_unreadable`: Codex, when whether it is expected can't be read;
// - pending: `not_started` or `running`;
// - error: `run_<conclusion>` for a run that ended other than success (`run_failed` when
//   GitHub names no such conclusion), `no_readable_result`, or `unknown_state`.
// A review whose run, attempt or head the record can't name is error `no_run_binding`: a
// reader binds a review to all three. `head_sha` is the head only beside a result for it.
function laneEntry(lane, input, facts, head) {
  const laneState = input.lanes?.[lane];
  const state = facts.state(lane);
  const outcome = facts.outcome(lane);
  const bound = state === 'done' && isRunNumber(laneState.runId) && isRunNumber(laneState.runAttempt);
  const entry = (status, reason, { byDesign = false, onHead = false } = {}) => ({
    status,
    by_design: byDesign,
    reason,
    state: LANE_STATES.includes(state) ? state : 'other',
    run_id: bound ? laneState.runId : null,
    run_attempt: bound ? laneState.runAttempt : null,
    head_sha: onHead ? head : null,
  });
  if (outcome === 'reviewed') {
    if (lane === 'claude' && facts.claudeCount.lost) {
      return entry('error', 'claimed_not_found', { onHead: true });
    }
    return bound && head !== null ? entry('reviewed', null, { onHead: true }) : entry('error', 'no_run_binding');
  }
  if (outcome === 'skipped' && !facts.allowedSkip(lane)) {
    const said = facts.reason(lane);
    return entry('skipped', SKIP_REASONS[lane].includes(said) ? said : 'other', { onHead: true });
  }
  if (facts.byDesign[lane] !== null) {
    return entry('skipped', reasonOf(facts.byDesign[lane]), { byDesign: true, onHead: outcome === 'skipped' });
  }
  if (lane === 'codex' && !facts.codexKnown) return entry('error', 'expectation_unreadable');
  if (state === 'none') return entry('pending', 'not_started');
  if (state === 'running') return entry('pending', 'running');
  if (state === 'error') {
    const ended = laneState.conclusion;
    return entry('error', RUN_ENDINGS.includes(ended) ? `run_${ended}` : 'run_failed');
  }
  return entry('error', state === 'done' || state === 'unreadable' ? 'no_readable_result' : 'unknown_state');
}

// A reason the record can carry, else `other`.
function reasonOf(reason) {
  return typeof reason === 'string' && REVIEW_REASON.test(reason) ? reason : 'other';
}

// The record in words, for a person reading the check.
function reviewsLine(r) {
  const words = (l) => {
    if (l.status === 'reviewed') return 'reviewed';
    if (l.status === 'skipped') return `${l.by_design ? 'skipped by design' : 'skipped, not allowed'} (${l.reason})`;
    if (l.status === 'pending') return l.reason === 'running' ? 'running' : 'not started';
    return `error (${l.reason})`;
  };
  const on = r.head_sha === null ? 'this head' : r.head_sha.slice(0, 7);
  return escapeSummary(`Reviews on ${on}: Claude ${words(r.lanes.claude)}; Codex ${words(r.lanes.codex)}.`);
}

// The record as a summary ends with it: REVIEWS_MARKER, then its JSON on one line in a json
// fence. The marker's comment, whole on its line, is the one raw `<` and `-->` in a decided
// summary, and it hides only itself. `<`, `>` and `&` in the JSON are written as JSON escapes,
// which JSON.parse reads back, so the record adds no other.
export function writeReviews(r) {
  const json = JSON.stringify(r).replace(/[<>&]/g, (c) => `\\u00${c.charCodeAt(0).toString(16)}`);
  return `${REVIEWS_MARKER}\n\`\`\`json\n${json}\n\`\`\``;
}

// The record in a check run's summary: null when no line is REVIEWS_MARKER (a result the gate
// made itself, a check written before the record, a summary cut before it); no line of text
// the summary quotes is, as each `<` in it is escaped (escapeSummary). It throws on the
// marker line seen twice, one not followed by one JSON line in a json fence, or JSON that is
// not a record of this version. A reader that holds a merge to the record takes all of these
// as no record. It checks the record's own shape only: that it belongs to the check, pull
// request and head the reader holds is the reader's to check.
export function readReviews(summary) {
  const lines = String(summary ?? '').split('\n');
  const at = lines.flatMap((line, i) => (line === REVIEWS_MARKER ? [i] : []));
  if (at.length === 0) return null;
  if (at.length > 1) throw new Error('readReviews: the reviews marker appears more than once');
  const [i] = at;
  if (lines[i + 1] !== '```json' || lines[i + 3] !== '```') {
    throw new Error('readReviews: the reviews marker is not followed by one JSON line in a json fence');
  }
  let r;
  try {
    r = JSON.parse(lines[i + 2]);
  } catch (e) {
    throw new Error(`readReviews: the record's JSON does not parse (${e.message})`);
  }
  const problem = reviewsProblem(r);
  if (problem) throw new Error(`readReviews: ${problem}`);
  return r;
}

const REVIEWS_KEYS = ['v', 'pr', 'head_sha', 'mode', 'verdict', 'risk_class', 'open_blocking', 'lanes'];
const LANE_KEYS = ['status', 'by_design', 'reason', 'state', 'run_id', 'run_attempt', 'head_sha'];

function reviewsProblem(r) {
  if (!hasKeys(r, REVIEWS_KEYS)) return 'the record is not an object with the fields of version 1';
  if (r.v !== 1) return `unknown record version ${JSON.stringify(r.v)}`;
  if (r.pr !== null && !(Number.isInteger(r.pr) && r.pr > 0)) return 'pr';
  if (r.head_sha !== null && !(typeof r.head_sha === 'string' && SHA.test(r.head_sha))) return 'head_sha';
  if (!['enforce', 'shadow'].includes(r.mode)) return 'mode';
  if (!['success', 'failure', 'pending'].includes(r.verdict)) return 'verdict';
  if (r.risk_class !== null && !CLASSES.includes(r.risk_class)) return 'risk_class';
  if (!Number.isInteger(r.open_blocking) || r.open_blocking < 0) return 'open_blocking';
  if (!hasKeys(r.lanes, LANES)) return 'lanes';
  for (const lane of LANES) {
    const problem = laneProblem(r.lanes[lane], r.head_sha);
    if (problem) return `${lane}: ${problem}`;
  }
  return null;
}

// A lane entry as laneEntry writes one: run ids only for a done lane, a head only the record's
// own, and a review only with its run, attempt and head.
function laneProblem(l, head) {
  if (!hasKeys(l, LANE_KEYS)) return 'not a lane entry of version 1';
  if (!REVIEW_STATUSES.includes(l.status)) return 'status';
  if (typeof l.by_design !== 'boolean' || (l.by_design && l.status !== 'skipped')) return 'by_design';
  const reasonOk = l.status === 'reviewed' ? l.reason === null : typeof l.reason === 'string' && REVIEW_REASON.test(l.reason);
  if (!reasonOk) return 'reason';
  if (![...LANE_STATES, 'other'].includes(l.state)) return 'state';
  if ((l.run_id === null) !== (l.run_attempt === null)) return 'run_id and run_attempt';
  for (const key of ['run_id', 'run_attempt']) if (l[key] !== null && !isRunNumber(l[key])) return key;
  if (l.run_id !== null && l.state !== 'done') return 'run_id';
  if (l.head_sha !== null && l.head_sha !== head) return 'head_sha';
  if (l.status === 'reviewed' && (l.state !== 'done' || l.run_id === null || l.head_sha === null)) {
    return 'a review without its run or head';
  }
  return null;
}

// A plain object with exactly these keys.
function hasKeys(o, keys) {
  return (
    !!o &&
    typeof o === 'object' &&
    !Array.isArray(o) &&
    Object.keys(o).length === keys.length &&
    keys.every((k) => Object.hasOwn(o, k))
  );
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

// Text a check run's summary quotes, with each `\` and `<` escaped by a backslash, in one pass,
// so that no `<` in it is raw: a backslash before one would escape the added one instead. That
// keeps quoted text from making the reviews record's marker line, which starts with `<`
// (REVIEWS_MARKER), and, in Markdown, from opening an HTML tag or comment that hides the rest of
// the summary, but for one in a bare web address: GitHub takes the backslash into its link. So
// what a decided summary quotes goes in a code span as well (code), where both show. The
// summaries review-gate.mjs makes itself (own) have this alone.
export function escapeSummary(text) {
  return text.replace(/[\\<]/g, '\\$&');
}

// The title, the reviews record in words, a line for each review carried from an earlier head, a
// count of the findings by severity, then a table of them: blocking ones still open first, each with
// its explanation, if any, and the line that accepts it, then accepted and answered ones, then
// advisory ones, then closed ones with their commit and evidence; then how a minor one goes and how
// to accept one; last, the record whole (writeReviews). At most SUMMARY_ROWS rows, each cell cut, so the summary stays under the check-run
// output limit unless nearly that many rows have cells full of multi-byte text, or the title is very
// long; a summary review-gate.mjs still has to cut loses the record, which a reader then takes as
// none. The title goes in a code span as a cell does, uncut, for the path it can hold. The title
// itself (output.title) stays as written.
function summarize(title, findings, reviews, carried) {
  const heading = code(oneLine(title, Infinity));
  const record = `\n\n${writeReviews(reviews)}`;
  const onHead = [reviewsLine(reviews), ...carried].join('\n\n');
  if (findings.length === 0) return `${heading}\n\n${onHead}\n\nNo findings recorded on this PR.${record}`;
  const rank = (f) => (!f.blocking ? 2 : f.state === 'closed' ? 3 : holds(f) ? 0 : 1);
  const rows = [...findings].sort((a, b) => rank(a) - rank(b));
  const count = (prio) => findings.filter((f) => f.prio === prio).length;
  const counts = [0, 1, 2, 3].map((prio) => `${count(prio)} P${prio}`).join(', ');
  const lines = [
    heading,
    '',
    onHead,
    '',
    `Findings by severity: ${counts}, ${count(null)} with none.`,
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
      cell(oneLine(f.text.split('\n').map((line) => line.trim()).find(Boolean) ?? '', 160) + why(f), Infinity),
      lastCell(f),
    ];
    lines.push(`| ${cells.join(' | ')} |`);
  }
  if (rows.length > SUMMARY_ROWS) lines.push('', `${rows.length - SUMMARY_ROWS} more finding(s) are in the ledger.`);
  if (rows.some((f) => held(f) && minor(f))) {
    lines.push(
      '',
      "A P2 from Codex goes once its author answers it in a comment on the pull request: why it is wrong, or a link to the tracked issue that takes it up. Agreeing with it but leaving it as it is does not. The gate's next run reads the comment: as a rule within three hours, or at once after an edit to the pull request's description."
    );
  }
  if (rows.some(held)) {
    lines.push(
      '',
      `To let one finding go, ${OWNER} posts the line that ends its row as a comment on the pull request, with nothing before it and, if wanted, a reason after it. An edited or hidden comment, or one an app posts for him, doesn't count. The gate's next run reads it: as a rule within three hours, or at once after an edit to the pull request's description. Deleting the comment takes it back from the gate's next run on; a pass stands until then.`
    );
  }
  return `${lines.join('\n')}${record}`;
}

// Whether a finding still holds the pull request.
function held(f) {
  return holds(f) && f.state !== 'closed';
}

// What a held finding's row says after its first line, as its owner decides from the row whether to
// accept it: how Codex explains it, which alone can be why it blocks (isTestRequest); for one made
// from what a review shows besides its list (codexFindings), that the row can't say what.
function why(f) {
  if (!held(f)) return '';
  if (f.id.endsWith(':v')) return ' — why: its review may tell of a problem that no other row names, so read it whole before accepting this';
  const said = oneLine(f.detail ?? '', 160);
  return said && ` — why: ${said}`;
}

// The last cell of a finding's row: the line that accepts one still held, offered only for an id
// shaped like the gate's own, so no other text goes in unescaped; for an accepted one, the
// comment that let it go and why (the ledger has when); a closed one's evidence.
function lastCell(f) {
  if (held(f)) return /^[a-z]+:[\w.:]+$/.test(f.id) ? `\`/accept-finding ${f.id} ${fingerprint(f)}\`` : '';
  if (f.blocking && f.accepted && f.state !== 'closed') return cell(`comment ${f.accepted.comment}: ${f.accepted.reason || 'no reason given'}`, 160);
  return cell(f.evidence ?? '', 160);
}

function stateText(f) {
  if (!f.blocking) return 'advisory';
  if (f.state === 'closed') return `closed at ${(f.closed_head ?? '').slice(0, 7)}`;
  if (f.accepted) return `accepted by ${f.accepted.by}`;
  const counted = f.rechecks > 0 && `re-checked ${f.rechecks}`;
  if (answered(f)) return ['answered', counted].filter(Boolean).join(', ');
  if (f.state === 'capped') return `capped after ${f.rechecks} re-checks`;
  const notes = [counted, f.split && 'split', f.disputed && 'disputed'];
  return ['open', ...notes.filter(Boolean)].join(', ');
}

// One table cell of quoted text, on one line, cut. A `|` in it must not split the row.
function cell(text, limit) {
  return code(oneLine(text, limit)).replace(/\|/g, '\\|');
}

// A line that accepts a finding, quoted plainly, loses its slash: it can't be copied for the
// row's own and let another finding go in this one's place.
function oneLine(text, limit) {
  return clip(text.replace(/\s+/g, ' ').trim().replace(/\/+(?=accept-finding )/gi, ''), limit);
}

// Quoted text in a code span, where GitHub reads no Markdown, entity, address, math or tag, any
// of which could show such a line without spelling it here, or hide the rest of the summary. It
// shows as written, but for escapeSummary's backslashes. A span ends at the first run of
// backticks as long as its own, so its is one the text doesn't have; GitHub takes none over 80,
// which only a path in a title could need, and that one's backticks become quotes.
function code(line) {
  if (line === '') return '';
  const runs = new Set(line.match(/`+/g));
  let fence = '`';
  while (runs.has(fence)) fence += '`';
  return fence.length > 80 ? code(line.replace(/`/g, "'")) : `${fence} ${escapeSummary(line)} ${fence}`;
}

// --- the rules file ---------------------------------------------------------------------

// What a .github/risk-paths.yml means to the gate, judged as classify.mjs judges the file.
// The caller passes yaml's parseDocument, so this file imports no package.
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
