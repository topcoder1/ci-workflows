"""Run the shell selftests under pytest.

tests-runner.yml's self-test path executes `uv run pytest -q` on this
repo's own PRs, so wrapping the .sh selftests here is what makes them
CI-enforced rather than run-manually-only documentation.
"""

import hashlib
import io
import os
import pathlib
import re
import subprocess
import tarfile
from types import SimpleNamespace

import pytest
import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOWS_DIR = REPO_ROOT / ".github" / "workflows"


# test_bb_automerge_risk_patterns.sh is deliberately absent: it resolves
# bb-automerge.py from the local ~/.claude/templates checkout and imports
# `requests`, neither of which exists on this repo's CI runner. Run it
# manually on a workstation. (Its absence is a named exemption in
# _UNLISTED_OK below, which is what keeps this list honest.)
_SHELL_SELFTESTS = [
    "selftest/test_audit_required_checks.sh",
    "selftest/test_audit_required_checks_missing.sh",
    "selftest/test_automerge_base_gate.sh",
    "selftest/test_automerge_blocked_notice.sh",
    "selftest/test_automerge_body_gate.sh",
    "selftest/test_automerge_body_rebind.sh",
    "selftest/test_automerge_bypass_label_actor.sh",
    "selftest/test_automerge_decision_label.sh",
    "selftest/test_automerge_detect_authorship.sh",
    "selftest/test_automerge_error_revoke_retry.sh",
    "selftest/test_automerge_findings_gate.sh",
    "selftest/test_automerge_hold_gate.sh",
    "selftest/test_automerge_output_injection.sh",
    "selftest/test_automerge_pat_attribution_gate.sh",
    "selftest/test_automerge_quiet_anchor.sh",
    "selftest/test_automerge_review_wait.sh",
    "selftest/test_automerge_revoke_guard.sh",
    "selftest/test_automerge_risk_patterns.sh",
    "selftest/test_automerge_riskfile_gate.sh",
    "selftest/test_bot_skip_commit_authorship.sh",
    "selftest/test_classifier_deps_vendored.sh",
    "selftest/test_classify_bracket_guard.sh",
    "selftest/test_classify_control_char_paths.sh",
    "selftest/test_classify_dead_entry_guard.sh",
    "selftest/test_classify_env_globs.sh",
    "selftest/test_classify_exclude.sh",
    "selftest/test_classify_list_shape.sh",
    "selftest/test_classify_negation_guard.sh",
    "selftest/test_classify_nocase.sh",
    "selftest/test_classify_padded_paths.sh",
    "selftest/test_classify_review_gate_key.sh",
    "selftest/test_classify_rules_shape_guard.sh",
    "selftest/test_claude_review_cost_guardrails.sh",
    "selftest/test_claude_review_lost_findings_guard.sh",
    "selftest/test_claude_review_max_turns_type.sh",
    "selftest/test_claude_review_ran_check.sh",
    "selftest/test_codex_gate_padded_paths.sh",
    "selftest/test_codex_gate_priority.sh",
    "selftest/test_codex_review_control_char_paths.sh",
    "selftest/test_codex_review_rename_sources.sh",
    "selftest/test_codex_verdict_gate.sh",
    "selftest/test_comment_nonfatal_reporting.sh",
    "selftest/test_dependabot_pat_warning.sh",
    "selftest/test_findings_reply_narrowing.sh",
    "selftest/test_lint_prettier_check_untrusted_head.sh",
    "selftest/test_non_ascii_paths.sh",
    "selftest/test_pr_classify_rename_sources.sh",
    "selftest/test_pr_files_listing.sh",
    "selftest/test_prettier_glob_brace_expansion.sh",
    "selftest/test_prettier_scope_failsafe.sh",
    "selftest/test_prettier_symlink_filter.sh",
    "selftest/test_prettier_untrusted_head_config.sh",
    "selftest/test_readme_rollout_audit.sh",
    "selftest/test_regression_convention_bullet_cap.sh",
    "selftest/test_ruff_format_gate.sh",
    "selftest/test_ruff_ruleset_warning.sh",
    "selftest/test_safe_paths_classifier_hold.sh",
    "selftest/test_safe_paths_output_injection.sh",
    "selftest/test_safe_paths_rename_sources.sh",
    "selftest/test_safe_paths_risk_tier_hold.sh",
    "selftest/test_safe_paths_unsafe_overrides.sh",
    # These two shipped unlisted (#152 and #160) and ran in CI never —
    # the completeness guard below found both on its first execution.
]


@pytest.mark.parametrize("script", _SHELL_SELFTESTS)
def test_shell_selftest(script):
    proc = subprocess.run(
        ["bash", script], cwd=REPO_ROOT, capture_output=True, text=True
    )
    assert proc.returncode == 0, f"{script} failed:\n{proc.stdout}\n{proc.stderr}"


# A selftest that exists on disk but is missing from the parametrize list
# above passes locally forever and runs in CI never — the "CI-enforced
# rather than run-manually-only documentation" claim in this module's
# docstring quietly stops being true, one file at a time. That is not
# hypothetical: test_automerge_quiet_anchor.sh shipped in this very PR,
# passed 14/14 on the workstation, and was invisible to the Tests (Python)
# job until this guard's companion list entry was added.
#
# Exemptions are named, with the reason a reader needs: an entry here is a
# decision, never a leftover.
_UNLISTED_OK = {
    # Resolves bb-automerge.py from the local ~/.claude/templates checkout
    # and imports `requests`; neither exists on this repo's CI runner.
    "selftest/test_bb_automerge_risk_patterns.sh",
}


def test_every_shell_selftest_is_listed():
    on_disk = {
        f"selftest/{p.name}"
        for p in (REPO_ROOT / "selftest").glob("test_*.sh")
    }
    listed = set(_SHELL_SELFTESTS) | _UNLISTED_OK
    unlisted = sorted(on_disk - listed)
    assert not unlisted, (
        "selftest .sh file(s) exist but are not run by CI — add them to the "
        f"parametrize list (or _UNLISTED_OK, with a reason): {unlisted}"
    )
    # The inverse direction: a listed file that no longer exists fails the
    # parametrized run itself with a bash error, so only the stale-exemption
    # half needs pinning here.
    stale_exempt = sorted(e for e in _UNLISTED_OK if not (REPO_ROOT / e).exists())
    assert not stale_exempt, f"_UNLISTED_OK entries no longer on disk: {stale_exempt}"


def test_codex_verdict_gate_is_wired_and_opt_in():
    """codex-review.yml must enforce Codex's verdict only when asked to.

    The gate's logic is executed by selftest/test_codex_verdict_gate.sh;
    this pins the workflow wiring around it, which that test cannot see.

    Three properties, each with a real failure mode:

    1. `default: false`. This reusable has 27 consumers on `@main`. A
       default-on gate would start failing their PRs on Codex advisories
       the moment this merges.
    2. The input actually reaches the script. If the env binding is dropped
       the script silently runs report-only forever — the opted-in repo
       believes it is gated and is not. That is worse than no gate.
    3. The evaluation runs AFTER the comment is posted. Failing first would
       leave the PR with a red X and no visible explanation of what Codex
       found.
    """
    text = (WORKFLOWS_DIR / "codex-review.yml").read_text()

    assert "fail_on_regression:" in text, (
        "codex-review.yml must declare the fail_on_regression input"
    )
    # The default lives in the input block; check it is the false literal and
    # not merely mentioned in the description prose.
    m = re.search(
        r"fail_on_regression:.*?^        default:\s*(\S+)", text, flags=re.S | re.M
    )
    assert m, "could not read fail_on_regression's default"
    assert m.group(1) == "false", (
        f"fail_on_regression must default to false, got {m.group(1)!r} — 27 "
        "repos consume this reusable via @main"
    )

    assert "FAIL_ON_REGRESSION: ${{ inputs.fail_on_regression }}" in text, (
        "the input must be bound to the script's FAIL_ON_REGRESSION env var — "
        "without it an opted-in repo runs report-only and believes it is gated"
    )
    assert "codex-verdict.mjs" in text, (
        "codex-review.yml must fetch and run codex-verdict.mjs"
    )

    # The prompt and the parser are one contract. codex-verdict.mjs reads the
    # `VERDICT:` trailer and fails closed without it, so a prompt edit that
    # drops the instruction would fail every enforced repo's PRs — and it
    # would look like Codex breaking, not like an edit here.
    assert "VERDICT: CLEAN" in text and "VERDICT: REGRESSION" in text, (
        "the review prompt must require the VERDICT: trailer — codex-verdict.mjs "
        "reads it and fails closed when it is absent"
    )

    # The gate must read the UNtruncated verdict. The `VERDICT:` trailer is the
    # last line, and the comment cap is a prefix cut — pointing the gate at
    # the capped file would classify any long-but-clean review as no_verdict and
    # fail an enforced PR closed. (Codex review round 3.)
    assert "VERDICT_FILE: /tmp/codex.verdict.full" in text, (
        "the verdict gate must read the untruncated verdict file — the comment "
        "cap would drop the trailer the gate reads"
    )
    # And the cap must truncate from a file, not a pipe. In the `... | head -c`
    # form head exits at its limit and the writer takes SIGPIPE, which pipefail
    # turns into a failed step. Measured, that needs the verdict to outgrow the
    # OS pipe buffer (fine at 128KB, aborts at 2MB), so this is hygiene rather
    # than a live failure at realistic verdict sizes — kept because the file
    # form is free and this shell trap has bitten the fleet before. Comments are
    # stripped so naming the anti-pattern in prose does not trip the guard.
    code = "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )
    assert not re.search(r"\|\s*head -c", code), (
        "truncate from a FILE (`head -c N file`), never `... | head -c N` — "
        "the early pipe close SIGPIPEs the writer and pipefail fails the step"
    )

    # Anchor on the STEP, not the script invocation: the comment step also
    # runs the classifier (report-only, on a failed post), so a find() on the
    # node call alone would bind to that copy — and then removing or moving
    # the enforcing Evaluate invocation would pass unnoticed.
    comment_at = text.find("gh pr comment")
    evaluate_at = text.find("- name: Evaluate Codex verdict")
    assert comment_at != -1 and evaluate_at != -1
    assert comment_at < evaluate_at, (
        "the verdict evaluation must run after the review comment is posted, "
        "so a failing job still shows the reader what Codex found"
    )
    assert 'node "${CODEX_SCRIPTS:?}/codex-verdict.mjs"' in text[evaluate_at:], (
        "the Evaluate Codex verdict step must itself run codex-verdict.mjs — "
        "the comment step's report-only invocation is not the enforcement"
    )


