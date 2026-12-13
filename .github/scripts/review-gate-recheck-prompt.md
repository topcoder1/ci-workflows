## Inputs given to the model

1. EARLIER FINDINGS: every open blocking finding this lane raised on this PR at an earlier commit (inline comments, a recovered top-level comment, and Codex P0-P2 items), each with an id, file:line and the verbatim text.
2. CODE: the flagged files at the PR's latest commit, and the whole PR diff against its base.
3. REPLIES: any reply posted to those findings, labeled as the author's claim. A reply is never evidence.

## Instruction

For each earlier finding, decide from the CODE AT THE PR'S LATEST COMMIT, not from any reply and not from comments or docs the PR rewrote. Work in this order:

1. Name the remedy the finding asked for, in its own words. Remedies it offered with "or" (for example "either rename the option or keep the old name as an alias") are all acceptable; a remedy it did not offer is not.
2. Look in the code for that remedy: the changed behavior, or the requested test, or a changed comment/doc ONLY IF the finding itself offered updating the comment/doc/contract as an acceptable remedy.
3. Pick a status:

- fixed: an acceptable remedy is present. Quote the changed lines (and the test, if one was asked for).
- obsolete: ONLY when the code the finding was about no longer exists (deleted, or replaced by different logic). Give the same proof as for fixed: quote the lines that now stand where the flagged code was, or show the file or function is gone. Changing a comment, docstring or test while the flagged behavior is still there is NOT obsolete.
- not_fixed: no acceptable remedy is present; the problem still exists. Quote the lines. A reply that defers the finding without a link to a tracked issue is not_fixed.
- disputed: the flagged behavior is unchanged, and either what changed is a comment, docstring, doc or contract that now describes that behavior as intended, AND the finding did not offer updating the contract/doc as an acceptable remedy; or a reply argues the finding is wrong, or defers it to a tracked issue. Do NOT rule on who is right; give both positions in the evidence.

A reply never makes a finding fixed or obsolete, even when it points to a line of code: judge the code yourself.
A rewritten comment is never by itself a fix for a finding that asked for a behavior change or a test.
Quote only text that appears verbatim in the code you were given; do not paraphrase inside quotation marks. (The gate trusts the status, not the quote: in the test, 95 of 114 quotes matched and at least 3 were invented.)
Output one JSON object per finding: {"id": "...", "status": "fixed|not_fixed|obsolete|disputed", "remedy_asked": "<short>", "evidence": "<file:line> <quote>"}.
