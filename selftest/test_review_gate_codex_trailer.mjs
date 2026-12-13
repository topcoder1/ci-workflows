// The review gate reads a Codex review only when it ends in the VERDICT trailer
// codex-verdict.mjs reads (review-gate-core.mjs, rule 6). This holds the gate to that
// script's own reading, case by case: it collects every verdict text
// selftest/test_codex_verdict_gate.sh feeds codex-verdict.mjs, has codex-verdict.mjs read
// each, and requires the gate to read exactly those it reads as clean or regression from
// their trailer. A gate narrower than the script would hold a review the lane counted; a
// wider one would count a review that gave no verdict.
//
// The texts are read from the selftest when this runs and never kept: some replay real
// reviews. codex-verdict.mjs, which this never changes, runs as its own code in a child
// node process, once per text, as a fresh copy of the module each time: one process
// instead of hundreds keeps this file fast where starting node is slow.
//
// Run: node --test selftest/test_review_gate_codex_trailer.mjs
// (selftest/test_review_gate_node.py runs it under pytest.)

import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

import { decide } from '../.github/scripts/review-gate-core.mjs';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const CODEX_VERDICT = join(ROOT, '.github/scripts/codex-verdict.mjs');
const SELFTEST = join(ROOT, 'selftest/test_codex_verdict_gate.sh');
const B = 'b'.repeat(40);
const LANE_ERROR = 'lane error: Codex left no readable result; re-run it';
const NO_TRAILER_WARNING = '::warning::Codex answered without the `VERDICT:` trailer';

// Every text the selftest writes for codex-verdict.mjs: the selftest runs with each
// `node "$script"` replaced by a copy of its verdict file, so nothing else runs.
function selftestTexts() {
  const work = mkdtempSync(join(tmpdir(), 'review-gate-trailer-'));
  const seen = join(work, 'seen');
  mkdirSync(seen);
  // the selftest's parity sweep reads the automerge detector's patterns from here
  mkdirSync(join(work, '.github', 'scripts'), { recursive: true });
  copyFileSync(join(ROOT, '.github/scripts/unaddressed-findings.sh'), join(work, '.github/scripts/unaddressed-findings.sh'));
  const source = readFileSync(SELFTEST, 'utf8');
  const runs = source.split('node "$script"').length - 1;
  assert.ok(runs >= 4, `the selftest runs codex-verdict.mjs as node "$script" ${runs} times; expected at least 4`);
  const record = 'record_verdict() { if [ -f "${VERDICT_FILE:-}" ]; then cp "$VERDICT_FILE" "$(mktemp "$SEEN/v.XXXXXX")"; fi; }\n';
  const copy = join(work, 'selftest.sh');
  writeFileSync(copy, record + source.replaceAll('node "$script"', 'record_verdict'));
  // its checks fail, as no verdict comes back: only the texts matter
  spawnSync('bash', [copy], { cwd: work, env: { ...process.env, SEEN: seen }, stdio: 'ignore', timeout: 120_000 });
  return [...new Set(readdirSync(seen).map((f) => readFileSync(join(seen, f), 'utf8')))];
}

// What codex-verdict.mjs makes of each text, as the lane runs it: report-only, no strict
// signals. A fresh copy of the module per text, each with its own verdict file.
function readByCodexVerdict(texts) {
  const work = mkdtempSync(join(tmpdir(), 'review-gate-verdict-'));
  const cases = join(work, 'cases.json');
  writeFileSync(cases, JSON.stringify(texts));
  const driver = join(work, 'driver.mjs');
  writeFileSync(
    driver,
    `import { readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const [script, cases, dir] = process.argv.slice(2);
const log = console.log;
const out = [];
for (const [i, text] of JSON.parse(readFileSync(cases, 'utf8')).entries()) {
  const file = dir + '/verdict-' + i;
  writeFileSync(file, text);
  process.env.VERDICT_FILE = file;
  const lines = [];
  console.log = (...parts) => lines.push(parts.join(' '));
  try {
    await import(pathToFileURL(script).href + '?case=' + i);
  } finally {
    console.log = log;
  }
  out.push(lines);
}
process.stdout.write(JSON.stringify(out));
`
  );
  const raw = execFileSync(process.execPath, [driver, CODEX_VERDICT, cases, work], {
    env: { PATH: process.env.PATH },
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
    maxBuffer: 1 << 28,
  });
  return JSON.parse(raw).map((lines, i) => {
    const said = lines.map((l) => l.match(/^Verdict: state=(\w+); enforcing=false; (.*)$/)).find(Boolean);
    assert.ok(said, `codex-verdict.mjs printed no verdict line for ${JSON.stringify(texts[i])}: ${JSON.stringify(lines)}`);
    const findings = Number(said[2].match(/^Codex reported (\d+) regression\(s\)/)?.[1] ?? 0);
    return { state: said[1], findings, warned: lines.some((l) => l.startsWith(NO_TRAILER_WARNING)) };
  });
}