def test_codex_comment_cap_bounds_and_elided_classification():
    """The PR comment is a capped slice of the verdict — pin the cap's
    bounds and the strict classification of what the cap cuts off.

    Codex pre-review round 3 on #171: on a SUCCESSFUL post, a finding
    beyond the comment cap never reached the PR, and on report-only
    callers (fail_on_regression=false, the fleet default) the job stayed
    green — claude-author-automerge's findings gate reads PR comments, so
    the finding was invisible everywhere (the #165 fail-open through a
    different door; measured, a 65KB verdict posted 4180 bytes and dropped
    its `regression:` line and trailer). The behavior is executed by
    selftest/test_comment_nonfatal_reporting.sh (sec. 4b); this pins what
    that harness cannot see from inside one scenario: the cap's bounds and
    the strict-mode binding on the elided remainder.
    """
    text = (WORKFLOWS_DIR / "codex-review.yml").read_text()

    m = re.search(r"^\s*cap=(\d+)\s*$", text, flags=re.M)
    assert m, (
        "codex-review.yml must declare the comment cap as a `cap=<bytes>` "
        "line — the sec. 4b selftest sizes its fixtures from it"
    )
    cap = int(m.group(1))
    # Lower bound: the original 4096 truncated realistic verdicts (the #171
    # round-3 finding); shrinking back re-widens the window in which only
    # the strict remainder classification stands between a cut finding and
    # an automerge.
    assert cap >= 16384, (
        f"comment cap {cap} is small enough to truncate routine verdicts — "
        "the 4096-era cap is what cut findings out of PR comments"
    )
    # Upper bound: GitHub caps comment bodies at 65536 CHARACTERS (UTF-8:
    # bytes >= characters), and the header, provenance line, and truncation
    # notice ride in the same body. Past this the post 422s and every
    # oversized verdict takes the lost-comment path instead of posting its
    # prefix.
    assert cap <= 64000, (
        f"comment cap {cap} leaves no headroom under GitHub's 65536-char "
        "comment limit for the header/provenance/notice wrapper"
    )

    # What the cap cuts off must be classified with the automerge gate's
    # alphabet: the elided remainder is exactly the text that gate cannot
    # see, so the permissive default signals (whose misses are acceptable
    # only because a human reads the comment) are not enough there.
    elided_at = text.find("VERDICT_FILE=/tmp/codex.verdict.elided")
    assert elided_at != -1, (
        "the comment step must classify the elided remainder "
        "(VERDICT_FILE=/tmp/codex.verdict.elided) when the posted body is "
        "truncated — without it a finding beyond the cap is invisible to "
        "the automerge findings gate on report-only callers"
    )
    assert "STRICT_FINDINGS=true" in text[elided_at : elided_at + 300], (
        "the elided-remainder classification must run under "
        "STRICT_FINDINGS=true — the default signals' misses are acceptable "
        "only when a human reads the comment, and the cut text is in no "
        "comment"
    )


def test_codex_review_covers_every_automergeable_class():
    """Codex must review every risk class that can merge unread.

    2026-07-26 (a fleet repo): pr-codex-review.yml gated on
    `risk_class == 'sensitive'` alone, but `standard` is BOTH the default
    class for ordinary src/** work AND a class claude-author-automerge.yml
    will auto-merge. Two pull requests (+839 lines under src/**, and +786)
    classified `standard`, passed CI clean, and never saw Codex; a manual
    run on the first afterwards found four P1s, including an
    identity-forgery hole.

    `blocked` is intentionally NOT required here — it cannot auto-merge, so
    a human is already the gate.

    Spend is bounded downstream by codex-gate.mjs (small-diff and
    docs/tests-only skips), so this assertion is about coverage, not cost.
    """
    text = (WORKFLOWS_DIR / "pr-codex-review.yml").read_text()
    # Strip comments so a class named only in prose can't satisfy the gate.
    code = "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )
    for risk_class in ("sensitive", "standard"):
        assert f"risk_class == '{risk_class}'" in code, (
            f"pr-codex-review.yml must run Codex on risk:{risk_class} — it is "
            "auto-mergeable, so nothing else guarantees a second reader"
        )


def _automerge_workflow():
    return yaml.safe_load((WORKFLOWS_DIR / "claude-author-automerge.yml").read_text())


def _codex_check_name_default():
    # Raw and uncoerced. The Option B step tests `-z "$CHECK_NAME"`, so a
    # default of " " would switch the bypass on while a stripped comparison
    # read it as empty (Codex round 2). PyYAML reads `default: off` or `no`
    # as False, but GitHub's reader keeps them as the strings "off" and
    # "no", so only a missing default counts as empty (Codex round 3).
    workflow = _automerge_workflow()
    inputs = workflow.get("on", workflow.get(True))["workflow_call"]["inputs"]
    default = inputs["codex_check_name"].get("default")
    return "" if default is None else default


def test_codex_trusted_bypass_is_off_by_default():
    """Option B (a Codex SUCCESS bypasses the risk-tier gate) is opt-in.

    It shipped default-on as "review / Codex Review" but never fired on a
    private caller: the automerge job's own `permissions:` block omitted
    `checks`, so its check-runs read was refused and bypass stayed 0. WS2
    step 1 (2026-09-29) is to let the job inherit the caller's `checks:
    read`; with a non-empty default that would switch the bypass on in every
    caller that grants it: a policy change riding a timing fix. A cost-gated Codex skip still
    concludes `success`, so a trusted name can bypass the risk gate with
    Codex having read nothing. The default is therefore empty; a repo that
    wants the bypass sets `codex_check_name` explicitly.
    """
    assert _codex_check_name_default() == "", (
        "codex_check_name must default to empty: once the job inherits the "
        "caller's checks: read (WS2 step 1), a non-empty default turns the "
        "Codex-trusted risk-gate bypass on in every caller that grants it"
    )


def test_codex_bypass_step_reads_the_input_verbatim():
    """The Option B step uses codex_check_name exactly as the caller passed it.

    test_codex_trusted_bypass_is_off_by_default pins the declared default,
    but a fallback added in the step itself would switch the bypass back on
    in every caller while that test still passed: an env expression such as
    `${{ inputs.codex_check_name || 'review / Codex Review' }}`, or a script
    line `CHECK_NAME="${CHECK_NAME:-review / Codex Review}"` (independent
    review, 2026-09-29).
    """
    workflow = _automerge_workflow()
    step = next(
        s for s in workflow["jobs"]["automerge"]["steps"] if s.get("id") == "bypass_codex"
    )
    assert step["env"]["CHECK_NAME"] == "${{ inputs.codex_check_name }}", (
        f"the Option B step must read the input verbatim, got {step['env']['CHECK_NAME']!r}"
    )
    assert not re.search(r"(^|[^A-Za-z0-9_])CHECK_NAME=", step["run"]), (
        "the Option B step's script must not reassign CHECK_NAME"
    )


def test_automerge_job_inherits_the_callers_permissions():
    """The automerge job declares no `permissions:`; nor does the workflow.

    A job-level block sets every scope it does not list to none. The block
    this replaced listed contents + pull-requests only, so `checks` stayed
    none on every caller and the quiet gate could not wait for the review
    checks (WS2 step 1). Listing checks: read instead would startup_fail the
    28 of 42 callers that do not grant it (seen on a fleet repository's install).
    Inheriting never exceeds the caller's grant, so it cannot fail at start.
    A top-level block would cap the job the same way, so pin both.
    """
    workflow = _automerge_workflow()
    assert "permissions" not in workflow, (
        "claude-author-automerge.yml must not declare top-level permissions"
    )
    assert "permissions" not in workflow["jobs"]["automerge"], (
        "the automerge job must inherit the caller's permissions; a job-level "
        "block either hides checks: read from the quiet gate or startup_fails "
        "every caller that does not grant it"
    )


def test_standard_codex_lane_cannot_satisfy_the_automerge_bypass():
    """The risk:standard Codex lane must not publish the bypass-trusted check.

    claude-author-automerge.yml bypasses its risk-tier manual-merge gate when
    the check named by `codex_check_name` concludes SUCCESS (empty by default
    since 2026-09-29; a caller that wants the bypass names e.g.
    "review / Codex Review"). That check name is "<job id> / Codex Review".

    The bypass trusts a CONCLUSION, not a review: when codex-gate.mjs skips
    (small diff, or docs/tests-only), the review steps are skipped but the
    job still concludes `success`. So routing risk:standard through job id
    `review` would let a small change to an auth/billing/migration path —
    classified `standard` because the repo's risk-paths.yml `sensitive:`
    list is empty, yet flagged risky=1 by the central regex — auto-merge
    with Codex having read nothing. Today that combination has no Codex
    check at all, so the risk gate holds.

    Keep the two lanes on distinct job ids. (Codex review round 2 caught
    this on the first draft of the standard-class widening, 2026-07-27.)
    """
    text = (WORKFLOWS_DIR / "pr-codex-review.yml").read_text()

    def job_id_for(risk_class):
        # Job ids are top-level (2-space) keys under `jobs:`; find the one
        # whose body gates on this risk class.
        current, found = None, None
        for line in text.splitlines():
            m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
            if m:
                current = m.group(1)
            if (
                not line.lstrip().startswith("#")
                and f"risk_class == '{risk_class}'" in line
            ):
                found = current
        return found

    sensitive_job = job_id_for("sensitive")
    standard_job = job_id_for("standard")
    assert sensitive_job, "no job gates on risk_class == 'sensitive'"
    assert standard_job, "no job gates on risk_class == 'standard'"
    assert sensitive_job != standard_job, (
        "risk:standard and risk:sensitive must run in DIFFERENT jobs — a "
        "shared job id publishes the bypass-trusted check name for standard "
        f"PRs too (both are '{sensitive_job}')"
    )

    # And the standard lane's check must not be one the bypass is documented
    # or defaulted to trust. The default is empty since 2026-09-29
    # (test_codex_trusted_bypass_is_off_by_default), so check the documented
    # opt-in name, plus the default if one is ever set again: an opt-in
    # caller must not trust the standard lane's cost-skip. (A caller can
    # still pass any name, e.g. the standard lane's own; that is a caller's
    # choice this repo cannot test.)
    trusted_names = {"review / Codex Review"}
    default = _codex_check_name_default()
    if isinstance(default, str) and default:
        trusted_names.add(default)
    for trusted in sorted(trusted_names):
        job, _, check = trusted.partition(" / ")
        if check.strip() != "Codex Review":
            continue  # names some other check; not this lane's concern
        assert standard_job != job.strip(), (
            f"the risk:standard lane uses job id '{standard_job}', so its check "
            f"is '{trusted}', a name the bypass trusts — a cost-gated SKIP "
            "would then read as a passed review and bypass the risk-tier "
            "manual-merge gate"
        )

    # The check name GitHub publishes is "<caller job name, or its id when it
    # has none> / Codex Review", so the id comparison above misses a
    # standard-capable job that carries `name: review`, or the trusted job's
    # own `if:` also admitting 'standard' (independent review, 2026-09-29).
    # Judge every job that calls codex-review.yml and can run on a standard
    # PR by the prefix it would actually publish.
    trusted_jobs = {
        t.partition(" / ")[0].strip()
        for t in trusted_names
        if t.partition(" / ")[2].strip() == "Codex Review"
    }
    lanes = yaml.safe_load(text)["jobs"]
    for job_id, job in lanes.items():
        if "codex-review.yml" not in str(job.get("uses", "")):
            continue
        cond = str(job.get("if", ""))
        runs_on_standard = "'standard'" in cond or "risk_class" not in cond
        prefix = job.get("name") or job_id
        assert not (runs_on_standard and prefix in trusted_jobs), (
            f"job '{job_id}' can run on risk:standard PRs and publishes "
            f"'{prefix} / Codex Review', a name the bypass trusts — a cost-gated "
            "SKIP would then read as a passed review"
        )


