// Fixtures shared by the merge-policy suites. Not a test: the selftest
// workflow runs selftest/test_merge_policy_*.mjs only.
import assert from "node:assert/strict";
import { crc32 } from "node:zlib";

/** One stored entry, written by hand so nothing under test builds it. */
export function storedZip(name, bytes) {
  const nameBytes = Buffer.from(name);
  const checksum = crc32(bytes);
  const local = Buffer.alloc(30);
  local.writeUInt32LE(0x04034b50, 0);
  local.writeUInt16LE(20, 4);
  local.writeUInt16LE(0, 6);
  local.writeUInt16LE(0, 8);
  local.writeUInt16LE(0, 10);
  local.writeUInt16LE(0, 12);
  local.writeUInt32LE(checksum, 14);
  local.writeUInt32LE(bytes.length, 18);
  local.writeUInt32LE(bytes.length, 22);
  local.writeUInt16LE(nameBytes.length, 26);
  local.writeUInt16LE(0, 28);
  const central = Buffer.alloc(46);
  central.writeUInt32LE(0x02014b50, 0);
  central.writeUInt16LE(20, 4);
  central.writeUInt16LE(20, 6);
  central.writeUInt16LE(0, 8);
  central.writeUInt16LE(0, 10);
  central.writeUInt16LE(0, 12);
  central.writeUInt16LE(0, 14);
  central.writeUInt32LE(checksum, 16);
  central.writeUInt32LE(bytes.length, 20);
  central.writeUInt32LE(bytes.length, 24);
  central.writeUInt16LE(nameBytes.length, 28);
  central.writeUInt16LE(0, 30);
  central.writeUInt16LE(0, 32);
  central.writeUInt16LE(0, 34);
  central.writeUInt16LE(0, 36);
  central.writeUInt32LE(0, 38);
  central.writeUInt32LE(0, 42);
  const entry = Buffer.concat([local, nameBytes, bytes]);
  const directory = Buffer.concat([central, nameBytes]);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(0, 4);
  end.writeUInt16LE(0, 6);
  end.writeUInt16LE(1, 8);
  end.writeUInt16LE(1, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(entry.length, 16);
  end.writeUInt16LE(0, 20);
  return Buffer.concat([entry, directory, end]);
}

/** A staging template's job condition, read as GitHub reads it, for the one
 * shape these templates use: `a == b` clauses joined by `&&`, each side a
 * `github.<name>` value, a quoted literal, `true`, or
 * `format('...{0}...', github.<name>)`. GitHub compares strings ignoring case.
 * Any other syntax throws, so a template that leaves this shape fails its
 * test instead of passing unread. */
export function templateJobCondition(template) {
  // One job: a second would run without this condition.
  const jobs = template.split(/^jobs:\n/m)[1]?.match(/^ {2}[^\s#].*$/gm);
  if (jobs?.length !== 1) throw new Error("the template must have one job");
  const match = /^ {4}if: >-\n((?: {6}\S.*\n)+)/m.exec(template);
  if (!match) throw new Error("the template has no folded job condition");
  return match[1]
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
    .join(" ");
}
export function jobConditionHolds(condition, github) {
  const lookup = (name) => {
    if (!Object.hasOwn(github, name)) throw new Error(`no github.${name}`);
    return github[name];
  };
  const value = (text) => {
    let m;
    if ((m = /^github\.([a-z_]+)$/.exec(text))) return lookup(m[1]);
    if ((m = /^'([^']*)'$/.exec(text))) return m[1];
    if (text === "true") return true;
    if (
      (m = /^format\('([^'{}]*)\{0\}([^'{}]*)', github\.([a-z_]+)\)$/.exec(
        text,
      ))
    )
      return `${m[1]}${lookup(m[3])}${m[2]}`;
    throw new Error(`unsupported operand: ${text}`);
  };
  // Every clause is read before any verdict, so unsupported syntax throws on
  // the refused runs too.
  const results = condition.split(" && ").map((clause) => {
    const sides = clause.split(" == ");
    if (sides.length !== 2) throw new Error(`unsupported clause: ${clause}`);
    const [a, b] = sides.map((side) => value(side.trim()));
    return typeof a === "string" && typeof b === "string"
      ? a.toLowerCase() === b.toLowerCase()
      : a === b;
  });
  return results.every(Boolean);
}

/** A staging template pinned by repository ID and owner ID, on hand-written
 * runs: accepted in the repository with that ID under that owner, under any
 * name, and only from that workflow file at that ref; never by name alone,
 * and never after a transfer to another owner. */
export function assertPinnedToRepositoryId(
  template,
  { repositoryId, ownerId, workflowPath, ref },
) {
  assert.match(String(ownerId), /^[0-9]+$/, "the owner's account ID");
  const condition = templateJobCondition(template);
  assert.doesNotMatch(condition, /github\.repository ==/);
  const run = (repository, change = {}) => ({
    event_name: "workflow_dispatch",
    repository,
    repository_id: repositoryId,
    repository_owner_id: ownerId,
    run_attempt: "1",
    ref,
    ref_protected: true,
    sha: "a".repeat(40),
    workflow_sha: "a".repeat(40),
    workflow_ref: `${repository}/${workflowPath}@${ref}`,
    ...change,
  });
  assert.equal(jobConditionHolds(condition, run("owner/staging")), true);
  assert.equal(
    jobConditionHolds(condition, run("owner/renamed-staging")),
    true,
    "a renamed repository keeps its ID",
  );
  const tag = ref.slice("refs/tags/".length);
  const refused = {
    "the same name under another ID": run("owner/staging", {
      repository_id: String(Number(repositoryId) + 1),
    }),
    "the same name under ID 1": run("owner/staging", { repository_id: "1" }),
    "another repository, consistently named": run("owner/other", {
      repository_id: "42",
    }),
    "the same repository after a transfer to another owner": run(
      "new-owner/staging",
      { repository_owner_id: String(Number(ownerId) + 1) },
    ),
    "another workflow file": run("owner/staging", {
      workflow_ref: `owner/staging/.github/workflows/other.yml@${ref}`,
    }),
    "the workflow file at another ref": run("owner/staging", {
      workflow_ref: `owner/staging/${workflowPath}@refs/tags/other`,
    }),
    "the workflow file at a same-name branch": run("owner/staging", {
      workflow_ref: `owner/staging/${workflowPath}@refs/heads/${tag}`,
    }),
    "a workflow ref from another repository": run("owner/staging", {
      workflow_ref: `owner/other/${workflowPath}@${ref}`,
    }),
    "another ref": run("owner/staging", { ref: "refs/heads/main" }),
    "an unprotected ref": run("owner/staging", { ref_protected: false }),
    "a second attempt": run("owner/staging", { run_attempt: "2" }),
    "a checkout of another commit": run("owner/staging", {
      sha: "b".repeat(40),
    }),
    "another event": run("owner/staging", { event_name: "push" }),
  };
  for (const [name, github] of Object.entries(refused))
    assert.equal(jobConditionHolds(condition, github), false, name);
}
