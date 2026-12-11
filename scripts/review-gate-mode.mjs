// review-gate-mode.mjs — the review gate's mode, read from a contents-API
// answer for .github/risk-paths.yml exactly as the gate and classify.mjs read
// the file (one parser for all three, the vendored yaml@2 with its default
// options). Used by validate-required-checks.sh, which needs node 18 or newer
// for it (Object.hasOwn, 16.9, and the vendored yaml bundle; the audit's
// selftest checks the declared minimum).
//
//   node review-gate-mode.mjs <answer.json>
//
// The only output is ONE fixed word on stdout, never a byte of the file or of
// the answer (the audit's output is public, and yaml quotes a file's text in
// its messages and warnings). The validator maps the exit code and word to
// its own message and never forwards this script's stderr.
//
//   exit 0   `enforce`, `shadow` or `none` (no key, or the file is not a mapping)
//   exit 3   the answer did not bring the file's content:
//              `content`  anything but `encoding: base64` and a string
//                         `content` that is whole base64 (a submodule answer,
//                         or a file over 1 MB, is such an answer)
//              `size`     decoded content whose byte count is not the
//                         answer's integer `size` (missing, or not a count)
//   exit 4   the file cannot be judged:
//              `cr`        a carriage return that is not part of a line break
//                          (classify.mjs refuses it)
//              `duplicate` a repeated key (`1` and `0x1` included)
//              `yaml`      another YAML error, or a throw while it is turned
//                          into a value
//              `warning`   the parser raised a warning, while parsing or
//                          while converting (a mapping key that is a list or
//                          a mapping, an unknown tag): classify.mjs refuses
//                          these, and the converting one reaches only
//                          process.emitWarning, which prints the key's text
//              `value`     a `review_gate` other than exactly `shadow` or
//                          `enforce`
import { readFileSync } from 'node:fs';
import { parseDocument } from '../.github/scripts/classifier-deps.mjs';

function stop(code, word) {
  process.stdout.write(`${word}\n`);
  process.exit(code);
}

let file;
try {
  file = JSON.parse(readFileSync(process.argv[2], 'utf8'));
} catch {
  stop(3, 'content');
}
if (file === null || typeof file !== 'object' || file.encoding !== 'base64' || typeof file.content !== 'string') {
  stop(3, 'content');
}
const packed = file.content.replace(/\s/g, '');
if (!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(packed)) {
  stop(3, 'content');
}
// The decoded bytes must be as many as the answer's own integer `size` says
// (one rule for every content reader here): an empty or short `content`
// beside a larger size is an answer that did not bring the file.
const bytes = Buffer.from(packed, 'base64');
if (!Number.isSafeInteger(file.size) || file.size < 0 || bytes.length !== file.size) {
  stop(3, 'size');
}
const source = bytes.toString('utf8');
if (/\r(?!\n)/.test(source)) stop(4, 'cr');

// yaml reports one warning only through process.emitWarning (see classify.mjs):
// the one raised while converting, when a mapping key is itself a collection,
// which prints the key. Collect what it emits instead of letting node print it.
let emitted = 0;
const emitWarning = process.emitWarning;
process.emitWarning = () => {
  emitted += 1;
};
let verdict;
try {
  const doc = parseDocument(source);
  if (doc.errors.length > 0) {
    verdict = [4, doc.errors.some((e) => e.code === 'DUPLICATE_KEY') ? 'duplicate' : 'yaml'];
  } else {
    let data;
    try {
      data = doc.toJS();
    } catch {
      verdict = [4, 'yaml'];
    }
    if (!verdict) {
      if (doc.warnings.length > 0 || emitted > 0) {
        verdict = [4, 'warning'];
      } else if (!data || typeof data !== 'object' || Array.isArray(data) || !Object.hasOwn(data, 'review_gate')) {
        verdict = [0, 'none'];
      } else if (data.review_gate !== 'shadow' && data.review_gate !== 'enforce') {
        verdict = [4, 'value'];
      } else {
        verdict = [0, data.review_gate];
      }
    }
  }
} catch {
  verdict = [4, 'yaml'];
} finally {
  process.emitWarning = emitWarning;
}
stop(...verdict);