def test_safe_paths_never_automerges_customer_facing_legal():
    """docs/legal/** must be excluded from the docs safe-paths carve-out.

    2026-07-25 (a fleet pull request): an Acceptable Use Policy change
    matched the built-in `^docs/.*` glob and auto-merged unreviewed. This
    workflow decides on diff content alone and never consults the risk
    classifier, so a caller's risk-paths.yml `sensitive:` list cannot close
    the hole — the override list in the workflow is the only gate.

    Behavior is pinned by selftest/test_safe_paths_unsafe_overrides.sh; this
    asserts the override list itself did not quietly lose the entry.
    """
    text = (WORKFLOWS_DIR / "safe-paths-automerge.yml").read_text()
    assert "unsafe_overrides='^docs/legal/'" in text, (
        "safe-paths-automerge.yml must keep docs/legal/ in unsafe_overrides — "
        "customer-facing legal wording is not revertable in one cycle"
    )

    # Rename bypass: the pull-files API reports only the DESTINATION in
    # .filename, so moving docs/legal/aup.md to docs/archive/ would read as
    # an ordinary docs change without this. (Codex review round 1.)
    assert "previous_filename" in text, (
        "the override must also match rename SOURCES (.previous_filename) — "
        "otherwise moving a legal doc out of docs/legal/ auto-merges"
    )

    # Already-armed bypass: GitHub preserves an auto-merge request across
    # pushes, so computing all_safe=0 does not disarm a PR armed on an
    # earlier safe revision. (Codex review round 5.)
    assert "--disable-auto" in text, (
        "safe-paths-automerge.yml must REVOKE an existing auto-merge arm when "
        "an unsafe-override path appears — recomputing all_safe=0 leaves a "
        "previously-armed PR armed, and the legal change merges anyway"
    )
    assert "steps.classify.outputs.reason == 'unsafe-override'" in text, (
        "the revoke must be scoped to the override branch only — revoking on "
        "every all_safe=0 would fight the workflows that legitimately arm"
    )
    # A legal path can hide past the API's 3000-entry cap: the override scan
    # sees no hit, but the revision cannot be proven clean either, so an arm
    # from an earlier safe revision must not survive. (Codex round 10.)
    assert "steps.classify.outputs.reason == 'file-list-truncated'" in text, (
        "revoke must also fire on a truncated file list — a docs/legal/ path "
        "beyond the 3000-entry cap would otherwise keep a stale arm alive"
    )

    # The central risk scan is the DURABLE gate (it decides before arming,
    # so it has no revoke race). It must see rename sources too, or moving a
    # legal doc out of docs/legal/ escapes it. (Codex review round 9.)
    automerge = (WORKFLOWS_DIR / "claude-author-automerge.yml").read_text()
    assert "^docs/legal/.*" in automerge, (
        "claude-author-automerge.yml's risk patterns must include "
        "^docs/legal/.* — safe-paths revocation alone races this workflow's arm"
    )
    assert "previous_filename" in automerge, (
        "the risk scan must also match rename SOURCES — otherwise moving a "
        "risky file to a safe path escapes the gate"
    )


def test_safe_paths_honors_risk_tier_and_scopes_the_hold():
    """safe-paths must honor risk-tier paths, and only where it may act.

    2026-08-10, a fleet pull request: claude-author-automerge
    posted "Auto-merge blocked — risk-tier paths touched. Manual click-merge
    required" for web/tests/e2e/auth/signup.spec.ts, and safe-paths merged
    the PR 12 minutes later. The two never disagreed in a resolvable sense —
    claude-author-automerge can only decline to ARM, never block, and
    safe-paths is the only workflow that arms a docs/tests diff. So the
    decline was an abstention and the permissive gate won silently.

    Behavior is pinned by selftest/test_safe_paths_risk_tier_hold.sh,
    including a drift guard against the sibling's pattern list, and by
    selftest/test_safe_paths_standing_arm_revoke.py. This asserts the wiring
    those tests cannot see.
    """
    text = (WORKFLOWS_DIR / "safe-paths-automerge.yml").read_text()

    assert "risk_tier_overrides='" in text, (
        "safe-paths-automerge.yml must carry the risk-tier pattern list — "
        "without it a tests-only auth change auto-merges past the sibling's "
        "decline (a fleet pull request, 2026-08-10)"
    )
    assert "steps.classify.outputs.reason == 'risk-tier-hold'" in text, (
        "the revoke must fire on risk-tier-hold too — GitHub preserves an "
        "auto-merge arm across pushes, so a PR armed on a clean revision "
        "keeps its arm when a later push adds an auth spec"
    )
    assert "BYPASS_LABEL: ${{ inputs.risk_bypass_label }}" in text, (
        "the hold must honor the bypass label — claude-author-automerge's "
        "blocked-PR comment advertises it as the one-click release, and a "
        "hold that ignored it would leave that escape hatch dead"
    )

    assert "steps.classify.outputs.reason == 'standing-arm-risk-tier'" in text, (
        "the revoke must fire on standing-arm-risk-tier — an arm placed on a "
        "docs/tests-only revision survives a push that adds an auth file plus "
        "a src file otherwise (seen on a fleet pull request)"
    )

    # STRUCTURAL: tier 2's VERDICTS — the reasons the revoke step acts on —
    # sit AFTER the safe-glob verdict; the scan itself is a shared helper.
    # Emitting a verdict up beside the tier-1 override looks equivalent and
    # is not: it would emit a revoke-triggering reason on PRs this workflow
    # never arms — a Dependabot Dockerfile bump matches the risk patterns —
    # and the revoke step would disarm dependabot-auto-merge's legitimate arm.
    # On a diff with a non-safe file the only tier-2 verdict is the
    # STANDING-ARM CHECK's, after its Dependabot exclusion and its live
    # arm-state read, in that order.
    unsafe_branch = text.index('if [ -n "$unsafe_files" ]')
    hold = text.index("reason=risk-tier-hold")
    standing = text.index("reason=standing-arm-risk-tier")
    assert unsafe_branch < hold and unsafe_branch < standing, (
        "tier-2 verdicts must be emitted after the safe-glob check — emitting "
        "one earlier makes the revoke step disarm sibling workflows on PRs "
        "safe-paths never arms"
    )
    dependabot = text.find('"${PR_AUTHOR:-}" = "dependabot[bot]"')
    arm_read = text.find("auto_merge == null")
    assert unsafe_branch < dependabot < arm_read < standing, (
        "the standing-arm verdict must follow the Dependabot exclusion and the "
        "arm-state read — without them it revokes dependabot-auto-merge's arm "
        "on every Dependabot bump that touches a risk path"
    )


def test_no_global_git_config_writes_in_workflows():
    """No reusable may write to global git config.

    2026-07-16 (a fleet pull request's codex review): tests-runner.yml and
    coverage-floor.yml wrote AUTOMERGE_PAT into a global insteadOf rewrite
    before running PR-controlled code (uv sync build hooks, pytest) on
    pull_request events — any same-repo PR could read the cross-org PAT
    via `git config --global --get-regexp url` and exfiltrate it.
    Credentials must go into a scoped throwaway file (GIT_CONFIG_GLOBAL
    pointed at $RUNNER_TEMP) that is deleted before the default test
    invocation (the test_command override path scrubs afterward and accepts
    the wider window).
    """
    offenders = [
        wf.name
        for wf in sorted(WORKFLOWS_DIR.glob("*.yml"))
        if "git config --global" in wf.read_text()
    ]
    assert not offenders, (
        f"global git config writes in {offenders} — use a scoped "
        "GIT_CONFIG_GLOBAL temp file scrubbed before the default test run"
    )


PYTHON_M_ESCAPE = 'cd "${RUNNER_TEMP:?'


def checkout_cwd_python_invocations(text):
    """Return the `python -m` invocations in `text` that run from the CWD.

    Shared by the lint.yml guard below and by its own vacuum test, so the
    shapes that test pins are the same code path the guard runs.
    """
    # Order matters: drop comments FIRST, then fold continuations. Comments
    # go first so prose naming the anti-pattern cannot trip the guard, and
    # because a `\` inside a comment does NOT continue the line in shell --
    # a fold-first pass would splice the next real line into the comment and
    # then discard it, hiding a live invocation. Inline comments go too, or
    # `echo ok # cd "${RUNNER_TEMP:?fake}" \` lends a fake escape to the
    # command below it. (Codex review rounds 2 and 4.)
    code = []
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        code.append(re.sub(r"(?<=\s)#.*$", "", line))
    # Now rejoin `python3 \` + newline + `-m pip`, which would otherwise
    # split one invocation across two lines and slip past a line scan.
    folded = re.sub(r"\\\n[ \t]*", " ", "\n".join(code)).splitlines()

    offenders = []
    for line in folded:
        # Anything from `python`/`python3` up to the next command separator,
        # then `-m`. Matching `-m` immediately after the interpreter would
        # miss interpreter flags -- `python3 -B -m pip` and
        # `python3 -X importtime -m pip` are equally vulnerable. EVERY match
        # is checked, not just the first: a second command can sit past the
        # closed subshell and run from the checkout.
        # (Codex review rounds 2 and 8.)
        for invocation in re.finditer(r"\bpython3?\b[^;&|]*?\s-m\s+\S", line):
            # The escape must come BEFORE this invocation; take the NEAREST
            # preceding one so each invocation is judged against the cd that
            # actually governs it. A trailing comment merely mentioning it --
            # `python3 -m pip ...  # cd "${RUNNER_TEMP:?` -- runs from the
            # checkout and must not pass.
            escaped_at = line.rfind(PYTHON_M_ESCAPE, 0, invocation.start())
            if escaped_at == -1:
                offenders.append(line.strip())
                break
            # ...and the invocation must still be inside that subshell, gated
            # on the cd having SUCCEEDED. Two ways to lose that while keeping
            # the text in place, both plausible as accidental edits:
            #   `(cd "${RUNNER_TEMP:?x}") && python3 -m pip ...`  -- subshell
            #     closes first, so the CWD is the checkout again (round 3)
            #   `cd "${RUNNER_TEMP:?x}" || python3 -m pip ...`    -- runs
            #     python precisely when the cd FAILED (round 6)
            span = line[escaped_at : invocation.start()]
            if ")" in span or "&&" not in span:
                offenders.append(line.strip())
                break
    return offenders


