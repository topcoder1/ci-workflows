// Codex verdict gate. Classifies the verdict text produced by
// codex-review.yml and, when the caller opts in, FAILS the job on a
// regression instead of merely commenting it.
//
// Why this exists: codex-review.yml has always posted Codex's verdict as a
// PR comment and exited 0 regardless of what the verdict said (its only
// `exit 1` is the 3000-file cost gate). A green check plus a comment nobody
// re-reads is not a gate. On two pull requests of a fleet repo — both on
// 2026-07-27 — Codex reported a missing-test regression on each PR and both
// merged with the finding unaddressed.
//
// Opt-in by design: callers pass `fail_on_regression: true`. The default is
// false, so the reusable's existing consumers keep today's advisory
// behavior. Many Codex findings are advisories that get correctly declined,
// so blocking-by-default would be wrong.
//
// Secondary effect worth knowing when you opt in: claude-author-automerge.yml
// treats a SUCCESS conclusion on the configured `codex_check_name` as a
// bypass of the risk-tier manual-merge gate (Option B). It requires an
// explicit success, so a job that fails here also withdraws that bypass —
// a regression can no longer read as "second-model reviewed".
//
// Inputs (from env):
//   VERDICT_FILE        path to the extracted verdict (default /tmp/codex.verdict)
//   FAIL_ON_REGRESSION  "true" to enforce; anything else reports only
//   STRICT_FINDINGS     "true" to also count the automerge findings gate's
//                       severity signals as findings (see below); default off
//   VERDICT_ONE_COPY    "true" when the verdict holds Codex's answer once, as
//                       codex-review.yml has handed it over since December
//                       2026; it sets QUIET's size cap. Default off: older
//                       YAML handed the answer over twice
//   GITHUB_OUTPUT       (optional) — verdict_state=clean|regression|no_verdict,
//                       quiet=true|false (see QUIET below) and
//                       trailer=clean|regression, empty when the last line is
//                       no `VERDICT:` trailer. codex-review.yml publishes a
//                       review to the review gate only with a trailer.
//   GITHUB_STEP_SUMMARY (optional) — append markdown summary
//
// Exit code: 1 only when FAIL_ON_REGRESSION=true AND the verdict is not
// clean. Report-only mode always exits 0.

import { readFileSync, existsSync, appendFileSync } from 'node:fs';

const verdictFile = process.env.VERDICT_FILE || '/tmp/codex.verdict';
const enforce = (process.env.FAIL_ON_REGRESSION || '').trim().toLowerCase() === 'true';
const strict = (process.env.STRICT_FINDINGS || '').trim().toLowerCase() === 'true';

// A missing file means the review step never wrote a verdict. It reads as
// the empty string, which lands in `no_verdict` below — fail closed under
// enforcement rather than silently passing a review that did not happen.
const raw = existsSync(verdictFile) ? readFileSync(verdictFile, 'utf8') : '';

