"""coverage-floor.yml checks out the commit its pull request event names.

The measuring jobs used to check out the pull request's branch by name. The
name can stop meaning that commit before the job starts:

- The pull request merges and GitHub deletes the branch. Where the coverage
  check is not required, a merge can land while the job is still queued, and
  the checkout then fails with "A branch or tag with the name ... could not be
  found" (a fleet pull request, 2026-12-26).
- A push moves the branch on, or a force-push replaces the commit, so the run
  reports one commit's coverage on another commit's checks.
- A fork's branch has the name of a branch here. The job then measured this
  repository's branch, not the pull request.

GitHub keeps a pull request's commits under refs/pull/, so the commit can still
be fetched once the branch is gone. After a force-push no ref leads to the old
commit, and fetching it relies on GitHub serving a commit by its SHA.

A push still checks out the tip of its branch: the seed job checks that commit
out again, and the alert job compares it with the commit that was measured
(selftest/test_coverage_floor_main_alert.py). A workflow_dispatch run checks out
the commit it was started on.

These tests take the ref from the workflow as shipped and check it out from a
real repository with the git commands actions/checkout runs. The model of the
action follows its v7 source (input-helper.ts, git-source-provider.ts and
ref-helper.ts) for `fetch-depth: 0`.
"""

import pathlib
import re

import pytest
import yaml

from selftest.test_claude_review_live_draft_gate import Expr
from selftest.test_review_lanes_submodule_ignore import git

WORKFLOW = (
    pathlib.Path(__file__).resolve().parent.parent
    / ".github"
    / "workflows"
    / "coverage-floor.yml"
)
MEASURING = ("measure", "measure-git-deps")
BRANCH = "claude/some-change"
BY_NAME = "${{ github.event.pull_request.head.ref || github.ref }}"


class RefNotFound(Exception):
    """What actions/checkout fails with when a name matches nothing."""


def shipped_ref(job_id):
    """The ref the job's own checkout asks for."""
    job = yaml.safe_load(WORKFLOW.read_text())["jobs"][job_id]
    (step,) = [
        s for s in job["steps"] if s.get("uses", "").startswith("actions/checkout@")
    ]
    # What the model below follows. Read the new source before changing it.
    assert step["uses"] == "actions/checkout@v7"
    assert step["with"]["fetch-depth"] == 0
    # This repository holds the commit too, and a fork can be deleted.
    assert "repository" not in step["with"]
    return step["with"]["ref"]


def resolve(expression, event):
    inner = expression.strip()
    assert inner.startswith("${{") and inner.endswith("}}"), expression
    return Expr(inner[3:-2], event, {}).value()


def exists(repo, revision):
    try:
        git(repo, "rev-parse", "--verify", "--quiet", f"{revision}^{{object}}")
    except AssertionError:
        return False
    return True


def check_out(origin, work, ref):
    """actions/checkout@v7 with `fetch-depth: 0` and this ref. Returns the
    commit it leaves checked out, its `commit` output."""
    git(work.parent, "init", "-q", "-b", "unborn", str(work))
    git(work, "remote", "add", "origin", origin.as_uri())
    everything = ("+refs/heads/*:refs/remotes/origin/*", "+refs/tags/*:refs/tags/*")
    git(work, "fetch", "-q", "--no-tags", "origin", *everything)
    branch = ref.removeprefix("refs/heads/")
    if re.fullmatch(r"[0-9a-fA-F]{40}", ref):
        if not exists(work, ref):
            git(work, "fetch", "-q", "--no-tags", "origin", ref)
        git(work, "checkout", "-q", "--force", ref)
    elif exists(work, f"refs/remotes/origin/{branch}"):
        start = f"refs/remotes/origin/{branch}"
        git(work, "checkout", "-q", "--force", "-B", branch, start)
    else:
        raise RefNotFound(f"A branch or tag with the name '{ref}' could not be found")
    return git(work, "rev-parse", "HEAD").strip()