# The safe form, and every unsafe shape a review round found slipping past an
# earlier version of the scanner. Pinned by the vacuum test below: this guard
# went through five rounds of evasions, so "it passes" means nothing without
# evidence it still rejects what it is supposed to reject.
SAFE_INSTALL = (
    '        run: (cd "${RUNNER_TEMP:?RUNNER_TEMP is not set}"'
    " && python3 -m pip install --quiet pyyaml)"
)
UNSAFE_INSTALLS = {
    "original bug": "        run: python3 -m pip install --quiet pyyaml",
    "bare $RUNNER_TEMP (cd '' is a no-op returning 0)": (
        '        run: (cd "$RUNNER_TEMP" && python3 -m pip install --quiet pyyaml)'
    ),
    "trailing-comment ruse": (
        '        run: python3 -m pip install --quiet pyyaml  # cd "${RUNNER_TEMP:?x}"'
    ),
    "line-continuation split": (
        "        run: python3 \\\n          -m pip install --quiet pyyaml"
    ),
    "comment ending in a backslash": (
        "        run: |\n          # install the dep \\\n"
        "          python3 -m pip install --quiet pyyaml"
    ),
    "interpreter flag before -m": (
        "        run: python3 -B -m pip install --quiet pyyaml"
    ),
    "-X flag with a value": (
        "        run: python3 -X importtime -m pip install --quiet pyyaml"
    ),
    "subshell closed before python runs": (
        '        run: (cd "${RUNNER_TEMP:?x}") && python3 -m pip install --quiet pyyaml'
    ),
    "inline-comment fake escape": (
        '        run: |\n          echo ok # cd "${RUNNER_TEMP:?fake}" \\\n'
        "          python3 -m pip install --quiet pyyaml"
    ),
    "|| runs python exactly when the cd failed": (
        '        run: cd "${RUNNER_TEMP:?x}" || python3 -m pip install --quiet pyyaml'
    ),
    "second invocation past the closed subshell": (
        '        run: (cd "${RUNNER_TEMP:?x}" && python3 -m pip install --quiet pyyaml)'
        " && python3 -m pip check"
    ),
}


@pytest.mark.parametrize("shape", UNSAFE_INSTALLS.values(), ids=UNSAFE_INSTALLS.keys())
def test_checkout_cwd_scanner_rejects_every_known_unsafe_shape(shape):
    """The scanner must not go vacuous.

    Each shape here slipped past some earlier version of it and would have
    run pip from the checkout. A refactor that stops catching one of these
    turns the guard below into decoration that reports green forever.
    """
    assert checkout_cwd_python_invocations(shape), (
        f"scanner no longer flags an unsafe shape:\n{shape}"
    )


def test_checkout_cwd_scanner_accepts_the_safe_form():
    """...and it must not reject the form the workflow actually ships."""
    assert not checkout_cwd_python_invocations(SAFE_INSTALL)


def test_lint_never_runs_python_m_with_the_checkout_as_cwd():
    """lint.yml must not invoke `python -m <module>` from the checkout.

    `python3 -m X` prepends the CWD to sys.path (sys.path[0]), so with the
    checkout as CWD a top-level `pip.py` / `pip/` in PR content shadows the
    installed pip and executes on the runner. The shim picks its own exit
    code, so it can report SUCCESS and leave no trace in the check. Verified
    locally: a `pip.py` dropped beside the workflow's CWD ran with
    argv=['...', 'install', '--quiet', 'pyyaml'] and exited 0.

    Codex rated this exact pattern P1 on PR #137, where the new ruff job
    reached it via `python3 -m pip install ruff`; that job now uses pipx.
    pyyaml is an import dependency rather than a console tool, so pipx does
    not apply to the draft-gate checker — it runs the install from
    $RUNNER_TEMP instead.

    The escape must use the `${RUNNER_TEMP:?...}` form, not a bare
    "$RUNNER_TEMP". Measured: bash's `cd ""` is a no-op that returns 0 and
    stays in the current directory, so an empty RUNNER_TEMP would silently
    run the install from the checkout again — the same hole, reported green.
    Accepting only the :? form keeps the failure mode closed.

    Only that one form is accepted, so an equally safe step-level
    `working-directory: ${{ runner.temp }}` is rejected too. Deliberate: the
    guard fails CLOSED and its message names the accepted form, so the cost
    is one conversation, while a second accepted spelling is more surface to
    keep correct. (Codex review round 1 raised the false positive.)

    Scoped to lint.yml deliberately. It is a CHECKER workflow: actionlint,
    the draft-gate checker, prettier (--ignore-scripts) and ruff (pipx) all
    hold the property that no checkout content is ever executed, so a
    shadowed import is the whole attack. The repo's other `python -m` sites
    are not in that class and are intentionally excluded:
    tty-tests.yml runs `python -m pytest` on the PR's own test files, and
    the `python -m venv` calls in tests-runner.yml / coverage-floor.yml sit
    directly above `pip install -r requirements.txt`, which already executes
    PR-declared build hooks (an exposure the credential-scrub guard above
    documents and accepts). Shadowing gains an attacker nothing in a job
    whose purpose is to run checkout content.
    """
    offenders = checkout_cwd_python_invocations(
        (WORKFLOWS_DIR / "lint.yml").read_text()
    )
    assert not offenders, (
        "lint.yml runs `python -m <module>` with the checkout as CWD, so PR "
        "content can shadow the module and execute on the runner:\n  "
        + "\n  ".join(offenders)
        + "\nRun it outside the checkout, failing closed on an empty var:"
        + '\n  (cd "${RUNNER_TEMP:?RUNNER_TEMP is not set}" && python3 -m ...)'
    )


@pytest.mark.parametrize("workflow", ["tests-runner.yml", "coverage-floor.yml"])
def test_scoped_git_credential_gated_and_scrubbed(workflow):
    """The cross-org git credential must be (a) opt-in on pull_request
    events, (b) written to a scoped file, and (c) deleted before the DEFAULT
    test invocation, which executes PR-controlled code and must not be able
    to re-resolve dependencies. (A caller `test_command` runs install+tests
    as one command and is scrubbed only afterward — the wider window is
    accepted for that path, so this guard only checks the default
    invocations.)"""
    text = (WORKFLOWS_DIR / workflow).read_text()

    # (a) The credential is ALLOWLIST-gated: auto-materialized only on a
    # push to the default branch (post-review code); every other event —
    # PRs, branch pushes, schedule, workflow_dispatch — needs the explicit
    # caller opt-in input. Denylist forms ("not a PR") regressed this once
    # (codex round-2 P1).
    assert "inputs.use_pat_for_git_deps" in text, workflow
    allowlist = (
        "github.event_name == 'push' && github.ref == "
        "format('refs/heads/{0}', github.event.repository.default_branch)"
    )
    assert allowlist in text, workflow

    # (b) The credential lives in a scoped throwaway file, not ~/.gitconfig,
    # and a least-privilege GIT_DEPS_PAT (fine-grained read-only) wins over
    # the fleet-wide AUTOMERGE_PAT when forwarded.
    assert 'CROSS_ORG_GITCONFIG="$RUNNER_TEMP/cross-org-gitconfig"' in text, workflow
    assert "secrets.GIT_DEPS_PAT || secrets.AUTOMERGE_PAT" in text, workflow

    # (c) Every install branch (test_command / uv / pip fallback) scrubs the
    # credential, and each test invocation is LOCALLY preceded by a scrub
    # with no install command in between. A global first-scrub-vs-last-
    # invocation comparison would still pass if one branch's scrub moved
    # below its own pytest (codex round-4 P2), so check per invocation.
    scrub = 'rm -f "$CROSS_ORG_GITCONFIG"; unset GIT_CONFIG_GLOBAL'
    assert text.count(scrub) >= 3, (
        f"{workflow}: every install branch must scrub the scoped credential "
        "(before the default test invocation; test_command scrubs afterward)"
    )
    invocations = {
        "tests-runner.yml": ["uv run --no-sync pytest -q", ".venv/bin/pytest -q"],
        "coverage-floor.yml": [
            "uv run --no-sync pytest --cov",
            ".venv/bin/pytest --cov",
        ],
    }[workflow]
    install_markers = ("uv sync", "pip install", 'eval "$INPUT_TEST_COMMAND"')
    for marker in invocations:
        # Line-anchored so header/comment mentions of the command don't
        # count as invocations.
        sites = [
            m.start()
            for m in re.finditer(rf"^\s*{re.escape(marker)}", text, flags=re.M)
        ]
        assert sites, f"{workflow}: expected test invocation {marker!r} not found"
        for pos in sites:
            last_scrub = text.rfind(scrub, 0, pos)
            assert last_scrub != -1, (
                f"{workflow}: no credential scrub precedes {marker!r}"
            )
            last_install = max(text.rfind(i, 0, pos) for i in install_markers)
            assert last_scrub > last_install, (
                f"{workflow}: an install command sits between the scrub and "
                f"{marker!r} — credential would be reachable by PR-controlled "
                "test code"
            )

    # Regression trip-wire: a plain `uv run pytest` implicitly re-syncs the
    # environment, which would re-fetch git deps mid-test-invocation.
    assert "uv run pytest" not in text, (
        f"{workflow}: test invocation must be `uv run --no-sync pytest` so "
        "tests can never trigger a credential-needing re-resolve"
    )