// Normalize for matching only; `raw` is still what gets reported. Markdown
// emphasis is stripped because Codex sometimes bolds its verdict line, which
// would otherwise break the `regression:` anchor.
const text = raw
  .replace(/[`*_]/g, ' ')
  .replace(/\s+/g, ' ')
  .trim()
  .toLowerCase();

// Codex is instructed to answer in one of three shapes:
//   no regressions found
//   regression: <file:line> - <one sentence>
//   regression: <file:line> - <one>; regression: <file:line> - <two>
// Multi-finding verdicts are semicolon-separated, so split findings on `;`.
const NON_FINDING = /^(none|nothing|n\/a|na|no)\b/;
const findings = [...text.matchAll(/\bregression\s*:\s*([^;]*)/g)]
  .map((m) => m[1].trim())
  .filter(Boolean)
  // "regression: none" is Codex answering in the finding shape but reporting
  // nothing. Counting it would block a clean PR.
  .filter((d) => !NON_FINDING.test(d));

// The prompt asks the response to end with `VERDICT: CLEAN` or
// `VERDICT: REGRESSION`. When it complies, that line is used. It often does
// not — see the measured note on the state decision below.
//
// Requiring a recognizable CLEAN phrase instead was tried and is worse: Codex
// phrases "nothing found" freely ("no regressions found", "No actionable
// regressions were identified", and one verdict that just described the diff
// approvingly with no negative-finding phrase at all), so the rule reddened
// clean PRs.
// It must be the FINAL non-empty line, because that is what the prompt asks
// for. Accepting the marker anywhere would let trailing prose slip past it:
// "VERDICT: CLEAN" followed by "Also, the new branch has no test." would read
// clean, which is the same off-format-finding hole in a new costume. A marker
// that is not last means the response did not follow the contract, so it
// falls through to no_verdict below and fails closed. (Codex review round 2.)
//
// Scanned against markdown-stripped text that still has its line structure —
// `text` above collapsed newlines for the finding scan, which would defeat a
// line anchor.
// DELIBERATELY NOT trimming trailing CLI telemetry here. codex-review.yml
// takes the verdict from Codex's stdout, which holds the final answer alone
// (until December 2026 it cut the merged streams after the last `codex`
// marker), so anything the CLI printed there below the model's answer would
// become the final line, and
// three successive attempts to filter that out were each shown to swallow a
// real finding instead — "Usage: the token refresh path has no test.",
// "Tokens used: 1 token can authorize every tenant". Every such filter is a
// hole in the strict final-line rule, which is the actual security property.
//
// It was defending a footer that does not exist: codex-cli 0.145.0 prints
// nothing after the response (verified against real output 2026-07-27), and
// 0.158.0 and 0.177.4 write their log lines to stderr, never to stdout.
//
// If a future CLI does add one, the trailer stops being last, the gate reports
// no_verdict, and enforcing repos go RED. That is loud, immediately
// diagnosable, and fixed by one narrow filter written against the actual
// footer format. The alternative — a speculative filter that silently eats a
// finding — fails in the direction this gate exists to prevent. Do not re-add
// one without a real footer sample to match against.
const contentLines = raw
  .replace(/[`*_]/g, ' ')
  .split('\n')
  .map((l) => l.trim())
  .filter((l) => l !== '');
const lastLine = contentLines.length ? contentLines[contentLines.length - 1] : '';
const trailerMatch = lastLine.match(/^verdict:\s*(clean|regression)\s*\.?$/i);
const trailer = trailerMatch ? trailerMatch[1].toLowerCase() : null;

// codex-review.yml writes this exact sentinel when Codex's answer comes back
// empty (its awk extraction did, before December 2026).
const NO_VERDICT_SENTINEL = /codex produced no parseable verdict/;

// Codex's own text in place of a review. codex-cli 0.158.0 and 0.177.4 answer with one
// of these fixed texts when its review produced nothing, and the turn around
// it still completes, so the CLI can exit 0 with that text as its whole
// answer (codex-rs/core/src/tasks/review.rs, exit_review_mode):
//   - the interrupted notice, when its review task ends without a review:
//     the task failed to start, aborted, its events stopped, or it
//     completed with no message or an empty one;
//   - the fallback (codex-rs/protocol/src/review_format.rs), when the reply
//     held Codex's review JSON with no explanation and no findings. Codex
//     renders only the JSON, dropping its overall-correctness field and any
//     text the model wrote around it, so the text vouches for nothing.
// codex-review.yml pins the CLI, and a bump re-checks these words. Matched
// on Codex's exact words as a whole line: a review that mentions an
// interruption in its own prose, or quotes a notice inside a sentence,
// classifies as before. Not the whole verdict: codex-review.yml before
// December 2026 handed the answer over twice, with the CLI's own lines
// between the copies, and those versions fetch this script from main, whatever
// commit a caller pins. Not only the first line either: a CLI that prints a
// line before the text must not turn a review that never happened into a pass.
// Accepted cost: a review with no finding that quotes a notice on a line of
// its own reads no_verdict. Where a caller enforces, that fails the check, and a
// re-run clears it only if Codex answers differently.
const NO_REVIEW_NOTICES = new Set([
  'review was interrupted. please re-run /review and wait for it to complete.',
  'reviewer failed to output a response.',
]);
const noReviewNotice = contentLines.some((l) =>
  NO_REVIEW_NOTICES.has(l.replace(/\s+/g, ' ').toLowerCase())
);

