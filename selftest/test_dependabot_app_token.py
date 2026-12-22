"""dependabot-auto-merge can arm as a GitHub App instead of a user's PAT.

whois-api-llc/wxa_webcat#2210 (2026-12): wxa-secrets' Dependabot caller maps
AUTOMERGE_PAT, its owner's own token, so every bump is armed and merged as
that user (wxa-secrets#52 was armed 19 seconds after Dependabot opened it). An
App's installation token does what the PAT is there for, a merge that still
fires the caller's push workflows, with no user's token in the job. A caller
cannot mint the token and hand it over: a job that calls a reusable has no
steps, and a job output holding a secret is dropped. So the reusable mints it
itself, from two optional settings, the input app_client_id and the secret
app_private_key.

Each case evaluates the SHIPPED `if:` and `env:` of the arm and revoke jobs
with the selftests' shared expression evaluator, step by step in job order
(a failed step skips every later step without a status function), and runs
the SHIPPED script of the step that checks the two settings:

1. A caller with neither setting, which is every caller until one opts in: no
   App step runs, and the arm's GH_TOKEN and USING_PAT are what they were
   (the PAT when mapped, else GITHUB_TOKEN).
2. Both settings: the check passes; the mint runs for a patch bump and for a
   minor bump with allow_minor, never for a github_actions or major bump; the
   arm uses the App's token, even when automerge_pat is mapped too, with
   USING_PAT=1.
3. One setting alone: the check fails the job with an error that names both
   settings, so nothing after it runs: no mint, and no arm with another token.
   A mint that fails ends the job the same way.
4. The revoke job: its mint carries continue-on-error, so a failed mint never
   stops the revoke; with a token the fallback is the App's, without one it
   is what it was.
5. Structure: both mints use actions/create-github-app-token pinned to one
   commit SHA, ask for exactly Contents and Pull requests write, and name no
   owner, repositories or skip-token-revoke; the file uses no other action but
   fetch-metadata; both settings stay optional.
   Negative control: the evaluator reads an `if:` that left out the setting
   check as arming with the PAT, so case 3 can fail.
"""

import os
import re
import subprocess
from pathlib import Path

import pytest
import yaml

# The GitHub-expression subset evaluator shared by the selftests: a construct
# it cannot read raises instead of evaluating wrong.
from selftest.test_safe_paths_standing_arm_revoke import step_env, step_runs

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github" / "workflows" / "dependabot-auto-merge.yml"
TEXT = WF.read_text()
DOC = yaml.safe_load(TEXT)
JOBS = DOC["jobs"]
# PyYAML reads the bare `on:` key as the boolean True (YAML 1.1).
CALL = DOC.get("on", DOC.get(True))["workflow_call"]
DEFAULTS = {name: spec.get("default", "") for name, spec in CALL["inputs"].items()}

CHECK = "Check the App settings"
META = "Fetch Dependabot metadata"
MINT = "Mint the App's token"
ARM = "Auto-merge patch (and optionally minor) bumps"
REVOKE = "Revoke the arm if a non-bot commit is present"

# Typed here, not read from the file under test.
APP_ACTION = "actions/create-github-app-token"
META_ACTION = "dependabot/fetch-metadata"
GITHUB_TOKEN = "ghs_github_token_stub"
PAT = "pat_stub"
APP_TOKEN = "ghs_app_token_stub"
CLIENT_ID = "Iv23liStubClientId00"
KEY = "-----BEGIN RSA PRIVATE KEY-----\nstub\n-----END RSA PRIVATE KEY-----\n"

PATCH = ("npm_and_yarn", "version-update:semver-patch")
MINOR = ("npm_and_yarn", "version-update:semver-minor")
MAJOR = ("npm_and_yarn", "version-update:semver-major")
ACTIONS_BUMP = ("github_actions", "version-update:semver-patch")


def steps_of(job):
    return {step["name"]: step for step in JOBS[job]["steps"]}


def context(client_id="", key="", pat="", allow_minor=True):
    secrets = {"GITHUB_TOKEN": GITHUB_TOKEN}
    if key:
        secrets["app_private_key"] = key
    if pat:
        secrets["automerge_pat"] = pat
    return {
        "github": {"actor": "dependabot[bot]", "repository": "acme/fixture"},
        "inputs": {**DEFAULTS, "app_client_id": client_id, "allow_minor": allow_minor},
        "secrets": secrets,
        "steps": {},
        "env": {},
    }