def test_lint_ruff_is_opt_in_and_mirrors_preflight_scope():
    """lint.yml's ruff job must stay opt-in and scope-matched to bb-preflight.

    Motivation (2026-07-31, the fleet's private Claude configuration repository — fixed by one of its pull requests):
    bb-preflight.sh runs `ruff check` locally and verdicts NOT READY on any
    violation, but no CI lane ran ruff at all — an F541 merged to main with
    every check green, after which every LOCAL preflight was blocked while
    CI stayed green. The fix is the lint.yml ruff job; these properties
    keep it safe:

    1. `default: false`. Consumers opted into lint checks one at a time; a
       default-on ruff would redden every Python consumer's PRs the moment
       it merges (same rule the codex verdict gate pins above).
    2. The enable-guard uses the format() stringify dodge (GHA `==` does
       loose numeric coercion, so `true == null` comparisons lie), the
       input is actually bound into the run step, and the always-on
       self-test arm stays pinned to this repo.
    3. Scope parity: with no explicit ruff_paths the job must scan src/
       and tests/ when present, else the repo root — the exact PYTHON_DIRS
       logic in bb-preflight.sh. A wider CI scope re-opens the asymmetry
       in the other direction (preflight says READY, push, CI blocks on
       paths the local gate never checked).
    """
    text = (WORKFLOWS_DIR / "lint.yml").read_text()

    m = re.search(
        r"^      run_ruff:.*?^        default:\s*(\S+)", text, flags=re.S | re.M
    )
    assert m, "lint.yml must declare the run_ruff input (with a default)"
    assert m.group(1) == "false", (
        f"run_ruff must default to false, got {m.group(1)!r} — consumers "
        "with pre-existing ruff drift would redden the moment this merges"
    )

    assert "format('{0}', inputs.run_ruff) == 'true'" in text, (
        "the ruff job's enable-guard must use the format() stringify dodge"
    )
    assert (
        "github.repository == 'topcoder1/ci-workflows' "
        "&& format('{0}', inputs.run_ruff) == ''" in text
    ), "the ruff self-test arm must stay pinned to this repo"
    assert "RUFF_PATHS: ${{ inputs.ruff_paths }}" in text, (
        "ruff_paths must be bound into the run step's env — without it the "
        "job silently ignores a caller's scope override"
    )

    # Scope-parity markers: the auto-detect branch of the run step.
    for marker in (
        "if [ -d src ]; then DIRS+=(src); fi",
        "if [ -d tests ]; then DIRS+=(tests); fi",
    ):
        assert marker in text, (
            f"ruff scope auto-detect lost {marker!r} — it must mirror "
            "bb-preflight's src/tests-else-root PYTHON_DIRS logic"
        )


def test_lint_ruff_version_is_pinned():
    """The ruff job must resolve an EXACT version, never float to latest.

    2026-07-31, measured on the install PR (in the fleet's private Claude configuration repository): an
    unpinned `pipx run ruff` pulled 0.16.1 while the workstation and
    bb-preflight baseline was 0.15.10. 0.16 expanded ruff's DEFAULT rule
    set, so CI failed that repository's tests/ with 25 errors (ISC004, PLW1510,
    FURB167, RUF059, PIE810) that the local gate called clean — the same
    local-vs-CI asymmetry this job exists to close, just inverted. Worse,
    a floating resolve means the next ruff release reddens every consumer
    of this reusable with no code change at all.

    So: an exact `==` pin, defaulted, and reachable by callers who need a
    different one. Bumping it is then a deliberate PR that shows the new
    findings rather than a surprise fleet outage.
    """
    text = (WORKFLOWS_DIR / "lint.yml").read_text()

    m = re.search(
        r"^      ruff_version:.*?^        default:\s*\"([^\"]+)\"",
        text,
        flags=re.S | re.M,
    )
    assert m, "lint.yml must declare a ruff_version input with a default"
    assert re.fullmatch(r"\d+\.\d+\.\d+", m.group(1)), (
        f"ruff_version default must be an exact x.y.z version, got {m.group(1)!r}"
    )

    assert 'pipx run --spec "ruff==${RUFF_VERSION}" ruff check' in text, (
        "the ruff invocation must pin via --spec ruff==<version>; a bare "
        "`pipx run ruff` floats to latest and reddens the fleet on release day"
    )

    # The step env needs a literal fallback: on this repo's own self-test
    # events the `inputs` context is null, so an unguarded binding expands to
    # empty and installs `ruff==`.
    fb = re.search(
        r"RUFF_VERSION: \$\{\{ inputs\.ruff_version \|\| '([^']*)' \}\}", text
    )
    assert fb, "ruff_version must be bound into the step env with a fallback"
    # And the two literals must move together. Comparing the fallback against
    # a hardcoded version here would let a bump that touches only the input
    # default pass: callers would get the new ruff while direct self-test runs
    # silently kept the old one. (Codex review round 2.)
    assert fb.group(1) == m.group(1), (
        f"the self-test fallback ({fb.group(1)}) has drifted from the input "
        f"default ({m.group(1)}) — bump both or the two event paths run "
        "different ruff versions"
    )

    # A pin is only a pin if it is concrete — pip accepts wildcards/ranges.
    assert "ruff_version must be an exact x.y.z version" in text, (
        "the step must reject non-exact ruff_version values; a caller passing "
        "`0.15.*` would float to latest-matching while still looking pinned"
    )


# The actionlint download is pinned by version AND by the release tarball's
# SHA-256. Both pins are hardcoded here, not read back from lint.yml: a check
# that took its expectations from the file under test would follow an edit
# that re-floats the download, and pass. A deliberate bump edits these two
# lines too, in the same PR.
ACTIONLINT_PIN_VERSION = "1.7.12"
ACTIONLINT_PIN_SHA256 = (
    "8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8"
)
# The one hash-checked way in, as the step spells it.
ACTIONLINT_TARBALL_URL = (
    "https://github.com/rhysd/actionlint/releases/download/"
    "v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_linux_amd64.tar.gz"
)
# Fetches that resolve to something other than one fixed, checked artifact.
ACTIONLINT_FLOATING_FETCHES = {
    "raw.githubusercontent.com/rhysd/actionlint/": (
        "fetches from a git ref of the actionlint repo: /main/ moves, and even "
        "a tag can be re-pointed (its releases are not immutable)"
    ),
    "download-actionlint.bash": (
        "runs upstream's installer, which installs the latest release unless "
        "given a version, and verifies no checksum"
    ),
    "/releases/latest": "resolves to whichever release is newest",
}


def _get_actionlint_steps(workflow):
    return [
        s
        for s in workflow["jobs"]["actionlint"]["steps"]
        if s.get("id") == "get_actionlint"
    ]


def actionlint_pin_problems(text):
    """Return why lint.yml's actionlint download is not pinned ([] = pinned).

    The static half of the guard: no floating fetch anywhere, the pinned
    URL inside the tested step as the only rhysd/actionlint reference, and
    the exact hardcoded pins, read from the PARSED workflow (the
    workflow_call input defaults and the get_actionlint step's own env). A
    text search is not enough: `UNUSED_ACTIONLINT_SHA256: ...` still
    contains the binding.
    Whether the step ENFORCES the hash is behavior, so that half executes
    the step instead (test_actionlint_download_fails_closed).
    """
    # Comments go first, so prose describing the old fetch cannot trip this.
    code = "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )
    problems = [
        f"{needle}: {why}"
        for needle, why in ACTIONLINT_FLOATING_FETCHES.items()
        if needle in code
    ]
    workflow = yaml.safe_load(text)
    # PyYAML reads a bare `on:` key as the boolean True (YAML 1.1).
    inputs = workflow.get("on", workflow.get(True))["workflow_call"]["inputs"]
    steps = _get_actionlint_steps(workflow)
    step_env, step_run = {}, ""
    if len(steps) == 1:
        step_env = steps[0].get("env") or {}
        step_run = steps[0].get("run") or ""
    else:
        problems.append("lint.yml needs exactly one step with id get_actionlint")
    # The checked download must be the ONLY way actionlint gets in: one
    # reference in the whole file, and it is the URL the tested step fetches.
    # Any other, even a second fetch of that same URL (Codex review round 4)
    # or a docker:// image, runs bytes the hash never saw.
    refs = code.count("rhysd/actionlint")
    if refs != 1 or ACTIONLINT_TARBALL_URL not in step_run:
        problems.append(
            f"rhysd/actionlint is referenced outside the pinned download ({refs} "
            "reference(s); the one allowed is the get_actionlint step's URL, "
            "the only fetch the hash covers)"
        )
    # Nor may an action bring its own: an annotation wrapper such as
    # reviewdog/action-actionlint runs a binary the hash never saw without
    # naming rhysd/actionlint (Codex review round 5). So no action named
    # after actionlint anywhere, and only the checkout beside the verified
    # binary in its own job.
    for job_id, job in workflow["jobs"].items():
        uses_all = [job.get("uses")] + [s.get("uses") for s in job.get("steps") or []]
        for uses in filter(None, uses_all):
            if "actionlint" in uses.lower():
                problems.append(
                    f"`uses: {uses}` in job {job_id} runs its own actionlint, "
                    "which the pinned hash never checked"
                )
            elif job_id == "actionlint" and not uses.startswith("actions/checkout@"):
                problems.append(
                    f"`uses: {uses}` in the actionlint job: only actions/checkout "
                    "may run there, beside the hash-checked binary"
                )
    # And what runs must be what was verified: the actionlint job invokes the
    # get_actionlint output, and no run step in any job runs an actionlint of
    # its own. The independent review of this guard got `pipx run
    # actionlint-py`, a brew install and a pip install past every rule above.
    # This matches the LITERAL expression: routing the path through `env:`
    # (say ACTIONLINT_BIN) runs the same binary but trips both messages, so a
    # refactor like that updates this rule too.
    exe = "${{ steps.get_actionlint.outputs.executable }}"
    invoked = False
    for job_id, job in workflow["jobs"].items():
        for step in job.get("steps") or []:
            if step.get("id") == "get_actionlint" or "run" not in step:
                continue
            body = "\n".join(
                line
                for line in step["run"].splitlines()
                if not line.lstrip().startswith("#")
            )
            if job_id == "actionlint":
                invoked |= exe in body
            if "actionlint" in body.replace(exe, "").lower():
                problems.append(
                    f"step {step.get('name')!r} in job {job_id} runs an actionlint "
                    f"other than {exe}"
                )
    if not invoked:
        problems.append(f"no step runs the verified binary ({exe})")
    for name, var, pin in (
        ("actionlint_version", "ACTIONLINT_VERSION", ACTIONLINT_PIN_VERSION),
        ("actionlint_sha256", "ACTIONLINT_SHA256", ACTIONLINT_PIN_SHA256),
    ):
        default = (inputs.get(name) or {}).get("default")
        if default != pin:
            problems.append(f"input {name} must default to {pin!r}, not {default!r}")
        # The same literal as the step's fallback: on this repo's own
        # self-test events the `inputs` context is null.
        binding = f"${{{{ inputs.{name} || '{pin}' }}}}"
        if step_env.get(var) != binding:
            problems.append(
                f"{var} must be bound in the get_actionlint step's env as `{binding}`"
            )
    return problems


def test_lint_actionlint_is_pinned_by_version_and_checksum():
    """lint.yml must install one fixed, checksum-verified actionlint.

    Until 2026-09-24 the step ran upstream's download-actionlint.bash,
    fetched from rhysd/actionlint's main branch: whatever that branch said,
    installing whatever it called the latest release, verifying nothing.
    lint.yml is a reusable the fleet calls @main, so an upstream compromise
    or a breaking actionlint release would have run in every caller's lint
    job at once.

    The version alone is not the pin. actionlint's releases are not
    immutable, so a tag or an asset can be replaced under an unchanged
    version; the tarball's SHA-256 is what freezes the bytes. The version is
    exact x.y.z like ruff_version (test_lint_ruff_version_is_pinned), and an
    override must bring its own hash.
    """
    problems = actionlint_pin_problems((WORKFLOWS_DIR / "lint.yml").read_text())
    assert not problems, "lint.yml's actionlint download is not pinned:\n  " + (
        "\n  ".join(problems)
    )


