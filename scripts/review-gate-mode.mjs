// review-gate-mode.mjs — the review gate's mode, read from a contents-API
// answer for .github/risk-paths.yml exactly as the gate and classify.mjs read
// the file (one parser for all three, the vendored yaml@2 with its default
// options). Used by validate-required-checks.sh.
//
//   node review-gate-mode.mjs <answer.json> <label> <endpoint>
//
// Prints `enforce`, `shadow` or `none` (no key, or the file is not a mapping)
// and exits 0. Exits 3 when the answer did not bring the file's content
// (anything but `encoding: base64` and a string `content`, which a submodule
// answer or a file over 1 MB is; a content that is not whole base64), and 4
// when the file cannot be judged: a carriage return that is not part of a line
// break (classify.mjs refuses it), a YAML error (a repeated key, `1` and
// `0x1` included) or a throw while it is turned into a value, or a
// `review_gate` other than exactly `shadow` or `enforce`. Messages name the
// file and quote none of it: the audit's output is public.
import { readFileSync } from 'node:fs';
import { parseDocument } from '../.github/scripts/classifier-deps.mjs';

const [, , answerPath, label, endpoint] = process.argv;

function stop(code, message) {
  process.stderr.write(`${message}\n`);
  process.exit(code);
}
const cannot = (why) =>
  stop(4, `  internal error: ${label} ${why}, so the audit cannot tell what the gate posts`);

let file;
try {
  file = JSON.parse(readFileSync(answerPath, 'utf8'));
} catch {
  stop(3, `  API error: GET ${endpoint} did not answer base64 file content`);
}
if (file === null || typeof file !== 'object' || file.encoding !== 'base64' || typeof file.content !== 'string') {
  stop(3, `  API error: GET ${endpoint} did not answer base64 file content`);
}
const packed = file.content.replace(/\s/g, '');
if (!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(packed)) {
  stop(3, `  API error: GET ${endpoint} did not answer base64 file content`);
}
if (packed === '' && file.size !== 0) {
  stop(3, `  API error: GET ${endpoint} answered no content for a file whose size is not 0 (a file over 1 MB comes back without it)`);
}
const source = Buffer.from(packed, 'base64').toString('utf8');
if (/\r(?!\n)/.test(source)) cannot('has a carriage return that is not part of a line break, which the gate refuses');
const doc = parseDocument(source);
if (doc.errors.length > 0) {
  cannot(doc.errors.some((e) => e.code === 'DUPLICATE_KEY') ? "repeats a key, which the gate's YAML parser refuses" : 'cannot be read as YAML');
}
let data;
try {
  data = doc.toJS();
} catch {
  cannot('cannot be read as YAML');
}
if (!data || typeof data !== 'object' || Array.isArray(data) || !Object.hasOwn(data, 'review_gate')) {
  console.log('none');
} else if (data.review_gate !== 'shadow' && data.review_gate !== 'enforce') {
  stop(4, `  internal error: review_gate in ${label} is neither shadow nor enforce, a value the gate refuses, so the audit cannot tell what the gate posts`);
} else {
  console.log(data.review_gate);
}