// STRICT_FINDINGS — used ONLY by codex-review.yml's comment step, when the
// findings-DELIVERY comment could not be posted. The default signals above
// accept residual misses explicitly because "the review comment still puts
// it in front of a human"; in the lost-comment branch there is no comment
// and no human, and the gate that would have read the comment —
// claude-author-automerge's unaddressed-findings.sh, fetched from this repo
// at merge-decision time — admits a WIDER finding alphabet (its FINDING_RE /
// SEVERITY_RE). So a verdict may not be degraded to "provenance only" unless
// it is findings-free by THAT alphabet too.
//
// These are a deliberate OVER-approximation of the gate's signals: the bare
// P[012] token subsumes every label-position and contrast-conjunction clause
// in SEVERITY_RE, `flagged N issue` covers both spellings, and VERDICT:
// REGRESSION counts anywhere (the gate matches it unanchored; the default
// trailer rule reads only the final line). Over-matching is the SAFE
// direction here: it merely restores the pre-#169 red on a lost comment,
// while an under-match is the #165 fail-open. Parity with the gate is
// pinned by the corpus sweep in selftest/test_codex_verdict_gate.sh, which
// evaluates the gate's own shipped regexes through jq exactly as it applies
// them.
//
// Tested against the RAW verdict, like the gate's severity signals. RAW
// matters for the marker: the normalized `text` strips underscores, which
// turns `no_helpers/util.py` into a none/na-shaped non-path and defeats the
// content test below (found by the parity sweep).
//
// The marker signal exists because the finding scan above DROPS
// `regression:` matches whose description opens with a none/na/no word —
// but a PATH can open that way too (`na/foo.py:3`, `no_helpers/util.py:7`),
// and the gate's canon pass strips bullets, checkboxes, quotes and numbered
// lists before its own marker test, so it admits those behind any prefix.
// This spelling is `\b`-anchored instead of porting either prefix chain —
// prefix-agnostic by construction, strictly wider than both (safe
// direction). The content lookaheads are the gate's own: a path segment
// (`/` or `.ext`) or a `file:line`, never bare `n/a`; `regression: none`
// has no path-shaped target and stays clean.
const STRICT_SIGNALS = [
  { name: 'P[012] severity token', re: /\bp[012]\b/i },
  // The gate's own form (FINDING_RE): up to 60 non-sentence-ending
  // characters between the count and "issue", so "Flagged 3 confirmed
  // issues inline" is a finding to it — and was clean here until Codex
  // pre-review round 5 on WS2 step 3 found the gap.
  { name: 'flagged-N-issues summary', re: /flagged [0-9]+[^.!?\n]{0,60}? issue/i },
  { name: 'VERDICT: REGRESSION (anywhere)', re: /verdict:\s*regression/i },
  {
    name: 'regression marker (path-shaped target)',
    // Not `\b`-anchored: decoration can be GLUED to the word
    // (`__regression__:`), and underscore is a word character, so a \b
    // never forms there — while the gate's canon strips the decoration and
    // admits it (Codex pre-review round 6). Anchor on start-or-non-alnum
    // plus the canon's own decoration alphabet instead.
    re: /(^|[^a-z0-9])[*_`"'(\[<“”‘’]*regression[*_`]*\s*:\s*[ \t*_`"'(\[<“”‘’]*(?!n\/a\b)(?=[^\s`]*(\/|\.[A-Za-z])|[A-Za-z_][A-Za-z0-9_.@+-]*:[0-9])/i,
  },
];
const strictHits = strict
  ? STRICT_SIGNALS.filter((s) => s.re.test(raw)).map((s) => s.name)
  : [];