def run_check(step, ctx):
    """The check step's SHIPPED script, with its SHIPPED env and the job's."""
    proc = subprocess.run(
        ["bash", "-e", "-c", step["run"]],
        env={"PATH": os.environ["PATH"], **ctx["env"], **step_env(step, ctx)},
        capture_output=True,
        text=True,
        timeout=60,
    )
    return proc.returncode, proc.stdout + proc.stderr


def run_arm_job(ctx, bump=PATCH, mint_fails=False):
    """The arm job's steps in order, as Actions runs them. Returns what ran,
    the check step's log, and the arm step's env when the arm step ran."""
    ctx["env"] = step_env({"env": JOBS["auto-merge"]["env"]}, ctx)
    ran, log, arm_env, failed = [], "", None, False
    for step in JOBS["auto-merge"]["steps"]:
        if not step_runs(step, ctx, failed):
            continue
        ran.append(step["name"])
        if step["name"] == CHECK:
            rc, log = run_check(step, ctx)
            failed = failed or rc != 0
        elif step["name"] == META:
            ecosystem, update = bump
            ctx["steps"]["meta"] = {
                "outputs": {"package-ecosystem": ecosystem, "update-type": update}
            }
        elif step["name"] == MINT:
            if mint_fails:
                failed = True
            else:
                ctx["steps"]["app"] = {"outputs": {"token": APP_TOKEN}}
        elif step["name"] == ARM:
            arm_env = step_env(step, ctx)
    return ran, log, arm_env


# ---------------------------------------------------------------------------
# 1. Every caller today: nothing changes.
# ---------------------------------------------------------------------------
@pytest.mark.parametrize("pat, token, using", [("", GITHUB_TOKEN, "0"), (PAT, PAT, "1")])
def test_a_caller_without_the_app_arms_as_before(pat, token, using):
    ran, _, env = run_arm_job(context(pat=pat))
    assert ran == [META, ARM]
    assert (env["GH_TOKEN"], env["USING_PAT"]) == (token, using)


# ---------------------------------------------------------------------------
# 2. Both settings: the App arms, the PAT is not used.
# ---------------------------------------------------------------------------
@pytest.mark.parametrize("pat", ["", PAT], ids=["app-only", "app-and-pat"])
@pytest.mark.parametrize("bump", [PATCH, MINOR], ids=["patch", "minor"])
def test_both_settings_arm_with_the_apps_token(pat, bump):
    ran, log, env = run_arm_job(context(CLIENT_ID, KEY, pat), bump)
    assert ran == [CHECK, META, MINT, ARM]
    assert "Arming as the GitHub App" in log
    assert (env["GH_TOKEN"], env["USING_PAT"]) == (APP_TOKEN, "1")


@pytest.mark.parametrize(
    "bump, allow_minor",
    [(ACTIONS_BUMP, True), (MAJOR, True), (MINOR, False)],
    ids=["github-actions", "major", "minor-not-allowed"],
)
def test_no_token_is_minted_for_a_bump_the_job_does_not_arm(bump, allow_minor):
    ran, _, env = run_arm_job(context(CLIENT_ID, KEY, allow_minor=allow_minor), bump)
    assert ran == [CHECK, META]
    assert env is None


# ---------------------------------------------------------------------------
# 3. One setting alone, or a failed mint: nothing arms with another token.
# ---------------------------------------------------------------------------
@pytest.mark.parametrize("pat", ["", PAT], ids=["no-pat", "pat"])
@pytest.mark.parametrize(
    "client_id, key", [(CLIENT_ID, ""), ("", KEY)], ids=["client-id-only", "key-only"]
)
def test_one_setting_alone_fails_the_job_before_anything_arms(client_id, key, pat):
    ran, log, env = run_arm_job(context(client_id, key, pat))
    assert ran == [CHECK]
    assert env is None
    assert "::error::" in log
    assert "app_client_id" in log and "app_private_key" in log
    assert KEY not in log and "BEGIN" not in log  # the key itself is never echoed


def test_a_failed_mint_arms_nothing():
    ran, _, env = run_arm_job(context(CLIENT_ID, KEY, PAT), mint_fails=True)
    assert ran == [CHECK, META, MINT]
    assert env is None