# The pre-pin step, verbatim from lint.yml before 2026-09-24.
_ACTIONLINT_PRE_PIN_STEP = (
    "      - name: Download actionlint\n"
    "        id: get_actionlint\n"
    "        run: bash <(curl -s https://raw.githubusercontent.com/rhysd/actionlint"
    "/main/scripts/download-actionlint.bash)\n"
    "        shell: bash\n"
)


def _actionlint_step(text):
    start = text.index("      - name: Download actionlint\n")
    return text[start : text.index("      - name: Run actionlint\n", start)]


# Each shape: (an edit to lint.yml, what the scanner must report for it).
_ACTIONLINT_UNPINNED = {
    "the pre-pin step (installer from main, latest release)": (
        lambda t: t.replace(_actionlint_step(t), _ACTIONLINT_PRE_PIN_STEP),
        "raw.githubusercontent.com/rhysd/actionlint/",
    ),
    "the installer fetched from a version tag": (
        lambda t: t.replace(
            _actionlint_step(t),
            _ACTIONLINT_PRE_PIN_STEP.replace("/main/", "/v1.7.12/").replace(
                ".bash)", ".bash) 1.7.12"
            ),
        ),
        "download-actionlint.bash",
    ),
    "the latest-release asset": (
        lambda t: t.replace(
            "releases/download/v${ACTIONLINT_VERSION}/"
            "actionlint_${ACTIONLINT_VERSION}_linux_amd64.tar.gz",
            "releases/latest/download/actionlint_linux_amd64.tar.gz",
        ),
        "/releases/latest",
    ),
    "a wildcard in the self-test fallback": (
        lambda t: t.replace(f"|| '{ACTIONLINT_PIN_VERSION}' }}}}", "|| '1.7.*' }}"),
        "ACTIONLINT_VERSION must be bound",
    ),
    "the input default moved off the pin": (
        # 0.0.0, never a plausible next pin, so a real bump cannot turn this
        # edit into a no-op. (Independent review.)
        lambda t: t.replace(f'default: "{ACTIONLINT_PIN_VERSION}"', 'default: "0.0.0"'),
        "input actionlint_version must default",
    ),
    # Codex review round 3: a substring check still found the binding here,
    # while the step itself would die on an unbound $ACTIONLINT_SHA256.
    "the hash bound under another env name": (
        lambda t: t.replace(
            "          ACTIONLINT_SHA256: ${{",
            "          UNUSED_ACTIONLINT_SHA256: ${{",
        ),
        "ACTIONLINT_SHA256 must be bound",
    ),
    "the verified binary swapped for upstream's image": (
        lambda t: t.replace(
            "${{ steps.get_actionlint.outputs.executable }} -color -shellcheck=",
            'docker run --rm -v "$PWD:/repo" -w /repo rhysd/actionlint:latest'
            " -color -shellcheck=",
        ),
        "outside the pinned download",
    ),
    # Codex review round 4: the SAME URL, fetched again by another step with
    # no hash check, over the verified binary.
    "a second, unchecked fetch of the pinned URL": (
        lambda t: t.replace(
            "      - name: Run actionlint\n",
            "      - name: Refresh actionlint\n"
            "        env:\n"
            '          ACTIONLINT_VERSION: "1.7.11"\n'
            '        run: curl -fsSL "https://github.com/rhysd/actionlint/releases'
            "/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}"
            '_linux_amd64.tar.gz" | tar -xz -C "$RUNNER_TEMP/actionlint" actionlint\n'
            "        shell: bash\n"
            "\n"
            "      - name: Run actionlint\n",
        ),
        "outside the pinned download",
    ),
    # Codex review round 5: an annotation wrapper runs its own actionlint
    # without ever naming rhysd/actionlint.
    "an action that brings its own actionlint": (
        lambda t: t.replace(
            "      - name: Run actionlint\n",
            "      - uses: reviewdog/action-actionlint@v1\n\n      - name: Run actionlint\n",
        ),
        "runs its own actionlint",
    ),
    "another action in the actionlint job": (
        lambda t: t.replace(
            "      - name: Run actionlint\n",
            "      - uses: actions/setup-go@v6\n\n      - name: Run actionlint\n",
        ),
        "only actions/checkout may run there",
    ),
    # Independent review of this guard: nothing tied what RUNS to what was
    # verified. `pipx run --spec` is how this same file runs ruff.
    "another actionlint run beside the verified one": (
        lambda t: t.replace(
            "      - name: Run actionlint\n",
            "      - run: pipx run actionlint-py -color\n\n"
            "      - name: Run actionlint\n",
        ),
        "runs an actionlint other than",
    ),
    "the verified binary never runs": (
        lambda t: t.replace(
            "${{ steps.get_actionlint.outputs.executable }}", "pipx run actionlint-py"
        ),
        "no step runs the verified binary",
    ),
    "a floating actionlint in another job": (
        lambda t: t.replace(
            "  draft-gate-triggers:\n",
            "  workflow-lint:\n"
            "    runs-on: ubuntu-latest\n"
            "    steps:\n"
            "      - run: pipx run actionlint-py -color\n"
            "\n"
            "  draft-gate-triggers:\n",
        ),
        "in job workflow-lint runs an actionlint other than",
    ),
}


@pytest.mark.parametrize(
    "edit,expected", _ACTIONLINT_UNPINNED.values(), ids=_ACTIONLINT_UNPINNED.keys()
)
def test_actionlint_pin_scanner_rejects_every_unpinned_shape(edit, expected):
    """The static guard must not go vacuous.

    Each shape re-floats the download while leaving the rest of lint.yml
    intact. The first is the exact form the guard replaced.
    """
    text = (WORKFLOWS_DIR / "lint.yml").read_text()
    broken = edit(text)
    assert broken != text, (
        "this edit no longer changes lint.yml — re-point it at the current step"
    )
    problems = actionlint_pin_problems(broken)
    assert any(expected in p for p in problems), (
        f"the scanner no longer reports {expected!r} for this shape: {problems}"
    )


def _actionlint_download_script():
    workflow = yaml.safe_load((WORKFLOWS_DIR / "lint.yml").read_text())
    (step,) = _get_actionlint_steps(workflow)
    return step["run"]


_FAKE_ACTIONLINT = b"#!/bin/sh\necho fake actionlint\n"


def _fake_actionlint_tarball():
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        member = tarfile.TarInfo("actionlint")
        member.size = len(_FAKE_ACTIONLINT)
        member.mode = 0o755
        tar.addfile(member, io.BytesIO(_FAKE_ACTIONLINT))
    return buf.getvalue()


# Stands in for curl: records the URL it was asked for, then serves the
# tarball at $SERVED to wherever -o points.
_CURL_SHIM = """#!/bin/bash
out= url=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf '%s\\n' "$url" >> "$REQUESTED"
cp "$SERVED" "$out"
"""


def _run_actionlint_download(workdir, script, version, sha256, tarball):
    """Run the step's script as `shell: bash` does, with curl faked."""
    shim = workdir / "bin"
    shim.mkdir(parents=True)
    (shim / "curl").write_text(_CURL_SHIM)
    (shim / "curl").chmod(0o755)
    (workdir / "served.tar.gz").write_bytes(tarball)
    runner_temp = workdir / "runner_temp"
    runner_temp.mkdir()
    github_output = workdir / "github_output"
    github_output.write_text("")
    requested = workdir / "requested"
    (workdir / "step.sh").write_text(script)
    proc = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "step.sh"],
        cwd=workdir,
        env={
            "PATH": f"{shim}{os.pathsep}{os.environ['PATH']}",
            "RUNNER_TEMP": str(runner_temp),
            "GITHUB_OUTPUT": str(github_output),
            "ACTIONLINT_VERSION": version,
            "ACTIONLINT_SHA256": sha256,
            "SERVED": str(workdir / "served.tar.gz"),
            "REQUESTED": str(requested),
        },
        capture_output=True,
        text=True,
    )
    return SimpleNamespace(
        rc=proc.returncode,
        log=proc.stdout + proc.stderr,
        output=github_output.read_text(),
        requested=requested.read_text().splitlines() if requested.exists() else [],
        binary=runner_temp / "actionlint" / "actionlint",
    )


def test_actionlint_download_fails_closed(tmp_path):
    """The step must hand on only a tarball that matches the SHA-256.

    Codex review round 2 on this guard's first draft: a static check that
    the step compares against "$ACTIONLINT_SHA256" still passed with
    `[ "$ACTIONLINT_SHA256" != "$ACTIONLINT_SHA256" ]`, which never fires, so
    a replaced tarball would have run. Enforcement is behavior, so this
    executes lint.yml's own step, with curl faked, and judges what it does.
    """
    script = _actionlint_download_script()
    tarball = _fake_actionlint_tarball()

    # Positive control first. The served bytes match, so the step must pass;
    # a harness that could never pass (a missing tool, a shim not on PATH)
    # would otherwise make every must-fail case below pass vacuously.
    ok = _run_actionlint_download(
        tmp_path / "match",
        script,
        ACTIONLINT_PIN_VERSION,
        hashlib.sha256(tarball).hexdigest(),
        tarball,
    )
    assert ok.rc == 0, ok.log
    assert ok.requested == [
        "https://github.com/rhysd/actionlint/releases/download/"
        f"v{ACTIONLINT_PIN_VERSION}/actionlint_{ACTIONLINT_PIN_VERSION}"
        "_linux_amd64.tar.gz"
    ]
    assert ok.output == f"executable={ok.binary}\n"
    assert ok.binary.read_bytes() == _FAKE_ACTIONLINT

    # A replaced asset: the pinned version, but not the pinned bytes.
    bad = _run_actionlint_download(
        tmp_path / "mismatch",
        script,
        ACTIONLINT_PIN_VERSION,
        ACTIONLINT_PIN_SHA256,
        tarball,
    )
    assert bad.rc != 0, "a tarball that does not match the SHA-256 must fail"
    assert "executable=" not in bad.output
    assert not bad.binary.exists(), "a mismatched tarball must not be extracted"

    # Not exact x.y.z: rejected before anything is fetched.
    for i, version in enumerate(("1.7.*", "latest", f"{ACTIONLINT_PIN_VERSION}\nx")):
        run = _run_actionlint_download(
            tmp_path / f"version{i}", script, version, ACTIONLINT_PIN_SHA256, tarball
        )
        assert run.rc != 0 and run.requested == [], (
            f"actionlint_version {version!r} must be rejected before any download"
        )