// THE TRAILER IS A BONUS SIGNAL, NOT A REQUIREMENT — and that is a measured
// decision, not a preference. An earlier revision required it and failed the
// first real PR it ran on, in the same repo, 2026-07-28T04:57Z. The
// prompt asking for the trailer was verifiably in that run's log, and
// gpt-5.6-sol at reasoning=low answered "No regressions found in the
// requested coverage, state-mutation, or contract-drift axes." with no
// trailer. The gate logged `state=no_verdict; enforcing=true` and reddened a
// clean PR.
//
// So compliance cannot be assumed, and the failure signals are the ones that
// have actually proven reliable:
//
//   - `regression:` findings. Three for three on real findings.
//   - an explicit `VERDICT: REGRESSION` trailer, when the model does comply.
//   - no output at all, which means the review did not happen.
//   - Codex's own text in place of a review that never finished or came
//     back empty, which says so.
//
// Residual risk, accepted and documented: a finding phrased outside BOTH
// forms is missed. That is a miss, and the review comment still puts it in
// front of a human. The alternative failure — blocking correct work — is
// what gets a gate switched off, and then nothing is reviewed at all.
let state;
if (findings.length > 0 || trailer === 'regression' || strictHits.length > 0) {
  // Findings outrank a CLEAN trailer: the trailer may not retract its own
  // evidence. Strict-mode signals count as findings by the same rule, and
  // findings outrank Codex's no-review text too, which keeps a finding beside
  // it out of the lost-comment branch's exit 0 on no_verdict.
  state = 'regression';
} else if (text === '' || NO_VERDICT_SENTINEL.test(text) || noReviewNotice) {
  // A review that produced nothing must never read as "nothing found", and
  // Codex's no-review text says the same in words.
  state = 'no_verdict';
} else {
  state = 'clean';
  if (!trailer) {
    // Not fatal, but worth surfacing: report-only callers make the fleet-wide
    // compliance rate visible here, which is what would justify requiring the
    // trailer later.
    console.log(
      '::warning::Codex answered without the `VERDICT:` trailer the prompt ' +
        'asks for. Treated as clean because it reported no findings.'
    );
  }
}