# ---------------------------------------------------------------------------
# 4. The revoke job: the App's token is only its fallback.
# ---------------------------------------------------------------------------
@pytest.mark.parametrize(
    "client_id, key, pat, minted, token, using",
    [
        ("", "", "", False, GITHUB_TOKEN, "0"),
        ("", "", PAT, False, PAT, "1"),
        (CLIENT_ID, KEY, "", True, APP_TOKEN, "1"),
        (CLIENT_ID, KEY, PAT, True, APP_TOKEN, "1"),
        (CLIENT_ID, KEY, "", False, GITHUB_TOKEN, "0"),  # the mint failed
        (CLIENT_ID, KEY, PAT, False, PAT, "1"),  # the mint failed
    ],
)
def test_the_revoke_runs_whatever_the_mint_does(client_id, key, pat, minted, token, using):
    ctx = context(client_id, key, pat)
    ctx["env"] = step_env({"env": JOBS["revoke-stale-arm"]["env"]}, ctx)
    steps = steps_of("revoke-stale-arm")
    mint_runs = step_runs(steps[MINT], ctx, False)
    assert mint_runs == bool(client_id and key)
    if minted:
        ctx["steps"]["app"] = {"outputs": {"token": APP_TOKEN}}
    # continue-on-error turns a failed mint into a success for later steps.
    assert steps[MINT].get("continue-on-error") is True
    assert step_runs(steps[REVOKE], ctx, False)
    env = step_env(steps[REVOKE], ctx)
    assert (env["GH_TOKEN"], env["USING_PAT"], env["BOT_TOKEN"]) == (token, using, GITHUB_TOKEN)


# ---------------------------------------------------------------------------
# 5. Structure.
# ---------------------------------------------------------------------------
def test_both_mints_are_pinned_and_ask_for_two_permissions_only():
    mints = [steps_of(job)[MINT] for job in ("auto-merge", "revoke-stale-arm")]
    for mint in mints:
        action, _, sha = mint["uses"].partition("@")
        assert action == APP_ACTION
        assert re.fullmatch(r"[0-9a-f]{40}", sha), mint["uses"]
        assert mint["with"] == {
            "client-id": "${{ inputs.app_client_id }}",
            "private-key": "${{ secrets.app_private_key }}",
            "permission-contents": "write",
            "permission-pull-requests": "write",
        }
    assert mints[0]["uses"] == mints[1]["uses"]
    # Only the revoke's mint may fail without failing its job.
    assert "continue-on-error" not in mints[0]


def test_the_file_uses_no_other_action():
    uses = re.findall(r"^\s+(?:- )?uses:\s*(\S+)", TEXT, re.M)
    names = sorted({u.partition("@")[0] for u in uses})
    assert names == [APP_ACTION, META_ACTION]
    assert all(re.fullmatch(r"[^@]+@[0-9a-f]{40}", u) for u in uses), uses


def test_both_settings_stay_optional():
    assert CALL["inputs"]["app_client_id"]["required"] is False
    assert CALL["inputs"]["app_client_id"]["default"] == ""
    assert CALL["secrets"]["app_private_key"]["required"] is False
    assert CALL["secrets"]["automerge_pat"]["required"] is False


def test_the_check_and_mint_scripts_paste_no_expression():
    """A run block is expanded before bash starts: an expression there would
    paste a value into the script."""
    for job in ("auto-merge", "revoke-stale-arm"):
        for step in JOBS[job]["steps"]:
            assert "${{" not in step.get("run", ""), (job, step["name"])


def test_negative_control_an_unchecked_client_id_would_arm_with_the_pat():
    """With the check left out, the action alone would see a client ID and no
    key, try a keyless sign-in, and fail; with its `if:` also reduced to the
    client ID, the evaluator shows the arm running on the PAT, which case 3
    rules out."""
    ctx = context(CLIENT_ID, "", PAT)
    ctx["env"] = step_env({"env": JOBS["auto-merge"]["env"]}, ctx)
    steps = steps_of("auto-merge")
    ctx["steps"]["meta"] = {"outputs": {"package-ecosystem": PATCH[0], "update-type": PATCH[1]}}
    assert step_runs(steps[CHECK], ctx, False)  # the shipped check does run
    assert not step_runs(steps[MINT], ctx, False)  # and the mint would not
    # Without the check, nothing would have failed, and the arm would run:
    assert step_runs(steps[ARM], ctx, False)
    assert step_env(steps[ARM], ctx)["GH_TOKEN"] == PAT