class GitHub:
    """A repository with an open pull request, number 7, and its event."""

    def __init__(self, root):
        self.root = root
        self.origin = root / "origin.git"
        git(root, "init", "-q", "--bare", "-b", "main", str(self.origin))
        # GitHub serves any commit it holds by its SHA.
        git(self.origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        self.author = root / "author"
        git(root, "init", "-q", "-b", "main", str(self.author))
        self.base = self.commit("base")
        self.push("main", "refs/heads/main")
        git(self.author, "switch", "-qc", BRANCH)
        self.head = self.commit("the pull request")
        self.push("HEAD", f"refs/heads/{BRANCH}", "refs/pull/7/head")
        self.event = {
            "github.event.pull_request.head.ref": BRANCH,
            "github.event.pull_request.head.sha": self.head,
            "github.ref": "refs/pull/7/merge",
        }

    def commit(self, text):
        (self.author / "file.txt").write_text(text)
        git(self.author, "add", "file.txt")
        git(self.author, "commit", "-qm", text)
        return git(self.author, "rev-parse", "HEAD").strip()

    def push(self, revision, *refs):
        specs = [f"{revision}:{ref}" for ref in refs]
        git(self.author, "push", "-q", str(self.origin), *specs)

    def merge_and_delete_the_branch(self):
        """A squash merge: main gets a new commit, so no branch or tag leads
        to the pull request's own commits any more."""
        git(self.author, "switch", "-q", "main")
        self.commit("the pull request, squashed")
        self.push("main", "refs/heads/main")
        git(self.origin, "update-ref", "-d", f"refs/heads/{BRANCH}")

    def push_again(self):
        self.commit("a later push")
        self.push("HEAD", f"refs/heads/{BRANCH}", "refs/pull/7/head")

    def force_push(self):
        """A rebase: no ref leads to the event's commit any more."""
        git(self.author, "switch", "-q", "--detach", "main")
        self.commit("the pull request, rebased")
        self.push("+HEAD", f"refs/heads/{BRANCH}", "refs/pull/7/head")

    def come_from_a_forks_main(self):
        """The branch is the fork's, so this repository has only the pull
        request's own ref, and a `main` that is something else."""
        git(self.origin, "update-ref", "-d", f"refs/heads/{BRANCH}")
        self.event["github.event.pull_request.head.ref"] = "main"

    def checked_out(self, expression):
        return check_out(
            self.origin, self.root / "work", resolve(expression, self.event)
        )


@pytest.fixture
def github(tmp_path):
    return GitHub(tmp_path)


def nothing_happens(github):
    pass


@pytest.mark.parametrize("job_id", MEASURING)
@pytest.mark.parametrize(
    "meanwhile",
    [
        nothing_happens,
        GitHub.merge_and_delete_the_branch,
        GitHub.push_again,
        GitHub.force_push,
        GitHub.come_from_a_forks_main,
    ],
)
def test_a_pull_request_run_checks_out_the_commit_of_its_event(
    github, meanwhile, job_id
):
    meanwhile(github)
    assert github.checked_out(shipped_ref(job_id)) == github.head


@pytest.mark.parametrize("job_id", MEASURING)
def test_a_push_run_still_checks_out_the_tip_of_the_branch(github, job_id):
    github.event = {"github.ref": "refs/heads/main", "github.sha": github.base}
    git(github.author, "switch", "-q", "main")
    tip = github.commit("main moves on before the job starts")
    github.push("main", "refs/heads/main")
    assert github.checked_out(shipped_ref(job_id)) == tip


@pytest.mark.parametrize("job_id", MEASURING)
def test_a_dispatched_run_checks_out_the_commit_it_measured(github, job_id):
    """A caller that tests main on a timer has no later run soon: with the tip
    instead, a run that main moved past would compare nothing (the alert job)
    when its coverage comes from the caller's artifact."""
    github.event = {
        "github.event_name": "workflow_dispatch",
        "github.ref": "refs/heads/main",
        "github.sha": github.base,
    }
    git(github.author, "switch", "-q", "main")
    github.commit("main moves on before the job starts")
    github.push("main", "refs/heads/main")
    assert github.checked_out(shipped_ref(job_id)) == github.base


# The ways the branch's name led elsewhere, so the cases above can fail.


def test_by_name_a_merged_pull_request_cannot_be_checked_out(github):
    github.merge_and_delete_the_branch()
    with pytest.raises(RefNotFound, match=f"the name '{BRANCH}' could not be found"):
        github.checked_out(BY_NAME)


@pytest.mark.parametrize(
    "meanwhile",
    [GitHub.push_again, GitHub.force_push, GitHub.come_from_a_forks_main],
)
def test_by_name_another_commit_was_checked_out(github, meanwhile):
    meanwhile(github)
    assert github.checked_out(BY_NAME) != github.head