// QUIET — may codex-review.yml leave this verdict off the PR? (WS2 step 3,
// 2026-10-02.) Every new PR comment notifies the PR's watchers, and since
// WS2 step 1 the automerge gate waits for this lane's check run itself
// wherever the caller grants `checks: read`, so an all-clear comment no
// longer carries anything a gate needs.
//
// `clean` above is the ABSENCE of finding signals, and the state comment
// accepts its misses because "the review comment still puts it in front of a
// human". Silence removes that human, so it needs POSITIVE evidence, all of:
//   - at most QUIET_MAX_BYTES of verdict;
//   - state clean, with the strict signals applied whatever STRICT_FINDINGS
//     says. It overlaps the token and line rules below, and the overlap is
//     load-bearing: it caught `regression *:` before the token rule did
//     (independent review), so keep it;
//   - no P0-P3 token, however separated ("P3", "P 2", "P-1", "P#0"): a P3
//     is a finding the gate lets through, not an all-clear, and strict mode
//     counts only P0-P2;
//   - no `regression:` token at all: an all-clear never needs the finding
//     shape, and the strict marker test stops at a backtick the gate's
//     normalized form admits (independent review);
//   - EVERY non-empty line is the `VERDICT: CLEAN` trailer or itself an
//     all-clear (ALL_CLEAR), so a finding on a line of its own — `[high]`,
//     `BLOCKER:`, `1. …`, `Contract drift: …` — posts (independent review);
//     and no line break the line split cannot see (a lone CR, U+2028/9,
//     NEL, VT, FF), which would join a finding onto an all-clear line;
//   - no caveat word, including the prompt's own finding wording ("never
//     asserted", "isn't covered", "stale", "inconsistent"), and no word
//     saying the review itself fell short ("unable", "didn't inspect", "no
//     access", "nothing to review", ...): Codex has written "no regressions
//     found" over a review that never read the diff (see the sandbox note in
//     codex-review.yml), so an all-clear beside one is not evidence.
// Codex pre-review rounds 2-6 and the independent review each found a
// phrasing the lists missed; the line rule and the byte cap are the
// structural answer, and every miss fails toward posting.
//
// Measured on 220 real verdicts (90 PRs in five repos, 09-15..10-02): 84 are
// quiet, all of them all-clears; every strict-clean verdict carrying a P3, a
// "lacks an assertion" or a line that is not itself an all-clear posts.
//
// Residual, accepted: a short all-clear LINE that also carries a finding in
// words none of the lists know ("No regressions found; the cron line is
// unguarded.") is quiet. codex-review.yml still prints it to the run log and
// the step summary, and the automerge gate reads it as clean either way.
const P_TOKEN = /\bp[\s.#-]?[0-3]\b/i;
// What the findings scan admits after normalization: whitespace or
// decoration between the word and the colon ("regression *:").
const REGRESSION_TOKEN = /regression[\s*_`]*:/i;
// A CR at the very end joins nothing, so only a CR with text after it counts.
const HIDDEN_LINE_BREAK = /\r(?!\n|$)|[\u2028\u2029\u0085\v\f]/;
// The all-clear must COMPLETE as one: "no regression(s) / issues /
// findings", optionally "were/was/is/are", then "found / identified /
// detected / reported / evident". A bare "no regression" also opens the
// missing-test finding the prompt asks for ("No regression test covers the
// new retry branch."), so it is not evidence (Codex pre-review round 4).
const ALL_CLEAR =
  /\bno (?:actionable |new |functional )?(?:regressions?|issues|findings)\b(?:\s+(?:were|was|is|are))?\s+(?:found|identified|detected|reported|evident)\b/i;
const CLEAN_TRAILER_LINE = /^verdict:\s*clean\s*\.?$/i;
const CAVEAT = new RegExp(
  [
    "\\b(?:but|however|although|though|except|missing|lacks?|lacking|no (?:automated |direct |dedicated )?tests?|not (?:covered|tested|asserted|exercised)|untested|unasserted|should|consider|could|might|suggest|recommend|nit)\\b|review comment|- \\[",
    // the prompt's own finding wording, and severity words (independent
    // review): "is never asserted", "has no assertion", "isn't covered by any
    // test", "the JSDoc is now stale", "BLOCKER", "[high]"
    "\\bnever\\b|\\bno assertions?\\b|\\bnothing (?:asserts?|tests?|covers?|exercises?)\\b|\\b(?:does|do|did)n['’]t (?:assert|test|cover|exercise)\\b|\\((?:high|medium|low|critical)\\)|\\b(?:is|are|was|were)n['’]t (?:covered|tested|asserted|exercised)\\b|\\bstale\\b|\\bstill documents?\\b|\\bout of date\\b|\\binconsistent\\b|\\bblocker\\b|\\btodo\\b|\\bseverity\\b|\\bpriority\\b|\\[(?:high|medium|low)\\]",
  ].join('|'),
  'i'
);
const SHORTFALL = new RegExp(
  [
    // the review fell short, in so many words
    "\\b(?:unable|cannot|can['’]t|couldn['’]t|incomplete|partial(?:ly)?|unavailable|denied|permissions?|sandbox(?:ed)?|fail(?:ed|ure|ing|s)?|errors?|skip(?:ped|s)?|timed? out|time-?out)\\b",
    // a negated auxiliary, spelled out or contracted (either apostrophe),
    // before a verb of reviewing: "didn't inspect", "wasn’t able",
    // "haven't reviewed", "could not access" (Codex pre-review round 3),
    // and the perfect tense, "haven't been able" (round 5)
    "\\b(?:did|was|were|could|would|have|has|had|is|are)(?:n['’]t| not)(?: been)? (?:able|available|accessible|given|allowed|have|get|got|gain(?:ed)?|obtain(?:ed)?|run|read|inspect(?:ed)?|access(?:ed)?|review(?:ed)?|verif(?:y|ied)|see|seen|open(?:ed)?|load(?:ed)?|fetch(?:ed)?|check(?:ed)?|examine(?:d)?|reach(?:ed)?)\\b",
    "\\bnot (?:able|available|accessible|run|read|inspect(?:ed)?|access(?:ed)?|review(?:ed)?|verif(?:y|ied))\\b",
    // having no access, however it is said: "no access", "without access",
    // "lacked read access", "didn't have access" (Codex pre-review round 6)
    "\\b(?:no|without|lack(?:ed|s|ing)?)(?: \\w+){0,2} access\\b",
    // nothing to review: "no changes relative to origin/main", "empty diff"
    // (independent review)
    "\\bno (?:changes|diff)\\b|\\bempty diff\\b|\\bnothing to review\\b",
  ].join('|'),
  'i'
);
// A structural backstop beside the word lists: an all-clear is short. All
// quiet corpus verdicts are at most 397 bytes, the CLI's doubled summary
// included, while the posted ones run to 2,095; above the cap a verdict
// posts, so a finding phrased in words no list anticipates has at most a
// few sentences to hide in. That cap, 600 bytes, was measured on verdicts
// that held Codex's answer twice, as every codex-review.yml before December
// 2026 cut it; for one copy the same room is 300 bytes. codex-review.yml says
// it hands over one copy with VERDICT_ONE_COPY=true. Those older versions fetch
// this script from main, whatever commit a caller pins, and never set the flag,
// so they keep the cap it was measured with.
// Replayed on the 125 comments Codex posted Dec 7-10, 2026, one copy at 300
// decides as the doubled copy did at 600, except 7 short all-clears that
// posted only for the log lines Codex wrote between the copies ("failed to
// record rollout items").
const oneCopy = (process.env.VERDICT_ONE_COPY || '').trim().toLowerCase() === 'true';
const QUIET_MAX_BYTES = oneCopy ? 300 : 600;
const everyLineClears =
  contentLines.length > 0 &&
  contentLines.every((l) => CLEAN_TRAILER_LINE.test(l) || ALL_CLEAR.test(l));
const quiet =
  Buffer.byteLength(raw, 'utf8') <= QUIET_MAX_BYTES &&
  state === 'clean' &&
  !STRICT_SIGNALS.some((s) => s.re.test(raw)) &&
  !P_TOKEN.test(raw) &&
  !REGRESSION_TOKEN.test(raw) &&
  !HIDDEN_LINE_BREAK.test(raw) &&
  everyLineClears &&
  !CAVEAT.test(raw) &&
  !SHORTFALL.test(raw);

const summary = {
  clean: 'Codex reported no regressions.',
  regression:
    `Codex reported ${findings.length} regression(s)` +
    (strictHits.length
      ? `; ${strictHits.length} strict-mode severity signal(s) present`
      : '') +
    '.',
  no_verdict:
    'Codex produced no verdict — the review did not happen, did not finish or came back empty, so nothing is vouched for.'
}[state];

if (process.env.GITHUB_OUTPUT) {
  appendFileSync(process.env.GITHUB_OUTPUT, `verdict_state=${state}\n`);
  appendFileSync(process.env.GITHUB_OUTPUT, `quiet=${quiet}\n`);
  appendFileSync(process.env.GITHUB_OUTPUT, `trailer=${trailer ?? ''}\n`);
}
if (process.env.GITHUB_STEP_SUMMARY) {
  appendFileSync(
    process.env.GITHUB_STEP_SUMMARY,
    `### Codex verdict gate\n\n- State: \`${state}\`\n- Enforcing: \`${enforce}\`\n- ${summary}\n`
  );
}

console.log(`Verdict: state=${state}; enforcing=${enforce}; ${summary}`);
// A finding is the model's text, printed in codex-review.yml's comment job,
// which holds the write token. The runner reads the legacy `##[name]` command
// anywhere in a line, so it is broken here; `text` has no line breaks left,
// so no `::` command can start a line.
for (const f of findings) console.log(`  - regression: ${f.replace(/##\[/g, '#?[')}`);
for (const s of strictHits) console.log(`  - strict signal: ${s}`);

if (enforce && state !== 'clean') {
  const hint =
    state === 'regression'
      ? 'Address the finding, or reply on the PR explaining why it is declined and re-run all jobs of this run (where Codex runs in a job of its own, re-running only the failed job reuses the same review).'
      : 'The review produced no verdict — re-run all jobs of this run (where Codex runs in a job of its own, re-running only the failed job reuses the same review), and check the workflow logs if it keeps coming back empty or interrupted.';
  console.log(`::error::Codex review did not come back clean (${state}). ${hint}`);
  process.exit(1);
}