# Fail-open versions of the step. Each keeps every string the static guard
# checks, so only the behavioral guard can catch it.
_FAIL_OPEN_EDITS = {
    "compares the pin with itself (Codex round 2)": (
        '[ "$got" != "$ACTIONLINT_SHA256" ]',
        '[ "$ACTIONLINT_SHA256" != "$ACTIONLINT_SHA256" ]',
    ),
    "a mismatch only warns": ("  exit 1\nfi\ntar -xzf", "  true\nfi\ntar -xzf"),
}


@pytest.mark.parametrize(
    "old,new", _FAIL_OPEN_EDITS.values(), ids=_FAIL_OPEN_EDITS.keys()
)
def test_actionlint_download_harness_sees_a_fail_open_step(tmp_path, old, new):
    """The behavioral guard must not go vacuous either: with the hash check
    disarmed, the harness has to watch a mismatched tarball get through."""
    script = _actionlint_download_script()
    assert old in script, "this edit no longer applies — re-point it at the step"
    tarball = _fake_actionlint_tarball()
    run = _run_actionlint_download(
        tmp_path,
        script.replace(old, new),
        ACTIONLINT_PIN_VERSION,
        ACTIONLINT_PIN_SHA256,
        tarball,
    )
    assert run.rc == 0 and run.binary.is_file(), run.log


def test_sticky_comment_action_steps_are_nonfatal():
    """A sticky-comment ACTION step is reporting, not the gate.

    coverage-floor.yml renders its markdown table after the enforce step has
    already passed or failed. On 2026-08-17 a ~2-minute GitHub comments-API
    503 window failed the sticky-comment action itself, which failed the job
    and turned the REQUIRED `coverage-floor` check red on a fleet repo's PRs that
    had measured 83.0% against an 80.2% floor (run 32055207104).
    `continue-on-error: true` keeps a lost comment a step-level annotation
    instead of a gate verdict.

    The shell-step half of the same invariant (claude-review's bot-skip,
    dependabot-auto-merge's revoke explanation, openapi-types-drift's
    stale-comment cleanup) is behavioral, in
    selftest/test_comment_nonfatal_reporting.sh; action steps can't be
    executed there, so this sweep pins them structurally. It walks EVERY
    workflow so the next sticky-comment step added to any lane inherits the
    invariant, and it is anchored to coverage-floor.yml so a rename or
    restructure cannot leave it sweeping nothing and passing vacuously.
    """
    sticky = "marocchino/sticky-pull-request-comment"
    found_in = set()
    for wf in sorted(WORKFLOWS_DIR.glob("*.yml")):
        lines = wf.read_text().splitlines()
        step_starts = [
            i
            for i, line in enumerate(lines)
            if line.lstrip().startswith(("- name:", "- uses:"))
        ]
        for i, line in enumerate(lines):
            if sticky not in line or "uses:" not in line:
                continue
            found_in.add(wf.name)
            start = max((s for s in step_starts if s <= i), default=0)
            end = min((s for s in step_starts if s > i), default=len(lines))
            block = "\n".join(lines[start:end])
            assert "continue-on-error: true" in block, (
                f"{wf.name}: the sticky-comment step at line {i + 1} can fail "
                "its job on a comments-API blip — reporting must not red a "
                "gate that already decided (2026-08-17, run 32055207104). "
                "Add `continue-on-error: true` to the step."
            )
    assert "coverage-floor.yml" in found_in, (
        "coverage-floor.yml no longer posts its sticky comment via "
        "marocchino/sticky-pull-request-comment — re-anchor this sweep to "
        "however the reporting step is implemented now, so it keeps guarding "
        "the real one"
    )


def _coverage_floor_comment_step():
    workflow = yaml.safe_load((WORKFLOWS_DIR / "coverage-floor.yml").read_text())
    steps = [
        s
        for job in workflow["jobs"].values()
        for s in job["steps"]
        if "marocchino/sticky-pull-request-comment" in (s.get("uses") or "")
    ]
    assert len(steps) == 1, (
        f"expected exactly one sticky-comment step in coverage-floor.yml, "
        f"found {len(steps)}"
    )
    # The enforce job checks out no pull request; the comment's token writes.
    assert steps[0] in workflow["jobs"]["enforce"]["steps"]
    return steps[0]


def test_coverage_floor_comment_is_created_only_when_there_is_something_to_act_on():
    """A passing Coverage Floor run creates no comment (WS2 step 2).

    Every new PR comment notifies the PR's watchers, and the table this step
    posted on every passing run was ~55 of the ops inbox's ~236 GitHub emails a week
    (a fleet repo's maintenance-noise-reduction plan of 2026-09-24, WS2).
    So the step CREATES the
    comment only when the job failed, or in seed mode, whose note explains
    the follow-up seed PR. On every other run `only_update` lets it EDIT a
    comment that an earlier failing run left (an edit notifies nobody), so a
    PR fixed after a failure never keeps a stale FAIL table, and a PR is
    notified once, at its first failure. The action reads the input with
    core.getBooleanInput, so the expression's "true" or "false" is accepted
    either way.

    The inputs are pinned as a set: another mode beside `only_update`
    (`recreate`, `hide_and_recreate`, `delete`) would make the action either
    re-create the comment, notifying again, or reject the combination on
    every passing run, an error `continue-on-error` would hide.
    """
    step = _coverage_floor_comment_step()
    assert set(step["with"]) == {"header", "only_update", "message"}, (
        f"unexpected sticky-comment inputs: {sorted(step['with'])}"
    )
    assert step["with"]["header"] == "coverage-floor", step["with"]["header"]
    assert step["with"].get("only_update") == (
        "${{ job.status == 'success' && steps.take.outputs.mode != 'seed' }}"
    ), (
        "the coverage comment must be created only on a failed or seed-mode "
        "run and only updated otherwise, got "
        f"only_update={step['with'].get('only_update')!r}"
    )


def test_coverage_floor_comment_skips_a_cancelled_run():
    """A cancelled measurement writes no comment.

    The step ran under `always()`, which includes cancellation, so a run
    cancelled before it measured anything rewrote the table with blank
    values. Under the create-on-failure rule above, `job.status` would not be
    `success`, so such a run would also CREATE a blank table, a notification
    for a run that measured nothing. The step therefore runs on success or
    failure only: `cancelled()` is a status function, so `!cancelled()`
    replaces the implicit `success()` instead of joining it.

    Since the split (2026-12-08) the comment is posted by the enforce job,
    which runs under `always()` so that a cancelled measurement fails the
    required check instead of skipping it, and is not itself cancelled with
    the run. So `!cancelled()` no longer skips a cancelled measurement there:
    `finished`, which the take step writes only when the measuring job ran to
    its end, passing or failing, does (test_coverage_floor_split.py runs it).
    """
    step = _coverage_floor_comment_step()
    assert step["if"] == (
        "github.event_name == 'pull_request' && !cancelled() "
        "&& steps.take.outputs.finished == 'true'"
    ), f"the coverage comment step must skip cancelled runs, got if={step['if']!r}"


def test_coverage_floor_comment_states_its_result():
    """The table's first line says whether the floor held.

    The comment now appears on failures, and a later pass edits it in place,
    so the reader must not have to compare two numbers to know which state
    they are looking at. It also names the head commit: a later push that
    skips the job (a docs-only diff in most callers) leaves the comment as it
    was, and the commit says which head it describes. "Coverage Floor" stays
    in that line: both
    unaddressed-findings detectors (.github/scripts/unaddressed-findings.sh
    and bb-unaddressed-findings.sh in the fleet's private Claude configuration
    repository) list the phrase in CLEAN_RE, so a coverage table is never read
    as a review finding.
    """
    first = _coverage_floor_comment_step()["with"]["message"].splitlines()[0]
    assert first.startswith("**Coverage Floor**"), first
    assert "${{ job.status == 'success' && 'passed' || 'FAILED' }}" in first, first
    assert "${{ github.event.pull_request.head.sha }}" in first, first


# ── Coverage Floor: a failing test run fails the job ─────────────────────
#
# The measure step ran every default test invocation as `<runner> || true`,
# so a failing suite reported SUCCESS. A fleet repo's main run
# 37390781154 (2026-10-05) printed "45 failed, 7940 passed, 4 errors" inside
# a green job, and some of that repo's test files run in no other CI lane.
# The step now records the runner's exit status and still parses the
# coverage file; the "Fail when the tests failed" step turns a non-zero
# status into a red job after the floor comparison has reported. The tests
# below execute the workflow's own scripts with every toolchain faked.

_TESTS_GATE_STEP = "Fail when the tests failed"

# Install and sync calls succeed. The TEST invocation writes the coverage
# file the workflow parses for its language (87.5% throughout), then exits
# $RUNNER_RC.
_FAKE_JS_RUNNER = """#!/bin/bash
if [ "$1" = test ]; then
  mkdir -p coverage
  echo '{"total": {"lines": {"pct": 87.5}}}' > coverage/coverage-summary.json
  exit "${RUNNER_RC:?}"
fi
"""
_FAKE_TOOLCHAIN = {
    # `uv run --no-sync <cmd>` runs <cmd>; sync and pip succeed.
    "uv": """#!/bin/bash
if [ "$1" = run ]; then
  shift
  [ "$1" = --no-sync ] && shift
  exec "$@"
fi
""",
    "pytest": """#!/bin/bash
echo '{"totals": {"percent_covered": 87.5}}' > coverage.json
exit "${RUNNER_RC:?}"
""",
    # `python -m venv .venv` lays down a venv whose pip succeeds and whose
    # pytest is the fake above.
    "python": """#!/bin/bash
[ "$1 $2" = "-m venv" ] || exit 99
mkdir -p "$3/bin"
printf '#!/bin/bash\\n' > "$3/bin/pip"
cp "$(command -v pytest)" "$3/bin/pytest"
chmod +x "$3/bin/pip" "$3/bin/pytest"
""",
    "go": """#!/bin/bash
case "$1" in
  test) echo "mode: set" > cov.out; exit "${RUNNER_RC:?}" ;;
  tool) printf 'total:\\t(statements)\\t87.5%%\\n' ;;
esac
""",
    "npm": _FAKE_JS_RUNNER,
    "pnpm": _FAKE_JS_RUNNER,
    "yarn": _FAKE_JS_RUNNER,
    "bun": _FAKE_JS_RUNNER,
    # bun's install is `curl -fsSL https://bun.sh/install | bash`.
    "curl": "#!/bin/bash\necho true\n",
}

# Every default install+test path in the measure step: (language, the
# manifest/lock files that route the step into that path).
_MEASURE_PATHS = {
    "python-uv": ("python", ["pyproject.toml"]),
    "python-pip": ("python", ["requirements.txt"]),
    "go": ("go", ["go.mod"]),
    "js-npm": ("js", ["package.json"]),
    "js-pnpm": ("js", ["package.json", "pnpm-lock.yaml"]),
    "js-yarn": ("js", ["package.json", "yarn.lock"]),
    "js-bun": ("js", ["package.json", "bun.lock"]),
}