// The trailer codex-verdict.mjs reads in each text: 'clean', 'regression' or null, and
// whether its findings hid it. Clean with no warning is a CLEAN trailer, and regression
// with no finding (strict signals off) a REGRESSION trailer. A regression with findings
// doesn't say; codex-verdict.mjs reads the trailer from the last non-empty line alone, so
// the shortest ending of the text that still has a verdict, which holds that line and
// nothing else, says it instead.
function trailers(texts) {
  const read = readByCodexVerdict(texts);
  const hidden = (r) => r.state === 'regression' && r.findings > 0;
  const endings = texts.map((text, i) => {
    if (!hidden(read[i])) return [];
    const lines = text.split('\n');
    return lines.map((_, k) => lines.slice(lines.length - 1 - k).join('\n'));
  });
  const endingsRead = readByCodexVerdict(endings.flat());
  const of = (r) => (r.state === 'clean' && !r.warned ? 'clean' : r.state === 'regression' && r.findings === 0 ? 'regression' : null);
  let at = 0;
  return texts.map((_, i) => {
    const mine = endingsRead.slice(at, at + endings[i].length);
    at += endings[i].length;
    if (!hidden(read[i])) return { trailer: of(read[i]), hidden: false };
    const shortest = mine.find((r) => r.state !== 'no_verdict');
    return { trailer: shortest ? of(shortest) : null, hidden: true };
  });
}

function gateReads(text) {
  const lane = (l, result) => ({
    state: 'done',
    runId: l === 'claude' ? 901 : 902,
    runAttempt: 1,
    result: {
      schema: 1,
      lane: l,
      pr: 7,
      head_sha: B,
      run_id: l === 'claude' ? 901 : 902,
      run_attempt: 1,
      skip_reason: null,
      ...result,
    },
    found: [],
  });
  const out = decide({
    mode: 'enforce',
    draft: false,
    headSha: B,
    riskClass: 'standard',
    callerFilesChanged: [],
    workflowFilesChanged: [],
    depBotOnly: false,
    codexExpected: { expected: true, reason: 'runs for class standard' },
    alwaysReviewHit: [],
    posted: [],
    lanes: {
      claude: lane('claude', { outcome: 'reviewed', claimed_count: 0 }),
      codex: lane('codex', { outcome: 'reviewed', verdict_text: text }),
    },
    rechecks: {},
    ledger: { v: 1, pr: 7, updated_at: '2026-12-10T17:00:00.000Z', findings: [] },
  });
  return out.title !== LANE_ERROR;
}

test("the gate reads a Codex review exactly when codex-verdict.mjs reads a trailer in it, over every verdict in that script's selftest", () => {
  const texts = selftestTexts();
  const said = trailers(texts);
  // controls: the selftest ran to its end, and every kind of answer is among the texts
  assert.ok(texts.length >= 80, `${texts.length} verdict texts collected`);
  assert.ok(texts.some((t) => t.includes('canary-mask')), "the selftest's last case was not collected");
  for (const known of ['VERDICT: CLEAN', 'ok\nVERDICT: CLEAN.', '(Codex produced no parseable verdict — see workflow logs)', '']) {
    assert.ok(texts.includes(known), `missing ${JSON.stringify(known)}`);
  }
  const count = (trailer, hidden) => said.filter((s) => s.trailer === trailer && s.hidden === hidden).length;
  const counts = {
    clean: count('clean', false),
    regression: count('regression', false),
    none: count(null, false),
    // findings hid these: the ending rule found a REGRESSION trailer, or none
    hiddenRegression: count('regression', true),
    hiddenNone: count(null, true),
  };
  assert.ok(Object.values(counts).every((n) => n >= 2) && counts.clean >= 10 && counts.none >= 10, JSON.stringify(counts));
  const wrong = texts
    .map((text, i) => ({ text, trailer: said[i].trailer, reads: gateReads(text) }))
    .filter(({ trailer, reads }) => reads !== (trailer !== null));
  assert.deepEqual(wrong, [], `the gate and codex-verdict.mjs disagree on ${wrong.length} of ${texts.length}`);
});