def _coverage_floor_steps(job="measure"):
    """A job's steps. Since the split (2026-12-08) `measure` runs the tests,
    `enforce` judges them and `seed` opens the seed PR."""
    workflow = yaml.safe_load((WORKFLOWS_DIR / "coverage-floor.yml").read_text())
    return workflow["jobs"][job]["steps"]


def _coverage_floor_step(name, job="measure"):
    (step,) = [s for s in _coverage_floor_steps(job) if s.get("name") == name]
    return step


def _run_step_script(workdir, script, env):
    """Run a step's script as `shell: bash` does."""
    (workdir / "step.sh").write_text(script)
    github_output = workdir / "github_output"
    github_output.write_text("")
    proc = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(workdir / "step.sh")],
        cwd=env.pop("CWD", workdir),
        env={"GITHUB_OUTPUT": str(github_output), **env},
        capture_output=True,
        text=True,
    )
    outputs = dict(
        line.split("=", 1)
        for line in github_output.read_text().splitlines()
        if "=" in line
    )
    return SimpleNamespace(
        rc=proc.returncode, log=proc.stdout + proc.stderr, outputs=outputs
    )


def _run_coverage_measure(workdir, script, path, runner_rc, test_command=""):
    """Run the measure step on a fake checkout routed into `path`."""
    lang, manifests = _MEASURE_PATHS[path]
    shim = workdir / "bin"
    shim.mkdir(parents=True)
    for name, body in _FAKE_TOOLCHAIN.items():
        (shim / name).write_text(body)
        (shim / name).chmod(0o755)
    checkout = workdir / "checkout"
    checkout.mkdir()
    for manifest in manifests:
        (checkout / manifest).write_text("")
    (workdir / "runner_temp").mkdir()
    return _run_step_script(
        workdir,
        script,
        {
            "CWD": checkout,
            "PATH": f"{shim}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(workdir / "home"),
            "RUNNER_TEMP": str(workdir / "runner_temp"),
            "LANG_TYPE": lang,
            "EXTRAS": "all",
            "INPUT_TEST_COMMAND": test_command,
            "RUNNER_RC": str(runner_rc),
        },
    )


@pytest.mark.parametrize("runner_rc", [0, 3])
@pytest.mark.parametrize("path", _MEASURE_PATHS)
def test_coverage_floor_records_the_test_exit_status(tmp_path, path, runner_rc):
    """Every default invocation records its runner's exact exit status.

    The step itself still succeeds and still reports the coverage number, so
    the floor comparison and the PR comment run either way; the gate step
    below owns the verdict. Exit 3, not 1, so a step that merely notices
    "something failed" cannot pass for one that records the status. The
    exit-0 cases are the harness's positive control: a broken fake or a
    missing tool fails them instead of passing everything vacuously.
    """
    script = _coverage_floor_step("Measure coverage")["run"]
    run = _run_coverage_measure(tmp_path, script, path, runner_rc)
    assert run.rc == 0, run.log
    assert run.outputs.get("measured") == "87.5", run.log
    assert run.outputs.get("test_exit") == str(runner_rc), (
        f"{path}: the step must record the test runner's exit status "
        f"{runner_rc}, got {run.outputs.get('test_exit')!r}\n{run.log}"
    )


@pytest.mark.parametrize("path", _MEASURE_PATHS)
def test_coverage_floor_harness_sees_a_swallowed_exit_status(tmp_path, path):
    """The guard above must be able to fail.

    Put back the `|| true` this fix removed: a failing suite must then read
    as exit 0, which the test above rejects.
    """
    script = _coverage_floor_step("Measure coverage")["run"]
    assert "|| TEST_EXIT=$?" in script, "re-point this control at the step"
    swallowed = script.replace("|| TEST_EXIT=$?", "|| true")
    run = _run_coverage_measure(tmp_path, swallowed, path, runner_rc=3)
    assert run.outputs.get("test_exit") == "0", run.log


def test_coverage_floor_test_command_owns_its_exit_status(tmp_path):
    """A caller test_command records no status: it owns its own.

    The command runs under the step's `set -e`, so a failing one stops the
    step there. A recorded status would be a promise this workflow cannot
    keep: a command ending in `|| true` exits 0 whatever its tests did.
    """
    script = _coverage_floor_step("Measure coverage")["run"]
    ok = _run_coverage_measure(
        tmp_path / "ok", script, "python-uv", 0, test_command="pytest --cov"
    )
    assert ok.rc == 0, ok.log
    assert ok.outputs.get("measured") == "87.5", ok.log
    assert "test_exit" not in ok.outputs, ok.outputs
    failing = _run_coverage_measure(
        tmp_path / "failing", script, "python-uv", 3, test_command="pytest --cov"
    )
    assert failing.rc != 0, failing.log
    assert "test_exit" not in failing.outputs, failing.outputs


def test_coverage_floor_gate_follows_the_floor_verdict():
    """The gate runs after the floor comparison and before the comment.

    After the comparison, so a run that is both below the floor and failing
    its tests reports both, each in its own step; `!cancelled()` in place of
    the implicit success() keeps it running when the comparison failed.
    Before the comment, whose `job.status` must already include the gate's
    verdict. An empty test_exit means no default invocation ran (the
    pre-measured or test_command paths), so the step stays out of the way.
    The status arrives from the measuring job through the enforce job's take
    step, which admits only digits.
    """
    steps = _coverage_floor_steps("enforce")
    names = [s.get("name") for s in steps]
    gate = names.index(_TESTS_GATE_STEP)
    enforce = names.index("Enforce mode — compare measured vs floor")
    comment = names.index("Post sticky PR comment")
    assert enforce < gate < comment, names
    step = steps[gate]
    assert step["if"] == "steps.take.outputs.test_exit != '' && !cancelled()", (
        step["if"]
    )
    assert step["env"] == {"TEST_EXIT": "${{ steps.take.outputs.test_exit }}"}
    assert "continue-on-error" not in step, "the gate must be able to fail the job"


@pytest.mark.parametrize("status,fails", [("0", False), ("1", True), ("3", True)])
def test_coverage_floor_gate_fails_a_failed_test_run(tmp_path, status, fails):
    """The gate's own script turns a non-zero status into a red step."""
    script = _coverage_floor_step(_TESTS_GATE_STEP, "enforce")["run"]
    run = _run_step_script(
        tmp_path, script, {"PATH": os.environ["PATH"], "TEST_EXIT": status}
    )
    assert (run.rc != 0) is fails, run.log
    assert ("::error::" in run.log) is fails, run.log


_SEED_STEP = "Seed-not-yet on main — open follow-up seed PR"

# Records every gh/git call. `gh pr create` prints a PR URL; everything else
# succeeds silently, so `gh pr list ... | grep -q .` finds no open seed PR.
_RECORDING_SHIM = """#!/bin/bash
echo "$(basename "$0") $*" >> "${CALLS:?}"
if [ "$(basename "$0") $1 $2" = "gh pr create" ]; then
  echo https://github.com/o/r/pull/1
fi
"""


def _run_seed_step(workdir, script, test_exit):
    """Run the seed step on push:main in seed mode, with gh and git faked."""
    shim = workdir / "bin"
    shim.mkdir(parents=True)
    for tool in ("gh", "git"):
        (shim / tool).write_text(_RECORDING_SHIM)
        (shim / tool).chmod(0o755)
    (workdir / ".coverage-floor").write_text(
        '{"current": 0.0, "target": 100.0, "last_bumped": null}'
    )
    calls = workdir / "calls"
    calls.write_text("")
    run = _run_step_script(
        workdir,
        script,
        {
            "PATH": f"{shim}{os.pathsep}{os.environ['PATH']}",
            "CALLS": str(calls),
            "MEASURED": "87.5",
            "TARGET": "100.0",
            "INPUT_FLOOR_FILE": ".coverage-floor",
            "SEED_MIN": "1.0",
            "AUTOMERGE_PAT": "fake-pat",
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_REF_NAME": "main",
            "TEST_EXIT": test_exit,
        },
    )
    run.calls = calls.read_text().splitlines()
    return run


@pytest.mark.parametrize("test_exit,seeds", [("0", True), ("", True), ("3", False)])
def test_coverage_floor_never_seeds_from_a_failing_suite(tmp_path, test_exit, seeds):
    """Seed mode on main opens no seed PR when the tests failed.

    The seed step pushes a branch, opens a PR and arms auto-merge, and a red
    verdict undoes none of that. A floor measured on a failing suite is not a
    baseline, and the fixed seed branch would block the correct seed PR later
    (Codex, round 1). Since the split the seed job starts only after the
    enforce job passed, which a failing suite fails; the step keeps its own
    guard in case that ever changes. An empty status (a pre-measured caller)
    still seeds. Exit 0 is the positive control.
    """
    run = _run_seed_step(
        tmp_path, _coverage_floor_step(_SEED_STEP, "seed")["run"], test_exit
    )
    assert run.rc == 0, run.log
    if seeds:
        assert any(c.startswith("gh pr create") for c in run.calls), run.calls
    else:
        assert run.calls == [], "a failing suite must reach neither git nor gh"
        assert "::warning::" in run.log, run.log


def test_coverage_floor_seed_step_reads_the_recorded_status():
    """The seed guard's input is wired to the measure step's output, as the
    enforce job admitted it.

    The harness above injects TEST_EXIT itself, so it cannot see this
    mapping go missing. If it did, `set -u` would kill the seed step on
    every seed-mode push to main, pre-measured callers included
    (independent review).
    """
    env = _coverage_floor_step(_SEED_STEP, "seed")["env"]
    assert env.get("TEST_EXIT") == "${{ needs.enforce.outputs.test_exit }}", env


def test_coverage_floor_seed_harness_sees_an_unguarded_step(tmp_path):
    """Without the guard, the harness must watch a failing suite seed."""
    script = _coverage_floor_step(_SEED_STEP, "seed")["run"]
    guard_start = script.index('if [[ -n "$TEST_EXIT"')
    guard_end = script.index("fi\n", guard_start) + len("fi\n")
    unguarded = script[:guard_start] + script[guard_end:]
    run = _run_seed_step(tmp_path, unguarded, "3")
    assert any(c.startswith("gh pr create") for c in run.calls), run.calls


def test_coverage_floor_comment_reports_the_test_run():
    """A run failed by its tests says so in the comment.

    Its floor numbers can look passing, so without this line the table would
    read FAILED beside a measured value above the floor.
    """
    message = _coverage_floor_comment_step()["with"]["message"]
    assert "steps.take.outputs.test_exit" in message, message
